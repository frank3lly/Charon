const std = @import("std");
const theme = @import("theme.zig");
const Theme = theme.Theme;
const vim = @import("vim.zig");
const pane_mod = @import("pane.zig");
const PaneType = pane_mod.PaneType;

pub const TelemetryInfo = struct {
    mode: vim.Mode = .normal,
    workspace_name: []const u8 = "Proxy",
    event_count: usize = 0,
    status_code: ?u16 = null,
    size_bytes: u64 = 0,
    time_ms: ?u64 = null,
    tls_version: []const u8 = "-",
    alpn_label: []const u8 = "",
    h2_badge: []const u8 = "",
    active_pane: PaneType = .history,
    is_search_active: bool = false,
    match_current: usize = 0,
    match_total: usize = 0,
    search_query: []const u8 = "",

    // Intercept telemetry (Spec 201 Section 5)
    is_intercept_held: bool = false,
    intercept_current: usize = 0,
    intercept_total: usize = 0,
    auto_forward_sec: ?u64 = null,
    status_message: ?[]const u8 = null,

    // Repeater telemetry (Spec 204 Section 10)
    is_repeater_sending: bool = false,
    repeater_send_state: []const u8 = "",

    // Export telemetry (Spec 206 Section 8)
    is_exporting: bool = false,
    export_count: usize = 0,

    // Fuzzer telemetry (Spec 301 Section 7, Spec 304 Section 8)
    is_fuzzer: bool = false,
    fuzzer_state_label: []const u8 = "Draft",
    fuzzer_is_wait: bool = false,
    fuzzer_is_indexing: bool = false,
    fuzzer_indexing_lines: u64 = 0,
    fuzzer_completed: u64 = 0,
    fuzzer_total: u64 = 0,
    fuzzer_active_workers: u8 = 10,
    fuzzer_rate: u64 = 0,
    fuzzer_pane_name: []const u8 = "Template",

    // Visual mode telemetry (Spec 306 Section 9)
    visual_byte_count: ?usize = null,

    // Cookie jar telemetry (Spec 404)
    cookie_count: usize = 0,

    // Plugin telemetry (Spec 406)
    plugin_count: usize = 0,
    plugin_event: []const u8 = "",

    // Filter telemetry (Spec 310 Section 5, 9)
    filter_in_progress: bool = false,
    filter_processed: usize = 0,
    filter_total: usize = 0,
    total_event_count: ?usize = null,
};

pub fn formatSize(buf: []u8, bytes: u64) []const u8 {
    if (bytes < 1024) {
        return std.fmt.bufPrint(buf, "{d} B", .{bytes}) catch "0 B";
    } else if (bytes < 1024 * 1024) {
        const kb = @as(f64, @floatFromInt(bytes)) / 1024.0;
        return std.fmt.bufPrint(buf, "{d:.1} KB", .{kb}) catch "0 KB";
    } else {
        const mb = @as(f64, @floatFromInt(bytes)) / (1024.0 * 1024.0);
        return std.fmt.bufPrint(buf, "{d:.1} MB", .{mb}) catch "0 MB";
    }
}

/// Renders Row 4: Runtime Telemetry Bar
pub fn renderTelemetryBar(writer: anytype, width: u16, info: TelemetryInfo) !void {
    var printed_cols: usize = 0;
    try writer.writeAll(Theme.SURFACE_ACTIVE);

    // 1. Mode pill
    if (info.filter_in_progress) {
        var wait_buf: [48]u8 = undefined;
        const pill = std.fmt.bufPrint(&wait_buf, " WAIT Filtering {d}/{d} ", .{ info.filter_processed, info.filter_total }) catch " WAIT Filtering ";
        try writer.writeAll(Theme.FG_INFO ++ Theme.BG ++ Theme.BOLD);
        try writer.writeAll(pill);
        try writer.writeAll(Theme.RESET ++ Theme.SURFACE_ACTIVE);
        printed_cols += pill.len;
    } else if (info.is_fuzzer and info.fuzzer_is_indexing) {
        var wait_buf: [64]u8 = undefined;
        const pill = std.fmt.bufPrint(&wait_buf, " WAIT Indexing wordlist: {d} lines ", .{info.fuzzer_indexing_lines}) catch " WAIT Indexing wordlist ";
        try writer.writeAll(Theme.FG_INFO ++ Theme.BG ++ Theme.BOLD);
        try writer.writeAll(pill);
        try writer.writeAll(Theme.RESET ++ Theme.SURFACE_ACTIVE);
        printed_cols += pill.len;
    } else if (info.is_fuzzer and info.fuzzer_is_wait) {
        const pill = "  WAIT  ";
        try writer.writeAll(Theme.FG_INFO ++ Theme.BG ++ Theme.BOLD ++ pill ++ Theme.RESET ++ Theme.SURFACE_ACTIVE);
        printed_cols += pill.len;
    } else if (info.is_exporting) {
        var wait_buf: [48]u8 = undefined;
        const pill = std.fmt.bufPrint(&wait_buf, " WAIT Exporting {d} exchanges ", .{info.export_count}) catch " WAIT Exporting ";
        try writer.writeAll(Theme.FG_INFO ++ Theme.BG ++ Theme.BOLD);
        try writer.writeAll(pill);
        try writer.writeAll(Theme.RESET ++ Theme.SURFACE_ACTIVE);
        printed_cols += pill.len;
    } else if (info.is_repeater_sending) {
        var wait_buf: [32]u8 = undefined;
        const pill = std.fmt.bufPrint(&wait_buf, " WAIT {s} ", .{info.repeater_send_state}) catch " WAIT ";
        try writer.writeAll(Theme.FG_INFO ++ Theme.BG ++ Theme.BOLD);
        try writer.writeAll(pill);
        try writer.writeAll(Theme.RESET ++ Theme.SURFACE_ACTIVE);
        printed_cols += pill.len;
    } else if (info.mode == .insert) {
        const pill = " INSERT ";
        try writer.writeAll(Theme.ACCENT_BG ++ Theme.BG ++ Theme.BOLD ++ pill ++ Theme.RESET ++ Theme.SURFACE_ACTIVE);
        printed_cols += pill.len;
    } else if (info.is_intercept_held) {
        const pill = " INTERCEPT ";
        try writer.writeAll(Theme.FG_WARNING ++ Theme.BG ++ Theme.BOLD ++ pill ++ Theme.RESET ++ Theme.SURFACE_ACTIVE);
        printed_cols += pill.len;
    } else {
        switch (info.mode) {
            .normal => {
                const pill = " NORMAL ";
                try writer.writeAll(Theme.ACCENT_BG ++ Theme.BG ++ Theme.BOLD ++ pill ++ Theme.RESET ++ Theme.SURFACE_ACTIVE);
                printed_cols += pill.len;
            },
            .action => {
                const pill = " ACTION ";
                try writer.writeAll(Theme.SURFACE_ACTIVE ++ Theme.FG_ACCENT_STRONG ++ Theme.BOLD ++ pill ++ Theme.RESET ++ Theme.SURFACE_ACTIVE);
                printed_cols += pill.len;
            },
            .command => {
                const pill = " COMMAND ";
                try writer.writeAll(Theme.SURFACE_ACTIVE ++ Theme.FG_ACCENT_STRONG ++ Theme.BOLD ++ pill ++ Theme.RESET ++ Theme.SURFACE_ACTIVE);
                printed_cols += pill.len;
            },
            .search => {
                const pill = " SEARCH ";
                try writer.writeAll(Theme.INFO_BG ++ Theme.BG ++ Theme.BOLD ++ pill ++ Theme.RESET ++ Theme.SURFACE_ACTIVE);
                printed_cols += pill.len;
            },
            .wait => {
                const pill = "  WAIT  ";
                try writer.writeAll(Theme.FG_INFO ++ Theme.BG ++ Theme.BOLD ++ pill ++ Theme.RESET ++ Theme.SURFACE_ACTIVE);
                printed_cols += pill.len;
            },
            .intercept => {
                const pill = " INTERCEPT ";
                try writer.writeAll(Theme.FG_WARNING ++ Theme.BG ++ Theme.BOLD ++ pill ++ Theme.RESET ++ Theme.SURFACE_ACTIVE);
                printed_cols += pill.len;
            },
            .insert => {
                const pill = " INSERT ";
                try writer.writeAll(Theme.ACCENT_BG ++ Theme.BG ++ Theme.BOLD ++ pill ++ Theme.RESET ++ Theme.SURFACE_ACTIVE);
                printed_cols += pill.len;
            },
            .visual => {
                var pill_buf: [32]u8 = undefined;
                const pill = if (info.visual_byte_count) |bc|
                    (std.fmt.bufPrint(&pill_buf, " VISUAL {d}B ", .{bc}) catch " VISUAL ")
                else
                    " VISUAL ";
                try writer.writeAll(Theme.SELECTION_BG ++ Theme.FG_TEXT_STRONG ++ Theme.BOLD);
                try writer.writeAll(pill);
                try writer.writeAll(Theme.RESET ++ Theme.SURFACE_ACTIVE);
                printed_cols += pill.len;
            },
            .visual_line => {
                var pill_buf: [32]u8 = undefined;
                const pill = if (info.visual_byte_count) |bc|
                    (std.fmt.bufPrint(&pill_buf, " V-LINE {d}B ", .{bc}) catch " V-LINE ")
                else
                    " V-LINE ";
                try writer.writeAll(Theme.SELECTION_BG ++ Theme.FG_TEXT_STRONG ++ Theme.BOLD);
                try writer.writeAll(pill);
                try writer.writeAll(Theme.RESET ++ Theme.SURFACE_ACTIVE);
                printed_cols += pill.len;
            },
        }
    }
    try writer.writeAll(Theme.FG_BORDER ++ "│" ++ Theme.RESET ++ Theme.SURFACE_ACTIVE);
    printed_cols += 1;

    if (info.is_fuzzer) {
        try renderFuzzerTelemetry(writer, width, info, &printed_cols);
        return;
    }

    // 2. Workspace name
    try writer.print(" {s}Workspace {s}{s} ", .{ Theme.FG_MUTED, Theme.FG_TEXT_STRONG, info.workspace_name });
    try writer.writeAll(Theme.FG_BORDER ++ "│" ++ Theme.RESET ++ Theme.SURFACE_ACTIVE);
    printed_cols += 1 + 10 + info.workspace_name.len + 1 + 1;

    // Cookies (Spec 404, if space permits)
    if (info.cookie_count > 0) {
        var cookie_buf: [24]u8 = undefined;
        const cookie_str = std.fmt.bufPrint(&cookie_buf, "{d}", .{info.cookie_count}) catch "0";
        if (width > printed_cols + 12 + cookie_str.len) {
            try writer.print(" {s}Cookies {s}{s} ", .{ Theme.FG_MUTED, Theme.FG_TEXT_STRONG, cookie_str });
            try writer.writeAll(Theme.FG_BORDER ++ "│" ++ Theme.RESET ++ Theme.SURFACE_ACTIVE);
            printed_cols += 1 + 8 + cookie_str.len + 1 + 1;
        }
    }

    // Plugins telemetry (Spec 406): loaded count and last drop/strike event.
    if (info.plugin_count > 0) {
        var plugin_buf: [24]u8 = undefined;
        const plugin_str = std.fmt.bufPrint(&plugin_buf, "{d}", .{info.plugin_count}) catch "0";
        if (width > printed_cols + 12 + plugin_str.len) {
            try writer.print(" {s}Plugins {s}{s} ", .{ Theme.FG_MUTED, Theme.FG_TEXT_STRONG, plugin_str });
            try writer.writeAll(Theme.FG_BORDER ++ "│" ++ Theme.RESET ++ Theme.SURFACE_ACTIVE);
            printed_cols += 1 + 8 + plugin_str.len + 1 + 1;
        }
    }
    if (info.plugin_event.len > 0) {
        if (width > printed_cols + info.plugin_event.len + 4) {
            try writer.print(" {s}{s}{s} ", .{ Theme.FG_WARNING ++ Theme.BOLD, info.plugin_event, Theme.RESET ++ Theme.SURFACE_ACTIVE });
            try writer.writeAll(Theme.FG_BORDER ++ "│" ++ Theme.RESET ++ Theme.SURFACE_ACTIVE);
            printed_cols += 1 + info.plugin_event.len + 1 + 1;
        }
    }

    // Intercept queue info (if held)
    if (info.is_intercept_held and info.intercept_total > 0) {
        var int_buf: [32]u8 = undefined;
        const int_str = std.fmt.bufPrint(&int_buf, "{d}/{d}", .{ info.intercept_current, info.intercept_total }) catch "0/0";
        if (width > printed_cols + 16 + int_str.len) {
            try writer.print(" {s}Intercepted {s}{s}{s} ", .{ Theme.FG_MUTED, Theme.FG_WARNING ++ Theme.BOLD, int_str, Theme.RESET ++ Theme.SURFACE_ACTIVE });
            try writer.writeAll(Theme.FG_BORDER ++ "│" ++ Theme.RESET ++ Theme.SURFACE_ACTIVE);
            printed_cols += 1 + 12 + int_str.len + 1 + 1;
        }

        // Auto-forward countdown when <= 10 seconds
        if (info.auto_forward_sec) |sec| {
            if (sec <= 10) {
                var af_buf: [32]u8 = undefined;
                const af_str = std.fmt.bufPrint(&af_buf, "AUTO-FORWARD {d}s", .{sec}) catch "AUTO-FORWARD";
                if (width > printed_cols + af_str.len + 4) {
                    try writer.print(" {s}{s}{s} ", .{ Theme.FG_DANGER ++ Theme.BOLD, af_str, Theme.RESET ++ Theme.SURFACE_ACTIVE });
                    try writer.writeAll(Theme.FG_BORDER ++ "│" ++ Theme.RESET ++ Theme.SURFACE_ACTIVE);
                    printed_cols += 1 + af_str.len + 1 + 1;
                }
            }
        }
    }

    // Status / action message (e.g., "No intercepted request")
    if (info.status_message) |msg| {
        if (width > printed_cols + msg.len + 4) {
            try writer.print(" {s}{s}{s} ", .{ Theme.FG_WARNING ++ Theme.BOLD, msg, Theme.RESET ++ Theme.SURFACE_ACTIVE });
            try writer.writeAll(Theme.FG_BORDER ++ "│" ++ Theme.RESET ++ Theme.SURFACE_ACTIVE);
            printed_cols += 1 + msg.len + 1 + 1;
        }
    }

    // Match counter (if search active or committed matches exist)
    if (info.is_search_active) {
        if (info.match_total > 0) {
            var m_buf: [32]u8 = undefined;
            const m_str = std.fmt.bufPrint(&m_buf, "{d}/{d}", .{ info.match_current, info.match_total }) catch "0/0";
            if (width > printed_cols + 8 + m_str.len) {
                try writer.print(" {s}Match {s}{s}{s} ", .{ Theme.FG_MUTED, Theme.FG_ACCENT_STRONG ++ Theme.BOLD, m_str, Theme.RESET ++ Theme.SURFACE_ACTIVE });
                try writer.writeAll(Theme.FG_BORDER ++ "│" ++ Theme.RESET ++ Theme.SURFACE_ACTIVE);
                printed_cols += 1 + 6 + m_str.len + 1 + 1;
            }
        } else if (info.search_query.len > 0) {
            if (width > printed_cols + 18) {
                try writer.print(" {s}No matches {s}0/0{s} ", .{ Theme.FG_WARNING ++ Theme.BOLD, Theme.FG_MUTED, Theme.RESET ++ Theme.SURFACE_ACTIVE });
                try writer.writeAll(Theme.FG_BORDER ++ "│" ++ Theme.RESET ++ Theme.SURFACE_ACTIVE);
                printed_cols += 1 + 15 + 1 + 1;
            }
        }
    }

    // 3. Event count (if space permits)
    if (width > printed_cols + 20) {
        var ev_buf: [32]u8 = undefined;
        const ev_str = if (info.total_event_count) |tot|
            (if (tot != info.event_count)
                std.fmt.bufPrint(&ev_buf, "{d}/{d}", .{ info.event_count, tot }) catch "0/0"
            else
                std.fmt.bufPrint(&ev_buf, "{d}", .{info.event_count}) catch "0")
        else
            std.fmt.bufPrint(&ev_buf, "{d}", .{info.event_count}) catch "0";
        try writer.print(" {s}Events {s}{s} ", .{ Theme.FG_MUTED, Theme.FG_TEXT_STRONG, ev_str });
        try writer.writeAll(Theme.FG_BORDER ++ "│" ++ Theme.RESET ++ Theme.SURFACE_ACTIVE);
        printed_cols += 1 + 7 + ev_str.len + 1 + 1;
    }

    // 4. HTTP Status (if space permits)
    if (width > printed_cols + 18 and info.status_code != null) {
        var stat_buf: [8]u8 = undefined;
        const stat_str = std.fmt.bufPrint(&stat_buf, "{d}", .{info.status_code.?}) catch "---";
        const c = info.status_code.?;
        const stat_color = if (c >= 200 and c < 300)
            Theme.FG_SUCCESS
        else if (c >= 400 and c < 500)
            Theme.FG_WARNING
        else if (c >= 500)
            Theme.FG_DANGER
        else
            Theme.FG_INFO;

        try writer.print(" {s}Status {s}{s} ", .{ Theme.FG_MUTED, stat_color, stat_str });
        try writer.writeAll(Theme.FG_BORDER ++ "│" ++ Theme.RESET ++ Theme.SURFACE_ACTIVE);
        printed_cols += 1 + 7 + stat_str.len + 1 + 1;
    }

    // 5. Size (if space permits)
    if (width > printed_cols + 20 and info.size_bytes > 0) {
        var size_buf: [16]u8 = undefined;
        const size_str = formatSize(&size_buf, info.size_bytes);
        try writer.print(" {s}Size {s}{s} ", .{ Theme.FG_MUTED, Theme.FG_TEXT_STRONG, size_str });
        try writer.writeAll(Theme.FG_BORDER ++ "│" ++ Theme.RESET ++ Theme.SURFACE_ACTIVE);
        printed_cols += 1 + 5 + size_str.len + 1 + 1;
    }

    // 6. Time (if space permits)
    if (width > printed_cols + 20 and info.time_ms != null) {
        var time_buf: [16]u8 = undefined;
        const time_str = std.fmt.bufPrint(&time_buf, "{d} ms", .{info.time_ms.?}) catch "---";
        try writer.print(" {s}Time {s}{s} ", .{ Theme.FG_MUTED, Theme.FG_TEXT_STRONG, time_str });
        try writer.writeAll(Theme.FG_BORDER ++ "│" ++ Theme.RESET ++ Theme.SURFACE_ACTIVE);
        printed_cols += 1 + 5 + time_str.len + 1 + 1;
    }

    // 7. TLS/ALPN truth (Spec 407: negotiated version + ALPN result)
    var proto_buf: [32]u8 = undefined;
    const proto_str = if (info.alpn_label.len > 0)
        (std.fmt.bufPrint(&proto_buf, "{s} {s}", .{ info.tls_version, info.alpn_label }) catch info.tls_version)
    else
        info.tls_version;
    if (width > printed_cols + proto_str.len + 9) {
        try writer.print(" {s}TLS {s}{s} ", .{ Theme.FG_MUTED, Theme.FG_TEXT_STRONG, proto_str });
        try writer.writeAll(Theme.FG_BORDER ++ "│" ++ Theme.RESET ++ Theme.SURFACE_ACTIVE);
        printed_cols += 1 + 4 + proto_str.len + 1 + 1;
    }
    if (info.h2_badge.len > 0 and width > printed_cols + info.h2_badge.len + 5) {
        try writer.print(" {s}{s}{s} ", .{ Theme.FG_ACCENT_STRONG ++ Theme.BOLD, info.h2_badge, Theme.RESET ++ Theme.SURFACE_ACTIVE });
        try writer.writeAll(Theme.FG_BORDER ++ "│" ++ Theme.RESET ++ Theme.SURFACE_ACTIVE);
        printed_cols += 1 + info.h2_badge.len + 1 + 1;
    }

    // Right-side: Active Pane & navigation hint
    const pane_name = switch (info.active_pane) {
        .history => "History",
        .request => "Request",
        .response => "Response",
    };
    const right_str_len = 1 + 5 + pane_name.len + 1 + 2 + 10; // " Pane History │ Ctrl-w h/l"

    if (width > printed_cols + right_str_len) {
        const spacer = width - printed_cols - right_str_len;
        for (0..spacer) |_| {
            try writer.writeByte(' ');
        }
        try writer.print(" {s}Pane {s}{s} ", .{ Theme.FG_MUTED, Theme.FG_TEXT_STRONG, pane_name });
        try writer.writeAll(Theme.FG_BORDER ++ "│ " ++ Theme.RESET ++ Theme.SURFACE_ACTIVE);
        try writer.writeAll(Theme.FG_MUTED ++ "Ctrl-w h/l" ++ Theme.RESET);
    } else {
        if (width > printed_cols) {
            for (0..(width - printed_cols)) |_| {
                try writer.writeByte(' ');
            }
        }
        try writer.writeAll(Theme.RESET);
    }
}

fn renderFuzzerTelemetry(writer: anytype, width: u16, info: TelemetryInfo, printed_cols: *usize) !void {
    // 2. Workspace: Fuzzer
    try writer.print(" {s}Workspace {s}Fuzzer ", .{ Theme.FG_MUTED, Theme.FG_TEXT_STRONG });
    try writer.writeAll(Theme.FG_BORDER ++ "│" ++ Theme.RESET ++ Theme.SURFACE_ACTIVE);
    printed_cols.* += 1 + 10 + 6 + 1 + 1;

    // 3. State
    if (width > printed_cols.* + info.fuzzer_state_label.len + 4) {
        const state_fg = if (info.fuzzer_is_wait) Theme.FG_INFO else Theme.FG_TEXT_STRONG;
        try writer.print(" {s}{s} ", .{ state_fg, info.fuzzer_state_label });
        try writer.writeAll(Theme.FG_BORDER ++ "│" ++ Theme.RESET ++ Theme.SURFACE_ACTIVE);
        printed_cols.* += 1 + info.fuzzer_state_label.len + 1 + 1;
    }

    // 4. Completed / total
    var prog_buf: [32]u8 = undefined;
    const prog_str = std.fmt.bufPrint(&prog_buf, "{d}/{d}", .{ info.fuzzer_completed, info.fuzzer_total }) catch "0/0";
    if (width > printed_cols.* + prog_str.len + 4) {
        try writer.print(" {s}{s} ", .{ Theme.FG_TEXT_STRONG, prog_str });
        try writer.writeAll(Theme.FG_BORDER ++ "│" ++ Theme.RESET ++ Theme.SURFACE_ACTIVE);
        printed_cols.* += 1 + prog_str.len + 1 + 1;
    }

    // 5. Active workers
    var act_buf: [32]u8 = undefined;
    const act_str = std.fmt.bufPrint(&act_buf, "active {d}", .{info.fuzzer_active_workers}) catch "active 0";
    if (width > printed_cols.* + act_str.len + 4) {
        try writer.print(" {s}{s} ", .{ Theme.FG_MUTED, act_str });
        try writer.writeAll(Theme.FG_BORDER ++ "│" ++ Theme.RESET ++ Theme.SURFACE_ACTIVE);
        printed_cols.* += 1 + act_str.len + 1 + 1;
    }

    // 6. Rate
    var rate_buf: [32]u8 = undefined;
    const rate_str = std.fmt.bufPrint(&rate_buf, "rate {d}/s", .{info.fuzzer_rate}) catch "rate 0/s";
    if (width > printed_cols.* + rate_str.len + 4) {
        try writer.print(" {s}{s} ", .{ Theme.FG_MUTED, rate_str });
        try writer.writeAll(Theme.FG_BORDER ++ "│" ++ Theme.RESET ++ Theme.SURFACE_ACTIVE);
        printed_cols.* += 1 + rate_str.len + 1 + 1;
    }

    // Cookies (Spec 404, if space permits)
    if (info.cookie_count > 0) {
        var cookie_buf: [24]u8 = undefined;
        const cookie_str = std.fmt.bufPrint(&cookie_buf, "{d}", .{info.cookie_count}) catch "0";
        if (width > printed_cols.* + 12 + cookie_str.len) {
            try writer.print(" {s}Cookies {s}{s} ", .{ Theme.FG_MUTED, Theme.FG_TEXT_STRONG, cookie_str });
            try writer.writeAll(Theme.FG_BORDER ++ "│" ++ Theme.RESET ++ Theme.SURFACE_ACTIVE);
            printed_cols.* += 1 + 8 + cookie_str.len + 1 + 1;
        }
    }

    // Right-side: Active Pane & navigation hint
    const pane_name = info.fuzzer_pane_name;
    const right_str_len = 1 + 5 + pane_name.len + 1 + 2 + 10;

    // Diagnostic or status message (e.g. marker error when stale/invalid)
    if (info.status_message) |msg| {
        if (width > printed_cols.* + msg.len + 4 + right_str_len) {
            try writer.print(" {s}{s} ", .{ Theme.FG_WARNING ++ Theme.BOLD, msg });
            try writer.writeAll(Theme.FG_BORDER ++ "│" ++ Theme.RESET ++ Theme.SURFACE_ACTIVE);
            printed_cols.* += 1 + msg.len + 1 + 1;
        }
    }
    if (width > printed_cols.* + right_str_len) {
        const spacer = width - printed_cols.* - right_str_len;
        for (0..spacer) |_| {
            try writer.writeByte(' ');
        }
        try writer.print(" {s}Pane {s}{s} ", .{ Theme.FG_MUTED, Theme.FG_TEXT_STRONG, pane_name });
        try writer.writeAll(Theme.FG_BORDER ++ "│ " ++ Theme.RESET ++ Theme.SURFACE_ACTIVE);
        try writer.writeAll(Theme.FG_MUTED ++ "Ctrl-w h/l" ++ Theme.RESET);
    } else if (width > printed_cols.*) {
        for (0..(width - printed_cols.*)) |_| {
            try writer.writeByte(' ');
        }
        try writer.writeAll(Theme.RESET);
    }
}
