const sys = @import("../net/sys.zig");
const engine = @import("engine.zig");
const TlsError = engine.TlsError;

/// Transparent non-blocking TLS stream wrapper over a raw socket handle.
pub const TlsStream = struct {
    ctx: *anyopaque,
    fd: sys.Sock,

    pub fn read(self: TlsStream, buffer: []u8) TlsError!usize {
        return engine.TlsEngine.streamRead(self.ctx, self.fd, buffer);
    }

    pub fn write(self: TlsStream, buffer: []const u8) TlsError!usize {
        return engine.TlsEngine.streamWrite(self.ctx, self.fd, buffer);
    }
};
