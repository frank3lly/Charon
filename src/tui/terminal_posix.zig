const std = @import("std");
const posix = std.posix;
const common = @import("terminal_common.zig");

pub const Modifiers = common.Modifiers;
pub const Key = common.Key;
pub const KeyEvent = common.KeyEvent;

pub const Terminal = struct {
    orig_termios: posix.termios,
    raw_active: bool = false,
    cols: u16 = 80,
    rows: u16 = 24,
    input_buf: [32]u8 = undefined,
    input_pos: usize = 0,
    input_len: usize = 0,

    pub const decodeCsi = common.decodeCsi;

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
        raw.iflag.BRKINT = false;
        raw.iflag.ICRNL = false;
        raw.iflag.INPCK = false;
        raw.iflag.ISTRIP = false;
        raw.iflag.IXON = false;
        raw.oflag.OPOST = false;
        raw.cflag.CSIZE = .CS8;
        raw.lflag.ECHO = false;
        raw.lflag.ICANON = false;
        raw.lflag.IEXTEN = false;
        raw.lflag.ISIG = false;
        raw.cc[@intFromEnum(posix.V.MIN)] = 0;
        raw.cc[@intFromEnum(posix.V.TIME)] = 0;

        posix.tcsetattr(posix.STDIN_FILENO, .FLUSH, raw) catch |err| switch (err) {
            error.NotATerminal => {},
            else => return err,
        };
        self.raw_active = true;

        if (posix.isatty(posix.STDOUT_FILENO)) {
            _ = posix.write(posix.STDOUT_FILENO, "\x1b[>u\x1b[>1u") catch {};
            _ = posix.write(posix.STDOUT_FILENO, "\x1b[>4;2m") catch {};
            _ = posix.write(posix.STDOUT_FILENO, "\x1b[?1049h\x1b[?25l") catch {};
        }
    }

    pub fn disableRawMode(self: *Terminal) void {
        if (!self.raw_active) return;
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
        } else if (first == 23) {
            return .{ .key = .char, .ch = 'w', .modifiers = .{ .ctrl = true } };
        } else if (first == 21) {
            return .{ .key = .char, .ch = 'u', .modifiers = .{ .ctrl = true } };
        } else if (first == 19) {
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
        return common.decodeCsi(params_buf[0..params_len], final_byte);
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
