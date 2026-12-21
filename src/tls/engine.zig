const build_options = @import("build_options");

const impl = if (build_options.tls_stub)
    @import("engine_windows.zig")
else
    @import("engine_openssl.zig");

pub const TlsError = impl.TlsError;
pub const SslHandle = impl.SslHandle;
pub const TlsEngine = impl.TlsEngine;
pub const ServerAlpnMode = impl.ServerAlpnMode;
pub const ServerTlsOptions = impl.ServerTlsOptions;
pub const ClientAlpnMode = impl.ClientAlpnMode;
