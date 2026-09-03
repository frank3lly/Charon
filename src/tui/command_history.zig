const std = @import("std");
pub const max_history_entries: usize = 100;
pub const max_command_bytes: usize = 512;

pub const CommandHistory = struct {
    const Entry = struct {
        buf: [max_command_bytes]u8 = undefined,
        len: usize = 0,
        sigil: u8 = 0,

        pub fn text(self: *const Entry) []const u8 {
            return self.buf[0..self.len];
        }
    };

    entries: [max_history_entries]Entry = undefined,
    count: usize = 0,

    draft_buf: [max_command_bytes]u8 = undefined,
    draft_len: usize = 0,
    in_navigation: bool = false,
    nav_index: ?usize = null,

    pub fn init() CommandHistory {
        return .{};
    }

    pub fn push(self: *CommandHistory, cmd: []const u8) void {
        const trimmed = std.mem.trim(u8, cmd, " \t\r\n");
        if (trimmed.len == 0) return;
        if (trimmed.len > max_command_bytes) return;

        const sigil = trimmed[0];
        if (sigil != '/' and sigil != ':') return;

        // Reset navigation state on push
        self.resetNav();

        if (self.count < max_history_entries) {
            var entry = &self.entries[self.count];
            @memcpy(entry.buf[0..trimmed.len], trimmed);
            entry.len = trimmed.len;
            entry.sigil = sigil;
            self.count += 1;
        } else {
            // Shift elements left by 1 to evict oldest (FIFO)
            for (0..max_history_entries - 1) |i| {
                self.entries[i] = self.entries[i + 1];
            }
            var entry = &self.entries[max_history_entries - 1];
            @memcpy(entry.buf[0..trimmed.len], trimmed);
            entry.len = trimmed.len;
            entry.sigil = sigil;
        }
    }

    pub fn resetNav(self: *CommandHistory) void {
        self.in_navigation = false;
        self.nav_index = null;
        self.draft_len = 0;
    }

    pub fn navigateUp(self: *CommandHistory, current_draft: []const u8, sigil: u8) ?[]const u8 {
        if (self.count == 0) return null;

        if (!self.in_navigation) {
            // Save draft
            const len = @min(current_draft.len, max_command_bytes);
            @memcpy(self.draft_buf[0..len], current_draft[0..len]);
            self.draft_len = len;
            self.in_navigation = true;

            // Start searching backward from the newest entry
            var i: usize = self.count;
            while (i > 0) {
                i -= 1;
                if (self.entries[i].sigil == sigil) {
                    self.nav_index = i;
                    return self.entries[i].text();
                }
            }
            // No matching entries for this sigil
            self.in_navigation = false;
            return null;
        } else if (self.nav_index) |cur_idx| {
            // Continue searching backward
            var i = cur_idx;
            while (i > 0) {
                i -= 1;
                if (self.entries[i].sigil == sigil) {
                    self.nav_index = i;
                    return self.entries[i].text();
                }
            }
            // Reached the oldest matching entry; stay on it
            return self.entries[cur_idx].text();
        }

        return null;
    }

    pub fn navigateDown(self: *CommandHistory, sigil: u8) ?[]const u8 {
        if (!self.in_navigation) return null;
        const cur_idx = self.nav_index orelse return null;

        // Search forward towards newer entries
        var i = cur_idx + 1;
        while (i < self.count) : (i += 1) {
            if (self.entries[i].sigil == sigil) {
                self.nav_index = i;
                return self.entries[i].text();
            }
        }

        // Moving past the newest restores the draft
        const draft = self.draft_buf[0..self.draft_len];
        self.resetNav();
        return draft;
    }
};
