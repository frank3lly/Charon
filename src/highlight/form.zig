const std = @import("std");
const mod = @import("mod.zig");
const HighlightKind = mod.HighlightKind;
const HighlightSpan = mod.HighlightSpan;
const HighlightError = mod.HighlightError;
const MAX_SPANS = mod.MAX_SPANS;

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

fn isHex(c: u8) bool {
    return std.ascii.isHex(c);
}

fn highlightPart(
    allocator: std.mem.Allocator,
    bytes: []const u8,
    start_pos: usize,
    end_pos: usize,
    base_offset: usize,
    default_kind: HighlightKind,
    spans: *std.ArrayListUnmanaged(HighlightSpan),
) HighlightError!void {
    var p = start_pos;
    while (p < end_pos) {
        if (bytes[p] == '%') {
            if (p + 2 < end_pos and isHex(bytes[p + 1]) and isHex(bytes[p + 2])) {
                try addSpan(spans, allocator, base_offset + p, base_offset + p + 3, .number);
                p += 3;
            } else {
                var inv_end = p + 1;
                if (p + 2 < end_pos and (isHex(bytes[p + 1]) or isHex(bytes[p + 2]))) {
                    inv_end = p + 3;
                } else if (p + 1 < end_pos and bytes[p + 1] != '&' and bytes[p + 1] != '=') {
                    inv_end = p + 2;
                }
                try addSpan(spans, allocator, base_offset + p, base_offset + inv_end, .invalid);
                p = inv_end;
            }
        } else if (bytes[p] == '+') {
            try addSpan(spans, allocator, base_offset + p, base_offset + p + 1, .keyword);
            p += 1;
        } else {
            const text_start = p;
            while (p < end_pos and bytes[p] != '%' and bytes[p] != '+') : (p += 1) {}
            try addSpan(spans, allocator, base_offset + text_start, base_offset + p, default_kind);
        }
    }
}

pub fn highlightForm(
    allocator: std.mem.Allocator,
    bytes: []const u8,
    base_offset: usize,
    spans: *std.ArrayListUnmanaged(HighlightSpan),
) HighlightError!void {
    var i: usize = 0;

    while (i < bytes.len) {
        if (bytes[i] == '&') {
            try addSpan(spans, allocator, base_offset + i, base_offset + i + 1, .punctuation);
            i += 1;
            continue;
        }

        const field_end = if (std.mem.indexOfScalar(u8, bytes[i..], '&')) |rel| i + rel else bytes.len;

        if (std.mem.indexOfScalar(u8, bytes[i..field_end], '=')) |eq_rel| {
            const eq_pos = i + eq_rel;
            // Key part
            try highlightPart(allocator, bytes, i, eq_pos, base_offset, .key, spans);
            // Equal sign punctuation
            try addSpan(spans, allocator, base_offset + eq_pos, base_offset + eq_pos + 1, .punctuation);
            // Value part
            try highlightPart(allocator, bytes, eq_pos + 1, field_end, base_offset, .string, spans);
        } else {
            // Key only
            try highlightPart(allocator, bytes, i, field_end, base_offset, .key, spans);
        }

        i = field_end;
    }
}
