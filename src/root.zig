const std = @import("std");

pub const net = @import("net/mod.zig");
pub const http = @import("http/mod.zig");
pub const proxy = @import("proxy/mod.zig");
pub const event = @import("event/mod.zig");
pub const tui = @import("tui/mod.zig");

test "all tests" {
    std.testing.refAllDecls(@This());
    _ = net;
    _ = http;
    _ = proxy;
    _ = event;
    _ = tui;
}
