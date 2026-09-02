pub const sni = @import("sni.zig");
pub const extractSni = sni.extractSni;
pub const SniError = sni.SniError;

test {
    _ = @import("sni.zig");
    _ = @import("sni_test.zig");
}
