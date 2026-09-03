const std = @import("std");

const c = @cImport({
    @cInclude("regex.h");
});

pub const Token = union(enum) {
    literal: u8,
    single_non_dot, // '?' matches 1 byte except '.'
    star_non_dot,   // '*' matches 0 or more bytes except '.'
    star_any,       // '**' matches 0 or more bytes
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
            const preg_ptr: *c.regex_t = @ptrCast(&self.preg);
            c.regfree(preg_ptr);
        }
    }

    pub fn matches(self: *const PathRegex, path: []const u8) bool {
        if (path.len > 4096) {
            _ = @constCast(&self.oversized_path_count).fetchAdd(1, .monotonic);
            return false;
        }

        var scratch: [4097]u8 = undefined;
        @memcpy(scratch[0..path.len], path);
        scratch[path.len] = 0;

        const preg_ptr: *const c.regex_t = @ptrCast(&self.preg);
        const rc = c.regexec(preg_ptr, &scratch, 0, null, 0);
        return rc == 0;
    }
};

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
