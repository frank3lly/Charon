const std = @import("std");
const request_serializer = @import("request_serializer.zig");
const prepareRequest = request_serializer.prepareRequest;
const SourceTarget = request_serializer.SourceTarget;
const Scheme = request_serializer.Scheme;

const default_source: SourceTarget = .{
    .scheme = .http,
    .host = "127.0.0.1",
    .port = 80,
};

test "Golden serialization: Content-Length correction and retention of first location" {
    const allocator = std.testing.allocator;

    // Existing Content-Length (999) corrected to actual body length (11) at same position
    const input =
        "POST /submit HTTP/1.1\r\n" ++
        "Host: example.com\r\n" ++
        "Content-Length: 999\r\n" ++
        "User-Agent: test\r\n" ++
        "\r\n" ++
        "hello world";

    const res = prepareRequest(allocator, input, default_source);
    try std.testing.expect(res == .ok);
    var prep = res.ok;
    defer prep.deinit();

    const expected_wire =
        "POST /submit HTTP/1.1\r\n" ++
        "Host: example.com\r\n" ++
        "Content-Length: 11\r\n" ++
        "User-Agent: test\r\n" ++
        "\r\n" ++
        "hello world";

    try std.testing.expectEqualStrings(expected_wire, prep.wire);
    try std.testing.expectEqualStrings("example.com", prep.host);
    try std.testing.expectEqual(@as(u16, 80), prep.port);
    try std.testing.expectEqualStrings("/submit", prep.origin_target);
    try std.testing.expectEqual(@as(usize, expected_wire.len - 11), prep.body_offset);
}

test "Golden serialization: POST empty body emits 0; GET empty body omits length" {
    const allocator = std.testing.allocator;

    // POST with empty body and no Content-Length submitted -> Content-Length: 0 added at end of headers
    const post_input =
        "POST /api/action HTTP/1.1\r\n" ++
        "Host: example.com\r\n" ++
        "\r\n";

    const r_post = prepareRequest(allocator, post_input, default_source);
    try std.testing.expect(r_post == .ok);
    var p_post = r_post.ok;
    defer p_post.deinit();

    const expected_post =
        "POST /api/action HTTP/1.1\r\n" ++
        "Host: example.com\r\n" ++
        "Content-Length: 0\r\n" ++
        "\r\n";
    try std.testing.expectEqualStrings(expected_post, p_post.wire);

    // GET with empty body -> Content-Length omitted completely
    const get_input =
        "GET /index.html HTTP/1.1\r\n" ++
        "Host: example.com\r\n" ++
        "Content-Length: 42\r\n" ++
        "\r\n";

    const r_get = prepareRequest(allocator, get_input, default_source);
    try std.testing.expect(r_get == .ok);
    var p_get = r_get.ok;
    defer p_get.deinit();

    const expected_get =
        "GET /index.html HTTP/1.1\r\n" ++
        "Host: example.com\r\n" ++
        "\r\n";
    try std.testing.expectEqualStrings(expected_get, p_get.wire);
}

test "Golden serialization: Absolute target converted to origin target and Host normalized" {
    const allocator = std.testing.allocator;

    // Absolute URI with port 8080 (non-default for http) -> normalized Host includes :8080
    const input =
        "GET http://myhost.org:8080/api/items?q=1 HTTP/1.1\r\n" ++
        "Host: myhost.org:8080\r\n" ++
        "Accept: text/plain\r\n" ++
        "\r\n";

    const res = prepareRequest(allocator, input, default_source);
    try std.testing.expect(res == .ok);
    var prep = res.ok;
    defer prep.deinit();

    const expected_wire =
        "GET /api/items?q=1 HTTP/1.1\r\n" ++
        "Host: myhost.org:8080\r\n" ++
        "Accept: text/plain\r\n" ++
        "\r\n";

    try std.testing.expectEqualStrings(expected_wire, prep.wire);
    try std.testing.expectEqualStrings("myhost.org", prep.host);
    try std.testing.expectEqual(@as(u16, 8080), prep.port);
    try std.testing.expectEqualStrings("/api/items?q=1", prep.origin_target);

    // Absolute URI with default port 80 -> normalized Host omits :80
    const input2 =
        "GET http://example.com/ HTTP/1.1\r\n" ++
        "Host: example.com\r\n" ++
        "\r\n";

    const res2 = prepareRequest(allocator, input2, default_source);
    try std.testing.expect(res2 == .ok);
    var prep2 = res2.ok;
    defer prep2.deinit();

    const expected_wire2 =
        "GET / HTTP/1.1\r\n" ++
        "Host: example.com\r\n" ++
        "\r\n";
    try std.testing.expectEqualStrings(expected_wire2, prep2.wire);
}

test "Golden serialization: Proxy headers stripped and binary body preserved byte-for-byte" {
    const allocator = std.testing.allocator;

    const binary_body = "Line1\r\n\x00\xff\xfe\x01\r\nLine2\x00";

    var input = std.ArrayList(u8).init(allocator);
    defer input.deinit();

    try input.appendSlice(
        "POST /upload HTTP/1.1\r\n" ++
            "Host: files.example.com\r\n" ++
            "Proxy-Connection: Keep-Alive\r\n" ++
            "Proxy-Authorization: Basic c2VjcmV0\r\n" ++
            "X-Custom: header\r\n" ++
            "\r\n",
    );
    try input.appendSlice(binary_body);

    const res = prepareRequest(allocator, input.items, default_source);
    try std.testing.expect(res == .ok);
    var prep = res.ok;
    defer prep.deinit();

    var expected = std.ArrayList(u8).init(allocator);
    defer expected.deinit();

    try expected.writer().print(
        "POST /upload HTTP/1.1\r\n" ++
            "Host: files.example.com\r\n" ++
            "X-Custom: header\r\n" ++
            "Content-Length: {d}\r\n" ++
            "\r\n",
        .{binary_body.len},
    );
    try expected.appendSlice(binary_body);

    try std.testing.expectEqualStrings(expected.items, prep.wire);
    try std.testing.expectEqualStrings(binary_body, prep.wire[prep.body_offset..]);
}
