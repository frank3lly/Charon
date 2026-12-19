const std = @import("std");
const plan_mod = @import("plan.zig");
const result_ring_mod = @import("result_ring.zig");
const extract_mod = @import("extract.zig");

pub const AttackId = plan_mod.AttackId;
pub const WorkerErrorCode = plan_mod.WorkerErrorCode;
pub const BaselineHttp = result_ring_mod.BaselineHttp;

pub const ResultError = error{
    ResultSpoolCorrupt,
    ResultSpoolFull,
    DuplicateOrdinal,
    WrongAttack,
    InvalidRecord,
    InvalidPage,
    StaleGeneration,
    SortCancelled,
    SortFailed,
    ChannelFull,
} || std.fs.File.OpenError || std.fs.File.ReadError ||
    std.fs.File.WriteError || std.mem.Allocator.Error;

pub const ResultOutcome = result_ring_mod.ResultOutcome;
pub const ResultEnvelope = result_ring_mod.ResultEnvelope;

pub const DiffKind = enum(u8) {
    transport_error = 0,
    status_changed = 1,
    length_outlier = 2,
    body_changed = 3,
    identical = 4,

    pub fn symbol(self: DiffKind) u8 {
        return switch (self) {
            .transport_error => '!',
            .status_changed => 'S',
            .length_outlier => 'L',
            .body_changed => 'H',
            .identical => '=',
        };
    }
};

pub fn classifyDiff(
    baseline: ?BaselineHttp,
    outcome: ResultOutcome,
    status: ?u16,
    response_body_length: ?u64,
    response_digest: ?[32]u8,
) DiffKind {
    if (outcome != .http) return .transport_error;
    const base = baseline orelse return .identical;

    const res_st = status orelse return .status_changed;
    if (res_st != base.status) return .status_changed;

    const res_len = response_body_length orelse return .length_outlier;
    const base_len = base.body_length;
    const delta = if (res_len >= base_len) res_len - base_len else base_len - res_len;

    const p: u128 = @as(u128, base_len) * 5;
    const ceil_p: u64 = @intCast(if (p == 0) 0 else (p + 99) / 100);
    const threshold: u64 = @max(16, ceil_p);

    if (delta >= threshold) return .length_outlier;

    const res_dig = response_digest orelse return .body_changed;
    if (!std.mem.eql(u8, &res_dig, &base.body_digest)) return .body_changed;

    return .identical;
}

pub const crc64_table: [256]u64 = blk: {
    @setEvalBranchQuota(10000);
    var table: [256]u64 = undefined;
    for (0..256) |i| {
        var entry: u64 = @as(u64, @intCast(i)) << 56;
        for (0..8) |_| {
            if ((entry & 0x8000_0000_0000_0000) != 0) {
                entry = (entry << 1) ^ 0x42F0E1EBA9EA3693;
            } else {
                entry = entry << 1;
            }
        }
        table[i] = entry;
    }
    break :blk table;
};

pub fn crc64Ecma(data: []const u8) u64 {
    var crc: u64 = 0;
    for (data) |byte| {
        const idx = @as(u8, @truncate((crc >> 56) ^ byte));
        crc = crc64_table[idx] ^ (crc << 8);
    }
    return crc;
}

pub const Record = struct {
    attack_id: AttackId,
    ordinal: u64,
    payload_index: u64,
    response_body_length: ?u64,
    duration_ns: u64,
    payload_length: u32,
    status: ?u16,
    position_index: ?u8,
    payload_preview_length: u8,
    outcome: ResultOutcome,
    response_truncated: bool,
    diff_kind: DiffKind,
    payload_digest: [32]u8,
    response_digest: ?[32]u8,
    payload_preview: [128]u8,
    /// Spec 402: extract attached from the parallel fixed-slot extract
    /// ledger by ResultSpool.readRecord (the 256-byte main record layout
    /// and CRC are unchanged).
    extract: [extract_mod.max_extract_bytes]u8 = [_]u8{0} ** extract_mod.max_extract_bytes,
    extract_length: u8 = 0,
    extract_present: bool = false,

    pub const SIZE: usize = 256;

    pub fn encode(self: Record, out: *[SIZE]u8) void {
        @memset(out, 0);

        std.mem.writeInt(u64, out[0..8], self.attack_id, .little);
        std.mem.writeInt(u64, out[8..16], self.ordinal, .little);
        std.mem.writeInt(u64, out[16..24], self.payload_index, .little);
        std.mem.writeInt(u64, out[24..32], self.response_body_length orelse std.math.maxInt(u64), .little);
        std.mem.writeInt(u64, out[32..40], self.duration_ns, .little);
        std.mem.writeInt(u32, out[40..44], self.payload_length, .little);
        std.mem.writeInt(u16, out[44..46], self.status orelse std.math.maxInt(u16), .little);
        out[46] = if (self.position_index) |pos| pos else 255;
        out[47] = self.payload_preview_length;

        switch (self.outcome) {
            .http => {
                out[48] = 0;
                std.mem.writeInt(u16, out[50..52], 0, .little);
            },
            .payload_error => |code| {
                out[48] = 1;
                std.mem.writeInt(u16, out[50..52], @intFromEnum(code), .little);
            },
            .request_error => |code| {
                out[48] = 2;
                std.mem.writeInt(u16, out[50..52], @intFromEnum(code), .little);
            },
            .transport_error => |code| {
                out[48] = 3;
                std.mem.writeInt(u16, out[50..52], @intFromEnum(code), .little);
            },
        }

        out[49] = if (self.response_truncated) 1 else 0;
        out[52] = @intFromEnum(self.diff_kind);
        out[53] = 0;
        out[54] = 0;
        out[55] = 0;

        @memcpy(out[56..88], &self.payload_digest);
        if (self.response_digest) |d| {
            @memcpy(out[88..120], &d);
        } else {
            @memset(out[88..120], 0);
        }

        const prev_len = @min(@as(usize, self.payload_preview_length), 128);
        @memcpy(out[120 .. 120 + prev_len], self.payload_preview[0..prev_len]);
        if (prev_len < 128) {
            @memset(out[120 + prev_len .. 248], 0);
        }

        const crc = crc64Ecma(out[0..248]);
        std.mem.writeInt(u64, out[248..256], crc, .little);
    }

    pub fn decode(bytes: *const [SIZE]u8) ResultError!Record {
        const expected_crc = std.mem.readInt(u64, bytes[248..256], .little);
        const actual_crc = crc64Ecma(bytes[0..248]);
        if (expected_crc != actual_crc) return error.ResultSpoolCorrupt;

        if (bytes[53] != 0 or bytes[54] != 0 or bytes[55] != 0) {
            return error.ResultSpoolCorrupt;
        }

        const attack_id = std.mem.readInt(u64, bytes[0..8], .little);
        const ordinal = std.mem.readInt(u64, bytes[8..16], .little);
        const payload_index = std.mem.readInt(u64, bytes[16..24], .little);
        const raw_body_len = std.mem.readInt(u64, bytes[24..32], .little);
        const duration_ns = std.mem.readInt(u64, bytes[32..40], .little);
        const payload_length = std.mem.readInt(u32, bytes[40..44], .little);
        const raw_status = std.mem.readInt(u16, bytes[44..46], .little);
        const raw_pos = bytes[46];
        const payload_prev_len = bytes[47];
        const outcome_tag = bytes[48];
        const raw_truncated = bytes[49];
        const raw_err_code = std.mem.readInt(u16, bytes[50..52], .little);
        const raw_diff_kind = bytes[52];

        if (raw_truncated > 1) return error.ResultSpoolCorrupt;
        if (raw_diff_kind > 4) return error.ResultSpoolCorrupt;
        if (payload_prev_len > 128) return error.ResultSpoolCorrupt;

        // Verify zero-filling of remainder in payload_preview
        for (bytes[120 + payload_prev_len .. 248]) |b| {
            if (b != 0) return error.ResultSpoolCorrupt;
        }

        const position_index: ?u8 = if (raw_pos == 255) null else raw_pos;
        const diff_kind: DiffKind = @enumFromInt(raw_diff_kind);
        const response_truncated = (raw_truncated == 1);

        var outcome: ResultOutcome = undefined;
        var status: ?u16 = null;
        var response_body_length: ?u64 = null;
        var response_digest: ?[32]u8 = null;

        if (outcome_tag == 0) {
            // HTTP
            if (raw_err_code != 0) return error.ResultSpoolCorrupt;
            if (raw_status == std.math.maxInt(u16)) return error.ResultSpoolCorrupt;
            if (raw_status < 100 or raw_status > 999) return error.ResultSpoolCorrupt;
            if (raw_body_len == std.math.maxInt(u64)) return error.ResultSpoolCorrupt;

            outcome = .http;
            status = raw_status;
            response_body_length = raw_body_len;
            var dig: [32]u8 = undefined;
            @memcpy(&dig, bytes[88..120]);
            response_digest = dig;
        } else if (outcome_tag >= 1 and outcome_tag <= 3) {
            // Non-HTTP
            if (raw_status != std.math.maxInt(u16)) return error.ResultSpoolCorrupt;
            if (raw_body_len != std.math.maxInt(u64)) return error.ResultSpoolCorrupt;

            // Check response digest is all zeros
            for (bytes[88..120]) |b| {
                if (b != 0) return error.ResultSpoolCorrupt;
            }

            const err_code = std.meta.intToEnum(WorkerErrorCode, raw_err_code) catch {
                return error.ResultSpoolCorrupt;
            };

            outcome = switch (outcome_tag) {
                1 => .{ .payload_error = err_code },
                2 => .{ .request_error = err_code },
                3 => .{ .transport_error = err_code },
                else => unreachable,
            };
        } else {
            return error.ResultSpoolCorrupt;
        }

        var payload_digest: [32]u8 = undefined;
        @memcpy(&payload_digest, bytes[56..88]);

        var payload_preview: [128]u8 = [_]u8{0} ** 128;
        @memcpy(payload_preview[0..payload_prev_len], bytes[120 .. 120 + payload_prev_len]);

        return Record{
            .attack_id = attack_id,
            .ordinal = ordinal,
            .payload_index = payload_index,
            .response_body_length = response_body_length,
            .duration_ns = duration_ns,
            .payload_length = payload_length,
            .status = status,
            .position_index = position_index,
            .payload_preview_length = payload_prev_len,
            .outcome = outcome,
            .response_truncated = response_truncated,
            .diff_kind = diff_kind,
            .payload_digest = payload_digest,
            .response_digest = response_digest,
            .payload_preview = payload_preview,
        };
    }
};

const hex_chars = "0123456789ABCDEF";

fn isPrintableUnicode(cp: u21) bool {
    if (cp < 0x20) return false;
    if (cp >= 0x7F and cp <= 0x9F) return false;
    if (cp >= 0xD800 and cp <= 0xDFFF) return false;
    return true;
}

pub fn escapePayloadPreview(
    preview: []const u8,
    payload_length: u32,
    out: *[512]u8,
) usize {
    var out_idx: usize = 0;
    var display_cells: usize = 0;

    // Suffix: "… (+N B)" when payload_length > 128
    var suffix_buf: [32]u8 = undefined;
    var suffix_len: usize = 0;
    var suffix_cells: usize = 0;
    if (payload_length > 128) {
        const extra = payload_length - 128;
        const s = std.fmt.bufPrint(&suffix_buf, "… (+{d} B)", .{extra}) catch "";
        suffix_len = s.len;
        suffix_cells = 1 + 4 + std.fmt.count("{d}", .{extra}) + 3;
    }

    const max_cells: usize = if (256 > suffix_cells) 256 - suffix_cells else 0;

    var i: usize = 0;
    while (i < preview.len) {
        const b = preview[i];

        // Check for printable UTF-8 sequence
        const utf8_len = std.unicode.utf8ByteSequenceLength(b) catch 0;
        if (utf8_len > 0 and i + utf8_len <= preview.len) {
            const seq = preview[i .. i + utf8_len];
            if (std.unicode.utf8ValidateSlice(seq)) {
                if (utf8_len == 1) {
                    // ASCII
                    switch (b) {
                        '\n' => {
                            if (display_cells + 2 > max_cells or out_idx + 2 > 450) break;
                            out[out_idx] = '\\';
                            out[out_idx + 1] = 'n';
                            out_idx += 2;
                            display_cells += 2;
                            i += 1;
                            continue;
                        },
                        '\r' => {
                            if (display_cells + 2 > max_cells or out_idx + 2 > 450) break;
                            out[out_idx] = '\\';
                            out[out_idx + 1] = 'r';
                            out_idx += 2;
                            display_cells += 2;
                            i += 1;
                            continue;
                        },
                        '\t' => {
                            if (display_cells + 2 > max_cells or out_idx + 2 > 450) break;
                            out[out_idx] = '\\';
                            out[out_idx + 1] = 't';
                            out_idx += 2;
                            display_cells += 2;
                            i += 1;
                            continue;
                        },
                        '\\' => {
                            if (display_cells + 2 > max_cells or out_idx + 2 > 450) break;
                            out[out_idx] = '\\';
                            out[out_idx + 1] = '\\';
                            out_idx += 2;
                            display_cells += 2;
                            i += 1;
                            continue;
                        },
                        0x20...0x5B, 0x5D...0x7E => {
                            if (display_cells + 1 > max_cells or out_idx + 1 > 450) break;
                            out[out_idx] = b;
                            out_idx += 1;
                            display_cells += 1;
                            i += 1;
                            continue;
                        },
                        else => {
                            // Control char: \xHH
                            if (display_cells + 4 > max_cells or out_idx + 4 > 450) break;
                            out[out_idx] = '\\';
                            out[out_idx + 1] = 'x';
                            out[out_idx + 2] = hex_chars[b >> 4];
                            out[out_idx + 3] = hex_chars[b & 0x0F];
                            out_idx += 4;
                            display_cells += 4;
                            i += 1;
                            continue;
                        },
                    }
                } else {
                    // Multi-byte UTF-8 sequence
                    const cp = std.unicode.utf8Decode(seq) catch 0;
                    if (isPrintableUnicode(cp)) {
                        const cell_w: usize = 1; // standard monospace terminal cell width
                        if (display_cells + cell_w > max_cells or out_idx + utf8_len > 450) break;
                        @memcpy(out[out_idx .. out_idx + utf8_len], seq);
                        out_idx += utf8_len;
                        display_cells += cell_w;
                        i += utf8_len;
                        continue;
                    }
                }
            }
        }

        // Invalid byte or non-printable: escape as \xHH
        if (display_cells + 4 > max_cells or out_idx + 4 > 450) break;
        out[out_idx] = '\\';
        out[out_idx + 1] = 'x';
        out[out_idx + 2] = hex_chars[b >> 4];
        out[out_idx + 3] = hex_chars[b & 0x0F];
        out_idx += 4;
        display_cells += 4;
        i += 1;
    }

    if (suffix_len > 0 and out_idx + suffix_len <= out.len) {
        @memcpy(out[out_idx .. out_idx + suffix_len], suffix_buf[0..suffix_len]);
        out_idx += suffix_len;
    }

    return out_idx;
}

pub const DisplayResult = struct {
    ordinal: u64,
    position_index: ?u8,
    status: ?u16,
    response_body_length: ?u64,
    duration_ns: u64,
    diff_kind: DiffKind,
    outcome: ResultOutcome,
    payload_length: u32,
    payload_display: [512]u8 = [_]u8{0} ** 512,
    payload_display_len: u16 = 0,
    extract: [extract_mod.max_extract_bytes]u8 = [_]u8{0} ** extract_mod.max_extract_bytes,
    extract_length: u8 = 0,
    extract_present: bool = false,

    pub fn payloadPreview(self: *const DisplayResult) []const u8 {
        return self.payload_display[0..self.payload_display_len];
    }

    pub fn extractValue(self: *const DisplayResult) []const u8 {
        return self.extract[0..self.extract_length];
    }
};

pub fn toDisplayResult(record: Record) DisplayResult {
    var display = DisplayResult{
        .ordinal = record.ordinal,
        .position_index = record.position_index,
        .status = record.status,
        .response_body_length = record.response_body_length,
        .duration_ns = record.duration_ns,
        .diff_kind = record.diff_kind,
        .outcome = record.outcome,
        .payload_length = record.payload_length,
    };
    const len = escapePayloadPreview(
        record.payload_preview[0..record.payload_preview_length],
        record.payload_length,
        &display.payload_display,
    );
    display.payload_display_len = @intCast(len);
    display.extract = record.extract;
    display.extract_length = record.extract_length;
    display.extract_present = record.extract_present;
    return display;
}

pub const PageRequest = struct {
    attack_id: AttackId,
    view_generation: u64,
    first_row: u64,
    row_count: u16,
};

pub const OwnedPage = struct {
    attack_id: AttackId,
    view_generation: u64,
    first_row: u64,
    rows: []DisplayResult,

    pub fn deinit(self: *OwnedPage, allocator: std.mem.Allocator) void {
        allocator.free(self.rows);
        self.rows = &.{};
    }
};

test "CRC64-ECMA standard check value" {
    const standard_input = "123456789";
    const crc = crc64Ecma(standard_input);
    try std.testing.expectEqual(@as(u64, 0x6C40DF5F0B497347), crc);
}

test "Record encode and decode roundtrip" {
    var rec = Record{
        .attack_id = 42,
        .ordinal = 100,
        .payload_index = 5,
        .response_body_length = 12345,
        .duration_ns = 55_000_000,
        .payload_length = 14,
        .status = 200,
        .position_index = 2,
        .payload_preview_length = 7,
        .outcome = .http,
        .response_truncated = false,
        .diff_kind = .identical,
        .payload_digest = [_]u8{0xAA} ** 32,
        .response_digest = [_]u8{0xBB} ** 32,
        .payload_preview = [_]u8{0} ** 128,
    };
    @memcpy(rec.payload_preview[0..7], "payload");

    var buf: [Record.SIZE]u8 = undefined;
    rec.encode(&buf);

    const decoded = try Record.decode(&buf);
    try std.testing.expectEqual(rec.attack_id, decoded.attack_id);
    try std.testing.expectEqual(rec.ordinal, decoded.ordinal);
    try std.testing.expectEqual(rec.payload_index, decoded.payload_index);
    try std.testing.expectEqual(rec.response_body_length, decoded.response_body_length);
    try std.testing.expectEqual(rec.duration_ns, decoded.duration_ns);
    try std.testing.expectEqual(rec.payload_length, decoded.payload_length);
    try std.testing.expectEqual(rec.status, decoded.status);
    try std.testing.expectEqual(rec.position_index, decoded.position_index);
    try std.testing.expectEqual(rec.payload_preview_length, decoded.payload_preview_length);
    try std.testing.expectEqual(rec.response_truncated, decoded.response_truncated);
    try std.testing.expectEqual(rec.diff_kind, decoded.diff_kind);
    try std.testing.expectEqualSlices(u8, &rec.payload_digest, &decoded.payload_digest);
    try std.testing.expectEqualSlices(u8, &rec.response_digest.?, &decoded.response_digest.?);
    try std.testing.expectEqualSlices(u8, &rec.payload_preview, &decoded.payload_preview);
}

test "Record decode corruption detection" {
    var rec = Record{
        .attack_id = 1,
        .ordinal = 0,
        .payload_index = 0,
        .response_body_length = 100,
        .duration_ns = 1000,
        .payload_length = 4,
        .status = 200,
        .position_index = null,
        .payload_preview_length = 4,
        .outcome = .http,
        .response_truncated = false,
        .diff_kind = .identical,
        .payload_digest = [_]u8{1} ** 32,
        .response_digest = [_]u8{2} ** 32,
        .payload_preview = [_]u8{0} ** 128,
    };
    @memcpy(rec.payload_preview[0..4], "test");

    var buf: [Record.SIZE]u8 = undefined;
    rec.encode(&buf);

    // Corrupt single byte in CRC
    var corrupt_buf = buf;
    corrupt_buf[250] ^= 0xFF;
    try std.testing.expectError(error.ResultSpoolCorrupt, Record.decode(&corrupt_buf));

    // Corrupt reserved byte 53
    corrupt_buf = buf;
    corrupt_buf[53] = 1;
    // Recompute CRC to bypass CRC check and test reserved byte check
    const crc1 = crc64Ecma(corrupt_buf[0..248]);
    std.mem.writeInt(u64, corrupt_buf[248..256], crc1, .little);
    try std.testing.expectError(error.ResultSpoolCorrupt, Record.decode(&corrupt_buf));

    // Corrupt diff_kind > 4
    corrupt_buf = buf;
    corrupt_buf[52] = 5;
    const crc2 = crc64Ecma(corrupt_buf[0..248]);
    std.mem.writeInt(u64, corrupt_buf[248..256], crc2, .little);
    try std.testing.expectError(error.ResultSpoolCorrupt, Record.decode(&corrupt_buf));
}
