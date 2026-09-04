const std = @import("std");

pub const max_payload_bytes: usize = 64 * 1024;
pub const max_payload_count: u64 = 10_000_000;

pub const PayloadError = error{
    EmptySource,
    InvalidUtf8,
    ContainsNul,
    PayloadTooLong,
    TooManyPayloads,
    FileTooLarge,
    FileChanged,
    InvalidRange,
    RangeOverflow,
    EmptyCharset,
    DuplicateCharacter,
    InvalidLength,
    UnsupportedFileType,
    IndexCorrupt,
} || std.fs.File.OpenError || std.fs.File.ReadError || std.mem.Allocator.Error;

pub const PayloadScratch = struct {
    buffer: [max_payload_bytes]u8 = undefined,
};

pub const PayloadLease = struct {
    bytes: []const u8,
};

pub const NumericSource = struct {
    start: i64,
    end: i64,
    step: i64,
    count_value: u64,

    pub fn init(start: i64, end: i64, step: i64) PayloadError!NumericSource {
        if (step == 0) return error.InvalidRange;
        if (step > 0 and start > end) return error.InvalidRange;
        if (step < 0 and start < end) return error.InvalidRange;

        const diff_val = if (end >= start) @as(u128, @intCast(end - start)) else @as(u128, @intCast(start - end));
        const step_abs = if (step >= 0) @as(u128, @intCast(step)) else @as(u128, @intCast(-step));
        const num_steps = diff_val / step_abs;
        const total = num_steps + 1;

        if (total > max_payload_count) return error.TooManyPayloads;
        return .{
            .start = start,
            .end = end,
            .step = step,
            .count_value = @intCast(total),
        };
    }

    pub fn count(self: *const NumericSource) u64 {
        return self.count_value;
    }

    pub fn readAt(self: *const NumericSource, index: u64, scratch: *PayloadScratch) PayloadError!PayloadLease {
        if (index >= self.count_value) return error.IndexCorrupt;
        const val: i128 = @as(i128, self.start) + @as(i128, index) * @as(i128, self.step);
        const printed = std.fmt.bufPrint(&scratch.buffer, "{d}", .{val}) catch return error.PayloadTooLong;
        return .{ .bytes = printed };
    }

    pub fn cloneFrozen(self: *const NumericSource, allocator: std.mem.Allocator) PayloadError!NumericSource {
        _ = allocator;
        return self.*;
    }

    pub fn deinit(self: *NumericSource, allocator: std.mem.Allocator) void {
        _ = self;
        _ = allocator;
    }
};

pub const MemorySource = struct {
    allocator: std.mem.Allocator,
    items: [][]const u8,

    pub fn init(allocator: std.mem.Allocator, items: []const []const u8) !MemorySource {
        if (items.len == 0) return error.EmptySource;
        if (items.len > max_payload_count) return error.TooManyPayloads;

        const duped = try allocator.alloc([]const u8, items.len);
        errdefer allocator.free(duped);

        for (items, 0..) |item, idx| {
            if (item.len > max_payload_bytes) return error.PayloadTooLong;
            if (std.mem.indexOfScalar(u8, item, 0) != null) return error.ContainsNul;
            duped[idx] = try allocator.dupe(u8, item);
        }

        return .{
            .allocator = allocator,
            .items = duped,
        };
    }

    pub fn count(self: *const MemorySource) u64 {
        return self.items.len;
    }

    pub fn readAt(self: *const MemorySource, index: u64, scratch: *PayloadScratch) PayloadError!PayloadLease {
        if (index >= self.items.len) return error.IndexCorrupt;
        const src = self.items[@intCast(index)];
        @memcpy(scratch.buffer[0..src.len], src);
        return .{ .bytes = scratch.buffer[0..src.len] };
    }

    pub fn cloneFrozen(self: *const MemorySource, allocator: std.mem.Allocator) PayloadError!MemorySource {
        return MemorySource.init(allocator, self.items);
    }

    pub fn deinit(self: *MemorySource, allocator: std.mem.Allocator) void {
        for (self.items) |item| {
            allocator.free(item);
        }
        allocator.free(self.items);
        self.items = &.{};
    }
};

pub const PayloadSource = union(enum) {
    numeric: NumericSource,
    memory: MemorySource,

    pub fn count(self: *const PayloadSource) u64 {
        return switch (self.*) {
            .numeric => |*n| n.count(),
            .memory => |*m| m.count(),
        };
    }

    pub fn readAt(self: *const PayloadSource, index: u64, scratch: *PayloadScratch) PayloadError!PayloadLease {
        return switch (self.*) {
            .numeric => |*n| n.readAt(index, scratch),
            .memory => |*m| m.readAt(index, scratch),
        };
    }

    pub fn cloneFrozen(self: *const PayloadSource, allocator: std.mem.Allocator) PayloadError!PayloadSource {
        return switch (self.*) {
            .numeric => |*n| .{ .numeric = try n.cloneFrozen(allocator) },
            .memory => |*m| .{ .memory = try m.cloneFrozen(allocator) },
        };
    }

    pub fn deinit(self: *PayloadSource, allocator: std.mem.Allocator) void {
        switch (self.*) {
            .numeric => |*n| n.deinit(allocator),
            .memory => |*m| m.deinit(allocator),
        }
    }
};
