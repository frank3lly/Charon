const api = @import("plugin_api");

var g_api: ?*const api.CharonApi = null;

export fn charon_plugin_abi() callconv(.C) u32 {
    return api.ABI_VERSION;
}

export fn charon_plugin_init(a: *const api.CharonApi, p: api.PluginHandle) callconv(.C) bool {
    _ = p;
    g_api = a;
    return true;
}

export fn charon_plugin_deinit() callconv(.C) void {
    g_api = null;
}

export fn charon_on_request(h: api.ExchangeHandle) callconv(.C) api.HookResult {
    const a = g_api orelse return .pass;
    const w = a.begin_replace(h, 0) orelse return .pass;
    const junk = "NOT AN HTTP REQUEST\r\n\r\n";
    _ = a.writer_append(w, junk.ptr, junk.len);
    _ = a.writer_commit(w);
    // Deliberately return Modify even though commit was rejected: the host
    // must ignore the invalid replacement and forward the original bytes.
    return .modify;
}

export fn charon_on_response(h: api.ExchangeHandle) callconv(.C) api.HookResult {
    const a = g_api orelse return .pass;
    const w = a.begin_replace(h, 1) orelse return .pass;
    const junk = "garbage response";
    _ = a.writer_append(w, junk.ptr, junk.len);
    _ = a.writer_commit(w);
    return .modify;
}
