const std = @import("std");
const theme = @import("theme.zig");
const Theme = theme.Theme;
const cells = @import("cells.zig");

pub const Tab = enum(u8) {
    dashboard = 1,
    proxy = 2,
    repeater = 3,
    fuzzer = 4,
    settings = 5,
    /// Spec 507: on-demand Docs workspace, opened with ':docs'. Not part of
    /// the default five; the module bar shows it only while it is open.
    docs = 6,

    pub fn name(self: Tab) []const u8 {
        return switch (self) {
            .dashboard => "Dashboard",
            .proxy => "Proxy",
            .repeater => "Repeater 1",
            .fuzzer => "Fuzzer",
            .settings => "Settings",
            .docs => "Docs",
        };
    }

    pub fn actionLabel(self: Tab) []const u8 {
        return switch (self) {
            .dashboard => "DASHBOARD",
            .proxy => "PROXY",
            .repeater => "REPEATER 1",
            .fuzzer => "FUZZER",
            .settings => "SETTINGS",
            .docs => "DOCS",
        };
    }
};

pub const TabSpan = struct {
    x: usize,
    width: usize,
};

/// Column span of the Repeater tab rectangle (including its internal padding,
/// excluding the following separator) for the current module-bar geometry.
pub fn repeaterTabSpan(width: u16, repeater_instance: usize) TabSpan {
    var x: usize = if (width >= 100) " CHARON ".len + 1 else 0;
    x += "Dashboard".len + 5;
    x += "Proxy".len + 5;
    var name_buf: [24]u8 = undefined;
    const name = std.fmt.bufPrint(&name_buf, "Repeater {d}", .{repeater_instance}) catch "Repeater 1";
    return .{ .x = x, .width = name.len + 4 };
}

pub const repeater_slot_count: usize = 6;

/// Second module-bar row shown while more than one Repeater instance exists:
/// a six-slot strip aligned with and exactly as wide as the Repeater tab.
/// Existing instances are filled (selected brighter); empty slots are hollow.
pub fn renderRepeaterStrip(
    writer: anytype,
    width: u16,
    repeater_instance: usize,
    repeater_total: usize,
) !void {
    const total_cols: usize = width;
    const span = repeaterTabSpan(width, repeater_instance);
    const start = @min(span.x, total_cols);
    const strip_w = @min(span.width, total_cols - start);
    const selected_index: usize = if (repeater_instance > 0) repeater_instance - 1 else 0;
    const window_start: usize = if (selected_index >= repeater_slot_count)
        selected_index - (repeater_slot_count - 1)
    else
        0;

    try writer.writeAll(Theme.SURFACE_RAISED);
    try cells.spaces(writer, start);
    if (strip_w > 0) {
        const gap: usize = if (strip_w >= 11) 1 else 0;
        var slot_w: usize = if (strip_w >= 11) @max(1, (strip_w - 5) / repeater_slot_count) else @max(1, strip_w / repeater_slot_count);
        var visible_slots: usize = repeater_slot_count;
        var slots_w = slot_w * repeater_slot_count + gap * (repeater_slot_count - 1);
        if (slots_w > strip_w) {
            visible_slots = @min(repeater_slot_count, strip_w);
            slot_w = 1;
            slots_w = visible_slots;
        }
        const pad_left = if (strip_w > slots_w) (strip_w - slots_w) / 2 else 0;
        const pad_right = strip_w -| pad_left -| slots_w;
        try cells.spaces(writer, pad_left);

        var slot_i: usize = 0;
        while (slot_i < visible_slots) : (slot_i += 1) {
            if (slot_i > 0 and gap > 0) try cells.spaces(writer, gap);
            const instance_index = window_start + slot_i;
            const lit = instance_index < repeater_total;
            const selected = lit and instance_index == selected_index;
            if (selected) {
                try writer.writeAll(Theme.FG_ACCENT_STRONG ++ Theme.BOLD);
            } else if (lit) {
                try writer.writeAll(Theme.FG_ACCENT);
            } else {
                try writer.writeAll(Theme.FG_BORDER_STRONG);
            }
            const glyph: []const u8 = if (lit) "▬" else "▭";
            var g: usize = 0;
            while (g < slot_w) : (g += 1) try writer.writeAll(glyph);
            try writer.writeAll(Theme.RESET ++ Theme.SURFACE_RAISED);
        }
        try cells.spaces(writer, pad_right);
    }
    if (total_cols > start + strip_w) try cells.spaces(writer, total_cols - start - strip_w);
    try writer.writeAll(Theme.RESET);
}

/// Renders Row 1: Module Bar (Brand, Consecutive Tabs 1-5, Listener Status)
pub fn renderModuleBar(writer: anytype, width: u16, active_tab: Tab, port: u16, is_listening: bool, repeater_instance: usize, docs_open: bool) !void {
    var printed_cols: usize = 0;
    try writer.writeAll(Theme.SURFACE_RAISED);

    // 1. Brand: CHARON in bold accent (hidden below 100 cols to reserve room for tabs)
    if (width >= 100) {
        const brand = " CHARON ";
        try writer.writeAll(Theme.FG_ACCENT_STRONG ++ Theme.BOLD ++ brand ++ Theme.RESET ++ Theme.SURFACE_RAISED);
        try writer.writeAll(Theme.FG_BORDER_STRONG ++ "│" ++ Theme.RESET ++ Theme.SURFACE_RAISED);
        printed_cols += brand.len + 1;
    }

    // 2. Tabs 1 to 5 (plus the optional Docs tab, Spec 507)
    inline for (std.meta.tags(Tab)) |tab| {
        // The Docs tab appears only while the workspace is open. The guard is
        // an if/else rather than `continue` because `docs_open` is runtime
        // state and cannot drive comptime control flow inside inline for.
        if (tab != .docs or docs_open) {
            const is_active = (tab == active_tab);
            const tab_bg = if (is_active) Theme.SURFACE_ACTIVE else Theme.SURFACE_RAISED;
            const text_fg = if (is_active) Theme.FG_TEXT_STRONG ++ Theme.BOLD ++ Theme.UNDERLINE else Theme.FG_TEXT;
            const key_num = @intFromEnum(tab);

            var rep_name_buf: [32]u8 = undefined;
            const tab_display_name: []const u8 = if (tab == .repeater)
                std.fmt.bufPrint(&rep_name_buf, "Repeater {d}", .{repeater_instance}) catch "Repeater 1"
            else
                tab.name();

            try writer.writeAll(tab_bg);
            try writer.print(" {s}{d}{s} {s}{s} ", .{
                Theme.FG_MUTED,
                key_num,
                Theme.RESET ++ tab_bg,
                text_fg,
                tab_display_name,
            });
            try writer.writeAll(Theme.RESET ++ Theme.SURFACE_RAISED ++ Theme.FG_BORDER ++ "│" ++ Theme.RESET ++ Theme.SURFACE_RAISED);

            printed_cols += 1 + 1 + 1 + tab_display_name.len + 1 + 1; // " N Tab │"
        }
    }

    // 3. Listener state on far right
    var listener_buf: [32]u8 = undefined;
    const symbol = if (is_listening) "● " else "○ ";
    const text_state = if (is_listening) "LISTENING " else "STOPPED ";
    const full_listener = std.fmt.bufPrint(&listener_buf, "{s}{s}:{d} ", .{ symbol, text_state, port }) catch "● :8080";
    const needed_full = cells.width(full_listener) + 2;

    const sym_color = if (is_listening) Theme.FG_SUCCESS else Theme.FG_MUTED;

    if (width > printed_cols + needed_full) {
        const pad = width - printed_cols - needed_full;
        for (0..pad) |_| {
            try writer.writeByte(' ');
        }
        try writer.writeAll(Theme.FG_BORDER ++ "│ " ++ Theme.RESET ++ Theme.SURFACE_RAISED);
        try writer.writeAll(sym_color);
        try writer.writeAll(symbol);
        try writer.writeAll(Theme.RESET ++ Theme.SURFACE_RAISED ++ Theme.FG_MUTED);
        try writer.writeAll(text_state);
        try writer.print(Theme.FG_TEXT_STRONG ++ Theme.BOLD ++ ":{d} " ++ Theme.RESET, .{port});
    } else {
        // Compact listener: symbol + port
        var compact_buf: [16]u8 = undefined;
        const compact_listener = std.fmt.bufPrint(&compact_buf, "{s}:{d} ", .{ symbol, port }) catch "● :8080 ";
        const needed_compact = cells.width(compact_listener) + 2;
        if (width > printed_cols + needed_compact) {
            try cells.spaces(writer, width - printed_cols - needed_compact);
        }
        try writer.writeAll(Theme.FG_BORDER ++ "│ " ++ Theme.RESET ++ Theme.SURFACE_RAISED);
        try writer.writeAll(sym_color);
        try writer.writeAll(symbol);
        try writer.print(Theme.FG_TEXT_STRONG ++ Theme.BOLD ++ ":{d} " ++ Theme.RESET, .{port});
    }
}
