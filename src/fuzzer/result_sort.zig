const std = @import("std");
const result_mod = @import("result.zig");
const result_spool_mod = @import("result_spool.zig");

pub const AttackId = result_mod.AttackId;
pub const ResultError = result_mod.ResultError;
pub const DiffKind = result_mod.DiffKind;
pub const Record = result_mod.Record;
pub const ResultSpool = result_spool_mod.ResultSpool;

pub const SortKey = enum {
    number,
    payload,
    position,
    status,
    length,
    time,
    diff,
};

pub const SortDirection = enum {
    ascending,
    descending,
};

pub const SortRequest = struct {
    attack_id: AttackId,
    view_generation: u64,
    sort_key: SortKey,
    sort_direction: SortDirection,
};

pub const SortProgress = struct {
    attack_id: AttackId,
    view_generation: u64,
    processed: u64,
    total: u64,
};

pub const SortGeneration = struct {
    attack_id: AttackId,
    view_generation: u64,
    sorted_count: u64,
};

pub const IndexHandle = struct {
    pub const Kind = enum { none, memory, file };

    kind: Kind,
    count: u64,
    memory_indices: ?[]u64 = null,
    file: ?std.fs.File = null,
    file_path: ?[]u8 = null,
    allocator: std.mem.Allocator,

    pub fn none(allocator: std.mem.Allocator) IndexHandle {
        return .{
            .kind = .none,
            .count = 0,
            .memory_indices = null,
            .file = null,
            .file_path = null,
            .allocator = allocator,
        };
    }

    pub fn fromMemory(allocator: std.mem.Allocator, indices: []u64) IndexHandle {
        return .{
            .kind = .memory,
            .count = indices.len,
            .memory_indices = indices,
            .file = null,
            .file_path = null,
            .allocator = allocator,
        };
    }

    pub fn fromFile(allocator: std.mem.Allocator, file: std.fs.File, path: []u8, count: u64) IndexHandle {
        return .{
            .kind = .file,
            .count = count,
            .memory_indices = null,
            .file = file,
            .file_path = path,
            .allocator = allocator,
        };
    }

    pub fn getRecordIndex(self: *const IndexHandle, row: u64) ResultError!u64 {
        if (row >= self.count) {
            // Live suffix committed after N appear in completion order
            return row;
        }
        switch (self.kind) {
            .none => return row,
            .memory => return self.memory_indices.?[@intCast(row)],
            .file => {
                const f = self.file.?;
                var idx: u64 = undefined;
                var bytes_read: usize = 0;
                const offset = row * 8;
                while (bytes_read < 8) {
                    const n = std.posix.pread(f.handle, std.mem.asBytes(&idx)[bytes_read..], offset + bytes_read) catch |err| switch (err) {
                        error.InputOutput => return error.InputOutput,
                        else => return error.Unexpected,
                    };
                    if (n == 0) return error.ResultSpoolCorrupt;
                    bytes_read += n;
                }
                return idx;
            },
        }
    }

    pub fn deinit(self: *IndexHandle) void {
        switch (self.kind) {
            .none => {},
            .memory => {
                if (self.memory_indices) |m| {
                    self.allocator.free(m);
                    self.memory_indices = null;
                }
            },
            .file => {
                if (self.file) |f| {
                    f.close();
                    self.file = null;
                }
                if (self.file_path) |p| {
                    std.fs.deleteFileAbsolute(p) catch {};
                    self.allocator.free(p);
                    self.file_path = null;
                }
            },
        }
    }
};

// Extracted payload key
pub const PayloadKey = struct {
    preview: [128]u8,
    preview_len: u8,
    payload_length: u32,
    payload_digest: [32]u8,
};

pub const SortEntry = struct {
    record_index: u64,
    ordinal: u64,
    key_number: u64 = 0,
    key_payload: PayloadKey = undefined,
    key_position: ?u8 = null,
    key_status: ?u16 = null,
    key_length: ?u64 = null,
    key_time: u64 = 0,
    key_diff: DiffKind = .identical,

    pub fn fromRecord(rec: Record, record_index: u64) SortEntry {
        return .{
            .record_index = record_index,
            .ordinal = rec.ordinal,
            .key_number = rec.ordinal,
            .key_payload = .{
                .preview = rec.payload_preview,
                .preview_len = rec.payload_preview_length,
                .payload_length = rec.payload_length,
                .payload_digest = rec.payload_digest,
            },
            .key_position = rec.position_index,
            .key_status = rec.status,
            .key_length = rec.response_body_length,
            .key_time = rec.duration_ns,
            .key_diff = rec.diff_kind,
        };
    }
};

pub const SortContext = struct {
    sort_key: SortKey,
    direction: SortDirection,

    pub fn lessThan(self: SortContext, a: SortEntry, b: SortEntry) bool {
        var order: std.math.Order = .eq;

        switch (self.sort_key) {
            .number => {
                order = std.math.order(a.key_number, b.key_number);
            },
            .position => {
                if (a.key_position) |pos_a| {
                    if (b.key_position) |pos_b| {
                        order = std.math.order(pos_a, pos_b);
                    } else {
                        order = .lt;
                    }
                } else {
                    if (b.key_position != null) {
                        order = .gt;
                    } else {
                        order = .eq;
                    }
                }
            },
            .status => {
                if (a.key_status) |st_a| {
                    if (b.key_status) |st_b| {
                        order = std.math.order(st_a, st_b);
                    } else {
                        order = .lt;
                    }
                } else {
                    if (b.key_status != null) {
                        order = .gt;
                    } else {
                        order = .eq;
                    }
                }
            },
            .length => {
                if (a.key_length) |len_a| {
                    if (b.key_length) |len_b| {
                        order = std.math.order(len_a, len_b);
                    } else {
                        order = .lt;
                    }
                } else {
                    if (b.key_length != null) {
                        order = .gt;
                    } else {
                        order = .eq;
                    }
                }
            },
            .time => {
                order = std.math.order(a.key_time, b.key_time);
            },
            .diff => {
                order = std.math.order(@intFromEnum(a.key_diff), @intFromEnum(b.key_diff));
            },
            .payload => {
                const min_l = @min(a.key_payload.preview_len, b.key_payload.preview_len);
                order = std.mem.order(u8, a.key_payload.preview[0..min_l], b.key_payload.preview[0..min_l]);
                if (order == .eq) {
                    order = std.math.order(a.key_payload.preview_len, b.key_payload.preview_len);
                    if (order == .eq) {
                        order = std.math.order(a.key_payload.payload_length, b.key_payload.payload_length);
                        if (order == .eq) {
                            order = std.mem.order(u8, &a.key_payload.payload_digest, &b.key_payload.payload_digest);
                        }
                    }
                }
            },
        }

        if (self.direction == .descending) {
            order = order.invert();
        }

        if (order == .eq) {
            // Ordinal ascending as final tie-breaker
            order = std.math.order(a.ordinal, b.ordinal);
        }

        return order == .lt;
    }
};

pub fn sortInMemory(
    allocator: std.mem.Allocator,
    spool: *const ResultSpool,
    count: u64,
    key: SortKey,
    direction: SortDirection,
    cancel_signal: ?*const std.atomic.Value(bool),
) ResultError!IndexHandle {
    const entries = try allocator.alloc(SortEntry, @intCast(count));
    errdefer allocator.free(entries);

    var i: u64 = 0;
    while (i < count) : (i += 1) {
        if (i % 4096 == 0 and cancel_signal != null) {
            if (cancel_signal.?.load(.acquire)) return error.SortCancelled;
        }
        const rec = try spool.readRecord(i);
        entries[@intCast(i)] = SortEntry.fromRecord(rec, i);
    }

    const ctx = SortContext{ .sort_key = key, .direction = direction };
    std.sort.block(SortEntry, entries, ctx, SortContext.lessThan);

    const indices = try allocator.alloc(u64, @intCast(count));
    errdefer allocator.free(indices);

    for (entries, 0..) |entry, idx| {
        indices[idx] = entry.record_index;
    }
    allocator.free(entries);

    return IndexHandle.fromMemory(allocator, indices);
}

const MEMORY_BUDGET: usize = 32 * 1024 * 1024; // Exactly 32 MiB

pub fn sortExternal(
    allocator: std.mem.Allocator,
    spool: *const ResultSpool,
    dir_path: ?[]const u8,
    attack_id: AttackId,
    view_generation: u64,
    count: u64,
    key: SortKey,
    direction: SortDirection,
    cancel_signal: ?*const std.atomic.Value(bool),
) ResultError!IndexHandle {
    const base_dir = dir_path orelse ((@import("../platform.zig").getenv("TMPDIR") orelse @import("../platform.zig").tmpDirFallback()));
    const pid = @import("../platform.zig").pid();

    const max_chunk_records = @max(@as(usize, 1), MEMORY_BUDGET / @sizeOf(SortEntry));
    const chunk_size = @min(@as(usize, @intCast(count)), max_chunk_records);

    var run_paths = std.ArrayList([]u8).init(allocator);
    defer {
        for (run_paths.items) |p| {
            std.fs.deleteFileAbsolute(p) catch {};
            allocator.free(p);
        }
        run_paths.deinit();
    }

    var run_idx: usize = 0;
    var processed: u64 = 0;

    while (processed < count) {
        if (cancel_signal) |cs| {
            if (cs.load(.acquire)) return error.SortCancelled;
        }

        const this_chunk_count = @min(@as(u64, chunk_size), count - processed);
        const entries = try allocator.alloc(SortEntry, @intCast(this_chunk_count));
        defer allocator.free(entries);

        var j: u64 = 0;
        while (j < this_chunk_count) : (j += 1) {
            const rec_idx = processed + j;
            if (rec_idx % 4096 == 0 and cancel_signal != null) {
                if (cancel_signal.?.load(.acquire)) return error.SortCancelled;
            }
            const rec = try spool.readRecord(rec_idx);
            entries[@intCast(j)] = SortEntry.fromRecord(rec, rec_idx);
        }

        const ctx = SortContext{ .sort_key = key, .direction = direction };
        std.sort.block(SortEntry, entries, ctx, SortContext.lessThan);

        const run_path = try std.fmt.allocPrint(
            allocator,
            "{s}/charon-fuzzer-{d}-run-{d}-{d}.tmp",
            .{ base_dir, pid, attack_id, run_idx },
        );
        errdefer allocator.free(run_path);

        const run_fd = std.posix.open(
            run_path,
            .{ .ACCMODE = .RDWR, .CREAT = true, .EXCL = true, .NOFOLLOW = true, .CLOEXEC = true },
            0o600,
        ) catch |err| switch (err) {
            error.PathAlreadyExists => return error.PathAlreadyExists,
            error.AccessDenied => return error.AccessDenied,
            else => return error.Unexpected,
        };
        const run_file = std.fs.File{ .handle = run_fd };
        defer run_file.close();

        // Write u64 indices to run file
        var write_buf: [4096]u64 = undefined;
        var buf_count: usize = 0;

        for (entries) |entry| {
            write_buf[buf_count] = entry.record_index;
            buf_count += 1;
            if (buf_count == write_buf.len) {
                try writeRunBuffer(run_file, &write_buf);
                buf_count = 0;
            }
        }
        if (buf_count > 0) {
            try writeRunBuffer(run_file, write_buf[0..buf_count]);
        }

        try run_paths.append(run_path);
        processed += this_chunk_count;
        run_idx += 1;
    }

    // Now merge runs with a min-heap
    const final_path = try std.fmt.allocPrint(
        allocator,
        "{s}/charon-fuzzer-{d}-{d}-{d}.idx",
        .{ base_dir, pid, attack_id, view_generation },
    );
    errdefer allocator.free(final_path);

    const final_fd = std.posix.open(
        final_path,
        .{ .ACCMODE = .RDWR, .CREAT = true, .EXCL = true, .NOFOLLOW = true, .CLOEXEC = true },
        0o600,
    ) catch |err| switch (err) {
        error.PathAlreadyExists => return error.PathAlreadyExists,
        error.AccessDenied => return error.AccessDenied,
        else => return error.Unexpected,
    };
    const final_file = std.fs.File{ .handle = final_fd };
    errdefer {
        final_file.close();
        std.fs.deleteFileAbsolute(final_path) catch {};
    }

    const num_runs = run_paths.items.len;
    if (num_runs == 1) {
        // Fast path: single run, copy directly or rename
        // Copy entries from run file to final file
        const r_file = try std.fs.openFileAbsolute(run_paths.items[0], .{});
        defer r_file.close();

        var buf: [32 * 1024]u8 = undefined;
        while (true) {
            const n = try r_file.read(&buf);
            if (n == 0) break;
            try final_file.writeAll(buf[0..n]);
        }
        std.posix.fsync(final_file.handle) catch |err| switch (err) {
            error.DiskQuota => return error.DiskQuota,
            error.NoSpaceLeft => return error.NoSpaceLeft,
            error.InputOutput => return error.InputOutput,
            else => return error.Unexpected,
        };
        return IndexHandle.fromFile(allocator, final_file, final_path, count);
    }

    // Multi-run merge
    var run_readers = try allocator.alloc(RunReader, num_runs);
    defer allocator.free(run_readers);

    for (run_paths.items, 0..) |p, idx| {
        const f = try std.fs.openFileAbsolute(p, .{});
        const end_pos = f.getEndPos() catch return error.Unexpected;
        run_readers[idx] = RunReader{
            .file = f,
            .spool = spool,
            .remaining = end_pos / 8,
        };
        _ = try run_readers[idx].advance();
    }
    defer {
        for (run_readers) |*rr| {
            rr.file.close();
        }
    }

    // Heap of run indices
    var heap = try allocator.alloc(usize, num_runs);
    defer allocator.free(heap);
    for (0..num_runs) |idx| {
        heap[idx] = idx;
    }
    var heap_len = num_runs;

    const ctx = SortContext{ .sort_key = key, .direction = direction };

    // Build initial heap
    var h_i: usize = heap_len / 2;
    while (h_i > 0) {
        h_i -= 1;
        siftDown(heap[0..heap_len], h_i, run_readers, ctx);
    }

    var out_buf: [4096]u64 = undefined;
    var out_count: usize = 0;
    var total_merged: u64 = 0;

    while (heap_len > 0) {
        if (total_merged % 4096 == 0 and cancel_signal != null) {
            if (cancel_signal.?.load(.acquire)) return error.SortCancelled;
        }

        const best_run = heap[0];
        out_buf[out_count] = run_readers[best_run].current_entry.record_index;
        out_count += 1;
        total_merged += 1;

        if (out_count == out_buf.len) {
            try writeRunBuffer(final_file, &out_buf);
            out_count = 0;
        }

        const has_more = try run_readers[best_run].advance();
        if (has_more) {
            siftDown(heap[0..heap_len], 0, run_readers, ctx);
        } else {
            heap[0] = heap[heap_len - 1];
            heap_len -= 1;
            if (heap_len > 0) {
                siftDown(heap[0..heap_len], 0, run_readers, ctx);
            }
        }
    }

    if (out_count > 0) {
        try writeRunBuffer(final_file, out_buf[0..out_count]);
    }

    std.posix.fsync(final_file.handle) catch |err| switch (err) {
        error.DiskQuota => return error.DiskQuota,
        error.NoSpaceLeft => return error.NoSpaceLeft,
        error.InputOutput => return error.InputOutput,
        else => return error.Unexpected,
    };

    return IndexHandle.fromFile(allocator, final_file, final_path, count);
}

fn writeRunBuffer(file: std.fs.File, items: []const u64) ResultError!void {
    const bytes = std.mem.sliceAsBytes(items);
    var written: usize = 0;
    while (written < bytes.len) {
        const n = file.write(bytes[written..]) catch |err| return err;
        if (n == 0) return error.NoSpaceLeft;
        written += n;
    }
}

const RunReader = struct {
    file: std.fs.File,
    spool: *const ResultSpool,
    buf: [512]u64 = undefined,
    buf_pos: usize = 0,
    buf_len: usize = 0,
    remaining: u64,
    current_entry: SortEntry = undefined,

    pub fn advance(self: *RunReader) ResultError!bool {
        if (self.buf_pos >= self.buf_len) {
            if (self.remaining == 0) return false;
            const to_read = @min(@as(usize, 512), @as(usize, @intCast(self.remaining)));
            const byte_slice = std.mem.sliceAsBytes(self.buf[0..to_read]);
            var read_bytes: usize = 0;
            while (read_bytes < byte_slice.len) {
                const n = try self.file.read(byte_slice[read_bytes..]);
                if (n == 0) return error.ResultSpoolCorrupt;
                read_bytes += n;
            }
            self.buf_len = to_read;
            self.buf_pos = 0;
            self.remaining -= to_read;
        }

        const rec_idx = self.buf[self.buf_pos];
        self.buf_pos += 1;

        const rec = try self.spool.readRecord(rec_idx);
        self.current_entry = SortEntry.fromRecord(rec, rec_idx);
        return true;
    }
};

fn siftDown(heap: []usize, start: usize, readers: []const RunReader, ctx: SortContext) void {
    var cur = start;
    while (true) {
        const left = 2 * cur + 1;
        const right = 2 * cur + 2;
        var smallest = cur;

        if (left < heap.len and ctx.lessThan(readers[heap[left]].current_entry, readers[heap[smallest]].current_entry)) {
            smallest = left;
        }
        if (right < heap.len and ctx.lessThan(readers[heap[right]].current_entry, readers[heap[smallest]].current_entry)) {
            smallest = right;
        }

        if (smallest != cur) {
            std.mem.swap(usize, &heap[cur], &heap[smallest]);
            cur = smallest;
        } else {
            break;
        }
    }
}

pub fn sortRecords(
    allocator: std.mem.Allocator,
    spool: *const ResultSpool,
    dir_path: ?[]const u8,
    attack_id: AttackId,
    view_generation: u64,
    count: u64,
    key: SortKey,
    direction: SortDirection,
    cancel_signal: ?*const std.atomic.Value(bool),
) ResultError!IndexHandle {
    if (count == 0) {
        return IndexHandle.none(allocator);
    }
    if (count <= 250_000) {
        return try sortInMemory(allocator, spool, count, key, direction, cancel_signal);
    } else {
        return try sortExternal(allocator, spool, dir_path, attack_id, view_generation, count, key, direction, cancel_signal);
    }
}

test "In-memory sort by status ascending with nulls and ties" {
    const allocator = std.testing.allocator;
    const attack_id: AttackId = 101;
    var spool = try ResultSpool.init(allocator, null, attack_id, 5, null);
    defer spool.deinit();

    // Envelope 0: status 404
    try spool.recordEnvelope(.{
        .attack_id = attack_id,
        .ordinal = 0,
        .position_index = null,
        .payload_index = 0,
        .payload_length = 1,
        .payload_preview = [_]u8{0} ** 128,
        .payload_preview_length = 1,
        .payload_digest = [_]u8{0} ** 32,
        .status = 404,
        .response_body_length = 50,
        .response_digest = [_]u8{0} ** 32,
        .duration_ns = 100,
        .response_truncated = false,
        .outcome = .http,
    });

    // Envelope 1: status 200
    try spool.recordEnvelope(.{
        .attack_id = attack_id,
        .ordinal = 1,
        .position_index = null,
        .payload_index = 1,
        .payload_length = 1,
        .payload_preview = [_]u8{0} ** 128,
        .payload_preview_length = 1,
        .payload_digest = [_]u8{0} ** 32,
        .status = 200,
        .response_body_length = 100,
        .response_digest = [_]u8{0} ** 32,
        .duration_ns = 200,
        .response_truncated = false,
        .outcome = .http,
    });

    // Envelope 2: error (status null)
    try spool.recordEnvelope(.{
        .attack_id = attack_id,
        .ordinal = 2,
        .position_index = null,
        .payload_index = 2,
        .payload_length = 1,
        .payload_preview = [_]u8{0} ** 128,
        .payload_preview_length = 1,
        .payload_digest = [_]u8{0} ** 32,
        .status = null,
        .response_body_length = null,
        .response_digest = null,
        .duration_ns = 50,
        .response_truncated = false,
        .outcome = .{ .transport_error = .connect },
    });

    // Envelope 3: status 200 (tie with envelope 1)
    try spool.recordEnvelope(.{
        .attack_id = attack_id,
        .ordinal = 3,
        .position_index = null,
        .payload_index = 3,
        .payload_length = 1,
        .payload_preview = [_]u8{0} ** 128,
        .payload_preview_length = 1,
        .payload_digest = [_]u8{0} ** 32,
        .status = 200,
        .response_body_length = 200,
        .response_digest = [_]u8{0} ** 32,
        .duration_ns = 150,
        .response_truncated = false,
        .outcome = .http,
    });

    // Envelope 4: live row committed after N=4
    try spool.recordEnvelope(.{
        .attack_id = attack_id,
        .ordinal = 4,
        .position_index = null,
        .payload_index = 4,
        .payload_length = 1,
        .payload_preview = [_]u8{0} ** 128,
        .payload_preview_length = 1,
        .payload_digest = [_]u8{0} ** 32,
        .status = 500,
        .response_body_length = 500,
        .response_digest = [_]u8{0} ** 32,
        .duration_ns = 300,
        .response_truncated = false,
        .outcome = .http,
    });

    // Sort first 4 records by status ascending
    var index = try sortRecords(allocator, spool, null, attack_id, 1, 4, .status, .ascending, null);
    defer index.deinit();

    // Expected order:
    // row 0: record 1 (status 200, ordinal 1)
    // row 1: record 3 (status 200, ordinal 3 tie broken by ordinal asc)
    // row 2: record 0 (status 404, ordinal 0)
    // row 3: record 2 (status null after non-null)
    // row 4: record 4 (live suffix in completion order)
    try std.testing.expectEqual(@as(u64, 1), try index.getRecordIndex(0));
    try std.testing.expectEqual(@as(u64, 3), try index.getRecordIndex(1));
    try std.testing.expectEqual(@as(u64, 0), try index.getRecordIndex(2));
    try std.testing.expectEqual(@as(u64, 2), try index.getRecordIndex(3));
    try std.testing.expectEqual(@as(u64, 4), try index.getRecordIndex(4));
}

test "sortExternal multi-run merge" {
    const allocator = std.testing.allocator;
    const attack_id: AttackId = 202;
    var spool = try ResultSpool.init(allocator, null, attack_id, 10, null);
    defer spool.deinit();

    // Populate 10 records with descending lengths
    for (0..10) |i| {
        try spool.recordEnvelope(.{
            .attack_id = attack_id,
            .ordinal = i,
            .position_index = null,
            .payload_index = i,
            .payload_length = 1,
            .payload_preview = [_]u8{0} ** 128,
            .payload_preview_length = 1,
            .payload_digest = [_]u8{0} ** 32,
            .status = 200,
            .response_body_length = 1000 - i * 50,
            .response_digest = [_]u8{0} ** 32,
            .duration_ns = 100,
            .response_truncated = false,
            .outcome = .http,
        });
    }

    // Call sortExternal directly
    var index = try sortExternal(allocator, spool, null, attack_id, 2, 10, .length, .ascending, null);
    defer index.deinit();

    // In ascending order by length:
    // Smallest length is record 9 (1000 - 450 = 550)
    // Largest length is record 0 (1000)
    try std.testing.expectEqual(@as(u64, 9), try index.getRecordIndex(0));
    try std.testing.expectEqual(@as(u64, 8), try index.getRecordIndex(1));
    try std.testing.expectEqual(@as(u64, 0), try index.getRecordIndex(9));
}
