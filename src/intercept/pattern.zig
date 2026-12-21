const std = @import("std");
const builtin = @import("builtin");

const c = if (builtin.os.tag == .windows) struct {} else @cImport({
    @cInclude("regex.h");
});

pub const Token = union(enum) {
    literal: u8,
    single_non_dot, // '?' matches 1 byte except '.'
    star_non_dot, // '*' matches 0 or more bytes except '.'
    star_any, // '**' matches 0 or more bytes
};

pub const HostGlob = struct {
    allocator: std.mem.Allocator,
    pattern: []u8,
    tokens: []Token,

    pub fn init(allocator: std.mem.Allocator, pattern_str: []const u8) !HostGlob {
        if (pattern_str.len == 0) return error.EmptyPattern;
        if (pattern_str.len > 512) return error.PatternTooLong;

        var token_list = std.ArrayList(Token).init(allocator);
        errdefer token_list.deinit();

        var i: usize = 0;
        while (i < pattern_str.len) {
            const ch = pattern_str[i];
            if (ch == '\\') {
                if (i + 1 >= pattern_str.len) {
                    return error.UnterminatedEscape;
                }
                const next_ch = pattern_str[i + 1];
                try token_list.append(.{ .literal = next_ch });
                i += 2;
            } else if (ch == '*') {
                if (i + 1 < pattern_str.len and pattern_str[i + 1] == '*') {
                    var j = i + 2;
                    while (j < pattern_str.len and pattern_str[j] == '*') : (j += 1) {}
                    try token_list.append(.star_any);
                    i = j;
                } else {
                    try token_list.append(.star_non_dot);
                    i += 1;
                }
            } else if (ch == '?') {
                try token_list.append(.single_non_dot);
                i += 1;
            } else {
                try token_list.append(.{ .literal = ch });
                i += 1;
            }
        }

        const owned_pat = try allocator.dupe(u8, pattern_str);
        errdefer allocator.free(owned_pat);

        return HostGlob{
            .allocator = allocator,
            .pattern = owned_pat,
            .tokens = try token_list.toOwnedSlice(),
        };
    }

    pub fn clone(self: *const HostGlob, allocator: std.mem.Allocator) !HostGlob {
        return init(allocator, self.pattern);
    }

    pub fn deinit(self: *HostGlob) void {
        if (self.pattern.len > 0) {
            self.allocator.free(self.pattern);
            self.pattern = &.{};
        }
        if (self.tokens.len > 0) {
            self.allocator.free(self.tokens);
            self.tokens = &.{};
        }
    }

    pub fn matches(self: *const HostGlob, host: []const u8) bool {
        return matchTokens(self.tokens, host);
    }
};

fn matchTokens(tokens: []const Token, text: []const u8) bool {
    var t = tokens;
    var s = text;
    while (t.len > 0) {
        switch (t[0]) {
            .literal => |c_val| {
                if (s.len == 0) return false;
                if (std.ascii.toLower(s[0]) != std.ascii.toLower(c_val)) return false;
                t = t[1..];
                s = s[1..];
            },
            .single_non_dot => {
                if (s.len == 0 or s[0] == '.') return false;
                t = t[1..];
                s = s[1..];
            },
            .star_non_dot => {
                var i: usize = 0;
                while (true) {
                    if (matchTokens(t[1..], s[i..])) return true;
                    if (i >= s.len or s[i] == '.') break;
                    i += 1;
                }
                return false;
            },
            .star_any => {
                var i: usize = 0;
                while (true) {
                    if (matchTokens(t[1..], s[i..])) return true;
                    if (i >= s.len) break;
                    i += 1;
                }
                return false;
            },
        }
    }
    return s.len == 0;
}

pub const PathRegex = struct {
    allocator: std.mem.Allocator,
    pattern: []u8,
    preg: [64]u8 align(@alignOf(*anyopaque)),
    oversized_path_count: std.atomic.Value(u64),

    pub fn init(allocator: std.mem.Allocator, pattern_str: []const u8) !PathRegex {
        return initWithError(allocator, pattern_str, null);
    }

    pub fn initWithError(
        allocator: std.mem.Allocator,
        pattern_str: []const u8,
        error_msg_out: ?*[]u8,
    ) !PathRegex {
        if (pattern_str.len == 0) {
            if (error_msg_out) |out| {
                out.* = try allocator.dupe(u8, "empty pattern");
            }
            return error.EmptyPattern;
        }
        if (pattern_str.len > 512) {
            if (error_msg_out) |out| {
                out.* = try allocator.dupe(u8, "pattern exceeds 512 bytes");
            }
            return error.PatternTooLong;
        }

        if (comptime builtin.os.tag == .windows) {
            // Windows fallback: validate a balanced pattern and use the
            // built-in simple regex matcher below.
            var bracket_open = false;
            for (pattern_str) |ch| {
                if (ch == '[') bracket_open = true;
                if (ch == ']') bracket_open = false;
            }
            if (bracket_open) {
                if (error_msg_out) |out| {
                    out.* = try allocator.dupe(u8, "unclosed character class");
                }
                return error.RegexCompilationFailed;
            }
            const owned_pat = try allocator.dupe(u8, pattern_str);
            var preg: [64]u8 align(@alignOf(*anyopaque)) = undefined;
            @memset(&preg, 0);
            return PathRegex{
                .allocator = allocator,
                .pattern = owned_pat,
                .preg = preg,
                .oversized_path_count = std.atomic.Value(u64).init(0),
            };
        }

        var c_buf: [513]u8 = undefined;
        @memcpy(c_buf[0..pattern_str.len], pattern_str);
        c_buf[pattern_str.len] = 0;

        var preg: [64]u8 align(@alignOf(*anyopaque)) = undefined;
        @memset(&preg, 0);
        const preg_ptr: *c.regex_t = @ptrCast(&preg);

        const rc = c.regcomp(preg_ptr, &c_buf, c.REG_EXTENDED | c.REG_NOSUB);
        if (rc != 0) {
            var errbuf: [256]u8 = undefined;
            const errlen = c.regerror(rc, preg_ptr, &errbuf, errbuf.len);
            const slice = if (errlen > 0 and errlen <= errbuf.len) errbuf[0 .. errlen - 1] else errbuf[0..@min(errlen, errbuf.len)];
            if (error_msg_out) |out| {
                out.* = try allocator.dupe(u8, slice);
            }
            return error.RegexCompilationFailed;
        }

        const owned_pat = try allocator.dupe(u8, pattern_str);
        errdefer {
            allocator.free(owned_pat);
            c.regfree(preg_ptr);
        }

        return PathRegex{
            .allocator = allocator,
            .pattern = owned_pat,
            .preg = preg,
            .oversized_path_count = std.atomic.Value(u64).init(0),
        };
    }

    pub fn clone(self: *const PathRegex, allocator: std.mem.Allocator) !PathRegex {
        return init(allocator, self.pattern);
    }

    pub fn deinit(self: *PathRegex) void {
        if (self.pattern.len > 0) {
            self.allocator.free(self.pattern);
            self.pattern = &.{};
            if (comptime builtin.os.tag != .windows) {
                const preg_ptr: *c.regex_t = @ptrCast(&self.preg);
                c.regfree(preg_ptr);
            }
        }
    }

    pub fn matches(self: *const PathRegex, path: []const u8) bool {
        if (path.len > 4096) {
            _ = @constCast(&self.oversized_path_count).fetchAdd(1, .monotonic);
            return false;
        }

        if (comptime builtin.os.tag == .windows) {
            return simpleRegexMatch(self.pattern, path);
        }

        var scratch: [4097]u8 = undefined;
        @memcpy(scratch[0..path.len], path);
        scratch[path.len] = 0;

        const preg_ptr: *const c.regex_t = @ptrCast(&self.preg);
        const rc = c.regexec(preg_ptr, &scratch, 0, null, 0);
        return rc == 0;
    }
};

/// Small backtracking regex matcher used on Windows where POSIX <regex.h> is
/// unavailable. Supports literals, '.', anchors ^/$, quantifiers * + ?, and
/// '\' escapes over ASCII patterns (sufficient for scope rules).
fn simpleRegexMatch(pattern: []const u8, text: []const u8) bool {
    var pat = pattern;
    var anchored_start = false;
    var anchored_end = false;
    if (pat.len > 0 and pat[0] == '^') {
        anchored_start = true;
        pat = pat[1..];
    }
    if (pat.len > 0 and pat[pat.len - 1] == '$' and !(pat.len >= 2 and pat[pat.len - 2] == '\\')) {
        anchored_end = true;
        pat = pat[0 .. pat.len - 1];
    }
    if (anchored_start) return matchHere(pat, text, anchored_end);
    var start: usize = 0;
    while (start <= text.len) : (start += 1) {
        if (matchHere(pat, text[start..], anchored_end)) return true;
    }
    return false;
}

fn atomLenAt(pat: []const u8, i: usize) usize {
    if (pat[i] == '\\') return if (i + 1 < pat.len) 2 else 1;
    if (pat[i] == '[') {
        var j = i + 1;
        while (j < pat.len and pat[j] != ']') : (j += 1) {}
        return if (j < pat.len) j - i + 1 else pat.len - i;
    }
    if (pat[i] == '(') {
        var depth: usize = 0;
        var j = i;
        while (j < pat.len) : (j += 1) {
            if (pat[j] == '\\') {
                j += 1;
                continue;
            }
            if (pat[j] == '(') depth += 1 else if (pat[j] == ')') {
                depth -= 1;
                if (depth == 0) return j - i + 1;
            }
        }
        return pat.len - i;
    }
    return 1;
}

fn atomMatches(atom: []const u8, ch: u8) bool {
    if (atom.len == 0) return false;
    if (atom[0] == '.') return true;
    if (atom[0] == '\\' and atom.len >= 2) return atom[1] == ch;
    if (atom[0] == '[' and atom.len >= 2) {
        var i: usize = 1;
        var negate = false;
        if (i < atom.len and atom[i] == '^') {
            negate = true;
            i += 1;
        }
        var matched = false;
        while (i < atom.len and atom[i] != ']') : (i += 1) {
            const lo = atom[i];
            if (i + 2 < atom.len and atom[i + 1] == '-' and atom[i + 2] != ']') {
                const hi = atom[i + 2];
                if (ch >= lo and ch <= hi) matched = true;
                i += 2;
            } else if (ch == lo) {
                matched = true;
            }
        }
        return if (negate) !matched else matched;
    }
    return atom[0] == ch;
}

fn findMatchingParen(pat: []const u8) ?usize {
    if (pat.len == 0 or pat[0] != '(') return null;
    var depth: usize = 0;
    var i: usize = 0;
    while (i < pat.len) : (i += 1) {
        if (pat[i] == '\\') {
            i += 1;
            continue;
        }
        if (pat[i] == '(') {
            depth += 1;
        } else if (pat[i] == ')') {
            depth -= 1;
            if (depth == 0) return i;
        }
    }
    return null;
}

fn countRepeats(inner: []const u8, text: []const u8) usize {
    var i: usize = 0;
    while (i < text.len and matchFull(inner, text[0 .. i + 1])) : (i += 1) {}
    return i;
}

fn matchFull(pat: []const u8, text: []const u8) bool {
    return matchHere(pat, text, true);
}

fn matchHere(pat: []const u8, text: []const u8, anchored_end: bool) bool {
    if (pat.len == 0) return if (anchored_end) text.len == 0 else true;

    if (pat[0] == '(') {
        const close = findMatchingParen(pat) orelse return false;
        const inner = pat[1..close];
        var rest_start = close + 1;
        var quant: u8 = 0;
        if (rest_start < pat.len and (pat[rest_start] == '*' or pat[rest_start] == '+' or pat[rest_start] == '?')) {
            quant = pat[rest_start];
            rest_start += 1;
        }
        const rest = pat[rest_start..];
        switch (quant) {
            '?' => {
                if (matchHere(rest, text, anchored_end)) return true;
                var k: usize = 1;
                while (k <= text.len) : (k += 1) {
                    if (matchFull(inner, text[0..k]) and matchHere(rest, text[k..], anchored_end)) return true;
                }
                return false;
            },
            '*' => {
                if (matchHere(rest, text, anchored_end)) return true;
                var k: usize = 1;
                while (k <= text.len) : (k += 1) {
                    if (matchFull(inner, text[0..k]) and matchHere(rest, text[k..], anchored_end)) return true;
                }
                return false;
            },
            '+' => {
                var k: usize = 1;
                while (k <= text.len) : (k += 1) {
                    if (matchFull(inner, text[0..k]) and matchHere(rest, text[k..], anchored_end)) return true;
                }
                return false;
            },
            else => {
                var k: usize = 0;
                while (k <= text.len) : (k += 1) {
                    if (matchFull(inner, text[0..k]) and matchHere(rest, text[k..], anchored_end)) return true;
                }
                return false;
            },
        }
    }

    const atom_len = atomLenAt(pat, 0);
    const atom = pat[0..atom_len];
    var quant: u8 = 0;
    if (pat.len > atom_len and (pat[atom_len] == '*' or pat[atom_len] == '+' or pat[atom_len] == '?')) {
        quant = pat[atom_len];
    }
    const rest = pat[atom_len + (if (quant != 0) @as(usize, 1) else 0) ..];

    switch (quant) {
        '*' => {
            var i: usize = 0;
            while (true) {
                if (matchHere(rest, text[i..], anchored_end)) return true;
                if (i >= text.len or !atomMatches(atom, text[i])) break;
                i += 1;
            }
            return false;
        },
        '+' => {
            var i: usize = 0;
            while (i < text.len and atomMatches(atom, text[i])) : (i += 1) {
                if (matchHere(rest, text[i + 1 ..], anchored_end)) return true;
            }
            return false;
        },
        '?' => {
            if (text.len > 0 and atomMatches(atom, text[0])) {
                if (matchHere(rest, text[1..], anchored_end)) return true;
            }
            return matchHere(rest, text, anchored_end);
        },
        else => {
            if (text.len == 0 or !atomMatches(atom, text[0])) return false;
            return matchHere(rest, text[1..], anchored_end);
        },
    }
}

test "HostGlob spec matching examples" {
    const allocator = std.testing.allocator;

    // api.example.com matches API.EXAMPLE.COM, does not match x.api.example.com
    var g1 = try HostGlob.init(allocator, "api.example.com");
    defer g1.deinit();
    try std.testing.expect(g1.matches("API.EXAMPLE.COM"));
    try std.testing.expect(g1.matches("api.example.com"));
    try std.testing.expect(!g1.matches("x.api.example.com"));

    // *.example.com matches api.example.com, does not match a.b.example.com
    var g2 = try HostGlob.init(allocator, "*.example.com");
    defer g2.deinit();
    try std.testing.expect(g2.matches("api.example.com"));
    try std.testing.expect(!g2.matches("a.b.example.com"));
    try std.testing.expect(!g2.matches("example.com"));

    // **.example.com matches a.b.example.com, does not match example.net
    var g3 = try HostGlob.init(allocator, "**.example.com");
    defer g3.deinit();
    try std.testing.expect(g3.matches("a.b.example.com"));
    try std.testing.expect(g3.matches("api.example.com"));
    try std.testing.expect(!g3.matches("example.net"));

    // api?.example.com matches api1.example.com, does not match api12.example.com
    var g4 = try HostGlob.init(allocator, "api?.example.com");
    defer g4.deinit();
    try std.testing.expect(g4.matches("api1.example.com"));
    try std.testing.expect(!g4.matches("api12.example.com"));
    try std.testing.expect(!g4.matches("api.example.com"));

    // Escaping
    var g5 = try HostGlob.init(allocator, "api\\*.example.com");
    defer g5.deinit();
    try std.testing.expect(g5.matches("api*.example.com"));
    try std.testing.expect(!g5.matches("api123.example.com"));

    var g6 = try HostGlob.init(allocator, "api\\?.example.com");
    defer g6.deinit();
    try std.testing.expect(g6.matches("api?.example.com"));
    try std.testing.expect(!g6.matches("api1.example.com"));

    var g7 = try HostGlob.init(allocator, "host\\\\name");
    defer g7.deinit();
    try std.testing.expect(g7.matches("host\\name"));

    // Unterminated escape rejected
    try std.testing.expectError(error.UnterminatedEscape, HostGlob.init(allocator, "example.com\\"));

    // Over 512 bytes rejected
    const long_pat = "a" ** 513;
    try std.testing.expectError(error.PatternTooLong, HostGlob.init(allocator, long_pat));
    try std.testing.expectError(error.EmptyPattern, HostGlob.init(allocator, ""));
}

test "PathRegex POSIX ERE compile, match, and repeat init/deinit" {
    const allocator = std.testing.allocator;

    // Repeated init and deinit to verify regfree
    for (0..10) |_| {
        var r = try PathRegex.init(allocator, "^/api/v[0-9]+/login(\\?.*)?$");
        try std.testing.expect(r.matches("/api/v1/login"));
        try std.testing.expect(r.matches("/api/v2/login?redirect=true"));
        try std.testing.expect(!r.matches("/api/v1/logout"));
        try std.testing.expect(!r.matches("/other"));
        r.deinit();
    }

    // Invalid regex reports error
    var err_msg: []u8 = undefined;
    const compile_res = PathRegex.initWithError(allocator, "[unclosed", &err_msg);
    try std.testing.expectError(error.RegexCompilationFailed, compile_res);
    defer allocator.free(err_msg);
    try std.testing.expect(err_msg.len > 0);

    // Empty and over 512 bytes rejected
    try std.testing.expectError(error.EmptyPattern, PathRegex.init(allocator, ""));
    const long_regex = "a" ** 513;
    try std.testing.expectError(error.PatternTooLong, PathRegex.init(allocator, long_regex));

    // Path > 4096 bytes does not match and increments counter
    var r = try PathRegex.init(allocator, ".*");
    defer r.deinit();
    const long_path = try allocator.alloc(u8, 4097);
    defer allocator.free(long_path);
    @memset(long_path, 'a');
    try std.testing.expect(!r.matches(long_path));
    try std.testing.expectEqual(@as(u64, 1), r.oversized_path_count.load(.monotonic));
}
