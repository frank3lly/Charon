const std = @import("std");
const windows = std.os.windows;
const kernel32 = windows.kernel32;
const common = @import("terminal_common.zig");

pub const Modifiers = common.Modifiers;
pub const Key = common.Key;
pub const KeyEvent = common.KeyEvent;
pub const TerminalError = error{
    UnsupportedConsole,
    NotATerminal,
    ConsoleIoFailed,
};

const DWORD = windows.DWORD;
const WORD = windows.WORD;
const BOOL = windows.BOOL;
const WCHAR = windows.WCHAR;

const STD_INPUT_HANDLE = windows.STD_INPUT_HANDLE;
const STD_OUTPUT_HANDLE = windows.STD_OUTPUT_HANDLE;
const STD_ERROR_HANDLE = windows.STD_ERROR_HANDLE;

const ENABLE_PROCESSED_INPUT: DWORD = 0x0001;
const ENABLE_LINE_INPUT: DWORD = 0x0002;
const ENABLE_ECHO_INPUT: DWORD = 0x0004;
const ENABLE_WINDOW_INPUT: DWORD = 0x0008;
const ENABLE_EXTENDED_FLAGS: DWORD = 0x0080;
const ENABLE_QUICK_EDIT_MODE: DWORD = 0x0040;

const KEY_EVENT: WORD = 0x0001;
const WINDOW_BUFFER_SIZE_EVENT: WORD = 0x0004;

const LEFT_ALT_PRESSED: DWORD = 0x0002;
const RIGHT_ALT_PRESSED: DWORD = 0x0001;
const LEFT_CTRL_PRESSED: DWORD = 0x0008;
const RIGHT_CTRL_PRESSED: DWORD = 0x0004;
const SHIFT_PRESSED: DWORD = 0x0010;

const VK_BACK: WORD = 0x08;
const VK_TAB: WORD = 0x09;
const VK_RETURN: WORD = 0x0D;
const VK_ESCAPE: WORD = 0x1B;
const VK_PRIOR: WORD = 0x21;
const VK_NEXT: WORD = 0x22;
const VK_END: WORD = 0x23;
const VK_HOME: WORD = 0x24;
const VK_LEFT: WORD = 0x25;
const VK_UP: WORD = 0x26;
const VK_RIGHT: WORD = 0x27;
const VK_DOWN: WORD = 0x28;
const VK_DELETE: WORD = 0x2E;

const CharUnion = extern union {
    UnicodeChar: WCHAR,
    AsciiChar: u8,
};

const KeyEventRecord = extern struct {
    bKeyDown: BOOL,
    wRepeatCount: WORD,
    wVirtualKeyCode: WORD,
    wVirtualScanCode: WORD,
    uChar: CharUnion,
    dwControlKeyState: DWORD,
};

const WindowBufferSizeRecord = extern struct {
    dwSize: windows.COORD,
};

const MouseEventRecord = extern struct {
    _pad: [16]u8,
};

const EventUnion = extern union {
    KeyEvent: KeyEventRecord,
    MouseEvent: MouseEventRecord,
    WindowBufferSizeEvent: WindowBufferSizeRecord,
};

const InputRecord = extern struct {
    EventType: WORD,
    Event: EventUnion,
};

extern "kernel32" fn ReadConsoleInputW(
    hConsoleInput: windows.HANDLE,
    lpBuffer: [*]InputRecord,
    nLength: DWORD,
    lpNumberOfEventsRead: *DWORD,
) callconv(.winapi) BOOL;

extern "kernel32" fn GetNumberOfConsoleInputEvents(
    hConsoleInput: windows.HANDLE,
    lpcNumberOfEvents: *DWORD,
) callconv(.winapi) BOOL;

const ERROR_INVALID_HANDLE: windows.NTSTATUS = @enumFromInt(0xC0000008);

fn getStdHandle(id: DWORD) !windows.HANDLE {
    return kernel32.GetStdHandle(id) orelse error.NotATerminal;
}

pub const Terminal = struct {
    stdin_handle: windows.HANDLE = undefined,
    stdout_handle: windows.HANDLE = undefined,
    orig_in_mode: DWORD = 0,
    orig_out_mode: DWORD = 0,
    raw_active: bool = false,
    is_console: bool = true,
    cols: u16 = 80,
    rows: u16 = 24,
    pending_key: ?KeyEvent = null,

    pub const decodeCsi = common.decodeCsi;

    pub fn init() !Terminal {
        var self = Terminal{};
        self.stdin_handle = getStdHandle(STD_INPUT_HANDLE) catch windows.INVALID_HANDLE_VALUE;
        self.stdout_handle = getStdHandle(STD_OUTPUT_HANDLE) catch windows.INVALID_HANDLE_VALUE;
        self.is_console = kernel32.GetConsoleMode(self.stdout_handle, &self.orig_out_mode) != 0 and
            kernel32.GetConsoleMode(self.stdin_handle, &self.orig_in_mode) != 0;
        if (!self.is_console) {
            self.orig_in_mode = 0;
            self.orig_out_mode = 0;
        }
        self.updateSize();
        return self;
    }

    /// Probe whether the current console accepts ENABLE_VIRTUAL_TERMINAL_PROCESSING.
    pub fn supportsVirtualTerminal(self: *const Terminal) bool {
        if (!self.is_console) return false;
        var mode: DWORD = 0;
        if (kernel32.GetConsoleMode(self.stdout_handle, &mode) == 0) return false;
        return kernel32.SetConsoleMode(self.stdout_handle, mode | windows.ENABLE_VIRTUAL_TERMINAL_PROCESSING) != 0;
    }

    fn printUnsupportedConsoleMessage() void {
        const msg = "charon: Windows console does not support virtual terminal sequences. Use Windows Terminal (Windows 10+) or set TERM=xterm.\r\n";
        const h = getStdHandle(STD_ERROR_HANDLE) catch return;
        _ = windows.WriteFile(h, msg, null) catch {};
    }

    pub fn enableRawMode(self: *Terminal) !void {
        if (self.raw_active) return;
        if (!self.is_console) {
            // Piped/headless usage: no console to configure.
            self.raw_active = true;
            return;
        }
        if (!self.supportsVirtualTerminal()) {
            printUnsupportedConsoleMessage();
            return error.UnsupportedConsole;
        }
        const out_mode: DWORD = self.orig_out_mode |
            windows.ENABLE_VIRTUAL_TERMINAL_PROCESSING |
            windows.DISABLE_NEWLINE_AUTO_RETURN;
        if (kernel32.SetConsoleMode(self.stdout_handle, out_mode) == 0) {
            printUnsupportedConsoleMessage();
            return error.UnsupportedConsole;
        }
        const in_mode: DWORD = (self.orig_in_mode & ~(ENABLE_PROCESSED_INPUT | ENABLE_LINE_INPUT | ENABLE_ECHO_INPUT | ENABLE_QUICK_EDIT_MODE)) |
            ENABLE_WINDOW_INPUT | ENABLE_EXTENDED_FLAGS;
        _ = kernel32.SetConsoleMode(self.stdin_handle, in_mode);
        self.raw_active = true;

        _ = windows.WriteFile(self.stdout_handle, "\x1b[?1049h\x1b[?25l", null) catch {};
    }

    pub fn disableRawMode(self: *Terminal) void {
        if (!self.raw_active) return;
        if (self.is_console) {
            _ = windows.WriteFile(self.stdout_handle, "\x1b[?25h\x1b[?1049l", null) catch {};
            if (self.orig_out_mode != 0) _ = kernel32.SetConsoleMode(self.stdout_handle, self.orig_out_mode);
            if (self.orig_in_mode != 0) _ = kernel32.SetConsoleMode(self.stdin_handle, self.orig_in_mode);
        }
        self.raw_active = false;
    }

    pub fn updateSize(self: *Terminal) void {
        if (!self.is_console) return;
        var info: windows.CONSOLE_SCREEN_BUFFER_INFO = undefined;
        if (kernel32.GetConsoleScreenBufferInfo(self.stdout_handle, &info) != 0) {
            const w = info.srWindow.Right - info.srWindow.Left + 1;
            const h = info.srWindow.Bottom - info.srWindow.Top + 1;
            if (w > 0 and h > 0) {
                self.cols = @intCast(w);
                self.rows = @intCast(h);
            }
        }
    }

    fn modifiersFromState(state: DWORD) Modifiers {
        return .{
            .ctrl = (state & (LEFT_CTRL_PRESSED | RIGHT_CTRL_PRESSED)) != 0,
            .alt = (state & (LEFT_ALT_PRESSED | RIGHT_ALT_PRESSED)) != 0,
            .shift = (state & SHIFT_PRESSED) != 0,
        };
    }

    /// Translates a native Windows KEY_EVENT record into the shared KeyEvent
    /// model. Ctrl+Enter arrives as VK_RETURN with LEFT_CTRL_PRESSED and maps
    /// to the same ctrl+enter event produced by POSIX CSI parsers (Spec 505).
    pub fn translateKeyEvent(rec: KeyEventRecord) KeyEvent {
        return translateKey(rec.wVirtualKeyCode, rec.uChar.UnicodeChar, rec.dwControlKeyState, rec.bKeyDown != 0);
    }

    pub fn translateKey(vk: WORD, unicode_char: WCHAR, control_state: DWORD, key_down: bool) KeyEvent {
        if (!key_down) return .{ .key = .none };
        const mods = modifiersFromState(control_state);
        return switch (vk) {
            VK_RETURN => .{ .key = .enter, .modifiers = mods },
            VK_TAB => .{ .key = .tab, .ch = '\t', .modifiers = mods },
            VK_ESCAPE => .{ .key = .escape, .modifiers = mods },
            VK_BACK => .{ .key = .backspace, .modifiers = mods },
            VK_UP => .{ .key = .up, .modifiers = mods },
            VK_DOWN => .{ .key = .down, .modifiers = mods },
            VK_LEFT => .{ .key = .left, .modifiers = mods },
            VK_RIGHT => .{ .key = .right, .modifiers = mods },
            VK_HOME => .{ .key = .home, .modifiers = mods },
            VK_END => .{ .key = .end, .modifiers = mods },
            VK_PRIOR => .{ .key = .page_up, .modifiers = mods },
            VK_NEXT => .{ .key = .page_down, .modifiers = mods },
            VK_DELETE => .{ .key = .delete, .modifiers = mods },
            else => blk: {
                const cp = unicode_char;
                if (cp == 0) break :blk .{ .key = .none };
                if (mods.ctrl and (cp == 'c' or cp == 'C' or cp == 3)) {
                    break :blk .{ .key = .ctrl_c, .modifiers = mods };
                }
                if (cp == '\r' or cp == '\n') break :blk .{ .key = .enter, .modifiers = mods };
                if (cp == '\t') break :blk .{ .key = .tab, .ch = '\t', .modifiers = mods };
                if (cp == 27) break :blk .{ .key = .escape, .modifiers = mods };
                if (cp == 127 or cp == 8) break :blk .{ .key = .backspace, .modifiers = mods };
                if (cp < 32) break :blk .{ .key = .char, .ch = cp + 'a' - 1, .modifiers = .{ .ctrl = true } };
                break :blk .{ .key = .char, .ch = @intCast(cp), .modifiers = mods };
            },
        };
    }

    pub fn readKey(self: *Terminal) KeyEvent {
        if (self.pending_key) |ev| {
            self.pending_key = null;
            return ev;
        }
        if (!self.is_console) return .{ .key = .none };

        var guard: usize = 0;
        while (guard < 64) : (guard += 1) {
            var available: DWORD = 0;
            if (GetNumberOfConsoleInputEvents(self.stdin_handle, &available) == 0) return .{ .key = .none };
            if (available == 0) return .{ .key = .none };
            var rec: InputRecord = undefined;
            var read_count: DWORD = 0;
            if (ReadConsoleInputW(self.stdin_handle, @ptrCast(&rec), 1, &read_count) == 0) return .{ .key = .none };
            if (read_count == 0) return .{ .key = .none };
            if (rec.EventType == WINDOW_BUFFER_SIZE_EVENT) {
                self.updateSize();
                continue;
            }
            if (rec.EventType != KEY_EVENT) continue;
            const ev = translateKeyEvent(rec.Event.KeyEvent);
            if (ev.key == .none) continue;
            return ev;
        }
        return .{ .key = .none };
    }
};
