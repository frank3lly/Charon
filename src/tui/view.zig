const std = @import("std");
const Event = @import("../event/event.zig").Event;

pub const ANSI = struct {
    pub const RESET = "\x1b[0m";
    pub const BOLD = "\x1b[1m";
    pub const DIM = "\x1b[2m";
    pub const INVERT = "\x1b[7m";
    pub const CLEAR_SCREEN = "\x1b[2J";
    pub const CURSOR_HOME = "\x1b[H";

    pub const FG_BLACK = "\x1b[30m";
    pub const FG_RED = "\x1b[31m";
    pub const FG_GREEN = "\x1b[32m";
    pub const FG_YELLOW = "\x1b[33m";
    pub const FG_BLUE = "\x1b[34m";
    pub const FG_MAGENTA = "\x1b[35m";
    pub const FG_CYAN = "\x1b[36m";
    pub const FG_WHITE = "\x1b[37m";

    pub const BG_BLUE = "\x1b[44m";
    pub const BG_DARK = "\x1b[48;5;236m";

    pub fn statusColor(code: ?u16) []const u8 {
        const c = code orelse return FG_YELLOW;
        if (c >= 200 and c < 300) return FG_GREEN;
        if (c >= 300 and c < 400) return FG_CYAN;
        if (c >= 400 and c < 500) return FG_YELLOW;
        if (c >= 500) return FG_RED;
        return FG_WHITE;
    }
};

pub fn formatSize(buf: []u8, bytes: u64) []const u8 {
    if (bytes < 1024) {
        return std.fmt.bufPrint(buf, "{d}B", .{bytes}) catch "0B";
    } else if (bytes < 1024 * 1024) {
        const kb = @as(f64, @floatFromInt(bytes)) / 1024.0;
        return std.fmt.bufPrint(buf, "{d:.1}K", .{kb}) catch "0K";
    } else {
        const mb = @as(f64, @floatFromInt(bytes)) / (1024.0 * 1024.0);
        return std.fmt.bufPrint(buf, "{d:.1}M", .{mb}) catch "0M";
    }
}

pub fn renderFrame(
    writer: anytype,
    cols: u16,
    rows: u16,
    port: u16,
    events: []const Event,
    selected_idx: usize,
    scroll_offset: usize,
) !void {
    _ = cols;
    // 1. Move cursor to top-left
    try writer.writeAll(ANSI.CURSOR_HOME);

    // 2. Render Top Header Bar
    try writer.print(ANSI.BG_BLUE ++ ANSI.FG_WHITE ++ ANSI.BOLD ++
        "  Charon v0.1.0  |  Port: {d}  |  Status: Listening" ++
        ANSI.RESET ++ "\r\n", .{port});

    // 3. Render Table Column Headers
    try writer.writeAll(ANSI.BOLD ++
        "   #   │ Method  │ Status │ Host                 │ Path                           │ Size  " ++
        ANSI.RESET ++ "\r\n");

    // 4. Render Table Rows
    const usable_rows = if (rows > 4) rows - 4 else 1;
    const end_idx = @min(events.len, scroll_offset + usable_rows);

    var current_row: usize = 0;
    if (scroll_offset < events.len) {
        for (events[scroll_offset..end_idx], scroll_offset..end_idx) |*ev, idx| {
            const is_selected = (idx == selected_idx);
            const prefix = if (is_selected) ANSI.INVERT else "";
            const suffix = if (is_selected) ANSI.RESET else "";
            const stat_color = ANSI.statusColor(ev.status);

            var status_str: [8]u8 = undefined;
            const stat_display = if (ev.status) |s|
                std.fmt.bufPrint(&status_str, "{d}", .{s}) catch "---"
            else
                "---";

            var size_str: [16]u8 = undefined;
            const size_display = formatSize(&size_str, ev.res_body_len);

            try writer.print("{s} {d:<5}│ {s:<7} │ {s}{s:<6}" ++ ANSI.RESET ++ "{s} │ {s:<20} │ {s:<30} │ {s:<5} {s}\r\n", .{
                prefix,
                ev.id,
                ev.getMethod(),
                stat_color,
                stat_display,
                prefix,
                ev.getHost(),
                ev.getPath(),
                size_display,
                suffix,
            });
            current_row += 1;
        }
    }

    // Fill empty rows if needed
    while (current_row < usable_rows) : (current_row += 1) {
        try writer.writeAll("       │         │        │                      │                                │       \r\n");
    }

    // 5. Render Bottom Status Bar
    const total_events = events.len;
    const current_sel = if (total_events > 0) selected_idx + 1 else 0;
    try writer.print(ANSI.BG_DARK ++ ANSI.FG_WHITE ++
        " NORMAL │ Events: {d:<5} │ Selected: {d}/{d} │ [j/k: Scroll, g/G: Jump, q: Quit] " ++
        ANSI.RESET, .{ total_events, current_sel, total_events });
}
