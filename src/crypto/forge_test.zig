const std = @import("std");
const ca = @import("ca.zig");
const lru = @import("lru.zig");
const forge = @import("forge.zig");
const der = @import("der.zig");
const ecdsa = std.crypto.sign.ecdsa.EcdsaP256Sha256;

test "lru cache eviction" {
    var cache = lru.LruCache([]const u8, u32).init(std.testing.allocator, 2);
    defer cache.deinit();

    try cache.put("a", 1);
    try cache.put("b", 2);
    try cache.put("c", 3);

    try std.testing.expect(cache.get("a") == null);
    try std.testing.expectEqual(@as(u32, 2), cache.get("b").?);
    try std.testing.expectEqual(@as(u32, 3), cache.get("c").?);
}

test "lru cache access updates mru ordering" {
    var cache = lru.LruCache([]const u8, u32).init(std.testing.allocator, 2);
    defer cache.deinit();

    try cache.put("a", 1);
    try cache.put("b", 2);

    // Access "a" so "a" becomes Most Recently Used, making "b" the LRU tail
    try std.testing.expectEqual(@as(u32, 1), cache.get("a").?);

    // Insert "c", which should evict "b" (not "a")
    try cache.put("c", 3);

    try std.testing.expect(cache.get("b") == null);
    try std.testing.expectEqual(@as(u32, 1), cache.get("a").?);
    try std.testing.expectEqual(@as(u32, 3), cache.get("c").?);
}

test "lru cache count and remove" {
    var cache = lru.LruCache([]const u8, u32).init(std.testing.allocator, 5);
    defer cache.deinit();

    try cache.put("x", 10);
    try cache.put("y", 20);
    try std.testing.expectEqual(@as(usize, 2), cache.count());

    const removed = cache.remove("x");
    try std.testing.expectEqual(@as(?u32, 10), removed);
    try std.testing.expectEqual(@as(usize, 1), cache.count());
    try std.testing.expect(cache.get("x") == null);
}

test "lru cache thread safety under concurrent access" {
    const allocator = std.testing.allocator;
    const Cache = lru.LruCache([]const u8, usize);

    var cache = Cache.init(allocator, 50);
    defer cache.deinit();

    const Worker = struct {
        cache_ptr: *Cache,
        thread_id: usize,

        pub fn run(self: @This()) void {
            var i: usize = 0;
            while (i < 100) : (i += 1) {
                const keys = [_][]const u8{ "alpha", "beta", "gamma", "delta", "epsilon", "zeta" };
                const key = keys[(self.thread_id + i) % keys.len];
                self.cache_ptr.put(key, self.thread_id * 1000 + i) catch {};
                _ = self.cache_ptr.get(key);
                _ = self.cache_ptr.peek(key);
            }
        }
    };

    var threads: [4]std.Thread = undefined;
    for (&threads, 0..) |*t, id| {
        const worker = Worker{ .cache_ptr = &cache, .thread_id = id };
        t.* = try std.Thread.spawn(.{}, Worker.run, .{worker});
    }

    for (threads) |t| {
        t.join();
    }

    try std.testing.expect(cache.count() <= 50);
}

test "forge certificate and verify with root ca" {
    const allocator = std.testing.allocator;

    var random_val: u32 = undefined;
    std.crypto.random.bytes(std.mem.asBytes(&random_val));
    var dir_buf: [64]u8 = undefined;
    const test_dir = try std.fmt.bufPrint(&dir_buf, "/tmp/charon_forge_test_{x}", .{random_val});
    defer std.fs.cwd().deleteTree(test_dir) catch {};

    var root_ca = try ca.RootCa.initWithConfig(allocator, .{
        .dir_path = test_dir,
        .common_name = "Charon Test Root CA",
        .print_instructions = false,
    });
    defer root_ca.deinit(allocator);

    var cert_forge = forge.CertificateForge.init(allocator, &root_ca);
    defer cert_forge.deinit();

    // 1. Forge certificate for example.com
    const leaf = try cert_forge.getOrCreate("example.com");
    try std.testing.expect(leaf.cert_der.len > 0);

    // 2. Parse both certificates using std.crypto.Certificate
    const parsed_root = try std.crypto.Certificate.parse(.{ .buffer = root_ca.cert_der, .index = 0 });
    const parsed_leaf = try std.crypto.Certificate.parse(.{ .buffer = leaf.cert_der, .index = 0 });

    try std.testing.expectEqualStrings("example.com", parsed_leaf.commonName());
    try std.testing.expectEqualStrings("Charon Test Root CA", parsed_root.commonName());

    // 3. Verify that the leaf certificate was issued and signed by the Root CA
    const now = std.time.timestamp();
    try parsed_leaf.verify(parsed_root, now);

    // 4. Verify cache hit on second lookup returns identical certificate
    const cached = try cert_forge.getOrCreate("example.com");
    try std.testing.expectEqualSlices(u8, leaf.cert_der, cached.cert_der);
}

test "forge certificate handles long hostnames and IPv4" {
    const allocator = std.testing.allocator;

    var random_val: u32 = undefined;
    std.crypto.random.bytes(std.mem.asBytes(&random_val));
    var dir_buf: [64]u8 = undefined;
    const test_dir = try std.fmt.bufPrint(&dir_buf, "/tmp/charon_forge_edge_{x}", .{random_val});
    defer std.fs.cwd().deleteTree(test_dir) catch {};

    var root_ca = try ca.RootCa.initWithConfig(allocator, .{
        .dir_path = test_dir,
        .print_instructions = false,
    });
    defer root_ca.deinit(allocator);

    var cert_forge = forge.CertificateForge.init(allocator, &root_ca);
    defer cert_forge.deinit();

    // Hostname exceeding 64 characters
    const long_host = "very-long-subdomain-that-exceeds-the-maximum-sixty-four-character-limit.example.com";
    const long_leaf = try cert_forge.getOrCreate(long_host);
    const parsed_long = try std.crypto.Certificate.parse(.{ .buffer = long_leaf.cert_der, .index = 0 });
    try std.testing.expectEqualStrings(long_host[0..64], parsed_long.commonName());

    // IPv4 address hostname
    const ip_host = "127.0.0.1";
    const ip_leaf = try cert_forge.getOrCreate(ip_host);
    const parsed_ip = try std.crypto.Certificate.parse(.{ .buffer = ip_leaf.cert_der, .index = 0 });
    try std.testing.expectEqualStrings(ip_host, parsed_ip.commonName());
}

test "openssl verification of forged leaf certificate against root ca" {
    const allocator = std.testing.allocator;

    var random_val: u32 = undefined;
    std.crypto.random.bytes(std.mem.asBytes(&random_val));
    var dir_buf: [64]u8 = undefined;
    const test_dir = try std.fmt.bufPrint(&dir_buf, "/tmp/charon_openssl_verify_{x}", .{random_val});
    defer std.fs.cwd().deleteTree(test_dir) catch {};

    var root_ca = try ca.RootCa.initWithConfig(allocator, .{
        .dir_path = test_dir,
        .print_instructions = false,
    });
    defer root_ca.deinit(allocator);

    var cert_forge = forge.CertificateForge.init(allocator, &root_ca);
    defer cert_forge.deinit();

    const leaf = try cert_forge.getOrCreate("intercept.test.local");
    const leaf_pem = try leaf.toPem(allocator);
    defer allocator.free(leaf_pem);

    // Write leaf cert to temp file
    var leaf_path_buf: [64]u8 = undefined;
    const leaf_file_path = try std.fmt.bufPrint(&leaf_path_buf, "{s}/leaf.pem", .{test_dir});
    const lf = try std.fs.cwd().createFile(leaf_file_path, .{});
    try lf.writeAll(leaf_pem);
    lf.close();

    const root_cert_path = try std.fs.path.join(allocator, &[_][]const u8{ test_dir, "cert.pem" });
    defer allocator.free(root_cert_path);

    // Run `openssl verify -CAfile <root_cert> <leaf_cert>`
    var child = std.process.Child.init(&[_][]const u8{
        "openssl",
        "verify",
        "-CAfile",
        root_cert_path,
        leaf_file_path,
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

    // OpenSSL output should indicate OK
    try std.testing.expect(std.mem.indexOf(u8, stdout, "OK") != null);
}
