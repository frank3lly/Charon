const std = @import("std");

pub const FuzzerController = struct {
    pub fn cancelAttack(_: *FuzzerController) !void {}
    pub fn cancelIndexing(_: *FuzzerController) void {}
    pub fn deinit(_: *FuzzerController) void {}
};

pub const DecompressionService = struct {
    pub fn shutdown(_: *DecompressionService) void {}
};

pub const App = struct {
    allocator: std.mem.Allocator = undefined,
    status_message: ?[]const u8 = null,
    fuzzer_controller: ?*FuzzerController = null,
    decompression_service: ?*DecompressionService = null,

    pub fn draw(self: *App) !void {
        _ = self;
    }

    pub fn deinit(self: *App) void {
        _ = self;
    }
};
