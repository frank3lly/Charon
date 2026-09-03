const std = @import("std");
const pipeline = @import("pipeline.zig");
const Connection = @import("../net/connection.zig").Connection;
const Event = @import("../event/event.zig").Event;

const TestListener = struct {
    closed: bool = false,

    pub fn closeConnection(self: *@This(), conn: *Connection) void {
        self.closed = true;
        conn.reset();
    }

    pub fn park(self: *@This(), conn: *Connection) !void {
        _ = self;
        _ = conn;
    }

    pub fn @"resume"(self: *@This(), conn: *Connection) !void {
        _ = self;
        _ = conn;
    }

    pub fn findConnectionById(self: *@This(), id: u64) ?*Connection {
        _ = self;
        _ = id;
        return null;
    }
};

const TestRing = struct {
    count: usize = 0,
    last: Event = Event.init(),

    pub fn publish(self: *@This(), event: Event) void {
        self.count += 1;
        self.last = event;
    }
};

test "pipeline resumes nonblocking writes and reads before closing" {
    var client_pair: [2]std.posix.fd_t = undefined;
    var upstream_pair: [2]std.posix.fd_t = undefined;
    if (std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM | std.posix.SOCK.NONBLOCK, 0, &client_pair) != 0)
        return error.Unexpected;
    if (std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM | std.posix.SOCK.NONBLOCK, 0, &upstream_pair) != 0) {
        std.posix.close(client_pair[0]);
        std.posix.close(client_pair[1]);
        return error.Unexpected;
    }
    defer std.posix.close(client_pair[1]);
    defer std.posix.close(upstream_pair[1]);

    var conn = Connection.init(std.testing.allocator);
    defer conn.deinit();
    conn.client_fd = client_pair[0];
    conn.upstream_fd = upstream_pair[0];
    conn.state = .forwarding_to_upstream;
    conn.pending_write = "GET / HTTP/1.1\r\nHost: test\r\n\r\n";
    conn.current_event = Event.init();
    conn.current_event.id = 42;
    conn.current_event.timestamp_ns = std.time.nanoTimestamp();
    conn.current_event.setMethod("GET");
    conn.has_current_event = true;

    var listener = TestListener{};
    var ring = TestRing{};

    pipeline.processConnection(&listener, &conn, &ring, null, null);
    try std.testing.expectEqual(@import("../net/connection.zig").ConnectionState.reading_response, conn.state);

    var request_buf: [128]u8 = undefined;
    const request_len = try std.posix.read(upstream_pair[1], &request_buf);
    try std.testing.expectEqualStrings(conn.pending_write, request_buf[0..request_len]);

    const response = "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: 5\r\n\r\nhello";
    _ = try std.posix.write(upstream_pair[1], response);

    pipeline.processConnection(&listener, &conn, &ring, null, null);
    try std.testing.expectEqual(@import("../net/connection.zig").ConnectionState.forwarding_to_client, conn.state);
    try std.testing.expect(!listener.closed);

    pipeline.processConnection(&listener, &conn, &ring, null, null);
    try std.testing.expect(listener.closed);
    try std.testing.expectEqual(@as(usize, 1), ring.count);
    try std.testing.expectEqual(@as(?u16, 200), ring.last.status);
    try std.testing.expectEqual(@as(u64, 5), ring.last.res_body_len);

    var response_buf: [256]u8 = undefined;
    const response_len = try std.posix.read(client_pair[1], &response_buf);
    try std.testing.expectEqualStrings(response, response_buf[0..response_len]);
}

test "pipeline: prepared request forwarding and session store recording" {
    const allocator = std.testing.allocator;

    var client_pair: [2]std.posix.fd_t = undefined;
    var upstream_pair: [2]std.posix.fd_t = undefined;
    if (std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM | std.posix.SOCK.NONBLOCK, 0, &client_pair) != 0)
        return error.Unexpected;
    if (std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM | std.posix.SOCK.NONBLOCK, 0, &upstream_pair) != 0) {
        std.posix.close(client_pair[0]);
        std.posix.close(client_pair[1]);
        return error.Unexpected;
    }
    defer std.posix.close(client_pair[1]);
    defer std.posix.close(upstream_pair[1]);

    var store = try @import("../session/store.zig").SessionStore.init(allocator, .{});
    defer store.deinit();

    const ex_id = try store.insertRequest(null, 1, .http, "127.0.0.1", 80, "GET /original HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n");

    const wire_copy = try allocator.dupe(u8, "POST /modified HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: 4\r\n\r\ntest");
    const host_copy = try allocator.dupe(u8, "127.0.0.1");
    const target_copy = try allocator.dupe(u8, "/modified");

    const prep = @import("../http/editable_request.zig").PreparedRequest{
        .allocator = allocator,
        .wire = wire_copy,
        .scheme = .http,
        .host = host_copy,
        .port = 80,
        .method = .POST,
        .origin_target = target_copy,
        .body_offset = wire_copy.len - 4,
    };

    try store.updateRequest(ex_id, prep.scheme, prep.host, prep.port, prep.wire, true);

    var conn = Connection.init(allocator);
    defer conn.deinit();
    conn.client_fd = client_pair[0];
    conn.upstream_fd = upstream_pair[0];
    conn.prepared_request = prep;
    conn.state = .queued_for_upstream;
    conn.current_event = Event.init();
    conn.current_event.id = ex_id;

    var listener = TestListener{};
    var ring = TestRing{};

    // First step: transitions queued_for_upstream -> forwarding_to_upstream
    pipeline.processConnection(&listener, &conn, &ring, &store, null);
    try std.testing.expectEqual(@import("../net/connection.zig").ConnectionState.forwarding_to_upstream, conn.state);
    try std.testing.expect(conn.write_offset == 0);

    // Second step: writes upstream -> reading_response
    pipeline.processConnection(&listener, &conn, &ring, &store, null);
    try std.testing.expectEqual(@import("../net/connection.zig").ConnectionState.reading_response, conn.state);

    // Verify written wire bytes
    var read_buf: [256]u8 = undefined;
    const n = try std.posix.read(upstream_pair[1], &read_buf);
    try std.testing.expectEqualStrings(wire_copy, read_buf[0..n]);

    // Verify session store has updated request and modified = true
    const captured = store.get(ex_id).?;
    try std.testing.expectEqualStrings(wire_copy, captured.request_raw);
    try std.testing.expect(captured.modified);
}
