const std = @import("std");

pub const Role = enum {
    bg,
    surface,
    surface_raised,
    surface_active,
    border,
    border_strong,
    text,
    text_strong,
    muted,
    accent,
    accent_strong,
    selection,
    success,
    warning,
    danger,
    info,
    method_get,
    method_post,
    syntax_key,
    syntax_string,
    syntax_number,
};

pub const RGB = struct {
    r: u8,
    g: u8,
    b: u8,
};

pub const ColorCapability = enum {
    true_color,
    color_256,
    color_16,
};

pub const Theme = struct {
    capability: ColorCapability = .true_color,

    pub const RESET = "\x1b[0m";
    pub const BOLD = "\x1b[1m";
    pub const DIM = "\x1b[2m";
    pub const INVERT = "\x1b[7m";
    pub const UNDERLINE = "\x1b[4m";

    // Direct true-color ANSI sequences for performance
    pub const BG = "\x1b[48;2;11;13;16m";
    pub const SURFACE = "\x1b[48;2;17;21;26m";
    pub const SURFACE_RAISED = "\x1b[48;2;23;28;34m";
    pub const SURFACE_ACTIVE = "\x1b[48;2;32;40;51m";
    pub const SELECTION_BG = "\x1b[48;2;36;60;80m";
    pub const ACCENT_BG = "\x1b[48;2;215;168;75m";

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

    pub fn rgb(role: Role) RGB {
        return switch (role) {
            .bg => .{ .r = 11, .g = 13, .b = 16 },
            .surface => .{ .r = 17, .g = 21, .b = 26 },
            .surface_raised => .{ .r = 23, .g = 28, .b = 34 },
            .surface_active => .{ .r = 32, .g = 40, .b = 51 },
            .border => .{ .r = 52, .g = 61, .b = 72 },
            .border_strong => .{ .r = 93, .g = 106, .b = 121 },
            .text => .{ .r = 216, .g = 222, .b = 231 },
            .text_strong => .{ .r = 243, .g = 246, .b = 250 },
            .muted => .{ .r = 127, .g = 138, .b = 153 },
            .accent => .{ .r = 215, .g = 168, .b = 75 },
            .accent_strong => .{ .r = 240, .g = 198, .b = 109 },
            .selection => .{ .r = 36, .g = 60, .b = 80 },
            .success => .{ .r = 105, .g = 195, .b = 143 },
            .warning => .{ .r = 227, .g = 170, .b = 89 },
            .danger => .{ .r = 239, .g = 116, .b = 111 },
            .info => .{ .r = 115, .g = 169, .b = 223 },
            .method_get => .{ .r = 120, .g = 182, .b = 229 },
            .method_post => .{ .r = 117, .g = 197, .b = 150 },
            .syntax_key => .{ .r = 155, .g = 185, .b = 221 },
            .syntax_string => .{ .r = 169, .g = 207, .b = 155 },
            .syntax_number => .{ .r = 224, .g = 184, .b = 121 },
        };
    }

    pub fn fg(role: Role) []const u8 {
        return switch (role) {
            .bg => "\x1b[38;2;11;13;16m",
            .surface => "\x1b[38;2;17;21;26m",
            .surface_raised => "\x1b[38;2;23;28;34m",
            .surface_active => "\x1b[38;2;32;40;51m",
            .border => FG_BORDER,
            .border_strong => FG_BORDER_STRONG,
            .text => FG_TEXT,
            .text_strong => FG_TEXT_STRONG,
            .muted => FG_MUTED,
            .accent => FG_ACCENT,
            .accent_strong => FG_ACCENT_STRONG,
            .selection => "\x1b[38;2;36;60;80m",
            .success => FG_SUCCESS,
            .warning => FG_WARNING,
            .danger => FG_DANGER,
            .info => FG_INFO,
            .method_get => FG_METHOD_GET,
            .method_post => FG_METHOD_POST,
            .syntax_key => FG_SYNTAX_KEY,
            .syntax_string => FG_SYNTAX_STRING,
            .syntax_number => FG_SYNTAX_NUMBER,
        };
    }

    pub fn bg(role: Role) []const u8 {
        return switch (role) {
            .bg => BG,
            .surface => SURFACE,
            .surface_raised => SURFACE_RAISED,
            .surface_active => SURFACE_ACTIVE,
            .border => "\x1b[48;2;52;61;72m",
            .border_strong => "\x1b[48;2;93;106;121m",
            .text => "\x1b[48;2;216;222;231m",
            .text_strong => "\x1b[48;2;243;246;250m",
            .muted => "\x1b[48;2;127;138;153m",
            .accent => ACCENT_BG,
            .accent_strong => "\x1b[48;2;240;198;109m",
            .selection => SELECTION_BG,
            .success => "\x1b[48;2;105;195;143m",
            .warning => "\x1b[48;2;227;170;89m",
            .danger => "\x1b[48;2;239;116;111m",
            .info => "\x1b[48;2;115;169;223m",
            .method_get => "\x1b[48;2;120;182;229m",
            .method_post => "\x1b[48;2;117;197;150m",
            .syntax_key => "\x1b[48;2;155;185;221m",
            .syntax_string => "\x1b[48;2;169;207;155m",
            .syntax_number => "\x1b[48;2;224;184;121m",
        };
    }

    pub fn fg16(role: Role) []const u8 {
        return switch (role) {
            .bg => "\x1b[30m",
            .surface, .surface_raised, .border, .border_strong => "\x1b[90m",
            .surface_active, .muted => "\x1b[37m",
            .text => "\x1b[37m",
            .text_strong => "\x1b[97m",
            .accent, .accent_strong, .warning, .syntax_number => "\x1b[33m",
            .selection => "\x1b[34m",
            .success, .method_post, .syntax_string => "\x1b[32m",
            .danger => "\x1b[31m",
            .info, .method_get, .syntax_key => "\x1b[36m",
        };
    }

    pub fn bg16(role: Role) []const u8 {
        return switch (role) {
            .bg => "\x1b[40m",
            .surface, .surface_raised => "\x1b[40m",
            .surface_active, .selection => "\x1b[100m",
            .border, .border_strong => "\x1b[40m",
            .text, .text_strong => "\x1b[47m",
            .muted => "\x1b[40m",
            .accent, .accent_strong => "\x1b[43m",
            .success => "\x1b[42m",
            .warning => "\x1b[43m",
            .danger => "\x1b[41m",
            .info => "\x1b[46m",
            .method_get, .method_post, .syntax_key, .syntax_string, .syntax_number => "\x1b[40m",
        };
    }

    pub fn detectCapability() ColorCapability {
        const colorterm = std.posix.getenv("COLORTERM") orelse "";
        if (std.mem.eql(u8, colorterm, "truecolor") or std.mem.eql(u8, colorterm, "24bit")) {
            return .true_color;
        }
        const term = std.posix.getenv("TERM") orelse "";
        if (std.mem.indexOf(u8, term, "256color") != null) {
            return .color_256;
        }
        return .true_color; // Default to true color in modern environments
    }
};
