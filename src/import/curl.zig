const std = @import("std");
const url_mod = @import("url.zig");
const Scheme = @import("../http/owned_request.zig").Scheme;

pub const CurlError = error{
    InvalidCurl,
    OutOfMemory,
};

pub const CurlRequest = struct {
    /// Ready-to-edit Repeater request text (CRLF header lines; the request
    /// serializer computes Content-Length on send).
    raw: []u8,
    scheme: Scheme,
    host: []u8,
    port: u16,
    method: []u8,
    /// Per-tab upstream-verify override; -k/--insecure clears it.
    upstream_verify: bool = true,
    follow_redirects: bool = false,
    compressed_ignored: bool = false,

    pub fn deinit(self: *CurlRequest, allocator: std.mem.Allocator) void {
        allocator.free(self.raw);
        allocator.free(self.host);
        allocator.free(self.method);
        self.raw = &.{};
        self.host = &.{};
        self.method = &.{};
    }
};

fn setDiag(diag_buf: []u8, text: []const u8) void {
    if (diag_buf.len == 0) return;
    const n = @min(text.len, diag_buf.len);
    @memcpy(diag_buf[0..n], text[0..n]);
}

fn failFmt(diag_buf: []u8, comptime fmt: []const u8, args: anytype) CurlError {
    var tmp: [256]u8 = undefined;
    const msg = std.fmt.bufPrint(&tmp, fmt, args) catch {
        setDiag(diag_buf, "Invalid curl command");
        return error.InvalidCurl;
    };
    setDiag(diag_buf, msg);
    return error.InvalidCurl;
}

fn tokenize(allocator: std.mem.Allocator, command: []const u8, diag_buf: []u8) CurlError![][]u8 {
    var tokens = std.ArrayList([]u8).init(allocator);
    errdefer {
        for (tokens.items) |t| allocator.free(t);
        tokens.deinit();
    }

    var i: usize = 0;
    while (i < command.len) {
        while (i < command.len and (command[i] == ' ' or command[i] == '\t' or command[i] == '\r' or command[i] == '\n')) : (i += 1) {}
        if (i >= command.len) break;

        var buf = std.ArrayList(u8).init(allocator);
        errdefer buf.deinit();
        var in_token = true;
        var quote: u8 = 0;
        while (i < command.len and in_token) {
            const c = command[i];
            if (quote == '\'') {
                if (c == '\'') {
                    quote = 0;
                    i += 1;
                } else {
                    try buf.append(c);
                    i += 1;
                }
            } else if (quote == '"') {
                if (c == '"') {
                    quote = 0;
                    i += 1;
                } else if (c == '\\') {
                    if (i + 1 >= command.len) return failFmt(diag_buf, "Unterminated escape in curl command", .{});
                    const esc = command[i + 1];
                    if (esc == '\n') {
                        i += 2;
                    } else if (esc == '"' or esc == '\\' or esc == '$' or esc == '`') {
                        try buf.append(esc);
                        i += 2;
                    } else {
                        try buf.append('\\');
                        try buf.append(esc);
                        i += 2;
                    }
                } else {
                    try buf.append(c);
                    i += 1;
                }
            } else {
                switch (c) {
                    ' ', '\t', '\r', '\n' => in_token = false,
                    '\'', '"' => {
                        quote = c;
                        i += 1;
                    },
                    '\\' => {
                        if (i + 1 >= command.len) return failFmt(diag_buf, "Trailing backslash in curl command", .{});
                        const esc = command[i + 1];
                        if (esc == '\n') {
                            i += 2;
                        } else {
                            try buf.append(esc);
                            i += 2;
                        }
                    },
                    else => {
                        try buf.append(c);
                        i += 1;
                    },
                }
            }
        }
        if (quote != 0) return failFmt(diag_buf, "Unterminated quote in curl command", .{});
        if (tokens.items.len >= 256) return failFmt(diag_buf, "Curl command has too many arguments", .{});
        try tokens.append(try buf.toOwnedSlice());
    }
    return try tokens.toOwnedSlice();
}

fn freeTokens(allocator: std.mem.Allocator, tokens: [][]u8) void {
    for (tokens) |t| allocator.free(t);
    allocator.free(tokens);
}

const Header = struct {
    name: []u8,
    value: []u8,
};

fn freeHeaders(allocator: std.mem.Allocator, headers: *std.ArrayList(Header)) void {
    for (headers.items) |h| {
        allocator.free(h.name);
        allocator.free(h.value);
    }
    headers.deinit();
}

fn isValidHeaderName(name: []const u8) bool {
    if (name.len == 0) return false;
    for (name) |c| {
        if (c <= 0x20 or c >= 0x7f) return false;
        switch (c) {
            ':', '(', ')', '<', '>', '@', ',', ';', '\\', '"', '/', '[', ']', '?', '=', '{', '}' => return false,
            else => {},
        }
    }
    return true;
}

fn isValidHeaderValue(value: []const u8) bool {
    for (value) |c| {
        if (c == '\r' or c == '\n' or c == 0) return false;
    }
    return true;
}

fn headerExists(headers: []const Header, name: []const u8) bool {
    for (headers) |h| {
        if (std.ascii.eqlIgnoreCase(h.name, name)) return true;
    }
    return false;
}

fn addHeader(allocator: std.mem.Allocator, headers: *std.ArrayList(Header), raw: []const u8, diag_buf: []u8) CurlError!void {
    const colon = std.mem.indexOfScalar(u8, raw, ':') orelse
        return failFmt(diag_buf, "Invalid curl header (expected 'Name: value'): {s}", .{raw});
    const name = std.mem.trim(u8, raw[0..colon], " \t");
    const value = std.mem.trim(u8, raw[colon + 1 ..], " \t");
    if (!isValidHeaderName(name) or !isValidHeaderValue(value)) {
        return failFmt(diag_buf, "Invalid curl header: {s}", .{raw});
    }
    // -H duplicates: last wins (replace any previous occurrence).
    var i: usize = 0;
    while (i < headers.items.len) {
        if (std.ascii.eqlIgnoreCase(headers.items[i].name, name)) {
            const old = headers.orderedRemove(i);
            allocator.free(old.name);
            allocator.free(old.value);
        } else {
            i += 1;
        }
    }
    const n_copy = try allocator.dupe(u8, name);
    errdefer allocator.free(n_copy);
    const v_copy = try allocator.dupe(u8, value);
    errdefer allocator.free(v_copy);
    try headers.append(.{ .name = n_copy, .value = v_copy });
}

fn shortFlagWithValue(token: []const u8) ?struct { flag: []const u8, value: []const u8 } {
    if (token.len < 2 or token[0] != '-' or token[1] == '-') return null;
    switch (token[1]) {
        'X', 'H', 'd', 'b', 'u' => {},
        else => return null,
    }
    if (token.len == 2) return .{ .flag = token[0..2], .value = "" };
    return .{ .flag = token[0..2], .value = token[2..] };
}

/// Parses a `curl ...` command into a Repeater-ready request. Diagnostics
/// (including the offending flag name) are written into `diag_buf`.
pub fn parse(allocator: std.mem.Allocator, command: []const u8, diag_buf: []u8) CurlError!CurlRequest {
    const trimmed = std.mem.trim(u8, command, " \t\r\n");
    if (trimmed.len == 0) return failFmt(diag_buf, "Empty curl command", .{});
    const all_tokens = try tokenize(allocator, trimmed, diag_buf);
    defer freeTokens(allocator, all_tokens);

    var start: usize = 0;
    if (all_tokens.len > 0) {
        const first = all_tokens[0];
        if (std.mem.eql(u8, first, "curl") or std.mem.endsWith(u8, first, "/curl")) start = 1;
    }
    const tokens = all_tokens[start..];

    var headers = std.ArrayList(Header).init(allocator);
    defer freeHeaders(allocator, &headers);
    var data_parts = std.ArrayList([]u8).init(allocator);
    defer {
        for (data_parts.items) |d| allocator.free(d);
        data_parts.deinit();
    }
    var cookie_parts = std.ArrayList([]u8).init(allocator);
    defer {
        for (cookie_parts.items) |c| allocator.free(c);
        cookie_parts.deinit();
    }
    var user: ?[]u8 = null;
    defer if (user) |u| allocator.free(u);
    var url_token: ?[]const u8 = null;
    var method_opt: ?[]const u8 = null;
    var compressed = false;
    var insecure = false;
    var follow = false;
    var end_options = false;

    var idx: usize = 0;
    while (idx < tokens.len) : (idx += 1) {
        const tok = tokens[idx];
        var flag: []const u8 = tok;
        var inline_val: ?[]const u8 = null;
        if (!end_options and std.mem.startsWith(u8, tok, "--")) {
            if (std.mem.eql(u8, tok, "--")) {
                end_options = true;
                continue;
            }
            if (std.mem.indexOfScalar(u8, tok, '=')) |eq| {
                flag = tok[0..eq];
                inline_val = tok[eq + 1 ..];
            }
        } else if (!end_options and std.mem.startsWith(u8, tok, "-") and tok.len > 2 and tok[1] != '-') {
            if (shortFlagWithValue(tok)) |sf| {
                flag = sf.flag;
                inline_val = sf.value;
            }
        }

        const needValue = struct {
            fn get(tokens_slice: []const []u8, index_ptr: *usize, current_flag: []const u8, in_val: ?[]const u8, diag: []u8) CurlError![]const u8 {
                if (in_val) |v| return v;
                if (index_ptr.* + 1 >= tokens_slice.len) return failFmt(diag, "Missing value for curl flag: {s}", .{current_flag});
                index_ptr.* += 1;
                return tokens_slice[index_ptr.*];
            }
        }.get;

        if (!end_options and std.mem.startsWith(u8, flag, "-") and flag.len > 1) {
            if (std.mem.eql(u8, flag, "-X") or std.mem.eql(u8, flag, "--request")) {
                method_opt = try needValue(tokens, &idx, flag, inline_val, diag_buf);
            } else if (std.mem.eql(u8, flag, "-H") or std.mem.eql(u8, flag, "--header")) {
                const v = try needValue(tokens, &idx, flag, inline_val, diag_buf);
                try addHeader(allocator, &headers, v, diag_buf);
            } else if (std.mem.eql(u8, flag, "-d") or std.mem.eql(u8, flag, "--data") or
                std.mem.eql(u8, flag, "--data-raw") or std.mem.eql(u8, flag, "--data-binary"))
            {
                const v = try needValue(tokens, &idx, flag, inline_val, diag_buf);
                try data_parts.append(try allocator.dupe(u8, v));
            } else if (std.mem.eql(u8, flag, "-b") or std.mem.eql(u8, flag, "--cookie")) {
                const v = try needValue(tokens, &idx, flag, inline_val, diag_buf);
                try cookie_parts.append(try allocator.dupe(u8, v));
            } else if (std.mem.eql(u8, flag, "-u") or std.mem.eql(u8, flag, "--user")) {
                const v = try needValue(tokens, &idx, flag, inline_val, diag_buf);
                if (user) |old| allocator.free(old);
                user = try allocator.dupe(u8, v);
            } else if (std.mem.eql(u8, flag, "--compressed")) {
                if (inline_val != null) return failFmt(diag_buf, "Unsupported curl flag: {s}", .{tok});
                compressed = true;
            } else if (std.mem.eql(u8, flag, "-k") or std.mem.eql(u8, flag, "--insecure")) {
                insecure = true;
            } else if (std.mem.eql(u8, flag, "-L") or std.mem.eql(u8, flag, "--location")) {
                follow = true;
            } else {
                return failFmt(diag_buf, "Unsupported curl flag: {s}", .{flag});
            }
            continue;
        }

        if (url_token != null) return failFmt(diag_buf, "Unexpected curl argument: {s}", .{tok});
        if (!std.mem.startsWith(u8, tok, "http://") and !std.mem.startsWith(u8, tok, "https://") and
            !std.ascii.eqlIgnoreCase(tok[0..@min(tok.len, 8)], "http://") and
            !std.ascii.eqlIgnoreCase(tok[0..@min(tok.len, 9)], "https://"))
        {
            return failFmt(diag_buf, "Invalid curl URL: {s}", .{tok});
        }
        url_token = tok;
    }

    const url_str = url_token orelse return failFmt(diag_buf, "Missing URL in curl command (usage: :import curl 'curl <url>')", .{});
    var parsed_url = url_mod.parse(allocator, url_str) catch |err| {
        return failFmt(diag_buf, "{s}", .{url_mod.describeError(err)});
    };
    defer parsed_url.deinit(allocator);

    const has_data = data_parts.items.len > 0;
    const method: []const u8 = if (method_opt) |m| m else if (has_data) "POST" else "GET";
    if (method.len == 0 or method.len > 16) return failFmt(diag_buf, "Invalid HTTP method: {s}", .{method});
    for (method) |c| {
        if (c <= 0x20 or c >= 0x7f) return failFmt(diag_buf, "Invalid HTTP method: {s}", .{method});
    }

    // Join -d/--data parts with '&' per curl semantics.
    var body = std.ArrayList(u8).init(allocator);
    defer body.deinit();
    for (data_parts.items, 0..) |part, pi| {
        if (pi > 0) try body.append('&');
        try body.appendSlice(part);
    }

    var out = std.ArrayList(u8).init(allocator);
    errdefer out.deinit();
    const w = out.writer();
    try w.print("{s} {s} HTTP/1.1\r\n", .{ method, parsed_url.path });

    var host_buf: [300]u8 = undefined;
    const host_value = url_mod.hostHeader(&host_buf, &parsed_url);
    if (!headerExists(headers.items, "Host")) {
        try w.print("Host: {s}\r\n", .{host_value});
    }
    for (headers.items) |h| {
        try w.print("{s}: {s}\r\n", .{ h.name, h.value });
    }
    if (has_data and !headerExists(headers.items, "Content-Type")) {
        try w.writeAll("Content-Type: application/x-www-form-urlencoded\r\n");
    }
    if (cookie_parts.items.len > 0 and !headerExists(headers.items, "Cookie")) {
        try w.writeAll("Cookie: ");
        for (cookie_parts.items, 0..) |cp, ci| {
            if (ci > 0) try w.writeAll("; ");
            try w.writeAll(cp);
        }
        try w.writeAll("\r\n");
    }
    if (user) |u| {
        if (!headerExists(headers.items, "Authorization")) {
            const enc_len = std.base64.standard.Encoder.calcSize(u.len);
            const enc_buf = try allocator.alloc(u8, enc_len);
            defer allocator.free(enc_buf);
            const encoded = std.base64.standard.Encoder.encode(enc_buf, u);
            try w.print("Authorization: Basic {s}\r\n", .{encoded});
        }
    }
    try w.writeAll("\r\n");
    if (body.items.len > 0) try w.writeAll(body.items);

    return .{
        .raw = try out.toOwnedSlice(),
        .scheme = parsed_url.scheme,
        .host = try allocator.dupe(u8, parsed_url.host),
        .port = parsed_url.port,
        .method = try allocator.dupe(u8, method),
        .upstream_verify = !insecure,
        .follow_redirects = follow,
        .compressed_ignored = compressed,
    };
}
