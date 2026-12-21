const std = @import("std");

// Spec 406: stable C ABI surface for Charon traffic plugins.
// Plugins are loaded in-process with full access to the Charon address
// space. Only install plugins you have audited.

pub const ABI_VERSION: u32 = 1;
pub const max_string_bytes: usize = 4096;
pub const max_modify_bytes: usize = 4 * 1024 * 1024;
pub const max_command_name_bytes: usize = 128;
pub const max_command_usage_bytes: usize = 512;
pub const max_help_body_bytes: usize = 4096;

pub const ExchangeHandle = *anyopaque;
pub const PluginHandle = *anyopaque;
pub const WriterHandle = *anyopaque;

pub const HookResult = enum(u8) {
    pass = 0,
    modify = 1,
    drop = 2,
};

pub const CharonApi = extern struct {
    abi_version: u32,
    // Read-only borrowed accessors. Each copies at most `cap` bytes into
    // `out`, clamps to max_string_bytes, and returns the copied length.
    get_method: *const fn (h: ExchangeHandle, out: [*]u8, cap: usize) callconv(.C) usize,
    get_host: *const fn (h: ExchangeHandle, out: [*]u8, cap: usize) callconv(.C) usize,
    get_status: *const fn (h: ExchangeHandle) callconv(.C) u16,
    get_header: *const fn (h: ExchangeHandle, name: [*:0]const u8, idx: usize, out: [*]u8, cap: usize) callconv(.C) usize,
    get_body: *const fn (h: ExchangeHandle, out: [*]u8, cap: usize) callconv(.C) usize,
    /// Copies the raw request (kind 0) or response (kind 1) bytes, capped.
    get_raw: *const fn (h: ExchangeHandle, kind: u8, out: [*]u8, cap: usize) callconv(.C) usize,
    // Registration (only valid during charon_plugin_init)
    register_command: *const fn (p: PluginHandle, name: [*:0]const u8, usage: [*:0]const u8) callconv(.C) bool,
    register_help_topic: *const fn (p: PluginHandle, slug: [*:0]const u8, body: [*]const u8, len: usize) callconv(.C) bool,
    log: *const fn (p: PluginHandle, level: u8, msg: [*]const u8, len: usize) callconv(.C) void,
    // Copy-then-replace modification writers. `kind`: 0 request, 1 response.
    begin_replace: *const fn (h: ExchangeHandle, kind: u8) callconv(.C) ?WriterHandle,
    writer_append: *const fn (w: WriterHandle, data: [*]const u8, len: usize) callconv(.C) bool,
    /// Validates through the standard request/response serializer; returns
    /// false and leaves the original traffic untouched on invalid input.
    writer_commit: *const fn (w: WriterHandle) callconv(.C) bool,
    writer_cancel: *const fn (w: WriterHandle) callconv(.C) void,
    // Length-checked allocation helpers.
    alloc: *const fn (p: PluginHandle, len: usize) callconv(.C) ?[*]u8,
    free: *const fn (p: PluginHandle, ptr: [*]u8, len: usize) callconv(.C) void,
};

pub const AbiFn = *const fn () callconv(.C) u32;
pub const InitFn = *const fn (api: *const CharonApi, p: PluginHandle) callconv(.C) bool;
pub const DeinitFn = *const fn () callconv(.C) void;
pub const RequestFn = *const fn (h: ExchangeHandle) callconv(.C) HookResult;
pub const ResponseFn = *const fn (h: ExchangeHandle) callconv(.C) HookResult;
pub const CommandFn = *const fn (name: [*:0]const u8, args: [*:0]const u8, out: [*]u8, cap: usize) callconv(.C) usize;

pub const EXPORT_ABI = "charon_plugin_abi";
pub const EXPORT_INIT = "charon_plugin_init";
pub const EXPORT_DEINIT = "charon_plugin_deinit";
pub const EXPORT_ON_REQUEST = "charon_on_request";
pub const EXPORT_ON_RESPONSE = "charon_on_response";
pub const EXPORT_ON_COMMAND = "charon_plugin_on_command";
