const std = @import("std");
const pattern_mod = @import("../intercept/pattern.zig");
pub const HostGlob = pattern_mod.HostGlob;

const c = @cImport({
    @cInclude("regex.h");
});

pub const LocatedArg = struct {
    bytes: []const u8,
    start_byte: u16,
};

pub const FilterField = enum {
    host,
    method,
    status,
    content_type,
    path,
    error_state,

    pub fn fromString(str: []const u8) ?FilterField {
        if (std.ascii.eqlIgnoreCase(str, "host")) return .host;
        if (std.ascii.eqlIgnoreCase(str, "method")) return .method;
        if (std.ascii.eqlIgnoreCase(str, "status")) return .status;
        if (std.ascii.eqlIgnoreCase(str, "content_type")) return .content_type;
        if (std.ascii.eqlIgnoreCase(str, "path")) return .path;
        if (std.ascii.eqlIgnoreCase(str, "error_state")) return .error_state;
        return null;
    }
};

pub const FilterOp = enum {
    equal,
    not_equal,
    regex_match,
    regex_not_match,
};

pub const Regex = struct {
    allocator: std.mem.Allocator,
    pattern: []u8,
    preg: [64]u8 align(@alignOf(*anyopaque)),

    pub fn init(allocator: std.mem.Allocator, pattern_str: []const u8) !Regex {
        if (pattern_str.len == 0) return error.EmptyPattern;
        if (pattern_str.len > 512) return error.PatternTooLong;

        var c_buf: [513]u8 = undefined;
        @memcpy(c_buf[0..pattern_str.len], pattern_str);
        c_buf[pattern_str.len] = 0;

        var preg: [64]u8 align(@alignOf(*anyopaque)) = undefined;
        @memset(&preg, 0);
        const preg_ptr: *c.regex_t = @ptrCast(&preg);

        const rc = c.regcomp(preg_ptr, &c_buf, c.REG_EXTENDED | c.REG_NOSUB);
        if (rc != 0) return error.InvalidRegex;

        const owned_pat = try allocator.dupe(u8, pattern_str);
        errdefer {
            allocator.free(owned_pat);
            c.regfree(preg_ptr);
        }

        return .{
            .allocator = allocator,
            .pattern = owned_pat,
            .preg = preg,
        };
    }

    pub fn matches(self: *const Regex, text: []const u8) bool {
        if (text.len > 4096) return false;
        var scratch: [4097]u8 = undefined;
        @memcpy(scratch[0..text.len], text);
        scratch[text.len] = 0;

        const preg_ptr: *const c.regex_t = @ptrCast(&self.preg);
        const rc = c.regexec(preg_ptr, &scratch, 0, null, 0);
        return rc == 0;
    }

    pub fn deinit(self: *Regex) void {
        if (self.pattern.len > 0) {
            self.allocator.free(self.pattern);
            self.pattern = &.{};
            const preg_ptr: *c.regex_t = @ptrCast(&self.preg);
            c.regfree(preg_ptr);
        }
    }
};

pub const ContentTypeAlias = enum {
    json,
    xml,
    html,
    form,
};

pub const FilterValue = union(enum) {
    host_glob: HostGlob,
    host_regex: Regex,
    method: []u8,
    status_exact: u16,
    status_range: struct { low: u16, high: u16 },
    content_type_alias: ContentTypeAlias,
    content_type_exact: []u8,
    path_exact: []u8,
    path_regex: Regex,
    error_state: bool,

    pub fn deinit(self: *FilterValue, allocator: std.mem.Allocator) void {
        switch (self.*) {
            .host_glob => |*g| g.deinit(),
            .host_regex => |*r| r.deinit(),
            .method => |m| allocator.free(m),
            .status_exact, .status_range => {},
            .content_type_alias => {},
            .content_type_exact => |ct| allocator.free(ct),
            .path_exact => |p| allocator.free(p),
            .path_regex => |*r| r.deinit(),
            .error_state => {},
        }
    }
};

pub const FilterTerm = struct {
    field: FilterField,
    op: FilterOp,
    value: FilterValue,

    pub fn deinit(self: *FilterTerm, allocator: std.mem.Allocator) void {
        self.value.deinit(allocator);
    }
};

pub const CompiledFilter = struct {
    allocator: std.mem.Allocator,
    terms: []FilterTerm,
    source: []u8,

    pub fn deinit(self: *CompiledFilter) void {
        for (self.terms) |*t| {
            t.deinit(self.allocator);
        }
        if (self.terms.len > 0) {
            self.allocator.free(self.terms);
            self.terms = &.{};
        }
        if (self.source.len > 0) {
            self.allocator.free(self.source);
            self.source = &.{};
        }
    }
};

pub const FilterError = error{
    EmptyExpression,
    UnknownField,
    MissingOperator,
    MissingValue,
    InvalidOperator,
    InvalidStatus,
    InvalidMethod,
    InvalidMime,
    InvalidRegex,
    TooManyTerms,
    ExpressionTooLong,
} || std.mem.Allocator.Error;

pub const FilterDiagnostic = struct {
    offset: u16,
    term_index: u8,
    message: []const u8,
    err: FilterError,
};

pub const ParseFilterResult = union(enum) {
    ok: CompiledFilter,
    err: FilterDiagnostic,
};

fn isTchar(c_byte: u8) bool {
    return switch (c_byte) {
        'a'...'z', 'A'...'Z', '0'...'9', '!', '#', '$', '%', '&', '\'', '*', '+', '-', '.', '^', '_', '`', '|', '~' => true,
        else => false,
    };
}

fn isValidMimeTypeSubtype(str: []const u8) bool {
    const slash = std.mem.indexOfScalar(u8, str, '/') orelse return false;
    if (slash == 0 or slash == str.len - 1) return false;
    // Disallow a second slash
    if (std.mem.indexOfScalar(u8, str[slash + 1 ..], '/') != null) return false;

    for (str[0..slash]) |b| {
        if (!isTchar(b)) return false;
    }
    for (str[slash + 1 ..]) |b| {
        if (!isTchar(b)) return false;
    }
    return true;
}

fn fail(
    terms: *std.ArrayList(FilterTerm),
    source_list: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
    offset: u16,
    term_index: usize,
    message: []const u8,
    err: FilterError,
) ParseFilterResult {
    for (terms.items) |*item| item.deinit(allocator);
    terms.deinit();
    source_list.deinit();
    return .{
        .err = .{
            .offset = offset,
            .term_index = @intCast(term_index),
            .message = message,
            .err = err,
        },
    };
}

pub fn parseFilter(allocator: std.mem.Allocator, args: []const LocatedArg) ParseFilterResult {
    if (args.len == 0) {
        return .{
            .err = .{
                .offset = 0,
                .term_index = 0,
                .message = "Empty filter expression",
                .err = error.EmptyExpression,
            },
        };
    }

    if (args.len > 16) {
        return .{
            .err = .{
                .offset = args[16].start_byte,
                .term_index = 16,
                .message = "Filter expression exceeds maximum of 16 terms",
                .err = error.TooManyTerms,
            },
        };
    }

    var total_len: usize = 0;
    for (args) |arg| {
        total_len += arg.bytes.len;
    }

    if (total_len == 0) {
        return .{
            .err = .{
                .offset = 0,
                .term_index = 0,
                .message = "Empty filter expression",
                .err = error.EmptyExpression,
            },
        };
    }

    if (total_len > 2048) {
        return .{
            .err = .{
                .offset = args[0].start_byte,
                .term_index = 0,
                .message = "Filter expression exceeds maximum length of 2048 bytes",
                .err = error.ExpressionTooLong,
            },
        };
    }

    var terms = std.ArrayList(FilterTerm).init(allocator);
    // Reconstruct source string for display
    var source_list = std.ArrayList(u8).init(allocator);

    for (args, 0..) |arg, term_idx| {
        if (term_idx > 0) source_list.append(' ') catch {
            return fail(&terms, &source_list, allocator, 0, term_idx, "Out of memory", error.OutOfMemory);
        };
        source_list.appendSlice(arg.bytes) catch {
            return fail(&terms, &source_list, allocator, 0, term_idx, "Out of memory", error.OutOfMemory);
        };

        const bytes = arg.bytes;
        // Parse: FIELD OP VALUE
        // First, find where FIELD ends. FIELD names are ASCII letters and underscores.
        var field_end: usize = 0;
        while (field_end < bytes.len and (std.ascii.isAlphabetic(bytes[field_end]) or bytes[field_end] == '_')) : (field_end += 1) {}

        if (field_end == 0) {
            return fail(&terms, &source_list, allocator, arg.start_byte, term_idx, "Unknown field name", error.UnknownField);
        }

        const field_str = bytes[0..field_end];
        const field = FilterField.fromString(field_str) orelse {
            return fail(&terms, &source_list, allocator, arg.start_byte, term_idx, "Unknown field name", error.UnknownField);
        };

        const remaining = bytes[field_end..];
        if (remaining.len == 0) {
            return fail(&terms, &source_list, allocator, arg.start_byte + @as(u16, @intCast(field_end)), term_idx, "Missing operator (=, !=, ~, !~)", error.MissingOperator);
        }

        var op: FilterOp = undefined;
        var op_len: usize = 0;

        if (std.mem.startsWith(u8, remaining, "!=")) {
            op = .not_equal;
            op_len = 2;
        } else if (std.mem.startsWith(u8, remaining, "!~")) {
            op = .regex_not_match;
            op_len = 2;
        } else if (std.mem.startsWith(u8, remaining, "=")) {
            op = .equal;
            op_len = 1;
        } else if (std.mem.startsWith(u8, remaining, "~")) {
            op = .regex_match;
            op_len = 1;
        } else {
            return fail(&terms, &source_list, allocator, arg.start_byte + @as(u16, @intCast(field_end)), term_idx, "Invalid operator (expected =, !=, ~, !~)", error.InvalidOperator);
        }

        // Validate operator validity for this field
        switch (field) {
            .method, .status, .content_type, .error_state => {
                if (op != .equal and op != .not_equal) {
                    return fail(&terms, &source_list, allocator, arg.start_byte + @as(u16, @intCast(field_end)), term_idx, "Operator not supported for field (only = and != are valid)", error.InvalidOperator);
                }
            },
            .host, .path => {},
        }

        const val_str = remaining[op_len..];
        if (val_str.len == 0) {
            return fail(&terms, &source_list, allocator, arg.start_byte + @as(u16, @intCast(field_end + op_len)), term_idx, "Missing value after operator", error.MissingValue);
        }

        var fval: FilterValue = undefined;

        switch (field) {
            .host => {
                if (op == .equal or op == .not_equal) {
                    const glob = HostGlob.init(allocator, val_str) catch {
                        return fail(&terms, &source_list, allocator, arg.start_byte + @as(u16, @intCast(field_end + op_len)), term_idx, "Invalid host pattern", error.InvalidRegex);
                    };
                    fval = .{ .host_glob = glob };
                } else {
                    const r = Regex.init(allocator, val_str) catch {
                        return fail(&terms, &source_list, allocator, arg.start_byte + @as(u16, @intCast(field_end + op_len)), term_idx, "Invalid POSIX regular expression", error.InvalidRegex);
                    };
                    fval = .{ .host_regex = r };
                }
            },
            .method => {
                if (val_str.len == 0) {
                    return fail(&terms, &source_list, allocator, arg.start_byte + @as(u16, @intCast(field_end + op_len)), term_idx, "Invalid HTTP method token", error.InvalidMethod);
                }
                for (val_str) |b| {
                    if (!isTchar(b)) {
                        return fail(&terms, &source_list, allocator, arg.start_byte + @as(u16, @intCast(field_end + op_len)), term_idx, "Invalid HTTP method token", error.InvalidMethod);
                    }
                }
                const owned_m = allocator.dupe(u8, val_str) catch {
                    return fail(&terms, &source_list, allocator, arg.start_byte, term_idx, "Out of memory", error.OutOfMemory);
                };
                fval = .{ .method = owned_m };
            },
            .status => {
                if (std.mem.indexOf(u8, val_str, "..")) |dot_pos| {
                    const low_str = val_str[0..dot_pos];
                    const high_str = val_str[dot_pos + 2 ..];
                    const low = std.fmt.parseInt(u16, low_str, 10) catch {
                        return fail(&terms, &source_list, allocator, arg.start_byte + @as(u16, @intCast(field_end + op_len)), term_idx, "Invalid HTTP status range: must be 100..599 and LOW<=HIGH", error.InvalidStatus);
                    };
                    const high = std.fmt.parseInt(u16, high_str, 10) catch {
                        return fail(&terms, &source_list, allocator, arg.start_byte + @as(u16, @intCast(field_end + op_len)), term_idx, "Invalid HTTP status range: must be 100..599 and LOW<=HIGH", error.InvalidStatus);
                    };
                    if (low < 100 or low > 599 or high < 100 or high > 599 or low > high) {
                        return fail(&terms, &source_list, allocator, arg.start_byte + @as(u16, @intCast(field_end + op_len)), term_idx, "Invalid HTTP status range: must be 100..599 and LOW<=HIGH", error.InvalidStatus);
                    }
                    fval = .{ .status_range = .{ .low = low, .high = high } };
                } else {
                    const status_val = std.fmt.parseInt(u16, val_str, 10) catch {
                        return fail(&terms, &source_list, allocator, arg.start_byte + @as(u16, @intCast(field_end + op_len)), term_idx, "Invalid HTTP status code: must be 100..599", error.InvalidStatus);
                    };
                    if (status_val < 100 or status_val > 599) {
                        return fail(&terms, &source_list, allocator, arg.start_byte + @as(u16, @intCast(field_end + op_len)), term_idx, "Invalid HTTP status code: must be 100..599", error.InvalidStatus);
                    }
                    fval = .{ .status_exact = status_val };
                }
            },
            .content_type => {
                if (std.ascii.eqlIgnoreCase(val_str, "json")) {
                    fval = .{ .content_type_alias = .json };
                } else if (std.ascii.eqlIgnoreCase(val_str, "xml")) {
                    fval = .{ .content_type_alias = .xml };
                } else if (std.ascii.eqlIgnoreCase(val_str, "html")) {
                    fval = .{ .content_type_alias = .html };
                } else if (std.ascii.eqlIgnoreCase(val_str, "form")) {
                    fval = .{ .content_type_alias = .form };
                } else {
                    if (!isValidMimeTypeSubtype(val_str)) {
                        return fail(&terms, &source_list, allocator, arg.start_byte + @as(u16, @intCast(field_end + op_len)), term_idx, "Invalid MIME content-type (must be json/xml/html/form or lowercase type/subtype)", error.InvalidMime);
                    }
                    const lower_mime = allocator.alloc(u8, val_str.len) catch {
                        return fail(&terms, &source_list, allocator, arg.start_byte, term_idx, "Out of memory", error.OutOfMemory);
                    };
                    for (val_str, 0..) |b, i| {
                        lower_mime[i] = std.ascii.toLower(b);
                    }
                    fval = .{ .content_type_exact = lower_mime };
                }
            },
            .path => {
                if (op == .equal or op == .not_equal) {
                    const owned_p = allocator.dupe(u8, val_str) catch {
                        return fail(&terms, &source_list, allocator, arg.start_byte, term_idx, "Out of memory", error.OutOfMemory);
                    };
                    fval = .{ .path_exact = owned_p };
                } else {
                    const r = Regex.init(allocator, val_str) catch {
                        return fail(&terms, &source_list, allocator, arg.start_byte + @as(u16, @intCast(field_end + op_len)), term_idx, "Invalid POSIX regular expression", error.InvalidRegex);
                    };
                    fval = .{ .path_regex = r };
                }
            },
            .error_state => {
                if (std.ascii.eqlIgnoreCase(val_str, "true")) {
                    fval = .{ .error_state = true };
                } else if (std.ascii.eqlIgnoreCase(val_str, "false")) {
                    fval = .{ .error_state = false };
                } else {
                    return fail(&terms, &source_list, allocator, arg.start_byte + @as(u16, @intCast(field_end + op_len)), term_idx, "Invalid error_state value (must be true or false)", error.MissingValue);
                }
            },
        }

        terms.append(.{
            .field = field,
            .op = op,
            .value = fval,
        }) catch {
            fval.deinit(allocator);
            return fail(&terms, &source_list, allocator, arg.start_byte, term_idx, "Out of memory", error.OutOfMemory);
        };
    }

    const compiled_terms = terms.toOwnedSlice() catch {
        return fail(&terms, &source_list, allocator, 0, 0, "Out of memory", error.OutOfMemory);
    };

    const compiled_source = source_list.toOwnedSlice() catch {
        for (compiled_terms) |*t| t.deinit(allocator);
        allocator.free(compiled_terms);
        return .{
            .err = .{
                .offset = 0,
                .term_index = 0,
                .message = "Out of memory",
                .err = error.OutOfMemory,
            },
        };
    };

    return .{
        .ok = .{
            .allocator = allocator,
            .terms = compiled_terms,
            .source = compiled_source,
        },
    };
}
