const std = @import("std");

pub const sanitized_cell = "·";

fn unsafeControl(cp: u21) bool {
    return cp < 0x20 or cp == 0x7f or (cp >= 0x80 and cp <= 0x9f);
}

pub const Unit = struct {
    /// Bytes consumed from the source text. Always >= 1 for a valid position.
    len: usize = 0,
    /// Decoded codepoint when the bytes are valid UTF-8; null for invalid or
    /// replaced control units.
    cp: ?u21 = null,
    /// Terminal cells occupied after sanitization. Control/invalid units are
    /// rendered as one middle dot (width 1).
    width: usize = 0,
    /// True when the unit must be rendered as the sanitized middle dot.
    sanitized: bool = false,
};

/// Decodes the next display unit at `pos`, treating invalid UTF-8 bytes and
/// terminal control characters as one visible sanitized cell. This is the
/// single width/sanitization primitive shared by `width`, `writeClipped`, and
/// the wrapped response renderer.
pub fn nextUnit(text: []const u8, pos: usize) Unit {
    if (pos >= text.len) return .{};
    const b = text[pos];
    if (b < 0x80) {
        if (b < 0x20 or b == 0x7f) {
            return .{ .len = 1, .width = 1, .sanitized = true };
        }
        return .{ .len = 1, .cp = b, .width = 1 };
    }
    const seq_len = std.unicode.utf8ByteSequenceLength(b) catch {
        return .{ .len = 1, .width = 1, .sanitized = true };
    };
    if (seq_len == 0 or pos + seq_len > text.len) {
        return .{ .len = 1, .width = 1, .sanitized = true };
    }
    const slice = text[pos .. pos + seq_len];
    if (!std.unicode.utf8ValidateSlice(slice)) {
        return .{ .len = 1, .width = 1, .sanitized = true };
    }
    const cp = std.unicode.utf8Decode(slice) catch {
        return .{ .len = 1, .width = 1, .sanitized = true };
    };
    if (unsafeControl(cp)) {
        return .{ .len = seq_len, .cp = cp, .width = 1, .sanitized = true };
    }
    return .{ .len = seq_len, .cp = cp, .width = codepointWidth(cp) };
}

/// Returns the number of terminal cells occupied by UTF-8 text. ANSI escape
/// sequences are intentionally not accepted here; measure visible fragments.
/// Control characters and invalid UTF-8 bytes render as one sanitized cell so
/// reported width always matches writeClipped.
pub fn width(text: []const u8) usize {
    var result: usize = 0;
    var pos: usize = 0;
    while (pos < text.len) {
        const u = nextUnit(text, pos);
        if (u.len == 0) break;
        result += u.width;
        pos += u.len;
    }
    return result;
}

/// Writes at most max_cells visible terminal cells. Terminal control
/// characters (C0/DEL/C1) and invalid UTF-8 bytes are replaced with a visible
/// middle dot; captured binary responses can therefore never inject escape
/// sequences, bells, or cursor movement into the frame.
pub fn writeClipped(writer: anytype, text: []const u8, max_cells: usize) !usize {
    var used: usize = 0;
    var pos: usize = 0;
    while (pos < text.len) {
        const u = nextUnit(text, pos);
        if (u.len == 0) break;
        if (used + u.width > max_cells) break;
        if (u.sanitized) {
            try writer.writeAll(sanitized_cell);
        } else {
            try writer.writeAll(text[pos .. pos + u.len]);
        }
        used += u.width;
        pos += u.len;
    }
    return used;
}

pub fn writePadded(writer: anytype, text: []const u8, cell_count: usize) !void {
    const used = try writeClipped(writer, text, cell_count);
    try spaces(writer, cell_count - used);
}

pub fn spaces(writer: anytype, count: usize) !void {
    for (0..count) |_| try writer.writeByte(' ');
}

fn codepointWidth(cp: u21) usize {
    if ((cp >= 0x0300 and cp <= 0x036f) or
        (cp >= 0x1ab0 and cp <= 0x1aff) or
        (cp >= 0x1dc0 and cp <= 0x1dff) or
        (cp >= 0x20d0 and cp <= 0x20ff) or
        (cp >= 0xfe00 and cp <= 0xfe0f) or
        (cp >= 0xfe20 and cp <= 0xfe2f)) return 0;
    if ((cp >= 0x1100 and cp <= 0x115f) or
        (cp >= 0x2329 and cp <= 0x232a) or
        (cp >= 0x2e80 and cp <= 0xa4cf) or
        (cp >= 0xac00 and cp <= 0xd7a3) or
        (cp >= 0xf900 and cp <= 0xfaff) or
        (cp >= 0xfe10 and cp <= 0xfe19) or
        (cp >= 0xfe30 and cp <= 0xfe6f) or
        (cp >= 0xff00 and cp <= 0xff60) or
        (cp >= 0xffe0 and cp <= 0xffe6) or
        (cp >= 0x1f300 and cp <= 0x1faff)) return 2;
    return 1;
}

test "terminal width counts glyph cells rather than UTF-8 bytes" {
    try std.testing.expectEqual(@as(usize, 5), width("A│●›·"));
    try std.testing.expectEqual(@as(usize, 2), width("界"));
}

test "writeClipped sanitizes terminal controls and invalid UTF-8" {
    const allocator = std.testing.allocator;
    var buf = std.ArrayList(u8).init(allocator);
    defer buf.deinit();

    const hostile = "A\x1b[2J\x07B\xc2\x85C\xff\xfeD";
    const written = try writeClipped(buf.writer(), hostile, 64);
    try std.testing.expectEqual(width(hostile), written);
    try std.testing.expectEqualStrings("A·[2J·B·C··D", buf.items);
    try std.testing.expect(std.mem.indexOfScalar(u8, buf.items, 0x1b) == null);
    try std.testing.expect(std.mem.indexOfScalar(u8, buf.items, 0x07) == null);
    buf.clearRetainingCapacity();
    try std.testing.expectEqual(@as(usize, 2), try writeClipped(buf.writer(), "\x1b[2J", 2));
    try std.testing.expectEqualStrings("·[", buf.items);
}
