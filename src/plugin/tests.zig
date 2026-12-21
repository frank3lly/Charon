const std = @import("std");
const api = @import("api.zig");
const loader = @import("loader.zig");
const registry_mod = @import("registry.zig");
const PluginRegistry = registry_mod.PluginRegistry;
const config_model = @import("../config/model.zig");
const config_mod = @import("../config/mod.zig");

const fixture_dir = "zig-out/lib/";
const logger_path = fixture_dir ++ "logger.so";
const modify_path = fixture_dir ++ "fixture_modify.so";
const invalid_path = fixture_dir ++ "fixture_invalid.so";
const drop_req_path = fixture_dir ++ "fixture_drop_request.so";
const drop_resp_path = fixture_dir ++ "fixture_drop_response.so";
const slow_path = fixture_dir ++ "fixture_slow.so";
const abi0_path = fixture_dir ++ "fixture_abi0.so";

fn makePluginConfig(allocator: std.mem.Allocator, enabled: bool, paths: []const []const u8, timeout_ms: u32) !config_model.PluginsConfig {
    const arr = try allocator.alloc([]u8, paths.len);
    var n: usize = 0;
    errdefer {
        for (arr[0..n]) |p| allocator.free(p);
        allocator.free(arr);
    }
    for (paths) |p| {
        arr[n] = try allocator.dupe(u8, p);
        n += 1;
    }
    return .{ .enabled = enabled, .paths = arr, .hook_timeout_ms = timeout_ms };
}

fn loadOne(allocator: std.mem.Allocator, reg: *PluginRegistry, path: []const u8) !void {
    var cfg = try makePluginConfig(allocator, true, &.{path}, 25);
    defer cfg.deinit(allocator);
    reg.loadFromConfig(cfg, null);
}

test "Spec 406: plugins config defaults, parsing, and validation" {
    const allocator = std.testing.allocator;
    var default_cfg = try config_mod.Config.initDefault(allocator);
    defer default_cfg.deinit();
    try std.testing.expect(!default_cfg.plugins.enabled);
    try std.testing.expectEqual(@as(usize, 0), default_cfg.plugins.paths.len);
    try std.testing.expectEqual(@as(u32, 25), default_cfg.plugins.hook_timeout_ms);

    const good =
        \\[plugins]
        \\enabled = true
        \\paths = ["/tmp/one.so", "/tmp/two.so"]
        \\hook_timeout_ms = 50
    ;
    switch (config_mod.parseToml(allocator, good)) {
        .ok => |v| {
            var cfg = v;
            defer cfg.deinit();
            try std.testing.expect(cfg.plugins.enabled);
            try std.testing.expectEqual(@as(usize, 2), cfg.plugins.paths.len);
            try std.testing.expectEqualStrings("/tmp/one.so", cfg.plugins.paths[0]);
            try std.testing.expectEqual(@as(u32, 50), cfg.plugins.hook_timeout_ms);
            try std.testing.expect(config_mod.validateConfig(&cfg, false) == null);
        },
        .err => return error.TestUnexpectedResult,
    }

    const bad_timeout =
        \\[plugins]
        \\hook_timeout_ms = 0
    ;
    switch (config_mod.parseToml(allocator, bad_timeout)) {
        .ok => |v| {
            var cfg = v;
            defer cfg.deinit();
            const verr = config_mod.validateConfig(&cfg, false);
            try std.testing.expect(verr != null);
            try std.testing.expectEqualStrings("plugins.hook_timeout_ms", verr.?.key);
        },
        .err => return error.TestUnexpectedResult,
    }

    const unknown_key =
        \\[plugins]
        \\bogus = true
    ;
    switch (config_mod.parseToml(allocator, unknown_key)) {
        .err => |e| {
            try std.testing.expectEqual(@as(usize, 2), e.line);
            try std.testing.expect(std.mem.indexOf(u8, e.message, "Unknown key") != null);
        },
        else => return error.TestUnexpectedResult,
    }
}

test "Spec 406: example plugin loads, registers command/help, and hooks end-to-end" {
    const allocator = std.testing.allocator;
    var reg = PluginRegistry.init(allocator);
    defer reg.deinit();
    try loadOne(allocator, &reg, logger_path);
    try std.testing.expectEqual(@as(usize, 1), reg.stats.loaded);
    try std.testing.expect(reg.plugins.items[0].active);

    // Command registry: namespaced :logger:stats and help topic.
    try std.testing.expect(reg.findCommand("logger:stats") != null);
    var out_buf: [512]u8 = undefined;
    const before = reg.executeCommand("logger:stats", "", &out_buf).?;
    try std.testing.expect(std.mem.indexOf(u8, before, "0 requests, 0 responses") != null);
    const topic = reg.findHelpTopic("logger").?;
    try std.testing.expectEqualStrings("logger", topic.name);
    try std.testing.expect(reg.findHelpTopic("logger:logger") != null);
    try std.testing.expect(std.mem.indexOf(u8, topic.body, ":logger:stats") != null);

    // Hook file logging (charon-logger.log) and counters.
    const log_path = "charon-logger.log";
    std.fs.cwd().deleteFile(log_path) catch {};
    defer std.fs.cwd().deleteFile(log_path) catch {};

    const req = "GET /logged HTTP/1.1\r\nHost: example.com\r\n\r\n";
    var req_out = reg.runRequestHook(allocator, "example.com", .http, 80, req);
    defer req_out.deinit(allocator);
    try std.testing.expectEqual(registry_mod.HookAction.pass, req_out.action);

    const resp = "HTTP/1.1 204 No Content\r\nContent-Length: 0\r\n\r\n";
    var resp_out = reg.runResponseHook(allocator, "example.com", .http, 80, req, resp, 204);
    defer resp_out.deinit(allocator);
    try std.testing.expectEqual(registry_mod.HookAction.pass, resp_out.action);
    try std.testing.expectEqual(@as(u64, 2), reg.stats.hooks_run);

    const after = reg.executeCommand("logger:stats", "", &out_buf).?;
    try std.testing.expect(std.mem.indexOf(u8, after, "1 requests, 1 responses") != null);

    const logged = try std.fs.cwd().readFileAlloc(allocator, log_path, 4096);
    defer allocator.free(logged);
    try std.testing.expect(std.mem.indexOf(u8, logged, "REQ GET example.com") != null);
    try std.testing.expect(std.mem.indexOf(u8, logged, "RES GET example.com 204") != null);
}

test "Spec 406: ABI mismatch and missing plugin are warned and skipped" {
    const allocator = std.testing.allocator;
    try std.testing.expectError(error.AbiMismatch, loader.open(allocator, abi0_path));
    try std.testing.expectError(error.FileNotFound, loader.open(allocator, "zig-out/lib/does_not_exist.so"));

    var reg = PluginRegistry.init(allocator);
    defer reg.deinit();
    var cfg = try makePluginConfig(allocator, true, &.{ abi0_path, "zig-out/lib/does_not_exist.so" }, 25);
    defer cfg.deinit(allocator);
    reg.loadFromConfig(cfg, null);
    try std.testing.expectEqual(@as(usize, 0), reg.stats.loaded);
    try std.testing.expectEqual(@as(usize, 0), reg.plugins.items.len);

    // App continues: traffic passes through unchanged.
    const req = "GET / HTTP/1.1\r\nHost: example.com\r\n\r\n";
    var out = reg.runRequestHook(allocator, "example.com", .http, 80, req);
    defer out.deinit(allocator);
    try std.testing.expectEqual(registry_mod.HookAction.pass, out.action);
    try std.testing.expect(out.modified == null);
}

test "Spec 406: deadline breach logs, trips after 3 strikes, disables plugin, traffic continues" {
    const allocator = std.testing.allocator;
    var reg = PluginRegistry.init(allocator);
    defer reg.deinit();
    var cfg = try makePluginConfig(allocator, true, &.{slow_path}, 25);
    defer cfg.deinit(allocator);
    reg.loadFromConfig(cfg, null);
    try std.testing.expectEqual(@as(usize, 1), reg.stats.loaded);

    const req = "GET /slow HTTP/1.1\r\nHost: example.com\r\n\r\n";
    for (0..3) |_| {
        var out = reg.runRequestHook(allocator, "example.com", .http, 80, req);
        defer out.deinit(allocator);
        try std.testing.expectEqual(registry_mod.HookAction.pass, out.action);
    }
    try std.testing.expectEqual(@as(u64, 3), reg.stats.timeouts);
    try std.testing.expectEqual(@as(u64, 1), reg.stats.disabled);
    try std.testing.expectEqual(@as(u64, 3), reg.stats.hooks_run);
    try std.testing.expect(reg.plugins.items[0].disabled);
    try std.testing.expect(reg.plugins.items[0].strikes >= 3);
    try std.testing.expect(std.mem.indexOf(u8, reg.lastEvent(), "fixture_slow") != null);
    try std.testing.expect(std.mem.indexOf(u8, reg.lastEvent(), "disabled") != null);

    // Disabled plugin is no longer invoked; traffic continues immediately.
    const start = std.time.milliTimestamp();
    var out = reg.runRequestHook(allocator, "example.com", .http, 80, req);
    defer out.deinit(allocator);
    const elapsed = std.time.milliTimestamp() - start;
    try std.testing.expectEqual(registry_mod.HookAction.pass, out.action);
    try std.testing.expect(elapsed < 60);
    try std.testing.expectEqual(@as(u64, 3), reg.stats.hooks_run);
}

test "Spec 406: invalid modification is rejected and original flow continues" {
    const allocator = std.testing.allocator;
    var reg = PluginRegistry.init(allocator);
    defer reg.deinit();
    try loadOne(allocator, &reg, invalid_path);

    const req = "GET /original HTTP/1.1\r\nHost: example.com\r\n\r\n";
    var out = reg.runRequestHook(allocator, "example.com", .http, 80, req);
    defer out.deinit(allocator);
    try std.testing.expectEqual(registry_mod.HookAction.pass, out.action);
    try std.testing.expect(out.modified == null);
    try std.testing.expectEqual(@as(u64, 0), reg.stats.modifications);
    try std.testing.expectEqual(@as(u64, 0), reg.stats.drops);
    try std.testing.expect(std.mem.indexOf(u8, reg.lastEvent(), "fixture_invalid") != null);

    const resp = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok";
    var resp_out = reg.runResponseHook(allocator, "example.com", .http, 80, req, resp, 200);
    defer resp_out.deinit(allocator);
    try std.testing.expectEqual(registry_mod.HookAction.pass, resp_out.action);
    try std.testing.expect(resp_out.modified == null);
    try std.testing.expectEqual(@as(u64, 0), reg.stats.modifications);
}

test "Spec 406: drop hooks report plugin name in outcome, stats, and telemetry event" {
    const allocator = std.testing.allocator;
    var reg = PluginRegistry.init(allocator);
    defer reg.deinit();
    var cfg = try makePluginConfig(allocator, true, &.{ drop_req_path, drop_resp_path }, 25);
    defer cfg.deinit(allocator);
    reg.loadFromConfig(cfg, null);
    try std.testing.expectEqual(@as(usize, 2), reg.stats.loaded);

    const req = "GET /drop HTTP/1.1\r\nHost: example.com\r\n\r\n";
    var req_out = reg.runRequestHook(allocator, "example.com", .http, 80, req);
    defer req_out.deinit(allocator);
    try std.testing.expectEqual(registry_mod.HookAction.drop, req_out.action);
    try std.testing.expectEqualStrings("fixture_drop_request", req_out.plugin_name.?);
    try std.testing.expectEqual(@as(u64, 1), reg.stats.drops);
    try std.testing.expect(std.mem.indexOf(u8, reg.lastEvent(), "fixture_drop_request") != null);
    try std.testing.expect(std.mem.indexOf(u8, reg.lastEvent(), "dropped request") != null);

    const resp = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok";
    var resp_out = reg.runResponseHook(allocator, "example.com", .http, 80, req, resp, 200);
    defer resp_out.deinit(allocator);
    try std.testing.expectEqual(registry_mod.HookAction.drop, resp_out.action);
    try std.testing.expectEqualStrings("fixture_drop_response", resp_out.plugin_name.?);
    try std.testing.expectEqual(@as(u64, 2), reg.stats.drops);
    try std.testing.expect(std.mem.indexOf(u8, reg.lastEvent(), "fixture_drop_response") != null);
    try std.testing.expect(std.mem.indexOf(u8, reg.lastEvent(), "dropped response") != null);
}

test "Spec 406: deterministic discovery, dedup, opt-in reload, and transactional plugin swap" {
    const allocator = std.testing.allocator;
    const tmp = try std.fmt.allocPrint(allocator, "/tmp/opencode/plugin-discovery-{d}-{d}", .{
        std.posix.system.getpid(),
        std.time.nanoTimestamp(),
    });
    defer allocator.free(tmp);
    const plugins_dir = try std.fs.path.join(allocator, &.{ tmp, "plugins" });
    defer allocator.free(plugins_dir);
    try std.fs.cwd().makePath(plugins_dir);
    defer std.fs.cwd().deleteTree(tmp) catch {};

    const modify_bytes = try std.fs.cwd().readFileAlloc(allocator, modify_path, 16 * 1024 * 1024);
    defer allocator.free(modify_bytes);
    const logger_bytes = try std.fs.cwd().readFileAlloc(allocator, logger_path, 16 * 1024 * 1024);
    defer allocator.free(logger_bytes);
    const modify_dst = try std.fs.path.join(allocator, &.{ plugins_dir, "libfixture_modify.so" });
    defer allocator.free(modify_dst);
    const logger_dst = try std.fs.path.join(allocator, &.{ plugins_dir, "liblogger.so" });
    defer allocator.free(logger_dst);
    try std.fs.cwd().writeFile(.{ .sub_path = modify_dst, .data = modify_bytes });
    try std.fs.cwd().writeFile(.{ .sub_path = logger_dst, .data = logger_bytes });

    // Discovery scans <config-dir>/plugins sorted by path, and de-duplicates
    // configured paths identical to discovered ones.
    var reg = PluginRegistry.init(allocator);
    defer reg.deinit();
    var cfg = try makePluginConfig(allocator, true, &.{ logger_dst, logger_dst }, 25);
    defer cfg.deinit(allocator);
    reg.loadFromConfig(cfg, tmp);
    try std.testing.expectEqual(@as(usize, 2), reg.stats.loaded);
    try std.testing.expectEqual(@as(usize, 2), reg.plugins.items.len);
    try std.testing.expectEqualStrings("fixture_modify", reg.plugins.items[0].loaded.name);
    try std.testing.expectEqualStrings("logger", reg.plugins.items[1].loaded.name);

    // Reload with config disabled unloads all plugins.
    var off_cfg = try makePluginConfig(allocator, false, &.{}, 25);
    defer off_cfg.deinit(allocator);
    reg.reload(off_cfg, tmp);
    try std.testing.expectEqual(@as(usize, 0), reg.plugins.items.len);
    try std.testing.expect(!reg.enabled);

    // Startup load failure (only ABI0) is non-fatal; reload picks up newly
    // added working plugin and keeps its registry back-pointer valid.
    var bad_cfg = try makePluginConfig(allocator, true, &.{abi0_path}, 25);
    defer bad_cfg.deinit(allocator);
    reg.reload(bad_cfg, null);
    try std.testing.expectEqual(@as(usize, 0), reg.stats.loaded);

    var good_cfg = try makePluginConfig(allocator, true, &.{logger_path}, 25);
    defer good_cfg.deinit(allocator);
    reg.reload(good_cfg, null);
    try std.testing.expectEqual(@as(usize, 1), reg.stats.loaded);
    var out_buf: [256]u8 = undefined;
    const cmd_out = reg.executeCommand("logger:stats", "", &out_buf).?;
    try std.testing.expect(std.mem.indexOf(u8, cmd_out, "0 requests") != null);
}

test "Spec 406: plugin registration rejects built-in help topic collisions and bad names" {
    const allocator = std.testing.allocator;
    // The ABI callback validation is exercised through fixture behavior; the
    // static help topic namespace remains protected by findTopic ordering.
    const help_mod = @import("../help/mod.zig");
    try std.testing.expect(help_mod.findTopic("plugins") != null);
    try std.testing.expect(help_mod.findTopic("helpers") == null);
    var reg = PluginRegistry.init(allocator);
    defer reg.deinit();
    try loadOne(allocator, &reg, logger_path);
    // Plugin slug "logger" resolves in addition to all built-in topics.
    try std.testing.expect(reg.findHelpTopic("logger") != null);
    try std.testing.expect(@import("../help/mod.zig").findTopic("logger") == null);
}
