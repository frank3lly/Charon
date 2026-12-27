const std = @import("std");
const Event = @import("../event/event.zig").Event;
const layout_mod = @import("layout.zig");
const Rect = layout_mod.Rect;
const computeLayout = layout_mod.computeLayout;
const pane_mod = @import("pane.zig");
const Pane = pane_mod.Pane;
const PaneType = pane_mod.PaneType;
const FocusRing = pane_mod.FocusRing;
const tab_bar = @import("tab_bar.zig");
const Tab = tab_bar.Tab;
const renderModuleBar = tab_bar.renderModuleBar;
const action_bar = @import("action_bar.zig");
const ProxyState = action_bar.ProxyState;
const renderActionBar = action_bar.renderActionBar;
const renderActionBarWithContext = action_bar.renderActionBarWithContext;
const status_bar = @import("status_bar.zig");
const TelemetryInfo = status_bar.TelemetryInfo;
const renderTelemetryBar = status_bar.renderTelemetryBar;
const command_dock = @import("command_dock.zig");
const renderDockRow = command_dock.renderDockRow;
const renderSuggestionsOverlay = command_dock.renderSuggestionsOverlay;
const ActionItem = action_bar.ActionItem;
const theme = @import("theme.zig");
const Theme = theme.Theme;
const vim = @import("vim.zig");
const cells = @import("cells.zig");
const keybind = @import("keybind.zig");
const version_mod = @import("../version.zig");
const repeater_diff = @import("views/repeater_diff.zig");
const DiffPair = @import("../repeater/model.zig").RepeaterTab.DiffPair;
const InterceptController = @import("../intercept/controller.zig").InterceptController;

pub const ANSI = struct {
    pub const RESET = Theme.RESET;
    pub const BOLD = Theme.BOLD;
    pub const DIM = Theme.DIM;
    pub const INVERT = Theme.INVERT;
    pub const CLEAR_SCREEN = "\x1b[2J";
    pub const CURSOR_HOME = "\x1b[H";

    pub const FG_BLACK = "\x1b[30m";
    pub const FG_RED = Theme.FG_DANGER;
    pub const FG_GREEN = Theme.FG_SUCCESS;
    pub const FG_YELLOW = Theme.FG_WARNING;
    pub const FG_BLUE = Theme.FG_METHOD_GET;
    pub const FG_MAGENTA = "\x1b[35m";
    pub const FG_CYAN = Theme.FG_INFO;
    pub const FG_WHITE = Theme.FG_TEXT_STRONG;

    pub const BG_BLUE = "\x1b[44m";
    pub const BG_DARK = Theme.SURFACE_ACTIVE;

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

pub fn methodColor(method: []const u8) []const u8 {
    if (std.mem.eql(u8, method, "GET")) return Theme.FG_METHOD_GET;
    if (std.mem.eql(u8, method, "POST")) return Theme.FG_METHOD_POST;
    if (std.mem.eql(u8, method, "CONNECT")) return Theme.FG_ACCENT_STRONG;
    return Theme.FG_TEXT;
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
    var default_focus = FocusRing{};
    var panes: [3]Pane = .{
        .{ .pane_type = .history, .focused = true, .scroll_offset = scroll_offset },
        .{ .pane_type = .request, .focused = false },
        .{ .pane_type = .response, .focused = false },
    };

    try renderFullFrame(
        writer,
        cols,
        rows,
        port,
        .proxy,
        &panes,
        &default_focus,
        events,
        selected_idx,
        .normal,
        "",
        &.{},
        null,
        true,
        false,
        0,
        0,
        "",
        .passthrough,
        null,
        null,
        null,
        1,
        1,
        0,
        null,
        null,
        null,
        null,
        null,
        null,
        null,
        null,
        null,
        false,
        null,
        null,
        false,
        null,
    );
}

pub const HelpOverlayDisplay = struct {
    topic: *const @import("../help/mod.zig").HelpTopic,
    scroll_offset: usize = 0,
};

/// In-frame bottom overlay used for the fzf-style picker and confirmation popup.
pub const OverlayKind = enum { picker, confirm };
pub const OverlayLine = struct {
    label: []const u8,
    detail: []const u8 = "",
    selected: bool = false,
};
pub const FrameOverlay = struct {
    kind: OverlayKind = .picker,
    title: []const u8 = "",
    lines: []const OverlayLine = &.{},
    message: []const u8 = "",
    footer: []const u8 = "",
};

fn overlayRowCount(overlay: ?FrameOverlay) u16 {
    const ov = overlay orelse return 0;
    return switch (ov.kind) {
        .picker => @intCast(1 + @max(ov.lines.len, 1)),
        .confirm => 4,
    };
}

fn renderFrameOverlay(writer: anytype, cols: u16, overlay: FrameOverlay) !void {
    const width: usize = cols;
    switch (overlay.kind) {
        .picker => {
            // Header/title row.
            try writer.writeAll(Theme.SURFACE_RAISED ++ Theme.FG_ACCENT_STRONG ++ Theme.BOLD);
            var printed: usize = 0;
            try writer.writeByte(' ');
            printed += 1;
            printed += try cells.writeClipped(writer, overlay.title, width -| printed);
            try writer.writeAll(Theme.RESET ++ Theme.SURFACE_RAISED);
            if (width > printed) try cells.spaces(writer, width - printed);
            try writer.writeAll(Theme.RESET ++ "\r\n");

            if (overlay.lines.len == 0) {
                try writer.writeAll(Theme.SURFACE ++ Theme.FG_MUTED);
                var p: usize = 0;
                const msg = "  No matches — keep typing or press Esc";
                p += try cells.writeClipped(writer, msg, width);
                if (width > p) try cells.spaces(writer, width - p);
                try writer.writeAll(Theme.RESET ++ "\r\n");
                return;
            }

            const label_w = @min(width / 2, @as(usize, 52));
            for (overlay.lines) |line| {
                const row_bg = if (line.selected) Theme.SELECTION_BG else Theme.SURFACE_RAISED;
                var used: usize = 0;
                try writer.writeAll(row_bg);
                if (line.selected) {
                    try writer.writeAll(Theme.FG_ACCENT_STRONG ++ Theme.BOLD ++ " ▸ ");
                } else {
                    try writer.writeAll(Theme.FG_MUTED ++ "   ");
                }
                used += 3;
                try writer.writeAll(Theme.RESET ++ row_bg);
                if (line.selected) {
                    try writer.writeAll(Theme.FG_TEXT_STRONG ++ Theme.BOLD);
                } else {
                    try writer.writeAll(Theme.FG_TEXT);
                }
                const label_used = try cells.writeClipped(writer, line.label, @min(label_w, width -| used));
                used += label_used;
                if (used < 3 + label_w) {
                    try cells.spaces(writer, 3 + label_w - used);
                    used = 3 + label_w;
                }
                if (width > used + 2) {
                    try writer.writeAll(Theme.RESET ++ row_bg ++ Theme.FG_MUTED);
                    try writer.writeAll("  ");
                    used += 2;
                    const detail_used = try cells.writeClipped(writer, line.detail, width -| used);
                    used += detail_used;
                }
                try writer.writeAll(Theme.RESET ++ row_bg);
                if (width > used) try cells.spaces(writer, width - used);
                try writer.writeAll(Theme.RESET ++ "\r\n");
            }
        },
        .confirm => {
            const max_box: usize = 68;
            const box_w: usize = if (width > 4) @min(width - 4, max_box) else width;
            const pad_left: usize = if (width > box_w) (width - box_w) / 2 else 0;
            const pad_right: usize = width -| pad_left -| box_w;

            // Row 1: top border.
            try writer.writeAll(Theme.BG);
            try cells.spaces(writer, pad_left);
            try writer.writeAll(Theme.FG_WARNING ++ Theme.BOLD ++ "╭─ CONFIRM ");
            const top_used: usize = 11;
            if (box_w > top_used + 1) {
                for (0..(box_w - top_used - 1)) |_| try writer.writeAll("─");
            }
            try writer.writeAll("╮" ++ Theme.RESET ++ Theme.BG);
            try cells.spaces(writer, pad_right);
            try writer.writeAll("\r\n");

            // Row 2: message.
            try writer.writeAll(Theme.BG);
            try cells.spaces(writer, pad_left);
            try writer.writeAll(Theme.SURFACE_RAISED ++ Theme.FG_WARNING ++ Theme.BOLD ++ "│ " ++ Theme.RESET ++ Theme.SURFACE_RAISED ++ Theme.FG_TEXT_STRONG ++ Theme.BOLD);
            const inner_w = box_w -| 4;
            const msg_used = try cells.writeClipped(writer, overlay.message, inner_w);
            if (inner_w > msg_used) try cells.spaces(writer, inner_w - msg_used);
            try writer.writeAll(Theme.RESET ++ Theme.SURFACE_RAISED ++ Theme.FG_WARNING ++ Theme.BOLD ++ " │" ++ Theme.RESET ++ Theme.BG);
            try cells.spaces(writer, pad_right);
            try writer.writeAll("\r\n");

            // Row 3: hint/footer.
            try writer.writeAll(Theme.BG);
            try cells.spaces(writer, pad_left);
            try writer.writeAll(Theme.SURFACE_RAISED ++ Theme.FG_WARNING ++ Theme.BOLD ++ "│ " ++ Theme.RESET ++ Theme.SURFACE_RAISED ++ Theme.FG_MUTED);
            const foot_used = try cells.writeClipped(writer, overlay.footer, inner_w);
            if (inner_w > foot_used) try cells.spaces(writer, inner_w - foot_used);
            try writer.writeAll(Theme.RESET ++ Theme.SURFACE_RAISED ++ Theme.FG_WARNING ++ Theme.BOLD ++ " │" ++ Theme.RESET ++ Theme.BG);
            try cells.spaces(writer, pad_right);
            try writer.writeAll("\r\n");

            // Row 4: bottom border.
            try writer.writeAll(Theme.BG);
            try cells.spaces(writer, pad_left);
            try writer.writeAll(Theme.FG_WARNING ++ Theme.BOLD ++ "╰");
            if (box_w > 2) {
                for (0..(box_w - 2)) |_| try writer.writeAll("─");
            }
            try writer.writeAll("╯" ++ Theme.RESET ++ Theme.BG);
            try cells.spaces(writer, pad_right);
            try writer.writeAll("\r\n");
        },
    }
}

pub fn renderFullFrame(
    writer: anytype,
    cols: u16,
    rows: u16,
    port: u16,
    active_tab: Tab,
    panes: *[3]Pane,
    focus_ring: *const FocusRing,
    events: []const Event,
    selected_idx: usize,
    mode: vim.Mode,
    cmd_text: []const u8,
    suggestions: []const ActionItem,
    suggestion_idx: ?usize,
    is_listening: bool,
    is_search_active: bool,
    match_current: usize,
    match_total: usize,
    search_query: []const u8,
    proxy_state: @import("action_bar.zig").ProxyState,
    telemetry_extra: ?TelemetryInfo,
    active_editor: ?*const @import("editor/mod.zig").Editor,
    repeater_tab: ?*const @import("../repeater/mod.zig").RepeaterTab,
    repeater_instance: usize,
    repeater_total: usize,
    response_scroll_offset: usize,
    fuzzer_controller: ?*const @import("../fuzzer/controller.zig").FuzzerController,
    ui_config: ?*const @import("../config/model.zig").UiConfig,
    response_header_badge: ?[]const u8,
    response_display_override: ?[]const u8,
    scope: ?*const @import("../scope/mod.zig").Scope,
    keymap: ?*const @import("keybind.zig").Keymap,
    action_context: ?@import("action.zig").ActionContext,
    help_overlay: ?HelpOverlayDisplay,
    /// Spec 507: Docs workspace state. `docs_view` is set when the Docs tab
    /// is active; `docs_open` controls the module-bar tab.
    docs_view: ?HelpOverlayDisplay,
    docs_open: bool,
    dock_cursor_col: ?usize,
    intercept_controller: ?*const InterceptController,
    proxy_history: bool,
    overlay: ?FrameOverlay,
) !void {
    // Hide cursor during render, then move to top-left
    try writer.writeAll("\x1b[?25l" ++ ANSI.CURSOR_HOME);

    // 1. Below Minimum Check: Terminal smaller than 80x24
    if (cols < 80 or rows < 24) {
        try renderBelowMinimumSize(writer, cols, rows);
        return;
    }

    // Row 1: Module Bar
    try renderModuleBar(writer, cols, active_tab, port, is_listening, repeater_instance, docs_open);
    try writer.writeAll("\r\n");

    // Repeater instance strip: appears directly under the module bar when
    // more than one instance exists, aligned with the 3 Repeater tab.
    const strip_rows: u16 = if (repeater_total > 1) 1 else 0;
    if (strip_rows > 0) {
        try tab_bar.renderRepeaterStrip(writer, cols, repeater_instance, repeater_total);
        try writer.writeAll("\r\n");
    }

    // Spec 503 §2: the contextual action/option bar is optional and OFF by
    // default (ui.action_bar). The user's backlog asked for it to disappear;
    // the slash registry keeps every action reachable through '/'.
    const show_action_bar = if (ui_config) |c| c.action_bar else false;
    if (show_action_bar) {
        var act_label_buf: [32]u8 = undefined;
        const action_label = if (help_overlay != null)
            "HELP"
        else if (active_tab == .repeater)
            std.fmt.bufPrint(&act_label_buf, "REPEATER {d}/{d}", .{ repeater_instance, repeater_total }) catch "REPEATER"
        else
            active_tab.actionLabel();
        if (action_context) |ctx| {
            try renderActionBarWithContext(writer, cols, action_label, ctx);
        } else {
            try renderActionBar(writer, cols, action_label, proxy_state);
        }
        try writer.writeAll("\r\n");
    }

    // Spec 504 §3.1: the suggestion block is part of the frame, not a
    // post-frame overlay. It occupies the rows immediately above the dock and
    // the workspace clips to the remaining height. Composing it in-stream is
    // what stops the dock from flickering or being erased by ESC[J.
    const sug_rows: u16 = blk: {
        if (mode != .action and mode != .command) break :blk 0;
        if (suggestions.len == 0) break :blk 0;
        const max_visible: u16 = 8;
        // Always leave at least 3 workspace rows readable.
        const room = if (rows > 8) rows -| 8 else 0;
        const capped = @min(@as(u16, @intCast(@min(suggestions.len, max_visible))), @max(room, 0));
        break :blk capped;
    };

    // Rows 3 to (rows - 2): Workspace View. Chrome is module bar + telemetry
    // + dock (3 rows), plus the optional action bar and Repeater instance
    // strip when either is present.
    const base_chrome: u16 = if (show_action_bar) 4 else 3;
    const chrome_rows: u16 = base_chrome + strip_rows;
    const overlay_rows: u16 = overlayRowCount(overlay);
    const reserved_rows = chrome_rows +| sug_rows +| overlay_rows;
    const usable_workspace_height = if (rows > reserved_rows) rows - reserved_rows else 1;
    const base_workspace_y: u16 = if (show_action_bar) 2 else 1;
    const workspace_rect = Rect{
        .x = 0,
        .y = base_workspace_y + strip_rows,
        .width = cols,
        .height = @max(usable_workspace_height, 1),
    };

    const is_compact = (cols < 100);

    if (help_overlay) |hov| {
        try @import("views/help.zig").renderHelpView(writer, workspace_rect, hov.topic, hov.scroll_offset, is_compact);
    } else if (active_tab == .docs) {
        // Spec 507: the Docs workspace renders help topics full-frame with
        // j/k/gg/G scrolling; Esc or q returns to the previous workspace.
        if (docs_view) |dv| {
            try @import("views/help.zig").renderHelpView(writer, workspace_rect, dv.topic, dv.scroll_offset, is_compact);
        } else {
            try renderPlaceholderWorkspace(writer, workspace_rect, active_tab);
        }
    } else if (active_tab == .repeater) {
        if (repeater_tab) |tab| {
            if (is_compact) {
                try renderCompactRepeaterWorkspace(writer, workspace_rect, tab, focus_ring, response_scroll_offset, response_header_badge, response_display_override);
            } else {
                try renderFullRepeaterWorkspace(writer, workspace_rect, tab, focus_ring, response_scroll_offset, response_header_badge, response_display_override);
            }
        } else {
            try renderPlaceholderWorkspace(writer, workspace_rect, active_tab);
        }
    } else if (active_tab == .fuzzer) {
        if (fuzzer_controller) |ctrl| {
            const def_cfg = @import("../config/model.zig").UiConfig{ .theme = "" };
            const cfg = ui_config orelse &def_cfg;
            try @import("views/fuzzer.zig").renderFuzzerWorkspace(writer, workspace_rect, ctrl, cfg);
        } else {
            try renderPlaceholderWorkspace(writer, workspace_rect, active_tab);
        }
    } else if (active_tab == .settings) {
        try renderSettingsWorkspace(writer, workspace_rect, scope, keymap, is_compact);
    } else if (active_tab != .proxy) {
        try renderPlaceholderWorkspace(writer, workspace_rect, active_tab);
    } else if (is_compact) {
        try renderCompactProxyWorkspace(
            writer,
            workspace_rect,
            panes,
            focus_ring,
            events,
            selected_idx,
            active_editor,
            response_header_badge,
            intercept_controller,
            proxy_history,
        );
    } else {
        try renderFullProxyWorkspace(
            writer,
            workspace_rect,
            panes,
            focus_ring,
            events,
            selected_idx,
            active_editor,
            response_header_badge,
            intercept_controller,
            proxy_history,
        );
    }

    // Row rows-1: Telemetry Bar
    var tele_info = TelemetryInfo{
        .mode = mode,
        .workspace_name = active_tab.name(),
        .event_count = events.len,
        .active_pane = focus_ring.active(),
        .is_search_active = is_search_active,
        .match_current = match_current,
        .match_total = match_total,
        .search_query = search_query,
    };
    if (mode == .visual or mode == .visual_line) {
        if (active_editor) |ed| {
            if (ed.selection) |sel| {
                tele_info.visual_byte_count = sel.selectedByteCount(&ed.document) catch null;
            }
        }
    }
    if (active_tab == .fuzzer and fuzzer_controller != null) {
        const ctrl = fuzzer_controller.?;
        tele_info.is_fuzzer = true;
        tele_info.fuzzer_state_label = ctrl.model.state.label();
        tele_info.fuzzer_is_wait = (ctrl.model.state == .preparing_baseline or ctrl.model.state == .running or ctrl.model.state == .cancelling);
        tele_info.fuzzer_is_indexing = ctrl.isIndexing();
        tele_info.fuzzer_indexing_lines = ctrl.getIndexingLineCount();
        tele_info.fuzzer_completed = ctrl.model.results.committed_snapshot;
        tele_info.fuzzer_total = ctrl.model.results.committed_snapshot;
        tele_info.fuzzer_active_workers = ctrl.model.concurrency;
        tele_info.fuzzer_rate = 0;
        tele_info.fuzzer_pane_name = ctrl.model.active_pane.name();
        if (ctrl.model.diagnostic) |d| {
            tele_info.status_message = d;
        }
    } else if (events.len > 0 and selected_idx < events.len) {
        const ev = &events[selected_idx];
        tele_info.status_code = ev.status;
        tele_info.size_bytes = ev.res_body_len;
        if (ev.duration_ns > 0) {
            tele_info.time_ms = @intCast(ev.duration_ns / 1_000_000);
        }
        tele_info.tls_version = ev.tlsVersionLabel();
        tele_info.alpn_label = ev.alpnLabel();
        tele_info.h2_badge = ev.h2BadgeLabel();
    }
    if (telemetry_extra) |it| {
        tele_info.cookie_count = it.cookie_count;
        tele_info.is_intercept_held = it.is_intercept_held;
        tele_info.intercept_current = it.intercept_current;
        tele_info.intercept_total = it.intercept_total;
        tele_info.auto_forward_sec = it.auto_forward_sec;
        tele_info.status_message = it.status_message;
        if (it.visual_byte_count) |vbc| {
            tele_info.visual_byte_count = vbc;
        }
        tele_info.filter_in_progress = it.filter_in_progress;
        tele_info.filter_processed = it.filter_processed;
        tele_info.filter_total = it.filter_total;
        tele_info.plugin_count = it.plugin_count;
        tele_info.plugin_event = it.plugin_event;
        if (it.total_event_count) |tot| {
            tele_info.total_event_count = tot;
        }
    }
    try renderTelemetryBar(writer, cols, tele_info);
    try writer.writeAll("\r\n");

    // Spec 504 §3.1: suggestion rows are composed inside the frame, between
    // the telemetry bar and the dock. Never after the dock.
    if (sug_rows > 0) {
        try renderSuggestionsOverlay(writer, cols, suggestions[0..@min(suggestions.len, sug_rows)], suggestion_idx);
    }
    if (overlay) |ov| {
        try renderFrameOverlay(writer, cols, ov);
    }

    // Clear stale content from the dock row down (a previous frame may have
    // had more suggestion rows), then draw the dock last so nothing erases it.
    try writer.writeAll("\x1b[J");

    // Row rows: Command Dock
    try renderDockRow(writer, cols, mode, cmd_text, match_current, match_total);

    // Position the hardware caret inside the dock input text (Spec 504 §3.3):
    // the caret must sit where the next typed character lands, not at the
    // bottom-right of the screen.
    if (mode == .action or mode == .command or mode == .search) {
        if (dock_cursor_col) |col| {
            try writer.print("\x1b[{d};{d}H", .{ rows, @min(col + 1, cols) });
        } else {
            try writer.print("\x1b[{d};1H", .{rows});
        }
        try writer.writeAll("\x1b[?25h");
    }
}

/// Renders warning message when terminal is below 80x24 minimum
fn renderBelowMinimumSize(writer: anytype, cols: u16, rows: u16) !void {
    try writer.writeAll(ANSI.CURSOR_HOME ++ Theme.BG);
    var r: u16 = 0;
    while (r < rows) : (r += 1) {
        if (r == rows / 2 -| 1) {
            var msg_buf: [80]u8 = undefined;
            const msg = std.fmt.bufPrint(&msg_buf, " Terminal size too small: {d}x{d} (minimum: 80x24) ", .{ cols, rows }) catch " Terminal too small (min: 80x24) ";
            const msg_len = @min(msg.len, cols);
            const pad_left = if (cols > msg_len) (cols - msg_len) / 2 else 0;
            const pad_right = if (cols > pad_left + msg_len) cols - pad_left - msg_len else 0;
            for (0..pad_left) |_| try writer.writeByte(' ');
            try writer.writeAll(Theme.FG_WARNING ++ Theme.BOLD);
            try writer.writeAll(msg[0..msg_len]);
            try writer.writeAll(Theme.RESET ++ Theme.BG);
            for (0..pad_right) |_| try writer.writeByte(' ');
        } else if (r == rows / 2) {
            const sub = " Please resize your terminal window or press 'q' to quit ";
            const sub_len = @min(sub.len, cols);
            const pad_left = if (cols > sub_len) (cols - sub_len) / 2 else 0;
            const pad_right = if (cols > pad_left + sub_len) cols - pad_left - sub_len else 0;
            for (0..pad_left) |_| try writer.writeByte(' ');
            try writer.writeAll(Theme.FG_MUTED);
            try writer.writeAll(sub[0..sub_len]);
            try writer.writeAll(Theme.RESET ++ Theme.BG);
            for (0..pad_right) |_| try writer.writeByte(' ');
        } else {
            for (0..cols) |_| try writer.writeByte(' ');
        }
        if (r < rows - 1) try writer.writeAll("\r\n");
    }
    try writer.writeAll("\x1b[J");
}

fn renderEditorLine(
    writer: anytype,
    ed: *const @import("editor/mod.zig").Editor,
    req_line: usize,
    max_width: usize,
) !usize {
    const doc_line_idx = ed.viewport_first_line + req_line;
    if (doc_line_idx >= ed.document.lineCount()) return 0;

    const total_lines = ed.document.lineCount();
    const num_digits = std.fmt.count("{d}", .{total_lines});
    const num_width = num_digits + 1;

    var printed_line: usize = 0;
    try writer.writeAll(Theme.FG_MUTED);
    var num_buf: [16]u8 = undefined;
    const num_str = std.fmt.bufPrint(&num_buf, "{d}", .{doc_line_idx + 1}) catch "";
    try cells.writePadded(writer, num_str, num_width);
    try writer.writeAll(" " ++ Theme.RESET ++ Theme.SURFACE);
    printed_line += num_width + 1;

    const lr = ed.document.lineRange(doc_line_idx).?;
    const cursor_offset = ed.cursor();
    const is_cursor_line = (ed.currentLine() == doc_line_idx);
    const visual_range = ed.getVisualRange();
    const is_line_mode = (ed.selection != null and ed.selection.?.kind == .line);
    const line_is_selected = if (visual_range) |vr| (lr.start < vr.end and lr.next_start > vr.start) else false;

    var offset = lr.start;
    var visual_col: usize = 0;

    while (offset < lr.content_end and printed_line < max_width) {
        const b = ed.document.buffer.byteAt(offset).?;
        const is_cursor = is_cursor_line and (offset == cursor_offset);
        const is_visual = if (visual_range) |vr| (offset >= vr.start and offset < vr.end) else false;
        const maybe_span = ed.highlight_cache.findSpanAt(offset);

        var is_invalid_utf8 = false;
        var seq_len: usize = 1;
        var u8_buf: [4]u8 = undefined;

        if (b >= 0x80) {
            const expected_len = std.unicode.utf8ByteSequenceLength(b) catch 0;
            if (expected_len == 0 or offset + expected_len > ed.document.buffer.len()) {
                is_invalid_utf8 = true;
                seq_len = 1;
            } else {
                ed.document.buffer.copyRange(u8_buf[0..expected_len], offset, offset + expected_len) catch {};
                if (std.unicode.utf8ValidateSlice(u8_buf[0..expected_len])) {
                    seq_len = expected_len;
                } else {
                    is_invalid_utf8 = true;
                    seq_len = 1;
                }
            }
        }

        // Style Precedence: syntax, search, payload marker, Visual selection, cursor
        if (is_cursor) {
            try writer.writeAll(Theme.INVERT ++ Theme.FG_ACCENT_STRONG);
        } else if (is_visual) {
            try writer.writeAll(Theme.SELECTION_BG ++ Theme.FG_TEXT_STRONG);
        } else if (is_invalid_utf8) {
            try writer.writeAll(Theme.FG_DANGER ++ Theme.UNDERLINE);
        } else if (maybe_span) |sp| {
            try writer.writeAll(@import("../highlight/mod.zig").styleForKind(sp.kind));
        }

        if (is_invalid_utf8) {
            if (printed_line + 4 <= max_width) {
                try writer.print("\\x{X:0>2}", .{b});
                printed_line += 4;
            }
            visual_col += 4;
            offset += 1;
        } else if (b == '\t') {
            const next_vcol = (visual_col + 4) / 4 * 4;
            const spaces = next_vcol - visual_col;
            for (0..spaces) |_| {
                if (printed_line < max_width) {
                    try writer.writeByte(' ');
                    printed_line += 1;
                }
            }
            visual_col = next_vcol;
            offset += 1;
        } else if (b == '\r') {
            if (printed_line + 2 <= max_width) {
                try writer.writeAll("^M");
                printed_line += 2;
            }
            visual_col += 2;
            offset += 1;
        } else if (b < 0x80) {
            if (b < 32) {
                if (printed_line + 2 <= max_width) {
                    try writer.print("^{c}", .{b + '@'});
                    printed_line += 2;
                }
                visual_col += 2;
            } else {
                try writer.writeByte(b);
                printed_line += 1;
                visual_col += 1;
            }
            offset += 1;
        } else {
            try writer.writeAll(u8_buf[0..seq_len]);
            printed_line += 1;
            visual_col += 1;
            offset += seq_len;
        }

        try writer.writeAll(Theme.RESET ++ Theme.SURFACE);
    }

    if (is_cursor_line and cursor_offset >= lr.content_end and printed_line < max_width) {
        try writer.writeAll(Theme.INVERT ++ Theme.FG_ACCENT_STRONG ++ " " ++ Theme.RESET ++ Theme.SURFACE);
        printed_line += 1;
    }

    if (is_line_mode and line_is_selected and printed_line < max_width) {
        try writer.writeAll(Theme.SELECTION_BG);
        while (printed_line < max_width) : (printed_line += 1) {
            try writer.writeByte(' ');
        }
        try writer.writeAll(Theme.RESET ++ Theme.SURFACE);
    }

    return printed_line;
}

fn formatHeldState(buf: []u8, remaining_ns: ?i128) []const u8 {
    if (remaining_ns) |rem| {
        const sec: i128 = std.time.ns_per_s;
        const rem_sec: u64 = if (rem > 0)
            @intCast(@divTrunc(rem + sec - 1, sec))
        else
            0;
        if (rem_sec <= 10) {
            return std.fmt.bufPrint(buf, "HELD {d}s", .{rem_sec}) catch "HELD";
        }
    }
    return "HELD";
}

fn writeSurfaceBlank(writer: anytype, width: usize) !void {
    try writer.writeAll(Theme.SURFACE);
    try cells.spaces(writer, width);
    try writer.writeAll(Theme.RESET);
}

fn renderFullProxyHistoryPane(
    writer: anytype,
    w_left: usize,
    y: u16,
    events: []const Event,
    selected_idx: usize,
    scroll_offset: usize,
    focused: bool,
) !void {
    if (y == 0) {
        try writer.writeAll(Theme.SURFACE_RAISED);
        const focus_badge = if (focused) Theme.FG_ACCENT_STRONG ++ Theme.BOLD ++ "▸ " ++ Theme.RESET ++ Theme.SURFACE_RAISED else "";
        const focus_len: usize = if (focused) 2 else 0;

        var title_buf: [64]u8 = undefined;
        const title_str = std.fmt.bufPrint(&title_buf, " 1 HISTORY  {s}{d} events{s}", .{
            Theme.FG_MUTED,
            events.len,
            Theme.RESET ++ Theme.SURFACE_RAISED,
        }) catch " 1 HISTORY";

        try writer.writeAll(Theme.FG_TEXT_STRONG ++ Theme.BOLD);
        try writer.writeAll(title_str);

        const printed_left = 12 + std.fmt.count("{d}", .{events.len}) + 7;
        if (w_left > printed_left + focus_len) {
            const pad = w_left - printed_left - focus_len;
            for (0..pad) |_| try writer.writeByte(' ');
        }
        try writer.writeAll(focus_badge);
    } else if (events.len == 0) {
        if (y == 1) {
            try writer.writeAll(Theme.SURFACE ++ Theme.FG_MUTED);
            const msg = "  No captured traffic yet.";
            const used = try cells.writeClipped(writer, msg, w_left);
            try writer.writeAll(Theme.RESET);
            if (w_left > used) try cells.spaces(writer, w_left - used);
        } else {
            try writeSurfaceBlank(writer, w_left);
        }
    } else if (y == 1) {
        try writer.writeAll(Theme.SURFACE ++ Theme.FG_MUTED);
        const col_header = "   #   │ Method  │ Host                 │ Status ";
        try cells.writePadded(writer, col_header, w_left);
        try writer.writeAll(Theme.RESET);
    } else {
        const hist_row_idx = @as(usize, y - 2) + scroll_offset;
        if (hist_row_idx < events.len) {
            const ev = &events[hist_row_idx];
            const is_selected = (hist_row_idx == selected_idx);
            const row_bg = if (is_selected) Theme.SELECTION_BG else Theme.SURFACE;
            const m_color = methodColor(ev.getMethod());
            const s_color = ANSI.statusColor(ev.status);

            var stat_buf: [8]u8 = undefined;
            const stat_str = if (ev.status) |s|
                std.fmt.bufPrint(&stat_buf, "{d}", .{s}) catch "---"
            else
                "---";

            try writer.writeAll(row_bg);
            try writer.print(" {s}{d:<5}{s}│ {s}", .{
                Theme.FG_TEXT,
                ev.id,
                Theme.RESET ++ row_bg,
                m_color,
            });
            try cells.writePadded(writer, ev.getMethod(), 7);
            try writer.writeAll(Theme.RESET ++ row_bg ++ " │ " ++ Theme.FG_TEXT);
            const host_width = w_left -| 27;
            var host_buf: [192]u8 = undefined;
            const badge_str = ev.h2BadgeLabel();
            const host_text = if (badge_str.len > 0)
                (std.fmt.bufPrint(&host_buf, "{s} {s}", .{ badge_str, ev.getHost() }) catch ev.getHost())
            else
                ev.getHost();
            try cells.writePadded(writer, host_text, host_width);
            try writer.writeAll(Theme.RESET);
            try writer.writeAll(row_bg);
            try writer.writeAll(" │ ");
            try writer.writeAll(s_color);
            try cells.writePadded(writer, stat_str, 6);
            try writer.writeAll(Theme.RESET ++ row_bg);

            const printed = 27 + host_width;
            if (w_left > printed) {
                for (0..(w_left - printed)) |_| try writer.writeByte(' ');
            }
        } else {
            try writeSurfaceBlank(writer, w_left);
        }
    }
}

fn renderFullProxyRequestSummary(
    writer: anytype,
    w_right: usize,
    req_line: usize,
    method: []const u8,
    host: []const u8,
    path: []const u8,
    req_body_len: u64,
) !usize {
    var printed_line: usize = 0;
    if (req_line == 0) {
        const m_color = methodColor(method);
        try writer.print(" {s}{s}{s} {s}", .{
            m_color,
            method,
            Theme.RESET ++ Theme.SURFACE,
            Theme.FG_TEXT_STRONG,
        });
        const prefix_width = 1 + cells.width(method) + 1;
        const suffix = " HTTP/1.1";
        const path_width = w_right -| prefix_width -| suffix.len;
        const used_path = try cells.writeClipped(writer, path, path_width);
        try writer.writeAll(Theme.RESET ++ Theme.SURFACE);
        if (w_right >= prefix_width + used_path + suffix.len) {
            try writer.writeAll(suffix);
            printed_line = prefix_width + used_path + suffix.len;
        } else {
            printed_line = prefix_width + used_path;
        }
    } else if (req_line == 1) {
        try writer.print(" {s}Host:{s} ", .{ Theme.FG_SYNTAX_KEY, Theme.RESET ++ Theme.SURFACE ++ Theme.FG_TEXT });
        const host_w = w_right -| 7;
        const used_host = try cells.writeClipped(writer, host, host_w);
        printed_line = 7 + used_host;
    } else if (req_line == 2) {
        const ua = " User-Agent: " ++ version_mod.user_agent_token;
        try writer.print(" {s}User-Agent:{s} {s}", .{ Theme.FG_SYNTAX_KEY, Theme.RESET ++ Theme.SURFACE ++ Theme.FG_TEXT, version_mod.user_agent_token });
        printed_line = ua.len;
    } else if (req_line == 3 and req_body_len > 0) {
        try writer.print(" {s}Content-Length:{s} {d}", .{ Theme.FG_SYNTAX_KEY, Theme.RESET ++ Theme.SURFACE ++ Theme.FG_TEXT, req_body_len });
        printed_line = 17 + std.fmt.count("{d}", .{req_body_len});
    }
    return printed_line;
}

fn renderCompactProxyHistoryPane(
    writer: anytype,
    w: usize,
    y: u16,
    events: []const Event,
    selected_idx: usize,
    scroll_offset: usize,
) !void {
    if (y == 0) {
        try writer.writeAll(Theme.SURFACE_RAISED);
        try writer.writeAll(Theme.FG_TEXT_STRONG ++ Theme.BOLD ++ " 1 HISTORY  " ++ Theme.RESET ++ Theme.SURFACE_RAISED);
        var ev_count_buf: [32]u8 = undefined;
        const count_str = std.fmt.bufPrint(&ev_count_buf, "{d} events ", .{events.len}) catch "";
        try writer.writeAll(Theme.FG_MUTED);
        try writer.writeAll(count_str);
        try writer.writeAll(Theme.RESET ++ Theme.SURFACE_RAISED);
        const focus_badge = Theme.FG_ACCENT_STRONG ++ Theme.BOLD ++ "▸ " ++ Theme.RESET ++ Theme.SURFACE_RAISED;
        const printed = 12 + count_str.len;
        if (w > printed + 2) {
            for (0..(w - printed - 2)) |_| try writer.writeByte(' ');
        }
        try writer.writeAll(focus_badge);
    } else if (events.len == 0) {
        if (y == 1) {
            try writer.writeAll(Theme.SURFACE ++ Theme.FG_MUTED);
            const msg = "  No captured traffic yet.";
            const used = try cells.writeClipped(writer, msg, w);
            try writer.writeAll(Theme.RESET);
            if (w > used) try cells.spaces(writer, w - used);
        } else {
            try writeSurfaceBlank(writer, w);
        }
    } else if (y == 1) {
        try writer.writeAll(Theme.SURFACE ++ Theme.FG_MUTED);
        const hdr = "   #   │ Method  │ Host                           │ Status ";
        try cells.writePadded(writer, hdr, w);
        try writer.writeAll(Theme.RESET);
    } else {
        const hist_idx = @as(usize, y - 2) + scroll_offset;
        if (hist_idx < events.len) {
            const ev = &events[hist_idx];
            const is_sel = (hist_idx == selected_idx);
            const row_bg = if (is_sel) Theme.SELECTION_BG else Theme.SURFACE;
            try writer.writeAll(row_bg);
            var stat_buf: [8]u8 = undefined;
            const stat_str = if (ev.status) |s| std.fmt.bufPrint(&stat_buf, "{d}", .{s}) catch "---" else "---";
            try writer.print(" {d:<5} │ ", .{ev.id});
            try cells.writePadded(writer, ev.getMethod(), 7);
            try writer.writeAll(" │ ");
            var host_buf: [192]u8 = undefined;
            const badge_str = ev.h2BadgeLabel();
            const host_text = if (badge_str.len > 0)
                (std.fmt.bufPrint(&host_buf, "{s} {s}", .{ badge_str, ev.getHost() }) catch ev.getHost())
            else
                ev.getHost();
            try cells.writePadded(writer, host_text, 30);
            try writer.writeAll(" │ ");
            try cells.writePadded(writer, stat_str, 6);
            const printed = 1 + 5 + 3 + 7 + 3 + 30 + 3 + 6;
            if (w > printed) for (0..(w - printed)) |_| try writer.writeByte(' ');
        } else {
            try writeSurfaceBlank(writer, w);
        }
    }
}

/// Renders full 36/64 split Proxy workspace
fn renderFullProxyWorkspace(
    writer: anytype,
    workspace_rect: Rect,
    panes: *[3]Pane,
    focus_ring: *const FocusRing,
    events: []const Event,
    selected_idx: usize,
    active_editor: ?*const @import("editor/mod.zig").Editor,
    response_header_badge: ?[]const u8,
    intercept_controller: ?*const InterceptController,
    proxy_history: bool,
) !void {
    var split_cols: [2]Rect = undefined;
    computeLayout(workspace_rect, .{
        .direction = .vertical,
        .constraints = &.{
            .{ .ratio = .{ .num = 36, .den = 100 } },
            .{ .ratio = .{ .num = 64, .den = 100 } },
        },
    }, &split_cols);

    var split_details: [2]Rect = undefined;
    computeLayout(split_cols[1], .{
        .direction = .horizontal,
        .constraints = &.{
            .{ .ratio = .{ .num = 1, .den = 2 } },
            .{ .ratio = .{ .num = 1, .den = 2 } },
        },
    }, &split_details);

    panes[0].rect = split_cols[0];
    panes[0].focused = (focus_ring.active() == .history);
    panes[1].rect = split_details[0];
    panes[1].focused = (focus_ring.active() == .request);
    panes[2].rect = split_details[1];
    panes[2].focused = (focus_ring.active() == .response);

    const w_left = panes[0].rect.width;
    const w_right = if (workspace_rect.width > w_left + 1) workspace_rect.width - w_left - 1 else 0;
    const h_top = panes[1].rect.height;

    const selected_event: ?*const Event = if (proxy_history and events.len > 0 and selected_idx < events.len)
        &events[selected_idx]
    else
        null;
    const held_count: usize = if (intercept_controller) |ctrl| ctrl.heldCount() else 0;
    const held_enabled: bool = if (intercept_controller) |ctrl| ctrl.enabled else false;
    const selected_held_idx: ?usize = if (held_count > 0) blk: {
        const raw_sel: usize = if (intercept_controller) |ctrl| ctrl.selected_queue_index else 0;
        break :blk @min(raw_sel, held_count - 1);
    } else null;
    const now_ns = std.time.nanoTimestamp();
    const selected_held: ?InterceptController.HeldRequestView = blk: {
        if (proxy_history) break :blk null;
        const ctrl = intercept_controller orelse break :blk null;
        const idx = selected_held_idx orelse break :blk null;
        break :blk ctrl.heldAtAt(idx, now_ns);
    };
    const host_width = w_left -| 29;

    var y: u16 = 0;
    while (y < workspace_rect.height) : (y += 1) {
        // --- Left Pane: Intercept Queue or Capture History ---
        if (proxy_history) {
            try renderFullProxyHistoryPane(writer, w_left, y, events, selected_idx, panes[0].scroll_offset, panes[0].focused);
        } else if (y == 0) {
            try writer.writeAll(Theme.SURFACE_RAISED);
            const focus_badge = if (panes[0].focused) Theme.FG_ACCENT_STRONG ++ Theme.BOLD ++ "▸ " ++ Theme.RESET ++ Theme.SURFACE_RAISED else "";
            const focus_len: usize = if (panes[0].focused) 2 else 0;

            var title_buf: [96]u8 = undefined;
            const title_str = std.fmt.bufPrint(&title_buf, " 1 INTERCEPT  {s}{d} held{s}", .{
                Theme.FG_MUTED,
                held_count,
                Theme.RESET ++ Theme.SURFACE_RAISED,
            }) catch " 1 INTERCEPT";

            try writer.writeAll(Theme.FG_TEXT_STRONG ++ Theme.BOLD);
            try writer.writeAll(title_str);

            var count_buf: [24]u8 = undefined;
            const count_str = std.fmt.bufPrint(&count_buf, "{d}", .{held_count}) catch "0";
            const printed_left = 14 + count_str.len + 5;
            if (w_left > printed_left + focus_len) {
                const pad = w_left - printed_left - focus_len;
                for (0..pad) |_| try writer.writeByte(' ');
            }
            try writer.writeAll(focus_badge);
        } else if (held_count == 0) {
            const msg: ?[]const u8 = if (!held_enabled) switch (y) {
                1 => "  Interception is off.",
                2 => "  Requests pass through without stopping.",
                3 => "  Press /intercept to hold matching requests here.",
                else => null,
            } else if (y == 1)
                "  Interception is on — waiting for the first matching request."
            else
                null;
            if (msg) |m| {
                try writer.writeAll(Theme.SURFACE ++ Theme.FG_MUTED);
                const used = try cells.writeClipped(writer, m, w_left);
                try writer.writeAll(Theme.RESET);
                if (w_left > used) try cells.spaces(writer, w_left - used);
            } else {
                try writeSurfaceBlank(writer, w_left);
            }
        } else if (y == 1) {
            // Queue table header, aligned with the held row geometry.
            try writer.writeAll(Theme.SURFACE ++ Theme.FG_MUTED);
            try writer.writeAll("   #  │ METHOD  │ HOST");
            if (host_width > 3) try cells.spaces(writer, host_width - 3);
            try writer.writeAll("│ STATE");
            const printed_hdr = 26 + host_width;
            if (w_left > printed_hdr) try cells.spaces(writer, w_left - printed_hdr);
            try writer.writeAll(Theme.RESET);
        } else {
            const row_idx = @as(usize, y - 2) + panes[0].scroll_offset;
            if (row_idx < held_count) {
                if (intercept_controller) |ctrl| {
                    if (ctrl.heldAtAt(row_idx, now_ns)) |held| {
                        const is_selected = (selected_held_idx != null and row_idx == selected_held_idx.?);
                        const row_bg = if (is_selected) Theme.SELECTION_BG else Theme.SURFACE;
                        const m_color = methodColor(held.method);
                        var state_buf: [24]u8 = undefined;
                        const state_label = formatHeldState(&state_buf, held.remaining_ns);

                        try writer.writeAll(row_bg);
                        try writer.print(" {s}{d:<5}{s}│ {s}", .{
                            Theme.FG_TEXT,
                            row_idx + 1,
                            Theme.RESET ++ row_bg,
                            m_color,
                        });
                        try cells.writePadded(writer, held.method, 7);
                        try writer.writeAll(Theme.RESET ++ row_bg ++ " │ " ++ Theme.FG_TEXT);
                        try cells.writePadded(writer, held.host, host_width);
                        try writer.writeAll(Theme.RESET ++ row_bg ++ " │ " ++ Theme.FG_WARNING);
                        try cells.writePadded(writer, state_label, 8);
                        try writer.writeAll(Theme.RESET ++ row_bg);
                        const printed = 29 + host_width;
                        if (w_left > printed) try cells.spaces(writer, w_left - printed);
                    } else {
                        try writeSurfaceBlank(writer, w_left);
                    }
                } else {
                    try writeSurfaceBlank(writer, w_left);
                }
            } else {
                try writeSurfaceBlank(writer, w_left);
            }
        }

        // Primary Divider: border-strong
        const border_color = if (panes[0].focused or panes[1].focused or panes[2].focused) Theme.FG_BORDER_STRONG else Theme.FG_BORDER;
        try writer.writeAll(Theme.RESET);
        try writer.writeAll(border_color);
        try writer.writeAll("│" ++ Theme.RESET);

        // --- Right Stack (Request & Response) ---
        if (y < h_top) {
            // Top: Request Pane
            if (y == 0) {
                try writer.writeAll(Theme.SURFACE_RAISED);
                const focus_badge = if (panes[1].focused) Theme.FG_ACCENT_STRONG ++ Theme.BOLD ++ "▸ " ++ Theme.RESET ++ Theme.SURFACE_RAISED else "";
                const focus_len: usize = if (panes[1].focused) 2 else 0;

                const edit_state = if (active_editor != null and selected_held != null)
                    (if (active_editor.?.dirty) "Editable · Modified " else "Editable · Raw ")
                else
                    "Raw ";
                try writer.print("{s}{s} 2 REQUEST {s}{s}{s}{s}{s}", .{
                    Theme.FG_TEXT_STRONG,
                    Theme.BOLD,
                    Theme.RESET,
                    Theme.SURFACE_RAISED,
                    Theme.FG_MUTED,
                    edit_state,
                    Theme.RESET ++ Theme.SURFACE_RAISED,
                });
                const printed_req = 11 + edit_state.len;
                if (w_right > printed_req + focus_len) {
                    const pad = w_right - printed_req - focus_len;
                    for (0..pad) |_| try writer.writeByte(' ');
                }
                try writer.writeAll(focus_badge);
            } else {
                try writer.writeAll(Theme.SURFACE);
                const req_line = y - 1;
                var printed_line: usize = 0;

                if (!proxy_history) {
                    if (selected_held) |held| {
                        if (active_editor) |ed| {
                            printed_line = try renderEditorLine(writer, ed, req_line, w_right);
                        } else {
                            printed_line = try renderFullProxyRequestSummary(
                                writer,
                                w_right,
                                req_line,
                                held.method,
                                held.host,
                                held.path,
                                held.req_body_len,
                            );
                        }
                    }
                } else if (selected_event) |ev| {
                    printed_line = try renderFullProxyRequestSummary(
                        writer,
                        w_right,
                        req_line,
                        ev.getMethod(),
                        ev.getHost(),
                        ev.getPath(),
                        ev.req_body_len,
                    );
                }

                if (w_right > printed_line) {
                    for (0..(w_right - printed_line)) |_| try writer.writeByte(' ');
                }
            }
        } else {
            // Bottom: Response Pane
            if (y == h_top) {
                try writer.writeAll(Theme.SURFACE_RAISED);
                const focus_badge = if (panes[2].focused) Theme.FG_ACCENT_STRONG ++ Theme.BOLD ++ "▸ " ++ Theme.RESET ++ Theme.SURFACE_RAISED else "";
                const focus_len: usize = if (panes[2].focused) 2 else 0;

                if (response_header_badge) |badge| {
                    try writer.writeAll(Theme.FG_TEXT_STRONG ++ Theme.BOLD ++ " 3 RESPONSE " ++ Theme.RESET ++ Theme.SURFACE_RAISED ++ Theme.FG_ACCENT);
                    try writer.writeAll(badge);
                    try writer.writeAll(" " ++ Theme.RESET ++ Theme.SURFACE_RAISED);
                    const printed_res = 13 + badge.len + 1;
                    if (w_right > printed_res + focus_len) {
                        const pad = w_right - printed_res - focus_len;
                        for (0..pad) |_| try writer.writeByte(' ');
                    }
                    try writer.writeAll(focus_badge);
                } else {
                    try writer.writeAll(Theme.FG_TEXT_STRONG ++ Theme.BOLD ++ " 3 RESPONSE " ++ Theme.RESET ++ Theme.SURFACE_RAISED ++ Theme.FG_MUTED ++ "Pretty " ++ Theme.RESET ++ Theme.SURFACE_RAISED);
                    const printed_res = 19;
                    if (w_right > printed_res + focus_len) {
                        const pad = w_right - printed_res - focus_len;
                        for (0..pad) |_| try writer.writeByte(' ');
                    }
                    try writer.writeAll(focus_badge);
                }
            } else {
                try writer.writeAll(Theme.SURFACE);
                const res_line = y - h_top - 1;
                var printed_line: usize = 0;

                if (!proxy_history) {
                    if (selected_held != null and res_line == 0) {
                        const msg = "  Held — no response yet. /forward to send it upstream.";
                        try writer.writeAll(Theme.FG_MUTED);
                        printed_line = try cells.writeClipped(writer, msg, w_right);
                        try writer.writeAll(Theme.RESET ++ Theme.SURFACE);
                    }
                } else if (selected_event) |ev| {
                    if (res_line == 0) {
                        const s_color = ANSI.statusColor(ev.status);
                        var stat_buf: [8]u8 = undefined;
                        const stat_str = if (ev.status) |s|
                            std.fmt.bufPrint(&stat_buf, "{d}", .{s}) catch "---"
                        else
                            "---";
                        try writer.print(" HTTP/1.1 {s}{s}{s}", .{ s_color, stat_str, Theme.RESET ++ Theme.SURFACE });
                        printed_line = 10 + stat_str.len;
                    } else if (res_line == 1 and ev.res_body_len > 0) {
                        try writer.print(" {s}Content-Length:{s} {d}", .{ Theme.FG_SYNTAX_KEY, Theme.RESET ++ Theme.SURFACE ++ Theme.FG_TEXT, ev.res_body_len });
                        printed_line = 17 + std.fmt.count("{d}", .{ev.res_body_len});
                    }
                }

                if (w_right > printed_line) {
                    for (0..(w_right - printed_line)) |_| try writer.writeByte(' ');
                }
            }
        }

        try writer.writeAll(Theme.RESET ++ "\r\n");
    }
}

/// Renders single full-width pane for compact mode
fn renderCompactProxyWorkspace(
    writer: anytype,
    workspace_rect: Rect,
    panes: *[3]Pane,
    focus_ring: *const FocusRing,
    events: []const Event,
    selected_idx: usize,
    active_editor: ?*const @import("editor/mod.zig").Editor,
    response_header_badge: ?[]const u8,
    intercept_controller: ?*const InterceptController,
    proxy_history: bool,
) !void {
    const active_pane = focus_ring.active();
    panes[0].rect = workspace_rect;
    panes[0].focused = (active_pane == .history);
    panes[0].visible = (active_pane == .history);

    panes[1].rect = workspace_rect;
    panes[1].focused = (active_pane == .request);
    panes[1].visible = (active_pane == .request);

    panes[2].rect = workspace_rect;
    panes[2].focused = (active_pane == .response);
    panes[2].visible = (active_pane == .response);

    const w = workspace_rect.width;
    const selected_event: ?*const Event = if (proxy_history and events.len > 0 and selected_idx < events.len)
        &events[selected_idx]
    else
        null;
    const held_count: usize = if (intercept_controller) |ctrl| ctrl.heldCount() else 0;
    const held_enabled: bool = if (intercept_controller) |ctrl| ctrl.enabled else false;
    const selected_held_idx: ?usize = if (held_count > 0) blk: {
        const raw_sel: usize = if (intercept_controller) |ctrl| ctrl.selected_queue_index else 0;
        break :blk @min(raw_sel, held_count - 1);
    } else null;
    const now_ns = std.time.nanoTimestamp();
    const selected_held: ?InterceptController.HeldRequestView = blk: {
        if (proxy_history) break :blk null;
        const ctrl = intercept_controller orelse break :blk null;
        const idx = selected_held_idx orelse break :blk null;
        break :blk ctrl.heldAtAt(idx, now_ns);
    };

    var y: u16 = 0;
    while (y < workspace_rect.height) : (y += 1) {
        if (active_pane == .history) {
            if (proxy_history) {
                try renderCompactProxyHistoryPane(writer, w, y, events, selected_idx, panes[0].scroll_offset);
            } else if (y == 0) {
                try writer.writeAll(Theme.SURFACE_RAISED);
                try writer.writeAll(Theme.FG_TEXT_STRONG ++ Theme.BOLD ++ " 1 INTERCEPT  " ++ Theme.RESET ++ Theme.SURFACE_RAISED);
                var count_buf: [24]u8 = undefined;
                const count_str = std.fmt.bufPrint(&count_buf, "{d}", .{held_count}) catch "0";
                var held_buf: [32]u8 = undefined;
                const held_text = std.fmt.bufPrint(&held_buf, "{s} held ", .{count_str}) catch "0 held ";
                try writer.writeAll(Theme.FG_MUTED);
                try writer.writeAll(held_text);
                try writer.writeAll(Theme.RESET ++ Theme.SURFACE_RAISED);
                const focus_badge = Theme.FG_ACCENT_STRONG ++ Theme.BOLD ++ "▸ " ++ Theme.RESET ++ Theme.SURFACE_RAISED;
                const printed = 14 + held_text.len;
                if (w > printed + 2) {
                    for (0..(w - printed - 2)) |_| try writer.writeByte(' ');
                }
                try writer.writeAll(focus_badge);
            } else if (held_count == 0) {
                const msg: ?[]const u8 = if (!held_enabled) switch (y) {
                    1 => "  Interception is off.",
                    2 => "  Requests pass through without stopping.",
                    3 => "  Press /intercept to hold matching requests here.",
                    else => null,
                } else if (y == 1)
                    "  Interception is on — waiting for the first matching request."
                else
                    null;
                if (msg) |m| {
                    try writer.writeAll(Theme.SURFACE ++ Theme.FG_MUTED);
                    const used = try cells.writeClipped(writer, m, w);
                    try writer.writeAll(Theme.RESET);
                    if (w > used) try cells.spaces(writer, w - used);
                } else {
                    try writeSurfaceBlank(writer, w);
                }
            } else if (y == 1) {
                try writer.writeAll(Theme.SURFACE ++ Theme.FG_MUTED);
                const hdr = "   #   │ METHOD  │ HOST                           │ STATE  ";
                try cells.writePadded(writer, hdr, w);
                try writer.writeAll(Theme.RESET);
            } else {
                const row_idx = @as(usize, y - 2) + panes[0].scroll_offset;
                if (row_idx < held_count) {
                    if (intercept_controller) |ctrl| {
                        if (ctrl.heldAtAt(row_idx, now_ns)) |held| {
                            const is_sel = (selected_held_idx != null and row_idx == selected_held_idx.?);
                            const row_bg = if (is_sel) Theme.SELECTION_BG else Theme.SURFACE;
                            const m_color = methodColor(held.method);
                            var state_buf: [24]u8 = undefined;
                            const state_label = formatHeldState(&state_buf, held.remaining_ns);
                            try writer.writeAll(row_bg);
                            try writer.print(" {s}{d:<5}{s} │ ", .{
                                Theme.FG_TEXT,
                                row_idx + 1,
                                Theme.RESET ++ row_bg,
                            });
                            try writer.writeAll(m_color);
                            try cells.writePadded(writer, held.method, 7);
                            try writer.writeAll(Theme.RESET ++ row_bg ++ " │ " ++ Theme.FG_TEXT);
                            try cells.writePadded(writer, held.host, 30);
                            try writer.writeAll(Theme.RESET ++ row_bg ++ " │ " ++ Theme.FG_WARNING);
                            try cells.writePadded(writer, state_label, 8);
                            try writer.writeAll(Theme.RESET ++ row_bg);
                            const printed = 1 + 5 + 3 + 7 + 3 + 30 + 3 + 8;
                            if (w > printed) try cells.spaces(writer, w - printed);
                        } else {
                            try writeSurfaceBlank(writer, w);
                        }
                    } else {
                        try writeSurfaceBlank(writer, w);
                    }
                } else {
                    try writeSurfaceBlank(writer, w);
                }
            }
        } else if (active_pane == .request) {
            if (y == 0) {
                const edit_state = if (active_editor != null and selected_held != null)
                    (if (active_editor.?.dirty) "Editable · Modified " else "Editable · Raw ")
                else
                    "Raw ";
                try writer.print("{s}{s} 2 REQUEST {s}{s}{s}{s}{s}", .{
                    Theme.FG_TEXT_STRONG,
                    Theme.BOLD,
                    Theme.RESET,
                    Theme.SURFACE_RAISED,
                    Theme.FG_MUTED,
                    edit_state,
                    Theme.RESET ++ Theme.SURFACE_RAISED,
                });
                const focus_badge = Theme.FG_ACCENT_STRONG ++ Theme.BOLD ++ "▸ " ++ Theme.RESET ++ Theme.SURFACE_RAISED;
                const printed = 11 + edit_state.len;
                if (w > printed + 2) for (0..(w - printed - 2)) |_| try writer.writeByte(' ');
                try writer.writeAll(focus_badge);
            } else {
                try writer.writeAll(Theme.SURFACE);
                const line = y - 1;
                var printed: usize = 0;
                if (!proxy_history) {
                    if (selected_held) |held| {
                        if (active_editor) |ed| {
                            printed = try renderEditorLine(writer, ed, line, w);
                        } else if (line == 0) {
                            try writer.writeByte(' ');
                            const mw = @min(16, w -| 1);
                            try writer.writeAll(methodColor(held.method));
                            try cells.writePadded(writer, held.method, mw);
                            try writer.writeAll(Theme.RESET ++ Theme.SURFACE);
                            printed = 1 + mw;
                            if (w > printed) {
                                try writer.writeByte(' ');
                                printed += 1;
                                printed += try cells.writeClipped(writer, held.path, w - printed);
                            }
                        } else if (line == 1) {
                            try writer.writeAll(Theme.FG_SYNTAX_KEY ++ " Host: " ++ Theme.RESET ++ Theme.SURFACE ++ Theme.FG_TEXT);
                            printed = 7 + try cells.writeClipped(writer, held.host, w -| 7);
                        } else if (line == 2) {
                            try writer.writeAll(Theme.FG_SYNTAX_KEY ++ " User-Agent: " ++ Theme.RESET ++ Theme.SURFACE ++ Theme.FG_TEXT ++ version_mod.user_agent_token);
                            printed = " User-Agent: ".len + version_mod.user_agent_token.len;
                        } else if (line == 3 and held.req_body_len > 0) {
                            var cl_buf: [64]u8 = undefined;
                            const cl = std.fmt.bufPrint(&cl_buf, " Content-Length: {d}", .{held.req_body_len}) catch " Content-Length: 0";
                            try writer.writeAll(Theme.FG_SYNTAX_KEY);
                            try writer.writeAll(cl);
                            try writer.writeAll(Theme.RESET ++ Theme.SURFACE);
                            printed = cl.len;
                        }
                    }
                } else if (selected_event) |ev| {
                    if (line == 0) {
                        try writer.writeByte(' ');
                        try cells.writePadded(writer, ev.getMethod(), @min(16, w -| 1));
                        printed = 1 + @min(16, w -| 1);
                        if (w > printed) {
                            try writer.writeByte(' ');
                            printed += 1;
                            printed += try cells.writeClipped(writer, ev.getPath(), w - printed);
                        }
                    } else if (line == 1) {
                        try writer.writeAll(" Host: ");
                        printed = 7 + try cells.writeClipped(writer, ev.getHost(), w -| 7);
                    } else if (line == 2) {
                        try writer.writeAll(" " ++ "User-Agent: " ++ version_mod.user_agent_token);
                        printed = " User-Agent: ".len + version_mod.user_agent_token.len;
                    }
                }
                if (w > printed) for (0..(w - printed)) |_| try writer.writeByte(' ');
            }
        } else {
            // active_pane == .response
            if (y == 0) {
                if (response_header_badge) |badge| {
                    try writer.writeAll(Theme.SURFACE_RAISED ++ Theme.FG_TEXT_STRONG ++ Theme.BOLD ++ " 3 RESPONSE " ++ Theme.RESET ++ Theme.SURFACE_RAISED ++ Theme.FG_ACCENT);
                    try writer.writeAll(badge);
                    try writer.writeAll(" ");
                    const focus_badge = Theme.FG_ACCENT_STRONG ++ Theme.BOLD ++ "▸ " ++ Theme.RESET ++ Theme.SURFACE_RAISED;
                    const printed = 13 + badge.len + 1;
                    if (w > printed + 2) for (0..(w - printed - 2)) |_| try writer.writeByte(' ');
                    try writer.writeAll(focus_badge);
                } else {
                    try writer.writeAll(Theme.SURFACE_RAISED ++ Theme.FG_TEXT_STRONG ++ Theme.BOLD ++ " 3 RESPONSE " ++ Theme.RESET ++ Theme.SURFACE_RAISED ++ Theme.FG_MUTED ++ "Pretty ");
                    const focus_badge = Theme.FG_ACCENT_STRONG ++ Theme.BOLD ++ "▸ " ++ Theme.RESET ++ Theme.SURFACE_RAISED;
                    const printed = 19;
                    if (w > printed + 2) for (0..(w - printed - 2)) |_| try writer.writeByte(' ');
                    try writer.writeAll(focus_badge);
                }
            } else {
                try writer.writeAll(Theme.SURFACE);
                const line = y - 1;
                var printed: usize = 0;
                if (!proxy_history) {
                    if (selected_held != null and line == 0) {
                        const msg = "  Held — no response yet. /forward to send it upstream.";
                        try writer.writeAll(Theme.FG_MUTED);
                        printed = try cells.writeClipped(writer, msg, w);
                        try writer.writeAll(Theme.RESET ++ Theme.SURFACE);
                    }
                } else if (selected_event) |ev| {
                    if (line == 0) {
                        var stat_buf: [8]u8 = undefined;
                        const stat_str = if (ev.status) |s| std.fmt.bufPrint(&stat_buf, "{d}", .{s}) catch "---" else "---";
                        try writer.print(" HTTP/1.1 {s}", .{stat_str});
                        printed = 10 + stat_str.len;
                    } else if (line == 1 and ev.res_body_len > 0) {
                        try writer.print(" Content-Length: {d}", .{ev.res_body_len});
                        printed = 17 + std.fmt.count("{d}", .{ev.res_body_len});
                    }
                }
                if (w > printed) for (0..(w - printed)) |_| try writer.writeByte(' ');
            }
        }

        try writer.writeAll(Theme.RESET ++ "\r\n");
    }
}

fn renderSettingsWorkspace(
    writer: anytype,
    rect: Rect,
    scope: ?*const @import("../scope/mod.zig").Scope,
    keymap: ?*const @import("keybind.zig").Keymap,
    is_compact: bool,
) !void {
    const nav_width: u16 = if (is_compact or rect.width < 50) 0 else 22;
    const content_width: u16 = if (nav_width > 0) rect.width -| nav_width -| 1 else rect.width;

    const nav_items = [_][]const u8{
        "Appearance",
        "Proxy listener",
        "TLS & certificates",
        "Scope",
        "Keybindings",
        "Storage",
    };

    const inc_rows_est: usize = if (scope) |sc| (if (sc.includes.len == 0) 1 else sc.includes.len) else 1;
    const exc_rows_est: usize = if (scope) |sc| (if (sc.excludes.len == 0) 1 else sc.excludes.len) else 0;
    const scope_end_est: usize = 4 + inc_rows_est + 1 + exc_rows_est + 1;

    var y: u16 = 0;
    while (y < rect.height) : (y += 1) {
        // --- Left Nav Column (if not compact) ---
        if (nav_width > 0) {
            if (y < nav_items.len) {
                const item = nav_items[y];
                const is_active = (y == 3); // Scope
                if (is_active) {
                    try writer.writeAll(Theme.SURFACE_ACTIVE ++ Theme.FG_ACCENT_STRONG ++ Theme.BOLD ++ " › ");
                    try writer.writeAll(item);
                    const printed = 3 + item.len;
                    if (nav_width > printed) {
                        try cells.spaces(writer, nav_width - printed);
                    }
                } else {
                    try writer.writeAll(Theme.SURFACE ++ Theme.FG_MUTED ++ "   ");
                    try writer.writeAll(item);
                    const printed = 3 + item.len;
                    if (nav_width > printed) {
                        try cells.spaces(writer, nav_width - printed);
                    }
                }
            } else {
                try writer.writeAll(Theme.SURFACE);
                try cells.spaces(writer, nav_width);
            }
            try writer.writeAll(Theme.RESET ++ Theme.FG_BORDER ++ "│" ++ Theme.RESET);
        }

        // --- Right Content Column (Scope Rules) ---
        try writer.writeAll(Theme.SURFACE);
        var printed_cols: usize = 0;

        if (y == 0) {
            try writer.writeAll(Theme.FG_TEXT_STRONG ++ Theme.BOLD ++ " SCOPE RULES");
            printed_cols = 12;
        } else if (y == 1) {
            try writer.writeAll(Theme.FG_MUTED ++ " Target capture scope (read-only; use :scope commands to modify)");
            printed_cols = 64;
        } else if (y == 3) {
            const inc_count = if (scope) |s| s.includes.len else 0;
            var header_buf: [48]u8 = undefined;
            const header = std.fmt.bufPrint(&header_buf, " INCLUDE RULES ({d}/256)", .{inc_count}) catch " INCLUDE RULES";
            try writer.writeAll(Theme.FG_ACCENT ++ Theme.BOLD);
            try writer.writeAll(header);
            printed_cols = header.len;
        } else if (y >= 4 and scope != null) {
            const s = scope.?;
            const inc_rows = if (s.includes.len == 0) 1 else s.includes.len;
            const inc_end = 4 + inc_rows;

            if (y < inc_end) {
                const idx = y - 4;
                if (s.includes.len == 0) {
                    try writer.writeAll(Theme.FG_MUTED ++ "   (all hosts included by default)");
                    printed_cols = 34;
                } else {
                    const r = &s.includes[idx];
                    const origin_str = if (r.origin == .file) "[file]" else "[runtime]";
                    const origin_color = if (r.origin == .file) Theme.FG_MUTED else Theme.FG_ACCENT;
                    try writer.print("   • {s}{s}{s}  {s}{s}{s}", .{
                        Theme.FG_TEXT,
                        r.pattern_source,
                        Theme.RESET ++ Theme.SURFACE,
                        origin_color,
                        origin_str,
                        Theme.RESET ++ Theme.SURFACE,
                    });
                    printed_cols = 5 + r.pattern_source.len + 2 + origin_str.len;
                }
            } else if (y == inc_end + 1) {
                var exc_buf: [48]u8 = undefined;
                const exc_hdr = std.fmt.bufPrint(&exc_buf, " EXCLUDE RULES ({d}/256)", .{s.excludes.len}) catch " EXCLUDE RULES";
                try writer.writeAll(Theme.FG_ACCENT ++ Theme.BOLD);
                try writer.writeAll(exc_hdr);
                printed_cols = exc_hdr.len;
            } else if (y >= inc_end + 2) {
                const exc_idx = y - (inc_end + 2);
                if (s.excludes.len == 0 and exc_idx == 0) {
                    try writer.writeAll(Theme.FG_MUTED ++ "   (none)");
                    printed_cols = 9;
                } else if (exc_idx < s.excludes.len) {
                    const r = &s.excludes[exc_idx];
                    const origin_str = if (r.origin == .file) "[file]" else "[runtime]";
                    const origin_color = if (r.origin == .file) Theme.FG_MUTED else Theme.FG_ACCENT;
                    try writer.print("   • {s}{s}{s}  {s}{s}{s}", .{
                        Theme.FG_TEXT,
                        r.pattern_source,
                        Theme.RESET ++ Theme.SURFACE,
                        origin_color,
                        origin_str,
                        Theme.RESET ++ Theme.SURFACE,
                    });
                    printed_cols = 5 + r.pattern_source.len + 2 + origin_str.len;
                }
            }
        }

        if (keymap != null and y >= scope_end_est) {
            const km = keymap.?;
            const kb_row: usize = @as(usize, y) - scope_end_est;
            if (kb_row == 0) {
                try writer.writeAll(Theme.FG_ACCENT ++ Theme.BOLD ++ " KEYBINDINGS");
                printed_cols = 12;
            } else if (kb_row == 1) {
                try writer.writeAll(Theme.FG_MUTED ++ " origin: [config] overrides [default]");
                printed_cols = 36;
            } else {
                const line_idx = kb_row - 2;
                if (line_idx < km.len) {
                    const e = &km.entries[line_idx];
                    var key_buf: [48]u8 = undefined;
                    const key_str = keybind.formatKeySpec(e.spec, &key_buf);
                    var line_buf: [160]u8 = undefined;
                    const line = std.fmt.bufPrint(&line_buf, "   {s}: {s} -> {s}  [config]", .{
                        e.context.label(),
                        key_str,
                        e.action.label(),
                    }) catch "   keybinding";
                    try writer.writeAll(Theme.FG_TEXT);
                    const n = try cells.writeClipped(writer, line, content_width);
                    printed_cols = n;
                } else {
                    const d_idx = line_idx - km.len;
                    const defaults = keybind.defaultBindings();
                    if (d_idx < defaults.len) {
                        const d = defaults[d_idx];
                        var line_buf: [160]u8 = undefined;
                        const line = std.fmt.bufPrint(&line_buf, "   {s}: {s} -> {s}  [default]", .{
                            d.context.label(),
                            d.key,
                            d.action.label(),
                        }) catch "   keybinding";
                        try writer.writeAll(Theme.FG_MUTED);
                        const n = try cells.writeClipped(writer, line, content_width);
                        printed_cols = n;
                    }
                }
            }
        }

        if (content_width > printed_cols) {
            try cells.spaces(writer, content_width - printed_cols);
        }
        try writer.writeAll(Theme.RESET ++ "\r\n");
    }
}

fn renderPlaceholderWorkspace(writer: anytype, rect: Rect, tab: Tab) !void {
    var y: u16 = 0;
    while (y < rect.height) : (y += 1) {
        try writer.writeAll(Theme.SURFACE);
        if (y == rect.height / 2) {
            var msg_buf: [96]u8 = undefined;
            const msg = std.fmt.bufPrint(&msg_buf, "{s} is planned for Stage 200+", .{tab.name()}) catch "Planned for Stage 200+";
            const msg_width = cells.width(msg);
            const pad = if (rect.width > msg_width) (rect.width - msg_width) / 2 else 0;
            try cells.spaces(writer, pad);
            try writer.writeAll(Theme.FG_MUTED);
            const used = try cells.writeClipped(writer, msg, rect.width -| pad);
            try writer.writeAll(Theme.RESET ++ Theme.SURFACE);
            try cells.spaces(writer, rect.width -| pad -| used);
        } else {
            try cells.spaces(writer, rect.width);
        }
        try writer.writeAll(Theme.RESET ++ "\r\n");
    }
}

fn renderDiffTitle(
    writer: anytype,
    pair: *const DiffPair,
    width: usize,
    focus_badge: []const u8,
    focus_len: usize,
) !void {
    var header_buf: [160]u8 = undefined;
    const header = repeater_diff.headerText(&header_buf, pair);
    try writer.writeAll(Theme.SURFACE_RAISED ++ Theme.FG_TEXT_STRONG ++ Theme.BOLD ++ " 2 DIFF " ++ Theme.RESET ++ Theme.SURFACE_RAISED ++ Theme.FG_MUTED);
    try writer.writeAll(header);
    var printed: usize = 8 + cells.width(header);
    if (pair.stale) {
        try writer.writeAll(Theme.FG_WARNING ++ " [STALE]" ++ Theme.RESET ++ Theme.SURFACE_RAISED);
        printed += 8;
    }
    if (width > printed + focus_len) {
        for (0..(width - printed - focus_len)) |_| try writer.writeByte(' ');
    }
    try writer.writeAll(focus_badge);
}

fn renderDiffBodyRow(
    writer: anytype,
    pair: *const DiffPair,
    body_row: usize,
    width: usize,
    visible_rows: usize,
) !void {
    const view = &pair.view;
    const scroll = if (view.display.len > visible_rows)
        @min(pair.scroll, view.display.len - visible_rows)
    else
        0;
    const idx = scroll + body_row;
    if (idx < view.display.len) {
        _ = try repeater_diff.renderRow(writer, pair, idx, width);
    } else {
        try writer.writeAll(Theme.SURFACE);
        for (0..width) |_| try writer.writeByte(' ');
    }
}

fn renderFullRepeaterWorkspace(
    writer: anytype,
    workspace_rect: Rect,
    tab: *const @import("../repeater/mod.zig").RepeaterTab,
    focus_ring: *const FocusRing,
    response_scroll_offset: usize,
    response_header_badge: ?[]const u8,
    response_display_override: ?[]const u8,
) !void {
    const w_left = (workspace_rect.width - 1) / 2;
    const w_right = workspace_rect.width - w_left - 1;

    const req_focused = (focus_ring.active() == .request);
    const resp_focused = (focus_ring.active() == .response or focus_ring.active() == .history);

    var y: u16 = 0;
    while (y < workspace_rect.height) : (y += 1) {
        // --- Left Pane: Request Editor ---
        if (y == 0) {
            try writer.writeAll(Theme.SURFACE_RAISED);
            const focus_badge = if (req_focused) Theme.FG_ACCENT_STRONG ++ Theme.BOLD ++ "▸ " ++ Theme.RESET ++ Theme.SURFACE_RAISED else "";
            const focus_len: usize = if (req_focused) 2 else 0;

            const edit_state = if (tab.editor.dirty) "Modified " else "Raw ";
            try writer.print("{s}{s} 1 REQUEST {s}{s}{s}{s}{s}", .{
                Theme.FG_TEXT_STRONG,
                Theme.BOLD,
                Theme.RESET,
                Theme.SURFACE_RAISED,
                Theme.FG_MUTED,
                edit_state,
                Theme.RESET ++ Theme.SURFACE_RAISED,
            });
            const printed = 11 + edit_state.len;
            if (w_left > printed + focus_len) {
                for (0..(w_left - printed - focus_len)) |_| try writer.writeByte(' ');
            }
            try writer.writeAll(focus_badge);
        } else {
            try writer.writeAll(Theme.SURFACE);
            const req_line = y - 1;
            const printed = try renderEditorLine(writer, &tab.editor, req_line, w_left);
            if (w_left > printed) {
                for (0..(w_left - printed)) |_| try writer.writeByte(' ');
            }
        }

        // --- Middle Divider ---
        try writer.writeAll(Theme.RESET ++ Theme.SURFACE_RAISED ++ Theme.FG_BORDER ++ "│" ++ Theme.RESET);

        // --- Right Pane: Diff, History, or Response ---
        if (tab.diff_pair) |*pair| {
            if (y == 0) {
                const focus_badge = if (resp_focused) Theme.FG_ACCENT_STRONG ++ Theme.BOLD ++ "▸ " ++ Theme.RESET ++ Theme.SURFACE_RAISED else "";
                const focus_len: usize = if (resp_focused) 2 else 0;
                try renderDiffTitle(writer, pair, w_right, focus_badge, focus_len);
            } else {
                const visible_rows: usize = if (workspace_rect.height > 1) workspace_rect.height - 1 else 0;
                try renderDiffBodyRow(writer, pair, y - 1, w_right, visible_rows);
            }
        } else if (tab.history_open) {
            if (y == 0) {
                try writer.writeAll(Theme.SURFACE_RAISED);
                const focus_badge = if (resp_focused) Theme.FG_ACCENT_STRONG ++ Theme.BOLD ++ "▸ " ++ Theme.RESET ++ Theme.SURFACE_RAISED else "";
                const focus_len: usize = if (resp_focused) 2 else 0;

                var title_buf: [64]u8 = undefined;
                const title_str = std.fmt.bufPrint(&title_buf, " 2 HISTORY  {s}{d} items{s}", .{
                    Theme.FG_MUTED,
                    tab.history.items.len,
                    Theme.RESET ++ Theme.SURFACE_RAISED,
                }) catch " 2 HISTORY";

                try writer.writeAll(Theme.FG_TEXT_STRONG ++ Theme.BOLD);
                try writer.writeAll(title_str);
                const printed = 12 + std.fmt.count("{d}", .{tab.history.items.len}) + 6;
                if (w_right > printed + focus_len) {
                    for (0..(w_right - printed - focus_len)) |_| try writer.writeByte(' ');
                }
                try writer.writeAll(focus_badge);
            } else if (y == 1) {
                try writer.writeAll(Theme.SURFACE ++ Theme.FG_MUTED);
                const header = "   #   │ Started        │ Duration   │ Status │ Bytes    ";
                try cells.writePadded(writer, header, w_right);
            } else {
                const hist_row = (y - 2);
                if (hist_row < tab.history.items.len) {
                    const actual_idx = tab.history.items.len - 1 - hist_row;
                    const item = &tab.history.items[actual_idx];
                    const is_sel = (hist_row == tab.history_selection);
                    const row_bg = if (is_sel) Theme.SELECTION_BG else Theme.SURFACE;

                    var dur_buf: [16]u8 = undefined;
                    var bytes_buf: [16]u8 = undefined;

                    var dur_str: []const u8 = "---";
                    var stat_str: []const u8 = "---";
                    var stat_fg: []const u8 = Theme.FG_MUTED;
                    var bytes_str: []const u8 = "0 B";

                    if (item.response) |*resp| {
                        const dur_ms = resp.duration_ns / 1_000_000;
                        dur_str = std.fmt.bufPrint(&dur_buf, "{d} ms", .{dur_ms}) catch "---";
                        bytes_str = formatSize(&bytes_buf, resp.raw.len);
                        if (resp.raw.len >= 12 and std.mem.startsWith(u8, resp.raw, "HTTP/")) {
                            if (std.mem.indexOfScalar(u8, resp.raw, ' ')) |sp1| {
                                const rest = resp.raw[sp1 + 1 ..];
                                const code_len = @min(3, rest.len);
                                stat_str = rest[0..code_len];
                                if (std.fmt.parseInt(u16, stat_str, 10)) |code| {
                                    stat_fg = ANSI.statusColor(code);
                                } else |_| {}
                            }
                        }
                    } else if (item.error_message != null) {
                        stat_str = "ERR";
                        stat_fg = Theme.FG_DANGER;
                    }

                    try writer.writeAll(row_bg);
                    try writer.print(" {s}{d:<5}{s}│ {s:<14} │ {s:<10} │ {s}{s:<6}{s}│ {s:<8}", .{
                        Theme.FG_TEXT,
                        actual_idx + 1,
                        Theme.RESET ++ row_bg,
                        "recent",
                        dur_str,
                        stat_fg,
                        stat_str,
                        Theme.RESET ++ row_bg,
                        bytes_str,
                    });
                    const printed = 1 + 5 + 2 + 16 + 3 + 12 + 3 + 8 + 2 + 8;
                    if (w_right > printed) {
                        for (0..(w_right - printed)) |_| try writer.writeByte(' ');
                    }
                } else {
                    try writer.writeAll(Theme.SURFACE);
                    for (0..w_right) |_| try writer.writeByte(' ');
                }
            }
        } else {
            // Latest Response
            if (y == 0) {
                try writer.writeAll(Theme.SURFACE_RAISED);
                const focus_badge = if (resp_focused) Theme.FG_ACCENT_STRONG ++ Theme.BOLD ++ "▸ " ++ Theme.RESET ++ Theme.SURFACE_RAISED else "";
                const focus_len: usize = if (resp_focused) 2 else 0;

                var title_buf: [96]u8 = undefined;
                var title_str: []const u8 = " 2 RESPONSE  Raw";
                var title_visible: usize = 16;
                if (response_header_badge) |badge| {
                    title_str = std.fmt.bufPrint(&title_buf, " 2 RESPONSE  {s}{s}{s}", .{
                        Theme.FG_ACCENT,
                        badge,
                        Theme.RESET ++ Theme.SURFACE_RAISED,
                    }) catch " 2 RESPONSE";
                    title_visible = 13 + cells.width(badge);
                } else if (tab.response) |*resp| {
                    const dur_ms = resp.duration_ns / 1_000_000;
                    var b_buf: [16]u8 = undefined;
                    const b_str = formatSize(&b_buf, resp.raw.len);
                    title_str = std.fmt.bufPrint(&title_buf, " 2 RESPONSE  {s}{d}ms  {s}{s}", .{
                        Theme.FG_MUTED,
                        dur_ms,
                        b_str,
                        Theme.RESET ++ Theme.SURFACE_RAISED,
                    }) catch " 2 RESPONSE";
                    title_visible = 13 + std.fmt.count("{d}", .{dur_ms}) + 2 + 2 + b_str.len;
                } else if (tab.state == .failed) {
                    title_str = " 2 RESPONSE  " ++ Theme.FG_DANGER ++ "FAILED" ++ Theme.RESET ++ Theme.SURFACE_RAISED;
                    title_visible = 13 + 6;
                } else if (tab.state != .idle and tab.state != .complete) {
                    const st = tab.state.toUppercase();
                    title_str = std.fmt.bufPrint(&title_buf, " 2 RESPONSE  {s}{s}{s}", .{
                        Theme.FG_INFO,
                        st,
                        Theme.RESET ++ Theme.SURFACE_RAISED,
                    }) catch " 2 RESPONSE";
                    title_visible = 13 + st.len;
                }

                try writer.writeAll(Theme.FG_TEXT_STRONG ++ Theme.BOLD);
                try writer.writeAll(title_str);
                if (w_right > title_visible + focus_len) {
                    for (0..(w_right - title_visible - focus_len)) |_| try writer.writeByte(' ');
                }
                try writer.writeAll(focus_badge);
            } else {
                try writer.writeAll(Theme.SURFACE);
                const res_line = (y - 1) + response_scroll_offset;
                var printed: usize = 0;

                if (tab.response) |*resp| {
                    const raw_to_render = if (response_display_override) |override| override else resp.raw;
                    var cur_line: usize = 0;
                    var line_start: usize = 0;
                    var found = false;
                    var i: usize = 0;
                    while (i < raw_to_render.len) : (i += 1) {
                        if (raw_to_render[i] == '\n') {
                            if (cur_line == res_line) {
                                var l_end = i;
                                if (l_end > line_start and raw_to_render[l_end - 1] == '\r') l_end -= 1;
                                const slice = raw_to_render[line_start..l_end];
                                try writer.writeAll(" ");
                                const clipped = try cells.writeClipped(writer, slice, w_right -| 1);
                                printed = 1 + clipped;
                                found = true;
                                break;
                            }
                            cur_line += 1;
                            line_start = i + 1;
                        }
                    }
                    if (!found and cur_line == res_line and line_start < raw_to_render.len) {
                        const slice = raw_to_render[line_start..];
                        try writer.writeAll(" ");
                        const clipped = try cells.writeClipped(writer, slice, w_right -| 1);
                        printed = 1 + clipped;
                        found = true;
                    }

                    if (resp.truncated and res_line == cur_line) {
                        const trunc_notice = Theme.FG_WARNING ++ " [TRUNCATED: 10MB CAP REACHED]" ++ Theme.RESET ++ Theme.SURFACE;
                        try writer.writeAll(trunc_notice);
                        printed += 30;
                    }
                } else if (tab.state == .failed and tab.history.items.len > 0) {
                    if (res_line == 0) {
                        const last_err = tab.history.items[tab.history.items.len - 1].error_message orelse "Request failed";
                        try writer.print(" {s}Error: {s}{s}", .{ Theme.FG_DANGER, last_err, Theme.RESET ++ Theme.SURFACE });
                        printed = 8 + last_err.len;
                    }
                } else if (tab.state != .idle and tab.state != .complete and tab.state != .failed) {
                    if (res_line == 0) {
                        try writer.print(" {s}Sending request... ({s}){s}", .{ Theme.FG_INFO, tab.state.toUppercase(), Theme.RESET ++ Theme.SURFACE });
                        printed = 22 + tab.state.toUppercase().len;
                    }
                } else {
                    if (res_line == 0) {
                        try writer.writeAll(Theme.FG_MUTED ++ " (No response received yet)" ++ Theme.RESET ++ Theme.SURFACE);
                        printed = 27;
                    }
                }

                if (w_right > printed) {
                    for (0..(w_right - printed)) |_| try writer.writeByte(' ');
                }
            }
        }

        try writer.writeAll(Theme.RESET ++ "\r\n");
    }
}

fn renderCompactRepeaterWorkspace(
    writer: anytype,
    workspace_rect: Rect,
    tab: *const @import("../repeater/mod.zig").RepeaterTab,
    focus_ring: *const FocusRing,
    response_scroll_offset: usize,
    response_header_badge: ?[]const u8,
    response_display_override: ?[]const u8,
) !void {
    const active_pane = focus_ring.active();
    const w = workspace_rect.width;

    var y: u16 = 0;
    while (y < workspace_rect.height) : (y += 1) {
        if (active_pane != .response and active_pane != .history) {
            // Render Request Editor full width
            if (y == 0) {
                try writer.writeAll(Theme.SURFACE_RAISED);
                const edit_state = if (tab.editor.dirty) "Modified " else "Raw ";
                try writer.print("{s}{s} 1 REQUEST {s}{s}{s}{s}{s}", .{
                    Theme.FG_TEXT_STRONG,
                    Theme.BOLD,
                    Theme.RESET,
                    Theme.SURFACE_RAISED,
                    Theme.FG_MUTED,
                    edit_state,
                    Theme.RESET ++ Theme.SURFACE_RAISED,
                });
                const focus_badge = Theme.FG_ACCENT_STRONG ++ Theme.BOLD ++ "▸ " ++ Theme.RESET ++ Theme.SURFACE_RAISED;
                const printed = 11 + edit_state.len;
                if (w > printed + 2) for (0..(w - printed - 2)) |_| try writer.writeByte(' ');
                try writer.writeAll(focus_badge);
            } else {
                try writer.writeAll(Theme.SURFACE);
                const req_line = y - 1;
                const printed = try renderEditorLine(writer, &tab.editor, req_line, w);
                if (w > printed) for (0..(w - printed)) |_| try writer.writeByte(' ');
            }
        } else {
            // Render Diff, Response, or History full width
            if (tab.diff_pair) |*pair| {
                if (y == 0) {
                    const focus_badge = Theme.FG_ACCENT_STRONG ++ Theme.BOLD ++ "▸ " ++ Theme.RESET ++ Theme.SURFACE_RAISED;
                    try renderDiffTitle(writer, pair, w, focus_badge, 2);
                } else {
                    const visible_rows: usize = if (workspace_rect.height > 1) workspace_rect.height - 1 else 0;
                    try renderDiffBodyRow(writer, pair, y - 1, w, visible_rows);
                }
            } else if (tab.history_open) {
                if (y == 0) {
                    try writer.writeAll(Theme.SURFACE_RAISED ++ Theme.FG_TEXT_STRONG ++ Theme.BOLD ++ " 2 HISTORY " ++ Theme.RESET ++ Theme.SURFACE_RAISED);
                    const focus_badge = Theme.FG_ACCENT_STRONG ++ Theme.BOLD ++ "▸ " ++ Theme.RESET ++ Theme.SURFACE_RAISED;
                    if (w > 11 + 2) for (0..(w - 13)) |_| try writer.writeByte(' ');
                    try writer.writeAll(focus_badge);
                } else if (y == 1) {
                    try writer.writeAll(Theme.SURFACE ++ Theme.FG_MUTED);
                    const header = "   #   │ Started        │ Duration   │ Status │ Bytes    ";
                    try cells.writePadded(writer, header, w);
                } else {
                    const hist_row = (y - 2);
                    if (hist_row < tab.history.items.len) {
                        const actual_idx = tab.history.items.len - 1 - hist_row;
                        const item = &tab.history.items[actual_idx];
                        const is_sel = (hist_row == tab.history_selection);
                        const row_bg = if (is_sel) Theme.SELECTION_BG else Theme.SURFACE;
                        try writer.writeAll(row_bg);
                        try writer.print(" {d:<5} │ {s:<14} │ {s:<10} │ {s:<6} │", .{
                            actual_idx + 1,
                            "recent",
                            "---",
                            if (item.error_message != null) "ERR" else "OK",
                        });
                        const printed = 1 + 5 + 3 + 14 + 3 + 10 + 3 + 6 + 2;
                        if (w > printed) for (0..(w - printed)) |_| try writer.writeByte(' ');
                    } else {
                        try writer.writeAll(Theme.SURFACE);
                        for (0..w) |_| try writer.writeByte(' ');
                    }
                }
            } else {
                if (y == 0) {
                    if (response_header_badge) |badge| {
                        try writer.writeAll(Theme.SURFACE_RAISED ++ Theme.FG_TEXT_STRONG ++ Theme.BOLD ++ " 2 RESPONSE " ++ Theme.RESET ++ Theme.SURFACE_RAISED ++ Theme.FG_ACCENT);
                        try writer.writeAll(badge);
                        try writer.writeAll(" ");
                        const focus_badge = Theme.FG_ACCENT_STRONG ++ Theme.BOLD ++ "▸ " ++ Theme.RESET ++ Theme.SURFACE_RAISED;
                        const printed = 12 + badge.len + 1;
                        if (w > printed + 2) for (0..(w - printed - 2)) |_| try writer.writeByte(' ');
                        try writer.writeAll(focus_badge);
                    } else {
                        try writer.writeAll(Theme.SURFACE_RAISED ++ Theme.FG_TEXT_STRONG ++ Theme.BOLD ++ " 2 RESPONSE " ++ Theme.RESET ++ Theme.SURFACE_RAISED);
                        const focus_badge = Theme.FG_ACCENT_STRONG ++ Theme.BOLD ++ "▸ " ++ Theme.RESET ++ Theme.SURFACE_RAISED;
                        if (w > 12 + 2) for (0..(w - 14)) |_| try writer.writeByte(' ');
                        try writer.writeAll(focus_badge);
                    }
                } else {
                    try writer.writeAll(Theme.SURFACE);
                    const res_line = (y - 1) + response_scroll_offset;
                    var printed: usize = 0;
                    if (tab.response) |*resp| {
                        const raw_to_render = if (response_display_override) |override| override else resp.raw;
                        var cur_line: usize = 0;
                        var line_start: usize = 0;
                        var found = false;
                        var i: usize = 0;
                        while (i < raw_to_render.len) : (i += 1) {
                            if (raw_to_render[i] == '\n') {
                                if (cur_line == res_line) {
                                    var l_end = i;
                                    if (l_end > line_start and raw_to_render[l_end - 1] == '\r') l_end -= 1;
                                    const slice = raw_to_render[line_start..l_end];
                                    try writer.writeAll(" ");
                                    const clipped = try cells.writeClipped(writer, slice, w -| 1);
                                    printed = 1 + clipped;
                                    found = true;
                                    break;
                                }
                                cur_line += 1;
                                line_start = i + 1;
                            }
                        }
                        if (!found and cur_line == res_line and line_start < raw_to_render.len) {
                            const slice = raw_to_render[line_start..];
                            try writer.writeAll(" ");
                            const clipped = try cells.writeClipped(writer, slice, w -| 1);
                            printed = 1 + clipped;
                        }
                    } else {
                        if (res_line == 0) {
                            try writer.writeAll(Theme.FG_MUTED ++ " (No response received yet)" ++ Theme.RESET ++ Theme.SURFACE);
                            printed = 27;
                        }
                    }
                    if (w > printed) for (0..(w - printed)) |_| try writer.writeByte(' ');
                }
            }
        }
        try writer.writeAll(Theme.RESET ++ "\r\n");
    }
}
