const std = @import("std");

pub const c = @cImport({
    @cInclude("openssl/ssl.h");
    @cInclude("openssl/err.h");
    @cInclude("openssl/bio.h");
    @cInclude("openssl/pem.h");
    @cInclude("openssl/x509.h");
});

pub const TlsError = error{
    HandshakeFailed,
    CertificateError,
    ReadWouldBlock,
    WriteWouldBlock,
    ConnectionClosed,
    UnknownContext,
};

pub const SslHandle = struct {
    ssl: *c.SSL,
    ssl_ctx: *c.SSL_CTX,
};

pub const TlsEngine = struct {
    /// Global initialization for OpenSSL.
    pub fn initGlobal() !void {
        _ = c.OPENSSL_init_ssl(0, null);
    }

    /// Global cleanup for OpenSSL (no-op; OpenSSL 1.1+ handles cleanup automatically via atexit).
    pub fn deinitGlobal() void {}

    /// Creates a Server context with the forged cert and private key in PEM format.
    pub fn createServerContext(cert_pem: []const u8, key_pem: []const u8) !*anyopaque {
        const method = c.TLS_server_method();
        const ssl_ctx = c.SSL_CTX_new(method) orelse return error.CertificateError;
        errdefer c.SSL_CTX_free(ssl_ctx);

        // Load certificate from memory BIO
        const bio_cert = c.BIO_new_mem_buf(cert_pem.ptr, @intCast(cert_pem.len)) orelse return error.CertificateError;
        defer _ = c.BIO_free(bio_cert);
        const x509 = c.PEM_read_bio_X509(bio_cert, null, null, null) orelse return error.CertificateError;
        defer c.X509_free(x509);
        if (c.SSL_CTX_use_certificate(ssl_ctx, x509) != 1) {
            return error.CertificateError;
        }

        // Load private key from memory BIO
        const bio_key = c.BIO_new_mem_buf(key_pem.ptr, @intCast(key_pem.len)) orelse return error.CertificateError;
        defer _ = c.BIO_free(bio_key);
        const pkey = c.PEM_read_bio_PrivateKey(bio_key, null, null, null) orelse return error.CertificateError;
        defer c.EVP_PKEY_free(pkey);
        if (c.SSL_CTX_use_PrivateKey(ssl_ctx, pkey) != 1) {
            return error.CertificateError;
        }

        if (c.SSL_CTX_check_private_key(ssl_ctx) != 1) {
            return error.CertificateError;
        }

        const ssl = c.SSL_new(ssl_ctx) orelse return error.CertificateError;
        errdefer c.SSL_free(ssl);

        c.SSL_set_accept_state(ssl);
        _ = c.SSL_set_mode(ssl, c.SSL_MODE_ENABLE_PARTIAL_WRITE | c.SSL_MODE_ACCEPT_MOVING_WRITE_BUFFER);

        const handle = try std.heap.c_allocator.create(SslHandle);
        handle.* = .{
            .ssl = ssl,
            .ssl_ctx = ssl_ctx,
        };
        return @ptrCast(handle);
    }

    /// Creates a Client context to connect to an upstream host.
    pub fn createClientContext(hostname: []const u8) !*anyopaque {
        return createClientContextWithVerify(hostname, true);
    }

    pub fn createClientContextWithVerify(hostname: []const u8, verify_peer: bool) !*anyopaque {
        const method = c.TLS_client_method();
        const ssl_ctx = c.SSL_CTX_new(method) orelse return error.CertificateError;
        errdefer c.SSL_CTX_free(ssl_ctx);

        const ssl = c.SSL_new(ssl_ctx) orelse return error.CertificateError;
        errdefer c.SSL_free(ssl);

        c.SSL_set_connect_state(ssl);
        _ = c.SSL_set_mode(ssl, c.SSL_MODE_ENABLE_PARTIAL_WRITE | c.SSL_MODE_ACCEPT_MOVING_WRITE_BUFFER);

        var hostname_z_buf: [256]u8 = undefined;
        if (hostname.len == 0 or hostname.len >= hostname_z_buf.len) return error.CertificateError;
        @memcpy(hostname_z_buf[0..hostname.len], hostname);
        hostname_z_buf[hostname.len] = 0;

        if (c.SSL_set_tlsext_host_name(ssl, &hostname_z_buf) != 1) {
            return error.CertificateError;
        }

        if (verify_peer) {
            if (c.SSL_CTX_set_default_verify_paths(ssl_ctx) != 1) return error.CertificateError;
            c.SSL_set_verify(ssl, c.SSL_VERIFY_PEER, null);
            const param = c.SSL_get0_param(ssl);
            const verify_ok = if (std.net.Address.parseIp4(hostname, 0) catch null != null)
                c.X509_VERIFY_PARAM_set1_ip_asc(param, &hostname_z_buf)
            else
                c.X509_VERIFY_PARAM_set1_host(param, &hostname_z_buf, 0);
            if (verify_ok != 1) return error.CertificateError;
        } else {
            c.SSL_set_verify(ssl, c.SSL_VERIFY_NONE, null);
        }

        const handle = try std.heap.c_allocator.create(SslHandle);
        handle.* = .{ .ssl = ssl, .ssl_ctx = ssl_ctx };
        return @ptrCast(handle);
    }

    /// Frees an allocated SSL context and associated connection instance.
    pub fn freeContext(ctx: *anyopaque) void {
        const handle: *SslHandle = @ptrCast(@alignCast(ctx));
        c.SSL_free(handle.ssl);
        c.SSL_CTX_free(handle.ssl_ctx);
        std.heap.c_allocator.destroy(handle);
    }

    /// Performs a non-blocking TLS handshake step.
    /// Returns true if handshake succeeded and is complete.
    /// Returns false if handshake requires further I/O (EAGAIN/EWOULDBLOCK).
    /// Returns an error if the handshake failed.
    pub fn doHandshake(ctx: *anyopaque, fd: i32) TlsError!bool {
        const handle: *SslHandle = @ptrCast(@alignCast(ctx));
        const ssl = handle.ssl;

        if (c.SSL_get_fd(ssl) != fd) {
            if (c.SSL_set_fd(ssl, fd) != 1) {
                return error.HandshakeFailed;
            }
        }

        const ret = c.SSL_do_handshake(ssl);
        if (ret == 1) {
            return true;
        }

        const err = c.SSL_get_error(ssl, ret);
        return switch (err) {
            c.SSL_ERROR_WANT_READ, c.SSL_ERROR_WANT_WRITE => false,
            c.SSL_ERROR_ZERO_RETURN => error.ConnectionClosed,
            else => error.HandshakeFailed,
        };
    }
};
