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

pub const ConnectHandler = @import("connect.zig").ConnectHandler;

pub fn sendBadGateway(target: anytype, message: []const u8) void {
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

    const T = @TypeOf(target);
    if (T == i32 or T == comptime_int) {
        _ = std.posix.write(target, response) catch {};
    } else {
        if (target.is_tls and target.tls_client_ctx != null) {
            const s = @import("../tls/mod.zig").TlsStream{
                .ctx = target.tls_client_ctx.?,
                .fd = target.client_fd,
            };
            _ = s.write(response) catch {};
        } else {
            _ = std.posix.write(target.client_fd, response) catch {};
        }
    }
}

pub fn sendGatewayTimeout(target: anytype) void {
    const body = "Gateway Timeout (Charon)\n";
    const response =
        "HTTP/1.1 504 Gateway Timeout\r\n" ++
        "Server: Charon/0.1.0\r\n" ++
        "Content-Type: text/plain; charset=utf-8\r\n" ++
        "Content-Length: " ++ std.fmt.comptimePrint("{d}", .{body.len}) ++ "\r\n" ++
        "Connection: close\r\n" ++
        "\r\n" ++
        body;

    const T = @TypeOf(target);
    if (T == i32 or T == comptime_int) {
        _ = std.posix.write(target, response) catch {};
    } else {
        if (target.is_tls and target.tls_client_ctx != null) {
            const s = @import("../tls/mod.zig").TlsStream{
                .ctx = target.tls_client_ctx.?,
                .fd = target.client_fd,
            };
            _ = s.write(response) catch {};
        } else {
            _ = std.posix.write(target.client_fd, response) catch {};
        }
    }
}

pub fn processConnection(
    listener: anytype,
    conn: anytype,
    event_ring: anytype,
) void {
    // 1. Advance TLS handshake states if active
    if (conn.state == .connect_received) {
        _ = ConnectHandler.tryInitServerTls(conn, conn.arena.allocator()) catch |err| {
            std.log.warn("Failed to init server TLS on conn #{d}: {}", .{ conn.id, err });
            listener.closeConnection(conn);
            return;
        };
    }

    if (conn.state == .tls_handshake_client) {
        const done = ConnectHandler.advanceClientHandshake(conn) catch |err| {
            std.log.warn("Client TLS handshake error on conn #{d}: {}", .{ conn.id, err });
            listener.closeConnection(conn);
            return;
        };
        if (!done) return;
    }

    if (conn.state == .tls_handshake_upstream) {
        const done = ConnectHandler.advanceUpstreamHandshake(conn) catch |err| {
            std.log.warn("Upstream TLS handshake error on conn #{d}: {}", .{ conn.id, err });
            listener.closeConnection(conn);
            return;
        };
        if (!done) return;
    }

    if (conn.state != .reading_request) return;

    // 2. Read decrypted bytes if TLS is active on client connection
    if (conn.is_tls and conn.tls_client_ctx != null) {
        const client_stream = @import("../tls/mod.zig").TlsStream{
            .ctx = conn.tls_client_ctx.?,
            .fd = conn.client_fd,
        };
        if (conn.buf_len < conn.buf.len) {
            const read_bytes = client_stream.read(conn.buf[conn.buf_len..]) catch |err| switch (err) {
                error.ReadWouldBlock, error.WriteWouldBlock => 0,
                else => {
                    listener.closeConnection(conn);
                    return;
                },
            };
            conn.buf_len += read_bytes;
        }
    }

    if (conn.buf_len == 0) return;

    var req_parser = @import("../http/request_parser.zig").RequestParser.init();
    const maybe_req = req_parser.parse(conn.buf[0..conn.buf_len]) catch |err| {
        std.log.warn("Invalid HTTP request on conn #{d}: {}", .{ conn.id, err });
        sendBadGateway(conn, "Invalid HTTP Request");
        listener.closeConnection(conn);
        return;
    };

    if (maybe_req) |req| {
        // Intercept HTTP CONNECT method
        if (std.mem.eql(u8, req.request_line.raw_method, "CONNECT")) {
            var ev = @import("../event/event.zig").Event.init();
            ev.id = conn.id;
            ev.timestamp_ns = std.time.nanoTimestamp();
            ev.setMethod(req.request_line.raw_method);
            ev.setHost(req.getHeader("Host") orelse req.request_line.target);
            ev.setPath(req.request_line.target);
            ev.direction = .request;
            ev.state = .intercepted;
            ev.status = 200;
            event_ring.publish(ev);

            ConnectHandler.handleConnectWithTarget(conn, req.request_line.target) catch |err| {
                std.log.warn("Failed to handle CONNECT: {}", .{err});
                listener.closeConnection(conn);
                return;
            };
            return;
        }

        var ev = @import("../event/event.zig").Event.init();
        ev.id = conn.id;
        ev.timestamp_ns = std.time.nanoTimestamp();
        ev.setMethod(req.request_line.raw_method);
        ev.setHost(req.getHeader("Host") orelse conn.getTargetHost());
        ev.setPath(req.request_line.target);
        ev.direction = .request;
        ev.state = if (conn.is_tls) .intercepted else .passthrough;
        ev.req_body_len = req.body.len;

        var target: UpstreamTarget = undefined;
        if (conn.is_tls) {
            target = .{
                .host = conn.getTargetHost(),
                .port = conn.target_port,
                .path = req.request_line.target,
            };
        } else {
            target = UpstreamTarget.parse(conn.arena.allocator(), req.request_line.target, req.getHeader("Host")) catch |err| {
                std.log.warn("Cannot parse upstream target: {}", .{err});
                sendBadGateway(conn, "Missing or invalid Host header");
                ev.status = 502;
                event_ring.publish(ev);
                listener.closeConnection(conn);
                return;
            };

            const upstream_addr = upstream.resolveHost(conn.arena.allocator(), target.host, target.port) catch |err| {
                std.log.warn("DNS resolution failed for {s}: {}", .{ target.host, err });
                sendBadGateway(conn, "DNS resolution failed");
                ev.status = 502;
                event_ring.publish(ev);
                listener.closeConnection(conn);
                return;
            };

            const upstream_sock = upstream.startConnectUpstream(upstream_addr) catch |err| {
                std.log.warn("Upstream connect failed to {s}:{d}: {}", .{ target.host, target.port, err });
                sendBadGateway(conn, "Upstream connection failed");
                ev.status = 502;
                event_ring.publish(ev);
                listener.closeConnection(conn);
                return;
            };

            conn.upstream_fd = upstream_sock;
            conn.upstream_addr = upstream_addr;
        }

        // Serialize origin-form request
        const serialized = serializeUpstreamRequest(conn.arena.allocator(), req, target) catch {
            sendBadGateway(conn, "Failed to serialize request");
            listener.closeConnection(conn);
            return;
        };

        // Forward request and read response
        if (conn.is_tls and conn.tls_upstream_ctx != null) {
            const up_stream = @import("../tls/mod.zig").TlsStream{
                .ctx = conn.tls_upstream_ctx.?,
                .fd = conn.upstream_fd,
            };
            _ = up_stream.write(serialized) catch {};

            var res_buf: [65536]u8 = undefined;
            const res_bytes = up_stream.read(&res_buf) catch 0;
            if (res_bytes > 0) {
                var res_parser = @import("../http/response_parser.zig").ResponseParser.init();
                if (res_parser.parse(res_buf[0..res_bytes]) catch null) |res| {
                    ev.status = res.status_line.status_code;
                    ev.res_body_len = res.body.len;
                } else {
                    ev.status = 200;
                    ev.res_body_len = res_bytes;
                }
                const client_stream = @import("../tls/mod.zig").TlsStream{
                    .ctx = conn.tls_client_ctx.?,
                    .fd = conn.client_fd,
                };
                _ = client_stream.write(res_buf[0..res_bytes]) catch {};
            }
        } else {
            _ = std.posix.write(conn.upstream_fd, serialized) catch {};

            var res_buf: [65536]u8 = undefined;
            const res_bytes = std.posix.read(conn.upstream_fd, &res_buf) catch 0;
            if (res_bytes > 0) {
                var res_parser = @import("../http/response_parser.zig").ResponseParser.init();
                if (res_parser.parse(res_buf[0..res_bytes]) catch null) |res| {
                    ev.status = res.status_line.status_code;
                    ev.res_body_len = res.body.len;
                } else {
                    ev.status = 200;
                    ev.res_body_len = res_bytes;
                }
                _ = std.posix.write(conn.client_fd, res_buf[0..res_bytes]) catch {};
            }
        }

        ev.duration_ns = @intCast(@max(0, std.time.nanoTimestamp() - ev.timestamp_ns));
        event_ring.publish(ev);
        listener.closeConnection(conn);
    }
}
