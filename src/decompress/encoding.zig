const std = @import("std");

pub const ContentCoding = enum {
    identity,
    gzip,
    deflate,
    br,

    pub fn toUpperString(self: ContentCoding) []const u8 {
        return switch (self) {
            .identity => "IDENTITY",
            .gzip => "GZIP",
            .deflate => "DEFLATE",
            .br => "BR",
        };
    }
};

pub const ParseEncodingError = error{
    InvalidContentEncoding,
    UnsupportedContentEncoding,
    TooManyEncodings,
} || std.mem.Allocator.Error;

pub fn isTchar(c: u8) bool {
    return switch (c) {
        'a'...'z', 'A'...'Z', '0'...'9' => true,
        '!', '#', '$', '%', '&', '\'', '*', '+', '-', '.', '^', '_', '`', '|', '~' => true,
        else => false,
    };
}

pub fn trimOws(s: []const u8) []const u8 {
    var start: usize = 0;
    while (start < s.len and (s[start] == ' ' or s[start] == '\t')) : (start += 1) {}
    var end: usize = s.len;
    while (end > start and (s[end - 1] == ' ' or s[end - 1] == '\t')) : (end -= 1) {}
    return s[start..end];
}

pub const EncodingParseResult = struct {
    /// All validated codings in captured order (max 4).
    codings: [4]ContentCoding,
    count: u8,
    /// Non-identity codings in reverse order for sequential decoding.
    reverse_non_identity: [4]ContentCoding,
    reverse_count: u8,

    pub fn getCodings(self: *const EncodingParseResult) []const ContentCoding {
        return self.codings[0..self.count];
    }

    pub fn getReverseCodings(self: *const EncodingParseResult) []const ContentCoding {
        return self.reverse_non_identity[0..self.reverse_count];
    }
};

/// Parses Content-Encoding header values according to RFC 9110 / Spec 309.
/// Accepts multiple field values in captured order.
/// Rejects empty tokens, quotes, parameters, or invalid RFC token bytes.
/// Normalizes `x-gzip` to `gzip`.
/// Rejects if more than four total tokens.
pub fn parseContentEncoding(field_values: []const []const u8) ParseEncodingError!EncodingParseResult {
    var result = EncodingParseResult{
        .codings = undefined,
        .count = 0,
        .reverse_non_identity = undefined,
        .reverse_count = 0,
    };

    if (field_values.len == 0) return result;

    var temp_codings: [4]ContentCoding = undefined;
    var total_tokens: usize = 0;

    for (field_values) |val| {
        // Split on commas
        var it = std.mem.splitScalar(u8, val, ',');
        while (it.next()) |part| {
            const token = trimOws(part);
            if (token.len == 0) {
                return error.InvalidContentEncoding;
            }

            // Validate RFC token bytes
            for (token) |b| {
                if (!isTchar(b)) {
                    return error.InvalidContentEncoding;
                }
            }

            if (total_tokens >= 4) {
                return error.TooManyEncodings;
            }

            // Lowercase and match
            var lower_buf: [32]u8 = undefined;
            if (token.len > lower_buf.len) {
                return error.UnsupportedContentEncoding;
            }
            const lower = std.ascii.lowerString(&lower_buf, token);

            const coding: ContentCoding = if (std.mem.eql(u8, lower, "identity"))
                .identity
            else if (std.mem.eql(u8, lower, "gzip") or std.mem.eql(u8, lower, "x-gzip"))
                .gzip
            else if (std.mem.eql(u8, lower, "deflate"))
                .deflate
            else if (std.mem.eql(u8, lower, "br"))
                .br
            else
                return error.UnsupportedContentEncoding;

            temp_codings[total_tokens] = coding;
            total_tokens += 1;
        }
    }

    if (total_tokens == 0) return error.InvalidContentEncoding;

    result.count = @intCast(total_tokens);
    @memcpy(result.codings[0..total_tokens], temp_codings[0..total_tokens]);

    // Reverse order of non-identity tokens
    var rev_idx: usize = 0;
    var i = total_tokens;
    while (i > 0) {
        i -= 1;
        if (temp_codings[i] != .identity) {
            result.reverse_non_identity[rev_idx] = temp_codings[i];
            rev_idx += 1;
        }
    }
    result.reverse_count = @intCast(rev_idx);

    return result;
}

pub fn computeCodingDigest(codings: []const ContentCoding) [32]u8 {
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    for (codings, 0..) |c, idx| {
        if (idx > 0) hasher.update(",");
        hasher.update(@tagName(c));
    }
    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    return digest;
}

pub fn formatCodingsUpper(buf: []u8, codings: []const ContentCoding) []const u8 {
    var fbs = std.io.fixedBufferStream(buf);
    const writer = fbs.writer();
    for (codings, 0..) |c, idx| {
        if (idx > 0) writer.writeAll(", ") catch break;
        writer.writeAll(c.toUpperString()) catch break;
    }
    return fbs.getWritten();
}

pub fn findHttpBodyOffset(raw: []const u8) ?usize {
    if (std.mem.indexOf(u8, raw, "\r\n\r\n")) |idx| {
        return idx + 4;
    }
    if (std.mem.indexOf(u8, raw, "\n\n")) |idx| {
        return idx + 2;
    }
    return null;
}

pub fn findContentEncodingHeader(headers_part: []const u8) ?[]const u8 {
    var line_it = std.mem.splitScalar(u8, headers_part, '\n');
    while (line_it.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \r\t");
        if (trimmed.len >= 17 and std.ascii.eqlIgnoreCase(trimmed[0..17], "content-encoding:")) {
            return std.mem.trim(u8, trimmed[17..], " \t");
        }
    }
    return null;
}
