const std = @import("std");
const posix = std.posix;

pub const Key = enum {
    char,
    up,
    down,
    left,
    right,
    enter,
    escape,
    backspace,
    ctrl_c,
    none,
};

pub const KeyEvent = struct {
    key: Key,
    ch: u8 = 0,
};

pub const Terminal = struct {
    orig_termios: posix.termios,
    raw_active: bool = false,
    cols: u16 = 80,
    rows: u16 = 24,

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

        // Read timeout: return immediately with 0 bytes if no key pressed within 100ms
        raw.cc[@intFromEnum(posix.V.MIN)] = 0;
        raw.cc[@intFromEnum(posix.V.TIME)] = 1; // 1 decisecond = 100ms

        posix.tcsetattr(posix.STDIN_FILENO, .FLUSH, raw) catch |err| switch (err) {
            error.NotATerminal => {},
            else => return err,
        };
        self.raw_active = true;

        // Enter alternate screen buffer and hide cursor
        _ = posix.write(posix.STDOUT_FILENO, "\x1b[?1049h\x1b[?25l") catch {};
    }

    pub fn disableRawMode(self: *Terminal) void {
        if (!self.raw_active) return;
        // Show cursor and exit alternate screen buffer
        _ = posix.write(posix.STDOUT_FILENO, "\x1b[?25h\x1b[?1049l") catch {};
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

    /// Reads a key from stdin (with 100ms timeout)
    pub fn readKey(self: *Terminal) KeyEvent {
        _ = self;
        var buf: [8]u8 = undefined;
        const n = posix.read(posix.STDIN_FILENO, &buf) catch return .{ .key = .none };
        if (n == 0) return .{ .key = .none };

        if (buf[0] == 3) {
            return .{ .key = .ctrl_c }; // Ctrl-C
        } else if (buf[0] == 27) { // ESC sequence
            if (n == 1) return .{ .key = .escape };
            if (buf[1] == '[') {
                switch (buf[2]) {
                    'A' => return .{ .key = .up },
                    'B' => return .{ .key = .down },
                    'C' => return .{ .key = .right },
                    'D' => return .{ .key = .left },
                    else => return .{ .key = .escape },
                }
            }
            return .{ .key = .escape };
        } else if (buf[0] == '\r' or buf[0] == '\n') {
            return .{ .key = .enter };
        } else if (buf[0] == 127 or buf[0] == 8) {
            return .{ .key = .backspace };
        } else {
            return .{ .key = .char, .ch = buf[0] };
        }
    }
};
