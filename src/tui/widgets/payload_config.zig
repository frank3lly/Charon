const std = @import("std");
const theme = @import("../theme.zig");
const Theme = theme.Theme;
const cells = @import("../cells.zig");
const model_mod = @import("../../fuzzer/model.zig");
const FuzzerModel = model_mod.FuzzerModel;

pub fn render(
    writer: anytype,
    model: *const FuzzerModel,
    selected_field: u3,
    width: u16,
    height: u16,
    focused: bool,
) !void {
    if (width == 0 or height == 0) return;

    var row: u16 = 0;
    while (row < height) : (row += 1) {
        if (row >= 7) {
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
