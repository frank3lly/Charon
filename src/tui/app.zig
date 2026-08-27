const std = @import("std");
const posix = std.posix;
const terminal_mod = @import("terminal.zig");
const view_mod = @import("view.zig");
const Event = @import("../event/event.zig").Event;

const Terminal = terminal_mod.Terminal;
const KeyEvent = terminal_mod.KeyEvent;
const renderFrame = view_mod.renderFrame;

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
