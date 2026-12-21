const std = @import("std");
const builtin = @import("builtin");
const sys = @import("sys.zig");

pub const Token = u64;
pub const Handle = sys.Sock;

pub const Interest = packed struct {
    read: bool = false,
    write: bool = false,
};

pub const ReadyEvent = struct {
    token: Token,
    readable: bool,
    writable: bool,
    hangup: bool,
    error_ready: bool,
    backend_error_code: i64,
};

pub const ResourceKind = enum(u8) {
    listener = 1,
    proxy_connection = 2,
    repeater_connection = 3,
    resolver_notification = 4,
    signal_notification = 5,
};

pub fn makeToken(kind: ResourceKind, generation: u24, slot: u32) Token {
    return (@as(u64, @intFromEnum(kind)) << 56) |
        (@as(u64, generation) << 32) |
        @as(u64, slot);
}

pub fn decodeToken(token: Token) struct { kind: ?ResourceKind, generation: u24, slot: u32 } {
    const raw_kind: u8 = @intCast(token >> 56);
    const kind: ?ResourceKind = std.meta.intToEnum(ResourceKind, raw_kind) catch null;
    const generation: u24 = @truncate(token >> 32);
    const slot: u32 = @truncate(token);
    return .{ .kind = kind, .generation = generation, .slot = slot };
}

pub const EventLoop = switch (builtin.os.tag) {
    .linux => @import("linux_epoll.zig").LinuxEpollLoop,
    .macos, .freebsd, .netbsd, .openbsd, .dragonfly => @import("posix_kqueue.zig").PosixKqueueLoop,
    .windows => @import("iocp_loop.zig").IocpLoop,
    else => @compileError("Charon requires epoll, kqueue, or IOCP"),
};
