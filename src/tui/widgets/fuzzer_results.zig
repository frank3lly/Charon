const std = @import("std");
const theme = @import("../theme.zig");
const Theme = theme.Theme;
const cells = @import("../cells.zig");
const result_mod = @import("../../fuzzer/result.zig");
const DisplayResult = result_mod.DisplayResult;
const DiffKind = result_mod.DiffKind;
const OwnedPage = result_mod.OwnedPage;

pub const ColumnVisibility = struct {
    pos: bool,
    time: bool,
    length: bool,
    payload_width: u16,
};

pub fn computeColumnVisibility(available_width: u16) ColumnVisibility {
    // Column minimum widths: 8 (#), 12 (Payload), 4 (Pos), 6 (Status), 8 (Length), 8 (Time), 1 (Δ)
    // Separator between columns is " │ " (3 cells)

    // All 7 columns: 6 separators * 3 = 18 cells. Min width = 47 + 18 = 65
    if (available_width >= 65) {
        const fixed_w: u16 = 8 + 4 + 6 + 8 + 8 + 1 + 18; // 53
        const payload_w = if (available_width > fixed_w) available_width - fixed_w else 12;
        return .{
            .pos = true,
            .time = true,
            .length = true,
            .payload_width = payload_w,
        };
    }

    // Hide Pos: 5 separators * 3 = 15 cells. Min width = 43 + 15 = 58
    if (available_width >= 58) {
        const fixed_w: u16 = 8 + 6 + 8 + 8 + 1 + 15; // 46
        const payload_w = if (available_width > fixed_w) available_width - fixed_w else 12;
        return .{
            .pos = false,
            .time = true,
            .length = true,
            .payload_width = payload_w,
        };
    }

    // Hide Time: 4 separators * 3 = 12 cells. Min width = 35 + 12 = 47
    if (available_width >= 47) {
        const fixed_w: u16 = 8 + 6 + 8 + 1 + 12; // 35
        const payload_w = if (available_width > fixed_w) available_width - fixed_w else 12;
        return .{
            .pos = false,
            .time = false,
            .length = true,
            .payload_width = payload_w,
        };
    }

    // Hide Length: 3 separators * 3 = 9 cells. Never hide #, Payload, Status, Δ.
    const fixed_w: u16 = 8 + 6 + 1 + 9; // 24
    const payload_w = if (available_width > fixed_w) available_width - fixed_w else 12;
    return .{
        .pos = false,
        .time = false,
        .length = false,
        .payload_width = payload_w,
    };
}

const sort_mod = @import("../../fuzzer/result_sort.zig");
pub const SortKey = sort_mod.SortKey;
pub const SortDirection = sort_mod.SortDirection;

pub fn renderHeader(
    writer: anytype,
    col_vis: ColumnVisibility,
    total_width: u16,
    sort_key: ?SortKey,
    sort_dir: SortDirection,
) !void {
    try writer.writeAll(Theme.SURFACE ++ Theme.FG_MUTED);

    const arrow = if (sort_dir == .ascending) "▲" else "▼";
    var printed: usize = 0;

    // # (8)
    if (sort_key != null and sort_key.? == .number) {
        if (sort_dir == .ascending) {
            try writer.writeAll("   # ▲  ");
        } else {
            try writer.writeAll("   # ▼  ");
        }
    } else {
        try writer.writeAll("   #    ");
    }
    printed += 8;

    // Payload (payload_width)
    try writer.writeAll(" │ ");
    printed += 3;
    if (sort_key != null and sort_key.? == .payload) {
        var p_buf: [32]u8 = undefined;
        const p_label = std.fmt.bufPrint(&p_buf, "Payload {s}", .{arrow}) catch "Payload";
        try cells.writePadded(writer, p_label, col_vis.payload_width);
    } else {
        try cells.writePadded(writer, "Payload", col_vis.payload_width);
    }
    printed += col_vis.payload_width;

    // Pos (4)
    if (col_vis.pos) {
        try writer.writeAll(" │ ");
        printed += 3;
        if (sort_key != null and sort_key.? == .position) {
            if (sort_dir == .ascending) {
                try writer.writeAll("Pos▲");
            } else {
                try writer.writeAll("Pos▼");
            }
        } else {
            try writer.writeAll("Pos ");
        }
        printed += 4;
    }

    // Status (6)
    try writer.writeAll(" │ ");
    printed += 3;
    if (sort_key != null and sort_key.? == .status) {
        if (sort_dir == .ascending) {
            try writer.writeAll("Stat ▲");
        } else {
            try writer.writeAll("Stat ▼");
        }
    } else {
        try writer.writeAll("Status");
    }
    printed += 6;

    // Length (8)
    if (col_vis.length) {
        try writer.writeAll(" │ ");
        printed += 3;
        if (sort_key != null and sort_key.? == .length) {
            if (sort_dir == .ascending) {
                try writer.writeAll("Length ▲");
            } else {
                try writer.writeAll("Length ▼");
            }
        } else {
            try writer.writeAll(" Length ");
        }
        printed += 8;
    }

    // Time (8)
    if (col_vis.time) {
        try writer.writeAll(" │ ");
        printed += 3;
        if (sort_key != null and sort_key.? == .time) {
            if (sort_dir == .ascending) {
                try writer.writeAll(" Time ▲ ");
            } else {
                try writer.writeAll(" Time ▼ ");
            }
        } else {
            try writer.writeAll("  Time  ");
        }
        printed += 8;
    }

    // Δ (1)
    try writer.writeAll(" │ ");
    printed += 3;
    if (sort_key != null and sort_key.? == .diff) {
        try writer.writeAll(arrow);
    } else {
        try writer.writeAll("Δ");
    }
    printed += 1;

    if (total_width > printed) {
        try cells.spaces(writer, total_width - printed);
    }
}

pub fn renderRow(
    writer: anytype,
    result: DisplayResult,
    is_selected: bool,
    is_dimmed: bool,
    col_vis: ColumnVisibility,
    total_width: u16,
) !void {
    const row_bg = if (is_selected) Theme.SELECTION_BG else Theme.SURFACE;
    const text_fg = if (is_dimmed) Theme.FG_MUTED else (if (is_selected) Theme.FG_TEXT_STRONG else Theme.FG_TEXT);

    try writer.writeAll(row_bg ++ text_fg);

    var printed: usize = 0;

    // 1. # (8 cells)
    var num_buf: [16]u8 = undefined;
    const num_str = std.fmt.bufPrint(&num_buf, " {d:<7}", .{result.ordinal + 1}) catch " ?      ";
    try writer.writeAll(num_str);
    printed += 8;

    // Separator
    try writer.writeAll(row_bg ++ Theme.FG_BORDER ++ " │ " ++ row_bg ++ text_fg);
    printed += 3;

    // 2. Payload (col_vis.payload_width cells)
    const preview = result.payloadPreview();
    const cell_w = cells.width(preview);
    if (cell_w <= col_vis.payload_width) {
        try writer.writeAll(preview);
        try cells.spaces(writer, col_vis.payload_width - cell_w);
    } else {
        // Truncate by display-cell width, never through a UTF-8 sequence or escape
        var cur_cells: usize = 0;
        var end_byte: usize = 0;
        var it = std.unicode.Utf8View.initUnchecked(preview).iterator();
        while (it.nextCodepoint()) |cp| {
            const w: usize = if (cp >= 0x20 and cp <= 0x7E) 1 else (if (cp >= 0xA0) 1 else 1);
            if (cur_cells + w > col_vis.payload_width) break;
            cur_cells += w;
            end_byte = it.i;
        }
        try writer.writeAll(preview[0..end_byte]);
        if (col_vis.payload_width > cur_cells) {
            try cells.spaces(writer, col_vis.payload_width - cur_cells);
        }
    }
    printed += col_vis.payload_width;

    // 3. Pos (4 cells, if visible)
    if (col_vis.pos) {
        try writer.writeAll(row_bg ++ Theme.FG_BORDER ++ " │ " ++ row_bg ++ text_fg);
        printed += 3;
        if (result.position_index) |pos| {
            var pos_buf: [8]u8 = undefined;
            const p_str = std.fmt.bufPrint(&pos_buf, "{d:<4}", .{pos + 1}) catch " ?  ";
            try writer.writeAll(p_str);
        } else {
            try writer.writeAll("all ");
        }
        printed += 4;
    }

    // 4. Status (6 cells)
    try writer.writeAll(row_bg ++ Theme.FG_BORDER ++ " │ " ++ row_bg);
    printed += 3;
    if (result.outcome == .http and result.status != null) {
        const st = result.status.?;
        const st_color = if (is_dimmed)
            Theme.FG_MUTED
        else if (st >= 200 and st < 300)
            Theme.FG_SUCCESS
        else if (st >= 300 and st < 400)
            Theme.FG_INFO
        else if (st >= 400 and st < 500)
            Theme.FG_WARNING
        else
            Theme.FG_DANGER;

        try writer.writeAll(st_color);
        var st_buf: [8]u8 = undefined;
        const st_str = std.fmt.bufPrint(&st_buf, " {d}  ", .{st}) catch " ?    ";
        try writer.writeAll(st_str);
    } else {
        const err_color = if (is_dimmed) Theme.FG_MUTED else Theme.FG_DANGER;
        try writer.writeAll(err_color ++ " ERR  ");
    }
    try writer.writeAll(row_bg ++ text_fg);
    printed += 6;

    // 5. Length (8 cells, if visible)
    if (col_vis.length) {
        try writer.writeAll(row_bg ++ Theme.FG_BORDER ++ " │ " ++ row_bg ++ text_fg);
        printed += 3;
        if (result.response_body_length) |len| {
            var len_buf: [16]u8 = undefined;
            const len_str = std.fmt.bufPrint(&len_buf, "{d:>7} ", .{len}) catch "       ? ";
            try writer.writeAll(len_str);
        } else {
            try writer.writeAll("   —    ");
        }
        printed += 8;
    }

    // 6. Time (8 cells, if visible)
    if (col_vis.time) {
        try writer.writeAll(row_bg ++ Theme.FG_BORDER ++ " │ " ++ row_bg ++ text_fg);
        printed += 3;
        var time_buf: [16]u8 = undefined;
        const time_str: []const u8 = blk: {
            if (result.duration_ns < 1_000_000) {
                break :blk "<1 ms   ";
            } else if (result.duration_ns < 1_000_000_000) {
                const ms = result.duration_ns / 1_000_000;
                break :blk std.fmt.bufPrint(&time_buf, "{d:>5} ms", .{ms}) catch "    ? ms";
            } else {
                const total_cs = result.duration_ns / 10_000_000; // centiseconds
                const s = total_cs / 100;
                const cs = total_cs % 100;
                break :blk std.fmt.bufPrint(&time_buf, "{d:>3}.{d:0>2} s", .{ s, cs }) catch "   ? s  ";
            }
        };
        try cells.writePadded(writer, time_str, 8);
        printed += 8;
    }

    // 7. Δ (1 cell)
    try writer.writeAll(row_bg ++ Theme.FG_BORDER ++ " │ " ++ row_bg);
    printed += 3;

    const delta_color = if (is_dimmed)
        Theme.FG_MUTED
    else switch (result.diff_kind) {
        .transport_error => Theme.FG_DANGER,
        .status_changed => Theme.FG_WARNING,
        .length_outlier => Theme.FG_INFO,
        .body_changed => Theme.FG_ACCENT,
        .identical => Theme.FG_MUTED,
    };
    try writer.writeAll(delta_color);
    const sym_byte = [1]u8{result.diff_kind.symbol()};
    try writer.writeAll(&sym_byte);
    try writer.writeAll(row_bg ++ text_fg);
    printed += 1;

    if (total_width > printed) {
        try cells.spaces(writer, total_width - printed);
    }
}

test "Column collapse priority" {
    // Wide terminal: all visible
    const vis_wide = computeColumnVisibility(80);
    try std.testing.expect(vis_wide.pos);
    try std.testing.expect(vis_wide.time);
    try std.testing.expect(vis_wide.length);

    // Medium terminal (60 cols): pos hidden, time and length visible
    const vis_med = computeColumnVisibility(60);
    try std.testing.expect(!vis_med.pos);
    try std.testing.expect(vis_med.time);
    try std.testing.expect(vis_med.length);

    // Narrow terminal (50 cols): pos and time hidden, length visible
    const vis_narrow = computeColumnVisibility(50);
    try std.testing.expect(!vis_narrow.pos);
    try std.testing.expect(!vis_narrow.time);
    try std.testing.expect(vis_narrow.length);

    // Very narrow terminal (40 cols): pos, time, length all hidden. Mandatory columns remain.
    const vis_tiny = computeColumnVisibility(40);
    try std.testing.expect(!vis_tiny.pos);
    try std.testing.expect(!vis_tiny.time);
    try std.testing.expect(!vis_tiny.length);
    try std.testing.expect(vis_tiny.payload_width >= 12);
}

