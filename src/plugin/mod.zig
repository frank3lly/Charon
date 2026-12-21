const std = @import("std");
const builtin = @import("builtin");

pub const api = @import("api.zig");
pub const loader = @import("loader.zig");
pub const registry_mod = @import("registry.zig");

pub const ABI_VERSION = api.ABI_VERSION;
pub const HookResult = api.HookResult;
pub const CharonApi = api.CharonApi;
pub const PluginRegistry = registry_mod.PluginRegistry;
pub const HookOutcome = registry_mod.HookOutcome;
pub const HookAction = registry_mod.HookAction;
pub const PluginStats = registry_mod.PluginStats;
pub const PluginSuggestion = registry_mod.PluginSuggestion;

test {
    std.testing.refAllDecls(@This());
    _ = api;
    _ = loader;
    _ = registry_mod;
    if (comptime builtin.os.tag != .windows) {
        _ = @import("tests.zig");
    }
}
