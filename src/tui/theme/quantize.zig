const std = @import("std");
const model = @import("model.zig");
const Rgb = model.Rgb;
const Role = model.Role;
const Theme = model.Theme;
const ResolvedColorMode = model.ResolvedColorMode;

// ANSI 256 color table (indices 16..255)
pub const ANSI256_TABLE: [240]Rgb = blk: {
    @setEvalBranchQuota(10000);
    var table: [240]Rgb = undefined;
    const levels = [6]u8{ 0, 95, 135, 175, 215, 255 };
    var i: usize = 0;
    var r: usize = 0;
    while (r < 6) : (r += 1) {
        var g: usize = 0;
        while (g < 6) : (g += 1) {
            var b: usize = 0;
            while (b < 6) : (b += 1) {
                table[i] = .{ .r = levels[r], .g = levels[g], .b = levels[b] };
                i += 1;
            }
        }
    }
    var n: usize = 0;
    while (n < 24) : (n += 1) {
        const gray: u8 = @intCast(8 + 10 * n);
        table[i] = .{ .r = gray, .g = gray, .b = gray };
        i += 1;
    }
    break :blk table;
};

// ANSI 16 fixed xterm palette
pub const ANSI16_TABLE: [16]Rgb = [16]Rgb{
    .{ .r = 0x00, .g = 0x00, .b = 0x00 }, // 0 #000000
    .{ .r = 0x80, .g = 0x00, .b = 0x00 }, // 1 #800000
    .{ .r = 0x00, .g = 0x80, .b = 0x00 }, // 2 #008000
    .{ .r = 0x80, .g = 0x80, .b = 0x00 }, // 3 #808000
    .{ .r = 0x00, .g = 0x00, .b = 0x80 }, // 4 #000080
    .{ .r = 0x80, .g = 0x00, .b = 0x80 }, // 5 #800080
    .{ .r = 0x00, .g = 0x80, .b = 0x80 }, // 6 #008080
    .{ .r = 0xC0, .g = 0xC0, .b = 0xC0 }, // 7 #C0C0C0
    .{ .r = 0x80, .g = 0x80, .b = 0x80 }, // 8 #808080
    .{ .r = 0xFF, .g = 0x00, .b = 0x00 }, // 9 #FF0000
    .{ .r = 0x00, .g = 0xFF, .b = 0x00 }, // 10 #00FF00
    .{ .r = 0xFF, .g = 0xFF, .b = 0x00 }, // 11 #FFFF00
    .{ .r = 0x00, .g = 0x00, .b = 0xFF }, // 12 #0000FF
    .{ .r = 0xFF, .g = 0x00, .b = 0xFF }, // 13 #FF00FF
    .{ .r = 0x00, .g = 0xFF, .b = 0xFF }, // 14 #00FFFF
    .{ .r = 0xFF, .g = 0xFF, .b = 0xFF }, // 15 #FFFFFF
};

pub fn quantizeAnsi256(rgb: Rgb) u8 {
    var best_idx: u8 = 16;
    var best_dist: u32 = std.math.maxInt(u32);

    for (ANSI256_TABLE, 0..) |entry, i| {
        const dist = rgb.distSquared(entry);
        if (dist < best_dist) {
            best_dist = dist;
            best_idx = @intCast(16 + i);
        }
    }
    return best_idx;
}

pub fn quantizeAnsi16(rgb: Rgb) u8 {
    var best_idx: u8 = 0;
    var best_dist: u32 = std.math.maxInt(u32);

    for (ANSI16_TABLE, 0..) |entry, i| {
        const dist = rgb.distSquared(entry);
        if (dist < best_dist) {
            best_dist = dist;
            best_idx = @intCast(i);
        }
    }
    return best_idx;
}

pub const Palette = struct {
    mode: ResolvedColorMode,
    fg_data: [22][32]u8,
    fg_lens: [22]u8,
    bg_data: [22][32]u8,
    bg_lens: [22]u8,

    pub fn fg(self: *const Palette, role: Role) []const u8 {
        const idx = @intFromEnum(role);
        return self.fg_data[idx][0..self.fg_lens[idx]];
    }

    pub fn bg(self: *const Palette, role: Role) []const u8 {
        const idx = @intFromEnum(role);
        return self.bg_data[idx][0..self.bg_lens[idx]];
    }
};

pub fn buildPalette(theme: *const Theme, mode: ResolvedColorMode) Palette {
    var p = Palette{
        .mode = mode,
        .fg_data = [_][32]u8{[_]u8{0} ** 32} ** 22,
        .fg_lens = [_]u8{0} ** 22,
        .bg_data = [_][32]u8{[_]u8{0} ** 32} ** 22,
        .bg_lens = [_]u8{0} ** 22,
    };

    inline for (@typeInfo(Role).@"enum".fields) |f| {
        const role: Role = @enumFromInt(f.value);
        const idx = @as(usize, f.value);
        const rgb = theme.getRgb(role);

        switch (mode) {
            .truecolor => {
                const fg_str = std.fmt.bufPrint(&p.fg_data[idx], "\x1b[38;2;{d};{d};{d}m", .{ rgb.r, rgb.g, rgb.b }) catch "";
                p.fg_lens[idx] = @intCast(fg_str.len);

                const bg_str = std.fmt.bufPrint(&p.bg_data[idx], "\x1b[48;2;{d};{d};{d}m", .{ rgb.r, rgb.g, rgb.b }) catch "";
                p.bg_lens[idx] = @intCast(bg_str.len);
            },
            .ansi256 => {
                const q = quantizeAnsi256(rgb);
                const fg_str = std.fmt.bufPrint(&p.fg_data[idx], "\x1b[38;5;{d}m", .{q}) catch "";
                p.fg_lens[idx] = @intCast(fg_str.len);

                const bg_str = std.fmt.bufPrint(&p.bg_data[idx], "\x1b[48;5;{d}m", .{q}) catch "";
                p.bg_lens[idx] = @intCast(bg_str.len);
            },
            .ansi16 => {
                const q = quantizeAnsi16(rgb);
                const fg_code: u8 = if (q < 8) 30 + q else 90 + (q - 8);
                const bg_code: u8 = if (q < 8) 40 + q else 100 + (q - 8);

                const fg_str = std.fmt.bufPrint(&p.fg_data[idx], "\x1b[{d}m", .{fg_code}) catch "";
                p.fg_lens[idx] = @intCast(fg_str.len);

                const bg_str = std.fmt.bufPrint(&p.bg_data[idx], "\x1b[{d}m", .{bg_code}) catch "";
                p.bg_lens[idx] = @intCast(bg_str.len);
            },
            .mono => {
                p.fg_lens[idx] = 0;
                p.bg_lens[idx] = 0;
            },
        }
    }

    return p;
}
