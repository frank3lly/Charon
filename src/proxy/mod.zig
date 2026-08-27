const std = @import("std");

pub const pipeline = @import("pipeline.zig");
pub const serializeUpstreamRequest = pipeline.serializeUpstreamRequest;
pub const sendBadGateway = pipeline.sendBadGateway;
pub const sendGatewayTimeout = pipeline.sendGatewayTimeout;
pub const processConnection = pipeline.processConnection;

test {
    std.testing.refAllDecls(@This());
    _ = pipeline;
    _ = @import("upstream_test.zig");
}
