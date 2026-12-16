const std = @import("std");
const mod = @import("mod.zig");
const HighlightKind = mod.HighlightKind;
const HighlightSpan = mod.HighlightSpan;
const HighlightError = mod.HighlightError;
const MAX_SPANS = mod.MAX_SPANS;

pub const JsonLexState = struct {
    in_string: bool = false,
    in_string_is_key: bool = false,
    escape_state: enum { none, backslash, u1, u2, u3, u4 } = .none,
    unicode_hex: u16 = 0,
    pending_high_surrogate: ?u16 = null,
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

fn isJsonDelimiter(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\r' or c == '\n' or
        c == ',' or c == ']' or c == '}' or c == ':' or c == '{' or c == '[';
}

fn isHexDigit(c: u8) bool {
    return (c >= '0' and c <= '9') or (c >= 'a' and c <= 'f') or (c >= 'A' and c <= 'F');
}

fn hexVal(c: u8) u16 {
    if (c >= '0' and c <= '9') return c - '0';
    if (c >= 'a' and c <= 'f') return c - 'a' + 10;
    if (c >= 'A' and c <= 'F') return c - 'A' + 10;
    return 0;
}

pub fn highlightJson(
    allocator: std.mem.Allocator,
    bytes: []const u8,
    base_offset: usize,
    state: *JsonLexState,
    spans: *std.ArrayListUnmanaged(HighlightSpan),
) HighlightError!void {
    var i: usize = 0;

    // Handle continuing string state across line/chunk
    if (state.in_string) {
        const str_start = i;
        var has_invalid = false;

        while (i < bytes.len) {
            const b = bytes[i];
            if (state.escape_state == .none) {
                if (b == '\\') {
                    state.escape_state = .backslash;
                    i += 1;
                } else if (b == '"') {
                    // Check high surrogate was resolved
                    if (state.pending_high_surrogate != null) {
                        has_invalid = true;
                        state.pending_high_surrogate = null;
                    }
                    i += 1;
                    state.in_string = false;
                    break;
                } else if (b < 0x20) {
                    // Unescaped control character in string
                    has_invalid = true;
                    i += 1;
                } else {
                    if (state.pending_high_surrogate != null) {
                        has_invalid = true;
                        state.pending_high_surrogate = null;
                    }
                    i += 1;
                }
            } else if (state.escape_state == .backslash) {
                switch (b) {
                    '"', '\\', '/', 'b', 'f', 'n', 'r', 't' => {
                        if (state.pending_high_surrogate != null) {
                            has_invalid = true;
                            state.pending_high_surrogate = null;
                        }
                        state.escape_state = .none;
                        i += 1;
                    },
                    'u' => {
                        state.escape_state = .u1;
                        state.unicode_hex = 0;
                        i += 1;
                    },
                    else => {
                        has_invalid = true;
                        state.escape_state = .none;
                        i += 1;
                    },
                }
            } else {
                // Unicode hex digits
                if (isHexDigit(b)) {
                    state.unicode_hex = (state.unicode_hex << 4) | hexVal(b);
                    switch (state.escape_state) {
                        .u1 => state.escape_state = .u2,
                        .u2 => state.escape_state = .u3,
                        .u3 => state.escape_state = .u4,
                        .u4 => {
                            const code = state.unicode_hex;
                            if (code >= 0xD800 and code <= 0xDBFF) {
                                // High surrogate
                                if (state.pending_high_surrogate != null) {
                                    has_invalid = true; // Two high surrogates in a row
                                }
                                state.pending_high_surrogate = code;
                            } else if (code >= 0xDC00 and code <= 0xDFFF) {
                                // Low surrogate
                                if (state.pending_high_surrogate == null) {
                                    has_invalid = true; // Isolated low surrogate
                                } else {
                                    state.pending_high_surrogate = null; // Valid pair
                                }
                            } else {
                                if (state.pending_high_surrogate != null) {
                                    has_invalid = true; // High surrogate not followed by low surrogate
                                    state.pending_high_surrogate = null;
                                }
                            }
                            state.escape_state = .none;
                        },
                        else => state.escape_state = .none,
                    }
                    i += 1;
                } else {
                    has_invalid = true;
                    state.escape_state = .none;
                    i += 1;
                }
            }
        }

        const kind: HighlightKind = if (has_invalid)
            .invalid
        else if (state.in_string_is_key)
            .key
        else
            .string;

        try addSpan(spans, allocator, base_offset + str_start, base_offset + i, kind);
    }

    while (i < bytes.len) {
        const b = bytes[i];

        // Whitespace
        if (b == ' ' or b == '\t' or b == '\r' or b == '\n') {
            i += 1;
            continue;
        }

        // Punctuation
        if (b == '{' or b == '}' or b == '[' or b == ']' or b == ':' or b == ',') {
            try addSpan(spans, allocator, base_offset + i, base_offset + i + 1, .punctuation);
            i += 1;
            continue;
        }

        // String
        if (b == '"') {
            const str_start = i;
            i += 1;
            state.in_string = true;
            state.escape_state = .none;
            state.pending_high_surrogate = null;
            var has_invalid = false;

            while (i < bytes.len) {
                const c = bytes[i];
                if (state.escape_state == .none) {
                    if (c == '\\') {
                        state.escape_state = .backslash;
                        i += 1;
                    } else if (c == '"') {
                        if (state.pending_high_surrogate != null) {
                            has_invalid = true;
                            state.pending_high_surrogate = null;
                        }
                        i += 1;
                        state.in_string = false;
                        break;
                    } else if (c < 0x20) {
                        has_invalid = true;
                        i += 1;
                    } else {
                        if (state.pending_high_surrogate != null) {
                            has_invalid = true;
                            state.pending_high_surrogate = null;
                        }
                        i += 1;
                    }
                } else if (state.escape_state == .backslash) {
                    switch (c) {
                        '"', '\\', '/', 'b', 'f', 'n', 'r', 't' => {
                            if (state.pending_high_surrogate != null) {
                                has_invalid = true;
                                state.pending_high_surrogate = null;
                            }
                            state.escape_state = .none;
                            i += 1;
                        },
                        'u' => {
                            state.escape_state = .u1;
                            state.unicode_hex = 0;
                            i += 1;
                        },
                        else => {
                            has_invalid = true;
                            state.escape_state = .none;
                            i += 1;
                        },
                    }
                } else {
                    if (isHexDigit(c)) {
                        state.unicode_hex = (state.unicode_hex << 4) | hexVal(c);
                        switch (state.escape_state) {
                            .u1 => state.escape_state = .u2,
                            .u2 => state.escape_state = .u3,
                            .u3 => state.escape_state = .u4,
                            .u4 => {
                                const code = state.unicode_hex;
                                if (code >= 0xD800 and code <= 0xDBFF) {
                                    if (state.pending_high_surrogate != null) has_invalid = true;
                                    state.pending_high_surrogate = code;
                                } else if (code >= 0xDC00 and code <= 0xDFFF) {
                                    if (state.pending_high_surrogate == null) {
                                        has_invalid = true;
                                    } else {
                                        state.pending_high_surrogate = null;
                                    }
                                } else {
                                    if (state.pending_high_surrogate != null) {
                                        has_invalid = true;
                                        state.pending_high_surrogate = null;
                                    }
                                }
                                state.escape_state = .none;
                            },
                            else => state.escape_state = .none,
                        }
                        i += 1;
                    } else {
                        has_invalid = true;
                        state.escape_state = .none;
                        i += 1;
                    }
                }
            }

            // Check if string is followed after whitespace by ':' -> key!
            var is_key = false;
            if (!state.in_string) {
                var peek = i;
                while (peek < bytes.len and (bytes[peek] == ' ' or bytes[peek] == '\t' or bytes[peek] == '\r' or bytes[peek] == '\n')) : (peek += 1) {}
                if (peek < bytes.len and bytes[peek] == ':') {
                    is_key = true;
                }
            }
            state.in_string_is_key = is_key;

            const kind: HighlightKind = if (has_invalid)
                .invalid
            else if (is_key)
                .key
            else
                .string;

            try addSpan(spans, allocator, base_offset + str_start, base_offset + i, kind);
            continue;
        }

        // Keywords: true, false, null
        if (std.mem.startsWith(u8, bytes[i..], "true")) {
            const end = i + 4;
            if (end == bytes.len or isJsonDelimiter(bytes[end])) {
                try addSpan(spans, allocator, base_offset + i, base_offset + end, .keyword);
                i = end;
                continue;
            }
        }
        if (std.mem.startsWith(u8, bytes[i..], "false")) {
            const end = i + 5;
            if (end == bytes.len or isJsonDelimiter(bytes[end])) {
                try addSpan(spans, allocator, base_offset + i, base_offset + end, .keyword);
                i = end;
                continue;
            }
        }
        if (std.mem.startsWith(u8, bytes[i..], "null")) {
            const end = i + 4;
            if (end == bytes.len or isJsonDelimiter(bytes[end])) {
                try addSpan(spans, allocator, base_offset + i, base_offset + end, .keyword);
                i = end;
                continue;
            }
        }

        // Number: -?(0|[1-9][0-9]*)(\.[0-9]+)?([eE][+-]?[0-9]+)?
        if (b == '-' or std.ascii.isDigit(b)) {
            const num_start = i;
            var valid = true;

            if (bytes[i] == '-') {
                i += 1;
                if (i >= bytes.len or !std.ascii.isDigit(bytes[i])) {
                    valid = false;
                }
            }

            if (i < bytes.len and valid) {
                if (bytes[i] == '0') {
                    i += 1;
                    if (i < bytes.len and std.ascii.isDigit(bytes[i])) {
                        valid = false; // Leading zero not allowed
                    }
                } else if (bytes[i] >= '1' and bytes[i] <= '9') {
                    while (i < bytes.len and std.ascii.isDigit(bytes[i])) : (i += 1) {}
                }
            }

            // Fraction
            if (i < bytes.len and bytes[i] == '.' and valid) {
                i += 1;
                if (i >= bytes.len or !std.ascii.isDigit(bytes[i])) {
                    valid = false;
                } else {
                    while (i < bytes.len and std.ascii.isDigit(bytes[i])) : (i += 1) {}
                }
            }

            // Exponent
            if (i < bytes.len and (bytes[i] == 'e' or bytes[i] == 'E') and valid) {
                i += 1;
                if (i < bytes.len and (bytes[i] == '+' or bytes[i] == '-')) {
                    i += 1;
                }
                if (i >= bytes.len or !std.ascii.isDigit(bytes[i])) {
                    valid = false;
                } else {
                    while (i < bytes.len and std.ascii.isDigit(bytes[i])) : (i += 1) {}
                }
            }

            // If token does not end at delimiter, scan to next delimiter as invalid
            if (i < bytes.len and !isJsonDelimiter(bytes[i])) {
                valid = false;
                while (i < bytes.len and !isJsonDelimiter(bytes[i])) : (i += 1) {}
            }

            const kind: HighlightKind = if (valid) .number else .invalid;
            try addSpan(spans, allocator, base_offset + num_start, base_offset + i, kind);
            continue;
        }

        // Unknown character -> invalid through next delimiter
        const inv_start = i;
        while (i < bytes.len and !isJsonDelimiter(bytes[i])) : (i += 1) {}
        try addSpan(spans, allocator, base_offset + inv_start, base_offset + i, .invalid);
    }
}
