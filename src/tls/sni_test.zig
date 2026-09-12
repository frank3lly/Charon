const std = @import("std");
const sni = @import("sni.zig");

test "extractSni with multiple extensions where SNI is not first" {
    // Construct a ClientHello where first extension is ALPN (0x0010), second is SNI (0x0000)
    var buf: [256]u8 = undefined;
    var fbs = std.io.fixedBufferStream(&buf);
    const writer = fbs.writer();

    // 1. Record Header: tag 0x16, version 0x0303, len to be patched
    try writer.writeAll(&[_]u8{ 0x16, 0x03, 0x03, 0x00, 0x00 });

    // 2. Handshake Header: tag 0x01 (ClientHello), len 3 bytes to be patched
    try writer.writeAll(&[_]u8{ 0x01, 0x00, 0x00, 0x00 });

    // 3. Client Version (2 bytes) + Random (32 bytes)
    try writer.writeAll(&[_]u8{ 0x03, 0x03 });
    try writer.writeByteNTimes(0xAA, 32);

    // 4. Session ID: len 0
    try writer.writeByte(0x00);

    // 5. Cipher Suites: len 2, one suite
    try writer.writeAll(&[_]u8{ 0x00, 0x02, 0xC0, 0x2F });

    // 6. Compression Methods: len 1, null compression
    try writer.writeAll(&[_]u8{ 0x01, 0x00 });

    // 7. Extensions: total length placeholder
    const ext_len_pos = fbs.pos;
    try writer.writeAll(&[_]u8{ 0x00, 0x00 });

    // Extension 1: ALPN (type 0x0010, length 8)
    try writer.writeAll(&[_]u8{ 0x00, 0x10, 0x00, 0x08, 0x00, 0x06, 0x02, 'h', '2', 0x02, 'h', '1' });

    // Extension 2: SNI (type 0x0000)
    const hostname = "charon.proxy.local";
    const sni_name_len: u16 = @intCast(hostname.len);
    const sni_list_len: u16 = sni_name_len + 3;
    const sni_ext_len: u16 = sni_list_len + 2;

    try writer.writeInt(u16, 0x0000, .big); // Type: server_name
    try writer.writeInt(u16, sni_ext_len, .big);
    try writer.writeInt(u16, sni_list_len, .big);
    try writer.writeByte(0x00); // HostName type
    try writer.writeInt(u16, sni_name_len, .big);
    try writer.writeAll(hostname);

    const total_len = fbs.pos;
    const record_len: u16 = @intCast(total_len - 5);
    const handshake_len: u32 = @intCast(total_len - 9);
    const ext_len: u16 = @intCast(total_len - ext_len_pos - 2);

    // Patch lengths
    buf[3] = @intCast((record_len >> 8) & 0xFF);
    buf[4] = @intCast(record_len & 0xFF);
    buf[6] = @intCast((handshake_len >> 16) & 0xFF);
    buf[7] = @intCast((handshake_len >> 8) & 0xFF);
    buf[8] = @intCast(handshake_len & 0xFF);
    buf[ext_len_pos] = @intCast((ext_len >> 8) & 0xFF);
    buf[ext_len_pos + 1] = @intCast(ext_len & 0xFF);

    const extracted = try sni.extractSni(buf[0..total_len]);
    try std.testing.expectEqualStrings(hostname, extracted);
}

test "extractSni error on non-handshake data" {
    // HTTP GET request instead of TLS record
    const http_data = "GET /index.html HTTP/1.1\r\nHost: example.com\r\n\r\n";
    try std.testing.expectError(error.NotHandshake, sni.extractSni(http_data));
}

test "extractSni error on non-ClientHello handshake" {
    // Record header (0x16) but Handshake Type is 0x02 (ServerHello)
    const server_hello = &[_]u8{
        0x16, 0x03, 0x03, 0x00, 0x10,
        0x02, 0x00, 0x00, 0x0c, 0x03,
        0x03, 0,    0,    0,    0,
        0,    0,    0,    0,    0,
        0,
    };
    try std.testing.expectError(error.NotClientHello, sni.extractSni(server_hello));
}

test "extractSni error when no extensions present" {
    // ClientHello ending immediately after compression methods
    const client_hello_no_ext = &[_]u8{
        0x16, 0x03, 0x03, 0x00, 0x2d, // Record len 45
        0x01, 0x00, 0x00, 0x29, // Handshake len 41
        0x03, 0x03, // Version
        0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, // Random
        0x00, // Session ID len
        0x00, 0x02, 0x13, 0x01, // Cipher Suites
        0x01, 0x00, // Compression
    };
    try std.testing.expectError(error.ExtensionNotFound, sni.extractSni(client_hello_no_ext));
}

test "extractSni error when other extensions present but not SNI" {
    // ClientHello with only supported_versions (0x002b) extension
    const client_hello_other_ext = &[_]u8{
        0x16, 0x03, 0x03, 0x00, 0x35, // Record len 53
        0x01, 0x00, 0x00, 0x31, // Handshake len 49
        0x03, 0x03, // Version
        0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, // Random
        0x00, // Session ID len
        0x00, 0x02, 0x13, 0x01, // Cipher Suites
        0x01, 0x00, // Compression
        0x00, 0x06, // Extensions length = 6
        0x00, 0x2b, 0x00, 0x02, 0x03, 0x04, // supported_versions: len 2, value 0x0304
    };
    try std.testing.expectError(error.ExtensionNotFound, sni.extractSni(client_hello_other_ext));
}

test "extractSni error on truncated or corrupted buffers" {
    // Less than record header
    try std.testing.expectError(error.IncompleteMessage, sni.extractSni(&[_]u8{ 0x16, 0x03 }));

    // Record header claiming 100 bytes but only 10 provided
    const short_record = &[_]u8{ 0x16, 0x03, 0x03, 0x00, 0x64, 0x01, 0x00, 0x00, 0x20, 0x03 };
    try std.testing.expectError(error.IncompleteMessage, sni.extractSni(short_record));

    // Corrupted cipher suites length going beyond handshake length
    const corrupt_suites = &[_]u8{
        0x16, 0x03, 0x03, 0x00, 0x29, // Record len 41 (buffer len 46)
        0x01, 0x00, 0x00, 0x25, // Handshake len 37
        0x03, 0x03, 0,    0,
        0,    0,    0,    0,
        0,    0,    0,    0,
        0,    0,    0,    0,
        0,    0,    0,    0,
        0,    0,    0,    0,
        0,    0,    0,    0,
        0,    0,    0,    0,
        0,    0,
        0x00, // Session ID
        0xFF, 0xFF, // Bogus 65535 bytes cipher suite length
    };
    try std.testing.expectError(error.InvalidFormat, sni.extractSni(corrupt_suites));
}
