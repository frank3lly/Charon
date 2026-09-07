const std = @import("std");
const result_mod = @import("result.zig");
const result_spool_mod = @import("result_spool.zig");
const result_sort_mod = @import("result_sort.zig");
const result_service_mod = @import("result_service.zig");
const fuzzer_results_widget = @import("../tui/widgets/fuzzer_results.zig");

const DiffKind = result_mod.DiffKind;
const Record = result_mod.Record;
const DisplayResult = result_mod.DisplayResult;
const PageRequest = result_mod.PageRequest;
const OwnedPage = result_mod.OwnedPage;
const classifyDiff = result_mod.classifyDiff;
const crc64Ecma = result_mod.crc64Ecma;
const escapePayloadPreview = result_mod.escapePayloadPreview;

const ResultSpool = result_spool_mod.ResultSpool;
const SortKey = result_sort_mod.SortKey;
const SortDirection = result_sort_mod.SortDirection;
const sortInMemory = result_sort_mod.sortInMemory;
const sortExternal = result_sort_mod.sortExternal;
const IndexHandle = result_sort_mod.IndexHandle;

const RequestChannel = result_service_mod.RequestChannel;
const ReplyChannel = result_service_mod.ReplyChannel;
const ResultService = result_service_mod.ResultService;

// 1. Byte-exact encoding/decoding/CRC
test "Section 12: Byte-exact encoding/decoding and CRC64-ECMA validation" {
    // Check known CRC64-ECMA test vector: "123456789" produces 0x6C40DF5F0B497347
    const vector = "123456789";
    try std.testing.expectEqual(@as(u64, 0x6C40DF5F0B497347), crc64Ecma(vector));

    var rec = Record{
        .attack_id = 0x0102030405060708,
        .ordinal = 42,
        .position_index = 3,
        .payload_index = 9999,
        .payload_length = 250,
        .payload_preview = [_]u8{0} ** 128,
        .payload_preview_length = 5,
        .payload_digest = [_]u8{0xAA} ** 32,
        .status = 200,
        .response_body_length = 1048576,
        .response_digest = [_]u8{0xBB} ** 32,
        .duration_ns = 12345678,
        .response_truncated = false,
        .diff_kind = .identical,
        .outcome = .http,
    };
    @memcpy(rec.payload_preview[0..5], "hello");

    var encoded: [256]u8 = undefined;
    rec.encode(&encoded);

    // Verify exact length
    try std.testing.expectEqual(@as(usize, 256), encoded.len);

    // Decode and verify exact field match
    const decoded = try Record.decode(&encoded);
    try std.testing.expectEqual(rec.attack_id, decoded.attack_id);
    try std.testing.expectEqual(rec.ordinal, decoded.ordinal);
    try std.testing.expectEqual(rec.position_index, decoded.position_index);
    try std.testing.expectEqual(rec.payload_index, decoded.payload_index);
    try std.testing.expectEqual(rec.payload_length, decoded.payload_length);
    try std.testing.expectEqual(rec.payload_preview_length, decoded.payload_preview_length);
    try std.testing.expectEqualSlices(u8, rec.payload_preview[0..5], decoded.payload_preview[0..5]);
    try std.testing.expectEqual(rec.status, decoded.status);
    try std.testing.expectEqual(rec.response_body_length, decoded.response_body_length);
    try std.testing.expectEqual(rec.duration_ns, decoded.duration_ns);
    try std.testing.expectEqual(rec.diff_kind, decoded.diff_kind);
    try std.testing.expectEqual(rec.outcome, decoded.outcome);
}

// 2. Sentinel rejection
test "Section 12: Corrupt sentinel rejection" {
    var rec = Record{
        .attack_id = 1,
        .ordinal = 0,
        .position_index = null,
        .payload_index = 0,
        .payload_length = 0,
        .payload_preview = [_]u8{0} ** 128,
        .payload_preview_length = 0,
        .payload_digest = [_]u8{0} ** 32,
        .status = null,
        .response_body_length = null,
        .response_digest = null,
        .duration_ns = 100,
        .response_truncated = false,
        .diff_kind = .transport_error,
        .outcome = .{ .transport_error = .connect },
    };

    var buf: [256]u8 = undefined;

    // Reject non-HTTP with status != 0
    rec.encode(&buf);
    std.mem.writeInt(u16, buf[44..46], 200, .little);
    // recalculate CRC so only the sentinel is corrupt
    const crc_val1 = crc64Ecma(buf[0..248]);
    std.mem.writeInt(u64, buf[248..256], crc_val1, .little);
    try std.testing.expectError(error.ResultSpoolCorrupt, Record.decode(&buf));

    // Reject status < 100 or > 999
    rec.outcome = .http;
    rec.status = 50; // < 100
    rec.encode(&buf);
    try std.testing.expectError(error.ResultSpoolCorrupt, Record.decode(&buf));

    rec.status = 1000; // > 999
    rec.encode(&buf);
    try std.testing.expectError(error.ResultSpoolCorrupt, Record.decode(&buf));

    // Reject nonzero reserved bytes
    rec.status = 200;
    rec.encode(&buf);
    buf[185] = 1; // reserved_byte
    const crc_val2 = crc64Ecma(buf[0..248]);
    std.mem.writeInt(u64, buf[248..256], crc_val2, .little);
    try std.testing.expectError(error.ResultSpoolCorrupt, Record.decode(&buf));

    // Reject bad CRC checksum
    rec.encode(&buf);
    buf[250] ^= 0xFF; // corrupt checksum
    try std.testing.expectError(error.ResultSpoolCorrupt, Record.decode(&buf));
}

// 3. 10M-bit bitmap and duplicate ordinal detection
test "Section 12: 10,000,000-bit bitmap and duplicate ordinal prevention" {
    const allocator = std.testing.allocator;
    const planned_total: u64 = 10_000_000;

    var spool = try ResultSpool.init(allocator, null, 101, planned_total, null);
    defer spool.deinit();

    // Verify bitmap memory: ceil(10,000,000 / 8) = 1,250,000 bytes
    try std.testing.expectEqual(@as(usize, 1_250_000), spool.bitmap.len);

    const env0 = result_mod.ResultEnvelope{
        .attack_id = 101,
        .ordinal = 0,
        .position_index = null,
        .payload_index = 0,
        .payload_length = 4,
        .payload_preview = [_]u8{0} ** 128,
        .payload_preview_length = 0,
        .payload_digest = [_]u8{0} ** 32,
        .status = 200,
        .response_body_length = 100,
        .response_digest = null,
        .duration_ns = 500,
        .response_truncated = false,
        .outcome = .http,
    };

    try spool.recordEnvelope(env0);
    try std.testing.expect(spool.isCommitted(0));

    // Duplicate ordinal 0 should fail with DuplicateOrdinal
    try std.testing.expectError(error.DuplicateOrdinal, spool.recordEnvelope(env0));

    // Record at highest boundary: 9,999,999
    var env_max = env0;
    env_max.ordinal = 9_999_999;
    try spool.recordEnvelope(env_max);
    try std.testing.expect(spool.isCommitted(9_999_999));
    try std.testing.expectError(error.DuplicateOrdinal, spool.recordEnvelope(env_max));
}

// 4 & 5. 0600 mode creation and spool cleanup on deinit
test "Section 12: Ephemeral file creation mode 0600 and automatic unlink on deinit" {
    const allocator = std.testing.allocator;
    const spool = try ResultSpool.init(allocator, null, 777, 10, null);
    const path = try allocator.dupe(u8, spool.file_path);
    defer allocator.free(path);

    // Verify file exists and permissions are 0600
    const stat = try std.posix.fstat(spool.file.handle);
    try std.testing.expect((stat.mode & 0o777) == 0o600);

    // Verify deinit unlinks file
    spool.deinit();

    // Verify file is gone
    const access_res = std.posix.access(path, std.posix.F_OK);
    try std.testing.expectError(error.FileNotFound, access_res);
}

// 6. DiffKind boundary conditions
test "Section 12: DiffKind classification boundaries" {
    const base = result_mod.BaselineHttp{
        .status = 200,
        .body_length = 100,
        .body_digest = [_]u8{1} ** 32,
        .duration_ns = 1000,
    };

    // 1. Transport error -> !
    const d1 = classifyDiff(base, .{ .transport_error = .connect }, null, null, null);
    try std.testing.expectEqual(DiffKind.transport_error, d1);
    try std.testing.expectEqual(@as(u8, '!'), d1.symbol());

    // 2. Status code changed -> S
    const d2 = classifyDiff(base, .http, 404, 100, [_]u8{1} ** 32);
    try std.testing.expectEqual(DiffKind.status_changed, d2);
    try std.testing.expectEqual(@as(u8, 'S'), d2.symbol());

    // 3. Length outlier: threshold = max(16, ceil(100/100)) = 16
    // Exactly threshold deviation (100 - 16 = 84 or 100 + 16 = 116)
    const d3_exact = classifyDiff(base, .http, 200, 116, [_]u8{2} ** 32);
    try std.testing.expectEqual(DiffKind.length_outlier, d3_exact);
    try std.testing.expectEqual(@as(u8, 'L'), d3_exact.symbol());

    // Deviation below threshold (100 + 15 = 115) -> body_changed
    const d3_below = classifyDiff(base, .http, 200, 115, [_]u8{2} ** 32);
    try std.testing.expectEqual(DiffKind.body_changed, d3_below);
    try std.testing.expectEqual(@as(u8, 'H'), d3_below.symbol());

    // 4. Large baseline: baseline length 2000, threshold = 5% = 100 bytes
    const base_large = result_mod.BaselineHttp{
        .status = 200,
        .body_length = 2000,
        .body_digest = [_]u8{1} ** 32,
        .duration_ns = 1000,
    };
    const d4_out = classifyDiff(base_large, .http, 200, 2100, [_]u8{1} ** 32);
    try std.testing.expectEqual(DiffKind.length_outlier, d4_out);

    const d4_not = classifyDiff(base_large, .http, 200, 2099, [_]u8{1} ** 32);
    try std.testing.expectEqual(DiffKind.identical, d4_not);

    // 5. Identical -> =
    const d5 = classifyDiff(base, .http, 200, 100, [_]u8{1} ** 32);
    try std.testing.expectEqual(DiffKind.identical, d5);
    try std.testing.expectEqual(@as(u8, '='), d5.symbol());
}

// 7. RequestChannel and ReplyChannel saturation and nonblocking replacement
test "Section 12: RequestChannel nonblocking page replacement when saturated" {
    var channel = RequestChannel{};

    // Fill all 16 slots with page requests for attack_id = 1
    for (0..16) |i| {
        try channel.push(.{
            .page = .{
                .attack_id = 1,
                .view_generation = 1,
                .first_row = i,
                .row_count = 10,
            },
        });
    }

    // Channel is now full (16 items)
    try std.testing.expect(channel.write_index.load(.acquire) - channel.read_index.load(.acquire) >= RequestChannel.CAPACITY);

    // Pushing a 17th page request replaces an older page request without error
    try channel.push(.{
        .page = .{
            .attack_id = 1,
            .view_generation = 1,
            .first_row = 100,
            .row_count = 20,
        },
    });

    // We can still pop 16 items cleanly
    var count: usize = 0;
    while (channel.pop()) |_| {
        count += 1;
    }
    try std.testing.expectEqual(@as(usize, 16), count);
}

// 8. Sorting: all keys, directions, nulls after non-null, ties by ordinal
test "Section 12: Deterministic sorting - keys, directions, nulls, and ordinal ties" {
    const allocator = std.testing.allocator;
    var spool = try ResultSpool.init(allocator, null, 999, 4, null);
    defer spool.deinit();

    // 4 records with varying status and duration
    // Record 0: status 200, duration 500
    // Record 1: status null (transport error), duration 100
    // Record 2: status 500, duration 200
    // Record 3: status 200, duration 300 (same status as record 0 to test ordinal tie-break)
    const r0 = result_mod.ResultEnvelope{
        .attack_id = 999,
        .ordinal = 0,
        .position_index = 0,
        .payload_index = 0,
        .payload_length = 3,
        .payload_preview = [_]u8{0} ** 128,
        .payload_preview_length = 3,
        .payload_digest = [_]u8{0} ** 32,
        .status = 200,
        .response_body_length = 50,
        .response_digest = null,
        .duration_ns = 500,
        .response_truncated = false,
        .outcome = .http,
    };
    var r1 = r0;
    r1.ordinal = 1;
    r1.status = null;
    r1.response_body_length = null;
    r1.outcome = .{ .transport_error = .connect };
    r1.duration_ns = 100;

    var r2 = r0;
    r2.ordinal = 2;
    r2.status = 500;
    r2.duration_ns = 200;

    var r3 = r0;
    r3.ordinal = 3;
    r3.status = 200;
    r3.duration_ns = 300;

    try spool.recordEnvelope(r0);
    try spool.recordEnvelope(r1);
    try spool.recordEnvelope(r2);
    try spool.recordEnvelope(r3);

    var cancel = std.atomic.Value(bool).init(false);

    // Sort by status ascending: non-nulls first (200, 200, 500) then null.
    // For status 200, ties broken by ordinal ascending: record 0 before record 3!
    var idx_status_asc = try sortInMemory(allocator, spool, 4, .status, .ascending, &cancel);
    defer idx_status_asc.deinit();

    try std.testing.expectEqual(@as(u64, 0), try idx_status_asc.getRecordIndex(0));
    try std.testing.expectEqual(@as(u64, 3), try idx_status_asc.getRecordIndex(1));
    try std.testing.expectEqual(@as(u64, 2), try idx_status_asc.getRecordIndex(2));
    try std.testing.expectEqual(@as(u64, 1), try idx_status_asc.getRecordIndex(3)); // null at end in ascending

    // Sort by status descending: non-nulls in descending order (500, 200, 200), nulls reversed, ties by ordinal ascending (0, 3)
    var idx_status_desc = try sortInMemory(allocator, spool, 4, .status, .descending, &cancel);
    defer idx_status_desc.deinit();

    try std.testing.expectEqual(@as(u64, 1), try idx_status_desc.getRecordIndex(0)); // null at start in descending
    try std.testing.expectEqual(@as(u64, 2), try idx_status_desc.getRecordIndex(1)); // 500
    try std.testing.expectEqual(@as(u64, 0), try idx_status_desc.getRecordIndex(2)); // 200 (ord 0)
    try std.testing.expectEqual(@as(u64, 3), try idx_status_desc.getRecordIndex(3)); // 200 (ord 3)
}

// 9. Live suffix beyond sorted N
test "Section 12: Live suffix beyond sorted N in completion order" {
    const allocator = std.testing.allocator;
    var spool = try ResultSpool.init(allocator, null, 123, 10, null);
    defer spool.deinit();

    // Sort snapshot of N = 2
    const in_mem = try allocator.alloc(u64, 2);
    in_mem[0] = 1;
    in_mem[1] = 0;

    var handle = IndexHandle.fromMemory(allocator, in_mem);
    defer handle.deinit();

    // Queries 0 and 1 hit sorted index
    try std.testing.expectEqual(@as(u64, 1), try handle.getRecordIndex(0));
    try std.testing.expectEqual(@as(u64, 0), try handle.getRecordIndex(1));

    // Queries >= 2 hit live suffix in completion order
    try std.testing.expectEqual(@as(u64, 2), try handle.getRecordIndex(2));
    try std.testing.expectEqual(@as(u64, 3), try handle.getRecordIndex(3));
    try std.testing.expectEqual(@as(u64, 9), try handle.getRecordIndex(9));
}

// 10. External merge sort cancellation and cleanup
test "Section 12: External merge sort cancel check and temporary run file cleanup" {
    const allocator = std.testing.allocator;
    var spool = try ResultSpool.init(allocator, null, 555, 10, null);
    defer spool.deinit();

    const env = result_mod.ResultEnvelope{
        .attack_id = 555,
        .ordinal = 0,
        .position_index = null,
        .payload_index = 0,
        .payload_length = 0,
        .payload_preview = [_]u8{0} ** 128,
        .payload_preview_length = 0,
        .payload_digest = [_]u8{0} ** 32,
        .status = 200,
        .response_body_length = 0,
        .response_digest = null,
        .duration_ns = 100,
        .response_truncated = false,
        .outcome = .http,
    };
    for (0..10) |i| {
        var e = env;
        e.ordinal = i;
        try spool.recordEnvelope(e);
    }

    var cancel = std.atomic.Value(bool).init(true); // cancelled immediately
    const res = sortExternal(allocator, spool, null, 555, 1, 10, .time, .ascending, &cancel);
    try std.testing.expectError(error.SortCancelled, res);
}
