const std = @import("std");
const GapBuffer = @import("gap_buffer.zig").GapBuffer;

test "GapBuffer: empty, init, full-capacity, and max-len boundary" {
    const allocator = std.testing.allocator;

    // Empty init
    var gb = try GapBuffer.init(allocator, "", 1024);
    defer gb.deinit();

    try std.testing.expectEqual(@as(usize, 0), gb.len());
    try std.testing.expectEqual(@as(usize, 0), gb.cursor());

    const empty_slice = try gb.toOwnedSlice(allocator);
    defer allocator.free(empty_slice);
    try std.testing.expectEqualStrings("", empty_slice);

    // Initial > max_len returns DocumentTooLarge
    try std.testing.expectError(error.DocumentTooLarge, GapBuffer.init(allocator, "abcde", 4));

    // max_len > 1 MiB returns DocumentTooLarge
    try std.testing.expectError(error.DocumentTooLarge, GapBuffer.init(allocator, "", 1024 * 1024 + 1));

    // Exactly full capacity (initial.len == max_len)
    var gb_full = try GapBuffer.init(allocator, "full", 4);
    defer gb_full.deinit();
    try std.testing.expectEqual(@as(usize, 4), gb_full.len());
    try std.testing.expectEqual(@as(usize, 4), gb_full.storage.len);
    try std.testing.expectError(error.DocumentTooLarge, gb_full.insert("x"));
}

test "GapBuffer: insert at start, middle, and end, with cursor moves" {
    const allocator = std.testing.allocator;

    var gb = try GapBuffer.init(allocator, "World", 1024);
    defer gb.deinit();

    // Move cursor to 0 and insert "Hello "
    try gb.setCursor(0);
    try std.testing.expectEqual(@as(usize, 0), gb.cursor());
    try gb.insert("Hello ");
    try std.testing.expectEqual(@as(usize, 6), gb.cursor());

    const s1 = try gb.toOwnedSlice(allocator);
    defer allocator.free(s1);
    try std.testing.expectEqualStrings("Hello World", s1);

    // Insert at middle (after "Hello")
    try gb.setCursor(5);
    try gb.insert(", Beautiful");
    const s2 = try gb.toOwnedSlice(allocator);
    defer allocator.free(s2);
    try std.testing.expectEqualStrings("Hello, Beautiful World", s2);

    // Insert at end
    try gb.setCursor(gb.len());
    try gb.insert("!");
    const s3 = try gb.toOwnedSlice(allocator);
    defer allocator.free(s3);
    try std.testing.expectEqualStrings("Hello, Beautiful World!", s3);
}

test "GapBuffer: delete before and after across gap" {
    const allocator = std.testing.allocator;

    var gb = try GapBuffer.init(allocator, "0123456789", 1024);
    defer gb.deinit();

    // Move cursor to 5 (between '4' and '5')
    try gb.setCursor(5);
    try std.testing.expectEqual(@as(usize, 5), gb.cursor());

    // Delete 2 before cursor ('3', '4')
    const del_before = gb.deleteBefore(2);
    try std.testing.expectEqual(@as(usize, 2), del_before);
    try std.testing.expectEqual(@as(usize, 3), gb.cursor());

    const s1 = try gb.toOwnedSlice(allocator);
    defer allocator.free(s1);
    try std.testing.expectEqualStrings("01256789", s1);

    // Delete 2 after cursor ('5', '6')
    const del_after = gb.deleteAfter(2);
    try std.testing.expectEqual(@as(usize, 2), del_after);

    const s2 = try gb.toOwnedSlice(allocator);
    defer allocator.free(s2);
    try std.testing.expectEqualStrings("012789", s2);

    // Delete before at 0 is no-op
    try gb.setCursor(0);
    try std.testing.expectEqual(@as(usize, 0), gb.deleteBefore(10));

    // Delete after at end is no-op
    try gb.setCursor(gb.len());
    try std.testing.expectEqual(@as(usize, 0), gb.deleteAfter(10));
}

test "GapBuffer: byteAt and copyRange" {
    const allocator = std.testing.allocator;

    var gb = try GapBuffer.init(allocator, "ABCDEFGHIJ", 1024);
    defer gb.deinit();

    try gb.setCursor(5); // gap is between E and F

    // byteAt across prefix and suffix
    try std.testing.expectEqual(@as(?u8, 'A'), gb.byteAt(0));
    try std.testing.expectEqual(@as(?u8, 'E'), gb.byteAt(4));
    try std.testing.expectEqual(@as(?u8, 'F'), gb.byteAt(5));
    try std.testing.expectEqual(@as(?u8, 'J'), gb.byteAt(9));
    try std.testing.expectEqual(@as(?u8, null), gb.byteAt(10));

    // copyRange: within prefix
    var buf4: [4]u8 = undefined;
    try gb.copyRange(&buf4, 0, 4);
    try std.testing.expectEqualStrings("ABCD", &buf4);

    // copyRange: within suffix
    try gb.copyRange(&buf4, 6, 10);
    try std.testing.expectEqualStrings("GHIJ", &buf4);

    // copyRange: spanning gap
    var buf6: [6]u8 = undefined;
    try gb.copyRange(&buf6, 2, 8);
    try std.testing.expectEqualStrings("CDEFGH", &buf6);
}

test "GapBuffer: growth and max_len enforcement" {
    const allocator = std.testing.allocator;

    // Small max_len = 20
    var gb = try GapBuffer.init(allocator, "12345", 20);
    defer gb.deinit();

    // Fill up to 20
    try gb.insert("67890"); // len = 10
    try gb.insert("1234567890"); // len = 20
    try std.testing.expectEqual(@as(usize, 20), gb.len());

    // Inserting 1 more byte fails with DocumentTooLarge
    try std.testing.expectError(error.DocumentTooLarge, gb.insert("A"));

    const s = try gb.toOwnedSlice(allocator);
    defer allocator.free(s);
    try std.testing.expectEqualStrings("12345678901234567890", s);
}

test "GapBuffer: randomized model test against std.ArrayList(u8)" {
    const allocator = std.testing.allocator;

    var prng = std.Random.DefaultPrng.init(42);
    const random = prng.random();

    var gb = try GapBuffer.init(allocator, "", 65536);
    defer gb.deinit();

    var ref = std.ArrayList(u8).init(allocator);
    defer ref.deinit();

    var ref_cursor: usize = 0;

    var op: usize = 0;
    while (op < 1000) : (op += 1) {
        const action = random.uintLessThan(u8, 5);
        switch (action) {
            0 => {
                // Insert random ASCII
                const len = random.uintLessThan(usize, 20) + 1;
                if (gb.len() + len > 65536) continue;

                var insert_buf: [32]u8 = undefined;
                for (insert_buf[0..len]) |*b| {
                    b.* = 'a' + random.uintLessThan(u8, 26);
                }

                try gb.insert(insert_buf[0..len]);
                try ref.insertSlice(ref_cursor, insert_buf[0..len]);
                ref_cursor += len;
            },
            1 => {
                // Delete before
                const count = random.uintLessThan(usize, 5) + 1;
                const actual_gb = gb.deleteBefore(count);
                const actual_ref = @min(count, ref_cursor);
                try std.testing.expectEqual(actual_ref, actual_gb);
                if (actual_ref > 0) {
                    ref.replaceRange(ref_cursor - actual_ref, actual_ref, &.{}) catch {};
                    ref_cursor -= actual_ref;
                }
            },
            2 => {
                // Delete after
                const count = random.uintLessThan(usize, 5) + 1;
                const actual_gb = gb.deleteAfter(count);
                const remaining = ref.items.len - ref_cursor;
                const actual_ref = @min(count, remaining);
                try std.testing.expectEqual(actual_ref, actual_gb);
                if (actual_ref > 0) {
                    ref.replaceRange(ref_cursor, actual_ref, &.{}) catch {};
                }
            },
            3 => {
                // Move cursor
                if (gb.len() > 0) {
                    const new_pos = random.uintLessThan(usize, gb.len() + 1);
                    try gb.setCursor(new_pos);
                    ref_cursor = new_pos;
                }
            },
            4 => {
                // Verify byteAt and slice equality
                try std.testing.expectEqual(ref.items.len, gb.len());
                try std.testing.expectEqual(ref_cursor, gb.cursor());

                const gb_slice = try gb.toOwnedSlice(allocator);
                defer allocator.free(gb_slice);
                try std.testing.expectEqualStrings(ref.items, gb_slice);
            },
            else => unreachable,
        }
    }

    const final_gb = try gb.toOwnedSlice(allocator);
    defer allocator.free(final_gb);
    try std.testing.expectEqualStrings(ref.items, final_gb);
}
