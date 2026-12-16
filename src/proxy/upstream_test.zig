const std = @import("std");
const upstream = @import("../net/upstream.zig");
const pipeline = @import("pipeline.zig");
const request_parser = @import("../http/request_parser.zig");

const UpstreamTarget = upstream.UpstreamTarget;
const serializeUpstreamRequest = pipeline.serializeUpstreamRequest;
const sendBadGateway = pipeline.sendBadGateway;
const sendGatewayTimeout = pipeline.sendGatewayTimeout;

test "Parse UpstreamTarget from absolute URI" {
    const allocator = std.testing.allocator;
    const uri = "http://example.com:8080/api/v1/resource?id=123";
    const target = try UpstreamTarget.parse(allocator, uri, null);

    try std.testing.expectEqualStrings("example.com", target.host);
    try std.testing.expectEqual(@as(u16, 8080), target.port);
    try std.testing.expectEqualStrings("/api/v1/resource?id=123", target.path);
}

test "Parse UpstreamTarget from relative URI and Host header" {
    const allocator = std.testing.allocator;
    const uri = "/index.html";
    const host_hdr = "my-site.org";
    const target = try UpstreamTarget.parse(allocator, uri, host_hdr);

    try std.testing.expectEqualStrings("my-site.org", target.host);
    try std.testing.expectEqual(@as(u16, 80), target.port);
    try std.testing.expectEqualStrings("/index.html", target.path);
}

test "Parse UpstreamTarget from relative URI and Host header with custom port" {
    const allocator = std.testing.allocator;
    const uri = "/api";
    const host_hdr = "internal.corp:9000";
    const target = try UpstreamTarget.parse(allocator, uri, host_hdr);

    try std.testing.expectEqualStrings("internal.corp", target.host);
    try std.testing.expectEqual(@as(u16, 9000), target.port);
    try std.testing.expectEqualStrings("/api", target.path);
}

test "Parse UpstreamTarget without host header returns MissingHost" {
    const allocator = std.testing.allocator;
    const uri = "/index.html";
    try std.testing.expectError(error.MissingHost, UpstreamTarget.parse(allocator, uri, null));
}

test "Rewrite request strips Proxy-Connection and rewrites request line" {
    const allocator = std.testing.allocator;
    var req_parser = request_parser.RequestParser.init();
    const raw_req = "GET http://example.com/foo HTTP/1.1\r\nHost: example.com\r\nProxy-Connection: keep-alive\r\nProxy-Authorization: Basic abc\r\nUser-Agent: test\r\n\r\n";
    const req = (try req_parser.parse(raw_req)).?;

    const target = try UpstreamTarget.parse(allocator, req.request_line.target, req.getHeader("Host"));
    const rewritten = try serializeUpstreamRequest(allocator, req, target);
    defer allocator.free(rewritten);

    try std.testing.expect(std.mem.startsWith(u8, rewritten, "GET /foo HTTP/1.1\r\n"));
    try std.testing.expect(std.mem.indexOf(u8, rewritten, "Proxy-Connection") == null);
    try std.testing.expect(std.mem.indexOf(u8, rewritten, "Proxy-Authorization") == null);
    try std.testing.expect(std.mem.indexOf(u8, rewritten, "Host: example.com\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, rewritten, "User-Agent: test\r\n") != null);
}

test "Rewrite request preserves POST body" {
    const allocator = std.testing.allocator;
    var req_parser = request_parser.RequestParser.init();
    const raw_req = "POST http://api.server.io/upload HTTP/1.1\r\nHost: api.server.io\r\nContent-Length: 11\r\n\r\nHELLO WORLD";
    const req = (try req_parser.parse(raw_req)).?;

    const target = try UpstreamTarget.parse(allocator, req.request_line.target, req.getHeader("Host"));
    const rewritten = try serializeUpstreamRequest(allocator, req, target);
    defer allocator.free(rewritten);

    try std.testing.expect(std.mem.startsWith(u8, rewritten, "POST /upload HTTP/1.1\r\n"));
    try std.testing.expect(std.mem.endsWith(u8, rewritten, "HELLO WORLD"));
}

test "Resolve host with IPv4 literal" {
    const allocator = std.testing.allocator;
    const addr = try upstream.resolveHost(allocator, "127.0.0.1", 8080);
    try std.testing.expectEqual(@as(u16, 8080), addr.getPort());
}

test "Non-blocking upstream connect to loopback" {
    // Spin up a dummy listener on ephemeral port
    var server_addr = try std.net.Address.parseIp4("127.0.0.1", 0);
    const listen_sock = try std.posix.socket(std.posix.AF.INET, std.posix.SOCK.STREAM | std.posix.SOCK.NONBLOCK, std.posix.IPPROTO.TCP);
    defer std.posix.close(listen_sock);

    try std.posix.bind(listen_sock, &server_addr.any, server_addr.getOsSockLen());
    try std.posix.listen(listen_sock, 16);

    var storage: std.posix.sockaddr.storage = undefined;
    var len: std.posix.socklen_t = @sizeOf(std.posix.sockaddr.storage);
    try std.posix.getsockname(listen_sock, @ptrCast(&storage), &len);
    const bound_addr = std.net.Address.initPosix(@ptrCast(&storage));

    // Connect non-blocking
    const client_sock = try upstream.startConnectUpstream(bound_addr);
    defer std.posix.close(client_sock);

    try std.testing.expect(client_sock >= 0);
    try upstream.checkConnectResult(client_sock);
}

test "Synthetic 502 Bad Gateway and 504 Gateway Timeout responses" {
    const fds = try std.posix.pipe();
    defer {
        std.posix.close(fds[0]);
        std.posix.close(fds[1]);
    }

    sendBadGateway(fds[1], "DNS resolution failed");
    var buf: [512]u8 = undefined;
    var n = try std.posix.read(fds[0], &buf);
    try std.testing.expect(std.mem.startsWith(u8, buf[0..n], "HTTP/1.1 502 Bad Gateway"));
    try std.testing.expect(std.mem.indexOf(u8, buf[0..n], "DNS resolution failed") != null);

    sendGatewayTimeout(fds[1]);
    n = try std.posix.read(fds[0], &buf);
    try std.testing.expect(std.mem.startsWith(u8, buf[0..n], "HTTP/1.1 504 Gateway Timeout"));
}
test "authority parser validates ports and supports bracketed IPv6" {
    const ipv6 = try upstream.parseAuthority("[::1]:8443", 443);
    try std.testing.expectEqualStrings("::1", ipv6.host);
    try std.testing.expectEqual(@as(u16, 8443), ipv6.port);

    try std.testing.expectError(error.InvalidPort, upstream.parseAuthority("example.com:not-a-port", 443));
    try std.testing.expectError(error.InvalidPort, upstream.parseAuthority("example.com:", 443));
    try std.testing.expectError(error.InvalidHost, upstream.parseAuthority("::1", 443));
}

test "absolute URI preserves query-only targets and custom Host port" {
    const allocator = std.testing.allocator;
    var parser = request_parser.RequestParser.init();
    const raw = "GET http://example.com:8080?debug=1 HTTP/1.1\r\nHost: ignored.test\r\n\r\n";
    const request = (try parser.parse(raw)).?;
    const target = try UpstreamTarget.parse(allocator, request.request_line.target, request.getHeader("Host"));
    defer if (target.path.ptr != request.request_line.target.ptr) allocator.free(target.path);

    try std.testing.expectEqualStrings("/?debug=1", target.path);
    const rewritten = try serializeUpstreamRequest(allocator, request, target);
    defer allocator.free(rewritten);
    try std.testing.expect(std.mem.indexOf(u8, rewritten, "Host: example.com:8080\r\n") != null);
}
