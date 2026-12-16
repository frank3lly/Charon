const std = @import("std");
const position = @import("position.zig");
const template = @import("template.zig");
const substitute = @import("substitute.zig");
const model = @import("model.zig");
const controller = @import("controller.zig");
const Editor = @import("../tui/editor/mod.zig").Editor;

test "Spec 302 Section 3 table examples" {
    const allocator = std.testing.allocator;

    // Example 1: a=§one§ -> a=one, value "one"
    {
        const raw = "POST / HTTP/1.1\r\nHost: localhost\r\n\r\na=\xC2\xA7one\xC2\xA7";
        var diag: ?template.TemplateDiagnostic = null;
        var compiled = try template.compile(allocator, raw, 1, true, &diag);
        defer compiled.deinit();

        try std.testing.expectEqual(@as(usize, 1), compiled.positions.len);
        try std.testing.expectEqualStrings("one", compiled.positions[0].original);
        try std.testing.expectEqualStrings("POST / HTTP/1.1\r\nHost: localhost\r\n\r\na=one", compiled.base_request);
        try std.testing.expectEqual(@as(u32, 38), compiled.positions[0].start);
        try std.testing.expectEqual(@as(u32, 41), compiled.positions[0].end);
    }

    // Example 2: a=§one§&b=§two§ -> a=one&b=two, "one", "two"
    {
        const raw = "POST / HTTP/1.1\r\nHost: localhost\r\n\r\na=\xC2\xA7one\xC2\xA7&b=\xC2\xA7two\xC2\xA7";
        var diag: ?template.TemplateDiagnostic = null;
        var compiled = try template.compile(allocator, raw, 1, true, &diag);
        defer compiled.deinit();

        try std.testing.expectEqual(@as(usize, 2), compiled.positions.len);
        try std.testing.expectEqualStrings("one", compiled.positions[0].original);
        try std.testing.expectEqualStrings("two", compiled.positions[1].original);
        try std.testing.expectEqualStrings("POST / HTTP/1.1\r\nHost: localhost\r\n\r\na=one&b=two", compiled.base_request);
    }

    // Example 3: a=§one§§two§ -> a=one§two, one position with value "one§two"
    {
        const raw = "POST / HTTP/1.1\r\nHost: localhost\r\n\r\na=\xC2\xA7one\xC2\xA7\xC2\xA7two\xC2\xA7";
        var diag: ?template.TemplateDiagnostic = null;
        var compiled = try template.compile(allocator, raw, 1, true, &diag);
        defer compiled.deinit();

        try std.testing.expectEqual(@as(usize, 1), compiled.positions.len);
        try std.testing.expectEqualStrings("one\xC2\xA7two", compiled.positions[0].original);
        try std.testing.expectEqualStrings("POST / HTTP/1.1\r\nHost: localhost\r\n\r\na=one\xC2\xA7two", compiled.base_request);
    }

    // Example 4: a=§one§&x=§§ -> a=one&x=§, one position; final pair is literal
    {
        const raw = "POST / HTTP/1.1\r\nHost: localhost\r\n\r\na=\xC2\xA7one\xC2\xA7&x=\xC2\xA7\xC2\xA7";
        var diag: ?template.TemplateDiagnostic = null;
        var compiled = try template.compile(allocator, raw, 1, true, &diag);
        defer compiled.deinit();

        try std.testing.expectEqual(@as(usize, 1), compiled.positions.len);
        try std.testing.expectEqualStrings("one", compiled.positions[0].original);
        try std.testing.expectEqualStrings("POST / HTTP/1.1\r\nHost: localhost\r\n\r\na=one&x=\xC2\xA7", compiled.base_request);
    }

    // Example 5: a=§x§§§ -> a=x§, one position with value "x§"
    {
        const raw = "POST / HTTP/1.1\r\nHost: localhost\r\n\r\na=\xC2\xA7x\xC2\xA7\xC2\xA7\xC2\xA7";
        var diag: ?template.TemplateDiagnostic = null;
        var compiled = try template.compile(allocator, raw, 1, true, &diag);
        defer compiled.deinit();

        try std.testing.expectEqual(@as(usize, 1), compiled.positions.len);
        try std.testing.expectEqualStrings("x\xC2\xA7", compiled.positions[0].original);
        try std.testing.expectEqualStrings("POST / HTTP/1.1\r\nHost: localhost\r\n\r\na=x\xC2\xA7", compiled.base_request);
    }
}

test "UTF-8 offsets and multibyte payload positions" {
    const allocator = std.testing.allocator;

    // Multibyte characters around and inside positions
    const raw = "POST / HTTP/1.1\r\nHost: localhost\r\n\r\nhello=\xC2\xA7\xF0\x9F\x8C\x8D\xC2\xA7&world=\xC2\xA7\xE3\x81\x93\xE3\x82\x93\xC2\xA7";
    var diag: ?template.TemplateDiagnostic = null;
    var compiled = try template.compile(allocator, raw, 42, true, &diag);
    defer compiled.deinit();

    try std.testing.expectEqual(@as(usize, 2), compiled.positions.len);
    try std.testing.expectEqualStrings("\xF0\x9F\x8C\x8D", compiled.positions[0].original); // Earth globe 🌍 (4 bytes)
    try std.testing.expectEqualStrings("\xE3\x81\x93\xE3\x82\x93", compiled.positions[1].original); // こん (6 bytes)
    try std.testing.expect(compiled.positions[0].len() == 4);
    try std.testing.expect(compiled.positions[1].len() == 6);
}

test "Literal marker pairs §§ inside and outside positions" {
    const allocator = std.testing.allocator;

    // Literal pair outside position, literal pair inside position
    const raw = "POST / HTTP/1.1\r\nHost: localhost\r\n\r\n\xC2\xA7\xC2\xA7prefix=\xC2\xA7in\xC2\xA7\xC2\xA7side\xC2\xA7suffix";
    var diag: ?template.TemplateDiagnostic = null;
    var compiled = try template.compile(allocator, raw, 1, true, &diag);
    defer compiled.deinit();

    try std.testing.expectEqual(@as(usize, 1), compiled.positions.len);
    try std.testing.expectEqualStrings("in\xC2\xA7side", compiled.positions[0].original);
    try std.testing.expectEqualStrings("POST / HTTP/1.1\r\nHost: localhost\r\n\r\n\xC2\xA7prefix=in\xC2\xA7sidesuffix", compiled.base_request);
}

test "Unclosed marker reporting" {
    const allocator = std.testing.allocator;

    const raw = "POST / HTTP/1.1\r\nHost: localhost\r\n\r\na=\xC2\xA7unclosed";
    var diag: ?template.TemplateDiagnostic = null;
    const res = template.compile(allocator, raw, 1, true, &diag);
    try std.testing.expectError(error.UnclosedMarker, res);
    try std.testing.expect(diag != null);
    try std.testing.expectEqualStrings(template.MSG_UNCLOSED_MARKER, diag.?.message);
    try std.testing.expectEqual(@as(usize, 38), diag.?.byte_offset);
}

test "Empty positions rejection" {
    const allocator = std.testing.allocator;

    // A single marker followed immediately by another marker is parsed as §§ (literal), so 0 positions
    const raw1 = "POST / HTTP/1.1\r\nHost: localhost\r\n\r\na=\xC2\xA7\xC2\xA7";
    var diag: ?template.TemplateDiagnostic = null;
    const res1 = template.compile(allocator, raw1, 1, true, &diag);
    try std.testing.expectError(error.NoPositions, res1);
    try std.testing.expectEqualStrings(template.MSG_NO_POSITIONS, diag.?.message);

    // Adjacent markers §§§: literal §§ followed by unclosed §
    const raw2 = "POST / HTTP/1.1\r\nHost: localhost\r\n\r\na=\xC2\xA7\xC2\xA7\xC2\xA7";
    const res2 = template.compile(allocator, raw2, 1, true, &diag);
    try std.testing.expectError(error.UnclosedMarker, res2);
}

test "Maximum positions limit (32 positions vs 33rd position)" {
    const allocator = std.testing.allocator;

    // Exactly 32 positions: must succeed
    var buf32: [2048]u8 = undefined;
    var stream32 = std.io.fixedBufferStream(&buf32);
    try stream32.writer().writeAll("POST / HTTP/1.1\r\nHost: localhost\r\n\r\n");
    for (0..32) |idx| {
        try stream32.writer().print("p{d}=\xC2\xA7val{d}\xC2\xA7&", .{ idx, idx });
    }
    const raw32 = stream32.getWritten();

    var diag: ?template.TemplateDiagnostic = null;
    var comp32 = try template.compile(allocator, raw32, 1, true, &diag);
    defer comp32.deinit();
    try std.testing.expectEqual(@as(usize, 32), comp32.positions.len);

    // 33 positions: must fail with TooManyPositions at 33rd marker
    var buf33: [2048]u8 = undefined;
    var stream33 = std.io.fixedBufferStream(&buf33);
    try stream33.writer().writeAll(raw32);
    try stream33.writer().writeAll("p32=\xC2\xA7overflow\xC2\xA7");
    const raw33 = stream33.getWritten();

    const res33 = template.compile(allocator, raw33, 1, true, &diag);
    try std.testing.expectError(error.TooManyPositions, res33);
    try std.testing.expectEqualStrings(template.MSG_TOO_MANY_POSITIONS, diag.?.message);
}

test "Forbidden and allowed HTTP structural zones" {
    const allocator = std.testing.allocator;

    var diag: ?template.TemplateDiagnostic = null;

    // Forbidden in Method
    {
        const raw = "\xC2\xA7POST\xC2\xA7 / HTTP/1.1\r\nHost: localhost\r\n\r\n";
        const res = template.compile(allocator, raw, 1, true, &diag);
        try std.testing.expectError(error.MarkerForbiddenHere, res);
        try std.testing.expectEqualStrings(template.MSG_FORBIDDEN_ZONE, diag.?.message);
    }

    // Forbidden in HTTP Version
    {
        const raw = "POST / HTTP/1.\xC2\xA71\xC2\xA7\r\nHost: localhost\r\n\r\n";
        const res = template.compile(allocator, raw, 1, true, &diag);
        try std.testing.expectError(error.MarkerForbiddenHere, res);
        try std.testing.expectEqualStrings(template.MSG_FORBIDDEN_ZONE, diag.?.message);
    }

    // Forbidden in Header Name
    {
        const raw = "POST / HTTP/1.1\r\nHost: localhost\r\n\xC2\xA7X-Custom\xC2\xA7: value\r\n\r\n";
        const res = template.compile(allocator, raw, 1, true, &diag);
        try std.testing.expectError(error.MarkerForbiddenHere, res);
        try std.testing.expectEqualStrings(template.MSG_FORBIDDEN_ZONE, diag.?.message);
    }

    // Allowed in Request Target
    {
        const raw = "GET /api/\xC2\xA7v1\xC2\xA7/users HTTP/1.1\r\nHost: localhost\r\n\r\n";
        var comp = try template.compile(allocator, raw, 1, true, &diag);
        defer comp.deinit();
        try std.testing.expectEqual(@as(usize, 1), comp.positions.len);
        try std.testing.expectEqualStrings("v1", comp.positions[0].original);
    }

    // Allowed in Header Value
    {
        const raw = "GET / HTTP/1.1\r\nAuthorization: Bearer \xC2\xA7token123\xC2\xA7\r\n\r\n";
        var comp = try template.compile(allocator, raw, 1, true, &diag);
        defer comp.deinit();
        try std.testing.expectEqual(@as(usize, 1), comp.positions.len);
        try std.testing.expectEqualStrings("token123", comp.positions[0].original);
    }

    // Allowed in Body
    {
        const raw = "POST /submit HTTP/1.1\r\nHost: localhost\r\n\r\npayload=\xC2\xA7data\xC2\xA7";
        var comp = try template.compile(allocator, raw, 1, true, &diag);
        defer comp.deinit();
        try std.testing.expectEqual(@as(usize, 1), comp.positions.len);
        try std.testing.expectEqualStrings("data", comp.positions[0].original);
    }
}

test "Stale revision and position count derivation" {
    const allocator = std.testing.allocator;

    var ctrl = try controller.FuzzerController.init(allocator);
    defer ctrl.deinit();

    // Initially positionCount is null (no compiled template)
    try std.testing.expect(ctrl.model.positionCount() == null);

    // Put marked content into editor
    const marked = "POST / HTTP/1.1\r\nHost: localhost\r\n\r\na=\xC2\xA7test\xC2\xA7";
    ctrl.model.editor.deinit();
    ctrl.model.editor = try Editor.init(allocator, marked, 1024 * 1024);
    ctrl.model.editor.document.revision = 5;

    // Compile template for revision 5
    try ctrl.recompileTemplate(true);

    // Now revision matches, positionCount() returns 1
    try std.testing.expectEqual(@as(?usize, 1), ctrl.model.positionCount());

    // Modify editor revision (simulate edit)
    ctrl.model.editor.document.revision = 6;

    // positionCount() becomes stale and returns null
    try std.testing.expect(ctrl.model.positionCount() == null);

    // Recompiling updates marked_revision and restores positionCount()
    try ctrl.recompileTemplate(true);
    try std.testing.expectEqual(@as(?usize, 1), ctrl.model.positionCount());
}

test "Substitution: shorter, equal, longer, and empty payloads" {
    const allocator = std.testing.allocator;

    const raw = "POST / HTTP/1.1\r\nHost: localhost\r\n\r\na=\xC2\xA7original\xC2\xA7";
    var diag: ?template.TemplateDiagnostic = null;
    var comp = try template.compile(allocator, raw, 1, true, &diag);
    defer comp.deinit();

    // 1. Shorter payload
    {
        const reps = [_]substitute.Replacement{.{ .position_index = 0, .bytes = "shrt" }};
        const res = try substitute.substitute(allocator, &comp, &reps, 1024 * 1024);
        defer allocator.free(res);
        try std.testing.expectEqualStrings("POST / HTTP/1.1\r\nHost: localhost\r\n\r\na=shrt", res);
    }

    // 2. Equal length payload
    {
        const reps = [_]substitute.Replacement{.{ .position_index = 0, .bytes = "12345678" }};
        const res = try substitute.substitute(allocator, &comp, &reps, 1024 * 1024);
        defer allocator.free(res);
        try std.testing.expectEqualStrings("POST / HTTP/1.1\r\nHost: localhost\r\n\r\na=12345678", res);
    }

    // 3. Longer payload
    {
        const reps = [_]substitute.Replacement{.{ .position_index = 0, .bytes = "much_longer_payload_string" }};
        const res = try substitute.substitute(allocator, &comp, &reps, 1024 * 1024);
        defer allocator.free(res);
        try std.testing.expectEqualStrings("POST / HTTP/1.1\r\nHost: localhost\r\n\r\na=much_longer_payload_string", res);
    }

    // 4. Empty payload
    {
        const reps = [_]substitute.Replacement{.{ .position_index = 0, .bytes = "" }};
        const res = try substitute.substitute(allocator, &comp, &reps, 1024 * 1024);
        defer allocator.free(res);
        try std.testing.expectEqualStrings("POST / HTTP/1.1\r\nHost: localhost\r\n\r\na=", res);
    }
}

test "Substitution: ordered replacements, index validation, NUL rejection, overflow" {
    const allocator = std.testing.allocator;

    const raw = "POST / HTTP/1.1\r\nHost: localhost\r\n\r\na=\xC2\xA7one\xC2\xA7&b=\xC2\xA7two\xC2\xA7&c=\xC2\xA7three\xC2\xA7";
    var diag: ?template.TemplateDiagnostic = null;
    var comp = try template.compile(allocator, raw, 1, true, &diag);
    defer comp.deinit();

    // Multiple ordered replacements
    {
        const reps = [_]substitute.Replacement{
            .{ .position_index = 0, .bytes = "alpha" },
            .{ .position_index = 2, .bytes = "gamma" },
        };
        const res = try substitute.substitute(allocator, &comp, &reps, 1024 * 1024);
        defer allocator.free(res);
        // Note: position 1 was omitted and retains original "two"
        try std.testing.expectEqualStrings("POST / HTTP/1.1\r\nHost: localhost\r\n\r\na=alpha&b=two&c=gamma", res);
    }

    // Invalid index out of bounds
    {
        const reps = [_]substitute.Replacement{.{ .position_index = 3, .bytes = "out_of_range" }};
        try std.testing.expectError(error.InvalidPositionIndex, substitute.substitute(allocator, &comp, &reps, 1024 * 1024));
    }

    // Invalid descending order
    {
        const reps = [_]substitute.Replacement{
            .{ .position_index = 1, .bytes = "beta" },
            .{ .position_index = 0, .bytes = "alpha" },
        };
        try std.testing.expectError(error.InvalidReplacementOrder, substitute.substitute(allocator, &comp, &reps, 1024 * 1024));
    }

    // Duplicate index
    {
        const reps = [_]substitute.Replacement{
            .{ .position_index = 0, .bytes = "alpha" },
            .{ .position_index = 0, .bytes = "duplicate" },
        };
        try std.testing.expectError(error.InvalidReplacementOrder, substitute.substitute(allocator, &comp, &reps, 1024 * 1024));
    }

    // NUL byte in replacement payload
    {
        const reps = [_]substitute.Replacement{.{ .position_index = 0, .bytes = "val\x00nul" }};
        try std.testing.expectError(error.PayloadContainsNul, substitute.substitute(allocator, &comp, &reps, 1024 * 1024));
    }

    // Generated request too large (> 1 MiB)
    {
        const big = try allocator.alloc(u8, 1024 * 1024 + 10);
        defer allocator.free(big);
        @memset(big, 'A');
        const reps = [_]substitute.Replacement{.{ .position_index = 0, .bytes = big }};
        try std.testing.expectError(error.GeneratedRequestTooLarge, substitute.substitute(allocator, &comp, &reps, 1024 * 1024));
    }

    // Arbitrary bytes and marker bytes in replacement payload
    {
        const reps = [_]substitute.Replacement{.{ .position_index = 1, .bytes = "\xC2\xA7\xC2\xA7raw\xC2\xA7data" }};
        const res = try substitute.substitute(allocator, &comp, &reps, 1024 * 1024);
        defer allocator.free(res);
        try std.testing.expectEqualStrings("POST / HTTP/1.1\r\nHost: localhost\r\n\r\na=one&b=\xC2\xA7\xC2\xA7raw\xC2\xA7data&c=three", res);
    }
}

test "Stage-200 serializer integration via substituteAndPrepare" {
    const allocator = std.testing.allocator;

    const raw = "POST /api/echo HTTP/1.1\r\nHost: localhost\r\nContent-Type: text/plain\r\nContent-Length: 4\r\n\r\n\xC2\xA7test\xC2\xA7";
    var diag: ?template.TemplateDiagnostic = null;
    var comp = try template.compile(allocator, raw, 1, true, &diag);
    defer comp.deinit();

    const reps = [_]substitute.Replacement{.{ .position_index = 0, .bytes = "hello world and universe" }};
    const target: substitute.SourceTarget = .{
        .scheme = .http,
        .host = "localhost",
        .port = 80,
    };

    var prep = try substitute.substituteAndPrepare(allocator, &comp, &reps, target, 1024 * 1024);
    defer prep.deinit();

    // Verify Content-Length was recalculated for "hello world and universe" (24 bytes)
    try std.testing.expect(std.mem.indexOf(u8, prep.wire, "Content-Length: 24\r\n") != null);
    try std.testing.expect(std.mem.endsWith(u8, prep.wire, "\r\n\r\nhello world and universe"));
}

test "Transactional Visual wrapping in FuzzerController" {
    const allocator = std.testing.allocator;

    var ctrl = try controller.FuzzerController.init(allocator);
    defer ctrl.deinit();

    const initial_rev = ctrl.model.editor.document.revision;

    // Select "localhost" in "Host: localhost"
    const raw = try ctrl.model.editor.document.buffer.toOwnedSlice(allocator);
    defer allocator.free(raw);

    const start = std.mem.indexOf(u8, raw, "localhost").?;
    const end = start + "localhost".len;

    // Wrap selection
    try ctrl.wrapSelectionWithMarkers(start, end);

    // Revision should have incremented by exactly 1
    try std.testing.expectEqual(initial_rev + 1, ctrl.model.editor.document.revision);
    try std.testing.expect(ctrl.model.template_dirty);

    // Verify wrapped bytes in editor
    const new_raw = try ctrl.model.editor.document.buffer.toOwnedSlice(allocator);
    defer allocator.free(new_raw);
    try std.testing.expect(std.mem.indexOf(u8, new_raw, "Host: \xC2\xA7localhost\xC2\xA7") != null);

    // Attempt to wrap in forbidden zone (e.g. Method "GET")
    const rev_before_fail = ctrl.model.editor.document.revision;
    const fail_res = ctrl.wrapSelectionWithMarkers(0, 3); // "GET"
    try std.testing.expectError(error.MarkerForbiddenHere, fail_res);

    // Document must not have changed, revision must not have incremented
    try std.testing.expectEqual(rev_before_fail, ctrl.model.editor.document.revision);
}

test "Clear positions preserves literal values" {
    const allocator = std.testing.allocator;

    var ctrl = try controller.FuzzerController.init(allocator);
    defer ctrl.deinit();

    // Put marked content with literal §§ and marker §
    const marked = "POST / HTTP/1.1\r\nHost: localhost\r\n\r\na=\xC2\xA7one\xC2\xA7&literal=\xC2\xA7\xC2\xA7";
    ctrl.model.editor.deinit();
    ctrl.model.editor = try Editor.init(allocator, marked, 1024 * 1024);

    // Clear positions
    try ctrl.clearPositions();

    const cleared = try ctrl.model.editor.document.buffer.toOwnedSlice(allocator);
    defer allocator.free(cleared);

    // Markers around "one" removed, literal §§ collapsed into single literal §
    try std.testing.expectEqualStrings("POST / HTTP/1.1\r\nHost: localhost\r\n\r\na=one&literal=\xC2\xA7", cleared);

    // 2. Clear positions on template with two positions and no literal markers
    const marked2 = "POST / HTTP/1.1\r\nHost: localhost\r\n\r\na=\xC2\xA7one\xC2\xA7&b=\xC2\xA7two\xC2\xA7";
    ctrl.model.editor.deinit();
    ctrl.model.editor = try Editor.init(allocator, marked2, 1024 * 1024);

    try ctrl.clearPositions();

    const cleared2 = try ctrl.model.editor.document.buffer.toOwnedSlice(allocator);
    defer allocator.free(cleared2);

    try std.testing.expectEqualStrings("POST / HTTP/1.1\r\nHost: localhost\r\n\r\na=one&b=two", cleared2);
    try std.testing.expectEqual(@as(usize, 0), ctrl.model.compiled.?.positions.len);
    try std.testing.expectEqual(@as(?usize, 0), ctrl.model.positionCount());
}

test "Memory leak check and failing allocator resilience" {
    const failing = std.testing.failing_allocator;
    const raw = "POST / HTTP/1.1\r\nHost: localhost\r\n\r\na=\xC2\xA7one\xC2\xA7&b=\xC2\xA7two\xC2\xA7";
    var diag: ?template.TemplateDiagnostic = null;

    const res = template.compile(failing, raw, 1, true, &diag);
    try std.testing.expectError(error.OutOfMemory, res);
}
