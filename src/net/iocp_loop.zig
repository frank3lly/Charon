//! Windows IOCP-backed readiness loop.
//!
//! The public contract matches LinuxEpollLoop/PosixKqueueLoop: add/modify/remove
//! sockets with read/write interest, wait(events, timeout) translating Windows
//! socket readiness into ReadyEvent, and wake() using a dedicated completion
//! key posted to the IOCP handle. Sockets are associated with the completion
//! port on add/modify; readiness is sampled with WSAPoll so the readiness loop
//! can coexist with the proxy's non-blocking synchronous recv/send calls.
const std = @import("std");
const builtin = @import("builtin");
const windows = std.os.windows;
const ws2 = windows.ws2_32;
const sys = @import("sys.zig");
const event_loop_mod = @import("event_loop.zig");

pub const Token = event_loop_mod.Token;
pub const Interest = event_loop_mod.Interest;
pub const ReadyEvent = event_loop_mod.ReadyEvent;
pub const Handle = event_loop_mod.Handle;

const WAKE_COMPLETION_KEY: usize = 0xFFFF_FFFF_FFFF_FFFE;
const WAKE_TOKEN: Token = event_loop_mod.makeToken(.signal_notification, 0, 0);

pub const IocpLoop = struct {
    allocator: std.mem.Allocator,
    iocp: windows.HANDLE,
    registrations: std.AutoHashMap(Handle, Registration),
    poll_buf: []ws2.pollfd,
    wake_pending: bool = false,

    const Registration = struct {
        token: Token,
        read: bool,
        write: bool,
    };

    pub fn init(allocator: std.mem.Allocator) !IocpLoop {
        if (comptime builtin.os.tag != .windows) {
            @compileError("IocpLoop is only supported on Windows");
        }
        sys.init();
        const iocp = try windows.CreateIoCompletionPort(windows.INVALID_HANDLE_VALUE, null, 0, 1);
        errdefer windows.CloseHandle(iocp);
        const poll_buf = try allocator.alloc(ws2.pollfd, 256);
        return .{
            .allocator = allocator,
            .iocp = iocp,
            .registrations = std.AutoHashMap(Handle, Registration).init(allocator),
            .poll_buf = poll_buf,
        };
    }

    pub fn deinit(self: *IocpLoop) void {
        self.allocator.free(self.poll_buf);
        self.registrations.deinit();
        windows.CloseHandle(self.iocp);
    }

    fn toHandle(s: Handle) windows.HANDLE {
        return @ptrFromInt(s);
    }

    fn associate(self: *IocpLoop, sock: Handle, token: Token) !void {
        // Best-effort association with the IOCP handle (overlapped sockets
        // succeed; accepted sockets inherit or fall back to WSAPoll readiness).
        _ = windows.kernel32.CreateIoCompletionPort(toHandle(sock), self.iocp, @intCast(token), 0);
    }

    pub fn wake(self: *IocpLoop) void {
        windows.PostQueuedCompletionStatus(self.iocp, 0, WAKE_COMPLETION_KEY, null) catch {};
    }

    fn drainWakeCompletions(self: *IocpLoop) void {
        while (true) {
            var bytes: windows.DWORD = 0;
            var key: usize = 0;
            var overlapped: ?*windows.OVERLAPPED = null;
            const res = windows.GetQueuedCompletionStatus(self.iocp, &bytes, &key, &overlapped, 0);
            switch (res) {
                .Timeout => return,
                .Normal, .Aborted, .Cancelled, .EOF => {
                    if (key == WAKE_COMPLETION_KEY) self.wake_pending = true;
                },
            }
        }
    }

    pub fn add(self: *IocpLoop, fd: Handle, token: Token, interest: Interest) !void {
        if (!sys.isValid(fd)) return error.InvalidHandle;
        if (self.registrations.contains(fd)) return error.AlreadyRegistered;
        try self.associate(fd, token);
        try self.registrations.put(fd, .{ .token = token, .read = interest.read, .write = interest.write });
    }

    pub fn modify(self: *IocpLoop, fd: Handle, token: Token, interest: Interest) !void {
        if (!self.registrations.contains(fd)) return error.NotRegistered;
        try self.associate(fd, token);
        try self.registrations.put(fd, .{ .token = token, .read = interest.read, .write = interest.write });
    }

    pub fn remove(self: *IocpLoop, fd: Handle) !void {
        _ = self.registrations.remove(fd);
    }

    pub fn wait(self: *IocpLoop, out: []ReadyEvent, timeout_ns: ?u64) !usize {
        if (out.len == 0) return 0;

        const start_ns = std.time.nanoTimestamp();
        const deadline_ns: ?i128 = if (timeout_ns) |ns|
            @as(i128, start_ns) + @as(i128, @intCast(@min(ns, @as(u64, std.math.maxInt(i64)))))
        else
            null;

        while (true) {
            // Drain any wake completion posted via PostQueuedCompletionStatus.
            self.drainWakeCompletions();
            if (self.wake_pending) {
                self.wake_pending = false;
                out[0] = .{
                    .token = WAKE_TOKEN,
                    .readable = true,
                    .writable = false,
                    .hangup = false,
                    .error_ready = false,
                    .backend_error_code = 0,
                };
                return 1;
            }

            var poll_count: usize = 0;
            var it = self.registrations.iterator();
            while (it.next()) |entry| {
                if (poll_count >= self.poll_buf.len) break;
                var events: i16 = 0;
                if (entry.value_ptr.read) events |= ws2.POLL.RDNORM;
                if (entry.value_ptr.write) events |= ws2.POLL.WRNORM;
                self.poll_buf[poll_count] = .{
                    .fd = @ptrFromInt(entry.key_ptr.*),
                    .events = events,
                    .revents = 0,
                };
                poll_count += 1;
            }

            var wait_ms: i32 = 0;
            if (deadline_ns) |deadline| {
                const remaining = deadline - std.time.nanoTimestamp();
                if (remaining <= 0) {
                    // One final zero-time poll below, then return.
                    wait_ms = 0;
                } else {
                    wait_ms = @intCast(@min(@divFloor(remaining, std.time.ns_per_ms), 5));
                }
            } else {
                wait_ms = 5;
            }

            if (poll_count > 0) {
                const rc = ws2.WSAPoll(self.poll_buf.ptr, @intCast(poll_count), wait_ms);
                if (rc > 0) {
                    var out_count: usize = 0;
                    var idx: usize = 0;
                    // Map poll entries back to registrations in the same
                    // iterator order used to fill poll_buf.
                    var entry_it = self.registrations.iterator();
                    while (entry_it.next()) |entry| {
                        if (idx >= poll_count) break;
                        const rev = self.poll_buf[idx].revents;
                        const reg = entry.value_ptr.*;
                        idx += 1;
                        if (rev == 0) continue;
                        const r = (rev & (ws2.POLL.RDNORM | ws2.POLL.RDBAND)) != 0;
                        const w = (rev & (ws2.POLL.WRNORM | ws2.POLL.WRBAND)) != 0;
                        const h = (rev & ws2.POLL.HUP) != 0;
                        const e = (rev & (ws2.POLL.ERR | ws2.POLL.NVAL)) != 0;
                        if (out_count >= out.len) break;
                        out[out_count] = .{
                            .token = reg.token,
                            .readable = r,
                            .writable = w,
                            .hangup = h,
                            .error_ready = e,
                            .backend_error_code = 0,
                        };
                        out_count += 1;
                    }
                    if (out_count > 0) return out_count;
                }
            } else {
                std.time.sleep(@as(u64, @intCast(wait_ms)) * std.time.ns_per_ms);
            }

            if (deadline_ns) |deadline| {
                if (std.time.nanoTimestamp() >= deadline) {
                    self.drainWakeCompletions();
                    if (self.wake_pending) {
                        self.wake_pending = false;
                        out[0] = .{
                            .token = WAKE_TOKEN,
                            .readable = true,
                            .writable = false,
                            .hangup = false,
                            .error_ready = false,
                            .backend_error_code = 0,
                        };
                        return 1;
                    }
                    return 0;
                }
            }
        }
    }
};
