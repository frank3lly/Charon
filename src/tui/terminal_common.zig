const std = @import("std");

pub const Modifiers = struct {
    ctrl: bool = false,
    alt: bool = false,
    shift: bool = false,
};

pub const Key = enum {
    char,
    up,
    down,
    left,
    right,
    home,
    end,
    page_up,
    page_down,
    delete,
    tab,
    enter,
    escape,
    backspace,
    ctrl_c,
    none,
};

pub const KeyEvent = struct {
    key: Key,
    ch: u21 = 0,
    modifiers: Modifiers = .{},

    pub fn char(c: u21) KeyEvent {
        return .{ .key = .char, .ch = c };
    }

    pub fn ctrl(c: u21) KeyEvent {
        return .{ .key = .char, .ch = c, .modifiers = .{ .ctrl = true } };
    }
};

pub fn decodeCsi(params: []const u8, final_byte: u8) KeyEvent {
    var nums: [3]u32 = .{ 0, 0, 0 };
    var num_count: usize = 0;
    var acc: u32 = 0;
    var have_digit = false;
    for (params) |b| {
        if (b >= '0' and b <= '9') {
            acc = acc *| 10 +| (b - '0');
            have_digit = true;
        } else if (b == ';') {
            if (num_count < nums.len) {
                nums[num_count] = if (have_digit) acc else 0;
                num_count += 1;
            }
            acc = 0;
            have_digit = false;
        }
    }
    if (num_count < nums.len) {
        nums[num_count] = if (have_digit) acc else 0;
        num_count += 1;
    }

    const mods_from_second = parseModifiers(nums[1]);
    switch (final_byte) {
        'A' => return .{ .key = .up, .modifiers = mods_from_second },
        'B' => return .{ .key = .down, .modifiers = mods_from_second },
        'C' => return .{ .key = .right, .modifiers = mods_from_second },
        'D' => return .{ .key = .left, .modifiers = mods_from_second },
        'H' => return .{ .key = .home, .modifiers = mods_from_second },
        'F' => return .{ .key = .end, .modifiers = mods_from_second },
        'Z' => return .{ .key = .tab, .ch = '\t', .modifiers = .{ .shift = true } },
        '~' => return decodeTilde(nums, num_count),
        'u' => return decodeKittyU(nums, num_count),
        else => return .{ .key = .none },
    }
}

fn decodeTilde(nums: [3]u32, num_count: usize) KeyEvent {
    if (nums[0] == 27 and num_count >= 3) {
        const mods = parseModifiers(nums[1]);
        return keyFromCodepoint(nums[2], mods);
    }
    const mods = if (num_count >= 2) parseModifiers(nums[1]) else Modifiers{};
    return switch (nums[0]) {
        1, 7 => .{ .key = .home, .modifiers = mods },
        3 => .{ .key = .delete, .modifiers = mods },
        4, 8 => .{ .key = .end, .modifiers = mods },
        5 => .{ .key = .page_up, .modifiers = mods },
        6 => .{ .key = .page_down, .modifiers = mods },
        else => .{ .key = .none },
    };
}

fn decodeKittyU(nums: [3]u32, num_count: usize) KeyEvent {
    const mods = if (num_count >= 2) parseModifiers(nums[1]) else Modifiers{};
    return keyFromCodepoint(nums[0], mods);
}

fn keyFromCodepoint(cp: u32, mods: Modifiers) KeyEvent {
    return switch (cp) {
        13, 10 => .{ .key = .enter, .modifiers = mods },
        9 => .{ .key = .tab, .ch = '\t', .modifiers = mods },
        27 => .{ .key = .escape, .modifiers = mods },
        127 => .{ .key = .backspace, .modifiers = mods },
        32...126 => .{ .key = .char, .ch = @intCast(cp), .modifiers = mods },
        else => .{ .key = .none },
    };
}

fn parseModifiers(v: u32) Modifiers {
    if (v == 0) return .{};
    const bits: u32 = if (v >= 1) v - 1 else 0;
    return .{
        .shift = (bits & 1) != 0,
        .alt = (bits & 2) != 0,
        .ctrl = (bits & 4) != 0,
    };
}
