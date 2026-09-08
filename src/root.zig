const std = @import("std");

pub const net = @import("net/mod.zig");
pub const http = @import("http/mod.zig");
pub const proxy = @import("proxy/mod.zig");
pub const crypto = @import("crypto/mod.zig");
pub const tls = @import("tls/mod.zig");
pub const event = @import("event/mod.zig");
pub const tui = @import("tui/mod.zig");
pub const session = @import("session/mod.zig");
pub const intercept = @import("intercept/mod.zig");
pub const repeater = @import("repeater/mod.zig");
pub const export_mod = @import("export/mod.zig");
pub const config = @import("config/mod.zig");
pub const fuzzer = @import("fuzzer/mod.zig");
pub const highlight = @import("highlight/mod.zig");
pub const decompress = @import("decompress/mod.zig");
pub const filter = @import("filter/mod.zig");
pub const scope = @import("scope/mod.zig");

test "all tests" {
    std.testing.refAllDecls(@This());
    _ = net;
    _ = http;
    _ = proxy;
    _ = crypto;
    _ = tls;
    _ = event;
    _ = tui;
    _ = session;
    _ = intercept;
    _ = repeater;
    _ = export_mod;
    _ = @import("export/tests.zig");
    _ = config;
    _ = @import("config/tests.zig");
    _ = fuzzer;
    _ = @import("fuzzer/workspace_test.zig");
    _ = @import("fuzzer/position_test.zig");
    _ = @import("fuzzer/attack_test.zig");
    _ = highlight;
    _ = @import("highlight/tests.zig");
    _ = decompress;
    _ = @import("decompress/tests.zig");
    _ = filter;
    _ = @import("filter/tests.zig");
    _ = scope;
    _ = @import("scope/tests.zig");
}
