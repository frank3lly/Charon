const std = @import("std");
const source = @import("source.zig");
pub const PayloadError = source.PayloadError;
pub const PayloadScratch = source.PayloadScratch;
pub const PayloadLease = source.PayloadLease;
pub const max_payload_count = source.max_payload_count;

pub const NumericSource = struct {
    start: i64,
    end: i64,
    step: i64,
    count_value: u64,

    pub fn init(start: i64, end: i64, step: i64) PayloadError!NumericSource {
        if (step == 0) return error.InvalidRange;
        if (step > 0 and start > end) return error.InvalidRange;
        if (step < 0 and start < end) return error.InvalidRange;

        const diff_val: u128 = if (end >= start)
            @as(u128, @intCast(@as(i128, end) - @as(i128, start)))
        else
            @as(u128, @intCast(@as(i128, start) - @as(i128, end)));

        const step_abs: u128 = if (step >= 0)
            @as(u128, @intCast(step))
        else
            @as(u128, @intCast(-@as(i128, step)));

        const num_steps = diff_val / step_abs;
        const total = num_steps + 1;

        if (total > max_payload_count) return error.TooManyPayloads;
        if (total > std.math.maxInt(u64)) return error.RangeOverflow;

        return NumericSource{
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
        if (val < std.math.minInt(i64) or val > std.math.maxInt(i64)) {
            return error.RangeOverflow;
        }

        const printed = std.fmt.bufPrint(&scratch.buffer, "{d}", .{val}) catch return error.PayloadTooLong;
        return PayloadLease{ .bytes = printed };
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
