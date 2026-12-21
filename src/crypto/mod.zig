pub const der = @import("der.zig");
pub const ca = @import("ca.zig");
pub const lru = @import("lru.zig");
pub const forge = @import("forge.zig");

pub const DerBuilder = der.DerBuilder;
pub const Tag = der.Tag;
pub const oids = der.oids;
pub const formatUtcTime = der.formatUtcTime;
pub const derToPem = der.derToPem;
pub const pemToDer = der.pemToDer;

pub const RootCa = ca.RootCa;
pub const CaConfig = ca.CaConfig;
pub const CaError = ca.CaError;
pub const buildRootCaCertificateDer = ca.buildRootCaCertificateDer;
pub const encodeEcPrivateKeyPem = ca.encodeEcPrivateKeyPem;
pub const parseEcPrivateKey = ca.parseEcPrivateKey;

pub const LruCache = lru.LruCache;
pub const CertKeyPair = forge.CertKeyPair;
pub const CertificateForge = forge.CertificateForge;
pub const buildLeafCertificateDer = forge.buildLeafCertificateDer;

test {
    if (comptime @import("builtin").os.tag != .windows) {
        _ = @import("ca_test.zig");
        _ = @import("forge_test.zig");
    }
}
