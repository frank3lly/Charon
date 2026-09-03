const std = @import("std");
const types = @import("types.zig");
pub const Method = types.Method;
pub const Scheme = @import("owned_request.zig").Scheme;

pub const SourceTarget = struct {
    scheme: Scheme,
    host: []const u8,
    port: u16,
};

pub const PreparedRequest = struct {
    allocator: std.mem.Allocator,
    wire: []u8,
    scheme: Scheme,
    host: []u8,
    port: u16,
    method: Method,
    origin_target: []u8,
    body_offset: usize,

    pub fn deinit(self: *PreparedRequest) void {
        if (self.wire.len > 0) {
            @memset(self.wire, 0);
            self.allocator.free(self.wire);
        }
        if (self.host.len > 0) {
            @memset(self.host, 0);
            self.allocator.free(self.host);
        }
        if (self.origin_target.len > 0) {
            @memset(self.origin_target, 0);
            self.allocator.free(self.origin_target);
        }
        self.wire = &.{};
        self.host = &.{};
        self.origin_target = &.{};
    }
};

pub const PrepareCode = enum {
    empty_request,
    request_too_large,
    headers_too_large,
    invalid_line_ending,
    invalid_request_line,
    invalid_method,
    unsupported_method,
    invalid_target,
    unsupported_scheme,
    invalid_version,
    too_many_headers,
    invalid_header_name,
    invalid_header_value,
    folded_header,
    missing_host,
    duplicate_host,
    conflicting_host,
    invalid_host,
    invalid_port,
    duplicate_content_length,
    transfer_encoding_unsupported,
    nominated_connection_header_unsupported,
    out_of_memory,
};

pub const PrepareDiagnostic = struct {
    code: PrepareCode,
    line: usize = 1,
    column: usize = 1,
};

pub const PrepareResult = union(enum) {
    ok: PreparedRequest,
    err: PrepareDiagnostic,
};

pub fn messageForCode(code: PrepareCode) []const u8 {
    return switch (code) {
        .empty_request => "Empty request",
        .request_too_large => "Request exceeds 1 MiB limit",
        .headers_too_large => "Header section exceeds 64 KiB",
        .invalid_line_ending => "Invalid line ending; CRLF required",
        .invalid_request_line => "Malformed request line",
        .invalid_method => "Invalid HTTP method token",
        .unsupported_method => "CONNECT method is not supported",
        .invalid_target => "Invalid request target",
        .unsupported_scheme => "Unsupported URI scheme",
        .invalid_version => "HTTP version must be HTTP/1.0 or HTTP/1.1",
        .too_many_headers => "Header count exceeds 64",
        .invalid_header_name => "Invalid header name",
        .invalid_header_value => "Invalid header value",
        .folded_header => "Obsolete line folding is rejected",
        .missing_host => "Missing required Host header",
        .duplicate_host => "Duplicate Host header",
        .conflicting_host => "Host header conflicts with request URI",
        .invalid_host => "Invalid Host syntax",
        .invalid_port => "Invalid port number",
        .duplicate_content_length => "Duplicate Content-Length header",
        .transfer_encoding_unsupported => "Transfer-Encoding is not supported in edited requests",
        .nominated_connection_header_unsupported => "Nominated Connection header options are not supported",
        .out_of_memory => "Out of memory",
    };
}

pub fn formatDiagnostic(diag: PrepareDiagnostic, buf: []u8) []const u8 {
    return std.fmt.bufPrint(buf, "Request not sent: {s} (line {d}, column {d})", .{
        messageForCode(diag.code),
        diag.line,
        diag.column,
    }) catch messageForCode(diag.code);
}

pub const ParsedHeader = struct {
    name: []const u8,
    value: []const u8,
    line: usize,
    col: usize,
    is_host: bool = false,
    is_content_length: bool = false,
    is_proxy: bool = false,
};

pub const TargetKind = enum {
    origin,
    absolute,
    asterisk,
};

pub const ParsedTarget = struct {
    kind: TargetKind,
    raw: []const u8,
    origin_path: []const u8,
    scheme: ?Scheme = null,
    host: ?[]const u8 = null,
    port: ?u16 = null,
};

pub const ParsedRequest = struct {
    method: Method,
    method_str: []const u8,
    target: ParsedTarget,
    version_str: []const u8,
    headers: [64]ParsedHeader,
    header_count: usize,
    body: []const u8,
    first_content_length_idx: ?usize = null,
    host_header_idx: ?usize = null,
    resolved_scheme: Scheme,
    resolved_host: []const u8,
    resolved_port: u16,
};

fn isTchar(c: u8) bool {
    return switch (c) {
        '0'...'9', 'a'...'z', 'A'...'Z', '!', '#', '$', '%', '&', '\'', '*', '+', '-', '.', '^', '_', '`', '|', '~' => true,
        else => false,
    };
}

pub const HostParseResult = struct {
    host: []const u8,
    port: ?u16,
};

pub fn parseHostAuthority(val: []const u8) !HostParseResult {
    if (val.len == 0) return error.EmptyHost;

    if (val[0] == '[') {
        // IPv6 bracketed
        const close_bracket = std.mem.indexOfScalar(u8, val, ']') orelse return error.InvalidHost;
        const inside = val[1..close_bracket];
        _ = std.net.Address.parseIp6(inside, 0) catch return error.InvalidHost;
        const host_slice = val[0 .. close_bracket + 1];

        if (close_bracket + 1 < val.len) {
            if (val[close_bracket + 1] != ':') return error.InvalidHost;
            const port_str = val[close_bracket + 2 ..];
            if (port_str.len == 0 or port_str.len > 5) return error.InvalidPort;
            for (port_str) |c| {
                if (c < '0' or c > '9') return error.InvalidPort;
            }
            const port = std.fmt.parseInt(u16, port_str, 10) catch return error.InvalidPort;
            if (port == 0) return error.InvalidPort;
            return .{ .host = host_slice, .port = port };
        }
        return .{ .host = host_slice, .port = null };
    }

    // Not bracketed: host[:port]
    var host_part: []const u8 = val;
    var port_part: ?u16 = null;

    if (std.mem.lastIndexOfScalar(u8, val, ':')) |colon_idx| {
        host_part = val[0..colon_idx];
        const port_str = val[colon_idx + 1 ..];
        if (port_str.len == 0 or port_str.len > 5) return error.InvalidPort;
        for (port_str) |c| {
            if (c < '0' or c > '9') return error.InvalidPort;
        }
        const port = std.fmt.parseInt(u16, port_str, 10) catch return error.InvalidPort;
        if (port == 0) return error.InvalidPort;
        port_part = port;
    }

    if (host_part.len == 0 or host_part.len > 253) return error.InvalidHost;

    // Check if valid IPv4
    if (std.net.Address.parseIp4(host_part, 0)) |_| {
        return .{ .host = host_part, .port = port_part };
    } else |_| {}

    // Check DNS labels
    var it = std.mem.splitScalar(u8, host_part, '.');
    var label_count: usize = 0;
    var all_numeric_labels = true;

    while (it.next()) |label| {
        if (label.len == 0 or label.len > 63) return error.InvalidHost;
        if (!std.ascii.isAlphanumeric(label[0]) or !std.ascii.isAlphanumeric(label[label.len - 1])) {
            return error.InvalidHost;
        }
        for (label) |c| {
            if (!std.ascii.isAlphanumeric(c) and c != '-') {
                return error.InvalidHost;
            }
            if (!std.ascii.isDigit(c)) {
                all_numeric_labels = false;
            }
        }
        label_count += 1;
    }

    if (label_count == 0) return error.InvalidHost;
    // TLD cannot be all numeric
    if (all_numeric_labels) return error.InvalidHost;

    return .{ .host = host_part, .port = port_part };
}

pub fn parseEditable(
    editor_bytes: []const u8,
    source: SourceTarget,
) union(enum) { ok: ParsedRequest, err: PrepareDiagnostic } {
    if (editor_bytes.len == 0) {
        return .{ .err = .{ .code = .empty_request, .line = 1, .column = 1 } };
    }
    if (editor_bytes.len > 1024 * 1024) {
        return .{ .err = .{ .code = .request_too_large, .line = 1, .column = 1 } };
    }

    // Scan line by line through the header section up to \r\n\r\n
    var cur_line: usize = 1;
    var line_start: usize = 0;
    var header_end: ?usize = null;

    var i: usize = 0;
    while (i < editor_bytes.len) {
        if (i > 65536 and header_end == null) {
            return .{ .err = .{ .code = .headers_too_large, .line = cur_line, .column = 1 } };
        }

        const b = editor_bytes[i];
        if (b == '\n') {
            // Bare LF check
            if (i == 0 or editor_bytes[i - 1] != '\r') {
                return .{ .err = .{ .code = .invalid_line_ending, .line = cur_line, .column = (i - line_start) + 1 } };
            }
            // End of line was \r\n
            const line_content_len = (i - 1) - line_start;
            if (line_content_len == 0 and cur_line > 1) {
                // Found empty line terminating headers!
                header_end = i + 1;
                break;
            }
            cur_line += 1;
            line_start = i + 1;
            i += 1;
            continue;
        } else if (b == '\r') {
            // Bare CR check
            if (i + 1 == editor_bytes.len or editor_bytes[i + 1] != '\n') {
                return .{ .err = .{ .code = .invalid_line_ending, .line = cur_line, .column = (i - line_start) + 1 } };
            }
        }
        i += 1;
    }

    const h_end = header_end orelse {
        if (editor_bytes.len > 65536) {
            return .{ .err = .{ .code = .headers_too_large, .line = cur_line, .column = 1 } };
        }
        return .{ .err = .{ .code = .invalid_line_ending, .line = cur_line, .column = if (editor_bytes.len >= line_start) (editor_bytes.len - line_start) + 1 else 1 } };
    };

    const header_section = editor_bytes[0..h_end];
    const body = editor_bytes[h_end..];

    // Parse Line 1: Request line
    const req_line_end = std.mem.indexOf(u8, header_section, "\r\n").?;
    const req_line = header_section[0..req_line_end];
    if (req_line.len == 0) {
        return .{ .err = .{ .code = .invalid_request_line, .line = 1, .column = 1 } };
    }
    if (req_line[0] == ' ' or req_line[0] == '\t') {
        return .{ .err = .{ .code = .invalid_request_line, .line = 1, .column = 1 } };
    }

    // Token 1: Method
    var col: usize = 1;
    const method_start_col = col;
    while (col <= req_line.len and req_line[col - 1] != ' ') {
        const c = req_line[col - 1];
        if (c == '\t') {
            return .{ .err = .{ .code = .invalid_request_line, .line = 1, .column = col } };
        }
        if (!isTchar(c)) {
            return .{ .err = .{ .code = .invalid_method, .line = 1, .column = col } };
        }
        col += 1;
    }

    const method_str = req_line[method_start_col - 1 .. col - 1];
    if (method_str.len == 0 or method_str.len > 16) {
        return .{ .err = .{ .code = .invalid_method, .line = 1, .column = if (method_str.len > 16) 17 else 1 } };
    }
    if (std.mem.eql(u8, method_str, "CONNECT")) {
        return .{ .err = .{ .code = .unsupported_method, .line = 1, .column = 1 } };
    }

    // Space after method
    if (col > req_line.len or req_line[col - 1] != ' ') {
        return .{ .err = .{ .code = .invalid_request_line, .line = 1, .column = col } };
    }
    while (col <= req_line.len and req_line[col - 1] == ' ') {
        col += 1;
    }
    if (col > req_line.len) {
        return .{ .err = .{ .code = .invalid_request_line, .line = 1, .column = col } };
    }

    // Token 2: Request Target
    const target_start_col = col;
    while (col <= req_line.len and req_line[col - 1] != ' ') {
        const c = req_line[col - 1];
        if (c == '\t') {
            return .{ .err = .{ .code = .invalid_request_line, .line = 1, .column = col } };
        }
        col += 1;
    }
    const target_str = req_line[target_start_col - 1 .. col - 1];
    if (target_str.len == 0) {
        return .{ .err = .{ .code = .invalid_target, .line = 1, .column = target_start_col } };
    }

    // Validate Request Target
    var parsed_target: ParsedTarget = undefined;
    if (std.mem.eql(u8, target_str, "*")) {
        if (!std.mem.eql(u8, method_str, "OPTIONS")) {
            return .{ .err = .{ .code = .invalid_target, .line = 1, .column = target_start_col } };
        }
        parsed_target = .{
            .kind = .asterisk,
            .raw = target_str,
            .origin_path = "*",
        };
    } else if (std.mem.startsWith(u8, target_str, "/")) {
        // Origin form
        for (target_str, 0..) |c, idx| {
            if (c == '#') {
                return .{ .err = .{ .code = .invalid_target, .line = 1, .column = target_start_col + idx } };
            }
            if (c < 0x21 or c > 0x7E) {
                return .{ .err = .{ .code = .invalid_target, .line = 1, .column = target_start_col + idx } };
            }
        }
        parsed_target = .{
            .kind = .origin,
            .raw = target_str,
            .origin_path = target_str,
        };
    } else if (std.mem.startsWith(u8, target_str, "http://") or std.mem.startsWith(u8, target_str, "https://")) {
        // Absolute form
        const is_https = std.mem.startsWith(u8, target_str, "https://");
        const scheme_len: usize = if (is_https) 8 else 7;
        const target_scheme: Scheme = if (is_https) .https else .http;
        const default_port: u16 = if (is_https) 443 else 80;

        for (target_str, 0..) |c, idx| {
            if (c == '#') {
                return .{ .err = .{ .code = .invalid_target, .line = 1, .column = target_start_col + idx } };
            }
        }

        const after_scheme = target_str[scheme_len..];
        const slash_idx = std.mem.indexOfAny(u8, after_scheme, "/?");
        const authority = if (slash_idx) |s| after_scheme[0..s] else after_scheme;
        const path = if (slash_idx) |s| after_scheme[s..] else "/";

        if (authority.len == 0) {
            return .{ .err = .{ .code = .invalid_target, .line = 1, .column = target_start_col + scheme_len } };
        }
        if (std.mem.indexOfScalar(u8, authority, '@')) |at_idx| {
            return .{ .err = .{ .code = .invalid_target, .line = 1, .column = target_start_col + scheme_len + at_idx } };
        }

        const host_res = parseHostAuthority(authority) catch |err| {
            const code: PrepareCode = if (err == error.InvalidPort) .invalid_port else .invalid_host;
            return .{ .err = .{ .code = code, .line = 1, .column = target_start_col + scheme_len } };
        };

        parsed_target = .{
            .kind = .absolute,
            .raw = target_str,
            .origin_path = path,
            .scheme = target_scheme,
            .host = host_res.host,
            .port = host_res.port orelse default_port,
        };
    } else {
        // Check if starts with uppercase scheme or other scheme
        if (std.mem.indexOf(u8, target_str, "://")) |_| {
            return .{ .err = .{ .code = .unsupported_scheme, .line = 1, .column = target_start_col } };
        }
        return .{ .err = .{ .code = .invalid_target, .line = 1, .column = target_start_col } };
    }

    // Space after target
    if (col > req_line.len or req_line[col - 1] != ' ') {
        return .{ .err = .{ .code = .invalid_request_line, .line = 1, .column = col } };
    }
    while (col <= req_line.len and req_line[col - 1] == ' ') {
        col += 1;
    }
    if (col > req_line.len or req_line[col - 1] == '\t') {
        return .{ .err = .{ .code = .invalid_request_line, .line = 1, .column = col } };
    }

    // Token 3: Version
    const ver_start_col = col;
    const version_str = req_line[ver_start_col - 1 ..];
    if (std.mem.startsWith(u8, version_str, "HTTP/1.0") or std.mem.startsWith(u8, version_str, "HTTP/1.1")) {
        if (version_str.len > 8) {
            return .{ .err = .{ .code = .invalid_request_line, .line = 1, .column = ver_start_col + 8 } };
        }
    } else {
        return .{ .err = .{ .code = .invalid_version, .line = 1, .column = ver_start_col } };
    }

    // Parse Headers
    var headers_buf: [64]ParsedHeader = undefined;
    var header_count: usize = 0;
    var first_cl_idx: ?usize = null;
    var host_header_idx: ?usize = null;
    var host_header_parsed: ?HostParseResult = null;
    var host_header_line: usize = 0;

    var header_it = std.mem.splitSequence(u8, header_section[req_line_end + 2 ..], "\r\n");
    var h_line_num: usize = 2;

    while (header_it.next()) |h_line| {
        if (h_line.len == 0) break; // terminating blank line reached

        if (h_line[0] == ' ' or h_line[0] == '\t') {
            return .{ .err = .{ .code = .folded_header, .line = h_line_num, .column = 1 } };
        }
        if (header_count >= 64) {
            return .{ .err = .{ .code = .too_many_headers, .line = h_line_num, .column = 1 } };
        }

        const colon_idx = std.mem.indexOfScalar(u8, h_line, ':') orelse {
            return .{ .err = .{ .code = .invalid_header_name, .line = h_line_num, .column = 1 } };
        };
        const name = h_line[0..colon_idx];
        if (name.len == 0 or name.len > 128) {
            return .{ .err = .{ .code = .invalid_header_name, .line = h_line_num, .column = 1 } };
        }

        for (name, 0..) |c, idx| {
            if (c == ' ' or c == '\t') {
                return .{ .err = .{ .code = .invalid_header_name, .line = h_line_num, .column = idx + 1 } };
            }
            if (!isTchar(c)) {
                return .{ .err = .{ .code = .invalid_header_name, .line = h_line_num, .column = idx + 1 } };
            }
        }

        // Validate value
        const raw_val = h_line[colon_idx + 1 ..];
        var v_idx: usize = 0;
        while (v_idx < raw_val.len) {
            const b = raw_val[v_idx];
            if (b == '\t' or (b >= 0x20 and b <= 0x7E)) {
                v_idx += 1;
            } else if (b >= 0x80) {
                const seq_len = std.unicode.utf8ByteSequenceLength(b) catch {
                    return .{ .err = .{ .code = .invalid_header_value, .line = h_line_num, .column = colon_idx + 2 + v_idx } };
                };
                if (v_idx + seq_len > raw_val.len) {
                    return .{ .err = .{ .code = .invalid_header_value, .line = h_line_num, .column = colon_idx + 2 + v_idx } };
                }
                if (!std.unicode.utf8ValidateSlice(raw_val[v_idx .. v_idx + seq_len])) {
                    return .{ .err = .{ .code = .invalid_header_value, .line = h_line_num, .column = colon_idx + 2 + v_idx } };
                }
                v_idx += seq_len;
            } else {
                return .{ .err = .{ .code = .invalid_header_value, .line = h_line_num, .column = colon_idx + 2 + v_idx } };
            }
        }

        const leading_spaces = std.mem.indexOfNone(u8, raw_val, " \t") orelse 0;
        const val_start_col = colon_idx + 1 + leading_spaces + 1;
        const trimmed_val = std.mem.trim(u8, raw_val, " \t");

        // Specific header validation
        var is_host = false;
        var is_cl = false;
        var is_proxy = false;

        if (std.ascii.eqlIgnoreCase(name, "Host")) {
            if (host_header_idx != null) {
                return .{ .err = .{ .code = .duplicate_host, .line = h_line_num, .column = 1 } };
            }
            const host_res = parseHostAuthority(trimmed_val) catch |err| {
                if (err == error.InvalidPort) {
                    const port_offset = if (std.mem.lastIndexOfScalar(u8, trimmed_val, ':')) |c_idx| c_idx + 1 else 0;
                    return .{ .err = .{ .code = .invalid_port, .line = h_line_num, .column = val_start_col + port_offset } };
                }
                return .{ .err = .{ .code = .invalid_host, .line = h_line_num, .column = val_start_col } };
            };
            host_header_idx = header_count;
            host_header_parsed = host_res;
            host_header_line = h_line_num;
            is_host = true;
        } else if (std.ascii.eqlIgnoreCase(name, "Content-Length")) {
            if (first_cl_idx != null) {
                return .{ .err = .{ .code = .duplicate_content_length, .line = h_line_num, .column = 1 } };
            }
            if (trimmed_val.len == 0) {
                return .{ .err = .{ .code = .invalid_header_value, .line = h_line_num, .column = colon_idx + 2 } };
            }
            for (trimmed_val) |c| {
                if (c < '0' or c > '9') {
                    return .{ .err = .{ .code = .invalid_header_value, .line = h_line_num, .column = colon_idx + 2 } };
                }
            }
            first_cl_idx = header_count;
            is_cl = true;
        } else if (std.ascii.eqlIgnoreCase(name, "Transfer-Encoding")) {
            return .{ .err = .{ .code = .transfer_encoding_unsupported, .line = h_line_num, .column = 1 } };
        } else if (std.ascii.eqlIgnoreCase(name, "Connection")) {
            if (!std.ascii.eqlIgnoreCase(trimmed_val, "close") and !std.ascii.eqlIgnoreCase(trimmed_val, "keep-alive")) {
                return .{ .err = .{ .code = .nominated_connection_header_unsupported, .line = h_line_num, .column = 1 } };
            }
        } else if (std.ascii.eqlIgnoreCase(name, "Proxy-Connection") or std.ascii.eqlIgnoreCase(name, "Proxy-Authorization")) {
            is_proxy = true;
        }

        headers_buf[header_count] = .{
            .name = name,
            .value = trimmed_val,
            .line = h_line_num,
            .col = 1,
            .is_host = is_host,
            .is_content_length = is_cl,
            .is_proxy = is_proxy,
        };
        header_count += 1;
        h_line_num += 1;
    }

    // Destination Resolution and Cross-Validation
    var resolved_scheme: Scheme = source.scheme;
    var resolved_host: []const u8 = undefined;
    var resolved_port: u16 = undefined;

    switch (parsed_target.kind) {
        .absolute => {
            resolved_scheme = parsed_target.scheme.?;
            resolved_host = parsed_target.host.?;
            resolved_port = parsed_target.port.?;

            if (host_header_parsed) |h_hdr| {
                const effective_h_port: u16 = h_hdr.port orelse (if (resolved_scheme == .https) @as(u16, 443) else @as(u16, 80));
                if (!std.ascii.eqlIgnoreCase(resolved_host, h_hdr.host) or resolved_port != effective_h_port) {
                    return .{ .err = .{ .code = .conflicting_host, .line = host_header_line, .column = 1 } };
                }
            }
        },
        .origin, .asterisk => {
            const h_hdr = host_header_parsed orelse {
                return .{ .err = .{ .code = .missing_host, .line = 1, .column = 1 } };
            };
            resolved_scheme = source.scheme;
            resolved_host = h_hdr.host;
            resolved_port = h_hdr.port orelse source.port;
        },
    }

    return .{
        .ok = .{
            .method = Method.fromSlice(method_str),
            .method_str = method_str,
            .target = parsed_target,
            .version_str = version_str,
            .headers = headers_buf,
            .header_count = header_count,
            .body = body,
            .first_content_length_idx = first_cl_idx,
            .host_header_idx = host_header_idx,
            .resolved_scheme = resolved_scheme,
            .resolved_host = resolved_host,
            .resolved_port = resolved_port,
        },
    };
}
