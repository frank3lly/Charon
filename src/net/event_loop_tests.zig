const std = @import("std");
const event_loop = @import("event_loop.zig");
const EventLoop = event_loop.EventLoop;
const Token = event_loop.Token;
const Interest = event_loop.Interest;
const ReadyEvent = event_loop.ReadyEvent;
const ResourceKind = event_loop.ResourceKind;
const makeToken = event_loop.makeToken;
const decodeToken = event_loop.decodeToken;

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

    var sv: [2]std.posix.fd_t = undefined;
    if (std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM | std.posix.SOCK.NONBLOCK, 0, &sv) != 0) return error.Unexpected;
    const socks = sv;
    defer {
        std.posix.close(socks[0]);
        std.posix.close(socks[1]);
    }

    const tok1 = makeToken(.proxy_connection, 1, 1);
    const tok2 = makeToken(.proxy_connection, 1, 2);

    // 1. Add socks[0]
    try loop.add(socks[0], tok1, .{ .read = true });

    // 2. Duplicate add returns AlreadyRegistered
    try std.testing.expectError(error.AlreadyRegistered, loop.add(socks[0], tok1, .{ .read = true }));

    // 3. Modify unregistered returns NotRegistered
    try std.testing.expectError(error.NotRegistered, loop.modify(socks[1], tok2, .{ .write = true }));

    // 4. Modify registered succeeds
    try loop.modify(socks[0], tok1, .{ .read = true, .write = true });

    // 5. Remove twice succeeds idempotently
    try loop.remove(socks[0]);
    try loop.remove(socks[0]);
    try loop.remove(socks[1]); // removing unknown succeeds
}

test "EventLoop: read readiness, level-triggering, and write readiness" {
    const allocator = std.testing.allocator;
    var loop = try EventLoop.init(allocator);
    defer loop.deinit();

    var sv2: [2]std.posix.fd_t = undefined;
    if (std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM | std.posix.SOCK.NONBLOCK, 0, &sv2) != 0) return error.Unexpected;
    const socks = sv2;
    defer {
        std.posix.close(socks[0]);
        std.posix.close(socks[1]);
    }

    const tok_read = makeToken(.proxy_connection, 1, 1);
    const tok_write = makeToken(.proxy_connection, 1, 2);

    try loop.add(socks[0], tok_read, .{ .read = true });
    try loop.add(socks[1], tok_write, .{ .write = true });

    var ready_buf: [8]ReadyEvent = undefined;

    // Initially: socks[1] should be writable, socks[0] not readable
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

    // Write data to socks[1], making socks[0] readable
    _ = try std.posix.write(socks[1], "hello world");

    count = try loop.wait(&ready_buf, 10 * std.time.ns_per_ms);
    var found_read = false;
    for (ready_buf[0..count]) |ev| {
        if (ev.token == tok_read) {
            try std.testing.expect(ev.readable);
            found_read = true;
        }
    }
    try std.testing.expect(found_read);

    // Partial read: read only 5 bytes. Level triggering must keep it readable on next wait!
    var buf: [5]u8 = undefined;
    const n = try std.posix.read(socks[0], &buf);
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

    // Drain remaining bytes
    var drain_buf: [16]u8 = undefined;
    _ = try std.posix.read(socks[0], &drain_buf);

    // Zero interest: modify to neither read nor write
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

    var sv3: [2]std.posix.fd_t = undefined;
    if (std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM | std.posix.SOCK.NONBLOCK, 0, &sv3) != 0) return error.Unexpected;
    const socks = sv3;
    defer std.posix.close(socks[0]);

    const tok0 = makeToken(.proxy_connection, 1, 10);
    try loop.add(socks[0], tok0, .{ .read = true });

    // Close socks[1] to cause hangup on socks[0]
    std.posix.close(socks[1]);

    var ready_buf: [4]ReadyEvent = undefined;
    const count = try loop.wait(&ready_buf, 50 * std.time.ns_per_ms);
    try std.testing.expect(count >= 1);

    var found_hangup = false;
    for (ready_buf[0..count]) |ev| {
        if (ev.token == tok0) {
            try std.testing.expect(ev.hangup or ev.readable);
            found_hangup = true;
        }
    }
    try std.testing.expect(found_hangup);
}
