const std = @import("std");
const result_mod = @import("result.zig");
const result_ring_mod = @import("result_ring.zig");
const extract_mod = @import("extract.zig");

pub const AttackId = result_mod.AttackId;
pub const ResultError = result_mod.ResultError;
pub const ResultEnvelope = result_mod.ResultEnvelope;
pub const Record = result_mod.Record;
pub const DiffKind = result_mod.DiffKind;
pub const classifyDiff = result_mod.classifyDiff;
pub const BaselineHttp = result_ring_mod.BaselineHttp;

pub const EXTRACT_ENTRY_SIZE: usize = 2 + extract_mod.max_extract_bytes;

pub const SpoolHeader = struct {
    pub const MAGIC = "CHARONR1";
    pub const HEADER_SIZE: u32 = 4096;
    pub const RECORD_SIZE: u32 = 256;

    magic: [8]u8 = MAGIC.*,
    header_size: u32 = HEADER_SIZE,
    record_size: u32 = RECORD_SIZE,
    attack_id: AttackId,
    planned_count: u64,
    baseline_present: bool,
    baseline_http: ?BaselineHttp,

    pub fn encode(self: SpoolHeader, out: *[HEADER_SIZE]u8) void {
        @memset(out, 0);
        @memcpy(out[0..8], &self.magic);
        std.mem.writeInt(u32, out[8..12], self.header_size, .little);
        std.mem.writeInt(u32, out[12..16], self.record_size, .little);
        std.mem.writeInt(u64, out[16..24], self.attack_id, .little);
        std.mem.writeInt(u64, out[24..32], self.planned_count, .little);

        if (self.baseline_present and self.baseline_http != null) {
            const b = self.baseline_http.?;
            out[32] = 1;
            std.mem.writeInt(u16, out[33..35], b.status, .little);
            @memset(out[35..40], 0);
            std.mem.writeInt(u64, out[40..48], b.body_length, .little);
            std.mem.writeInt(u64, out[48..56], b.duration_ns, .little);
            @memcpy(out[56..88], &b.body_digest);
        } else {
            out[32] = 0;
            @memset(out[33..88], 0);
        }
        @memset(out[88..HEADER_SIZE], 0);
    }

    pub fn decode(bytes: *const [HEADER_SIZE]u8) ResultError!SpoolHeader {
        if (!std.mem.eql(u8, bytes[0..8], MAGIC)) {
            return error.ResultSpoolCorrupt;
        }
        const hdr_size = std.mem.readInt(u32, bytes[8..12], .little);
        const rec_size = std.mem.readInt(u32, bytes[12..16], .little);
        if (hdr_size != HEADER_SIZE or rec_size != RECORD_SIZE) {
            return error.ResultSpoolCorrupt;
        }

        const attack_id = std.mem.readInt(u64, bytes[16..24], .little);
        const planned_count = std.mem.readInt(u64, bytes[24..32], .little);
        const has_base = (bytes[32] == 1);

        var base: ?BaselineHttp = null;
        if (has_base) {
            const status = std.mem.readInt(u16, bytes[33..35], .little);
            const body_len = std.mem.readInt(u64, bytes[40..48], .little);
            const dur = std.mem.readInt(u64, bytes[48..56], .little);
            var dig: [32]u8 = undefined;
            @memcpy(&dig, bytes[56..88]);
            base = BaselineHttp{
                .status = status,
                .body_length = body_len,
                .duration_ns = dur,
                .body_digest = dig,
            };
        }

        // Verify reserved bytes 88..4096 are all zero
        for (bytes[88..HEADER_SIZE]) |b| {
            if (b != 0) return error.ResultSpoolCorrupt;
        }

        return SpoolHeader{
            .attack_id = attack_id,
            .planned_count = planned_count,
            .baseline_present = has_base,
            .baseline_http = base,
        };
    }
};

pub const ResultSpool = struct {
    allocator: std.mem.Allocator,
    attack_id: AttackId,
    planned_count: u64,
    baseline_http: ?BaselineHttp,
    file_path: []u8,
    file: std.fs.File,
    /// Spec 402: parallel fixed-slot extract ledger, keyed by committed
    /// record index (same ordering as the 256-byte main record file).
    extract_path: []u8,
    extract_file: std.fs.File,
    bitmap: []u8,
    capture_envelopes: bool = false,
    envelopes: std.ArrayList(ResultEnvelope),
    records_committed: u64 = 0,

    pub fn init(
        allocator: std.mem.Allocator,
        dir_path: ?[]const u8,
        attack_id: AttackId,
        planned_count: u64,
        baseline_http: ?BaselineHttp,
    ) ResultError!*ResultSpool {
        return initFull(allocator, dir_path, attack_id, planned_count, baseline_http, false);
    }

    pub fn initFull(
        allocator: std.mem.Allocator,
        dir_path: ?[]const u8,
        attack_id: AttackId,
        planned_count: u64,
        baseline_http: ?BaselineHttp,
        capture_envelopes: bool,
    ) ResultError!*ResultSpool {
        const base_dir = dir_path orelse ((@import("../platform.zig").getenv("TMPDIR") orelse @import("../platform.zig").tmpDirFallback()));
        const pid = @import("../platform.zig").pid();

        const path = std.fmt.allocPrint(
            allocator,
            "{s}/charon-fuzzer-{d}-{d}.results.tmp",
            .{ base_dir, pid, attack_id },
        ) catch return error.OutOfMemory;
        errdefer allocator.free(path);

        // Open 0600 regular file, rejecting symlinks and collisions
        // Flags: RDWR | CREAT | EXCL | NOFOLLOW | CLOEXEC
        const flags = std.posix.O{
            .ACCMODE = .RDWR,
            .CREAT = true,
            .EXCL = true,
            .NOFOLLOW = true,
            .CLOEXEC = true,
        };
        const fd = std.posix.open(path, flags, 0o600) catch |err| switch (err) {
            error.PathAlreadyExists => return error.PathAlreadyExists,
            error.SymLinkLoop => return error.ResultSpoolCorrupt,
            error.AccessDenied => return error.AccessDenied,
            error.ProcessFdQuotaExceeded => return error.ProcessFdQuotaExceeded,
            error.SystemFdQuotaExceeded => return error.SystemFdQuotaExceeded,
            else => return error.Unexpected,
        };
        errdefer {
            std.posix.close(fd);
            std.fs.deleteFileAbsolute(path) catch {};
        }

        const file = std.fs.File{ .handle = fd };

        // Preallocate duplicate bitmap
        const bitmap_bytes = if (planned_count == 0) 1 else (planned_count + 7) / 8;
        const bitmap = allocator.alloc(u8, bitmap_bytes) catch return error.OutOfMemory;
        errdefer allocator.free(bitmap);
        @memset(bitmap, 0);

        // Write header
        const header = SpoolHeader{
            .attack_id = attack_id,
            .planned_count = planned_count,
            .baseline_present = (baseline_http != null),
            .baseline_http = baseline_http,
        };
        var hdr_buf: [SpoolHeader.HEADER_SIZE]u8 = undefined;
        header.encode(&hdr_buf);

        var written: usize = 0;
        while (written < SpoolHeader.HEADER_SIZE) {
            const n = file.write(hdr_buf[written..]) catch |err| return err;
            if (n == 0) return error.NoSpaceLeft;
            written += n;
        }

        // Spec 402: parallel fixed-slot extract ledger. Created with the
        // same 0600/exclusive/no-follow rules and unlinked on deinit.
        const extract_path = std.fmt.allocPrint(
            allocator,
            "{s}/charon-fuzzer-{d}-{d}.extracts.tmp",
            .{ base_dir, pid, attack_id },
        ) catch return error.OutOfMemory;
        errdefer allocator.free(extract_path);
        const extract_fd = std.posix.open(extract_path, flags, 0o600) catch |err| switch (err) {
            error.PathAlreadyExists => return error.PathAlreadyExists,
            error.SymLinkLoop => return error.ResultSpoolCorrupt,
            error.AccessDenied => return error.AccessDenied,
            error.ProcessFdQuotaExceeded => return error.ProcessFdQuotaExceeded,
            error.SystemFdQuotaExceeded => return error.SystemFdQuotaExceeded,
            else => return error.Unexpected,
        };
        errdefer {
            std.posix.close(extract_fd);
            std.fs.deleteFileAbsolute(extract_path) catch {};
        }
        const extract_file = std.fs.File{ .handle = extract_fd };

        const spool = allocator.create(ResultSpool) catch return error.OutOfMemory;
        spool.* = .{
            .allocator = allocator,
            .attack_id = attack_id,
            .planned_count = planned_count,
            .baseline_http = baseline_http,
            .file_path = path,
            .file = file,
            .extract_path = extract_path,
            .extract_file = extract_file,
            .bitmap = bitmap,
            .capture_envelopes = capture_envelopes,
            .envelopes = std.ArrayList(ResultEnvelope).init(allocator),
            .records_committed = 0,
        };
        return spool;
    }

    pub fn setBaseline(self: *ResultSpool, baseline: BaselineHttp) ResultError!void {
        self.baseline_http = baseline;
        const header = SpoolHeader{
            .attack_id = self.attack_id,
            .planned_count = self.planned_count,
            .baseline_present = true,
            .baseline_http = baseline,
        };
        var hdr_buf: [SpoolHeader.HEADER_SIZE]u8 = undefined;
        header.encode(&hdr_buf);

        // Positionally update header at offset 0
        var written: usize = 0;
        while (written < SpoolHeader.HEADER_SIZE) {
            const n = std.posix.pwrite(self.file.handle, hdr_buf[written..], written) catch |err| switch (err) {
                error.DiskQuota => return error.DiskQuota,
                error.NoSpaceLeft => return error.NoSpaceLeft,
                error.InputOutput => return error.InputOutput,
                else => return error.Unexpected,
            };
            if (n == 0) return error.NoSpaceLeft;
            written += n;
        }
    }

    pub fn recordEnvelope(self: *ResultSpool, env: ResultEnvelope) ResultError!void {
        if (env.attack_id != self.attack_id) {
            return error.WrongAttack;
        }
        if (env.ordinal >= self.planned_count) {
            return error.InvalidRecord;
        }

        const byte_idx = env.ordinal / 8;
        const bit_mask = @as(u8, 1) << @intCast(env.ordinal % 8);

        if ((self.bitmap[byte_idx] & bit_mask) != 0) {
            return error.DuplicateOrdinal;
        }

        const diff_kind = classifyDiff(
            self.baseline_http,
            env.outcome,
            env.status,
            env.response_body_length,
            env.response_digest,
        );

        const rec = Record{
            .attack_id = env.attack_id,
            .ordinal = env.ordinal,
            .payload_index = env.payload_index,
            .response_body_length = env.response_body_length,
            .duration_ns = env.duration_ns,
            .payload_length = env.payload_length,
            .status = env.status,
            .position_index = env.position_index,
            .payload_preview_length = env.payload_preview_length,
            .outcome = env.outcome,
            .response_truncated = env.response_truncated,
            .diff_kind = diff_kind,
            .payload_digest = env.payload_digest,
            .response_digest = env.response_digest,
            .payload_preview = env.payload_preview,
        };

        var buf: [Record.SIZE]u8 = undefined;
        rec.encode(&buf);

        const file_offset = SpoolHeader.HEADER_SIZE + self.records_committed * Record.SIZE;
        var written: usize = 0;
        while (written < Record.SIZE) {
            const n = std.posix.pwrite(self.file.handle, buf[written..], file_offset + written) catch |err| switch (err) {
                error.DiskQuota => return error.DiskQuota,
                error.NoSpaceLeft => return error.NoSpaceLeft,
                error.InputOutput => return error.InputOutput,
                else => return error.Unexpected,
            };
            if (n == 0) return error.NoSpaceLeft;
            written += n;
        }

        // Spec 402: append the fixed-slot extract entry at the same
        // committed index; main record layout stays exactly 256 bytes.
        var ex_buf: [EXTRACT_ENTRY_SIZE]u8 = [_]u8{0} ** EXTRACT_ENTRY_SIZE;
        if (env.extract_present) {
            ex_buf[0] = 1;
            const ex_len: usize = @min(@as(usize, env.extract_length), extract_mod.max_extract_bytes);
            ex_buf[1] = @intCast(ex_len);
            if (ex_len > 0) @memcpy(ex_buf[2 .. 2 + ex_len], env.extract[0..ex_len]);
        }
        const ex_offset = self.records_committed * EXTRACT_ENTRY_SIZE;
        var ex_written: usize = 0;
        while (ex_written < EXTRACT_ENTRY_SIZE) {
            const n = std.posix.pwrite(self.extract_file.handle, ex_buf[ex_written..], ex_offset + ex_written) catch |err| switch (err) {
                error.DiskQuota => return error.DiskQuota,
                error.NoSpaceLeft => return error.NoSpaceLeft,
                error.InputOutput => return error.InputOutput,
                else => return error.Unexpected,
            };
            if (n == 0) return error.NoSpaceLeft;
            ex_written += n;
        }

        self.bitmap[byte_idx] |= bit_mask;
        self.records_committed += 1;

        if (self.capture_envelopes) {
            self.envelopes.append(env) catch return error.OutOfMemory;
        }

        if (self.records_committed % 4096 == 0) {
            try self.sync();
        }
    }

    pub fn isCommitted(self: *const ResultSpool, ordinal: u64) bool {
        if (ordinal >= self.planned_count) return false;
        const byte_idx = ordinal / 8;
        const bit_mask = @as(u8, 1) << @intCast(ordinal % 8);
        return (self.bitmap[byte_idx] & bit_mask) != 0;
    }

    pub fn sync(self: *ResultSpool) ResultError!void {
        std.posix.fsync(self.file.handle) catch |err| switch (err) {
            error.DiskQuota => return error.DiskQuota,
            error.NoSpaceLeft => return error.NoSpaceLeft,
            error.InputOutput => return error.InputOutput,
            else => return error.Unexpected,
        };
        std.posix.fsync(self.extract_file.handle) catch |err| switch (err) {
            error.DiskQuota => return error.DiskQuota,
            error.NoSpaceLeft => return error.NoSpaceLeft,
            error.InputOutput => return error.InputOutput,
            else => return error.Unexpected,
        };
    }

    pub fn readRecord(self: *const ResultSpool, record_index: u64) ResultError!Record {
        if (record_index >= self.records_committed) {
            return error.InvalidRecord;
        }

        const file_offset = SpoolHeader.HEADER_SIZE + record_index * Record.SIZE;
        var buf: [Record.SIZE]u8 = undefined;
        var bytes_read: usize = 0;
        while (bytes_read < Record.SIZE) {
            const n = std.posix.pread(self.file.handle, buf[bytes_read..], file_offset + bytes_read) catch |err| switch (err) {
                error.InputOutput => return error.InputOutput,
                else => return error.Unexpected,
            };
            if (n == 0) return error.ResultSpoolCorrupt;
            bytes_read += n;
        }

        var rec = try Record.decode(&buf);

        // Spec 402: attach the extract slot. A missing/short extract ledger
        // (e.g. direct record writers such as the scale test) reads as no
        // extract; a partial or invalid entry is corruption.
        const ex_offset = record_index * EXTRACT_ENTRY_SIZE;
        var ex_buf: [EXTRACT_ENTRY_SIZE]u8 = undefined;
        var ex_read: usize = 0;
        while (ex_read < EXTRACT_ENTRY_SIZE) {
            const n = std.posix.pread(self.extract_file.handle, ex_buf[ex_read..], ex_offset + ex_read) catch |err| switch (err) {
                error.InputOutput => return error.InputOutput,
                else => return error.Unexpected,
            };
            if (n == 0) {
                if (ex_read == 0) return rec;
                return error.ResultSpoolCorrupt;
            }
            ex_read += n;
        }
        if (ex_buf[0] > 1) return error.ResultSpoolCorrupt;
        const ex_len: usize = ex_buf[1];
        if (ex_len > extract_mod.max_extract_bytes) return error.ResultSpoolCorrupt;
        if (ex_buf[0] == 0 and ex_len != 0) return error.ResultSpoolCorrupt;
        rec.extract_present = ex_buf[0] == 1;
        rec.extract_length = @intCast(ex_len);
        if (ex_len > 0) @memcpy(rec.extract[0..ex_len], ex_buf[2 .. 2 + ex_len]);
        return rec;
    }

    pub fn deinit(self: *ResultSpool) void {
        self.file.close();
        std.fs.deleteFileAbsolute(self.file_path) catch {};
        self.extract_file.close();
        std.fs.deleteFileAbsolute(self.extract_path) catch {};
        self.allocator.free(self.extract_path);
        self.allocator.free(self.file_path);
        self.allocator.free(self.bitmap);
        self.envelopes.deinit();
        self.allocator.destroy(self);
    }
};

test "SpoolHeader encode and decode" {
    const hdr = SpoolHeader{
        .attack_id = 99,
        .planned_count = 50_000,
        .baseline_present = true,
        .baseline_http = BaselineHttp{
            .status = 200,
            .body_length = 500,
            .duration_ns = 1_000_000,
            .body_digest = [_]u8{7} ** 32,
        },
    };

    var buf: [SpoolHeader.HEADER_SIZE]u8 = undefined;
    hdr.encode(&buf);

    const decoded = try SpoolHeader.decode(&buf);
    try std.testing.expectEqual(hdr.attack_id, decoded.attack_id);
    try std.testing.expectEqual(hdr.planned_count, decoded.planned_count);
    try std.testing.expectEqual(hdr.baseline_present, decoded.baseline_present);
    try std.testing.expectEqual(hdr.baseline_http.?.status, decoded.baseline_http.?.status);
    try std.testing.expectEqual(hdr.baseline_http.?.body_length, decoded.baseline_http.?.body_length);
    try std.testing.expectEqual(hdr.baseline_http.?.duration_ns, decoded.baseline_http.?.duration_ns);
    try std.testing.expectEqualSlices(u8, &hdr.baseline_http.?.body_digest, &decoded.baseline_http.?.body_digest);
}

test "ResultSpool lifecycle: create, write, read, duplicates, and cleanup" {
    const allocator = std.testing.allocator;
    const attack_id: AttackId = 12345;
    const planned_count: u64 = 10;
    const baseline = BaselineHttp{
        .status = 200,
        .body_length = 100,
        .duration_ns = 500_000,
        .body_digest = [_]u8{0x11} ** 32,
    };

    var spool = try ResultSpool.init(allocator, null, attack_id, planned_count, baseline);
    const spool_path = try allocator.dupe(u8, spool.file_path);
    defer allocator.free(spool_path);

    // Verify file exists
    try std.fs.accessAbsolute(spool_path, .{});

    // Write envelope 0
    const env0 = ResultEnvelope{
        .attack_id = attack_id,
        .ordinal = 0,
        .position_index = 0,
        .payload_index = 0,
        .payload_length = 4,
        .payload_preview = [_]u8{0} ** 128,
        .payload_preview_length = 4,
        .payload_digest = [_]u8{0x22} ** 32,
        .status = 200,
        .response_body_length = 100,
        .response_digest = [_]u8{0x11} ** 32,
        .duration_ns = 1_000_000,
        .response_truncated = false,
        .outcome = .http,
    };
    try spool.recordEnvelope(env0);
    try std.testing.expect(spool.isCommitted(0));
    try std.testing.expect(!spool.isCommitted(1));

    // Duplicate ordinal rejected
    try std.testing.expectError(error.DuplicateOrdinal, spool.recordEnvelope(env0));

    // Wrong attack rejected
    var env_wrong = env0;
    env_wrong.attack_id = 9999;
    env_wrong.ordinal = 1;
    try std.testing.expectError(error.WrongAttack, spool.recordEnvelope(env_wrong));

    // Read record 0 back
    const rec0 = try spool.readRecord(0);
    try std.testing.expectEqual(@as(u64, 0), rec0.ordinal);
    try std.testing.expectEqual(@as(u16, 200), rec0.status.?);
    try std.testing.expectEqual(DiffKind.identical, rec0.diff_kind);

    // Out of bounds read
    try std.testing.expectError(error.InvalidRecord, spool.readRecord(1));

    // Deinit should clean up file
    spool.deinit();

    // Verify file deleted
    const access_res = std.fs.accessAbsolute(spool_path, .{});
    try std.testing.expectError(error.FileNotFound, access_res);
}
