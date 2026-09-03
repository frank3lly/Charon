const std = @import("std");
const editable_request = @import("editable_request.zig");
const PrepareCode = editable_request.PrepareCode;
const SourceTarget = editable_request.SourceTarget;
const Scheme = editable_request.Scheme;

const default_source: SourceTarget = .{
    .scheme = .http,
    .host = "127.0.0.1",
    .port = 8080,
};

test "Table-driven parser tests: 23 PrepareCode cases with exact line and column" {
    const TestCase = struct {
        name: []const u8,
        input: []const u8,
        source: SourceTarget,
        expected_code: PrepareCode,
        expected_line: usize,
        expected_col: usize,
    };

    const cases = [_]TestCase{
        .{
            .name = "empty_request",
            .input = "",
            .source = default_source,
            .expected_code = .empty_request,
            .expected_line = 1,
            .expected_col = 1,
        },
        .{
            .name = "invalid_line_ending (bare LF)",
            .input = "GET / HTTP/1.1\nHost: example.com\r\n\r\n",
            .source = default_source,
            .expected_code = .invalid_line_ending,
            .expected_line = 1,
            .expected_col = 15,
        },
        .{
            .name = "invalid_line_ending (bare CR)",
            .input = "GET / HTTP/1.1\r\nHost: example.com\r\r\n",
            .source = default_source,
            .expected_code = .invalid_line_ending,
            .expected_line = 2,
            .expected_col = 18,
        },
        .{
            .name = "invalid_request_line (HTAB before version)",
            .input = "GET / \t HTTP/1.1\r\nHost: example.com\r\n\r\n",
            .source = default_source,
            .expected_code = .invalid_request_line,
            .expected_line = 1,
            .expected_col = 7,
        },
        .{
            .name = "invalid_request_line (empty line 1)",
            .input = "\r\nHost: example.com\r\n\r\n",
            .source = default_source,
            .expected_code = .invalid_request_line,
            .expected_line = 1,
            .expected_col = 1,
        },
        .{
            .name = "invalid_method (invalid tchar)",
            .input = "G@T / HTTP/1.1\r\nHost: example.com\r\n\r\n",
            .source = default_source,
            .expected_code = .invalid_method,
            .expected_line = 1,
            .expected_col = 2,
        },
        .{
            .name = "invalid_method (too long)",
            .input = "LONGMETHODNAMETHATEXCEEDSSIXTEENCHARS / HTTP/1.1\r\nHost: example.com\r\n\r\n",
            .source = default_source,
            .expected_code = .invalid_method,
            .expected_line = 1,
            .expected_col = 17,
        },
        .{
            .name = "unsupported_method (CONNECT)",
            .input = "CONNECT example.com:443 HTTP/1.1\r\nHost: example.com\r\n\r\n",
            .source = default_source,
            .expected_code = .unsupported_method,
            .expected_line = 1,
            .expected_col = 1,
        },
        .{
            .name = "invalid_target (asterisk with GET)",
            .input = "GET * HTTP/1.1\r\nHost: example.com\r\n\r\n",
            .source = default_source,
            .expected_code = .invalid_target,
            .expected_line = 1,
            .expected_col = 5,
        },
        .{
            .name = "invalid_target (fragment #)",
            .input = "GET /api#section HTTP/1.1\r\nHost: example.com\r\n\r\n",
            .source = default_source,
            .expected_code = .invalid_target,
            .expected_line = 1,
            .expected_col = 9,
        },
        .{
            .name = "invalid_target (userinfo @)",
            .input = "GET http://user@example.com/ HTTP/1.1\r\nHost: example.com\r\n\r\n",
            .source = default_source,
            .expected_code = .invalid_target,
            .expected_line = 1,
            .expected_col = 16,
        },
        .{
            .name = "unsupported_scheme (ftp)",
            .input = "GET ftp://example.com/ HTTP/1.1\r\nHost: example.com\r\n\r\n",
            .source = default_source,
            .expected_code = .unsupported_scheme,
            .expected_line = 1,
            .expected_col = 5,
        },
        .{
            .name = "unsupported_scheme (uppercase HTTP)",
            .input = "GET HTTP://example.com/ HTTP/1.1\r\nHost: example.com\r\n\r\n",
            .source = default_source,
            .expected_code = .unsupported_scheme,
            .expected_line = 1,
            .expected_col = 5,
        },
        .{
            .name = "invalid_version (HTTP/2.0)",
            .input = "GET / HTTP/2.0\r\nHost: example.com\r\n\r\n",
            .source = default_source,
            .expected_code = .invalid_version,
            .expected_line = 1,
            .expected_col = 7,
        },
        .{
            .name = "invalid_header_name (space before colon)",
            .input = "GET / HTTP/1.1\r\nHost : example.com\r\n\r\n",
            .source = default_source,
            .expected_code = .invalid_header_name,
            .expected_line = 2,
            .expected_col = 5,
        },
        .{
            .name = "invalid_header_name (non-tchar)",
            .input = "GET / HTTP/1.1\r\nH@st: example.com\r\n\r\n",
            .source = default_source,
            .expected_code = .invalid_header_name,
            .expected_line = 2,
            .expected_col = 2,
        },
        .{
            .name = "invalid_header_value (NUL control byte)",
            .input = "GET / HTTP/1.1\r\nHost: example.com\r\nX-Bad: bad\x00val\r\n\r\n",
            .source = default_source,
            .expected_code = .invalid_header_value,
            .expected_line = 3,
            .expected_col = 11,
        },
        .{
            .name = "invalid_header_value (DEL byte)",
            .input = "GET / HTTP/1.1\r\nHost: example.com\r\nX-Bad: bad\x7fval\r\n\r\n",
            .source = default_source,
            .expected_code = .invalid_header_value,
            .expected_line = 3,
            .expected_col = 11,
        },
        .{
            .name = "folded_header (space at line start)",
            .input = "GET / HTTP/1.1\r\nHost: example.com\r\n continuation: yes\r\n\r\n",
            .source = default_source,
            .expected_code = .folded_header,
            .expected_line = 3,
            .expected_col = 1,
        },
        .{
            .name = "missing_host",
            .input = "GET / HTTP/1.1\r\nUser-Agent: test\r\n\r\n",
            .source = default_source,
            .expected_code = .missing_host,
            .expected_line = 1,
            .expected_col = 1,
        },
        .{
            .name = "duplicate_host",
            .input = "GET / HTTP/1.1\r\nHost: a.com\r\nHost: b.com\r\n\r\n",
            .source = default_source,
            .expected_code = .duplicate_host,
            .expected_line = 3,
            .expected_col = 1,
        },
        .{
            .name = "conflicting_host",
            .input = "GET http://a.com/ HTTP/1.1\r\nHost: b.com\r\n\r\n",
            .source = default_source,
            .expected_code = .conflicting_host,
            .expected_line = 2,
            .expected_col = 1,
        },
        .{
            .name = "invalid_host (hyphen at edge)",
            .input = "GET / HTTP/1.1\r\nHost: -bad.com\r\n\r\n",
            .source = default_source,
            .expected_code = .invalid_host,
            .expected_line = 2,
            .expected_col = 7,
        },
        .{
            .name = "invalid_port (out of range)",
            .input = "GET / HTTP/1.1\r\nHost: example.com:99999\r\n\r\n",
            .source = default_source,
            .expected_code = .invalid_port,
            .expected_line = 2,
            .expected_col = 19,
        },
        .{
            .name = "duplicate_content_length",
            .input = "GET / HTTP/1.1\r\nHost: a.com\r\nContent-Length: 0\r\nContent-Length: 0\r\n\r\n",
            .source = default_source,
            .expected_code = .duplicate_content_length,
            .expected_line = 4,
            .expected_col = 1,
        },
        .{
            .name = "transfer_encoding_unsupported",
            .input = "GET / HTTP/1.1\r\nHost: a.com\r\nTransfer-Encoding: chunked\r\n\r\n",
            .source = default_source,
            .expected_code = .transfer_encoding_unsupported,
            .expected_line = 3,
            .expected_col = 1,
        },
        .{
            .name = "nominated_connection_header_unsupported",
            .input = "GET / HTTP/1.1\r\nHost: a.com\r\nConnection: Upgrade, close\r\n\r\n",
            .source = default_source,
            .expected_code = .nominated_connection_header_unsupported,
            .expected_line = 3,
            .expected_col = 1,
        },
    };

    for (cases) |c| {
        const res = editable_request.parseEditable(c.input, c.source);
        switch (res) {
            .ok => {
                std.debug.print("Case '{s}' unexpectedly succeeded!\n", .{c.name});
                return error.ExpectedError;
            },
            .err => |diag| {
                try std.testing.expectEqual(c.expected_code, diag.code);
                try std.testing.expectEqual(c.expected_line, diag.line);
                try std.testing.expectEqual(c.expected_col, diag.column);
            },
        }
    }
}

test "Table-driven parser tests: request_too_large and headers_too_large and too_many_headers" {
    const allocator = std.testing.allocator;

    // request_too_large (> 1 MiB)
    const large_buf = try allocator.alloc(u8, 1024 * 1024 + 1);
    defer allocator.free(large_buf);
    @memset(large_buf, 'A');
    const r1 = editable_request.parseEditable(large_buf, default_source);
    try std.testing.expectEqual(PrepareCode.request_too_large, r1.err.code);
    try std.testing.expectEqual(@as(usize, 1), r1.err.line);
    try std.testing.expectEqual(@as(usize, 1), r1.err.column);

    // headers_too_large (> 64 KiB)
    var header_large = std.ArrayList(u8).init(allocator);
    defer header_large.deinit();
    try header_large.appendSlice("GET / HTTP/1.1\r\nHost: a.com\r\n");
    while (header_large.items.len < 66000) {
        try header_large.appendSlice("X-Pad: aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\r\n");
    }
    try header_large.appendSlice("\r\n");
    const r2 = editable_request.parseEditable(header_large.items, default_source);
    try std.testing.expectEqual(PrepareCode.headers_too_large, r2.err.code);

    // too_many_headers (> 64)
    var headers_count = std.ArrayList(u8).init(allocator);
    defer headers_count.deinit();
    try headers_count.appendSlice("GET / HTTP/1.1\r\nHost: a.com\r\n");
    for (0..64) |idx| {
        try headers_count.writer().print("X-Header-{d}: val\r\n", .{idx});
    }
    try headers_count.appendSlice("\r\n");
    const r3 = editable_request.parseEditable(headers_count.items, default_source);
    try std.testing.expectEqual(PrepareCode.too_many_headers, r3.err.code);
}

test "Positive parser tests: HTTP/1.0, HTTP/1.1, absolute, asterisk, IPv4, IPv6, UTF-8 values" {
    // 1. HTTP/1.0 with origin target
    const p1 = editable_request.parseEditable(
        "GET /index.html HTTP/1.0\r\nHost: example.com\r\n\r\n",
        default_source,
    );
    try std.testing.expect(p1 == .ok);
    try std.testing.expectEqual(editable_request.Method.GET, p1.ok.method);
    try std.testing.expectEqualStrings("example.com", p1.ok.resolved_host);
    try std.testing.expectEqual(@as(u16, 8080), p1.ok.resolved_port);

    // 2. OPTIONS with asterisk target
    const p2 = editable_request.parseEditable(
        "OPTIONS * HTTP/1.1\r\nHost: proxy.local:8443\r\n\r\n",
        default_source,
    );
    try std.testing.expect(p2 == .ok);
    try std.testing.expectEqual(editable_request.Method.OPTIONS, p2.ok.method);
    try std.testing.expectEqualStrings("*", p2.ok.target.origin_path);
    try std.testing.expectEqualStrings("proxy.local", p2.ok.resolved_host);
    try std.testing.expectEqual(@as(u16, 8443), p2.ok.resolved_port);

    // 3. Absolute target with HTTPS and IPv6
    const p3 = editable_request.parseEditable(
        "GET https://[::1]:9443/secure?token=1 HTTP/1.1\r\nHost: [::1]:9443\r\n\r\n",
        default_source,
    );
    try std.testing.expect(p3 == .ok);
    try std.testing.expectEqual(Scheme.https, p3.ok.resolved_scheme);
    try std.testing.expectEqualStrings("[::1]", p3.ok.resolved_host);
    try std.testing.expectEqual(@as(u16, 9443), p3.ok.resolved_port);
    try std.testing.expectEqualStrings("/secure?token=1", p3.ok.target.origin_path);

    // 4. Custom valid method, OWS in headers, and valid UTF-8 in header value
    const p4 = editable_request.parseEditable(
        "PURGE /cache/key HTTP/1.1\r\nHost: \t cdn.domain.org \t\r\nX-Comment: \t Hello 世界 😊 \t\r\n\r\nBody text",
        default_source,
    );
    try std.testing.expect(p4 == .ok);
    try std.testing.expectEqual(editable_request.Method.CUSTOM, p4.ok.method);
    try std.testing.expectEqualStrings("PURGE", p4.ok.method_str);
    try std.testing.expectEqualStrings("cdn.domain.org", p4.ok.resolved_host);
    try std.testing.expectEqualStrings("Hello 世界 😊", p4.ok.headers[1].value);
    try std.testing.expectEqualStrings("Body text", p4.ok.body);
}
