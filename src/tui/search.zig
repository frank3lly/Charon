const std = @import("std");
const Event = @import("../event/event.zig").Event;

pub const Target = union(enum) {
    proxy_history,
    proxy_request: u64, // stable event sequence ID
    proxy_response: u64, // stable event sequence ID
    repeater_request: u32,
    repeater_response: u32,
};

pub const TextMatch = struct {
    start: usize,
    end: usize, // exclusive byte offset
};

pub const EventMatch = struct {
    sequence_id: u64,
};

pub const Phase = enum {
    idle,
    editing,
    committed,
};

pub const Direction = enum {
    next,
    previous,
};

pub const SearchState = struct {
    allocator: std.mem.Allocator,
    query: [128]u8 = .{0} ** 128,
    query_len: usize = 0,
    target: ?Target = null,
    phase: Phase = .idle,

    event_matches: std.ArrayList(EventMatch),
    text_matches: std.ArrayList(TextMatch),
    current_match_idx: usize = 0,

    // Captured so Escape can restore exact pre-search UI state
    original_selected_event_id: ?u64 = null,
    original_scroll_offset: usize = 0,

    // Preserved previous committed query for empty /find re-execution
    last_committed_query: [128]u8 = .{0} ** 128,
    last_committed_query_len: usize = 0,
    has_last_committed: bool = false,

    pub fn init(allocator: std.mem.Allocator) SearchState {
        return .{
            .allocator = allocator,
            .event_matches = std.ArrayList(EventMatch).init(allocator),
            .text_matches = std.ArrayList(TextMatch).init(allocator),
        };
    }

    pub fn deinit(self: *SearchState) void {
        self.event_matches.deinit();
        self.text_matches.deinit();
    }

    pub fn querySlice(self: *const SearchState) []const u8 {
        return self.query[0..self.query_len];
    }

    pub fn lastCommittedSlice(self: *const SearchState) []const u8 {
        return self.last_committed_query[0..self.last_committed_query_len];
    }

    pub fn appendCodepoint(self: *SearchState, cp: u21) bool {
        var buf: [4]u8 = undefined;
        const len = std.unicode.utf8Encode(cp, &buf) catch return false;
        if (self.query_len + len > self.query.len) {
            return false;
        }
        @memcpy(self.query[self.query_len .. self.query_len + len], buf[0..len]);
        self.query_len += len;
        return true;
    }

    pub fn appendSlice(self: *SearchState, slice: []const u8) bool {
        if (!std.unicode.utf8ValidateSlice(slice)) return false;
        if (self.query_len + slice.len > self.query.len) return false;
        @memcpy(self.query[self.query_len .. self.query_len + slice.len], slice);
        self.query_len += slice.len;
        return true;
    }

    pub fn removeLastCodepoint(self: *SearchState) bool {
        if (self.query_len == 0) return false;
        var i: usize = self.query_len - 1;
        while (i > 0 and (self.query[i] & 0xC0) == 0x80) : (i -= 1) {}
        self.query_len = i;
        return true;
    }

    pub fn clearDraft(self: *SearchState) void {
        self.query_len = 0;
        self.event_matches.clearRetainingCapacity();
        self.text_matches.clearRetainingCapacity();
        self.current_match_idx = 0;
        self.phase = .idle;
        self.target = null;
    }

    pub fn commit(self: *SearchState) void {
        if (self.query_len > 0) {
            @memcpy(self.last_committed_query[0..self.query_len], self.query[0..self.query_len]);
            self.last_committed_query_len = self.query_len;
            self.has_last_committed = true;
            self.phase = .committed;
        } else if (self.has_last_committed) {
            // Re-use previous committed query if query was empty
            @memcpy(self.query[0..self.last_committed_query_len], self.last_committed_query[0..self.last_committed_query_len]);
            self.query_len = self.last_committed_query_len;
            self.phase = .committed;
        } else {
            self.phase = .idle;
        }
    }

    pub fn matchCount(self: *const SearchState) usize {
        if (self.target) |tgt| {
            return switch (tgt) {
                .proxy_history => self.event_matches.items.len,
                else => self.text_matches.items.len,
            };
        }
        return 0;
    }

    pub fn currentMatchDisplay(self: *const SearchState) struct { current: usize, total: usize } {
        const total = self.matchCount();
        if (total == 0) return .{ .current = 0, .total = 0 };
        return .{
            .current = self.current_match_idx + 1,
            .total = total,
        };
    }

    pub fn moveMatch(self: *SearchState, direction: Direction) ?usize {
        const count = self.matchCount();
        if (count == 0) return null;

        self.current_match_idx = switch (direction) {
            .next => (self.current_match_idx + 1) % count,
            .previous => if (self.current_match_idx == 0)
                count - 1
            else
                self.current_match_idx - 1,
        };
        return self.current_match_idx;
    }

    pub fn getActiveEventId(self: *const SearchState) ?u64 {
        if (self.event_matches.items.len == 0) return null;
        if (self.current_match_idx < self.event_matches.items.len) {
            return self.event_matches.items[self.current_match_idx].sequence_id;
        }
        return null;
    }

    pub fn updateEventMatches(self: *SearchState, events: []const Event) !void {
        self.event_matches.clearRetainingCapacity();
        self.current_match_idx = 0;

        const q = self.querySlice();
        if (q.len == 0) return;

        for (events) |event| {
            if (eventMatches(&event, q)) {
                try self.event_matches.append(.{
                    .sequence_id = event.id,
                });
            }
        }
    }

    pub fn updateTextMatches(self: *SearchState, text: []const u8) !void {
        self.text_matches.clearRetainingCapacity();
        self.current_match_idx = 0;

        const q = self.querySlice();
        if (q.len == 0 or text.len == 0 or q.len > text.len) return;

        var search_idx: usize = 0;
        while (search_idx + q.len <= text.len) {
            const slice = text[search_idx..];
            if (std.ascii.indexOfIgnoreCase(slice, q)) |rel_pos| {
                const match_start = search_idx + rel_pos;
                const match_end = match_start + q.len;
                try self.text_matches.append(.{
                    .start = match_start,
                    .end = match_end,
                });
                search_idx = match_end;
            } else {
                break;
            }
        }
    }
};

/// Case-insensitive match on event fields without heap allocation
pub fn eventMatches(event: *const Event, query: []const u8) bool {
    if (query.len == 0) return false;

    // 1. Method
    if (std.ascii.indexOfIgnoreCase(event.getMethod(), query) != null) return true;

    // 2. Host
    if (std.ascii.indexOfIgnoreCase(event.getHost(), query) != null) return true;

    // 3. Path
    if (std.ascii.indexOfIgnoreCase(event.getPath(), query) != null) return true;

    // 4. Status code (decimal string on stack)
    if (event.status) |st| {
        var stat_buf: [8]u8 = undefined;
        const stat_str = std.fmt.bufPrint(&stat_buf, "{d}", .{st}) catch "";
        if (std.ascii.indexOfIgnoreCase(stat_str, query) != null) return true;
    }

    return false;
}
