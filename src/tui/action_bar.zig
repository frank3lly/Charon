const std = @import("std");
const theme = @import("theme.zig");
const Theme = theme.Theme;

pub const ActionScope = enum {
    workspace,
    global,
};

pub const ActionItem = struct {
    command: []const u8,
    label: []const u8,
    shortcut: []const u8,
    description: []const u8,
    scope: ActionScope,
    is_destructive: bool = false,
};

pub const ProxyState = enum {
    passthrough,
    intercept_empty,
    intercept_held,
};

pub const GLOBAL_COMMANDS = [_]ActionItem{
    .{ .command = ":q", .label = "Quit", .shortcut = "[:q]", .description = "Exit Charon", .scope = .global, .is_destructive = true },
    .{ .command = ":quit", .label = "Quit", .shortcut = "[:quit]", .description = "Exit Charon", .scope = .global, .is_destructive = true },
    .{ .command = ":w", .label = "Write", .shortcut = "[:w]", .description = "Save session to disk", .scope = .global },
    .{ .command = ":write", .label = "Write", .shortcut = "[:write]", .description = "Save session to disk", .scope = .global },
    .{ .command = ":theme", .label = "Theme", .shortcut = "[:theme]", .description = "Switch active colorscheme", .scope = .global },
    .{ .command = ":port", .label = "Port", .shortcut = "[:port]", .description = "Rebind proxy listener port", .scope = .global },
    .{ .command = ":clear", .label = "Clear", .shortcut = "[:clear]", .description = "Clear session history", .scope = .global },
    .{ .command = ":help", .label = "Help", .shortcut = "[:help]", .description = "Display in-terminal shortcut guide", .scope = .global },
};

pub const PROXY_ACTIONS_PASSTHROUGH = [_]ActionItem{
    .{ .command = "/intercept", .label = "Intercept: off", .shortcut = "[/intercept]", .description = "Toggle HTTP request interception", .scope = .workspace },
    .{ .command = "/find", .label = "Find", .shortcut = "[/find]", .description = "Search within focused pane", .scope = .workspace },
    .{ .command = "/scope", .label = "Scope", .shortcut = "[/scope]", .description = "Define target host scope rules", .scope = .workspace },
    .{ .command = "/filter", .label = "Filter", .shortcut = "[/filter]", .description = "Filter history by method or status", .scope = .workspace },
};

pub const PROXY_ACTIONS_INTERCEPT_EMPTY = [_]ActionItem{
    .{ .command = "/intercept", .label = "Intercept: on", .shortcut = "[/intercept]", .description = "Toggle HTTP request interception", .scope = .workspace },
    .{ .command = "/find", .label = "Find", .shortcut = "[/find]", .description = "Search within focused pane", .scope = .workspace },
    .{ .command = "/scope", .label = "Scope", .shortcut = "[/scope]", .description = "Define target host scope rules", .scope = .workspace },
    .{ .command = "/filter", .label = "Filter", .shortcut = "[/filter]", .description = "Filter history by method or status", .scope = .workspace },
};

pub const PROXY_ACTIONS_HELD = [_]ActionItem{
    .{ .command = "/forward", .label = "Forward", .shortcut = "[/forward]", .description = "Forward held intercepted request", .scope = .workspace },
    .{ .command = "/drop", .label = "Drop", .shortcut = "[/drop]", .description = "Drop held intercepted request", .scope = .workspace, .is_destructive = true },
    .{ .command = "/forward-all", .label = "Forward all", .shortcut = "[/forward-all]", .description = "Forward all held requests in queue", .scope = .workspace },
    .{ .command = "/repeater", .label = "Repeater", .shortcut = "[/repeater]", .description = "Send held request to Repeater tab", .scope = .workspace },
};

pub const REPEATER_ACTIONS = [_]ActionItem{
    .{ .command = "/send", .label = "Send", .shortcut = "[Ctrl+Enter]", .description = "Send HTTP request in active tab", .scope = .workspace },
    .{ .command = "/new", .label = "New", .shortcut = "[/new]", .description = "Create and select empty Repeater tab", .scope = .workspace },
    .{ .command = "/history", .label = "History", .shortcut = "[/history]", .description = "Toggle history table for active tab", .scope = .workspace },
};

pub fn getProxyActions(state: ProxyState) []const ActionItem {
    return switch (state) {
        .passthrough => &PROXY_ACTIONS_PASSTHROUGH,
        .intercept_empty => &PROXY_ACTIONS_INTERCEPT_EMPTY,
        .intercept_held => &PROXY_ACTIONS_HELD,
    };
}

const command_mod = @import("command.zig");

/// Renders Row 2: Contextual Action Bar querying unified command registry
pub fn renderActionBar(writer: anytype, width: u16, workspace_label: []const u8, proxy_state: ProxyState) !void {
    const is_repeater = std.mem.startsWith(u8, workspace_label, "REPEATER");
    const ctx = command_mod.ActionContext{
        .workspace = if (is_repeater) .repeater else .proxy,
        .has_held_request = (proxy_state == .intercept_held),
        .held_queue_len = if (proxy_state == .intercept_held) 1 else 0,
        .held_request_editable = (proxy_state == .intercept_held),
        .has_captured_request = true,
    };
    try renderActionBarWithContext(writer, width, workspace_label, ctx);
}

pub fn renderActionBarWithContext(
    writer: anytype,
    width: u16,
    workspace_label: []const u8,
    ctx: command_mod.ActionContext,
) !void {
    var printed_cols: usize = 0;
    try writer.writeAll(Theme.SURFACE);

    // Left label: uppercase workspace name in accent-strong
    try writer.writeAll(Theme.FG_ACCENT_STRONG ++ Theme.BOLD ++ " ");
    try writer.writeAll(workspace_label);
    try writer.writeAll(" " ++ Theme.RESET ++ Theme.SURFACE);
    try writer.writeAll(Theme.FG_BORDER ++ "│" ++ Theme.RESET ++ Theme.SURFACE);
    printed_cols += 1 + workspace_label.len + 1 + 1;

    for (command_mod.REGISTRY) |entry| {
        if (entry.sigil != '/' or entry.is_alias) continue;
        if (!entry.is_available(ctx)) continue;

        var label_buf: [32]u8 = undefined;
        var filter_buf: [32]u8 = undefined;
        var scope_buf: [32]u8 = undefined;
        const label_str = if (entry.id == .intercept_toggle) blk: {
            break :blk if (ctx.held_queue_len > 0 or ctx.has_held_request) "Intercept: on" else "Intercept: off";
        } else if (entry.id == .proxy_filter or entry.id == .global_filter) blk: {
            if (ctx.filter_active) {
                break :blk std.fmt.bufPrint(&filter_buf, "Filter: {d}", .{ctx.filter_term_count}) catch "Filter: on";
            } else {
                break :blk "Filter: off";
            }
        } else if (entry.id == .proxy_scope or entry.id == .scope_list or entry.id == .scope_add) blk: {
            if (ctx.scope_include_count == 0 and ctx.scope_exclude_count == 0) {
                break :blk "Scope: all";
            } else {
                break :blk std.fmt.bufPrint(&scope_buf, "Scope: {d}/{d}", .{ ctx.scope_include_count, ctx.scope_exclude_count }) catch "Scope: on";
            }
        } else if (entry.id == .fuzzer_mark_position) blk: {
            break :blk "Positions";
        } else if (entry.name.len > 0 and entry.name.len <= label_buf.len) blk: {
            @memcpy(label_buf[0..entry.name.len], entry.name);
            label_buf[0] = std.ascii.toUpper(label_buf[0]);
            break :blk label_buf[0..entry.name.len];
        } else entry.name;

        const shortcut_str = entry.shortcut orelse "";
        const is_destructive = (entry.id == .intercept_drop or entry.id == .sessions_clear or entry.id == .fuzzer_cancel);
        const item_len = 1 + label_str.len + (if (shortcut_str.len > 0) 1 + shortcut_str.len else 0) + 1 + 1;
        if (printed_cols + item_len <= width) {
            const label_fg = if (is_destructive) Theme.FG_DANGER else Theme.FG_TEXT;
            if (shortcut_str.len > 0) {
                try writer.print(" {s}{s} {s}{s}{s} ", .{
                    label_fg,
                    label_str,
                    Theme.FG_MUTED,
                    shortcut_str,
                    Theme.RESET ++ Theme.SURFACE,
                });
            } else {
                try writer.print(" {s}{s}{s} ", .{
                    label_fg,
                    label_str,
                    Theme.RESET ++ Theme.SURFACE,
                });
            }
            try writer.writeAll(Theme.FG_BORDER ++ "│" ++ Theme.RESET ++ Theme.SURFACE);
            printed_cols += item_len;
        } else {
            break; // Clip whole items from the right without truncating
        }
    }

    // Fill remaining space with surface background
    if (width > printed_cols) {
        for (0..(width - printed_cols)) |_| {
            try writer.writeByte(' ');
        }
    }
    try writer.writeAll(Theme.RESET);
}
