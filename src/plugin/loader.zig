const std = @import("std");
const api = @import("api.zig");

pub const LoadedPlugin = struct {
    lib: std.DynLib,
    name: []u8,
    path: []u8,
    abi_version: u32,
    init: api.InitFn,
    deinit: api.DeinitFn,
    on_request: api.RequestFn,
    on_response: api.ResponseFn,
    on_command: ?api.CommandFn,

    pub fn close(self: *LoadedPlugin, allocator: std.mem.Allocator) void {
        self.lib.close();
        allocator.free(self.name);
        allocator.free(self.path);
    }
};

pub const LoadError = error{
    InvalidPlugin,
    AbiMismatch,
    OutOfMemory,
} || std.DynLib.Error;

fn pluginNameFromPath(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    const base = std.fs.path.basename(path);
    var name = base;
    if (std.mem.endsWith(u8, name, ".so")) {
        name = name[0 .. name.len - 3];
    } else if (std.mem.endsWith(u8, name, ".dylib")) {
        name = name[0 .. name.len - 6];
    }
    // Drop the conventional POSIX "lib" prefix so liblogger.so and
    // logger.so both present the stable namespace "logger".
    if (name.len > 3 and std.mem.startsWith(u8, name, "lib")) {
        name = name[3..];
    }
    return allocator.dupe(u8, name);
}

/// Opens a plugin shared library and resolves the stable v1 symbols.
/// ABI mismatches are reported separately so the caller can log a readable
/// warning and continue without the plugin.
pub fn open(allocator: std.mem.Allocator, path: []const u8) LoadError!LoadedPlugin {
    var lib = std.DynLib.open(path) catch |err| return err;
    errdefer lib.close();

    const abi_fn = lib.lookup(api.AbiFn, api.EXPORT_ABI) orelse return error.InvalidPlugin;
    const abi_version = abi_fn();
    if (abi_version != api.ABI_VERSION) return error.AbiMismatch;

    const init_fn = lib.lookup(api.InitFn, api.EXPORT_INIT) orelse return error.InvalidPlugin;
    const deinit_fn = lib.lookup(api.DeinitFn, api.EXPORT_DEINIT) orelse return error.InvalidPlugin;
    const on_request = lib.lookup(api.RequestFn, api.EXPORT_ON_REQUEST) orelse return error.InvalidPlugin;
    const on_response = lib.lookup(api.ResponseFn, api.EXPORT_ON_RESPONSE) orelse return error.InvalidPlugin;
    const on_command = lib.lookup(api.CommandFn, api.EXPORT_ON_COMMAND);

    const name = try pluginNameFromPath(allocator, path);
    errdefer allocator.free(name);
    const path_copy = try allocator.dupe(u8, path);
    errdefer allocator.free(path_copy);

    return .{
        .lib = lib,
        .name = name,
        .path = path_copy,
        .abi_version = abi_version,
        .init = init_fn,
        .deinit = deinit_fn,
        .on_request = on_request,
        .on_response = on_response,
        .on_command = on_command,
    };
}

fn lessThanString(_: void, a: []u8, b: []u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

/// Returns the deterministic plugin search list: `<config_dir>/plugins/*.so`
/// plus configured paths, sorted lexicographically and de-duplicated.
pub fn discoverPaths(
    allocator: std.mem.Allocator,
    config_dir: ?[]const u8,
    configured_paths: []const []u8,
) ![][]u8 {
    var list = std.ArrayList([]u8).init(allocator);
    errdefer {
        for (list.items) |p| allocator.free(p);
        list.deinit();
    }

    if (config_dir) |dir| {
        const plugins_dir_path = try std.fs.path.join(allocator, &.{ dir, "plugins" });
        defer allocator.free(plugins_dir_path);
        var dir_handle = std.fs.cwd().openDir(plugins_dir_path, .{ .iterate = true }) catch null;
        if (dir_handle) |*d| {
            defer d.close();
            var it = d.iterate();
            while (it.next() catch null) |entry| {
                if (entry.kind != .file and entry.kind != .sym_link) continue;
                if (!std.mem.endsWith(u8, entry.name, ".so") and !std.mem.endsWith(u8, entry.name, ".dylib")) continue;
                if (list.items.len >= 64) break;
                const full = try std.fs.path.join(allocator, &.{ plugins_dir_path, entry.name });
                try list.append(full);
            }
        }
    }
    for (configured_paths) |p| {
        if (list.items.len >= 64) break;
        try list.append(try allocator.dupe(u8, p));
    }

    std.mem.sort([]u8, list.items, {}, lessThanString);
    // Deduplicate adjacent identical paths.
    var write_idx: usize = 0;
    for (list.items) |p| {
        if (write_idx > 0 and std.mem.eql(u8, list.items[write_idx - 1], p)) {
            allocator.free(p);
            continue;
        }
        list.items[write_idx] = p;
        write_idx += 1;
    }
    list.items.len = write_idx;
    return list.toOwnedSlice();
}
