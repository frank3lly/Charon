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
