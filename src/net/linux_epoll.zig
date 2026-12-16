const std = @import("std");
const builtin = @import("builtin");
const event_loop_mod = @import("event_loop.zig");

pub const Token = event_loop_mod.Token;
pub const Interest = event_loop_mod.Interest;
pub const ReadyEvent = event_loop_mod.ReadyEvent;

pub const LinuxEpollLoop = struct {
    allocator: std.mem.Allocator,
    epoll_fd: std.posix.fd_t,
    registered: std.AutoHashMap(std.posix.fd_t, Token),
    epoll_buf: [256]std.os.linux.epoll_event,

    pub fn init(allocator: std.mem.Allocator) !LinuxEpollLoop {
        if (builtin.os.tag != .linux) {
            @compileError("LinuxEpollLoop is only supported on Linux");
        }
        const epoll_fd = try std.posix.epoll_create1(std.os.linux.EPOLL.CLOEXEC);
        return LinuxEpollLoop{
            .allocator = allocator,
            .epoll_fd = epoll_fd,
            .registered = std.AutoHashMap(std.posix.fd_t, Token).init(allocator),
            .epoll_buf = undefined,
        };
    }

    pub fn deinit(self: *LinuxEpollLoop) void {
        if (self.epoll_fd >= 0) {
            std.posix.close(self.epoll_fd);
            self.epoll_fd = -1;
        }
        self.registered.deinit();
    }

    pub fn add(self: *LinuxEpollLoop, fd: std.posix.fd_t, token: Token, interest: Interest) !void {
        if (self.registered.contains(fd)) {
            return error.AlreadyRegistered;
        }

        var events: u32 = std.os.linux.EPOLL.ERR | std.os.linux.EPOLL.HUP | std.os.linux.EPOLL.RDHUP;
        if (interest.read) events |= std.os.linux.EPOLL.IN;
        if (interest.write) events |= std.os.linux.EPOLL.OUT;

        var ev = std.os.linux.epoll_event{
            .events = events,
            .data = .{ .u64 = token },
        };

        while (true) {
            const res = std.posix.system.epoll_ctl(self.epoll_fd, std.os.linux.EPOLL.CTL_ADD, fd, &ev);
            const err = std.posix.errno(res);
            switch (err) {
                .SUCCESS => break,
                .INTR => continue,
                .EXIST => return error.AlreadyRegistered,
                .BADF => return error.FileDescriptorInvalid,
                .NOMEM => return error.OutOfMemory,
                else => return error.Unexpected,
            }
        }

        try self.registered.put(fd, token);
    }

    pub fn modify(self: *LinuxEpollLoop, fd: std.posix.fd_t, token: Token, interest: Interest) !void {
        if (!self.registered.contains(fd)) {
            return error.NotRegistered;
        }

        var events: u32 = std.os.linux.EPOLL.ERR | std.os.linux.EPOLL.HUP | std.os.linux.EPOLL.RDHUP;
        if (interest.read) events |= std.os.linux.EPOLL.IN;
        if (interest.write) events |= std.os.linux.EPOLL.OUT;

        var ev = std.os.linux.epoll_event{
            .events = events,
            .data = .{ .u64 = token },
        };

        while (true) {
            const res = std.posix.system.epoll_ctl(self.epoll_fd, std.os.linux.EPOLL.CTL_MOD, fd, &ev);
            const err = std.posix.errno(res);
            switch (err) {
                .SUCCESS => break,
                .INTR => continue,
                .NOENT => return error.NotRegistered,
                .BADF => return error.FileDescriptorInvalid,
                .NOMEM => return error.OutOfMemory,
                else => return error.Unexpected,
            }
        }

        try self.registered.put(fd, token);
    }

    pub fn remove(self: *LinuxEpollLoop, fd: std.posix.fd_t) !void {
        _ = self.registered.remove(fd);

        while (true) {
            const res = std.posix.system.epoll_ctl(self.epoll_fd, std.os.linux.EPOLL.CTL_DEL, fd, null);
            const err = std.posix.errno(res);
            switch (err) {
                .SUCCESS, .NOENT, .BADF => break,
                .INTR => continue,
                else => break, // idempotent remove succeeds on unknown/closed
            }
        }
    }

    pub fn wait(self: *LinuxEpollLoop, out: []ReadyEvent, timeout_ns: ?u64) !usize {
        if (out.len == 0) return 0;

        const timeout_ms: i32 = if (timeout_ns) |ns| blk: {
            if (ns == 0) break :blk 0;
            // Round up nanoseconds to milliseconds
            const ms = @divFloor(ns + 999_999, 1_000_000);
            const max_i32: u64 = @intCast(std.math.maxInt(i32));
            break :blk @intCast(@min(max_i32, ms));
        } else -1;

        const max_events = @min(self.epoll_buf.len, out.len);
        var ready_count: usize = 0;

        while (true) {
            const res = std.posix.system.epoll_wait(self.epoll_fd, &self.epoll_buf, @intCast(max_events), timeout_ms);
            const err = std.posix.errno(res);
            switch (err) {
                .SUCCESS => {
                    ready_count = @intCast(res);
                    break;
                },
                .INTR => continue,
                .BADF => return error.FileDescriptorInvalid,
                else => return error.Unexpected,
            }
        }

        var out_count: usize = 0;

        for (self.epoll_buf[0..ready_count]) |ev| {
            const tok = ev.data.u64;
            const r = (ev.events & std.os.linux.EPOLL.IN) != 0;
            const w = (ev.events & std.os.linux.EPOLL.OUT) != 0;
            const h = (ev.events & (std.os.linux.EPOLL.HUP | std.os.linux.EPOLL.RDHUP)) != 0;
            const e = (ev.events & std.os.linux.EPOLL.ERR) != 0;

            // Coalesce multiple events for same token
            var found = false;
            for (out[0..out_count]) |*existing| {
                if (existing.token == tok) {
                    existing.readable = existing.readable or r;
                    existing.writable = existing.writable or w;
                    existing.hangup = existing.hangup or h;
                    existing.error_ready = existing.error_ready or e;
                    found = true;
                    break;
                }
            }

            if (!found and out_count < out.len) {
                out[out_count] = ReadyEvent{
                    .token = tok,
                    .readable = r,
                    .writable = w,
                    .hangup = h,
                    .error_ready = e,
                    .backend_error_code = 0,
                };
                out_count += 1;
            }
        }

        return out_count;
    }
};
