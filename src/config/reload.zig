const std = @import("std");
const model = @import("model.zig");
const Config = model.Config;
const load = @import("load.zig");
const toml = @import("toml.zig");
const validate = @import("validate.zig");

pub var sighup_flag = std.atomic.Value(bool).init(false);

pub fn handleSighup(_: c_int) callconv(.C) void {
    sighup_flag.store(true, .release);
}

pub fn installSignalHandler() void {
    if (comptime @import("../platform.zig").is_windows) {
        // Windows has no SIGHUP; reload is triggered via requestReload or
        // console control events handled by shutdown.zig.
        return;
    }
    const act = std.posix.Sigaction{
        .handler = .{ .handler = handleSighup },
        .mask = std.posix.empty_sigset,
        .flags = 0,
    };
    std.posix.sigaction(std.posix.SIG.HUP, &act, null);
}

pub fn requestReload() void {
    sighup_flag.store(true, .release);
}

pub const ReloadContext = struct {
    current_session_count: usize = 0,
    current_held_intercept_count: usize = 0,
    current_repeater_tabs_count: usize = 0,
    max_history_in_any_tab: usize = 0,
    current_connections: usize = 0,
    current_ca_cert_path: []const u8 = "",
    current_ca_key_path: []const u8 = "",
    current_host: []const u8 = "",
    current_port: u16 = 0,
};

pub const ReloadCandidate = struct {
    config: Config,
    needs_listener_rebind: bool,

    pub fn deinit(self: *ReloadCandidate) void {
        self.config.deinit();
    }
};

pub const ReloadResult = union(enum) {
    ok: ReloadCandidate,
    err: []const u8,
};

pub fn prepareReload(
    allocator: std.mem.Allocator,
    resolved_path: ?[]const u8,
    cli_flags: load.CliFlags,
    ctx: ReloadContext,
) ReloadResult {
    var candidate = Config.initDefault(allocator) catch {
        return .{ .err = "Out of memory" };
    };
    errdefer candidate.deinit();

    // 1. Read config file if present
    if (resolved_path) |path| {
        const pstate = @import("../platform.zig").classifyPath(path);
        switch (pstate) {
            .missing => {},
            .access_denied, .other => return .{ .err = "Cannot access config file" },
            .symlink => return .{ .err = "Config file must not be a symlink" },
            .file => {
            var file = std.fs.cwd().openFile(path, .{}) catch {
                candidate.deinit();
                return .{ .err = "Failed to open config file for reload" };
            };
            defer file.close();

            const file_size = file.getEndPos() catch {
                candidate.deinit();
                return .{ .err = "Failed to read config file size" };
            };
            if (file_size > 10 * 1024 * 1024) {
                candidate.deinit();
                return .{ .err = "Config file too large" };
            }

            const content = allocator.alloc(u8, file_size) catch {
                candidate.deinit();
                return .{ .err = "Out of memory" };
            };
            defer allocator.free(content);
            const bytes_read = file.readAll(content) catch {
                candidate.deinit();
                return .{ .err = "Failed to read config file" };
            };

            const parsed = toml.parseToml(allocator, content[0..bytes_read]);
            switch (parsed) {
                .ok => |c| {
                    candidate.deinit();
                    candidate = c;
                },
                .err => |e| {
                    candidate.deinit();
                    const msg = std.fmt.allocPrint(allocator, "TOML error at {d}:{d}: {s}", .{ e.line, e.col, e.message }) catch "TOML syntax error in reload file";
                    return .{ .err = msg };
                },
            }
            },
        }
    }

    // 2. Re-apply original CLI overrides
    load.applyCliOverrides(allocator, &candidate, cli_flags) catch {
        candidate.deinit();
        return .{ .err = "Failed to re-apply CLI overrides" };
    };

    // 3. Validate complete configuration
    if (validate.validateConfig(&candidate, true)) |val_err| {
        candidate.deinit();
        const msg = std.fmt.allocPrint(allocator, "Validation failed: {s}: {s}", .{ val_err.key, val_err.message }) catch "Validation failed";
        return .{ .err = msg };
    }

    // 3.5 Precompile scope rules before commit (Spec 310 Section 8)
    var precompiled_scope = @import("../scope/mod.zig").Scope.initFromConfig(allocator, candidate.scope) catch {
        candidate.deinit();
        return .{ .err = "Invalid scope rules in reload configuration" };
    };
    precompiled_scope.deinit();

    // 4. Check CA path immutability
    if (!std.mem.eql(u8, candidate.tls.ca_cert_path, ctx.current_ca_cert_path) or
        !std.mem.eql(u8, candidate.tls.ca_key_path, ctx.current_ca_key_path))
    {
        candidate.deinit();
        return .{ .err = "CA path changes require restart" };
    }

    // 5. Capacity decrease checks
    if (candidate.history.max_exchanges < ctx.current_session_count) {
        candidate.deinit();
        return .{ .err = "Cannot decrease session capacity below current count" };
    }
    if (candidate.intercept.queue_depth < ctx.current_held_intercept_count) {
        candidate.deinit();
        return .{ .err = "Cannot decrease intercept queue depth below held count" };
    }
    if (candidate.repeater.max_tabs < ctx.current_repeater_tabs_count) {
        candidate.deinit();
        return .{ .err = "Cannot decrease repeater max tabs below active tab count" };
    }
    if (candidate.repeater.history_per_tab < ctx.max_history_in_any_tab) {
        candidate.deinit();
        return .{ .err = "Cannot decrease history per tab below current count" };
    }
    if (candidate.proxy.max_connections < ctx.current_connections) {
        candidate.deinit();
        return .{ .err = "Cannot decrease max connections below active connections" };
    }

    const needs_rebind = !std.mem.eql(u8, candidate.proxy.host, ctx.current_host) or (candidate.proxy.port != ctx.current_port);

    return .{
        .ok = .{
            .config = candidate,
            .needs_listener_rebind = needs_rebind,
        },
    };
}
