const std = @import("std");

pub const pipeline = @import("pipeline.zig");
pub const connect = @import("connect.zig");
pub const ConnectHandler = connect.ConnectHandler;
pub const serializeUpstreamRequest = pipeline.serializeUpstreamRequest;
pub const sendBadGateway = pipeline.sendBadGateway;
pub const sendGatewayTimeout = pipeline.sendGatewayTimeout;
pub const processConnection = pipeline.processConnection;

test {
    std.testing.refAllDecls(@This());
    _ = pipeline;
    _ = connect;
    if (comptime @import("builtin").os.tag != .windows) {
        _ = @import("upstream_test.zig");
        _ = @import("pipeline_test.zig");
        _ = @import("connect_test.zig");
    }
}
