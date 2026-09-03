const std = @import("std");
const types = @import("../http/types.zig");
const upstream = @import("../net/upstream.zig");

pub const UpstreamTarget = upstream.UpstreamTarget;
pub const Request = types.Request;


fn writeHostHeader(writer: anytype, target: UpstreamTarget) !void {
    const is_ipv6 = std.mem.indexOfScalar(u8, target.host, ':') != null;
    const default_port = target.port == 80 or target.port == 443;
    if (is_ipv6 and default_port) {
        try writer.print("Host: [{s}]\r\n", .{target.host});
    } else if (is_ipv6) {
        try writer.print("Host: [{s}]:{d}\r\n", .{ target.host, target.port });
    } else if (default_port) {
        try writer.print("Host: {s}\r\n", .{target.host});
    } else {
        try writer.print("Host: {s}:{d}\r\n", .{ target.host, target.port });
    }
}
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
            try writeHostHeader(writer, target);
            host_written = true;
        } else {
            try writer.print("{s}: {s}\r\n", .{ h.name, h.value });
        }
    }

    if (!host_written) {
        try writeHostHeader(writer, target);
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

const ReadResult = struct {
    bytes: usize = 0,
    eof: bool = false,
};

fn discardPeekedBytes(fd: std.posix.fd_t, count: usize) !void {
    var remaining = count;
    var scratch: [2048]u8 = undefined;
    while (remaining > 0) {
        const n = try std.posix.read(fd, scratch[0..@min(remaining, scratch.len)]);
        if (n == 0) return error.ConnectionClosed;
        remaining -= n;
    }
}

fn writeUpstream(conn: anytype) !bool {
    const pending = conn.pending_write[conn.write_offset..];
    const n = if (conn.is_tls)
        (@import("../tls/mod.zig").TlsStream{
            .ctx = conn.tls_upstream_ctx orelse return error.NoUpstreamTls,
            .fd = conn.upstream_fd,
        }).write(pending) catch |err| switch (err) {
            error.ReadWouldBlock, error.WriteWouldBlock => return false,
            else => return err,
        }
    else
        std.posix.write(conn.upstream_fd, pending) catch |err| switch (err) {
            error.WouldBlock => return false,
            else => return err,
        };

    conn.write_offset += n;
    conn.last_activity_ns = std.time.nanoTimestamp();
    return conn.write_offset == conn.pending_write.len;
}

fn readUpstream(conn: anytype) !ReadResult {
    if (conn.buf_len == conn.buf.len) return error.ResponseTooLarge;
    const destination = conn.buf[conn.buf_len..];
    const n = if (conn.is_tls)
        (@import("../tls/mod.zig").TlsStream{
            .ctx = conn.tls_upstream_ctx orelse return error.NoUpstreamTls,
            .fd = conn.upstream_fd,
        }).read(destination) catch |err| switch (err) {
            error.ReadWouldBlock, error.WriteWouldBlock => return .{},
            error.ConnectionClosed => return .{ .eof = true },
            else => return err,
        }
    else
        std.posix.read(conn.upstream_fd, destination) catch |err| switch (err) {
            error.WouldBlock => return .{},
            else => return err,
        };

    if (n == 0) return .{ .eof = true };
    conn.buf_len += n;
    conn.last_activity_ns = std.time.nanoTimestamp();
    return .{ .bytes = n };
}

fn writeClient(conn: anytype) !bool {
    const pending = conn.buf[conn.write_offset..conn.buf_len];
    const n = if (conn.is_tls)
        (@import("../tls/mod.zig").TlsStream{
            .ctx = conn.tls_client_ctx orelse return error.NoClientTls,
            .fd = conn.client_fd,
        }).write(pending) catch |err| switch (err) {
            error.ReadWouldBlock, error.WriteWouldBlock => return false,
            else => return err,
        }
    else
        std.posix.write(conn.client_fd, pending) catch |err| switch (err) {
            error.WouldBlock => return false,
            else => return err,
        };

    conn.write_offset += n;
    conn.last_activity_ns = std.time.nanoTimestamp();
    return conn.write_offset == conn.buf_len;
}

fn failConnection(listener: anytype, conn: anytype, message: []const u8) void {
    sendBadGateway(conn, message);
    listener.closeConnection(conn);
}

pub fn processConnection(
    listener: anytype,
    conn: anytype,
    event_ring: anytype,
) void {
    if (conn.state == .idle or conn.state == .closing) return;

    if (conn.state == .connect_received) {
        _ = ConnectHandler.tryInitServerTls(conn, conn.arena.allocator()) catch |err| {
            std.log.warn("Failed to initialize downstream TLS on conn #{d}: {}", .{ conn.id, err });
            listener.closeConnection(conn);
            return;
        };
        return;
    }

    if (conn.state == .tls_handshake_client) {
        const done = ConnectHandler.advanceClientHandshake(conn) catch |err| {
            std.log.warn("Downstream TLS handshake failed on conn #{d}: {}", .{ conn.id, err });
            listener.closeConnection(conn);
            return;
        };
        if (!done) return;
    }

    if (conn.state == .tls_handshake_upstream) {
        const done = ConnectHandler.advanceUpstreamHandshake(conn) catch |err| {
            std.log.warn("Upstream TLS handshake failed on conn #{d}: {}", .{ conn.id, err });
            failConnection(listener, conn, "Upstream TLS handshake failed");
            return;
        };
        if (!done) return;
    }

    if (conn.state == .forwarding_to_upstream) {
        const complete = writeUpstream(conn) catch |err| {
            std.log.warn("Upstream write failed on conn #{d}: {}", .{ conn.id, err });
            failConnection(listener, conn, "Upstream write failed");
            return;
        };
        if (complete) {
            conn.buf_len = 0;
            conn.write_offset = 0;
            conn.state = .reading_response;
        }
        return;
    }

    if (conn.state == .reading_response) {
        const result = readUpstream(conn) catch |err| {
            std.log.warn("Upstream read failed on conn #{d}: {}", .{ conn.id, err });
            failConnection(listener, conn, "Upstream response exceeded the Stage 100 capture limit");
            return;
        };
        if (result.bytes == 0 and !result.eof) return;

        var parser = @import("../http/response_parser.zig").ResponseParser.init();
        const maybe_response = if (result.eof)
            parser.parseEof(conn.buf[0..conn.buf_len]) catch null
        else
            parser.parse(conn.buf[0..conn.buf_len]) catch null;

        if (maybe_response) |response| {
            conn.current_event.status = response.status_line.status_code;
            conn.current_event.res_body_len = response.body.len;
            if (response.getHeader("Content-Type")) |value| conn.current_event.setContentType(value);
            conn.buf_len = response.raw.len;
            conn.write_offset = 0;
            conn.state = .forwarding_to_client;
        } else if (result.eof) {
            failConnection(listener, conn, "Incomplete upstream response");
        }
        return;
    }

    if (conn.state == .forwarding_to_client) {
        const complete = writeClient(conn) catch |err| {
            std.log.warn("Client write failed on conn #{d}: {}", .{ conn.id, err });
            listener.closeConnection(conn);
            return;
        };
        if (complete) {
            if (conn.has_current_event) {
                conn.current_event.duration_ns = @intCast(@max(0, std.time.nanoTimestamp() - conn.current_event.timestamp_ns));
                event_ring.publish(conn.current_event);
            }
            listener.closeConnection(conn);
        }
        return;
    }

    if (conn.state != .reading_request) return;

    if (conn.is_tls and conn.tls_client_ctx != null and conn.buf_len < conn.buf.len) {
        const stream = @import("../tls/mod.zig").TlsStream{
            .ctx = conn.tls_client_ctx.?,
            .fd = conn.client_fd,
        };
        const n = stream.read(conn.buf[conn.buf_len..]) catch |err| switch (err) {
            error.ReadWouldBlock, error.WriteWouldBlock => return,
            else => {
                listener.closeConnection(conn);
                return;
            },
        };
        if (n == 0) return;
        conn.buf_len += n;
        conn.last_activity_ns = std.time.nanoTimestamp();
    }

    if (conn.buf_len == 0) return;

    var request_parser = @import("../http/request_parser.zig").RequestParser.init();
    const maybe_request = request_parser.parse(conn.buf[0..conn.buf_len]) catch |err| {
        std.log.warn("Invalid HTTP request on conn #{d}: {}", .{ conn.id, err });
        failConnection(listener, conn, "Invalid HTTP request");
        return;
    };
    const request = maybe_request orelse {
        if (conn.buf_len == conn.buf.len) {
            failConnection(listener, conn, "Request exceeds the Stage 100 capture limit");
        }
        return;
    };

    if (std.mem.eql(u8, request.request_line.raw_method, "CONNECT")) {
        var event = @import("../event/event.zig").Event.init();
        event.id = conn.id;
        event.timestamp_ns = std.time.nanoTimestamp();
        event.setMethod(request.request_line.raw_method);
        event.setHost(request.getHeader("Host") orelse request.request_line.target);
        event.setPath(request.request_line.target);
        event.direction = .request;
        event.state = .intercepted;
        event.status = 200;

        const request_len = request.raw.len;
        conn.buf_consumed = request_len;
        ConnectHandler.handleConnectWithTarget(conn, request.request_line.target) catch |err| {
            std.log.warn("Invalid CONNECT target on conn #{d}: {}", .{ conn.id, err });
            listener.closeConnection(conn);
            return;
        };
        discardPeekedBytes(conn.client_fd, request_len) catch {
            listener.closeConnection(conn);
            return;
        };
        event_ring.publish(event);
        return;
    }

    var event = @import("../event/event.zig").Event.init();
    event.id = conn.id;
    event.timestamp_ns = std.time.nanoTimestamp();
    event.setMethod(request.request_line.raw_method);
    event.setHost(request.getHeader("Host") orelse conn.getTargetHost());
    event.setPath(request.request_line.target);
    event.direction = .request;
    event.state = if (conn.is_tls) .intercepted else .passthrough;
    event.req_body_len = request.body.len;

    var target: UpstreamTarget = undefined;
    if (conn.is_tls) {
        target = .{
            .host = conn.getTargetHost(),
            .port = conn.target_port,
            .path = request.request_line.target,
        };
    } else {
        target = UpstreamTarget.parse(conn.arena.allocator(), request.request_line.target, request.getHeader("Host")) catch |err| {
            std.log.warn("Cannot parse upstream target: {}", .{err});
            event.status = 502;
            event_ring.publish(event);
            failConnection(listener, conn, "Missing or invalid Host header");
            return;
        };

        const address = upstream.resolveHost(conn.arena.allocator(), target.host, target.port) catch |err| {
            std.log.warn("DNS resolution failed for {s}: {}", .{ target.host, err });
            event.status = 502;
            event_ring.publish(event);
            failConnection(listener, conn, "DNS resolution failed");
            return;
        };
        conn.upstream_fd = upstream.startConnectUpstream(address) catch |err| {
            std.log.warn("Upstream connect failed to {s}:{d}: {}", .{ target.host, target.port, err });
            event.status = 502;
            event_ring.publish(event);
            failConnection(listener, conn, "Upstream connection failed");
            return;
        };
        conn.upstream_addr = address;
    }

    const serialized = serializeUpstreamRequest(conn.arena.allocator(), request, target) catch {
        failConnection(listener, conn, "Failed to serialize request");
        return;
    };

    if (!conn.is_tls) {
        discardPeekedBytes(conn.client_fd, request.raw.len) catch {
            listener.closeConnection(conn);
            return;
        };
    }

    conn.pending_write = serialized;
    conn.write_offset = 0;
    conn.current_event = event;
    conn.has_current_event = true;
    conn.buf_len = 0;
    conn.buf_consumed = 0;
    conn.state = .forwarding_to_upstream;
}
