const std = @import("std");
const api = @import("api.zig");
const loader = @import("loader.zig");
const request_serializer = @import("../http/request_serializer.zig");
const response_parser = @import("../http/response_parser.zig");
const help_mod = @import("../help/mod.zig");
const Scheme = @import("../http/owned_request.zig").Scheme;

pub const HOOK_TIMEOUT_DEFAULT_MS: u32 = 25;
pub const MAX_PLUGINS: usize = 32;

pub const PluginStats = struct {
    loaded: usize = 0,
    hooks_run: u64 = 0,
    timeouts: u64 = 0,
    disabled: u64 = 0,
    drops: u64 = 0,
    modifications: u64 = 0,
};

pub const HookAction = enum { pass, modify, drop };

pub const HookOutcome = struct {
    action: HookAction = .pass,
    modified: ?[]u8 = null,
    plugin_name: ?[]const u8 = null,

    pub fn deinit(self: *HookOutcome, allocator: std.mem.Allocator) void {
        if (self.modified) |m| allocator.free(m);
        self.modified = null;
    }
};

pub const RegisteredCommand = struct {
    plugin: *Plugin,
    name_z: [:0]u8,
    usage: []u8,
    token: []u8, // "plugin:name"
    full: []u8, // ":plugin:name"

    fn deinit(self: *RegisteredCommand, allocator: std.mem.Allocator) void {
        allocator.free(self.name_z);
        allocator.free(self.usage);
        allocator.free(self.token);
        allocator.free(self.full);
    }
};

pub const RegisteredHelp = struct {
    slug: []u8,
    body: []u8,
    topic: help_mod.HelpTopic,

    fn deinit(self: *RegisteredHelp, allocator: std.mem.Allocator) void {
        allocator.free(self.slug);
        allocator.free(self.body);
    }
};

pub const Plugin = struct {
    registry: *PluginRegistry,
    loaded: loader.LoadedPlugin,
    active: bool = false,
    disabled: bool = false,
    strikes: u8 = 0,
    commands: std.ArrayListUnmanaged(RegisteredCommand) = .{},
    help_topics: std.ArrayListUnmanaged(RegisteredHelp) = .{},

    pub fn deinit(self: *Plugin, allocator: std.mem.Allocator) void {
        if (self.active) {
            self.loaded.deinit();
            self.active = false;
        }
        for (self.commands.items) |*c| c.deinit(allocator);
        self.commands.deinit(allocator);
        for (self.help_topics.items) |*h| h.deinit(allocator);
        self.help_topics.deinit(allocator);
        self.loaded.close(allocator);
    }
};

const WriterState = struct {
    parent: ?*HookExchange = null,
    kind: u8 = 0, // 0 request, 1 response
    buf: std.ArrayListUnmanaged(u8) = .{},
    active: bool = false,
};

pub const HookExchange = struct {
    registry: *PluginRegistry,
    allocator: std.mem.Allocator,
    is_response_hook: bool = false,
    scheme: Scheme = .http,
    host: []const u8 = &.{},
    port: u16 = 80,
    request_raw: []const u8 = &.{},
    response_raw: []const u8 = &.{},
    status: u16 = 0,
    modified_request: ?[]u8 = null,
    modified_response: ?[]u8 = null,
    req_writer: WriterState = .{ .kind = 0 },
    resp_writer: WriterState = .{ .kind = 1 },

    fn deinitWriters(self: *HookExchange) void {
        self.req_writer.buf.deinit(self.allocator);
        self.resp_writer.buf.deinit(self.allocator);
        if (self.modified_request) |m| self.allocator.free(m);
        if (self.modified_response) |m| self.allocator.free(m);
        self.modified_request = null;
        self.modified_response = null;
    }

    fn activeRaw(self: *const HookExchange) []const u8 {
        return if (self.is_response_hook) self.response_raw else self.request_raw;
    }
};

fn headerTerminator(raw: []const u8) struct { body_start: usize } {
    if (std.mem.indexOf(u8, raw, "\r\n\r\n")) |idx| return .{ .body_start = idx + 4 };
    if (std.mem.indexOf(u8, raw, "\n\n")) |idx| return .{ .body_start = idx + 2 };
    return .{ .body_start = raw.len };
}

fn methodFromRequest(raw: []const u8) []const u8 {
    const line_end = std.mem.indexOfAny(u8, raw, "\r\n") orelse raw.len;
    const sp = std.mem.indexOfScalar(u8, raw[0..line_end], ' ') orelse return "";
    return raw[0..sp];
}

fn statusFromResponse(raw: []const u8) u16 {
    const line_end = std.mem.indexOfAny(u8, raw, "\r\n") orelse raw.len;
    const sp = std.mem.indexOfScalar(u8, raw[0..line_end], ' ') orelse return 0;
    const rest = raw[sp + 1 .. line_end];
    if (rest.len < 3) return 0;
    return std.fmt.parseInt(u16, rest[0..3], 10) catch 0;
}

fn findHeaderValue(raw: []const u8, name: []const u8, idx: usize) ?[]const u8 {
    const body_start = headerTerminator(raw).body_start;
    if (raw.len == 0) return null;
    const header_end = if (body_start >= 2) blk: {
        if (std.mem.endsWith(u8, raw[0..body_start], "\r\n\r\n")) break :blk body_start - 4;
        if (std.mem.endsWith(u8, raw[0..body_start], "\n\n")) break :blk body_start - 2;
        break :blk body_start;
    } else raw.len;
    const first_nl = std.mem.indexOfScalar(u8, raw[0..header_end], '\n') orelse return null;
    var i = first_nl + 1;
    var seen: usize = 0;
    while (i < header_end) {
        const next_nl = std.mem.indexOfScalarPos(u8, raw[0..header_end], i, '\n') orelse header_end;
        var line = raw[i..next_nl];
        if (line.len > 0 and line[line.len - 1] == '\r') line = line[0 .. line.len - 1];
        i = if (next_nl < header_end) next_nl + 1 else header_end;
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const h_name = std.mem.trim(u8, line[0..colon], " \t");
        if (std.ascii.eqlIgnoreCase(h_name, name)) {
            if (seen == idx) return std.mem.trim(u8, line[colon + 1 ..], " \t");
            seen += 1;
        }
    }
    return null;
}

fn copyCapped(src: []const u8, out: [*]u8, cap: usize) usize {
    const capped = @min(src.len, api.max_string_bytes);
    const n = @min(capped, cap);
    if (n > 0) @memcpy(out[0..n], src[0..n]);
    return n;
}

// ---------------------------------------------------------------------------
// C ABI callbacks
// ---------------------------------------------------------------------------

fn cbGetMethod(h: api.ExchangeHandle, out: [*]u8, cap: usize) callconv(.C) usize {
    const ex: *HookExchange = @ptrCast(@alignCast(h));
    return copyCapped(methodFromRequest(if (ex.request_raw.len > 0) ex.request_raw else ex.response_raw), out, cap);
}

fn cbGetHost(h: api.ExchangeHandle, out: [*]u8, cap: usize) callconv(.C) usize {
    const ex: *HookExchange = @ptrCast(@alignCast(h));
    return copyCapped(ex.host, out, cap);
}

fn cbGetStatus(h: api.ExchangeHandle) callconv(.C) u16 {
    const ex: *HookExchange = @ptrCast(@alignCast(h));
    return ex.status;
}

fn cbGetHeader(h: api.ExchangeHandle, name: [*:0]const u8, idx: usize, out: [*]u8, cap: usize) callconv(.C) usize {
    const ex: *HookExchange = @ptrCast(@alignCast(h));
    const name_slice = std.mem.sliceTo(name, 0);
    const value = findHeaderValue(ex.activeRaw(), name_slice, idx) orelse return 0;
    return copyCapped(value, out, cap);
}

fn cbGetBody(h: api.ExchangeHandle, out: [*]u8, cap: usize) callconv(.C) usize {
    const ex: *HookExchange = @ptrCast(@alignCast(h));
    const raw = ex.activeRaw();
    const start = headerTerminator(raw).body_start;
    if (start > raw.len) return 0;
    return copyCapped(raw[start..], out, cap);
}

fn cbGetRaw(h: api.ExchangeHandle, kind: u8, out: [*]u8, cap: usize) callconv(.C) usize {
    const ex: *HookExchange = @ptrCast(@alignCast(h));
    const raw = if (kind == 1) ex.response_raw else ex.request_raw;
    return copyCapped(raw, out, cap);
}

fn isValidCommandName(name: []const u8) bool {
    if (name.len == 0 or name.len > api.max_command_name_bytes) return false;
    for (name) |c| {
        if (c <= 0x20 or c >= 0x7f or c == ':' or c == '/' or c == '\\') return false;
    }
    return true;
}

fn cbRegisterCommand(p_handle: api.PluginHandle, name: [*:0]const u8, usage: [*:0]const u8) callconv(.C) bool {
    const plugin: *Plugin = @ptrCast(@alignCast(p_handle));
    const name_slice = std.mem.sliceTo(name, 0);
    const usage_slice = std.mem.sliceTo(usage, 0);
    if (!isValidCommandName(name_slice)) return false;
    const usage_cap = @min(usage_slice.len, api.max_command_usage_bytes);
    for (plugin.commands.items) |c| {
        if (std.mem.eql(u8, c.name_z, name_slice)) return false;
    }
    const name_z = plugin.registry.allocator.dupeZ(u8, name_slice) catch return false;
    errdefer plugin.registry.allocator.free(name_z);
    const usage_copy = plugin.registry.allocator.dupe(u8, usage_slice[0..usage_cap]) catch return false;
    errdefer plugin.registry.allocator.free(usage_copy);
    const token = std.fmt.allocPrint(plugin.registry.allocator, "{s}:{s}", .{ plugin.loaded.name, name_slice }) catch return false;
    errdefer plugin.registry.allocator.free(token);
    const full = std.fmt.allocPrint(plugin.registry.allocator, ":{s}:{s}", .{ plugin.loaded.name, name_slice }) catch return false;
    errdefer plugin.registry.allocator.free(full);
    plugin.commands.append(plugin.registry.allocator, .{
        .plugin = plugin,
        .name_z = name_z,
        .usage = usage_copy,
        .token = token,
        .full = full,
    }) catch return false;
    return true;
}

fn isValidHelpSlug(slug: []const u8) bool {
    if (slug.len == 0 or slug.len > 64) return false;
    for (slug) |c| {
        if (!(c >= 'a' and c <= 'z') and !(c >= '0' and c <= '9') and c != '_' and c != '-') return false;
    }
    return true;
}

fn cbRegisterHelpTopic(p_handle: api.PluginHandle, slug: [*:0]const u8, body: [*]const u8, len: usize) callconv(.C) bool {
    const plugin: *Plugin = @ptrCast(@alignCast(p_handle));
    const slug_slice = std.mem.sliceTo(slug, 0);
    if (!isValidHelpSlug(slug_slice)) return false;
    if (len == 0 or len > api.max_help_body_bytes) return false;
    if (help_mod.findTopic(slug_slice) != null) return false;
    for (plugin.help_topics.items) |h| {
        if (std.mem.eql(u8, h.slug, slug_slice)) return false;
    }
    for (plugin.registry.plugins.items) |other| {
        for (other.help_topics.items) |h| {
            if (std.mem.eql(u8, h.slug, slug_slice)) return false;
        }
    }
    const slug_copy = plugin.registry.allocator.dupe(u8, slug_slice) catch return false;
    errdefer plugin.registry.allocator.free(slug_copy);
    const body_copy = plugin.registry.allocator.dupe(u8, body[0..len]) catch return false;
    errdefer plugin.registry.allocator.free(body_copy);
    const topic = help_mod.HelpTopic{
        .name = slug_copy,
        .aliases = &.{},
        .title = slug_copy,
        .summary = "Plugin help topic",
        .body = body_copy,
    };
    plugin.help_topics.append(plugin.registry.allocator, .{
        .slug = slug_copy,
        .body = body_copy,
        .topic = topic,
    }) catch return false;
    return true;
}

fn cbLog(p_handle: api.PluginHandle, level: u8, msg: [*]const u8, len: usize) callconv(.C) void {
    const plugin: *Plugin = @ptrCast(@alignCast(p_handle));
    const capped = @min(len, api.max_string_bytes);
    const slice = msg[0..capped];
    switch (level) {
        0 => std.log.debug("plugin {s}: {s}", .{ plugin.loaded.name, slice }),
        1 => std.log.info("plugin {s}: {s}", .{ plugin.loaded.name, slice }),
        2 => std.log.warn("plugin {s}: {s}", .{ plugin.loaded.name, slice }),
        else => std.log.err("plugin {s}: {s}", .{ plugin.loaded.name, slice }),
    }
}

fn cbBeginReplace(h: api.ExchangeHandle, kind: u8) callconv(.C) ?api.WriterHandle {
    const ex: *HookExchange = @ptrCast(@alignCast(h));
    const writer = if (kind == 1) &ex.resp_writer else &ex.req_writer;
    writer.parent = ex;
    writer.kind = kind;
    writer.buf.clearRetainingCapacity();
    writer.active = true;
    return @ptrCast(writer);
}

fn cbWriterAppend(w_handle: api.WriterHandle, data: [*]const u8, len: usize) callconv(.C) bool {
    const writer: *WriterState = @ptrCast(@alignCast(w_handle));
    if (!writer.active or writer.parent == null) return false;
    const ex = writer.parent.?;
    if (len > api.max_modify_bytes or writer.buf.items.len + len > api.max_modify_bytes) return false;
    if (len > 0) writer.buf.appendSlice(ex.allocator, data[0..len]) catch return false;
    return true;
}

fn cbWriterCommit(w_handle: api.WriterHandle) callconv(.C) bool {
    const writer: *WriterState = @ptrCast(@alignCast(w_handle));
    if (!writer.active or writer.parent == null) return false;
    const ex = writer.parent.?;
    const raw = writer.buf.items;

    if (writer.kind == 1) {
        var parser = response_parser.ResponseParser.init();
        const maybe_resp = parser.parse(raw) catch {
            std.log.warn("plugin response modification rejected by response parser", .{});
            writer.active = false;
            return false;
        };
        if (maybe_resp == null) {
            std.log.warn("plugin response modification incomplete; rejected", .{});
            writer.active = false;
            return false;
        }
        const copy = ex.allocator.dupe(u8, raw) catch {
            writer.active = false;
            return false;
        };
        if (ex.modified_response) |old| ex.allocator.free(old);
        ex.modified_response = copy;
        writer.active = false;
        return true;
    }

    const source = request_serializer.SourceTarget{
        .scheme = ex.scheme,
        .host = ex.host,
        .port = ex.port,
    };
    const prep_res = request_serializer.prepareRequest(ex.allocator, raw, source);
    switch (prep_res) {
        .ok => |prep_val| {
            var prep = prep_val;
            defer prep.deinit();
            const copy = ex.allocator.dupe(u8, prep.wire) catch {
                writer.active = false;
                return false;
            };
            if (ex.modified_request) |old| ex.allocator.free(old);
            ex.modified_request = copy;
            writer.active = false;
            return true;
        },
        .err => {
            std.log.warn("plugin request modification rejected by request serializer", .{});
            ex.registry.setEvent("invalid request modification rejected", .{});
            writer.active = false;
            return false;
        },
    }
}

fn cbWriterCancel(w_handle: api.WriterHandle) callconv(.C) void {
    const writer: *WriterState = @ptrCast(@alignCast(w_handle));
    writer.active = false;
    writer.buf.clearRetainingCapacity();
}

fn cbAlloc(p_handle: api.PluginHandle, len: usize) callconv(.C) ?[*]u8 {
    _ = p_handle;
    if (len == 0 or len > api.max_modify_bytes) return null;
    const slice = std.heap.c_allocator.alloc(u8, len) catch return null;
    return slice.ptr;
}

fn cbFree(p_handle: api.PluginHandle, ptr: [*]u8, len: usize) callconv(.C) void {
    _ = p_handle;
    if (len == 0) return;
    std.heap.c_allocator.free(ptr[0..len]);
}

const CHARON_API = api.CharonApi{
    .abi_version = api.ABI_VERSION,
    .get_method = cbGetMethod,
    .get_host = cbGetHost,
    .get_status = cbGetStatus,
    .get_header = cbGetHeader,
    .get_body = cbGetBody,
    .get_raw = cbGetRaw,
    .register_command = cbRegisterCommand,
    .register_help_topic = cbRegisterHelpTopic,
    .log = cbLog,
    .begin_replace = cbBeginReplace,
    .writer_append = cbWriterAppend,
    .writer_commit = cbWriterCommit,
    .writer_cancel = cbWriterCancel,
    .alloc = cbAlloc,
    .free = cbFree,
};

pub const PluginSuggestion = struct {
    command: []const u8,
    description: []const u8,
};

pub const PluginRegistry = struct {
    allocator: std.mem.Allocator,
    enabled: bool = false,
    hook_timeout_ms: u32 = HOOK_TIMEOUT_DEFAULT_MS,
    plugins: std.ArrayListUnmanaged(*Plugin) = .{},
    stats: PluginStats = .{},

    last_event_buf: [160]u8 = undefined,
    last_event_len: usize = 0,

    pub fn init(allocator: std.mem.Allocator) PluginRegistry {
        return .{ .allocator = allocator };
    }

    pub fn lastEvent(self: *const PluginRegistry) []const u8 {
        return self.last_event_buf[0..self.last_event_len];
    }

    pub fn setEvent(self: *PluginRegistry, comptime fmt: []const u8, args: anytype) void {
        const msg = std.fmt.bufPrint(&self.last_event_buf, fmt, args) catch {
            const fallback = "plugin event";
            @memcpy(self.last_event_buf[0..fallback.len], fallback);
            self.last_event_len = fallback.len;
            return;
        };
        self.last_event_len = msg.len;
    }

    pub fn deinit(self: *PluginRegistry) void {
        self.clearPlugins();
        self.plugins.deinit(self.allocator);
        self.plugins = .{};
        self.stats = .{};
    }

    fn clearPlugins(self: *PluginRegistry) void {
        for (self.plugins.items) |p| {
            p.deinit(self.allocator);
            self.allocator.destroy(p);
        }
        self.plugins.clearRetainingCapacity();
        self.stats.loaded = 0;
        self.last_event_len = 0;
    }

    /// Loads plugins from the deterministic discovery list. Disabled config
    /// simply clears any previously loaded plugins. Failures are warnings and
    /// never fatal.
    pub fn loadFromConfig(self: *PluginRegistry, cfg: @import("../config/model.zig").PluginsConfig, config_dir: ?[]const u8) void {
        self.clearPlugins();
        self.enabled = cfg.enabled;
        self.hook_timeout_ms = if (cfg.hook_timeout_ms == 0) HOOK_TIMEOUT_DEFAULT_MS else cfg.hook_timeout_ms;
        if (!self.enabled) return;

        const paths = loader.discoverPaths(self.allocator, config_dir, cfg.paths) catch |err| {
            std.log.warn("plugin discovery failed: {s}", .{@errorName(err)});
            return;
        };
        defer {
            for (paths) |p| self.allocator.free(p);
            self.allocator.free(paths);
        }

        for (paths) |path| {
            if (self.plugins.items.len >= MAX_PLUGINS) {
                std.log.warn("plugin limit ({d}) reached; skipping {s}", .{ MAX_PLUGINS, path });
                break;
            }
            var loaded = loader.open(self.allocator, path) catch |err| {
                switch (err) {
                    error.AbiMismatch => std.log.warn("plugin {s}: ABI version mismatch (expected {d}); skipping", .{ path, api.ABI_VERSION }),
                    error.InvalidPlugin => std.log.warn("plugin {s}: missing required symbols; skipping", .{path}),
                    else => std.log.warn("plugin {s}: load failed ({s}); skipping", .{ path, @errorName(err) }),
                }
                continue;
            };
            const plugin = self.allocator.create(Plugin) catch {
                loaded.close(self.allocator);
                break;
            };
            plugin.* = .{ .registry = self, .loaded = loaded };
            if (!plugin.loaded.init(&CHARON_API, @ptrCast(plugin))) {
                std.log.warn("plugin {s}: init returned false; skipping", .{plugin.loaded.name});
                plugin.deinit(self.allocator);
                self.allocator.destroy(plugin);
                continue;
            }
            plugin.active = true;
            self.plugins.append(self.allocator, plugin) catch {
                plugin.deinit(self.allocator);
                self.allocator.destroy(plugin);
                break;
            };
            std.log.info("plugin loaded: {s}", .{plugin.loaded.name});
        }
        self.stats.loaded = self.plugins.items.len;
    }

    /// Transactional reload: loads the new set into a candidate registry and
    /// swaps only on success, then tears down the old plugins.
    pub fn reload(self: *PluginRegistry, cfg: @import("../config/model.zig").PluginsConfig, config_dir: ?[]const u8) void {
        var candidate = PluginRegistry.init(self.allocator);
        candidate.loadFromConfig(cfg, config_dir);
        const old = self.*;
        self.* = candidate;
        // Plugins hold a back-pointer to the registry; re-target it after the
        // candidate struct is moved into `self`.
        for (self.plugins.items) |p| p.registry = self;
        var old_mut = old;
        old_mut.deinit();
    }

    fn noteDeadlineStrike(self: *PluginRegistry, p: *Plugin, elapsed_ms: i128) void {
        self.stats.timeouts += 1;
        std.log.warn("plugin {s} exceeded hook deadline ({d} ms > {d} ms); treating as pass", .{ p.loaded.name, elapsed_ms, self.hook_timeout_ms });
        p.strikes +|= 1;
        if (p.strikes >= 3 and !p.disabled) {
            p.disabled = true;
            self.stats.disabled += 1;
            self.setEvent("{s}: disabled after 3 deadline strikes", .{p.loaded.name});
            std.log.warn("plugin {s} disabled after 3 hook deadline strikes", .{p.loaded.name});
        }
    }

    fn expireWriters(hook: *HookExchange) void {
        hook.req_writer.active = false;
        hook.resp_writer.active = false;
    }

    pub fn runRequestHook(
        self: *PluginRegistry,
        allocator: std.mem.Allocator,
        host: []const u8,
        scheme: Scheme,
        port: u16,
        raw_request: []const u8,
    ) HookOutcome {
        if (!self.enabled or self.plugins.items.len == 0) return .{};
        var hook = HookExchange{
            .registry = self,
            .allocator = allocator,
            .is_response_hook = false,
            .scheme = scheme,
            .host = host,
            .port = port,
            .request_raw = raw_request,
        };
        defer hook.deinitWriters();

        var current_raw = raw_request;
        var modified: ?[]u8 = null;
        var result_action: HookAction = .pass;
        var result_plugin: ?[]const u8 = null;

        for (self.plugins.items) |p| {
            if (p.disabled or !p.active) continue;
            hook.request_raw = current_raw;
            hook.modified_request = null;
            expireWriters(&hook);
            const start = std.time.nanoTimestamp();
            const raw_res = @intFromEnum(p.loaded.on_request(@ptrCast(&hook)));
            const elapsed_ms = @divTrunc(std.time.nanoTimestamp() - start, std.time.ns_per_ms);
            self.stats.hooks_run += 1;

            if (elapsed_ms > @as(i128, self.hook_timeout_ms)) {
                if (hook.modified_request) |m| {
                    allocator.free(m);
                    hook.modified_request = null;
                }
                self.noteDeadlineStrike(p, elapsed_ms);
                continue;
            }
            if (raw_res > 2) continue;
            switch (raw_res) {
                0 => {
                    if (hook.modified_request) |m| {
                        allocator.free(m);
                        hook.modified_request = null;
                    }
                },
                1 => {
                    if (hook.modified_request) |m| {
                        if (modified) |old| allocator.free(old);
                        modified = m;
                        hook.modified_request = null;
                        current_raw = m;
                        result_plugin = p.loaded.name;
                        self.stats.modifications += 1;
                    } else {
                        std.log.warn("plugin {s} returned Modify without a committed replacement; passing original", .{p.loaded.name});
                        self.setEvent("{s}: invalid modification ignored", .{p.loaded.name});
                    }
                },
                2 => {
                    if (hook.modified_request) |m| {
                        allocator.free(m);
                        hook.modified_request = null;
                    }
                    if (modified) |old| allocator.free(old);
                    self.stats.drops += 1;
                    result_action = .drop;
                    result_plugin = p.loaded.name;
                    self.setEvent("{s}: dropped request", .{p.loaded.name});
                    std.log.warn("plugin {s} dropped request", .{p.loaded.name});
                    break;
                },
                else => {},
            }
        }
        if (result_action != .drop and modified != null) {
            result_action = .modify;
        }
        if (result_action == .drop) {
            return .{ .action = .drop, .plugin_name = result_plugin };
        }
        return .{ .action = result_action, .modified = modified, .plugin_name = result_plugin };
    }

    pub fn runResponseHook(
        self: *PluginRegistry,
        allocator: std.mem.Allocator,
        host: []const u8,
        scheme: Scheme,
        port: u16,
        raw_request: []const u8,
        raw_response: []const u8,
        status: u16,
    ) HookOutcome {
        if (!self.enabled or self.plugins.items.len == 0) return .{};
        var hook = HookExchange{
            .registry = self,
            .allocator = allocator,
            .is_response_hook = true,
            .scheme = scheme,
            .host = host,
            .port = port,
            .request_raw = raw_request,
            .response_raw = raw_response,
            .status = status,
        };
        defer hook.deinitWriters();

        var current_raw = raw_response;
        var modified: ?[]u8 = null;
        var result_action: HookAction = .pass;
        var result_plugin: ?[]const u8 = null;

        for (self.plugins.items) |p| {
            if (p.disabled or !p.active) continue;
            hook.response_raw = current_raw;
            hook.status = statusFromResponse(current_raw);
            if (hook.status == 0) hook.status = status;
            hook.modified_response = null;
            expireWriters(&hook);
            const start = std.time.nanoTimestamp();
            const raw_res = @intFromEnum(p.loaded.on_response(@ptrCast(&hook)));
            const elapsed_ms = @divTrunc(std.time.nanoTimestamp() - start, std.time.ns_per_ms);
            self.stats.hooks_run += 1;

            if (elapsed_ms > @as(i128, self.hook_timeout_ms)) {
                if (hook.modified_response) |m| {
                    allocator.free(m);
                    hook.modified_response = null;
                }
                self.noteDeadlineStrike(p, elapsed_ms);
                continue;
            }
            if (raw_res > 2) continue;
            switch (raw_res) {
                0 => {
                    if (hook.modified_response) |m| {
                        allocator.free(m);
                        hook.modified_response = null;
                    }
                },
                1 => {
                    if (hook.modified_response) |m| {
                        if (modified) |old| allocator.free(old);
                        modified = m;
                        hook.modified_response = null;
                        current_raw = m;
                        result_plugin = p.loaded.name;
                        self.stats.modifications += 1;
                    } else {
                        std.log.warn("plugin {s} returned Modify without a committed replacement; passing original", .{p.loaded.name});
                        self.setEvent("{s}: invalid modification ignored", .{p.loaded.name});
                    }
                },
                2 => {
                    if (hook.modified_response) |m| {
                        allocator.free(m);
                        hook.modified_response = null;
                    }
                    if (modified) |old| allocator.free(old);
                    self.stats.drops += 1;
                    result_action = .drop;
                    result_plugin = p.loaded.name;
                    self.setEvent("{s}: dropped response", .{p.loaded.name});
                    std.log.warn("plugin {s} dropped response", .{p.loaded.name});
                    break;
                },
                else => {},
            }
        }
        if (result_action != .drop and modified != null) result_action = .modify;
        if (result_action == .drop) {
            return .{ .action = .drop, .plugin_name = result_plugin };
        }
        return .{ .action = result_action, .modified = modified, .plugin_name = result_plugin };
    }

    pub fn findCommand(self: *const PluginRegistry, token_input: []const u8) ?*RegisteredCommand {
        const token = if (token_input.len > 0 and token_input[0] == ':') token_input[1..] else token_input;
        for (self.plugins.items) |p| {
            if (p.disabled) continue;
            for (p.commands.items) |*c| {
                if (std.mem.eql(u8, c.token, token)) return c;
            }
        }
        return null;
    }

    pub fn executeCommand(self: *const PluginRegistry, token: []const u8, args: []const u8, out: []u8) ?[]const u8 {
        const cmd = self.findCommand(token) orelse return null;
        const plugin = cmd.plugin;
        if (plugin.loaded.on_command) |on_cmd| {
            var args_buf: [api.max_string_bytes]u8 = undefined;
            const n = @min(args.len, args_buf.len);
            @memcpy(args_buf[0..n], args[0..n]);
            args_buf[n] = 0;
            const written = on_cmd(cmd.name_z.ptr, @ptrCast(&args_buf), out.ptr, out.len);
            const clamped = @min(written, out.len);
            return out[0..clamped];
        }
        const msg = "Plugin command has no handler";
        const n = @min(msg.len, out.len);
        @memcpy(out[0..n], msg[0..n]);
        return out[0..n];
    }

    pub fn appendSuggestions(self: *const PluginRegistry, query_input: []const u8, out: []PluginSuggestion) usize {
        if (!self.enabled) return 0;
        const query = if (query_input.len > 0 and query_input[0] == ':') query_input[1..] else query_input;
        var count: usize = 0;
        for (self.plugins.items) |p| {
            if (p.disabled) continue;
            for (p.commands.items) |c| {
                if (count >= out.len) return count;
                if (query.len > 0 and !std.ascii.startsWithIgnoreCase(c.token, query)) continue;
                out[count] = .{ .command = c.full, .description = c.usage };
                count += 1;
            }
        }
        return count;
    }

    pub fn findHelpTopic(self: *const PluginRegistry, query: []const u8) ?*const help_mod.HelpTopic {
        // Accept both bare slugs and "plugin:slug" namespaced lookups.
        var want_plugin: ?[]const u8 = null;
        var want_slug = query;
        if (std.mem.indexOfScalar(u8, query, ':')) |colon| {
            want_plugin = query[0..colon];
            want_slug = query[colon + 1 ..];
        }
        for (self.plugins.items) |p| {
            if (p.disabled) continue;
            if (want_plugin) |wp| {
                if (!std.ascii.eqlIgnoreCase(p.loaded.name, wp)) continue;
            }
            for (p.help_topics.items) |*h| {
                if (std.ascii.eqlIgnoreCase(h.slug, want_slug)) return &h.topic;
            }
        }
        return null;
    }
};
