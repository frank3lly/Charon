const std = @import("std");
const config_mod = @import("mod.zig");
const Config = config_mod.Config;
const toml = config_mod.toml;
const validate = config_mod.validate;
const load = config_mod.load;
const reload = config_mod.reload;

test "Config: default values match Spec 207 Section 5" {
    const allocator = std.testing.allocator;
    var cfg = try Config.initDefault(allocator);
    defer cfg.deinit();

    try std.testing.expectEqualStrings("127.0.0.1", cfg.proxy.host);
    try std.testing.expectEqual(@as(u16, 8080), cfg.proxy.port);
    try std.testing.expectEqual(@as(u16, 1024), cfg.proxy.max_connections);
    try std.testing.expectEqual(@as(u64, 30000), cfg.proxy.request_timeout_ms);
    try std.testing.expectEqualStrings("", cfg.tls.ca_cert_path);
    try std.testing.expectEqualStrings("", cfg.tls.ca_key_path);
    try std.testing.expectEqual(true, cfg.tls.upstream_verify);
    try std.testing.expectEqual(false, cfg.intercept.enabled);
    try std.testing.expectEqual(@as(u16, 100), cfg.intercept.queue_depth);
    try std.testing.expectEqual(@as(u64, 120000), cfg.intercept.held_timeout_ms);
    try std.testing.expectEqual(@as(usize, 0), cfg.intercept.rules.len);
    try std.testing.expectEqual(@as(u32, 10000), cfg.history.max_exchanges);
    try std.testing.expectEqual(@as(u32, 1048576), cfg.history.max_request_bytes);
    try std.testing.expectEqual(@as(u32, 10485760), cfg.history.max_response_bytes);
    try std.testing.expectEqual(@as(u8, 8), cfg.repeater.max_tabs);
    try std.testing.expectEqual(@as(u8, 50), cfg.repeater.history_per_tab);
    try std.testing.expectEqual(@as(u64, 30000), cfg.repeater.send_timeout_ms);
    try std.testing.expectEqual(false, cfg.repeater.follow_redirects);
    try std.testing.expectEqualStrings("default", cfg.ui.theme);
    try std.testing.expectEqual(@as(u16, 100), cfg.ui.compact_width);
    try std.testing.expectEqual(@as(u16, 60), cfg.ui.minimum_width);
    try std.testing.expectEqual(@as(u16, 18), cfg.ui.minimum_height);
    try std.testing.expectEqualStrings("#101218", &cfg.ui.colors.bg);
    try std.testing.expectEqualStrings("#171a22", &cfg.ui.colors.panel);
    try std.testing.expectEqualStrings("#3a4050", &cfg.ui.colors.border);
    try std.testing.expectEqualStrings("#d19a66", &cfg.ui.colors.border_focus);
    try std.testing.expectEqualStrings("#d8dee9", &cfg.ui.colors.text);
    try std.testing.expectEqualStrings("#7f8799", &cfg.ui.colors.text_muted);
    try std.testing.expectEqualStrings("#d19a66", &cfg.ui.colors.accent);
    try std.testing.expectEqualStrings("#98c379", &cfg.ui.colors.success);
    try std.testing.expectEqualStrings("#e5c07b", &cfg.ui.colors.warning);
    try std.testing.expectEqualStrings("#e06c75", &cfg.ui.colors.error_color);
    try std.testing.expectEqualStrings("#2b303b", &cfg.ui.colors.selection_bg);
    try std.testing.expectEqualStrings("#ffffff", &cfg.ui.colors.selection_text);
    try std.testing.expectEqual(config_mod.model.ExportFormat.har, cfg.export_config.default_format);
    try std.testing.expectEqual(@as(usize, 0), cfg.scope.include.len);
    try std.testing.expectEqual(@as(usize, 0), cfg.scope.exclude.len);
    try std.testing.expectEqualStrings("wordlist", cfg.fuzzer.payload_kind);
    try std.testing.expectEqualStrings("", cfg.fuzzer.wordlist_path);
    try std.testing.expectEqual(@as(i64, 0), cfg.fuzzer.numeric_start);
    try std.testing.expectEqual(@as(i64, 100), cfg.fuzzer.numeric_end);
    try std.testing.expectEqual(@as(i64, 1), cfg.fuzzer.numeric_step);
    try std.testing.expectEqualStrings("abcdefghijklmnopqrstuvwxyz0123456789", cfg.fuzzer.charset);
    try std.testing.expectEqual(@as(u8, 1), cfg.fuzzer.min_length);
    try std.testing.expectEqual(@as(u8, 4), cfg.fuzzer.max_length);
}

test "Config: TOML parser handles [fuzzer] table and signed integers" {
    const allocator = std.testing.allocator;
    const doc =
        \\# Fuzzer config
        \\[fuzzer]
        \\payload_kind = "numeric"
        \\numeric_start = -50
        \\numeric_end = 50
        \\numeric_step = 5
        \\charset = "0123456789ABCDEF"
        \\min_length = 2
        \\max_length = 8
    ;

    const res = toml.parseToml(allocator, doc);
    switch (res) {
        .ok => |*cfg| {
            var c = cfg.*;
            defer c.deinit();
            try std.testing.expectEqualStrings("numeric", c.fuzzer.payload_kind);
            try std.testing.expectEqual(@as(i64, -50), c.fuzzer.numeric_start);
            try std.testing.expectEqual(@as(i64, 50), c.fuzzer.numeric_end);
            try std.testing.expectEqual(@as(i64, 5), c.fuzzer.numeric_step);
            try std.testing.expectEqualStrings("0123456789ABCDEF", c.fuzzer.charset);
            try std.testing.expectEqual(@as(u8, 2), c.fuzzer.min_length);
            try std.testing.expectEqual(@as(u8, 8), c.fuzzer.max_length);
            try std.testing.expect(validate.validateConfig(&c, false) == null);
        },
        .err => |e| {
            std.debug.print("Parse error: {d}:{d} {s}\n", .{ e.line, e.col, e.message });
            return error.TestUnexpectedResult;
        },
    }
}

test "Config: TOML parser handles basic strings, escapes, and surrogates" {
    const allocator = std.testing.allocator;
    const doc =
        \\# Sample TOML config
        \\[proxy]
        \\host = "0.0.0.0"
        \\port = 9090
        \\max_connections = 500
        \\
        \\[intercept]
        \\enabled = true
        \\
        \\[[intercept.rules]]
        \\enabled = true
        \\host = "example.com"
        \\path = "/api/.*"
        \\methods = ["GET", "POST", ]
        \\content_types = ['application/json']
        \\
        \\[export]
        \\default_format = "jsonl"
    ;

    const res = toml.parseToml(allocator, doc);
    switch (res) {
        .ok => |*cfg| {
            var c = cfg.*;
            defer c.deinit();
            try std.testing.expectEqualStrings("0.0.0.0", c.proxy.host);
            try std.testing.expectEqual(@as(u16, 9090), c.proxy.port);
            try std.testing.expectEqual(@as(u16, 500), c.proxy.max_connections);
            try std.testing.expectEqual(true, c.intercept.enabled);
            try std.testing.expectEqual(@as(usize, 1), c.intercept.rules.len);
            try std.testing.expectEqualStrings("example.com", c.intercept.rules[0].host);
            try std.testing.expectEqualStrings("/api/.*", c.intercept.rules[0].path);
            try std.testing.expectEqual(@as(usize, 2), c.intercept.rules[0].methods.len);
            try std.testing.expectEqualStrings("GET", c.intercept.rules[0].methods[0]);
            try std.testing.expectEqualStrings("POST", c.intercept.rules[0].methods[1]);
            try std.testing.expectEqual(@as(usize, 1), c.intercept.rules[0].content_types.len);
            try std.testing.expectEqualStrings("application/json", c.intercept.rules[0].content_types[0]);
            try std.testing.expectEqual(config_mod.model.ExportFormat.jsonl, c.export_config.default_format);
        },
        .err => |e| {
            std.debug.print("Parse error: {d}:{d} {s}\n", .{ e.line, e.col, e.message });
            return error.TestUnexpectedResult;
        },
    }
}

test "Config: surrogate escape combination and rejection" {
    const allocator = std.testing.allocator;
    // Valid surrogate pair for musical G clef U+1D11E: \uD834\uDD1E
    const valid_doc =
        \\[proxy]
        \\host = "\uD834\uDD1E"
    ;
    const res1 = toml.parseToml(allocator, valid_doc);
    switch (res1) {
        .ok => |*cfg| {
            var c = cfg.*;
            defer c.deinit();
            // UTF-8 bytes for U+1D11E: 0xF0, 0x9D, 0x84, 0x9E
            try std.testing.expectEqualStrings("\u{1D11E}", c.proxy.host);
        },
        .err => return error.TestUnexpectedResult,
    }

    // Isolated high surrogate
    const invalid_doc1 =
        \\[proxy]
        \\host = "\uD834 abc"
    ;
    const res2 = toml.parseToml(allocator, invalid_doc1);
    try std.testing.expect(res2 == .err);

    // Isolated low surrogate
    const invalid_doc2 =
        \\[proxy]
        \\host = "\uDD1E"
    ;
    const res3 = toml.parseToml(allocator, invalid_doc2);
    try std.testing.expect(res3 == .err);
}

test "Config: TOML parser rejects unknown tables, keys, and dotted assignment keys" {
    const allocator = std.testing.allocator;

    const bad_table =
        \\[unknown_section]
        \\foo = "bar"
    ;
    const res1 = toml.parseToml(allocator, bad_table);
    try std.testing.expect(res1 == .err);

    const bad_key =
        \\[proxy]
        \\unknown_key = 123
    ;
    const res2 = toml.parseToml(allocator, bad_key);
    try std.testing.expect(res2 == .err);

    const dotted_lhs =
        \\[proxy]
        \\a.b = 123
    ;
    const res3 = toml.parseToml(allocator, dotted_lhs);
    try std.testing.expect(res3 == .err);
}

test "Config: validation limits" {
    const allocator = std.testing.allocator;
    var cfg = try Config.initDefault(allocator);
    defer cfg.deinit();

    // Default configuration must pass validation without fs checks
    try std.testing.expect(validate.validateConfig(&cfg, false) == null);

    // Invalid port 0
    cfg.proxy.port = 0;
    try std.testing.expect(validate.validateConfig(&cfg, false) != null);
    cfg.proxy.port = 8080;

    // Timeout out of range
    cfg.proxy.request_timeout_ms = 50;
    try std.testing.expect(validate.validateConfig(&cfg, false) != null);
    cfg.proxy.request_timeout_ms = 30000;

    // History response < request bytes
    cfg.history.max_request_bytes = 100000;
    cfg.history.max_response_bytes = 50000;
    try std.testing.expect(validate.validateConfig(&cfg, false) != null);
    cfg.history.max_response_bytes = 200000;
    try std.testing.expect(validate.validateConfig(&cfg, false) == null);

    // Color validation
    cfg.ui.colors.bg = "#12345Z".*;
    try std.testing.expect(validate.validateConfig(&cfg, false) != null);
    cfg.ui.colors.bg = "#101218".*;
    try std.testing.expect(validate.validateConfig(&cfg, false) == null);
}

test "Config: CLI flags precedence and error handling" {
    const allocator = std.testing.allocator;

    // Valid CLI parsing
    const args1 = [_][]const u8{ "--port", "9999", "--host", "0.0.0.0", "--intercept" };
    const flags1 = try load.parseCliArgs(&args1);
    try std.testing.expectEqual(@as(?u16, 9999), flags1.port);
    try std.testing.expectEqualStrings("0.0.0.0", flags1.host.?);
    try std.testing.expectEqual(@as(?bool, true), flags1.intercept);

    var cfg = try Config.initDefault(allocator);
    defer cfg.deinit();
    try load.applyCliOverrides(allocator, &cfg, flags1);
    try std.testing.expectEqual(@as(u16, 9999), cfg.proxy.port);
    try std.testing.expectEqualStrings("0.0.0.0", cfg.proxy.host);
    try std.testing.expectEqual(true, cfg.intercept.enabled);

    // Conflicting intercept flags
    const args_conflict = [_][]const u8{ "--intercept", "--no-intercept" };
    try std.testing.expectError(error.ConflictingInterceptFlags, load.parseCliArgs(&args_conflict));

    // Duplicate flag
    const args_dup = [_][]const u8{ "--port", "8080", "--port", "9090" };
    try std.testing.expectError(error.DuplicateFlag, load.parseCliArgs(&args_dup));

    // Unknown flag
    const args_unknown = [_][]const u8{ "--bogus" };
    try std.testing.expectError(error.UnknownFlag, load.parseCliArgs(&args_unknown));
}

test "Config: reload capacity checks and CA path immutability" {
    const allocator = std.testing.allocator;
    const ctx = reload.ReloadContext{
        .current_session_count = 500,
        .current_held_intercept_count = 10,
        .current_repeater_tabs_count = 5,
        .max_history_in_any_tab = 20,
        .current_connections = 10,
        .current_ca_cert_path = "",
        .current_ca_key_path = "",
        .current_host = "127.0.0.1",
        .current_port = 8080,
    };

    // Candidate with capacity shrink below current sessions
    const shrink_doc =
        \\[history]
        \\max_exchanges = 100
    ;
    const tmp_path = "/tmp/charon_test_reload_shrink.toml";
    {
        var f = try std.fs.cwd().createFile(tmp_path, .{});
        try f.writeAll(shrink_doc);
        f.close();
    }
    defer std.fs.cwd().deleteFile(tmp_path) catch {};

    const res = reload.prepareReload(allocator, tmp_path, load.CliFlags{}, ctx);
    switch (res) {
        .ok => |*c| {
            var cand = c.*;
            cand.deinit();
            return error.TestUnexpectedResult;
        },
        .err => |msg| {
            try std.testing.expectEqualStrings("Cannot decrease session capacity below current count", msg);
        },
    }
}

test "Config: Stage-200 migration aliases and duplicate detection" {
    const allocator = std.testing.allocator;

    // 1. Valid migration aliases in [ui.colors]
    const valid_doc =
        \\[ui]
        \\theme = "dark"
        \\color_mode = "ansi256"
        \\
        \\[ui.colors]
        \\surface = "#112233"
        \\accent_strong = "#445566"
        \\muted = "#778899"
        \\danger = "#aabbcc"
        \\selection = "#ddeeff"
    ;
    const res = toml.parseToml(allocator, valid_doc);
    switch (res) {
        .ok => |*cfg| {
            var c = cfg.*;
            defer c.deinit();
            try std.testing.expectEqualStrings("#112233", &c.ui.colors.surface);
            try std.testing.expectEqualStrings("#112233", &c.ui.colors.panel);
            try std.testing.expectEqualStrings("#445566", &c.ui.colors.accent_strong);
            try std.testing.expectEqualStrings("#445566", &c.ui.colors.border_focus);
            try std.testing.expectEqualStrings("#778899", &c.ui.colors.muted);
            try std.testing.expectEqualStrings("#778899", &c.ui.colors.text_muted);
            try std.testing.expectEqualStrings("#aabbcc", &c.ui.colors.danger);
            try std.testing.expectEqualStrings("#aabbcc", &c.ui.colors.error_color);
            try std.testing.expectEqualStrings("#ddeeff", &c.ui.colors.selection);
            try std.testing.expectEqualStrings("#ddeeff", &c.ui.colors.selection_bg);
            try std.testing.expect(validate.validateConfig(&c, false) == null);
        },
        .err => return error.TestUnexpectedResult,
    }

    // 2. Duplicate old and new alias collision: panel and surface
    const dup_doc =
        \\[ui.colors]
        \\panel = "#111111"
        \\surface = "#222222"
    ;
    const dup_res = toml.parseToml(allocator, dup_doc);
    switch (dup_res) {
        .ok => |*c| {
            var cand = c.*;
            cand.deinit();
            return error.TestUnexpectedResult;
        },
        .err => |e| {
            try std.testing.expect(std.mem.containsAtLeast(u8, e.message, 1, "Duplicate color key"));
        },
    }
}

test "Config: Custom themes parsing and validation" {
    const allocator = std.testing.allocator;

    const doc =
        \\[ui]
        \\theme = "ocean"
        \\color_mode = "truecolor"
        \\
        \\[ui.themes.ocean]
        \\extends = "dark"
        \\
        \\[ui.themes.ocean.colors]
        \\bg = "#001018"
        \\accent = "#22aacc"
    ;

    const res = toml.parseToml(allocator, doc);
    switch (res) {
        .ok => |*cfg| {
            var c = cfg.*;
            defer c.deinit();
            try std.testing.expectEqualStrings("ocean", c.ui.theme);
            try std.testing.expectEqualStrings("truecolor", c.ui.color_mode);
            try std.testing.expectEqual(@as(usize, 1), c.ui.custom_themes.len);
            try std.testing.expectEqualStrings("ocean", c.ui.custom_themes[0].name);
            try std.testing.expectEqualStrings("dark", c.ui.custom_themes[0].extends);
            try std.testing.expectEqualStrings("#001018", &c.ui.custom_themes[0].colors[0].?);
            try std.testing.expect(validate.validateConfig(&c, false) == null);
        },
        .err => return error.TestUnexpectedResult,
    }

    // Validation failures:
    var default_cfg = try Config.initDefault(allocator);
    defer default_cfg.deinit();

    // 1. Reserved theme name
    var reserved_ct = [1]config_mod.model.CustomThemeConfig{.{
        .name = @constCast("gruvbox"),
        .extends = @constCast("dark"),
    }};
    default_cfg.ui.custom_themes = &reserved_ct;
    try std.testing.expect(validate.validateConfig(&default_cfg, false) != null);

    // 2. Invalid theme name (uppercase / special char)
    var invalid_name_ct = [1]config_mod.model.CustomThemeConfig{.{
        .name = @constCast("OceanTheme"),
        .extends = @constCast("dark"),
    }};
    default_cfg.ui.custom_themes = &invalid_name_ct;
    try std.testing.expect(validate.validateConfig(&default_cfg, false) != null);

    // 3. Invalid extends (custom-to-custom or unknown)
    var invalid_ext_ct = [1]config_mod.model.CustomThemeConfig{.{
        .name = @constCast("ocean"),
        .extends = @constCast("nord"),
    }};
    default_cfg.ui.custom_themes = &invalid_ext_ct;
    try std.testing.expect(validate.validateConfig(&default_cfg, false) != null);

    // 4. Invalid hex color
    var invalid_hex_ct = [1]config_mod.model.CustomThemeConfig{.{
        .name = @constCast("ocean"),
        .extends = @constCast("dark"),
        .colors = [_]?[7]u8{ "#0011ZZ".* } ++ [_]?[7]u8{null} ** 21,
    }};
    default_cfg.ui.custom_themes = &invalid_hex_ct;
    try std.testing.expect(validate.validateConfig(&default_cfg, false) != null);

    // Reset custom themes
    default_cfg.ui.custom_themes = &.{};
}
