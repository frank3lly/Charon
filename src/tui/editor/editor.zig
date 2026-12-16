const std = @import("std");
const GapBuffer = @import("gap_buffer.zig").GapBuffer;
const Document = @import("document.zig").Document;
const RequestParser = @import("../../http/request_parser.zig").RequestParser;

pub const EligibilityError = error{
    RequestExceedsLimit,
    IncompleteOrInvalidHttp,
    BinaryOrUnsupportedBody,
    ConnectNotEditable,
    TransferEncodingNotEditable,
};

pub fn getEligibilityErrorMessage(err: EligibilityError) []const u8 {
    return switch (err) {
        error.RequestExceedsLimit => "Editing unavailable: request exceeds 1 MiB",
        error.IncompleteOrInvalidHttp => "Editing unavailable: incomplete or invalid HTTP request",
        error.BinaryOrUnsupportedBody => "Editing unavailable: binary or unsupported body",
        error.ConnectNotEditable => "Editing unavailable: CONNECT requests cannot be edited",
        error.TransferEncodingNotEditable => "Editing unavailable: transfer-encoded requests cannot be edited",
    };
}

pub fn isAllowedContentType(ct_header: []const u8) bool {
    var raw = ct_header;
    if (std.mem.indexOfScalar(u8, raw, ';')) |semi| {
        raw = raw[0..semi];
    }
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");

    if (std.ascii.startsWithIgnoreCase(trimmed, "text/")) {
        return true;
    }
    if (std.ascii.eqlIgnoreCase(trimmed, "application/json")) {
        return true;
    }
    if (std.ascii.startsWithIgnoreCase(trimmed, "application/") and std.ascii.endsWithIgnoreCase(trimmed, "+json")) {
        return true;
    }
    if (std.ascii.eqlIgnoreCase(trimmed, "application/xml")) {
        return true;
    }
    if (std.ascii.startsWithIgnoreCase(trimmed, "application/") and std.ascii.endsWithIgnoreCase(trimmed, "+xml")) {
        return true;
    }
    if (std.ascii.eqlIgnoreCase(trimmed, "application/x-www-form-urlencoded")) {
        return true;
    }
    if (std.ascii.eqlIgnoreCase(trimmed, "application/javascript")) {
        return true;
    }
    if (std.ascii.eqlIgnoreCase(trimmed, "application/graphql")) {
        return true;
    }

    return false;
}

pub fn checkEligibility(raw_request: []const u8) EligibilityError!void {
    if (raw_request.len == 0) {
        return error.IncompleteOrInvalidHttp;
    }
    if (raw_request.len > 1024 * 1024) {
        return error.RequestExceedsLimit;
    }

    var parser = RequestParser.init();
    const maybe_req = parser.parse(raw_request) catch {
        return error.IncompleteOrInvalidHttp;
    };
    const req = maybe_req orelse {
        return error.IncompleteOrInvalidHttp;
    };

    if (req.raw.len != raw_request.len) {
        return error.IncompleteOrInvalidHttp;
    }

    if (std.mem.eql(u8, req.request_line.raw_method, "CONNECT")) {
        return error.ConnectNotEditable;
    }

    if (req.getHeader("Transfer-Encoding") != null) {
        return error.TransferEncodingNotEditable;
    }

    const header_block_len = raw_request.len - req.body.len;
    const header_block = raw_request[0..header_block_len];

    // Check for NUL in request line and header block
    if (std.mem.indexOfScalar(u8, header_block, 0) != null) {
        return error.IncompleteOrInvalidHttp;
    }

    // Request line and headers must be valid UTF-8
    if (!std.unicode.utf8ValidateSlice(header_block)) {
        return error.BinaryOrUnsupportedBody;
    }

    // Body must be empty or valid UTF-8
    if (req.body.len > 0) {
        if (!std.unicode.utf8ValidateSlice(req.body)) {
            return error.BinaryOrUnsupportedBody;
        }
    }

    // Content-Type must be absent or one of allowed whitelist
    if (req.getHeader("Content-Type")) |ct| {
        if (!isAllowedContentType(ct)) {
            return error.BinaryOrUnsupportedBody;
        }
    }
}

pub const ValidationMessage = struct {
    message: []const u8,
    is_error: bool = true,
};

pub const selection_mod = @import("../selection.zig");
pub const VisualKind = selection_mod.VisualKind;
pub const VisualSelection = selection_mod.VisualSelection;
pub const Range = selection_mod.Range;
pub const SelectionError = selection_mod.SelectionError;

pub const EditAction = union(enum) {
    insert_codepoint: u21,
    insert_tab,
    insert_newline,
    backspace,
    delete,
    delete_word_before,
    delete_to_line_start,
    move_left,
    move_right,
    move_up,
    move_down,
    move_home,
    move_end,
    move_first_non_whitespace,
    move_word_forward,
    move_word_backward,
    move_word_end,
    move_top,
    move_bottom,
    page_up,
    page_down,
    exit_insert,
};

pub const VisualMode = enum {
    char,
    line,
};

pub const Editor = struct {
    allocator: std.mem.Allocator,
    document: Document,
    viewport_first_line: usize,
    viewport_left_column: usize,
    preferred_column: usize,
    dirty: bool,
    validation_error: ?ValidationMessage,
    selection: ?VisualSelection = null,
    visual_anchor: ?usize = null,
    visual_mode: ?VisualMode = null,
    highlight_cache: @import("../../highlight/mod.zig").HighlightCache,

    pub fn init(
        allocator: std.mem.Allocator,
        initial: []const u8,
        max_len: usize,
    ) !Editor {
        var doc = try Document.init(allocator, initial, max_len);
        errdefer doc.deinit();

        // Cursor initially at byte 0
        try doc.buffer.setCursor(0);

        var ed = Editor{
            .allocator = allocator,
            .document = doc,
            .viewport_first_line = 0,
            .viewport_left_column = 0,
            .preferred_column = 0,
            .dirty = false,
            .validation_error = null,
            .selection = null,
            .visual_anchor = null,
            .visual_mode = null,
            .highlight_cache = @import("../../highlight/mod.zig").HighlightCache.init(),
        };
        ed.highlight_cache.update(allocator, &ed.document, .http);
        return ed;
    }

    pub fn deinit(self: *Editor) void {
        self.highlight_cache.deinit(self.allocator);
        self.document.deinit();
    }

    pub fn updateHighlight(self: *Editor) void {
        self.highlight_cache.update(self.allocator, &self.document, .http);
    }

    pub fn startVisual(self: *Editor, mode_or_kind: anytype) void {
        const cur: u32 = @intCast(self.cursor());
        const is_line = switch (mode_or_kind) {
            .line => true,
            else => false,
        };
        const kind: VisualKind = if (is_line) .line else .character;
        self.selection = .{
            .kind = kind,
            .anchor = cur,
            .cursor = cur,
            .document_revision = self.document.revision,
        };
        self.visual_anchor = self.cursor();
        self.visual_mode = if (is_line) .line else .char;
    }

    pub fn clearVisual(self: *Editor) void {
        self.selection = null;
        self.visual_anchor = null;
        self.visual_mode = null;
    }

    pub fn isVisualActive(self: *const Editor) bool {
        return self.selection != null or self.visual_anchor != null;
    }

    pub fn getVisualRange(self: *const Editor) ?struct { start: usize, end: usize } {
        if (self.selection) |sel| {
            if (sel.document_revision != self.document.revision) return null;
            const r = sel.normalizedRange(&self.document) catch return null;
            return .{ .start = r.start, .end = r.end };
        }
        return null;
    }

    pub fn cursor(self: *const Editor) usize {
        return self.document.buffer.cursor();
    }

    pub fn currentLine(self: *const Editor) usize {
        return self.document.lineForOffset(self.cursor());
    }

    pub fn columnForOffset(self: *const Editor, line_index: usize, target_offset: usize) usize {
        const lr = self.document.lineRange(line_index) orelse return 0;
        var offset = lr.start;
        var col: usize = 0;

        while (offset < target_offset and offset < lr.content_end) {
            const b = self.document.buffer.byteAt(offset).?;
            if (b == '\t') {
                col = (col + 4) / 4 * 4;
                offset += 1;
            } else if (b == '\r') {
                // Bare CR renders as ^M (width 2)
                col += 2;
                offset += 1;
            } else if (b < 0x80) {
                col += 1;
                offset += 1;
            } else {
                const seq_len = std.unicode.utf8ByteSequenceLength(b) catch 1;
                col += 1;
                offset += seq_len;
            }
        }

        return col;
    }

    pub fn offsetForColumn(self: *const Editor, line_index: usize, target_col: usize) usize {
        const lr = self.document.lineRange(line_index) orelse return 0;
        var offset = lr.start;
        var col: usize = 0;
        var last_offset = lr.start;

        while (offset < lr.content_end) {
            const b = self.document.buffer.byteAt(offset).?;
            var next_col = col;
            var seq_len: usize = 1;

            if (b == '\t') {
                next_col = (col + 4) / 4 * 4;
            } else if (b == '\r') {
                next_col += 2;
            } else if (b < 0x80) {
                next_col += 1;
            } else {
                seq_len = std.unicode.utf8ByteSequenceLength(b) catch 1;
                next_col += 1;
            }

            if (next_col > target_col) {
                break;
            }

            col = next_col;
            offset += seq_len;
            last_offset = offset;
        }

        return last_offset;
    }

    pub fn currentColumn(self: *const Editor) usize {
        return self.columnForOffset(self.currentLine(), self.cursor());
    }

    pub fn clampViewport(self: *Editor, viewport_height: usize, viewport_width: usize) void {
        const cur_line = self.currentLine();
        const cur_col = self.currentColumn();

        if (cur_line < self.viewport_first_line) {
            self.viewport_first_line = cur_line;
        } else if (viewport_height > 0 and cur_line >= self.viewport_first_line + viewport_height) {
            self.viewport_first_line = cur_line - viewport_height + 1;
        }

        const effective_width = if (viewport_width > 1) viewport_width - 1 else 1;
        if (cur_col < self.viewport_left_column) {
            self.viewport_left_column = cur_col;
        } else if (cur_col >= self.viewport_left_column + effective_width) {
            self.viewport_left_column = cur_col - effective_width + 1;
        }
    }

    pub fn applyAction(
        self: *Editor,
        action: EditAction,
        viewport_height: usize,
        viewport_width: usize,
    ) !bool {
        switch (action) {
            .exit_insert => return false,
            .move_left => {
                const cur = self.cursor();
                if (cur > 0) {
                    const atom_len = try self.document.getAtomLengthBefore(cur);
                    try self.document.buffer.setCursor(cur - atom_len);
                    self.preferred_column = self.currentColumn();
                    self.clampViewport(viewport_height, viewport_width);
                }
            },
            .move_right => {
                const cur = self.cursor();
                if (cur < self.document.buffer.len()) {
                    const atom_len = try self.document.getAtomLengthAfter(cur);
                    try self.document.buffer.setCursor(cur + atom_len);
                    self.preferred_column = self.currentColumn();
                    self.clampViewport(viewport_height, viewport_width);
                }
            },
            .move_up => {
                const cur_line = self.currentLine();
                if (cur_line > 0) {
                    const target_line = cur_line - 1;
                    const target_offset = self.offsetForColumn(target_line, self.preferred_column);
                    try self.document.buffer.setCursor(target_offset);
                    self.clampViewport(viewport_height, viewport_width);
                }
            },
            .move_down => {
                const cur_line = self.currentLine();
                if (cur_line + 1 < self.document.lineCount()) {
                    const target_line = cur_line + 1;
                    const target_offset = self.offsetForColumn(target_line, self.preferred_column);
                    try self.document.buffer.setCursor(target_offset);
                    self.clampViewport(viewport_height, viewport_width);
                }
            },
            .move_home => {
                const cur_line = self.currentLine();
                const lr = self.document.lineRange(cur_line).?;
                try self.document.buffer.setCursor(lr.start);
                self.preferred_column = 0;
                self.clampViewport(viewport_height, viewport_width);
            },
            .move_end => {
                const cur_line = self.currentLine();
                const lr = self.document.lineRange(cur_line).?;
                try self.document.buffer.setCursor(lr.content_end);
                self.preferred_column = self.columnForOffset(cur_line, lr.content_end);
                self.clampViewport(viewport_height, viewport_width);
            },
            .move_first_non_whitespace => {
                const cur_line = self.currentLine();
                const lr = self.document.lineRange(cur_line).?;
                var p = lr.start;
                while (p < lr.content_end) : (p += 1) {
                    const b = self.document.buffer.byteAt(p).?;
                    if (b != ' ' and b != '\t') break;
                }
                try self.document.buffer.setCursor(p);
                self.preferred_column = self.columnForOffset(cur_line, p);
                self.clampViewport(viewport_height, viewport_width);
            },
            .move_top => {
                try self.document.buffer.setCursor(0);
                self.preferred_column = 0;
                self.clampViewport(viewport_height, viewport_width);
            },
            .move_bottom => {
                const last_line = self.document.lineCount() - 1;
                const lr = self.document.lineRange(last_line).?;
                try self.document.buffer.setCursor(lr.start);
                self.preferred_column = 0;
                self.clampViewport(viewport_height, viewport_width);
            },
            .move_word_forward => {
                const cur = self.cursor();
                const doc_len = self.document.buffer.len();
                if (cur < doc_len) {
                    var p = cur;
                    const first_b = self.document.buffer.byteAt(p).?;
                    const is_ws = (first_b == ' ' or first_b == '\t' or first_b == '\r' or first_b == '\n');
                    if (is_ws) {
                        while (p < doc_len) {
                            const b = self.document.buffer.byteAt(p).?;
                            if (b == ' ' or b == '\t' or b == '\r' or b == '\n') {
                                p += 1;
                            } else break;
                        }
                    } else {
                        const is_wc = std.ascii.isAlphanumeric(first_b) or first_b == '_';
                        while (p < doc_len) {
                            const b = self.document.buffer.byteAt(p).?;
                            if (b == ' ' or b == '\t' or b == '\r' or b == '\n') break;
                            const b_is_wc = std.ascii.isAlphanumeric(b) or b == '_';
                            if (b_is_wc != is_wc) break;
                            p += 1;
                        }
                        while (p < doc_len) {
                            const b = self.document.buffer.byteAt(p).?;
                            if (b == ' ' or b == '\t' or b == '\r' or b == '\n') {
                                p += 1;
                            } else break;
                        }
                    }
                    try self.document.buffer.setCursor(p);
                    self.preferred_column = self.currentColumn();
                    self.clampViewport(viewport_height, viewport_width);
                }
            },
            .move_word_backward => {
                const cur = self.cursor();
                if (cur > 0) {
                    var p = cur;
                    while (p > 0) {
                        const b = self.document.buffer.byteAt(p - 1).?;
                        if (b == ' ' or b == '\t' or b == '\r' or b == '\n') {
                            p -= 1;
                        } else break;
                    }
                    if (p > 0) {
                        const last_b = self.document.buffer.byteAt(p - 1).?;
                        const is_wc = std.ascii.isAlphanumeric(last_b) or last_b == '_';
                        while (p > 0) {
                            const b = self.document.buffer.byteAt(p - 1).?;
                            if (b == ' ' or b == '\t' or b == '\r' or b == '\n') break;
                            const b_is_wc = std.ascii.isAlphanumeric(b) or b == '_';
                            if (b_is_wc != is_wc) break;
                            p -= 1;
                        }
                    }
                    try self.document.buffer.setCursor(p);
                    self.preferred_column = self.currentColumn();
                    self.clampViewport(viewport_height, viewport_width);
                }
            },
            .move_word_end => {
                // Vim 'e': move forward to the last character of the next word.
                // A word is a maximal run of one character class
                // (alphanumeric+underscore vs. everything else).
                const cur = self.cursor();
                const doc_len = self.document.buffer.len();
                if (cur < doc_len) {
                    var p = cur;
                    // Finish the current word if the cursor is inside one.
                    var b = self.document.buffer.byteAt(p).?;
                    if (!(b == ' ' or b == '\t' or b == '\r' or b == '\n')) {
                        const cur_is_wc = std.ascii.isAlphanumeric(b) or b == '_';
                        while (p < doc_len) {
                            b = self.document.buffer.byteAt(p).?;
                            if (b == ' ' or b == '\t' or b == '\r' or b == '\n') break;
                            const b_is_wc = std.ascii.isAlphanumeric(b) or b == '_';
                            if (b_is_wc != cur_is_wc) break;
                            p += 1;
                        }
                    }
                    // Skip whitespace to the next word start.
                    while (p < doc_len) {
                        b = self.document.buffer.byteAt(p).?;
                        if (b == ' ' or b == '\t' or b == '\r' or b == '\n') {
                            p += 1;
                        } else break;
                    }
                    // Scan to the last character of the word at p.
                    if (p < doc_len) {
                        const w_b = self.document.buffer.byteAt(p).?;
                        const w_is_wc = std.ascii.isAlphanumeric(w_b) or w_b == '_';
                        var end = p;
                        while (end + 1 < doc_len) {
                            const nb = self.document.buffer.byteAt(end + 1).?;
                            if (nb == ' ' or nb == '\t' or nb == '\r' or nb == '\n') break;
                            const nb_is_wc = std.ascii.isAlphanumeric(nb) or nb == '_';
                            if (nb_is_wc != w_is_wc) break;
                            end += 1;
                        }
                        const atom_len = try self.document.getAtomLengthAfter(end);
                        const target = @min(end + atom_len, doc_len);
                        try self.document.buffer.setCursor(target);
                        self.preferred_column = self.currentColumn();
                        self.clampViewport(viewport_height, viewport_width);
                    }
                }
            },
            .page_up => {
                const step = @max(1, viewport_height -| 1);
                const cur_line = self.currentLine();
                const target_line = cur_line -| step;
                const target_offset = self.offsetForColumn(target_line, self.preferred_column);
                try self.document.buffer.setCursor(target_offset);
                self.clampViewport(viewport_height, viewport_width);
            },
            .page_down => {
                const step = @max(1, viewport_height -| 1);
                const cur_line = self.currentLine();
                const max_line = self.document.lineCount() - 1;
                const target_line = @min(max_line, cur_line + step);
                const target_offset = self.offsetForColumn(target_line, self.preferred_column);
                try self.document.buffer.setCursor(target_offset);
                self.clampViewport(viewport_height, viewport_width);
            },
            .insert_codepoint => |cp| {
                self.clearVisual();
                // Reject NUL, C0/C1 controls, surrogates, and DEL
                if (cp == 0 or (cp < 32 and cp != '\t' and cp != '\n' and cp != '\r') or (cp >= 0x80 and cp <= 0x9F) or (cp >= 0xD800 and cp <= 0xDFFF) or cp == 0x7F) {
                    return true;
                }

                var buf: [4]u8 = undefined;
                const len = std.unicode.utf8Encode(cp, &buf) catch return true;
                try self.document.insertBytes(buf[0..len]);
                self.dirty = true;
                self.validation_error = null;
                self.preferred_column = self.currentColumn();
                self.clampViewport(viewport_height, viewport_width);
            },
            .insert_tab => {
                self.clearVisual();
                try self.document.insertBytes("\t");
                self.dirty = true;
                self.validation_error = null;
                self.preferred_column = self.currentColumn();
                self.clampViewport(viewport_height, viewport_width);
            },
            .insert_newline => {
                self.clearVisual();
                try self.document.insertBytes("\r\n");
                self.dirty = true;
                self.validation_error = null;
                self.preferred_column = 0;
                self.clampViewport(viewport_height, viewport_width);
            },
            .backspace => {
                self.clearVisual();
                _ = try self.document.deleteBeforeAtom();
                self.dirty = true;
                self.validation_error = null;
                self.preferred_column = self.currentColumn();
                self.clampViewport(viewport_height, viewport_width);
            },
            .delete => {
                self.clearVisual();
                _ = try self.document.deleteAfterAtom();
                self.dirty = true;
                self.validation_error = null;
                self.preferred_column = self.currentColumn();
                self.clampViewport(viewport_height, viewport_width);
            },
            .delete_word_before => {
                self.clearVisual();
                const cur = self.cursor();
                const cur_line = self.currentLine();
                const lr = self.document.lineRange(cur_line).?;
                var p = cur;

                // 1. Delete trailing spaces/tabs before cursor
                while (p > lr.start) {
                    const b = self.document.buffer.byteAt(p - 1).?;
                    if (b == ' ' or b == '\t') {
                        p -= 1;
                    } else break;
                }

                // 2. Delete non-whitespace until line start or space/tab
                while (p > lr.start) {
                    const b = self.document.buffer.byteAt(p - 1).?;
                    if (b != ' ' and b != '\t') {
                        p -= 1;
                    } else break;
                }

                if (cur > p) {
                    try self.document.deleteRange(p, cur - p);
                    self.dirty = true;
                    self.validation_error = null;
                    self.preferred_column = self.currentColumn();
                    self.clampViewport(viewport_height, viewport_width);
                }
            },
            .delete_to_line_start => {
                self.clearVisual();
                const cur = self.cursor();
                const cur_line = self.currentLine();
                const lr = self.document.lineRange(cur_line).?;
                if (cur > lr.start) {
                    try self.document.deleteRange(lr.start, cur - lr.start);
                    self.dirty = true;
                    self.validation_error = null;
                    self.preferred_column = 0;
                    self.clampViewport(viewport_height, viewport_width);
                }
            },
        }

        // Update visual selection cursor on motion
        switch (action) {
            .move_left, .move_right, .move_up, .move_down, .move_home, .move_end, .move_first_non_whitespace, .move_word_forward, .move_word_backward, .move_word_end, .move_top, .move_bottom, .page_up, .page_down => {
                if (self.selection) |*sel| {
                    sel.cursor = @intCast(self.cursor());
                    self.visual_anchor = sel.anchor;
                }
            },
            else => {},
        }

        if (self.dirty) {
            self.highlight_cache.markDirtyFrom(self.currentLine());
            self.highlight_cache.update(self.allocator, &self.document, .http);
        }

        return true;
    }
};
