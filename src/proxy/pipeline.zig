const std = @import("std");
const types = @import("../http/types.zig");
const upstream = @import("../net/upstream.zig");
const plugin_mod = @import("../plugin/mod.zig");
const sys = @import("../net/sys.zig");
const version_mod = @import("../version.zig");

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
const connect_mod = @import("connect.zig");

pub fn sendBadGateway(target: anytype, message: []const u8) void {
    var buf: [512]u8 = undefined;
    const body = message;
    const response = std.fmt.bufPrint(
        &buf,
        "HTTP/1.1 502 Bad Gateway\r\n" ++
            "Server: " ++ version_mod.server_token ++ "\r\n" ++
            "Content-Type: text/plain; charset=utf-8\r\n" ++
            "Content-Length: {d}\r\n" ++
            "Connection: close\r\n" ++
            "\r\n" ++
            "{s}",
        .{ body.len, body },
    ) catch return;

    const T = @TypeOf(target);
    if (T == i32 or T == comptime_int or T == sys.Sock) {
        if (comptime sys.is_windows) {
            _ = sys.write(@intCast(target), response) catch {};
        } else {
            _ = std.posix.write(target, response) catch {};
        }
    } else {
        if (target.is_tls and target.tls_client_ctx != null) {
            const s = @import("../tls/mod.zig").TlsStream{
                .ctx = target.tls_client_ctx.?,
                .fd = target.client_fd,
            };
            _ = s.write(response) catch {};
        } else {
            _ = sys.write(target.client_fd, response) catch {};
        }
    }
}

pub fn sendGatewayTimeout(target: anytype) void {
    const body = "Gateway Timeout (Charon)\n";
    const response =
        "HTTP/1.1 504 Gateway Timeout\r\n" ++
        "Server: " ++ version_mod.server_token ++ "\r\n" ++
        "Content-Type: text/plain; charset=utf-8\r\n" ++
        "Content-Length: " ++ std.fmt.comptimePrint("{d}", .{body.len}) ++ "\r\n" ++
        "Connection: close\r\n" ++
        "\r\n" ++
        body;

    const T = @TypeOf(target);
    if (T == i32 or T == comptime_int or T == sys.Sock) {
        if (comptime sys.is_windows) {
            _ = sys.write(@intCast(target), response) catch {};
        } else {
            _ = std.posix.write(target, response) catch {};
        }
    } else {
        if (target.is_tls and target.tls_client_ctx != null) {
            const s = @import("../tls/mod.zig").TlsStream{
                .ctx = target.tls_client_ctx.?,
                .fd = target.client_fd,
            };
            _ = s.write(response) catch {};
        } else {
            _ = sys.write(target.client_fd, response) catch {};
        }
    }
}

const ReadResult = struct {
    bytes: usize = 0,
    eof: bool = false,
};

fn discardPeekedBytes(fd: sys.Sock, count: usize) void {
    var remaining = count;
    var scratch: [2048]u8 = undefined;
    while (remaining > 0) {
        const n = sys.read(fd, scratch[0..@min(remaining, scratch.len)]) catch break;
        if (n == 0) break;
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
        sys.write(conn.upstream_fd, pending) catch |err| switch (err) {
            error.WouldBlock => return false,
            else => return err,
        };

    if (n == 0) return error.UpstreamClosed;

    conn.write_offset = std.math.add(usize, conn.write_offset, n) catch return error.WriteOverflow;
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
        sys.read(conn.upstream_fd, destination) catch |err| switch (err) {
            error.WouldBlock => return .{},
            else => return err,
        };

    if (n == 0) return .{ .eof = true };
    conn.buf_len += n;
    conn.last_activity_ns = std.time.nanoTimestamp();
    return .{ .bytes = n };
}

fn writeClient(conn: anytype) !bool {
    const source: []const u8 = if (conn.response_override) |ov| ov else conn.buf[0..conn.buf_len];
    const pending = source[conn.write_offset..];
    const n = if (conn.is_tls)
        (@import("../tls/mod.zig").TlsStream{
            .ctx = conn.tls_client_ctx orelse return error.NoClientTls,
            .fd = conn.client_fd,
        }).write(pending) catch |err| switch (err) {
            error.ReadWouldBlock, error.WriteWouldBlock => return false,
            else => return err,
        }
    else
        sys.write(conn.client_fd, pending) catch |err| switch (err) {
            error.WouldBlock => return false,
            else => return err,
        };

    conn.write_offset += n;
    conn.last_activity_ns = std.time.nanoTimestamp();
    return conn.write_offset == source.len;
}

fn failConnection(listener: anytype, conn: anytype, message: []const u8) void {
    sendBadGateway(conn, message);
    listener.closeConnection(conn);
}

fn tagH2PriorKnowledge(conn: anytype, event_ring: anytype) void {
    if (conn.h2_prior_tagged) return;
    conn.h2_prior_tagged = true;
    if (conn.has_current_event) {
        conn.current_event.alpn = .none;
        conn.current_event.h2_badge = .h2_prior_knowledge;
        event_ring.publish(conn.current_event);
    }
}

fn scanTunnelPreface(conn: anytype, chunk: []const u8, event_ring: anytype) void {
    if (conn.h2_tunnel_scanned or chunk.len == 0) return;
    const preface = connect_mod.H2_PREFACE;
    var i: usize = 0;
    while (i < chunk.len) : (i += 1) {
        if (conn.h2_tunnel_scan_len >= preface.len) break;
        if (chunk[i] != preface[conn.h2_tunnel_scan_len]) {
            conn.h2_tunnel_scanned = true;
            return;
        }
        conn.h2_tunnel_scan_len += 1;
        if (conn.h2_tunnel_scan_len == preface.len) {
            conn.h2_tunnel_scanned = true;
            tagH2PriorKnowledge(conn, event_ring);
            return;
        }
    }
}

fn failH2Only(
    listener: anytype,
    conn: anytype,
    session_store: ?*@import("../session/store.zig").SessionStore,
    event_ring: anytype,
) void {
    if (conn.in_scope and conn.has_current_event) {
        conn.current_event.h2_badge = .h2_only;
        conn.current_event.status = 502;
        conn.current_event.state = .failed;
        conn.current_event.duration_ns = @intCast(@max(0, std.time.nanoTimestamp() - conn.current_event.timestamp_ns));
        if (session_store) |store| {
            store.setError(conn.current_event.id, "h2-only") catch {};
            if (store.getMut(conn.current_event.id)) |rec| {
                rec.status = 502;
                rec.alpn = conn.current_event.alpn;
                rec.tls_version = conn.current_event.tls_version;
                rec.h2_badge = .h2_only;
            }
        }
        event_ring.publish(conn.current_event);
    }
    sendBadGateway(conn, "Upstream is HTTP/2-only (h2-only); force browser HTTP/1.1 (chrome://flags)");
    listener.closeConnection(conn);
}

fn handleUpstreamFailure(
    listener: anytype,
    conn: anytype,
    session_store: ?*@import("../session/store.zig").SessionStore,
    event_ring: anytype,
    message: []const u8,
) void {
    if (conn.upstream_alpn == .h2 and !conn.h2_retry_attempted) {
        ConnectHandler.startH2Fallback(conn, conn.arena.allocator()) catch |err| {
            std.log.warn("H2 fallback failed on conn #{d}: {}", .{ conn.id, err });
            failH2Only(listener, conn, session_store, event_ring);
        };
        if (conn.state == .tls_handshake_upstream) return;
        failH2Only(listener, conn, session_store, event_ring);
        return;
    }
    if (conn.h2_retry_attempted or conn.upstream_h1_only) {
        failH2Only(listener, conn, session_store, event_ring);
        return;
    }
    failConnection(listener, conn, message);
}

fn forwardUncaptured(listener: anytype, conn: anytype, request: Request, target: UpstreamTarget) void {
    conn.in_scope = false;
    conn.has_current_event = false;

    if (!conn.is_tls and conn.upstream_fd < 0) {
        const address = upstream.resolveHost(conn.arena.allocator(), target.host, target.port) catch |err| {
            std.log.warn("DNS resolution failed for {s}: {}", .{ target.host, err });
            failConnection(listener, conn, "DNS resolution failed");
            return;
        };
        conn.upstream_fd = upstream.startConnectUpstream(address) catch |err| {
            std.log.warn("Upstream connect failed to {s}:{d}: {}", .{ target.host, target.port, err });
            failConnection(listener, conn, "Upstream connection failed");
            return;
        };
        conn.upstream_addr = address;
    }

    const serialized = serializeUpstreamRequest(conn.arena.allocator(), request, target) catch {
        failConnection(listener, conn, "Failed to serialize request");
        return;
    };

    conn.pending_write = serialized;
    conn.write_offset = 0;
    conn.buf_len = 0;
    conn.buf_consumed = 0;
    conn.state = .forwarding_to_upstream;
}

pub fn processConnection(
    listener: anytype,
    conn: anytype,
    event_ring: anytype,
    session_store: ?*@import("../session/store.zig").SessionStore,
    controller: ?*@import("../intercept/controller.zig").InterceptController,
    scope: ?*const @import("../scope/mod.zig").Scope,
    cookies: ?*@import("../cookies/mod.zig").CookieJar,
    plugins: ?*plugin_mod.PluginRegistry,
) void {
    if (conn.state == .idle or conn.state == .closing or conn.state == .intercepted_request) return;

    if (conn.state == .tunneling) {
        // Flush retained client-to-upstream bytes before reading more.
        while (conn.tunnel_to_upstream_offset < conn.tunnel_to_upstream_len) {
            const n = sys.write(
                conn.upstream_fd,
                conn.tunnel_to_upstream[conn.tunnel_to_upstream_offset..conn.tunnel_to_upstream_len],
            ) catch |err| switch (err) {
                error.WouldBlock => break,
                else => {
                    listener.closeConnection(conn);
                    return;
                },
            };
            if (n == 0) {
                listener.closeConnection(conn);
                return;
            }
            conn.tunnel_to_upstream_offset += n;
            conn.last_activity_ns = std.time.nanoTimestamp();
        }
        if (conn.tunnel_to_upstream_offset == conn.tunnel_to_upstream_len) {
            conn.tunnel_to_upstream_offset = 0;
            conn.tunnel_to_upstream_len = 0;
            const maybe_n: ?usize = sys.read(conn.client_fd, &conn.tunnel_to_upstream) catch |err| switch (err) {
                error.WouldBlock => null,
                else => {
                    listener.closeConnection(conn);
                    return;
                },
            };
            if (maybe_n) |n| {
                if (n == 0) {
                    listener.closeConnection(conn);
                    return;
                }
                conn.tunnel_to_upstream_len = n;
                scanTunnelPreface(conn, conn.tunnel_to_upstream[0..n], event_ring);
            }
        }

        // Flush retained upstream-to-client bytes before reading more.
        while (conn.tunnel_to_client_offset < conn.tunnel_to_client_len) {
            const n = sys.write(
                conn.client_fd,
                conn.tunnel_to_client[conn.tunnel_to_client_offset..conn.tunnel_to_client_len],
            ) catch |err| switch (err) {
                error.WouldBlock => break,
                else => {
                    listener.closeConnection(conn);
                    return;
                },
            };
            if (n == 0) {
                listener.closeConnection(conn);
                return;
            }
            conn.tunnel_to_client_offset += n;
            conn.last_activity_ns = std.time.nanoTimestamp();
        }
        if (conn.tunnel_to_client_offset == conn.tunnel_to_client_len) {
            conn.tunnel_to_client_offset = 0;
            conn.tunnel_to_client_len = 0;
            const maybe_n: ?usize = sys.read(conn.upstream_fd, &conn.tunnel_to_client) catch |err| switch (err) {
                error.WouldBlock => null,
                else => {
                    listener.closeConnection(conn);
                    return;
                },
            };
            if (maybe_n) |n| {
                if (n == 0) {
                    listener.closeConnection(conn);
                    return;
                }
                conn.tunnel_to_client_len = n;
            }
        }

        // Give newly read bytes one immediate nonblocking flush attempt.
        if (conn.tunnel_to_upstream_len > 0 and conn.tunnel_to_upstream_offset == 0) {
            const n = sys.write(conn.upstream_fd, conn.tunnel_to_upstream[0..conn.tunnel_to_upstream_len]) catch |err| switch (err) {
                error.WouldBlock => 0,
                else => {
                    listener.closeConnection(conn);
                    return;
                },
            };
            conn.tunnel_to_upstream_offset = n;
        }
        if (conn.tunnel_to_client_len > 0 and conn.tunnel_to_client_offset == 0) {
            const n = sys.write(conn.client_fd, conn.tunnel_to_client[0..conn.tunnel_to_client_len]) catch |err| switch (err) {
                error.WouldBlock => 0,
                else => {
                    listener.closeConnection(conn);
                    return;
                },
            };
            conn.tunnel_to_client_offset = n;
        }
        return;
    }

    if (conn.state == .queued_for_upstream) {
        if (conn.prepared_request) |*prep| {
            if (!conn.is_tls and conn.upstream_fd < 0) {
                const address = upstream.resolveHost(conn.arena.allocator(), prep.host, prep.port) catch |err| {
                    std.log.warn("DNS resolution failed for {s}: {}", .{ prep.host, err });
                    failConnection(listener, conn, "DNS resolution failed");
                    return;
                };
                conn.upstream_fd = upstream.startConnectUpstream(address) catch |err| {
                    std.log.warn("Upstream connect failed to {s}:{d}: {}", .{ prep.host, prep.port, err });
                    failConnection(listener, conn, "Upstream connection failed");
                    return;
                };
                conn.upstream_addr = address;
            }

            conn.pending_write = prep.wire;
            conn.write_offset = 0;
            conn.buf_len = 0;
            conn.buf_consumed = 0;
            conn.state = .forwarding_to_upstream;
            return;
        }

        const pending = if (conn.pending_request) |*p| p else {
            failConnection(listener, conn, "No pending request");
            return;
        };

        if (!conn.is_tls and conn.upstream_fd < 0) {
            const address = upstream.resolveHost(conn.arena.allocator(), pending.host, pending.port) catch |err| {
                std.log.warn("DNS resolution failed for {s}: {}", .{ pending.host, err });
                failConnection(listener, conn, "DNS resolution failed");
                return;
            };
            conn.upstream_fd = upstream.startConnectUpstream(address) catch |err| {
                std.log.warn("Upstream connect failed to {s}:{d}: {}", .{ pending.host, pending.port, err });
                failConnection(listener, conn, "Upstream connection failed");
                return;
            };
            conn.upstream_addr = address;
        }

        conn.pending_write = pending.raw;
        conn.write_offset = 0;
        conn.buf_len = 0;
        conn.buf_consumed = 0;
        conn.state = .forwarding_to_upstream;
        return;
    }

    if (conn.state == .connect_received) {
        // Spec 407: detect plaintext HTTP/2 prior-knowledge preface on an
        // in-scope CONNECT before attempting TLS MITM; tunnel it raw.
        if (conn.buf_len == 0) {
            const peeked = sys.peek(conn.client_fd, &conn.buf) catch |err| switch (err) {
                error.WouldBlock => return,
                else => {
                    listener.closeConnection(conn);
                    return;
                },
            };
            if (peeked == 0) {
                listener.closeConnection(conn);
                return;
            }
            conn.buf_len = peeked;
        }
        if (ConnectHandler.isH2PrefacePrefix(conn.buf[0..conn.buf_len])) {
            if (conn.buf_len < connect_mod.H2_PREFACE.len) {
                const peeked = sys.peek(conn.client_fd, &conn.buf) catch |err| switch (err) {
                    error.WouldBlock => return,
                    else => {
                        listener.closeConnection(conn);
                        return;
                    },
                };
                if (peeked == 0) {
                    listener.closeConnection(conn);
                    return;
                }
                conn.buf_len = peeked;
                if (conn.buf_len < connect_mod.H2_PREFACE.len) return;
            }
            if (ConnectHandler.isH2Preface(conn.buf[0..conn.buf_len])) {
                ConnectHandler.startH2PriorKnowledgeTunnel(conn, conn.arena.allocator()) catch |err| {
                    std.log.warn("Prior-knowledge H2 tunnel setup failed on conn #{d}: {}", .{ conn.id, err });
                    failConnection(listener, conn, "Upstream connect failed");
                    return;
                };
                tagH2PriorKnowledge(conn, event_ring);
                return;
            }
        }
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
            handleUpstreamFailure(listener, conn, session_store, event_ring, "Upstream TLS handshake failed");
            return;
        };
        if (!done) return;
    }

    if (conn.state == .forwarding_to_upstream) {
        const complete = writeUpstream(conn) catch |err| {
            std.log.warn("Upstream write failed on conn #{d}: {}", .{ conn.id, err });
            handleUpstreamFailure(listener, conn, session_store, event_ring, "Upstream write failed");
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
            const h2_ctx = conn.upstream_alpn == .h2 or conn.h2_retry_attempted or conn.upstream_h1_only;
            if (h2_ctx) {
                handleUpstreamFailure(listener, conn, session_store, event_ring, "Upstream read failed");
            } else {
                failConnection(listener, conn, "Upstream response exceeded the Stage 100 capture limit");
            }
            return;
        };
        if (result.bytes == 0 and !result.eof) return;

        var parser = @import("../http/response_parser.zig").ResponseParser.init();
        parser.no_body = conn.request_is_head;
        var parse_failed = false;
        const maybe_response = blk: {
            if (result.eof) {
                break :blk parser.parseEof(conn.buf[0..conn.buf_len]) catch {
                    parse_failed = true;
                    break :blk null;
                };
            }
            break :blk parser.parse(conn.buf[0..conn.buf_len]) catch {
                parse_failed = true;
                break :blk null;
            };
        };

        if (maybe_response == null) {
            const h2_ctx = conn.upstream_alpn == .h2 or conn.h2_retry_attempted or conn.upstream_h1_only;
            if (result.eof or (parse_failed and h2_ctx)) {
                handleUpstreamFailure(listener, conn, session_store, event_ring, "Incomplete upstream response");
            }
            return;
        }

        if (maybe_response) |parsed_response| {
            var response = parsed_response;
            var response_modified = false;

            // Spec 406: response hooks run on the connection state machine
            // before session capture and client writeback.
            if (plugins) |preg| {
                if (preg.enabled and preg.plugins.items.len > 0) {
                    const hook_scheme: @import("../http/owned_request.zig").Scheme = if (conn.is_tls) .https else .http;
                    const hook_host: []const u8 = if (conn.plugin_request_host.len > 0)
                        conn.plugin_request_host
                    else if (conn.has_current_event) conn.current_event.getHost() else "";
                    const hook_port: u16 = if (conn.plugin_request_port != 0)
                        conn.plugin_request_port
                    else if (conn.is_tls) 443 else 80;
                    const outcome = preg.runResponseHook(
                        conn.arena.allocator(),
                        hook_host,
                        hook_scheme,
                        hook_port,
                        conn.plugin_request_raw,
                        response.raw,
                        response.status_line.status_code,
                    );
                    switch (outcome.action) {
                        .drop => {
                            if (conn.in_scope and conn.has_current_event) {
                                conn.current_event.state = .dropped;
                                conn.current_event.status = response.status_line.status_code;
                                if (session_store) |store| {
                                    store.setOutcome(conn.current_event.id, .dropped) catch {};
                                }
                                event_ring.publish(conn.current_event);
                            }
                            listener.closeConnection(conn);
                            return;
                        },
                        .modify => if (outcome.modified) |m| {
                            var mod_parser = @import("../http/response_parser.zig").ResponseParser.init();
                            mod_parser.no_body = conn.request_is_head;
                            const maybe_mod = mod_parser.parse(m) catch null;
                            if (maybe_mod) |mod_resp| {
                                response = mod_resp;
                                response_modified = true;
                                conn.response_override = mod_resp.raw;
                                if (conn.in_scope and conn.has_current_event) conn.current_event.state = .modified;
                            } else {
                                std.log.warn("plugin modified response failed validation; forwarding original", .{});
                            }
                        },
                        .pass => {},
                    }
                }
            }

            if (conn.in_scope and conn.has_current_event) {
                conn.current_event.status = response.status_line.status_code;
                conn.current_event.res_body_len = response.body.len;
                if (response.getHeader("Content-Type")) |value| conn.current_event.setContentType(value);
            }
            if (!response_modified) {
                conn.buf_len = response.raw.len;
            }
            conn.write_offset = 0;
            conn.state = .forwarding_to_client;

            if (conn.in_scope and conn.has_current_event) {
                if (session_store) |store| {
                    store.complete(
                        conn.current_event.id,
                        response.raw,
                        response.status_line.status_code,
                        response.body.len,
                        std.time.nanoTimestamp(),
                    ) catch {};
                }
                // Spec 404 §3.1: in-scope Set-Cookie headers feed the jar.
                if (cookies) |jar| {
                    jar.storeFromResponse(
                        conn.current_event.getHost(),
                        conn.current_event.getPath(),
                        conn.is_tls,
                        response.raw,
                        std.time.timestamp(),
                    ) catch |err| {
                        std.log.warn("Cookie capture failed on conn #{d}: {}", .{ conn.id, err });
                    };
                }
            } else if (!conn.in_scope) {
                // Out-of-scope Set-Cookie headers are ignored and counted.
                if (cookies) |jar| jar.noteOutOfScopeResponse(response.raw);
            }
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
            if (conn.in_scope and conn.has_current_event) {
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
    var request = maybe_request orelse {
        if (conn.buf_len == conn.buf.len) {
            failConnection(listener, conn, "Request exceeds the Stage 100 capture limit");
        }
        return;
    };

    // Spec 510 §4 (BUG-26): a HEAD response never carries a body regardless
    // of Content-Length; without this flag the proxy waited for a body that
    // never arrived and hung until the idle sweep.
    conn.request_is_head = std.mem.eql(u8, request.request_line.raw_method, "HEAD");

    if (std.mem.eql(u8, request.request_line.raw_method, "CONNECT")) {
        const authority = upstream.parseAuthority(request.request_line.target, 443) catch |err| {
            std.log.warn("Invalid CONNECT target on conn #{d}: {}", .{ conn.id, err });
            failConnection(listener, conn, "Invalid CONNECT target");
            return;
        };

        const is_in_scope = if (scope) |sc| sc.isInScope(authority.host) else true;
        if (!is_in_scope) {
            const address = upstream.resolveHost(conn.arena.allocator(), authority.host, authority.port) catch |err| {
                std.log.warn("DNS resolution failed for {s}: {}", .{ authority.host, err });
                failConnection(listener, conn, "DNS resolution failed");
                return;
            };
            const upstream_sock = upstream.startConnectUpstream(address) catch |err| {
                std.log.warn("Upstream connect failed to {s}:{d}: {}", .{ authority.host, authority.port, err });
                failConnection(listener, conn, "Upstream connection failed");
                return;
            };
            conn.upstream_fd = upstream_sock;
            conn.upstream_addr = address;
            conn.setTargetHost(authority.host, authority.port);

            const resp = "HTTP/1.1 200 Connection Established\r\nProxy-Agent: " ++ version_mod.server_token ++ "\r\n\r\n";
            _ = sys.write(conn.client_fd, resp) catch |err| switch (err) {
                error.WouldBlock => {},
                else => {
                    failConnection(listener, conn, "Failed to write 200 to client");
                    return;
                },
            };

            discardPeekedBytes(conn.client_fd, request.raw.len);
            conn.buf_len = 0;
            conn.buf_consumed = 0;
            conn.state = .tunneling;
            conn.in_scope = false;
            conn.is_tls = false;
            // Retain the tunnel summary so prior-knowledge H2 preface can tag
            // it when the first client bytes arrive.
            var tunnel_event = @import("../event/event.zig").Event.init();
            tunnel_event.id = conn.id;
            tunnel_event.timestamp_ns = std.time.nanoTimestamp();
            tunnel_event.setMethod(request.request_line.raw_method);
            tunnel_event.setHost(authority.host);
            tunnel_event.setPath(request.request_line.target);
            tunnel_event.direction = .request;
            tunnel_event.state = .intercepted;
            tunnel_event.status = 200;
            conn.current_event = tunnel_event;
            conn.has_current_event = true;
            return;
        }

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
        discardPeekedBytes(conn.client_fd, request_len);
        conn.in_scope = true;
        conn.current_event = event;
        conn.has_current_event = true;
        event_ring.publish(event);
        return;
    }

    // Step 1: Normalize scheme, host, port, and origin-form path
    const scheme: @import("../http/owned_request.zig").Scheme = if (conn.is_tls) .https else .http;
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
            var event = @import("../event/event.zig").Event.init();
            event.id = conn.id;
            event.timestamp_ns = std.time.nanoTimestamp();
            event.setMethod(request.request_line.raw_method);
            event.setPath(request.request_line.target);
            event.status = 502;
            event_ring.publish(event);
            failConnection(listener, conn, "Missing or invalid Host header");
            return;
        };
        discardPeekedBytes(conn.client_fd, request.raw.len);
        conn.buf_len = 0;
        conn.buf_consumed = 0;
    }

    const is_in_scope = if (scope) |sc| sc.isInScope(target.host) else true;
    conn.in_scope = is_in_scope;

    if (!is_in_scope) {
        forwardUncaptured(listener, conn, request, target);
        return;
    }

    // Step 2: Reserve exchange ID
    const exchange_id: u64 = if (session_store) |store|
        store.reserveId() catch |err| {
            std.log.err("Capture ID reservation failed: {}; forwarding without capture", .{err});
            forwardUncaptured(listener, conn, request, target);
            return;
        }
    else
        conn.id;

    // Step 3: Insert original request into SessionStore with outcome pending
    if (session_store) |store| {
        _ = store.insertRequest(exchange_id, conn.id, scheme, target.host, target.port, request.raw) catch |err| {
            std.log.err("Capture storage failed: {}; forwarding without capture", .{err});
            forwardUncaptured(listener, conn, request, target);
            return;
        };
    }

    // Step 4: Build and publish Event using the same ID
    var event = @import("../event/event.zig").Event.init();
    event.id = exchange_id;
    event.timestamp_ns = std.time.nanoTimestamp();
    event.setMethod(request.request_line.raw_method);
    event.setHost(target.host);
    event.setPath(target.path);
    event.direction = .request;
    event.state = .passthrough;
    event.req_body_len = request.body.len;
    event.alpn = conn.upstream_alpn;
    event.tls_version = if (conn.upstream_tls_version != .unknown)
        conn.upstream_tls_version
    else
        conn.downstream_tls_version;
    if (conn.upstream_alpn == .h2) event.h2_badge = .h2;
    if (request.getHeader("Content-Type")) |ct| {
        event.setContentType(ct);
    }
    if (session_store) |store| {
        store.setProtocol(exchange_id, event.alpn, event.tls_version, event.h2_badge) catch {};
    }
    event_ring.publish(event);

    // Step 4.5: Plugin on_request hooks (Spec 406) run on the connection
    // state machine before interception/forwarding. Modify produces a
    // validated replacement request; Drop uses the standard 502 path.
    var plugin_modified_wire: ?[]const u8 = null;
    if (plugins) |preg| {
        if (preg.enabled and preg.plugins.items.len > 0) {
            const outcome = preg.runRequestHook(
                conn.arena.allocator(),
                target.host,
                scheme,
                target.port,
                request.raw,
            );
            switch (outcome.action) {
                .drop => {
                    event.state = .dropped;
                    event.status = 502;
                    if (session_store) |store| store.setOutcome(exchange_id, .dropped) catch {};
                    event_ring.publish(event);
                    sendBadGateway(conn, "Request dropped by plugin");
                    listener.closeConnection(conn);
                    return;
                },
                .modify => if (outcome.modified) |m| {
                    var mod_req_parser = @import("../http/request_parser.zig").RequestParser.init();
                    const maybe_mod_req = mod_req_parser.parse(m) catch null;
                    if (maybe_mod_req) |mod_req| {
                        request = mod_req;
                        plugin_modified_wire = mod_req.raw;
                        event.setMethod(mod_req.request_line.raw_method);
                        event.setPath(mod_req.request_line.target);
                        event.req_body_len = mod_req.body.len;
                        if (mod_req.getHeader("Content-Type")) |ct| event.setContentType(ct);
                        event.state = .modified;
                        if (session_store) |store| {
                            store.updateRequest(exchange_id, scheme, target.host, target.port, mod_req.raw, true) catch {};
                        }
                    } else {
                        std.log.warn("plugin modified request failed validation; forwarding original", .{});
                    }
                },
                .pass => {},
            }
        }
    }

    // Retain a connection-arena copy of the effective request for response
    // hooks; conn.buf is reused for upstream reads after forwarding.
    {
        const arena_alloc = conn.arena.allocator();
        const req_copy = arena_alloc.dupe(u8, request.raw) catch request.raw;
        const host_copy = arena_alloc.dupe(u8, target.host) catch target.host;
        conn.plugin_request_raw = req_copy;
        conn.plugin_request_host = host_copy;
        conn.plugin_request_port = target.port;
    }

    // Step 5 & 6: Evaluate intercept controller rules
    const matched_rule = if (controller) |ctrl|
        ctrl.evaluate(target.host, target.path, request.request_line.raw_method, request.getHeader("Content-Type"))
    else
        null;

    // Step 7 to 14: If matched, hold request
    if (matched_rule != null and controller != null) {
        const ctrl = controller.?;
        const maybe_owned: ?@import("../http/owned_request.zig").OwnedRequest = @import("../http/owned_request.zig").OwnedRequest.init(
            ctrl.allocator,
            exchange_id,
            conn.id,
            scheme,
            target.host,
            target.port,
            request.raw,
        ) catch |err| blk: {
            std.log.err("Failed to allocate OwnedRequest: {}, failing open", .{err});
            break :blk null;
        };

        if (maybe_owned) |owned_req| {
            if (session_store) |store| {
                store.setOutcome(exchange_id, .held) catch {};
            }
            event.state = .intercepted;
            event_ring.publish(event);

            conn.state = .intercepted_request;
            conn.current_event = event;
            conn.has_current_event = true;
            listener.park(conn) catch |err| {
                std.log.err("Failed to park connection #{d}: {}", .{ conn.id, err });
            };

            const now_ns = std.time.nanoTimestamp();
            const deadline_ns = if (ctrl.timeout_ns) |t|
                std.math.add(i128, now_ns, @as(i128, @intCast(t))) catch null
            else
                null;

            const held_req = @import("../intercept/queue.zig").HeldRequest{
                .request = owned_req,
                .rule_index = if (matched_rule) |r| @intCast(r) else null,
                .enqueued_ns = now_ns,
                .deadline_ns = deadline_ns,
                .original_event = event,
            };

            const push_res = ctrl.queue.push(held_req);
            switch (push_res) {
                .ok => {},
                .evicted => |evicted| {
                    ctrl.resolveEntry(evicted, .overflow, listener, session_store, event_ring);
                    ctrl.clampSelection();
                },
            }

            return; // Return without DNS resolution, upstream connect, or upstream write!
        }
    }

    // Normal forwarding path: DNS resolution, connect upstream, serialize request
    if (!conn.is_tls) {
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

    const serialized = if (plugin_modified_wire) |modified_wire|
        modified_wire
    else
        serializeUpstreamRequest(conn.arena.allocator(), request, target) catch {
            failConnection(listener, conn, "Failed to serialize request");
            return;
        };

    conn.pending_write = serialized;
    conn.write_offset = 0;
    conn.current_event = event;
    conn.has_current_event = true;
    conn.buf_len = 0;
    conn.buf_consumed = 0;
    conn.state = .forwarding_to_upstream;
}
