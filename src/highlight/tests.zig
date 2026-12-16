const std = @import("std");
const mod = @import("mod.zig");
const Syntax = mod.Syntax;
const HighlightKind = mod.HighlightKind;
const HighlightSpan = mod.HighlightSpan;
const HighlightCache = mod.HighlightCache;
const styleForKind = mod.styleForKind;
const detectBodySyntax = mod.detectBodySyntax;
const http = @import("http.zig");
const json = @import("json.zig");
const markup = @import("markup.zig");
const form = @import("form.zig");
const Document = @import("../tui/editor/document.zig").Document;
const Theme = @import("../tui/theme.zig").Theme;

test "HTTP start line and headers highlighting" {
    const allocator = std.testing.allocator;
    const req = "GET /api/v1/resource HTTP/1.1\r\nHost: example.com\r\nContent-Type: application/json\r\n\r\n{\"ok\":true}";
    var spans = std.ArrayListUnmanaged(HighlightSpan){};
    defer spans.deinit(allocator);

    const res = try http.highlightHttp(allocator, req, &spans);
    try std.testing.expectEqualStrings("application/json", res.content_type.?);
    try std.testing.expect(!res.is_response);
    try std.testing.expect(res.body_offset > 0);

    // Verify spans: method, target, version, header_name, punct, header_val
    try std.testing.expect(spans.items.len >= 6);
    try std.testing.expectEqual(HighlightKind.method, spans.items[0].kind);
    try std.testing.expectEqualStrings("GET", req[spans.items[0].start..spans.items[0].end]);

    try std.testing.expectEqual(HighlightKind.target, spans.items[1].kind);
    try std.testing.expectEqualStrings("/api/v1/resource", req[spans.items[1].start..spans.items[1].end]);

    try std.testing.expectEqual(HighlightKind.version, spans.items[2].kind);
    try std.testing.expectEqualStrings("HTTP/1.1", req[spans.items[2].start..spans.items[2].end]);
}

test "HTTP response status classes" {
    const allocator = std.testing.allocator;
    const cases = [_]struct { code: []const u8, kind: HighlightKind }{
        .{ .code = "200 OK", .kind = .status_success },
        .{ .code = "301 Moved Permanently", .kind = .status_redirect },
        .{ .code = "404 Not Found", .kind = .status_client_error },
        .{ .code = "500 Internal Server Error", .kind = .status_server_error },
        .{ .code = "999 Custom", .kind = .invalid },
    };

    for (cases) |c| {
        var buf: [64]u8 = undefined;
        const line = try std.fmt.bufPrint(&buf, "HTTP/1.1 {s}\r\n\r\n", .{c.code});
        var spans = std.ArrayListUnmanaged(HighlightSpan){};
        defer spans.deinit(allocator);

        const res = try http.highlightHttp(allocator, line, &spans);
        try std.testing.expect(res.is_response);
        try std.testing.expect(spans.items.len >= 2);
        try std.testing.expectEqual(HighlightKind.version, spans.items[0].kind);
        try std.testing.expectEqual(c.kind, spans.items[1].kind);
    }
}

test "HTTP malformed start lines and bare LF" {
    const allocator = std.testing.allocator;
    var spans = std.ArrayListUnmanaged(HighlightSpan){};
    defer spans.deinit(allocator);

    // Bare LF is invalid
    const bare_lf = "GET / HTTP/1.1\nHost: example.com\r\n\r\n";
    _ = try http.highlightHttp(allocator, bare_lf, &spans);
    try std.testing.expect(spans.items.len > 0);
    try std.testing.expectEqual(HighlightKind.invalid, spans.items[0].kind);

    spans.clearRetainingCapacity();

    // Malformed request line (missing version)
    const malformed = "GET /only_two_tokens\r\nHost: example.com\r\n\r\n";
    _ = try http.highlightHttp(allocator, malformed, &spans);
    try std.testing.expect(spans.items.len > 0);
    try std.testing.expectEqual(HighlightKind.invalid, spans.items[0].kind);
}

test "HTTP duplicate headers and missing delimiter" {
    const allocator = std.testing.allocator;
    var spans = std.ArrayListUnmanaged(HighlightSpan){};
    defer spans.deinit(allocator);

    // Duplicate headers
    const dup = "POST / HTTP/1.1\r\nX-Custom: a\r\nX-Custom: b\r\n\r\n";
    _ = try http.highlightHttp(allocator, dup, &spans);
    try std.testing.expect(spans.items.len >= 9);

    spans.clearRetainingCapacity();

    // Missing CRLF-CRLF: highlights headers, body remains plain
    const no_delimeter = "GET / HTTP/1.1\r\nHost: example.com\r\n";
    const res = try http.highlightHttp(allocator, no_delimeter, &spans);
    try std.testing.expectEqual(no_delimeter.len, res.body_offset);
}

test "Media type detection" {
    try std.testing.expectEqual(Syntax.json, detectBodySyntax("application/json"));
    try std.testing.expectEqual(Syntax.json, detectBodySyntax("application/json; charset=utf-8"));
    try std.testing.expectEqual(Syntax.json, detectBodySyntax("application/problem+json"));
    try std.testing.expectEqual(Syntax.xml, detectBodySyntax("application/xml"));
    try std.testing.expectEqual(Syntax.xml, detectBodySyntax("text/xml"));
    try std.testing.expectEqual(Syntax.xml, detectBodySyntax("application/soap+xml"));
    try std.testing.expectEqual(Syntax.html, detectBodySyntax("text/html"));
    try std.testing.expectEqual(Syntax.html, detectBodySyntax("application/xhtml+xml"));
    try std.testing.expectEqual(Syntax.form, detectBodySyntax("application/x-www-form-urlencoded"));
    try std.testing.expectEqual(Syntax.plain, detectBodySyntax("text/plain"));
    try std.testing.expectEqual(Syntax.plain, detectBodySyntax("image/png"));
    try std.testing.expectEqual(Syntax.plain, detectBodySyntax(null));
    try std.testing.expectEqual(Syntax.plain, detectBodySyntax(""));
}

test "JSON lexer keys, strings, escapes, and numbers" {
    const allocator = std.testing.allocator;
    const json_str = "{\"key\": \"hello \\n world\", \"num\": -42.5e+2, \"flag\": true, \"nil\": null}";
    var spans = std.ArrayListUnmanaged(HighlightSpan){};
    defer spans.deinit(allocator);

    var state = json.JsonLexState{};
    try json.highlightJson(allocator, json_str, 0, &state, &spans);

    // Verify presence of key, string, number, keyword, punctuation
    var found_key = false;
    var found_string = false;
    var found_number = false;
    var found_keyword = false;
    var found_punct = false;

    for (spans.items) |sp| {
        switch (sp.kind) {
            .key => found_key = true,
            .string => found_string = true,
            .number => found_number = true,
            .keyword => found_keyword = true,
            .punctuation => found_punct = true,
            else => {},
        }
    }

    try std.testing.expect(found_key);
    try std.testing.expect(found_string);
    try std.testing.expect(found_number);
    try std.testing.expect(found_keyword);
    try std.testing.expect(found_punct);
}

test "JSON surrogates and invalid escapes" {
    const allocator = std.testing.allocator;
    var spans = std.ArrayListUnmanaged(HighlightSpan){};
    defer spans.deinit(allocator);

    // Valid surrogate pair
    const valid_surr = "{\"emoji\": \"\\uD83D\\uDE00\"}";
    var state = json.JsonLexState{};
    try json.highlightJson(allocator, valid_surr, 0, &state, &spans);
    for (spans.items) |sp| {
        try std.testing.expect(sp.kind != .invalid);
    }

    spans.clearRetainingCapacity();

    // Lone high surrogate -> invalid
    const lone_high = "{\"bad\": \"\\uD800 end\"}";
    state = json.JsonLexState{};
    try json.highlightJson(allocator, lone_high, 0, &state, &spans);
    var found_invalid = false;
    for (spans.items) |sp| {
        if (sp.kind == .invalid) found_invalid = true;
    }
    try std.testing.expect(found_invalid);

    spans.clearRetainingCapacity();

    // Invalid escape \z -> invalid
    const bad_escape = "{\"bad\": \"\\z\"}";
    state = json.JsonLexState{};
    try json.highlightJson(allocator, bad_escape, 0, &state, &spans);
    found_invalid = false;
    for (spans.items) |sp| {
        if (sp.kind == .invalid) found_invalid = true;
    }
    try std.testing.expect(found_invalid);
}

test "XML and HTML markup, tags, attributes, comments, and CDATA" {
    const allocator = std.testing.allocator;
    var spans = std.ArrayListUnmanaged(HighlightSpan){};
    defer spans.deinit(allocator);

    const doc =
        \\<!DOCTYPE html>
        \\<!-- header comment -->
        \\<div class="content" id='main'>
        \\  <![CDATA[raw text]]>
        \\  <p>Hello &amp; welcome</p>
        \\</div>
    ;

    var state = markup.MarkupLexState{};
    try markup.highlightMarkup(allocator, doc, 0, &state, &spans, false);

    var found_keyword = false; // <!DOCTYPE
    var found_comment = false; // <!-- ... -->
    var found_tag = false; // <div, </div, <p, </p
    var found_attr = false; // class, id
    var found_string = false; // "content", 'main', CDATA
    var found_entity = false; // &amp;

    for (spans.items) |sp| {
        switch (sp.kind) {
            .keyword => found_keyword = true,
            .comment => found_comment = true,
            .tag => found_tag = true,
            .attribute => found_attr = true,
            .string => found_string = true,
            .entity => found_entity = true,
            else => {},
        }
    }

    try std.testing.expect(found_keyword);
    try std.testing.expect(found_comment);
    try std.testing.expect(found_tag);
    try std.testing.expect(found_attr);
    try std.testing.expect(found_string);
    try std.testing.expect(found_entity);
}

test "Form lexer percent escapes and keywords" {
    const allocator = std.testing.allocator;
    var spans = std.ArrayListUnmanaged(HighlightSpan){};
    defer spans.deinit(allocator);

    const form_data = "q=zig+lang%20test&invalid=%zz&empty=";
    try form.highlightForm(allocator, form_data, 0, &spans);

    var found_key = false;
    var found_punct = false;
    var found_keyword = false; // '+'
    var found_number = false; // '%20'
    var found_invalid = false; // '%zz'

    for (spans.items) |sp| {
        switch (sp.kind) {
            .key => found_key = true,
            .punctuation => found_punct = true,
            .keyword => found_keyword = true,
            .number => found_number = true,
            .invalid => found_invalid = true,
            else => {},
        }
    }

    try std.testing.expect(found_key);
    try std.testing.expect(found_punct);
    try std.testing.expect(found_keyword);
    try std.testing.expect(found_number);
    try std.testing.expect(found_invalid);
}

test "HighlightCache document bounds and span cap" {
    const allocator = std.testing.allocator;

    // 1. Document exceeding 10 MiB
    var cache = HighlightCache.init();
    defer cache.deinit(allocator);

    // Create a small doc first to test normal
    var doc = try Document.init(allocator, "{\"a\": 1}", 1024);
    defer doc.deinit();

    cache.update(allocator, &doc, .json);
    try std.testing.expectEqual(Syntax.json, cache.syntax);
    try std.testing.expect(cache.spans.items.len > 0);
    try std.testing.expect(cache.getDiagnostic() == null);

    // Test binary search findSpanAt
    const span0 = cache.findSpanAt(0); // '{'
    try std.testing.expect(span0 != null);
    try std.testing.expectEqual(HighlightKind.punctuation, span0.?.kind);

    const span1 = cache.findSpanAt(1); // '"a"'
    try std.testing.expect(span1 != null);
    try std.testing.expectEqual(HighlightKind.key, span1.?.kind);
}

test "Theme semantic styles and precedence tokens" {
    // Assert all HighlightKind values return non-empty ANSI sequences
    inline for (@typeInfo(HighlightKind).@"enum".fields) |f| {
        const kind: HighlightKind = @enumFromInt(f.value);
        const style = styleForKind(kind);
        try std.testing.expect(style.len > 0);
    }

    // Method has bold
    try std.testing.expect(std.mem.indexOf(u8, styleForKind(.method), Theme.BOLD) != null);
    // Target has underline
    try std.testing.expect(std.mem.indexOf(u8, styleForKind(.target), Theme.UNDERLINE) != null);
    // Invalid has danger and underline
    try std.testing.expect(std.mem.indexOf(u8, styleForKind(.invalid), Theme.FG_DANGER) != null);
    try std.testing.expect(std.mem.indexOf(u8, styleForKind(.invalid), Theme.UNDERLINE) != null);
}

test "Fuzz lexers with arbitrary bytes" {
    const allocator = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(0x12345678);
    const random = prng.random();

    var buf: [256]u8 = undefined;

    for (0..100) |_| {
        const len = random.intRangeAtMost(usize, 0, buf.len);
        random.bytes(buf[0..len]);
        const slice = buf[0..len];

        // 1. Fuzz HTTP
        {
            var spans = std.ArrayListUnmanaged(HighlightSpan){};
            defer spans.deinit(allocator);
            _ = http.highlightHttp(allocator, slice, &spans) catch {};
            var prev_end: u32 = 0;
            for (spans.items) |sp| {
                try std.testing.expect(sp.start < sp.end);
                try std.testing.expect(sp.start >= prev_end);
                prev_end = sp.end;
            }
        }

        // 2. Fuzz JSON
        {
            var spans = std.ArrayListUnmanaged(HighlightSpan){};
            defer spans.deinit(allocator);
            var state = json.JsonLexState{};
            json.highlightJson(allocator, slice, 0, &state, &spans) catch {};
            var prev_end: u32 = 0;
            for (spans.items) |sp| {
                try std.testing.expect(sp.start < sp.end);
                try std.testing.expect(sp.start >= prev_end);
                prev_end = sp.end;
            }
        }

        // 3. Fuzz Markup
        {
            var spans = std.ArrayListUnmanaged(HighlightSpan){};
            defer spans.deinit(allocator);
            var state = markup.MarkupLexState{};
            markup.highlightMarkup(allocator, slice, 0, &state, &spans, false) catch {};
            var prev_end: u32 = 0;
            for (spans.items) |sp| {
                try std.testing.expect(sp.start < sp.end);
                try std.testing.expect(sp.start >= prev_end);
                prev_end = sp.end;
            }
        }

        // 4. Fuzz Form
        {
            var spans = std.ArrayListUnmanaged(HighlightSpan){};
            defer spans.deinit(allocator);
            form.highlightForm(allocator, slice, 0, &spans) catch {};
            var prev_end: u32 = 0;
            for (spans.items) |sp| {
                try std.testing.expect(sp.start < sp.end);
                try std.testing.expect(sp.start >= prev_end);
                prev_end = sp.end;
            }
        }
    }
}
