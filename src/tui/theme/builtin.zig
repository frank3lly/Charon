const std = @import("std");
const model = @import("model.zig");
const Theme = model.Theme;
const Rgb = model.Rgb;

fn hexDigit(ch: u8) u8 {
    return switch (ch) {
        '0'...'9' => ch - '0',
        'a'...'f' => ch - 'a' + 10,
        'A'...'F' => ch - 'A' + 10,
        else => 0,
    };
}

fn hexByte(h: []const u8) u8 {
    return (hexDigit(h[0]) << 4) | hexDigit(h[1]);
}

fn c(comptime hex: []const u8) Rgb {
    return .{
        .r = hexByte(hex[1..3]),
        .g = hexByte(hex[3..5]),
        .b = hexByte(hex[5..7]),
    };
}

pub const DARK: Theme = .{
    .name = "dark",
    .bg = c("#0B0D10"),
    .surface = c("#11151A"),
    .surface_raised = c("#171C22"),
    .surface_active = c("#202833"),
    .border = c("#343D48"),
    .border_strong = c("#5D6A79"),
    .text = c("#D8DEE7"),
    .text_strong = c("#F3F6FA"),
    .muted = c("#7F8A99"),
    .accent = c("#D7A84B"),
    .accent_strong = c("#F0C66D"),
    .selection = c("#243C50"),
    .selection_text = c("#FFFFFF"),
    .success = c("#69C38F"),
    .warning = c("#E3AA59"),
    .danger = c("#EF746F"),
    .info = c("#73A9DF"),
    .method_get = c("#78B6E5"),
    .method_post = c("#75C596"),
    .syntax_key = c("#9BB9DD"),
    .syntax_string = c("#A9CF9B"),
    .syntax_number = c("#E0B879"),
};

pub const LIGHT: Theme = .{
    .name = "light",
    .bg = c("#F5F6F8"),
    .surface = c("#FFFFFF"),
    .surface_raised = c("#ECEFF3"),
    .surface_active = c("#DDE3EA"),
    .border = c("#B8C0CC"),
    .border_strong = c("#7A8492"),
    .text = c("#26313D"),
    .text_strong = c("#111820"),
    .muted = c("#657181"),
    .accent = c("#9A6500"),
    .accent_strong = c("#744C00"),
    .selection = c("#C8DDF0"),
    .selection_text = c("#111820"),
    .success = c("#137A45"),
    .warning = c("#9A5D00"),
    .danger = c("#B42318"),
    .info = c("#1D65A6"),
    .method_get = c("#155E9B"),
    .method_post = c("#137A45"),
    .syntax_key = c("#305F8D"),
    .syntax_string = c("#376F2A"),
    .syntax_number = c("#855600"),
};

pub const GRUVBOX: Theme = .{
    .name = "gruvbox",
    .bg = c("#282828"),
    .surface = c("#32302F"),
    .surface_raised = c("#3C3836"),
    .surface_active = c("#504945"),
    .border = c("#665C54"),
    .border_strong = c("#928374"),
    .text = c("#EBDBB2"),
    .text_strong = c("#FBF1C7"),
    .muted = c("#A89984"),
    .accent = c("#D79921"),
    .accent_strong = c("#FABD2F"),
    .selection = c("#3C535A"),
    .selection_text = c("#FBF1C7"),
    .success = c("#B8BB26"),
    .warning = c("#FE8019"),
    .danger = c("#FB4934"),
    .info = c("#83A598"),
    .method_get = c("#83A598"),
    .method_post = c("#B8BB26"),
    .syntax_key = c("#8EC07C"),
    .syntax_string = c("#B8BB26"),
    .syntax_number = c("#D79921"),
};

pub const SOLARIZED: Theme = .{
    .name = "solarized",
    .bg = c("#002B36"),
    .surface = c("#073642"),
    .surface_raised = c("#0B4652"),
    .surface_active = c("#124E5A"),
    .border = c("#586E75"),
    .border_strong = c("#657B83"),
    .text = c("#839496"),
    .text_strong = c("#EEE8D5"),
    .muted = c("#657B83"),
    .accent = c("#B58900"),
    .accent_strong = c("#CB4B16"),
    .selection = c("#164E5A"),
    .selection_text = c("#FDF6E3"),
    .success = c("#859900"),
    .warning = c("#B58900"),
    .danger = c("#DC322F"),
    .info = c("#268BD2"),
    .method_get = c("#268BD2"),
    .method_post = c("#859900"),
    .syntax_key = c("#2AA198"),
    .syntax_string = c("#859900"),
    .syntax_number = c("#B58900"),
};

pub fn getBuiltin(name: []const u8) ?Theme {
    if (std.mem.eql(u8, name, "dark") or std.mem.eql(u8, name, "default")) return DARK;
    if (std.mem.eql(u8, name, "light")) return LIGHT;
    if (std.mem.eql(u8, name, "gruvbox")) return GRUVBOX;
    if (std.mem.eql(u8, name, "solarized")) return SOLARIZED;
    return null;
}

pub fn isReservedName(name: []const u8) bool {
    return std.mem.eql(u8, name, "default") or
        std.mem.eql(u8, name, "dark") or
        std.mem.eql(u8, name, "light") or
        std.mem.eql(u8, name, "gruvbox") or
        std.mem.eql(u8, name, "solarized");
}
