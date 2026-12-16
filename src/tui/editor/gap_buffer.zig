const std = @import("std");

pub const GapBuffer = struct {
    allocator: std.mem.Allocator,
    storage: []u8,
    gap_start: usize,
    gap_end: usize,
    max_len: usize,

    pub fn init(
        allocator: std.mem.Allocator,
        initial: []const u8,
        max_len: usize,
    ) !GapBuffer {
        if (max_len > 1024 * 1024 or initial.len > max_len) {
            return error.DocumentTooLarge;
        }

        const initial_gap = @min(4096, max_len - initial.len);
        const capacity = initial.len + initial_gap;
        const storage = try allocator.alloc(u8, capacity);
        errdefer allocator.free(storage);

        if (initial.len > 0) {
            @memcpy(storage[0..initial.len], initial);
        }

        return GapBuffer{
            .allocator = allocator,
            .storage = storage,
            .gap_start = initial.len,
            .gap_end = storage.len,
            .max_len = max_len,
        };
    }

    pub fn deinit(self: *GapBuffer) void {
        if (self.storage.len > 0) {
            @memset(self.storage, 0);
            self.allocator.free(self.storage);
            self.storage = &.{};
        }
        self.gap_start = 0;
        self.gap_end = 0;
    }

    pub fn len(self: *const GapBuffer) usize {
        return self.storage.len - (self.gap_end - self.gap_start);
    }

    pub fn cursor(self: *const GapBuffer) usize {
        return self.gap_start;
    }

    pub fn setCursor(self: *GapBuffer, logical_offset: usize) !void {
        const current_len = self.len();
        if (logical_offset > current_len) {
            return error.OutOfBounds;
        }

        if (logical_offset < self.gap_start) {
            const count = self.gap_start - logical_offset;
            const src = self.storage[logical_offset..self.gap_start];
            const dest = self.storage[self.gap_end - count .. self.gap_end];
            std.mem.copyBackwards(u8, dest, src);
            self.gap_start -= count;
            self.gap_end -= count;
        } else if (logical_offset > self.gap_start) {
            const count = logical_offset - self.gap_start;
            const src = self.storage[self.gap_end .. self.gap_end + count];
            const dest = self.storage[self.gap_start .. self.gap_start + count];
            std.mem.copyForwards(u8, dest, src);
            self.gap_start += count;
            self.gap_end += count;
        }
    }

    pub fn ensureGapCapacity(self: *GapBuffer, needed: usize) !void {
        const gap_size = self.gap_end - self.gap_start;
        if (gap_size >= needed) return;

        const current_len = self.len();
        if (current_len + needed > self.max_len) {
            return error.DocumentTooLarge;
        }

        const target = @max(self.storage.len * 2, current_len + needed + 4096);
        const new_cap = @min(self.max_len, target);
        const new_storage = try self.allocator.alloc(u8, new_cap);

        const suffix_len = self.storage.len - self.gap_end;
        if (self.gap_start > 0) {
            @memcpy(new_storage[0..self.gap_start], self.storage[0..self.gap_start]);
        }
        if (suffix_len > 0) {
            @memcpy(new_storage[new_cap - suffix_len .. new_cap], self.storage[self.gap_end..self.storage.len]);
        }

        @memset(self.storage, 0);
        self.allocator.free(self.storage);
        self.storage = new_storage;
        self.gap_end = new_cap - suffix_len;
    }

    pub fn insert(self: *GapBuffer, bytes: []const u8) !void {
        if (bytes.len == 0) return;
        try self.ensureGapCapacity(bytes.len);
        @memcpy(self.storage[self.gap_start .. self.gap_start + bytes.len], bytes);
        self.gap_start += bytes.len;
    }

    pub fn deleteBefore(self: *GapBuffer, count: usize) usize {
        const actual = @min(count, self.gap_start);
        self.gap_start -= actual;
        return actual;
    }

    pub fn deleteAfter(self: *GapBuffer, count: usize) usize {
        const suffix_len = self.storage.len - self.gap_end;
        const actual = @min(count, suffix_len);
        self.gap_end += actual;
        return actual;
    }

    pub fn byteAt(self: *const GapBuffer, logical_offset: usize) ?u8 {
        if (logical_offset >= self.len()) return null;
        if (logical_offset < self.gap_start) {
            return self.storage[logical_offset];
        } else {
            return self.storage[self.gap_end + (logical_offset - self.gap_start)];
        }
    }

    pub fn copyRange(self: *const GapBuffer, out: []u8, start: usize, end: usize) !void {
        const current_len = self.len();
        if (start > end or end > current_len or (end - start) != out.len) {
            return error.OutOfBounds;
        }
        if (start == end) return;

        if (end <= self.gap_start) {
            @memcpy(out, self.storage[start..end]);
        } else if (start >= self.gap_start) {
            const phys_start = self.gap_end + (start - self.gap_start);
            const phys_end = self.gap_end + (end - self.gap_start);
            @memcpy(out, self.storage[phys_start..phys_end]);
        } else {
            const prefix_len = self.gap_start - start;
            @memcpy(out[0..prefix_len], self.storage[start..self.gap_start]);
            const suffix_len = end - self.gap_start;
            @memcpy(out[prefix_len..out.len], self.storage[self.gap_end .. self.gap_end + suffix_len]);
        }
    }

    pub fn toOwnedSlice(self: *const GapBuffer, allocator: std.mem.Allocator) ![]u8 {
        const total_len = self.len();
        const result = try allocator.alloc(u8, total_len);
        errdefer allocator.free(result);
        try self.copyRange(result, 0, total_len);
        return result;
    }
};
