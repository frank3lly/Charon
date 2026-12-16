const std = @import("std");
const listener_mod = @import("listener.zig");
const connection_mod = @import("connection.zig");

const TcpListener = listener_mod.TcpListener;
const ListenerConfig = listener_mod.ListenerConfig;
const Connection = connection_mod.Connection;
const ConnectionState = connection_mod.ConnectionState;

test "Test 1: Listener Socket Binding & Non-Blocking State" {
    const allocator = std.testing.allocator;

    var listener = try TcpListener.init(allocator, .{
        .bind_address = "127.0.0.1",
        .port = 0,
        .max_connections = 16,
    });
    defer listener.deinit();

    try std.testing.expectEqual(false, listener.running);
    try std.testing.expect(listener.event_loop != null);
    try std.testing.expectEqual(@as(i32, -1), listener.listen_fd);

    try listener.start();
    try std.testing.expectEqual(true, listener.running);
    try std.testing.expect(listener.listen_fd >= 0);
    try std.testing.expect(listener.event_loop != null);

    const port = try listener.getPort();
    try std.testing.expect(port > 0);
}

test "Test 2: Epoll Accept & Read Flow" {
    const allocator = std.testing.allocator;

    var listener = try TcpListener.init(allocator, .{
        .bind_address = "127.0.0.1",
        .port = 0,
        .max_connections = 16,
    });
    defer listener.deinit();

    try listener.start();
    const addr = try listener.getListenAddress();

    var client = try std.net.tcpConnectToAddress(addr);

    // Send PING\r\n
    _ = try client.write("PING\r\n");

    // Tick to accept and read data
    var ticks: usize = 0;
    while (ticks < 10) : (ticks += 1) {
        _ = try listener.tick(20);
        if (listener.activeConnectionCount() > 0) {
            var found = false;
            for (listener.connections) |*conn| {
                if (conn.state != .idle and conn.buf_len == 6) {
                    try std.testing.expect(conn.client_fd >= 0);
                    try std.testing.expectEqualStrings("PING\r\n", conn.buf[0..6]);
                    var consumed: [6]u8 = undefined;
                    _ = try std.posix.read(conn.client_fd, &consumed);
                    try std.testing.expectEqualStrings("PING\r\n", &consumed);
                    found = true;
                    break;
                }
            }
            if (found) break;
        }
    }

    try std.testing.expectEqual(@as(usize, 1), listener.activeConnectionCount());

    // Close client and tick to verify cleanup to .idle
    client.close();
    // Allow peer close event to be received. The budget is generous because
    // the suite runs many tests in parallel and the kernel can take longer
    // than 200 ms to deliver the hangup under load (Stage 500 flake fix).
    ticks = 0;
    while (ticks < 100) : (ticks += 1) {
        _ = try listener.tick(20);
        if (listener.activeConnectionCount() == 0) break;
    }

    try std.testing.expectEqual(@as(usize, 0), listener.activeConnectionCount());
    for (listener.connections) |*conn| {
        try std.testing.expectEqual(ConnectionState.idle, conn.state);
    }
}

test "Test 3: Max Connection Limit" {
    const allocator = std.testing.allocator;

    var listener = try TcpListener.init(allocator, .{
        .bind_address = "127.0.0.1",
        .port = 0,
        .max_connections = 2,
    });
    defer listener.deinit();

    try listener.start();
    const addr = try listener.getListenAddress();

    var client1 = try std.net.tcpConnectToAddress(addr);
    defer client1.close();
    _ = try listener.tick(20);

    var client2 = try std.net.tcpConnectToAddress(addr);
    defer client2.close();
    _ = try listener.tick(20);

    try std.testing.expectEqual(@as(usize, 2), listener.activeConnectionCount());

    // 3rd client connection should be rejected because max_connections = 2
    var client3 = try std.net.tcpConnectToAddress(addr);
    defer client3.close();
    _ = try listener.tick(20);

    try std.testing.expectEqual(@as(usize, 2), listener.activeConnectionCount());

    // Reading on client3 should encounter closed connection (EOF or error)
    var buf: [16]u8 = undefined;
    const read_result = client3.read(&buf);
    if (read_result) |bytes_read| {
        try std.testing.expectEqual(@as(usize, 0), bytes_read);
    } else |_| {
        // Connection reset / closed is also valid
    }
}

test "Test 4: Connection Timeout Sweep" {
    const allocator = std.testing.allocator;

    var listener = try TcpListener.init(allocator, .{
        .bind_address = "127.0.0.1",
        .port = 0,
        .max_connections = 8,
        .connection_timeout_ms = 50, // 50ms timeout
    });
    defer listener.deinit();

    try listener.start();
    const addr = try listener.getListenAddress();

    var client = try std.net.tcpConnectToAddress(addr);
    defer client.close();

    _ = try listener.tick(20);
    try std.testing.expectEqual(@as(usize, 1), listener.activeConnectionCount());

    // Sleep longer than timeout
    std.time.sleep(70 * std.time.ns_per_ms);

    _ = try listener.tick(10);
    try std.testing.expectEqual(@as(usize, 0), listener.activeConnectionCount());
}

test "Test 5: Stop and Restart Listener" {
    const allocator = std.testing.allocator;

    var listener = try TcpListener.init(allocator, .{
        .bind_address = "127.0.0.1",
        .port = 0,
        .max_connections = 4,
    });
    defer listener.deinit();

    try listener.start();
    try std.testing.expect(listener.running);
    const initial_port = try listener.getPort();
    try std.testing.expect(initial_port > 0);

    listener.stop();
    try std.testing.expect(!listener.running);
    try std.testing.expectEqual(@as(i32, -1), listener.listen_fd);

    // Restart
    try listener.start();
    try std.testing.expect(listener.running);
    try std.testing.expect(listener.listen_fd >= 0);
}

test "Test 6: Multiple Concurrent Connections" {
    const allocator = std.testing.allocator;

    var listener = try TcpListener.init(allocator, .{
        .bind_address = "127.0.0.1",
        .port = 0,
        .max_connections = 8,
    });
    defer listener.deinit();

    try listener.start();
    const addr = try listener.getListenAddress();

    var client1 = try std.net.tcpConnectToAddress(addr);
    defer client1.close();
    var client2 = try std.net.tcpConnectToAddress(addr);
    defer client2.close();
    var client3 = try std.net.tcpConnectToAddress(addr);
    defer client3.close();

    _ = try client1.write("REQ1");
    _ = try client2.write("REQ2");
    _ = try client3.write("REQ3");

    var attempts: usize = 0;
    while (attempts < 100) : (attempts += 1) {
        _ = try listener.tick(20);
        if (listener.activeConnectionCount() == 3) {
            var total_bytes: usize = 0;
            for (listener.connections) |*conn| {
                if (conn.state != .idle) {
                    total_bytes += conn.buf_len;
                }
            }
            if (total_bytes == 12) break; // 4 + 4 + 4
        }
    }

    try std.testing.expectEqual(@as(usize, 3), listener.activeConnectionCount());
}

test "Test 7: Buffer Overflow returns HTTP 431" {
    const allocator = std.testing.allocator;

    var listener = try TcpListener.init(allocator, .{
        .bind_address = "127.0.0.1",
        .port = 0,
        .max_connections = 4,
    });
    defer listener.deinit();

    try listener.start();
    const addr = try listener.getListenAddress();

    var client = try std.net.tcpConnectToAddress(addr);
    defer client.close();

    _ = try listener.tick(20);
    try std.testing.expectEqual(@as(usize, 1), listener.activeConnectionCount());

    // Manually set buf_len to BUFFER_SIZE on connection to simulate full buffer
    for (listener.connections) |*conn| {
        if (conn.state != .idle) {
            conn.buf_len = Connection.BUFFER_SIZE;
        }
    }

    // Client sends more data
    _ = try client.write("MORE DATA");

    // Tick listener - should trigger 431 response and close connection
    _ = try listener.tick(20);

    var response_buf: [256]u8 = undefined;
    const n = try client.read(&response_buf);
    try std.testing.expect(n > 0);
    try std.testing.expect(std.mem.startsWith(u8, response_buf[0..n], "HTTP/1.1 431"));

    try std.testing.expectEqual(@as(usize, 0), listener.activeConnectionCount());
}
