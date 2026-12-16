const std = @import("std");
const posix = std.posix;

pub const Modifiers = struct {
    ctrl: bool = false,
    alt: bool = false,
    shift: bool = false,
};

pub const Key = enum {
    char,
    up,
    down,
    left,
    right,
    home,
    end,
    page_up,
    page_down,
    delete,
    tab,
    enter,
    escape,
    backspace,
    ctrl_c,
    none,
};

pub const KeyEvent = struct {
    key: Key,
    ch: u21 = 0,
    modifiers: Modifiers = .{},

    pub fn char(c: u21) KeyEvent {
        return .{ .key = .char, .ch = c };
    }

    pub fn ctrl(c: u21) KeyEvent {
        return .{ .key = .char, .ch = c, .modifiers = .{ .ctrl = true } };
    }
};

pub const Terminal = struct {
    orig_termios: posix.termios,
    raw_active: bool = false,
    cols: u16 = 80,
    rows: u16 = 24,
    input_buf: [32]u8 = undefined,
    input_pos: usize = 0,
    input_len: usize = 0,

    pub fn init() !Terminal {
        const orig = posix.tcgetattr(posix.STDIN_FILENO) catch |err| switch (err) {
            error.NotATerminal => std.mem.zeroes(posix.termios),
            else => return err,
        };
        var self = Terminal{
            .orig_termios = orig,
            .raw_active = false,
        };
        self.updateSize();
        return self;
    }

    pub fn enableRawMode(self: *Terminal) !void {
        if (self.raw_active) return;
        var raw = self.orig_termios;

        // Input flags: disable break condition, CR-to-NL, parity check, strip 8th bit, flow control
        raw.iflag.BRKINT = false;
        raw.iflag.ICRNL = false;
        raw.iflag.INPCK = false;
        raw.iflag.ISTRIP = false;
        raw.iflag.IXON = false;

        // Output flags: disable post-processing of output
        raw.oflag.OPOST = false;

        // Control flags: set 8 bits per byte
        raw.cflag.CSIZE = .CS8;

        // Local flags: disable echo, canonical mode, extended input, signals (SIGINT, SIGTSTP handled manually)
        raw.lflag.ECHO = false;
        raw.lflag.ICANON = false;
        raw.lflag.IEXTEN = false;
        raw.lflag.ISIG = false;

        // Never stall the proxy event loop while waiting for terminal input.
        raw.cc[@intFromEnum(posix.V.MIN)] = 0;
        raw.cc[@intFromEnum(posix.V.TIME)] = 0;

        posix.tcsetattr(posix.STDIN_FILENO, .FLUSH, raw) catch |err| switch (err) {
            error.NotATerminal => {},
            else => return err,
        };
        self.raw_active = true;

        // Enter alternate screen buffer and hide cursor, then request enhanced
        // key reporting so modified keys (Ctrl+Enter, Shift+Tab, ...) reach the
        // app as distinct events (Spec 505 §5.2).
        // Spec 502 (BUG-04): guard every raw terminal write with isatty so a
        // piped Charon (and `zig build test`) never corrupts fd 1.
        if (posix.isatty(posix.STDOUT_FILENO)) {
            // Kitty keyboard protocol: push current flags, then set flag 1
            // (disambiguate escape codes).
            _ = posix.write(posix.STDOUT_FILENO, "\x1b[>u\x1b[>1u") catch {};
            // xterm modifyOtherKeys level 2 for terminals without kitty support.
            _ = posix.write(posix.STDOUT_FILENO, "\x1b[>4;2m") catch {};
            _ = posix.write(posix.STDOUT_FILENO, "\x1b[?1049h\x1b[?25l") catch {};
        }
    }

    pub fn disableRawMode(self: *Terminal) void {
        if (!self.raw_active) return;
        // Restore keyboard protocols, show cursor, and leave the alternate
        // screen buffer in reverse order.
        if (posix.isatty(posix.STDOUT_FILENO)) {
            _ = posix.write(posix.STDOUT_FILENO, "\x1b[?25h\x1b[?1049l") catch {};
            _ = posix.write(posix.STDOUT_FILENO, "\x1b[>4;0m") catch {};
            _ = posix.write(posix.STDOUT_FILENO, "\x1b[<u") catch {};
        }
        _ = posix.tcsetattr(posix.STDIN_FILENO, .FLUSH, self.orig_termios) catch {};
        self.raw_active = false;
    }

    pub fn updateSize(self: *Terminal) void {
        var ws: posix.winsize = undefined;
        const rc = posix.system.ioctl(posix.STDOUT_FILENO, posix.T.IOCGWINSZ, @intFromPtr(&ws));
        if (rc == 0 and ws.col > 0 and ws.row > 0) {
            self.cols = ws.col;
            self.rows = ws.row;
        }
    }

    /// Reads one key while preserving any additional bytes returned by read(2).
    pub fn readKey(self: *Terminal) KeyEvent {
        const first = self.readByte() orelse return .{ .key = .none };
        if (first == 3) {
            return .{ .key = .ctrl_c, .modifiers = .{ .ctrl = true } };
        } else if (first == 27) {
            const second = self.readByte() orelse return .{ .key = .escape };
            if (second == '[') {
                return self.readCsiSequence();
            } else if (second == 'O') {
                const third = self.readByte() orelse return .{ .key = .escape };
                switch (third) {
                    'H' => return .{ .key = .home },
                    'F' => return .{ .key = .end },
                    else => return .{ .key = .none },
                }
            } else if (second == '\r' or second == '\n') {
                // Alt+Enter (ESC CR) — documented send fallback (Spec 505 §5.3).
                return .{ .key = .enter, .modifiers = .{ .alt = true } };
            } else {
                return .{ .key = .char, .ch = second, .modifiers = .{ .alt = true } };
            }
        } else if (first == '\t') {
            return .{ .key = .tab, .ch = '\t' };
        } else if (first == '\r' or first == '\n') {
            return .{ .key = .enter };
        } else if (first == 127 or first == 8) {
            return .{ .key = .backspace };
        } else if (first == 23) { // Ctrl-W (0x17)
            return .{ .key = .char, .ch = 'w', .modifiers = .{ .ctrl = true } };
        } else if (first == 21) { // Ctrl-U (0x15)
            return .{ .key = .char, .ch = 'u', .modifiers = .{ .ctrl = true } };
        } else if (first == 19) { // Ctrl-S (0x13) — send fallback (Spec 505 §5.3)
            return .{ .key = .char, .ch = 's', .modifiers = .{ .ctrl = true } };
        } else if (first < 32) {
            return .{ .key = .char, .ch = first + 'a' - 1, .modifiers = .{ .ctrl = true } };
        } else if (first < 0x80) {
            return .{ .key = .char, .ch = first };
        } else {
            const seq_len = std.unicode.utf8ByteSequenceLength(first) catch return .{ .key = .none };
            var utf8_buf: [4]u8 = undefined;
            utf8_buf[0] = first;
            var i: usize = 1;
            while (i < seq_len) : (i += 1) {
                utf8_buf[i] = self.readByte() orelse return .{ .key = .none };
            }
            const cp = std.unicode.utf8Decode(utf8_buf[0..seq_len]) catch return .{ .key = .none };
            return .{ .key = .char, .ch = cp };
        }
    }

    /// Parses a CSI sequence: parameters (0x30-0x3F), optional intermediates,
    /// and a final byte (0x40-0x7E). Handles legacy arrows, xterm
    /// modifyOtherKeys (`CSI 27;MOD;CODE~`), and kitty CSI-u
    /// (`CSI CODEPOINT;MOD u`) so Ctrl+Enter and friends are decodable
    /// (Spec 505 §5.2).
    fn readCsiSequence(self: *Terminal) KeyEvent {
        var params_buf: [24]u8 = undefined;
        var params_len: usize = 0;
        var final_byte: u8 = 0;

        var guard: usize = 0;
        while (guard < 24) : (guard += 1) {
            const b = self.readByte() orelse return .{ .key = .escape };
            if (b >= 0x40 and b <= 0x7E) {
                final_byte = b;
                break;
            }
            if (params_len < params_buf.len) {
                params_buf[params_len] = b;
                params_len += 1;
            }
        }
        if (final_byte == 0) return .{ .key = .escape };
        return decodeCsi(params_buf[0..params_len], final_byte);
    }

    /// Decodes a collected CSI sequence (parameter bytes + final byte) into a
    /// key event. Handles legacy arrows, xterm modifyOtherKeys
    /// (`CSI 27;MOD;CODE~`), and kitty CSI-u (`CSI CODEPOINT;MOD u`) so
    /// Ctrl+Enter and friends are decodable (Spec 505 §5.2).
    pub fn decodeCsi(params: []const u8, final_byte: u8) KeyEvent {
        // Parse up to 3 numeric parameters separated by ';'.
        var nums: [3]u32 = .{ 0, 0, 0 };
        var num_count: usize = 0;
        var acc: u32 = 0;
        var have_digit = false;
        for (params) |b| {
            if (b >= '0' and b <= '9') {
                acc = acc *| 10 +| (b - '0');
                have_digit = true;
            } else if (b == ';') {
                if (num_count < nums.len) {
                    nums[num_count] = if (have_digit) acc else 0;
                    num_count += 1;
                }
                acc = 0;
                have_digit = false;
            }
            // Ignore ':' sub-parameters and private markers.
        }
        if (num_count < nums.len) {
            nums[num_count] = if (have_digit) acc else 0;
            num_count += 1;
        }

        const mods_from_second = parseModifiers(nums[1]);
        switch (final_byte) {
            'A' => return .{ .key = .up, .modifiers = mods_from_second },
            'B' => return .{ .key = .down, .modifiers = mods_from_second },
            'C' => return .{ .key = .right, .modifiers = mods_from_second },
            'D' => return .{ .key = .left, .modifiers = mods_from_second },
            'H' => return .{ .key = .home, .modifiers = mods_from_second },
            'F' => return .{ .key = .end, .modifiers = mods_from_second },
            'Z' => return .{ .key = .tab, .ch = '\t', .modifiers = .{ .shift = true } },
            '~' => return decodeTilde(nums, num_count),
            'u' => return decodeKittyU(nums, num_count),
            else => return .{ .key = .none },
        }
    }

    /// xterm modifyOtherKeys: `CSI 27;MOD;CODEPOINT~`.
    fn decodeTilde(nums: [3]u32, num_count: usize) KeyEvent {
        if (nums[0] == 27 and num_count >= 3) {
            const mods = parseModifiers(nums[1]);
            return keyFromCodepoint(nums[2], mods);
        }
        const mods = if (num_count >= 2) parseModifiers(nums[1]) else Modifiers{};
        return switch (nums[0]) {
            1, 7 => .{ .key = .home, .modifiers = mods },
            3 => .{ .key = .delete, .modifiers = mods },
            4, 8 => .{ .key = .end, .modifiers = mods },
            5 => .{ .key = .page_up, .modifiers = mods },
            6 => .{ .key = .page_down, .modifiers = mods },
            else => .{ .key = .none },
        };
    }

    /// Kitty keyboard protocol: `CSI CODEPOINT;MOD u`.
    fn decodeKittyU(nums: [3]u32, num_count: usize) KeyEvent {
        const mods = if (num_count >= 2) parseModifiers(nums[1]) else Modifiers{};
        return keyFromCodepoint(nums[0], mods);
    }

    fn keyFromCodepoint(cp: u32, mods: Modifiers) KeyEvent {
        return switch (cp) {
            13, 10 => .{ .key = .enter, .modifiers = mods },
            9 => .{ .key = .tab, .ch = '\t', .modifiers = mods },
            27 => .{ .key = .escape, .modifiers = mods },
            127 => .{ .key = .backspace, .modifiers = mods },
            32...126 => .{ .key = .char, .ch = @intCast(cp), .modifiers = mods },
            else => .{ .key = .none },
        };
    }

    /// Terminal modifier encoding: 1 + shift(1) + alt(2) + ctrl(4).
    fn parseModifiers(v: u32) Modifiers {
        if (v == 0) return .{};
        const bits: u32 = if (v >= 1) v - 1 else 0;
        return .{
            .shift = (bits & 1) != 0,
            .alt = (bits & 2) != 0,
            .ctrl = (bits & 4) != 0,
        };
    }

    fn readByte(self: *Terminal) ?u8 {
        if (self.input_pos >= self.input_len) {
            self.input_len = posix.read(posix.STDIN_FILENO, &self.input_buf) catch return null;
            self.input_pos = 0;
            if (self.input_len == 0) return null;
        }
        const byte = self.input_buf[self.input_pos];
        self.input_pos += 1;
        return byte;
    }
};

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
    try std.testing.expectEqual(Key.home, Terminal.decodeCsi("1", '~').key);
    try std.testing.expectEqual(Key.end, Terminal.decodeCsi("4", '~').key);
}

test "unknown CSI finals return none instead of leaking bytes as input" {
    const ev = Terminal.decodeCsi("57441", 'u');
    try std.testing.expectEqual(Key.none, ev.key);
}
