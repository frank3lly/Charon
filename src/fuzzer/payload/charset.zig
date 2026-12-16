const std = @import("std");
const source = @import("source.zig");
pub const PayloadError = source.PayloadError;
pub const PayloadScratch = source.PayloadScratch;
pub const PayloadLease = source.PayloadLease;
pub const max_payload_count = source.max_payload_count;

pub const CharsetSource = struct {
    symbols_utf8: []u8,
    offsets: []u32,
    min_length: u8,
    max_length: u8,
    count_value: u64,

    pub fn init(
        allocator: std.mem.Allocator,
        charset_str: []const u8,
        min_length: u8,
        max_length: u8,
    ) PayloadError!CharsetSource {
        if (min_length < 1 or min_length > max_length or max_length > 12) {
            return error.InvalidLength;
        }

        const view = std.unicode.Utf8View.init(charset_str) catch return error.InvalidUtf8;
        var it = view.iterator();

        var seen_scalars: [128]u21 = undefined;
        var scalar_count: usize = 0;

        var offsets_list = std.ArrayList(u32).init(allocator);
        defer offsets_list.deinit();

        var symbols_list = std.ArrayList(u8).init(allocator);
        defer symbols_list.deinit();

        try offsets_list.append(0);

        while (it.nextCodepoint()) |cp| {
            if (cp == 0) return error.ContainsNul;

            // Reject ASCII control characters
            if (cp < 0x20 or cp == 0x7F) return error.InvalidUtf8;

            // Reject Unicode C1 controls and surrogate range
            if (cp >= 0x80 and cp <= 0x9F) return error.InvalidUtf8;
            if (cp >= 0xD800 and cp <= 0xDFFF) return error.InvalidUtf8;

            // Check duplicate
            for (seen_scalars[0..scalar_count]) |seen| {
                if (seen == cp) return error.DuplicateCharacter;
            }

            if (scalar_count >= 128) {
                return error.TooManyPayloads;
            }

            seen_scalars[scalar_count] = cp;
            scalar_count += 1;

            var buf: [4]u8 = undefined;
            const len = std.unicode.utf8Encode(cp, &buf) catch return error.InvalidUtf8;
            try symbols_list.appendSlice(buf[0..len]);
            try offsets_list.append(@intCast(symbols_list.items.len));
        }

        if (scalar_count == 0) return error.EmptyCharset;

        // Compute total count: sum(base^L) for L in min_length..max_length
        const base: u128 = scalar_count;
        var total_count: u128 = 0;

        for (min_length..max_length + 1) |len| {
            var block_size: u128 = 1;
            for (0..len) |_| {
                const mul_res = @mulWithOverflow(block_size, base);
                if (mul_res[1] != 0) return error.TooManyPayloads;
                block_size = mul_res[0];
            }

            const add_res = @addWithOverflow(total_count, block_size);
            if (add_res[1] != 0) return error.TooManyPayloads;
            total_count = add_res[0];
        }

        if (total_count > max_payload_count) return error.TooManyPayloads;
        if (total_count > std.math.maxInt(u64)) return error.TooManyPayloads;

        const owned_symbols = try symbols_list.toOwnedSlice();
        errdefer allocator.free(owned_symbols);

        const owned_offsets = try offsets_list.toOwnedSlice();
        errdefer allocator.free(owned_offsets);

        return CharsetSource{
            .symbols_utf8 = owned_symbols,
            .offsets = owned_offsets,
            .min_length = min_length,
            .max_length = max_length,
            .count_value = @intCast(total_count),
        };
    }

    pub fn count(self: *const CharsetSource) u64 {
        return self.count_value;
    }

    pub fn readAt(self: *const CharsetSource, index: u64, scratch: *PayloadScratch) PayloadError!PayloadLease {
        if (index >= self.count_value) return error.IndexCorrupt;

        const base: u128 = self.offsets.len - 1;
        var remaining: u128 = index;
        var current_len: u8 = self.min_length;

        while (current_len <= self.max_length) : (current_len += 1) {
            var block_size: u128 = 1;
            for (0..current_len) |_| {
                block_size *= base;
            }
            if (remaining < block_size) break;
            remaining -= block_size;
        }

        // Convert within-block index to base-N digits (rightmost digit least significant)
        var digits: [12]usize = undefined;
        var p: usize = current_len;
        while (p > 0) {
            p -= 1;
            digits[p] = @intCast(remaining % base);
            remaining /= base;
        }

        var out_len: usize = 0;
        for (0..current_len) |pos| {
            const sym_idx = digits[pos];
            const start_off = self.offsets[sym_idx];
            const end_off = self.offsets[sym_idx + 1];
            const sym_bytes = self.symbols_utf8[start_off..end_off];
            @memcpy(scratch.buffer[out_len .. out_len + sym_bytes.len], sym_bytes);
            out_len += sym_bytes.len;
        }

        return PayloadLease{ .bytes = scratch.buffer[0..out_len] };
    }

    pub fn cloneFrozen(self: *const CharsetSource, allocator: std.mem.Allocator) PayloadError!CharsetSource {
        const syms = try allocator.dupe(u8, self.symbols_utf8);
        errdefer allocator.free(syms);

        const offs = try allocator.dupe(u32, self.offsets);
        errdefer allocator.free(offs);

        return CharsetSource{
            .symbols_utf8 = syms,
            .offsets = offs,
            .min_length = self.min_length,
            .max_length = self.max_length,
            .count_value = self.count_value,
        };
    }

    pub fn deinit(self: *CharsetSource, allocator: std.mem.Allocator) void {
        allocator.free(self.symbols_utf8);
        allocator.free(self.offsets);
        self.symbols_utf8 = &.{};
        self.offsets = &.{};
    }
};
