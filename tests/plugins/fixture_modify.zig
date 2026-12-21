const std = @import("std");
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

fn rewrite(h: api.ExchangeHandle, kind: u8, old: []const u8, new: []const u8, fallback: []const u8) bool {
    const a = g_api orelse return false;
    var in_buf: [8192]u8 = undefined;
    const raw_len = a.get_raw(h, kind, in_buf[0..].ptr, in_buf.len);
    if (raw_len == 0 or raw_len >= in_buf.len) return false;
    const raw = in_buf[0..raw_len];

    var out_buf: [12288]u8 = undefined;
    var out_len: usize = 0;
    if (std.mem.indexOf(u8, raw, old)) |pos| {
        if (pos + old.len > raw.len) return false;
        const total = raw.len - old.len + new.len;
        if (total > out_buf.len) return false;
        @memcpy(out_buf[0..pos], raw[0..pos]);
        @memcpy(out_buf[pos .. pos + new.len], new);
        @memcpy(out_buf[pos + new.len .. total], raw[pos + old.len ..]);
        out_len = total;
    } else {
        const marker = std.mem.indexOf(u8, raw, "\r\n\r\n") orelse return false;
        const total = raw.len + fallback.len;
        if (total > out_buf.len) return false;
        @memcpy(out_buf[0..marker], raw[0..marker]);
        @memcpy(out_buf[marker .. marker + fallback.len], fallback);
        @memcpy(out_buf[marker + fallback.len .. total], raw[marker..]);
        out_len = total;
    }

    const w = a.begin_replace(h, kind) orelse return false;
    if (!a.writer_append(w, out_buf[0..].ptr, out_len)) {
        a.writer_cancel(w);
        return false;
    }
    if (!a.writer_commit(w)) {
        a.writer_cancel(w);
        return false;
    }
    return true;
}

export fn charon_on_request(h: api.ExchangeHandle) callconv(.C) api.HookResult {
    if (rewrite(h, 0, "X-Mark: original", "X-Mark: rewritten", "X-Plugin: applied\r\n")) return .modify;
    return .pass;
}

export fn charon_on_response(h: api.ExchangeHandle) callconv(.C) api.HookResult {
    if (rewrite(h, 1, "X-Resp: original", "X-Resp: rewritten", "X-Plugin-Response: yes\r\n")) return .modify;
    return .pass;
}
