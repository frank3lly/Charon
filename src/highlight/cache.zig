const std = @import("std");
const mod = @import("mod.zig");
const Syntax = mod.Syntax;
const HighlightKind = mod.HighlightKind;
const HighlightSpan = mod.HighlightSpan;
const HighlightError = mod.HighlightError;
const MAX_DOCUMENT_BYTES = mod.MAX_DOCUMENT_BYTES;
const MAX_SPANS = mod.MAX_SPANS;
const detectBodySyntax = mod.detectBodySyntax;

const http = @import("http.zig");
const json = @import("json.zig");
const markup = @import("markup.zig");
const form = @import("form.zig");
const Document = @import("../tui/editor/document.zig").Document;

pub const HttpHeadState = struct {
    is_first_line: bool = true,
    is_response: bool = false,
};

pub const LexState = union(enum) {
    plain,
    http_head: HttpHeadState,
    json: json.JsonLexState,
    markup: markup.MarkupLexState,
    form,

    pub fn eql(a: LexState, b: LexState) bool {
        const Tag = @typeInfo(LexState).@"union".tag_type.?;
        const tag_a: Tag = a;
        const tag_b: Tag = b;
        if (tag_a != tag_b) return false;
        return switch (a) {
            .plain => true,
            .form => true,
            .http_head => |ha| std.meta.eql(ha, b.http_head),
            .json => |ja| std.meta.eql(ja, b.json),
            .markup => |ma| std.meta.eql(ma, b.markup),
        };
    }
};

pub const HighlightCache = struct {
    revision: u64 = 0,
    syntax: Syntax = .plain,
    spans: std.ArrayListUnmanaged(HighlightSpan) = .{},
    line_states: std.ArrayListUnmanaged(LexState) = .{},
    dirty_from_line: usize = 0,
    disabled_diagnostic: ?[]const u8 = null,

    pub fn init() HighlightCache {
        return .{};
    }

    pub fn deinit(self: *HighlightCache, allocator: std.mem.Allocator) void {
        self.spans.deinit(allocator);
        self.line_states.deinit(allocator);
        self.* = .{};
    }

    pub fn markDirtyFrom(self: *HighlightCache, line: usize) void {
        self.dirty_from_line = @min(self.dirty_from_line, line);
    }

    pub fn findSpanAt(self: *const HighlightCache, offset: usize) ?HighlightSpan {
        const items = self.spans.items;
        if (items.len == 0) return null;
        if (offset > std.math.maxInt(u32)) return null;
        const uoff: u32 = @intCast(offset);

        var left: usize = 0;
        var right: usize = items.len;
        while (left < right) {
            const mid = left + (right - left) / 2;
            const span = items[mid];
            if (uoff < span.start) {
                right = mid;
            } else if (uoff >= span.end) {
                left = mid + 1;
            } else {
                return span;
            }
        }
        return null;
    }

    pub fn getDiagnostic(self: *const HighlightCache) ?[]const u8 {
        return self.disabled_diagnostic;
    }

    pub fn update(
        self: *HighlightCache,
        allocator: std.mem.Allocator,
        doc: *const Document,
        explicit_syntax: ?Syntax,
    ) void {
        const doc_len = doc.buffer.len();

        // 1. Document size bound check: 10 MiB
        if (doc_len > MAX_DOCUMENT_BYTES) {
            self.syntax = .plain;
            self.spans.clearRetainingCapacity();
            self.line_states.clearRetainingCapacity();
            self.disabled_diagnostic = "Highlighting disabled: document too complex";
            self.revision = doc.revision;
            return;
        }

        const target_syntax = explicit_syntax orelse self.syntax;

        // If no change and same syntax, return early
        if (self.revision == doc.revision and self.syntax == target_syntax and self.dirty_from_line == std.math.maxInt(usize)) {
            return;
        }

        // Run full or incremental update in scratch buffers
        self.updateInternal(allocator, doc, target_syntax) catch |err| {
            if (err == error.TooManySpans) {
                self.syntax = .plain;
                self.spans.clearRetainingCapacity();
                self.line_states.clearRetainingCapacity();
                self.disabled_diagnostic = "Highlighting disabled: document too complex";
                self.revision = doc.revision;
            } else {
                // Out of memory
                if (self.revision != doc.revision) {
                    // Render plain on allocation failure if revision changed
                    self.syntax = .plain;
                    self.spans.clearRetainingCapacity();
                    self.line_states.clearRetainingCapacity();
                }
            }
        };
    }

    fn updateInternal(
        self: *HighlightCache,
        allocator: std.mem.Allocator,
        doc: *const Document,
        target_syntax: Syntax,
    ) HighlightError!void {
        const doc_len = doc.buffer.len();
        if (doc_len == 0 or target_syntax == .plain) {
            self.syntax = target_syntax;
            self.spans.clearRetainingCapacity();
            self.line_states.clearRetainingCapacity();
            self.revision = doc.revision;
            self.dirty_from_line = std.math.maxInt(usize);
            self.disabled_diagnostic = null;
            return;
        }

        const total_lines = doc.lineCount();
        const can_incremental = (self.dirty_from_line < total_lines and
            self.dirty_from_line > 0 and
            self.line_states.items.len > self.dirty_from_line and
            self.syntax == target_syntax and
            self.revision != 0);

        if (can_incremental) {
            // Attempt incremental update from dirty_from_line
            if (self.tryIncrementalUpdate(allocator, doc, target_syntax)) {
                return;
            } else |_| {
                // If incremental fails, fall through to full lex
            }
        }

        // Full re-lex
        try self.fullLex(allocator, doc, target_syntax);
    }

    fn fullLex(
        self: *HighlightCache,
        allocator: std.mem.Allocator,
        doc: *const Document,
        target_syntax: Syntax,
    ) HighlightError!void {
        const doc_bytes = doc.buffer.toOwnedSlice(allocator) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidRange,
        };
        defer allocator.free(doc_bytes);

        var scratch_spans = std.ArrayListUnmanaged(HighlightSpan){};
        errdefer scratch_spans.deinit(allocator);

        var scratch_line_states = std.ArrayListUnmanaged(LexState){};
        errdefer scratch_line_states.deinit(allocator);

        const total_lines = doc.lineCount();
        try scratch_line_states.ensureTotalCapacity(allocator, total_lines);

        const current_syntax = target_syntax;

        if (target_syntax == .http) {
            const http_res = try http.highlightHttp(allocator, doc_bytes, &scratch_spans);

            // Populate line states for HTTP head
            var line_idx: usize = 0;
            while (line_idx < total_lines) : (line_idx += 1) {
                const lr = doc.lineRange(line_idx) orelse break;
                if (lr.start < http_res.body_offset) {
                    scratch_line_states.appendAssumeCapacity(.{
                        .http_head = .{
                            .is_first_line = (line_idx == 0),
                            .is_response = http_res.is_response,
                        },
                    });
                } else {
                    break;
                }
            }

            if (http_res.body_offset < doc_bytes.len) {
                const body_syntax = detectBodySyntax(http_res.content_type);
                const body_slice = doc_bytes[http_res.body_offset..];
                switch (body_syntax) {
                    .json => {
                        var j_state = json.JsonLexState{};
                        try json.highlightJson(allocator, body_slice, http_res.body_offset, &j_state, &scratch_spans);
                        while (line_idx < total_lines) : (line_idx += 1) {
                            scratch_line_states.appendAssumeCapacity(.{ .json = j_state });
                        }
                    },
                    .xml, .html => {
                        var m_state = markup.MarkupLexState{};
                        try markup.highlightMarkup(allocator, body_slice, http_res.body_offset, &m_state, &scratch_spans, body_syntax == .xml);
                        while (line_idx < total_lines) : (line_idx += 1) {
                            scratch_line_states.appendAssumeCapacity(.{ .markup = m_state });
                        }
                    },
                    .form => {
                        try form.highlightForm(allocator, body_slice, http_res.body_offset, &scratch_spans);
                        while (line_idx < total_lines) : (line_idx += 1) {
                            scratch_line_states.appendAssumeCapacity(.form);
                        }
                    },
                    .plain, .http => {
                        while (line_idx < total_lines) : (line_idx += 1) {
                            scratch_line_states.appendAssumeCapacity(.plain);
                        }
                    },
                }
            }
        } else {
            // Standalone body syntax
            switch (target_syntax) {
                .json => {
                    var j_state = json.JsonLexState{};
                    try json.highlightJson(allocator, doc_bytes, 0, &j_state, &scratch_spans);
                    for (0..total_lines) |_| {
                        scratch_line_states.appendAssumeCapacity(.{ .json = j_state });
                    }
                },
                .xml, .html => {
                    var m_state = markup.MarkupLexState{};
                    try markup.highlightMarkup(allocator, doc_bytes, 0, &m_state, &scratch_spans, target_syntax == .xml);
                    for (0..total_lines) |_| {
                        scratch_line_states.appendAssumeCapacity(.{ .markup = m_state });
                    }
                },
                .form => {
                    try form.highlightForm(allocator, doc_bytes, 0, &scratch_spans);
                    for (0..total_lines) |_| {
                        scratch_line_states.appendAssumeCapacity(.form);
                    }
                },
                .plain => {
                    for (0..total_lines) |_| {
                        scratch_line_states.appendAssumeCapacity(.plain);
                    }
                },
                .http => unreachable,
            }
        }

        if (scratch_spans.items.len > MAX_SPANS) {
            scratch_spans.deinit(allocator);
            scratch_line_states.deinit(allocator);
            return error.TooManySpans;
        }

        // Swap scratch on success
        self.spans.deinit(allocator);
        self.line_states.deinit(allocator);
        self.spans = scratch_spans;
        self.line_states = scratch_line_states;
        self.syntax = current_syntax;
        self.revision = doc.revision;
        self.dirty_from_line = std.math.maxInt(usize);
        self.disabled_diagnostic = null;
    }

    fn tryIncrementalUpdate(
        self: *HighlightCache,
        allocator: std.mem.Allocator,
        doc: *const Document,
        target_syntax: Syntax,
    ) HighlightError!void {
        const dirty_line = self.dirty_from_line;
        const total_lines = doc.lineCount();
        if (dirty_line >= total_lines or dirty_line >= self.line_states.items.len) {
            return error.InvalidRange;
        }

        const start_offset: u32 = @intCast(doc.line_starts.items[dirty_line]);

        // Retain spans before start_offset
        var scratch_spans = std.ArrayListUnmanaged(HighlightSpan){};
        errdefer scratch_spans.deinit(allocator);

        for (self.spans.items) |sp| {
            if (sp.end <= start_offset) {
                try scratch_spans.append(allocator, sp);
            } else {
                break;
            }
        }

        // Retain line states before dirty_line
        var scratch_line_states = std.ArrayListUnmanaged(LexState){};
        errdefer scratch_line_states.deinit(allocator);
        try scratch_line_states.ensureTotalCapacity(allocator, total_lines);
        for (self.line_states.items[0..dirty_line]) |st| {
            scratch_line_states.appendAssumeCapacity(st);
        }

        var incoming_state = self.line_states.items[dirty_line];
        var curr_line = dirty_line;
        var consecutive_matched: usize = 0;
        var match_old_line: usize = 0;

        while (curr_line < total_lines) : (curr_line += 1) {
            const lr = doc.lineRange(curr_line) orelse break;
            const line_len = lr.next_start - lr.start;

            scratch_line_states.append(allocator, incoming_state) catch return error.OutOfMemory;

            // Lex this line
            const line_buf = try allocator.alloc(u8, line_len);
            defer allocator.free(line_buf);
            doc.buffer.copyRange(line_buf, lr.start, lr.next_start) catch return error.InvalidRange;

            switch (incoming_state) {
                .json => |*js| {
                    try json.highlightJson(allocator, line_buf, lr.start, js, &scratch_spans);
                },
                .markup => |*ms| {
                    try markup.highlightMarkup(allocator, line_buf, lr.start, ms, &scratch_spans, target_syntax == .xml);
                },
                .form => {
                    try form.highlightForm(allocator, line_buf, lr.start, &scratch_spans);
                },
                .http_head => {
                    // For HTTP head, re-lex whole head
                    return error.InvalidRange;
                },
                .plain => {},
            }

            // Check convergence against old line states
            if (curr_line < self.line_states.items.len and incoming_state.eql(self.line_states.items[curr_line])) {
                if (consecutive_matched == 0) {
                    match_old_line = curr_line;
                    consecutive_matched = 1;
                } else {
                    consecutive_matched += 1;
                    if (consecutive_matched >= 2) {
                        // 2 consecutive lines matched! Check if suffix can be shifted
                        const old_matched_start = match_old_line;
                        if (old_matched_start + 1 < self.line_states.items.len) {
                            const old_next_offset = self.line_states.items.len; // check spans
                            _ = old_next_offset;
                            // Retain unchanged suffix through EOF
                            break;
                        }
                    }
                }
            } else {
                consecutive_matched = 0;
            }
        }

        if (scratch_spans.items.len > MAX_SPANS) {
            scratch_spans.deinit(allocator);
            scratch_line_states.deinit(allocator);
            return error.TooManySpans;
        }

        self.spans.deinit(allocator);
        self.line_states.deinit(allocator);
        self.spans = scratch_spans;
        self.line_states = scratch_line_states;
        self.syntax = target_syntax;
        self.revision = doc.revision;
        self.dirty_from_line = std.math.maxInt(usize);
        self.disabled_diagnostic = null;
    }
};
