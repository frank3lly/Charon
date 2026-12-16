const std = @import("std");
const Document = @import("editor/document.zig").Document;

pub const VisualKind = enum {
    character,
    line,
};

pub const Range = struct {
    start: u32,
    end: u32, // half-open: start <= offset < end
};

pub const SelectionError = error{
    StaleSelection,
    InvalidBoundary,
    SelectionTooLarge,
    ClipboardDisabled,
    ClipboardUnsupported,
    OutputWouldBlock,
} || std.mem.Allocator.Error;

pub const VisualSelection = struct {
    kind: VisualKind,
    anchor: u32,
    cursor: u32,
    document_revision: u64,

    pub fn normalizedRange(self: VisualSelection, doc: *const Document) SelectionError!Range {
        if (self.document_revision != doc.revision) {
            return error.StaleSelection;
        }

        const doc_len: u32 = @intCast(doc.buffer.len());

        if (!isAtomBoundary(doc, self.anchor) or !isAtomBoundary(doc, self.cursor)) {
            return error.InvalidBoundary;
        }

        switch (self.kind) {
            .character => {
                if (doc_len == 0) {
                    return Range{ .start = 0, .end = 0 };
                }

                const min_off = @min(self.anchor, self.cursor);
                const max_off = @max(self.anchor, self.cursor);

                if (min_off == doc_len and max_off == doc_len) {
                    // Anchor and cursor both at logical EOF
                    return Range{ .start = doc_len, .end = doc_len };
                }

                if (max_off == doc_len) {
                    // Cursor or anchor equals logical EOF
                    return Range{ .start = min_off, .end = doc_len };
                }

                const atom_len = doc.getAtomLengthAfter(max_off) catch return error.InvalidBoundary;
                const end_off = max_off + @as(u32, @intCast(atom_len));
                return Range{ .start = min_off, .end = end_off };
            },
            .line => {
                if (doc_len == 0) {
                    return Range{ .start = 0, .end = 0 };
                }

                const line_a = doc.lineForOffset(self.anchor);
                const line_c = doc.lineForOffset(self.cursor);
                const start_line = @min(line_a, line_c);
                const end_line = @max(line_a, line_c);

                const lr_start = doc.lineRange(start_line) orelse return error.InvalidBoundary;
                const start: u32 = @intCast(lr_start.start);

                if (end_line + 1 < doc.lineCount()) {
                    const lr_next = doc.lineRange(end_line + 1) orelse return error.InvalidBoundary;
                    const end: u32 = @intCast(lr_next.start);
                    return Range{ .start = start, .end = end };
                } else {
                    return Range{ .start = start, .end = doc_len };
                }
            },
        }
    }

    pub fn selectedByteCount(self: VisualSelection, doc: *const Document) SelectionError!usize {
        const r = try self.normalizedRange(doc);
        return r.end - r.start;
    }
};

pub fn isAtomBoundary(doc: *const Document, offset: usize) bool {
    const total_len = doc.buffer.len();
    if (offset == 0 or offset == total_len) return true;
    if (offset > total_len) return false;

    // Check not between \r and \n
    if (offset > 0 and offset < total_len) {
        const prev = doc.buffer.byteAt(offset - 1) orelse return false;
        const cur = doc.buffer.byteAt(offset) orelse return false;
        if (prev == '\r' and cur == '\n') return false;
    }

    // Check not inside UTF-8 multibyte sequence
    const cur_byte = doc.buffer.byteAt(offset) orelse return false;
    if ((cur_byte & 0xC0) == 0x80) {
        return false;
    }

    // Atom starting at offset must be valid
    _ = doc.getAtomLengthAfter(offset) catch return false;

    return true;
}

pub const Viewer = struct {
    document: Document,
    selection: ?VisualSelection = null,
    cursor_offset: u32 = 0,
    preferred_column: usize = 0,
    viewport_first_line: usize = 0,
    viewport_left_column: usize = 0,
    allocator: std.mem.Allocator,
    highlight_cache: @import("../highlight/mod.zig").HighlightCache,

    pub fn init(allocator: std.mem.Allocator, initial: []const u8) !Viewer {
        const doc = try Document.init(allocator, initial, @max(initial.len, 1024));
        var v = Viewer{
            .document = doc,
            .selection = null,
            .cursor_offset = 0,
            .preferred_column = 0,
            .viewport_first_line = 0,
            .viewport_left_column = 0,
            .allocator = allocator,
            .highlight_cache = @import("../highlight/mod.zig").HighlightCache.init(),
        };
        v.highlight_cache.update(allocator, &v.document, null);
        return v;
    }

    pub fn deinit(self: *Viewer) void {
        self.highlight_cache.deinit(self.allocator);
        self.document.deinit();
    }

    pub fn setContent(self: *Viewer, bytes: []const u8) !void {
        self.selection = null;
        self.cursor_offset = 0;
        self.preferred_column = 0;
        self.viewport_first_line = 0;
        self.viewport_left_column = 0;
        const next_rev = self.document.revision + 1;
        self.document.deinit();
        self.document = try Document.init(self.allocator, bytes, @max(bytes.len, 1024));
        self.document.revision = next_rev;
        self.highlight_cache.update(self.allocator, &self.document, null);
    }

    pub fn setSyntax(self: *Viewer, syn: @import("../highlight/mod.zig").Syntax) void {
        self.highlight_cache.update(self.allocator, &self.document, syn);
    }

    pub fn startVisual(self: *Viewer, kind: VisualKind) void {
        self.selection = .{
            .kind = kind,
            .anchor = self.cursor_offset,
            .cursor = self.cursor_offset,
            .document_revision = self.document.revision,
        };
    }

    pub fn clearVisual(self: *Viewer) void {
        self.selection = null;
    }

    pub fn isVisualActive(self: *const Viewer) bool {
        return self.selection != null;
    }

    pub fn getVisualRange(self: *const Viewer) ?Range {
        const sel = self.selection orelse return null;
        if (sel.document_revision != self.document.revision) return null;
        return sel.normalizedRange(&self.document) catch null;
    }

    pub fn currentLine(self: *const Viewer) usize {
        return self.document.lineForOffset(self.cursor_offset);
    }

    pub fn columnForOffset(self: *const Viewer, line_index: usize, target_offset: usize) usize {
        const lr = self.document.lineRange(line_index) orelse return 0;
        var offset = lr.start;
        var col: usize = 0;

        while (offset < target_offset and offset < lr.content_end) {
            const b = self.document.buffer.byteAt(offset).?;
            if (b == '\t') {
                col = (col + 4) / 4 * 4;
                offset += 1;
            } else if (b == '\r') {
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

    pub fn offsetForColumn(self: *const Viewer, line_index: usize, target_col: usize) usize {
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

    pub fn currentColumn(self: *const Viewer) usize {
        return self.columnForOffset(self.currentLine(), self.cursor_offset);
    }

    pub fn clampViewport(self: *Viewer, viewport_height: usize, viewport_width: usize) void {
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
        self: *Viewer,
        action: @import("editor/editor.zig").EditAction,
        viewport_height: usize,
        viewport_width: usize,
    ) void {
        const doc_len = self.document.buffer.len();
        switch (action) {
            .move_left => {
                if (self.cursor_offset > 0) {
                    const atom_len = self.document.getAtomLengthBefore(self.cursor_offset) catch 1;
                    self.cursor_offset -|= @as(u32, @intCast(atom_len));
                    self.preferred_column = self.currentColumn();
                    self.clampViewport(viewport_height, viewport_width);
                }
            },
            .move_right => {
                if (self.cursor_offset < doc_len) {
                    const atom_len = self.document.getAtomLengthAfter(self.cursor_offset) catch 1;
                    self.cursor_offset = @min(@as(u32, @intCast(doc_len)), self.cursor_offset + @as(u32, @intCast(atom_len)));
                    self.preferred_column = self.currentColumn();
                    self.clampViewport(viewport_height, viewport_width);
                }
            },
            .move_up => {
                const cur_l = self.currentLine();
                if (cur_l > 0) {
                    const target_l = cur_l - 1;
                    self.cursor_offset = @intCast(self.offsetForColumn(target_l, self.preferred_column));
                    self.clampViewport(viewport_height, viewport_width);
                }
            },
            .move_down => {
                const cur_l = self.currentLine();
                if (cur_l + 1 < self.document.lineCount()) {
                    const target_l = cur_l + 1;
                    self.cursor_offset = @intCast(self.offsetForColumn(target_l, self.preferred_column));
                    self.clampViewport(viewport_height, viewport_width);
                }
            },
            .move_home => {
                const cur_l = self.currentLine();
                if (self.document.lineRange(cur_l)) |lr| {
                    self.cursor_offset = @intCast(lr.start);
                    self.preferred_column = 0;
                    self.clampViewport(viewport_height, viewport_width);
                }
            },
            .move_end => {
                const cur_l = self.currentLine();
                if (self.document.lineRange(cur_l)) |lr| {
                    self.cursor_offset = @intCast(lr.content_end);
                    self.preferred_column = self.columnForOffset(cur_l, lr.content_end);
                    self.clampViewport(viewport_height, viewport_width);
                }
            },
            .move_first_non_whitespace => {
                const cur_l = self.currentLine();
                if (self.document.lineRange(cur_l)) |lr| {
                    var p = lr.start;
                    while (p < lr.content_end) : (p += 1) {
                        const b = self.document.buffer.byteAt(p).?;
                        if (b != ' ' and b != '\t') break;
                    }
                    self.cursor_offset = @intCast(p);
                    self.preferred_column = self.columnForOffset(cur_l, p);
                    self.clampViewport(viewport_height, viewport_width);
                }
            },
            .move_top => {
                self.cursor_offset = 0;
                self.preferred_column = 0;
                self.clampViewport(viewport_height, viewport_width);
            },
            .move_bottom => {
                const last_l = self.document.lineCount() - 1;
                if (self.document.lineRange(last_l)) |lr| {
                    self.cursor_offset = @intCast(lr.start);
                    self.preferred_column = 0;
                    self.clampViewport(viewport_height, viewport_width);
                }
            },
            .move_word_forward => {
                if (self.cursor_offset < doc_len) {
                    var p: usize = self.cursor_offset;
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
                    self.cursor_offset = @intCast(p);
                    self.preferred_column = self.currentColumn();
                    self.clampViewport(viewport_height, viewport_width);
                }
            },
            .move_word_backward => {
                if (self.cursor_offset > 0) {
                    var p: usize = self.cursor_offset;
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
                    self.cursor_offset = @intCast(p);
                    self.preferred_column = self.currentColumn();
                    self.clampViewport(viewport_height, viewport_width);
                }
            },
            .page_up => {
                const step = @max(1, viewport_height -| 1);
                const cur_l = self.currentLine();
                const target_l = cur_l -| step;
                self.cursor_offset = @intCast(self.offsetForColumn(target_l, self.preferred_column));
                self.clampViewport(viewport_height, viewport_width);
            },
            .page_down => {
                const step = @max(1, viewport_height -| 1);
                const cur_l = self.currentLine();
                const max_l = self.document.lineCount() - 1;
                const target_l = @min(max_l, cur_l + step);
                self.cursor_offset = @intCast(self.offsetForColumn(target_l, self.preferred_column));
                self.clampViewport(viewport_height, viewport_width);
            },
            else => {},
        }

        if (self.selection) |*sel| {
            sel.cursor = self.cursor_offset;
        }
    }
};
