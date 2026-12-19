const std = @import("std");
const theme = @import("../theme.zig");
const Theme = theme.Theme;
const cells = @import("../cells.zig");
const layout_mod = @import("../layout.zig");
const Rect = layout_mod.Rect;
const controller_mod = @import("../../fuzzer/controller.zig");
const FuzzerController = controller_mod.FuzzerController;
const payload_config_widget = @import("../widgets/payload_config.zig");
const UiConfig = @import("../../config/model.zig").UiConfig;
const fuzzer_results_widget = @import("../widgets/fuzzer_results.zig");
const result_mod = @import("../../fuzzer/result.zig");
const DisplayResult = result_mod.DisplayResult;

pub const FullLayoutDimensions = struct {
    template_width: u16,
    payload_width: u16,
    upper_height: u16,
    results_height: u16,
};

pub fn computeFullLayout(workspace_width: u16, workspace_height: u16) FullLayoutDimensions {
    const raw_upper = @divTrunc(@as(u32, workspace_height) * 45, 100);
    const upper_h: u16 = if (workspace_height < 12)
        @min(workspace_height, 7)
    else
        @max(@as(u16, 7), @as(u16, @intCast(raw_upper)));

    const results_h: u16 = if (workspace_height > upper_h + 1)
        workspace_height - upper_h - 1
    else
        0;

    const template_w = if (workspace_width > 1)
        @as(u16, @intCast(@divTrunc(@as(u32, workspace_width - 1) * 60, 100)))
    else
        0;

    const payload_w = if (workspace_width > template_w + 1)
        workspace_width - template_w - 1
    else
        0;

    return .{
        .template_width = template_w,
        .payload_width = payload_w,
        .upper_height = upper_h,
        .results_height = results_h,
    };
}

pub fn renderEditorLineForFuzzer(
    writer: anytype,
    ed: *const @import("../editor/mod.zig").Editor,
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
    const buf_len = ed.document.buffer.len();

    // Determine position state at line start by scanning from 0
    var in_pos = false;
    var scan_idx: usize = 0;
    while (scan_idx < lr.start) {
        if (scan_idx + 4 <= buf_len and
            ed.document.buffer.byteAt(scan_idx) == 0xC2 and ed.document.buffer.byteAt(scan_idx + 1) == 0xA7 and
            ed.document.buffer.byteAt(scan_idx + 2) == 0xC2 and ed.document.buffer.byteAt(scan_idx + 3) == 0xA7)
        {
            scan_idx += 4;
        } else if (scan_idx + 2 <= buf_len and
            ed.document.buffer.byteAt(scan_idx) == 0xC2 and ed.document.buffer.byteAt(scan_idx + 1) == 0xA7)
        {
            in_pos = !in_pos;
            scan_idx += 2;
        } else {
            scan_idx += 1;
        }
    }

    var offset = lr.start;
    while (offset < lr.content_end and printed_line < max_width) {
        // Check for literal §§ vs single § marker
        const is_marker_pair = (offset + 4 <= buf_len and
            ed.document.buffer.byteAt(offset) == 0xC2 and ed.document.buffer.byteAt(offset + 1) == 0xA7 and
            ed.document.buffer.byteAt(offset + 2) == 0xC2 and ed.document.buffer.byteAt(offset + 3) == 0xA7);

        if (is_marker_pair) {
            // Literal §§: two characters, not a marker boundary.
            const is_cursor1 = is_cursor_line and (offset == cursor_offset);
            const is_visual1 = if (visual_range) |vr| (offset >= vr.start and offset < vr.end) else false;

            if (is_cursor1) {
                try writer.writeAll(Theme.INVERT ++ Theme.FG_ACCENT_STRONG);
            } else if (is_visual1) {
                try writer.writeAll(Theme.SELECTION_BG ++ Theme.FG_TEXT_STRONG);
            } else if (in_pos) {
                try writer.writeAll(Theme.SELECTION_BG ++ Theme.FG_TEXT);
            } else {
                try writer.writeAll(Theme.SURFACE ++ Theme.FG_TEXT);
            }
            try writer.writeAll("\xC2\xA7");
            try writer.writeAll(Theme.RESET ++ Theme.SURFACE);
            printed_line += 1;
            offset += 2;

            if (printed_line < max_width) {
                const is_cursor2 = is_cursor_line and (offset == cursor_offset);
                const is_visual2 = if (visual_range) |vr| (offset >= vr.start and offset < vr.end) else false;

                if (is_cursor2) {
                    try writer.writeAll(Theme.INVERT ++ Theme.FG_ACCENT_STRONG);
                } else if (is_visual2) {
                    try writer.writeAll(Theme.SELECTION_BG ++ Theme.FG_TEXT_STRONG);
                } else if (in_pos) {
                    try writer.writeAll(Theme.SELECTION_BG ++ Theme.FG_TEXT);
                } else {
                    try writer.writeAll(Theme.SURFACE ++ Theme.FG_TEXT);
                }
                try writer.writeAll("\xC2\xA7");
                try writer.writeAll(Theme.RESET ++ Theme.SURFACE);
                printed_line += 1;
                offset += 2;
            } else {
                offset += 2;
            }
            continue;
        }

        const is_single_marker = (offset + 2 <= buf_len and
            ed.document.buffer.byteAt(offset) == 0xC2 and ed.document.buffer.byteAt(offset + 1) == 0xA7);

        const is_cursor = is_cursor_line and (offset == cursor_offset);
        const is_visual = if (visual_range) |vr| (offset >= vr.start and offset < vr.end) else false;

        if (is_single_marker) {
            // Marker: accent_strong + underline
            if (is_cursor) {
                try writer.writeAll(Theme.INVERT ++ Theme.FG_ACCENT_STRONG);
            } else if (is_visual) {
                try writer.writeAll(Theme.SELECTION_BG ++ Theme.FG_TEXT_STRONG);
            } else {
                try writer.writeAll(Theme.SURFACE ++ Theme.FG_ACCENT_STRONG ++ Theme.UNDERLINE);
            }
            try writer.writeAll("\xC2\xA7");
            try writer.writeAll(Theme.RESET ++ Theme.SURFACE);
            printed_line += 1;
            offset += 2;
            in_pos = !in_pos;
            continue;
        }

        const b = ed.document.buffer.byteAt(offset).?;
        const maybe_span = ed.highlight_cache.findSpanAt(offset);
        if (is_cursor) {
            try writer.writeAll(Theme.INVERT ++ Theme.FG_ACCENT_STRONG);
        } else if (is_visual) {
            try writer.writeAll(Theme.SELECTION_BG ++ Theme.FG_TEXT_STRONG);
        } else if (in_pos) {
            try writer.writeAll(Theme.SELECTION_BG ++ Theme.FG_TEXT);
        } else if (maybe_span) |sp| {
            try writer.writeAll(Theme.SURFACE);
            try writer.writeAll(@import("../../highlight/mod.zig").styleForKind(sp.kind));
        } else {
            try writer.writeAll(Theme.SURFACE ++ Theme.FG_TEXT);
        }

        if (b < 0x80) {
            if (b == '\t') {
                try writer.writeByte(' ');
            } else if (b == '\r') {
                try writer.writeByte(' ');
            } else {
                try writer.writeByte(b);
            }
            printed_line += 1;
            offset += 1;
        } else {
            const seq_len = std.unicode.utf8ByteSequenceLength(b) catch 1;
            var u8_buf: [4]u8 = undefined;
            ed.document.buffer.copyRange(u8_buf[0..seq_len], offset, offset + seq_len) catch {};
            try writer.writeAll(u8_buf[0..seq_len]);
            printed_line += 1;
            offset += seq_len;
        }

        try writer.writeAll(Theme.RESET ++ Theme.SURFACE);
    }

    if (is_cursor_line and cursor_offset >= lr.content_end and printed_line < max_width) {
        try writer.writeAll(Theme.INVERT ++ Theme.FG_ACCENT_STRONG ++ " " ++ Theme.RESET ++ Theme.SURFACE);
        printed_line += 1;
    }

    const is_line_mode = (ed.selection != null and ed.selection.?.kind == .line);
    const line_is_selected = if (visual_range) |vr| (lr.start < vr.end and lr.next_start > vr.start) else false;
    if (is_line_mode and line_is_selected and printed_line < max_width) {
        try writer.writeAll(Theme.SELECTION_BG);
        while (printed_line < max_width) : (printed_line += 1) {
            try writer.writeByte(' ');
        }
        try writer.writeAll(Theme.RESET ++ Theme.SURFACE);
    }

    try writer.writeAll(Theme.RESET ++ Theme.SURFACE);
    return printed_line;
}

pub fn renderFuzzerWorkspace(
    writer: anytype,
    rect: Rect,
    ctrl: *const FuzzerController,
    config: *const UiConfig,
) !void {
    // 1. Below minimum size check
    if (rect.width < config.minimum_width or rect.height < config.minimum_height) {
        var y: u16 = 0;
        while (y < rect.height) : (y += 1) {
            try writer.writeAll(Theme.SURFACE);
            if (y == rect.height / 2) {
                var msg_buf: [64]u8 = undefined;
                const msg = std.fmt.bufPrint(&msg_buf, "Terminal too small: need {d}x{d}", .{ config.minimum_width, config.minimum_height }) catch "Terminal too small";
                const msg_width = cells.width(msg);
                const pad = if (rect.width > msg_width) (rect.width - msg_width) / 2 else 0;
                try cells.spaces(writer, pad);
                try writer.writeAll(Theme.FG_WARNING ++ Theme.BOLD);
                const used = try cells.writeClipped(writer, msg, rect.width -| pad);
                try writer.writeAll(Theme.RESET ++ Theme.SURFACE);
                try cells.spaces(writer, rect.width -| pad -| used);
            } else {
                try cells.spaces(writer, rect.width);
            }
            try writer.writeAll(Theme.RESET ++ "\r\n");
        }
        return;
    }

    const is_full = (rect.width >= config.compact_width and rect.height >= 12);

    if (is_full) {
        try renderFullLayout(writer, rect, ctrl);
    } else {
        try renderCompactLayout(writer, rect, ctrl);
    }
}

fn renderFullLayout(writer: anytype, rect: Rect, ctrl: *const FuzzerController) !void {
    const dims = computeFullLayout(rect.width, rect.height);
    const model = &ctrl.model;

    const template_focused = (model.active_pane == .template);
    const config_focused = (model.active_pane == .payload_config);
    const results_focused = (model.active_pane == .results);

    // Render upper region (rows 0 .. dims.upper_height - 1)
    var y: u16 = 0;
    while (y < dims.upper_height) : (y += 1) {
        // --- Left: Request Template ---
        if (y == 0) {
            // Header: "1 Request Template · N positions"
            try writer.writeAll(Theme.SURFACE_RAISED);
            const border_col = if (template_focused) Theme.FG_ACCENT_STRONG else Theme.FG_BORDER;
            _ = border_col;

            var title_buf: [64]u8 = undefined;
            const n_pos = model.positionCount();
            const title = if (n_pos) |n|
                std.fmt.bufPrint(&title_buf, " 1 Request Template · {d} positions", .{n}) catch " 1 Request Template"
            else
                " 1 Request Template · ? positions";
            const focus_badge = if (template_focused) Theme.FG_ACCENT_STRONG ++ Theme.BOLD ++ "▸ " ++ Theme.RESET ++ Theme.SURFACE_RAISED else "";
            const focus_len: usize = if (template_focused) 2 else 0;

            try writer.writeAll(Theme.FG_TEXT_STRONG ++ Theme.BOLD);
            try writer.writeAll(title);
            try writer.writeAll(Theme.RESET ++ Theme.SURFACE_RAISED);
            const printed = title.len;
            if (dims.template_width > printed + focus_len) {
                try cells.spaces(writer, dims.template_width - printed - focus_len);
            }
            try writer.writeAll(focus_badge);
        } else {
            try writer.writeAll(Theme.SURFACE);
            const line = y - 1;
            const printed = try renderEditorLineForFuzzer(writer, &model.editor, line, dims.template_width);
            if (dims.template_width > printed) {
                try cells.spaces(writer, dims.template_width - printed);
            }
        }

        // --- Divider column ---
        try writer.writeAll(Theme.RESET ++ Theme.SURFACE_RAISED ++ Theme.FG_BORDER ++ "│" ++ Theme.RESET);

        // --- Right: Payload Configuration ---
        if (y == 0) {
            // Header: "2 Payload Configuration · Sniper|Battering Ram"
            try writer.writeAll(Theme.SURFACE_RAISED);
            var title_buf: [64]u8 = undefined;
            const type_label = model.attack_type.label();
            const title = std.fmt.bufPrint(&title_buf, " 2 Payload Configuration · {s}", .{type_label}) catch " 2 Payload Configuration";
            const focus_badge = if (config_focused) Theme.FG_ACCENT_STRONG ++ Theme.BOLD ++ "▸ " ++ Theme.RESET ++ Theme.SURFACE_RAISED else "";
            const focus_len: usize = if (config_focused) 2 else 0;

            try writer.writeAll(Theme.FG_TEXT_STRONG ++ Theme.BOLD);
            try writer.writeAll(title);
            try writer.writeAll(Theme.RESET ++ Theme.SURFACE_RAISED);
            const printed = title.len;
            if (dims.payload_width > printed + focus_len) {
                try cells.spaces(writer, dims.payload_width - printed - focus_len);
            }
            try writer.writeAll(focus_badge);
        } else {
            // Render one field row of payload config form. The widget maps
            // the pane-relative row (y-1) to its content: fixed fields
            // first, then multi-list slot summaries, then blank filler —
            // each row exactly once (BUG-16).
            const form_line = y - 1;
            try payload_config_widget.render(writer, model, ctrl.selected_field, dims.payload_width, 1, config_focused, form_line);
        }

        try writer.writeAll(Theme.RESET ++ "\r\n");
    }

    // --- Horizontal Divider Row ---
    {
        const hdiv_border = if (results_focused) Theme.FG_ACCENT_STRONG else Theme.FG_BORDER;
        try writer.writeAll(Theme.SURFACE_RAISED);
        try writer.writeAll(hdiv_border);
        for (0..dims.template_width) |_| {
            try writer.writeAll("─");
        }
        try writer.writeAll("┼");
        for (0..dims.payload_width) |_| {
            try writer.writeAll("─");
        }
        try writer.writeAll(Theme.RESET ++ "\r\n");
    }

    // --- Bottom: Results Table ---
    var res_y: u16 = 0;
    const col_vis = fuzzer_results_widget.computeColumnVisibility(rect.width);
    while (res_y < dims.results_height) : (res_y += 1) {
        if (res_y == 0) {
            // Results Header: "3 Results · COMPLETE/TOTAL [sorting: X%]"
            try writer.writeAll(Theme.SURFACE_RAISED);
            var title_buf: [128]u8 = undefined;
            const title = formatResultsHeader(&title_buf, model);
            const focus_badge = if (results_focused) Theme.FG_ACCENT_STRONG ++ Theme.BOLD ++ "▸ " ++ Theme.RESET ++ Theme.SURFACE_RAISED else "";
            const focus_len: usize = if (results_focused) 2 else 0;

            try writer.writeAll(Theme.FG_TEXT_STRONG ++ Theme.BOLD);
            try writer.writeAll(title);
            try writer.writeAll(Theme.RESET ++ Theme.SURFACE_RAISED);
            const printed = title.len;
            if (rect.width > printed + focus_len) {
                try cells.spaces(writer, rect.width - printed - focus_len);
            }
            try writer.writeAll(focus_badge);
        } else if (res_y == 1) {
            // Columns
            try fuzzer_results_widget.renderHeader(writer, col_vis, rect.width, model.results.sort_key, model.results.sort_direction);
        } else {
            // Data row
            const row_offset = res_y - 2;
            const target_row = model.results.top_view_row + row_offset;
            if (target_row < model.results.committed_snapshot) {
                if (getDisplayResult(&model.results, target_row)) |res| {
                    const is_selected = (target_row == model.results.selected_view_row);
                    try fuzzer_results_widget.renderRow(writer, res, is_selected, false, col_vis, rect.width);
                } else {
                    try writer.writeAll(Theme.SURFACE ++ Theme.FG_MUTED);
                    if (row_offset == 0) {
                        try cells.writePadded(writer, "  Loading results…", rect.width);
                    } else {
                        try cells.spaces(writer, rect.width);
                    }
                }
            } else {
                try writer.writeAll(Theme.SURFACE);
                try cells.spaces(writer, rect.width);
            }
        }
        try writer.writeAll(Theme.RESET ++ "\r\n");
    }
}

fn getDisplayResult(results: *const @import("../../fuzzer/model.zig").ResultViewState, target_row: u64) ?DisplayResult {
    if (results.current_page) |cp| {
        if (target_row >= cp.first_row and target_row < cp.first_row + cp.rows.len) {
            return cp.rows[@intCast(target_row - cp.first_row)];
        }
    }
    if (results.prefetch_page) |pp| {
        if (target_row >= pp.first_row and target_row < pp.first_row + pp.rows.len) {
            return pp.rows[@intCast(target_row - pp.first_row)];
        }
    }
    return null;
}

fn formatResultsHeader(title_buf: []u8, model: *const @import("../../fuzzer/model.zig").FuzzerModel) []const u8 {
    const completed = model.results.committed_snapshot;
    const total = if (model.runtime) |rt| rt.plan.total_jobs else completed;
    if (model.results.sort_pending) {
        if (model.results.sort_progress_pct) |pct| {
            return std.fmt.bufPrint(title_buf, " 3 Results · {d}/{d} [sorting: {d}%]", .{ completed, total, pct }) catch " 3 Results";
        } else {
            return std.fmt.bufPrint(title_buf, " 3 Results · {d}/{d} [sorting…]", .{ completed, total }) catch " 3 Results";
        }
    } else if (model.results.view_generation > 0 and completed > model.results.sorted_prefix_count) {
        const live = completed - model.results.sorted_prefix_count;
        return std.fmt.bufPrint(title_buf, " 3 Results · {d}/{d} [sorted {d} + live {d}]", .{ completed, total, model.results.sorted_prefix_count, live }) catch " 3 Results";
    } else {
        return std.fmt.bufPrint(title_buf, " 3 Results · {d}/{d}", .{ completed, total }) catch " 3 Results · 0/0";
    }
}

fn renderCompactLayout(writer: anytype, rect: Rect, ctrl: *const FuzzerController) !void {
    const model = &ctrl.model;
    const pane_idx = model.compact_pane_index;

    var y: u16 = 0;
    while (y < rect.height) : (y += 1) {
        if (y == 0) {
            // Header for active compact pane
            try writer.writeAll(Theme.SURFACE_RAISED);
            var title_buf: [128]u8 = undefined;
            const title = switch (pane_idx) {
                0 => if (model.positionCount()) |n|
                    std.fmt.bufPrint(&title_buf, " 1 Request Template · {d} positions", .{n}) catch " 1 Request Template"
                else
                    " 1 Request Template · ? positions",
                1 => std.fmt.bufPrint(&title_buf, " 2 Payload Configuration · {s}", .{model.attack_type.label()}) catch " 2 Payload Configuration",
                2 => formatResultsHeader(&title_buf, model),
                else => unreachable,
            };
            const focus_badge = Theme.FG_ACCENT_STRONG ++ Theme.BOLD ++ "▸ " ++ Theme.RESET ++ Theme.SURFACE_RAISED;
            const focus_len: usize = 2;

            try writer.writeAll(Theme.FG_TEXT_STRONG ++ Theme.BOLD);
            try writer.writeAll(title);
            try writer.writeAll(Theme.RESET ++ Theme.SURFACE_RAISED);
            const printed = title.len;
            if (rect.width > printed + focus_len) {
                try cells.spaces(writer, rect.width - printed - focus_len);
            }
            try writer.writeAll(focus_badge);
        } else {
            switch (pane_idx) {
                0 => {
                    try writer.writeAll(Theme.SURFACE);
                    const line = y - 1;
                    const printed = try renderEditorLineForFuzzer(writer, &model.editor, line, rect.width);
                    if (rect.width > printed) {
                        try cells.spaces(writer, rect.width - printed);
                    }
                },
                1 => {
                    const form_line = y - 1;
                    try payload_config_widget.render(writer, model, ctrl.selected_field, rect.width, 1, ctrl.selected_field == form_line, form_line);
                },
                2 => {
                    const col_vis = fuzzer_results_widget.computeColumnVisibility(rect.width);
                    if (y == 1) {
                        try fuzzer_results_widget.renderHeader(writer, col_vis, rect.width, model.results.sort_key, model.results.sort_direction);
                    } else {
                        const row_offset = y - 2;
                        const target_row = model.results.top_view_row + row_offset;
                        if (target_row < model.results.committed_snapshot) {
                            if (getDisplayResult(&model.results, target_row)) |res| {
                                const is_selected = (target_row == model.results.selected_view_row);
                                try fuzzer_results_widget.renderRow(writer, res, is_selected, false, col_vis, rect.width);
                            } else {
                                try writer.writeAll(Theme.SURFACE ++ Theme.FG_MUTED);
                                if (row_offset == 0) {
                                    try cells.writePadded(writer, "  Loading results…", rect.width);
                                } else {
                                    try cells.spaces(writer, rect.width);
                                }
                            }
                        } else {
                            try writer.writeAll(Theme.SURFACE);
                            try cells.spaces(writer, rect.width);
                        }
                    }
                },
                else => unreachable,
            }
        }
        try writer.writeAll(Theme.RESET ++ "\r\n");
    }
}
