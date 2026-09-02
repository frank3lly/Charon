const std = @import("std");
const layout = @import("layout.zig");
const Rect = layout.Rect;

pub const PaneType = enum {
    history,
    request,
    response,
};

pub const Pane = struct {
    rect: Rect = .{},
    pane_type: PaneType,
    focused: bool = false,
    visible: bool = true,
    scroll_offset: usize = 0,
    scroll_x_offset: usize = 0,
};

pub const FocusRing = struct {
    panes: [3]PaneType = .{ .history, .request, .response },
    current_index: usize = 0,

    pub fn next(self: *FocusRing) void {
        self.current_index = (self.current_index + 1) % self.panes.len;
    }

    pub fn prev(self: *FocusRing) void {
        if (self.current_index == 0) {
            self.current_index = self.panes.len - 1;
        } else {
            self.current_index -= 1;
        }
    }

    pub fn set(self: *FocusRing, pt: PaneType) void {
        for (self.panes, 0..) |p, i| {
            if (p == pt) {
                self.current_index = i;
                return;
            }
        }
    }

    pub fn active(self: *const FocusRing) PaneType {
        return self.panes[self.current_index];
    }

    pub fn focusLeft(self: *FocusRing) void {
        self.set(.history);
    }

    pub fn focusRight(self: *FocusRing) void {
        if (self.active() == .history) {
            self.set(.request);
        }
    }

    pub fn focusUp(self: *FocusRing) void {
        if (self.active() == .response) {
            self.set(.request);
        }
    }

    pub fn focusDown(self: *FocusRing) void {
        if (self.active() == .request) {
            self.set(.response);
        }
    }
};
