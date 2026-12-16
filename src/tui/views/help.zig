const std = @import("std");
const theme = @import("../theme.zig");
const Theme = theme.Theme;
const cells = @import("../cells.zig");
const layout_mod = @import("../layout.zig");
const Rect = layout_mod.Rect;
const help_mod = @import("../../help/mod.zig");
const HelpTopic = help_mod.HelpTopic;

/// Calculates total displayable lines for a help topic.
pub fn getTopicLineCount(topic: *const HelpTopic) usize {
    var count: usize = 3; // Title, summary, separator
    var it = std.mem.splitScalar(u8, topic.body, '\n');
    while (it.next()) |_| {
        count += 1;
    }
    return count;
}

/// Computes the maximum scroll offset given the workspace viewport height.
pub fn computeMaxScroll(topic: *const HelpTopic, viewport_height: u16) usize {
    const total = getTopicLineCount(topic);
    if (total > viewport_height) {
        return total - viewport_height;
    }
    return 0;
}

/// Renders the help topic view inside the workspace rectangle.
pub fn renderHelpView(
    writer: anytype,
    rect: Rect,
    topic: *const HelpTopic,
    scroll_offset: usize,
    is_compact: bool,
) !void {
    _ = is_compact;
    const content_width = rect.width;
    var row: usize = 0;
    var current_line_idx: usize = 0;

    // Helper to check if a logical line falls into the viewport
    const visible = struct {
        fn isVisible(idx: usize, offset: usize, h: u16) bool {
            return idx >= offset and idx < offset + h;
        }
    }.isVisible;

    // Line 0: Header (Topic name and title)
    if (visible(current_line_idx, scroll_offset, rect.height)) {
        try writer.writeAll(Theme.SURFACE);
        try writer.writeAll(Theme.FG_ACCENT_STRONG ++ Theme.BOLD ++ " HELP › ");
        try writer.writeAll(topic.name);
        try writer.writeAll("  ");
        try writer.writeAll(Theme.FG_TEXT);
        try writer.writeAll(topic.title);
        try writer.writeAll(Theme.RESET ++ Theme.SURFACE);

        const printed = 8 + topic.name.len + 2 + topic.title.len;
        const hint = "[Esc] close  [j/k] scroll";
        if (content_width > printed + hint.len + 2) {
            const pad = content_width - (printed + hint.len + 2);
            try cells.spaces(writer, pad);
            try writer.writeAll(Theme.FG_MUTED ++ hint ++ Theme.RESET ++ Theme.SURFACE ++ "  ");
        } else if (content_width > printed) {
            try cells.spaces(writer, content_width - printed);
        }
        try writer.writeAll(Theme.RESET ++ "\r\n");
        row += 1;
    }
    current_line_idx += 1;

    // Line 1: Summary description
    if (row < rect.height and visible(current_line_idx, scroll_offset, rect.height)) {
        try writer.writeAll(Theme.SURFACE ++ Theme.FG_MUTED ++ " ");
        try writer.writeAll(topic.summary);
        try writer.writeAll(Theme.RESET ++ Theme.SURFACE);
        const printed = 1 + topic.summary.len;
        if (content_width > printed) {
            try cells.spaces(writer, content_width - printed);
        }
        try writer.writeAll(Theme.RESET ++ "\r\n");
        row += 1;
    }
    current_line_idx += 1;

    // Line 2: Separator rule
    if (row < rect.height and visible(current_line_idx, scroll_offset, rect.height)) {
        try writer.writeAll(Theme.SURFACE ++ Theme.FG_BORDER);
        var i: usize = 0;
        while (i < content_width) : (i += 1) {
            try writer.writeAll("─");
        }
        try writer.writeAll(Theme.RESET ++ "\r\n");
        row += 1;
    }
    current_line_idx += 1;

    // Line 3+: Body lines
    var it = std.mem.splitScalar(u8, topic.body, '\n');
    while (it.next()) |raw_line| {
        const line = std.mem.trimRight(u8, raw_line, "\r");
        if (row >= rect.height) break;

        if (visible(current_line_idx, scroll_offset, rect.height)) {
            try writer.writeAll(Theme.SURFACE);
            var printed_cols: usize = 0;

            if (line.len == 0) {
                // Empty line
            } else if (std.mem.startsWith(u8, line, "# ")) {
                // Section Heading
                const heading = line[2..];
                try writer.writeAll(Theme.FG_ACCENT ++ Theme.BOLD ++ " ");
                try writer.writeAll(heading);
                try writer.writeAll(Theme.RESET ++ Theme.SURFACE);
                printed_cols = 1 + heading.len;
            } else if (std.mem.startsWith(u8, line, "- ")) {
                // Bullet item
                const item = line[2..];
                try writer.writeAll("   " ++ Theme.FG_ACCENT_STRONG ++ "• " ++ Theme.FG_TEXT);
                try writer.writeAll(item);
                try writer.writeAll(Theme.RESET ++ Theme.SURFACE);
                printed_cols = 3 + 2 + item.len;
            } else if (std.mem.startsWith(u8, line, "    ")) {
                // Command example block
                const cmd = line[4..];
                try writer.writeAll(Theme.SURFACE_ACTIVE ++ "    " ++ Theme.FG_TEXT_STRONG ++ Theme.BOLD);
                try writer.writeAll(cmd);
                try writer.writeAll(Theme.RESET ++ Theme.SURFACE);
                printed_cols = 4 + cmd.len;
            } else {
                // Regular text paragraph
                try writer.writeAll(" " ++ Theme.FG_TEXT);
                // Safely render characters, escaping any control bytes
                for (line) |b| {
                    if (b < 0x20 and b != ' ') {
                        try writer.writeByte('?');
                    } else {
                        try writer.writeByte(b);
                    }
                }
                try writer.writeAll(Theme.RESET ++ Theme.SURFACE);
                printed_cols = 1 + line.len;
            }

            if (content_width > printed_cols) {
                try cells.spaces(writer, content_width - printed_cols);
            }
            try writer.writeAll(Theme.RESET ++ "\r\n");
            row += 1;
        }
        current_line_idx += 1;
    }

    // Fill remaining blank rows in workspace
    while (row < rect.height) : (row += 1) {
        try writer.writeAll(Theme.SURFACE);
        try cells.spaces(writer, content_width);
        try writer.writeAll(Theme.RESET ++ "\r\n");
    }
}
