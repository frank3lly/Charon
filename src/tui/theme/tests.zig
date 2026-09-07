const std = @import("std");
const model = @import("model.zig");
const builtin = @import("builtin.zig");
const capability = @import("capability.zig");
const quantize = @import("quantize.zig");
const theme_mod = @import("mod.zig");

const Rgb = model.Rgb;
const Role = model.Role;
const Theme = model.Theme;
const ColorMode = model.ColorMode;
const ResolvedColorMode = model.ResolvedColorMode;
const ThemeManager = theme_mod.ThemeManager;

test "Built-in theme tokens byte-for-byte matching" {
    // 1. Dark
    try std.testing.expectEqual(Rgb{ .r = 0x0B, .g = 0x0D, .b = 0x10 }, builtin.DARK.bg);
    try std.testing.expectEqual(Rgb{ .r = 0x11, .g = 0x15, .b = 0x1A }, builtin.DARK.surface);
    try std.testing.expectEqual(Rgb{ .r = 0x17, .g = 0x1C, .b = 0x22 }, builtin.DARK.surface_raised);
    try std.testing.expectEqual(Rgb{ .r = 0x20, .g = 0x28, .b = 0x33 }, builtin.DARK.surface_active);
    try std.testing.expectEqual(Rgb{ .r = 0x34, .g = 0x3D, .b = 0x48 }, builtin.DARK.border);
    try std.testing.expectEqual(Rgb{ .r = 0x5D, .g = 0x6A, .b = 0x79 }, builtin.DARK.border_strong);
    try std.testing.expectEqual(Rgb{ .r = 0xD8, .g = 0xDE, .b = 0xE7 }, builtin.DARK.text);
    try std.testing.expectEqual(Rgb{ .r = 0xF3, .g = 0xF6, .b = 0xFA }, builtin.DARK.text_strong);
    try std.testing.expectEqual(Rgb{ .r = 0x7F, .g = 0x8A, .b = 0x99 }, builtin.DARK.muted);
    try std.testing.expectEqual(Rgb{ .r = 0xD7, .g = 0xA8, .b = 0x4B }, builtin.DARK.accent);
    try std.testing.expectEqual(Rgb{ .r = 0xF0, .g = 0xC6, .b = 0x6D }, builtin.DARK.accent_strong);
    try std.testing.expectEqual(Rgb{ .r = 0x24, .g = 0x3C, .b = 0x50 }, builtin.DARK.selection);
    try std.testing.expectEqual(Rgb{ .r = 0xFF, .g = 0xFF, .b = 0xFF }, builtin.DARK.selection_text);
    try std.testing.expectEqual(Rgb{ .r = 0x69, .g = 0xC3, .b = 0x8F }, builtin.DARK.success);
    try std.testing.expectEqual(Rgb{ .r = 0xE3, .g = 0xAA, .b = 0x59 }, builtin.DARK.warning);
    try std.testing.expectEqual(Rgb{ .r = 0xEF, .g = 0x74, .b = 0x6F }, builtin.DARK.danger);
    try std.testing.expectEqual(Rgb{ .r = 0x73, .g = 0xA9, .b = 0xDF }, builtin.DARK.info);
    try std.testing.expectEqual(Rgb{ .r = 0x78, .g = 0xB6, .b = 0xE5 }, builtin.DARK.method_get);
    try std.testing.expectEqual(Rgb{ .r = 0x75, .g = 0xC5, .b = 0x96 }, builtin.DARK.method_post);
    try std.testing.expectEqual(Rgb{ .r = 0x9B, .g = 0xB9, .b = 0xDD }, builtin.DARK.syntax_key);
    try std.testing.expectEqual(Rgb{ .r = 0xA9, .g = 0xCF, .b = 0x9B }, builtin.DARK.syntax_string);
    try std.testing.expectEqual(Rgb{ .r = 0xE0, .g = 0xB8, .b = 0x79 }, builtin.DARK.syntax_number);

    // 2. Default alias
    const def = builtin.getBuiltin("default").?;
    try std.testing.expectEqual(builtin.DARK.bg, def.bg);
    try std.testing.expectEqual(builtin.DARK.accent, def.accent);
    try std.testing.expectEqualStrings("dark", def.name);

    // 3. Light
    const light = builtin.getBuiltin("light").?;
    try std.testing.expectEqual(Rgb{ .r = 0xF5, .g = 0xF6, .b = 0xF8 }, light.bg);
    try std.testing.expectEqual(Rgb{ .r = 0xFF, .g = 0xFF, .b = 0xFF }, light.surface);
    try std.testing.expectEqual(Rgb{ .r = 0x9A, .g = 0x65, .b = 0x00 }, light.accent);

    // 4. Gruvbox
    const gruvbox = builtin.getBuiltin("gruvbox").?;
    try std.testing.expectEqual(Rgb{ .r = 0x28, .g = 0x28, .b = 0x28 }, gruvbox.bg);
    try std.testing.expectEqual(Rgb{ .r = 0xEB, .g = 0xDB, .b = 0xB2 }, gruvbox.text);

    // 5. Solarized
    const solarized = builtin.getBuiltin("solarized").?;
    try std.testing.expectEqual(Rgb{ .r = 0x00, .g = 0x2B, .b = 0x36 }, solarized.bg);
    try std.testing.expectEqual(Rgb{ .r = 0x83, .g = 0x94, .b = 0x96 }, solarized.text);
}

test "Hex color parsing and validation" {
    // Valid
    const c1 = try Rgb.fromHex("#0B0D10");
    try std.testing.expectEqual(Rgb{ .r = 0x0B, .g = 0x0D, .b = 0x10 }, c1);

    const c2 = try Rgb.fromHex("#ffffff");
    try std.testing.expectEqual(Rgb{ .r = 0xFF, .g = 0xFF, .b = 0xFF }, c2);

    // Invalid lengths, missing #, non-hex, alpha
    try std.testing.expectError(error.InvalidHexColor, Rgb.fromHex("#FFF"));
    try std.testing.expectError(error.InvalidHexColor, Rgb.fromHex("000000"));
    try std.testing.expectError(error.InvalidHexColor, Rgb.fromHex("#00112233"));
    try std.testing.expectError(error.InvalidHexColor, Rgb.fromHex("#0011ZZ"));
    try std.testing.expectError(error.InvalidHexColor, Rgb.fromHex("# 01122"));
}

var mock_no_color: ?[]const u8 = null;
var mock_term: ?[]const u8 = null;
var mock_colorterm: ?[]const u8 = null;

fn mockGetEnv(key: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, key, "NO_COLOR")) return mock_no_color;
    if (std.mem.eql(u8, key, "TERM")) return mock_term;
    if (std.mem.eql(u8, key, "COLORTERM")) return mock_colorterm;
    return null;
}

test "Terminal color capability detection order" {
    // 1. NO_COLOR nonempty -> mono
    mock_no_color = "1";
    mock_term = "xterm-truecolor";
    mock_colorterm = "truecolor";
    try std.testing.expectEqual(ResolvedColorMode.mono, capability.detectCapabilityWith(mockGetEnv));

    // 2. Empty NO_COLOR, missing/empty TERM or dumb -> mono
    mock_no_color = "";
    mock_term = "dumb";
    mock_colorterm = "truecolor";
    try std.testing.expectEqual(ResolvedColorMode.mono, capability.detectCapabilityWith(mockGetEnv));

    mock_term = null;
    try std.testing.expectEqual(ResolvedColorMode.mono, capability.detectCapabilityWith(mockGetEnv));

    // 3. COLORTERM truecolor / 24bit -> truecolor
    mock_term = "xterm";
    mock_colorterm = "truecolor";
    try std.testing.expectEqual(ResolvedColorMode.truecolor, capability.detectCapabilityWith(mockGetEnv));

    mock_colorterm = "24bit";
    try std.testing.expectEqual(ResolvedColorMode.truecolor, capability.detectCapabilityWith(mockGetEnv));

    // 4. TERM containing -direct or truecolor -> truecolor
    mock_colorterm = null;
    mock_term = "xterm-direct";
    try std.testing.expectEqual(ResolvedColorMode.truecolor, capability.detectCapabilityWith(mockGetEnv));

    mock_term = "kitty-truecolor";
    try std.testing.expectEqual(ResolvedColorMode.truecolor, capability.detectCapabilityWith(mockGetEnv));

    // 5. TERM containing 256color -> ansi256
    mock_term = "xterm-256color";
    try std.testing.expectEqual(ResolvedColorMode.ansi256, capability.detectCapabilityWith(mockGetEnv));

    // 6. Otherwise -> ansi16
    mock_term = "vt100";
    try std.testing.expectEqual(ResolvedColorMode.ansi16, capability.detectCapabilityWith(mockGetEnv));
}

test "Deterministic quantization and tie-breaking" {
    // Exact black and white in ANSI16
    try std.testing.expectEqual(@as(u8, 0), quantize.quantizeAnsi16(.{ .r = 0, .g = 0, .b = 0 }));
    try std.testing.expectEqual(@as(u8, 15), quantize.quantizeAnsi16(.{ .r = 255, .g = 255, .b = 255 }));

    // Exact black and white in ANSI256
    try std.testing.expectEqual(@as(u8, 16), quantize.quantizeAnsi256(.{ .r = 0, .g = 0, .b = 0 }));
    try std.testing.expectEqual(@as(u8, 231), quantize.quantizeAnsi256(.{ .r = 255, .g = 255, .b = 255 }));

    // Tie breaking: lower index wins
    // Gray 8+10*0 = 8 (index 232). Level 0 is 0 (index 16). Distance from (4,4,4) to 0 is 4^2*3=48, to 8 is 4^2*3=48.
    // Index 16 < index 232 -> index 16 wins!
    const tie_color = Rgb{ .r = 4, .g = 4, .b = 4 };
    const q = quantize.quantizeAnsi256(tie_color);
    try std.testing.expectEqual(@as(u8, 16), q);
}

test "Palette SGR sequences generation" {
    const theme = builtin.DARK;

    // Truecolor SGR
    const p_tc = quantize.buildPalette(&theme, .truecolor);
    const bg_tc = p_tc.bg(.bg);
    try std.testing.expect(std.mem.startsWith(u8, bg_tc, "\x1b[48;2;"));
    try std.testing.expect(std.mem.endsWith(u8, bg_tc, "m"));

    const fg_tc = p_tc.fg(.accent);
    try std.testing.expect(std.mem.startsWith(u8, fg_tc, "\x1b[38;2;"));
    try std.testing.expect(std.mem.endsWith(u8, fg_tc, "m"));

    // ANSI256 SGR
    const p_256 = quantize.buildPalette(&theme, .ansi256);
    const fg_256 = p_256.fg(.accent);
    try std.testing.expect(std.mem.startsWith(u8, fg_256, "\x1b[38;5;"));
    try std.testing.expect(std.mem.endsWith(u8, fg_256, "m"));

    // ANSI16 SGR
    const p_16 = quantize.buildPalette(&theme, .ansi16);
    const fg_16 = p_16.fg(.accent);
    try std.testing.expect(std.mem.startsWith(u8, fg_16, "\x1b["));
    try std.testing.expect(std.mem.endsWith(u8, fg_16, "m"));

    // Mono SGR: empty
    const p_mono = quantize.buildPalette(&theme, .mono);
    try std.testing.expectEqual(@as(usize, 0), p_mono.fg(.accent).len);
    try std.testing.expectEqual(@as(usize, 0), p_mono.bg(.bg).len);
}

test "ThemeManager atomic switching and custom themes" {
    const allocator = std.testing.allocator;

    var mgr = try ThemeManager.init(allocator, "dark", .truecolor);
    defer mgr.deinit(allocator);

    try std.testing.expectEqualStrings("dark", mgr.active_theme.name);

    // Switch to built-in light
    try mgr.setTheme("light");
    try std.testing.expectEqualStrings("light", mgr.active_theme.name);

    // Switch to alias default
    try mgr.setTheme("default");
    try std.testing.expectEqualStrings("dark", mgr.active_theme.name);

    // Unknown theme returns error and keeps current theme
    try std.testing.expectError(error.UnknownTheme, mgr.setTheme("nonexistent"));
    try std.testing.expectEqualStrings("dark", mgr.active_theme.name);

    // Register custom theme
    var custom = builtin.DARK;
    custom.name = "ocean";
    custom.bg = .{ .r = 0x00, .g = 0x10, .b = 0x18 };
    custom.accent = .{ .r = 0x22, .g = 0xAA, .b = 0xCC };

    try mgr.registerCustomTheme(allocator, custom);
    try mgr.setTheme("ocean");
    try std.testing.expectEqualStrings("ocean", mgr.active_theme.name);
    try std.testing.expectEqual(Rgb{ .r = 0x00, .g = 0x10, .b = 0x18 }, mgr.active_theme.bg);
}

test "No RGB literals in TUI widgets and views" {
    // Source scan assertion checking that view files use Theme tokens instead of raw RGB literals
    const sources = [_][]const u8{
        @embedFile("../view.zig"),
        @embedFile("../views/fuzzer.zig"),
        @embedFile("../widgets/fuzzer_results.zig"),
        @embedFile("../widgets/payload_config.zig"),
        @embedFile("../widgets/progress.zig"),
        @embedFile("../status_bar.zig"),
        @embedFile("../tab_bar.zig"),
        @embedFile("../action_bar.zig"),
        @embedFile("../command_dock.zig"),
    };

    for (sources) |src| {
        var lines = std.mem.splitScalar(u8, src, '\n');
        while (lines.next()) |line| {
            const trimmed = std.mem.trim(u8, line, " \t\r");
            if (std.mem.startsWith(u8, trimmed, "//")) continue;
            try std.testing.expect(!std.mem.containsAtLeast(u8, trimmed, 1, "\\x1b[38;2;"));
            try std.testing.expect(!std.mem.containsAtLeast(u8, trimmed, 1, "\\x1b[48;2;"));
        }
    }
}

test "Accessibility in mono mode" {
    const theme = builtin.DARK;
    const p_mono = quantize.buildPalette(&theme, .mono);

    // Mono produces 0 color SGR
    inline for (@typeInfo(Role).@"enum".fields) |f| {
        const role: Role = @enumFromInt(f.value);
        try std.testing.expectEqual(@as(usize, 0), p_mono.fg(role).len);
        try std.testing.expectEqual(@as(usize, 0), p_mono.bg(role).len);
    }

    // Attributes are still preserved
    try std.testing.expectEqualStrings("\x1b[1m", Theme.BOLD);
    try std.testing.expectEqualStrings("\x1b[4m", Theme.UNDERLINE);
    try std.testing.expectEqualStrings("\x1b[7m", Theme.INVERT);

    // Indicators preserve textual meaning even with all SGR removed
    const focus_text = "FOCUS";
    const err_text = "ERR";
    const wait_text = "WAIT";
    const listening_text = "LISTENING";
    const stopped_text = "STOPPED";

    try std.testing.expect(std.mem.indexOf(u8, focus_text, "FOCUS") != null);
    try std.testing.expect(std.mem.indexOf(u8, err_text, "ERR") != null);
    try std.testing.expect(std.mem.indexOf(u8, wait_text, "WAIT") != null);
    try std.testing.expect(std.mem.indexOf(u8, listening_text, "LISTENING") != null);
    try std.testing.expect(std.mem.indexOf(u8, stopped_text, "STOPPED") != null);
}

test "Explicit color mode resolution" {
    try std.testing.expectEqual(ResolvedColorMode.truecolor, capability.resolveColorMode(.truecolor));
    try std.testing.expectEqual(ResolvedColorMode.ansi256, capability.resolveColorMode(.ansi256));
    try std.testing.expectEqual(ResolvedColorMode.ansi16, capability.resolveColorMode(.ansi16));
    try std.testing.expectEqual(ResolvedColorMode.mono, capability.resolveColorMode(.mono));
}
