const builtin = @import("builtin");

const impl = if (builtin.os.tag == .windows)
    @import("engine_windows.zig")
else
    @import("engine_openssl.zig");

pub const TlsError = impl.TlsError;
pub const SslHandle = impl.SslHandle;
pub const TlsEngine = impl.TlsEngine;
pub const ServerAlpnMode = impl.ServerAlpnMode;
pub const ServerTlsOptions = impl.ServerTlsOptions;
pub const ClientAlpnMode = impl.ClientAlpnMode;
