const std = @import("std");
const pattern_mod = @import("../intercept/pattern.zig");
pub const HostGlob = pattern_mod.HostGlob;

pub const RuleOrigin = enum {
    file,
    runtime,
};

pub const ScopeRule = struct {
    pattern_source: []u8,
    matcher: HostGlob,
    origin: RuleOrigin = .file,

    pub fn deinit(self: *ScopeRule, allocator: std.mem.Allocator) void {
        allocator.free(self.pattern_source);
        self.matcher.deinit();
    }

    pub fn clone(self: *const ScopeRule, allocator: std.mem.Allocator) !ScopeRule {
        const src = try allocator.dupe(u8, self.pattern_source);
        errdefer allocator.free(src);
        const m = try HostGlob.init(allocator, src);
        return .{
            .pattern_source = src,
            .matcher = m,
            .origin = self.origin,
        };
    }
};

pub const ScopeError = error{
    RuleLimitExceeded,
    DuplicatePattern,
    ScopePatternNotFound,
    EmptyPattern,
    PatternTooLong,
    InvalidPattern,
} || std.mem.Allocator.Error;

/// Normalizes a target host string:
/// Strips port (if present, accounting for IPv6 bracketed literals),
/// trims surrounding whitespace, and converts to ASCII lowercase.
pub fn normalizeHost(allocator: std.mem.Allocator, raw_host: []const u8) ![]u8 {
    var trimmed = std.mem.trim(u8, raw_host, " \t\r\n");
    if (trimmed.len == 0) {
        return try allocator.dupe(u8, "");
    }

    var host_part: []const u8 = trimmed;

    if (trimmed[0] == '[') {
        // IPv6 literal e.g. [::1] or [::1]:8080
        if (std.mem.indexOfScalar(u8, trimmed, ']')) |bracket_end| {
            host_part = trimmed[1..bracket_end];
        }
    } else {
        // Hostname or IPv4 e.g. example.com:8080 or example.com
        if (std.mem.indexOfScalar(u8, trimmed, ':')) |colon_idx| {
            // Check if there's only one colon (not IPv6 without brackets)
            if (std.mem.lastIndexOfScalar(u8, trimmed, ':') == colon_idx) {
                host_part = trimmed[0..colon_idx];
            }
        }
    }

    const out = try allocator.alloc(u8, host_part.len);
    for (host_part, 0..) |c, i| {
        out[i] = std.ascii.toLower(c);
    }
    return out;
}

pub const Scope = struct {
    allocator: std.mem.Allocator,
    includes: []ScopeRule,
    excludes: []ScopeRule,

    pub const MAX_RULES: usize = 256;

    pub fn init(allocator: std.mem.Allocator) Scope {
        return .{
            .allocator = allocator,
            .includes = &.{},
            .excludes = &.{},
        };
    }

    pub fn initFromConfig(allocator: std.mem.Allocator, cfg: @import("../config/model.zig").ScopeConfig) !Scope {
        var sc = Scope.init(allocator);
        errdefer sc.deinit();
        for (cfg.include) |inc| {
            try sc.addInclude(inc, .file);
        }
        for (cfg.exclude) |exc| {
            try sc.addExclude(exc, .file);
        }
        return sc;
    }

    pub fn deinit(self: *Scope) void {
        for (self.includes) |*r| r.deinit(self.allocator);
        if (self.includes.len > 0) self.allocator.free(self.includes);
        self.includes = &.{};

        for (self.excludes) |*r| r.deinit(self.allocator);
        if (self.excludes.len > 0) self.allocator.free(self.excludes);
        self.excludes = &.{};
    }

    pub fn clone(self: *const Scope, allocator: std.mem.Allocator) !Scope {
        var new_inc = try allocator.alloc(ScopeRule, self.includes.len);
        errdefer allocator.free(new_inc);
        var inited_inc: usize = 0;
        errdefer {
            for (new_inc[0..inited_inc]) |*r| r.deinit(allocator);
        }
        for (self.includes, 0..) |*r, i| {
            new_inc[i] = try r.clone(allocator);
            inited_inc += 1;
        }

        var new_exc = try allocator.alloc(ScopeRule, self.excludes.len);
        errdefer allocator.free(new_exc);
        var inited_exc: usize = 0;
        errdefer {
            for (new_exc[0..inited_exc]) |*r| r.deinit(allocator);
        }
        for (self.excludes, 0..) |*r, i| {
            new_exc[i] = try r.clone(allocator);
            inited_exc += 1;
        }

        return Scope{
            .allocator = allocator,
            .includes = new_inc,
            .excludes = new_exc,
        };
    }

    pub fn hasIncludePattern(self: *const Scope, pattern_str: []const u8) bool {
        for (self.includes) |*r| {
            if (std.ascii.eqlIgnoreCase(r.pattern_source, pattern_str)) return true;
        }
        return false;
    }

    pub fn hasExcludePattern(self: *const Scope, pattern_str: []const u8) bool {
        for (self.excludes) |*r| {
            if (std.ascii.eqlIgnoreCase(r.pattern_source, pattern_str)) return true;
        }
        return false;
    }

    pub fn addInclude(self: *Scope, pattern_str: []const u8, origin: RuleOrigin) ScopeError!void {
        if (self.includes.len >= MAX_RULES) return error.RuleLimitExceeded;
        if (pattern_str.len == 0) return error.EmptyPattern;
        if (pattern_str.len > 512) return error.PatternTooLong;
        if (self.hasIncludePattern(pattern_str)) return error.DuplicatePattern;

        var matcher = HostGlob.init(self.allocator, pattern_str) catch |err| switch (err) {
            error.EmptyPattern => return error.EmptyPattern,
            error.PatternTooLong => return error.PatternTooLong,
            error.UnterminatedEscape => return error.InvalidPattern,
            error.OutOfMemory => return error.OutOfMemory,
        };
        errdefer matcher.deinit();

        const owned_source = try self.allocator.dupe(u8, pattern_str);
        errdefer self.allocator.free(owned_source);

        const new_slice = try self.allocator.alloc(ScopeRule, self.includes.len + 1);
        @memcpy(new_slice[0..self.includes.len], self.includes);
        new_slice[self.includes.len] = ScopeRule{
            .pattern_source = owned_source,
            .matcher = matcher,
            .origin = origin,
        };

        if (self.includes.len > 0) self.allocator.free(self.includes);
        self.includes = new_slice;
    }

    pub fn addExclude(self: *Scope, pattern_str: []const u8, origin: RuleOrigin) ScopeError!void {
        if (self.excludes.len >= MAX_RULES) return error.RuleLimitExceeded;
        if (pattern_str.len == 0) return error.EmptyPattern;
        if (pattern_str.len > 512) return error.PatternTooLong;
        if (self.hasExcludePattern(pattern_str)) return error.DuplicatePattern;

        var matcher = HostGlob.init(self.allocator, pattern_str) catch |err| switch (err) {
            error.EmptyPattern => return error.EmptyPattern,
            error.PatternTooLong => return error.PatternTooLong,
            error.UnterminatedEscape => return error.InvalidPattern,
            error.OutOfMemory => return error.OutOfMemory,
        };
        errdefer matcher.deinit();

        const owned_source = try self.allocator.dupe(u8, pattern_str);
        errdefer self.allocator.free(owned_source);

        const new_slice = try self.allocator.alloc(ScopeRule, self.excludes.len + 1);
        @memcpy(new_slice[0..self.excludes.len], self.excludes);
        new_slice[self.excludes.len] = ScopeRule{
            .pattern_source = owned_source,
            .matcher = matcher,
            .origin = origin,
        };

        if (self.excludes.len > 0) self.allocator.free(self.excludes);
        self.excludes = new_slice;
    }

    pub fn removeInclude(self: *Scope, pattern_str: []const u8) ScopeError!void {
        var found_idx: ?usize = null;
        for (self.includes, 0..) |*r, i| {
            if (std.ascii.eqlIgnoreCase(r.pattern_source, pattern_str)) {
                found_idx = i;
                break;
            }
        }

        const idx = found_idx orelse return error.ScopePatternNotFound;

        self.includes[idx].deinit(self.allocator);
        const new_len = self.includes.len - 1;
        if (new_len == 0) {
            self.allocator.free(self.includes);
            self.includes = &.{};
        } else {
            const new_slice = try self.allocator.alloc(ScopeRule, new_len);
            @memcpy(new_slice[0..idx], self.includes[0..idx]);
            @memcpy(new_slice[idx..new_len], self.includes[idx + 1 ..]);
            self.allocator.free(self.includes);
            self.includes = new_slice;
        }
    }

    pub fn removeExclude(self: *Scope, pattern_str: []const u8) ScopeError!void {
        var found_idx: ?usize = null;
        for (self.excludes, 0..) |*r, i| {
            if (std.ascii.eqlIgnoreCase(r.pattern_source, pattern_str)) {
                found_idx = i;
                break;
            }
        }

        const idx = found_idx orelse return error.ScopePatternNotFound;

        self.excludes[idx].deinit(self.allocator);
        const new_len = self.excludes.len - 1;
        if (new_len == 0) {
            self.allocator.free(self.excludes);
            self.excludes = &.{};
        } else {
            const new_slice = try self.allocator.alloc(ScopeRule, new_len);
            @memcpy(new_slice[0..idx], self.excludes[0..idx]);
            @memcpy(new_slice[idx..new_len], self.excludes[idx + 1 ..]);
            self.allocator.free(self.excludes);
            self.excludes = new_slice;
        }
    }

    pub fn removeAuto(self: *Scope, pattern_str: []const u8) ScopeError!void {
        if (self.hasIncludePattern(pattern_str)) {
            return self.removeInclude(pattern_str);
        } else if (self.hasExcludePattern(pattern_str)) {
            return self.removeExclude(pattern_str);
        }
        return error.ScopePatternNotFound;
    }

    pub fn clearInclude(self: *Scope) void {
        for (self.includes) |*r| r.deinit(self.allocator);
        if (self.includes.len > 0) self.allocator.free(self.includes);
        self.includes = &.{};
    }

    pub fn clearExclude(self: *Scope) void {
        for (self.excludes) |*r| r.deinit(self.allocator);
        if (self.excludes.len > 0) self.allocator.free(self.excludes);
        self.excludes = &.{};
    }

    pub fn clearAll(self: *Scope) void {
        self.clearInclude();
        self.clearExclude();
    }

    /// Evaluates scope for a host. Host should be normalized lowercase without port.
    /// In accordance with Spec 310 Section 6:
    ///   included = includes.len == 0 OR any include matches H
    ///   excluded = any exclude matches H
    ///   in_scope = included AND NOT excluded
    /// Exclude always wins.
    pub fn isInScope(self: *const Scope, host_raw: []const u8) bool {
        // Strip port if present in host_raw
        var host = std.mem.trim(u8, host_raw, " \t\r\n");
        if (host.len == 0) {
            // Malformed/missing host is out of scope when include is nonempty and in scope otherwise
            return self.includes.len == 0;
        }

        if (host[0] == '[') {
            if (std.mem.indexOfScalar(u8, host, ']')) |b_end| {
                host = host[1..b_end];
            }
        } else {
            if (std.mem.indexOfScalar(u8, host, ':')) |c_idx| {
                if (std.mem.lastIndexOfScalar(u8, host, ':') == c_idx) {
                    host = host[0..c_idx];
                }
            }
        }

        // Check excludes first (exclude always wins)
        for (self.excludes) |*r| {
            if (r.matcher.matches(host)) {
                return false;
            }
        }

        // If includes is empty, all non-excluded hosts are in scope
        if (self.includes.len == 0) {
            return true;
        }

        // Check includes
        for (self.includes) |*r| {
            if (r.matcher.matches(host)) {
                return true;
            }
        }

        return false;
    }
};
