const std = @import("std");
const posix = std.posix;
const terminal_mod = @import("terminal.zig");
const view_mod = @import("view.zig");
const Event = @import("../event/event.zig").Event;
const pane_mod = @import("pane.zig");
const Pane = pane_mod.Pane;
const PaneType = pane_mod.PaneType;
const FocusRing = pane_mod.FocusRing;
const vim = @import("vim.zig");
const tab_bar = @import("tab_bar.zig");
const Tab = tab_bar.Tab;
const action_bar = @import("action_bar.zig");
const ActionItem = action_bar.ActionItem;
const command_dock = @import("command_dock.zig");
const CommandDock = command_dock.CommandDock;
const search = @import("search.zig");
const SearchState = search.SearchState;

const Terminal = terminal_mod.Terminal;
const KeyEvent = terminal_mod.KeyEvent;
const renderFullFrame = view_mod.renderFullFrame;

pub const App = struct {
    allocator: std.mem.Allocator,
    terminal: Terminal,
    events: std.ArrayList(Event),
    selected_index: usize = 0,
    scroll_offset: usize = 0,
    should_quit: bool = false,
    port: u16,
    is_listening: bool = true,

    active_tab: Tab = .proxy,
    focus_ring: FocusRing = .{},
    panes: [3]Pane = .{
        .{ .pane_type = .history, .focused = true },
        .{ .pane_type = .request, .focused = false },
        .{ .pane_type = .response, .focused = false },
    },
    mode: vim.Mode = .normal,
    key_accum: vim.KeyAccumulator = .{},
    dock: CommandDock = CommandDock.init(),
    search_state: SearchState,

    pub fn init(allocator: std.mem.Allocator, port: u16) !App {
        return .{
            .allocator = allocator,
            .terminal = try Terminal.init(),
            .events = std.ArrayList(Event).init(allocator),
            .selected_index = 0,
            .scroll_offset = 0,
            .should_quit = false,
            .port = port,
            .is_listening = true,
            .active_tab = .proxy,
            .focus_ring = .{},
            .panes = .{
                .{ .pane_type = .history, .focused = true },
                .{ .pane_type = .request, .focused = false },
                .{ .pane_type = .response, .focused = false },
            },
            .mode = .normal,
            .key_accum = .{},
            .dock = CommandDock.init(),
            .search_state = SearchState.init(allocator),
        };
    }

    pub fn deinit(self: *App) void {
        self.terminal.disableRawMode();
        self.events.deinit();
        self.search_state.deinit();
    }

    pub fn focusedSearchTarget(self: *const App) search.Target {
        if (self.active_tab == .proxy) {
            switch (self.focus_ring.active()) {
                .history => return .proxy_history,
                .request => {
                    if (self.events.items.len > 0 and self.selected_index < self.events.items.len) {
                        return .{ .proxy_request = self.events.items[self.selected_index].id };
                    }
                    return .proxy_history;
                },
                .response => {
                    if (self.events.items.len > 0 and self.selected_index < self.events.items.len) {
                        return .{ .proxy_response = self.events.items[self.selected_index].id };
                    }
                    return .proxy_history;
                },
            }
        }
        return .proxy_history;
    }

    pub fn beginSearch(self: *App, target: search.Target) !void {
        self.mode = .search;
        self.search_state.target = target;
        self.search_state.phase = .editing;
        self.search_state.query_len = 0;
        self.search_state.original_selected_event_id = if (self.events.items.len > 0 and self.selected_index < self.events.items.len)
            self.events.items[self.selected_index].id
        else
            null;
        self.search_state.original_scroll_offset = self.scroll_offset;
        self.dock.clear();
        self.dock.setText("/find ");
    }

    pub fn cancelSearch(self: *App) void {
        if (self.search_state.original_selected_event_id) |orig_id| {
            for (self.events.items, 0..) |ev, i| {
                if (ev.id == orig_id) {
                    self.selected_index = i;
                    break;
                }
            }
        }
        self.scroll_offset = self.search_state.original_scroll_offset;
        self.panes[0].scroll_offset = self.scroll_offset;
        self.search_state.clearDraft();
        self.mode = .normal;
        self.dock.clear();
    }

    pub fn commitSearch(self: *App) void {
        self.search_state.commit();
        self.mode = .normal;
        self.dock.clear();
    }

    pub fn jumpToCurrentMatch(self: *App) void {
        if (self.search_state.target) |tgt| {
            switch (tgt) {
                .proxy_history => {
                    if (self.search_state.getActiveEventId()) |ev_id| {
                        for (self.events.items, 0..) |ev, i| {
                            if (ev.id == ev_id) {
                                self.selected_index = i;
                                self.adjustScroll();
                                break;
                            }
                        }
                    }
                },
                else => {},
            }
        }
    }

    pub fn updateSearchMatches(self: *App) !void {
        if (self.search_state.target) |tgt| {
            switch (tgt) {
                .proxy_history => {
                    try self.search_state.updateEventMatches(self.events.items);
                    self.jumpToCurrentMatch();
                },
                .proxy_request, .proxy_response => {
                    // In-pane text matches will be evaluated during rendering or query update
                },
                else => {},
            }
        }
    }

    pub fn handleKey(self: *App, key: KeyEvent) void {
        // Escape handling
        if (key.key == .escape) {
            if (self.mode == .search) {
                self.cancelSearch();
                return;
            }
            self.mode = .normal;
            self.dock.clear();
            self.key_accum.clear();
            return;
        }

        // Search mode handling
        if (self.mode == .search) {
            switch (key.key) {
                .enter => {
                    self.commitSearch();
                    return;
                },
                .backspace => {
                    if (self.dock.input_len <= 6) { // Backspacing past "/find "
                        self.cancelSearch();
                    } else {
                        self.dock.backspace();
                        _ = self.search_state.removeLastCodepoint();
                        self.updateSearchMatches() catch {};
                    }
                    return;
                },
                .char => {
                    if (self.search_state.appendCodepoint(key.ch)) {
                        self.dock.appendChar(key.ch);
                        self.updateSearchMatches() catch {};
                    }
                    return;
                },
                else => return,
            }
        }

        // Action or Command mode handling in Dock
        if (self.mode == .action or self.mode == .command) {
            switch (key.key) {
                .enter => {
                    const text = self.dock.getText();
                    if (std.mem.eql(u8, text, ":q") or std.mem.eql(u8, text, ":quit")) {
                        self.should_quit = true;
                    } else if (std.mem.startsWith(u8, text, "/find")) {
                        self.beginSearch(self.focusedSearchTarget()) catch {};
                        if (text.len > 6) {
                            _ = self.search_state.appendSlice(text[6..]);
                            self.updateSearchMatches() catch {};
                        }
                        self.commitSearch();
                        return;
                    }
                    self.mode = .normal;
                    self.dock.clear();
                    return;
                },
                .up => {
                    if (self.dock.selected_suggestion > 0) {
                        self.dock.selected_suggestion -= 1;
                    }
                    return;
                },
                .down => {
                    self.dock.selected_suggestion += 1;
                    return;
                },
                .backspace => {
                    if (self.dock.input_len <= 1) {
                        self.mode = .normal;
                        self.dock.clear();
                    } else {
                        self.dock.backspace();
                    }
                    return;
                },
                .char => {
                    if (key.ch == '\t') {
                        var s_buf: [16]ActionItem = undefined;
                        const s_count = command_dock.getSuggestions(self.mode, self.dock.getText(), .passthrough, &s_buf);
                        if (s_count > 0 and self.dock.selected_suggestion < s_count) {
                            const cmd = s_buf[self.dock.selected_suggestion].command;
                            self.dock.setText(cmd);
                            if (std.mem.eql(u8, cmd, "/find")) {
                                self.dock.appendChar(' ');
                                self.beginSearch(self.focusedSearchTarget()) catch {};
                                return;
                            }
                        }
                        return;
                    }
                    self.dock.appendChar(key.ch);
                    if (std.mem.eql(u8, self.dock.getText(), "/find ")) {
                        self.beginSearch(self.focusedSearchTarget()) catch {};
                        return;
                    }
                    return;
                },
                else => return,
            }
        }

        // Routing in Normal mode via Vim FSM
        const now_ms = std.time.milliTimestamp();
        const action = vim.handleKey(self.mode, key, &self.key_accum, now_ms);

        switch (action) {
            .move_down => self.moveDown(1),
            .move_up => self.moveUp(1),
            .jump_top => self.jumpToTop(),
            .jump_bottom => self.jumpToBottom(),
            .scroll_half_down => self.moveDown(10),
            .scroll_half_up => self.moveUp(10),
            .scroll_page_down => self.moveDown(20),
            .scroll_page_up => self.moveUp(20),
            .cycle_focus => self.focus_ring.next(),
            .focus_left => self.focus_ring.focusLeft(),
            .focus_right => self.focus_ring.focusRight(),
            .focus_up => self.focus_ring.focusUp(),
            .focus_down => self.focus_ring.focusDown(),
            .search_next => {
                _ = self.search_state.moveMatch(.next);
                self.jumpToCurrentMatch();
            },
            .search_prev => {
                _ = self.search_state.moveMatch(.previous);
                self.jumpToCurrentMatch();
            },
            .next_workspace => {
                const cur = @intFromEnum(self.active_tab);
                const next_val: u8 = if (cur >= 5) 1 else cur + 1;
                self.active_tab = @enumFromInt(next_val);
            },
            .previous_workspace => {
                const cur = @intFromEnum(self.active_tab);
                const prev_val: u8 = if (cur <= 1) 5 else cur - 1;
                self.active_tab = @enumFromInt(prev_val);
            },
            .select_workspace => |ws| {
                if (ws >= 1 and ws <= 5) {
                    self.active_tab = @enumFromInt(ws);
                }
            },
            .open_action_dock => {
                self.mode = .action;
                self.dock.clear();
                self.dock.appendChar('/');
            },
            .open_command_dock => {
                self.mode = .command;
                self.dock.clear();
                self.dock.appendChar(':');
            },
            .close_context => {
                self.should_quit = true;
            },
            .quit => self.should_quit = true,
            .none => {},
        }
    }

    pub fn moveDown(self: *App, count: usize) void {
        if (self.events.items.len == 0) return;
        if (self.selected_index + count < self.events.items.len) {
            self.selected_index += count;
        } else {
            self.selected_index = self.events.items.len - 1;
        }
        self.adjustScroll();
    }

    pub fn moveUp(self: *App, count: usize) void {
        if (self.selected_index >= count) {
            self.selected_index -= count;
        } else {
            self.selected_index = 0;
        }
        self.adjustScroll();
    }

    pub fn jumpToTop(self: *App) void {
        self.selected_index = 0;
        self.scroll_offset = 0;
        self.adjustScroll();
    }

    pub fn jumpToBottom(self: *App) void {
        if (self.events.items.len > 0) {
            self.selected_index = self.events.items.len - 1;
            self.adjustScroll();
        }
    }

    fn adjustScroll(self: *App) void {
        const usable_rows = if (self.terminal.rows > 6) self.terminal.rows - 6 else 1;
        if (self.selected_index < self.scroll_offset) {
            self.scroll_offset = self.selected_index;
        } else if (self.selected_index >= self.scroll_offset + usable_rows) {
            self.scroll_offset = self.selected_index - usable_rows + 1;
        }
        self.panes[0].scroll_offset = self.scroll_offset;
    }

    pub fn draw(self: *App) !void {
        self.terminal.updateSize();

        // Ensure selection stays within valid bounds on event eviction
        if (self.events.items.len > 0 and self.selected_index >= self.events.items.len) {
            self.selected_index = self.events.items.len - 1;
            self.adjustScroll();
        }

        var buffer: [131072]u8 = undefined;
        var fbs = std.io.fixedBufferStream(&buffer);
        const writer = fbs.writer();

        // Autocomplete suggestions if dock is active
        var suggestions_buf: [16]ActionItem = undefined;
        var sug_count: usize = 0;
        if (self.mode == .action or self.mode == .command) {
            sug_count = command_dock.getSuggestions(self.mode, self.dock.getText(), .passthrough, &suggestions_buf);
        }

        const is_search_active = (self.mode == .search or (self.search_state.phase == .committed and self.search_state.matchCount() > 0));
        const disp = self.search_state.currentMatchDisplay();

        try renderFullFrame(
            writer,
            self.terminal.cols,
            self.terminal.rows,
            self.port,
            self.active_tab,
            &self.panes,
            &self.focus_ring,
            self.events.items,
            self.selected_index,
            self.mode,
            self.dock.getText(),
            suggestions_buf[0..sug_count],
            self.dock.selected_suggestion,
            self.is_listening,
            is_search_active,
            disp.current,
            disp.total,
            self.search_state.querySlice(),
        );

        _ = try posix.write(posix.STDOUT_FILENO, fbs.getWritten());
    }
};
