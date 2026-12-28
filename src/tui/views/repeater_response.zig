const std = @import("std");
const cells = @import("../cells.zig");
const theme = @import("../theme.zig");
const Theme = theme.Theme;
const highlight = @import("../../highlight/mod.zig");

pub const gutter_width: usize = 6;
const match_style = Theme.ACCENT_BG ++ "\x1b[38;2;17;21;26m" ++ Theme.BOLD;

pub const RenderOptions = struct {
    show_line_numbers: bool = true,
    highlight_cache: ?*const highlight.HighlightCache = null,
    match_start: ?usize = null,
    match_len: usize = 0,
    base_bg: []const u8 = Theme.SURFACE,
    default_style: []const u8 = Theme.FG_TEXT,
};

pub fn gutterWidth(total_width: usize, show_line_numbers: bool) usize {
    if (!show_line_numbers) return 1;
    if (total_width > 12) return gutter_width;
    if (total_width > 4) return 3;
    return 1;
}

pub fn contentWidth(total_width: usize, show_line_numbers: bool) usize {
    return @max(total_width -| gutterWidth(total_width, show_line_numbers), 1);
}

pub const Row = struct {
    slice: []const u8,
    abs_start: usize,
    line_no: usize,
    line_first: bool,
};

pub const RowIter = struct {
    text: []const u8,
    content_width: usize,
    next_line_start: usize = 0,
    next_line_no: usize = 1,
    line_start: usize = 0,
    line_end: usize = 0,
    line_no: usize = 1,
    row_pos: usize = 0,
    first_row: bool = true,
    has_line: bool = false,

    pub fn init(text: []const u8, content_width_in: usize) RowIter {
        return .{
            .text = text,
            .content_width = @max(content_width_in, 1),
        };
    }

    fn loadNextLine(self: *RowIter) bool {
        if (self.next_line_start >= self.text.len) return false;
        const start = self.next_line_start;
        const nl = std.mem.indexOfScalarPos(u8, self.text, start, '\n') orelse self.text.len;
        var end = nl;
        if (end > start and self.text[end - 1] == '\r') end -= 1;
        self.line_start = start;
        self.line_end = end;
        self.row_pos = start;
        self.first_row = true;
        self.line_no = self.next_line_no;
        self.next_line_no += 1;
        self.next_line_start = if (nl < self.text.len) nl + 1 else self.text.len;
        self.has_line = true;
        return true;
    }

    pub fn next(self: *RowIter) ?Row {
        if (!self.has_line) {
            if (!self.loadNextLine()) return null;
        }
        const row_start = self.row_pos;
        var p = row_start;
        var used: usize = 0;
        while (p < self.line_end) {
            const u = cells.nextUnit(self.text, p);
            if (u.len == 0) break;
            if (used + u.width > self.content_width and p > row_start) break;
            if (used + u.width > self.content_width and p == row_start) {
                // A single wide glyph wider than a one-cell column: emit it
                // anyway to guarantee forward progress (the renderer clips).
                p += u.len;
                break;
            }
            used += u.width;
            p += u.len;
        }
        const row = Row{
            .slice = self.text[row_start..p],
            .abs_start = row_start,
            .line_no = self.line_no,
            .line_first = self.first_row,
        };
        self.row_pos = p;
        self.first_row = false;
        if (self.row_pos >= self.line_end) self.has_line = false;
        return row;
    }

    pub fn skip(self: *RowIter, rows: usize) void {
        var i: usize = 0;
        while (i < rows) : (i += 1) {
            if (self.next() == null) break;
        }
    }

    pub fn count(self: *RowIter) usize {
        var n: usize = 0;
        while (self.next() != null) n += 1;
        return n;
    }
};

pub fn rowForOffset(text: []const u8, total_width: usize, show_line_numbers: bool, offset: usize) usize {
    var it = RowIter.init(text, contentWidth(total_width, show_line_numbers));
    var row_idx: usize = 0;
    var last: usize = 0;
    while (it.next()) |row| : (row_idx += 1) {
        last = row_idx;
        const end = row.abs_start + row.slice.len;
        if (row.slice.len == 0) {
            if (offset == row.abs_start) return row_idx;
        } else if (offset >= row.abs_start and offset < end) {
            return row_idx;
        } else if (offset < row.abs_start) {
            return row_idx;
        }
    }
    return last;
}

pub fn renderBlankRow(writer: anytype, total_width: usize, base_bg: []const u8) !void {
    try writer.writeAll(Theme.RESET);
    try writer.writeAll(base_bg);
    try cells.spaces(writer, total_width);
    try writer.writeAll(Theme.RESET);
}

fn rowIntersectsMatch(row: Row, opts: RenderOptions) bool {
    const ms = opts.match_start orelse return false;
    if (opts.match_len == 0) return false;
    const me = ms + opts.match_len;
    const re = row.abs_start + row.slice.len;
    if (row.slice.len == 0) return ms <= row.abs_start and row.abs_start < me;
    return row.abs_start < me and re > ms;
}

fn styleForUnit(abs_offset: usize, opts: RenderOptions) []const u8 {
    if (opts.match_start) |ms| {
        if (opts.match_len > 0 and abs_offset >= ms and abs_offset < ms + opts.match_len) {
            return match_style;
        }
    }
    if (opts.highlight_cache) |cache| {
        if (cache.findSpanAt(abs_offset)) |span| {
            return highlight.styleForKind(span.kind);
        }
    }
    return opts.default_style;
}

/// Renders one wrapped row into exactly `total_width` terminal cells.
pub fn renderRow(
    writer: anytype,
    row: Row,
    total_width: usize,
    opts: RenderOptions,
) !void {
    const show_gutter = opts.show_line_numbers and total_width > 12;
    const gutter = gutterWidth(total_width, opts.show_line_numbers);
    const content_w = @max(total_width -| gutter, 1);
    const bg = opts.base_bg;

    try writer.writeAll(Theme.RESET);
    try writer.writeAll(bg);

    if (show_gutter) {
        if (row.line_first) {
            var num_buf: [24]u8 = undefined;
            const num_str = std.fmt.bufPrint(&num_buf, " {d:>4} ", .{row.line_no}) catch "      ";
            if (rowIntersectsMatch(row, opts)) {
                try writer.writeAll(Theme.FG_ACCENT_STRONG ++ Theme.BOLD);
            } else {
                try writer.writeAll(Theme.FG_MUTED);
            }
            const n = try cells.writeClipped(writer, num_str, gutter);
            if (n < gutter) try cells.spaces(writer, gutter - n);
        } else {
            try cells.spaces(writer, gutter);
        }
    } else {
        try writer.writeByte(' ');
    }

    // Content cells with syntax and match highlighting.
    var pos: usize = 0;
    var used: usize = 0;
    var active_style: ?[]const u8 = null;
    while (pos < row.slice.len) {
        const u = cells.nextUnit(row.slice, pos);
        if (u.len == 0) break;
        if (used + u.width > content_w) break;
        const abs = row.abs_start + pos;
        const style = styleForUnit(abs, opts);
        if (active_style == null or !std.mem.eql(u8, active_style.?, style)) {
            try writer.writeAll(Theme.RESET);
            try writer.writeAll(bg);
            try writer.writeAll(style);
            active_style = style;
        }
        if (u.sanitized) {
            try writer.writeAll(cells.sanitized_cell);
        } else {
            try writer.writeAll(row.slice[pos .. pos + u.len]);
        }
        used += u.width;
        pos += u.len;
    }

    if (used < content_w) {
        try writer.writeAll(Theme.RESET);
        try writer.writeAll(bg);
        try cells.spaces(writer, content_w - used);
    }
    try writer.writeAll(Theme.RESET);
}

test "response row iterator wraps long lines and maps offsets" {
    const text = "alpha beta gamma delta\r\nsecond line\nthird line that is long";
    const cw = contentWidth(20, true);
    var it = RowIter.init(text, cw);
    var rows: usize = 0;
    while (it.next()) |row| : (rows += 1) {
        try std.testing.expect(row.slice.len <= cw);
    }
    try std.testing.expect(rows > 3);
    const r = rowForOffset(text, 20, true, std.mem.indexOf(u8, text, "delta").?);
    try std.testing.expect(r >= 1);
}

// ---------------------------------------------------------------------------
// /render formatting (JSON and markup bodies)
// ---------------------------------------------------------------------------

fn bodyKindFromContentType(ct: []const u8) enum { none, json, markup, form } {
    var lower_buf: [96]u8 = undefined;
    const trimmed = std.mem.trim(u8, ct, " \t\r\n");
    const semi = std.mem.indexOfScalar(u8, trimmed, ';') orelse trimmed.len;
    const media = std.mem.trim(u8, trimmed[0..semi], " \t");
    if (media.len == 0 or media.len > lower_buf.len) return .none;
    const lower = std.ascii.lowerString(&lower_buf, media);
    if (std.mem.indexOf(u8, lower, "json") != null) return .json;
    if (std.mem.indexOf(u8, lower, "html") != null or
        std.mem.indexOf(u8, lower, "xml") != null or
        std.mem.indexOf(u8, lower, "svg") != null) return .markup;
    if (std.mem.eql(u8, lower, "application/x-www-form-urlencoded")) return .form;
    return .none;
}

fn formatJsonBody(allocator: std.mem.Allocator, body: []const u8) !?[]u8 {
    var out = std.ArrayList(u8).init(allocator);
    errdefer out.deinit();
    const max_out = body.len * 2 + 4096;
    var indent: usize = 0;
    var in_string = false;
    var escaped = false;
    for (body) |b| {
        if (in_string) {
            try out.append(b);
            if (escaped) {
                escaped = false;
            } else if (b == '\\') {
                escaped = true;
            } else if (b == '"') {
                in_string = false;
            }
        } else switch (b) {
            ' ', '\t', '\r', '\n' => {},
            '"' => {
                in_string = true;
                try out.append(b);
            },
            '{', '[' => {
                indent += 1;
                try out.append(b);
                try out.append('\n');
                try out.appendNTimes(' ', indent * 2);
            },
            '}', ']' => {
                if (indent > 0) indent -= 1;
                try out.append('\n');
                try out.appendNTimes(' ', indent * 2);
                try out.append(b);
            },
            ',' => {
                try out.append(b);
                try out.append('\n');
                try out.appendNTimes(' ', indent * 2);
            },
            ':' => {
                try out.appendSlice(": ");
            },
            else => {
                try out.append(b);
            },
        }
        if (out.items.len > max_out) {
            out.deinit();
            return null;
        }
    }
    return try out.toOwnedSlice();
}

fn isVoidTag(name: []const u8) bool {
    const voids = [_][]const u8{
        "area", "base", "br", "col", "embed", "hr", "img", "input",
        "link", "meta", "param", "source", "track", "wbr", "!doctype",
    };
    var buf: [32]u8 = undefined;
    if (name.len == 0 or name.len > buf.len) return false;
    for (name) |c| {
        if (c == ' ' or c == '\t' or c == '\r' or c == '\n') break;
    }
    const end = std.mem.indexOfAny(u8, name, " \t\r\n") orelse name.len;
    const lower = std.ascii.lowerString(&buf, name[0..end]);
    for (voids) |v| if (std.mem.eql(u8, lower, v)) return true;
    return false;
}

fn formatMarkupBody(allocator: std.mem.Allocator, body: []const u8) !?[]u8 {
    var out = std.ArrayList(u8).init(allocator);
    errdefer out.deinit();
    const max_out = body.len * 2 + 4096;
    var i: usize = 0;
    var indent: usize = 0;

    const appendIndent = struct {
        fn f(list: *std.ArrayList(u8), n: usize) !void {
            try list.appendNTimes(' ', n * 2);
        }
    }.f;

    while (i < body.len) {
        if (body[i] == '<') {
            var j = i;
            var quote: u8 = 0;
            while (j < body.len) : (j += 1) {
                const c = body[j];
                if (quote != 0) {
                    if (c == quote) quote = 0;
                } else if (c == '"' or c == '\'') {
                    quote = c;
                } else if (c == '>') {
                    j += 1;
                    break;
                }
            }
            const tag = std.mem.trim(u8, body[i..j], " \t\r\n");
            i = j;
            if (tag.len == 0) continue;
            const closing = tag.len >= 2 and tag[1] == '/';
            const comment = std.mem.startsWith(u8, tag, "<!--") or std.mem.startsWith(u8, tag, "<!");
            const tag_body = if (tag.len >= 2) tag[1 .. tag.len - 1] else tag;
            const self_closing = (tag.len >= 2 and tag[tag.len - 2] == '/') or isVoidTag(tag_body);
            if (closing and indent > 0) indent -= 1;
            if (out.items.len > 0 and out.items[out.items.len - 1] != '\n') try out.append('\n');
            try appendIndent(&out, indent);
            try out.appendSlice(tag);
            try out.append('\n');
            if (!closing and !self_closing and !comment) indent += 1;
        } else {
            const start = i;
            while (i < body.len and body[i] != '<') : (i += 1) {}
            const raw = body[start..i];
            // Collapse runs of whitespace in text nodes.
            var text_buf = std.ArrayList(u8).init(allocator);
            defer text_buf.deinit();
            var ws = false;
            for (raw) |c| {
                if (c == ' ' or c == '\t' or c == '\r' or c == '\n') {
                    ws = true;
                } else {
                    if (ws and text_buf.items.len > 0) try text_buf.append(' ');
                    ws = false;
                    try text_buf.append(c);
                }
            }
            if (text_buf.items.len == 0) continue;
            if (out.items.len > 0 and out.items[out.items.len - 1] != '\n') try out.append('\n');
            try appendIndent(&out, indent);
            try out.appendSlice(text_buf.items);
            try out.append('\n');
        }
        if (out.items.len > max_out) {
            out.deinit();
            return null;
        }
    }
    // Trim trailing newline for compactness.
    if (out.items.len > 0 and out.items[out.items.len - 1] == '\n') out.items.len -= 1;
    return try out.toOwnedSlice();
}

fn formatFormBody(allocator: std.mem.Allocator, body: []const u8) !?[]u8 {
    var out = std.ArrayList(u8).init(allocator);
    errdefer out.deinit();
    var it = std.mem.splitScalar(u8, body, '&');
    var first = true;
    const max_out = body.len * 2 + 1024;
    while (it.next()) |part| {
        if (!first) try out.append('\n');
        first = false;
        try out.appendSlice(std.mem.trim(u8, part, "\r\n"));
        if (out.items.len > max_out) {
            out.deinit();
            return null;
        }
    }
    return try out.toOwnedSlice();
}

/// Formats a full response (headers + body) for `/render`. Returns null when
/// the body is not a recognized structured format or formatting would exceed
/// safe bounds; callers then keep the highlighted/wrapped decoded display.
pub fn formatResponseText(allocator: std.mem.Allocator, base: []const u8) !?[]u8 {
    const hdr_end = std.mem.indexOf(u8, base, "\r\n\r\n") orelse
        (std.mem.indexOf(u8, base, "\n\n") orelse return null);
    const sep_len: usize = if (std.mem.startsWith(u8, base[hdr_end..], "\r\n\r\n")) 4 else 2;
    const headers = base[0 .. hdr_end + sep_len];
    const body = base[hdr_end + sep_len ..];
    if (body.len == 0) return null;

    var ct: ?[]const u8 = null;
    var lines = std.mem.splitScalar(u8, headers[0..hdr_end], '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \r\t");
        if (trimmed.len >= 13 and std.ascii.eqlIgnoreCase(trimmed[0..13], "content-type:")) {
            ct = std.mem.trim(u8, trimmed[13..], " \t");
            break;
        }
    }
    const kind = bodyKindFromContentType(ct orelse return null);
    const formatted_body: ?[]u8 = switch (kind) {
        .none => null,
        .json => try formatJsonBody(allocator, body),
        .markup => try formatMarkupBody(allocator, body),
        .form => try formatFormBody(allocator, body),
    };
    const fb = formatted_body orelse return null;
    defer allocator.free(fb);

    var out = std.ArrayList(u8).init(allocator);
    errdefer out.deinit();
    try out.appendSlice(headers);
    try out.appendSlice(fb);
    return try out.toOwnedSlice();
}
