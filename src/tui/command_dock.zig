const std = @import("std");
const theme = @import("theme.zig");
const Theme = theme.Theme;
const action_bar = @import("action_bar.zig");
const ActionItem = action_bar.ActionItem;
const vim = @import("vim.zig");
const cells = @import("cells.zig");

pub const CommandDock = struct {
    input_buf: [128]u8 = undefined,
    input_len: usize = 0,
    selected_suggestion: usize = 0,

    pub fn init() CommandDock {
        return .{
            .input_buf = undefined,
            .input_len = 0,
            .selected_suggestion = 0,
        };
    }

    pub fn getText(self: *const CommandDock) []const u8 {
        return self.input_buf[0..self.input_len];
    }

    pub fn setText(self: *CommandDock, text: []const u8) void {
        const len = @min(text.len, self.input_buf.len);
        @memcpy(self.input_buf[0..len], text[0..len]);
        self.input_len = len;
        self.selected_suggestion = 0;
    }

    pub fn appendChar(self: *CommandDock, ch: u21) void {
        if (ch < 128) {
            if (self.input_len < self.input_buf.len) {
                self.input_buf[self.input_len] = @intCast(ch);
                self.input_len += 1;
                self.selected_suggestion = 0;
            }
        } else {
            var buf: [4]u8 = undefined;
            const len = std.unicode.utf8Encode(ch, &buf) catch return;
            if (self.input_len + len <= self.input_buf.len) {
                @memcpy(self.input_buf[self.input_len .. self.input_len + len], buf[0..len]);
                self.input_len += len;
                self.selected_suggestion = 0;
            }
        }
    }

    pub fn backspace(self: *CommandDock) void {
        if (self.input_len > 0) {
            self.input_len -= 1;
            self.selected_suggestion = 0;
        }
    }

    pub fn clear(self: *CommandDock) void {
        self.input_len = 0;
        self.selected_suggestion = 0;
    }
};

/// Collects matching suggestions for current mode and query
pub fn getSuggestions(
    mode: vim.Mode,
    query: []const u8,
    proxy_state: action_bar.ProxyState,
    workspace_label: []const u8,
    out: []ActionItem,
) usize {
    var count: usize = 0;

    if (mode == .action) {
        const actions: []const ActionItem = if (std.mem.startsWith(u8, workspace_label, "REPEATER"))
            &action_bar.REPEATER_ACTIONS
        else
            action_bar.getProxyActions(proxy_state);
        for (actions) |act| {
            if (count >= out.len) break;
            if (query.len <= 1 or std.mem.indexOf(u8, act.command, query) != null) {
                out[count] = act;
                count += 1;
            }
        }
    } else if (mode == .command) {
        for (action_bar.GLOBAL_COMMANDS) |cmd| {
            if (count >= out.len) break;
            if (query.len <= 1 or std.mem.indexOf(u8, cmd.command, query) != null) {
                out[count] = cmd;
                count += 1;
            }
        }
    }

    return count;
}

pub fn renderDockRow(
    writer: anytype,
    width: u16,
    mode: vim.Mode,
    input_text: []const u8,
    match_current: usize,
    match_total: usize,
) !void {
    var printed_cols: usize = 0;
    try writer.writeAll(Theme.BG);

    if (mode == .search) {
        // Search mode: starts directly with /find <query>
        try writer.writeAll(" ");
        printed_cols += 1;
        const max_len = if (width > 20) width - 20 else (if (width > printed_cols) width - printed_cols else 0);
        const visible_len = @min(input_text.len, max_len);
        try writer.writeAll(Theme.FG_TEXT_STRONG ++ Theme.BOLD);
        try writer.writeAll(input_text[0..visible_len]);
        try writer.writeAll(Theme.RESET ++ Theme.BG);
        printed_cols += visible_len;

        // Right match indicator e.g. 2/3
        if (match_total > 0) {
            var m_buf: [32]u8 = undefined;
            const m_str = std.fmt.bufPrint(&m_buf, "{d}/{d}", .{ match_current, match_total }) catch "";
            if (width > printed_cols + m_str.len + 2) {
                const pad = width - printed_cols - m_str.len - 1;
                for (0..pad) |_| try writer.writeByte(' ');
                try writer.print("{s}{s}{s} ", .{ Theme.FG_ACCENT_STRONG ++ Theme.BOLD, m_str, Theme.RESET ++ Theme.BG });
            }
        } else {
            if (width > printed_cols) {
                for (0..(width - printed_cols)) |_| try writer.writeByte(' ');
            }
        }
        try writer.writeAll(Theme.RESET);
        return;
    }

    const prompt_str = switch (mode) {
        .normal => "›",
        .action => "/",
        .command => ":",
        else => "›",
    };

    // Prompt symbol in bold accent-strong
    try writer.print(" {s}{s}{s} ", .{
        Theme.FG_ACCENT_STRONG ++ Theme.BOLD,
        prompt_str,
        Theme.RESET ++ Theme.BG,
    });
    printed_cols += 3;

    if (mode == .normal and input_text.len == 0) {
        const placeholder = "Type / for workspace actions or : for global commands";
        const max_pl = if (width > 42) width - 42 else (if (width > printed_cols) width - printed_cols else 0);
        const pl_len = @min(placeholder.len, max_pl);
        try writer.writeAll(Theme.FG_MUTED);
        try writer.writeAll(placeholder[0..pl_len]);
        try writer.writeAll(Theme.RESET ++ Theme.BG);
        printed_cols += pl_len;
    } else {
        const visible_len = @min(input_text.len, if (width > 45) width - 45 else (if (width > printed_cols) width - printed_cols else 0));
        try writer.writeAll(Theme.FG_TEXT_STRONG ++ Theme.BOLD);
        try writer.writeAll(input_text[0..visible_len]);
        try writer.writeAll(Theme.RESET ++ Theme.BG);
        printed_cols += visible_len;
    }

    // Right hint (hidden below 80 cols per compact contract)
    const hint = "/ contextual · : global · Esc cancel";
    const hint_width = cells.width(hint);
    if (width >= 100 and width > printed_cols + hint_width + 2) {
        const pad = width - printed_cols - hint_width - 1;
        for (0..pad) |_| {
            try writer.writeByte(' ');
        }
        try writer.writeAll(Theme.FG_MUTED);
        try writer.writeAll(hint);
        try writer.writeByte(' ');
        try writer.writeAll(Theme.RESET);
    } else {
        if (width > printed_cols) {
            for (0..(width - printed_cols)) |_| {
                try writer.writeByte(' ');
            }
        }
        try writer.writeAll(Theme.RESET);
    }
}

/// Renders the upward expanding suggestions overlay box directly above the dock
pub fn renderSuggestionsOverlay(
    writer: anytype,
    width: u16,
    dock_row: u16, // terminal row of Row 5 (1-indexed)
    suggestions: []const ActionItem,
    selected_index: usize,
) !void {
    if (suggestions.len == 0) return;

    const max_show: usize = @min(suggestions.len, 6);
    var i: usize = 0;
    while (i < max_show) : (i += 1) {
        const item = suggestions[i];
        const is_selected = (i == selected_index);
        const row_bg = if (is_selected) Theme.SELECTION_BG else Theme.SURFACE_RAISED;

        // Position cursor on row above dock: (dock_row - max_show + i)
        // Ensure row is at least 3 (inside workspace)
        const target_row = (dock_row - 1) - @as(u16, @intCast(max_show - 1 - i));
        try writer.print("\x1b[{d};1H", .{target_row});

        try writer.writeAll(row_bg);

        // Columns: Command (accent-strong), Description (text), Scope (muted)
        const scope_str = if (item.scope == .workspace) "WORKSPACE" else "GLOBAL";

        try writer.print(" {s}{s:<16}{s} {s}{s:<40}{s} {s}{s:>10}{s} ", .{
            Theme.FG_ACCENT_STRONG ++ Theme.BOLD,
            item.command,
            Theme.RESET ++ row_bg,
            Theme.FG_TEXT,
            item.description,
            Theme.RESET ++ row_bg,
            Theme.FG_MUTED,
            scope_str,
            Theme.RESET ++ row_bg,
        });

        const printed = 1 + 16 + 1 + 40 + 1 + 10 + 1;
        if (width > printed) {
            for (0..(width - printed)) |_| {
                try writer.writeByte(' ');
            }
        }
        try writer.writeAll(Theme.RESET);
    }
}
