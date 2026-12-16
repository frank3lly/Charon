const std = @import("std");

/// Returns the number of terminal cells occupied by UTF-8 text. ANSI escape
/// sequences are intentionally not accepted here; measure visible fragments.
pub fn width(text: []const u8) usize {
    var result: usize = 0;
    var view = std.unicode.Utf8View.init(text) catch return text.len;
    var it = view.iterator();
    while (it.nextCodepoint()) |cp| result += codepointWidth(cp);
    return result;
}

pub fn writeClipped(writer: anytype, text: []const u8, max_cells: usize) !usize {
    var used: usize = 0;
    var view = std.unicode.Utf8View.init(text) catch {
        const n = @min(text.len, max_cells);
        try writer.writeAll(text[0..n]);
        return n;
    };
    var it = view.iterator();
    while (it.nextCodepointSlice()) |slice| {
        const cp = std.unicode.utf8Decode(slice) catch break;
        const cell_count = codepointWidth(cp);
        if (used + cell_count > max_cells) break;
        try writer.writeAll(slice);
        used += cell_count;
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
    if (cp == 0 or cp < 0x20 or (cp >= 0x7f and cp < 0xa0)) return 0;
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
