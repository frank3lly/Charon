const std = @import("std");
const ecdsa = std.crypto.sign.ecdsa.EcdsaP256Sha256;
const der = @import("der.zig");
const DerBuilder = der.DerBuilder;

pub const CaError = error{
    CorruptCertificate,
    CorruptPrivateKey,
    InvalidPem,
    DirectoryCreationFailed,
    FileWriteFailed,
    FileReadFailed,
} || std.mem.Allocator.Error;

pub const CaConfig = struct {
    /// Custom directory to store or load CA files. If null, defaults to ~/.config/charon/ca/
    dir_path: ?[]const u8 = null,
    /// Common Name for Root CA certificate. Default: "Charon Root CA"
    common_name: []const u8 = "Charon Root CA",
    /// Validity in days. Default: 3650 (10 years)
    validity_days: u32 = 3650,
    /// Whether to print install instructions to stdout on first-time generation
    print_instructions: bool = true,
};

pub const RootCa = struct {
    key_pair: ecdsa.KeyPair,
    cert_pem: []const u8,
    cert_der: []const u8,
    ca_dir: []const u8,

    /// Initializes or loads the Root CA from default location (~/.config/charon/ca/).
    pub fn init(allocator: std.mem.Allocator) !RootCa {
        return initWithConfig(allocator, .{});
    }

    /// Initializes or loads the Root CA with custom configuration.
    pub fn initWithConfig(allocator: std.mem.Allocator, config: CaConfig) !RootCa {
        const ca_dir = try resolveCaDir(allocator, config.dir_path);
        errdefer allocator.free(ca_dir);

        const cert_path = try std.fs.path.join(allocator, &[_][]const u8{ ca_dir, "cert.pem" });
        defer allocator.free(cert_path);

        const key_path = try std.fs.path.join(allocator, &[_][]const u8{ ca_dir, "charon.key" });
        defer allocator.free(key_path);

        // Check if existing CA files exist
        const cert_exists = fileExists(cert_path);
        const key_exists = fileExists(key_path);

        if (cert_exists and key_exists) {
            // Load existing CA
            return loadExistingCa(allocator, ca_dir, cert_path, key_path);
        } else {
            // Generate brand new CA
            return generateNewCa(allocator, ca_dir, cert_path, key_path, config);
        }
    }

    pub fn deinit(self: *RootCa, allocator: std.mem.Allocator) void {
        allocator.free(self.cert_pem);
        allocator.free(self.cert_der);
        allocator.free(self.ca_dir);
    }

    /// Computes the SHA-256 fingerprint of the DER-encoded certificate.
    pub fn getFingerprintSha256(self: *const RootCa) [32]u8 {
        var fp: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(self.cert_der, &fp, .{});
        return fp;
    }

    /// Formats the SHA-256 fingerprint as uppercase colon-separated hex string (e.g. "AA:BB:CC:...").
    /// Buffer must be at least 95 bytes (32 * 2 + 31).
    pub fn formatFingerprintColon(fp: [32]u8, buf: *[95]u8) []const u8 {
        var offset: usize = 0;
        for (fp, 0..) |byte, i| {
            _ = std.fmt.bufPrint(buf[offset .. offset + 2], "{X:0>2}", .{byte}) catch unreachable;
            offset += 2;
            if (i + 1 < 32) {
                buf[offset] = ':';
                offset += 1;
            }
        }
        return buf[0..offset];
    }

    /// Formats the SHA-256 fingerprint as continuous lowercase hex string (64 bytes).
    pub fn formatFingerprintHex(fp: [32]u8, buf: *[64]u8) []const u8 {
        _ = std.fmt.bufPrint(buf, "{x:0>64}", .{std.fmt.fmtSliceHexLower(&fp)}) catch unreachable;
        return buf;
    }

    /// Prints the SHA-256 fingerprint and OS-specific trust store installation instructions.
    pub fn printInstallInstructions(cert_path: []const u8, fingerprint: [32]u8, writer: anytype) !void {
        var colon_buf: [95]u8 = undefined;
        const colon_fp = formatFingerprintColon(fingerprint, &colon_buf);

        try writer.print(
            \\
            \\================================================================================
            \\  Charon Root CA Generated Successfully
            \\================================================================================
            \\  Certificate: {s}
            \\  SHA-256 Fingerprint:
            \\    {s}
            \\
            \\  Trust Store Installation Instructions:
            \\  ------------------------------------------------------------------------------
            \\  • Linux:
            \\      sudo cp "{s}" /usr/local/share/ca-certificates/charon.crt
            \\      sudo update-ca-certificates
            \\
            \\  • macOS:
            \\      sudo security add-trusted-cert -d -r trustRoot -k /Library/Keychains/System.keychain "{s}"
            \\
            \\  • Firefox:
            \\      Open about:preferences#privacy
            \\      Scroll to Certificates -> View Certificates...
            \\      Click "Import...", select "{s}", and check:
            \\      "Trust this CA to identify websites."
            \\================================================================================
            \\
        , .{
            cert_path,
            colon_fp,
            cert_path,
            cert_path,
            cert_path,
        });
    }
};

fn fileExists(path: []const u8) bool {
    const file = std.fs.cwd().openFile(path, .{}) catch return false;
    file.close();
    return true;
}

fn resolveCaDir(allocator: std.mem.Allocator, custom_path: ?[]const u8) ![]const u8 {
    if (custom_path) |p| {
        return allocator.dupe(u8, p);
    }

    if (comptime @import("../platform.zig").is_windows) {
        if (std.process.getEnvVarOwned(allocator, "APPDATA")) |appdata| {
            defer allocator.free(appdata);
            return std.fs.path.join(allocator, &[_][]const u8{ appdata, "charon", "ca" });
        } else |_| {}
        return allocator.dupe(u8, "charon\\ca");
    }

    if (std.process.getEnvVarOwned(allocator, "XDG_CONFIG_HOME")) |xdg| {
        defer allocator.free(xdg);
        return std.fs.path.join(allocator, &[_][]const u8{ xdg, "charon", "ca" });
    } else |_| {}

    if (std.process.getEnvVarOwned(allocator, "HOME")) |home| {
        defer allocator.free(home);
        return std.fs.path.join(allocator, &[_][]const u8{ home, ".config", "charon", "ca" });
    } else |_| {}

    return allocator.dupe(u8, ".config/charon/ca");
}

fn loadExistingCa(
    allocator: std.mem.Allocator,
    ca_dir: []const u8,
    cert_path: []const u8,
    key_path: []const u8,
) !RootCa {
    // Read and enforce permissions on key_path
    const key_file = std.fs.cwd().openFile(key_path, .{ .mode = .read_write }) catch |err| switch (err) {
        error.AccessDenied => try std.fs.cwd().openFile(key_path, .{ .mode = .read_only }),
        else => return error.FileReadFailed,
    };
    defer key_file.close();

    // Check and tighten permissions if too open
    if (comptime !@import("../platform.zig").is_windows) {
        if (key_file.stat()) |st| {
            if ((st.mode & 0o077) != 0) {
                if (comptime !@import("../platform.zig").is_windows) key_file.chmod(0o600) catch {};
            }
        } else |_| {}
    }

    const key_bytes = key_file.readToEndAlloc(allocator, 1024 * 1024) catch return error.FileReadFailed;
    defer allocator.free(key_bytes);

    const key_pair = parseEcPrivateKey(allocator, key_bytes) catch {
        std.log.warn("Corrupt CA private key at {s}. Please delete {s} and restart.", .{ key_path, ca_dir });
        return error.CorruptPrivateKey;
    };

    // Read cert.pem
    const cert_file = std.fs.cwd().openFile(cert_path, .{}) catch return error.FileReadFailed;
    defer cert_file.close();

    const cert_pem = cert_file.readToEndAlloc(allocator, 1024 * 1024) catch return error.FileReadFailed;
    errdefer allocator.free(cert_pem);

    const cert_der = der.pemToDer(allocator, cert_pem) catch {
        std.log.warn("Corrupt CA certificate at {s}. Please delete {s} and restart.", .{ cert_path, ca_dir });
        return error.CorruptCertificate;
    };
    errdefer allocator.free(cert_der);

    // Validate X.509 certificate structure using std.crypto.Certificate parser
    const cert_parsed = std.crypto.Certificate.parse(.{ .buffer = cert_der, .index = 0 }) catch {
        std.log.warn("Invalid X.509 certificate structure at {s}. Please delete {s} and restart.", .{ cert_path, ca_dir });
        return error.CorruptCertificate;
    };
    _ = cert_parsed;

    return RootCa{
        .key_pair = key_pair,
        .cert_pem = cert_pem,
        .cert_der = cert_der,
        .ca_dir = ca_dir,
    };
}

fn generateNewCa(
    allocator: std.mem.Allocator,
    ca_dir: []const u8,
    cert_path: []const u8,
    key_path: []const u8,
    config: CaConfig,
) !RootCa {
    // 1. Generate ECDSA P-256 Key Pair
    const kp = ecdsa.KeyPair.generate();

    // 2. Build self-signed X.509v3 DER Certificate
    const cert_der = try buildRootCaCertificateDer(allocator, kp, config.common_name, config.validity_days);
    errdefer allocator.free(cert_der);

    // 3. Convert cert DER to PEM
    const cert_pem = try der.derToPem(allocator, cert_der, "CERTIFICATE");
    errdefer allocator.free(cert_pem);

    // 4. Encode private key as SEC-1 PEM
    const key_pem = try encodeEcPrivateKeyPem(allocator, kp);
    defer allocator.free(key_pem);

    // 5. Ensure CA directory exists
    std.fs.cwd().makePath(ca_dir) catch |err| {
        std.log.err("Failed to create CA directory at {s}: {}", .{ ca_dir, err });
        return error.DirectoryCreationFailed;
    };

    // 6. Write cert.pem with 0600 permissions
    {
        const cert_file = std.fs.cwd().createFile(cert_path, .{ .mode = 0o600 }) catch return error.FileWriteFailed;
        defer cert_file.close();
        try cert_file.writeAll(cert_pem);
        if (comptime !@import("../platform.zig").is_windows) cert_file.chmod(0o600) catch {};
    }

    // 7. Write charon.key with strict 0600 permissions
    {
        const key_file = std.fs.cwd().createFile(key_path, .{ .mode = 0o600 }) catch return error.FileWriteFailed;
        defer key_file.close();
        try key_file.writeAll(key_pem);
        if (comptime !@import("../platform.zig").is_windows) key_file.chmod(0o600) catch {};
    }

    const root_ca = RootCa{
        .key_pair = kp,
        .cert_pem = cert_pem,
        .cert_der = cert_der,
        .ca_dir = ca_dir,
    };

    // 8. Print fingerprint & install instructions if requested
    if (config.print_instructions) {
        const fp = root_ca.getFingerprintSha256();
        RootCa.printInstallInstructions(cert_path, fp, std.io.getStdOut().writer()) catch {};
    }

    return root_ca;
}

/// Builds a self-signed X.509v3 Root CA certificate in DER format.
pub fn buildRootCaCertificateDer(
    allocator: std.mem.Allocator,
    kp: ecdsa.KeyPair,
    common_name: []const u8,
    validity_days: u32,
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

    // 4. Issuer Name (CN=common_name)
    {
        const issuer_bytes = try buildName(allocator, common_name);
        defer allocator.free(issuer_bytes);
        try tbs.append(issuer_bytes);
    }

    // 5. Validity
    {
        const now_sec: u64 = @intCast(@max(0, std.time.timestamp()));
        const not_after_sec: u64 = now_sec + (@as(u64, validity_days) * 86400);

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

    // 6. Subject Name (identical to Issuer for self-signed CA)
    {
        const subject_bytes = try buildName(allocator, common_name);
        defer allocator.free(subject_bytes);
        try tbs.append(subject_bytes);
    }

    // 7. SubjectPublicKeyInfo
    {
        const spki_bytes = try buildSubjectPublicKeyInfo(allocator, kp.public_key);
        defer allocator.free(spki_bytes);
        try tbs.append(spki_bytes);
    }

    // 8. Extensions [3] EXPLICIT
    {
        const ext_bytes = try buildCaExtensions(allocator, kp.public_key);
        defer allocator.free(ext_bytes);
        try tbs.appendContextSpecific(3, ext_bytes);
    }

    // Wrap TBSCertificate in SEQUENCE
    var tbs_seq = try tbs.intoSequence();
    defer tbs_seq.deinit();
    const tbs_der = tbs_seq.getSlice();

    // Sign TBSCertificate
    const sig = try kp.sign(tbs_der, null);
    var sig_der_buf: [ecdsa.Signature.der_encoded_length_max]u8 = undefined;
    const sig_der = sig.toDer(&sig_der_buf);

    // Final Certificate SEQUENCE
    var cert = DerBuilder.init(allocator);
    defer cert.deinit();

    // 1. tbsCertificate
    try cert.append(tbs_der);

    // 2. signatureAlgorithm
    {
        var sig_algo = DerBuilder.init(allocator);
        defer sig_algo.deinit();
        try sig_algo.appendOid(&der.oids.ecdsa_with_sha256);
        try cert.appendSequence(sig_algo.getSlice());
    }

    // 3. signatureValue (BIT STRING with 0 unused bits)
    try cert.appendBitString(sig_der, 0);

    var cert_seq = try cert.intoSequence();
    defer cert_seq.deinit();

    return allocator.dupe(u8, cert_seq.getSlice());
}

pub fn buildName(allocator: std.mem.Allocator, common_name: []const u8) ![]u8 {
    var atv = DerBuilder.init(allocator);
    defer atv.deinit();
    try atv.appendOid(&der.oids.common_name);
    try atv.appendUtf8String(common_name);

    var atv_seq = try atv.intoSequence();
    defer atv_seq.deinit();

    var rdn = DerBuilder.init(allocator);
    defer rdn.deinit();
    try rdn.appendSet(atv_seq.getSlice());

    var name = try rdn.intoSequence();
    defer name.deinit();

    return allocator.dupe(u8, name.getSlice());
}

pub fn buildSubjectPublicKeyInfo(allocator: std.mem.Allocator, pub_key: ecdsa.PublicKey) ![]u8 {
    var spki = DerBuilder.init(allocator);
    defer spki.deinit();

    // AlgorithmIdentifier
    {
        var algo = DerBuilder.init(allocator);
        defer algo.deinit();
        try algo.appendOid(&der.oids.id_ec_public_key);
        try algo.appendOid(&der.oids.prime256v1);
        try spki.appendSequence(algo.getSlice());
    }

    // subjectPublicKey: uncompressed point (0x04 || X || Y)
    const uncompressed = pub_key.toUncompressedSec1();
    try spki.appendBitString(&uncompressed, 0);

    var spki_seq = try spki.intoSequence();
    defer spki_seq.deinit();

    return allocator.dupe(u8, spki_seq.getSlice());
}

fn buildCaExtensions(allocator: std.mem.Allocator, pub_key: ecdsa.PublicKey) ![]u8 {
    var exts = DerBuilder.init(allocator);
    defer exts.deinit();

    // Basic Constraints: CA:TRUE (critical)
    {
        var bc_val = DerBuilder.init(allocator);
        defer bc_val.deinit();
        try bc_val.appendBoolean(true); // cA = true
        var bc_seq = try bc_val.intoSequence();
        defer bc_seq.deinit();

        var ext = DerBuilder.init(allocator);
        defer ext.deinit();
        try ext.appendOid(&der.oids.basic_constraints);
        try ext.appendBoolean(true); // critical
        try ext.appendOctetString(bc_seq.getSlice());
        try exts.appendSequence(ext.getSlice());
    }

    // Key Usage: keyCertSign (bit 5), cRLSign (bit 6), digitalSignature (bit 0) (critical)
    {
        var ku_val = DerBuilder.init(allocator);
        defer ku_val.deinit();
        // 0x86 = bits 0, 5, 6 set; 1 unused bit
        try ku_val.appendBitString(&[_]u8{0x86}, 1);

        var ext = DerBuilder.init(allocator);
        defer ext.deinit();
        try ext.appendOid(&der.oids.key_usage);
        try ext.appendBoolean(true); // critical
        try ext.appendOctetString(ku_val.getSlice());
        try exts.appendSequence(ext.getSlice());
    }

    // Subject Key Identifier (SHA-1 of uncompressed public key)
    const uncompressed = pub_key.toUncompressedSec1();
    var ski: [20]u8 = undefined;
    std.crypto.hash.Sha1.hash(&uncompressed, &ski, .{});

    {
        var ski_val = DerBuilder.init(allocator);
        defer ski_val.deinit();
        try ski_val.appendOctetString(&ski);

        var ext = DerBuilder.init(allocator);
        defer ext.deinit();
        try ext.appendOid(&der.oids.subject_key_identifier);
        try ext.appendOctetString(ski_val.getSlice());
        try exts.appendSequence(ext.getSlice());
    }

    // Authority Key Identifier (matches SKI for Root CA)
    {
        var aki_val = DerBuilder.init(allocator);
        defer aki_val.deinit();
        // [0] IMPLICIT KeyIdentifier tag 0x80
        try aki_val.appendTagAndLength(0x80, ski.len);
        try aki_val.append(&ski);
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

/// Encodes an ECDSA private key into SEC-1 PEM format (`-----BEGIN EC PRIVATE KEY-----`).
pub fn encodeEcPrivateKeyPem(allocator: std.mem.Allocator, kp: ecdsa.KeyPair) ![]u8 {
    var builder = DerBuilder.init(allocator);
    defer builder.deinit();

    // Version = 1
    try builder.appendIntegerU64(1);

    // Private key scalar (32 bytes)
    const sk_bytes = kp.secret_key.toBytes();
    try builder.appendOctetString(&sk_bytes);

    // [0] EXPLICIT { OID prime256v1 }
    {
        var params = DerBuilder.init(allocator);
        defer params.deinit();
        try params.appendOid(&der.oids.prime256v1);
        try builder.appendContextSpecific(0, params.getSlice());
    }

    // [1] EXPLICIT { BIT STRING public key }
    {
        var pub_builder = DerBuilder.init(allocator);
        defer pub_builder.deinit();
        const uncompressed = kp.public_key.toUncompressedSec1();
        try pub_builder.appendBitString(&uncompressed, 0);
        try builder.appendContextSpecific(1, pub_builder.getSlice());
    }

    var seq = try builder.intoSequence();
    defer seq.deinit();

    return der.derToPem(allocator, seq.getSlice(), "EC PRIVATE KEY");
}

/// Parses an EC private key from either PEM or DER format.
pub fn parseEcPrivateKey(allocator: std.mem.Allocator, raw_bytes: []const u8) !ecdsa.KeyPair {
    var der_bytes: []u8 = undefined;
    var allocated = false;
    defer if (allocated) allocator.free(der_bytes);

    if (std.mem.indexOf(u8, raw_bytes, "-----BEGIN ") != null) {
        der_bytes = try der.pemToDer(allocator, raw_bytes);
        allocated = true;
    } else {
        der_bytes = @constCast(raw_bytes);
    }

    const scalar = try extractEcScalarFromDer(der_bytes);
    const sk = try ecdsa.SecretKey.fromBytes(scalar);
    return ecdsa.KeyPair.fromSecretKey(sk) catch {
        return error.CorruptPrivateKey;
    };
}

/// Extracts the 32-byte secret scalar from an ASN.1 DER-encoded SEC-1 or PKCS#8 EC private key.
fn extractEcScalarFromDer(der_bytes: []const u8) ![32]u8 {
    if (der_bytes.len == 32) {
        return der_bytes[0..32].*;
    }

    if (der_bytes.len < 10 or der_bytes[0] != @intFromEnum(der.Tag.sequence)) {
        return error.CorruptPrivateKey;
    }

    // Scan for `0x04, 0x20` (OCTET STRING of length 32) which contains the P-256 scalar
    var i: usize = 0;
    while (i + 2 + 32 <= der_bytes.len) {
        if (der_bytes[i] == @intFromEnum(der.Tag.octet_string) and der_bytes[i + 1] == 32) {
            var scalar: [32]u8 = undefined;
            @memcpy(&scalar, der_bytes[i + 2 .. i + 2 + 32]);
            return scalar;
        }
        i += 1;
    }

    return error.CorruptPrivateKey;
}
