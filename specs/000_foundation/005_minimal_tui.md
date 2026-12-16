# Sub-Spec 005: Minimal TUI (Terminal Raw Mode, ANSI Rendering & Event List)

**Spec ID:** `005_minimal_tui`  
**Parent Phase:** [000_foundation](000_foundation.md)  
**Deliverable ID:** `000-06`  
**Target Zig Version:** `0.14.0`  
**Target Files:**
- `src/tui/terminal.zig`
- `src/tui/view.zig`
- `src/tui/app.zig`
- `src/tui/mod.zig`

---

## 1. Overview & Goal

The Minimal TUI provides the operator interface for Charon in Phase 0. It configures the terminal in raw mode, switches to the alternate screen buffer, renders a flicker-free, scrollable table of captured HTTP events, handles keyboard navigation (`j`, `k`, `g`, `G`, `q`), and guarantees complete terminal state restoration upon exit or panic.

```
┌──────────────────────────────────────────────────────────────────────────────┐
│  [Charon v0.1.0]               Port: 8080               Status: Listening    │
├──────┬────────┬────────┬────────────────────────┬─────────────────────┬──────┤
│  #   │ Method │ Status │ Host                   │ Path                │ Size │
├──────┼────────┼────────┼────────────────────────┼─────────────────────┼──────┤
│  1   │ GET    │ 200    │ example.com            │ /index.html         │ 1.2K │
│  2   │ POST   │ 201    │ api.example.com        │ /v1/auth/login      │ 342B │
│ >3<  │ GET    │ 404    │ example.com            │ /favicon.ico        │ 150B │
│  4   │ GET    │ 200    │ cdn.example.com        │ /assets/app.js      │ 45K  │
├──────┴────────┴────────┴────────────────────────┴─────────────────────┴──────┤
│  NORMAL │ Events: 4 │ Selected: 3/4 │ [j/k: Scroll, g/G: Top/Bot, q: Quit]   │
└──────────────────────────────────────────────────────────────────────────────┘
```

---

## 2. Technical Constraints & Zig 0.14.0 API Specifics

1. **POSIX Termios in Zig 0.14.0:**
   - Getting attributes: `const orig_termios = try std.posix.tcgetattr(std.posix.STDIN_FILENO);`
   - Setting raw mode: `try std.posix.tcsetattr(std.posix.STDIN_FILENO, .FLUSH, raw_termios);`
2. **Terminal Dimensions via ioctl:**
   - `var ws: std.posix.winsize = undefined;`
   - `_ = std.posix.system.ioctl(std.posix.STDOUT_FILENO, std.posix.T.IOCGWINSZ, @intFromPtr(&ws));`
3. **Flicker-Free Double Buffering:** The entire frame MUST be assembled into an in-memory byte buffer first and flushed via a single `std.posix.write(std.posix.STDOUT_FILENO, frame)` syscall.
4. **Terminal Cleanup Guarantee:** `Terminal.restore()` MUST be executed via `defer` in `main()`, ensuring the user's shell is restored even if an error occurs.

---

## 3. Terminal Controller (`src/tui/terminal.zig`)

```zig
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
        const orig = try posix.tcgetattr(posix.STDIN_FILENO);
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

        try posix.tcsetattr(posix.STDIN_FILENO, .FLUSH, raw);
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
        if (rc == 0 and ws.ws_col > 0 and ws.ws_row > 0) {
            self.cols = ws.ws_col;
            self.rows = ws.ws_row;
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
```

---

## 4. ANSI Formatter & View Renderer (`src/tui/view.zig`)

### 4.1 ANSI Style Constants

```zig
pub const ANSI = struct {
    pub const RESET = "\x1b[0m";
    pub const BOLD = "\x1b[1m";
    pub const DIM = "\x1b[2m";
    pub const INVERT = "\x1b[7m";
    pub const CLEAR_SCREEN = "\x1b[2J";
    pub const CURSOR_HOME = "\x1b[H";

    pub const FG_BLACK = "\x1b[30m";
    pub const FG_RED = "\x1b[31m";
    pub const FG_GREEN = "\x1b[32m";
    pub const FG_YELLOW = "\x1b[33m";
    pub const FG_BLUE = "\x1b[34m";
    pub const FG_MAGENTA = "\x1b[35m";
    pub const FG_CYAN = "\x1b[36m";
    pub const FG_WHITE = "\x1b[37m";

    pub const BG_BLUE = "\x1b[44m";
    pub const BG_DARK = "\x1b[48;5;236m";

    pub fn statusColor(code: ?u16) []const u8 {
        const c = code orelse return FG_YELLOW;
        if (c >= 200 and c < 300) return FG_GREEN;
        if (c >= 300 and c < 400) return FG_CYAN;
        if (c >= 400 and c < 500) return FG_YELLOW;
        if (c >= 500) return FG_RED;
        return FG_WHITE;
    }
};
```

### 4.2 Frame Renderer (`renderFrame`)

```zig
const Event = @import("../event/event.zig").Event;

pub fn renderFrame(
    writer: anytype,
    cols: u16,
    rows: u16,
    port: u16,
    events: []const Event,
    selected_idx: usize,
    scroll_offset: usize,
) !void {
    // 1. Move cursor to top-left
    try writer.writeAll(ANSI.CURSOR_HOME);

    // 2. Render Top Header Bar
    try writer.print(ANSI.BG_BLUE ++ ANSI.FG_WHITE ++ ANSI.BOLD ++
        "  Charon v0.1.0  |  Port: {d}  |  Status: Listening" ++
        ANSI.RESET ++ "\r\n", .{port});

    // 3. Render Table Column Headers
    try writer.writeAll(ANSI.BOLD ++
        "   #   │ Method  │ Status │ Host                 │ Path                           │ Size  " ++
        ANSI.RESET ++ "\r\n");

    // 4. Render Table Rows
    const usable_rows = if (rows > 4) rows - 4 else 1;
    const end_idx = @min(events.len, scroll_offset + usable_rows);

    var current_row: usize = 0;
    for (events[scroll_offset..end_idx], scroll_offset..end_idx) |ev, idx| {
        const is_selected = (idx == selected_idx);
        const prefix = if (is_selected) ANSI.INVERT else "";
        const suffix = if (is_selected) ANSI.RESET else "";
        const stat_color = ANSI.statusColor(ev.status);

        var status_str: [8]u8 = undefined;
        const stat_display = if (ev.status) |s|
            std.fmt.bufPrint(&status_str, "{d}", .{s}) catch "---"
        else
            "---";

        try writer.print("{s} {d:<5}│ {s:<7} │ {s}{s:<6}" ++ ANSI.RESET ++ "{s} │ {s:<20} │ {s:<30} │ {d:<5} {s}\r\n", .{
            prefix,
            ev.id,
            ev.getMethod(),
            stat_color,
            stat_display,
            prefix,
            ev.getHost(),
            ev.getPath(),
            ev.res_body_len,
            suffix,
        });
        current_row += 1;
    }

    // Fill empty rows if needed
    while (current_row < usable_rows) : (current_row += 1) {
        try writer.writeAll("       │         │        │                      │                                │       \r\n");
    }

    // 5. Render Bottom Status Bar
    const total_events = events.len;
    const current_sel = if (total_events > 0) selected_idx + 1 else 0;
    try writer.print(ANSI.BG_DARK ++ ANSI.FG_WHITE ++
        " NORMAL │ Events: {d:<5} │ Selected: {d}/{d} │ [j/k: Scroll, g/G: Jump, q: Quit] " ++
        ANSI.RESET, .{ total_events, current_sel, total_events });
}
```

---

## 5. TUI Application State & Main Loop (`src/tui/app.zig`)

```zig
pub const App = struct {
    allocator: std.mem.Allocator,
    terminal: Terminal,
    events: std.ArrayList(Event),
    selected_index: usize = 0,
    scroll_offset: usize = 0,
    should_quit: bool = false,
    port: u16,

    pub fn init(allocator: std.mem.Allocator, port: u16) !App {
        return .{
            .allocator = allocator,
            .terminal = try Terminal.init(),
            .events = std.ArrayList(Event).init(allocator),
            .selected_index = 0,
            .scroll_offset = 0,
            .should_quit = false,
            .port = port,
        };
    }

    pub fn deinit(self: *App) void {
        self.terminal.disableRawMode();
        self.events.deinit();
    }

    pub fn handleKey(self: *App, key: KeyEvent) void {
        switch (key.key) {
            .char => switch (key.ch) {
                'q' => self.should_quit = true,
                'j' => self.moveDown(1),
                'k' => self.moveUp(1),
                'G' => self.jumpToBottom(),
                'g' => self.jumpToTop(),
                else => {},
            },
            .up => self.moveUp(1),
            .down => self.moveDown(1),
            .ctrl_c => self.should_quit = true,
            else => {},
        }
    }

    pub fn moveDown(self: *App, count: usize) void {
        if (self.events.items.len == 0) return;
        if (self.selected_index + count < self.events.items.len) {
            self.selected_index += count;
        } else {
            self.selected_index = self.events.items.len - 1;
        }
        self.adjustScroll();
    }

    pub fn moveUp(self: *App, count: usize) void {
        if (self.selected_index >= count) {
            self.selected_index -= count;
        } else {
            self.selected_index = 0;
        }
        self.adjustScroll();
    }

    pub fn jumpToTop(self: *App) void {
        self.selected_index = 0;
        self.scroll_offset = 0;
    }

    pub fn jumpToBottom(self: *App) void {
        if (self.events.items.len > 0) {
            self.selected_index = self.events.items.len - 1;
            self.adjustScroll();
        }
    }

    fn adjustScroll(self: *App) void {
        const visible_rows = if (self.terminal.rows > 4) self.terminal.rows - 4 else 1;
        if (self.selected_index < self.scroll_offset) {
            self.scroll_offset = self.selected_index;
        } else if (self.selected_index >= self.scroll_offset + visible_rows) {
            self.scroll_offset = self.selected_index - visible_rows + 1;
        }
    }

    pub fn draw(self: *App) !void {
        self.terminal.updateSize();
        var buffer: [65536]u8 = undefined;
        var fbs = std.io.fixedBufferStream(&buffer);
        const writer = fbs.writer();

        try renderFrame(
            writer,
            self.terminal.cols,
            self.terminal.rows,
            self.port,
            self.events.items,
            self.selected_index,
            self.scroll_offset,
        );

        _ = try posix.write(posix.STDOUT_FILENO, fbs.getWritten());
    }
};
```

---

## 6. Verification & Test Plan

Create `src/tui/tui_test.zig`:

```zig
test "TUI App navigation updates selection and scroll" {
    const allocator = std.testing.allocator;
    var app = try App.init(allocator, 8080);
    defer app.deinit();

    // Populate mock events
    var i: usize = 0;
    while (i < 30) : (i += 1) {
        var ev = Event.init();
        ev.id = i;
        ev.setMethod("GET");
        ev.setHost("example.com");
        ev.setPath("/test");
        ev.status = 200;
        try app.events.append(ev);
    }

    try std.testing.expectEqual(@as(usize, 0), app.selected_index);
    app.handleKey(.{ .key = .char, .ch = 'j' });
    try std.testing.expectEqual(@as(usize, 1), app.selected_index);
    app.handleKey(.{ .key = .char, .ch = 'G' });
    try std.testing.expectEqual(@as(usize, 29), app.selected_index);
    app.handleKey(.{ .key = .char, .ch = 'g' });
    try std.testing.expectEqual(@as(usize, 0), app.selected_index);
}

test "View renderFrame writes valid ANSI without panic" {
    var buffer: [4096]u8 = undefined;
    var fbs = std.io.fixedBufferStream(&buffer);
    const writer = fbs.writer();

    var sample_events: [2]Event = undefined;
    sample_events[0] = Event.init();
    sample_events[0].id = 1;
    sample_events[0].setMethod("GET");
    sample_events[0].status = 200;

    sample_events[1] = Event.init();
    sample_events[1].id = 2;
    sample_events[1].setMethod("POST");
    sample_events[1].status = 500;

    try renderFrame(writer, 80, 24, 8080, &sample_events, 0, 0);
    const written = fbs.getWritten();
    try std.testing.expect(written.len > 0);
    try std.testing.expect(std.mem.indexOf(u8, written, "Charon v0.1.0") != null);
}
```

---

## 7. Acceptance Criteria Checklist

- [ ] `src/tui/terminal.zig` enables and disables POSIX raw mode cleanly.
- [ ] Alternate screen buffer is entered on start and restored on exit.
- [ ] Frame is buffered in memory and flushed in a single write call to eliminate flicker.
- [ ] `j`/`k`, Up/Down, `g`/`G` adjust selection and scroll offset correctly.
- [ ] `q` and `Ctrl-C` set `should_quit = true`.
- [ ] Passes all unit tests in `tui_test.zig` via `zig build test`.
