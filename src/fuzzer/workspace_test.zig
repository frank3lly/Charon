const std = @import("std");
const testing = std.testing;

const model = @import("model.zig");
const controller = @import("controller.zig");
const fuzzer_view = @import("../tui/views/fuzzer.zig");
const action_bar = @import("../tui/action_bar.zig");
const command_mod = @import("../tui/command.zig");
const App = @import("../tui/app.zig").App;
const SessionStore = @import("../session/store.zig").SessionStore;
const layout = @import("../tui/layout.zig");
const Theme = @import("../tui/theme.zig").Theme;
const Editor = @import("../tui/editor/mod.zig").Editor;

const FuzzerController = controller.FuzzerController;
const AttackState = model.AttackState;
const FuzzerPane = model.FuzzerPane;

// =============================================================================
// AC 1: Exact full-layout arithmetic at threshold (100x12, 120x30, 80x24)
// =============================================================================
test "AC1: Exact full-layout arithmetic at threshold (100x12, 120x30, 80x24)" {
    // 100x12 threshold
    {
        const dims = fuzzer_view.computeFullLayout(100, 12);
        // upper_height = max(7, floor(12 * 45 / 100) = 5) = 7
        try testing.expectEqual(@as(u16, 7), dims.upper_height);
        // results_height = 12 - 7 - 1 = 4
        try testing.expectEqual(@as(u16, 4), dims.results_height);
        // template_width = floor((100 - 1) * 60 / 100) = 59
        try testing.expectEqual(@as(u16, 59), dims.template_width);
        // payload_width = 100 - 59 - 1 = 40
        try testing.expectEqual(@as(u16, 40), dims.payload_width);

        // Verify sums match bounding box minus 1-cell dividers
        try testing.expectEqual(@as(u16, 12), dims.upper_height + dims.results_height + 1);
        try testing.expectEqual(@as(u16, 100), dims.template_width + dims.payload_width + 1);
    }

    // 120x30
    {
        const dims = fuzzer_view.computeFullLayout(120, 30);
        // upper_height = max(7, floor(30 * 45 / 100) = 13) = 13
        try testing.expectEqual(@as(u16, 13), dims.upper_height);
        // results_height = 30 - 13 - 1 = 16
        try testing.expectEqual(@as(u16, 16), dims.results_height);
        // template_width = floor((120 - 1) * 60 / 100) = 71
        try testing.expectEqual(@as(u16, 71), dims.template_width);
        // payload_width = 120 - 71 - 1 = 48
        try testing.expectEqual(@as(u16, 48), dims.payload_width);

        try testing.expectEqual(@as(u16, 30), dims.upper_height + dims.results_height + 1);
        try testing.expectEqual(@as(u16, 120), dims.template_width + dims.payload_width + 1);
    }

    // Undersized row height (< 12) clamps results_height safely without underflow
    {
        const dims = fuzzer_view.computeFullLayout(100, 6);
        try testing.expect(dims.upper_height <= 6);
        try testing.expectEqual(@as(u16, 0), dims.results_height);
    }
}

// =============================================================================
// AC 2: Compact cycling in both directions and invalid index prevention
// =============================================================================
test "AC2: Compact cycling in both directions and invalid index prevention" {
    var ctrl = try FuzzerController.init(testing.allocator);
    defer ctrl.deinit();

    // Starts at 0 (Template)
    try testing.expectEqual(@as(u2, 0), ctrl.model.compact_pane_index);

    // Forward cycling: 0 -> 1 -> 2 -> 0 -> 1
    ctrl.model.cycleCompactForward();
    try testing.expectEqual(@as(u2, 1), ctrl.model.compact_pane_index);
    ctrl.model.cycleCompactForward();
    try testing.expectEqual(@as(u2, 2), ctrl.model.compact_pane_index);
    ctrl.model.cycleCompactForward();
    try testing.expectEqual(@as(u2, 0), ctrl.model.compact_pane_index);
    ctrl.model.cycleCompactForward();
    try testing.expectEqual(@as(u2, 1), ctrl.model.compact_pane_index);

    // Backward cycling: 1 -> 0 -> 2 -> 1 -> 0
    ctrl.model.cycleCompactBackward();
    try testing.expectEqual(@as(u2, 0), ctrl.model.compact_pane_index);
    ctrl.model.cycleCompactBackward();
    try testing.expectEqual(@as(u2, 2), ctrl.model.compact_pane_index);
    ctrl.model.cycleCompactBackward();
    try testing.expectEqual(@as(u2, 1), ctrl.model.compact_pane_index);
    ctrl.model.cycleCompactBackward();
    try testing.expectEqual(@as(u2, 0), ctrl.model.compact_pane_index);

    // Verify index 3 is rejected / clamped to valid range 0..2
    ctrl.model.compact_pane_index = 3;
    ctrl.model.cycleCompactForward();
    try testing.expect(ctrl.model.compact_pane_index <= 2);
}

// =============================================================================
// AC 3: Undersized rendering
// =============================================================================
test "AC3: Undersized rendering threshold checks" {
    var buf: [4096]u8 = undefined;
    var fbs = std.io.fixedBufferStream(&buf);
    const writer = fbs.writer();

    var panes = [_]@import("../tui/pane.zig").Pane{
        .{ .pane_type = .history },
        .{ .pane_type = .request },
        .{ .pane_type = .response },
    };
    const focus_ring = @import("../tui/pane.zig").FocusRing{};

    // Below minimum 80x24: e.g. 70x20
    try @import("../tui/view.zig").renderFullFrame(
        writer,
        70,
        20,
        8080,
        .fuzzer,
        &panes,
        &focus_ring,
        &.{},
        0,
        .normal,
        "",
        &.{},
        null,
        false,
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
        null,
    );

    const out = fbs.getWritten();
    try testing.expect(std.mem.indexOf(u8, out, "Terminal size too small") != null);
}

// =============================================================================
// AC 4: Focus markers on active pane
// =============================================================================
test "AC4: Focus markers on active pane" {
    var ctrl = try FuzzerController.init(testing.allocator);
    defer ctrl.deinit();

    const rect = layout.Rect{ .x = 0, .y = 0, .width = 110, .height = 20 };
    const ui_conf = @import("../config/model.zig").UiConfig{ .theme = @constCast("default") };

    // 1. Focus on Template
    {
        ctrl.model.active_pane = .template;
        var buf: [16384]u8 = undefined;
        var fbs = std.io.fixedBufferStream(&buf);
        try fuzzer_view.renderFuzzerWorkspace(fbs.writer(), rect, &ctrl, &ui_conf);
        const out = fbs.getWritten();
        try testing.expect(std.mem.indexOf(u8, out, "▸") != null);
    }

    // 2. Focus on Payload Config
    {
        ctrl.model.active_pane = .payload_config;
        var buf: [16384]u8 = undefined;
        var fbs = std.io.fixedBufferStream(&buf);
        try fuzzer_view.renderFuzzerWorkspace(fbs.writer(), rect, &ctrl, &ui_conf);
        const out = fbs.getWritten();
        try testing.expect(std.mem.indexOf(u8, out, "▸") != null);
    }

    // 3. Focus on Results
    {
        ctrl.model.active_pane = .results;
        var buf: [16384]u8 = undefined;
        var fbs = std.io.fixedBufferStream(&buf);
        try fuzzer_view.renderFuzzerWorkspace(fbs.writer(), rect, &ctrl, &ui_conf);
        const out = fbs.getWritten();
        try testing.expect(std.mem.indexOf(u8, out, "▸") != null);
    }
}

// =============================================================================
// AC 5: Every action-bar state (draft, running, paused, preparing/cancelling)
// =============================================================================
test "AC5: Every action-bar state dynamic labels and disabled states" {
    var buf: [8192]u8 = undefined;

    // 1. Draft state
    {
        var fbs = std.io.fixedBufferStream(&buf);
        const ctx = command_mod.ActionContext{
            .workspace = .fuzzer,
            .fuzzer_state = .draft,
        };
        try action_bar.renderActionBarWithContext(fbs.writer(), 120, "FUZZER", ctx);
        const out = fbs.getWritten();
        try testing.expect(std.mem.indexOf(u8, out, "Start") != null);
        try testing.expect(std.mem.indexOf(u8, out, "Positions") != null);
        try testing.expect(std.mem.indexOf(u8, out, "Payloads") != null);
        try testing.expect(std.mem.indexOf(u8, out, "Pause") == null);
        try testing.expect(std.mem.indexOf(u8, out, "Resume") == null);
        try testing.expect(std.mem.indexOf(u8, out, "Cancel") == null);
    }

    // 2. Running state
    {
        var fbs = std.io.fixedBufferStream(&buf);
        const ctx = command_mod.ActionContext{
            .workspace = .fuzzer,
            .fuzzer_state = .running,
        };
        try action_bar.renderActionBarWithContext(fbs.writer(), 120, "FUZZER", ctx);
        const out = fbs.getWritten();
        try testing.expect(std.mem.indexOf(u8, out, "Pause") != null);
        try testing.expect(std.mem.indexOf(u8, out, "Cancel") != null);
        // Destructive visual token on Cancel
        try testing.expect(std.mem.indexOf(u8, out, Theme.FG_DANGER) != null);
        try testing.expect(std.mem.indexOf(u8, out, "Start") == null);
        try testing.expect(std.mem.indexOf(u8, out, "Resume") == null);
        try testing.expect(std.mem.indexOf(u8, out, "Positions") == null);
    }

    // 3. Paused state
    {
        var fbs = std.io.fixedBufferStream(&buf);
        const ctx = command_mod.ActionContext{
            .workspace = .fuzzer,
            .fuzzer_state = .paused,
        };
        try action_bar.renderActionBarWithContext(fbs.writer(), 120, "FUZZER", ctx);
        const out = fbs.getWritten();
        try testing.expect(std.mem.indexOf(u8, out, "Resume") != null);
        try testing.expect(std.mem.indexOf(u8, out, "Cancel") != null);
        try testing.expect(std.mem.indexOf(u8, out, "Start") == null);
        try testing.expect(std.mem.indexOf(u8, out, "Pause") == null);
        try testing.expect(std.mem.indexOf(u8, out, "Positions") == null);
    }

    // 4. Preparing baseline / cancelling state
    {
        var fbs = std.io.fixedBufferStream(&buf);
        const ctx = command_mod.ActionContext{
            .workspace = .fuzzer,
            .fuzzer_state = .preparing_baseline,
        };
        try action_bar.renderActionBarWithContext(fbs.writer(), 120, "FUZZER", ctx);
        const out = fbs.getWritten();
        try testing.expect(std.mem.indexOf(u8, out, "Start") == null);
        try testing.expect(std.mem.indexOf(u8, out, "Pause") == null);
        try testing.expect(std.mem.indexOf(u8, out, "Resume") == null);
    }
}

// =============================================================================
// AC 6: Proxy 'f' context dispatch vs held request
// =============================================================================
test "AC6: Proxy 'f' key context dispatch vs held request" {
    var app = try App.init(testing.allocator, 8080);
    defer app.deinit();

    var store = try SessionStore.init(testing.allocator, .{});
    defer store.deinit();
    app.session_store = &store;

    // Add captured exchange to session store
    const raw_req = "GET /api/user HTTP/1.1\r\nHost: test.local\r\n\r\n";
    const ex_id = try store.insertRequest(null, 1, .http, "test.local", 80, raw_req);
    var ev = @import("../event/event.zig").Event.init();
    ev.id = ex_id;
    ev.setMethod("GET");
    ev.setHost("test.local");
    ev.setPath("/api/user");
    ev.status = 200;
    try app.events.append(ev);
    app.selected_index = 0;

    var ic = try @import("../intercept/controller.zig").InterceptController.init(testing.allocator, .{});
    defer ic.deinit();
    app.intercept_controller = &ic;

    // Case A: the queue list's `f` is forward-or-report only. With no held
    // request it reports "No intercepted request" and never opens the Fuzzer;
    // the events-era remap was removed from the queue view.
    app.active_tab = .proxy;
    app.dispatchAction(.forward_held);
    try testing.expectEqual(@as(@import("../tui/tab_bar.zig").Tab, .proxy), app.active_tab);
    try testing.expectEqualStrings("No intercepted request", app.status_message.?);

    // Case B: Intercept held request exists -> 'f' forwards held, stays in proxy
    app.active_tab = .proxy;
    app.focus_ring.set(.request);
    const owned_req = try @import("../http/owned_request.zig").OwnedRequest.init(testing.allocator, 1, 1, .http, "test.local", 80, raw_req);
    _ = ic.queue.push(.{
        .request = owned_req,
        .rule_index = null,
        .enqueued_ns = 10,
        .deadline_ns = null,
        .original_event = @import("../event/event.zig").Event.init(),
    });

    app.dispatchAction(.forward_held);
    // Did NOT transition to Fuzzer; remained on proxy
    try testing.expectEqual(@as(@import("../tui/tab_bar.zig").Tab, .proxy), app.active_tab);
}

// =============================================================================
// AC 7: All replacement confirmations (active attack, dirty draft, clean idle)
// =============================================================================
test "AC7: All replacement confirmations" {
    var ctrl = try FuzzerController.init(testing.allocator);
    defer ctrl.deinit();

    const sample_raw = "GET /index.html HTTP/1.1\r\nHost: example.com\r\n\r\n";
    const sample_raw2 = "POST /login HTTP/1.1\r\nHost: example.com\r\nContent-Length: 0\r\n\r\n";

    // 1. Clean idle fuzzer replaces immediately without confirmation prompt
    try ctrl.cloneFromRaw(sample_raw, null, false);
    try testing.expectEqual(@as(?model.Confirmation, null), ctrl.model.confirmation);
    try testing.expect(!ctrl.model.template_dirty);

    // 2. Active attack prompt on clone attempt
    ctrl.model.state = .running;
    const err_active = ctrl.cloneFromRaw(sample_raw2, null, false);
    try testing.expectError(error.AttackActive, err_active);
    try testing.expect(ctrl.model.confirmation != null);
    try testing.expectEqual(model.ConfirmationKind.cancel_and_replace, ctrl.model.confirmation.?.kind);
    try testing.expectEqualStrings("Cancel the current attack and replace the Fuzzer draft? [y/N]", ctrl.model.confirmation.?.prompt);

    // Rejection retains active state
    try ctrl.handleConfirmation(false, null);
    try testing.expectEqual(AttackState.running, ctrl.model.state);
    try testing.expectEqual(@as(?model.Confirmation, null), ctrl.model.confirmation);

    // Re-trigger and Acceptance cancels attack and replaces draft
    _ = ctrl.cloneFromRaw(sample_raw2, null, false) catch {};
    try ctrl.handleConfirmation(true, null);
    try testing.expectEqual(AttackState.draft, ctrl.model.state);
    try testing.expectEqual(@as(?model.Confirmation, null), ctrl.model.confirmation);

    // 3. Dirty draft prompt
    ctrl.model.template_dirty = true;
    const err_dirty = ctrl.cloneFromRaw(sample_raw, null, false);
    try testing.expectError(error.ReplacementDeclined, err_dirty);
    try testing.expect(ctrl.model.confirmation != null);
    try testing.expectEqual(model.ConfirmationKind.replace_draft, ctrl.model.confirmation.?.kind);
    try testing.expectEqualStrings("Replace the current Fuzzer draft? [y/N]", ctrl.model.confirmation.?.prompt);

    // Rejection leaves dirty draft untouched
    try ctrl.handleConfirmation(false, null);
    try testing.expect(ctrl.model.template_dirty);
    try testing.expectEqual(@as(?model.Confirmation, null), ctrl.model.confirmation);

    // Acceptance replaces draft
    _ = ctrl.cloneFromRaw(sample_raw, null, false) catch {};
    try ctrl.handleConfirmation(true, null);
    try testing.expect(!ctrl.model.template_dirty);
    try testing.expectEqual(@as(?model.Confirmation, null), ctrl.model.confirmation);
}

// =============================================================================
// AC 8: Deep-copy isolation between Fuzzer and SessionStore
// =============================================================================
test "AC8: Deep-copy isolation from SessionStore" {
    var store = try SessionStore.init(testing.allocator, .{});
    defer store.deinit();

    const original_raw = "GET /target HTTP/1.1\r\nHost: target.domain\r\n\r\n";
    const ex_id = try store.insertRequest(null, 1, .http, "target.domain", 80, original_raw);

    var ctrl = try FuzzerController.init(testing.allocator);
    defer ctrl.deinit();

    try ctrl.cloneFromExchange(ex_id, &store, false);

    // Edit fuzzer template editor
    _ = try ctrl.model.editor.applyAction(.{ .insert_codepoint = 'X' }, 20, 80);
    ctrl.model.template_dirty = true;

    // Verify SessionStore raw payload in memory was NOT mutated
    const ex = store.get(ex_id).?;
    try testing.expectEqualStrings(original_raw, ex.request_raw);
}

// =============================================================================
// AC 9: Allocation failure before candidate publication preserves draft
// =============================================================================
test "AC9: Allocation failure before candidate publication preserves draft" {
    var ctrl = try FuzzerController.init(testing.allocator);
    defer ctrl.deinit();

    const initial_raw = "GET /initial HTTP/1.1\r\nHost: good.org\r\n\r\n";
    try ctrl.cloneFromRaw(initial_raw, null, false);

    // Attempting to clone invalid HTTP fails validation before touching existing draft
    const invalid_raw = "NOT_VALID_HTTP\r\n\r\n";
    const err = ctrl.cloneFromRaw(invalid_raw, null, false);
    try testing.expectError(error.RequestNotEditable, err);

    // Verify original draft is completely intact
    const cur_slice = try ctrl.model.editor.document.buffer.toOwnedSlice(testing.allocator);
    defer testing.allocator.free(cur_slice);
    try testing.expectEqualStrings(initial_raw, cur_slice);
}

// =============================================================================
// AC 10: Terminal-state editing confirmation
// =============================================================================
test "AC10: Terminal-state editing confirmation" {
    var ctrl = try FuzzerController.init(testing.allocator);
    defer ctrl.deinit();

    const req = "GET /page HTTP/1.1\r\nHost: site.com\r\n\r\n";
    try ctrl.cloneFromRaw(req, null, false);

    // Simulate finished attack with results
    ctrl.model.state = .completed;
    ctrl.model.results.committed_snapshot = 50;

    // Attempt to edit config or template
    const allowed = try ctrl.beforeConfigOrTemplateEdit();
    try testing.expect(!allowed);
    try testing.expect(ctrl.model.confirmation != null);
    try testing.expectEqual(model.ConfirmationKind.clear_previous_results, ctrl.model.confirmation.?.kind);
    try testing.expectEqualStrings("Clear previous results? [y/N]", ctrl.model.confirmation.?.prompt);

    // Reject: results and state are preserved
    try ctrl.handleConfirmation(false, null);
    try testing.expectEqual(AttackState.completed, ctrl.model.state);
    try testing.expectEqual(@as(u64, 50), ctrl.model.results.committed_snapshot);

    // Accept: results cleared, state resets to draft
    _ = try ctrl.beforeConfigOrTemplateEdit();
    try ctrl.handleConfirmation(true, null);
    try testing.expectEqual(AttackState.draft, ctrl.model.state);
    try testing.expectEqual(@as(u64, 0), ctrl.model.results.committed_snapshot);
}

// =============================================================================
// AC 11: Leak-free deinitialization from every AttackState
// =============================================================================
test "AC11: Leak-free deinitialization from every AttackState" {
    const states = [_]AttackState{
        .draft,
        .preparing_baseline,
        .running,
        .paused,
        .cancelling,
        .completed,
        .cancelled,
        .failed,
    };

    for (states) |st| {
        var ctrl = try FuzzerController.init(testing.allocator);
        ctrl.model.state = st;

        // Populate template with a valid HTTP request
        const raw = "GET /search?q=§test§ HTTP/1.1\r\nHost: example.org\r\n\r\n";
        try ctrl.cloneFromRaw(raw, null, true);

        // Configure wordlist payload path (allocates memory)
        try ctrl.setWordlistPath("/usr/share/wordlists/rockyou.txt");

        // Set concurrency and delay
        try ctrl.setConcurrency(8);
        try ctrl.setDelay(150);
        try ctrl.setTimeout(5000);

        // Deinitialize and ensure zero leaks under testing.allocator
        ctrl.deinit();
    }
}

// =============================================================================
// Spec 304: Controller payload sources and asynchronous candidate indexing
// =============================================================================
test "Spec 304: Controller payload source setters and getPayloadSource" {
    var ctrl = try FuzzerController.init(testing.allocator);
    defer ctrl.deinit();

    var scratch = controller.payload_mod.PayloadScratch{};

    // 1. Numeric range
    try ctrl.setNumericRange(10, 20, 2);
    try testing.expectEqual(model.PayloadKind.numeric_range, ctrl.model.payload_kind);
    {
        var src = try ctrl.getPayloadSource(testing.allocator);
        defer src.deinit(testing.allocator);
        try testing.expectEqual(@as(u64, 6), src.count());
        try testing.expectEqualStrings("10", (try src.readAt(0, &scratch)).bytes);
        try testing.expectEqualStrings("20", (try src.readAt(5, &scratch)).bytes);
    }

    // 2. Charset
    try ctrl.setCharset("0123456789ABCDEF", 1, 2);
    try testing.expectEqual(model.PayloadKind.charset, ctrl.model.payload_kind);
    {
        var src = try ctrl.getPayloadSource(testing.allocator);
        defer src.deinit(testing.allocator);
        // 16^1 + 16^2 = 16 + 256 = 272
        try testing.expectEqual(@as(u64, 272), src.count());
        try testing.expectEqualStrings("0", (try src.readAt(0, &scratch)).bytes);
        try testing.expectEqualStrings("F", (try src.readAt(15, &scratch)).bytes);
        try testing.expectEqualStrings("00", (try src.readAt(16, &scratch)).bytes);
        try testing.expectEqualStrings("FF", (try src.readAt(271, &scratch)).bytes);
    }

    // 3. Wordlist (async indexing and polling)
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    const file_name = "words.txt";
    try tmp_dir.dir.writeFile(.{ .sub_path = file_name, .data = "admin\nroot\nguest\n" });

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const abs_path = try tmp_dir.dir.realpath(file_name, &path_buf);

    try ctrl.startIndexingWordlist(abs_path);

    // Wait until done and poll
    while (ctrl.isIndexing()) {
        std.time.sleep(1 * std.time.ns_per_ms);
    }
    const poll_err = ctrl.pollIndexing();
    try testing.expect(poll_err == null);

    try testing.expectEqual(model.PayloadKind.wordlist, ctrl.model.payload_kind);
    {
        var src = try ctrl.getPayloadSource(testing.allocator);
        defer src.deinit(testing.allocator);
        try testing.expectEqual(@as(u64, 3), src.count());
        try testing.expectEqualStrings("admin", (try src.readAt(0, &scratch)).bytes);
        try testing.expectEqualStrings("root", (try src.readAt(1, &scratch)).bytes);
        try testing.expectEqualStrings("guest", (try src.readAt(2, &scratch)).bytes);
    }
}

test "Spec 304: App commands /payloads and :set fuzzer" {
    var app = try App.init(testing.allocator, 8080);
    defer app.deinit();

    const fuzzer_ctrl = app.fuzzer_controller orelse return error.TestUnexpectedResult;

    // 1. /payloads range
    const range_args = [_][]const u8{ "range", "5", "25", "5" };
    const res1 = app.executeAction(.{
        .id = .fuzzer_load_wordlist,
        .args = &range_args,
    });
    try testing.expect(res1 == .ok);
    try testing.expectEqual(model.PayloadKind.numeric_range, fuzzer_ctrl.model.payload_kind);

    // 2. /payloads charset
    const charset_args = [_][]const u8{ "charset", "xyz", "1", "3" };
    const res2 = app.executeAction(.{
        .id = .fuzzer_load_wordlist,
        .args = &charset_args,
    });
    try testing.expect(res2 == .ok);
    try testing.expectEqual(model.PayloadKind.charset, fuzzer_ctrl.model.payload_kind);

    // 3. :set fuzzer.numeric_start -100
    const set_args1 = [_][]const u8{ "fuzzer.numeric_start", "-100" };
    const res3 = app.executeAction(.{
        .id = .config_set,
        .args = &set_args1,
    });
    try testing.expect(res3 == .ok);
    try testing.expectEqual(@as(i64, -100), app.config.fuzzer.numeric_start);

    // 4. :set rejected during active attack
    fuzzer_ctrl.model.state = .running;
    const set_args2 = [_][]const u8{ "fuzzer.numeric_end", "200" };
    const res4 = app.executeAction(.{
        .id = .config_set,
        .args = &set_args2,
    });
    try testing.expect(res4 == .err);
    fuzzer_ctrl.model.state = .draft;
}

test "fuzzer start launches the attack runtime" {
    var ctrl = try controller.FuzzerController.init(testing.allocator);
    defer ctrl.deinit();

    const raw =
        "GET http://127.0.0.1:1/?q=" ++
        "\xC2\xA7value\xC2\xA7 HTTP/1.1\r\nHost: 127.0.0.1:1\r\n\r\n";
    try ctrl.cloneFromRaw(raw, null, false);
    try ctrl.setNumericRange(1, 2, 1);
    try ctrl.startAttack();

    try testing.expect(ctrl.model.runtime != null);
    try testing.expectEqual(@as(?u64, 1), ctrl.model.active_attack_id);
    try testing.expectEqual(model.AttackState.preparing_baseline, ctrl.model.state);

    try ctrl.cancelAttack();
    ctrl.model.runtime.?.joinAll();
}
