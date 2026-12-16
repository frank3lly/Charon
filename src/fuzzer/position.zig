const std = @import("std");

pub const MARKER_BYTES = "\xC2\xA7"; // U+00A7 SECTION SIGN in UTF-8
pub const MARKER_LEN = 2;
pub const MARKER_PAIR_BYTES = "\xC2\xA7\xC2\xA7"; // Literal §§
pub const MARKER_PAIR_LEN = 4;
pub const MAX_POSITIONS = 32;

pub const Position = struct {
    index: u8,
    start: u32,
    end: u32,
    original: []const u8,

    pub fn len(self: Position) u32 {
        return self.end - self.start;
    }
};

pub fn isMarkerAt(bytes: []const u8, offset: usize) bool {
    if (offset + MARKER_LEN > bytes.len) return false;
    return std.mem.eql(u8, bytes[offset .. offset + MARKER_LEN], MARKER_BYTES);
}

pub fn isMarkerPairAt(bytes: []const u8, offset: usize) bool {
    if (offset + MARKER_PAIR_LEN > bytes.len) return false;
    return std.mem.eql(u8, bytes[offset .. offset + MARKER_PAIR_LEN], MARKER_PAIR_BYTES);
}
