const std = @import("std");
const model = @import("model.zig");
const Config = model.Config;
const toml = @import("toml.zig");
const validate = @import("validate.zig");

pub const CliFlags = struct {
    config_path: ?[]const u8 = null,
    host: ?[]const u8 = null,
    port: ?u16 = null,
    max_connections: ?u16 = null,
    ca_cert_path: ?[]const u8 = null,
    ca_key_path: ?[]const u8 = null,
    insecure_upstream: bool = false,
    intercept: ?bool = null,
    show_help: bool = false,
    show_version: bool = false,
};

pub const USAGE_STRING =
    \\Usage: charon [options]
    \\
    \\Local terminal HTTP/HTTPS inspection and resilience testing tool.
    \\
    \\Options:
    \\  --config PATH         path to configuration file
    \\  --host HOST           proxy listen host [default: 127.0.0.1]
    \\  --port PORT           proxy listen port [default: 8080]
    \\  --max-connections N   maximum concurrent proxy connections [default: 1024]
    \\  --ca-cert PATH        path to CA certificate file
    \\  --ca-key PATH         path to CA private key file
    \\  --insecure-upstream   disable upstream TLS certificate verification
    \\  --intercept           enable intercept mode at startup
    \\  --no-intercept        disable intercept mode at startup
    \\  -h, --help            display this help text and exit
    \\  -V, --version         display version information and exit
    \\
;

pub const CliParseError = struct {
    message: []const u8,
};

pub fn parseCliArgs(args: []const []const u8) !CliFlags {
    var flags = CliFlags{};
    var seen_host = false;
    var seen_port = false;
    var seen_max_conn = false;
    var seen_ca_cert = false;
    var seen_ca_key = false;
    var seen_insecure = false;
    var seen_intercept = false;
    var seen_no_intercept = false;
    var seen_config = false;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            flags.show_help = true;
            return flags;
        } else if (std.mem.eql(u8, arg, "--version") or std.mem.eql(u8, arg, "-V")) {
            flags.show_version = true;
            return flags;
        } else if (std.mem.eql(u8, arg, "--config")) {
            if (seen_config) return error.DuplicateFlag;
            seen_config = true;
            i += 1;
            if (i >= args.len) return error.MissingFlagArgument;
            flags.config_path = args[i];
        } else if (std.mem.eql(u8, arg, "--host")) {
            if (seen_host) return error.DuplicateFlag;
            seen_host = true;
            i += 1;
            if (i >= args.len) return error.MissingFlagArgument;
            flags.host = args[i];
        } else if (std.mem.eql(u8, arg, "--port")) {
            if (seen_port) return error.DuplicateFlag;
            seen_port = true;
            i += 1;
            if (i >= args.len) return error.MissingFlagArgument;
            const p = std.fmt.parseInt(u16, args[i], 10) catch return error.InvalidPort;
            flags.port = p;
        } else if (std.mem.eql(u8, arg, "--max-connections")) {
            if (seen_max_conn) return error.DuplicateFlag;
            seen_max_conn = true;
            i += 1;
            if (i >= args.len) return error.MissingFlagArgument;
            const mc = std.fmt.parseInt(u16, args[i], 10) catch return error.InvalidMaxConnections;
            flags.max_connections = mc;
        } else if (std.mem.eql(u8, arg, "--ca-cert")) {
            if (seen_ca_cert) return error.DuplicateFlag;
            seen_ca_cert = true;
            i += 1;
            if (i >= args.len) return error.MissingFlagArgument;
            flags.ca_cert_path = args[i];
        } else if (std.mem.eql(u8, arg, "--ca-key")) {
            if (seen_ca_key) return error.DuplicateFlag;
            seen_ca_key = true;
            i += 1;
            if (i >= args.len) return error.MissingFlagArgument;
            flags.ca_key_path = args[i];
        } else if (std.mem.eql(u8, arg, "--insecure-upstream")) {
            if (seen_insecure) return error.DuplicateFlag;
            seen_insecure = true;
            flags.insecure_upstream = true;
        } else if (std.mem.eql(u8, arg, "--intercept")) {
            if (seen_intercept or seen_no_intercept) return error.ConflictingInterceptFlags;
            seen_intercept = true;
            flags.intercept = true;
        } else if (std.mem.eql(u8, arg, "--no-intercept")) {
            if (seen_intercept or seen_no_intercept) return error.ConflictingInterceptFlags;
            seen_no_intercept = true;
            flags.intercept = false;
        } else if (std.mem.startsWith(u8, arg, "-")) {
            return error.UnknownFlag;
        } else {
            return error.PositionalArgumentNotAllowed;
        }
    }

    return flags;
}

pub fn resolveDefaultConfigPath(allocator: std.mem.Allocator) ?[]u8 {
    if (comptime @import("../platform.zig").is_windows) {
        if (@import("../platform.zig").getEnvOwned(allocator, "APPDATA")) |appdata| {
            defer allocator.free(appdata);
            if (appdata.len > 0) {
                return std.fs.path.join(allocator, &[_][]const u8{ appdata, "charon", "config.toml" }) catch null;
            }
        } else |_| {}
        return null;
    }
    if (std.posix.getenv("XDG_CONFIG_HOME")) |xdg| {
        if (xdg.len > 0 and xdg[0] == '/') {
            return std.fmt.allocPrint(allocator, "{s}/charon/config.toml", .{xdg}) catch null;
        }
    }
    if (std.posix.getenv("HOME")) |home| {
        if (home.len > 0 and home[0] == '/') {
            return std.fmt.allocPrint(allocator, "{s}/.config/charon/config.toml", .{home}) catch null;
        }
    }
    return null;
}

pub fn applyCliOverrides(allocator: std.mem.Allocator, config: *Config, flags: CliFlags) !void {
    if (flags.host) |h| {
        allocator.free(config.proxy.host);
        config.proxy.host = try allocator.dupe(u8, h);
    }
    if (flags.port) |p| {
        config.proxy.port = p;
    }
    if (flags.max_connections) |mc| {
        config.proxy.max_connections = mc;
    }
    if (flags.ca_cert_path) |cp| {
        allocator.free(config.tls.ca_cert_path);
        config.tls.ca_cert_path = try allocator.dupe(u8, cp);
    }
    if (flags.ca_key_path) |kp| {
        allocator.free(config.tls.ca_key_path);
        config.tls.ca_key_path = try allocator.dupe(u8, kp);
    }
    if (flags.insecure_upstream) {
        config.tls.upstream_verify = false;
    }
    if (flags.intercept) |ic| {
        config.intercept.enabled = ic;
    }
}

pub const LoadedConfig = struct {
    config: Config,
    resolved_path: ?[]u8,
    cli_flags: CliFlags,

    pub fn deinit(self: *LoadedConfig) void {
        self.config.deinit();
        if (self.resolved_path) |p| self.config.allocator.free(p);
    }
};

pub fn loadConfiguration(allocator: std.mem.Allocator, flags: CliFlags) !LoadedConfig {
    var resolved_path: ?[]u8 = null;
    var is_explicit = false;

    if (flags.config_path) |cp| {
        resolved_path = try allocator.dupe(u8, cp);
        is_explicit = true;
    } else {
        resolved_path = resolveDefaultConfigPath(allocator);
        is_explicit = false;
    }

    var config = try Config.initDefault(allocator);
    errdefer config.deinit();

    if (resolved_path) |path| {
        const pstate = @import("../platform.zig").classifyPath(path);
        switch (pstate) {
            .missing => {},
            .symlink => return error.SymlinkNotAllowed,
            .other => return error.ConfigFileNotRegularFile,
            .access_denied => return error.AccessDenied,
            .file => {
            var file = try std.fs.cwd().openFile(path, .{});
            defer file.close();

            const file_size = try file.getEndPos();
            if (file_size > 10 * 1024 * 1024) return error.ConfigFileTooLarge;

            const content = try allocator.alloc(u8, file_size);
            defer allocator.free(content);
            const bytes_read = try file.readAll(content);

            const parsed = toml.parseToml(allocator, content[0..bytes_read]);
            switch (parsed) {
                .ok => |c| {
                    config.deinit();
                    config = c;
                },
                .err => return error.TomlParseFailed,
            }
            },
        }
        if (pstate == .missing and is_explicit) {
            return error.ExplicitConfigFileNotFound;
        }
    }

    // Apply CLI overrides on top of defaults/file
    try applyCliOverrides(allocator, &config, flags);

    // Validate
    if (validate.validateConfig(&config, true)) |_| {
        return error.ConfigValidationFailed;
    }

    return LoadedConfig{
        .config = config,
        .resolved_path = resolved_path,
        .cli_flags = flags,
    };
}
