const std = @import("std");

pub const model = @import("model.zig");
pub const builtin = @import("builtin.zig");
pub const capability = @import("capability.zig");
pub const quantize = @import("quantize.zig");

pub const Rgb = model.Rgb;
pub const Role = model.Role;
pub const Theme = model.Theme;
pub const ColorMode = model.ColorMode;
pub const ResolvedColorMode = model.ResolvedColorMode;

pub const DARK = builtin.DARK;
pub const LIGHT = builtin.LIGHT;
pub const GRUVBOX = builtin.GRUVBOX;
pub const SOLARIZED = builtin.SOLARIZED;
pub const getBuiltin = builtin.getBuiltin;
pub const isReservedName = builtin.isReservedName;

pub const detectCapability = capability.detectCapability;
pub const resolveColorMode = capability.resolveColorMode;
pub const detectCapabilityWith = capability.detectCapabilityWith;
pub const resolveColorModeWith = capability.resolveColorModeWith;

pub const quantizeAnsi256 = quantize.quantizeAnsi256;
pub const quantizeAnsi16 = quantize.quantizeAnsi16;
pub const Palette = quantize.Palette;
pub const buildPalette = quantize.buildPalette;

pub const ThemeManager = struct {
    active_theme: Theme,
    active_palette: Palette,
    active_mode: ResolvedColorMode,
    configured_mode: ColorMode,
    custom_themes: std.ArrayListUnmanaged(Theme),
    custom_names: std.ArrayListUnmanaged([]u8),

    pub fn init(
        allocator: std.mem.Allocator,
        initial_theme_name: ?[]const u8,
        initial_mode: ?ColorMode,
    ) !ThemeManager {
        _ = allocator;
        const cfg_mode = initial_mode orelse .auto;
        const res_mode = resolveColorMode(cfg_mode);

        const th_name = initial_theme_name orelse "dark";
        const theme = getBuiltin(th_name) orelse DARK;
        const palette = buildPalette(&theme, res_mode);

        return ThemeManager{
            .active_theme = theme,
            .active_palette = palette,
            .active_mode = res_mode,
            .configured_mode = cfg_mode,
            .custom_themes = .{},
            .custom_names = .{},
        };
    }

    pub fn deinit(self: *ThemeManager, allocator: std.mem.Allocator) void {
        for (self.custom_names.items) |name| {
            allocator.free(name);
        }
        self.custom_names.deinit(allocator);
        self.custom_themes.deinit(allocator);
    }

    pub fn getTheme(self: *const ThemeManager, name: []const u8) ?Theme {
        if (getBuiltin(name)) |t| return t;
        for (self.custom_themes.items) |t| {
            if (std.mem.eql(u8, t.name, name)) return t;
        }
        return null;
    }

    pub fn registerCustomTheme(self: *ThemeManager, allocator: std.mem.Allocator, theme: Theme) !void {
        if (self.custom_themes.items.len >= 16) {
            return error.TooManyCustomThemes;
        }
        const owned_name = try allocator.dupe(u8, theme.name);
        errdefer allocator.free(owned_name);

        var copy = theme;
        copy.name = owned_name;

        try self.custom_names.append(allocator, owned_name);
        try self.custom_themes.append(allocator, copy);
    }

    pub fn setTheme(self: *ThemeManager, name: []const u8) !void {
        const theme = self.getTheme(name) orelse return error.UnknownTheme;
        const palette = buildPalette(&theme, self.active_mode);
        self.active_theme = theme;
        self.active_palette = palette;
    }

    pub fn setColorMode(self: *ThemeManager, mode: ColorMode) void {
        const res_mode = resolveColorMode(mode);
        const palette = buildPalette(&self.active_theme, res_mode);
        self.configured_mode = mode;
        self.active_mode = res_mode;
        self.active_palette = palette;
    }
};

// Global default theme instance for static/uncoordinated references
pub const DEFAULT_THEME = DARK;
pub const DEFAULT_PALETTE = quantize.buildPalette(&DARK, .truecolor);

// Direct ANSI sequence aliases matching Theme semantic tokens
pub const RESET = "\x1b[0m";
pub const BOLD = "\x1b[1m";
pub const UNDERLINE = "\x1b[4m";
pub const DIM = "\x1b[2m";
pub const INVERT = "\x1b[7m";

pub const BG = "\x1b[48;2;11;13;16m";
pub const SURFACE = "\x1b[48;2;17;21;26m";
pub const SURFACE_RAISED = "\x1b[48;2;23;28;34m";
pub const SURFACE_ACTIVE = "\x1b[48;2;32;40;51m";
pub const SELECTION_BG = "\x1b[48;2;36;60;80m";
pub const ACCENT_BG = "\x1b[48;2;215;168;75m";
pub const INFO_BG = "\x1b[48;2;115;169;223m";

pub const FG_TEXT = "\x1b[38;2;216;222;231m";
pub const FG_TEXT_STRONG = "\x1b[38;2;243;246;250m";
pub const FG_MUTED = "\x1b[38;2;127;138;153m";
pub const FG_ACCENT = "\x1b[38;2;215;168;75m";
pub const FG_ACCENT_STRONG = "\x1b[38;2;240;198;109m";
pub const FG_SUCCESS = "\x1b[38;2;105;195;143m";
pub const FG_WARNING = "\x1b[38;2;227;170;89m";
pub const FG_DANGER = "\x1b[38;2;239;116;111m";
pub const FG_INFO = "\x1b[38;2;115;169;223m";
pub const FG_METHOD_GET = "\x1b[38;2;120;182;229m";
pub const FG_METHOD_POST = "\x1b[38;2;117;197;150m";
pub const FG_SYNTAX_KEY = "\x1b[38;2;155;185;221m";
pub const FG_SYNTAX_STRING = "\x1b[38;2;169;207;155m";
pub const FG_SYNTAX_NUMBER = "\x1b[38;2;224;184;121m";
pub const FG_BORDER = "\x1b[38;2;52;61;72m";
pub const FG_BORDER_STRONG = "\x1b[38;2;93;106;121m";

pub const tests = @import("tests.zig");

test {
    _ = tests;
}
