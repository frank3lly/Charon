const std = @import("std");
const terminal = @import("terminal.zig");
const KeyEvent = terminal.KeyEvent;

pub const Mode = enum {
    normal,
    action,
    command,
    search,
    wait,
    intercept,
    insert,
    visual,
};

pub const Action = union(enum) {
    none,
    move_up,
    move_down,
    jump_top,
    jump_bottom,
    scroll_half_up,
    scroll_half_down,
    scroll_page_up,
    scroll_page_down,
    cycle_focus,
    focus_left,
    focus_right,
    focus_up,
    focus_down,
    open_action_dock,
    open_command_dock,
    search_next,
    search_prev,
    next_workspace,
    previous_workspace,
    select_workspace: u3,
    close_context,
    quit,
    toggle_intercept,
    forward_held,
    drop_held,
    forward_all,
    edit_held,
    next_held,
    previous_held,
    open_repeater,
};

pub const EditAction = @import("editor/editor.zig").EditAction;

pub const InsertKeyResult = union(enum) {
    action: EditAction,
    unsupported_chord,
    none,
};

pub fn routeInsertKey(key: KeyEvent) InsertKeyResult {
    if (key.key == .escape) {
        return .{ .action = .exit_insert };
    }
    if (key.key == .enter) {
        return .{ .action = .insert_newline };
    }
    if (key.key == .tab) {
        return .{ .action = .insert_tab };
    }
    if (key.key == .backspace) {
        return .{ .action = .backspace };
    }
    if (key.key == .delete) {
        return .{ .action = .delete };
    }
    if (key.key == .up) {
        return .{ .action = .move_up };
    }
    if (key.key == .down) {
        return .{ .action = .move_down };
    }
    if (key.key == .left) {
        return .{ .action = .move_left };
    }
    if (key.key == .right) {
        return .{ .action = .move_right };
    }
    if (key.key == .home) {
        return .{ .action = .move_home };
    }
    if (key.key == .end) {
        return .{ .action = .move_end };
    }
    if (key.key == .page_up) {
        return .{ .action = .page_up };
    }
    if (key.key == .page_down) {
        return .{ .action = .page_down };
    }

    if (key.modifiers.ctrl) {
        if (key.ch == 'w' or key.ch == 'W') {
            return .{ .action = .delete_word_before };
        }
        if (key.ch == 'u' or key.ch == 'U') {
            return .{ .action = .delete_to_line_start };
        }
        return .unsupported_chord;
    }

    if (key.modifiers.alt) {
        return .unsupported_chord;
    }

    if (key.key == .char) {
        if (key.ch == '\t') {
            return .{ .action = .insert_tab };
        }
        return .{ .action = .{ .insert_codepoint = key.ch } };
    }

    return .none;
}

pub const KeyAccumulator = struct {
    sequence: [4]u8 = .{0} ** 4,
    len: usize = 0,
    last_press_ms: i64 = 0,
    timeout_ms: i64 = 500,

    pub fn push(self: *KeyAccumulator, ch: u21, current_ms: i64) void {
        if (current_ms - self.last_press_ms > self.timeout_ms) {
            self.len = 0;
        }
        if (self.len < self.sequence.len and ch < 128) {
            self.sequence[self.len] = @intCast(ch);
            self.len += 1;
        }
        self.last_press_ms = current_ms;
    }

    pub fn clear(self: *KeyAccumulator) void {
        self.len = 0;
    }
};

pub fn handleKey(mode: Mode, key: KeyEvent, accum: *KeyAccumulator, current_ms: i64) Action {
    if (mode != .normal) return .none;

    if (key.key == .char) {
        accum.push(key.ch, current_ms);

        if (accum.len == 1) {
            switch (accum.sequence[0]) {
                'j' => {
                    accum.clear();
                    return .move_down;
                },
                'k' => {
                    accum.clear();
                    return .move_up;
                },
                'G' => {
                    accum.clear();
                    return .jump_bottom;
                },
                'n' => {
                    accum.clear();
                    return .next_held;
                },
                'N' => {
                    accum.clear();
                    return .search_prev;
                },
                'p' => {
                    accum.clear();
                    return .previous_held;
                },
                'x' => {
                    accum.clear();
                    return .toggle_intercept;
                },
                'f' => {
                    accum.clear();
                    return .forward_held;
                },
                'd' => {
                    accum.clear();
                    return .drop_held;
                },
                'a' => {
                    accum.clear();
                    return .forward_all;
                },
                'e' => {
                    accum.clear();
                    return .edit_held;
                },
                'r' => {
                    accum.clear();
                    return .open_repeater;
                },
                '/' => {
                    accum.clear();
                    return .open_action_dock;
                },
                ':' => {
                    accum.clear();
                    return .open_command_dock;
                },
                '\t' => {
                    accum.clear();
                    return .cycle_focus;
                },
                4 => { // Ctrl-D
                    accum.clear();
                    return .scroll_half_down;
                },
                21 => { // Ctrl-U
                    accum.clear();
                    return .scroll_half_up;
                },
                6 => { // Ctrl-F
                    accum.clear();
                    return .scroll_page_down;
                },
                2 => { // Ctrl-B
                    accum.clear();
                    return .scroll_page_up;
                },
                '1'...'5' => {
                    const ws_num: u3 = @intCast(accum.sequence[0] - '0');
                    accum.clear();
                    return .{ .select_workspace = ws_num };
                },
                'g', '\x17' => return .none, // Wait for second key
                else => {
                    accum.clear();
                    return .none;
                },
            }
        }

        if (accum.len == 2) {
            if (std.mem.eql(u8, accum.sequence[0..2], "gg")) {
                accum.clear();
                return .jump_top;
            }
            if (accum.sequence[0] == '\x17') { // Ctrl-W
                const act: Action = switch (accum.sequence[1]) {
                    'h' => .focus_left,
                    'l' => .focus_right,
                    'k' => .focus_up,
                    'j' => .focus_down,
                    'w' => .cycle_focus,
                    else => .none,
                };
                accum.clear();
                return act;
            }
            if (std.mem.eql(u8, accum.sequence[0..2], "gt")) {
                accum.clear();
                return .next_workspace;
            }
            if (std.mem.eql(u8, accum.sequence[0..2], "gT")) {
                accum.clear();
                return .previous_workspace;
            }

            // Unknown chord
            accum.clear();
            return .none;
        }
    } else {
        accum.clear();
        switch (key.key) {
            .up => return .move_up,
            .down => return .move_down,
            .left => return .focus_left,
            .right => return .focus_right,
            .ctrl_c => return .quit,
            else => return .none,
        }
    }

    return .none;
}
