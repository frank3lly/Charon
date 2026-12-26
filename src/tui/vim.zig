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
    visual_line,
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
    cycle_focus_previous,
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
    clone_fuzzer,
    next_held,
    previous_held,
    open_repeater,
    repeater_send,
    new_repeater_tab,
    close_repeater_tab,
    toggle_history,
    next_repeater_instance,
    previous_repeater_instance,
    yank_document,
    enter_visual_char,
    enter_visual_line,
    move_word_forward,
    move_word_backward,
    move_line_start,
    move_first_non_whitespace,
    move_line_end,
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

pub fn mapSingleChar(ch: u8) Action {
    return switch (ch) {
        'h' => .focus_left,
        'l' => .focus_right,
        'j' => .move_down,
        'k' => .move_up,
        'G' => .jump_bottom,
        'w' => .move_word_forward,
        'b' => .move_word_backward,
        '0' => .move_line_start,
        '^' => .move_first_non_whitespace,
        '$' => .move_line_end,
        'v' => .enter_visual_char,
        'V' => .enter_visual_line,
        'n' => .next_held,
        'N' => .search_prev,
        'p' => .previous_held,
        'x' => .toggle_intercept,
        'f' => .forward_held,
        'F' => .clone_fuzzer,
        'd' => .drop_held,
        'a' => .forward_all,
        'e', 'i' => .edit_held,
        'r' => .open_repeater,
        '/' => .open_action_dock,
        ':' => .open_command_dock,
        '\t' => .cycle_focus,
        4 => .scroll_half_down, // Ctrl-D
        21 => .scroll_half_up, // Ctrl-U
        6 => .scroll_page_down, // Ctrl-F
        2 => .scroll_page_up, // Ctrl-B
        '1'...'6' => .{ .select_workspace = @intCast(ch - '0') },
        else => .none,
    };
}

pub fn handleKey(mode: Mode, key: KeyEvent, accum: *KeyAccumulator, current_ms: i64) Action {
    if (mode != .normal and mode != .intercept) return .none;

    // Send gestures (Spec 505 §5.2–5.3): Ctrl+Enter via enhanced keyboard
    // protocols, Ctrl-S as the documented legacy fallback. Alt+Enter is
    // handled at the App level before mode dispatch so it also works in
    // Insert mode.
    if (key.key == .enter and (key.modifiers.ctrl or key.modifiers.alt)) {
        accum.clear();
        return .repeater_send;
    }
    if (key.modifiers.ctrl and (key.ch == 's' or key.ch == 'S')) {
        accum.clear();
        return .repeater_send;
    }

    // Terminal input reports a physical Tab as its own key rather than as a
    // character. Keep both representations supported for synthetic callers.
    if (key.key == .tab) {
        accum.clear();
        return if (key.modifiers.shift) .cycle_focus_previous else .cycle_focus;
    }

    if (key.key == .char) {
        // Raw terminal control bytes are decoded into a printable codepoint plus
        // a modifier. Translate them back for the existing Vim sequence FSM.
        const sequence_ch: u21 = if (key.modifiers.ctrl) switch (key.ch) {
            'w', 'W' => 23,
            'd', 'D' => 4,
            'u', 'U' => 21,
            'f', 'F' => 6,
            'b', 'B' => 2,
            else => key.ch,
        } else key.ch;
        accum.push(sequence_ch, current_ms);

        if (accum.len == 1) {
            switch (accum.sequence[0]) {
                'g', '\x17', ']', '[', 'y' => return .none, // Wait for second key
                else => {
                    const act = mapSingleChar(accum.sequence[0]);
                    accum.clear();
                    return act;
                },
            }
        }

        if (accum.len == 2) {
            if (std.mem.eql(u8, accum.sequence[0..2], "gg")) {
                accum.clear();
                return .jump_top;
            }
            if (std.mem.eql(u8, accum.sequence[0..2], "yy")) {
                accum.clear();
                return .yank_document;
            }
            if (accum.sequence[0] == 'y') {
                const second = accum.sequence[1];
                accum.clear();
                return mapSingleChar(second);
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
            if (std.mem.eql(u8, accum.sequence[0..2], "]r")) {
                accum.clear();
                return .next_repeater_instance;
            }
            if (std.mem.eql(u8, accum.sequence[0..2], "[r")) {
                accum.clear();
                return .previous_repeater_instance;
            }
            if (accum.sequence[0] == ']' or accum.sequence[0] == '[') {
                const second = accum.sequence[1];
                accum.clear();
                return mapSingleChar(second);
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
