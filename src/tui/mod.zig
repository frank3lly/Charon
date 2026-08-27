const std = @import("std");

pub const terminal = @import("terminal.zig");
pub const view = @import("view.zig");
pub const app = @import("app.zig");

pub const Key = terminal.Key;
pub const KeyEvent = terminal.KeyEvent;
pub const Terminal = terminal.Terminal;
pub const ANSI = view.ANSI;
pub const formatSize = view.formatSize;
pub const renderFrame = view.renderFrame;
pub const App = app.App;

test {
    std.testing.refAllDecls(@This());
    _ = terminal;
    _ = view;
    _ = app;
    _ = @import("tui_test.zig");
}
