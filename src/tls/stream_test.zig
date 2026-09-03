const std = @import("std");
const engine = @import("engine.zig");
const stream = @import("stream.zig");
const ca = @import("../crypto/ca.zig");
const forge = @import("../crypto/forge.zig");
const net = @import("../net/connection.zig");

test "TlsEngine initialization and context creation" {
    const allocator = std.testing.allocator;

    try engine.TlsEngine.initGlobal();
    defer engine.TlsEngine.deinitGlobal();

    // 1. Create a Root CA and forge a leaf cert
    var random_val: u32 = undefined;
    std.crypto.random.bytes(std.mem.asBytes(&random_val));
    var dir_buf: [64]u8 = undefined;
    const test_dir = try std.fmt.bufPrint(&dir_buf, "/tmp/charon_tls_test_{x}", .{random_val});
    defer std.fs.cwd().deleteTree(test_dir) catch {};

    var root_ca = try ca.RootCa.initWithConfig(allocator, .{
        .dir_path = test_dir,
        .print_instructions = false,
    });
    defer root_ca.deinit(allocator);

    var cert_forge = forge.CertificateForge.init(allocator, &root_ca);
    defer cert_forge.deinit();

    const leaf = try cert_forge.getOrCreate("secure.local");
    const cert_pem = try leaf.toPem(allocator);
    defer allocator.free(cert_pem);

    const key_pem = try ca.encodeEcPrivateKeyPem(allocator, leaf.key_pair);
    defer allocator.free(key_pem);

    // 2. Create Server Context
    const server_ctx = try engine.TlsEngine.createServerContext(cert_pem, key_pem);
    defer engine.TlsEngine.freeContext(server_ctx);

    // 3. Create Client Context with SNI
    const client_ctx = try engine.TlsEngine.createClientContextWithVerify("secure.local", false);
    defer engine.TlsEngine.freeContext(client_ctx);
}

test "TlsStream non-blocking handshake, encrypted read and write" {
    const allocator = std.testing.allocator;

    try engine.TlsEngine.initGlobal();
    defer engine.TlsEngine.deinitGlobal();

    // 1. Setup Root CA and forged leaf cert
    var random_val: u32 = undefined;
    std.crypto.random.bytes(std.mem.asBytes(&random_val));
    var dir_buf: [64]u8 = undefined;
    const test_dir = try std.fmt.bufPrint(&dir_buf, "/tmp/charon_tls_stream_{x}", .{random_val});
    defer std.fs.cwd().deleteTree(test_dir) catch {};

    var root_ca = try ca.RootCa.initWithConfig(allocator, .{
        .dir_path = test_dir,
        .print_instructions = false,
    });
    defer root_ca.deinit(allocator);

    var cert_forge = forge.CertificateForge.init(allocator, &root_ca);
    defer cert_forge.deinit();

    const leaf = try cert_forge.getOrCreate("stream.local");
    const cert_pem = try leaf.toPem(allocator);
    defer allocator.free(cert_pem);

    const key_pem = try ca.encodeEcPrivateKeyPem(allocator, leaf.key_pair);
    defer allocator.free(key_pem);

    const server_ctx = try engine.TlsEngine.createServerContext(cert_pem, key_pem);
    defer engine.TlsEngine.freeContext(server_ctx);

    const client_ctx = try engine.TlsEngine.createClientContextWithVerify("stream.local", false);
    defer engine.TlsEngine.freeContext(client_ctx);

    // 2. Create non-blocking socketpair
    var sv: [2]std.posix.fd_t = undefined;
    if (std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM | std.posix.SOCK.NONBLOCK, 0, &sv) != 0) {
        return error.Unexpected;
    }
    defer {
        std.posix.close(sv[0]);
        std.posix.close(sv[1]);
    }

    // 3. Step handshakes until both complete
    var server_done = false;
    var client_done = false;
    var iterations: usize = 0;

    while ((!server_done or !client_done) and iterations < 100) : (iterations += 1) {
        if (!client_done) {
            client_done = try engine.TlsEngine.doHandshake(client_ctx, sv[0]);
        }
        if (!server_done) {
            server_done = try engine.TlsEngine.doHandshake(server_ctx, sv[1]);
        }
    }

    try std.testing.expect(server_done);
    try std.testing.expect(client_done);

    // 4. Wrap in TlsStream
    const client_stream = stream.TlsStream{ .ctx = client_ctx, .fd = sv[0] };
    const server_stream = stream.TlsStream{ .ctx = server_ctx, .fd = sv[1] };

    // 5. Client writes plaintext HTTP request
    const request_data = "GET /index.html HTTP/1.1\r\nHost: stream.local\r\n\r\n";
    const written = try client_stream.write(request_data);
    try std.testing.expectEqual(request_data.len, written);

    // 6. Server reads decrypted request
    var read_buf: [256]u8 = undefined;
    const n_read = try server_stream.read(&read_buf);
    try std.testing.expectEqualStrings(request_data, read_buf[0..n_read]);

    // 7. Verify non-blocking ReadWouldBlock when no data is queued
    try std.testing.expectError(error.ReadWouldBlock, server_stream.read(&read_buf));

    // 8. Server sends response
    const response_data = "HTTP/1.1 200 OK\r\nContent-Length: 13\r\n\r\nHello, Charon";
    const resp_written = try server_stream.write(response_data);
    try std.testing.expectEqual(response_data.len, resp_written);

    // 9. Client reads decrypted response
    const resp_read = try client_stream.read(&read_buf);
    try std.testing.expectEqualStrings(response_data, read_buf[0..resp_read]);
}

test "Connection struct tracks TLS fields and frees contexts on reset" {
    const allocator = std.testing.allocator;

    try engine.TlsEngine.initGlobal();
    defer engine.TlsEngine.deinitGlobal();

    var conn = net.Connection.init(allocator);
    defer conn.deinit();

    try std.testing.expect(!conn.is_tls);
    try std.testing.expect(conn.tls_client_ctx == null);
    try std.testing.expect(conn.tls_upstream_ctx == null);

    // Allocate dummy context for connection
    const client_ctx = try engine.TlsEngine.createClientContext("example.com");
    conn.is_tls = true;
    conn.tls_client_ctx = client_ctx;
    conn.state = .tls_handshake_client;

    conn.reset();

    try std.testing.expect(!conn.is_tls);
    try std.testing.expect(conn.tls_client_ctx == null);
    try std.testing.expectEqual(net.ConnectionState.idle, conn.state);
}
