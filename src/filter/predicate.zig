const std = @import("std");
const parser_mod = @import("parser.zig");
pub const FilterField = parser_mod.FilterField;
pub const FilterOp = parser_mod.FilterOp;
pub const FilterTerm = parser_mod.FilterTerm;
pub const FilterValue = parser_mod.FilterValue;
pub const CompiledFilter = parser_mod.CompiledFilter;
const Event = @import("../event/event.zig").Event;
const CapturedExchange = @import("../session/exchange.zig").CapturedExchange;
const detectBodySyntax = @import("../highlight/mod.zig").detectBodySyntax;
const normalizeHost = @import("../scope/model.zig").normalizeHost;

pub const SessionItem = struct {
    host: []const u8,
    method: []const u8,
    path: []const u8,
    status: ?u16,
    content_type: ?[]const u8,
    has_terminal_error: bool,

    pub fn fromEvent(ev: *const Event) SessionItem {
        const ct = ev.getContentType();
        const has_err = (ev.state == .failed or ev.state == .timed_out);
        return .{
            .host = ev.getHost(),
            .method = ev.getMethod(),
            .path = ev.getPath(),
            .status = ev.status,
            .content_type = if (ct.len > 0) ct else null,
            .has_terminal_error = has_err,
        };
    }

    pub fn fromExchange(ex: *const CapturedExchange) SessionItem {
        var method: []const u8 = "";
        var path: []const u8 = "";
        var ct: ?[]const u8 = null;

        // Extract method and path from request_raw if possible
        if (ex.request_raw.len > 0) {
            var parser = @import("../http/request_parser.zig").RequestParser.init();
            if (parser.parse(ex.request_raw) catch null) |req| {
                method = req.request_line.raw_method;
                path = req.request_line.target;
            }
        }

        if (ex.response_raw) |raw_res| {
            var parser = @import("../http/response_parser.zig").ResponseParser.init();
            if (parser.parse(raw_res) catch null) |res| {
                ct = res.getHeader("Content-Type");
            }
        }

        const has_err = (ex.error_text != null or ex.outcome == .failed or ex.outcome == .timed_out);

        return .{
            .host = ex.host,
            .method = method,
            .path = path,
            .status = ex.status,
            .content_type = ct,
            .has_terminal_error = has_err,
        };
    }

    pub fn matches(self: SessionItem, filter: *const CompiledFilter) bool {
        return matchesSessionItem(filter, self);
    }
};

fn stripPortAndNormalize(allocator: std.mem.Allocator, raw: []const u8) []u8 {
    return normalizeHost(allocator, raw) catch allocator.dupe(u8, "") catch &.{};
}

/// Evaluates a single term against a session item.
pub fn evalTerm(term: *const FilterTerm, item: SessionItem) bool {
    // Missing request host/path/method makes every term false, including negative,
    // because the captured request is structurally unusable.
    if (item.host.len == 0 or item.method.len == 0 or item.path.len == 0) {
        return false;
    }

    switch (term.field) {
        .host => {
            // Strip port if present, lowercase normalized
            var host_buf: [256]u8 = undefined;
            var h = item.host;
            // Strip brackets / port
            if (h.len > 0 and h[0] == '[') {
                if (std.mem.indexOfScalar(u8, h, ']')) |b_end| {
                    h = h[1..b_end];
                }
            } else if (std.mem.indexOfScalar(u8, h, ':')) |c_idx| {
                if (std.mem.lastIndexOfScalar(u8, h, ':') == c_idx) {
                    h = h[0..c_idx];
                }
            }
            const norm_host = if (h.len <= host_buf.len)
                std.ascii.lowerString(&host_buf, h)
            else
                h;

            switch (term.op) {
                .equal => return term.value.host_glob.matches(norm_host),
                .not_equal => return !term.value.host_glob.matches(norm_host),
                .regex_match => return term.value.host_regex.matches(norm_host),
                .regex_not_match => return !term.value.host_regex.matches(norm_host),
            }
        },
        .method => {
            const matches_method = std.ascii.eqlIgnoreCase(item.method, term.value.method);
            switch (term.op) {
                .equal => return matches_method,
                .not_equal => return !matches_method,
                else => return false,
            }
        },
        .status => {
            // For missing response status/content type, positive equality/range/regex
            // is false and negative comparison is true.
            const s = item.status orelse {
                return (term.op == .not_equal or term.op == .regex_not_match);
            };

            const in_match = switch (term.value) {
                .status_exact => |exact| (s == exact),
                .status_range => |range| (s >= range.low and s <= range.high),
                else => false,
            };

            switch (term.op) {
                .equal => return in_match,
                .not_equal => return !in_match,
                else => return false,
            }
        },
        .content_type => {
            // For missing response status/content type, positive equality/range/regex
            // is false and negative comparison is true.
            const raw_ct = item.content_type orelse {
                return (term.op == .not_equal or term.op == .regex_not_match);
            };

            // Normalize captured MIME before semicolon
            const before_semi = if (std.mem.indexOfScalar(u8, raw_ct, ';')) |pos| raw_ct[0..pos] else raw_ct;
            const trimmed = std.mem.trim(u8, before_semi, " \t\r\n");
            if (trimmed.len == 0) {
                return (term.op == .not_equal or term.op == .regex_not_match);
            }

            var ct_buf: [128]u8 = undefined;
            const lower_ct = if (trimmed.len <= ct_buf.len)
                std.ascii.lowerString(&ct_buf, trimmed)
            else
                trimmed;

            const is_match = switch (term.value) {
                .content_type_alias => |alias| switch (alias) {
                    .json => (detectBodySyntax(lower_ct) == .json),
                    .xml => (detectBodySyntax(lower_ct) == .xml),
                    .html => (detectBodySyntax(lower_ct) == .html),
                    .form => (detectBodySyntax(lower_ct) == .form),
                },
                .content_type_exact => |exact| std.ascii.eqlIgnoreCase(lower_ct, exact),
                else => false,
            };

            switch (term.op) {
                .equal => return is_match,
                .not_equal => return !is_match,
                else => return false,
            }
        },
        .path => {
            switch (term.op) {
                .equal => return std.mem.eql(u8, item.path, term.value.path_exact),
                .not_equal => return !std.mem.eql(u8, item.path, term.value.path_exact),
                .regex_match => return term.value.path_regex.matches(item.path),
                .regex_not_match => return !term.value.path_regex.matches(item.path),
            }
        },
        .error_state => {
            const has_error = item.has_terminal_error;
            const is_match = (has_error == term.value.error_state);
            switch (term.op) {
                .equal => return is_match,
                .not_equal => return !is_match,
                else => return false,
            }
        },
    }
}

/// Evaluates all terms in the compiled filter against an Event.
/// All terms are logical AND in source order.
pub fn matchesEvent(filter: *const CompiledFilter, ev: *const Event) bool {
    const item = SessionItem.fromEvent(ev);
    for (filter.terms) |*t| {
        if (!evalTerm(t, item)) return false;
    }
    return true;
}

/// Evaluates all terms in the compiled filter against a CapturedExchange.
pub fn matchesExchange(filter: *const CompiledFilter, ex: *const CapturedExchange) bool {
    const item = SessionItem.fromExchange(ex);
    for (filter.terms) |*t| {
        if (!evalTerm(t, item)) return false;
    }
    return true;
}

/// Evaluates all terms in the compiled filter against an arbitrary SessionItem.
pub fn matchesSessionItem(filter: *const CompiledFilter, item: SessionItem) bool {
    for (filter.terms) |*t| {
        if (!evalTerm(t, item)) return false;
    }
    return true;
}
