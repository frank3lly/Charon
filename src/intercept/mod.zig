const std = @import("std");

pub const pattern = @import("pattern.zig");
pub const rule = @import("rule.zig");
pub const queue = @import("queue.zig");
pub const controller = @import("controller.zig");

pub const HostGlob = pattern.HostGlob;
pub const PathRegex = pattern.PathRegex;
pub const Rule = rule.Rule;
pub const validateRules = rule.validateRules;
pub const ValidationError = rule.ValidationError;
pub const HeldRequest = queue.HeldRequest;
pub const HeldQueue = queue.HeldQueue;
pub const PushResult = queue.PushResult;
pub const InterceptController = controller.InterceptController;
pub const Decision = controller.Decision;
pub const Resolution = controller.Resolution;
pub const DisconnectBridge = controller.DisconnectBridge;

test {
    std.testing.refAllDecls(@This());
    _ = pattern;
    _ = rule;
    _ = queue;
    _ = controller;
    if (comptime @import("builtin").os.tag != .windows) {
        _ = @import("intercept_test.zig");
    }
}
