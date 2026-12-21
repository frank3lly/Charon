const std = @import("std");
const builtin = @import("builtin");
const sys = @import("sys.zig");
const event_loop = @import("event_loop.zig");
const EventLoop = event_loop.EventLoop;
const Token = event_loop.Token;
const Interest = event_loop.Interest;
const ReadyEvent = event_loop.ReadyEvent;
const ResourceKind = event_loop.ResourceKind;
const makeToken = event_loop.makeToken;
const decodeToken = event_loop.decodeToken;

/// Creates a connected non-blocking socket pair on the current target.
/// POSIX uses socketpair(AF_UNIX); Windows uses a loopback TCP listener since
/// Winsock has no socketpair API.
fn makeSocketPair() ![2]sys.Sock {
    if (comptime sys.is_windows) {
        const listen = try sys.socket(
            @intCast(std.posix.AF.INET),
            @intCast(std.posix.SOCK.STREAM),
            @intCast(std.posix.IPPROTO.TCP),
        );
        errdefer sys.close(listen);
        var bind_addr = try std.net.Address.parseIp4("127.0.0.1", 0);
        try sys.bind(listen, &bind_addr.any, bind_addr.getOsSockLen());
        try sys.listen(listen, 8);
        var storage: std.posix.sockaddr.storage = undefined;
        var slen: std.posix.socklen_t = @sizeOf(std.posix.sockaddr.storage);
        try sys.getsockname(listen, @ptrCast(&storage), &slen);
        const bound = std.net.Address.initPosix(@ptrCast(&storage));

        const client = try sys.socket(
            @intCast(std.posix.AF.INET),
            @intCast(std.posix.SOCK.STREAM | std.posix.SOCK.NONBLOCK),
            @intCast(std.posix.IPPROTO.TCP),
        );
        errdefer sys.close(client);
        sys.connect(client, &bound.any, bound.getOsSockLen()) catch |err| switch (err) {
            error.WouldBlock => {},
            else => return err,
        };
        const server = try sys.accept(listen, null, null, std.posix.SOCK.NONBLOCK);
        sys.close(listen);
        return .{ client, server };
    }
    var sv: [2]std.posix.fd_t = undefined;
    if (std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM | std.posix.SOCK.NONBLOCK, 0, &sv) != 0)
        return error.Unexpected;
    return .{ sv[0], sv[1] };
}

test "EventLoop: token contract encoding and decoding" {
    const tok = makeToken(.proxy_connection, 42, 1234);
    const decoded = decodeToken(tok);
    try std.testing.expectEqual(ResourceKind.proxy_connection, decoded.kind.?);
    try std.testing.expectEqual(@as(u24, 42), decoded.generation);
    try std.testing.expectEqual(@as(u32, 1234), decoded.slot);

    const l_tok = makeToken(.listener, 1, 0);
    const l_dec = decodeToken(l_tok);
    try std.testing.expectEqual(ResourceKind.listener, l_dec.kind.?);
    try std.testing.expectEqual(@as(u24, 1), l_dec.generation);
    try std.testing.expectEqual(@as(u32, 0), l_dec.slot);
}

test "EventLoop: lifecycle, registration errors, and idempotent removal" {
    const allocator = std.testing.allocator;
    var loop = try EventLoop.init(allocator);
    defer loop.deinit();

    const socks = try makeSocketPair();
    defer {
        sys.close(socks[0]);
        sys.close(socks[1]);
    }

    const tok1 = makeToken(.proxy_connection, 1, 1);
    const tok2 = makeToken(.proxy_connection, 1, 2);

    try loop.add(socks[0], tok1, .{ .read = true });
    try std.testing.expectError(error.AlreadyRegistered, loop.add(socks[0], tok1, .{ .read = true }));
    try std.testing.expectError(error.NotRegistered, loop.modify(socks[1], tok2, .{ .write = true }));
    try loop.modify(socks[0], tok1, .{ .read = true, .write = true });
    try loop.remove(socks[0]);
    try loop.remove(socks[0]);
    try loop.remove(socks[1]);
}

test "EventLoop: read readiness, level-triggering, and write readiness" {
    const allocator = std.testing.allocator;
    var loop = try EventLoop.init(allocator);
    defer loop.deinit();

    const socks = try makeSocketPair();
    defer {
        sys.close(socks[0]);
        sys.close(socks[1]);
    }

    const tok_read = makeToken(.proxy_connection, 1, 1);
    const tok_write = makeToken(.proxy_connection, 1, 2);

    try loop.add(socks[0], tok_read, .{ .read = true });
    try loop.add(socks[1], tok_write, .{ .write = true });

    var ready_buf: [8]ReadyEvent = undefined;

    var count = try loop.wait(&ready_buf, 0);
    try std.testing.expect(count >= 1);
    var found_write = false;
    for (ready_buf[0..count]) |ev| {
        if (ev.token == tok_write) {
            try std.testing.expect(ev.writable);
            found_write = true;
        }
        if (ev.token == tok_read) {
            try std.testing.expect(!ev.readable);
        }
    }
    try std.testing.expect(found_write);

    _ = try sys.write(socks[1], "hello world");

    count = try loop.wait(&ready_buf, 10 * std.time.ns_per_ms);
    var found_read = false;
    for (ready_buf[0..count]) |ev| {
        if (ev.token == tok_read) {
            try std.testing.expect(ev.readable);
            found_read = true;
        }
    }
    try std.testing.expect(found_read);

    var buf: [5]u8 = undefined;
    const n = try sys.read(socks[0], &buf);
    try std.testing.expectEqual(@as(usize, 5), n);

    count = try loop.wait(&ready_buf, 10 * std.time.ns_per_ms);
    found_read = false;
    for (ready_buf[0..count]) |ev| {
        if (ev.token == tok_read) {
            try std.testing.expect(ev.readable);
            found_read = true;
        }
    }
    try std.testing.expect(found_read);

    var drain_buf: [16]u8 = undefined;
    _ = try sys.read(socks[0], &drain_buf);

    try loop.modify(socks[0], tok_read, .{ .read = false, .write = false });
    count = try loop.wait(&ready_buf, 0);
    for (ready_buf[0..count]) |ev| {
        if (ev.token == tok_read) {
            try std.testing.expect(!ev.readable and !ev.writable);
        }
    }
}

test "EventLoop: hangup detection on socket close" {
    const allocator = std.testing.allocator;
    var loop = try EventLoop.init(allocator);
    defer loop.deinit();

    const socks = try makeSocketPair();
    defer sys.close(socks[0]);

    const tok0 = makeToken(.proxy_connection, 1, 10);
    try loop.add(socks[0], tok0, .{ .read = true });

    sys.close(socks[1]);

    var ready_buf: [4]ReadyEvent = undefined;
    const count = try loop.wait(&ready_buf, 50 * std.time.ns_per_ms);
    try std.testing.expect(count >= 1);

    var found_hangup = false;
    for (ready_buf[0..count]) |ev| {
        if (ev.token == tok0) {
            try std.testing.expect(ev.hangup or ev.readable or ev.error_ready);
            found_hangup = true;
        }
    }
    try std.testing.expect(found_hangup);
}

test "EventLoop: wake() uses completion/signal path and wakes wait promptly" {
    const allocator = std.testing.allocator;
    var loop = try EventLoop.init(allocator);
    defer loop.deinit();

    loop.wake();
    var ready_buf: [4]ReadyEvent = undefined;
    const count = try loop.wait(&ready_buf, 100 * std.time.ns_per_ms);
    try std.testing.expect(count >= 1);
    const wake_tok = makeToken(.signal_notification, 0, 0);
    var found = false;
    for (ready_buf[0..count]) |ev| {
        if (ev.token == wake_tok and (ev.readable or ev.writable)) found = true;
    }
    try std.testing.expect(found);
}
