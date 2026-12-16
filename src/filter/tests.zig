const std = @import("std");
const filter_mod = @import("mod.zig");
const parseFilter = filter_mod.parseFilter;
const LocatedArg = filter_mod.LocatedArg;
const matchesSessionItem = filter_mod.matchesSessionItem;
const SessionItem = filter_mod.SessionItem;

test "Filter parser: basic valid expressions" {
    const allocator = std.testing.allocator;

    const args = [_]LocatedArg{
        .{ .bytes = "host=*.example.com", .start_byte = 0 },
        .{ .bytes = "method=GET", .start_byte = 19 },
        .{ .bytes = "status=200..299", .start_byte = 30 },
        .{ .bytes = "content_type=json", .start_byte = 46 },
        .{ .bytes = "path=/api/v1/items", .start_byte = 64 },
        .{ .bytes = "error_state=false", .start_byte = 83 },
    };

    const res = parseFilter(allocator, &args);
    switch (res) {
        .ok => |f| {
            var filter = f;
            defer filter.deinit();
            try std.testing.expectEqual(@as(usize, 6), filter.terms.len);
            try std.testing.expectEqual(filter_mod.FilterField.host, filter.terms[0].field);
            try std.testing.expectEqual(filter_mod.FilterOp.equal, filter.terms[0].op);
            try std.testing.expectEqual(filter_mod.FilterField.method, filter.terms[1].field);
            try std.testing.expectEqual(filter_mod.FilterField.status, filter.terms[2].field);
            try std.testing.expectEqual(filter_mod.FilterField.content_type, filter.terms[3].field);
            try std.testing.expectEqual(filter_mod.FilterField.path, filter.terms[4].field);
            try std.testing.expectEqual(filter_mod.FilterField.error_state, filter.terms[5].field);
        },
        .err => |diag| {
            std.debug.print("Parse error: {s} at offset {d}\n", .{ diag.message, diag.offset });
            return error.TestUnexpectedResult;
        },
    }
}

test "Filter parser: regex operators on host and path" {
    const allocator = std.testing.allocator;

    const args = [_]LocatedArg{
        .{ .bytes = "host~^api[0-9]+\\.test$", .start_byte = 0 },
        .{ .bytes = "path!~^/static/.*", .start_byte = 25 },
    };

    const res = parseFilter(allocator, &args);
    switch (res) {
        .ok => |f| {
            var filter = f;
            defer filter.deinit();
            try std.testing.expectEqual(@as(usize, 2), filter.terms.len);
            try std.testing.expectEqual(filter_mod.FilterOp.regex_match, filter.terms[0].op);
            try std.testing.expectEqual(filter_mod.FilterOp.regex_not_match, filter.terms[1].op);
        },
        .err => return error.TestUnexpectedResult,
    }
}

test "Filter parser: invalid operators on fixed fields" {
    const allocator = std.testing.allocator;

    // method does not support regex ~
    const args1 = [_]LocatedArg{
        .{ .bytes = "method~GET", .start_byte = 0 },
    };
    const res1 = parseFilter(allocator, &args1);
    switch (res1) {
        .ok => return error.TestUnexpectedResult,
        .err => |diag| {
            try std.testing.expectEqual(filter_mod.FilterError.InvalidOperator, diag.err);
        },
    }

    // status does not support regex !~
    const args2 = [_]LocatedArg{
        .{ .bytes = "status!~200", .start_byte = 0 },
    };
    const res2 = parseFilter(allocator, &args2);
    switch (res2) {
        .ok => return error.TestUnexpectedResult,
        .err => |diag| {
            try std.testing.expectEqual(filter_mod.FilterError.InvalidOperator, diag.err);
        },
    }

    // content_type does not support ~
    const args3 = [_]LocatedArg{
        .{ .bytes = "content_type~json", .start_byte = 0 },
    };
    const res3 = parseFilter(allocator, &args3);
    switch (res3) {
        .ok => return error.TestUnexpectedResult,
        .err => |diag| {
            try std.testing.expectEqual(filter_mod.FilterError.InvalidOperator, diag.err);
        },
    }
}

test "Filter parser: invalid syntax and values" {
    const allocator = std.testing.allocator;

    // Unknown field
    const r_uf = parseFilter(allocator, &[_]LocatedArg{.{ .bytes = "foo=bar", .start_byte = 10 }});
    try std.testing.expectEqual(filter_mod.FilterError.UnknownField, r_uf.err.err);
    try std.testing.expectEqual(@as(u16, 10), r_uf.err.offset);

    // Missing operator
    const r_mo = parseFilter(allocator, &[_]LocatedArg{.{ .bytes = "host", .start_byte = 5 }});
    try std.testing.expectEqual(filter_mod.FilterError.MissingOperator, r_mo.err.err);

    // Missing value
    const r_mv = parseFilter(allocator, &[_]LocatedArg{.{ .bytes = "host=", .start_byte = 0 }});
    try std.testing.expectEqual(filter_mod.FilterError.MissingValue, r_mv.err.err);

    // Invalid status (non-numeric)
    const r_is1 = parseFilter(allocator, &[_]LocatedArg{.{ .bytes = "status=abc", .start_byte = 0 }});
    try std.testing.expectEqual(filter_mod.FilterError.InvalidStatus, r_is1.err.err);

    // Invalid status range (low > high)
    const r_is2 = parseFilter(allocator, &[_]LocatedArg{.{ .bytes = "status=400..200", .start_byte = 0 }});
    try std.testing.expectEqual(filter_mod.FilterError.InvalidStatus, r_is2.err.err);

    // Invalid method
    const r_im = parseFilter(allocator, &[_]LocatedArg{.{ .bytes = "method=GET/POST", .start_byte = 0 }});
    try std.testing.expectEqual(filter_mod.FilterError.InvalidMethod, r_im.err.err);

    // Invalid mime
    const r_mime = parseFilter(allocator, &[_]LocatedArg{.{ .bytes = "content_type=not_a_mime", .start_byte = 0 }});
    try std.testing.expectEqual(filter_mod.FilterError.InvalidMime, r_mime.err.err);

    // Invalid regex
    const r_re = parseFilter(allocator, &[_]LocatedArg{.{ .bytes = "path~[invalid", .start_byte = 0 }});
    try std.testing.expectEqual(filter_mod.FilterError.InvalidRegex, r_re.err.err);
}

test "Filter predicate: missing request vs response fields" {
    const allocator = std.testing.allocator;

    // Filter requiring host!=evil.com
    const f_host_res = parseFilter(allocator, &[_]LocatedArg{.{ .bytes = "host!=evil.com", .start_byte = 0 }});
    var f_host = f_host_res.ok;
    defer f_host.deinit();

    // Structurally unusable request (missing host or method) makes every term FALSE (even negative)
    const broken_item = SessionItem{
        .host = "",
        .method = "GET",
        .path = "/test",
        .status = 200,
        .content_type = null,
        .has_terminal_error = false,
    };
    try std.testing.expect(!matchesSessionItem(&f_host, broken_item));

    // Missing response status: positive equality is false, negative comparison is true
    const f_status_pos_res = parseFilter(allocator, &[_]LocatedArg{.{ .bytes = "status=200", .start_byte = 0 }});
    var f_status_pos = f_status_pos_res.ok;
    defer f_status_pos.deinit();

    const f_status_neg_res = parseFilter(allocator, &[_]LocatedArg{.{ .bytes = "status!=200", .start_byte = 0 }});
    var f_status_neg = f_status_neg_res.ok;
    defer f_status_neg.deinit();

    const pending_item = SessionItem{
        .host = "api.test",
        .method = "GET",
        .path = "/test",
        .status = null,
        .content_type = null,
        .has_terminal_error = false,
    };
    try std.testing.expect(!matchesSessionItem(&f_status_pos, pending_item));
    try std.testing.expect(matchesSessionItem(&f_status_neg, pending_item));
}

test "Filter predicate: content-type aliases and normalization" {
    const allocator = std.testing.allocator;

    const f_json_res = parseFilter(allocator, &[_]LocatedArg{.{ .bytes = "content_type=json", .start_byte = 0 }});
    var f_json = f_json_res.ok;
    defer f_json.deinit();

    const item_json1 = SessionItem{
        .host = "api.test",
        .method = "GET",
        .path = "/test",
        .status = 200,
        .content_type = "application/json; charset=utf-8",
        .has_terminal_error = false,
    };
    try std.testing.expect(matchesSessionItem(&f_json, item_json1));

    const item_json2 = SessionItem{
        .host = "api.test",
        .method = "GET",
        .path = "/test",
        .status = 200,
        .content_type = "application/problem+json",
        .has_terminal_error = false,
    };
    try std.testing.expect(matchesSessionItem(&f_json, item_json2));

    const item_html = SessionItem{
        .host = "api.test",
        .method = "GET",
        .path = "/test",
        .status = 200,
        .content_type = "text/html; charset=utf-8",
        .has_terminal_error = false,
    };
    try std.testing.expect(!matchesSessionItem(&f_json, item_html));
}

test "Filter predicate: status ranges and error state" {
    const allocator = std.testing.allocator;

    const f_err_res = parseFilter(allocator, &[_]LocatedArg{
        .{ .bytes = "status=400..499", .start_byte = 0 },
        .{ .bytes = "error_state=true", .start_byte = 17 },
    });
    var f_err = f_err_res.ok;
    defer f_err.deinit();

    const matching_item = SessionItem{
        .host = "api.test",
        .method = "POST",
        .path = "/submit",
        .status = 404,
        .content_type = null,
        .has_terminal_error = true,
    };
    try std.testing.expect(matchesSessionItem(&f_err, matching_item));

    const non_matching_item = SessionItem{
        .host = "api.test",
        .method = "POST",
        .path = "/submit",
        .status = 200,
        .content_type = null,
        .has_terminal_error = true,
    };
    try std.testing.expect(!matchesSessionItem(&f_err, non_matching_item));
}

test "Filter parser: limits and edge cases" {
    const allocator = std.testing.allocator;

    // 1. Empty expression
    const r_empty = parseFilter(allocator, &[_]LocatedArg{});
    try std.testing.expectEqual(filter_mod.FilterError.EmptyExpression, r_empty.err.err);

    // 2. Too many terms (> 16)
    var terms17: [17]LocatedArg = undefined;
    for (&terms17, 0..) |*t, i| {
        t.* = .{ .bytes = "method=GET", .start_byte = @intCast(i * 10) };
    }
    const r_tmt = parseFilter(allocator, &terms17);
    try std.testing.expectEqual(filter_mod.FilterError.TooManyTerms, r_tmt.err.err);
    try std.testing.expectEqual(@as(u8, 16), r_tmt.err.term_index);

    // 3. Combined length > 2048 bytes
    var big_val: [2100]u8 = undefined;
    @memset(big_val[0..9], "path=/a"[0]);
    @memset(big_val[9..], 'x');
    const r_long = parseFilter(allocator, &[_]LocatedArg{.{ .bytes = &big_val, .start_byte = 0 }});
    try std.testing.expectEqual(filter_mod.FilterError.ExpressionTooLong, r_long.err.err);

    // 4. Regex pattern length > 512 bytes
    var big_re: [600]u8 = undefined;
    const re_prefix = "path~";
    @memcpy(big_re[0..re_prefix.len], re_prefix);
    @memset(big_re[re_prefix.len..], 'a');
    const r_re_len = parseFilter(allocator, &[_]LocatedArg{.{ .bytes = &big_re, .start_byte = 0 }});
    try std.testing.expectEqual(filter_mod.FilterError.InvalidRegex, r_re_len.err.err);
}
