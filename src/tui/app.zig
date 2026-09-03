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

    intercept_controller: ?*@import("../intercept/controller.zig").InterceptController = null,
    listener: ?*@import("../net/listener.zig").TcpListener = null,
    session_store: ?*@import("../session/store.zig").SessionStore = null,
    event_ring: ?*@import("../event/ring_buffer.zig").RingBuffer(1024) = null,
    status_message: ?[]const u8 = null,
    diag_msg_buf: [256]u8 = undefined,
    workspace_label_buf: [32]u8 = undefined,
    held_editors: std.AutoHashMap(u64, @import("editor/mod.zig").Editor),
    repeater_manager: ?*@import("../repeater/mod.zig").RepeaterManager = null,
    repeater_response_scroll_offset: usize = 0,
    confirmation_prompt: ?ConfirmationType = null,

    pub const ConfirmationType = enum {
        discard_unsent_edits,
        cancel_active_send,
        replace_unsent_edits,
    };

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
            .intercept_controller = null,
            .listener = null,
            .session_store = null,
            .event_ring = null,
            .status_message = null,
            .diag_msg_buf = undefined,
            .workspace_label_buf = undefined,
            .held_editors = std.AutoHashMap(u64, @import("editor/mod.zig").Editor).init(allocator),
            .repeater_manager = @import("../repeater/mod.zig").RepeaterManager.init(allocator) catch null,
            .repeater_response_scroll_offset = 0,
            .confirmation_prompt = null,
        };
    }

    pub fn deinit(self: *App) void {
        self.terminal.disableRawMode();
        self.events.deinit();
        self.search_state.deinit();
        var it = self.held_editors.valueIterator();
        while (it.next()) |ed| {
            ed.deinit();
        }
        self.held_editors.deinit();
        if (self.repeater_manager) |mgr| {
            mgr.deinit();
            self.repeater_manager = null;
        }
    }

    pub fn getActiveEditor(self: *App) ?*@import("editor/mod.zig").Editor {
        if (self.active_tab == .repeater) {
            if (self.repeater_manager) |mgr| {
                if (mgr.getSelectedTab()) |tab| {
                    return &tab.editor;
                }
            }
            return null;
        }
        if (self.intercept_controller) |ctrl| {
            if (ctrl.queue.len > 0) {
                if (ctrl.queue.peek(ctrl.selected_queue_index)) |held| {
                    return self.held_editors.getPtr(held.request.exchange_id);
                }
            }
        }
        return null;
    }

    pub fn getWorkspaceLabel(self: *App) []const u8 {
        if (self.active_tab == .repeater) {
            const inst = if (self.repeater_manager) |mgr| mgr.selected_index + 1 else 1;
            const tot = if (self.repeater_manager) |mgr| mgr.tabs.items.len else 1;
            return std.fmt.bufPrint(&self.workspace_label_buf, "REPEATER {d}/{d}", .{ inst, tot }) catch "REPEATER";
        }
        return self.active_tab.actionLabel();
    }

    pub fn tick(self: *App) void {
        if (self.repeater_manager) |mgr| {
            mgr.tick();
        }
    }

    pub fn upsertEvent(self: *App, event: Event) !void {
        for (self.events.items) |*existing| {
            if (existing.id == event.id) {
                existing.* = event;
                return;
            }
        }
        try self.events.append(event);
    }

    pub fn getProxyState(self: *const App) @import("action_bar.zig").ProxyState {
        if (self.intercept_controller) |ctrl| {
            if (ctrl.queue.len > 0) {
                return .intercept_held;
            } else if (ctrl.enabled) {
                return .intercept_empty;
            }
        }
        return .passthrough;
    }

    pub fn dispatchAction(self: *App, action: vim.Action) void {
        switch (action) {
            .repeater_send => {
                if (self.repeater_manager) |mgr| {
                    mgr.sendSelected() catch |err| {
                        if (err == error.ValidationFailed) {
                            self.status_message = mgr.last_diagnostic;
                        } else if (err == error.RequestAlreadyInFlight) {
                            self.status_message = "A request is already in flight";
                        } else {
                            self.status_message = @errorName(err);
                        }
                        return;
                    };
                    self.status_message = null;
                }
                return;
            },
            .new_repeater_tab => {
                if (self.repeater_manager) |mgr| {
                    _ = mgr.createEmpty() catch |err| {
                        self.status_message = @errorName(err);
                        return;
                    };
                    self.status_message = null;
                }
                return;
            },
            .close_repeater_tab => {
                if (self.repeater_manager) |mgr| {
                    mgr.closeTab(mgr.selected_index, false) catch |err| {
                        if (err == error.DirtyRequiresConfirmation) {
                            self.confirmation_prompt = .discard_unsent_edits;
                            self.status_message = "Discard unsent edits? [y/N]";
                        } else if (err == error.ActiveSendRequiresConfirmation) {
                            self.confirmation_prompt = .cancel_active_send;
                            self.status_message = "Discard unsent edits? [y/N]";
                        } else {
                            self.status_message = @errorName(err);
                        }
                        return;
                    };
                    self.status_message = null;
                }
                return;
            },
            .toggle_history => {
                if (self.repeater_manager) |mgr| {
                    if (mgr.getSelectedTab()) |tab| {
                        tab.history_open = !tab.history_open;
                        tab.history_selection = 0;
                    }
                }
                return;
            },
            .next_repeater_instance => {
                if (self.repeater_manager) |mgr| {
                    mgr.selectNext();
                }
                return;
            },
            .previous_repeater_instance => {
                if (self.repeater_manager) |mgr| {
                    mgr.selectPrev();
                }
                return;
            },
            .open_repeater => {
                if (self.repeater_manager) |mgr| {
                    var cloned = false;
                    if (self.intercept_controller) |ctrl| {
                        if (ctrl.queue.len > 0) {
                            if (ctrl.queue.peek(ctrl.selected_queue_index)) |held| {
                                if (self.session_store) |store| {
                                    _ = mgr.createFromExchange(held.request.exchange_id, store) catch |err| {
                                        self.status_message = switch (err) {
                                            error.RequestTruncated => "Cannot clone: request was truncated",
                                            error.ExchangeEvicted => "Cannot clone: exchange was evicted",
                                            else => @errorName(err),
                                        };
                                        return;
                                    };
                                    cloned = true;
                                }
                            }
                        }
                    }
                    if (!cloned and self.events.items.len > 0 and self.selected_index < self.events.items.len) {
                        const ex_id = self.events.items[self.selected_index].id;
                        if (self.session_store) |store| {
                            _ = mgr.createFromExchange(ex_id, store) catch |err| {
                                self.status_message = switch (err) {
                                    error.RequestTruncated => "Cannot clone: request was truncated",
                                    error.ExchangeEvicted => "Cannot clone: exchange was evicted",
                                    else => @errorName(err),
                                };
                                return;
                            };
                            cloned = true;
                        }
                    }
                }
                self.active_tab = .repeater;
                self.status_message = null;
                return;
            },
            .edit_held => {
                if (self.active_tab == .repeater) {
                    if (self.focus_ring.active() == .request) {
                        self.mode = .insert;
                    }
                    return;
                }
            },
            else => {},
        }

        const listener = self.listener orelse return;
        const event_ring = self.event_ring orelse return;
        switch (action) {
            .toggle_intercept => {
                if (self.intercept_controller) |ctrl| {
                    _ = ctrl.toggle(listener, self.session_store, event_ring);
                    self.status_message = null;
                }
            },
            .forward_held => {
                if (self.intercept_controller) |ctrl| {
                    if (ctrl.queue.len == 0) {
                        self.status_message = "No intercepted request";
                        return;
                    }
                    const held_ptr = ctrl.queue.peekMut(ctrl.selected_queue_index) orelse {
                        self.status_message = "No intercepted request";
                        return;
                    };
                    const ex_id = held_ptr.request.exchange_id;

                    var prepared_opt: ?@import("../http/mod.zig").PreparedRequest = null;
                    var is_modified = false;

                    if (self.held_editors.getPtr(ex_id)) |ed| {
                        const editor_bytes = ed.document.buffer.toOwnedSlice(self.allocator) catch {
                            self.status_message = "Out of memory";
                            return;
                        };
                        defer self.allocator.free(editor_bytes);

                        const source: @import("../http/mod.zig").SourceTarget = .{
                            .scheme = held_ptr.request.scheme,
                            .host = held_ptr.request.host,
                            .port = held_ptr.request.port,
                        };

                        const res = @import("../http/mod.zig").prepareRequest(self.allocator, editor_bytes, source);
                        switch (res) {
                            .err => |diag| {
                                self.mode = .intercept;
                                const msg = @import("../http/mod.zig").formatDiagnostic(diag, &self.diag_msg_buf);
                                self.status_message = msg;
                                return;
                            },
                            .ok => |prep| {
                                prepared_opt = prep;
                                is_modified = ed.dirty;
                            },
                        }
                    }

                    if (prepared_opt) |prep| {
                        if (self.session_store) |store| {
                            store.updateRequest(
                                ex_id,
                                prep.scheme,
                                prep.host,
                                prep.port,
                                prep.wire,
                                is_modified,
                            ) catch {};
                        }
                        if (self.held_editors.fetchRemove(ex_id)) |kv| {
                            var val = kv.value;
                            val.deinit();
                        }
                        if (!ctrl.forwardHeldWithPrepared(prep, listener, self.session_store, event_ring)) {
                            self.status_message = "No intercepted request";
                        } else {
                            self.status_message = null;
                        }
                    } else {
                        if (self.held_editors.fetchRemove(ex_id)) |kv| {
                            var val = kv.value;
                            val.deinit();
                        }
                        if (!ctrl.forwardHeld(listener, self.session_store, event_ring)) {
                            self.status_message = "No intercepted request";
                        } else {
                            self.status_message = null;
                        }
                    }
                }
            },
            .drop_held => {
                if (self.intercept_controller) |ctrl| {
                    if (ctrl.queue.len == 0) {
                        self.status_message = "No intercepted request";
                        return;
                    }
                    if (ctrl.queue.peek(ctrl.selected_queue_index)) |held_ptr| {
                        const ex_id = held_ptr.request.exchange_id;
                        if (self.held_editors.fetchRemove(ex_id)) |kv| {
                            var val = kv.value;
                            val.deinit();
                        }
                    }
                    if (!ctrl.dropHeld(listener, self.session_store, event_ring)) {
                        self.status_message = "No intercepted request";
                    } else {
                        self.status_message = null;
                    }
                }
            },
            .forward_all => {
                if (self.intercept_controller) |ctrl| {
                    if (ctrl.queue.len == 0) {
                        self.status_message = "No intercepted request";
                    } else {
                        var i: usize = 0;
                        while (i < ctrl.queue.len) : (i += 1) {
                            if (ctrl.queue.peekMut(i)) |held_ptr| {
                                const ex_id = held_ptr.request.exchange_id;
                                if (self.held_editors.getPtr(ex_id)) |ed| {
                                    if (ed.dirty) {
                                        if (ed.document.buffer.toOwnedSlice(held_ptr.request.allocator)) |mod_raw| {
                                            held_ptr.request.allocator.free(held_ptr.request.raw);
                                            held_ptr.request.raw = mod_raw;
                                        } else |_| {}
                                    }
                                }
                            }
                        }
                        var it = self.held_editors.valueIterator();
                        while (it.next()) |ed| {
                            ed.deinit();
                        }
                        self.held_editors.clearRetainingCapacity();

                        _ = ctrl.forwardAll(listener, self.session_store, event_ring);
                        self.status_message = null;
                    }
                }
            },
            .next_held => {
                if (self.intercept_controller) |ctrl| {
                    if (ctrl.queue.len == 0) {
                        self.status_message = "No intercepted request";
                    } else {
                        ctrl.selected_queue_index = (ctrl.selected_queue_index + 1) % ctrl.queue.len;
                        self.status_message = null;
                    }
                }
            },
            .previous_held => {
                if (self.intercept_controller) |ctrl| {
                    if (ctrl.queue.len == 0) {
                        self.status_message = "No intercepted request";
                    } else {
                        ctrl.selected_queue_index = if (ctrl.selected_queue_index == 0) ctrl.queue.len - 1 else ctrl.selected_queue_index - 1;
                        self.status_message = null;
                    }
                }
            },
            .edit_held => {
                if (self.intercept_controller) |ctrl| {
                    if (ctrl.queue.len == 0) {
                        self.status_message = "No intercepted request";
                        return;
                    }
                    const held_ptr = ctrl.queue.peek(ctrl.selected_queue_index) orelse {
                        self.status_message = "No intercepted request";
                        return;
                    };
                    const ex_id = held_ptr.request.exchange_id;
                    if (self.held_editors.getPtr(ex_id)) |_| {
                        self.focus_ring.set(.request);
                        self.panes[0].focused = false;
                        self.panes[1].focused = true;
                        self.panes[2].focused = false;
                        self.mode = .insert;
                        self.status_message = null;
                    } else {
                        const editor_mod = @import("editor/mod.zig");
                        editor_mod.checkEligibility(held_ptr.request.raw) catch |err| {
                            self.status_message = editor_mod.getEligibilityErrorMessage(err);
                            return;
                        };
                        var ed = editor_mod.Editor.init(self.allocator, held_ptr.request.raw, 1024 * 1024) catch |err| {
                            self.status_message = @errorName(err);
                            return;
                        };
                        self.held_editors.put(ex_id, ed) catch {
                            ed.deinit();
                            self.status_message = "Out of memory";
                            return;
                        };
                        self.focus_ring.set(.request);
                        self.panes[0].focused = false;
                        self.panes[1].focused = true;
                        self.panes[2].focused = false;
                        self.mode = .insert;
                        self.status_message = null;
                    }
                }
            },
            else => {},
        }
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
        // Confirmation prompt handling
        if (self.confirmation_prompt) |prompt| {
            if (key.key == .char and (key.ch == 'y' or key.ch == 'Y')) {
                if (self.repeater_manager) |mgr| {
                    switch (prompt) {
                        .discard_unsent_edits, .cancel_active_send => {
                            if (mgr.pending_close_index) |idx| {
                                mgr.closeTab(idx, true) catch {};
                            }
                        },
                        .replace_unsent_edits => {
                            if (mgr.getSelectedTab()) |tab| {
                                if (mgr.pending_load_history_index) |idx| {
                                    mgr.loadHistory(tab, idx, true) catch {};
                                }
                            }
                        },
                    }
                }
            } else {
                if (self.repeater_manager) |mgr| {
                    mgr.pending_close_index = null;
                    mgr.pending_load_history_index = null;
                }
            }
            self.confirmation_prompt = null;
            self.status_message = null;
            return;
        }

        // Ctrl+Enter send from any mode in Repeater
        if (key.modifiers.ctrl and (key.key == .enter or key.ch == 10 or key.ch == 13)) {
            if (self.active_tab == .repeater) {
                self.dispatchAction(.repeater_send);
                return;
            }
        }

        // Insert mode handling
        if (self.mode == .insert) {
            const active_ed = self.getActiveEditor();
            if (active_ed) |ed| {
                const res = vim.routeInsertKey(key);
                switch (res) {
                    .action => |act| {
                        const vp_h = if (self.terminal.rows > 6) self.terminal.rows - 6 else 1;
                        const vp_w = if (self.terminal.cols > 4) self.terminal.cols - 4 else 1;
                        const keep_editing = ed.applyAction(act, vp_h, vp_w) catch false;
                        if (!keep_editing or act == .exit_insert) {
                            self.mode = if (self.intercept_controller != null and self.intercept_controller.?.queue.len > 0) .intercept else .normal;
                        }
                        self.status_message = null;
                        return;
                    },
                    .unsupported_chord => {
                        self.status_message = "Unsupported Insert key";
                        return;
                    },
                    .none => return,
                }
            } else {
                if (key.key == .escape) {
                    self.mode = .normal;
                    return;
                }
            }
        }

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
                        if (self.active_tab == .repeater) {
                            self.dispatchAction(.close_repeater_tab);
                        } else {
                            self.should_quit = true;
                        }
                    } else if (std.mem.eql(u8, text, ":close")) {
                        if (self.active_tab == .repeater) {
                            self.dispatchAction(.close_repeater_tab);
                        }
                    } else if (std.mem.startsWith(u8, text, "/find")) {
                        self.beginSearch(self.focusedSearchTarget()) catch {};
                        if (text.len > 6) {
                            _ = self.search_state.appendSlice(text[6..]);
                            self.updateSearchMatches() catch {};
                        }
                        self.commitSearch();
                        return;
                    } else if (std.mem.eql(u8, text, "/intercept")) {
                        self.dispatchAction(.toggle_intercept);
                    } else if (std.mem.eql(u8, text, "/forward")) {
                        self.dispatchAction(.forward_held);
                    } else if (std.mem.eql(u8, text, "/drop")) {
                        self.dispatchAction(.drop_held);
                    } else if (std.mem.eql(u8, text, "/forward-all")) {
                        self.dispatchAction(.forward_all);
                    } else if (std.mem.eql(u8, text, "/repeater")) {
                        self.dispatchAction(.open_repeater);
                    } else if (std.mem.eql(u8, text, "/send")) {
                        self.dispatchAction(.repeater_send);
                    } else if (std.mem.eql(u8, text, "/new")) {
                        self.dispatchAction(.new_repeater_tab);
                    } else if (std.mem.eql(u8, text, "/history")) {
                        self.dispatchAction(.toggle_history);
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
                        const s_count = command_dock.getSuggestions(self.mode, self.dock.getText(), self.getProxyState(), self.getWorkspaceLabel(), &s_buf);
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

        // Enter key in Normal mode loads history in Repeater
        if (key.key == .enter and self.active_tab == .repeater) {
            if (self.repeater_manager) |mgr| {
                if (mgr.getSelectedTab()) |tab| {
                    if (tab.history_open and (self.focus_ring.active() == .response or self.focus_ring.active() == .history)) {
                        mgr.loadHistory(tab, tab.history_selection, false) catch |err| {
                            if (err == error.DirtyRequiresConfirmation) {
                                self.confirmation_prompt = .replace_unsent_edits;
                                self.status_message = "Replace unsent edits? [y/N]";
                            } else {
                                self.status_message = @errorName(err);
                            }
                            return;
                        };
                        self.status_message = null;
                        return;
                    }
                }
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
            .toggle_intercept, .forward_held, .drop_held, .forward_all, .edit_held, .previous_held, .open_repeater,
            .repeater_send, .new_repeater_tab, .close_repeater_tab, .toggle_history, .next_repeater_instance, .previous_repeater_instance => {
                self.dispatchAction(action);
            },
            .next_held => {
                if (self.search_state.matchCount() > 0) {
                    _ = self.search_state.moveMatch(.next);
                    self.jumpToCurrentMatch();
                } else {
                    self.dispatchAction(.next_held);
                }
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
        if (self.active_tab == .repeater) {
            if (self.repeater_manager) |mgr| {
                if (mgr.getSelectedTab()) |tab| {
                    if (tab.history_open and (self.focus_ring.active() == .response or self.focus_ring.active() == .history)) {
                        if (tab.history.items.len > 0 and tab.history_selection + count < tab.history.items.len) {
                            tab.history_selection += count;
                        } else if (tab.history.items.len > 0) {
                            tab.history_selection = tab.history.items.len - 1;
                        }
                        return;
                    }
                }
            }
        }
        if (self.events.items.len == 0) return;
        if (self.selected_index + count < self.events.items.len) {
            self.selected_index += count;
        } else {
            self.selected_index = self.events.items.len - 1;
        }
        self.adjustScroll();
    }

    pub fn moveUp(self: *App, count: usize) void {
        if (self.active_tab == .repeater) {
            if (self.repeater_manager) |mgr| {
                if (mgr.getSelectedTab()) |tab| {
                    if (tab.history_open and (self.focus_ring.active() == .response or self.focus_ring.active() == .history)) {
                        if (tab.history_selection >= count) {
                            tab.history_selection -= count;
                        } else {
                            tab.history_selection = 0;
                        }
                        return;
                    }
                }
            }
        }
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
        self.tick();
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
        const proxy_state = self.getProxyState();
        if (self.mode == .action or self.mode == .command) {
            sug_count = command_dock.getSuggestions(self.mode, self.dock.getText(), proxy_state, self.getWorkspaceLabel(), &suggestions_buf);
        }

        const is_search_active = (self.mode == .search or (self.search_state.phase == .committed and self.search_state.matchCount() > 0));
        const disp = self.search_state.currentMatchDisplay();

        var tele_extra: ?@import("status_bar.zig").TelemetryInfo = null;
        if (self.intercept_controller) |ctrl| {
            const now_ns = std.time.nanoTimestamp();
            const rem_sec = ctrl.getRemainingTimeoutSeconds(now_ns);
            tele_extra = .{
                .is_intercept_held = (ctrl.queue.len > 0),
                .intercept_current = if (ctrl.queue.len > 0) ctrl.selected_queue_index + 1 else 0,
                .intercept_total = ctrl.queue.len,
                .auto_forward_sec = rem_sec,
                .status_message = self.status_message,
            };
        } else if (self.status_message != null) {
            tele_extra = .{
                .status_message = self.status_message,
            };
        }

        const rep_tab = if (self.repeater_manager) |mgr| mgr.getSelectedTab() else null;
        const rep_sending = if (rep_tab) |tab| (tab.state != .idle and tab.state != .complete and tab.state != .failed) else false;
        const rep_state = if (rep_tab) |tab| tab.state.toUppercase() else "";

        if (tele_extra) |*te| {
            te.is_repeater_sending = rep_sending;
            te.repeater_send_state = rep_state;
        } else {
            tele_extra = .{
                .is_repeater_sending = rep_sending,
                .repeater_send_state = rep_state,
                .status_message = self.status_message,
            };
        }

        const rep_inst = if (self.repeater_manager) |mgr| mgr.selected_index + 1 else 1;
        const rep_tot = if (self.repeater_manager) |mgr| mgr.tabs.items.len else 1;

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
            proxy_state,
            tele_extra,
            self.getActiveEditor(),
            rep_tab,
            rep_inst,
            rep_tot,
            self.repeater_response_scroll_offset,
        );

        _ = try posix.write(posix.STDOUT_FILENO, fbs.getWritten());
    }
};
