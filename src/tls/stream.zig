const std = @import("std");
const engine = @import("engine.zig");
const TlsError = engine.TlsError;
const SslHandle = engine.SslHandle;
const c = engine.c;

/// Transparent non-blocking TLS stream wrapper over a raw socket file descriptor.
pub const TlsStream = struct {
    ctx: *anyopaque,
    fd: i32,

    /// Decrypts and reads incoming TLS data into buffer.
    /// Maps non-blocking OpenSSL returns to TlsError.ReadWouldBlock.
    pub fn read(self: TlsStream, buffer: []u8) TlsError!usize {
        if (buffer.len == 0) return 0;
        const handle: *SslHandle = @ptrCast(@alignCast(self.ctx));
        const ssl = handle.ssl;

        if (c.SSL_get_fd(ssl) != self.fd) {
            if (c.SSL_set_fd(ssl, self.fd) != 1) {
                return error.ConnectionClosed;
            }
        }

        const bytes_to_read: c_int = @intCast(@min(buffer.len, std.math.maxInt(c_int)));
        const ret = c.SSL_read(ssl, buffer.ptr, bytes_to_read);

        if (ret > 0) {
            return @intCast(ret);
        }

        const err = c.SSL_get_error(ssl, ret);
        return switch (err) {
            c.SSL_ERROR_WANT_READ => error.ReadWouldBlock,
            c.SSL_ERROR_WANT_WRITE => error.WriteWouldBlock,
            c.SSL_ERROR_ZERO_RETURN => error.ConnectionClosed,
            else => error.ConnectionClosed,
        };
    }

    /// Encrypts and writes outgoing plaintext data to the TLS stream.
    /// Maps non-blocking OpenSSL returns to TlsError.WriteWouldBlock.
    pub fn write(self: TlsStream, buffer: []const u8) TlsError!usize {
        if (buffer.len == 0) return 0;
        const handle: *SslHandle = @ptrCast(@alignCast(self.ctx));
        const ssl = handle.ssl;

        if (c.SSL_get_fd(ssl) != self.fd) {
            if (c.SSL_set_fd(ssl, self.fd) != 1) {
                return error.ConnectionClosed;
            }
        }

        const bytes_to_write: c_int = @intCast(@min(buffer.len, std.math.maxInt(c_int)));
        const ret = c.SSL_write(ssl, buffer.ptr, bytes_to_write);

        if (ret > 0) {
            return @intCast(ret);
        }

        const err = c.SSL_get_error(ssl, ret);
        return switch (err) {
            c.SSL_ERROR_WANT_READ => error.ReadWouldBlock,
            c.SSL_ERROR_WANT_WRITE => error.WriteWouldBlock,
            c.SSL_ERROR_ZERO_RETURN => error.ConnectionClosed,
            else => error.ConnectionClosed,
        };
    }
};
