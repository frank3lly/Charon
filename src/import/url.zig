const std = @import("std");
const Scheme = @import("../http/owned_request.zig").Scheme;

pub const UrlError = error{
    InvalidUrl,
    UnsupportedScheme,
} || std.mem.Allocator.Error;

fn hexVal(c: u8) ?u8 {
    if (c >= '0' and c <= '9') return c - '0';
    if (c >= 'a' and c <= 'f') return c - 'a' + 10;
    if (c >= 'A' and c <= 'F') return c - 'A' + 10;
    return null;
}

pub fn describeError(err: UrlError) []const u8 {
    return switch (err) {
        error.InvalidUrl => "Invalid URL",
        error.UnsupportedScheme => "Unsupported URL scheme (only http and https are supported)",
        error.OutOfMemory => "Out of memory",
    };
}

pub const ParsedUrl = struct {
    scheme: Scheme,
    host: []u8,
    port: u16,
    /// Origin-form path (plus ?query), never empty (defaults to "/").
    path: []u8,

    pub fn deinit(self: *ParsedUrl, allocator: std.mem.Allocator) void {
        allocator.free(self.host);
        allocator.free(self.path);
        self.host = &.{};
        self.path = &.{};
    }

    pub fn isDefaultPort(self: *const ParsedUrl) bool {
        return (self.scheme == .http and self.port == 80) or (self.scheme == .https and self.port == 443);
    }
};

pub fn parse(allocator: std.mem.Allocator, raw_input: []const u8) UrlError!ParsedUrl {
    const raw = std.mem.trim(u8, raw_input, " \t\r\n");
    if (raw.len == 0) return error.InvalidUrl;

    const sep = std.mem.indexOf(u8, raw, "://") orelse return error.InvalidUrl;
    const scheme_str = raw[0..sep];
    var scheme: Scheme = undefined;
    if (std.ascii.eqlIgnoreCase(scheme_str, "http")) {
        scheme = .http;
    } else if (std.ascii.eqlIgnoreCase(scheme_str, "https")) {
        scheme = .https;
    } else {
        return error.UnsupportedScheme;
    }

    const after = raw[sep + 3 ..];
    // Strip fragment.
    const frag_idx = std.mem.indexOfScalar(u8, after, '#') orelse after.len;
    const no_frag = after[0..frag_idx];

    var authority_end: usize = no_frag.len;
    for (no_frag, 0..) |c, i| {
        if (c == '/' or c == '?') {
            authority_end = i;
            break;
        }
    }
    var authority = no_frag[0..authority_end];
    var path_slice = no_frag[authority_end..];
    if (path_slice.len == 0) {
        path_slice = "/";
    } else if (path_slice[0] == '?') {
        // preserve query with root path
    }
    // Reject userinfo for simplicity.
    if (std.mem.indexOfScalar(u8, authority, '@') != null) return error.InvalidUrl;
    if (authority.len == 0) return error.InvalidUrl;

    var host_part: []const u8 = authority;
    var port: u16 = if (scheme == .https) 443 else 80;
    if (authority[0] == '[') {
        const close = std.mem.indexOfScalar(u8, authority, ']') orelse return error.InvalidUrl;
        host_part = authority[1..close];
        if (close + 1 < authority.len) {
            if (authority[close + 1] != ':') return error.InvalidUrl;
            const port_str = authority[close + 2 ..];
            port = parsePort(port_str) orelse return error.InvalidUrl;
        }
    } else if (std.mem.lastIndexOfScalar(u8, authority, ':')) |colon| {
        if (std.mem.indexOfScalar(u8, authority, ':') != colon) {
            // bare IPv6 without brackets is accepted as host when no trailing port
            host_part = authority;
        } else {
            host_part = authority[0..colon];
            const port_str = authority[colon + 1 ..];
            port = parsePort(port_str) orelse return error.InvalidUrl;
        }
    }

    if (host_part.len == 0 or host_part.len > 253) return error.InvalidUrl;
    for (host_part) |c| {
        if (c <= 0x20 or c >= 0x7f or c == '/' or c == '\\' or c == '?' or c == '#') return error.InvalidUrl;
    }
    if (path_slice.len == 0) path_slice = "/";
    var path_buf = std.ArrayList(u8).init(allocator);
    errdefer path_buf.deinit();
    if (path_slice[0] == '?') {
        try path_buf.append('/');
        try path_buf.appendSlice(path_slice);
    } else {
        try path_buf.appendSlice(path_slice);
    }
    for (path_buf.items) |c| {
        if (c <= 0x20 or c >= 0x7f) return error.InvalidUrl;
    }
    const host_copy = try allocator.dupe(u8, host_part);
    errdefer allocator.free(host_copy);
    const path_owned = try path_buf.toOwnedSlice();
    return .{
        .scheme = scheme,
        .host = host_copy,
        .port = port,
        .path = path_owned,
    };
}

fn parsePort(s: []const u8) ?u16 {
    if (s.len == 0) return null;
    for (s) |c| if (!std.ascii.isDigit(c)) return null;
    const p = std.fmt.parseInt(u16, s, 10) catch return null;
    if (p == 0) return null;
    return p;
}

/// Formats the Host header value for a parsed URL (includes non-default port).
pub fn hostHeader(buf: []u8, url: *const ParsedUrl) []const u8 {
    const host_needs_brackets = std.mem.indexOfScalar(u8, url.host, ':') != null;
    if (url.isDefaultPort()) {
        if (host_needs_brackets) {
            return std.fmt.bufPrint(buf, "[{s}]", .{url.host}) catch url.host;
        }
        return std.fmt.bufPrint(buf, "{s}", .{url.host}) catch url.host;
    }
    if (host_needs_brackets) {
        return std.fmt.bufPrint(buf, "[{s}]:{d}", .{ url.host, url.port }) catch url.host;
    }
    return std.fmt.bufPrint(buf, "{s}:{d}", .{ url.host, url.port }) catch url.host;
}
