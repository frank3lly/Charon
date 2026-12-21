const std = @import("std");
const model = @import("model.zig");
const ColorMode = model.ColorMode;
const ResolvedColorMode = model.ResolvedColorMode;

pub const GetEnvFn = *const fn ([]const u8) ?[]const u8;

pub fn detectCapabilityWith(getenv: GetEnvFn) ResolvedColorMode {
    // 1. Nonempty NO_COLOR -> mono
    if (getenv("NO_COLOR")) |nc| {
        if (nc.len > 0) return .mono;
    }

    // 2. Missing/empty TERM or exact TERM=dumb -> mono
    const term = getenv("TERM");
    if (term == null or term.?.len == 0 or std.mem.eql(u8, term.?, "dumb")) {
        return .mono;
    }

    // 3. COLORTERM ASCII-case-insensitive exact truecolor or 24bit -> truecolor
    if (getenv("COLORTERM")) |ct| {
        if (std.ascii.eqlIgnoreCase(ct, "truecolor") or std.ascii.eqlIgnoreCase(ct, "24bit")) {
            return .truecolor;
        }
    }

    // 4. TERM containing ASCII substring -direct or truecolor -> truecolor
    if (std.mem.indexOf(u8, term.?, "-direct") != null or std.mem.indexOf(u8, term.?, "truecolor") != null) {
        return .truecolor;
    }

    // 5. TERM containing 256color -> ansi256
    if (std.mem.indexOf(u8, term.?, "256color") != null) {
        return .ansi256;
    }

    // 6. Otherwise ansi16
    return .ansi16;
}

pub fn detectCapability() ResolvedColorMode {
    return detectCapabilityWith(@import("../../platform.zig").getenv);
}

pub fn resolveColorModeWith(mode: ColorMode, getenv: GetEnvFn) ResolvedColorMode {
    switch (mode) {
        .truecolor => return .truecolor,
        .ansi256 => return .ansi256,
        .ansi16 => return .ansi16,
        .mono => return .mono,
        .auto => return detectCapabilityWith(getenv),
    }
}

pub fn resolveColorMode(mode: ColorMode) ResolvedColorMode {
    return resolveColorModeWith(mode, @import("../../platform.zig").getenv);
}
