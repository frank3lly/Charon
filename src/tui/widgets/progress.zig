const std = @import("std");
const theme = @import("../theme.zig");
const Theme = theme.Theme;
const cells = @import("../cells.zig");

pub fn renderProgressBar(writer: anytype, completed: u64, total: u64, width: u16) !void {
    if (width < 8) return;

    const fraction: f64 = if (total > 0)
        @min(1.0, @as(f64, @floatFromInt(completed)) / @as(f64, @floatFromInt(total)))
    else
        0.0;

    const percent = @as(u32, @intFromFloat(fraction * 100.0));
    var pct_buf: [16]u8 = undefined;
    const pct_str = std.fmt.bufPrint(&pct_buf, " {d}%", .{percent}) catch " 0%";

    const bar_inner_width = if (width > pct_str.len + 2) width - @as(u16, @intCast(pct_str.len)) - 2 else 1;
    const filled_chars = @as(usize, @intFromFloat(fraction * @as(f64, @floatFromInt(bar_inner_width))));

    try writer.writeAll(Theme.FG_MUTED ++ "[");
    try writer.writeAll(Theme.FG_SUCCESS);
    for (0..filled_chars) |_| {
        try writer.writeAll("█");
    }
    try writer.writeAll(Theme.FG_MUTED);
    const empty_chars = bar_inner_width -| filled_chars;
    for (0..empty_chars) |_| {
        try writer.writeAll("░");
    }
    try writer.writeAll("]");
    try writer.writeAll(Theme.FG_TEXT_STRONG ++ Theme.BOLD);
    try writer.writeAll(pct_str);
    try writer.writeAll(Theme.RESET);
}
