const std = @import("std");
const api = @import("plugin_api");

export fn charon_plugin_abi() callconv(.C) u32 {
    return api.ABI_VERSION;
}
export fn charon_plugin_init(_: *const api.CharonApi, _: api.PluginHandle) callconv(.C) bool {
    return true;
}
export fn charon_plugin_deinit() callconv(.C) void {}
export fn charon_on_request(_: api.ExchangeHandle) callconv(.C) api.HookResult {
    std.time.sleep(100 * std.time.ns_per_ms);
    return .pass;
}
export fn charon_on_response(_: api.ExchangeHandle) callconv(.C) api.HookResult {
    std.time.sleep(100 * std.time.ns_per_ms);
    return .pass;
}
