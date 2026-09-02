const std = @import("std");
const crypto = @import("mod.zig");
const der = crypto.der;
const ca = crypto.ca;
const ecdsa = std.crypto.sign.ecdsa.EcdsaP256Sha256;

test "der builder length encoding" {
    var builder = der.DerBuilder.init(std.testing.allocator);
    defer builder.deinit();

    // Short form (< 128)
    try builder.encodeLength(0);
    try std.testing.expectEqualSlices(u8, &[_]u8{0}, builder.buffer.items);

    builder.buffer.clearRetainingCapacity();
    try builder.encodeLength(5);
    try std.testing.expectEqualSlices(u8, &[_]u8{5}, builder.buffer.items);

    builder.buffer.clearRetainingCapacity();
    try builder.encodeLength(127);
    try std.testing.expectEqualSlices(u8, &[_]u8{127}, builder.buffer.items);

    // Long form (>= 128)
    builder.buffer.clearRetainingCapacity();
    try builder.encodeLength(128);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0x81, 0x80 }, builder.buffer.items);

    builder.buffer.clearRetainingCapacity();
    try builder.encodeLength(255);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0x81, 0xFF }, builder.buffer.items);

    builder.buffer.clearRetainingCapacity();
    try builder.encodeLength(256);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0x82, 0x01, 0x00 }, builder.buffer.items);

    builder.buffer.clearRetainingCapacity();
    try builder.encodeLength(1024);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0x82, 0x04, 0x00 }, builder.buffer.items);
}

test "der builder integer encoding" {
    var builder = der.DerBuilder.init(std.testing.allocator);
    defer builder.deinit();

    // Zero
    try builder.appendIntegerU64(0);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0x02, 0x01, 0x00 }, builder.buffer.items);

    // Positive integer without MSB set
    builder.buffer.clearRetainingCapacity();
    try builder.appendIntegerU64(2);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0x02, 0x01, 0x02 }, builder.buffer.items);

    // Positive integer with MSB set (requires prepending 0x00)
    builder.buffer.clearRetainingCapacity();
    try builder.appendIntegerU64(128);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0x02, 0x02, 0x00, 0x80 }, builder.buffer.items);

    // Byte slice integer
    builder.buffer.clearRetainingCapacity();
    try builder.appendInteger(&[_]u8{ 0xFF, 0x01 });
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0x02, 0x03, 0x00, 0xFF, 0x01 }, builder.buffer.items);
}

test "der builder primitives and sequence wrapping" {
    var builder = der.DerBuilder.init(std.testing.allocator);
    defer builder.deinit();

    try builder.appendBoolean(true);
    try builder.appendNull();
    try builder.appendUtf8String("Charon");

    var seq = try builder.intoSequence();
    defer seq.deinit();

    const expected_inner_len = 3 + 2 + (2 + 6); // boolean (3) + null (2) + utf8 (8) = 13 bytes
    try std.testing.expectEqual(@as(u8, 0x30), seq.buffer.items[0]);
    try std.testing.expectEqual(@as(u8, expected_inner_len), seq.buffer.items[1]);
}

test "format utc time" {
    var buf: [13]u8 = undefined;
    // Test epoch 0 (1970-01-01 00:00:00 UTC)
    const t0 = der.formatUtcTime(0, &buf);
    try std.testing.expectEqualStrings("700101000000Z", t0);

    // Test a known timestamp: 1700000000 -> 2023-11-14 22:13:20 UTC
    const t1 = der.formatUtcTime(1700000000, &buf);
    try std.testing.expectEqualStrings("231114221320Z", t1);
}

test "pem to der and der to pem roundtrip" {
    const allocator = std.testing.allocator;
    const test_payload = "Charon Secure Intercepting Proxy Cryptographic Payload 1234567890";

    const pem = try der.derToPem(allocator, test_payload, "TEST PAYLOAD");
    defer allocator.free(pem);

    try std.testing.expect(std.mem.startsWith(u8, pem, "-----BEGIN TEST PAYLOAD-----\n"));
    try std.testing.expect(std.mem.endsWith(u8, pem, "-----END TEST PAYLOAD-----\n"));

    const der_decoded = try der.pemToDer(allocator, pem);
    defer allocator.free(der_decoded);

    try std.testing.expectEqualStrings(test_payload, der_decoded);
}

test "ec private key pem encode and parse roundtrip" {
    const allocator = std.testing.allocator;
    const kp_original = ecdsa.KeyPair.generate();

    const pem = try ca.encodeEcPrivateKeyPem(allocator, kp_original);
    defer allocator.free(pem);

    try std.testing.expect(std.mem.startsWith(u8, pem, "-----BEGIN EC PRIVATE KEY-----\n"));

    const kp_parsed = try ca.parseEcPrivateKey(allocator, pem);

    // Verify both secret keys and public keys match
    try std.testing.expectEqualSlices(u8, &kp_original.secret_key.toBytes(), &kp_parsed.secret_key.toBytes());
    try std.testing.expectEqualSlices(u8, &kp_original.public_key.toUncompressedSec1(), &kp_parsed.public_key.toUncompressedSec1());

    // Verify signatures roundtrip
    const msg = "Sign and verify test message for Charon Root CA";
    const sig = try kp_parsed.sign(msg, null);
    try sig.verify(msg, kp_original.public_key);
}

test "root ca x509 cert generation and verification" {
    const allocator = std.testing.allocator;
    const kp = ecdsa.KeyPair.generate();

    const cert_der = try ca.buildRootCaCertificateDer(allocator, kp, "Charon Root CA", 3650);
    defer allocator.free(cert_der);

    // Verify certificate can be parsed by std.crypto.Certificate
    const parsed = try std.crypto.Certificate.parse(.{ .buffer = cert_der, .index = 0 });

    try std.testing.expectEqualStrings("Charon Root CA", parsed.commonName());
    try std.testing.expectEqualStrings(parsed.subject(), parsed.issuer());

    // Verify self-signed signature
    const now = std.time.timestamp();
    try parsed.verify(parsed, now);

    // Verify SHA-256 fingerprint
    var fp: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(cert_der, &fp, .{});

    var colon_buf: [95]u8 = undefined;
    const colon_fp = ca.RootCa.formatFingerprintColon(fp, &colon_buf);
    try std.testing.expectEqual(@as(usize, 95), colon_fp.len);
    try std.testing.expectEqual(@as(u8, ':'), colon_fp[2]);
    try std.testing.expectEqual(@as(u8, ':'), colon_fp[5]);
}

test "ca generation writes to disk and produces valid pem" {
    const allocator = std.testing.allocator;

    // Use isolated temporary directory in /tmp
    var random_val: u32 = undefined;
    std.crypto.random.bytes(std.mem.asBytes(&random_val));
    var dir_name_buf: [64]u8 = undefined;
    const test_dir = try std.fmt.bufPrint(&dir_name_buf, "/tmp/charon_test_ca_{x}", .{random_val});

    defer std.fs.cwd().deleteTree(test_dir) catch {};

    // 1. First run: generate new CA
    {
        var root_ca = try ca.RootCa.initWithConfig(allocator, .{
            .dir_path = test_dir,
            .common_name = "Charon Test Root CA",
            .validity_days = 365,
            .print_instructions = false,
        });
        defer root_ca.deinit(allocator);

        try std.testing.expect(std.mem.startsWith(u8, root_ca.cert_pem, "-----BEGIN CERTIFICATE-----\n"));

        // Verify files exist on disk
        const cert_path = try std.fs.path.join(allocator, &[_][]const u8{ test_dir, "cert.pem" });
        defer allocator.free(cert_path);
        const key_path = try std.fs.path.join(allocator, &[_][]const u8{ test_dir, "charon.key" });
        defer allocator.free(key_path);

        const cert_file = try std.fs.cwd().openFile(cert_path, .{});
        cert_file.close();

        const key_file = try std.fs.cwd().openFile(key_path, .{});
        const stat = try key_file.stat();
        key_file.close();

        // Verify 0600 permissions
        try std.testing.expectEqual(@as(u32, 0), @as(u32, @intCast(stat.mode & 0o077)));
    }

    // 2. Second run: load existing CA from disk
    {
        var root_ca2 = try ca.RootCa.initWithConfig(allocator, .{
            .dir_path = test_dir,
            .print_instructions = false,
        });
        defer root_ca2.deinit(allocator);

        // Verify loaded CA has same Common Name
        const parsed = try std.crypto.Certificate.parse(.{ .buffer = root_ca2.cert_der, .index = 0 });
        try std.testing.expectEqualStrings("Charon Test Root CA", parsed.commonName());

        // Verify signature works with loaded private key
        const msg = "Second run test message";
        const sig = try root_ca2.key_pair.sign(msg, null);
        try sig.verify(msg, root_ca2.key_pair.public_key);
    }
}

test "corrupt ca files error handling" {
    const allocator = std.testing.allocator;

    var random_val: u32 = undefined;
    std.crypto.random.bytes(std.mem.asBytes(&random_val));
    var dir_name_buf: [64]u8 = undefined;
    const test_dir = try std.fmt.bufPrint(&dir_name_buf, "/tmp/charon_corrupt_test_{x}", .{random_val});
    defer std.fs.cwd().deleteTree(test_dir) catch {};

    try std.fs.cwd().makePath(test_dir);

    const cert_path = try std.fs.path.join(allocator, &[_][]const u8{ test_dir, "cert.pem" });
    defer allocator.free(cert_path);
    const key_path = try std.fs.path.join(allocator, &[_][]const u8{ test_dir, "charon.key" });
    defer allocator.free(key_path);

    // Create garbage files
    const cf = try std.fs.cwd().createFile(cert_path, .{});
    try cf.writeAll("NOT A VALID CERTIFICATE");
    cf.close();

    const kf = try std.fs.cwd().createFile(key_path, .{});
    try kf.writeAll("NOT A VALID PRIVATE KEY");
    kf.close();

    // Expect initialization to fail with corrupt key or certificate error
    const res = ca.RootCa.initWithConfig(allocator, .{
        .dir_path = test_dir,
        .print_instructions = false,
    });
    try std.testing.expectError(error.CorruptPrivateKey, res);
}

test "openssl verification of generated ca certificate" {
    const allocator = std.testing.allocator;
    const kp = ecdsa.KeyPair.generate();

    const cert_der = try ca.buildRootCaCertificateDer(allocator, kp, "Charon OpenSSL Test CA", 3650);
    defer allocator.free(cert_der);

    const cert_pem = try der.derToPem(allocator, cert_der, "CERTIFICATE");
    defer allocator.free(cert_pem);

    var random_val: u32 = undefined;
    std.crypto.random.bytes(std.mem.asBytes(&random_val));
    var file_path_buf: [64]u8 = undefined;
    const temp_file = try std.fmt.bufPrint(&file_path_buf, "/tmp/openssl_test_{x}.crt", .{random_val});
    defer std.fs.cwd().deleteFile(temp_file) catch {};

    const f = try std.fs.cwd().createFile(temp_file, .{});
    try f.writeAll(cert_pem);
    f.close();

    // Run `openssl x509 -in <file> -text -noout` to verify OpenSSL parses our certificate with 0 exit code
    var child = std.process.Child.init(&[_][]const u8{
        "openssl",
        "x509",
        "-in",
        temp_file,
        "-text",
        "-noout",
    }, allocator);
    child.stdout_behavior = .Pipe;
    child.stderr_behavior = .Pipe;

    try child.spawn();
    const stdout = try child.stdout.?.readToEndAlloc(allocator, 1024 * 1024);
    defer allocator.free(stdout);
    const stderr = try child.stderr.?.readToEndAlloc(allocator, 1024 * 1024);
    defer allocator.free(stderr);

    const term = try child.wait();
    try std.testing.expectEqual(std.process.Child.Term{ .Exited = 0 }, term);

    // Verify OpenSSL output contains expected fields
    try std.testing.expect(std.mem.indexOf(u8, stdout, "Issuer: CN = Charon OpenSSL Test CA") != null);
    try std.testing.expect(std.mem.indexOf(u8, stdout, "CA:TRUE") != null);
    try std.testing.expect(std.mem.indexOf(u8, stdout, "Certificate Sign") != null or std.mem.indexOf(u8, stdout, "keyCertSign") != null);
}
