const std = @import("std");
const types = @import("types.zig");
const request_parser = @import("request_parser.zig");
const response_parser = @import("response_parser.zig");
const editable_mod = @import("editable_request.zig");

const Method = types.Method;
const HttpVersion = types.HttpVersion;
const Header = types.Header;
const Request = types.Request;
const Response = types.Response;
const HttpError = types.HttpError;

const RequestParser = request_parser.RequestParser;
const ResponseParser = response_parser.ResponseParser;

test "Parse simple GET request" {
    var parser = RequestParser.init();
    const raw = "GET /api/v1/users HTTP/1.1\r\nHost: example.com\r\nUser-Agent: curl/7.88.1\r\nAccept: */*\r\n\r\n";
    const req = (try parser.parse(raw)).?;

    try std.testing.expectEqual(Method.GET, req.request_line.method);
    try std.testing.expectEqualStrings("GET", req.request_line.raw_method);
    try std.testing.expectEqualStrings("/api/v1/users", req.request_line.target);
    try std.testing.expectEqual(HttpVersion.http_1_1, req.request_line.version);
    try std.testing.expectEqual(@as(usize, 3), req.headers.len);
    try std.testing.expectEqualStrings("example.com", req.getHeader("Host").?);
    try std.testing.expectEqualStrings("example.com", req.getHeader("host").?);
    try std.testing.expectEqualStrings("curl/7.88.1", req.getHeader("User-Agent").?);
    try std.testing.expectEqualStrings("*/*", req.getHeader("accept").?);
    try std.testing.expectEqual(@as(usize, 0), req.body.len);
    try std.testing.expectEqualStrings(raw, req.raw);
    try std.testing.expect(req.isKeepAlive());
}

test "Parse POST request with Content-Length body" {
    var parser = RequestParser.init();
    const raw = "POST /submit HTTP/1.1\r\nHost: example.com\r\nContent-Type: application/json\r\nContent-Length: 19\r\n\r\n{\"status\":\"active\"}";
    const req = (try parser.parse(raw)).?;

    try std.testing.expectEqual(Method.POST, req.request_line.method);
    try std.testing.expectEqualStrings("POST", req.request_line.raw_method);
    try std.testing.expectEqualStrings("/submit", req.request_line.target);
    try std.testing.expectEqualStrings("{\"status\":\"active\"}", req.body);
    try std.testing.expectEqualStrings(raw, req.raw);
}

test "Parse Chunked Transfer-Encoding" {
    var parser = RequestParser.init();
    const raw = "POST /chunked HTTP/1.1\r\nHost: example.com\r\nTransfer-Encoding: chunked\r\n\r\n4\r\nWiki\r\n6\r\npedia \r\n0\r\n\r\n";
    const req = (try parser.parse(raw)).?;

    try std.testing.expect(req.isKeepAlive());
    try std.testing.expectEqualStrings("4\r\nWiki\r\n6\r\npedia \r\n0\r\n\r\n", req.body);
    try std.testing.expectEqualStrings(raw, req.raw);
}

test "Incremental parsing handles partial chunks" {
    var parser = RequestParser.init();
    const part1 = "POST /data HTTP/1.1\r\nHost: x.com\r\nContent-Length: 10\r\n\r\n12345";
    const part2 = "POST /data HTTP/1.1\r\nHost: x.com\r\nContent-Length: 10\r\n\r\n1234567890";

    try std.testing.expectEqual(@as(?Request, null), try parser.parse(part1));
    const req = (try parser.parse(part2)).?;
    try std.testing.expectEqualStrings("1234567890", req.body);
}

test "Response parser parses 200 OK status line and headers" {
    var parser = ResponseParser.init();
    const raw = "HTTP/1.1 200 OK\r\nServer: nginx\r\nContent-Length: 5\r\n\r\nhello";
    const res = (try parser.parse(raw)).?;

    try std.testing.expectEqual(HttpVersion.http_1_1, res.status_line.version);
    try std.testing.expectEqual(@as(u16, 200), res.status_line.status_code);
    try std.testing.expectEqualStrings("OK", res.status_line.reason_phrase);
    try std.testing.expectEqualStrings("nginx", res.getHeader("Server").?);
    try std.testing.expectEqualStrings("hello", res.body);
    try std.testing.expectEqualStrings(raw, res.raw);
    try std.testing.expect(res.isKeepAlive());
}

test "Line ending resilience: bare LF" {
    var parser = RequestParser.init();
    const raw = "GET /test HTTP/1.1\nHost: example.com\n\n";
    const req = (try parser.parse(raw)).?;

    try std.testing.expectEqual(Method.GET, req.request_line.method);
    try std.testing.expectEqualStrings("/test", req.request_line.target);
    try std.testing.expectEqualStrings("example.com", req.getHeader("Host").?);
}

test "Chunk extensions and trailers" {
    var parser = RequestParser.init();
    const raw = "POST /upload HTTP/1.1\r\nHost: test.io\r\nTransfer-Encoding: chunked\r\n\r\n5;foo=bar\r\nhello\r\n0\r\nChecksum: xyz\r\n\r\n";
    const req = (try parser.parse(raw)).?;

    try std.testing.expectEqual(Method.POST, req.request_line.method);
    try std.testing.expectEqualStrings("5;foo=bar\r\nhello\r\n0\r\nChecksum: xyz\r\n\r\n", req.body);
}

test "Response 204 No Content has empty body" {
    var parser = ResponseParser.init();
    const raw = "HTTP/1.1 204 No Content\r\nDate: Mon, 27 Jul 2026 12:00:00 GMT\r\n\r\n";
    const res = (try parser.parse(raw)).?;

    try std.testing.expectEqual(@as(u16, 204), res.status_line.status_code);
    try std.testing.expectEqualStrings("No Content", res.status_line.reason_phrase);
    try std.testing.expectEqual(@as(usize, 0), res.body.len);
}

test "Response stream until EOF" {
    var parser = ResponseParser.init();
    const raw = "HTTP/1.1 200 OK\r\nConnection: close\r\n\r\nstreaming payload data";

    // Without EOF, parse returns null (reading until close)
    try std.testing.expectEqual(@as(?Response, null), try parser.parse(raw));

    // With EOF, parseEof returns the completed response
    const res = (try parser.parseEof(raw)).?;
    try std.testing.expectEqual(@as(u16, 200), res.status_line.status_code);
    try std.testing.expectEqualStrings("streaming payload data", res.body);
    try std.testing.expect(!res.isKeepAlive());
}

test "CONNECT method parsing" {
    var parser = RequestParser.init();
    const raw = "CONNECT example.com:443 HTTP/1.1\r\nHost: example.com:443\r\n\r\n";
    const req = (try parser.parse(raw)).?;

    try std.testing.expectEqual(Method.CONNECT, req.request_line.method);
    try std.testing.expectEqualStrings("example.com:443", req.request_line.target);
    try std.testing.expectEqual(@as(usize, 0), req.body.len);
}

test "Error handling: Invalid Request Line" {
    var parser = RequestParser.init();
    const raw = "INVALID_REQUEST_LINE\r\n\r\n";
    try std.testing.expectError(error.InvalidRequestLine, parser.parse(raw));
}

test "Error handling: Invalid Header" {
    var parser = RequestParser.init();
    const raw = "GET / HTTP/1.1\r\nInvalidHeaderNoColon\r\n\r\n";
    try std.testing.expectError(error.InvalidHeader, parser.parse(raw));
}

test "Error handling: Invalid Content-Length" {
    var parser = RequestParser.init();
    const raw = "POST / HTTP/1.1\r\nHost: x.com\r\nContent-Length: not_a_number\r\n\r\n";
    try std.testing.expectError(error.InvalidContentLength, parser.parse(raw));
}

test "Error handling: Invalid Chunk Size" {
    var parser = RequestParser.init();
    const raw = "POST / HTTP/1.1\r\nHost: x.com\r\nTransfer-Encoding: chunked\r\n\r\nnot_hex\r\n";
    try std.testing.expectError(error.InvalidChunkSize, parser.parse(raw));
}

test "Error handling: Unsupported Version" {
    var parser = RequestParser.init();
    const raw = "GET / HTTP/3.0\r\nHost: example.com\r\n\r\n";
    try std.testing.expectError(error.UnsupportedVersion, parser.parse(raw));
}

test "Error handling: Too many headers" {
    var parser = RequestParser.init();
    var buf: [4096]u8 = undefined;
    var fbs = std.io.fixedBufferStream(&buf);
    const writer = fbs.writer();

    try writer.writeAll("GET / HTTP/1.1\r\n");
    var i: usize = 0;
    while (i < 65) : (i += 1) {
        try writer.print("X-Header-{d}: value\r\n", .{i});
    }
    try writer.writeAll("\r\n");

    try std.testing.expectError(error.TooManyHeaders, parser.parse(fbs.getWritten()));
}

test "Connection keep-alive checks" {
    var parser = RequestParser.init();

    // HTTP/1.0 defaults to close unless keep-alive
    const req1 = (try parser.parse("GET / HTTP/1.0\r\nHost: x.com\r\n\r\n")).?;
    try std.testing.expect(!req1.isKeepAlive());

    parser.reset();
    const req2 = (try parser.parse("GET / HTTP/1.0\r\nHost: x.com\r\nConnection: keep-alive\r\n\r\n")).?;
    try std.testing.expect(req2.isKeepAlive());

    // HTTP/1.1 defaults to keep-alive unless close
    parser.reset();
    const req3 = (try parser.parse("GET / HTTP/1.1\r\nHost: x.com\r\n\r\n")).?;
    try std.testing.expect(req3.isKeepAlive());

    parser.reset();
    const req4 = (try parser.parse("GET / HTTP/1.1\r\nHost: x.com\r\nConnection: close\r\n\r\n")).?;
    try std.testing.expect(!req4.isKeepAlive());
}

test "Method and HttpVersion asString and Custom Method" {
    try std.testing.expectEqualStrings("GET", Method.GET.asString(""));
    try std.testing.expectEqualStrings("POST", Method.POST.asString(""));
    try std.testing.expectEqualStrings("CUSTOM_METHOD", Method.CUSTOM.asString("CUSTOM_METHOD"));
    try std.testing.expectEqualStrings("HTTP/1.1", HttpVersion.http_1_1.asString());
    try std.testing.expectEqualStrings("HTTP/1.0", HttpVersion.http_1_0.asString());

    var parser = RequestParser.init();
    const raw = "PROPFIND /webdav HTTP/1.1\r\nHost: example.com\r\n\r\n";
    const req = (try parser.parse(raw)).?;
    try std.testing.expectEqual(Method.CUSTOM, req.request_line.method);
    try std.testing.expectEqualStrings("PROPFIND", req.request_line.raw_method);
    try std.testing.expectEqualStrings("PROPFIND", req.request_line.method.asString(req.request_line.raw_method));
}

test "Zero-copy pointer invariant verification" {
    var parser = RequestParser.init();
    const raw = "GET /resource/123 HTTP/1.1\r\nHost: test.internal\r\n\r\n";
    const req = (try parser.parse(raw)).?;

    // Pointer of raw_method, target, host header, and raw must be within raw's address range
    const raw_start = @intFromPtr(raw.ptr);
    const raw_end = raw_start + raw.len;

    const method_ptr = @intFromPtr(req.request_line.raw_method.ptr);
    try std.testing.expect(method_ptr >= raw_start and method_ptr < raw_end);

    const target_ptr = @intFromPtr(req.request_line.target.ptr);
    try std.testing.expect(target_ptr >= raw_start and target_ptr < raw_end);

    const host_val = req.getHeader("Host").?;
    const host_ptr = @intFromPtr(host_val.ptr);
    try std.testing.expect(host_ptr >= raw_start and host_ptr < raw_end);
}

test "Incremental chunked parsing across partial deliveries" {
    var parser = RequestParser.init();
    const part1 = "POST /chunked HTTP/1.1\r\nHost: example.com\r\nTransfer-Encoding: chunked\r\n\r\n4\r\nWi";
    const part2 = "POST /chunked HTTP/1.1\r\nHost: example.com\r\nTransfer-Encoding: chunked\r\n\r\n4\r\nWiki\r\n";
    const part3 = "POST /chunked HTTP/1.1\r\nHost: example.com\r\nTransfer-Encoding: chunked\r\n\r\n4\r\nWiki\r\n6\r\npedia \r\n0\r\n\r\n";

    try std.testing.expectEqual(@as(?Request, null), try parser.parse(part1));
    try std.testing.expectEqual(@as(?Request, null), try parser.parse(part2));
    const req = (try parser.parse(part3)).?;
    try std.testing.expectEqualStrings("4\r\nWiki\r\n6\r\npedia \r\n0\r\n\r\n", req.body);
}

test "Status line without reason phrase" {
    var parser = ResponseParser.init();
    const raw = "HTTP/1.1 200\r\nContent-Length: 0\r\n\r\n";
    const res = (try parser.parse(raw)).?;
    try std.testing.expectEqual(@as(u16, 200), res.status_line.status_code);
    try std.testing.expectEqualStrings("", res.status_line.reason_phrase);
}

test "Response 304 and 100 status codes have 0 body" {
    var parser = ResponseParser.init();
    const raw_304 = "HTTP/1.1 304 Not Modified\r\nETag: \"12345\"\r\n\r\n";
    const res_304 = (try parser.parse(raw_304)).?;
    try std.testing.expectEqual(@as(usize, 0), res_304.body.len);

    parser.reset();
    const raw_100 = "HTTP/1.1 100 Continue\r\n\r\n";
    const res_100 = (try parser.parse(raw_100)).?;
    try std.testing.expectEqual(@as(usize, 0), res_100.body.len);
}

test "Response chunked parsing" {
    var parser = ResponseParser.init();
    const raw = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n0\r\n\r\n";
    const res = (try parser.parse(raw)).?;
    try std.testing.expectEqualStrings("5\r\nhello\r\n0\r\n\r\n", res.body);
}

test "Reject header with whitespace before colon" {
    var parser = RequestParser.init();
    const raw = "GET /index.html HTTP/1.1\r\nHost : example.com\r\n\r\n";
    try std.testing.expectError(error.InvalidHeader, parser.parse(raw));
}

test "Reject oversized chunk size" {
    var parser = RequestParser.init();
    const raw = "POST /data HTTP/1.1\r\nHost: example.com\r\nTransfer-Encoding: chunked\r\n\r\nFFFFFF000\r\n";
    try std.testing.expectError(error.BodyTooLarge, parser.parse(raw));
}

test "Reject method longer than 16 chars" {
    var parser = RequestParser.init();
    const raw = "VERYLONGCUSTOMMETHODNAME / HTTP/1.1\r\nHost: example.com\r\n\r\n";
    try std.testing.expectError(error.InvalidRequestLine, parser.parse(raw));
}

// Spec 510 §4 (BUG-26): a HEAD response with Content-Length must complete
// after headers. The old parser waited for a body that never arrived.
test "Response parser: HEAD with Content-Length completes without a body" {

    const input = "HTTP/1.1 200 OK\r\n" ++
        "Content-Type: text/html\r\n" ++
        "Content-Length: 1234\r\n" ++
        "\r\n";

    var parser = ResponseParser.init();
    parser.no_body = true;
    const maybe = try parser.parse(input);
    const response = maybe orelse return error.ExpectedComplete;
    try std.testing.expectEqual(@as(u16, 200), response.status_line.status_code);
    try std.testing.expectEqual(@as(usize, 0), response.body.len);
    try std.testing.expectEqual(input.len, response.raw.len);
}

test "Response parser: HEAD with chunked encoding completes without a body" {

    const input = "HTTP/1.1 200 OK\r\n" ++
        "Transfer-Encoding: chunked\r\n" ++
        "\r\n";

    var parser = ResponseParser.init();
    parser.no_body = true;
    const maybe = try parser.parse(input);
    const response = maybe orelse return error.ExpectedComplete;
    try std.testing.expectEqual(@as(usize, 0), response.body.len);
}

// Spec 510 §9.1 (BUG-30): an origin-form request cloned from an HTTPS
// exchange must replay over TLS on port 443.
test "Repeater source: origin-form replay uses the captured scheme and port" {
    const allocator = std.testing.allocator;
    const serializer = @import("request_serializer.zig");
    

    const raw = "GET /api/session HTTP/1.1\r\n" ++
        "Host: api.target.local\r\n" ++
        "\r\n";

    const source = editable_mod.SourceTarget{ .scheme = .https, .host = "", .port = 443 };
    const res = serializer.prepareRequest(allocator, raw, source);
    switch (res) {
        .err => return error.UnexpectedValidationError,
        .ok => |prep| {
            defer {
                var mut_prep = prep;
                mut_prep.deinit();
            }
            try std.testing.expectEqual(editable_mod.Scheme.https, prep.scheme);
            try std.testing.expectEqual(@as(u16, 443), prep.port);
            try std.testing.expectEqualStrings("api.target.local", prep.host);
        },
    }
}
