const std = @import("std");
const builtin = @import("builtin");
const windows = std.os.windows;

pub const is_windows = builtin.os.tag == .windows;

/// Socket handle representation. POSIX uses an i32 fd; Windows uses the
/// numeric value of the Winsock SOCKET handle so the proxy layer can remain
/// backend-agnostic while keeping sentinel/validity checks explicit.
pub const Sock = if (is_windows) usize else i32;
pub const invalid_sock: Sock = if (is_windows) 0 else -1;

pub fn isValid(s: Sock) bool {
    return if (comptime is_windows) s != 0 else s >= 0;
}

var wsa_started: bool = false;
var wsa_mutex: std.Thread.Mutex = .{};

pub fn init() void {
    if (comptime is_windows) {
        wsa_mutex.lock();
        defer wsa_mutex.unlock();
        if (!wsa_started) {
            var data: windows.ws2_32.WSADATA = undefined;
            _ = windows.ws2_32.WSAStartup(0x0202, &data);
            wsa_started = true;
        }
    }
}

fn toSocket(s: Sock) std.posix.socket_t {
    if (comptime is_windows) return @ptrFromInt(s);
    return @intCast(s);
}

fn fromSocket(s: std.posix.socket_t) Sock {
    if (comptime is_windows) return @intFromPtr(s);
    return @intCast(s);
}

pub fn socket(domain: u32, socket_type: u32, protocol: u32) !Sock {
    init();
    if (comptime is_windows) {
        const nonblock = (socket_type & std.posix.SOCK.NONBLOCK) != 0;
        const cloexec = (socket_type & std.posix.SOCK.CLOEXEC) != 0;
        const filtered_type = socket_type & ~@as(u32, std.posix.SOCK.NONBLOCK | std.posix.SOCK.CLOEXEC);
        const flags: windows.DWORD = @as(windows.DWORD, windows.ws2_32.WSA_FLAG_OVERLAPPED) |
            (if (cloexec) @as(windows.DWORD, windows.ws2_32.WSA_FLAG_NO_HANDLE_INHERIT) else 0);
        const raw = try windows.WSASocketW(
            @intCast(domain),
            @intCast(filtered_type),
            @intCast(protocol),
            null,
            0,
            flags,
        );
        errdefer windows.closesocket(raw) catch {};
        if (nonblock) {
            var mode: u32 = 1;
            if (windows.ws2_32.ioctlsocket(raw, windows.ws2_32.FIONBIO, &mode) != 0) {
                return error.Unexpected;
            }
        }
        return @intFromPtr(raw);
    }
    const h = try std.posix.socket(domain, socket_type, protocol);
    return fromSocket(h);
}

pub fn close(s: Sock) void {
    if (!isValid(s)) return;
    if (comptime is_windows) {
        windows.closesocket(toSocket(s)) catch {};
        return;
    }
    std.posix.close(@intCast(s));
}

pub fn bind(s: Sock, addr: *const std.posix.sockaddr, len: std.posix.socklen_t) !void {
    try std.posix.bind(toSocket(s), addr, len);
}

pub fn listen(s: Sock, backlog: u31) !void {
    try std.posix.listen(toSocket(s), backlog);
}

pub fn accept(s: Sock, addr: ?*std.posix.sockaddr, addrlen: ?*std.posix.socklen_t, flags: u32) !Sock {
    const accepted = try std.posix.accept(toSocket(s), addr, addrlen, flags);
    if (comptime is_windows) {
        if ((flags & std.posix.SOCK.NONBLOCK) != 0) {
            var mode: u32 = 1;
            if (windows.ws2_32.ioctlsocket(accepted, windows.ws2_32.FIONBIO, &mode) != 0) {
                windows.closesocket(accepted) catch {};
                return error.WouldBlock;
            }
        }
    }
    return fromSocket(accepted);
}

pub fn connect(s: Sock, addr: *const std.posix.sockaddr, len: std.posix.socklen_t) !void {
    try std.posix.connect(toSocket(s), addr, len);
}

pub fn setsockopt(s: Sock, level: i32, optname: u32, opt: []const u8) !void {
    try std.posix.setsockopt(toSocket(s), level, optname, opt);
}

pub fn getsockoptError(s: Sock) !void {
    if (comptime is_windows) {
        var err_code: i32 = 0;
        var size: i32 = @sizeOf(i32);
        const rc = windows.ws2_32.getsockopt(toSocket(s), windows.ws2_32.SOL.SOCKET, windows.ws2_32.SO.ERROR, @ptrCast(&err_code), &size);
        if (rc == windows.ws2_32.SOCKET_ERROR) return error.ConnectionFailed;
        if (err_code == 0) return;
        return switch (@as(windows.ws2_32.WinsockError, @enumFromInt(@as(u32, @intCast(err_code))))) {
            .WSAEADDRINUSE => error.AddressInUse,
            .WSAECONNREFUSED => error.ConnectionRefused,
            .WSAETIMEDOUT => error.ConnectionTimedOut,
            .WSAENETUNREACH, .WSAEHOSTUNREACH => error.NetworkUnreachable,
            .WSAEWOULDBLOCK, .WSAEINPROGRESS => error.ConnectionPending,
            else => error.ConnectionFailed,
        };
    }
    try std.posix.getsockoptError(@intCast(s));
}

pub fn getsockname(s: Sock, addr: *std.posix.sockaddr, len: *std.posix.socklen_t) !void {
    try std.posix.getsockname(toSocket(s), addr, len);
}

pub fn recv(s: Sock, buf: []u8, flags: u32) !usize {
    if (comptime is_windows) {
        const win_flags: u32 = if ((flags & std.posix.MSG.PEEK) != 0) windows.ws2_32.MSG.PEEK else 0;
        return std.posix.recv(toSocket(s), buf, win_flags) catch |err| switch (err) {
            error.WouldBlock => error.WouldBlock,
            error.ConnectionResetByPeer => error.ConnectionClosed,
            else => err,
        };
    }
    return std.posix.recv(@intCast(s), buf, flags) catch |err| switch (err) {
        error.WouldBlock => error.WouldBlock,
        error.ConnectionResetByPeer => error.ConnectionClosed,
        else => err,
    };
}

pub fn send(s: Sock, data: []const u8, flags: u32) !usize {
    return std.posix.send(toSocket(s), data, flags) catch |err| switch (err) {
        error.WouldBlock => error.WouldBlock,
        error.ConnectionResetByPeer => error.ConnectionClosed,
        error.BrokenPipe => error.ConnectionClosed,
        else => err,
    };
}

pub fn read(s: Sock, buf: []u8) !usize {
    if (comptime is_windows) {
        return recv(s, buf, 0);
    }
    return std.posix.read(@intCast(s), buf) catch |err| switch (err) {
        error.WouldBlock => error.WouldBlock,
        error.ConnectionResetByPeer => error.ConnectionClosed,
        else => err,
    };
}

pub fn write(s: Sock, data: []const u8) !usize {
    if (comptime is_windows) {
        return send(s, data, 0);
    }
    return std.posix.write(@intCast(s), data) catch |err| switch (err) {
        error.WouldBlock => error.WouldBlock,
        error.BrokenPipe, error.ConnectionResetByPeer => error.ConnectionClosed,
        else => err,
    };
}

pub fn peek(s: Sock, buf: []u8) !usize {
    return recv(s, buf, std.posix.MSG.PEEK);
}

pub fn shutdownBoth(s: Sock) void {
    if (!isValid(s)) return;
    if (comptime is_windows) {
        _ = windows.ws2_32.shutdown(toSocket(s), windows.ws2_32.SD_BOTH);
    } else {
        std.posix.shutdown(@intCast(s), .both) catch {};
    }
}
