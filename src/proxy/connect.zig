const std = @import("std");
const sys = @import("../net/sys.zig");
const version_mod = @import("../version.zig");
const connection = @import("../net/connection.zig");
const Connection = connection.Connection;
const upstream = @import("../net/upstream.zig");
const tls = @import("../tls/mod.zig");
const crypto = @import("../crypto/mod.zig");

/// Handles HTTP CONNECT requests to bridge plaintext proxying into TLS MITM interception.
pub const H2_PREFACE = "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n";

pub const ConnectHandler = struct {
    pub var global_forge: ?*crypto.CertificateForge = null;
    pub var global_upstream_verify: bool = true;

    const H2CacheEntry = struct {
        key: [160]u8 = undefined,
        key_len: u16 = 0,
        h1_only: bool = false,
    };
    const H2_CACHE_MAX: usize = 64;
    var h2_cache: [H2_CACHE_MAX]H2CacheEntry = undefined;
    var h2_cache_len: usize = 0;
    var h2_cache_next: usize = 0;

    pub fn init(f: *crypto.CertificateForge) void {
        global_forge = f;
    }

    pub fn setUpstreamVerify(enabled: bool) void {
        global_upstream_verify = enabled;
    }

    pub fn isH2PrefacePrefix(buf: []const u8) bool {
        if (buf.len == 0) return false;
        const n = @min(buf.len, H2_PREFACE.len);
        return std.mem.eql(u8, buf[0..n], H2_PREFACE[0..n]);
    }

    pub fn isH2Preface(buf: []const u8) bool {
        return buf.len >= H2_PREFACE.len and std.mem.eql(u8, buf[0..H2_PREFACE.len], H2_PREFACE);
    }

    fn cacheKey(host: []const u8, port: u16, buf: *[160]u8) []const u8 {
        return std.fmt.bufPrint(buf, "{s}:{d}", .{ host, port }) catch host[0..@min(host.len, buf.len)];
    }

    pub fn markH1Only(host: []const u8, port: u16) void {
        var key_buf: [160]u8 = undefined;
        const key = cacheKey(host, port, &key_buf);
        for (h2_cache[0..h2_cache_len], 0..) |entry, i| {
            if (entry.key_len == key.len and std.mem.eql(u8, entry.key[0..entry.key_len], key)) {
                h2_cache[i].h1_only = true;
                return;
            }
        }
        var idx: usize = undefined;
        if (h2_cache_len < H2_CACHE_MAX) {
            idx = h2_cache_len;
            h2_cache_len += 1;
        } else {
            idx = h2_cache_next;
            h2_cache_next = (h2_cache_next + 1) % H2_CACHE_MAX;
        }
        @memcpy(h2_cache[idx].key[0..key.len], key);
        h2_cache[idx].key_len = @intCast(key.len);
        h2_cache[idx].h1_only = true;
    }

    pub fn isH1OnlyCached(host: []const u8, port: u16) bool {
        var key_buf: [160]u8 = undefined;
        const key = cacheKey(host, port, &key_buf);
        for (h2_cache[0..h2_cache_len]) |entry| {
            if (entry.key_len == key.len and std.mem.eql(u8, entry.key[0..entry.key_len], key)) {
                return entry.h1_only;
            }
        }
        return false;
    }

    pub fn resetH2Cache() void {
        h2_cache_len = 0;
        h2_cache_next = 0;
    }

    /// Sends "HTTP/1.1 200 Connection Established" and prepares connection for TLS intercept.
    pub fn handleConnect(conn: *Connection) !void {
        if (conn.target_host_len == 0 and conn.buf_len > 0) {
            var req_parser = @import("../http/request_parser.zig").RequestParser.init();
            if (try req_parser.parse(conn.buf[0..conn.buf_len])) |req| {
                try handleConnectWithTarget(conn, req.request_line.target);
                return;
            }
        }
        try send200ConnectionEstablished(conn);
    }

    /// Extracts host/port from CONNECT target and sends 200 Connection Established.
    pub fn handleConnectWithTarget(conn: *Connection, target: []const u8) !void {
        const authority = try upstream.parseAuthority(target, 443);
        if (authority.host.len > conn.target_host.len) return error.HostTooLong;
        conn.setTargetHost(authority.host, authority.port);
        try send200ConnectionEstablished(conn);
    }

    fn send200ConnectionEstablished(conn: *Connection) !void {
        const resp = "HTTP/1.1 200 Connection Established\r\nProxy-Agent: " ++ version_mod.server_token ++ "\r\n\r\n";
        _ = sys.write(conn.client_fd, resp) catch |err| switch (err) {
            error.WouldBlock => {},
            else => return err,
        };

        conn.state = .connect_received;
        conn.is_tls = true;

        // Shift any unparsed bytes in conn.buf if any exist (e.g. pipelined ClientHello)
        if (conn.buf_consumed > 0 and conn.buf_len > conn.buf_consumed) {
            const remaining = conn.buf_len - conn.buf_consumed;
            std.mem.copyForwards(u8, conn.buf[0..remaining], conn.buf[conn.buf_consumed..conn.buf_len]);
            conn.buf_len = remaining;
            conn.buf_consumed = 0;
        } else {
            conn.buf_len = 0;
            conn.buf_consumed = 0;
        }
    }

    /// Progresses the connection from .connect_received by parsing ClientHello,
    /// generating forged certificate, and starting server TLS context.
    pub fn tryInitServerTls(conn: *Connection, allocator: std.mem.Allocator) !bool {
        if (conn.state != .connect_received) return false;
        if (conn.buf_len == 0) {
            const peeked = sys.peek(conn.client_fd, &conn.buf) catch |err| switch (err) {
                error.WouldBlock => return false,
                else => return err,
            };
            if (peeked == 0) return error.ConnectionClosed;
            conn.buf_len = peeked;
        }

        const forge = global_forge orelse return error.ForgeNotInitialized;

        // Try extracting SNI
        const sni_host = tls.extractSni(conn.buf[0..conn.buf_len]) catch |err| switch (err) {
            error.IncompleteMessage => return false, // Wait for more bytes
            error.ExtensionNotFound, error.NotClientHello, error.NotHandshake, error.InvalidFormat => conn.getTargetHost(),
        };

        const host_to_forge = if (sni_host.len > 0) sni_host else conn.getTargetHost();
        if (host_to_forge.len == 0) return error.MissingHost;

        // Forge certificate for this host
        const leaf = try forge.getOrCreate(host_to_forge);
        const cert_pem = try leaf.toPem(allocator);
        defer allocator.free(cert_pem);

        const key_pem = try crypto.ca.encodeEcPrivateKeyPem(allocator, leaf.key_pair);
        defer allocator.free(key_pem);

        // Create Server TLS Context
        const server_ctx = try tls.TlsEngine.createServerContext(cert_pem, key_pem);
        conn.tls_client_ctx = server_ctx;
        conn.buf_len = 0; // ClientHello remains queued for SSL_do_handshake.
        conn.state = .tls_handshake_client;

        return true;
    }

    /// Progresses the client-side TLS handshake.
    /// When complete, resolves and starts connecting to upstream.
    pub fn advanceClientHandshake(conn: *Connection) !bool {
        const ctx = conn.tls_client_ctx orelse return error.NoClientContext;
        const done = try tls.TlsEngine.doHandshake(ctx, conn.client_fd);
        if (!done) return false;
        conn.downstream_tls_version = tls.TlsEngine.getNegotiatedTlsVersion(ctx);

        // Client handshake complete! Now initiate upstream connection.
        const host = conn.getTargetHost();
        const port = conn.target_port;

        const upstream_addr = upstream.resolveHost(conn.arena.allocator(), host, port) catch |err| {
            std.log.warn("DNS resolution failed for {s}: {}", .{ host, err });
            return err;
        };

        const upstream_sock = upstream.startConnectUpstream(upstream_addr) catch |err| {
            std.log.warn("Upstream connect failed to {s}:{d}: {}", .{ host, port, err });
            return err;
        };

        conn.upstream_fd = upstream_sock;
        conn.upstream_addr = upstream_addr;

        // Spec 407: offer ALPN ["http/1.1", "h2"] unless the per-host
        // downgrade cache says to go straight to an h1-only connection.
        const h1_only = isH1OnlyCached(host, port);
        conn.upstream_h1_only = h1_only;
        const upstream_ctx = try tls.TlsEngine.createClientContextWithAlpn(
            host,
            global_upstream_verify,
            if (h1_only) .http1_only else .both,
        );
        conn.tls_upstream_ctx = upstream_ctx;
        conn.state = .tls_handshake_upstream;

        return true;
    }

    /// Progresses the upstream TLS handshake.
    /// When complete, transitions to .reading_request.
    pub fn advanceUpstreamHandshake(conn: *Connection) !bool {
        const ctx = conn.tls_upstream_ctx orelse return error.NoUpstreamContext;
        const done = try tls.TlsEngine.doHandshake(ctx, conn.upstream_fd);
        if (!done) return false;

        // Upstream handshake complete: record negotiated protocol truth.
        conn.upstream_alpn = tls.TlsEngine.getSelectedAlpn(ctx);
        conn.upstream_tls_version = tls.TlsEngine.getNegotiatedTlsVersion(ctx);
        conn.buf_len = 0;
        conn.buf_consumed = 0;
        if (conn.h2_retry_pending) {
            // Spec 407: fresh h1-only retry connection is ready; replay the
            // already-serialized pending request once.
            conn.h2_retry_pending = false;
            conn.write_offset = 0;
            conn.state = .forwarding_to_upstream;
        } else {
            conn.state = .reading_request;
        }

        return true;
    }

    /// Spec 407: close the abandoned h2-negotiated upstream connection and
    /// open a fresh h1-only TLS connection for a single retry. The old fd is
    /// closed before the new connection is created and the request bytes are
    /// replayed only on the new socket.
    pub fn startH2Fallback(conn: *Connection, allocator: std.mem.Allocator) !void {
        const host = conn.getTargetHost();
        if (host.len == 0) return error.MissingHost;
        const port = conn.target_port;

        if (sys.isValid(conn.upstream_fd)) {
            sys.close(conn.upstream_fd);
            conn.upstream_fd = sys.invalid_sock;
        }
        if (conn.tls_upstream_ctx) |ctx| {
            tls.TlsEngine.freeContext(ctx);
            conn.tls_upstream_ctx = null;
        }

        const addr = upstream.resolveHost(allocator, host, port) catch |err| {
            std.log.warn("H2 fallback DNS resolution failed for {s}: {}", .{ host, err });
            return err;
        };
        const sock = upstream.startConnectUpstream(addr) catch |err| {
            std.log.warn("H2 fallback upstream connect failed to {s}:{d}: {}", .{ host, port, err });
            return err;
        };
        errdefer sys.close(sock);

        const ctx = tls.TlsEngine.createClientContextWithAlpn(host, global_upstream_verify, .http1_only) catch |err| {
            std.log.warn("H2 fallback TLS context failed for {s}: {s}", .{ host, @errorName(err) });
            return err;
        };
        errdefer tls.TlsEngine.freeContext(ctx);

        conn.upstream_fd = sock;
        conn.upstream_addr = addr;
        conn.tls_upstream_ctx = ctx;
        conn.h2_retry_attempted = true;
        conn.h2_retry_pending = true;
        conn.upstream_h1_only = true;
        conn.upstream_alpn = .none;
        conn.write_offset = 0;
        conn.buf_len = 0;
        conn.buf_consumed = 0;
        conn.state = .tls_handshake_upstream;
        markH1Only(host, port);
    }

    /// Spec 407: establish a plaintext raw TCP tunnel for an in-scope CONNECT
    /// whose bytes start with the HTTP/2 prior-knowledge preface.
    pub fn startH2PriorKnowledgeTunnel(conn: *Connection, allocator: std.mem.Allocator) !void {
        const host = conn.getTargetHost();
        if (host.len == 0) return error.MissingHost;
        const port = conn.target_port;
        const addr = upstream.resolveHost(allocator, host, port) catch |err| {
            std.log.warn("Prior-knowledge tunnel DNS resolution failed for {s}: {}", .{ host, err });
            return err;
        };
        const sock = upstream.startConnectUpstream(addr) catch |err| {
            std.log.warn("Prior-knowledge tunnel connect failed to {s}:{d}: {}", .{ host, port, err });
            return err;
        };
        conn.upstream_fd = sock;
        conn.upstream_addr = addr;
        conn.is_tls = false;
        conn.in_scope = false;
        conn.buf_len = 0;
        conn.buf_consumed = 0;
        conn.tunnel_to_upstream_len = 0;
        conn.tunnel_to_upstream_offset = 0;
        conn.tunnel_to_client_len = 0;
        conn.tunnel_to_client_offset = 0;
        conn.h2_tunnel_scanned = true;
        conn.h2_tunnel_scan_len = @intCast(H2_PREFACE.len);
        conn.state = .tunneling;
    }
};
