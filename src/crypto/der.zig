const std = @import("std");

/// Common ASN.1 Tags (ITU-T X.680 / X.690)
pub const Tag = enum(u8) {
    boolean = 0x01,
    integer = 0x02,
    bit_string = 0x03,
    octet_string = 0x04,
    null_val = 0x05,
    oid = 0x06,
    utf8_string = 0x0C,
    printable_string = 0x13,
    ia5_string = 0x16,
    utc_time = 0x17,
    generalized_time = 0x18,
    sequence = 0x30,
    set = 0x31,
    _,

    pub fn contextSpecific(tag_num: u5, constructed: bool) u8 {
        const class_context: u8 = 0x80;
        const constructed_flag: u8 = if (constructed) 0x20 else 0x00;
        return class_context | constructed_flag | @as(u8, tag_num);
    }
};

/// Standard cryptographic and X.509 Object Identifiers (OIDs) in DER encoded form
pub const oids = struct {
    /// 1.2.840.10045.4.3.2 - ecdsa-with-SHA256
    pub const ecdsa_with_sha256 = [_]u8{ 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x04, 0x03, 0x02 };
    /// 1.2.840.10045.2.1 - id-ecPublicKey
    pub const id_ec_public_key = [_]u8{ 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x02, 0x01 };
    /// 1.2.840.10045.3.1.7 - prime256v1 / secp256r1
    pub const prime256v1 = [_]u8{ 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x03, 0x01, 0x07 };
    /// 2.5.4.3 - id-at-commonName
    pub const common_name = [_]u8{ 0x55, 0x04, 0x03 };
    /// 2.5.29.19 - id-ce-basicConstraints
    pub const basic_constraints = [_]u8{ 0x55, 0x1D, 0x13 };
    /// 2.5.29.15 - id-ce-keyUsage
    pub const key_usage = [_]u8{ 0x55, 0x1D, 0x0F };
    /// 2.5.29.14 - id-ce-subjectKeyIdentifier
    pub const subject_key_identifier = [_]u8{ 0x55, 0x1D, 0x0E };
    /// 2.5.29.35 - id-ce-authorityKeyIdentifier
    pub const authority_key_identifier = [_]u8{ 0x55, 0x1D, 0x23 };
    /// 2.5.29.17 - id-ce-subjectAltName
    pub const subject_alt_name = [_]u8{ 0x55, 0x1D, 0x11 };
    /// 2.5.29.37 - id-ce-extKeyUsage
    pub const ext_key_usage = [_]u8{ 0x55, 0x1D, 0x25 };
    /// 1.3.6.1.5.5.7.3.1 - id-kp-serverAuth (TLS Web Server Authentication)
    pub const server_auth = [_]u8{ 0x2B, 0x06, 0x01, 0x05, 0x05, 0x07, 0x03, 0x01 };
};

/// ASN.1 DER (Distinguished Encoding Rules) Builder
pub const DerBuilder = struct {
    allocator: std.mem.Allocator,
    buffer: std.ArrayList(u8),

    pub fn init(allocator: std.mem.Allocator) DerBuilder {
        return .{
            .allocator = allocator,
            .buffer = std.ArrayList(u8).init(allocator),
        };
    }

    pub fn deinit(self: *DerBuilder) void {
        self.buffer.deinit();
    }

    pub fn getSlice(self: *const DerBuilder) []const u8 {
        return self.buffer.items;
    }

    /// Appends raw bytes directly to the buffer.
    pub fn append(self: *DerBuilder, bytes: []const u8) !void {
        try self.buffer.appendSlice(bytes);
    }

    /// Encodes an ASN.1 DER length field per ITU-T X.690 §8.1.3:
    /// - Short form for length < 128: 1 octet (0xxxxxxx)
    /// - Long form for length >= 128: 1 initial octet (1xxxxxxx where x is byte count) + big-endian octets
    pub fn encodeLength(self: *DerBuilder, len: usize) !void {
        if (len < 128) {
            try self.buffer.append(@intCast(len));
        } else {
            var temp: [8]u8 = undefined;
            var i: usize = 0;
            var l = len;
            while (l > 0) {
                temp[i] = @intCast(l & 0xFF);
                l >>= 8;
                i += 1;
            }
            try self.buffer.append(@as(u8, 0x80) | @as(u8, @intCast(i)));
            var j = i;
            while (j > 0) {
                j -= 1;
                try self.buffer.append(temp[j]);
            }
        }
    }

    /// Appends a tag byte and encodes the content length.
    pub fn appendTagAndLength(self: *DerBuilder, tag: u8, len: usize) !void {
        try self.buffer.append(tag);
        try self.encodeLength(len);
    }

    /// Appends a complete TLV (Tag-Length-Value) element.
    pub fn appendElement(self: *DerBuilder, tag: u8, content: []const u8) !void {
        try self.appendTagAndLength(tag, content.len);
        try self.append(content);
    }

    /// Wraps the current buffer in a SEQUENCE tag (0x30) and returns a new DerBuilder.
    pub fn intoSequence(self: *DerBuilder) !DerBuilder {
        var parent = DerBuilder.init(self.allocator);
        errdefer parent.deinit();
        try parent.buffer.append(@intFromEnum(Tag.sequence));
        try parent.encodeLength(self.buffer.items.len);
        try parent.append(self.buffer.items);
        return parent;
    }

    /// Appends a SEQUENCE containing the given content.
    pub fn appendSequence(self: *DerBuilder, content: []const u8) !void {
        try self.appendElement(@intFromEnum(Tag.sequence), content);
    }

    /// Appends a SET containing the given content.
    pub fn appendSet(self: *DerBuilder, content: []const u8) !void {
        try self.appendElement(@intFromEnum(Tag.set), content);
    }

    /// Appends a context-specific constructed element `[tag_num] EXPLICIT`.
    pub fn appendContextSpecific(self: *DerBuilder, tag_num: u5, content: []const u8) !void {
        const tag = Tag.contextSpecific(tag_num, true);
        try self.appendElement(tag, content);
    }

    /// Appends an ASN.1 INTEGER from a byte slice (big-endian).
    /// In DER, integers are two's complement and must be minimally encoded.
    /// If the MSB of the first byte is set (>= 0x80), a leading 0x00 is prepended.
    pub fn appendInteger(self: *DerBuilder, bytes: []const u8) !void {
        // Strip redundant leading zeros
        var start: usize = 0;
        while (start + 1 < bytes.len and bytes[start] == 0 and (bytes[start + 1] & 0x80) == 0) {
            start += 1;
        }
        const trimmed = if (bytes.len == 0) &[_]u8{0} else bytes[start..];

        const needs_leading_zero = (trimmed[0] & 0x80) != 0;
        const total_len = trimmed.len + (if (needs_leading_zero) @as(usize, 1) else 0);

        try self.appendTagAndLength(@intFromEnum(Tag.integer), total_len);
        if (needs_leading_zero) {
            try self.buffer.append(0x00);
        }
        try self.append(trimmed);
    }

    /// Appends an ASN.1 INTEGER from an unsigned 64-bit integer.
    pub fn appendIntegerU64(self: *DerBuilder, val: u64) !void {
        var buf: [9]u8 = undefined;
        var len: usize = 0;
        var v = val;
        var temp: [8]u8 = undefined;
        var n: usize = 0;

        if (v == 0) {
            buf[0] = 0;
            len = 1;
        } else {
            while (v > 0) {
                temp[n] = @intCast(v & 0xFF);
                v >>= 8;
                n += 1;
            }
            if ((temp[n - 1] & 0x80) != 0) {
                buf[len] = 0;
                len += 1;
            }
            while (n > 0) {
                n -= 1;
                buf[len] = temp[n];
                len += 1;
            }
        }

        try self.appendTagAndLength(@intFromEnum(Tag.integer), len);
        try self.append(buf[0..len]);
    }

    /// Appends a BOOLEAN (tag 0x01, len 1, 0xFF for true, 0x00 for false).
    pub fn appendBoolean(self: *DerBuilder, val: bool) !void {
        try self.appendElement(@intFromEnum(Tag.boolean), if (val) &[_]u8{0xFF} else &[_]u8{0x00});
    }

    /// Appends a NULL element (tag 0x05, len 0).
    pub fn appendNull(self: *DerBuilder) !void {
        try self.appendTagAndLength(@intFromEnum(Tag.null_val), 0);
    }

    /// Appends an OBJECT IDENTIFIER.
    pub fn appendOid(self: *DerBuilder, oid_bytes: []const u8) !void {
        try self.appendElement(@intFromEnum(Tag.oid), oid_bytes);
    }

    /// Appends a BIT STRING with the given unused bits count (usually 0).
    pub fn appendBitString(self: *DerBuilder, bytes: []const u8, unused_bits: u8) !void {
        try self.appendTagAndLength(@intFromEnum(Tag.bit_string), 1 + bytes.len);
        try self.buffer.append(unused_bits);
        try self.append(bytes);
    }

    /// Appends an OCTET STRING.
    pub fn appendOctetString(self: *DerBuilder, bytes: []const u8) !void {
        try self.appendElement(@intFromEnum(Tag.octet_string), bytes);
    }

    /// Appends a UTF8String.
    pub fn appendUtf8String(self: *DerBuilder, str: []const u8) !void {
        try self.appendElement(@intFromEnum(Tag.utf8_string), str);
    }

    /// Appends a PrintableString.
    pub fn appendPrintableString(self: *DerBuilder, str: []const u8) !void {
        try self.appendElement(@intFromEnum(Tag.printable_string), str);
    }

    /// Appends an IA5String.
    pub fn appendIa5String(self: *DerBuilder, str: []const u8) !void {
        try self.appendElement(@intFromEnum(Tag.ia5_string), str);
    }

    /// Appends a UTCTime (tag 0x17, e.g. "260902210000Z").
    pub fn appendUtcTime(self: *DerBuilder, time_str: []const u8) !void {
        try self.appendElement(@intFromEnum(Tag.utc_time), time_str);
    }

    /// Appends a GeneralizedTime (tag 0x18, e.g. "20260902210000Z").
    pub fn appendGeneralizedTime(self: *DerBuilder, time_str: []const u8) !void {
        try self.appendElement(@intFromEnum(Tag.generalized_time), time_str);
    }
};

/// Formats UTC epoch seconds as RFC 5280 UTCTime string: "YYMMDDHHMMSSZ" (13 bytes)
pub fn formatUtcTime(secs: u64, buf: *[13]u8) []const u8 {
    const epoch_secs = std.time.epoch.EpochSeconds{ .secs = secs };
    const epoch_day = epoch_secs.getEpochDay();
    const year_day = epoch_day.calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    const day_secs = epoch_secs.getDaySeconds();

    const year_2digits: u8 = @intCast(year_day.year % 100);
    const month: u8 = month_day.month.numeric();
    const day: u8 = month_day.day_index + 1;
    const hours = day_secs.getHoursIntoDay();
    const minutes = day_secs.getMinutesIntoHour();
    const seconds = day_secs.getSecondsIntoMinute();

    _ = std.fmt.bufPrint(buf, "{d:0>2}{d:0>2}{d:0>2}{d:0>2}{d:0>2}{d:0>2}Z", .{
        year_2digits,
        month,
        day,
        hours,
        minutes,
        seconds,
    }) catch unreachable;
    return buf;
}

/// Converts binary DER bytes into standard PEM format with 64-column wrapping.
pub fn derToPem(allocator: std.mem.Allocator, der_bytes: []const u8, tag_name: []const u8) ![]u8 {
    const encoder = std.base64.standard.Encoder;
    const b64_len = encoder.calcSize(der_bytes.len);
    const b64_buf = try allocator.alloc(u8, b64_len);
    defer allocator.free(b64_buf);
    _ = encoder.encode(b64_buf, der_bytes);

    var result = std.ArrayList(u8).init(allocator);
    errdefer result.deinit();

    try result.appendSlice("-----BEGIN ");
    try result.appendSlice(tag_name);
    try result.appendSlice("-----\n");

    var i: usize = 0;
    while (i < b64_len) {
        const chunk_len = @min(64, b64_len - i);
        try result.appendSlice(b64_buf[i .. i + chunk_len]);
        try result.append('\n');
        i += chunk_len;
    }

    try result.appendSlice("-----END ");
    try result.appendSlice(tag_name);
    try result.appendSlice("-----\n");

    return result.toOwnedSlice();
}

/// Parses PEM-encoded data and extracts the decoded binary DER payload.
pub fn pemToDer(allocator: std.mem.Allocator, pem_bytes: []const u8) ![]u8 {
    const begin_marker = "-----BEGIN ";
    const begin_pos = std.mem.indexOf(u8, pem_bytes, begin_marker) orelse return error.InvalidPem;

    // Locate the end of the header line
    const header_dash_end = std.mem.indexOfPos(u8, pem_bytes, begin_pos + begin_marker.len, "-----") orelse return error.InvalidPem;
    var content_start = header_dash_end + 5;
    while (content_start < pem_bytes.len and (pem_bytes[content_start] == '\r' or pem_bytes[content_start] == '\n')) {
        content_start += 1;
    }

    const end_marker = "-----END ";
    const end_pos = std.mem.indexOfPos(u8, pem_bytes, content_start, end_marker) orelse return error.InvalidPem;
    const b64_slice = pem_bytes[content_start..end_pos];

    // Strip whitespace, newlines, and carriage returns
    var clean_b64 = std.ArrayList(u8).init(allocator);
    defer clean_b64.deinit();
    for (b64_slice) |c| {
        if (c != '\n' and c != '\r' and c != ' ' and c != '\t') {
            try clean_b64.append(c);
        }
    }

    if (clean_b64.items.len == 0) return error.InvalidPem;

    const decoder = std.base64.standard.Decoder;
    const der_len = try decoder.calcSizeForSlice(clean_b64.items);
    const der_buf = try allocator.alloc(u8, der_len);
    errdefer allocator.free(der_buf);

    try decoder.decode(der_buf, clean_b64.items);
    return der_buf;
}
