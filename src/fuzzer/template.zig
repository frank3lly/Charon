const std = @import("std");
const position_mod = @import("position.zig");
pub const Position = position_mod.Position;
pub const MARKER_BYTES = position_mod.MARKER_BYTES;
pub const MARKER_PAIR_BYTES = position_mod.MARKER_PAIR_BYTES;
pub const MAX_POSITIONS = position_mod.MAX_POSITIONS;

pub const TemplateError = error{
    InvalidUtf8,
    InvalidHttp,
    UnclosedMarker,
    MarkerForbiddenHere,
    TooManyPositions,
    NoPositions,
    StaleRevision,
    InvalidReplacementOrder,
    InvalidPositionIndex,
    PayloadContainsNul,
    GeneratedRequestTooLarge,
    SizeOverflow,
} || std.mem.Allocator.Error;

pub const TemplateDiagnostic = struct {
    byte_offset: usize,
    message: []const u8,
};

pub const MSG_UNCLOSED_MARKER = "Unclosed payload marker";
pub const MSG_FORBIDDEN_ZONE = "Payload marker not allowed here";
pub const MSG_TOO_MANY_POSITIONS = "Too many payload positions";
pub const MSG_NO_POSITIONS = "No payload positions defined";

pub const CompiledTemplate = struct {
    allocator: std.mem.Allocator,
    marked_revision: u64,
    base_request: []u8,
    positions: []Position,

    pub fn deinit(self: *CompiledTemplate) void {
        self.allocator.free(self.base_request);
        self.allocator.free(self.positions);
        self.base_request = &.{};
        self.positions = &.{};
    }
};

pub const HttpZone = enum {
    method,
    target,
    version,
    header_name,
    header_value,
    body,
    delimiter,
};

pub fn getZoneAtOffset(raw: []const u8, offset: usize) ?HttpZone {
    if (offset >= raw.len) return null;

    // 1. Find request line end
    const req_line_end = if (std.mem.indexOf(u8, raw, "\r\n")) |idx|
        idx
    else if (std.mem.indexOfScalar(u8, raw, '\n')) |idx|
        idx
    else
        raw.len;

    if (offset < req_line_end) {
        // In the request line
        const req_line = raw[0..req_line_end];
        const first_space = std.mem.indexOfScalar(u8, req_line, ' ') orelse return .method;
        const last_space = std.mem.lastIndexOfScalar(u8, req_line, ' ') orelse first_space;

        if (offset < first_space) {
            return .method;
        } else if (offset == first_space or offset == last_space) {
            return .delimiter;
        } else if (offset > first_space and offset < last_space) {
            return .target;
        } else if (offset > last_space) {
            return .version;
        }
    }

    // Check request line CRLF
    const crlf_len: usize = if (req_line_end + 1 < raw.len and raw[req_line_end] == '\r' and raw[req_line_end + 1] == '\n') 2 else 1;
    if (offset < req_line_end + crlf_len) {
        return .delimiter;
    }

    // 2. Find header boundary (\r\n\r\n or \n\n)
    const header_end = if (std.mem.indexOf(u8, raw, "\r\n\r\n")) |idx|
        idx + 4
    else if (std.mem.indexOf(u8, raw, "\n\n")) |idx|
        idx + 2
    else
        raw.len;

    if (offset >= header_end) {
        return .body;
    }

    // 3. In headers: iterate line by line
    var line_start = req_line_end + crlf_len;
    while (line_start < header_end) {
        const line_end = if (std.mem.indexOf(u8, raw[line_start..header_end], "\r\n")) |rel|
            line_start + rel
        else if (std.mem.indexOfScalar(u8, raw[line_start..header_end], '\n')) |rel|
            line_start + rel
        else
            header_end;

        const cur_crlf: usize = if (line_end + 1 < raw.len and raw[line_end] == '\r' and raw[line_end + 1] == '\n') 2 else 1;

        if (offset >= line_start and offset < line_end) {
            const line = raw[line_start..line_end];
            if (std.mem.indexOfScalar(u8, line, ':')) |colon_rel| {
                const colon_idx = line_start + colon_rel;
                if (offset < colon_idx) {
                    return .header_name;
                } else if (offset == colon_idx) {
                    return .delimiter;
                } else {
                    return .header_value;
                }
            } else {
                return .header_name;
            }
        } else if (offset >= line_end and offset < line_end + cur_crlf) {
            return .delimiter;
        }

        line_start = line_end + cur_crlf;
    }

    return .body;
}

pub fn isMarkerAllowedAt(raw: []const u8, offset: usize) bool {
    const zone = getZoneAtOffset(raw, offset) orelse return false;
    return switch (zone) {
        .target, .header_value, .body => true,
        .method, .version, .header_name, .delimiter => false,
    };
}

pub fn compile(
    allocator: std.mem.Allocator,
    marked_raw: []const u8,
    marked_revision: u64,
    require_positions: bool,
    diagnostic: ?*?TemplateDiagnostic,
) TemplateError!CompiledTemplate {
    if (diagnostic) |diag| diag.* = null;

    if (marked_raw.len == 0) {
        if (diagnostic) |diag| diag.* = .{ .byte_offset = 0, .message = MSG_NO_POSITIONS };
        return error.InvalidHttp;
    }
    if (marked_raw.len > 1024 * 1024) {
        return error.GeneratedRequestTooLarge;
    }

    // Stage-200 editor eligibility: valid UTF-8
    if (!std.unicode.utf8ValidateSlice(marked_raw)) {
        return error.InvalidUtf8;
    }

    // Basic HTTP request line check
    const first_nl = std.mem.indexOfAny(u8, marked_raw, "\r\n") orelse {
        if (diagnostic) |diag| diag.* = .{ .byte_offset = 0, .message = "Malformed request line" };
        return error.InvalidHttp;
    };
    const req_line = marked_raw[0..first_nl];
    const space1 = std.mem.indexOfScalar(u8, req_line, ' ') orelse return error.InvalidHttp;
    const space2 = std.mem.lastIndexOfScalar(u8, req_line, ' ') orelse return error.InvalidHttp;
    if (space1 == space2) {
        return error.InvalidHttp;
    }

    // -------------------------------------------------------------------------
    // Pass 1: Validate zones, markers, counts, and compute exact base size
    // -------------------------------------------------------------------------
    var in_pos = false;
    var pos_count: usize = 0;
    var open_marker_offset: usize = 0;
    var base_size: usize = 0;
    var pos_decoded_bytes: usize = 0;

    var i: usize = 0;
    while (i < marked_raw.len) {
        if (position_mod.isMarkerPairAt(marked_raw, i)) {
            // Rule 3 & 4: §§ encodes one literal section sign in base request
            if (!isMarkerAllowedAt(marked_raw, i)) {
                if (diagnostic) |diag| diag.* = .{ .byte_offset = i, .message = MSG_FORBIDDEN_ZONE };
                return error.MarkerForbiddenHere;
            }
            base_size += 2;
            if (in_pos) {
                pos_decoded_bytes += 2;
            }
            i += 4;
        } else if (position_mod.isMarkerAt(marked_raw, i)) {
            // Single marker §
            if (!isMarkerAllowedAt(marked_raw, i)) {
                if (diagnostic) |diag| diag.* = .{ .byte_offset = i, .message = MSG_FORBIDDEN_ZONE };
                return error.MarkerForbiddenHere;
            }
            if (!in_pos) {
                // Rule 1: opens a position
                if (pos_count == MAX_POSITIONS) {
                    if (diagnostic) |diag| diag.* = .{ .byte_offset = i, .message = MSG_TOO_MANY_POSITIONS };
                    return error.TooManyPositions;
                }
                in_pos = true;
                open_marker_offset = i;
                pos_decoded_bytes = 0;
                i += 2;
            } else {
                // Rule 2: closes the position
                if (pos_decoded_bytes == 0) {
                    if (diagnostic) |diag| diag.* = .{ .byte_offset = open_marker_offset, .message = MSG_UNCLOSED_MARKER };
                    return error.UnclosedMarker;
                }
                in_pos = false;
                pos_count += 1;
                i += 2;
            }
        } else {
            base_size += 1;
            if (in_pos) {
                pos_decoded_bytes += 1;
            }
            i += 1;
        }
    }

    if (in_pos) {
        if (diagnostic) |diag| diag.* = .{ .byte_offset = open_marker_offset, .message = MSG_UNCLOSED_MARKER };
        return error.UnclosedMarker;
    }

    if (require_positions and pos_count == 0) {
        if (diagnostic) |diag| diag.* = .{ .byte_offset = 0, .message = MSG_NO_POSITIONS };
        return error.NoPositions;
    }

    // -------------------------------------------------------------------------
    // Pass 2: Allocate exactly once and construct base request and positions
    // -------------------------------------------------------------------------
    const base_req = try allocator.alloc(u8, base_size);
    errdefer allocator.free(base_req);

    const positions = try allocator.alloc(Position, pos_count);
    errdefer allocator.free(positions);

    var cur_base_idx: usize = 0;
    var cur_pos_idx: usize = 0;
    var pos_start_in_base: usize = 0;
    in_pos = false;

    i = 0;
    while (i < marked_raw.len) {
        if (position_mod.isMarkerPairAt(marked_raw, i)) {
            @memcpy(base_req[cur_base_idx .. cur_base_idx + 2], MARKER_BYTES);
            cur_base_idx += 2;
            i += 4;
        } else if (position_mod.isMarkerAt(marked_raw, i)) {
            if (!in_pos) {
                in_pos = true;
                pos_start_in_base = cur_base_idx;
                i += 2;
            } else {
                in_pos = false;
                const pos_end_in_base = cur_base_idx;
                positions[cur_pos_idx] = .{
                    .index = @intCast(cur_pos_idx),
                    .start = @intCast(pos_start_in_base),
                    .end = @intCast(pos_end_in_base),
                    .original = base_req[pos_start_in_base..pos_end_in_base],
                };
                cur_pos_idx += 1;
                i += 2;
            }
        } else {
            base_req[cur_base_idx] = marked_raw[i];
            cur_base_idx += 1;
            i += 1;
        }
    }

    std.debug.assert(cur_base_idx == base_size);
    std.debug.assert(cur_pos_idx == pos_count);

    return CompiledTemplate{
        .allocator = allocator,
        .marked_revision = marked_revision,
        .base_request = base_req,
        .positions = positions,
    };
}
