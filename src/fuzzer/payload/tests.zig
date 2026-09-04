const std = @import("std");
const source = @import("source.zig");
const numeric = @import("numeric.zig");
const charset = @import("charset.zig");
const wordlist = @import("wordlist.zig");

const NumericSource = numeric.NumericSource;
const CharsetSource = charset.CharsetSource;
const WordlistSource = wordlist.WordlistSource;
const WordlistIndexHeader = wordlist.WordlistIndexHeader;
const WordlistIndexEntry = wordlist.WordlistIndexEntry;
const PayloadScratch = source.PayloadScratch;
const PayloadLease = source.PayloadLease;
const PayloadSource = source.PayloadSource;

test "NumericSource: positive step, exact and non-dividing end" {
    var scratch = PayloadScratch{};

    // Exact end: 1, 5, step 2 -> 1, 3, 5
    var n1 = try NumericSource.init(1, 5, 2);
    defer n1.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u64, 3), n1.count());

    try std.testing.expectEqualStrings("1", (try n1.readAt(0, &scratch)).bytes);
    try std.testing.expectEqualStrings("3", (try n1.readAt(1, &scratch)).bytes);
    try std.testing.expectEqualStrings("5", (try n1.readAt(2, &scratch)).bytes);
    try std.testing.expectError(error.IndexCorrupt, n1.readAt(3, &scratch));

    // Non-dividing end: 1, 6, step 2 -> stops at 5 before crossing 6 -> 1, 3, 5
    var n2 = try NumericSource.init(1, 6, 2);
    defer n2.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u64, 3), n2.count());
    try std.testing.expectEqualStrings("1", (try n2.readAt(0, &scratch)).bytes);
    try std.testing.expectEqualStrings("3", (try n2.readAt(1, &scratch)).bytes);
    try std.testing.expectEqualStrings("5", (try n2.readAt(2, &scratch)).bytes);
}

test "NumericSource: negative step, exact and non-dividing end" {
    var scratch = PayloadScratch{};

    // 5, 0, step -2 -> 5, 3, 1
    var n1 = try NumericSource.init(5, 0, -2);
    defer n1.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u64, 3), n1.count());
    try std.testing.expectEqualStrings("5", (try n1.readAt(0, &scratch)).bytes);
    try std.testing.expectEqualStrings("3", (try n1.readAt(1, &scratch)).bytes);
    try std.testing.expectEqualStrings("1", (try n1.readAt(2, &scratch)).bytes);

    // 5, 1, step -2 -> 5, 3, 1
    var n2 = try NumericSource.init(5, 1, -2);
    defer n2.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u64, 3), n2.count());
    try std.testing.expectEqualStrings("5", (try n2.readAt(0, &scratch)).bytes);
    try std.testing.expectEqualStrings("3", (try n2.readAt(1, &scratch)).bytes);
    try std.testing.expectEqualStrings("1", (try n2.readAt(2, &scratch)).bytes);
}

test "NumericSource: direction mismatch and zero step errors" {
    try std.testing.expectError(error.InvalidRange, NumericSource.init(1, 5, 0));
    try std.testing.expectError(error.InvalidRange, NumericSource.init(1, 5, -1));
    try std.testing.expectError(error.InvalidRange, NumericSource.init(5, 1, 1));
}

test "NumericSource: signed boundaries and canonical formatting" {
    var scratch = PayloadScratch{};

    var n_zero = try NumericSource.init(0, 0, 1);
    defer n_zero.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("0", (try n_zero.readAt(0, &scratch)).bytes);

    var n_neg = try NumericSource.init(-42, -42, 1);
    defer n_neg.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("-42", (try n_neg.readAt(0, &scratch)).bytes);

    var n_pos = try NumericSource.init(42, 42, 1);
    defer n_pos.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("42", (try n_pos.readAt(0, &scratch)).bytes);

    // Min and max i64
    const min_i64 = std.math.minInt(i64);
    var n_min = try NumericSource.init(min_i64, min_i64, 1);
    defer n_min.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("-9223372036854775808", (try n_min.readAt(0, &scratch)).bytes);

    const max_i64 = std.math.maxInt(i64);
    var n_max = try NumericSource.init(max_i64, max_i64, 1);
    defer n_max.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("9223372036854775807", (try n_max.readAt(0, &scratch)).bytes);
}

test "NumericSource: count cap 10,000,000" {
    try std.testing.expectError(error.TooManyPayloads, NumericSource.init(1, 10_000_001, 1));

    var n = try NumericSource.init(1, 10_000_000, 1);
    defer n.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u64, 10_000_000), n.count());
}

test "NumericSource: cloneFrozen" {
    var scratch = PayloadScratch{};
    const allocator = std.testing.allocator;

    var n = try NumericSource.init(10, 20, 5);
    defer n.deinit(allocator);

    var frozen = try n.cloneFrozen(allocator);
    defer frozen.deinit(allocator);

    try std.testing.expectEqual(@as(u64, 3), frozen.count());
    try std.testing.expectEqualStrings("10", (try frozen.readAt(0, &scratch)).bytes);
    try std.testing.expectEqualStrings("15", (try frozen.readAt(1, &scratch)).bytes);
    try std.testing.expectEqualStrings("20", (try frozen.readAt(2, &scratch)).bytes);
}

test "CharsetSource: basic 'ab' length 1-2 sequence" {
    const allocator = std.testing.allocator;
    var scratch = PayloadScratch{};

    var cs = try CharsetSource.init(allocator, "ab", 1, 2);
    defer cs.deinit(allocator);

    // Count: 2^1 + 2^2 = 6
    try std.testing.expectEqual(@as(u64, 6), cs.count());

    try std.testing.expectEqualStrings("a", (try cs.readAt(0, &scratch)).bytes);
    try std.testing.expectEqualStrings("b", (try cs.readAt(1, &scratch)).bytes);
    try std.testing.expectEqualStrings("aa", (try cs.readAt(2, &scratch)).bytes);
    try std.testing.expectEqualStrings("ab", (try cs.readAt(3, &scratch)).bytes);
    try std.testing.expectEqualStrings("ba", (try cs.readAt(4, &scratch)).bytes);
    try std.testing.expectEqualStrings("bb", (try cs.readAt(5, &scratch)).bytes);
    try std.testing.expectError(error.IndexCorrupt, cs.readAt(6, &scratch));
}

test "CharsetSource: Unicode multi-byte scalar support and order preservation" {
    const allocator = std.testing.allocator;
    var scratch = PayloadScratch{};

    var cs = try CharsetSource.init(allocator, "éñ🔥", 1, 1);
    defer cs.deinit(allocator);

    try std.testing.expectEqual(@as(u64, 3), cs.count());
    try std.testing.expectEqualStrings("é", (try cs.readAt(0, &scratch)).bytes);
    try std.testing.expectEqualStrings("ñ", (try cs.readAt(1, &scratch)).bytes);
    try std.testing.expectEqualStrings("🔥", (try cs.readAt(2, &scratch)).bytes);
}

test "CharsetSource: reject NUL, controls, duplicates, and invalid lengths" {
    const allocator = std.testing.allocator;

    // NUL
    try std.testing.expectError(error.ContainsNul, CharsetSource.init(allocator, "a\x00b", 1, 2));

    // Control character
    try std.testing.expectError(error.InvalidUtf8, CharsetSource.init(allocator, "a\nb", 1, 2));
    try std.testing.expectError(error.InvalidUtf8, CharsetSource.init(allocator, "a\x1Fb", 1, 2));
    try std.testing.expectError(error.InvalidUtf8, CharsetSource.init(allocator, "a\x7Fb", 1, 2));

    // Duplicates
    try std.testing.expectError(error.DuplicateCharacter, CharsetSource.init(allocator, "aba", 1, 2));
    try std.testing.expectError(error.DuplicateCharacter, CharsetSource.init(allocator, "éñé", 1, 2));

    // Empty charset
    try std.testing.expectError(error.EmptyCharset, CharsetSource.init(allocator, "", 1, 2));

    // Length validation (1 <= min <= max <= 12)
    try std.testing.expectError(error.InvalidLength, CharsetSource.init(allocator, "abc", 0, 2));
    try std.testing.expectError(error.InvalidLength, CharsetSource.init(allocator, "abc", 3, 2));
    try std.testing.expectError(error.InvalidLength, CharsetSource.init(allocator, "abc", 1, 13));
}

test "CharsetSource: count overflow > 10,000,000" {
    const allocator = std.testing.allocator;
    // Base 10, min 1, max 8 -> 10 + 100 + ... + 10^8 = 111,111,110 > 10,000,000
    try std.testing.expectError(error.TooManyPayloads, CharsetSource.init(allocator, "0123456789", 1, 8));
}

test "CharsetSource: cloneFrozen" {
    const allocator = std.testing.allocator;
    var scratch = PayloadScratch{};

    var cs = try CharsetSource.init(allocator, "xyz", 1, 1);
    defer cs.deinit(allocator);

    var frozen = try cs.cloneFrozen(allocator);
    defer frozen.deinit(allocator);

    try std.testing.expectEqual(@as(u64, 3), frozen.count());
    try std.testing.expectEqualStrings("x", (try frozen.readAt(0, &scratch)).bytes);
    try std.testing.expectEqualStrings("y", (try frozen.readAt(1, &scratch)).bytes);
    try std.testing.expectEqualStrings("z", (try frozen.readAt(2, &scratch)).bytes);
}

test "WordlistSource: LF, CRLF, bare CR, empty lines, and unterminated line" {
    const allocator = std.testing.allocator;
    var scratch = PayloadScratch{};

    // Create temp wordlist file
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    const file_name = "test_wordlist.txt";
    const content = "alpha\nbeta\r\n\r\nbare\rCR\nunterminated";
    try tmp_dir.dir.writeFile(.{ .sub_path = file_name, .data = content });

    // Open wordlist source using absolute path
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const abs_path = try tmp_dir.dir.realpath(file_name, &path_buf);

    var wl = try WordlistSource.init(allocator, abs_path, null, null, null);
    defer wl.deinit(allocator);

    // Expect 5 entries:
    // 0: "alpha"
    // 1: "beta" (CRLF excluded)
    // 2: "" (empty line)
    // 3: "bare\rCR" (bare CR preserved)
    // 4: "unterminated" (unterminated final line)
    try std.testing.expectEqual(@as(u64, 5), wl.count());

    try std.testing.expectEqualStrings("alpha", (try wl.readAt(0, &scratch)).bytes);
    try std.testing.expectEqualStrings("beta", (try wl.readAt(1, &scratch)).bytes);
    try std.testing.expectEqualStrings("", (try wl.readAt(2, &scratch)).bytes);
    try std.testing.expectEqualStrings("bare\rCR", (try wl.readAt(3, &scratch)).bytes);
    try std.testing.expectEqualStrings("unterminated", (try wl.readAt(4, &scratch)).bytes);
    try std.testing.expectError(error.IndexCorrupt, wl.readAt(5, &scratch));
}

test "WordlistSource: reject zero-byte file" {
    const allocator = std.testing.allocator;

    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    const file_name = "empty.txt";
    try tmp_dir.dir.writeFile(.{ .sub_path = file_name, .data = "" });

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const abs_path = try tmp_dir.dir.realpath(file_name, &path_buf);

    try std.testing.expectError(error.EmptySource, WordlistSource.init(allocator, abs_path, null, null, null));
}

test "WordlistSource: reject line containing NUL" {
    const allocator = std.testing.allocator;

    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    const file_name = "nul.txt";
    try tmp_dir.dir.writeFile(.{ .sub_path = file_name, .data = "good\nba\x00d\n" });

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const abs_path = try tmp_dir.dir.realpath(file_name, &path_buf);

    try std.testing.expectError(error.ContainsNul, WordlistSource.init(allocator, abs_path, null, null, null));
}

test "WordlistSource: reject directory and symlink" {
    const allocator = std.testing.allocator;

    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    // Directory
    try tmp_dir.dir.makeDir("sub_dir");
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_path = try tmp_dir.dir.realpath("sub_dir", &path_buf);
    try std.testing.expectError(error.UnsupportedFileType, WordlistSource.init(allocator, dir_path, null, null, null));

    // Symlink
    try tmp_dir.dir.writeFile(.{ .sub_path = "target.txt", .data = "valid\n" });
    try tmp_dir.dir.symLink("target.txt", "symlink.txt", .{});
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_path_abs = try tmp_dir.dir.realpath(".", &dir_buf);
    var sym_buf: [std.fs.max_path_bytes]u8 = undefined;
    const sym_path = try std.fmt.bufPrint(&sym_buf, "{s}/symlink.txt", .{dir_path_abs});
    // Open with O.NOFOLLOW on a symlink must fail with UnsupportedFileType
    try std.testing.expectError(error.UnsupportedFileType, WordlistSource.init(allocator, sym_path, null, null, null));
}

test "WordlistSource: 64 KiB boundary and oversized line" {
    const allocator = std.testing.allocator;

    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    // Exactly 64 KiB line (65,536 bytes)
    const exact_buf = try allocator.alloc(u8, 64 * 1024 + 1);
    defer allocator.free(exact_buf);
    @memset(exact_buf[0 .. 64 * 1024], 'A');
    exact_buf[64 * 1024] = '\n';

    try tmp_dir.dir.writeFile(.{ .sub_path = "exact.txt", .data = exact_buf });
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const exact_path = try tmp_dir.dir.realpath("exact.txt", &path_buf);

    var wl_exact = try WordlistSource.init(allocator, exact_path, null, null, null);
    wl_exact.deinit(allocator);

    // Oversized line (64 KiB + 1 byte)
    const over_buf = try allocator.alloc(u8, 64 * 1024 + 2);
    defer allocator.free(over_buf);
    @memset(over_buf[0 .. 64 * 1024 + 1], 'B');
    over_buf[64 * 1024 + 1] = '\n';

    try tmp_dir.dir.writeFile(.{ .sub_path = "over.txt", .data = over_buf });
    var over_path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const over_path = try tmp_dir.dir.realpath("over.txt", &over_path_buf);

    try std.testing.expectError(error.PayloadTooLong, WordlistSource.init(allocator, over_path, null, null, null));
}

test "WordlistSource: cloneFrozen reference counting and temporary index unlinking" {
    const allocator = std.testing.allocator;
    var scratch = PayloadScratch{};

    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    const file_name = "clone_test.txt";
    try tmp_dir.dir.writeFile(.{ .sub_path = file_name, .data = "first\nsecond\nthird\n" });

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const abs_path = try tmp_dir.dir.realpath(file_name, &path_buf);

    var wl = try WordlistSource.init(allocator, abs_path, null, null, null);
    const index_file_path = try allocator.dupe(u8, wl.shared_index.index_path);
    defer allocator.free(index_file_path);

    // Verify index file exists on disk
    try std.testing.expect(std.fs.openFileAbsolute(index_file_path, .{}) != error.FileNotFound);

    // Clone frozen
    var clone1 = try wl.cloneFrozen(allocator);
    var clone2 = try clone1.cloneFrozen(allocator);

    // Deinit original and clone1
    wl.deinit(allocator);
    clone1.deinit(allocator);

    // Index file must STILL exist because clone2 is alive!
    try std.testing.expect(std.fs.openFileAbsolute(index_file_path, .{}) != error.FileNotFound);

    // clone2 can read perfectly
    try std.testing.expectEqualStrings("second", (try clone2.readAt(1, &scratch)).bytes);

    // Deinit last clone
    clone2.deinit(allocator);

    // Now index file must be deleted!
    try std.testing.expectError(error.FileNotFound, std.fs.openFileAbsolute(index_file_path, .{}));
}

test "WordlistSource: progress atomics tracking" {
    const allocator = std.testing.allocator;

    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    const file_name = "progress.txt";
    try tmp_dir.dir.writeFile(.{ .sub_path = file_name, .data = "line1\nline2\nline3\n" });

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const abs_path = try tmp_dir.dir.realpath(file_name, &path_buf);

    var progress = wordlist.IndexProgress{};
    var wl = try WordlistSource.init(allocator, abs_path, null, null, &progress);
    defer wl.deinit(allocator);

    try std.testing.expectEqual(@as(u64, 3), progress.line_count.load(.acquire));
    try std.testing.expectEqual(@as(u64, 18), progress.scanned_bytes.load(.acquire));
}

test "WordlistSource: concurrent readAt" {
    const allocator = std.testing.allocator;

    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    const file_name = "concurrent.txt";
    var content = std.ArrayList(u8).init(allocator);
    defer content.deinit();

    for (0..100) |i| {
        try content.writer().print("payload_{d}\n", .{i});
    }

    try tmp_dir.dir.writeFile(.{ .sub_path = file_name, .data = content.items });

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const abs_path = try tmp_dir.dir.realpath(file_name, &path_buf);

    var wl = try WordlistSource.init(allocator, abs_path, null, null, null);
    defer wl.deinit(allocator);

    const ThreadRunner = struct {
        fn run(source_ptr: *const WordlistSource) void {
            var scratch = PayloadScratch{};
            for (0..100) |i| {
                const lease = source_ptr.readAt(i, &scratch) catch return;
                var expected_buf: [32]u8 = undefined;
                const exp = std.fmt.bufPrint(&expected_buf, "payload_{d}", .{i}) catch return;
                if (!std.mem.eql(u8, exp, lease.bytes)) {
                    @panic("Payload mismatch");
                }
            }
        }
    };

    var threads: [4]std.Thread = undefined;
    for (&threads) |*t| {
        t.* = try std.Thread.spawn(.{}, ThreadRunner.run, .{&wl});
    }

    for (threads) |t| {
        t.join();
    }
}
