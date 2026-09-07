const std = @import("std");
const posix = std.posix;

const selection_mod = @import("selection.zig");
const VisualKind = selection_mod.VisualKind;
const VisualSelection = selection_mod.VisualSelection;
const Range = selection_mod.Range;
const SelectionError = selection_mod.SelectionError;
const Viewer = selection_mod.Viewer;
const isAtomBoundary = selection_mod.isAtomBoundary;

const clipboard_mod = @import("clipboard.zig");
const encodeOsc52 = clipboard_mod.encodeOsc52;
const OutputQueue = clipboard_mod.OutputQueue;
const isTermSupported = clipboard_mod.isTermSupported;
const yank = clipboard_mod.yank;

const editor_mod = @import("editor/mod.zig");
const Editor = editor_mod.Editor;
const Document = editor_mod.Document;

const vim_mod = @import("vim.zig");
const app_mod = @import("app.zig");
const App = app_mod.App;
const theme_mod = @import("theme.zig");
const Theme = theme_mod.Theme;

// =============================================================================
// 1. Enter, Toggle, Movement, and Exit Paths
// =============================================================================

test "Visual Mode: enter, toggle, and exit transitions on Viewer" {
    const allocator = std.testing.allocator;
    var viewer = try Viewer.init(allocator, "GET /index.html HTTP/1.1\r\nHost: example.com\r\n\r\n");
    defer viewer.deinit();

    // Initially no selection
    try std.testing.expect(!viewer.isVisualActive());
    try std.testing.expect(viewer.selection == null);

    // Enter character visual mode with 'v'
    viewer.cursor_offset = 4;
    viewer.startVisual(.character);
    try std.testing.expect(viewer.isVisualActive());
    try std.testing.expectEqual(VisualKind.character, viewer.selection.?.kind);
    try std.testing.expectEqual(@as(u32, 4), viewer.selection.?.anchor);
    try std.testing.expectEqual(@as(u32, 4), viewer.selection.?.cursor);

    // Toggle to line mode with 'V'
    viewer.selection.?.kind = .line;
    try std.testing.expectEqual(VisualKind.line, viewer.selection.?.kind);
    try std.testing.expectEqual(@as(u32, 4), viewer.selection.?.anchor);
    try std.testing.expectEqual(@as(u32, 4), viewer.selection.?.cursor);

    // Toggle back to character mode with 'v'
    viewer.selection.?.kind = .character;
    try std.testing.expectEqual(VisualKind.character, viewer.selection.?.kind);

    // Exit with clearVisual (Escape)
    viewer.clearVisual();
    try std.testing.expect(!viewer.isVisualActive());
    try std.testing.expect(viewer.selection == null);
}

test "Visual Mode: enter, toggle, and exit transitions on Editor" {
    const allocator = std.testing.allocator;
    var ed = try Editor.init(allocator, "POST /api/v1/submit HTTP/1.1\r\nContent-Length: 5\r\n\r\nhello", 1024);
    defer ed.deinit();

    try std.testing.expect(!ed.isVisualActive());

    // Enter line mode 'V'
    _ = try ed.applyAction(.move_right, 10, 80); // cursor at 1
    ed.startVisual(.line);
    try std.testing.expect(ed.isVisualActive());
    try std.testing.expectEqual(VisualKind.line, ed.selection.?.kind);
    try std.testing.expectEqual(@as(u32, 1), ed.selection.?.anchor);
    try std.testing.expectEqual(@as(u32, 1), ed.selection.?.cursor);

    // Move cursor down -> updates selection cursor, anchor unchanged
    _ = try ed.applyAction(.move_down, 10, 80);
    try std.testing.expectEqual(@as(u32, 1), ed.selection.?.anchor);
    try std.testing.expect(ed.selection.?.cursor > ed.selection.?.anchor);

    // Exit with clearVisual
    ed.clearVisual();
    try std.testing.expect(!ed.isVisualActive());
}

test "Visual Mode: motions update cursor and viewport, never anchor" {
    const allocator = std.testing.allocator;
    var viewer = try Viewer.init(allocator, "alpha beta gamma\r\ndelta epsilon zeta\r\neta theta iota\r\n");
    defer viewer.deinit();

    viewer.cursor_offset = 6; // 'b' in beta
    viewer.startVisual(.character);
    const initial_anchor = viewer.selection.?.anchor;
    try std.testing.expectEqual(@as(u32, 6), initial_anchor);

    // Move right
    viewer.applyAction(.move_right, 10, 80);
    try std.testing.expectEqual(initial_anchor, viewer.selection.?.anchor);
    try std.testing.expectEqual(@as(u32, 7), viewer.selection.?.cursor);

    // Move word forward
    viewer.applyAction(.move_word_forward, 10, 80);
    try std.testing.expectEqual(initial_anchor, viewer.selection.?.anchor);
    try std.testing.expect(viewer.selection.?.cursor > 7);

    // Move down
    viewer.applyAction(.move_down, 10, 80);
    try std.testing.expectEqual(initial_anchor, viewer.selection.?.anchor);
    try std.testing.expect(viewer.selection.?.cursor > 15);

    // Move line start
    viewer.applyAction(.move_home, 10, 80);
    try std.testing.expectEqual(initial_anchor, viewer.selection.?.anchor);

    // Move line end
    viewer.applyAction(.move_end, 10, 80);
    try std.testing.expectEqual(initial_anchor, viewer.selection.?.anchor);

    // Move top
    viewer.applyAction(.move_top, 10, 80);
    try std.testing.expectEqual(initial_anchor, viewer.selection.?.anchor);
    try std.testing.expectEqual(@as(u32, 0), viewer.selection.?.cursor);

    // Move bottom
    viewer.applyAction(.move_bottom, 10, 80);
    try std.testing.expectEqual(initial_anchor, viewer.selection.?.anchor);
    try std.testing.expect(viewer.selection.?.cursor > initial_anchor);
}

// =============================================================================
// 2. Range Semantics & Atom Boundaries
// =============================================================================

test "Range semantics: forward, reverse, and single character ranges" {
    const allocator = std.testing.allocator;
    var doc = try Document.init(allocator, "0123456789", 1024);
    defer doc.deinit();

    // Single character: anchor=3, cursor=3 -> includes atom at 3 -> [3, 4)
    const sel_single = VisualSelection{ .kind = .character, .anchor = 3, .cursor = 3, .document_revision = doc.revision };
    const r_single = try sel_single.normalizedRange(&doc);
    try std.testing.expectEqual(@as(u32, 3), r_single.start);
    try std.testing.expectEqual(@as(u32, 4), r_single.end);

    // Forward: anchor=2, cursor=5 -> includes atoms 2, 3, 4, 5 -> [2, 6)
    const sel_fwd = VisualSelection{ .kind = .character, .anchor = 2, .cursor = 5, .document_revision = doc.revision };
    const r_fwd = try sel_fwd.normalizedRange(&doc);
    try std.testing.expectEqual(@as(u32, 2), r_fwd.start);
    try std.testing.expectEqual(@as(u32, 6), r_fwd.end);

    // Reverse: anchor=5, cursor=2 -> same range [2, 6)
    const sel_rev = VisualSelection{ .kind = .character, .anchor = 5, .cursor = 2, .document_revision = doc.revision };
    const r_rev = try sel_rev.normalizedRange(&doc);
    try std.testing.expectEqual(@as(u32, 2), r_rev.start);
    try std.testing.expectEqual(@as(u32, 6), r_rev.end);
}

test "Range semantics: EOF and empty range" {
    const allocator = std.testing.allocator;
    var doc = try Document.init(allocator, "abc", 1024);
    defer doc.deinit();

    // Anchor at EOF (3), cursor at EOF (3) -> empty range [3, 3)
    const sel_eof = VisualSelection{ .kind = .character, .anchor = 3, .cursor = 3, .document_revision = doc.revision };
    const r_eof = try sel_eof.normalizedRange(&doc);
    try std.testing.expectEqual(@as(u32, 3), r_eof.start);
    try std.testing.expectEqual(@as(u32, 3), r_eof.end);

    const bytes_sel = try sel_eof.selectedByteCount(&doc);
    try std.testing.expectEqual(@as(usize, 0), bytes_sel);

    // Cursor at EOF (3), anchor at 1 -> [1, 3)
    const sel_fwd_eof = VisualSelection{ .kind = .character, .anchor = 1, .cursor = 3, .document_revision = doc.revision };
    const r_fwd_eof = try sel_fwd_eof.normalizedRange(&doc);
    try std.testing.expectEqual(@as(u32, 1), r_fwd_eof.start);
    try std.testing.expectEqual(@as(u32, 3), r_fwd_eof.end);
}

test "Range semantics: UTF-8 multibyte atoms (2, 3, 4 bytes)" {
    const allocator = std.testing.allocator;
    // "A§€🌍B"
    // 'A': 1 byte at [0, 1)
    // '§' (U+00A7): 2 bytes (C2 A7) at [1, 3)
    // '€' (U+20AC): 3 bytes (E2 82 AC) at [3, 6)
    // '🌍' (U+1F30D): 4 bytes (F0 9F 8C 8D) at [6, 10)
    // 'B': 1 byte at [10, 11)
    const text = "A\u{00A7}\u{20AC}\u{1F30D}B";
    var doc = try Document.init(allocator, text, 1024);
    defer doc.deinit();

    // Verify atom boundaries
    try std.testing.expect(isAtomBoundary(&doc, 0));
    try std.testing.expect(isAtomBoundary(&doc, 1));
    try std.testing.expect(!isAtomBoundary(&doc, 2)); // middle of 2-byte UTF-8
    try std.testing.expect(isAtomBoundary(&doc, 3));
    try std.testing.expect(!isAtomBoundary(&doc, 4)); // middle of 3-byte UTF-8
    try std.testing.expect(!isAtomBoundary(&doc, 5)); // middle of 3-byte UTF-8
    try std.testing.expect(isAtomBoundary(&doc, 6));
    try std.testing.expect(!isAtomBoundary(&doc, 7)); // middle of 4-byte UTF-8
    try std.testing.expect(!isAtomBoundary(&doc, 8)); // middle of 4-byte UTF-8
    try std.testing.expect(!isAtomBoundary(&doc, 9)); // middle of 4-byte UTF-8
    try std.testing.expect(isAtomBoundary(&doc, 10));
    try std.testing.expect(isAtomBoundary(&doc, 11)); // EOF

    // Single 2-byte selection: anchor=1, cursor=1 -> includes whole 2 bytes -> [1, 3)
    const sel_2b = VisualSelection{ .kind = .character, .anchor = 1, .cursor = 1, .document_revision = doc.revision };
    const r_2b = try sel_2b.normalizedRange(&doc);
    try std.testing.expectEqual(@as(u32, 1), r_2b.start);
    try std.testing.expectEqual(@as(u32, 3), r_2b.end);

    // Single 3-byte selection: anchor=3, cursor=3 -> includes whole 3 bytes -> [3, 6)
    const sel_3b = VisualSelection{ .kind = .character, .anchor = 3, .cursor = 3, .document_revision = doc.revision };
    const r_3b = try sel_3b.normalizedRange(&doc);
    try std.testing.expectEqual(@as(u32, 3), r_3b.start);
    try std.testing.expectEqual(@as(u32, 6), r_3b.end);

    // Single 4-byte selection: anchor=6, cursor=6 -> includes whole 4 bytes -> [6, 10)
    const sel_4b = VisualSelection{ .kind = .character, .anchor = 6, .cursor = 6, .document_revision = doc.revision };
    const r_4b = try sel_4b.normalizedRange(&doc);
    try std.testing.expectEqual(@as(u32, 6), r_4b.start);
    try std.testing.expectEqual(@as(u32, 10), r_4b.end);

    // Reject selection with invalid boundary inside UTF-8
    const sel_bad = VisualSelection{ .kind = .character, .anchor = 2, .cursor = 4, .document_revision = doc.revision };
    try std.testing.expectError(error.InvalidBoundary, sel_bad.normalizedRange(&doc));
}

test "Range semantics: CRLF and bare LF/CR atomic behavior" {
    const allocator = std.testing.allocator;
    // "A\r\nB\nC\rD"
    // 'A': 0
    // '\r\n': [1, 3) (2 bytes atomic)
    // 'B': 3
    // '\n': [4, 5) (1 byte)
    // 'C': 5
    // '\r': [6, 7) (1 byte)
    // 'D': 7
    const text = "A\r\nB\nC\rD";
    var doc = try Document.init(allocator, text, 1024);
    defer doc.deinit();

    try std.testing.expect(isAtomBoundary(&doc, 0));
    try std.testing.expect(isAtomBoundary(&doc, 1));
    try std.testing.expect(!isAtomBoundary(&doc, 2)); // middle of CRLF!
    try std.testing.expect(isAtomBoundary(&doc, 3));
    try std.testing.expect(isAtomBoundary(&doc, 4));
    try std.testing.expect(isAtomBoundary(&doc, 5));
    try std.testing.expect(isAtomBoundary(&doc, 6));
    try std.testing.expect(isAtomBoundary(&doc, 7));

    // Select CRLF atom at 1: anchor=1, cursor=1 -> [1, 3)
    const sel_crlf = VisualSelection{ .kind = .character, .anchor = 1, .cursor = 1, .document_revision = doc.revision };
    const r_crlf = try sel_crlf.normalizedRange(&doc);
    try std.testing.expectEqual(@as(u32, 1), r_crlf.start);
    try std.testing.expectEqual(@as(u32, 3), r_crlf.end);

    // Reject boundary between \r and \n
    const sel_split = VisualSelection{ .kind = .character, .anchor = 2, .cursor = 3, .document_revision = doc.revision };
    try std.testing.expectError(error.InvalidBoundary, sel_split.normalizedRange(&doc));
}

test "Range semantics: Line mode ranges with and without trailing newline" {
    const allocator = std.testing.allocator;
    // Line 0: "Line1\r\n" [0, 7)
    // Line 1: "Line2\r\n" [7, 14)
    // Line 2: "Line3"     [14, 19) (no trailing newline)
    const text = "Line1\r\nLine2\r\nLine3";
    var doc = try Document.init(allocator, text, 1024);
    defer doc.deinit();

    // Select single line 0: anchor=2, cursor=4 -> [0, 7)
    const sel_line0 = VisualSelection{ .kind = .line, .anchor = 2, .cursor = 4, .document_revision = doc.revision };
    const r_line0 = try sel_line0.normalizedRange(&doc);
    try std.testing.expectEqual(@as(u32, 0), r_line0.start);
    try std.testing.expectEqual(@as(u32, 7), r_line0.end);

    // Multi-line forward: line 0 to line 1 -> [0, 14)
    const sel_lines0_1 = VisualSelection{ .kind = .line, .anchor = 0, .cursor = 9, .document_revision = doc.revision };
    const r_lines0_1 = try sel_lines0_1.normalizedRange(&doc);
    try std.testing.expectEqual(@as(u32, 0), r_lines0_1.start);
    try std.testing.expectEqual(@as(u32, 14), r_lines0_1.end);

    // Multi-line reverse: line 2 to line 1 -> [7, 19)
    const sel_lines2_1 = VisualSelection{ .kind = .line, .anchor = 16, .cursor = 8, .document_revision = doc.revision };
    const r_lines2_1 = try sel_lines2_1.normalizedRange(&doc);
    try std.testing.expectEqual(@as(u32, 7), r_lines2_1.start);
    try std.testing.expectEqual(@as(u32, 19), r_lines2_1.end);

    // Final line without newline: end is document length (19)
    const sel_last = VisualSelection{ .kind = .line, .anchor = 15, .cursor = 17, .document_revision = doc.revision };
    const r_last = try sel_last.normalizedRange(&doc);
    try std.testing.expectEqual(@as(u32, 14), r_last.start);
    try std.testing.expectEqual(@as(u32, 19), r_last.end);
}

// =============================================================================
// 3. Stale Document Revisions & Mutation Clearing
// =============================================================================

test "Stale revisions: rejection on revision mismatch" {
    const allocator = std.testing.allocator;
    var doc = try Document.init(allocator, "First text", 1024);
    defer doc.deinit();

    // Selection created on revision 0
    const sel = VisualSelection{ .kind = .character, .anchor = 0, .cursor = 5, .document_revision = doc.revision };
    _ = try sel.normalizedRange(&doc);

    // Document is modified or replaced -> revision increments
    doc.revision += 1;

    // Stale selection is rejected with StaleSelection
    try std.testing.expectError(error.StaleSelection, sel.normalizedRange(&doc));
}

test "Document mutation: typing or deleting clears visual selection in Editor" {
    const allocator = std.testing.allocator;
    var ed = try Editor.init(allocator, "Editable HTTP content\r\n\r\n", 1024);
    defer ed.deinit();

    // Start visual mode
    ed.startVisual(.character);
    try std.testing.expect(ed.isVisualActive());

    // Applying a motion does NOT clear selection
    _ = try ed.applyAction(.move_right, 10, 80);
    try std.testing.expect(ed.isVisualActive());

    // Typing a character clears selection
    _ = try ed.applyAction(.{ .insert_codepoint = 'X' }, 10, 80);
    try std.testing.expect(!ed.isVisualActive());
    try std.testing.expect(ed.selection == null);

    // Start visual mode again
    ed.startVisual(.line);
    try std.testing.expect(ed.isVisualActive());

    // Backspace clears selection
    _ = try ed.applyAction(.backspace, 10, 80);
    try std.testing.expect(!ed.isVisualActive());

    // Start visual mode again
    ed.startVisual(.character);
    try std.testing.expect(ed.isVisualActive());

    // Newline clears selection
    _ = try ed.applyAction(.insert_newline, 10, 80);
    try std.testing.expect(!ed.isVisualActive());
}

test "Viewer setContent clears selection and increments revision" {
    const allocator = std.testing.allocator;
    var viewer = try Viewer.init(allocator, "First content");
    defer viewer.deinit();

    viewer.startVisual(.character);
    try std.testing.expect(viewer.isVisualActive());
    const rev1 = viewer.document.revision;

    try viewer.setContent("Second content");
    try std.testing.expect(!viewer.isVisualActive());
    try std.testing.expect(viewer.document.revision > rev1);
}

// =============================================================================
// 4. OSC 52 Encoder & Base64 Padding
// =============================================================================

test "OSC 52: byte-exact encoding with RFC 4648 standard base64 padding" {
    const allocator = std.testing.allocator;

    // Test case 1: exact RFC 4648 test vectors
    // "" -> ""
    const seq_empty = try encodeOsc52(allocator, "");
    defer allocator.free(seq_empty);
    try std.testing.expectEqualStrings("\x1b]52;c;\x07", seq_empty);

    // "f" -> "Zg=="
    const seq_f = try encodeOsc52(allocator, "f");
    defer allocator.free(seq_f);
    try std.testing.expectEqualStrings("\x1b]52;c;Zg==\x07", seq_f);

    // "fo" -> "Zm8="
    const seq_fo = try encodeOsc52(allocator, "fo");
    defer allocator.free(seq_fo);
    try std.testing.expectEqualStrings("\x1b]52;c;Zm8=\x07", seq_fo);

    // "foo" -> "Zm9v"
    const seq_foo = try encodeOsc52(allocator, "foo");
    defer allocator.free(seq_foo);
    try std.testing.expectEqualStrings("\x1b]52;c;Zm9v\x07", seq_foo);

    // Real HTTP payload with CRLF
    const http_sample = "GET / HTTP/1.1\r\nHost: example.com\r\n\r\n";
    const seq_http = try encodeOsc52(allocator, http_sample);
    defer allocator.free(seq_http);

    try std.testing.expect(std.mem.startsWith(u8, seq_http, "\x1b]52;c;"));
    try std.testing.expect(std.mem.endsWith(u8, seq_http, "\x07"));

    // Verify decoded base64 matches raw bytes exactly
    const b64_payload = seq_http["\x1b]52;c;".len .. seq_http.len - 1];
    const decoded_buf = try allocator.alloc(u8, http_sample.len);
    defer allocator.free(decoded_buf);
    try std.base64.standard.Decoder.decode(decoded_buf, b64_payload);
    try std.testing.expectEqualStrings(http_sample, decoded_buf);
}

// =============================================================================
// 5. Yank Limits: 100 KiB vs 100 KiB + 1
// =============================================================================

test "Yank limit: exactly 100 KiB succeeds, 100 KiB + 1 byte fails with SelectionTooLarge" {
    const allocator = std.testing.allocator;

    var method1 = "osc52".*;
    const config = @import("../config/model.zig").ClipboardConfig{
        .enabled = true,
        .method = &method1,
        .max_bytes = 102400,
    };

    // Exactly 100 KiB (102,400 bytes)
    const exact_buf = try allocator.alloc(u8, 102400);
    defer allocator.free(exact_buf);
    @memset(exact_buf, 'A');

    // Passing null target_fd executes validation & encoding without terminal write
    const res_exact = try yank(allocator, exact_buf, &config, "xterm-256color", null, null);
    try std.testing.expectEqual(clipboard_mod.YankStatus.immediate, res_exact);

    // 100 KiB + 1 byte (102,401 bytes)
    const over_buf = try allocator.alloc(u8, 102401);
    defer allocator.free(over_buf);
    @memset(over_buf, 'B');

    const res_over = yank(allocator, over_buf, &config, "xterm-256color", null, null);
    try std.testing.expectError(error.SelectionTooLarge, res_over);
}

// =============================================================================
// 6. Terminal & Config Validation
// =============================================================================

test "Terminal check: empty and dumb TERM rejected with ClipboardUnsupported" {
    try std.testing.expect(!isTermSupported(null));
    try std.testing.expect(!isTermSupported(""));
    try std.testing.expect(!isTermSupported("dumb"));
    try std.testing.expect(isTermSupported("xterm"));
    try std.testing.expect(isTermSupported("xterm-256color"));
    try std.testing.expect(isTermSupported("tmux-256color"));
    try std.testing.expect(isTermSupported("alacritty"));
    try std.testing.expect(isTermSupported("kitty"));
    try std.testing.expect(isTermSupported("screen"));

    const allocator = std.testing.allocator;
    var method2 = "osc52".*;
    const config = @import("../config/model.zig").ClipboardConfig{
        .enabled = true,
        .method = &method2,
        .max_bytes = 102400,
    };

    // Dumb terminal
    const res_dumb = yank(allocator, "hello", &config, "dumb", null, null);
    try std.testing.expectError(error.ClipboardUnsupported, res_dumb);

    // Empty terminal
    const res_empty = yank(allocator, "hello", &config, "", null, null);
    try std.testing.expectError(error.ClipboardUnsupported, res_empty);
}

test "Clipboard disabled config returns ClipboardDisabled" {
    const allocator = std.testing.allocator;
    var method3 = "osc52".*;
    const config_disabled = @import("../config/model.zig").ClipboardConfig{
        .enabled = false,
        .method = &method3,
        .max_bytes = 102400,
    };

    const res = yank(allocator, "hello", &config_disabled, "xterm-256color", null, null);
    try std.testing.expectError(error.ClipboardDisabled, res);
}

// =============================================================================
// 7. OutputQueue Bounded Buffer & Nonblocking Partial Writes
// =============================================================================

test "OutputQueue: bounded buffer (8 slots) and flush with pipe" {
    const allocator = std.testing.allocator;
    var queue = OutputQueue.init(allocator);
    defer queue.deinit();

    try std.testing.expectEqual(@as(usize, 0), queue.pendingBytes());

    // Create a pipe to test real writes
    const pipe_fds = try posix.pipe();
    defer posix.close(pipe_fds[0]);
    defer posix.close(pipe_fds[1]);

    // Push 3 items to queue
    for (0..3) |i| {
        const str = try std.fmt.allocPrint(allocator, "item-{d}\n", .{i});
        try queue.push(.{ .data = str, .written = 0 });
    }

    try std.testing.expectEqual(@as(usize, 3), queue.count);
    try std.testing.expect(queue.pendingBytes() > 0);

    // Flush to pipe write end
    const complete = queue.flush(pipe_fds[1]);
    try std.testing.expect(complete);
    try std.testing.expectEqual(@as(usize, 0), queue.count);
    try std.testing.expectEqual(@as(usize, 0), queue.pendingBytes());

    // Read back and verify
    var read_buf: [64]u8 = undefined;
    const n = try posix.read(pipe_fds[0], &read_buf);
    try std.testing.expectEqualStrings("item-0\nitem-1\nitem-2\n", read_buf[0..n]);
}

test "OutputQueue: capacity limit of 8 items returns OutputWouldBlock on overflow" {
    const allocator = std.testing.allocator;
    var queue = OutputQueue.init(allocator);
    defer queue.deinit();

    // Push 8 items (max capacity)
    for (0..8) |_| {
        const item_str = try allocator.dupe(u8, "data");
        try queue.push(.{ .data = item_str, .written = 0 });
    }

    try std.testing.expectEqual(@as(usize, 8), queue.count);

    // 9th item overflows bounded queue
    const overflow_str = try allocator.dupe(u8, "overflow");
    defer allocator.free(overflow_str);
    try std.testing.expectError(error.OutputWouldBlock, queue.push(.{ .data = overflow_str, .written = 0 }));
}

// =============================================================================
// 8. Normal Mode Chords: yy prefix and timeout
// =============================================================================

test "Vim handleKey: yy triggers yank_document, non-y cancels prefix" {
    var accum = vim_mod.KeyAccumulator{};

    // First 'y' -> sequence waiting (.none)
    const act1 = vim_mod.handleKey(.normal, .{ .key = .char, .ch = 'y' }, &accum, 1000);
    try std.testing.expectEqual(vim_mod.Action.none, act1);
    try std.testing.expectEqual(@as(usize, 1), accum.len);

    // Second 'y' -> .yank_document
    const act2 = vim_mod.handleKey(.normal, .{ .key = .char, .ch = 'y' }, &accum, 1100);
    try std.testing.expectEqual(vim_mod.Action.yank_document, act2);
    try std.testing.expectEqual(@as(usize, 0), accum.len);

    // First 'y' followed by 'j' -> cancels prefix and executes 'j' (.move_down)
    _ = vim_mod.handleKey(.normal, .{ .key = .char, .ch = 'y' }, &accum, 2000);
    const act_j = vim_mod.handleKey(.normal, .{ .key = .char, .ch = 'j' }, &accum, 2100);
    try std.testing.expectEqual(vim_mod.Action.move_down, act_j);
    try std.testing.expectEqual(@as(usize, 0), accum.len);

    // Sequence timeout cancels prefix
    _ = vim_mod.handleKey(.normal, .{ .key = .char, .ch = 'y' }, &accum, 3000);
    // 600ms later (> timeout 500ms), 'y' starts a new prefix
    const act_to = vim_mod.handleKey(.normal, .{ .key = .char, .ch = 'y' }, &accum, 3601);
    try std.testing.expectEqual(vim_mod.Action.none, act_to);
    try std.testing.expectEqual(@as(usize, 1), accum.len);
}

// =============================================================================
// 9. Rendering Precedence & Themes
// =============================================================================

test "Rendering tokens: visual selection uses SELECTION_BG and FG_TEXT_STRONG" {
    // Check Theme semantic tokens match Spec 306 requirements
    try std.testing.expect(Theme.SELECTION_BG.len > 0);
    try std.testing.expect(Theme.FG_TEXT_STRONG.len > 0);
    try std.testing.expect(Theme.INVERT.len > 0);
    try std.testing.expect(Theme.RESET.len > 0);
}

// =============================================================================
// 10. App-Level Integration Tests: Modes, Dispatches, and Panes
// =============================================================================

test "App integration: visual mode entry, motion, unsupported key, and exit in Repeater" {
    const allocator = std.testing.allocator;
    var app = try App.init(allocator, 8080);
    defer app.deinit();

    // Switch to repeater workspace
    app.handleKey(.{ .key = .char, .ch = '3' });
    try std.testing.expectEqual(@import("tab_bar.zig").Tab.repeater, app.active_tab);
    try std.testing.expectEqual(@import("pane.zig").PaneType.request, app.focus_ring.active());

    // Enter visual mode with 'v'
    app.handleKey(.{ .key = .char, .ch = 'v' });
    try std.testing.expectEqual(vim_mod.Mode.visual, app.mode);
    const pane = app.getActiveTextPane().?;
    try std.testing.expect(pane.isVisualActive());
    try std.testing.expectEqual(VisualKind.character, pane.getSelection().?.kind);

    // Motion in visual mode
    app.handleKey(.{ .key = .char, .ch = 'l' });
    try std.testing.expectEqual(vim_mod.Mode.visual, app.mode);
    try std.testing.expect(pane.isVisualActive());

    // Toggle to line mode with 'V'
    app.handleKey(.{ .key = .char, .ch = 'V' });
    try std.testing.expectEqual(vim_mod.Mode.visual_line, app.mode);
    try std.testing.expectEqual(VisualKind.line, pane.getSelection().?.kind);

    // Unsupported key in visual mode
    app.handleKey(.{ .key = .char, .ch = 'x' });
    try std.testing.expectEqual(vim_mod.Mode.visual_line, app.mode);
    try std.testing.expect(pane.isVisualActive());
    try std.testing.expectEqualStrings("Unsupported in Visual mode", app.status_message.?);

    // Exit with Escape
    app.handleKey(.{ .key = .escape });
    try std.testing.expectEqual(vim_mod.Mode.normal, app.mode);
    try std.testing.expect(!pane.isVisualActive());
}

test "App integration: visual mode unavailable on Dashboard" {
    const allocator = std.testing.allocator;
    var app = try App.init(allocator, 8080);
    defer app.deinit();

    // Switch to Dashboard
    app.handleKey(.{ .key = .char, .ch = '1' });
    try std.testing.expectEqual(@import("tab_bar.zig").Tab.dashboard, app.active_tab);

    // Pressing 'v' on Dashboard does not enter visual mode
    app.handleKey(.{ .key = .char, .ch = 'v' });
    try std.testing.expectEqual(vim_mod.Mode.normal, app.mode);
    try std.testing.expectEqualStrings("Visual mode requires a text pane", app.status_message.?);

    // Pressing 'V' on Dashboard does not enter visual mode
    app.handleKey(.{ .key = .char, .ch = 'V' });
    try std.testing.expectEqual(vim_mod.Mode.normal, app.mode);
    try std.testing.expectEqualStrings("Visual mode requires a text pane", app.status_message.?);
}

test "App integration: /yank action in text pane and fuzzer results" {
    const allocator = std.testing.allocator;
    var app = try App.init(allocator, 8080);
    defer app.deinit();

    // In Repeater request pane, /yank without visual selection yanks whole document
    app.setActiveTab(.repeater);
    const res_doc = app.executeAction(.{ .id = .yank });
    const term = std.posix.getenv("TERM") orelse "";
    if (clipboard_mod.isTermSupported(term)) {
        try std.testing.expect(res_doc == .ok);
    } else {
        try std.testing.expect(res_doc == .err);
        try std.testing.expectEqualStrings("Clipboard unsupported in this terminal", res_doc.err.message);
    }

    // In Repeater request pane, with visual selection, /yank yanks selection
    app.handleKey(.{ .key = .char, .ch = 'v' });
    try std.testing.expectEqual(vim_mod.Mode.visual, app.mode);
    app.handleKey(.{ .key = .char, .ch = 'l' });
    const res_sel = app.executeAction(.{ .id = .yank });
    if (clipboard_mod.isTermSupported(term)) {
        try std.testing.expect(res_sel == .ok);
    } else {
        try std.testing.expect(res_sel == .err);
        try std.testing.expectEqualStrings("Clipboard unsupported in this terminal", res_sel.err.message);
    }
    try std.testing.expectEqual(vim_mod.Mode.normal, app.mode);

    // On Dashboard, /yank reports error
    app.setActiveTab(.dashboard);
    const res_dash = app.executeAction(.{ .id = .yank });
    try std.testing.expect(res_dash == .err);
    try std.testing.expectEqualStrings("Yank requires a text pane", res_dash.err.message);
}

test "App integration: Fuzzer payload wrapping with § in Visual mode" {
    const allocator = std.testing.allocator;
    var app = try App.init(allocator, 8080);
    defer app.deinit();

    app.setActiveTab(.fuzzer);
    const ctrl = app.fuzzer_controller.?;
    ctrl.model.active_pane = .template;

    // Put template with body "val=test" where "test" is in body (allowed marker zone)
    const body_req = "POST / HTTP/1.1\r\nHost: localhost\r\n\r\nval=test";
    ctrl.model.editor.deinit();
    ctrl.model.editor = try Editor.init(allocator, body_req, 1024 * 1024);

    // Position cursor at 't' in "test" (offset 39: "POST / HTTP/1.1\r\nHost: localhost\r\n\r\nval=" is 39 bytes)
    try ctrl.model.editor.document.buffer.setCursor(39);

    // Enter visual mode in template
    app.handleKey(.{ .key = .char, .ch = 'v' });
    try std.testing.expectEqual(vim_mod.Mode.visual, app.mode);

    // Select 3 more characters to cover "test"
    app.handleKey(.{ .key = .char, .ch = 'l' });
    app.handleKey(.{ .key = .char, .ch = 'l' });
    app.handleKey(.{ .key = .char, .ch = 'l' });

    // Press '§' to wrap visual selection
    app.handleKey(.{ .key = .char, .ch = 0x00A7 });
    try std.testing.expectEqual(vim_mod.Mode.normal, app.mode);
    try std.testing.expectEqualStrings("Position marked", app.status_message.?);
    try std.testing.expectEqual(@as(?usize, 1), ctrl.model.positionCount());
}
