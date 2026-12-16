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
