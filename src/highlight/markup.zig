const std = @import("std");
const mod = @import("mod.zig");
const HighlightKind = mod.HighlightKind;
const HighlightSpan = mod.HighlightSpan;
const HighlightError = mod.HighlightError;
const MAX_SPANS = mod.MAX_SPANS;

pub const MarkupState = enum {
    text,
    tag_open,
    tag_name,
    inside_tag,
    attr_name,
    before_attr_value,
    quoted_attr_value,
    unquoted_attr_value,
    comment,
    cdata,
    processing_instruction,
    declaration,
};

pub const MarkupLexState = struct {
    state: MarkupState = .text,
    quote_char: u8 = 0,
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

pub fn isNameStart(c: u8) bool {
    return std.ascii.isAlphabetic(c) or c == '_' or c == ':';
}

pub fn isNameChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '-' or c == '.' or c == ':';
}

fn checkEntity(bytes: []const u8, start: usize) ?usize {
    if (start >= bytes.len or bytes[start] != '&') return null;
    var j = start + 1;
    if (j >= bytes.len) return null;

    if (bytes[j] == '#') {
        j += 1;
        if (j >= bytes.len) return null;
        if (bytes[j] == 'x' or bytes[j] == 'X') {
            j += 1;
            const hex_start = j;
            while (j < bytes.len and (j - hex_start) < 8 and std.ascii.isHex(bytes[j])) : (j += 1) {}
            if (j > hex_start and j < bytes.len and bytes[j] == ';') {
                return j + 1;
            }
            return null;
        } else {
            const dec_start = j;
            while (j < bytes.len and (j - dec_start) < 10 and std.ascii.isDigit(bytes[j])) : (j += 1) {}
            if (j > dec_start and j < bytes.len and bytes[j] == ';') {
                return j + 1;
            }
            return null;
        }
    } else {
        const name_start = j;
        while (j < bytes.len and (j - name_start) < 32 and (std.ascii.isAlphanumeric(bytes[j]) or bytes[j] == '_')) : (j += 1) {}
        if (j > name_start and j < bytes.len and bytes[j] == ';') {
            return j + 1;
        }
        return null;
    }
}

pub fn highlightMarkup(
    allocator: std.mem.Allocator,
    bytes: []const u8,
    base_offset: usize,
    state: *MarkupLexState,
    spans: *std.ArrayListUnmanaged(HighlightSpan),
    is_xml: bool,
) HighlightError!void {
    _ = is_xml;
    var i: usize = 0;

    while (i < bytes.len) {
        switch (state.state) {
            .comment => {
                const comment_start = i;
                if (std.mem.indexOf(u8, bytes[i..], "-->")) |rel| {
                    const comment_end = i + rel + 3;
                    try addSpan(spans, allocator, base_offset + comment_start, base_offset + comment_end, .comment);
                    i = comment_end;
                    state.state = .text;
                } else {
                    try addSpan(spans, allocator, base_offset + comment_start, base_offset + bytes.len, .comment);
                    i = bytes.len;
                }
            },
            .cdata => {
                const cdata_start = i;
                if (std.mem.indexOf(u8, bytes[i..], "]]>")) |rel| {
                    const cdata_end = i + rel + 3;
                    try addSpan(spans, allocator, base_offset + cdata_start, base_offset + cdata_end, .string);
                    i = cdata_end;
                    state.state = .text;
                } else {
                    try addSpan(spans, allocator, base_offset + cdata_start, base_offset + bytes.len, .string);
                    i = bytes.len;
                }
            },
            .processing_instruction => {
                const pi_start = i;
                if (std.mem.indexOf(u8, bytes[i..], "?>")) |rel| {
                    const pi_end = i + rel + 2;
                    try addSpan(spans, allocator, base_offset + pi_start, base_offset + pi_end, .keyword);
                    i = pi_end;
                    state.state = .text;
                } else {
                    try addSpan(spans, allocator, base_offset + pi_start, base_offset + bytes.len, .keyword);
                    i = bytes.len;
                }
            },
            .declaration => {
                const decl_start = i;
                if (std.mem.indexOfScalar(u8, bytes[i..], '>')) |rel| {
                    const decl_end = i + rel + 1;
                    try addSpan(spans, allocator, base_offset + decl_start, base_offset + decl_end, .keyword);
                    i = decl_end;
                    state.state = .text;
                } else {
                    try addSpan(spans, allocator, base_offset + decl_start, base_offset + bytes.len, .keyword);
                    i = bytes.len;
                }
            },
            .quoted_attr_value => {
                const val_start = i;
                const quote = state.quote_char;
                if (std.mem.indexOfScalar(u8, bytes[i..], quote)) |rel| {
                    const val_end = i + rel + 1;
                    try addSpan(spans, allocator, base_offset + val_start, base_offset + val_end, .string);
                    i = val_end;
                    state.state = .inside_tag;
                    state.quote_char = 0;
                } else {
                    try addSpan(spans, allocator, base_offset + val_start, base_offset + bytes.len, .string);
                    i = bytes.len;
                }
            },
            .unquoted_attr_value => {
                const val_start = i;
                while (i < bytes.len and
                    bytes[i] != ' ' and bytes[i] != '\t' and bytes[i] != '\r' and bytes[i] != '\n' and
                    bytes[i] != '>' and bytes[i] != '/') : (i += 1)
                {}
                try addSpan(spans, allocator, base_offset + val_start, base_offset + i, .string);
                state.state = .inside_tag;
            },
            .before_attr_value => {
                while (i < bytes.len and (bytes[i] == ' ' or bytes[i] == '\t' or bytes[i] == '\r' or bytes[i] == '\n')) : (i += 1) {}
                if (i >= bytes.len) break;

                const b = bytes[i];
                if (b == '"' or b == '\'') {
                    state.quote_char = b;
                    state.state = .quoted_attr_value;
                    const val_start = i;
                    i += 1;
                    if (std.mem.indexOfScalar(u8, bytes[i..], b)) |rel| {
                        const val_end = i + rel + 1;
                        try addSpan(spans, allocator, base_offset + val_start, base_offset + val_end, .string);
                        i = val_end;
                        state.state = .inside_tag;
                        state.quote_char = 0;
                    } else {
                        try addSpan(spans, allocator, base_offset + val_start, base_offset + bytes.len, .string);
                        i = bytes.len;
                    }
                } else if (b == '>' or b == '/') {
                    state.state = .inside_tag;
                } else {
                    state.state = .unquoted_attr_value;
                    const val_start = i;
                    while (i < bytes.len and
                        bytes[i] != ' ' and bytes[i] != '\t' and bytes[i] != '\r' and bytes[i] != '\n' and
                        bytes[i] != '>' and bytes[i] != '/') : (i += 1)
                    {}
                    try addSpan(spans, allocator, base_offset + val_start, base_offset + i, .string);
                    state.state = .inside_tag;
                }
            },
            .attr_name => {
                const name_start = i;
                while (i < bytes.len and isNameChar(bytes[i])) : (i += 1) {}
                if (i > name_start) {
                    try addSpan(spans, allocator, base_offset + name_start, base_offset + i, .attribute);
                }
                state.state = .inside_tag;
            },
            .tag_open => {
                if (i < bytes.len and isNameStart(bytes[i])) {
                    const tag_start = i;
                    while (i < bytes.len and isNameChar(bytes[i])) : (i += 1) {}
                    try addSpan(spans, allocator, base_offset + tag_start, base_offset + i, .tag);
                }
                state.state = .inside_tag;
            },
            .tag_name => {
                const tag_start = i;
                while (i < bytes.len and isNameChar(bytes[i])) : (i += 1) {}
                if (i > tag_start) {
                    try addSpan(spans, allocator, base_offset + tag_start, base_offset + i, .tag);
                }
                state.state = .inside_tag;
            },
            .inside_tag => {
                const b = bytes[i];
                if (b == ' ' or b == '\t' or b == '\r' or b == '\n') {
                    i += 1;
                    continue;
                }
                if (b == '>') {
                    try addSpan(spans, allocator, base_offset + i, base_offset + i + 1, .punctuation);
                    i += 1;
                    state.state = .text;
                    continue;
                }
                if (std.mem.startsWith(u8, bytes[i..], "/>")) {
                    try addSpan(spans, allocator, base_offset + i, base_offset + i + 2, .punctuation);
                    i += 2;
                    state.state = .text;
                    continue;
                }
                if (b == '=') {
                    try addSpan(spans, allocator, base_offset + i, base_offset + i + 1, .punctuation);
                    i += 1;
                    state.state = .before_attr_value;
                    continue;
                }
                if (isNameStart(b)) {
                    const name_start = i;
                    while (i < bytes.len and isNameChar(bytes[i])) : (i += 1) {}
                    try addSpan(spans, allocator, base_offset + name_start, base_offset + i, .attribute);
                    continue;
                }
                if (b == '/') {
                    try addSpan(spans, allocator, base_offset + i, base_offset + i + 1, .punctuation);
                    i += 1;
                    continue;
                }

                // Any unexpected character inside tag
                try addSpan(spans, allocator, base_offset + i, base_offset + i + 1, .invalid);
                i += 1;
            },
            .text => {
                const b = bytes[i];
                if (b == '<') {
                    if (std.mem.startsWith(u8, bytes[i..], "<!--")) {
                        state.state = .comment;
                        const comment_start = i;
                        if (std.mem.indexOf(u8, bytes[i + 4 ..], "-->")) |rel| {
                            const comment_end = i + 4 + rel + 3;
                            try addSpan(spans, allocator, base_offset + comment_start, base_offset + comment_end, .comment);
                            i = comment_end;
                            state.state = .text;
                        } else {
                            try addSpan(spans, allocator, base_offset + comment_start, base_offset + bytes.len, .comment);
                            i = bytes.len;
                        }
                        continue;
                    }

                    if (std.mem.startsWith(u8, bytes[i..], "<![CDATA[")) {
                        state.state = .cdata;
                        const cdata_start = i;
                        if (std.mem.indexOf(u8, bytes[i + 9 ..], "]]>")) |rel| {
                            const cdata_end = i + 9 + rel + 3;
                            try addSpan(spans, allocator, base_offset + cdata_start, base_offset + cdata_end, .string);
                            i = cdata_end;
                            state.state = .text;
                        } else {
                            try addSpan(spans, allocator, base_offset + cdata_start, base_offset + bytes.len, .string);
                            i = bytes.len;
                        }
                        continue;
                    }

                    if (std.mem.startsWith(u8, bytes[i..], "<!")) {
                        state.state = .declaration;
                        const decl_start = i;
                        if (std.mem.indexOfScalar(u8, bytes[i + 2 ..], '>')) |rel| {
                            const decl_end = i + 2 + rel + 1;
                            try addSpan(spans, allocator, base_offset + decl_start, base_offset + decl_end, .keyword);
                            i = decl_end;
                            state.state = .text;
                        } else {
                            try addSpan(spans, allocator, base_offset + decl_start, base_offset + bytes.len, .keyword);
                            i = bytes.len;
                        }
                        continue;
                    }

                    if (std.mem.startsWith(u8, bytes[i..], "<?")) {
                        state.state = .processing_instruction;
                        const pi_start = i;
                        if (std.mem.indexOf(u8, bytes[i + 2 ..], "?>")) |rel| {
                            const pi_end = i + 2 + rel + 2;
                            try addSpan(spans, allocator, base_offset + pi_start, base_offset + pi_end, .keyword);
                            i = pi_end;
                            state.state = .text;
                        } else {
                            try addSpan(spans, allocator, base_offset + pi_start, base_offset + bytes.len, .keyword);
                            i = bytes.len;
                        }
                        continue;
                    }

                    if (std.mem.startsWith(u8, bytes[i..], "</")) {
                        const tag_start = i;
                        i += 2;
                        while (i < bytes.len and isNameChar(bytes[i])) : (i += 1) {}
                        if (i > tag_start + 2) {
                            try addSpan(spans, allocator, base_offset + tag_start, base_offset + i, .tag);
                            state.state = .inside_tag;
                        } else {
                            // Lone </ without name
                            try addSpan(spans, allocator, base_offset + tag_start, base_offset + i, .invalid);
                            state.state = .inside_tag;
                        }
                        continue;
                    }

                    if (i + 1 < bytes.len and isNameStart(bytes[i + 1])) {
                        const tag_start = i;
                        i += 1;
                        while (i < bytes.len and isNameChar(bytes[i])) : (i += 1) {}
                        try addSpan(spans, allocator, base_offset + tag_start, base_offset + i, .tag);
                        state.state = .inside_tag;
                        continue;
                    }

                    // Stray '<'
                    try addSpan(spans, allocator, base_offset + i, base_offset + i + 1, .punctuation);
                    i += 1;
                    continue;
                }

                if (b == '&') {
                    if (checkEntity(bytes, i)) |entity_end| {
                        try addSpan(spans, allocator, base_offset + i, base_offset + entity_end, .entity);
                        i = entity_end;
                        continue;
                    }
                }

                // Normal text byte
                i += 1;
            },
        }
    }
}
