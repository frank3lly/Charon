const std = @import("std");
const builtin = @import("builtin");
const common = @import("terminal_common.zig");

pub const Modifiers = common.Modifiers;
pub const Key = common.Key;
pub const KeyEvent = common.KeyEvent;

pub const Terminal = if (builtin.os.tag == .windows)
    @import("terminal_windows.zig").Terminal
else
    @import("terminal_posix.zig").Terminal;

// Spec 505 §7.3: the enhanced-key decoding must be proven by unit tests. A
// legacy terminal cannot produce Ctrl+Enter, so these synthetic sequences are
// the only deterministic way to assert the parser behavior.
test "CSI-u decodes kitty Ctrl+Enter as enter with ctrl modifier" {
    const ev = Terminal.decodeCsi("13;5", 'u');
    try std.testing.expectEqual(Key.enter, ev.key);
    try std.testing.expect(ev.modifiers.ctrl);
    try std.testing.expect(!ev.modifiers.shift);
    try std.testing.expect(!ev.modifiers.alt);
}

test "CSI-u decodes kitty plain Enter without modifiers" {
    const ev = Terminal.decodeCsi("13", 'u');
    try std.testing.expectEqual(Key.enter, ev.key);
    try std.testing.expect(!ev.modifiers.ctrl);
}

test "CSI-u decodes Shift+Tab" {
    const ev = Terminal.decodeCsi("9;2", 'u');
    try std.testing.expectEqual(Key.tab, ev.key);
    try std.testing.expect(ev.modifiers.shift);
}

test "xterm modifyOtherKeys decodes Ctrl+Enter" {
    const ev = Terminal.decodeCsi("27;5;13", '~');
    try std.testing.expectEqual(Key.enter, ev.key);
    try std.testing.expect(ev.modifiers.ctrl);
}

test "xterm modifyOtherKeys decodes Alt+Enter" {
    const ev = Terminal.decodeCsi("27;3;13", '~');
    try std.testing.expectEqual(Key.enter, ev.key);
    try std.testing.expect(ev.modifiers.alt);
    try std.testing.expect(!ev.modifiers.ctrl);
}

test "legacy arrows keep working and accept modifiers" {
    const plain = Terminal.decodeCsi("", 'A');
    try std.testing.expectEqual(Key.up, plain.key);
    const ctrl_right = Terminal.decodeCsi("1;5", 'C');
    try std.testing.expectEqual(Key.right, ctrl_right.key);
    try std.testing.expect(ctrl_right.modifiers.ctrl);
}

test "legacy tilde sequences keep working" {
    try std.testing.expectEqual(Key.delete, Terminal.decodeCsi("3", '~').key);
    try std.testing.expectEqual(Key.page_up, Terminal.decodeCsi("5", '~').key);
    try std.testing.expectEqual(Key.page_down, Terminal.decodeCsi("6", '~').key);
    try std.testing.expectEqual(Key.home, Terminal.decodeCsi("1", "~"[0]).key);
    try std.testing.expectEqual(Key.end, Terminal.decodeCsi("4", '~').key);
}

test "unknown CSI finals return none instead of leaking bytes as input" {
    const ev = Terminal.decodeCsi("57441", 'u');
    try std.testing.expectEqual(Key.none, ev.key);
}
