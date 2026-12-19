const std = @import("std");
const theme = @import("../theme.zig");
const Theme = theme.Theme;
const cells = @import("../cells.zig");
const model = @import("../../repeater/model.zig");
const DiffPair = model.RepeaterTab.DiffPair;

/// One-line summary for the diff pane header:
/// `401 538B 83ms ↔ 200 1.2K 61ms` (Spec 403 §3.3).
pub fn headerText(buf: []u8, pair: *const DiffPair) []const u8 {
    var a_size_buf: [16]u8 = undefined;
    var b_size_buf: [16]u8 = undefined;
    const a_size = fmtSize(&a_size_buf, pair.size_a);
    const b_size = fmtSize(&b_size_buf, pair.size_b);
    const a_ms = pair.dur_a_ns / std.time.ns_per_ms;
    const b_ms = pair.dur_b_ns / std.time.ns_per_ms;
    return std.fmt.bufPrint(buf, "{d} {s} {d}ms ↔ {d} {s} {d}ms", .{
        pair.status_a, a_size, a_ms,
        pair.status_b, b_size, b_ms,
    }) catch "diff";
}

/// Renders one side-by-side diff row (or a collapsed-context separator)
/// into exactly `width` cells. Returns the number of cells written.
pub fn renderRow(
    writer: anytype,
    pair: *const DiffPair,
    display_index: usize,
    width: usize,
) !usize {
    const entry = pair.view.display[display_index];

    if (entry.separator) {
        var buf: [64]u8 = undefined;
        const text = std.fmt.bufPrint(&buf, " ⋯ {d} unchanged line{s}", .{
            entry.hidden_count,
            if (entry.hidden_count == 1) "" else "s",
        }) catch " ⋯";
        try writer.writeAll(Theme.SURFACE ++ Theme.FG_MUTED);
        try cells.writePadded(writer, text, width);
        try writer.writeAll(Theme.RESET);
        return width;
    }

    const row = entry.row;
    const is_current = row.kind != .equal and row.block == pair.block;
    const bg = if (is_current) Theme.SELECTION_BG else Theme.SURFACE;

    const gutter: usize = 2;
    const gap: usize = 3;
    const inner = width -| (gutter * 2 + gap);
    const left_w = (inner + 1) / 2;
    const right_w = inner - left_w;

    try writer.writeAll(bg);

    // Left gutter: textual sign, never color alone.
    switch (row.kind) {
        .delete, .change => try writer.writeAll(Theme.FG_DANGER ++ "- "),
        .insert, .equal => try writer.writeAll(Theme.FG_MUTED ++ "  "),
    }
    const left_fg = switch (row.kind) {
        .delete, .change => Theme.FG_DANGER,
        else => Theme.FG_TEXT,
    };
    try writer.writeAll(bg ++ left_fg);
    var used: usize = 0;
    if (row.left) |text| used = try cells.writeClipped(writer, text, left_w);
    if (left_w > used) try cells.spaces(writer, left_w - used);

    // Column divider.
    try writer.writeAll(Theme.RESET ++ bg ++ Theme.FG_BORDER ++ " │ " ++ Theme.RESET ++ bg);

    // Right gutter.
    switch (row.kind) {
        .insert, .change => try writer.writeAll(Theme.FG_SUCCESS ++ "+ "),
        .delete, .equal => try writer.writeAll(Theme.FG_MUTED ++ "  "),
    }
    const right_fg = switch (row.kind) {
        .insert, .change => Theme.FG_SUCCESS,
        else => Theme.FG_TEXT,
    };
    try writer.writeAll(bg ++ right_fg);
    used = 0;
    if (row.right) |text| used = try cells.writeClipped(writer, text, right_w);
    if (right_w > used) try cells.spaces(writer, right_w - used);

    try writer.writeAll(Theme.RESET);
    return width;
}

/// Concatenates the full body of the side a yank should copy: the newer
/// response (right column) when it exists, otherwise the older one.
pub fn yankSource(pair: *const DiffPair) []const u8 {
    if (pair.raw_b.len > 0) return pair.raw_b;
    return pair.raw_a;
}

fn fmtSize(buf: []u8, bytes: usize) []const u8 {
    const n: u64 = @intCast(bytes);
    if (n < 1024) {
        return std.fmt.bufPrint(buf, "{d}B", .{n}) catch "0B";
    } else if (n < 1024 * 1024) {
        const kb = @as(f64, @floatFromInt(n)) / 1024.0;
        return std.fmt.bufPrint(buf, "{d:.1}K", .{kb}) catch "0K";
    } else {
        const mb = @as(f64, @floatFromInt(n)) / (1024.0 * 1024.0);
        return std.fmt.bufPrint(buf, "{d:.1}M", .{mb}) catch "0M";
    }
}
