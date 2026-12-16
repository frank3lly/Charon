const std = @import("std");
const editor_mod = @import("editor.zig");
const Editor = editor_mod.Editor;
const checkEligibility = editor_mod.checkEligibility;
const getEligibilityErrorMessage = editor_mod.getEligibilityErrorMessage;
const isAllowedContentType = editor_mod.isAllowedContentType;
const Document = @import("document.zig").Document;

test "Document: line index for empty, single line, final CRLF, and consecutive blank lines" {
    const allocator = std.testing.allocator;

    // Empty doc
    var d_empty = try Document.init(allocator, "", 1024);
    defer d_empty.deinit();
    try std.testing.expectEqual(@as(usize, 1), d_empty.lineCount());
    const r_empty = d_empty.lineRange(0).?;
    try std.testing.expectEqual(@as(usize, 0), r_empty.start);
    try std.testing.expectEqual(@as(usize, 0), r_empty.content_end);
    try std.testing.expectEqual(@as(usize, 0), r_empty.next_start);

    // Single line without CRLF
    var d_single = try Document.init(allocator, "Hello", 1024);
    defer d_single.deinit();
    try std.testing.expectEqual(@as(usize, 1), d_single.lineCount());
    const r_single = d_single.lineRange(0).?;
    try std.testing.expectEqual(@as(usize, 0), r_single.start);
    try std.testing.expectEqual(@as(usize, 5), r_single.content_end);
    try std.testing.expectEqual(@as(usize, 5), r_single.next_start);

    // Final CRLF: produces 2 lines
    var d_crlf = try Document.init(allocator, "Line1\r\n", 1024);
    defer d_crlf.deinit();
    try std.testing.expectEqual(@as(usize, 2), d_crlf.lineCount());
    const r0 = d_crlf.lineRange(0).?;
    try std.testing.expectEqual(@as(usize, 0), r0.start);
    try std.testing.expectEqual(@as(usize, 5), r0.content_end);
    try std.testing.expectEqual(@as(usize, 7), r0.next_start);
    const r1 = d_crlf.lineRange(1).?;
    try std.testing.expectEqual(@as(usize, 7), r1.start);
    try std.testing.expectEqual(@as(usize, 7), r1.content_end);

    // Consecutive blank lines: \r\n\r\n
    var d_blank = try Document.init(allocator, "\r\n\r\n", 1024);
    defer d_blank.deinit();
    try std.testing.expectEqual(@as(usize, 3), d_blank.lineCount());
    try std.testing.expectEqual(@as(usize, 0), d_blank.lineRange(0).?.content_end);
    try std.testing.expectEqual(@as(usize, 2), d_blank.lineRange(1).?.content_end);
}

test "Document & Editor: CRLF treated as atomic; cursor never enters its middle" {
    const allocator = std.testing.allocator;

    var ed = try Editor.init(allocator, "AB\r\nCD", 1024);
    defer ed.deinit();

    // Cursor starts at 0 ('A')
    try std.testing.expectEqual(@as(usize, 0), ed.cursor());

    // Move right -> 1 ('B')
    _ = try ed.applyAction(.move_right, 10, 80);
    try std.testing.expectEqual(@as(usize, 1), ed.cursor());

    // Move right -> 2 (before \r\n)
    _ = try ed.applyAction(.move_right, 10, 80);
    try std.testing.expectEqual(@as(usize, 2), ed.cursor());

    // Move right -> must skip BOTH \r and \n to offset 4 ('C')!
    _ = try ed.applyAction(.move_right, 10, 80);
    try std.testing.expectEqual(@as(usize, 4), ed.cursor());

    // Move left -> must skip back over BOTH \n and \r to offset 2!
    _ = try ed.applyAction(.move_left, 10, 80);
    try std.testing.expectEqual(@as(usize, 2), ed.cursor());

    // Backspace at offset 4 deletes both \r and \n
    try ed.document.buffer.setCursor(4);
    _ = try ed.applyAction(.backspace, 10, 80);
    try std.testing.expectEqual(@as(usize, 2), ed.cursor());
    const s = try ed.document.buffer.toOwnedSlice(allocator);
    defer allocator.free(s);
    try std.testing.expectEqualStrings("ABCD", s);
}

test "Editor: Multi-byte UTF-8 insertion, movement, and deletion" {
    const allocator = std.testing.allocator;

    var ed = try Editor.init(allocator, "A", 1024);
    defer ed.deinit();

    // Move cursor to end
    _ = try ed.applyAction(.move_right, 10, 80);
    try std.testing.expectEqual(@as(usize, 1), ed.cursor());

    // Insert '€' (U+20AC, 3 bytes: E2 82 AC)
    _ = try ed.applyAction(.{ .insert_codepoint = 0x20AC }, 10, 80);
    try std.testing.expectEqual(@as(usize, 4), ed.cursor());

    // Insert 'B'
    _ = try ed.applyAction(.{ .insert_codepoint = 'B' }, 10, 80);
    try std.testing.expectEqual(@as(usize, 5), ed.cursor());

    // Move left from 'B' -> before 'B' (offset 4)
    _ = try ed.applyAction(.move_left, 10, 80);
    try std.testing.expectEqual(@as(usize, 4), ed.cursor());

    // Move left from '€' -> skips all 3 bytes to offset 1!
    _ = try ed.applyAction(.move_left, 10, 80);
    try std.testing.expectEqual(@as(usize, 1), ed.cursor());

    // Move right over '€' -> skips all 3 bytes to offset 4!
    _ = try ed.applyAction(.move_right, 10, 80);
    try std.testing.expectEqual(@as(usize, 4), ed.cursor());

    // Backspace deletes entire 3-byte '€' atom
    _ = try ed.applyAction(.backspace, 10, 80);
    try std.testing.expectEqual(@as(usize, 1), ed.cursor());
    const s = try ed.document.buffer.toOwnedSlice(allocator);
    defer allocator.free(s);
    try std.testing.expectEqualStrings("AB", s);

    // Invalid codepoint rejection (e.g. NUL or surrogate)
    _ = try ed.applyAction(.{ .insert_codepoint = 0 }, 10, 80);
    _ = try ed.applyAction(.{ .insert_codepoint = 0xD800 }, 10, 80);
    _ = try ed.applyAction(.{ .insert_codepoint = 0x7F }, 10, 80);
    try std.testing.expectEqual(@as(usize, 2), ed.document.buffer.len());
}

test "Editor: Up/down preferred column across short and tabbed lines" {
    const allocator = std.testing.allocator;

    const initial = "Line 1 is very long\r\nShort\r\n\tTabbed line";
    var ed = try Editor.init(allocator, initial, 1024);
    defer ed.deinit();

    // Position cursor at column 15 on Line 1 ("is very long")
    try ed.document.buffer.setCursor(15);
    ed.preferred_column = 15;

    // Move down to Line 2 ("Short", max column 5): cursor clamps to 5
    _ = try ed.applyAction(.move_down, 10, 80);
    try std.testing.expectEqual(@as(usize, 1), ed.currentLine());
    try std.testing.expectEqual(@as(usize, 5), ed.currentColumn());
    // Preferred column is still 15!
    try std.testing.expectEqual(@as(usize, 15), ed.preferred_column);

    // Move down to Line 3 ("\tTabbed line"):
    // \t is col 4. 'T' is col 4, 'a' is col 5, ..., col 15 is restored!
    _ = try ed.applyAction(.move_down, 10, 80);
    try std.testing.expectEqual(@as(usize, 2), ed.currentLine());
    try std.testing.expectEqual(@as(usize, 15), ed.currentColumn());
}

test "Editor: Exact delete_word_before (Ctrl-w) and delete_to_line_start (Ctrl-u)" {
    const allocator = std.testing.allocator;

    var ed = try Editor.init(allocator, "GET /api/v1/users   HTTP/1.1", 1024);
    defer ed.deinit();

    // Set cursor at offset 20 (after "users   ")
    try ed.document.buffer.setCursor(20);

    // Ctrl-w deletes trailing spaces AND "/api/v1/users" -> leaves "GET HTTP/1.1"
    _ = try ed.applyAction(.delete_word_before, 10, 80);
    const s1 = try ed.document.buffer.toOwnedSlice(allocator);
    defer allocator.free(s1);
    try std.testing.expectEqualStrings("GET HTTP/1.1", s1);

    // Ctrl-u deletes to line start -> leaves "HTTP/1.1"
    _ = try ed.applyAction(.delete_to_line_start, 10, 80);
    const s2 = try ed.document.buffer.toOwnedSlice(allocator);
    defer allocator.free(s2);
    try std.testing.expectEqualStrings("HTTP/1.1", s2);
}

test "Editor: Viewport clamping" {
    const allocator = std.testing.allocator;

    var ed = try Editor.init(allocator, "1\r\n2\r\n3\r\n4\r\n5\r\n6\r\n7\r\n8\r\n9\r\n10", 1024);
    defer ed.deinit();

    // Viewport height 3
    ed.clampViewport(3, 80);
    try std.testing.expectEqual(@as(usize, 0), ed.viewport_first_line);

    // Jump to line 5
    _ = try ed.applyAction(.page_down, 3, 80);
    ed.clampViewport(3, 80);
    try std.testing.expect(ed.viewport_first_line <= ed.currentLine());
    try std.testing.expect(ed.currentLine() < ed.viewport_first_line + 3);
}

test "Eligibility: Content-Type whitelist and rejection" {
    try std.testing.expect(isAllowedContentType("text/plain"));
    try std.testing.expect(isAllowedContentType("text/html; charset=utf-8"));
    try std.testing.expect(isAllowedContentType("Application/JSON; Charset=UTF-8"));
    try std.testing.expect(isAllowedContentType("application/problem+json"));
    try std.testing.expect(isAllowedContentType("application/xml"));
    try std.testing.expect(isAllowedContentType("application/soap+xml"));
    try std.testing.expect(isAllowedContentType("application/x-www-form-urlencoded"));
    try std.testing.expect(isAllowedContentType("application/javascript"));
    try std.testing.expect(isAllowedContentType("application/graphql"));

    // Unsupported Content-Types
    try std.testing.expect(!isAllowedContentType("application/octet-stream"));
    try std.testing.expect(!isAllowedContentType("image/png"));
    try std.testing.expect(!isAllowedContentType("multipart/form-data; boundary=xyz"));
}

test "Eligibility: full validation checks and exact error messages" {
    // 1. Valid request
    const valid = "GET /index.html HTTP/1.1\r\nHost: example.com\r\n\r\n";
    try checkEligibility(valid);

    // 2. CONNECT not editable
    const connect_req = "CONNECT example.com:443 HTTP/1.1\r\nHost: example.com:443\r\n\r\n";
    try std.testing.expectError(error.ConnectNotEditable, checkEligibility(connect_req));
    try std.testing.expectEqualStrings("Editing unavailable: CONNECT requests cannot be edited", getEligibilityErrorMessage(error.ConnectNotEditable));

    // 3. Transfer-Encoding not editable
    const te_req = "POST /data HTTP/1.1\r\nHost: example.com\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n";
    try std.testing.expectError(error.TransferEncodingNotEditable, checkEligibility(te_req));
    try std.testing.expectEqualStrings("Editing unavailable: transfer-encoded requests cannot be edited", getEligibilityErrorMessage(error.TransferEncodingNotEditable));

    // 4. Binary or unsupported Content-Type
    const bin_req = "POST /upload HTTP/1.1\r\nHost: example.com\r\nContent-Type: application/octet-stream\r\nContent-Length: 4\r\n\r\n1234";
    try std.testing.expectError(error.BinaryOrUnsupportedBody, checkEligibility(bin_req));
    try std.testing.expectEqualStrings("Editing unavailable: binary or unsupported body", getEligibilityErrorMessage(error.BinaryOrUnsupportedBody));

    // 5. Incomplete / invalid HTTP
    try std.testing.expectError(error.IncompleteOrInvalidHttp, checkEligibility("not http at all"));
    try std.testing.expectEqualStrings("Editing unavailable: incomplete or invalid HTTP request", getEligibilityErrorMessage(error.IncompleteOrInvalidHttp));

    // 6. Exceeds 1 MiB
    try std.testing.expectEqualStrings("Editing unavailable: request exceeds 1 MiB", getEligibilityErrorMessage(error.RequestExceedsLimit));
}
