const std = @import("std");
const vim = @import("vim.zig");

test "Vim input FSM handles 'gg' sequence" {
    var accum = vim.KeyAccumulator{};

    // First 'g'
    const a1 = vim.handleKey(.normal, .{ .key = .char, .ch = 'g' }, &accum, 1000);
    try std.testing.expectEqual(vim.Action.none, a1);

    // Second 'g' within 500ms
    const a2 = vim.handleKey(.normal, .{ .key = .char, .ch = 'g' }, &accum, 1100);
    try std.testing.expectEqual(vim.Action.jump_top, a2);
    try std.testing.expectEqual(@as(usize, 0), accum.len);
}

test "Vim input FSM times out 'g' sequence" {
    var accum = vim.KeyAccumulator{};

    _ = vim.handleKey(.normal, .{ .key = .char, .ch = 'g' }, &accum, 1000);

    // Second 'g' after timeout (600ms later)
    const a2 = vim.handleKey(.normal, .{ .key = .char, .ch = 'g' }, &accum, 1600);
    try std.testing.expectEqual(vim.Action.none, a2); // Registers as fresh first 'g'
    try std.testing.expectEqual(@as(usize, 1), accum.len);
}

test "Vim input FSM handles Ctrl-W chords for pane navigation" {
    var accum = vim.KeyAccumulator{};

    // Ctrl-W ('\x17') + 'h'
    _ = vim.handleKey(.normal, .{ .key = .char, .ch = '\x17' }, &accum, 1000);
    const a1 = vim.handleKey(.normal, .{ .key = .char, .ch = 'h' }, &accum, 1100);
    try std.testing.expectEqual(vim.Action.focus_left, a1);

    // Ctrl-W + 'l'
    _ = vim.handleKey(.normal, .{ .key = .char, .ch = '\x17' }, &accum, 1200);
    const a2 = vim.handleKey(.normal, .{ .key = .char, .ch = 'l' }, &accum, 1250);
    try std.testing.expectEqual(vim.Action.focus_right, a2);

    // Ctrl-W + 'k'
    _ = vim.handleKey(.normal, .{ .key = .char, .ch = '\x17' }, &accum, 1300);
    const a3 = vim.handleKey(.normal, .{ .key = .char, .ch = 'k' }, &accum, 1350);
    try std.testing.expectEqual(vim.Action.focus_up, a3);

    // Ctrl-W + 'j'
    _ = vim.handleKey(.normal, .{ .key = .char, .ch = '\x17' }, &accum, 1400);
    const a4 = vim.handleKey(.normal, .{ .key = .char, .ch = 'j' }, &accum, 1450);
    try std.testing.expectEqual(vim.Action.focus_down, a4);
}

test "Vim input FSM accepts decoded terminal Tab and Ctrl-W events" {
    var accum = vim.KeyAccumulator{};

    try std.testing.expectEqual(
        vim.Action.cycle_focus,
        vim.handleKey(.normal, .{ .key = .tab, .ch = '\t' }, &accum, 1000),
    );
    try std.testing.expectEqual(
        vim.Action.cycle_focus_previous,
        vim.handleKey(.normal, .{ .key = .tab, .ch = '\t', .modifiers = .{ .shift = true } }, &accum, 1010),
    );

    try std.testing.expectEqual(
        vim.Action.none,
        vim.handleKey(.normal, .{ .key = .char, .ch = 'w', .modifiers = .{ .ctrl = true } }, &accum, 1020),
    );
    try std.testing.expectEqual(
        vim.Action.focus_right,
        vim.handleKey(.normal, .{ .key = .char, .ch = 'l' }, &accum, 1030),
    );
}

test "Vim input FSM accepts decoded terminal scrolling controls" {
    var accum = vim.KeyAccumulator{};
    try std.testing.expectEqual(vim.Action.scroll_half_down, vim.handleKey(.normal, .{ .key = .char, .ch = 'd', .modifiers = .{ .ctrl = true } }, &accum, 1000));
    try std.testing.expectEqual(vim.Action.scroll_half_up, vim.handleKey(.normal, .{ .key = .char, .ch = 'u', .modifiers = .{ .ctrl = true } }, &accum, 1010));
    try std.testing.expectEqual(vim.Action.scroll_page_down, vim.handleKey(.normal, .{ .key = .char, .ch = 'f', .modifiers = .{ .ctrl = true } }, &accum, 1020));
    try std.testing.expectEqual(vim.Action.scroll_page_up, vim.handleKey(.normal, .{ .key = .char, .ch = 'b', .modifiers = .{ .ctrl = true } }, &accum, 1030));
}

test "Vim input FSM handles workspace switching and focus cycling" {
    var accum = vim.KeyAccumulator{};

    // Tab key '\t' -> cycle_focus
    const a1 = vim.handleKey(.normal, .{ .key = .char, .ch = '\t' }, &accum, 1000);
    try std.testing.expectEqual(vim.Action.cycle_focus, a1);

    // 'gt' -> next_workspace
    _ = vim.handleKey(.normal, .{ .key = .char, .ch = 'g' }, &accum, 1100);
    const a2 = vim.handleKey(.normal, .{ .key = .char, .ch = 't' }, &accum, 1150);
    try std.testing.expectEqual(vim.Action.next_workspace, a2);

    // 'gT' -> previous_workspace
    _ = vim.handleKey(.normal, .{ .key = .char, .ch = 'g' }, &accum, 1200);
    const a3 = vim.handleKey(.normal, .{ .key = .char, .ch = 'T' }, &accum, 1250);
    try std.testing.expectEqual(vim.Action.previous_workspace, a3);

    // '1'...'5' -> select_workspace
    const a4 = vim.handleKey(.normal, .{ .key = .char, .ch = '2' }, &accum, 1300);
    try std.testing.expectEqual(vim.Action{ .select_workspace = 2 }, a4);

    // '/' -> open_action_dock
    const a5 = vim.handleKey(.normal, .{ .key = .char, .ch = '/' }, &accum, 1400);
    try std.testing.expectEqual(vim.Action.open_action_dock, a5);

    // ':' -> open_command_dock
    const a6 = vim.handleKey(.normal, .{ .key = .char, .ch = ':' }, &accum, 1500);
    try std.testing.expectEqual(vim.Action.open_command_dock, a6);
}

test "Vim input FSM handles basic navigation and scrolling" {
    var accum = vim.KeyAccumulator{};

    try std.testing.expectEqual(vim.Action.move_down, vim.handleKey(.normal, .{ .key = .char, .ch = 'j' }, &accum, 1000));
    try std.testing.expectEqual(vim.Action.move_up, vim.handleKey(.normal, .{ .key = .char, .ch = 'k' }, &accum, 1010));
    try std.testing.expectEqual(vim.Action.jump_bottom, vim.handleKey(.normal, .{ .key = .char, .ch = 'G' }, &accum, 1020));
    try std.testing.expectEqual(vim.Action.scroll_half_down, vim.handleKey(.normal, .{ .key = .char, .ch = 4 }, &accum, 1030)); // Ctrl-D
    try std.testing.expectEqual(vim.Action.scroll_half_up, vim.handleKey(.normal, .{ .key = .char, .ch = 21 }, &accum, 1040)); // Ctrl-U
    try std.testing.expectEqual(vim.Action.scroll_page_down, vim.handleKey(.normal, .{ .key = .char, .ch = 6 }, &accum, 1045)); // Ctrl-F
    try std.testing.expectEqual(vim.Action.scroll_page_up, vim.handleKey(.normal, .{ .key = .char, .ch = 2 }, &accum, 1048)); // Ctrl-B
    try std.testing.expectEqual(vim.Action.none, vim.handleKey(.normal, .{ .key = .char, .ch = 'q' }, &accum, 1050));
    try std.testing.expectEqual(vim.Action.quit, vim.handleKey(.normal, .{ .key = .ctrl_c }, &accum, 1060));
}

// Spec 409: configurable keybindings (keybind registry + overlay)
const keybind = @import("keybind.zig");

test "Spec 409: key syntax parses printable, modifiers, specials and chords" {
    const k1 = try keybind.parseKeySpec("x");
    try std.testing.expectEqual(@as(u8, 1), k1.len);
    const k2 = try keybind.parseKeySpec("<C-s>");
    try std.testing.expect(k2.tokens[0].ctrl);
    try std.testing.expectEqual(@as(u21, 's'), k2.tokens[0].ch);
    const k3 = try keybind.parseKeySpec("<S-Tab>");
    try std.testing.expect(k3.tokens[0].shift);
    try std.testing.expectEqual(keybind.Special.tab, k3.tokens[0].special.?);
    const k4 = try keybind.parseKeySpec("<C-Enter>");
    try std.testing.expect(k4.tokens[0].ctrl);
    try std.testing.expectEqual(keybind.Special.enter, k4.tokens[0].special.?);
    const k5 = try keybind.parseKeySpec("gg");
    try std.testing.expectEqual(@as(u8, 2), k5.len);
    try std.testing.expectEqual(@as(u21, 'g'), k5.tokens[0].ch);
    try std.testing.expectEqual(@as(u21, 'g'), k5.tokens[1].ch);
    const k6 = try keybind.parseKeySpec("C-w h");
    try std.testing.expect(k6.tokens[0].ctrl);
    try std.testing.expectEqual(@as(u21, 'w'), k6.tokens[0].ch);
    try std.testing.expectEqual(@as(u21, 'h'), k6.tokens[1].ch);
    try std.testing.expectError(error.InvalidKey, keybind.parseKeySpec("g g g"));
    try std.testing.expectError(error.InvalidKey, keybind.parseKeySpec("<Z-x>"));
    try std.testing.expectError(error.InvalidKey, keybind.parseKeySpec(""));
}

test "Spec 409: default context precedence and overlay resolution" {
    const seq_x = try keybind.parseKeySpec("x");
    const seq_gg = try keybind.parseKeySpec("gg");
    const seq_cs = try keybind.parseKeySpec("<C-s>");
    const seq_ce = try keybind.parseKeySpec("<C-Enter>");
    const seq_F = try keybind.parseKeySpec("F");
    const seq_cwh = try keybind.parseKeySpec("C-w h");
    const seq_g = try keybind.parseKeySpec("g");
    const seq_f = try keybind.parseKeySpec("f");
    const seq_t = try keybind.parseKeySpec("t");
    const seq_t1 = try keybind.parseKeySpec("t1");
    const seq_tq = try keybind.parseKeySpec("tq");
    const seq_old_next = try keybind.parseKeySpec("]r");

    var map = keybind.Keymap{};
    // Defaults: editor x deletes, history x toggles intercept.
    try std.testing.expectEqual(keybind.ActionId.delete_char, map.resolve(.editor, seq_x).action);
    try std.testing.expectEqual(keybind.ActionId.toggle_intercept, map.resolve(.history, seq_x).action);
    try std.testing.expectEqual(keybind.ActionId.clone_fuzzer, map.resolve(.history, seq_F).action);
    try std.testing.expectEqual(keybind.ActionId.forward_held, map.resolve(.history, seq_f).action);
    try std.testing.expectEqual(keybind.ActionId.jump_top, map.resolve(.history, seq_gg).action);
    try std.testing.expectEqual(keybind.ActionId.repeater_send, map.resolve(.history, seq_cs).action);
    try std.testing.expectEqual(keybind.ActionId.repeater_send, map.resolve(.editor, seq_ce).action);
    try std.testing.expectEqual(keybind.ActionId.focus_left, map.resolve(.editor, seq_cwh).action);
    try std.testing.expect(map.resolve(.editor, seq_g) == .pending);
    try std.testing.expectEqual(keybind.ActionId.select_repeater_instance_1, map.resolve(.history, seq_t1).action);
    try std.testing.expectEqual(keybind.ActionId.select_repeater_instance_1, map.resolve(.editor, seq_t1).action);
    try std.testing.expectEqual(keybind.ActionId.close_repeater_tab, map.resolve(.history, seq_tq).action);
    try std.testing.expectEqual(keybind.ActionId.close_repeater_tab, map.resolve(.editor, seq_tq).action);
    try std.testing.expect(map.resolve(.history, seq_t) == .pending);
    try std.testing.expect(map.resolve(.history, seq_old_next) == .none);

    // Overlay: history x -> delete_char, editor x -> unbound (falls through to
    // the history default x = toggle_intercept).
    try std.testing.expect(map.addParse("history", "x", "delete_char", 1) == null);
    try std.testing.expect(map.addParse("editor", "x", "unbound", 2) == null);
    // Remap global send gestures: <C-s> unbound, <C-Enter> yank.
    try std.testing.expect(map.addParse("global", "<C-s>", "unbound", 3) == null);
    try std.testing.expect(map.addParse("global", "<C-Enter>", "yank", 4) == null);

    try std.testing.expectEqual(keybind.ActionId.delete_char, map.resolve(.history, seq_x).action);
    try std.testing.expectEqual(keybind.ActionId.toggle_intercept, map.resolve(.editor, seq_x).action);
    try std.testing.expect(map.resolve(.history, seq_cs) == .unbound);
    try std.testing.expectEqual(keybind.ActionId.yank, map.resolve(.history, seq_ce).action);
    try std.testing.expectEqual(keybind.ActionId.yank, map.resolve(.editor, seq_ce).action);
    // Results s defaults to cycle_sort and can be remapped.
    const seq_s = try keybind.parseKeySpec("s");
    try std.testing.expectEqual(keybind.ActionId.cycle_sort, map.resolve(.results, seq_s).action);
    try std.testing.expect(map.addParse("results", "s", "unbound", 5) == null);
    try std.testing.expect(map.resolve(.results, seq_s) != .action);
}

test "Spec 409: validator rejects unknown tokens and ambiguous chord prefixes" {
    // g alone conflicts with default gg (editor/history chord).
    var map = keybind.Keymap{};
    try std.testing.expect(map.addParse("global", "g", "jump_bottom", 7) == null);
    const issue = keybind.validateMapConflicts(&map).?;
    try std.testing.expectEqual(@as(u32, 7), issue.line);
    try std.testing.expect(std.mem.indexOf(u8, issue.message, "Ambiguous") != null);

    // Remapping the chord itself is valid.
    var ok_map = keybind.Keymap{};
    try std.testing.expect(ok_map.addParse("global", "gg", "jump_bottom", 3) == null);
    try std.testing.expect(keybind.validateMapConflicts(&ok_map) == null);

    // Unknown tokens fail parse helpers.
    var bad = keybind.Keymap{};
    try std.testing.expect(bad.addParse("nope", "x", "delete_char", 1) != null);
    try std.testing.expect(bad.addParse("editor", "<Q-x>", "delete_char", 2) != null);
    try std.testing.expect(bad.addParse("editor", "x", "does_not_exist", 3) != null);
}

test "Spec 409: TOML [[keybindings]] parses and rejects bad tokens/chords with line numbers" {
    const config_mod = @import("../config/mod.zig");
    const allocator = std.testing.allocator;

    const good =
        \\[[keybindings]]
        \\context = "history"
        \\key = "x"
        \\action = "delete_char"
        \\
        \\[[keybindings]]
        \\context = "global"
        \\key = "<C-s>"
        \\action = "unbound"
    ;
    const res = config_mod.parseToml(allocator, good);
    switch (res) {
        .ok => |cfg_val| {
            var cfg = cfg_val;
            defer cfg.deinit();
            try std.testing.expectEqual(@as(usize, 2), cfg.keybindings.len);
            try std.testing.expectEqualStrings("history", cfg.keybindings[0].context);
            try std.testing.expectEqualStrings("x", cfg.keybindings[0].key);
            try std.testing.expectEqualStrings("delete_char", cfg.keybindings[0].action);
            try std.testing.expectEqual(@as(usize, 3), cfg.keybindings[0].key_line);
            try std.testing.expectEqualStrings("unbound", cfg.keybindings[1].action);
            try std.testing.expect(config_mod.validateConfig(&cfg, false) == null);
        },
        .err => return error.TestUnexpectedResult,
    }

    const bad_ctx =
        \\[[keybindings]]
        \\context = "elsewhere"
        \\key = "x"
        \\action = "delete_char"
    ;
    switch (config_mod.parseToml(allocator, bad_ctx)) {
        .err => |e| {
            try std.testing.expectEqual(@as(usize, 2), e.line);
            try std.testing.expect(std.mem.indexOf(u8, e.message, "context") != null);
        },
        else => return error.TestUnexpectedResult,
    }

    const bad_key =
        \\[[keybindings]]
        \\context = "editor"
        \\key = "<Q-x>"
        \\action = "delete_char"
    ;
    switch (config_mod.parseToml(allocator, bad_key)) {
        .err => |e| {
            try std.testing.expectEqual(@as(usize, 3), e.line);
            try std.testing.expect(std.mem.indexOf(u8, e.message, "key") != null);
        },
        else => return error.TestUnexpectedResult,
    }

    const bad_action =
        \\[[keybindings]]
        \\context = "editor"
        \\key = "x"
        \\action = "frobnicate"
    ;
    switch (config_mod.parseToml(allocator, bad_action)) {
        .err => |e| {
            try std.testing.expectEqual(@as(usize, 4), e.line);
            try std.testing.expect(std.mem.indexOf(u8, e.message, "action") != null);
        },
        else => return error.TestUnexpectedResult,
    }

    // Chord prefix conflict: binding "g" alone conflicts with default gt/gT/gg.
    const conflict =
        \\[[keybindings]]
        \\context = "global"
        \\key = "g"
        \\action = "jump_bottom"
    ;
    switch (config_mod.parseToml(allocator, conflict)) {
        .err => |e| {
            try std.testing.expectEqual(@as(usize, 3), e.line);
            try std.testing.expect(std.mem.indexOf(u8, e.message, "Ambiguous") != null);
        },
        else => return error.TestUnexpectedResult,
    }
}

test "Spec 409: reload with a broken keybinding keeps working set and shows the entry" {
    const config_mod = @import("../config/mod.zig");
    const allocator = std.testing.allocator;
    const path = try std.fmt.allocPrint(allocator, "/tmp/opencode/keybind-reload-{d}-{d}.toml", .{
        std.posix.system.getpid(),
        std.time.nanoTimestamp(),
    });
    defer allocator.free(path);
    const broken =
        \\[[keybindings]]
        \\context = "history"
        \\key = "x"
        \\action = "not_a_real_action"
    ;
    var f = try std.fs.cwd().createFile(path, .{ .truncate = true });
    try f.writeAll(broken);
    f.close();
    defer std.fs.cwd().deleteFile(path) catch {};

    const ctx = config_mod.ReloadContext{};
    switch (config_mod.prepareReload(allocator, path, .{}, ctx)) {
        .err => |msg| {
            defer allocator.free(msg);
            try std.testing.expect(std.mem.indexOf(u8, msg, "Unknown keybinding action") != null);
            try std.testing.expect(std.mem.indexOf(u8, msg, "4:") != null);
        },
        .ok => return error.TestUnexpectedResult,
    }
}

test "Spec 409: keys help topic covers every action id" {
    const keybind_mod = @import("keybind.zig");
    const help_mod = @import("../help/mod.zig");
    const topic = help_mod.findTopic("keys").?;
    inline for (std.meta.fields(keybind_mod.ActionId)) |f| {
        try std.testing.expect(std.mem.indexOf(u8, topic.body, f.name) != null);
    }
}

test "Vim FSM handles Repeater t# and tq chords" {
    var accum = vim.KeyAccumulator{};

    try std.testing.expectEqual(vim.Action.none, vim.handleKey(.normal, .{ .key = .char, .ch = 't' }, &accum, 1000));
    try std.testing.expectEqual(vim.Action{ .select_repeater_instance = 1 }, vim.handleKey(.normal, .{ .key = .char, .ch = '1' }, &accum, 1100));
    try std.testing.expectEqual(@as(usize, 0), accum.len);

    try std.testing.expectEqual(vim.Action.none, vim.handleKey(.normal, .{ .key = .char, .ch = 't' }, &accum, 1200));
    try std.testing.expectEqual(vim.Action{ .select_repeater_instance = 6 }, vim.handleKey(.normal, .{ .key = .char, .ch = '6' }, &accum, 1250));
    try std.testing.expectEqual(@as(usize, 0), accum.len);

    try std.testing.expectEqual(vim.Action.none, vim.handleKey(.normal, .{ .key = .char, .ch = 't' }, &accum, 1300));
    try std.testing.expectEqual(vim.Action.close_repeater_tab, vim.handleKey(.normal, .{ .key = .char, .ch = 'q' }, &accum, 1350));
    try std.testing.expectEqual(@as(usize, 0), accum.len);

    // Old ]r/[r cycle chords are retired: ] is inert and r is a plain action.
    try std.testing.expectEqual(vim.Action.none, vim.handleKey(.normal, .{ .key = .char, .ch = ']' }, &accum, 1400));
    try std.testing.expectEqual(vim.Action.open_repeater, vim.handleKey(.normal, .{ .key = .char, .ch = 'r' }, &accum, 1450));
}
