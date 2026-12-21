const std = @import("std");
const theme = @import("../theme.zig");
const Theme = theme.Theme;
const cells = @import("../cells.zig");
const model_mod = @import("../../fuzzer/model.zig");
const FuzzerModel = model_mod.FuzzerModel;

/// Spec 401: slot summary line for a per-position payload source, e.g.
/// "Pos 2: Wordlist users.txt (1000)". Rendered under the fixed fields.
fn slotSummary(buf: []u8, slot_index: usize, cfg: *const model_mod.PayloadConfig) []const u8 {
    return switch (cfg.*) {
        .wordlist => |wl| blk: {
            const path = wl.path orelse "(wordlist)";
            const n: u64 = if (wl.indexed) |*idx| idx.count() else 0;
            break :blk std.fmt.bufPrint(buf, "Pos {d}: Wordlist {s} ({d})", .{ slot_index + 1, path, n }) catch "Pos: wordlist";
        },
        .numeric_range => |n| std.fmt.bufPrint(buf, "Pos {d}: Range {d}..{d} step {d} ({d})", .{ slot_index + 1, n.start, n.end, n.step, n.count() }) catch "Pos: range",
        .charset => |c| std.fmt.bufPrint(buf, "Pos {d}: Charset len {d}..{d} ({d})", .{ slot_index + 1, c.min_length, c.max_length, c.count() }) catch "Pos: charset",
    };
}

pub fn render(
    writer: anytype,
    model: *const FuzzerModel,
    selected_field: u3,
    width: u16,
    height: u16,
    focused: bool,
    first_row: u16,
) !void {
    if (width == 0 or height == 0) return;

    // Fixed fields occupy rows 0..6; rows 7..9 show extraction/chain and
    // cookie baseline status (Specs 402/404); multi-list types use the
    // remaining rows for per-position slot summaries (Spec 401 §3.9).
    const slot_start_row: u16 = 10;

    var row: u16 = first_row;
    const end_row: u16 = first_row + height;
    while (row < end_row) : (row += 1) {
        if (row == 7 or row == 8 or row == 9) {
            try writer.writeAll(Theme.SURFACE ++ Theme.FG_MUTED ++ "  ");
            var status_buf: [256]u8 = undefined;
            const status_line: []const u8 = if (row == 9) blk: {
                break :blk std.fmt.bufPrint(&status_buf, "Baseline: cookies: {d} · auto-attach {s}", .{
                    model.baseline_cookie_count,
                    if (model.cookies_enabled) "on" else "off",
                }) catch "Baseline: cookies: 0";
            } else if (row == 7) blk: {
                if (model.extract_pattern) |*pat| {
                    const matches: u64 = if (model.runtime) |rt| rt.counters.extract_matches.load(.acquire) else 0;
                    break :blk std.fmt.bufPrint(&status_buf, "Extract: {s} · {d} matches", .{ pat.patternSlice(), matches }) catch "Extract: pattern";
                }
                break :blk "Extract: (none)";
            } else blk: {
                if (model.chain_source) |*chain| {
                    break :blk std.fmt.bufPrint(&status_buf, "Chain: attack #{d} · {d} extracts · pos {d}", .{
                        chain.source_attack_id,
                        chain.count(),
                        chain.target_position + 1,
                    }) catch "Chain: active";
                }
                break :blk "Chain: (none)";
            };
            const written = try cells.writeClipped(writer, status_line, width -| 2);
            if (width > 2 + written) try cells.spaces(writer, width - 2 - written);
            try writer.writeAll(Theme.RESET);
            continue;
        }
        if (row >= slot_start_row) {
            // Slot summary region.
            if (model.attack_type.isMultiList() or model.chain_source != null) {
                const pos_count = model.positionCount() orelse 0;
                const slot_idx: usize = @intCast(row - slot_start_row);
                if (slot_idx < pos_count) {
                    try writer.writeAll(Theme.SURFACE);
                    try writer.writeAll(Theme.FG_MUTED ++ "  ");
                    var printed: usize = 2;
                    var chain_here = false;
                    if (model.chain_source) |*chain| {
                        if (chain.target_position == slot_idx) {
                            chain_here = true;
                            var summary_buf: [128]u8 = undefined;
                            const summary = std.fmt.bufPrint(&summary_buf, "Pos {d}: Chain attack #{d} ({d} extracts)", .{
                                slot_idx + 1,
                                chain.source_attack_id,
                                chain.count(),
                            }) catch "Pos: chain";
                            try writer.writeAll(Theme.FG_TEXT);
                            printed += try cells.writeClipped(writer, summary, width -| printed);
                        }
                    }
                    if (!chain_here) {
                        if (model.payload_slots[slot_idx]) |*cfg| {
                            var summary_buf: [128]u8 = undefined;
                            const summary = slotSummary(&summary_buf, slot_idx, cfg);
                            try writer.writeAll(Theme.FG_TEXT);
                            const written = try cells.writeClipped(writer, summary, width -| printed);
                            printed += written;
                        } else {
                            const empty = "(empty — run /payloads to arm this position)";
                            try writer.writeAll(Theme.FG_MUTED);
                            const written = try cells.writeClipped(writer, empty, width -| printed);
                            printed += written;
                        }
                    }
                    if (width > printed) {
                        try cells.spaces(writer, width - printed);
                    }
                    try writer.writeAll(Theme.RESET);
                    continue;
                }
            }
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

test "Spec 402: payload configuration shows extract pattern and chain source status" {
    const allocator = std.testing.allocator;
    var model = try model_mod.FuzzerModel.init(allocator);
    defer model.deinit();

    model.extract_pattern = try @import("../../fuzzer/extract.zig").ExtractPattern.init(allocator, "value=\"([^\"]+)\"");

    // One marked position so the chain slot summary has a slot to render.
    model.compiled = try @import("../../fuzzer/template.zig").compile(
        allocator,
        "GET /?q=\xC2\xA7q\xC2\xA7 HTTP/1.1\r\nHost: a\r\n\r\n",
        model.editor.document.revision,
        true,
        null,
    );

    var chain_values = [_][]const u8{ "E1", "E2" };
    model.chain_source = .{
        .source_attack_id = 7,
        .target_position = 0,
        .values = try model_mod.payload_mod.MemorySource.init(allocator, &chain_values),
    };
    model.baseline_cookie_count = 3;

    var buf: [4096]u8 = undefined;
    var fbs = std.io.fixedBufferStream(&buf);
    try render(fbs.writer(), &model, 0, 80, 11, false, 0);
    const text = fbs.getWritten();
    try std.testing.expect(std.mem.indexOf(u8, text, "Extract: value=\"([^\"]+)\" · 0 matches") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "Chain: attack #7 · 2 extracts · pos 1") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "Baseline: cookies: 3 · auto-attach on") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "Pos 1: Chain attack #7 (2 extracts)") != null);
}
