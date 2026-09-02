const std = @import("std");

pub const SniError = error{
    IncompleteMessage,
    NotHandshake,
    NotClientHello,
    InvalidFormat,
    ExtensionNotFound,
};

inline fn readU16(bytes: []const u8) u16 {
    return (@as(u16, bytes[0]) << 8) | @as(u16, bytes[1]);
}

/// Zero-copy extraction of the SNI hostname from a TLS ClientHello.
/// Returns the hostname slice directly from the provided buffer, or an error.
pub fn extractSni(buffer: []const u8) SniError![]const u8 {
    // 1. TLS Record Header (5 bytes)
    if (buffer.len < 5) {
        return error.IncompleteMessage;
    }

    // Content Type 0x16 = Handshake
    if (buffer[0] != 0x16) {
        return error.NotHandshake;
    }

    // Record Length (buffer[3..5], 16-bit big endian)
    const record_length = readU16(buffer[3..5]);
    if (buffer.len < 5 + record_length) {
        return error.IncompleteMessage;
    }

    const record_data = buffer[5 .. 5 + record_length];

    // 2. Handshake Header (4 bytes)
    if (record_data.len < 4) {
        return error.IncompleteMessage;
    }

    // Handshake Type 0x01 = ClientHello
    if (record_data[0] != 0x01) {
        return error.NotClientHello;
    }

    // Handshake Length (3 bytes big endian)
    const handshake_length: usize = (@as(usize, record_data[1]) << 16) |
        (@as(usize, record_data[2]) << 8) |
        @as(usize, record_data[3]);

    if (record_data.len < 4 + handshake_length) {
        return error.IncompleteMessage;
    }

    const handshake_data = record_data[4 .. 4 + handshake_length];

    // 3. Skip ClientHello Fixed Fields
    // Client Version: 2 bytes (protocol_version)
    // Client Random: 32 bytes
    if (handshake_data.len < 2 + 32 + 1) {
        return error.InvalidFormat;
    }

    var offset: usize = 2 + 32;

    // 4. Skip Variable Length Fields
    // Session ID (1-byte length prefix)
    const session_id_len = handshake_data[offset];
    offset += 1;
    if (offset + session_id_len > handshake_data.len) {
        return error.InvalidFormat;
    }
    offset += session_id_len;

    // Cipher Suites (2-byte length prefix)
    if (offset + 2 > handshake_data.len) {
        return error.InvalidFormat;
    }
    const cipher_suites_len = readU16(handshake_data[offset .. offset + 2]);
    offset += 2;
    if (offset + cipher_suites_len > handshake_data.len) {
        return error.InvalidFormat;
    }
    offset += cipher_suites_len;

    // Compression Methods (1-byte length prefix)
    if (offset + 1 > handshake_data.len) {
        return error.InvalidFormat;
    }
    const comp_methods_len = handshake_data[offset];
    offset += 1;
    if (offset + comp_methods_len > handshake_data.len) {
        return error.InvalidFormat;
    }
    offset += comp_methods_len;

    // 5. Parse Extensions Length
    if (offset == handshake_data.len) {
        return error.ExtensionNotFound; // ClientHello contains no extensions
    }

    if (offset + 2 > handshake_data.len) {
        return error.InvalidFormat;
    }
    const extensions_len = readU16(handshake_data[offset .. offset + 2]);
    offset += 2;

    const ext_end = offset + extensions_len;
    if (ext_end > handshake_data.len) {
        return error.InvalidFormat;
    }

    // 6. Iterate Extensions
    while (offset + 4 <= ext_end) {
        const ext_type = readU16(handshake_data[offset .. offset + 2]);
        const ext_len = readU16(handshake_data[offset + 2 .. offset + 4]);
        const ext_data_offset = offset + 4;
        const next_offset = ext_data_offset + ext_len;

        if (next_offset > ext_end) {
            return error.InvalidFormat;
        }

        if (ext_type == 0x0000) { // server_name extension (RFC 6066)
            // 7. Parse SNI Extension Data
            const ext_data = handshake_data[ext_data_offset..next_offset];
            if (ext_data.len < 2) {
                return error.InvalidFormat;
            }

            const list_len = readU16(ext_data[0..2]);
            var list_offset: usize = 2;
            const list_end = list_offset + list_len;

            if (list_end > ext_data.len) {
                return error.InvalidFormat;
            }

            while (list_offset + 3 <= list_end) {
                const name_type = ext_data[list_offset];
                const name_len = readU16(ext_data[list_offset + 1 .. list_offset + 3]);
                const name_start = list_offset + 3;
                const name_end = name_start + name_len;

                if (name_end > list_end) {
                    return error.InvalidFormat;
                }

                if (name_type == 0x00) { // host_name
                    return ext_data[name_start..name_end];
                }

                list_offset = name_end;
            }

            return error.ExtensionNotFound;
        }

        offset = next_offset;
    }

    return error.ExtensionNotFound;
}

test "Extract SNI from valid ClientHello" {
    // A minimal synthetic ClientHello with SNI "example"
    const client_hello = &[_]u8{
        0x16, 0x03, 0x01, 0x00, 0x3f, // Record header (len 63)
        0x01, 0x00, 0x00, 0x3b, // Handshake header (ClientHello, len 59)
        0x03, 0x03, // Version TLS 1.2
        0,    0,    0,    0,    0,    0,    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, // Random 32 bytes
        0x00, // Session ID len 0
        0x00, 0x02, 0x13, 0x01, // Cipher Suites (length 2, 1 suite)
        0x01, 0x00, // Compression (length 1, 1 method)
        0x00, 0x10, // Extensions length (16 bytes)
        0x00, 0x00, 0x00, 0x0c, // Extension: SNI (type 0, length 12)
        0x00, 0x0a, 0x00, 0x00, 0x07, // SNI List len 10, Type 0, Name len 7
        'e',  'x',  'a',  'm',  'p',  'l',  'e', // "example"
    };

    const host = try extractSni(client_hello);
    try std.testing.expectEqualStrings("example", host);
}

test "Incomplete ClientHello" {
    const partial = &[_]u8{ 0x16, 0x03, 0x01, 0x00, 0x3d, 0x01 };
    try std.testing.expectError(error.IncompleteMessage, extractSni(partial));
}
