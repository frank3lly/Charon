const std = @import("std");
const Theme = @import("../tui/theme.zig").Theme;

pub const Syntax = enum { plain, http, json, xml, html, form };

pub const HighlightKind = enum {
    method,
    target,
    version,
    status_success,
    status_redirect,
    status_client_error,
    status_server_error,
    header_name,
    header_value,
    punctuation,
    key,
    string,
    number,
    keyword,
    tag,
    attribute,
    comment,
    entity,
    invalid,
};

pub const HighlightSpan = struct {
    start: u32,
    end: u32,
    kind: HighlightKind,
};

pub const HighlightError = error{
    TooManySpans,
    DocumentTooLarge,
    InvalidRange,
} || std.mem.Allocator.Error;

pub const MAX_DOCUMENT_BYTES: usize = 10 * 1024 * 1024; // 10 MiB
pub const MAX_SPANS: usize = 100_000;

pub const http = @import("http.zig");
pub const json = @import("json.zig");
pub const markup = @import("markup.zig");
pub const form = @import("form.zig");
pub const cache = @import("cache.zig");
pub const HighlightCache = cache.HighlightCache;
pub const LexState = cache.LexState;

/// Detects body syntax from a normalized media type (before any semicolon, ASCII lowercase, trimmed).
pub fn detectBodySyntax(media_type_raw: ?[]const u8) Syntax {
    const raw = media_type_raw orelse return .plain;
    const before_semi = if (std.mem.indexOfScalar(u8, raw, ';')) |pos| raw[0..pos] else raw;
    const trimmed = std.mem.trim(u8, before_semi, " \t\r\n");
    if (trimmed.len == 0) return .plain;

    var buf: [128]u8 = undefined;
    if (trimmed.len > buf.len) return .plain;
    const lower = std.ascii.lowerString(&buf, trimmed);

    if (std.mem.eql(u8, lower, "application/json")) return .json;
    if (std.mem.startsWith(u8, lower, "application/") and std.mem.endsWith(u8, lower, "+json")) {
        // Nonempty subtype before "+json", e.g. "application/problem+json"
        if (lower.len > "application/".len + "+json".len) return .json;
    }

    if (std.mem.eql(u8, lower, "text/html") or std.mem.eql(u8, lower, "application/xhtml+xml")) return .html;

    if (std.mem.eql(u8, lower, "application/xml") or std.mem.eql(u8, lower, "text/xml")) return .xml;
    if (std.mem.startsWith(u8, lower, "application/") and std.mem.endsWith(u8, lower, "+xml")) {
        if (lower.len > "application/".len + "+xml".len) return .xml;
    }

    if (std.mem.eql(u8, lower, "application/x-www-form-urlencoded")) return .form;

    return .plain;
}

/// Maps HighlightKind to ANSI foreground and attribute styles using Theme semantic tokens.
pub fn styleForKind(kind: HighlightKind) []const u8 {
    return switch (kind) {
        .method => Theme.FG_ACCENT_STRONG ++ Theme.BOLD,
        .target => Theme.FG_INFO ++ Theme.UNDERLINE,
        .version => Theme.FG_MUTED,
        .status_success => Theme.FG_SUCCESS ++ Theme.BOLD,
        .status_redirect => Theme.FG_INFO ++ Theme.BOLD,
        .status_client_error => Theme.FG_WARNING ++ Theme.BOLD,
        .status_server_error => Theme.FG_DANGER ++ Theme.BOLD,
        .header_name => Theme.FG_SYNTAX_KEY,
        .header_value => Theme.FG_TEXT,
        .punctuation => Theme.FG_MUTED,
        .key => Theme.FG_SYNTAX_KEY,
        .string => Theme.FG_SYNTAX_STRING,
        .number => Theme.FG_SYNTAX_NUMBER,
        .keyword => Theme.FG_ACCENT,
        .tag => Theme.FG_SYNTAX_KEY,
        .attribute => Theme.FG_ACCENT_STRONG,
        .comment => Theme.FG_MUTED,
        .entity => Theme.FG_WARNING,
        .invalid => Theme.FG_DANGER ++ Theme.UNDERLINE,
    };
}

pub const tests = @import("tests.zig");

test {
    _ = tests;
}
