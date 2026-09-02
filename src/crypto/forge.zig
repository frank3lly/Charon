const std = @import("std");
const ca = @import("ca.zig");
const lru = @import("lru.zig");
const der = @import("der.zig");
const DerBuilder = der.DerBuilder;
const ecdsa = std.crypto.sign.ecdsa.EcdsaP256Sha256;

/// A pair consisting of a private key and a forged X.509 leaf certificate in DER format.
pub const CertKeyPair = struct {
    key_pair: ecdsa.KeyPair,
    cert_der: []const u8,

    pub fn toPem(self: CertKeyPair, allocator: std.mem.Allocator) ![]u8 {
        return der.derToPem(allocator, self.cert_der, "CERTIFICATE");
    }
};

/// Dynamic TLS Certificate Forge backed by an in-memory LRU cache.
pub const CertificateForge = struct {
    allocator: std.mem.Allocator,
    root_ca: *ca.RootCa,
    cache: lru.LruCache([]const u8, CertKeyPair),

    pub fn init(allocator: std.mem.Allocator, root_ca: *ca.RootCa) CertificateForge {
        return initWithCapacity(allocator, root_ca, 1024);
    }

    pub fn initWithCapacity(allocator: std.mem.Allocator, root_ca: *ca.RootCa, capacity: usize) CertificateForge {
        var cache = lru.LruCache([]const u8, CertKeyPair).init(allocator, capacity);
        cache.on_evict = onEvict;
        return .{
            .allocator = allocator,
            .root_ca = root_ca,
            .cache = cache,
        };
    }

    fn onEvict(allocator: std.mem.Allocator, entry: lru.LruCache([]const u8, CertKeyPair).Entry) void {
        allocator.free(entry.key);
        allocator.free(entry.value.cert_der);
    }

    pub fn deinit(self: *CertificateForge) void {
        self.cache.deinit();
    }

    /// Retrieves an existing forged certificate from cache, or dynamically generates,
    /// signs, and caches a new one for the given hostname.
    pub fn getOrCreate(self: *CertificateForge, hostname: []const u8) !CertKeyPair {
        if (self.cache.get(hostname)) |cached| {
            return cached;
        }

        const new_pair = try self.forge(hostname);
        errdefer self.allocator.free(new_pair.cert_der);

        const cache_key = try self.allocator.dupe(u8, hostname);
        errdefer self.allocator.free(cache_key);

        try self.cache.put(cache_key, new_pair);
        return new_pair;
    }

    /// Forges a new leaf certificate for the given hostname signed by the Root CA.
    pub fn forge(self: *CertificateForge, hostname: []const u8) !CertKeyPair {
        const kp = ecdsa.KeyPair.generate();
        const cert_der = try buildLeafCertificateDer(self.allocator, kp, self.root_ca, hostname);
        return CertKeyPair{
            .key_pair = kp,
            .cert_der = cert_der,
        };
    }
};

/// Builds a signed X.509v3 leaf certificate in DER format.
pub fn buildLeafCertificateDer(
    allocator: std.mem.Allocator,
    kp: ecdsa.KeyPair,
    root_ca: *const ca.RootCa,
    hostname: []const u8,
) ![]u8 {
    var tbs = DerBuilder.init(allocator);
    defer tbs.deinit();

    // 1. Version [0] EXPLICIT INTEGER 2 (v3)
    {
        var v_builder = DerBuilder.init(allocator);
        defer v_builder.deinit();
        try v_builder.appendIntegerU64(2);
        try tbs.appendContextSpecific(0, v_builder.getSlice());
    }

    // 2. Serial number (positive random 16 bytes)
    {
        var serial_bytes: [16]u8 = undefined;
        std.crypto.random.bytes(&serial_bytes);
        serial_bytes[0] &= 0x7F; // ensure positive
        if (serial_bytes[0] == 0) serial_bytes[0] = 1;
        try tbs.appendInteger(&serial_bytes);
    }

    // 3. Signature algorithm (ecdsa-with-SHA256)
    {
        var sig_algo = DerBuilder.init(allocator);
        defer sig_algo.deinit();
        try sig_algo.appendOid(&der.oids.ecdsa_with_sha256);
        try tbs.appendSequence(sig_algo.getSlice());
    }

    // 4. Issuer Name (exact bytes from Root CA's Subject)
    {
        const parsed_ca = try std.crypto.Certificate.parse(.{ .buffer = root_ca.cert_der, .index = 0 });
        try tbs.appendSequence(parsed_ca.subject());
    }

    // 5. Validity: 24 hours (86400 seconds)
    {
        const now_sec: u64 = @intCast(@max(0, std.time.timestamp()));
        const not_after_sec: u64 = now_sec + 86400;

        var not_before_buf: [13]u8 = undefined;
        const not_before_str = der.formatUtcTime(now_sec, &not_before_buf);

        var not_after_buf: [13]u8 = undefined;
        const not_after_str = der.formatUtcTime(not_after_sec, &not_after_buf);

        var val_builder = DerBuilder.init(allocator);
        defer val_builder.deinit();
        try val_builder.appendUtcTime(not_before_str);
        try val_builder.appendUtcTime(not_after_str);
        try tbs.appendSequence(val_builder.getSlice());
    }

    // 6. Subject Name: CN = hostname (truncated to 64 chars if longer)
    {
        const cn = if (hostname.len > 64) hostname[0..64] else hostname;
        const subject_bytes = try ca.buildName(allocator, cn);
        defer allocator.free(subject_bytes);
        try tbs.append(subject_bytes);
    }

    // 7. SubjectPublicKeyInfo
    {
        const spki_bytes = try ca.buildSubjectPublicKeyInfo(allocator, kp.public_key);
        defer allocator.free(spki_bytes);
        try tbs.append(spki_bytes);
    }

    // 8. Extensions [3] EXPLICIT
    {
        const ext_bytes = try buildLeafExtensions(allocator, hostname, kp.public_key, root_ca.key_pair.public_key);
        defer allocator.free(ext_bytes);
        try tbs.appendContextSpecific(3, ext_bytes);
    }

    // Wrap TBSCertificate in SEQUENCE
    var tbs_seq = try tbs.intoSequence();
    defer tbs_seq.deinit();
    const tbs_der = tbs_seq.getSlice();

    // 9. Sign TBSCertificate with Root CA private key
    const sig = try root_ca.key_pair.sign(tbs_der, null);
    var sig_der_buf: [ecdsa.Signature.der_encoded_length_max]u8 = undefined;
    const sig_der = sig.toDer(&sig_der_buf);

    // 10. Assemble final Certificate SEQUENCE
    var cert = DerBuilder.init(allocator);
    defer cert.deinit();

    try cert.append(tbs_der);

    // signatureAlgorithm
    {
        var sig_algo = DerBuilder.init(allocator);
        defer sig_algo.deinit();
        try sig_algo.appendOid(&der.oids.ecdsa_with_sha256);
        try cert.appendSequence(sig_algo.getSlice());
    }

    // signatureValue (BIT STRING with 0 unused bits)
    try cert.appendBitString(sig_der, 0);

    var cert_seq = try cert.intoSequence();
    defer cert_seq.deinit();

    return allocator.dupe(u8, cert_seq.getSlice());
}

fn buildLeafExtensions(
    allocator: std.mem.Allocator,
    hostname: []const u8,
    leaf_pub: ecdsa.PublicKey,
    ca_pub: ecdsa.PublicKey,
) ![]u8 {
    var exts = DerBuilder.init(allocator);
    defer exts.deinit();

    // 1. Subject Alternative Name (SAN)
    {
        var gn_builder = DerBuilder.init(allocator);
        defer gn_builder.deinit();

        // Check if hostname is an IPv4 literal
        if (std.net.Address.parseIp4(hostname, 0) catch null) |ip4| {
            // GeneralName iPAddress tag [7] primitive: 0x87
            const ip_bytes = std.mem.asBytes(&ip4.in.sa.addr);
            try gn_builder.appendTagAndLength(0x87, ip_bytes.len);
            try gn_builder.append(ip_bytes);
        }

        // GeneralName dNSName tag [2] primitive: 0x82
        try gn_builder.appendTagAndLength(0x82, hostname.len);
        try gn_builder.append(hostname);

        var san_seq = try gn_builder.intoSequence();
        defer san_seq.deinit();

        var ext = DerBuilder.init(allocator);
        defer ext.deinit();
        try ext.appendOid(&der.oids.subject_alt_name);
        try ext.appendOctetString(san_seq.getSlice());
        try exts.appendSequence(ext.getSlice());
    }

    // 2. Basic Constraints: CA:FALSE (empty sequence 0x30, 0x00)
    {
        var bc_seq = DerBuilder.init(allocator);
        defer bc_seq.deinit();
        try bc_seq.appendTagAndLength(@intFromEnum(der.Tag.sequence), 0);

        var ext = DerBuilder.init(allocator);
        defer ext.deinit();
        try ext.appendOid(&der.oids.basic_constraints);
        try ext.appendOctetString(bc_seq.getSlice());
        try exts.appendSequence(ext.getSlice());
    }

    // 3. Key Usage: digitalSignature (critical: true)
    {
        var ku_val = DerBuilder.init(allocator);
        defer ku_val.deinit();
        // 0x80 = bit 0 (digitalSignature), 7 unused bits
        try ku_val.appendBitString(&[_]u8{0x80}, 7);

        var ext = DerBuilder.init(allocator);
        defer ext.deinit();
        try ext.appendOid(&der.oids.key_usage);
        try ext.appendBoolean(true); // critical
        try ext.appendOctetString(ku_val.getSlice());
        try exts.appendSequence(ext.getSlice());
    }

    // 4. Extended Key Usage: serverAuth
    {
        var eku_seq = DerBuilder.init(allocator);
        defer eku_seq.deinit();
        try eku_seq.appendOid(&der.oids.server_auth);
        var eku_val = try eku_seq.intoSequence();
        defer eku_val.deinit();

        var ext = DerBuilder.init(allocator);
        defer ext.deinit();
        try ext.appendOid(&der.oids.ext_key_usage);
        try ext.appendOctetString(eku_val.getSlice());
        try exts.appendSequence(ext.getSlice());
    }

    // 5. Subject Key Identifier (SHA-1 of leaf uncompressed public key)
    {
        const uncompressed = leaf_pub.toUncompressedSec1();
        var ski: [20]u8 = undefined;
        std.crypto.hash.Sha1.hash(&uncompressed, &ski, .{});

        var ski_val = DerBuilder.init(allocator);
        defer ski_val.deinit();
        try ski_val.appendOctetString(&ski);

        var ext = DerBuilder.init(allocator);
        defer ext.deinit();
        try ext.appendOid(&der.oids.subject_key_identifier);
        try ext.appendOctetString(ski_val.getSlice());
        try exts.appendSequence(ext.getSlice());
    }

    // 6. Authority Key Identifier (matches CA public key SHA-1)
    {
        const ca_uncompressed = ca_pub.toUncompressedSec1();
        var aki_hash: [20]u8 = undefined;
        std.crypto.hash.Sha1.hash(&ca_uncompressed, &aki_hash, .{});

        var aki_val = DerBuilder.init(allocator);
        defer aki_val.deinit();
        // [0] IMPLICIT KeyIdentifier tag 0x80
        try aki_val.appendTagAndLength(0x80, aki_hash.len);
        try aki_val.append(&aki_hash);
        var aki_seq = try aki_val.intoSequence();
        defer aki_seq.deinit();

        var ext = DerBuilder.init(allocator);
        defer ext.deinit();
        try ext.appendOid(&der.oids.authority_key_identifier);
        try ext.appendOctetString(aki_seq.getSlice());
        try exts.appendSequence(ext.getSlice());
    }

    var exts_seq = try exts.intoSequence();
    defer exts_seq.deinit();

    return allocator.dupe(u8, exts_seq.getSlice());
}
