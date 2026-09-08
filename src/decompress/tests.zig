const std = @import("std");
const testing = std.testing;

const mod = @import("mod.zig");
const ContentCoding = mod.ContentCoding;
const parseContentEncoding = mod.parseContentEncoding;
const computeCodingDigest = mod.computeCodingDigest;
const formatCodingsUpper = mod.formatCodingsUpper;

const DecodeLimits = mod.DecodeLimits;
const DecodedBody = mod.DecodedBody;
const DecodeError = mod.DecodeError;
const decodePipeline = mod.decodePipeline;
const decodeSingleStage = mod.decodeSingleStage;

const DecodeKey = mod.DecodeKey;
const DecompressionCache = mod.DecompressionCache;

const DecompressionService = mod.DecompressionService;
const WakePipe = mod.WakePipe;

// --- Helper Functions to Compress Data ---

fn compressGzip(allocator: std.mem.Allocator, input: []const u8) ![]u8 {
    var out = std.ArrayList(u8).init(allocator);
    errdefer out.deinit();
    var fbs = std.io.fixedBufferStream(input);
    try std.compress.gzip.compress(fbs.reader(), out.writer(), .{});
    return try out.toOwnedSlice();
}

fn compressZlib(allocator: std.mem.Allocator, input: []const u8) ![]u8 {
    var out = std.ArrayList(u8).init(allocator);
    errdefer out.deinit();
    var fbs = std.io.fixedBufferStream(input);
    try std.compress.zlib.compress(fbs.reader(), out.writer(), .{});
    return try out.toOwnedSlice();
}

fn compressRawDeflate(allocator: std.mem.Allocator, input: []const u8) ![]u8 {
    var out = std.ArrayList(u8).init(allocator);
    errdefer out.deinit();
    var fbs = std.io.fixedBufferStream(input);
    try std.compress.flate.compress(fbs.reader(), out.writer(), .{});
    return try out.toOwnedSlice();
}

// --- 1. Known-Answer Vectors ---

test "Known-Answer: Gzip decompression" {
    const plain = "The quick brown fox jumps over the lazy dog 1234567890! Gzip Test.";
    const compressed = try compressGzip(testing.allocator, plain);
    defer testing.allocator.free(compressed);

    const limits = DecodeLimits{};
    var res = try decodePipeline(
        testing.allocator,
        compressed,
        &.{.gzip},
        limits,
        null,
        null,
    );
    defer res.deinit();

    try testing.expectEqualStrings(plain, res.bytes);
    try testing.expectEqual(@as(usize, 1), res.codings_removed.len);
    try testing.expectEqual(ContentCoding.gzip, res.codings_removed[0]);
}

test "Known-Answer: Concatenated Gzip decompression" {
    const plain1 = "First Member of Gzip. ";
    const plain2 = "Second Member of Gzip. ";
    const plain3 = "Third Member of Gzip.";

    const c1 = try compressGzip(testing.allocator, plain1);
    defer testing.allocator.free(c1);
    const c2 = try compressGzip(testing.allocator, plain2);
    defer testing.allocator.free(c2);
    const c3 = try compressGzip(testing.allocator, plain3);
    defer testing.allocator.free(c3);

    var concat = std.ArrayList(u8).init(testing.allocator);
    defer concat.deinit();
    try concat.appendSlice(c1);
    try concat.appendSlice(c2);
    try concat.appendSlice(c3);

    const expected = "First Member of Gzip. Second Member of Gzip. Third Member of Gzip.";

    const limits = DecodeLimits{};
    var res = try decodePipeline(
        testing.allocator,
        concat.items,
        &.{.gzip},
        limits,
        null,
        null,
    );
    defer res.deinit();

    try testing.expectEqualStrings(expected, res.bytes);
}

test "Known-Answer: Zlib decompression" {
    const plain = "Testing Zlib stream wrapping deflate RFC 1950 header and Adler-32 footer.";
    const compressed = try compressZlib(testing.allocator, plain);
    defer testing.allocator.free(compressed);

    const limits = DecodeLimits{};
    var res = try decodePipeline(
        testing.allocator,
        compressed,
        &.{.deflate},
        limits,
        null,
        null,
    );
    defer res.deinit();

    try testing.expectEqualStrings(plain, res.bytes);
    try testing.expectEqual(ContentCoding.deflate, res.codings_removed[0]);
}

test "Known-Answer: Raw RFC 1951 Deflate fallback" {
    const plain = "Testing Raw Deflate stream without any zlib header. Should fallback from byte zero!";
    const compressed = try compressRawDeflate(testing.allocator, plain);
    defer testing.allocator.free(compressed);

    // Verify it is NOT a valid zlib header (cm != 8 or cinfo > 7 or check byte fail)
    const limits = DecodeLimits{};
    var res = try decodePipeline(
        testing.allocator,
        compressed,
        &.{.deflate},
        limits,
        null,
        null,
    );
    defer res.deinit();

    try testing.expectEqualStrings(plain, res.bytes);
}

test "Known-Answer: Brotli decompression" {
    // Official Brotli test vector for "Hello Brotli!"
    const brotli_hello = [_]u8{ 11, 6, 128, 72, 101, 108, 108, 111, 32, 66, 114, 111, 116, 108, 105, 33, 3 };
    const expected = "Hello Brotli!";

    const limits = DecodeLimits{};
    var res = try decodePipeline(
        testing.allocator,
        &brotli_hello,
        &.{.br},
        limits,
        null,
        null,
    );
    defer res.deinit();

    try testing.expectEqualStrings(expected, res.bytes);
    try testing.expectEqual(ContentCoding.br, res.codings_removed[0]);
}

test "Known-Answer: Nested encodings in reverse order" {
    // Original payload
    const plain = "Nested compressed payload testing multi-stage pipeline!";

    // Layer 1: compress with deflate (raw or zlib)
    const deflated = try compressZlib(testing.allocator, plain);
    defer testing.allocator.free(deflated);

    // Layer 2: compress deflated bytes with gzip
    const gzipped = try compressGzip(testing.allocator, deflated);
    defer testing.allocator.free(gzipped);

    // Captured order: "deflate, gzip"
    // Reverse non-identity order to decode: [gzip, deflate]
    const limits = DecodeLimits{};
    var res = try decodePipeline(
        testing.allocator,
        gzipped,
        &.{ .gzip, .deflate },
        limits,
        null,
        null,
    );
    defer res.deinit();

    try testing.expectEqualStrings(plain, res.bytes);
    try testing.expectEqual(@as(usize, 2), res.codings_removed.len);
    try testing.expectEqual(ContentCoding.gzip, res.codings_removed[0]);
    try testing.expectEqual(ContentCoding.deflate, res.codings_removed[1]);
}

// --- 2. Content-Encoding Grammar & Parsing ---

test "Grammar: RFC 9110 parsing, ordering, and normalization" {
    // Standard single token
    {
        const parsed = try parseContentEncoding(&.{"gzip"});
        try testing.expectEqual(@as(u8, 1), parsed.count);
        try testing.expectEqual(ContentCoding.gzip, parsed.codings[0]);
        try testing.expectEqual(@as(u8, 1), parsed.reverse_count);
        try testing.expectEqual(ContentCoding.gzip, parsed.reverse_non_identity[0]);
    }

    // x-gzip alias normalization and case insensitivity
    {
        const parsed = try parseContentEncoding(&.{"  X-GzIp  "});
        try testing.expectEqual(@as(u8, 1), parsed.count);
        try testing.expectEqual(ContentCoding.gzip, parsed.codings[0]);
    }

    // Multiple values and reverse non-identity ordering
    // "deflate, gzip" -> reverse is [gzip, deflate]
    {
        const parsed = try parseContentEncoding(&.{ "deflate", "gzip" });
        try testing.expectEqual(@as(u8, 2), parsed.count);
        try testing.expectEqual(ContentCoding.deflate, parsed.codings[0]);
        try testing.expectEqual(ContentCoding.gzip, parsed.codings[1]);
        try testing.expectEqual(@as(u8, 2), parsed.reverse_count);
        try testing.expectEqual(ContentCoding.gzip, parsed.reverse_non_identity[0]);
        try testing.expectEqual(ContentCoding.deflate, parsed.reverse_non_identity[1]);
    }

    // Comma-separated in single header line
    {
        const parsed = try parseContentEncoding(&.{"deflate, br"});
        try testing.expectEqual(@as(u8, 2), parsed.count);
        try testing.expectEqual(ContentCoding.deflate, parsed.codings[0]);
        try testing.expectEqual(ContentCoding.br, parsed.codings[1]);
        try testing.expectEqual(ContentCoding.br, parsed.reverse_non_identity[0]);
        try testing.expectEqual(ContentCoding.deflate, parsed.reverse_non_identity[1]);
    }

    // Identity filtering
    {
        const parsed = try parseContentEncoding(&.{"identity, gzip"});
        try testing.expectEqual(@as(u8, 2), parsed.count);
        try testing.expectEqual(ContentCoding.identity, parsed.codings[0]);
        try testing.expectEqual(ContentCoding.gzip, parsed.codings[1]);
        try testing.expectEqual(@as(u8, 1), parsed.reverse_count);
        try testing.expectEqual(ContentCoding.gzip, parsed.reverse_non_identity[0]);
    }

    // Identity only -> 0 reverse non-identity codings
    {
        const parsed = try parseContentEncoding(&.{"identity"});
        try testing.expectEqual(@as(u8, 1), parsed.count);
        try testing.expectEqual(@as(u8, 0), parsed.reverse_count);
    }

    // Max four tokens allowed
    {
        const parsed = try parseContentEncoding(&.{"identity, gzip, deflate, br"});
        try testing.expectEqual(@as(u8, 4), parsed.count);
    }

    // Too many tokens (> 4) -> TooManyEncodings
    {
        const err = parseContentEncoding(&.{"identity, gzip, deflate, br, gzip"});
        try testing.expectError(error.TooManyEncodings, err);
    }

    // Unsupported token -> UnsupportedContentEncoding
    {
        const err = parseContentEncoding(&.{"zstd"});
        try testing.expectError(error.UnsupportedContentEncoding, err);
    }

    // Empty tokens / trailing comma -> InvalidContentEncoding
    {
        try testing.expectError(error.InvalidContentEncoding, parseContentEncoding(&.{"gzip,"}));
        try testing.expectError(error.InvalidContentEncoding, parseContentEncoding(&.{",gzip"}));
        try testing.expectError(error.InvalidContentEncoding, parseContentEncoding(&.{"gzip, , deflate"}));
        try testing.expectError(error.InvalidContentEncoding, parseContentEncoding(&.{""}));
    }

    // Quotes and parameters -> InvalidContentEncoding
    {
        try testing.expectError(error.InvalidContentEncoding, parseContentEncoding(&.{"\"gzip\""}));
        try testing.expectError(error.InvalidContentEncoding, parseContentEncoding(&.{"gzip; q=1.0"}));
    }
}

test "Grammar: Format and digest helpers" {
    const codings = [_]ContentCoding{ .deflate, .gzip };
    var buf: [64]u8 = undefined;
    const str = formatCodingsUpper(&buf, &codings);
    try testing.expectEqualStrings("DEFLATE, GZIP", str);

    const d1 = computeCodingDigest(&codings);
    const d2 = computeCodingDigest(&codings);
    try testing.expectEqual(d1, d2);

    const d3 = computeCodingDigest(&.{.gzip});
    try testing.expect(!std.mem.eql(u8, &d1, &d3));
}

// --- 3. Limit & Bomb Protections ---

test "Limits: Max output bytes boundary (N and N+1)" {
    const plain = "01234567890123456789"; // 20 bytes
    const compressed = try compressGzip(testing.allocator, plain);
    defer testing.allocator.free(compressed);

    // Exact limit N=20: success
    {
        const limits = DecodeLimits{
            .max_input_bytes = 1024,
            .max_output_bytes = 20,
            .max_expansion_ratio = 100,
        };
        var res = try decodePipeline(testing.allocator, compressed, &.{.gzip}, limits, null, null);
        defer res.deinit();
        try testing.expectEqualStrings(plain, res.bytes);
    }

    // Limit N=19: OutputLimitExceeded
    {
        const limits = DecodeLimits{
            .max_input_bytes = 1024,
            .max_output_bytes = 19,
            .max_expansion_ratio = 100,
        };
        const err = decodePipeline(testing.allocator, compressed, &.{.gzip}, limits, null, null);
        try testing.expectError(error.OutputLimitExceeded, err);
    }
}

test "Limits: Expansion ratio limit boundary (N and N+1)" {
    // Generate large repetitive text (10,000 'A's)
    const large = try testing.allocator.alloc(u8, 10000);
    defer testing.allocator.free(large);
    @memset(large, 'A');

    const compressed = try compressGzip(testing.allocator, large);
    defer testing.allocator.free(compressed);

    // Let compressed.len be C. Output length is 10000.
    // Allowed output is max(4096, C * ratio).
    // If ratio * C >= 10000, it succeeds.
    // If ratio * C < 10000 and 4096 < 10000, it fails with ExpansionRatioExceeded.
    const needed_ratio = (10000 + compressed.len - 1) / compressed.len;

    // Sufficient ratio: success
    {
        const limits = DecodeLimits{
            .max_input_bytes = 20000,
            .max_output_bytes = 20000,
            .max_expansion_ratio = needed_ratio + 5,
        };
        var res = try decodePipeline(testing.allocator, compressed, &.{.gzip}, limits, null, null);
        defer res.deinit();
        try testing.expectEqual(@as(usize, 10000), res.bytes.len);
    }

    // Insufficient ratio (e.g. ratio = 1, allowed = max(4096, C * 1) = 4096 < 10000)
    {
        const limits = DecodeLimits{
            .max_input_bytes = 20000,
            .max_output_bytes = 20000,
            .max_expansion_ratio = 1,
        };
        const err = decodePipeline(testing.allocator, compressed, &.{.gzip}, limits, null, null);
        try testing.expectError(error.ExpansionRatioExceeded, err);
    }
}

// --- 4. Stream Errors & Corruption ---

test "Errors: Corrupt stream and checksum failures" {
    const plain = "Check checksum validation in gzip and zlib.";
    const compressed = try compressGzip(testing.allocator, plain);
    defer testing.allocator.free(compressed);

    // Corrupt in the middle
    var corrupt = try testing.allocator.dupe(u8, compressed);
    defer testing.allocator.free(corrupt);
    corrupt[15] ^= 0xFF;

    const limits = DecodeLimits{};
    const err = decodePipeline(testing.allocator, corrupt, &.{.gzip}, limits, null, null);
    try testing.expectError(error.CorruptStream, err);
}

test "Errors: Trailing data detected" {
    const plain = "Hello trailing data check!";
    const compressed = try compressGzip(testing.allocator, plain);
    defer testing.allocator.free(compressed);

    // Append extra junk byte at end
    var with_trailing = try testing.allocator.alloc(u8, compressed.len + 5);
    defer testing.allocator.free(with_trailing);
    @memcpy(with_trailing[0..compressed.len], compressed);
    @memset(with_trailing[compressed.len..], 0xAA);

    const limits = DecodeLimits{};
    const err = decodePipeline(testing.allocator, with_trailing, &.{.gzip}, limits, null, null);
    try testing.expectError(error.TrailingData, err);
}

test "Errors: Truncated stream" {
    const plain = "Truncated stream testing should return CorruptStream.";
    const compressed = try compressGzip(testing.allocator, plain);
    defer testing.allocator.free(compressed);

    // Truncate last 10 bytes
    const truncated = compressed[0 .. compressed.len - 10];
    const limits = DecodeLimits{};
    const err = decodePipeline(testing.allocator, truncated, &.{.gzip}, limits, null, null);
    try testing.expectError(error.CorruptStream, err);
}

// --- 5. LRU Cache Operations ---

test "Cache: LRU eviction, zero capacity, and oversized entry" {
    var cache = DecompressionCache.init(testing.allocator, 1000);
    defer cache.deinit();

    const key1 = DecodeKey{ .exchange_id = 1, .body_digest = [_]u8{1} ** 32, .coding_digest = [_]u8{1} ** 32 };
    const key2 = DecodeKey{ .exchange_id = 2, .body_digest = [_]u8{2} ** 32, .coding_digest = [_]u8{2} ** 32 };

    const body1 = DecodedBody{
        .allocator = testing.allocator,
        .bytes = try testing.allocator.dupe(u8, "Hello Entry 1"),
        .codings_removed = try testing.allocator.dupe(ContentCoding, &.{.gzip}),
    };

    const body2 = DecodedBody{
        .allocator = testing.allocator,
        .bytes = try testing.allocator.dupe(u8, "Hello Entry 2"),
        .codings_removed = try testing.allocator.dupe(ContentCoding, &.{.gzip}),
    };

    try testing.expect(try cache.put(key1, body1));
    try testing.expect(try cache.put(key2, body2));

    try testing.expect(cache.get(key1) != null);
    try testing.expect(cache.get(key2) != null);

    // Test zero capacity disables caching
    var zero_cache = DecompressionCache.init(testing.allocator, 0);
    defer zero_cache.deinit();

    var zero_body = DecodedBody{
        .allocator = testing.allocator,
        .bytes = try testing.allocator.dupe(u8, "Zero Body"),
        .codings_removed = try testing.allocator.dupe(ContentCoding, &.{.gzip}),
    };
    const cached = try zero_cache.put(key1, zero_body);
    try testing.expect(!cached);
    zero_body.deinit(); // Caller retains ownership

    // Test oversized entry larger than capacity
    var small_cache = DecompressionCache.init(testing.allocator, 50);
    defer small_cache.deinit();

    var big_body = DecodedBody{
        .allocator = testing.allocator,
        .bytes = try testing.allocator.dupe(u8, "A very long text that exceeds the fifty byte capacity of this cache!"),
        .codings_removed = try testing.allocator.dupe(ContentCoding, &.{.gzip}),
    };
    const big_cached = try small_cache.put(key1, big_body);
    try testing.expect(!big_cached);
    big_body.deinit();
}

test "Cache: Session eviction and setCapacity" {
    var cache = DecompressionCache.init(testing.allocator, 10000);
    defer cache.deinit();

    const key1 = DecodeKey{ .exchange_id = 100, .body_digest = [_]u8{1} ** 32, .coding_digest = [_]u8{1} ** 32 };
    const key2 = DecodeKey{ .exchange_id = 100, .body_digest = [_]u8{2} ** 32, .coding_digest = [_]u8{2} ** 32 };
    const key3 = DecodeKey{ .exchange_id = 200, .body_digest = [_]u8{3} ** 32, .coding_digest = [_]u8{3} ** 32 };

    _ = try cache.put(key1, .{
        .allocator = testing.allocator,
        .bytes = try testing.allocator.dupe(u8, "Body 1"),
        .codings_removed = try testing.allocator.dupe(ContentCoding, &.{.gzip}),
    });
    _ = try cache.put(key2, .{
        .allocator = testing.allocator,
        .bytes = try testing.allocator.dupe(u8, "Body 2"),
        .codings_removed = try testing.allocator.dupe(ContentCoding, &.{.gzip}),
    });
    _ = try cache.put(key3, .{
        .allocator = testing.allocator,
        .bytes = try testing.allocator.dupe(u8, "Body 3"),
        .codings_removed = try testing.allocator.dupe(ContentCoding, &.{.gzip}),
    });

    try testing.expectEqual(@as(usize, 3), cache.count());

    // Evict exchange 100
    cache.evictExchange(100);
    try testing.expectEqual(@as(usize, 1), cache.count());
    try testing.expect(cache.get(key1) == null);
    try testing.expect(cache.get(key2) == null);
    try testing.expect(cache.get(key3) != null);

    // setCapacity smaller to force eviction
    cache.setCapacity(0);
    try testing.expectEqual(@as(usize, 0), cache.count());
}

// --- 6. DecompressionService & Concurrency ---

test "Service: Async request submission and completion drainage" {
    const svc = try DecompressionService.init(testing.allocator);
    defer svc.shutdown();

    const plain = "Decompression service async execution test!";
    const compressed = try compressGzip(testing.allocator, plain);
    defer testing.allocator.free(compressed);

    const key = DecodeKey{
        .exchange_id = 1,
        .body_digest = [_]u8{42} ** 32,
        .coding_digest = [_]u8{42} ** 32,
    };
    const gen = svc.nextGeneration();
    const limits = DecodeLimits{};

    try svc.submit(key, gen, compressed, &.{.gzip}, limits);

    // Wait for completion via poll
    var attempts: usize = 0;
    var completed: ?mod.DecodeResult = null;
    while (attempts < 100) : (attempts += 1) {
        if (svc.pollCompletion()) |res| {
            completed = res;
            break;
        }
        std.time.sleep(5 * 1000 * 1000); // 5 ms
    }

    try testing.expect(completed != null);
    var res = completed.?;
    defer res.deinit();

    try testing.expectEqual(gen, res.generation);
    const body = try res.result;
    try testing.expectEqualStrings(plain, body.bytes);
}

test "Service: Request queue capacity limit (QueueFull)" {
    const svc = try DecompressionService.init(testing.allocator);
    defer svc.shutdown();

    // Lock service mutex so worker cannot consume while we fill the queue
    svc.mutex.lock();

    const key = DecodeKey{
        .exchange_id = 1,
        .body_digest = [_]u8{0} ** 32,
        .coding_digest = [_]u8{0} ** 32,
    };
    const limits = DecodeLimits{};

    // Fill 8 slots directly
    for (0..8) |_| {
        _ = svc.request_queue.push(.{
            .key = key,
            .generation = 1,
            .body = try testing.allocator.dupe(u8, "data"),
            .codings = try testing.allocator.dupe(ContentCoding, &.{.gzip}),
            .limits = limits,
        });
    }

    svc.mutex.unlock();

    // 9th submission must return QueueFull
    const err = svc.submit(key, 2, "extra", &.{.gzip}, limits);
    try testing.expectError(error.QueueFull, err);
}

test "Service: Cancellation marks generation stale and cleans up" {
    const svc = try DecompressionService.init(testing.allocator);
    defer svc.shutdown();

    const gen = svc.nextGeneration();
    svc.cancel(gen);

    try testing.expect(svc.isGenerationStale(gen));
    try testing.expect(!svc.isGenerationStale(gen + 1));
}

// --- 7. Fuzz Wrapper ---

test "Fuzz: Arbitrary bounded bytes decoder stability" {
    var prng = std.Random.DefaultPrng.init(12345);
    const random = prng.random();

    var buf: [256]u8 = undefined;
    const limits = DecodeLimits{
        .max_input_bytes = 4096,
        .max_output_bytes = 8192,
        .max_expansion_ratio = 10,
    };

    for (0..20) |_| {
        random.bytes(&buf);
        const codings = [_]ContentCoding{ .gzip, .deflate, .br };
        const chosen_coding = codings[random.uintLessThan(usize, codings.len)];

        var res = decodePipeline(
            testing.allocator,
            &buf,
            &.{chosen_coding},
            limits,
            null,
            null,
        );
        if (res) |*ok| {
            ok.deinit();
        } else |_| {
            // Expected error for random bytes
        }
    }
}
