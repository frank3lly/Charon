const std = @import("std");
const theme = @import("../theme.zig");
const Theme = theme.Theme;
const cells = @import("../cells.zig");
const model_mod = @import("../../fuzzer/model.zig");
const FuzzerModel = model_mod.FuzzerModel;

/// Spec 401: slot summary line for a per-position payload source, e.g.
/// "Pos 2: Wordlist users.txt (1000)". Rendered under the fixed fields.
fn slotSummary(buf: []u8, slot_index: usize, cfg: *const model_mod.PayloadConfig) []const u8 {
    return switch (cfg.*) {
        .wordlist => |wl| blk: {
            const path = wl.path orelse "(wordlist)";
            const n: u64 = if (wl.indexed) |*idx| idx.count() else 0;
            break :blk std.fmt.bufPrint(buf, "Pos {d}: Wordlist {s} ({d})", .{ slot_index + 1, path, n }) catch "Pos: wordlist";
        },
        .numeric_range => |n| std.fmt.bufPrint(buf, "Pos {d}: Range {d}..{d} step {d} ({d})", .{ slot_index + 1, n.start, n.end, n.step, n.count() }) catch "Pos: range",
        .charset => |c| std.fmt.bufPrint(buf, "Pos {d}: Charset len {d}..{d} ({d})", .{ slot_index + 1, c.min_length, c.max_length, c.count() }) catch "Pos: charset",
    };
}

pub fn render(
    writer: anytype,
    model: *const FuzzerModel,
    selected_field: u3,
    width: u16,
    height: u16,
    focused: bool,
    first_row: u16,
) !void {
    if (width == 0 or height == 0) return;

    // Fixed fields occupy rows 0..6; multi-list types use the remaining
    // rows for per-position slot summaries (Spec 401 §3.9), one row per
    // slot, fields rendered exactly once.
    const fixed_rows: u16 = 7;

    var row: u16 = first_row;
    const end_row: u16 = first_row + height;
    while (row < end_row) : (row += 1) {
        if (row >= fixed_rows) {
            // Slot summary region.
            if (model.attack_type.isMultiList()) {
                const pos_count = model.positionCount() orelse 0;
                const slot_idx: usize = @intCast(row - fixed_rows);
                if (slot_idx < pos_count) {
                    try writer.writeAll(Theme.SURFACE);
                    try writer.writeAll(Theme.FG_MUTED ++ "  ");
                    var printed: usize = 2;
                    if (model.payload_slots[slot_idx]) |*cfg| {
                        var summary_buf: [128]u8 = undefined;
                        const summary = slotSummary(&summary_buf, slot_idx, cfg);
                        try writer.writeAll(Theme.FG_TEXT);
                        const written = try cells.writeClipped(writer, summary, width -| printed);
                        printed += written;
                    } else {
                        const empty = "(empty — run /payloads to arm this position)";
                        try writer.writeAll(Theme.FG_MUTED);
                        const written = try cells.writeClipped(writer, empty, width -| printed);
                        printed += written;
                    }
                    if (width > printed) {
                        try cells.spaces(writer, width - printed);
                    }
                    try writer.writeAll(Theme.RESET);
                    continue;
                }
            }
            try writer.writeAll(Theme.SURFACE);
            try cells.spaces(writer, width);
            continue;
        }

        const field_idx: u3 = @intCast(row);
        const is_selected = focused and (field_idx == selected_field);
        const row_bg = if (is_selected) Theme.SELECTION_BG else Theme.SURFACE;

        try writer.writeAll(row_bg);

        // Marker: "› " if selected, "  " otherwise
        const marker = if (is_selected) "› " else "  ";
        try writer.writeAll(if (is_selected) Theme.FG_ACCENT_STRONG ++ Theme.BOLD else Theme.FG_MUTED);
        try writer.writeAll(marker);
        var printed: usize = 2;

        // Label
        const label_str = switch (field_idx) {
            0 => "Attack type:     ",
            1 => "Payload source:  ",
            2 => "Source config:   ",
            3 => "Concurrency:     ",
            4 => "Delay:           ",
            5 => "Request timeout: ",
            6 => "Planned requests:",
            else => unreachable,
        };
        try writer.writeAll(Theme.FG_MUTED);
        try writer.writeAll(label_str);
        printed += label_str.len;

        // Value
        var val_buf: [128]u8 = undefined;
        const val_str: []const u8 = switch (field_idx) {
            0 => model.attack_type.label(),
            1 => model.payload_kind.label(),
            2 => switch (model.payload_config) {
                .wordlist => |wl| if (wl.path) |p| p else "(not set)",
                .numeric_range => |nr| std.fmt.bufPrint(&val_buf, "{d}..{d} (step {d})", .{ nr.start, nr.end, nr.step }) catch "0..100",
                .charset => |cs| std.fmt.bufPrint(&val_buf, "{s} ({d}..{d})", .{ cs.symbols_utf8, cs.min_length, cs.max_length }) catch "a-z",
            },
            3 => std.fmt.bufPrint(&val_buf, "{d} workers", .{model.concurrency}) catch "10",
            4 => std.fmt.bufPrint(&val_buf, "{d} ms", .{model.delay_ms}) catch "0 ms",
            5 => std.fmt.bufPrint(&val_buf, "{d} ms", .{model.request_timeout_ms}) catch "30000 ms",
            6 => std.fmt.bufPrint(&val_buf, "{d}", .{model.results.committed_snapshot}) catch "0",
            else => unreachable,
        };

        try writer.writeAll(Theme.FG_TEXT_STRONG);
        if (is_selected) try writer.writeAll(Theme.BOLD);
        const written_val = try cells.writeClipped(writer, val_str, width -| printed);
        printed += written_val;

        // Fill remainder of row
        if (width > printed) {
            try cells.spaces(writer, width - printed);
        }
        try writer.writeAll(Theme.RESET);
    }
}
