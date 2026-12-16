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

        // Enter alternate screen buffer and hide cursor.
        // Spec 502 (BUG-04): guard every raw terminal write with isatty so a
        // piped Charon (and `zig build test`) never corrupts fd 1.
        if (posix.isatty(posix.STDOUT_FILENO)) {
            _ = posix.write(posix.STDOUT_FILENO, "\x1b[?1049h\x1b[?25l") catch {};
        }
    }

    pub fn disableRawMode(self: *Terminal) void {
        if (!self.raw_active) return;
        // Show cursor and exit alternate screen buffer
        if (posix.isatty(posix.STDOUT_FILENO)) {
            _ = posix.write(posix.STDOUT_FILENO, "\x1b[?25h\x1b[?1049l") catch {};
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
                const third = self.readByte() orelse return .{ .key = .escape };
                switch (third) {
                    'A' => return .{ .key = .up },
                    'B' => return .{ .key = .down },
                    'C' => return .{ .key = .right },
                    'D' => return .{ .key = .left },
                    'H' => return .{ .key = .home },
                    'F' => return .{ .key = .end },
                    'Z' => return .{ .key = .tab, .ch = '\t', .modifiers = .{ .shift = true } },
                    '1', '7' => {
                        const fourth = self.readByte() orelse return .{ .key = .escape };
                        if (fourth == '~') return .{ .key = .home };
                        return .{ .key = .escape };
                    },
                    '3' => {
                        const fourth = self.readByte() orelse return .{ .key = .escape };
                        if (fourth == '~') return .{ .key = .delete };
                        return .{ .key = .escape };
                    },
                    '4', '8' => {
                        const fourth = self.readByte() orelse return .{ .key = .escape };
                        if (fourth == '~') return .{ .key = .end };
                        return .{ .key = .escape };
                    },
                    '5' => {
                        const fourth = self.readByte() orelse return .{ .key = .escape };
                        if (fourth == '~') return .{ .key = .page_up };
                        return .{ .key = .escape };
                    },
                    '6' => {
                        const fourth = self.readByte() orelse return .{ .key = .escape };
                        if (fourth == '~') return .{ .key = .page_down };
                        return .{ .key = .escape };
                    },
                    else => return .{ .key = .escape },
                }
            } else if (second == 'O') {
                const third = self.readByte() orelse return .{ .key = .escape };
                switch (third) {
                    'H' => return .{ .key = .home },
                    'F' => return .{ .key = .end },
                    else => return .{ .key = .escape },
                }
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
