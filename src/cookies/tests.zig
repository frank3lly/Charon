const std = @import("std");
const parse_mod = @import("parse.zig");
const jar_mod = @import("jar.zig");
const apply_mod = @import("apply.zig");
const Jar = jar_mod.Jar;
const Config = jar_mod.Config;

test "cookies parse: simple pair, attributes, quoted value and multiple headers" {
    var malformed: u64 = 0;
    const sc = parse_mod.parseSetCookie(
        "sid=abc123; Path=/app; Domain=.Example.COM; Secure; HttpOnly; SameSite=Lax; Max-Age=60",
        1_000,
        &malformed,
    ).?;
    try std.testing.expectEqualStrings("sid", sc.name);
    try std.testing.expectEqualStrings("abc123", sc.value);
    try std.testing.expectEqualStrings("/app", sc.path.?);
    try std.testing.expectEqualStrings("Example.COM", sc.domain.?);
    try std.testing.expect(sc.secure);
    try std.testing.expect(sc.http_only);
    try std.testing.expectEqual(parse_mod.SameSite.lax, sc.same_site.?);
    try std.testing.expectEqual(@as(i64, 1_060), sc.expires_at.?);
    try std.testing.expectEqual(@as(u64, 0), malformed);

    const quoted = parse_mod.parseSetCookie("token=\"a b;c\"; Path=/", 1000, &malformed).?;
    try std.testing.expectEqualStrings("token", quoted.name);
    try std.testing.expectEqualStrings("a b;c", quoted.value);

    const raw = "HTTP/1.1 200 OK\r\n" ++
        "Set-Cookie: a=1; Path=/\r\n" ++
        "Content-Type: text/html\r\n" ++
        "Set-Cookie: b=2; Max-Age=30\r\n" ++
        "Set-Cookie: malformed-no-equals\r\n" ++
        "Set-Cookie: =noname\r\n" ++
        "\r\nbody";
    var malformed_headers: u64 = 0;
    const list = try parse_mod.parseResponseSetCookies(std.testing.allocator, raw, 1000, &malformed_headers);
    defer std.testing.allocator.free(list);
    try std.testing.expectEqual(@as(usize, 2), list.len);
    try std.testing.expectEqualStrings("a", list[0].name);
    try std.testing.expectEqualStrings("b", list[1].name);
    try std.testing.expectEqual(@as(i64, 1030), list[1].expires_at.?);
    try std.testing.expectEqual(@as(u64, 2), malformed_headers);
}

test "cookies parse: Expires dates (RFC1123, RFC850, asctime) and Max-Age precedence" {
    try std.testing.expectEqual(@as(i64, 1445412480), parse_mod.parseHttpDate("Wed, 21 Oct 2015 07:28:00 GMT").?);
    try std.testing.expect(parse_mod.parseHttpDate("Sunday, 06-Nov-94 08:49:37 GMT") != null);
    try std.testing.expect(parse_mod.parseHttpDate("Wed Oct 21 07:28:00 2015") != null);
    try std.testing.expect(parse_mod.parseHttpDate("not a date") == null);

    var malformed: u64 = 0;
    const sc = parse_mod.parseSetCookie(
        "x=1; Expires=Wed, 21 Oct 2015 07:28:00 GMT; Max-Age=10",
        1_000,
        &malformed,
    ).?;
    try std.testing.expectEqual(@as(i64, 1_010), sc.expires_at.?);

    const expired = parse_mod.parseSetCookie("x=1; Max-Age=0", 1_000, &malformed).?;
    try std.testing.expect(expired.expires_at.? <= 1_000);

    const date_only = parse_mod.parseSetCookie("x=1; Expires=Wed, 21 Oct 2015 07:28:00 GMT", 1_000, &malformed).?;
    try std.testing.expectEqual(@as(i64, 1445412480), date_only.expires_at.?);
}

test "cookies jar: domain, subdomain, path, secure, expiry matching matrix" {
    var jar = Jar.init(std.testing.allocator, .{});
    defer jar.deinit();
    var malformed: u64 = 0;

    const host_only = parse_mod.parseSetCookie("hostonly=1; Path=/", 1000, &malformed).?;
    try jar.storeSetCookie("example.com", "/", host_only, 1000);

    const dom = parse_mod.parseSetCookie("domain=2; Domain=.example.com; Path=/", 1000, &malformed).?;
    try jar.storeSetCookie("sub.example.com", "/", dom, 1000);

    const path_cookie = parse_mod.parseSetCookie("appcookie=3; Domain=example.com; Path=/app", 1000, &malformed).?;
    try jar.storeSetCookie("example.com", "/", path_cookie, 1000);

    const secure_cookie = parse_mod.parseSetCookie("sec=4; Path=/; Secure", 1000, &malformed).?;
    try jar.storeSetCookie("example.com", "/", secure_cookie, 1000);

    var count: usize = 0;
    // exact host, plain HTTP: host-only + domain + path matching; secure excluded.
    const h_exact = (try jar.snapshotHeader(std.testing.allocator, "example.com", "/app/page", false, 1000, &count)).?;
    defer std.testing.allocator.free(h_exact);
    try std.testing.expectEqual(@as(usize, 3), count);
    try std.testing.expect(std.mem.indexOf(u8, h_exact, "hostonly=1") != null);
    try std.testing.expect(std.mem.indexOf(u8, h_exact, "domain=2") != null);
    try std.testing.expect(std.mem.indexOf(u8, h_exact, "appcookie=3") != null);
    try std.testing.expect(std.mem.indexOf(u8, h_exact, "sec=4") == null);
    // Longest path first: /app before /
    try std.testing.expect(std.mem.indexOf(u8, h_exact, "appcookie=3").? < std.mem.indexOf(u8, h_exact, "hostonly=1").?);

    // subdomain: host-only cookie does not match; domain cookie does; TLS adds secure.
    const h_sub = (try jar.snapshotHeader(std.testing.allocator, "api.example.com", "/", true, 1000, &count)).?;
    defer std.testing.allocator.free(h_sub);
    try std.testing.expect(std.mem.indexOf(u8, h_sub, "hostonly=1") == null);
    try std.testing.expect(std.mem.indexOf(u8, h_sub, "domain=2") != null);
    try std.testing.expect(std.mem.indexOf(u8, h_sub, "appcookie=3") == null);
    try std.testing.expect(std.mem.indexOf(u8, h_sub, "sec=4") == null); // secure from example.com host-only isn't applicable
    const h_exact_tls = (try jar.snapshotHeader(std.testing.allocator, "example.com", "/", true, 1000, &count)).?;
    defer std.testing.allocator.free(h_exact_tls);
    try std.testing.expect(std.mem.indexOf(u8, h_exact_tls, "sec=4") != null);

    // unrelated suffix must not match
    const h_bad = try jar.snapshotHeader(std.testing.allocator, "notexample.com", "/", true, 1000, &count);
    try std.testing.expect(h_bad == null);

    // Expiry via Max-Age and Expires.
    const short = parse_mod.parseSetCookie("short=9; Path=/; Max-Age=10", 1000, &malformed).?;
    try jar.storeSetCookie("example.com", "/", short, 1000);
    const h_before = (try jar.snapshotHeader(std.testing.allocator, "example.com", "/", false, 1005, &count)).?;
    defer std.testing.allocator.free(h_before);
    try std.testing.expect(std.mem.indexOf(u8, h_before, "short=9") != null);
    const h_after = (try jar.snapshotHeader(std.testing.allocator, "example.com", "/", false, 1011, &count)).?;
    defer std.testing.allocator.free(h_after);
    try std.testing.expect(std.mem.indexOf(u8, h_after, "short=9") == null);

    // Domain attribute mismatched with request host is rejected.
    const bad_dom = parse_mod.parseSetCookie("evil=1; Domain=other.test; Path=/", 1000, &malformed).?;
    try jar.storeSetCookie("example.com", "/", bad_dom, 1000);
    try std.testing.expect(jar.stats().rejected >= 1);
}

test "cookies jar: bounded LRU eviction, value cap, flood stability, and clear/sweep" {
    var jar = Jar.init(std.testing.allocator, .{ .max_cookies = 8, .max_value_bytes = 8 });
    defer jar.deinit();
    var malformed: u64 = 0;

    // Store 8 cookies; c0 on a separate host so a snapshot only touches c0.
    const first = parse_mod.parseSetCookie("c0=v0; Path=/", 1000, &malformed).?;
    try jar.storeSetCookie("touch.test", "/", first, 1000);
    for (1..8) |i| {
        var buf: [64]u8 = undefined;
        const hdr = try std.fmt.bufPrint(&buf, "c{d}=v{d}; Path=/", .{ i, i });
        const sc = parse_mod.parseSetCookie(hdr, 1000, &malformed).?;
        try jar.storeSetCookie("other.test", "/", sc, 1000);
    }
    try std.testing.expectEqual(@as(usize, 8), jar.countAt(1000));

    // Touch c0 only, making c1 the least recently used.
    var count: usize = 0;
    const touch = (try jar.snapshotHeader(std.testing.allocator, "touch.test", "/", false, 1000, &count)).?;
    std.testing.allocator.free(touch);
    try std.testing.expectEqual(@as(usize, 1), count);

    // Inserting c8 evicts c1 (LRU), not c0.
    const ninth = parse_mod.parseSetCookie("c8=v8; Path=/", 1000, &malformed).?;
    try jar.storeSetCookie("other.test", "/", ninth, 1000);
    try std.testing.expectEqual(@as(usize, 8), jar.countAt(1000));
    try std.testing.expectEqual(@as(usize, 8), jar.entries.items.len);
    const cap_after_evict = jar.entries.capacity;
    try std.testing.expect(cap_after_evict <= 16);
    try std.testing.expect(jar.stats().evicted >= 1);

    const other = (try jar.snapshotHeader(std.testing.allocator, "other.test", "/", false, 1000, &count)).?;
    defer std.testing.allocator.free(other);
    try std.testing.expect(std.mem.indexOf(u8, other, "c1=") == null);
    try std.testing.expect(std.mem.indexOf(u8, other, "c2=") != null);
    try std.testing.expect(std.mem.indexOf(u8, other, "c8=") != null);
    const touch_again = (try jar.snapshotHeader(std.testing.allocator, "touch.test", "/", false, 1000, &count)).?;
    defer std.testing.allocator.free(touch_again);
    try std.testing.expect(std.mem.indexOf(u8, touch_again, "c0=v0") != null);

    // Value cap rejects oversized values without truncating.
    const big = parse_mod.parseSetCookie("big=123456789; Path=/", 1000, &malformed).?;
    try jar.storeSetCookie("cap.test", "/", big, 1000);
    try std.testing.expectEqual(@as(u64, 1), jar.stats().oversized);
    try std.testing.expect(try jar.snapshotHeader(std.testing.allocator, "cap.test", "/", false, 1000, &count) == null);

    // 2000-cookie flood keeps the jar capped and memory bounded.
    var flood = std.ArrayList(u8).init(std.testing.allocator);
    defer flood.deinit();
    try flood.appendSlice("HTTP/1.1 200 OK\r\n");
    for (0..2000) |i| {
        var line_buf: [64]u8 = undefined;
        const line = try std.fmt.bufPrint(&line_buf, "Set-Cookie: f{d}=v; Path=/\r\n", .{i});
        try flood.appendSlice(line);
    }
    try flood.appendSlice("\r\n");
    try jar.storeFromResponse("flood.test", "/", false, flood.items, 1000);
    try std.testing.expectEqual(@as(usize, 8), jar.countAt(1000));
    try std.testing.expect(jar.entries.items.len == 8);
    try std.testing.expectEqual(cap_after_evict, jar.entries.capacity);

    // Reload lowering the cap evicts immediately; disabling stops snapshots.
    jar.configure(.{ .enabled = true, .max_cookies = 3, .max_value_bytes = 8 });
    try std.testing.expectEqual(@as(usize, 3), jar.countAt(1000));
    try std.testing.expect(jar.entries.items.len == 3);
    jar.configure(.{ .enabled = false, .max_cookies = 3, .max_value_bytes = 8 });
    try std.testing.expect(try jar.snapshotHeader(std.testing.allocator, "other.test", "/", false, 1000, &count) == null);

    jar.clear();
    try std.testing.expectEqual(@as(usize, 0), jar.countAt(1000));
}

test "cookies apply: manual Cookie header wins and names are never duplicated" {
    const allocator = std.testing.allocator;

    const no_cookie = "GET / HTTP/1.1\r\nHost: example.com\r\nAccept: */*\r\n\r\n";
    const injected = try apply_mod.applyCookieHeader(allocator, no_cookie, "a=1; b=2");
    defer allocator.free(injected);
    try std.testing.expect(std.mem.indexOf(u8, injected, "Accept: */*\r\nCookie: a=1; b=2\r\n\r\n") != null);
    try std.testing.expectEqualStrings("/", apply_mod.extractRequestPath(no_cookie));
    try std.testing.expectEqualStrings("example.com", apply_mod.extractHost(no_cookie).?);

    const manual = "GET /a HTTP/1.1\r\nHost: example.com\r\nCookie: session=manual; a=mine\r\n\r\n";
    const merged = try apply_mod.applyCookieHeader(allocator, manual, "a=jar; session=jar; b=2");
    defer allocator.free(merged);
    try std.testing.expect(std.mem.indexOf(u8, merged, "Cookie: session=manual; a=mine; b=2\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, merged, "a=jar") == null);
    try std.testing.expect(std.mem.indexOf(u8, merged, "session=jar") == null);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, merged, "a="));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, merged, "session="));

    // All jar names already in manual header => unchanged copy.
    const unchanged = try apply_mod.applyCookieHeader(allocator, manual, "session=jar; a=jar");
    defer allocator.free(unchanged);
    try std.testing.expectEqualStrings(manual, unchanged);
    try std.testing.expectEqual(@as(usize, 2), apply_mod.countPairs("a=1; b=2"));
}

test "cookies jar: formatList redacts values and stats count malformed/out-of-scope" {
    var jar = Jar.init(std.testing.allocator, .{});
    defer jar.deinit();
    var malformed: u64 = 0;
    const sc = parse_mod.parseSetCookie("session=supersecret; Path=/", 1000, &malformed).?;
    try jar.storeSetCookie("example.com", "/", sc, 1000);
    var buf: [512]u8 = undefined;
    const listed = jar.formatList(&buf, "example.com", 1000);
    try std.testing.expect(std.mem.indexOf(u8, listed, "session=***") != null);
    try std.testing.expect(std.mem.indexOf(u8, listed, "supersecret") == null);
    try std.testing.expect(std.mem.indexOf(u8, jar.formatList(&buf, "other.test", 1000), "No cookies") != null);

    jar.noteOutOfScopeResponse("HTTP/1.1 200 OK\r\nSet-Cookie: x=1\r\n\r\n");
    try std.testing.expectEqual(@as(u64, 1), jar.stats().out_of_scope_ignored);
}

test "cookies config: [cookies] parses, validates, and reloads through jar configure" {
    const config_mod = @import("../config/mod.zig");
    const allocator = std.testing.allocator;
    const source =
        "[cookies]\n" ++
        "enabled = true\n" ++
        "max_cookies = 16\n" ++
        "max_value_bytes = 128\n";
    const parsed = config_mod.parseToml(allocator, source);
    switch (parsed) {
        .ok => |cfg_val| {
            var cfg = cfg_val;
            defer cfg.deinit();
            try std.testing.expect(cfg.cookies.enabled);
            try std.testing.expectEqual(@as(u16, 16), cfg.cookies.max_cookies);
            try std.testing.expectEqual(@as(u32, 128), cfg.cookies.max_value_bytes);
            try std.testing.expect(config_mod.validateConfig(&cfg, false) == null);

            cfg.cookies.max_cookies = 0;
            const bad_mc = config_mod.validateConfig(&cfg, false).?;
            try std.testing.expectEqualStrings("cookies.max_cookies", bad_mc.key);
            cfg.cookies.max_cookies = 16;
            cfg.cookies.max_value_bytes = 4097;
            const bad_mv = config_mod.validateConfig(&cfg, false).?;
            try std.testing.expectEqualStrings("cookies.max_value_bytes", bad_mv.key);
        },
        .err => return error.TestUnexpectedResult,
    }

    // Applying a reloaded config to a live jar evicts excess entries now.
    var jar = Jar.init(allocator, .{ .max_cookies = 8, .max_value_bytes = 64 });
    defer jar.deinit();
    var malformed: u64 = 0;
    for (0..5) |i| {
        var buf: [64]u8 = undefined;
        const hdr = try std.fmt.bufPrint(&buf, "c{d}=v; Path=/", .{i});
        try jar.storeSetCookie("reload.test", "/", parse_mod.parseSetCookie(hdr, 1000, &malformed).?, 1000);
    }
    try std.testing.expectEqual(@as(usize, 5), jar.countAt(1000));
    jar.configure(.{ .enabled = true, .max_cookies = 2, .max_value_bytes = 64 });
    try std.testing.expectEqual(@as(usize, 2), jar.countAt(1000));
    jar.configure(.{ .enabled = false, .max_cookies = 2, .max_value_bytes = 64 });
    var count: usize = 0;
    try std.testing.expect(try jar.snapshotHeader(allocator, "reload.test", "/", false, 1000, &count) == null);
}
