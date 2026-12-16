const std = @import("std");

pub const Rgb = packed struct {
    r: u8,
    g: u8,
    b: u8,

    pub fn fromHex(hex: []const u8) !Rgb {
        if (hex.len != 7 or hex[0] != '#') return error.InvalidHexColor;
        for (hex[1..7]) |ch| {
            if (!std.ascii.isHex(ch)) return error.InvalidHexColor;
        }
        const r = std.fmt.parseInt(u8, hex[1..3], 16) catch return error.InvalidHexColor;
        const g = std.fmt.parseInt(u8, hex[3..5], 16) catch return error.InvalidHexColor;
        const b = std.fmt.parseInt(u8, hex[5..7], 16) catch return error.InvalidHexColor;
        return .{ .r = r, .g = g, .b = b };
    }

    pub fn toHex(self: Rgb, buf: *[7]u8) []const u8 {
        return std.fmt.bufPrint(buf, "#{X:0>2}{X:0>2}{X:0>2}", .{ self.r, self.g, self.b }) catch "#000000";
    }

    pub fn distSquared(a: Rgb, b: Rgb) u32 {
        const dr = @as(i32, a.r) - @as(i32, b.r);
        const dg = @as(i32, a.g) - @as(i32, b.g);
        const db = @as(i32, a.b) - @as(i32, b.b);
        return @intCast(dr * dr + dg * dg + db * db);
    }
};

pub const Role = enum(u8) {
    bg = 0,
    surface = 1,
    surface_raised = 2,
    surface_active = 3,
    border = 4,
    border_strong = 5,
    text = 6,
    text_strong = 7,
    muted = 8,
    accent = 9,
    accent_strong = 10,
    selection = 11,
    selection_text = 12,
    success = 13,
    warning = 14,
    danger = 15,
    info = 16,
    method_get = 17,
    method_post = 18,
    syntax_key = 19,
    syntax_string = 20,
    syntax_number = 21,

    pub fn fromString(s: []const u8) ?Role {
        inline for (@typeInfo(Role).@"enum".fields) |f| {
            if (std.mem.eql(u8, s, f.name)) {
                return @enumFromInt(f.value);
            }
        }
        return null;
    }

    pub fn name(self: Role) []const u8 {
        return @tagName(self);
    }
};

pub const Theme = struct {
    name: []const u8,
    bg: Rgb,
    surface: Rgb,
    surface_raised: Rgb,
    surface_active: Rgb,
    border: Rgb,
    border_strong: Rgb,
    text: Rgb,
    text_strong: Rgb,
    muted: Rgb,
    accent: Rgb,
    accent_strong: Rgb,
    selection: Rgb,
    selection_text: Rgb,
    success: Rgb,
    warning: Rgb,
    danger: Rgb,
    info: Rgb,
    method_get: Rgb,
    method_post: Rgb,
    syntax_key: Rgb,
    syntax_string: Rgb,
    syntax_number: Rgb,

    // Static theme escape tokens for zero-allocation rendering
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

    pub fn getRgb(self: *const Theme, role: Role) Rgb {
        return switch (role) {
            .bg => self.bg,
            .surface => self.surface,
            .surface_raised => self.surface_raised,
            .surface_active => self.surface_active,
            .border => self.border,
            .border_strong => self.border_strong,
            .text => self.text,
            .text_strong => self.text_strong,
            .muted => self.muted,
            .accent => self.accent,
            .accent_strong => self.accent_strong,
            .selection => self.selection,
            .selection_text => self.selection_text,
            .success => self.success,
            .warning => self.warning,
            .danger => self.danger,
            .info => self.info,
            .method_get => self.method_get,
            .method_post => self.method_post,
            .syntax_key => self.syntax_key,
            .syntax_string => self.syntax_string,
            .syntax_number => self.syntax_number,
        };
    }

    pub fn setRgb(self: *Theme, role: Role, val: Rgb) void {
        switch (role) {
            .bg => self.bg = val,
            .surface => self.surface = val,
            .surface_raised => self.surface_raised = val,
            .surface_active => self.surface_active = val,
            .border => self.border = val,
            .border_strong => self.border_strong = val,
            .text => self.text = val,
            .text_strong => self.text_strong = val,
            .muted => self.muted = val,
            .accent => self.accent = val,
            .accent_strong => self.accent_strong = val,
            .selection => self.selection = val,
            .selection_text => self.selection_text = val,
            .success => self.success = val,
            .warning => self.warning = val,
            .danger => self.danger = val,
            .info => self.info = val,
            .method_get => self.method_get = val,
            .method_post => self.method_post = val,
            .syntax_key => self.syntax_key = val,
            .syntax_string => self.syntax_string = val,
            .syntax_number => self.syntax_number = val,
        }
    }
};

pub const ColorMode = enum {
    auto,
    truecolor,
    ansi256,
    ansi16,
    mono,

    pub fn fromString(s: []const u8) ?ColorMode {
        if (std.ascii.eqlIgnoreCase(s, "auto")) return .auto;
        if (std.ascii.eqlIgnoreCase(s, "truecolor") or std.ascii.eqlIgnoreCase(s, "true_color") or std.ascii.eqlIgnoreCase(s, "24bit")) return .truecolor;
        if (std.ascii.eqlIgnoreCase(s, "ansi256") or std.ascii.eqlIgnoreCase(s, "256color") or std.ascii.eqlIgnoreCase(s, "color256")) return .ansi256;
        if (std.ascii.eqlIgnoreCase(s, "ansi16") or std.ascii.eqlIgnoreCase(s, "16color") or std.ascii.eqlIgnoreCase(s, "color16")) return .ansi16;
        if (std.ascii.eqlIgnoreCase(s, "mono") or std.ascii.eqlIgnoreCase(s, "monochrome") or std.ascii.eqlIgnoreCase(s, "nocolor")) return .mono;
        return null;
    }

    pub fn toSlice(self: ColorMode) []const u8 {
        return switch (self) {
            .auto => "auto",
            .truecolor => "truecolor",
            .ansi256 => "ansi256",
            .ansi16 => "ansi16",
            .mono => "mono",
        };
    }
};

pub const ResolvedColorMode = enum {
    truecolor,
    ansi256,
    ansi16,
    mono,

    pub fn toSlice(self: ResolvedColorMode) []const u8 {
        return switch (self) {
            .truecolor => "truecolor",
            .ansi256 => "ansi256",
            .ansi16 => "ansi16",
            .mono => "mono",
        };
    }
};
