const std = @import("std");

pub const theme = @import("theme/mod.zig");
pub const model = theme.model;
pub const builtin = theme.builtin;
pub const capability = theme.capability;
pub const quantize = theme.quantize;

pub const Rgb = theme.Rgb;
pub const Role = theme.Role;
pub const ColorMode = theme.ColorMode;
pub const ResolvedColorMode = theme.ResolvedColorMode;
pub const ThemeManager = theme.ThemeManager;
pub const Palette = theme.Palette;

pub const DARK = theme.DARK;
pub const LIGHT = theme.LIGHT;
pub const GRUVBOX = theme.GRUVBOX;
pub const SOLARIZED = theme.SOLARIZED;
pub const getBuiltin = theme.getBuiltin;
pub const isReservedName = theme.isReservedName;

pub const detectCapability = theme.detectCapability;
pub const resolveColorMode = theme.resolveColorMode;
pub const quantizeAnsi256 = theme.quantizeAnsi256;
pub const quantizeAnsi16 = theme.quantizeAnsi16;
pub const buildPalette = theme.buildPalette;

// Backward-compatible RGB struct
pub const RGB = struct {
    r: u8,
    g: u8,
    b: u8,

    pub fn fromHex(hex: [7]u8) RGB {
        const r = std.fmt.parseInt(u8, hex[1..3], 16) catch 0;
        const g = std.fmt.parseInt(u8, hex[3..5], 16) catch 0;
        const b = std.fmt.parseInt(u8, hex[5..7], 16) catch 0;
        return .{ .r = r, .g = g, .b = b };
    }
};

pub const ColorCapability = enum {
    true_color,
    color_256,
    color_16,
};

pub const ColorToken = enum {
    bg,
    panel,
    border,
    border_focus,
    text,
    text_muted,
    accent,
    success,
    warning,
    error_color,
    selection_bg,
    selection_text,

    pub fn fromDottedName(name: []const u8) ?ColorToken {
        if (std.mem.eql(u8, name, "bg")) return .bg;
        if (std.mem.eql(u8, name, "panel")) return .panel;
        if (std.mem.eql(u8, name, "border")) return .border;
        if (std.mem.eql(u8, name, "border_focus")) return .border_focus;
        if (std.mem.eql(u8, name, "text")) return .text;
        if (std.mem.eql(u8, name, "text_muted")) return .text_muted;
        if (std.mem.eql(u8, name, "accent")) return .accent;
        if (std.mem.eql(u8, name, "success")) return .success;
        if (std.mem.eql(u8, name, "warning")) return .warning;
        if (std.mem.eql(u8, name, "error") or std.mem.eql(u8, name, "error_color")) return .error_color;
        if (std.mem.eql(u8, name, "selection_bg")) return .selection_bg;
        if (std.mem.eql(u8, name, "selection_text")) return .selection_text;
        return null;
    }
};

pub fn rgbToAnsi256(rgb_val: RGB) u8 {
    return quantize.quantizeAnsi256(.{ .r = rgb_val.r, .g = rgb_val.g, .b = rgb_val.b });
}

pub const Theme = theme.Theme;

test {
    _ = theme;
}
