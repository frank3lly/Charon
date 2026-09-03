const std = @import("std");
const connection = @import("../net/connection.zig");
const Connection = connection.Connection;
const upstream = @import("../net/upstream.zig");
const tls = @import("../tls/mod.zig");
const crypto = @import("../crypto/mod.zig");

/// Handles HTTP CONNECT requests to bridge plaintext proxying into TLS MITM interception.
pub const ConnectHandler = struct {
    pub var global_forge: ?*crypto.CertificateForge = null;

    pub fn init(f: *crypto.CertificateForge) void {
        global_forge = f;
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
        const resp = "HTTP/1.1 200 Connection Established\r\nProxy-Agent: Charon/0.1.0\r\n\r\n";
        _ = std.posix.write(conn.client_fd, resp) catch |err| switch (err) {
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
            const peeked = std.posix.recv(conn.client_fd, &conn.buf, std.posix.MSG.PEEK) catch |err| switch (err) {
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

        // Initialize upstream client TLS context with SNI
        const upstream_ctx = try tls.TlsEngine.createClientContext(host);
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

        // Upstream handshake complete!
        conn.buf_len = 0;
        conn.buf_consumed = 0;
        conn.state = .reading_request;

        return true;
    }
};
