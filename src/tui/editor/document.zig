const std = @import("std");
const GapBuffer = @import("gap_buffer.zig").GapBuffer;

pub const LineRange = struct {
    start: usize,
    content_end: usize,
    next_start: usize,
};

pub const Document = struct {
    buffer: GapBuffer,
    line_starts: std.ArrayList(usize),
    scratch_line_starts: std.ArrayList(usize),
    revision: u64,

    pub fn init(
        allocator: std.mem.Allocator,
        initial: []const u8,
        max_len: usize,
    ) !Document {
        var buffer = try GapBuffer.init(allocator, initial, max_len);
        errdefer buffer.deinit();

        var line_starts = std.ArrayList(usize).init(allocator);
        errdefer line_starts.deinit();

        var scratch_line_starts = std.ArrayList(usize).init(allocator);
        errdefer scratch_line_starts.deinit();

        const reserve_cap = initial.len + 1;
        try line_starts.ensureTotalCapacity(reserve_cap);
        try scratch_line_starts.ensureTotalCapacity(reserve_cap);

        var doc = Document{
            .buffer = buffer,
            .line_starts = line_starts,
            .scratch_line_starts = scratch_line_starts,
            .revision = 0,
        };

        try doc.rebuildLineIndex();
        return doc;
    }

    pub fn deinit(self: *Document) void {
        self.buffer.deinit();
        self.line_starts.deinit();
        self.scratch_line_starts.deinit();
    }

    pub fn ensureCapacity(self: *Document, additional_bytes: usize) !void {
        try self.buffer.ensureGapCapacity(additional_bytes);
        const total_len = self.buffer.len() + additional_bytes;
        try self.line_starts.ensureTotalCapacity(total_len + 1);
        try self.scratch_line_starts.ensureTotalCapacity(total_len + 1);
    }

    pub fn rebuildLineIndex(self: *Document) !void {
        self.scratch_line_starts.clearRetainingCapacity();

        // line_starts[0] == 0 even for an empty document
        try self.scratch_line_starts.append(0);

        const total_len = self.buffer.len();
        var i: usize = 0;
        while (i < total_len) : (i += 1) {
            const b = self.buffer.byteAt(i).?;
            if (b == '\n') {
                try self.scratch_line_starts.append(i + 1);
            }
        }

        // Swap scratch and line_starts
        const tmp = self.line_starts;
        self.line_starts = self.scratch_line_starts;
        self.scratch_line_starts = tmp;
    }

    pub fn lineCount(self: *const Document) usize {
        return self.line_starts.items.len;
    }

    pub fn lineForOffset(self: *const Document, offset: usize) usize {
        const items = self.line_starts.items;
        if (items.len <= 1) return 0;
        if (offset >= self.buffer.len()) return items.len - 1;

        var low: usize = 0;
        var high: usize = items.len;
        while (low < high) {
            const mid = low + (high - low) / 2;
            if (items[mid] <= offset) {
                low = mid + 1;
            } else {
                high = mid;
            }
        }
        return if (low > 0) low - 1 else 0;
    }

    pub fn lineRange(self: *const Document, line: usize) ?LineRange {
        if (line >= self.line_starts.items.len) return null;

        const start = self.line_starts.items[line];
        const next_start = if (line + 1 < self.line_starts.items.len)
            self.line_starts.items[line + 1]
        else
            self.buffer.len();

        var content_end = next_start;
        if (line + 1 < self.line_starts.items.len) {
            if (next_start >= 2 and self.buffer.byteAt(next_start - 1) == '\n') {
                if (self.buffer.byteAt(next_start - 2) == '\r') {
                    content_end = next_start - 2;
                } else {
                    content_end = next_start - 1;
                }
            } else if (next_start >= 1 and self.buffer.byteAt(next_start - 1) == '\n') {
                content_end = next_start - 1;
            }
        }

        if (content_end < start) content_end = start;
        return LineRange{
            .start = start,
            .content_end = content_end,
            .next_start = next_start,
        };
    }

    /// Returns the length in bytes of the atom ending at logical `offset`.
    /// Handles CRLF (\r\n), bare \n, bare \r, and complete UTF-8 sequences.
    pub fn getAtomLengthBefore(self: *const Document, offset: usize) !usize {
        if (offset == 0) return 0;

        const last_byte = self.buffer.byteAt(offset - 1) orelse return 0;
        if (last_byte == '\n') {
            if (offset >= 2) {
                if (self.buffer.byteAt(offset - 2)) |prev| {
                    if (prev == '\r') return 2; // \r\n atom
                }
            }
            return 1; // bare \n
        }

        if (last_byte < 0x80) {
            return 1; // ASCII printable or control
        }

        // UTF-8 multibyte sequence ending at offset - 1
        var seq_len: usize = 1;
        while (seq_len <= 4 and offset >= seq_len) {
            const b = self.buffer.byteAt(offset - seq_len) orelse return error.CorruptDocument;
            if ((b & 0xC0) != 0x80) {
                // Leading byte found
                const expected_len = std.unicode.utf8ByteSequenceLength(b) catch return error.CorruptDocument;
                if (expected_len != seq_len) return error.CorruptDocument;

                var scratch: [4]u8 = undefined;
                try self.buffer.copyRange(scratch[0..seq_len], offset - seq_len, offset);
                if (!std.unicode.utf8ValidateSlice(scratch[0..seq_len])) {
                    return error.CorruptDocument;
                }
                return seq_len;
            }
            seq_len += 1;
        }

        return error.CorruptDocument;
    }

    /// Returns the length in bytes of the atom starting at logical `offset`.
    /// Handles CRLF (\r\n), bare \n, bare \r, and complete UTF-8 sequences.
    pub fn getAtomLengthAfter(self: *const Document, offset: usize) !usize {
        const total_len = self.buffer.len();
        if (offset >= total_len) return 0;

        const first_byte = self.buffer.byteAt(offset) orelse return 0;
        if (first_byte == '\r') {
            if (offset + 1 < total_len and self.buffer.byteAt(offset + 1) == '\n') {
                return 2; // \r\n atom
            }
            return 1; // bare \r
        }

        if (first_byte == '\n') {
            return 1; // bare \n
        }

        if (first_byte < 0x80) {
            return 1; // ASCII
        }

        const seq_len = std.unicode.utf8ByteSequenceLength(first_byte) catch return error.CorruptDocument;
        if (offset + seq_len > total_len) return error.CorruptDocument;

        var scratch: [4]u8 = undefined;
        try self.buffer.copyRange(scratch[0..seq_len], offset, offset + seq_len);
        if (!std.unicode.utf8ValidateSlice(scratch[0..seq_len])) {
            return error.CorruptDocument;
        }
        return seq_len;
    }

    pub fn insertBytes(self: *Document, bytes: []const u8) !void {
        if (bytes.len == 0) return;

        const new_len = self.buffer.len() + bytes.len;
        if (new_len > self.buffer.max_len) return error.DocumentTooLarge;

        try self.scratch_line_starts.ensureTotalCapacity(new_len + 1);
        const next_rev = std.math.add(u64, self.revision, 1) catch return error.RevisionExhausted;

        try self.buffer.insert(bytes);
        try self.rebuildLineIndex();
        self.revision = next_rev;
    }

    pub fn deleteBeforeAtom(self: *Document) !usize {
        const cursor_pos = self.buffer.cursor();
        if (cursor_pos == 0) return 0;

        const atom_len = try self.getAtomLengthBefore(cursor_pos);
        if (atom_len == 0) return 0;

        const next_rev = std.math.add(u64, self.revision, 1) catch return error.RevisionExhausted;
        const deleted = self.buffer.deleteBefore(atom_len);
        try self.rebuildLineIndex();
        self.revision = next_rev;
        return deleted;
    }

    pub fn deleteAfterAtom(self: *Document) !usize {
        const cursor_pos = self.buffer.cursor();
        if (cursor_pos >= self.buffer.len()) return 0;

        const atom_len = try self.getAtomLengthAfter(cursor_pos);
        if (atom_len == 0) return 0;

        const next_rev = std.math.add(u64, self.revision, 1) catch return error.RevisionExhausted;
        const deleted = self.buffer.deleteAfter(atom_len);
        try self.rebuildLineIndex();
        self.revision = next_rev;
        return deleted;
    }

    pub fn deleteRange(self: *Document, start: usize, count: usize) !void {
        if (count == 0) return;
        if (start + count > self.buffer.len()) return error.OutOfBounds;

        const next_rev = std.math.add(u64, self.revision, 1) catch return error.RevisionExhausted;
        try self.buffer.setCursor(start + count);
        _ = self.buffer.deleteBefore(count);
        try self.rebuildLineIndex();
        self.revision = next_rev;
    }
};
