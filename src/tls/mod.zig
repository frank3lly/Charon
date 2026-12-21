const builtin = @import("builtin");
pub const sni = @import("sni.zig");
pub const extractSni = sni.extractSni;
pub const SniError = sni.SniError;

pub const engine = @import("engine.zig");
pub const TlsEngine = engine.TlsEngine;
pub const TlsError = engine.TlsError;
pub const SslHandle = engine.SslHandle;

pub const stream = @import("stream.zig");
pub const TlsStream = stream.TlsStream;

test {
    _ = @import("sni.zig");
    _ = @import("sni_test.zig");
    if (comptime builtin.os.tag != .windows) {
        _ = @import("stream_test.zig");
    }
}
