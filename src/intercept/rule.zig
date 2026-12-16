const std = @import("std");
const pattern_mod = @import("pattern.zig");
pub const HostGlob = pattern_mod.HostGlob;
pub const PathRegex = pattern_mod.PathRegex;
pub const Method = @import("../http/types.zig").Method;

pub const ValidationError = struct {
    rule_index: usize,
    field_name: []const u8,
    reason: []u8,

    pub fn deinit(self: *ValidationError, allocator: std.mem.Allocator) void {
        allocator.free(self.reason);
    }
};

pub const Rule = struct {
    allocator: std.mem.Allocator,
    name: []u8,
    enabled: bool,
    host: ?HostGlob,
    path: ?PathRegex,
    methods: []Method,
    content_type_prefix: ?[]u8,

    pub fn init(
        allocator: std.mem.Allocator,
        name: []const u8,
        enabled: bool,
        host_glob: ?[]const u8,
        path_regex: ?[]const u8,
        methods: []const Method,
        content_type_prefix: ?[]const u8,
    ) !Rule {
        const name_copy = try allocator.dupe(u8, name);
        errdefer allocator.free(name_copy);

        var host: ?HostGlob = null;
        if (host_glob) |hg| {
            host = try HostGlob.init(allocator, hg);
        }
        errdefer if (host) |*h| h.deinit();

        var path: ?PathRegex = null;
        if (path_regex) |pr| {
            path = try PathRegex.init(allocator, pr);
        }
        errdefer if (path) |*p| p.deinit();

        const methods_copy = try allocator.dupe(Method, methods);
        errdefer allocator.free(methods_copy);

        var ct_copy: ?[]u8 = null;
        if (content_type_prefix) |ct| {
            ct_copy = try allocator.dupe(u8, ct);
        }
        errdefer if (ct_copy) |c| allocator.free(c);

        return Rule{
            .allocator = allocator,
            .name = name_copy,
            .enabled = enabled,
            .host = host,
            .path = path,
            .methods = methods_copy,
            .content_type_prefix = ct_copy,
        };
    }

    pub fn clone(self: *const Rule, allocator: std.mem.Allocator) !Rule {
        const name_copy = try allocator.dupe(u8, self.name);
        errdefer allocator.free(name_copy);

        var host: ?HostGlob = null;
        if (self.host) |*h| {
            host = try h.clone(allocator);
        }
        errdefer if (host) |*h| h.deinit();

        var path: ?PathRegex = null;
        if (self.path) |*p| {
            path = try p.clone(allocator);
        }
        errdefer if (path) |*p| p.deinit();

        const methods_copy = try allocator.dupe(Method, self.methods);
        errdefer allocator.free(methods_copy);

        var ct_copy: ?[]u8 = null;
        if (self.content_type_prefix) |ct| {
            ct_copy = try allocator.dupe(u8, ct);
        }
        errdefer if (ct_copy) |c| allocator.free(c);

        return Rule{
            .allocator = allocator,
            .name = name_copy,
            .enabled = self.enabled,
            .host = host,
            .path = path,
            .methods = methods_copy,
            .content_type_prefix = ct_copy,
        };
    }

    pub fn deinit(self: *Rule) void {
        if (self.name.len > 0) {
            self.allocator.free(self.name);
            self.name = &.{};
        }
        if (self.host) |*h| {
            h.deinit();
            self.host = null;
        }
        if (self.path) |*p| {
            p.deinit();
            self.path = null;
        }
        if (self.methods.len > 0) {
            self.allocator.free(self.methods);
            self.methods = &.{};
        }
        if (self.content_type_prefix) |ct| {
            self.allocator.free(ct);
            self.content_type_prefix = null;
        }
    }

    pub fn matches(
        self: *const Rule,
        host: []const u8,
        path: []const u8,
        method: []const u8,
        content_type: ?[]const u8,
    ) bool {
        if (!self.enabled) return false;

        // Host matching is ASCII case-insensitive
        if (self.host) |*h| {
            if (!h.matches(host)) return false;
        }

        // Path matching with POSIX ERE
        if (self.path) |*p| {
            if (!p.matches(path)) return false;
        }

        // Method matching is ASCII case-sensitive against uppercase configured methods
        if (self.methods.len > 0) {
            var method_matched = false;
            for (self.methods) |m| {
                if (std.mem.eql(u8, method, @tagName(m))) {
                    method_matched = true;
                    break;
                }
            }
            if (!method_matched) return false;
        }

        // Content-Type prefix check (ASCII case-insensitive prefix)
        if (self.content_type_prefix) |prefix| {
            const ct = content_type orelse return false;
            const trimmed = std.mem.trim(u8, ct, " \t\r\n");
            if (trimmed.len < prefix.len) return false;
            if (!std.ascii.eqlIgnoreCase(trimmed[0..prefix.len], prefix)) return false;
        }

        return true;
    }
};

pub fn validateRules(allocator: std.mem.Allocator, rules: []const Rule) !?ValidationError {
    if (rules.len > 256) {
        return ValidationError{
            .rule_index = 256,
            .field_name = "rules",
            .reason = try allocator.dupe(u8, "rule count exceeds maximum limit of 256"),
        };
    }

    for (rules, 0..) |*rule, i| {
        const has_constraints = (rule.host != null or rule.path != null or rule.methods.len > 0 or rule.content_type_prefix != null);
        if (!has_constraints and rules.len > 1) {
            return ValidationError{
                .rule_index = i,
                .field_name = "constraints",
                .reason = try allocator.dupe(u8, "rule has no constraints; unconstrained catch-all is only permitted when it is the sole rule"),
            };
        }

        for (rule.methods, 0..) |m, j| {
            if (m == .CONNECT) {
                return ValidationError{
                    .rule_index = i,
                    .field_name = "methods",
                    .reason = try allocator.dupe(u8, "CONNECT method is not permitted in rules"),
                };
            }
            for (rule.methods[j + 1 ..]) |other| {
                if (m == other) {
                    return ValidationError{
                        .rule_index = i,
                        .field_name = "methods",
                        .reason = try allocator.dupe(u8, "duplicate method name inside rule"),
                    };
                }
            }
        }
    }

    return null;
}
