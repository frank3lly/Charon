const std = @import("std");

/// Interactive fzf-style bottom picker for Proxy /find|/filter and Repeater
/// /find and /replays.
pub const Kind = enum { find, filter, repeater_find, replays };

pub const ItemKind = enum {
    find_occurrence,
    filter_option,
    filter_template,
    apply_filter,
    filter_request,
    clear_filter,
    repeater_find_occurrence,
    replay_history,
};

pub const Focus = enum { request, response };

pub const max_items: usize = 64;

pub const Item = struct {
    kind: ItemKind = .find_occurrence,
    label_buf: [192]u8 = undefined,
    label_len: u16 = 0,
    detail_buf: [240]u8 = undefined,
    detail_len: u16 = 0,
    exchange_id: ?u64 = null,
    is_tunnel: bool = false,
    focus: Focus = .request,
    /// Repeater /find match range in the displayed response bytes.
    match_start: usize = 0,
    match_len: usize = 0,
    response_line: usize = 1,
    /// Repeater /replays 0-based display index (0 = newest).
    history_index: ?usize = null,

    pub fn label(self: *const Item) []const u8 {
        return self.label_buf[0..self.label_len];
    }

    pub fn detail(self: *const Item) []const u8 {
        return self.detail_buf[0..self.detail_len];
    }

    pub fn setLabel(self: *Item, text: []const u8) void {
        const n = @min(text.len, self.label_buf.len);
        @memcpy(self.label_buf[0..n], text[0..n]);
        self.label_len = @intCast(n);
    }

    pub fn setDetail(self: *Item, text: []const u8) void {
        const n = @min(text.len, self.detail_buf.len);
        @memcpy(self.detail_buf[0..n], text[0..n]);
        self.detail_len = @intCast(n);
    }

    pub fn setLabelFmt(self: *Item, comptime fmt: []const u8, args: anytype) void {
        const s = std.fmt.bufPrint(&self.label_buf, fmt, args) catch self.label_buf[0..0];
        self.label_len = @intCast(s.len);
    }

    pub fn setDetailFmt(self: *Item, comptime fmt: []const u8, args: anytype) void {
        const s = std.fmt.bufPrint(&self.detail_buf, fmt, args) catch self.detail_buf[0..0];
        self.detail_len = @intCast(s.len);
    }
};

pub const State = struct {
    active: bool = false,
    kind: Kind = .find,
    selected: usize = 0,
    items: [max_items]Item = undefined,
    items_len: usize = 0,

    pub fn init() State {
        return .{};
    }

    pub fn clear(self: *State) void {
        self.active = false;
        self.selected = 0;
        self.items_len = 0;
    }

    pub fn addItem(self: *State) ?*Item {
        if (self.items_len >= max_items) return null;
        const item = &self.items[self.items_len];
        item.* = .{};
        self.items_len += 1;
        return item;
    }

    pub fn clampSelection(self: *State) void {
        if (self.items_len == 0) {
            self.selected = 0;
        } else if (self.selected >= self.items_len) {
            self.selected = self.items_len - 1;
        }
    }

    pub fn moveSelection(self: *State, delta: i32) void {
        if (self.items_len == 0) return;
        const len: i32 = @intCast(self.items_len);
        var next = @as(i32, @intCast(self.selected)) + delta;
        next = @mod(next, len);
        self.selected = @intCast(next);
    }

    pub fn selectedItem(self: *State) ?*Item {
        if (self.selected >= self.items_len) return null;
        return &self.items[self.selected];
    }
};
