const std = @import("std");
const builtin = @import("builtin");
const event_loop_mod = @import("event_loop.zig");

pub const Token = event_loop_mod.Token;
pub const Interest = event_loop_mod.Interest;
pub const ReadyEvent = event_loop_mod.ReadyEvent;
pub const Handle = event_loop_mod.Handle;

const is_kqueue_target = switch (builtin.os.tag) {
    .macos, .freebsd, .netbsd, .openbsd, .dragonfly => true,
    else => false,
};

pub const PosixKqueueLoop = struct {
    allocator: std.mem.Allocator,
    kq_fd: std.posix.fd_t,
    wake_fd: std.posix.fd_t = -1,
    wake_write_fd: std.posix.fd_t = -1,
    wake_token: Token = 0,
    registrations: std.AutoHashMap(Handle, KqueueEntry),

    const KqueueEntry = struct {
        token: Token,
        read_enabled: bool,
        write_enabled: bool,
    };

    pub fn init(allocator: std.mem.Allocator) !PosixKqueueLoop {
        if (!is_kqueue_target) {
            @compileError("PosixKqueueLoop is only supported on macOS, FreeBSD, NetBSD, OpenBSD, and DragonFly");
        }
        comptime {
            if (@bitSizeOf(usize) < 64) {
                @compileError("kqueue backend requires 64-bit architecture for Token udata roundtrip");
            }
        }
        const kq_fd = try std.posix.kqueue();
        errdefer std.posix.close(kq_fd);
        const wake_fds = try std.posix.pipe2(.{ .NONBLOCK = true, .CLOEXEC = true });
        errdefer {
            std.posix.close(wake_fds[0]);
            std.posix.close(wake_fds[1]);
        }
        const wake_token = event_loop_mod.makeToken(.signal_notification, 0, 0);
        const change = std.posix.Kevent{
            .ident = @intCast(wake_fds[0]),
            .filter = -1,
            .flags = 0x0001,
            .fflags = 0,
            .data = 0,
            .udata = @intCast(wake_token),
        };
        const change_list = [_]std.posix.Kevent{change};
        _ = std.posix.kevent(kq_fd, &change_list, &.{}, null) catch return error.Unexpected;
        return PosixKqueueLoop{
            .allocator = allocator,
            .kq_fd = kq_fd,
            .wake_fd = wake_fds[0],
            .wake_write_fd = wake_fds[1],
            .wake_token = wake_token,
            .registrations = std.AutoHashMap(Handle, KqueueEntry).init(allocator),
        };
    }

    pub fn deinit(self: *PosixKqueueLoop) void {
        if (!is_kqueue_target) return;
        if (self.kq_fd >= 0) {
            std.posix.close(self.kq_fd);
            self.kq_fd = -1;
        }
        if (self.wake_fd >= 0) {
            std.posix.close(self.wake_fd);
            self.wake_fd = -1;
        }
        if (self.wake_write_fd >= 0) {
            std.posix.close(self.wake_write_fd);
            self.wake_write_fd = -1;
        }
        self.registrations.deinit();
    }

    pub fn wake(self: *PosixKqueueLoop) void {
        if (self.wake_write_fd >= 0) {
            const b = [_]u8{1};
            _ = std.posix.write(self.wake_write_fd, &b) catch {};
        }
    }

    pub fn add(self: *PosixKqueueLoop, fd: Handle, token: Token, interest: Interest) !void {
        if (!is_kqueue_target) return error.Unsupported;
        if (self.registrations.contains(fd)) {
            return error.AlreadyRegistered;
        }

        const EVFILT_READ: i16 = -1;
        const EVFILT_WRITE: i16 = -2;
        const EV_ADD: u16 = 0x0001;
        const EV_ENABLE: u16 = 0x0004;
        const EV_DISABLE: u16 = 0x0008;

        var changes: [2]std.posix.Kevent = undefined;
        changes[0] = .{
            .ident = @intCast(fd),
            .filter = EVFILT_READ,
            .flags = EV_ADD | (if (interest.read) EV_ENABLE else EV_DISABLE),
            .fflags = 0,
            .data = 0,
            .udata = @intCast(token),
        };
        changes[1] = .{
            .ident = @intCast(fd),
            .filter = EVFILT_WRITE,
            .flags = EV_ADD | (if (interest.write) EV_ENABLE else EV_DISABLE),
            .fflags = 0,
            .data = 0,
            .udata = @intCast(token),
        };

        _ = std.posix.kevent(self.kq_fd, &changes, &.{}, null) catch |err| {
            return err;
        };

        try self.registrations.put(fd, .{
            .token = token,
            .read_enabled = interest.read,
            .write_enabled = interest.write,
        });
    }

    pub fn modify(self: *PosixKqueueLoop, fd: Handle, token: Token, interest: Interest) !void {
        if (!is_kqueue_target) return error.Unsupported;
        const existing = self.registrations.get(fd) orelse return error.NotRegistered;

        const EVFILT_READ: i16 = -1;
        const EVFILT_WRITE: i16 = -2;
        const EV_ENABLE: u16 = 0x0004;
        const EV_DISABLE: u16 = 0x0008;

        var changes_buf: [2]std.posix.Kevent = undefined;
        var change_count: usize = 0;

        if (existing.read_enabled != interest.read or existing.token != token) {
            changes_buf[change_count] = .{
                .ident = @intCast(fd),
                .filter = EVFILT_READ,
                .flags = if (interest.read) EV_ENABLE else EV_DISABLE,
                .fflags = 0,
                .data = 0,
                .udata = @intCast(token),
            };
            change_count += 1;
        }

        if (existing.write_enabled != interest.write or existing.token != token) {
            changes_buf[change_count] = .{
                .ident = @intCast(fd),
                .filter = EVFILT_WRITE,
                .flags = if (interest.write) EV_ENABLE else EV_DISABLE,
                .fflags = 0,
                .data = 0,
                .udata = @intCast(token),
            };
            change_count += 1;
        }

        if (change_count > 0) {
            _ = std.posix.kevent(self.kq_fd, changes_buf[0..change_count], &.{}, null) catch |err| {
                return err;
            };
        }

        try self.registrations.put(fd, .{
            .token = token,
            .read_enabled = interest.read,
            .write_enabled = interest.write,
        });
    }

    pub fn remove(self: *PosixKqueueLoop, fd: Handle) !void {
        if (!is_kqueue_target) return;
        _ = self.registrations.remove(fd);

        const EVFILT_READ: i16 = -1;
        const EVFILT_WRITE: i16 = -2;
        const EV_DELETE: u16 = 0x0200;

        var changes: [2]std.posix.Kevent = undefined;
        changes[0] = .{
            .ident = @intCast(fd),
            .filter = EVFILT_READ,
            .flags = EV_DELETE,
            .fflags = 0,
            .data = 0,
            .udata = 0,
        };
        changes[1] = .{
            .ident = @intCast(fd),
            .filter = EVFILT_WRITE,
            .flags = EV_DELETE,
            .fflags = 0,
            .data = 0,
            .udata = 0,
        };

        _ = std.posix.kevent(self.kq_fd, &changes, &.{}, null) catch {};
    }

    pub fn wait(self: *PosixKqueueLoop, out: []ReadyEvent, timeout_ns: ?u64) !usize {
        if (!is_kqueue_target) return error.Unsupported;
        if (out.len == 0) return 0;

        const EVFILT_READ: i16 = -1;
        const EVFILT_WRITE: i16 = -2;
        const EV_EOF: u16 = 0x8000;
        const EV_ERROR: u16 = 0x4000;

        var events_buf: [256]std.posix.Kevent = undefined;
        const max_events = @min(events_buf.len, out.len);

        var ts: std.posix.timespec = undefined;
        const timeout_ptr: ?*const std.posix.timespec = if (timeout_ns) |ns| blk: {
            ts.sec = @intCast(@divFloor(ns, std.time.ns_per_s));
            ts.nsec = @intCast(@mod(ns, std.time.ns_per_s));
            break :blk &ts;
        } else null;

        var ready_count: usize = 0;
        while (true) {
            const count_res = std.posix.kevent(self.kq_fd, &.{}, events_buf[0..max_events], timeout_ptr);
            if (count_res) |n| {
                ready_count = n;
                break;
            } else |err| {
                if (err == error.Interrupted) continue;
                return err;
            }
        }

        var out_count: usize = 0;
        for (events_buf[0..ready_count]) |ev| {
            const tok: Token = @intCast(ev.udata);
            if (tok == self.wake_token) {
                var drain_buf: [64]u8 = undefined;
                while (std.posix.read(self.wake_fd, &drain_buf)) |_| {} else |_| {}
            }
            const r = (ev.filter == EVFILT_READ);
            const w = (ev.filter == EVFILT_WRITE);
            const h = (ev.flags & EV_EOF) != 0;
            const e = (ev.flags & EV_ERROR) != 0;
            const code: i64 = if (e) ev.data else 0;

            var found = false;
            for (out[0..out_count]) |*existing| {
                if (existing.token == tok) {
                    existing.readable = existing.readable or r;
                    existing.writable = existing.writable or w;
                    existing.hangup = existing.hangup or h;
                    existing.error_ready = existing.error_ready or e;
                    if (code != 0) existing.backend_error_code = code;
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
                    .backend_error_code = code,
                };
                out_count += 1;
            }
        }

        return out_count;
    }
};
