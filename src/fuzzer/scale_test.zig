const std = @import("std");
const Charon = @import("Charon");
const result_mod = Charon.fuzzer.result;
const result_spool_mod = Charon.fuzzer.result_spool;
const result_sort_mod = Charon.fuzzer.result_sort;

const Record = result_mod.Record;
const DisplayResult = result_mod.DisplayResult;
const DiffKind = result_mod.DiffKind;
const ResultSpool = result_spool_mod.ResultSpool;
const sortExternal = result_sort_mod.sortExternal;

test "Scale Test: 2,000,000 synthetic records, page scrolling, external sort by status" {
    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    const attack_id: u64 = 0x5CA1E;
    const total_records: u64 = 2_000_000;

    std.debug.print("\n[Scale Test] Initializing ResultSpool for {d} records...\n", .{total_records});
    var spool = try ResultSpool.init(allocator, null, attack_id, total_records, null);
    defer spool.deinit();

    // 1. Generate 2,000,000 synthetic records
    std.debug.print("[Scale Test] Writing 2,000,000 synthetic records...\n", .{});
    const chunk_records = 4096;
    const chunk_bytes = chunk_records * 256;
    const chunk_buf = try allocator.alloc(u8, chunk_bytes);
    defer allocator.free(chunk_buf);

    var written: u64 = 0;
    while (written < total_records) {
        const batch: usize = @intCast(@min(chunk_records, total_records - written));
        for (0..batch) |i| {
            const ord: u64 = written + @as(u64, i);
            // Generate statuses: 200, 302, 404, 500, or null (transport error)
            const st: ?u16 = switch (ord % 5) {
                0 => 200,
                1 => 302,
                2 => 404,
                3 => 500,
                else => null,
            };
            const rec = Record{
                .attack_id = attack_id,
                .ordinal = ord,
                .position_index = 0,
                .payload_index = ord,
                .payload_length = 8,
                .payload_preview = [_]u8{0} ** 128,
                .payload_preview_length = 4,
                .payload_digest = [_]u8{0} ** 32,
                .status = st,
                .response_body_length = if (st != null) 256 else null,
                .response_digest = null,
                .duration_ns = 500_000 + (ord % 1000) * 1000,
                .response_truncated = false,
                .diff_kind = if (st == null) .transport_error else (if (st.? == 200) .identical else .status_changed),
                .outcome = if (st != null) .http else .{ .transport_error = .connect },
            };
            const rec_slot: *[256]u8 = chunk_buf[i * 256 ..][0..256];
            rec.encode(rec_slot);

            // Set bitmap
            const byte_idx = ord / 8;
            const bit_shift: u3 = @truncate(ord % 8);
            const bit_mask = @as(u8, 1) << bit_shift;
            spool.bitmap[byte_idx] |= bit_mask;
        }

        const offset: u64 = 4096 + written * 256;
        try spool.file.pwriteAll(chunk_buf[0 .. batch * 256], offset);
        written += batch;
    }

    spool.records_committed = total_records;
    try spool.sync();
    std.debug.print("[Scale Test] 2,000,000 records successfully committed to spool.\n", .{});

    // 2. Scroll to first, middle, and last pages
    std.debug.print("[Scale Test] Reading first, middle, and last pages...\n", .{});

    // First page (rows 0..20)
    for (0..20) |i| {
        const r = try spool.readRecord(i);
        try std.testing.expectEqual(@as(u64, i), r.ordinal);
    }

    // Middle page (rows 1,000,000..1,000,020)
    for (1_000_000..1_000_020) |i| {
        const r = try spool.readRecord(i);
        try std.testing.expectEqual(@as(u64, i), r.ordinal);
    }

    // Last page (rows 1,999,980..2,000,000)
    for (1_999_980..2_000_000) |i| {
        const r = try spool.readRecord(i);
        try std.testing.expectEqual(@as(u64, i), r.ordinal);
    }
    std.debug.print("[Scale Test] First, middle, and last pages verified.\n", .{});

    // 3. Sort 2,000,000 records by status using external merge sort (budget 32 MiB)
    std.debug.print("[Scale Test] Executing external merge sort by status (32 MiB budget)...\n", .{});
    var cancel = std.atomic.Value(bool).init(false);
    var index_handle = try sortExternal(allocator, spool, null, attack_id, 1, total_records, .status, .ascending, &cancel);
    defer index_handle.deinit();

    std.debug.print("[Scale Test] External sort complete. Verifying sorted index...\n", .{});

    // Verify first 100 sorted entries
    // In status ascending: 200 comes first (ordinals divisible by 5)
    for (0..100) |view_row| {
        const file_rec_idx = try index_handle.getRecordIndex(view_row);
        const r = try spool.readRecord(file_rec_idx);
        try std.testing.expect(r.status != null);
        try std.testing.expectEqual(@as(u16, 200), r.status.?);
    }

    std.debug.print("[Scale Test] Scale test completed successfully with bounded memory.\n", .{});
}
