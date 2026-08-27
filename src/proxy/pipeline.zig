const std = @import("std");
const types = @import("../http/types.zig");
const upstream = @import("../net/upstream.zig");

pub const UpstreamTarget = upstream.UpstreamTarget;
pub const Request = types.Request;

pub fn serializeUpstreamRequest(
    allocator: std.mem.Allocator,
    req: Request,
    target: UpstreamTarget,
) ![]const u8 {
    var out = std.ArrayList(u8).init(allocator);
    errdefer out.deinit();

    const writer = out.writer();

    // 1. Write Request Line in origin form: e.g. "GET /path HTTP/1.1\r\n"
    try writer.print("{s} {s} HTTP/1.1\r\n", .{
        req.request_line.raw_method,
        target.path,
    });

    // 2. Write Headers (filtering out proxy headers)
    var host_written = false;
    for (req.headers) |h| {
        // Strip proxy headers
        if (h.is("Proxy-Connection") or h.is("Proxy-Authorization")) {
            continue;
        }

        if (h.is("Host")) {
            try writer.print("Host: {s}\r\n", .{target.host});
            host_written = true;
        } else {
            try writer.print("{s}: {s}\r\n", .{ h.name, h.value });
        }
    }

    if (!host_written) {
        try writer.print("Host: {s}\r\n", .{target.host});
    }

    // End of headers
    try writer.writeAll("\r\n");

    // 3. Append Body
    if (req.body.len > 0) {
        try writer.writeAll(req.body);
    }

    return out.toOwnedSlice();
}

pub fn sendBadGateway(client_fd: i32, message: []const u8) void {
    var buf: [512]u8 = undefined;
    const body = message;
    const response = std.fmt.bufPrint(&buf,
        "HTTP/1.1 502 Bad Gateway\r\n" ++
            "Server: Charon/0.1.0\r\n" ++
            "Content-Type: text/plain; charset=utf-8\r\n" ++
            "Content-Length: {d}\r\n" ++
            "Connection: close\r\n" ++
            "\r\n" ++
            "{s}",
        .{ body.len, body },
    ) catch return;

    _ = std.posix.write(client_fd, response) catch {};
}

pub fn sendGatewayTimeout(client_fd: i32) void {
    const body = "Gateway Timeout (Charon)\n";
    const response =
        "HTTP/1.1 504 Gateway Timeout\r\n" ++
        "Server: Charon/0.1.0\r\n" ++
        "Content-Type: text/plain; charset=utf-8\r\n" ++
        "Content-Length: " ++ std.fmt.comptimePrint("{d}", .{body.len}) ++ "\r\n" ++
        "Connection: close\r\n" ++
        "\r\n" ++
        body;

    _ = std.posix.write(client_fd, response) catch {};
}

pub fn processConnection(
    listener: anytype,
    conn: anytype,
    event_ring: anytype,
) void {
    if (conn.state != .reading_request or conn.buf_len == 0) return;

    var req_parser = @import("../http/request_parser.zig").RequestParser.init();
    const maybe_req = req_parser.parse(conn.buf[0..conn.buf_len]) catch |err| {
        std.log.warn("Invalid HTTP request on conn #{d}: {}", .{ conn.id, err });
        sendBadGateway(conn.client_fd, "Invalid HTTP Request");
        listener.closeConnection(conn);
        return;
    };

    if (maybe_req) |req| {
        var ev = @import("../event/event.zig").Event.init();
        ev.timestamp_ns = std.time.nanoTimestamp();
        ev.setMethod(req.request_line.raw_method);
        ev.setHost(req.getHeader("Host") orelse "");
        ev.setPath(req.request_line.target);
        ev.direction = .request;
        ev.state = .passthrough;
        ev.req_body_len = req.body.len;

        // Resolve upstream target
        const target = UpstreamTarget.parse(conn.arena.allocator(), req.request_line.target, req.getHeader("Host")) catch |err| {
            std.log.warn("Cannot parse upstream target: {}", .{err});
            sendBadGateway(conn.client_fd, "Missing or invalid Host header");
            ev.status = 502;
            event_ring.publish(ev);
            listener.closeConnection(conn);
            return;
        };

        // Resolve DNS and forward
        const upstream_addr = upstream.resolveHost(conn.arena.allocator(), target.host, target.port) catch |err| {
            std.log.warn("DNS resolution failed for {s}: {}", .{ target.host, err });
            sendBadGateway(conn.client_fd, "DNS resolution failed");
            ev.status = 502;
            event_ring.publish(ev);
            listener.closeConnection(conn);
            return;
        };

        const upstream_sock = upstream.startConnectUpstream(upstream_addr) catch |err| {
            std.log.warn("Upstream connect failed to {s}:{d}: {}", .{ target.host, target.port, err });
            sendBadGateway(conn.client_fd, "Upstream connection failed");
            ev.status = 502;
            event_ring.publish(ev);
            listener.closeConnection(conn);
            return;
        };

        conn.upstream_fd = upstream_sock;
        conn.upstream_addr = upstream_addr;

        // Serialize origin-form request
        const serialized = serializeUpstreamRequest(conn.arena.allocator(), req, target) catch {
            sendBadGateway(conn.client_fd, "Failed to serialize request");
            listener.closeConnection(conn);
            return;
        };

        // Send serialized request to upstream
        _ = std.posix.write(upstream_sock, serialized) catch {};

        // Read response from upstream
        var res_buf: [65536]u8 = undefined;
        const res_bytes = std.posix.read(upstream_sock, &res_buf) catch 0;
        if (res_bytes > 0) {
            var res_parser = @import("../http/response_parser.zig").ResponseParser.init();
            if (res_parser.parse(res_buf[0..res_bytes]) catch null) |res| {
                ev.status = res.status_line.status_code;
                ev.res_body_len = res.body.len;
            } else {
                ev.status = 200;
                ev.res_body_len = res_bytes;
            }
            // Forward response back to client
            _ = std.posix.write(conn.client_fd, res_buf[0..res_bytes]) catch {};
        }

        event_ring.publish(ev);
        listener.closeConnection(conn);
    }
}
