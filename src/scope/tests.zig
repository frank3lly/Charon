const std = @import("std");
const scope_mod = @import("mod.zig");
const Scope = scope_mod.Scope;
const normalizeHost = scope_mod.normalizeHost;

test "Scope: empty scope includes everything" {
    const allocator = std.testing.allocator;
    var scope = Scope.init(allocator);
    defer scope.deinit();

    try std.testing.expect(scope.isInScope("example.com"));
    try std.testing.expect(scope.isInScope("api.target.com"));
    try std.testing.expect(scope.isInScope("127.0.0.1"));
    try std.testing.expect(scope.isInScope(""));
}

test "Scope: include rules with glob matching" {
    const allocator = std.testing.allocator;
    var scope = Scope.init(allocator);
    defer scope.deinit();

    try scope.addInclude("*.target.test", .file);
    try scope.addInclude("api.example.com", .runtime);

    // Matches
    try std.testing.expect(scope.isInScope("api.target.test"));
    try std.testing.expect(scope.isInScope("sub.target.test"));
    try std.testing.expect(scope.isInScope("API.EXAMPLE.COM"));
    try std.testing.expect(scope.isInScope("api.example.com:443"));

    // Does not match
    try std.testing.expect(!scope.isInScope("target.test"));
    try std.testing.expect(!scope.isInScope("other.com"));
    try std.testing.expect(!scope.isInScope(""));
}

test "Scope: exclude takes precedence over include" {
    const allocator = std.testing.allocator;
    var scope = Scope.init(allocator);
    defer scope.deinit();

    try scope.addInclude("*.target.test", .file);
    try scope.addExclude("static.target.test", .file);

    try std.testing.expect(scope.isInScope("api.target.test"));
    try std.testing.expect(!scope.isInScope("static.target.test"));
    try std.testing.expect(!scope.isInScope("STATIC.TARGET.TEST:8080"));
}

test "Scope: duplicate pattern rejection" {
    const allocator = std.testing.allocator;
    var scope = Scope.init(allocator);
    defer scope.deinit();

    try scope.addInclude("*.example.com", .file);
    try std.testing.expectError(error.DuplicatePattern, scope.addInclude("*.example.com", .runtime));
    try std.testing.expectError(error.DuplicatePattern, scope.addInclude("*.EXAMPLE.COM", .runtime));

    try scope.addExclude("bad.example.com", .file);
    try std.testing.expectError(error.DuplicatePattern, scope.addExclude("bad.example.com", .runtime));
}

test "Scope: remove and clear mutations" {
    const allocator = std.testing.allocator;
    var scope = Scope.init(allocator);
    defer scope.deinit();

    try scope.addInclude("one.com", .file);
    try scope.addInclude("two.com", .file);
    try scope.addExclude("bad.com", .file);

    try std.testing.expect(scope.isInScope("one.com"));
    try scope.removeInclude("one.com");
    try std.testing.expect(!scope.isInScope("one.com"));
    try std.testing.expect(scope.isInScope("two.com"));

    try std.testing.expectError(error.ScopePatternNotFound, scope.removeInclude("missing.com"));
    try std.testing.expectError(error.ScopePatternNotFound, scope.removeExclude("missing.com"));

    try scope.removeAuto("bad.com");
    try std.testing.expectEqual(@as(usize, 0), scope.excludes.len);

    scope.clearAll();
    try std.testing.expectEqual(@as(usize, 0), scope.includes.len);
    try std.testing.expectEqual(@as(usize, 0), scope.excludes.len);
}

test "Scope: normalizeHost port and bracket stripping" {
    const allocator = std.testing.allocator;

    const h1 = try normalizeHost(allocator, "EXAMPLE.COM:8080");
    defer allocator.free(h1);
    try std.testing.expectEqualStrings("example.com", h1);

    const h2 = try normalizeHost(allocator, " [::1]:443 ");
    defer allocator.free(h2);
    try std.testing.expectEqualStrings("::1", h2);

    const h3 = try normalizeHost(allocator, "127.0.0.1");
    defer allocator.free(h3);
    try std.testing.expectEqualStrings("127.0.0.1", h3);
}

test "Scope: clone functionality" {
    const allocator = std.testing.allocator;
    var scope = Scope.init(allocator);
    defer scope.deinit();

    try scope.addInclude("*.target.com", .file);
    try scope.addExclude("admin.target.com", .runtime);

    var copy = try scope.clone(allocator);
    defer copy.deinit();

    try std.testing.expectEqual(scope.includes.len, copy.includes.len);
    try std.testing.expectEqual(scope.excludes.len, copy.excludes.len);
    try std.testing.expect(copy.isInScope("api.target.com"));
    try std.testing.expect(!copy.isInScope("admin.target.com"));
}

test "Scope: maximum 256 rules enforcement" {
    const allocator = std.testing.allocator;
    var scope = Scope.init(allocator);
    defer scope.deinit();

    var buf: [32]u8 = undefined;
    var i: usize = 0;
    while (i < 256) : (i += 1) {
        const pat = std.fmt.bufPrint(&buf, "host{d}.test", .{i}) catch unreachable;
        try scope.addInclude(pat, .runtime);
    }
    try std.testing.expectEqual(@as(usize, 256), scope.includes.len);
    try std.testing.expectError(error.RuleLimitExceeded, scope.addInclude("overflow.test", .runtime));

    i = 0;
    while (i < 256) : (i += 1) {
        const pat = std.fmt.bufPrint(&buf, "bad{d}.test", .{i}) catch unreachable;
        try scope.addExclude(pat, .runtime);
    }
    try std.testing.expectEqual(@as(usize, 256), scope.excludes.len);
    try std.testing.expectError(error.RuleLimitExceeded, scope.addExclude("overflow_bad.test", .runtime));
}

test "Scope: initFromConfig" {
    const allocator = std.testing.allocator;
    const inc0 = try allocator.dupe(u8, "*.api.test");
    defer allocator.free(inc0);
    const inc1 = try allocator.dupe(u8, "auth.test");
    defer allocator.free(inc1);
    const exc0 = try allocator.dupe(u8, "staging.api.test");
    defer allocator.free(exc0);

    var inc = [_][]u8{ inc0, inc1 };
    var exc = [_][]u8{exc0};
    const cfg = @import("../config/model.zig").ScopeConfig{
        .include = &inc,
        .exclude = &exc,
    };

    var scope = try Scope.initFromConfig(allocator, cfg);
    defer scope.deinit();

    try std.testing.expectEqual(@as(usize, 2), scope.includes.len);
    try std.testing.expectEqual(@as(usize, 1), scope.excludes.len);
    try std.testing.expect(scope.isInScope("v1.api.test"));
    try std.testing.expect(scope.isInScope("auth.test"));
    try std.testing.expect(!scope.isInScope("staging.api.test"));
    try std.testing.expect(!scope.isInScope("other.test"));
}
