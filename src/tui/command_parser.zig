const std = @import("std");
const action_mod = @import("action.zig");
pub const ActionId = action_mod.ActionId;
pub const ActionRequest = action_mod.ActionRequest;

pub const max_command_bytes: usize = 512;
pub const max_history_entries: usize = 100;
pub const max_suggestions: usize = 8;
pub const max_tokens: usize = 16;

pub const ParseDiagnostic = struct {
    offset: usize,
    message: []const u8,
};

pub const ParseResult = union(enum) {
    ok: ActionRequest,
    err: ParseDiagnostic,
};

pub fn isUnicodeWhitespace(cp: u21) bool {
    return switch (cp) {
        ' ', '\t', '\n', '\r', 0x0B, 0x0C, 0x00A0, 0x1680, 0x2000...0x200A, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000 => true,
        else => false,
    };
}

pub const LocatedArg = action_mod.LocatedArg;

pub const ParsedTokens = struct {
    sigil: u8,
    tokens: [max_tokens][]const u8,
    located_tokens: [max_tokens]LocatedArg,
    token_count: usize,
};

pub fn tokenize(input: []const u8, scratch: []u8) !ParsedTokens {
    if (!std.unicode.utf8ValidateSlice(input)) {
        var i: usize = 0;
        while (i < input.len) {
            const seq_len = std.unicode.utf8ByteSequenceLength(input[i]) catch {
                return error.InvalidUtf8;
            };
            if (i + seq_len > input.len or std.unicode.utf8Decode(input[i .. i + seq_len]) == error.InvalidUtf8) {
                return error.InvalidUtf8;
            }
            i += seq_len;
        }
        return error.InvalidUtf8;
    }

    var idx: usize = 0;
    while (idx < input.len) {
        const seq_len = std.unicode.utf8ByteSequenceLength(input[idx]) catch 1;
        const cp = std.unicode.utf8Decode(input[idx .. idx + seq_len]) catch break;
        if (!isUnicodeWhitespace(cp)) break;
        idx += seq_len;
    }

    if (idx >= input.len) {
        return error.EmptyCommand;
    }

    const sigil = input[idx];
    if (sigil != '/' and sigil != ':') {
        return error.InvalidSigil;
    }
    idx += 1;

    // Skip optional whitespace after sigil
    while (idx < input.len) {
        const seq_len = std.unicode.utf8ByteSequenceLength(input[idx]) catch 1;
        const cp = std.unicode.utf8Decode(input[idx .. idx + seq_len]) catch break;
        if (!isUnicodeWhitespace(cp)) break;
        idx += seq_len;
    }

    // Spec 402: /extract takes the rest of the line verbatim so regex
    // quotes and backslashes are not interpreted as command syntax.
    if (sigil == '/') {
        const cmd_start = idx;
        const prefix_len: usize = 7;
        if (cmd_start + prefix_len < input.len and
            std.ascii.eqlIgnoreCase(input[cmd_start .. cmd_start + prefix_len], "extract"))
        {
            const after = input[cmd_start + prefix_len];
            if (after == ' ' or after == '\t') {
                var rest_start = cmd_start + prefix_len;
                while (rest_start < input.len and (input[rest_start] == ' ' or input[rest_start] == '\t')) rest_start += 1;
                var rest_end = input.len;
                while (rest_end > rest_start and (input[rest_end - 1] == ' ' or input[rest_end - 1] == '\t')) rest_end -= 1;
                if (rest_start < rest_end) {
                    const pattern = input[rest_start..rest_end];
                    if (scratch.len < 7 + pattern.len) return error.ScratchOverflow;
                    @memcpy(scratch[0..7], "extract");
                    @memcpy(scratch[7 .. 7 + pattern.len], pattern);
                    var tokens: [max_tokens][]const u8 = undefined;
                    var located_tokens: [max_tokens]LocatedArg = undefined;
                    tokens[0] = scratch[0..7];
                    located_tokens[0] = .{ .bytes = scratch[0..7], .start_byte = @intCast(@min(cmd_start, std.math.maxInt(u16))) };
                    tokens[1] = scratch[7 .. 7 + pattern.len];
                    located_tokens[1] = .{ .bytes = tokens[1], .start_byte = @intCast(@min(rest_start, std.math.maxInt(u16))) };
                    return ParsedTokens{
                        .sigil = sigil,
                        .tokens = tokens,
                        .located_tokens = located_tokens,
                        .token_count = 2,
                    };
                }
            }
        }
    }

    var tokens: [max_tokens][]const u8 = undefined;
    var located_tokens: [max_tokens]LocatedArg = undefined;
    var token_count: usize = 0;
    var scratch_idx: usize = 0;

    while (idx < input.len) {
        // Skip whitespace between tokens
        const seq_len = std.unicode.utf8ByteSequenceLength(input[idx]) catch 1;
        const cp = std.unicode.utf8Decode(input[idx .. idx + seq_len]) catch break;
        if (isUnicodeWhitespace(cp)) {
            idx += seq_len;
            continue;
        }

        if (token_count >= max_tokens) {
            return error.TooManyTokens;
        }

        const token_start_byte: u16 = @intCast(@min(idx, std.math.maxInt(u16)));
        const token_scratch_start = scratch_idx;

        // Parse token (may be composed of adjacent unquoted, single-quoted, double-quoted parts)
        var in_token = true;
        while (idx < input.len and in_token) {
            const b = input[idx];
            if (b == '\'') {
                // Single-quoted fragment
                idx += 1;
                var found_close = false;
                while (idx < input.len) {
                    if (input[idx] == '\'') {
                        found_close = true;
                        idx += 1;
                        break;
                    }
                    if (scratch_idx >= scratch.len) return error.ScratchOverflow;
                    scratch[scratch_idx] = input[idx];
                    scratch_idx += 1;
                    idx += 1;
                }
                if (!found_close) {
                    return error.UnmatchedQuote;
                }
            } else if (b == '"') {
                // Double-quoted fragment
                idx += 1;
                var found_close = false;
                while (idx < input.len) {
                    if (input[idx] == '"') {
                        found_close = true;
                        idx += 1;
                        break;
                    }
                    if (input[idx] == '\\') {
                        idx += 1;
                        if (idx >= input.len) return error.UnterminatedEscape;
                        const esc = input[idx];
                        idx += 1;
                        const char_to_put: u8 = switch (esc) {
                            '\\' => '\\',
                            '"' => '"',
                            'n' => '\n',
                            'r' => '\r',
                            't' => '\t',
                            else => return error.InvalidEscape,
                        };
                        if (scratch_idx >= scratch.len) return error.ScratchOverflow;
                        scratch[scratch_idx] = char_to_put;
                        scratch_idx += 1;
                    } else {
                        if (scratch_idx >= scratch.len) return error.ScratchOverflow;
                        scratch[scratch_idx] = input[idx];
                        scratch_idx += 1;
                        idx += 1;
                    }
                }
                if (!found_close) {
                    return error.UnmatchedQuote;
                }
            } else if (b == '\\') {
                // Backslash in unquoted text
                idx += 1;
                if (idx >= input.len) {
                    return error.TrailingBackslash;
                }
                const esc_len = std.unicode.utf8ByteSequenceLength(input[idx]) catch 1;
                if (idx + esc_len > input.len) return error.InvalidUtf8;
                if (scratch_idx + esc_len > scratch.len) return error.ScratchOverflow;
                @memcpy(scratch[scratch_idx .. scratch_idx + esc_len], input[idx .. idx + esc_len]);
                scratch_idx += esc_len;
                idx += esc_len;
            } else {
                const s_len = std.unicode.utf8ByteSequenceLength(b) catch 1;
                const char_cp = std.unicode.utf8Decode(input[idx .. idx + s_len]) catch return error.InvalidUtf8;
                if (isUnicodeWhitespace(char_cp)) {
                    in_token = false;
                } else {
                    if (scratch_idx + s_len > scratch.len) return error.ScratchOverflow;
                    @memcpy(scratch[scratch_idx .. scratch_idx + s_len], input[idx .. idx + s_len]);
                    scratch_idx += s_len;
                    idx += s_len;
                }
            }
        }

        const token_bytes = scratch[token_scratch_start..scratch_idx];
        tokens[token_count] = token_bytes;
        located_tokens[token_count] = .{
            .bytes = token_bytes,
            .start_byte = token_start_byte,
        };
        token_count += 1;
    }

    return ParsedTokens{
        .sigil = sigil,
        .tokens = tokens,
        .located_tokens = located_tokens,
        .token_count = token_count,
    };
}
