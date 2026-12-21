const std = @import("std");

pub const connection = @import("connection.zig");
pub const listener = @import("listener.zig");
pub const upstream = @import("upstream.zig");
pub const event_loop = @import("event_loop.zig");
pub const sys = @import("sys.zig");

pub const Connection = connection.Connection;
pub const ConnectionState = connection.ConnectionState;
pub const TcpListener = listener.TcpListener;
pub const ListenerConfig = listener.ListenerConfig;
pub const UpstreamTarget = upstream.UpstreamTarget;
pub const UpstreamConnectState = upstream.UpstreamConnectState;
pub const resolveHost = upstream.resolveHost;
pub const startConnectUpstream = upstream.startConnectUpstream;
pub const checkConnectResult = upstream.checkConnectResult;

pub const EventLoop = event_loop.EventLoop;
pub const Token = event_loop.Token;
pub const Interest = event_loop.Interest;
pub const ReadyEvent = event_loop.ReadyEvent;
pub const ResourceKind = event_loop.ResourceKind;
pub const makeToken = event_loop.makeToken;
pub const decodeToken = event_loop.decodeToken;

test {
    std.testing.refAllDecls(@This());
    _ = connection;
    _ = listener;
    if (comptime @import("builtin").os.tag != .windows) {
        _ = @import("listener_test.zig");
    }
    _ = @import("event_loop_tests.zig");
}
