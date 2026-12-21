const std = @import("std");

pub const net = @import("net/mod.zig");
pub const http = @import("http/mod.zig");
pub const proxy = @import("proxy/mod.zig");
pub const crypto = @import("crypto/mod.zig");
pub const tls = @import("tls/mod.zig");
pub const event = @import("event/mod.zig");
pub const session = @import("session/mod.zig");
pub const intercept = @import("intercept/mod.zig");
pub const config = @import("config/mod.zig");
pub const shutdown = @import("shutdown.zig");
pub const platform = @import("platform.zig");
pub const version = @import("version.zig");

pub const tui = struct {
    pub const terminal = @import("tui/terminal.zig");
    pub const Key = terminal.Key;
    pub const KeyEvent = terminal.KeyEvent;
    pub const Terminal = terminal.Terminal;
};


test {
    std.testing.refAllDecls(@This());
    _ = @import("windows_tests.zig");
    _ = @import("net/event_loop_tests.zig");
    _ = @import("tui/terminal.zig");
}
