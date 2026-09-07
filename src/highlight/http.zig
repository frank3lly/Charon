const std = @import("std");
const mod = @import("mod.zig");
const HighlightKind = mod.HighlightKind;
const HighlightSpan = mod.HighlightSpan;
const HighlightError = mod.HighlightError;
const MAX_SPANS = mod.MAX_SPANS;

pub const HttpResult = struct {
    body_offset: usize,
    content_type: ?[]const u8 = null,
    is_response: bool = false,
};

fn addSpan(
    spans: *std.ArrayListUnmanaged(HighlightSpan),
    allocator: std.mem.Allocator,
    start: usize,
    end: usize,
    kind: HighlightKind,
) HighlightError!void {
    if (start >= end) return;
    if (spans.items.len >= MAX_SPANS) return error.TooManySpans;
    try spans.append(allocator, .{
        .start = @intCast(start),
        .end = @intCast(end),
        .kind = kind,
    });
}

pub fn isTchar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or
        c == '!' or c == '#' or c == '$' or c == '%' or c == '&' or
        c == '\'' or c == '*' or c == '+' or c == '-' or c == '.' or
        c == '^' or c == '_' or c == '`' or c == '|' or c == '~';
}

pub fn highlightHttp(
    allocator: std.mem.Allocator,
    bytes: []const u8,
    spans: *std.ArrayListUnmanaged(HighlightSpan),
) HighlightError!HttpResult {
    var result = HttpResult{
        .body_offset = bytes.len,
        .content_type = null,
        .is_response = false,
    };

    if (bytes.len == 0) return result;

    var pos: usize = 0;
    var is_first_line = true;

    while (pos < bytes.len) {
        // Detect end of current line
        var line_end = pos;
        var has_cr = false;
        var has_lf = false;
        var line_next = pos;

        while (line_end < bytes.len) : (line_end += 1) {
            if (bytes[line_end] == '\n') {
                has_lf = true;
                if (line_end > pos and bytes[line_end - 1] == '\r') {
                    has_cr = true;
                    line_next = line_end + 1;
                    line_end -= 1; // exclude \r
                } else {
                    line_next = line_end + 1;
                }
                break;
            }
        }

        if (!has_lf) {
            // Reached EOF without newline
            line_next = bytes.len;
        }

        const line_len = line_end - pos;

        // Check for empty line separating headers from body
        if (line_len == 0 and (has_lf or has_cr)) {
            // Found header delimiter
            result.body_offset = line_next;
            break;
        }

        // Bare LF makes the affected line invalid
        const has_bare_lf = has_lf and !has_cr;

        if (is_first_line) {
            is_first_line = false;
            const line = bytes[pos..line_end];

            if (has_bare_lf or line_len == 0) {
                try addSpan(spans, allocator, pos, line_end, .invalid);
                pos = line_next;
                continue;
            }

            if (std.mem.startsWith(u8, line, "HTTP/")) {
                // Response start line: e.g. "HTTP/1.1 200 OK"
                result.is_response = true;
                var it = std.mem.splitScalar(u8, line, ' ');
                const ver = it.next();
                const code_str = it.next();

                if (ver != null and code_str != null and code_str.?.len == 3 and
                    std.ascii.isDigit(code_str.?[0]) and
                    std.ascii.isDigit(code_str.?[1]) and
                    std.ascii.isDigit(code_str.?[2]))
                {
                    const ver_start = pos;
                    const ver_end = pos + ver.?.len;
                    try addSpan(spans, allocator, ver_start, ver_end, .version);

                    const code_start = ver_end + 1;
                    const code_end = code_start + 3;
                    const code_first = code_str.?[0];
                    const status_kind: HighlightKind = switch (code_first) {
                        '2' => .status_success,
                        '3' => .status_redirect,
                        '4' => .status_client_error,
                        '5' => .status_server_error,
                        else => .invalid,
                    };
                    try addSpan(spans, allocator, code_start, code_end, status_kind);
                    // Remaining reason phrase is plain (no span)
                } else {
                    try addSpan(spans, allocator, pos, line_end, .invalid);
                }
            } else {
                // Request start line: e.g. "GET /index.html HTTP/1.1"
                var it = std.mem.splitScalar(u8, line, ' ');
                const method = it.next();
                const target = it.next();
                const version = it.next();
                const extra = it.next();

                if (method != null and target != null and version != null and extra == null and
                    std.mem.startsWith(u8, version.?, "HTTP/"))
                {
                    const m_start = pos;
                    const m_end = pos + method.?.len;
                    try addSpan(spans, allocator, m_start, m_end, .method);

                    const t_start = m_end + 1;
                    const t_end = t_start + target.?.len;
                    try addSpan(spans, allocator, t_start, t_end, .target);

                    const v_start = t_end + 1;
                    const v_end = v_start + version.?.len;
                    try addSpan(spans, allocator, v_start, v_end, .version);
                } else {
                    try addSpan(spans, allocator, pos, line_end, .invalid);
                }
            }
        } else {
            // Header line
            if (has_bare_lf or line_len == 0) {
                try addSpan(spans, allocator, pos, line_end, .invalid);
                pos = line_next;
                continue;
            }

            const line = bytes[pos..line_end];

            // Folded headers starting with space or tab are invalid in HTTP/1.1
            if (line[0] == ' ' or line[0] == '\t') {
                try addSpan(spans, allocator, pos, line_end, .invalid);
                pos = line_next;
                continue;
            }

            if (std.mem.indexOfScalar(u8, line, ':')) |colon_rel| {
                const name = line[0..colon_rel];
                var name_valid = (name.len > 0);
                for (name) |c| {
                    if (!isTchar(c)) {
                        name_valid = false;
                        break;
                    }
                }

                const name_start = pos;
                const name_end = pos + colon_rel;
                if (name_valid) {
                    try addSpan(spans, allocator, name_start, name_end, .header_name);
                } else {
                    try addSpan(spans, allocator, name_start, name_end, .invalid);
                }

                // Colon punctuation
                try addSpan(spans, allocator, name_end, name_end + 1, .punctuation);

                // Header value
                var val_start_rel = colon_rel + 1;
                while (val_start_rel < line.len and (line[val_start_rel] == ' ' or line[val_start_rel] == '\t')) : (val_start_rel += 1) {}
                if (val_start_rel < line.len) {
                    const v_start = pos + val_start_rel;
                    const v_end = line_end;
                    try addSpan(spans, allocator, v_start, v_end, .header_value);

                    // Extract Content-Type
                    if (std.ascii.eqlIgnoreCase(name, "content-type") and result.content_type == null) {
                        result.content_type = std.mem.trim(u8, line[val_start_rel..], " \t\r\n");
                    }
                }
            } else {
                // Header line without colon is invalid
                try addSpan(spans, allocator, pos, line_end, .invalid);
            }
        }

        pos = line_next;
    }

    return result;
}
