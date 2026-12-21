const std = @import("std");
const sys = @import("../net/sys.zig");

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

pub const ServerAlpnMode = enum {
    /// Production Charon downstream: select only http/1.1 if offered.
    http1_only,
    /// Test fixture: prefer h2 then http/1.1.
    h2_and_http1,
    /// Test fixture: strictly h2 (fatal alert when h2 is not offered).
    h2_only,
};

pub const ServerTlsOptions = struct {
    alpn: ServerAlpnMode = .http1_only,
    /// Restrict the fixture/server context to TLS 1.2 maximum.
    max_tls12: bool = false,
};

pub const ClientAlpnMode = enum {
    none,
    http1_only,
    h2_only,
    both,
};

const AlpnState = struct {
    mode: ServerAlpnMode,
};

pub const SslHandle = struct {
    ssl: *c.SSL,
    ssl_ctx: *c.SSL_CTX,
    alpn_state: ?*AlpnState = null,
};

const ALPN_H1_WIRE = "\x08http/1.1";
const ALPN_H2_WIRE = "\x02h2";
const ALPN_BOTH_WIRE = "\x08http/1.1\x02h2";

fn findAlpnProtocol(offered: []const u8, name: []const u8) bool {
    var i: usize = 0;
    while (i < offered.len) {
        const len = offered[i];
        i += 1;
        if (i + len > offered.len) return false;
        if (len == name.len and std.mem.eql(u8, offered[i .. i + len], name)) return true;
        i += len;
    }
    return false;
}

fn alpnServerSelectCb(
    ssl: ?*c.SSL,
    out: [*c][*c]const u8,
    outlen: [*c]u8,
    in: [*c]const u8,
    inlen: c_uint,
    arg: ?*anyopaque,
) callconv(.C) c_int {
    _ = ssl;
    const state: *AlpnState = @ptrCast(@alignCast(arg orelse return c.SSL_TLSEXT_ERR_NOACK));
    const offered = in[0..@intCast(inlen)];
    const selected: ?[]const u8 = switch (state.mode) {
        .http1_only => if (findAlpnProtocol(offered, "http/1.1")) "http/1.1" else null,
        .h2_and_http1 => if (findAlpnProtocol(offered, "h2"))
            "h2"
        else if (findAlpnProtocol(offered, "http/1.1"))
            "http/1.1"
        else
            null,
        .h2_only => if (findAlpnProtocol(offered, "h2"))
            "h2"
        else
            return c.SSL_TLSEXT_ERR_ALERT_FATAL,
    };
    if (selected) |proto| {
        out[0] = proto.ptr;
        outlen[0] = @intCast(proto.len);
        return c.SSL_TLSEXT_ERR_OK;
    }
    return c.SSL_TLSEXT_ERR_NOACK;
}

pub const TlsEngine = struct {
    /// Global initialization for OpenSSL.
    pub fn initGlobal() !void {
        _ = c.OPENSSL_init_ssl(0, null);
    }

    /// Global cleanup for OpenSSL (no-op; OpenSSL 1.1+ handles cleanup automatically via atexit).
    pub fn deinitGlobal() void {}

    /// Creates a Server context with the forged cert and private key in PEM
    /// format. Production Charon downstream ALPN offers/selects http/1.1 only.
    pub fn createServerContext(cert_pem: []const u8, key_pem: []const u8) !*anyopaque {
        return createServerContextWithOptions(cert_pem, key_pem, .{});
    }

    pub fn createServerContextWithOptions(
        cert_pem: []const u8,
        key_pem: []const u8,
        options: ServerTlsOptions,
    ) !*anyopaque {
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

        const alpn_state = try std.heap.c_allocator.create(AlpnState);
        errdefer std.heap.c_allocator.destroy(alpn_state);
        alpn_state.* = .{ .mode = options.alpn };
        c.SSL_CTX_set_alpn_select_cb(ssl_ctx, alpnServerSelectCb, @ptrCast(alpn_state));

        if (options.max_tls12) {
            if (c.SSL_CTX_ctrl(ssl_ctx, c.SSL_CTRL_SET_MAX_PROTO_VERSION, c.TLS1_2_VERSION, null) != 1) {
                return error.CertificateError;
            }
        }

        const ssl = c.SSL_new(ssl_ctx) orelse return error.CertificateError;
        errdefer c.SSL_free(ssl);

        c.SSL_set_accept_state(ssl);
        _ = c.SSL_set_mode(ssl, c.SSL_MODE_ENABLE_PARTIAL_WRITE | c.SSL_MODE_ACCEPT_MOVING_WRITE_BUFFER);

        const handle = try std.heap.c_allocator.create(SslHandle);
        handle.* = .{
            .ssl = ssl,
            .ssl_ctx = ssl_ctx,
            .alpn_state = alpn_state,
        };
        return @ptrCast(handle);
    }

    /// Creates a Client context to connect to an upstream host.
    pub fn createClientContext(hostname: []const u8) !*anyopaque {
        return createClientContextWithVerify(hostname, true);
    }

    pub fn createClientContextWithVerify(hostname: []const u8, verify_peer: bool) !*anyopaque {
        return createClientContextWithVerifyAndAlpn(hostname, verify_peer, .none);
    }

    /// Spec 407: create an upstream client context with an explicit ALPN
    /// offer list. The proxy offers ["http/1.1", "h2"] (or h1-only after a
    /// cached downgrade decision); other components keep the default none.
    pub fn createClientContextWithAlpn(
        hostname: []const u8,
        verify_peer: bool,
        alpn: ClientAlpnMode,
    ) !*anyopaque {
        return createClientContextWithVerifyAndAlpn(hostname, verify_peer, alpn);
    }

    pub fn createClientContextWithVerifyAndAlpn(
        hostname: []const u8,
        verify_peer: bool,
        alpn: ClientAlpnMode,
    ) !*anyopaque {
        const method = c.TLS_client_method();
        const ssl_ctx = c.SSL_CTX_new(method) orelse return error.CertificateError;
        errdefer c.SSL_CTX_free(ssl_ctx);

        const ssl = c.SSL_new(ssl_ctx) orelse return error.CertificateError;
        errdefer c.SSL_free(ssl);

        c.SSL_set_connect_state(ssl);
        _ = c.SSL_set_mode(ssl, c.SSL_MODE_ENABLE_PARTIAL_WRITE | c.SSL_MODE_ACCEPT_MOVING_WRITE_BUFFER);

        switch (alpn) {
            .none => {},
            .http1_only => {
                if (c.SSL_set_alpn_protos(ssl, ALPN_H1_WIRE.ptr, ALPN_H1_WIRE.len) != 0) return error.CertificateError;
            },
            .h2_only => {
                if (c.SSL_set_alpn_protos(ssl, ALPN_H2_WIRE.ptr, ALPN_H2_WIRE.len) != 0) return error.CertificateError;
            },
            .both => {
                if (c.SSL_set_alpn_protos(ssl, ALPN_BOTH_WIRE.ptr, ALPN_BOTH_WIRE.len) != 0) return error.CertificateError;
            },
        }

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

    /// Returns the ALPN protocol negotiated on this context.
    pub fn getSelectedAlpn(ctx: *anyopaque) @import("../event/event.zig").Alpn {
        const handle: *SslHandle = @ptrCast(@alignCast(ctx));
        var data: [*c]const u8 = undefined;
        var len: c_uint = 0;
        c.SSL_get0_alpn_selected(handle.ssl, &data, &len);
        if (len == 2 and std.mem.eql(u8, data[0..2], "h2")) return .h2;
        if (len == 8 and std.mem.eql(u8, data[0..8], "http/1.1")) return .http1;
        return .none;
    }

    /// Returns the negotiated TLS protocol version from OpenSSL truth.
    pub fn getNegotiatedTlsVersion(ctx: *anyopaque) @import("../event/event.zig").TlsVersion {
        const handle: *SslHandle = @ptrCast(@alignCast(ctx));
        const version = c.SSL_version(handle.ssl);
        if (version == 0x0304) return .tls13;
        if (version == 0x0303) return .tls12;
        return .unknown;
    }

    /// Frees an allocated SSL context and associated connection instance.
    pub fn freeContext(ctx: *anyopaque) void {
        const handle: *SslHandle = @ptrCast(@alignCast(ctx));
        if (handle.alpn_state) |state| std.heap.c_allocator.destroy(state);
        c.SSL_free(handle.ssl);
        c.SSL_CTX_free(handle.ssl_ctx);
        std.heap.c_allocator.destroy(handle);
    }

    /// Performs a non-blocking TLS handshake step.
    /// Returns true if handshake succeeded and is complete.
    /// Returns false if handshake requires further I/O (EAGAIN/EWOULDBLOCK).
    /// Returns an error if the handshake failed.
    pub fn doHandshake(ctx: *anyopaque, fd: sys.Sock) TlsError!bool {
        const handle: *SslHandle = @ptrCast(@alignCast(ctx));
        const ssl = handle.ssl;
        const cfd: c_int = if (comptime sys.is_windows) @intCast(fd) else fd;

        if (c.SSL_get_fd(ssl) != cfd) {
            if (c.SSL_set_fd(ssl, cfd) != 1) {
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

    pub fn streamRead(ctx: *anyopaque, fd: sys.Sock, buffer: []u8) TlsError!usize {
        if (buffer.len == 0) return 0;
        const handle: *SslHandle = @ptrCast(@alignCast(ctx));
        const ssl = handle.ssl;
        const cfd: c_int = if (comptime sys.is_windows) @intCast(fd) else fd;
        if (c.SSL_get_fd(ssl) != cfd) {
            if (c.SSL_set_fd(ssl, cfd) != 1) return error.ConnectionClosed;
        }
        const bytes_to_read: c_int = @intCast(@min(buffer.len, std.math.maxInt(c_int)));
        const ret = c.SSL_read(ssl, buffer.ptr, bytes_to_read);
        if (ret > 0) return @intCast(ret);
        const err = c.SSL_get_error(ssl, ret);
        return switch (err) {
            c.SSL_ERROR_WANT_READ => error.ReadWouldBlock,
            c.SSL_ERROR_WANT_WRITE => error.WriteWouldBlock,
            c.SSL_ERROR_ZERO_RETURN => error.ConnectionClosed,
            else => error.ConnectionClosed,
        };
    }

    pub fn streamWrite(ctx: *anyopaque, fd: sys.Sock, buffer: []const u8) TlsError!usize {
        if (buffer.len == 0) return 0;
        const handle: *SslHandle = @ptrCast(@alignCast(ctx));
        const ssl = handle.ssl;
        const cfd: c_int = if (comptime sys.is_windows) @intCast(fd) else fd;
        if (c.SSL_get_fd(ssl) != cfd) {
            if (c.SSL_set_fd(ssl, cfd) != 1) return error.ConnectionClosed;
        }
        const bytes_to_write: c_int = @intCast(@min(buffer.len, std.math.maxInt(c_int)));
        const ret = c.SSL_write(ssl, buffer.ptr, bytes_to_write);
        if (ret > 0) return @intCast(ret);
        const err = c.SSL_get_error(ssl, ret);
        return switch (err) {
            c.SSL_ERROR_WANT_READ => error.ReadWouldBlock,
            c.SSL_ERROR_WANT_WRITE => error.WriteWouldBlock,
            c.SSL_ERROR_ZERO_RETURN => error.ConnectionClosed,
            else => error.ConnectionClosed,
        };
    }
};
