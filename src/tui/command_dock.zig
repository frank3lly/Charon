const std = @import("std");
const theme = @import("theme.zig");
const Theme = theme.Theme;
const action_bar = @import("action_bar.zig");
const ActionItem = action_bar.ActionItem;
const vim = @import("vim.zig");
const cells = @import("cells.zig");
const command_mod = @import("command.zig");

pub const max_command_bytes: usize = 512;

pub const CommandDock = struct {
    input_buf: [max_command_bytes]u8 = undefined,
    input_len: usize = 0,
    cursor_byte_offset: usize = 0,
    selected_suggestion: ?usize = null,

    pub fn init() CommandDock {
        return .{
            .input_buf = undefined,
            .input_len = 0,
            .cursor_byte_offset = 0,
            .selected_suggestion = null,
        };
    }

    pub fn getText(self: *const CommandDock) []const u8 {
        return self.input_buf[0..self.input_len];
    }

    pub fn setText(self: *CommandDock, text: []const u8) void {
        const len = @min(text.len, max_command_bytes);
        @memcpy(self.input_buf[0..len], text[0..len]);
        self.input_len = len;
        self.cursor_byte_offset = len;
        self.selected_suggestion = null;
    }

    pub fn appendChar(self: *CommandDock, ch: u21) void {
        var buf: [4]u8 = undefined;
        const len = if (ch < 128) blk: {
            buf[0] = @intCast(ch);
            break :blk @as(usize, 1);
        } else std.unicode.utf8Encode(ch, &buf) catch return;

        if (self.input_len + len > max_command_bytes) return;

        if (self.cursor_byte_offset < self.input_len) {
            std.mem.copyBackwards(u8, self.input_buf[self.cursor_byte_offset + len .. self.input_len + len], self.input_buf[self.cursor_byte_offset..self.input_len]);
        }
        @memcpy(self.input_buf[self.cursor_byte_offset .. self.cursor_byte_offset + len], buf[0..len]);
        self.input_len += len;
        self.cursor_byte_offset += len;
        self.selected_suggestion = null;
    }

    pub fn backspace(self: *CommandDock) void {
        if (self.cursor_byte_offset == 0) return;
        var prev_start = self.cursor_byte_offset - 1;
        while (prev_start > 0 and (self.input_buf[prev_start] & 0xC0) == 0x80) {
            prev_start -= 1;
        }
        const char_len = self.cursor_byte_offset - prev_start;
        if (self.cursor_byte_offset < self.input_len) {
            std.mem.copyForwards(u8, self.input_buf[prev_start .. self.input_len - char_len], self.input_buf[self.cursor_byte_offset..self.input_len]);
        }
        self.input_len -= char_len;
        self.cursor_byte_offset = prev_start;
        self.selected_suggestion = null;
    }

    pub fn deleteForward(self: *CommandDock) void {
        if (self.cursor_byte_offset >= self.input_len) return;
        const len = std.unicode.utf8ByteSequenceLength(self.input_buf[self.cursor_byte_offset]) catch 1;
        if (self.cursor_byte_offset + len < self.input_len) {
            std.mem.copyForwards(u8, self.input_buf[self.cursor_byte_offset .. self.input_len - len], self.input_buf[self.cursor_byte_offset + len .. self.input_len]);
        }
        self.input_len -= len;
        self.selected_suggestion = null;
    }

    pub fn cursorLeft(self: *CommandDock) void {
        if (self.cursor_byte_offset == 0) return;
        var prev_start = self.cursor_byte_offset - 1;
        while (prev_start > 0 and (self.input_buf[prev_start] & 0xC0) == 0x80) {
            prev_start -= 1;
        }
        self.cursor_byte_offset = prev_start;
    }

    pub fn cursorRight(self: *CommandDock) void {
        if (self.cursor_byte_offset >= self.input_len) return;
        const len = std.unicode.utf8ByteSequenceLength(self.input_buf[self.cursor_byte_offset]) catch 1;
        self.cursor_byte_offset = @min(self.input_len, self.cursor_byte_offset + len);
    }

    pub fn cursorHome(self: *CommandDock) void {
        if (self.input_len > 0 and (self.input_buf[0] == '/' or self.input_buf[0] == ':')) {
            self.cursor_byte_offset = 1;
        } else {
            self.cursor_byte_offset = 0;
        }
    }

    pub fn cursorEnd(self: *CommandDock) void {
        self.cursor_byte_offset = self.input_len;
    }

    pub fn clear(self: *CommandDock) void {
        self.input_len = 0;
        self.cursor_byte_offset = 0;
        self.selected_suggestion = null;
    }
};

/// Collects matching suggestions for current mode and query using the unified command registry
pub fn getSuggestions(
    mode: vim.Mode,
    query: []const u8,
    ctx: command_mod.ActionContext,
    out: []ActionItem,
) usize {
    if (mode != .action and mode != .command) return 0;
    const sigil: u8 = if (mode == .action) '/' else ':';
    var entries: [command_mod.max_suggestions]command_mod.RegistryEntry = undefined;
    const q_clean = if (query.len > 0 and (query[0] == '/' or query[0] == ':')) query[1..] else query;
    const count = command_mod.getSuggestions(sigil, q_clean, ctx, &entries);

    var i: usize = 0;
    while (i < count and i < out.len) : (i += 1) {
        const ent = entries[i];
        out[i] = .{
            .command = ent.usage,
            .label = ent.name,
            .shortcut = ent.shortcut orelse "",
            .description = ent.summary,
            .scope = if (ent.sigil == '/') .workspace else .global,
            .is_destructive = (ent.id == .intercept_drop or ent.id == .sessions_clear),
        };
    }
    return i;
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
        // The input buffer carries its own sigil ('/' or ':') because the
        // parser needs it; the prompt symbol already shows the mode, so skip
        // the duplicated first byte instead of rendering ": :docs".
        var visible_text = input_text;
        if ((mode == .action and visible_text.len > 0 and visible_text[0] == '/') or
            (mode == .command and visible_text.len > 0 and visible_text[0] == ':'))
        {
            visible_text = visible_text[1..];
        }
        const max_input = if (width > 45) width - 45 else (if (width > printed_cols) width - printed_cols else 0);
        const visible_len = @min(visible_text.len, max_input);
        try writer.writeAll(Theme.FG_TEXT_STRONG ++ Theme.BOLD);
        try writer.writeAll(visible_text[0..visible_len]);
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

/// Renders the suggestion block as in-stream frame rows (Spec 504 §3.1).
/// Each row is written top-to-bottom with a trailing newline so the dock can
/// be drawn immediately after. No absolute cursor positioning: the block is
/// part of the frame, which is what keeps the dock visible on every redraw.
pub fn renderSuggestionsOverlay(
    writer: anytype,
    width: u16,
    suggestions: []const ActionItem,
    selected_index: ?usize,
) !void {
    if (suggestions.len == 0) return;

    var i: usize = 0;
    while (i < suggestions.len) : (i += 1) {
        const item = suggestions[i];
        const is_selected = if (selected_index) |sel| (i == sel) else false;
        const row_bg = if (is_selected) Theme.SELECTION_BG else Theme.SURFACE_RAISED;

        try writer.writeAll(row_bg);

        // Columns: command (accent-strong), description (text), scope (muted).
        // Clip each column to a fixed display width so a long usage string can
        // never wrap and corrupt the block (Spec 504 §3.2).
        const scope_str = switch (item.scope) {
            .workspace => "WORKSPACE",
            .global => "GLOBAL",
            .plugin => "PLUGIN",
        };

        const cmd_w: usize = 20;
        const desc_w: usize = if (width > 40) @as(usize, width) - 40 else 10;
        const scope_w: usize = 10;

        try writer.writeAll(Theme.FG_ACCENT_STRONG ++ Theme.BOLD ++ " ");
        const cmd_written = try cells.writeClipped(writer, item.command, cmd_w);
        try writer.writeAll(Theme.RESET ++ row_bg);
        if (cmd_written < cmd_w) try cells.spaces(writer, cmd_w - cmd_written);
        try writer.writeAll(" " ++ Theme.FG_TEXT);
        const desc_written = try cells.writeClipped(writer, item.description, desc_w);
        try writer.writeAll(Theme.RESET ++ row_bg);
        if (desc_written < desc_w) try cells.spaces(writer, desc_w - desc_written);
        try writer.writeAll(" " ++ Theme.FG_MUTED);
        const scope_written = try cells.writeClipped(writer, scope_str, scope_w);
        try writer.writeAll(Theme.RESET ++ row_bg);
        if (scope_written < scope_w) try cells.spaces(writer, scope_w - scope_written);
        try writer.writeAll(" ");

        // Pad the remainder of the row so the block has clean edges.
        const printed: usize = 1 + cmd_w + 1 + desc_w + 1 + scope_w + 1;
        if (width > printed) {
            try cells.spaces(writer, width - printed);
        }
        try writer.writeAll(Theme.RESET ++ "\r\n");
    }
}
