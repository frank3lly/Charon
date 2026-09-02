const std = @import("std");
const connection = @import("../net/connection.zig");
const Connection = connection.Connection;
const connect = @import("connect.zig");
const ConnectHandler = connect.ConnectHandler;
const ca = @import("../crypto/ca.zig");
const forge = @import("../crypto/forge.zig");
const tls = @import("../tls/mod.zig");

test "CONNECT method parsing and fallback" {
    const allocator = std.testing.allocator;

    // Create non-blocking socketpair to capture 200 response
    var sv: [2]std.posix.fd_t = undefined;
    if (std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM | std.posix.SOCK.NONBLOCK, 0, &sv) != 0) {
        return error.Unexpected;
    }
    defer std.posix.close(sv[1]);

    var conn = Connection.init(allocator);
    defer conn.deinit();

    conn.client_fd = sv[0];
    conn.state = .reading_request;

    const connect_req = "CONNECT example.com:443 HTTP/1.1\r\nHost: example.com:443\r\n\r\n";
    @memcpy(conn.buf[0..connect_req.len], connect_req);
    conn.buf_len = connect_req.len;

    try ConnectHandler.handleConnect(&conn);

    // Verify connection state and TLS flag
    try std.testing.expectEqual(connection.ConnectionState.connect_received, conn.state);
    try std.testing.expect(conn.is_tls);
    try std.testing.expectEqualStrings("example.com", conn.getTargetHost());
    try std.testing.expectEqual(@as(u16, 443), conn.target_port);

    // Verify 200 Connection Established response received on client end
    var resp_buf: [256]u8 = undefined;
    const n = try std.posix.read(sv[1], &resp_buf);
    try std.testing.expect(n > 0);
    try std.testing.expect(std.mem.indexOf(u8, resp_buf[0..n], "200 Connection Established") != null);
}

test "CONNECT target parsing with custom and default ports" {
    const allocator = std.testing.allocator;

    var sv: [2]std.posix.fd_t = undefined;
    if (std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM | std.posix.SOCK.NONBLOCK, 0, &sv) != 0) {
        return error.Unexpected;
    }
    defer std.posix.close(sv[1]);

    var conn = Connection.init(allocator);
    defer conn.deinit();
    conn.client_fd = sv[0];

    // 1. Custom port
    try ConnectHandler.handleConnectWithTarget(&conn, "api.internal.net:8443");
    try std.testing.expectEqualStrings("api.internal.net", conn.getTargetHost());
    try std.testing.expectEqual(@as(u16, 8443), conn.target_port);

    // 2. Default port (no colon)
    try ConnectHandler.handleConnectWithTarget(&conn, "plainhost.org");
    try std.testing.expectEqualStrings("plainhost.org", conn.getTargetHost());
    try std.testing.expectEqual(@as(u16, 443), conn.target_port);
}

test "CONNECT buffer shifts pipelined ClientHello bytes" {
    const allocator = std.testing.allocator;

    var sv: [2]std.posix.fd_t = undefined;
    if (std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM | std.posix.SOCK.NONBLOCK, 0, &sv) != 0) {
        return error.Unexpected;
    }
    defer std.posix.close(sv[1]);

    var conn = Connection.init(allocator);
    defer conn.deinit();
    conn.client_fd = sv[0];

    // Simulate 50 bytes of CONNECT request and 10 bytes of pipelined ClientHello
    conn.buf_len = 60;
    conn.buf_consumed = 50;
    @memset(conn.buf[50..60], 0x16); // TLS record bytes

    try ConnectHandler.handleConnectWithTarget(&conn, "example.com:443");

    // After handleConnect, the 10 remaining bytes should be at the front of conn.buf
    try std.testing.expectEqual(@as(usize, 10), conn.buf_len);
    try std.testing.expectEqual(@as(usize, 0), conn.buf_consumed);
    try std.testing.expectEqual(@as(u8, 0x16), conn.buf[0]);
    try std.testing.expectEqual(@as(u8, 0x16), conn.buf[9]);
}

test "End-to-end CONNECT to TLS intercept setup" {
    const allocator = std.testing.allocator;

    try tls.TlsEngine.initGlobal();
    defer tls.TlsEngine.deinitGlobal();

    // 1. Setup Root CA and Forge
    var random_val: u32 = undefined;
    std.crypto.random.bytes(std.mem.asBytes(&random_val));
    var dir_buf: [64]u8 = undefined;
    const test_dir = try std.fmt.bufPrint(&dir_buf, "/tmp/charon_connect_test_{x}", .{random_val});
    defer std.fs.cwd().deleteTree(test_dir) catch {};

    var root_ca = try ca.RootCa.initWithConfig(allocator, .{
        .dir_path = test_dir,
        .print_instructions = false,
    });
    defer root_ca.deinit(allocator);

    var cert_forge = forge.CertificateForge.init(allocator, &root_ca);
    defer cert_forge.deinit();

    ConnectHandler.init(&cert_forge);

    // 2. Setup client socket
    var sv: [2]std.posix.fd_t = undefined;
    if (std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM | std.posix.SOCK.NONBLOCK, 0, &sv) != 0) {
        return error.Unexpected;
    }
    defer std.posix.close(sv[1]);

    var conn = Connection.init(allocator);
    defer conn.deinit();
    conn.client_fd = sv[0];

    // 3. Handle CONNECT
    try ConnectHandler.handleConnectWithTarget(&conn, "intercept.local:443");
    try std.testing.expectEqual(connection.ConnectionState.connect_received, conn.state);

    // 4. Place synthetic ClientHello with SNI "intercept.local" in conn.buf
    // A minimal synthetic ClientHello
    const sni_name = "intercept.local";
    var ch_buf: [128]u8 = undefined;
    var fbs = std.io.fixedBufferStream(&ch_buf);
    const writer = fbs.writer();

    try writer.writeAll(&[_]u8{ 0x16, 0x03, 0x01, 0x00, 0x00 }); // Record
    try writer.writeAll(&[_]u8{ 0x01, 0x00, 0x00, 0x00 }); // Handshake
    try writer.writeAll(&[_]u8{ 0x03, 0x03 }); // Version
    try writer.writeByteNTimes(0, 32); // Random
    try writer.writeByte(0x00); // Session ID
    try writer.writeAll(&[_]u8{ 0x00, 0x02, 0x13, 0x01 }); // Ciphers
    try writer.writeAll(&[_]u8{ 0x01, 0x00 }); // Compression

    const ext_len_pos = fbs.pos;
    try writer.writeAll(&[_]u8{ 0x00, 0x00 }); // Ext len

    const sni_name_len: u16 = @intCast(sni_name.len);
    const sni_list_len: u16 = sni_name_len + 3;
    const sni_ext_len: u16 = sni_list_len + 2;

    try writer.writeInt(u16, 0x0000, .big); // SNI
    try writer.writeInt(u16, sni_ext_len, .big);
    try writer.writeInt(u16, sni_list_len, .big);
    try writer.writeByte(0x00);
    try writer.writeInt(u16, sni_name_len, .big);
    try writer.writeAll(sni_name);

    const total_len = fbs.pos;
    const record_len: u16 = @intCast(total_len - 5);
    const handshake_len: u32 = @intCast(total_len - 9);
    const ext_len: u16 = @intCast(total_len - ext_len_pos - 2);

    ch_buf[3] = @intCast((record_len >> 8) & 0xFF);
    ch_buf[4] = @intCast(record_len & 0xFF);
    ch_buf[6] = @intCast((handshake_len >> 16) & 0xFF);
    ch_buf[7] = @intCast((handshake_len >> 8) & 0xFF);
    ch_buf[8] = @intCast(handshake_len & 0xFF);
    ch_buf[ext_len_pos] = @intCast((ext_len >> 8) & 0xFF);
    ch_buf[ext_len_pos + 1] = @intCast(ext_len & 0xFF);

    @memcpy(conn.buf[0..total_len], ch_buf[0..total_len]);
    conn.buf_len = total_len;

    // 5. Try init server TLS
    const initialized = try ConnectHandler.tryInitServerTls(&conn, allocator);
    try std.testing.expect(initialized);
    try std.testing.expectEqual(connection.ConnectionState.tls_handshake_client, conn.state);
    try std.testing.expect(conn.tls_client_ctx != null);
}
