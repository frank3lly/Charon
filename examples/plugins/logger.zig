//! Charon example plugin (Spec 406).
//!
//! Build standalone:
//!   zig build-lib -dynamic examples/plugins/logger.zig -femit-bin=logger.so
//!
//! The file is self-contained (it mirrors the public C ABI from
//! src/plugin/api.zig) so the direct `zig build-lib` command works from a
//! clean checkout. It logs method/host/status via the Charon `log` callback
//! and appends them to ./charon-logger.log, registers `:logger:stats`, and
//! registers the `logger` help topic.

const std = @import("std");

const ABI_VERSION: u32 = 1;
const ExchangeHandle = *anyopaque;
const PluginHandle = *anyopaque;
const WriterHandle = *anyopaque;

const HookResult = enum(u8) {
    pass = 0,
    modify = 1,
    drop = 2,
};

const CharonApi = extern struct {
    abi_version: u32,
    get_method: *const fn (h: ExchangeHandle, out: [*]u8, cap: usize) callconv(.C) usize,
    get_host: *const fn (h: ExchangeHandle, out: [*]u8, cap: usize) callconv(.C) usize,
    get_status: *const fn (h: ExchangeHandle) callconv(.C) u16,
    get_header: *const fn (h: ExchangeHandle, name: [*:0]const u8, idx: usize, out: [*]u8, cap: usize) callconv(.C) usize,
    get_body: *const fn (h: ExchangeHandle, out: [*]u8, cap: usize) callconv(.C) usize,
    get_raw: *const fn (h: ExchangeHandle, kind: u8, out: [*]u8, cap: usize) callconv(.C) usize,
    register_command: *const fn (p: PluginHandle, name: [*:0]const u8, usage: [*:0]const u8) callconv(.C) bool,
    register_help_topic: *const fn (p: PluginHandle, slug: [*:0]const u8, body: [*]const u8, len: usize) callconv(.C) bool,
    log: *const fn (p: PluginHandle, level: u8, msg: [*]const u8, len: usize) callconv(.C) void,
    begin_replace: *const fn (h: ExchangeHandle, kind: u8) callconv(.C) ?WriterHandle,
    writer_append: *const fn (w: WriterHandle, data: [*]const u8, len: usize) callconv(.C) bool,
    writer_commit: *const fn (w: WriterHandle) callconv(.C) bool,
    writer_cancel: *const fn (w: WriterHandle) callconv(.C) void,
    alloc: *const fn (p: PluginHandle, len: usize) callconv(.C) ?[*]u8,
    free: *const fn (p: PluginHandle, ptr: [*]u8, len: usize) callconv(.C) void,
};

var g_api: ?*const CharonApi = null;
var g_plugin: ?PluginHandle = null;
var g_requests: u64 = 0;
var g_responses: u64 = 0;

const help_body =
    "Logger example plugin.\n" ++
    ":logger:stats shows request and response counters.\n" ++
    "Logs method, host, and status to api.log and charon-logger.log.\n" ++
    "Only install plugins you audit.";

export fn charon_plugin_abi() callconv(.C) u32 {
    return ABI_VERSION;
}

export fn charon_plugin_init(api: *const CharonApi, p: PluginHandle) callconv(.C) bool {
    g_api = api;
    g_plugin = p;
    if (!api.register_command(p, "stats", "show logger plugin counters")) return false;
    if (!api.register_help_topic(p, "logger", help_body.ptr, help_body.len)) return false;
    return true;
}

export fn charon_plugin_deinit() callconv(.C) void {
    g_api = null;
    g_plugin = null;
    g_requests = 0;
    g_responses = 0;
}

fn appendFile(line: []const u8) void {
    const path = "charon-logger.log";
    var file = std.fs.cwd().openFile(path, .{ .mode = .write_only }) catch blk: {
        break :blk std.fs.cwd().createFile(path, .{ .truncate = false }) catch return;
    };
    defer file.close();
    file.seekFromEnd(0) catch {};
    file.writeAll(line) catch {};
}

fn sendLog(level: u8, msg: []const u8) void {
    if (g_api) |api| {
        if (g_plugin) |p| api.log(p, level, msg.ptr, msg.len);
    }
}

export fn charon_on_request(h: ExchangeHandle) callconv(.C) HookResult {
    g_requests += 1;
    var method_buf: [64]u8 = undefined;
    var host_buf: [256]u8 = undefined;
    var method: []const u8 = "";
    var host: []const u8 = "";
    if (g_api) |api| {
        const mn = api.get_method(h, method_buf[0..].ptr, method_buf.len);
        method = method_buf[0..@min(mn, method_buf.len)];
        const hn = api.get_host(h, host_buf[0..].ptr, host_buf.len);
        host = host_buf[0..@min(hn, host_buf.len)];
    }
    var msg_buf: [512]u8 = undefined;
    const msg = std.fmt.bufPrint(&msg_buf, "logger request: {s} {s}", .{ method, host }) catch "logger request";
    sendLog(1, msg);
    var line_buf: [512]u8 = undefined;
    const line = std.fmt.bufPrint(&line_buf, "REQ {s} {s}\n", .{ method, host }) catch "";
    appendFile(line);
    return .pass;
}

export fn charon_on_response(h: ExchangeHandle) callconv(.C) HookResult {
    g_responses += 1;
    var method_buf: [64]u8 = undefined;
    var host_buf: [256]u8 = undefined;
    var method: []const u8 = "";
    var host: []const u8 = "";
    var status: u16 = 0;
    if (g_api) |api| {
        const mn = api.get_method(h, method_buf[0..].ptr, method_buf.len);
        method = method_buf[0..@min(mn, method_buf.len)];
        const hn = api.get_host(h, host_buf[0..].ptr, host_buf.len);
        host = host_buf[0..@min(hn, host_buf.len)];
        status = api.get_status(h);
    }
    var msg_buf: [512]u8 = undefined;
    const msg = std.fmt.bufPrint(&msg_buf, "logger response: {s} {s} {d}", .{ method, host, status }) catch "logger response";
    sendLog(1, msg);
    var line_buf: [512]u8 = undefined;
    const line = std.fmt.bufPrint(&line_buf, "RES {s} {s} {d}\n", .{ method, host, status }) catch "";
    appendFile(line);
    return .pass;
}

export fn charon_plugin_on_command(
    name: [*:0]const u8,
    args: [*:0]const u8,
    out: [*]u8,
    cap: usize,
) callconv(.C) usize {
    _ = name;
    _ = args;
    const text = std.fmt.bufPrint(out[0..cap], "logger: {d} requests, {d} responses", .{ g_requests, g_responses }) catch return 0;
    return text.len;
}
