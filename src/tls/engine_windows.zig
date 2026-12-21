//! Windows TLS engine fallback.
//!
//! Native Windows support currently uses this compile-safe fallback when the
//! OpenSSL development libraries are not available to the build. It preserves
//! the complete TlsEngine interface so the proxy, terminal, IOCP loop, and
//! plaintext HTTP paths build and run; TLS MITM requires a build with OpenSSL.
const std = @import("std");
const sys = @import("../net/sys.zig");
const event_mod = @import("../event/event.zig");

pub const TlsError = error{
    HandshakeFailed,
    CertificateError,
    ReadWouldBlock,
    WriteWouldBlock,
    ConnectionClosed,
    UnknownContext,
    TlsUnsupported,
};

pub const ServerAlpnMode = enum {
    http1_only,
    h2_and_http1,
    h2_only,
};

pub const ServerTlsOptions = struct {
    alpn: ServerAlpnMode = .http1_only,
    max_tls12: bool = false,
};

pub const ClientAlpnMode = enum {
    none,
    http1_only,
    h2_only,
    both,
};

pub const SslHandle = struct {
    placeholder: u8 = 0,
};

pub const TlsEngine = struct {
    pub fn initGlobal() !void {}

    pub fn deinitGlobal() void {}

    pub fn createServerContext(_: []const u8, _: []const u8) !*anyopaque {
        return error.TlsUnsupported;
    }

    pub fn createServerContextWithOptions(_: []const u8, _: []const u8, _: ServerTlsOptions) !*anyopaque {
        return error.TlsUnsupported;
    }

    pub fn createClientContext(_: []const u8) !*anyopaque {
        return error.TlsUnsupported;
    }

    pub fn createClientContextWithVerify(_: []const u8, _: bool) !*anyopaque {
        return error.TlsUnsupported;
    }

    pub fn createClientContextWithAlpn(_: []const u8, _: bool, _: ClientAlpnMode) !*anyopaque {
        return error.TlsUnsupported;
    }

    pub fn createClientContextWithVerifyAndAlpn(_: []const u8, _: bool, _: ClientAlpnMode) !*anyopaque {
        return error.TlsUnsupported;
    }

    pub fn freeContext(_: *anyopaque) void {}

    pub fn doHandshake(_: *anyopaque, _: sys.Sock) TlsError!bool {
        return error.TlsUnsupported;
    }

    pub fn streamRead(_: *anyopaque, _: sys.Sock, _: []u8) TlsError!usize {
        return error.TlsUnsupported;
    }

    pub fn streamWrite(_: *anyopaque, _: sys.Sock, _: []const u8) TlsError!usize {
        return error.TlsUnsupported;
    }

    pub fn getSelectedAlpn(_: *anyopaque) event_mod.Alpn {
        return .none;
    }

    pub fn getNegotiatedTlsVersion(_: *anyopaque) event_mod.TlsVersion {
        return .unknown;
    }
};
