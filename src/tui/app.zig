const std = @import("std");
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
const keybind = @import("keybind.zig");
const CommandDock = command_dock.CommandDock;
const search = @import("search.zig");
const SearchState = search.SearchState;
const picker_mod = @import("picker.zig");
const filter_mod = @import("../filter/mod.zig");

const Terminal = terminal_mod.Terminal;
const KeyEvent = terminal_mod.KeyEvent;
const renderFullFrame = view_mod.renderFullFrame;
const selection = @import("selection.zig");
const clipboard = @import("clipboard.zig");
const editor_mod = @import("editor/mod.zig");
const Editor = editor_mod.Editor;
const Viewer = selection.Viewer;
const VisualKind = selection.VisualKind;
const VisualSelection = selection.VisualSelection;

pub const HelpOverlay = struct {
    topic: *const @import("../help/mod.zig").HelpTopic,
    scroll_offset: usize = 0,
    previous_pane: @import("pane.zig").PaneType = .history,
};

/// Proxy left pane list mode: held requests by default, captured traffic on
/// demand via /history.
pub const ProxyListMode = enum { queue, history };

/// Events can share numeric IDs across CONNECT-tunnel and HTTP exchange
/// domains (Spec 510); filter results must key on both fields.
const EventKey = struct {
    id: u64,
    is_tunnel: bool,

    fn fromEvent(ev: *const Event) EventKey {
        return .{ .id = ev.id, .is_tunnel = ev.isConnectMethod() };
    }

    fn eql(a: EventKey, b: EventKey) bool {
        return a.id == b.id and a.is_tunnel == b.is_tunnel;
    }
};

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
    proxy_list_mode: ProxyListMode = .queue,
    focus_ring: FocusRing = .{},
    panes: [3]Pane = .{
        .{ .pane_type = .history, .focused = true },
        .{ .pane_type = .request, .focused = false },
        .{ .pane_type = .response, .focused = false },
    },
    mode: vim.Mode = .normal,
    key_accum: vim.KeyAccumulator = .{},
    keymap: keybind.Keymap = .{},
    kb_accum: keybind.Accumulator = .{},
    /// Pending 'g' chord inside an editor (gg = jump to buffer top).
    editor_g_pending: bool = false,
    /// Spec 507: on-demand Docs workspace state. ':docs' opens it as tab 6;
    /// Esc/q or ':docs close' restores the previous workspace.
    docs_open: bool = false,
    docs_topic: ?*const @import("../help/mod.zig").HelpTopic = null,
    docs_scroll_offset: usize = 0,
    docs_previous_tab: ?Tab = null,
    dock: CommandDock = CommandDock.init(),
    search_state: SearchState,

    help_overlay: ?HelpOverlay = null,
    intercept_controller: ?*@import("../intercept/controller.zig").InterceptController = null,
    listener: ?*@import("../net/listener.zig").TcpListener = null,
    session_store: ?*@import("../session/store.zig").SessionStore = null,
    event_ring: ?*@import("../event/ring_buffer.zig").RingBuffer(1024) = null,
    /// Spec 406: optional plugin registry owned by main; supplies commands,
    /// help topics, and telemetry.
    plugins: ?*@import("../plugin/mod.zig").PluginRegistry = null,
    status_message: ?[]const u8 = null,
    diag_msg_buf: [256]u8 = undefined,
    plugin_msg_buf: [1024]u8 = undefined,
    workspace_label_buf: [32]u8 = undefined,
    held_editors: std.AutoHashMap(u64, @import("editor/mod.zig").Editor),
    repeater_manager: ?*@import("../repeater/mod.zig").RepeaterManager = null,
    repeater_response_scroll_offset: usize = 0,
    confirmation_prompt: ?ConfirmationType = null,
    command_history: @import("command.zig").CommandHistory = @import("command.zig").CommandHistory.init(),
    confirmation_modal: ?@import("command.zig").Confirmation = null,
    pending_import_har_path: ?[]u8 = null,
    pending_import_prompt_buf: [192]u8 = undefined,
    pending_import_prompt_len: usize = 0,
    /// Repeater /find: persistent highlighted match range in response display bytes.
    repeater_find_match: ?RepeaterFindMatch = null,
    /// Owned formatted response when tab.render_mode is enabled.
    repeater_rendered_response: ?[]u8 = null,
    repeater_follow_redirects: bool = false,
    export_manager: @import("../export/mod.zig").ExportManager,
    export_status_buf: ?[]u8 = null,
    config: @import("../config/mod.zig").Config,
    theme_manager: @import("theme.zig").ThemeManager,
    fuzzer_controller: ?*@import("../fuzzer/controller.zig").FuzzerController = null,
    clipboard_output_queue: clipboard.OutputQueue,
    proxy_request_viewer: selection.Viewer,
    proxy_response_viewer: selection.Viewer,
    repeater_response_viewer: selection.Viewer,
    loaded_proxy_req_ex_id: ?u64 = null,
    loaded_proxy_res_ex_id: ?u64 = null,
    loaded_rep_res_id: ?u32 = null,
    loaded_rep_res_gen: u32 = 0,
    loaded_rep_res_rev: u64 = 0,
    decompression_service: ?*@import("../decompress/mod.zig").DecompressionService = null,
    decompression_cache: @import("../decompress/mod.zig").DecompressionCache,
    proxy_response_show_raw: bool = false,
    repeater_response_show_raw: bool = false,
    proxy_is_decoded: bool = false,
    repeater_is_decoded: bool = false,
    proxy_decoded_header_buf: [64]u8 = undefined,
    proxy_decoded_header_len: usize = 0,
    repeater_decoded_header_buf: [64]u8 = undefined,
    repeater_decoded_header_len: usize = 0,
    active_decode_generation: u64 = 0,
    proxy_decoded_response: ?[]u8 = null,
    repeater_decoded_response: ?[]u8 = null,

    // Scope & Filter (Spec 310)
    scope: @import("../scope/mod.zig").Scope,
    /// Spec 404: one mutex-guarded cookie jar owned by the app.
    cookie_jar: *@import("../cookies/mod.zig").CookieJar,
    cookie_list_buf: [2048]u8 = undefined,
    active_filter: ?@import("../filter/mod.zig").CompiledFilter = null,
    visible_exchange_ids: std.ArrayList(EventKey),
    visible_events: std.ArrayList(Event),
    filter_generation: u64 = 0,
    filter_rebuild_generation: u64 = 0,
    filter_rebuild_in_progress: bool = false,
    filter_rebuild_idx: usize = 0,
    filter_rebuild_candidate: std.ArrayList(EventKey),
    filter_total_sessions: usize = 0,
    filter_rebuild_prev_selected: ?EventKey = null,
    picker: picker_mod.State = .{},

    pub const ConfirmationType = enum {
        discard_unsent_edits,
        cancel_active_send,
        replace_unsent_edits,
    };

    pub const RepeaterFindMatch = struct {
        start: usize,
        len: usize,
    };

    fn cookieConfigFrom(cfg: @import("../config/model.zig").CookiesConfig) @import("../cookies/mod.zig").JarConfig {
        return .{
            .enabled = cfg.enabled,
            .max_cookies = cfg.max_cookies,
            .max_value_bytes = cfg.max_value_bytes,
        };
    }

    /// Spec 404: apply reloaded cookie configuration atomically under the jar
    /// lock (limits are clamped and excess entries evicted LRU immediately).
    pub fn applyCookieConfig(self: *App, cfg: @import("../config/model.zig").CookiesConfig) void {
        self.cookie_jar.configure(cookieConfigFrom(cfg));
    }

    /// Spec 409: transactional runtime keybinding reload. Invalid entries
    /// leave the previous working map intact and surface the diagnostic.
    pub fn applyKeybindingConfig(self: *App, entries: []const @import("../config/model.zig").KeybindingConfig) bool {
        var candidate = keybind.Keymap{};
        if (keybind.buildKeymapFromConfig(&candidate, entries)) |msg| {
            self.status_message = msg;
            return false;
        }
        self.keymap = candidate;
        self.kb_accum.reset();
        return true;
    }

    /// Spec 406: drop overlays/docs pointing at plugin-owned topic memory
    /// before the old plugin set is unloaded.
    pub fn onPluginsReloaded(self: *App) void {
        if (self.help_overlay) |hov| {
            if (!@import("../help/mod.zig").isStaticTopic(hov.topic)) self.help_overlay = null;
        }
        if (self.docs_topic) |t| {
            if (!@import("../help/mod.zig").isStaticTopic(t)) self.docs_topic = null;
        }
    }

    pub fn findHelpTopic(self: *const App, query: []const u8) ?*const @import("../help/mod.zig").HelpTopic {
        if (@import("../help/mod.zig").findTopic(query)) |t| return t;
        if (self.plugins) |preg| return preg.findHelpTopic(query);
        return null;
    }

    pub fn init(allocator: std.mem.Allocator, port: u16) !App {
        var fuzzer_ctrl: ?*@import("../fuzzer/controller.zig").FuzzerController = null;
        if (allocator.create(@import("../fuzzer/controller.zig").FuzzerController)) |fc| {
            if (@import("../fuzzer/controller.zig").FuzzerController.init(allocator)) |inited| {
                fc.* = inited;
                fuzzer_ctrl = fc;
            } else |_| {
                allocator.destroy(fc);
            }
        } else |_| {}

        const clip_q = clipboard.OutputQueue.init(allocator);
        var proxy_req_v = try selection.Viewer.init(allocator, "");
        errdefer proxy_req_v.deinit();
        var proxy_res_v = try selection.Viewer.init(allocator, "");
        errdefer proxy_res_v.deinit();
        var rep_res_v = try selection.Viewer.init(allocator, "");
        errdefer rep_res_v.deinit();

        var cfg = try @import("../config/mod.zig").Config.initDefault(allocator);
        errdefer cfg.deinit();

        const theme_mod = @import("theme.zig");
        const theme_mode = theme_mod.ColorMode.fromString(cfg.ui.color_mode) orelse .auto;
        var theme_mgr = try theme_mod.ThemeManager.init(allocator, cfg.ui.theme, theme_mode);
        errdefer theme_mgr.deinit(allocator);

        var app_scope = @import("../scope/mod.zig").Scope.initFromConfig(allocator, cfg.scope) catch @import("../scope/mod.zig").Scope.init(allocator);
        errdefer app_scope.deinit();

        const cookie_jar = try allocator.create(@import("../cookies/mod.zig").CookieJar);
        errdefer allocator.destroy(cookie_jar);
        cookie_jar.* = @import("../cookies/mod.zig").CookieJar.init(allocator, cookieConfigFrom(cfg.cookies));
        if (fuzzer_ctrl) |fc| fc.cookie_jar = cookie_jar;
        const rep_mgr: ?*@import("../repeater/mod.zig").RepeaterManager = @import("../repeater/mod.zig").RepeaterManager.init(allocator) catch null;
        errdefer if (rep_mgr) |m| m.deinit();
        if (rep_mgr) |m| m.cookie_jar = cookie_jar;

        var initial_keymap = keybind.Keymap{};
        _ = keybind.buildKeymapFromConfig(&initial_keymap, cfg.keybindings);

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
            .proxy_list_mode = .queue,
            .focus_ring = .{},
            .panes = .{
                .{ .pane_type = .history, .focused = true },
                .{ .pane_type = .request, .focused = false },
                .{ .pane_type = .response, .focused = false },
            },
            .mode = .normal,
            .key_accum = .{},
            .keymap = initial_keymap,
            .kb_accum = .{},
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
            .repeater_manager = rep_mgr,
            .repeater_response_scroll_offset = 0,
            .confirmation_prompt = null,
            .repeater_find_match = null,
            .repeater_rendered_response = null,
            .export_manager = @import("../export/mod.zig").ExportManager.init(allocator),
            .export_status_buf = null,
            .config = cfg,
            .theme_manager = theme_mgr,
            .fuzzer_controller = fuzzer_ctrl,
            .clipboard_output_queue = clip_q,
            .proxy_request_viewer = proxy_req_v,
            .proxy_response_viewer = proxy_res_v,
            .repeater_response_viewer = rep_res_v,
            .loaded_proxy_req_ex_id = null,
            .loaded_proxy_res_ex_id = null,
            .loaded_rep_res_id = null,
            .loaded_rep_res_gen = 0,
            .loaded_rep_res_rev = 0,
            .decompression_service = if (cfg.decompression.enabled) @import("../decompress/mod.zig").DecompressionService.init(allocator) catch null else null,
            .decompression_cache = @import("../decompress/mod.zig").DecompressionCache.init(allocator, cfg.decompression.cache_bytes),
            .proxy_response_show_raw = false,
            .repeater_response_show_raw = false,
            .proxy_is_decoded = false,
            .repeater_is_decoded = false,
            .proxy_decoded_header_len = 0,
            .repeater_decoded_header_len = 0,
            .active_decode_generation = 0,
            .proxy_decoded_response = null,
            .repeater_decoded_response = null,
            .scope = app_scope,
            .cookie_jar = cookie_jar,
            .active_filter = null,
            .visible_exchange_ids = std.ArrayList(EventKey).init(allocator),
            .visible_events = std.ArrayList(Event).init(allocator),
            .filter_generation = 0,
            .filter_rebuild_generation = 0,
            .filter_rebuild_in_progress = false,
            .filter_rebuild_idx = 0,
            .filter_rebuild_candidate = std.ArrayList(EventKey).init(allocator),
            .filter_total_sessions = 0,
            .picker = picker_mod.State.init(),
        };
    }

    pub fn deinit(self: *App) void {
        self.scope.deinit();
        if (self.active_filter) |*f| f.deinit();
        self.visible_exchange_ids.deinit();
        self.visible_events.deinit();
        self.filter_rebuild_candidate.deinit();
        if (self.decompression_service) |svc| {
            svc.shutdown();
            self.decompression_service = null;
        }
        self.decompression_cache.deinit();
        self.terminal.disableRawMode();
        self.events.deinit();
        self.search_state.deinit();
        if (self.intercept_controller) |ctrl| {
            if (ctrl.on_resolved == &App.onHeldExchangeResolved) {
                ctrl.on_resolved = null;
                ctrl.on_resolved_ctx = null;
            }
        }
        var it = self.held_editors.valueIterator();
        while (it.next()) |ed| {
            ed.deinit();
        }
        self.held_editors.deinit();
        if (self.repeater_manager) |mgr| {
            mgr.deinit();
            self.repeater_manager = null;
        }
        if (self.export_status_buf) |buf| {
            self.allocator.free(buf);
            self.export_status_buf = null;
        }
        if (self.fuzzer_controller) |fc| {
            fc.deinit();
            self.allocator.destroy(fc);
            self.fuzzer_controller = null;
        }
        if (self.pending_import_har_path) |p| {
            self.allocator.free(p);
            self.pending_import_har_path = null;
        }
        self.clipboard_output_queue.deinit();
        self.proxy_request_viewer.deinit();
        self.proxy_response_viewer.deinit();
        self.repeater_response_viewer.deinit();
        self.export_manager.deinit();
        self.theme_manager.deinit(self.allocator);
        self.cookie_jar.deinit();
        self.allocator.destroy(self.cookie_jar);
        if (self.proxy_decoded_response) |buf| {
            self.allocator.free(buf);
            self.proxy_decoded_response = null;
        }
        if (self.repeater_decoded_response) |buf| {
            self.allocator.free(buf);
            self.repeater_decoded_response = null;
        }
        if (self.repeater_rendered_response) |buf| {
            self.allocator.free(buf);
            self.repeater_rendered_response = null;
        }
        self.config.deinit();
    }

    fn clearHeldEditors(self: *App) void {
        var it = self.held_editors.valueIterator();
        while (it.next()) |ed| ed.deinit();
        self.held_editors.clearRetainingCapacity();
    }

    /// Drop editors whose held request has left the queue (timeout, overflow,
    /// disconnect, or any resolution path that did not remove the editor).
    pub fn pruneHeldEditors(self: *App) void {
        if (self.held_editors.count() == 0) return;
        const ctrl = self.intercept_controller orelse return;
        if (ctrl.queue.len == 0) {
            self.clearHeldEditors();
            if (self.mode == .insert and self.active_tab == .proxy) self.mode = .normal;
            return;
        }
        var stale: std.ArrayListUnmanaged(u64) = .{};
        defer stale.deinit(self.allocator);
        var it = self.held_editors.keyIterator();
        while (it.next()) |key| {
            var alive = false;
            var i: usize = 0;
            while (i < ctrl.queue.len) : (i += 1) {
                const entry = ctrl.queue.peek(i) orelse break;
                if (entry.request.exchange_id == key.*) {
                    alive = true;
                    break;
                }
            }
            if (!alive) stale.append(self.allocator, key.*) catch {};
        }
        var removed_any = false;
        for (stale.items) |id| {
            if (self.held_editors.fetchRemove(id)) |kv| {
                var val = kv.value;
                val.deinit();
                removed_any = true;
            }
        }
        if (removed_any and self.mode == .insert and self.active_tab == .proxy) {
            var selected_has_editor = false;
            if (ctrl.queue.len > 0) {
                const idx = @min(ctrl.selected_queue_index, ctrl.queue.len - 1);
                if (ctrl.queue.peek(idx)) |held| {
                    selected_has_editor = self.held_editors.contains(held.request.exchange_id);
                }
            }
            if (!selected_has_editor) {
                self.mode = if (ctrl.queue.len > 0) .intercept else .normal;
            }
        }
    }

    fn onHeldExchangeResolved(ctx: ?*anyopaque, exchange_id: u64) void {
        _ = exchange_id;
        const raw = ctx orelse return;
        const self: *App = @ptrCast(@alignCast(raw));
        self.pruneHeldEditors();
    }

    fn attachHeldResolutionCleanup(self: *App, ctrl: *@import("../intercept/controller.zig").InterceptController) void {
        ctrl.on_resolved = &App.onHeldExchangeResolved;
        ctrl.on_resolved_ctx = self;
    }

    pub fn getActiveEditor(self: *App) ?*@import("editor/mod.zig").Editor {
        self.pruneHeldEditors();
        if (self.active_tab == .repeater) {
            if (self.repeater_manager) |mgr| {
                if (mgr.getSelectedTab()) |tab| {
                    return &tab.editor;
                }
            }
            return null;
        }
        if (self.active_tab == .fuzzer) {
            if (self.fuzzer_controller) |ctrl| {
                if (ctrl.model.active_pane == .template) {
                    return &ctrl.model.editor;
                }
            }
            return null;
        }
        if (self.active_tab == .proxy and self.proxy_list_mode == .queue) {
            const ctrl = self.intercept_controller orelse return null;
            self.attachHeldResolutionCleanup(ctrl);
            if (ctrl.queue.len == 0) return null;
            const idx = @min(ctrl.selected_queue_index, ctrl.queue.len - 1);
            const held = ctrl.queue.peek(idx) orelse return null;
            return self.held_editors.getPtr(held.request.exchange_id);
        }
        return null;
    }

    pub const ActiveTextPane = union(enum) {
        editor: *Editor,
        viewer: *Viewer,

        pub fn startVisual(self: ActiveTextPane, kind: VisualKind) void {
            switch (self) {
                .editor => |ed| ed.startVisual(kind),
                .viewer => |v| v.startVisual(kind),
            }
        }

        pub fn clearVisual(self: ActiveTextPane) void {
            switch (self) {
                .editor => |ed| ed.clearVisual(),
                .viewer => |v| v.clearVisual(),
            }
        }

        pub fn isVisualActive(self: ActiveTextPane) bool {
            return switch (self) {
                .editor => |ed| ed.isVisualActive(),
                .viewer => |v| v.isVisualActive(),
            };
        }

        pub fn setVisualKind(self: ActiveTextPane, kind: VisualKind) void {
            switch (self) {
                .editor => |ed| if (ed.selection) |*s| {
                    s.kind = kind;
                },
                .viewer => |v| if (v.selection) |*s| {
                    s.kind = kind;
                },
            }
        }

        pub fn getVisualRange(self: ActiveTextPane) ?selection.Range {
            return switch (self) {
                .editor => |ed| ed.getVisualRange(),
                .viewer => |v| v.getVisualRange(),
            };
        }

        pub fn getSelection(self: ActiveTextPane) ?VisualSelection {
            return switch (self) {
                .editor => |ed| ed.selection,
                .viewer => |v| v.selection,
            };
        }

        pub fn getDocument(self: ActiveTextPane) *const editor_mod.Document {
            return switch (self) {
                .editor => |ed| &ed.document,
                .viewer => |v| &v.document,
            };
        }

        pub fn applyAction(
            self: ActiveTextPane,
            action: @import("editor/editor.zig").EditAction,
            vp_lines: usize,
            vp_cols: usize,
        ) void {
            switch (self) {
                .editor => |ed| {
                    _ = ed.applyAction(action, vp_lines, vp_cols) catch false;
                },
                .viewer => |v| {
                    v.applyAction(action, vp_lines, vp_cols);
                },
            }
        }
    };

    pub fn getActiveTextPane(self: *App) ?ActiveTextPane {
        switch (self.active_tab) {
            .repeater => {
                if (self.repeater_manager) |mgr| {
                    if (mgr.getSelectedTab()) |tab| {
                        if (self.focus_ring.active() == .request) {
                            return .{ .editor = &tab.editor };
                        } else if (self.focus_ring.active() == .response and !tab.history_open) {
                            if (self.loaded_rep_res_id != tab.id or self.loaded_rep_res_gen != tab.generation or self.loaded_rep_res_rev != tab.response_revision) {
                                self.loaded_rep_res_id = tab.id;
                                self.loaded_rep_res_gen = tab.generation;
                                self.loaded_rep_res_rev = tab.response_revision;
                                self.updateRepeaterResponseView();
                            }
                            return .{ .viewer = &self.repeater_response_viewer };
                        }
                    }
                }
                return null;
            },
            .fuzzer => {
                if (self.fuzzer_controller) |ctrl| {
                    if (ctrl.model.active_pane == .template) {
                        return .{ .editor = &ctrl.model.editor };
                    }
                }
                return null;
            },
            .proxy => {
                if (self.focus_ring.active() == .request) {
                    if (self.proxy_list_mode == .queue) {
                        if (self.intercept_controller) |ctrl| {
                            if (ctrl.queue.len > 0) {
                                const idx = @min(ctrl.selected_queue_index, ctrl.queue.len - 1);
                                if (ctrl.queue.peek(idx)) |held| {
                                    if (self.held_editors.getPtr(held.request.exchange_id)) |ed| {
                                        return .{ .editor = ed };
                                    }
                                }
                            }
                        }
                    }
                    if (self.getProxySelectedExchangeId()) |ex_id| {
                        if (self.loaded_proxy_req_ex_id != ex_id) {
                            if (self.session_store) |store| {
                                if (store.get(ex_id)) |ex| {
                                    self.proxy_request_viewer.setContent(ex.request_raw) catch {};
                                    self.loaded_proxy_req_ex_id = ex_id;
                                }
                            }
                        }
                        return .{ .viewer = &self.proxy_request_viewer };
                    }
                } else if (self.focus_ring.active() == .response) {
                    if (self.getProxySelectedExchangeId()) |ex_id| {
                        if (self.loaded_proxy_res_ex_id != ex_id) {
                            self.loaded_proxy_res_ex_id = ex_id;
                            self.updateProxyResponseView();
                        }
                        return .{ .viewer = &self.proxy_response_viewer };
                    }
                }
                return null;
            },
            else => return null,
        }
    }

    pub fn yankVisualSelection(self: *App, pane: ActiveTextPane) @import("command.zig").CommandResult {
        const sel = pane.getSelection() orelse return .{ .err = .{ .message = "No visual selection" } };
        const doc = pane.getDocument();
        if (sel.document_revision != doc.revision) {
            pane.clearVisual();
            self.mode = .normal;
            self.status_message = "Stale selection";
            return .{ .err = .{ .message = "Stale selection" } };
        }
        const rng = sel.normalizedRange(doc) catch |err| {
            pane.clearVisual();
            self.mode = .normal;
            self.status_message = @errorName(err);
            return .{ .err = .{ .message = @errorName(err) } };
        };
        const count = rng.end - rng.start;
        if (count == 0) {
            self.status_message = "Selection is empty";
            return .{ .err = .{ .message = "Selection is empty" } };
        }
        if (count > self.config.clipboard.max_bytes) {
            self.status_message = "Selection exceeds clipboard limit (102400 bytes)";
            return .{ .err = .{ .message = "Selection exceeds clipboard limit (102400 bytes)" } };
        }
        const out_buf = self.allocator.alloc(u8, count) catch return .{ .err = .{ .message = "Out of memory" } };
        defer self.allocator.free(out_buf);
        doc.buffer.copyRange(out_buf, rng.start, rng.end) catch |err| {
            self.status_message = @errorName(err);
            return .{ .err = .{ .message = @errorName(err) } };
        };

        const res = clipboard.yank(
            self.allocator,
            out_buf,
            &self.config.clipboard,
            null,
            &self.clipboard_output_queue,
            1,
        ) catch |err| switch (err) {
            error.SelectionTooLarge => {
                self.status_message = "Selection exceeds clipboard limit (102400 bytes)";
                return .{ .err = .{ .message = "Selection exceeds clipboard limit (102400 bytes)" } };
            },
            error.ClipboardDisabled => {
                pane.clearVisual();
                self.mode = .normal;
                self.status_message = "Clipboard is disabled";
                return .{ .err = .{ .message = "Clipboard is disabled" } };
            },
            error.ClipboardUnsupported => {
                pane.clearVisual();
                self.mode = .normal;
                self.status_message = "Clipboard unsupported in this terminal";
                return .{ .err = .{ .message = "Clipboard unsupported in this terminal" } };
            },
            else => {
                pane.clearVisual();
                self.mode = .normal;
                self.status_message = @errorName(err);
                return .{ .err = .{ .message = @errorName(err) } };
            },
        };

        pane.clearVisual();
        self.mode = .normal;

        const is_resp = (self.focus_ring.active() == .response);
        const is_decoded = if (is_resp) (if (self.active_tab == .proxy) (self.proxy_is_decoded and !self.proxy_response_show_raw) else (self.repeater_is_decoded and !self.repeater_response_show_raw)) else false;
        const suffix = if (is_resp) (if (is_decoded) " (decoded)" else " (wire)") else "";

        const msg = switch (res) {
            .immediate => std.fmt.bufPrint(&self.diag_msg_buf, "Yanked {d} bytes{s}", .{ count, suffix }) catch "Yanked",
            .queued => std.fmt.bufPrint(&self.diag_msg_buf, "Yank queued: {d} bytes{s}", .{ count, suffix }) catch "Yank queued",
        };
        self.status_message = msg;
        return .{ .ok = msg };
    }

    pub fn yankDocument(self: *App, pane: ActiveTextPane) @import("command.zig").CommandResult {
        const doc = pane.getDocument();
        const count = doc.buffer.len();
        if (count == 0) {
            self.status_message = "Document is empty";
            return .{ .err = .{ .message = "Document is empty" } };
        }
        if (count > self.config.clipboard.max_bytes) {
            self.status_message = "Selection exceeds clipboard limit (102400 bytes)";
            return .{ .err = .{ .message = "Selection exceeds clipboard limit (102400 bytes)" } };
        }
        const out_buf = self.allocator.alloc(u8, count) catch return .{ .err = .{ .message = "Out of memory" } };
        defer self.allocator.free(out_buf);
        doc.buffer.copyRange(out_buf, 0, count) catch |err| {
            self.status_message = @errorName(err);
            return .{ .err = .{ .message = @errorName(err) } };
        };

        const res = clipboard.yank(
            self.allocator,
            out_buf,
            &self.config.clipboard,
            null,
            &self.clipboard_output_queue,
            1,
        ) catch |err| switch (err) {
            error.SelectionTooLarge => {
                self.status_message = "Selection exceeds clipboard limit (102400 bytes)";
                return .{ .err = .{ .message = "Selection exceeds clipboard limit (102400 bytes)" } };
            },
            error.ClipboardDisabled => {
                self.status_message = "Clipboard is disabled";
                return .{ .err = .{ .message = "Clipboard is disabled" } };
            },
            error.ClipboardUnsupported => {
                self.status_message = "Clipboard unsupported in this terminal";
                return .{ .err = .{ .message = "Clipboard unsupported in this terminal" } };
            },
            else => {
                self.status_message = @errorName(err);
                return .{ .err = .{ .message = @errorName(err) } };
            },
        };

        const is_resp = (self.focus_ring.active() == .response);
        const is_decoded = if (is_resp) (if (self.active_tab == .proxy) (self.proxy_is_decoded and !self.proxy_response_show_raw) else (self.repeater_is_decoded and !self.repeater_response_show_raw)) else false;
        const suffix = if (is_resp) (if (is_decoded) " (decoded)" else " (wire)") else "";

        const msg = switch (res) {
            .immediate => std.fmt.bufPrint(&self.diag_msg_buf, "Yanked {d} bytes{s}", .{ count, suffix }) catch "Yanked",
            .queued => std.fmt.bufPrint(&self.diag_msg_buf, "Yank queued: {d} bytes{s}", .{ count, suffix }) catch "Yank queued",
        };
        self.status_message = msg;
        return .{ .ok = msg };
    }

    /// Spec 403 §3.3: `y` in the diff view yanks the newer side's whole
    /// response (or the older side when the newer body is empty).
    fn yankDiffResponse(self: *App, pair: *const @import("../repeater/model.zig").RepeaterTab.DiffPair) @import("command.zig").CommandResult {
        const source = @import("views/repeater_diff.zig").yankSource(pair);
        if (source.len == 0) {
            self.status_message = "Diff response is empty";
            return .{ .err = .{ .message = "Diff response is empty" } };
        }
        const res = clipboard.yank(
            self.allocator,
            source,
            &self.config.clipboard,
            null,
            &self.clipboard_output_queue,
            1,
        ) catch |err| switch (err) {
            error.SelectionTooLarge => return .{ .err = .{ .message = "Selection exceeds clipboard limit (102400 bytes)" } },
            error.ClipboardDisabled => return .{ .err = .{ .message = "Clipboard is disabled" } },
            error.ClipboardUnsupported => return .{ .err = .{ .message = "Clipboard unsupported in this terminal" } },
            else => return .{ .err = .{ .message = @errorName(err) } },
        };
        const msg = switch (res) {
            .immediate => std.fmt.bufPrint(&self.diag_msg_buf, "Yanked diff response ({d} bytes)", .{source.len}) catch "Yanked diff response",
            .queued => std.fmt.bufPrint(&self.diag_msg_buf, "Yank queued: {d} bytes", .{source.len}) catch "Yank queued",
        };
        self.status_message = msg;
        return .{ .ok = msg };
    }

    fn yankFuzzerResult(self: *App) @import("command.zig").CommandResult {
        const ctrl = self.fuzzer_controller orelse return .{ .err = .{ .message = "Fuzzer not initialized" } };
        const cp = ctrl.model.results.current_page orelse return .{ .err = .{ .message = "No result selected" } };
        const sel = ctrl.model.results.selected_view_row;
        if (sel < cp.first_row or sel >= cp.first_row + cp.rows.len) {
            return .{ .err = .{ .message = "No result selected" } };
        }
        const row = &cp.rows[sel - cp.first_row];
        const preview = row.payloadPreview();
        if (preview.len == 0) {
            return .{ .err = .{ .message = "Payload is empty" } };
        }
        const res = clipboard.yank(
            self.allocator,
            preview,
            &self.config.clipboard,
            null,
            &self.clipboard_output_queue,
            1,
        ) catch |err| switch (err) {
            error.SelectionTooLarge => return .{ .err = .{ .message = "Selection exceeds clipboard limit (102400 bytes)" } },
            error.ClipboardDisabled => return .{ .err = .{ .message = "Clipboard is disabled" } },
            error.ClipboardUnsupported => return .{ .err = .{ .message = "Clipboard unsupported in this terminal" } },
            else => return .{ .err = .{ .message = @errorName(err) } },
        };

        const is_truncated = (row.payload_length > row.payload_display_len);
        var msg_buf: [80]u8 = undefined;
        const msg = if (is_truncated)
            (std.fmt.bufPrint(&msg_buf, "Yanked payload preview (truncated: {d}/{d} bytes)", .{ row.payload_display_len, row.payload_length }) catch "Yanked payload preview (truncated)")
        else switch (res) {
            .immediate => (std.fmt.bufPrint(&msg_buf, "Yanked {d} bytes", .{preview.len}) catch "Yanked"),
            .queued => (std.fmt.bufPrint(&msg_buf, "Yank queued: {d} bytes", .{preview.len}) catch "Yank queued"),
        };
        self.status_message = std.fmt.bufPrint(&self.diag_msg_buf, "{s}", .{msg}) catch "Yanked";
        return .{ .ok = self.status_message.? };
    }

    pub fn toggleRawDisplay(self: *App) @import("command.zig").CommandResult {
        if (self.active_tab == .proxy) {
            self.proxy_response_show_raw = !self.proxy_response_show_raw;
            self.updateProxyResponseView();
            const is_raw = self.proxy_response_show_raw;
            return .{ .ok = if (is_raw) "Raw display enabled" else "Decoded display enabled" };
        } else if (self.active_tab == .repeater) {
            self.repeater_response_show_raw = !self.repeater_response_show_raw;
            self.updateRepeaterResponseView();
            const is_raw = self.repeater_response_show_raw;
            return .{ .ok = if (is_raw) "Raw display enabled" else "Decoded display enabled" };
        } else {
            return .{ .err = .{ .message = "Raw toggle only applies to response panes" } };
        }
    }

    pub fn getProxyResponseBadge(self: *const App) ?[]const u8 {
        if (self.proxy_is_decoded and !self.proxy_response_show_raw and self.proxy_decoded_header_len > 0) {
            return self.proxy_decoded_header_buf[0..self.proxy_decoded_header_len];
        }
        return null;
    }

    pub fn getRepeaterResponseBadge(self: *const App) ?[]const u8 {
        if (self.repeater_is_decoded and !self.repeater_response_show_raw and self.repeater_decoded_header_len > 0) {
            return self.repeater_decoded_header_buf[0..self.repeater_decoded_header_len];
        }
        return null;
    }

    pub fn getVisibleEvents(self: *const App) []const Event {
        if (self.active_filter != null) {
            return self.visible_events.items;
        }
        return self.events.items;
    }

    pub fn getVisibleCount(self: *const App) usize {
        if (self.active_filter != null) {
            return self.visible_exchange_ids.items.len;
        }
        return self.events.items.len;
    }

    pub fn getSelectedEvent(self: *const App) ?*const Event {
        if (self.active_filter != null) {
            if (self.visible_events.items.len == 0 or self.selected_index >= self.visible_events.items.len) return null;
            return &self.visible_events.items[self.selected_index];
        }
        if (self.events.items.len == 0 or self.selected_index >= self.events.items.len) return null;
        return &self.events.items[self.selected_index];
    }

    pub fn getSelectedExchangeId(self: *const App) ?u64 {
        if (self.getSelectedEvent()) |ev| return ev.id;
        return null;
    }

    fn getSelectedHeldExchangeId(self: *const App) ?u64 {
        const ctrl = self.intercept_controller orelse return null;
        if (ctrl.queue.len == 0) return null;
        const idx = @min(ctrl.selected_queue_index, ctrl.queue.len - 1);
        const held = ctrl.queue.peek(idx) orelse return null;
        return held.request.exchange_id;
    }

    /// Proxy detail panes follow the active list mode: the held queue in
    /// queue mode (legacy event fallback only when no controller is attached
    /// for standalone rendering/tests), or the captured-history selection.
    fn getProxySelectedExchangeId(self: *const App) ?u64 {
        if (self.proxy_list_mode == .history) return self.getSelectedExchangeId();
        if (self.intercept_controller != null) return self.getSelectedHeldExchangeId();
        return self.getSelectedExchangeId();
    }

    fn filterSessionItem(self: *const App, ev: *const Event) filter_mod.SessionItem {
        if (!ev.isConnectMethod()) {
            if (self.session_store) |store| {
                if (store.get(ev.id)) |ex| {
                    return filter_mod.SessionItem.fromExchange(ex);
                }
            }
        }
        return filter_mod.SessionItem.fromEvent(ev);
    }

    fn currentFilterSelectionKey(self: *const App) ?EventKey {
        const vis = self.getVisibleEvents();
        if (self.selected_index < vis.len) return EventKey.fromEvent(&vis[self.selected_index]);
        return null;
    }

    fn replaceActiveFilter(self: *App, replacement: ?filter_mod.CompiledFilter) void {
        const prev_key = self.currentFilterSelectionKey();
        if (self.active_filter) |*f| f.deinit();
        self.active_filter = replacement;
        self.triggerFilterRebuildWithPrev(prev_key);
    }

    pub fn triggerFilterRebuild(self: *App) void {
        self.triggerFilterRebuildWithPrev(self.currentFilterSelectionKey());
    }

    fn triggerFilterRebuildWithPrev(self: *App, prev_key: ?EventKey) void {
        self.filter_rebuild_prev_selected = prev_key;

        self.filter_generation +%= 1;
        self.filter_rebuild_generation = self.filter_generation;
        self.filter_rebuild_candidate.clearRetainingCapacity();
        self.filter_rebuild_idx = 0;
        self.filter_total_sessions = self.events.items.len;

        if (self.events.items.len == 0) {
            self.visible_exchange_ids.clearRetainingCapacity();
            self.visible_events.clearRetainingCapacity();
            self.filter_rebuild_in_progress = false;
            self.selected_index = 0;
            self.clearProxyViewers();
            return;
        }

        self.filter_rebuild_in_progress = true;
        self.stepFilterRebuild();
    }

    pub fn stepFilterRebuild(self: *App) void {
        if (!self.filter_rebuild_in_progress) return;
        if (self.filter_rebuild_generation != self.filter_generation) return;

        const max_batch: usize = 2048;
        const total = self.events.items.len;
        const end_idx = @min(self.filter_rebuild_idx + max_batch, total);

        for (self.events.items[self.filter_rebuild_idx..end_idx]) |*ev| {
            if (self.active_filter) |*f| {
                const item = self.filterSessionItem(ev);
                if (item.matches(f)) {
                    self.filter_rebuild_candidate.append(EventKey.fromEvent(ev)) catch {};
                }
            } else {
                self.filter_rebuild_candidate.append(EventKey.fromEvent(ev)) catch {};
            }
        }

        self.filter_rebuild_idx = end_idx;

        if (end_idx >= total) {
            self.finishFilterRebuild();
        }
    }

    pub fn finishFilterRebuild(self: *App) void {
        self.filter_rebuild_in_progress = false;
        const prev_key = self.filter_rebuild_prev_selected;

        if (self.active_filter == null) {
            self.visible_exchange_ids.clearRetainingCapacity();
            self.visible_events.clearRetainingCapacity();
            if (prev_key) |pk| {
                for (self.events.items, 0..) |*ev, i| {
                    if (EventKey.eql(EventKey.fromEvent(ev), pk)) {
                        self.selected_index = i;
                        self.reloadProxySelectedExchange();
                        return;
                    }
                }
            }
            if (self.events.items.len > 0 and self.selected_index >= self.events.items.len) {
                self.selected_index = self.events.items.len - 1;
            }
            self.reloadProxySelectedExchange();
            return;
        }

        self.visible_exchange_ids.clearRetainingCapacity();
        self.visible_exchange_ids.appendSlice(self.filter_rebuild_candidate.items) catch {};

        self.visible_events.clearRetainingCapacity();
        for (self.visible_exchange_ids.items) |key| {
            for (self.events.items) |*ev| {
                if (EventKey.eql(EventKey.fromEvent(ev), key)) {
                    self.visible_events.append(ev.*) catch {};
                    break;
                }
            }
        }

        self.updateSelectionAfterFilter(prev_key);
    }

    pub fn updateSelectionAfterFilter(self: *App, prev_key: ?EventKey) void {
        if (self.visible_exchange_ids.items.len == 0) {
            self.selected_index = 0;
            self.clearProxyViewers();
            return;
        }

        const pk = prev_key orelse {
            self.selected_index = 0;
            self.reloadProxySelectedExchange();
            return;
        };

        // 1. Preserve selection if still visible
        for (self.visible_exchange_ids.items, 0..) |key, i| {
            if (EventKey.eql(key, pk)) {
                self.selected_index = i;
                self.reloadProxySelectedExchange();
                return;
            }
        }

        // 2. Select next higher visible ID (same ID domain preferred)
        for (self.visible_exchange_ids.items, 0..) |key, i| {
            if (key.id > pk.id or (key.id == pk.id and key.is_tunnel == pk.is_tunnel)) {
                self.selected_index = i;
                self.reloadProxySelectedExchange();
                return;
            }
        }

        // 3. Select previous visible item
        self.selected_index = self.visible_exchange_ids.items.len - 1;
        self.reloadProxySelectedExchange();
    }

    pub fn reloadProxySelectedExchange(self: *App) void {
        if (self.getProxySelectedExchangeId()) |ex_id| {
            if (self.session_store) |store| {
                if (store.get(ex_id)) |ex| {
                    self.proxy_request_viewer.setContent(ex.request_raw) catch {};
                    self.loaded_proxy_req_ex_id = ex_id;
                } else {
                    self.proxy_request_viewer.setContent("") catch {};
                    self.loaded_proxy_req_ex_id = null;
                }
            }
            self.loaded_proxy_res_ex_id = ex_id;
            self.updateProxyResponseView();
        } else {
            self.clearProxyViewers();
        }
    }

    pub fn clearProxyViewers(self: *App) void {
        self.loaded_proxy_req_ex_id = null;
        self.loaded_proxy_res_ex_id = null;
        self.proxy_request_viewer.setContent("") catch {};
        self.proxy_response_viewer.setContent("") catch {};
        self.proxy_is_decoded = false;
        self.proxy_decoded_header_len = 0;
        if (self.proxy_decoded_response) |old| {
            self.allocator.free(old);
            self.proxy_decoded_response = null;
        }
    }

    pub fn updateProxyResponseView(self: *App) void {
        const ex_id = self.getProxySelectedExchangeId() orelse {
            self.clearProxyViewers();
            return;
        };
        const store = self.session_store orelse return;
        const ex = store.get(ex_id) orelse {
            self.clearProxyViewers();
            return;
        };

        const raw = ex.response_raw orelse {
            self.proxy_response_viewer.setContent("") catch {};
            self.proxy_is_decoded = false;
            self.proxy_decoded_header_len = 0;
            if (self.proxy_decoded_response) |old| {
                self.allocator.free(old);
                self.proxy_decoded_response = null;
            }
            return;
        };

        if (self.proxy_response_show_raw) {
            self.proxy_response_viewer.setContent(raw) catch {};
            return;
        }

        if (!self.config.decompression.enabled) {
            self.proxy_response_viewer.setContent(raw) catch {};
            self.proxy_is_decoded = false;
            self.proxy_decoded_header_len = 0;
            return;
        }

        const body_offset = @import("../decompress/mod.zig").findHttpBodyOffset(raw) orelse {
            self.proxy_response_viewer.setContent(raw) catch {};
            self.proxy_is_decoded = false;
            self.proxy_decoded_header_len = 0;
            return;
        };
        const headers_part = raw[0..body_offset];
        const body_wire = raw[body_offset..];

        var header_vals: [4][]const u8 = undefined;
        var header_count: usize = 0;
        var line_it = std.mem.splitScalar(u8, headers_part, '\n');
        while (line_it.next()) |line| {
            const trimmed = std.mem.trim(u8, line, " \r\t");
            if (trimmed.len >= 17 and std.ascii.eqlIgnoreCase(trimmed[0..17], "content-encoding:")) {
                if (header_count < 4) {
                    header_vals[header_count] = std.mem.trim(u8, trimmed[17..], " \t");
                    header_count += 1;
                }
            }
        }

        if (header_count == 0) {
            self.proxy_response_viewer.setContent(raw) catch {};
            self.proxy_is_decoded = false;
            self.proxy_decoded_header_len = 0;
            return;
        }

        const parse_res = @import("../decompress/mod.zig").parseContentEncoding(header_vals[0..header_count]) catch |err| {
            self.proxy_response_viewer.setContent(raw) catch {};
            self.proxy_is_decoded = false;
            self.proxy_decoded_header_len = 0;
            self.status_message = @errorName(err);
            return;
        };

        if (parse_res.reverse_count == 0) {
            self.proxy_response_viewer.setContent(raw) catch {};
            self.proxy_is_decoded = false;
            self.proxy_decoded_header_len = 0;
            return;
        }

        if (ex.response_truncated) {
            self.proxy_response_viewer.setContent(raw) catch {};
            self.proxy_is_decoded = false;
            self.proxy_decoded_header_len = 0;
            self.status_message = "Cannot decode a truncated response";
            return;
        }

        if (body_wire.len > self.config.decompression.max_input_bytes) {
            self.proxy_response_viewer.setContent(raw) catch {};
            self.proxy_is_decoded = false;
            self.proxy_decoded_header_len = 0;
            self.status_message = "OutputLimitExceeded";
            return;
        }

        var body_digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(body_wire, &body_digest, .{});
        const coding_digest = @import("../decompress/mod.zig").computeCodingDigest(parse_res.getCodings());
        const key = @import("../decompress/mod.zig").DecodeKey{
            .exchange_id = ex_id,
            .body_digest = body_digest,
            .coding_digest = coding_digest,
        };

        if (self.decompression_cache.get(key)) |cached| {
            self.applyDecodedResponseToProxy(headers_part, cached.bytes, parse_res.getCodings());
            return;
        }

        self.proxy_response_viewer.setContent(raw) catch {};
        self.proxy_is_decoded = false;
        self.proxy_decoded_header_len = 0;

        if (self.decompression_service) |svc| {
            self.active_decode_generation += 1;
            const limits = @import("../decompress/mod.zig").DecodeLimits{
                .max_input_bytes = self.config.decompression.max_input_bytes,
                .max_output_bytes = self.config.decompression.max_output_bytes,
                .max_expansion_ratio = self.config.decompression.max_expansion_ratio,
            };
            _ = svc.submit(
                key,
                self.active_decode_generation,
                body_wire,
                parse_res.getReverseCodings(),
                limits,
            ) catch {};
        }
    }

    fn clearRepeaterDecodedState(self: *App) void {
        self.repeater_is_decoded = false;
        self.repeater_decoded_header_len = 0;
        if (self.repeater_decoded_response) |old| {
            self.allocator.free(old);
            self.repeater_decoded_response = null;
        }
    }

    fn clearRepeaterRenderedResponse(self: *App) void {
        if (self.repeater_rendered_response) |old| {
            self.allocator.free(old);
            self.repeater_rendered_response = null;
        }
    }

    fn setRepeaterViewerContent(self: *App, base: []const u8) void {
        self.clearRepeaterRenderedResponse();
        var display = base;
        if (base.len > 0 and !self.repeater_response_show_raw) {
            if (self.repeater_manager) |mgr| {
                if (mgr.getSelectedTab()) |tab| {
                    if (tab.render_mode) {
                        if (@import("views/repeater_response.zig").formatResponseText(self.allocator, base) catch null) |formatted| {
                            self.repeater_rendered_response = formatted;
                            display = formatted;
                        }
                    }
                }
            }
        }
        self.repeater_response_viewer.setContent(display) catch {};
        self.repeater_response_viewer.setSyntax(.http);
    }

    fn syncRepeaterResponseView(self: *App) void {
        const mgr = self.repeater_manager orelse return;
        const tab = mgr.getSelectedTab() orelse return;
        self.loaded_rep_res_id = tab.id;
        self.loaded_rep_res_gen = tab.generation;
        self.loaded_rep_res_rev = tab.response_revision;
        self.updateRepeaterResponseView();
    }

    fn repeaterDisplayText(self: *const App) []const u8 {
        const mgr = self.repeater_manager orelse return "";
        const tab = mgr.getSelectedTab() orelse return "";
        const resp = tab.response orelse return "";
        if (self.repeater_response_show_raw) return resp.raw;
        if (self.repeater_rendered_response) |buf| return buf;
        if (self.repeater_is_decoded) {
            if (self.repeater_decoded_response) |buf| return buf;
        }
        return resp.raw;
    }

    fn repeaterDisplayOverride(self: *const App) ?[]const u8 {
        if (self.active_tab != .repeater) return null;
        if (self.repeater_response_show_raw) return null;
        if (self.repeater_rendered_response) |buf| return buf;
        if (self.repeater_is_decoded) return self.repeater_decoded_response;
        return null;
    }

    pub fn updateRepeaterResponseView(self: *App) void {
        const mgr = self.repeater_manager orelse return;
        const tab = mgr.getSelectedTab() orelse return;
        self.repeater_find_match = null;
        const resp = tab.response orelse {
            self.setRepeaterViewerContent("");
            self.clearRepeaterDecodedState();
            return;
        };

        const raw = resp.raw;

        if (self.repeater_response_show_raw) {
            self.setRepeaterViewerContent(raw);
            return;
        }

        if (!self.config.decompression.enabled) {
            self.setRepeaterViewerContent(raw);
            self.clearRepeaterDecodedState();
            return;
        }

        const body_offset = @import("../decompress/mod.zig").findHttpBodyOffset(raw) orelse {
            self.setRepeaterViewerContent(raw);
            self.clearRepeaterDecodedState();
            return;
        };
        const headers_part = raw[0..body_offset];
        const body_wire = raw[body_offset..];

        var header_vals: [4][]const u8 = undefined;
        var header_count: usize = 0;
        var line_it = std.mem.splitScalar(u8, headers_part, '\n');
        while (line_it.next()) |line| {
            const trimmed = std.mem.trim(u8, line, " \r\t");
            if (trimmed.len >= 17 and std.ascii.eqlIgnoreCase(trimmed[0..17], "content-encoding:")) {
                if (header_count < 4) {
                    header_vals[header_count] = std.mem.trim(u8, trimmed[17..], " \t");
                    header_count += 1;
                }
            }
        }

        if (header_count == 0) {
            self.setRepeaterViewerContent(raw);
            self.clearRepeaterDecodedState();
            return;
        }

        const parse_res = @import("../decompress/mod.zig").parseContentEncoding(header_vals[0..header_count]) catch |err| {
            self.setRepeaterViewerContent(raw);
            self.clearRepeaterDecodedState();
            self.status_message = @errorName(err);
            return;
        };

        if (parse_res.reverse_count == 0) {
            self.setRepeaterViewerContent(raw);
            self.clearRepeaterDecodedState();
            return;
        }

        if (resp.truncated) {
            self.setRepeaterViewerContent(raw);
            self.clearRepeaterDecodedState();
            self.status_message = "Cannot decode a truncated response";
            return;
        }

        if (body_wire.len > self.config.decompression.max_input_bytes) {
            self.setRepeaterViewerContent(raw);
            self.clearRepeaterDecodedState();
            self.status_message = "OutputLimitExceeded";
            return;
        }

        const pseudo_ex_id = (@as(u64, 1) << 63) | @as(u64, tab.id);
        var body_digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(body_wire, &body_digest, .{});
        const coding_digest = @import("../decompress/mod.zig").computeCodingDigest(parse_res.getCodings());
        const key = @import("../decompress/mod.zig").DecodeKey{
            .exchange_id = pseudo_ex_id,
            .body_digest = body_digest,
            .coding_digest = coding_digest,
        };

        if (self.decompression_cache.get(key)) |cached| {
            self.applyDecodedResponseToRepeater(headers_part, cached.bytes, parse_res.getCodings());
            return;
        }

        self.setRepeaterViewerContent(raw);
        self.clearRepeaterDecodedState();

        if (self.decompression_service) |svc| {
            self.active_decode_generation += 1;
            const limits = @import("../decompress/mod.zig").DecodeLimits{
                .max_input_bytes = self.config.decompression.max_input_bytes,
                .max_output_bytes = self.config.decompression.max_output_bytes,
                .max_expansion_ratio = self.config.decompression.max_expansion_ratio,
            };
            _ = svc.submit(
                key,
                self.active_decode_generation,
                body_wire,
                parse_res.getReverseCodings(),
                limits,
            ) catch {};
        }
    }

    fn readableResponseCopy(self: *App, raw: []const u8, truncated: bool) ![]u8 {
        if (self.config.decompression.enabled and !truncated) {
            if (@import("../decompress/mod.zig").findHttpBodyOffset(raw)) |body_offset| {
                const headers_part = raw[0..body_offset];
                const body_wire = raw[body_offset..];
                if (body_wire.len <= self.config.decompression.max_input_bytes) {
                    var header_vals: [4][]const u8 = undefined;
                    var header_count: usize = 0;
                    var line_it = std.mem.splitScalar(u8, headers_part, '\n');
                    while (line_it.next()) |line| {
                        const trimmed = std.mem.trim(u8, line, " \r\t");
                        if (trimmed.len >= 17 and std.ascii.eqlIgnoreCase(trimmed[0..17], "content-encoding:")) {
                            if (header_count < 4) {
                                header_vals[header_count] = std.mem.trim(u8, trimmed[17..], " \t");
                                header_count += 1;
                            }
                        }
                    }
                    if (header_count > 0) {
                        if (@import("../decompress/mod.zig").parseContentEncoding(header_vals[0..header_count])) |parse_res| {
                            if (parse_res.reverse_count > 0) {
                                const limits = @import("../decompress/mod.zig").DecodeLimits{
                                    .max_input_bytes = self.config.decompression.max_input_bytes,
                                    .max_output_bytes = self.config.decompression.max_output_bytes,
                                    .max_expansion_ratio = self.config.decompression.max_expansion_ratio,
                                };
                                const decoded = @import("../decompress/mod.zig").decodePipeline(
                                    self.allocator,
                                    body_wire,
                                    parse_res.getReverseCodings(),
                                    limits,
                                    null,
                                    null,
                                ) catch null;
                                if (decoded) |d_val| {
                                    var d = d_val;
                                    defer d.deinit();
                                    const full = try self.allocator.alloc(u8, headers_part.len + d.bytes.len);
                                    @memcpy(full[0..headers_part.len], headers_part);
                                    @memcpy(full[headers_part.len..], d.bytes);
                                    return full;
                                }
                            }
                        } else |_| {}
                    }
                }
            }
        }
        return self.allocator.dupe(u8, raw);
    }

    fn readableHistoryResponse(self: *App, tab: *const @import("../repeater/model.zig").RepeaterTab, display_idx: usize) ![]u8 {
        if (display_idx == 0 or display_idx > tab.history.items.len) return error.DiffIndexOutOfRange;
        const actual = tab.history.items.len - display_idx;
        const rec = &tab.history.items[actual];
        const resp = rec.response orelse return error.DiffNeedsResponses;
        return self.readableResponseCopy(resp.raw, resp.truncated);
    }

    fn applyDecodedResponseToProxy(
        self: *App,
        headers_part: []const u8,
        decoded_body: []const u8,
        codings: []const @import("../decompress/mod.zig").ContentCoding,
    ) void {
        const full = self.allocator.alloc(u8, headers_part.len + decoded_body.len) catch return;
        @memcpy(full[0..headers_part.len], headers_part);
        @memcpy(full[headers_part.len..], decoded_body);

        if (self.proxy_decoded_response) |old| {
            self.allocator.free(old);
        }
        self.proxy_decoded_response = full;

        var codings_buf: [32]u8 = undefined;
        const codings_str = @import("../decompress/mod.zig").formatCodingsUpper(&codings_buf, codings);
        const badge = std.fmt.bufPrint(&self.proxy_decoded_header_buf, "Decoded {s} · DISPLAY ONLY", .{codings_str}) catch "Decoded · DISPLAY ONLY";
        self.proxy_decoded_header_len = badge.len;
        self.proxy_is_decoded = true;

        if (!self.proxy_response_show_raw) {
            self.proxy_response_viewer.setContent(full) catch {};
        }
    }

    fn applyDecodedResponseToRepeater(
        self: *App,
        headers_part: []const u8,
        decoded_body: []const u8,
        codings: []const @import("../decompress/mod.zig").ContentCoding,
    ) void {
        const full = self.allocator.alloc(u8, headers_part.len + decoded_body.len) catch return;
        @memcpy(full[0..headers_part.len], headers_part);
        @memcpy(full[headers_part.len..], decoded_body);

        if (self.repeater_decoded_response) |old| {
            self.allocator.free(old);
        }
        self.repeater_decoded_response = full;

        var codings_buf: [32]u8 = undefined;
        const codings_str = @import("../decompress/mod.zig").formatCodingsUpper(&codings_buf, codings);
        const badge = std.fmt.bufPrint(&self.repeater_decoded_header_buf, "Decoded {s} · DISPLAY ONLY", .{codings_str}) catch "Decoded · DISPLAY ONLY";
        self.repeater_decoded_header_len = badge.len;
        self.repeater_is_decoded = true;

        if (!self.repeater_response_show_raw) {
            self.setRepeaterViewerContent(full);
        }
    }

    fn applyOneShotDecodedResponse(
        self: *App,
        exchange_id: u64,
        decoded_bytes: []const u8,
        codings: []const @import("../decompress/mod.zig").ContentCoding,
    ) void {
        if ((exchange_id & (@as(u64, 1) << 63)) != 0) {
            const tab_id: u32 = @truncate(exchange_id);
            if (self.repeater_manager) |mgr| {
                if (mgr.getSelectedTab()) |tab| {
                    if (tab.id == tab_id) {
                        if (tab.response) |*resp| {
                            if (@import("../decompress/mod.zig").findHttpBodyOffset(resp.raw)) |offset| {
                                self.applyDecodedResponseToRepeater(resp.raw[0..offset], decoded_bytes, codings);
                            }
                        }
                    }
                }
            }
        } else {
            if (self.getSelectedExchangeId() == exchange_id) {
                if (self.session_store) |store| {
                    if (store.get(exchange_id)) |ex| {
                        if (ex.response_raw) |raw| {
                            if (@import("../decompress/mod.zig").findHttpBodyOffset(raw)) |offset| {
                                self.applyDecodedResponseToProxy(raw[0..offset], decoded_bytes, codings);
                            }
                        }
                    }
                }
            }
        }
    }

    fn refreshVisibleResponseAfterDecode(self: *App, exchange_id: u64) void {
        if ((exchange_id & (@as(u64, 1) << 63)) != 0) {
            const tab_id: u32 = @truncate(exchange_id);
            if (self.repeater_manager) |mgr| {
                if (mgr.getSelectedTab()) |tab| {
                    if (tab.id == tab_id) {
                        self.updateRepeaterResponseView();
                    }
                }
            }
        } else {
            if (self.getSelectedExchangeId() == exchange_id) {
                self.updateProxyResponseView();
            }
        }
    }

    pub fn handleDecompressionCompletion(self: *App, result: @import("../decompress/mod.zig").DecodeResult) void {
        var res = result;
        defer res.deinit();

        if (self.decompression_service) |svc| {
            if (svc.isGenerationStale(res.generation)) return;
        }

        if (res.result) |*decoded| {
            const cached = self.decompression_cache.put(res.key, decoded.*) catch false;
            if (cached) {
                res.result = error.Cancelled;
                self.refreshVisibleResponseAfterDecode(res.key.exchange_id);
            } else {
                self.applyOneShotDecodedResponse(res.key.exchange_id, decoded.bytes, decoded.codings_removed);
            }
        } else |err| {
            self.status_message = @errorName(err);
            self.refreshVisibleResponseAfterDecode(res.key.exchange_id);
        }
    }

    // Switch workspaces while keeping focus on a pane that actually exists in
    // the destination workspace. Repeater has only Request and Response.
    pub fn setActiveTab(self: *App, tab: Tab) void {
        if (tab != self.active_tab) {
            if (tab == .docs and self.docs_previous_tab == null) {
                self.docs_previous_tab = self.active_tab;
            }
        }
        self.active_tab = tab;
        self.help_overlay = null;
        if (tab == .repeater and self.focus_ring.active() == .history) {
            self.focus_ring.set(.request);
        }
    }

    fn cycleFocus(self: *App, backwards: bool) void {
        switch (self.active_tab) {
            .proxy => if (backwards) self.focus_ring.prev() else self.focus_ring.next(),
            .repeater => switch (self.focus_ring.active()) {
                .request => self.focus_ring.set(.response),
                .response, .history => self.focus_ring.set(.request),
            },
            .fuzzer => {
                if (self.fuzzer_controller) |ctrl| {
                    const is_compact = (self.terminal.cols < self.config.ui.compact_width or self.terminal.rows < 12);
                    if (is_compact) {
                        if (backwards) ctrl.model.cycleCompactBackward() else ctrl.model.cycleCompactForward();
                    } else {
                        ctrl.model.cycleFocus(backwards);
                    }
                }
            },
            else => {},
        }
    }

    fn moveFocus(self: *App, direction: enum { left, right, up, down }) void {
        switch (self.active_tab) {
            .proxy => switch (direction) {
                .left => self.focus_ring.focusLeft(),
                .right => self.focus_ring.focusRight(),
                .up => self.focus_ring.focusUp(),
                .down => self.focus_ring.focusDown(),
            },
            .repeater => switch (direction) {
                .left => self.focus_ring.set(.request),
                .right => self.focus_ring.set(.response),
                .up, .down => {},
            },
            .fuzzer => {
                if (self.fuzzer_controller) |ctrl| {
                    if (ctrl.model.active_pane == .payload_config and (direction == .left or direction == .right)) {
                        if (direction == .left) {
                            ctrl.cycleFieldBackward() catch {};
                        } else {
                            ctrl.cycleFieldForward() catch {};
                        }
                        return;
                    }
                    const is_compact = (self.terminal.cols < self.config.ui.compact_width or self.terminal.rows < 12);
                    if (is_compact) {
                        switch (direction) {
                            .right, .down => ctrl.model.cycleCompactForward(),
                            .left, .up => ctrl.model.cycleCompactBackward(),
                        }
                    } else {
                        ctrl.model.moveFocus(switch (direction) {
                            .left => .left,
                            .right => .right,
                            .up => .up,
                            .down => .down,
                        });
                    }
                }
            },
            else => {},
        }
    }

    pub fn getWorkspaceLabel(self: *App) []const u8 {
        if (self.active_tab == .repeater) {
            const inst = if (self.repeater_manager) |mgr| mgr.selected_index + 1 else 1;
            const tot = if (self.repeater_manager) |mgr| mgr.tabs.items.len else 1;
            return std.fmt.bufPrint(&self.workspace_label_buf, "REPEATER {d}/{d}", .{ inst, tot }) catch "REPEATER";
        }
        if (self.active_tab == .fuzzer) {
            return "FUZZER";
        }
        return self.active_tab.actionLabel();
    }

    /// Deprecated (Spec 510 §8, BUG-29): the SIGHUP flag now has a single
    /// owner in main.zig, which reloads the resolved file transactionally.
    /// This app-side path reloaded *defaults* (null config path) and starved
    /// main's reload. Kept only for manual/test use; do not wire it back into
    /// the tick loop.
    pub fn triggerReload(self: *App) void {
        const ctx = @import("../config/mod.zig").ReloadContext{
            .current_session_count = if (self.session_store) |s| s.len else 0,
            .current_held_intercept_count = if (self.intercept_controller) |c| c.queue.len else 0,
            .current_repeater_tabs_count = if (self.repeater_manager) |r| r.tabs.items.len else 0,
            .max_history_in_any_tab = 0,
            .current_connections = if (self.listener) |l| l.activeConnectionCount() else 0,
            .current_ca_cert_path = self.config.tls.ca_cert_path,
            .current_ca_key_path = self.config.tls.ca_key_path,
            .current_host = self.config.proxy.host,
            .current_port = self.port,
        };

        const res = @import("../config/mod.zig").prepareReload(self.allocator, null, .{}, ctx);
        switch (res) {
            .ok => |*cand| {
                const c = cand.*;
                self.config.deinit();
                self.config = c.config;
                self.scope.deinit();
                self.scope = @import("../scope/mod.zig").Scope.initFromConfig(self.allocator, self.config.scope) catch @import("../scope/mod.zig").Scope.init(self.allocator);
                self.decompression_cache.setCapacity(self.config.decompression.cache_bytes);
                _ = self.applyKeybindingConfig(self.config.keybindings);
                self.status_message = "Configuration reloaded";
            },
            .err => |msg| {
                self.status_message = msg;
            },
        }
    }

    pub fn tick(self: *App) void {
        self.pruneHeldEditors();
        // Spec 510 §8 (BUG-29): the SIGHUP flag has exactly one owner — main.
        // App.tick used to consume it here and call triggerReload() with a
        // null config path, reloading defaults instead of the file and
        // starving main's transactional reload. Do not re-add a second
        // consumer.
        if (self.filter_rebuild_in_progress) {
            self.stepFilterRebuild();
        }
        if (self.decompression_service) |svc| {
            while (svc.pollCompletion()) |res| {
                self.handleDecompressionCompletion(res);
            }
        }
        if (self.repeater_manager) |mgr| {
            mgr.tick();
        }
        if (self.export_manager.pollOutcome()) |oc| {
            defer oc.deinit(self.allocator);
            if (self.export_status_buf) |old| self.allocator.free(old);
            self.export_status_buf = self.allocator.dupe(u8, oc.message) catch null;
            self.status_message = self.export_status_buf;
        }
        if (self.fuzzer_controller) |ctrl| {
            ctrl.tick();
            if (ctrl.pollIndexing()) |err| {
                self.status_message = @errorName(err);
            }
        }
    }

    pub fn upsertEvent(self: *App, event: Event) !void {
        // Spec 510 §5 (BUG-27): CONNECT tunnels (id = connection id) and HTTP
        // exchanges (id = store id) come from two different monotonic
        // domains. Merging by id alone let one kind overwrite the other's
        // rows; key by (id, kind) instead.
        const incoming_tunnel = event.isConnectMethod();
        var found = false;
        var was_intercepted = false;
        for (self.events.items) |*existing| {
            if (existing.id == event.id and existing.isConnectMethod() == incoming_tunnel) {
                was_intercepted = (existing.state == .intercepted);
                existing.* = event;
                found = true;
                break;
            }
        }
        if (!found) {
            try self.events.append(event);

            // Spec 510 §6 (BUG-27): the TUI list must be bounded like the
            // SessionStore (history.max_exchanges). Without this the list grew
            // forever while the store evicted, leaving selectable ghost rows.
            const cap: usize = if (self.config.history.max_exchanges > 0)
                self.config.history.max_exchanges
            else
                10000;
            if (self.events.items.len > cap) {
                _ = self.events.orderedRemove(0);
                if (self.selected_index > 0) self.selected_index -= 1;
            }
        }

        if (!was_intercepted and event.state == .intercepted and self.proxy_list_mode == .history) {
            if (self.intercept_controller) |ctrl| {
                if (ctrl.queue.len > 0) {
                    ctrl.selected_queue_index = ctrl.queue.len - 1;
                    self.proxy_list_mode = .queue;
                    self.scroll_offset = 0;
                    self.panes[0].scroll_offset = 0;
                    self.reloadProxySelectedExchange();
                }
            }
        }

        self.pruneHeldEditors();

        if (self.active_filter != null) {
            self.triggerFilterRebuild();
        }
        if (self.picker.active) {
            self.refreshPicker();
        }
    }

    /// Spec 506 §3: clears intercept-session state without touching captured
    /// history — held editors, intercept mode, held-pane focus, and the stale
    /// held-request viewers. Called on every intercept toggle in both
    /// directions so the Proxy tab never shows a queue that no longer exists.
    fn resetInterceptSession(self: *App) void {
        self.clearHeldEditors();
        self.editor_g_pending = false;

        if (self.mode == .intercept) self.mode = .normal;
        if (self.intercept_controller) |ctrl| {
            ctrl.selected_queue_index = 0;
        }
        if (self.active_tab == .proxy) {
            self.focus_ring.set(.history);
            self.clearProxyViewers();
            self.loaded_proxy_req_ex_id = null;
            self.loaded_proxy_res_ex_id = null;
            self.proxy_is_decoded = false;
            if (self.proxy_decoded_response) |buf| {
                self.allocator.free(buf);
                self.proxy_decoded_response = null;
            }
        }
    }

    /// Spec 507: closes the Docs workspace and restores the previous tab.
    fn closeDocs(self: *App) void {
        self.docs_open = false;
        self.docs_topic = null;
        self.docs_scroll_offset = 0;
        const prev = self.docs_previous_tab orelse .proxy;
        self.docs_previous_tab = null;
        if (self.active_tab == .docs) {
            self.setActiveTab(prev);
        }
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

    pub fn getActionContext(self: *const App) @import("command.zig").ActionContext {
        const held_len = if (self.intercept_controller) |ctrl| ctrl.queue.len else 0;
        const has_held = (held_len > 0);
        const editable = if (self.intercept_controller) |ctrl| blk: {
            if (ctrl.queue.len > 0) {
                const idx = @min(ctrl.selected_queue_index, ctrl.queue.len - 1);
                if (ctrl.queue.peek(idx)) |h| {
                    if (@import("editor/mod.zig").checkEligibility(h.request.raw)) |_| {
                        break :blk true;
                    } else |_| {
                        break :blk false;
                    }
                }
            }
            break :blk false;
        } else false;
        const sends = if (self.repeater_manager) |mgr| blk: {
            if (mgr.getSelectedTab()) |tab| {
                var count: usize = 0;
                for (tab.history.items) |rec| {
                    if (rec.response != null) count += 1;
                }
                break :blk count;
            }
            break :blk @as(usize, 0);
        } else 0;
        const has_dirty = if (self.repeater_manager) |mgr| blk: {
            for (mgr.tabs.items) |tab| {
                if (tab.dirty) break :blk true;
            }
            break :blk false;
        } else false;

        const fuzzer_st = if (self.fuzzer_controller) |c| c.model.state else .draft;

        return .{
            .workspace = self.active_tab,
            .is_response_pane = (self.focus_ring.active() == .response),
            .held_queue_len = held_len,
            .has_held_request = has_held,
            .held_request_editable = editable,
            .intercept_enabled = if (self.intercept_controller) |ctrl| ctrl.enabled else false,
            .has_captured_request = (self.events.items.len > 0),
            .repeater_successful_sends = sends,
            .repeater_has_dirty_tabs = has_dirty,
            .fuzzer_state = fuzzer_st,
            .filter_active = (self.active_filter != null),
            .filter_term_count = if (self.active_filter) |f| f.terms.len else 0,
            .scope_include_count = self.scope.includes.len,
            .scope_exclude_count = self.scope.excludes.len,
        };
    }

    fn parseRequestLineForEvent(raw: []const u8, ev: *Event) void {
        const line_end = std.mem.indexOfAny(u8, raw, "\r\n") orelse raw.len;
        const line = raw[0..line_end];
        const sp1 = std.mem.indexOfScalar(u8, line, ' ') orelse return;
        ev.setMethod(line[0..sp1]);
        const rest = line[sp1 + 1 ..];
        const sp2 = std.mem.indexOfScalar(u8, rest, ' ') orelse rest.len;
        var target = rest[0..sp2];
        if (std.mem.indexOf(u8, target, "://")) |s_end| {
            const after = target[s_end + 3 ..];
            if (std.mem.indexOfScalar(u8, after, '/')) |slash| {
                target = after[slash..];
            } else {
                target = "/";
            }
        }
        ev.setPath(target);
    }

    fn bodyLengthForEvent(raw: []const u8) u64 {
        if (std.mem.indexOf(u8, raw, "\r\n\r\n")) |idx| return raw.len - (idx + 4);
        if (std.mem.indexOf(u8, raw, "\n\n")) |idx| return raw.len - (idx + 2);
        return 0;
    }

    fn contentTypeForEvent(raw: []const u8) ?[]const u8 {
        const header_end = std.mem.indexOf(u8, raw, "\r\n\r\n") orelse (std.mem.indexOf(u8, raw, "\n\n") orelse raw.len);
        const first_nl = std.mem.indexOfScalar(u8, raw[0..header_end], '\n') orelse return null;
        var i = first_nl + 1;
        while (i < header_end) {
            const next_nl = std.mem.indexOfScalarPos(u8, raw[0..header_end], i, '\n') orelse header_end;
            var line = raw[i..next_nl];
            if (line.len > 0 and line[line.len - 1] == '\r') line = line[0 .. line.len - 1];
            i = if (next_nl < header_end) next_nl + 1 else header_end;
            const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
            const name = std.mem.trim(u8, line[0..colon], " \t");
            if (std.ascii.eqlIgnoreCase(name, "Content-Type")) {
                return std.mem.trim(u8, line[colon + 1 ..], " \t");
            }
        }
        return null;
    }

    fn runHarImport(self: *App, path: []const u8, force: bool) @import("command.zig").CommandResult {
        if (self.filter_rebuild_in_progress) {
            return .{ .err = .{ .message = "busy: filter rebuild in progress" } };
        }
        const store = self.session_store orelse return .{ .err = .{ .message = "Session store not initialized" } };
        const imp = @import("../import/mod.zig");
        const limits = imp.HarLimits{
            .max_request_bytes = self.config.history.max_request_bytes,
            .max_response_bytes = self.config.history.max_response_bytes,
        };
        var parsed = imp.har.parseFile(self.allocator, path, limits) catch |err| {
            return .{ .err = .{ .message = imp.har.describeError(err) } };
        };
        defer parsed.deinit();

        const cap: usize = if (self.config.history.max_exchanges > 0) self.config.history.max_exchanges else 10000;
        if (!force and store.len + parsed.entries.len > cap) {
            if (self.pending_import_har_path) |old| {
                self.allocator.free(old);
                self.pending_import_har_path = null;
            }
            self.pending_import_har_path = self.allocator.dupe(u8, path) catch return .{ .err = .{ .message = "Out of memory" } };
            const prompt = std.fmt.bufPrint(
                &self.pending_import_prompt_buf,
                "Import {d} entries and exceed history cap {d}? [y/N]",
                .{ parsed.entries.len, cap },
            ) catch "Import exceeds history cap; continue? [y/N]";
            self.pending_import_prompt_len = prompt.len;
            self.confirmation_modal = .{
                .prompt = self.pending_import_prompt_buf[0..self.pending_import_prompt_len],
                .action = .import_confirm,
            };
            return .{ .needs_confirmation = self.confirmation_modal.? };
        }

        var summary = imp.har.commit(self.allocator, store, &parsed) catch |err| {
            return .{ .err = .{ .message = @errorName(err) } };
        };
        defer summary.deinit();

        for (summary.ids) |id| {
            const rec = store.get(id) orelse continue;
            var ev = @import("../event/event.zig").Event.init();
            ev.id = rec.id;
            ev.timestamp_ns = rec.started_ns;
            if (rec.completed_ns) |comp| {
                if (comp > rec.started_ns) ev.duration_ns = @intCast(comp - rec.started_ns);
            }
            ev.direction = .request;
            ev.state = .forwarded;
            parseRequestLineForEvent(rec.request_raw, &ev);
            ev.setHost(rec.host);
            ev.status = rec.status;
            ev.req_body_len = bodyLengthForEvent(rec.request_raw);
            ev.res_body_len = rec.response_body_size;
            if (rec.response_raw) |resp| {
                if (contentTypeForEvent(resp)) |ct| ev.setContentType(ct);
            }
            self.upsertEvent(ev) catch |err| return .{ .err = .{ .message = @errorName(err) } };
        }

        if (self.pending_import_har_path) |old| {
            self.allocator.free(old);
            self.pending_import_har_path = null;
        }
        self.setActiveTab(.proxy);
        const msg = std.fmt.bufPrint(
            &self.diag_msg_buf,
            "Imported {d} exchanges (skipped {d}, truncated {d}){s}",
            .{ summary.imported, summary.skipped, summary.truncated, if (summary.version_warning) " [HAR 1.1]" else "" },
        ) catch "HAR imported";
        return .{ .ok = msg };
    }

    fn runCurlImport(self: *App, args: []const []const u8) @import("command.zig").CommandResult {
        if (args.len != 1) {
            return .{ .err = .{ .message = "Usage: :import curl '<curl command>' — quote the entire command as one argument" } };
        }
        const imp = @import("../import/mod.zig");
        @memset(&self.diag_msg_buf, 0);
        var req = imp.curl.parse(self.allocator, args[0], &self.diag_msg_buf) catch |err| switch (err) {
            error.OutOfMemory => return .{ .err = .{ .message = "Out of memory" } },
            error.InvalidCurl => {
                const msg = std.mem.sliceTo(&self.diag_msg_buf, 0);
                return .{ .err = .{ .message = if (msg.len > 0) msg else "Invalid curl command" } };
            },
        };
        defer req.deinit(self.allocator);
        const mgr = self.repeater_manager orelse return .{ .err = .{ .message = "Repeater not initialized" } };
        _ = mgr.createWithContent(req.raw, req.scheme, req.port, req.upstream_verify, req.follow_redirects) catch |err| {
            return .{ .err = .{ .message = switch (err) {
                error.TabLimitReached => "Repeater tab limit reached",
                else => @errorName(err),
            } } };
        };
        self.repeater_follow_redirects = req.follow_redirects;
        self.setActiveTab(.repeater);
        return .{ .ok = if (req.compressed_ignored) "Imported curl command to Repeater (--compressed ignored)" else "Imported curl command to Repeater" };
    }

    pub fn executeAction(self: *App, request: @import("command.zig").ActionRequest) @import("command.zig").CommandResult {
        switch (request.id) {
            .workspace_dashboard => {
                self.setActiveTab(.dashboard);
                return .{ .ok = "" };
            },
            .workspace_proxy => {
                self.setActiveTab(.proxy);
                return .{ .ok = "" };
            },
            .workspace_repeater => {
                self.setActiveTab(.repeater);
                return .{ .ok = "" };
            },
            .workspace_fuzzer => {
                self.setActiveTab(.fuzzer);
                return .{ .ok = "" };
            },
            .workspace_settings => {
                self.setActiveTab(.settings);
                return .{ .ok = "" };
            },
            .yank => {
                if (self.active_tab == .repeater) {
                    if (self.repeater_manager) |mgr| {
                        if (mgr.getSelectedTab()) |tab| {
                            if (tab.diff_pair) |*pair| return self.yankDiffResponse(pair);
                        }
                    }
                }
                if (self.getActiveTextPane()) |pane| {
                    if (pane.isVisualActive()) {
                        return self.yankVisualSelection(pane);
                    }
                    return self.yankDocument(pane);
                }
                if (self.active_tab == .fuzzer) {
                    if (self.fuzzer_controller) |ctrl| {
                        if (ctrl.model.active_pane == .results) {
                            return self.yankFuzzerResult();
                        }
                    }
                }
                return .{ .err = .{ .message = "Yank requires a text pane" } };
            },
            .toggle_raw => {
                return self.toggleRawDisplay();
            },
            .focus_next_pane => {
                self.cycleFocus(false);
                return .{ .ok = "" };
            },
            .intercept_toggle => {
                if (self.intercept_controller) |ctrl| {
                    if (self.listener) |l| {
                        if (self.event_ring) |ring| {
                            _ = ctrl.toggle(l, self.session_store, ring);
                            // Spec 506 §3.1/§3.2: the toggle previously left
                            // the app in .intercept mode with the held
                            // request's editor and stale viewers on screen.
                            // Clear intercept-session state in both
                            // directions; captured history is preserved
                            // (only :clear removes it).
                            self.resetInterceptSession();
                            if (ctrl.enabled) {
                                return .{ .ok = "Interception enabled" };
                            }
                            return .{ .ok = "Interception disabled" };
                        }
                    }
                }
                return .{ .err = .{ .message = "Interceptor not initialized" } };
            },
            .intercept_forward => {
                if (self.intercept_controller) |ctrl| {
                    if (ctrl.queue.len == 0) {
                        return .{ .err = .{ .message = "No intercepted request" } };
                    }
                    ctrl.clampSelection();
                    const held_ptr = ctrl.queue.peekMut(ctrl.selected_queue_index) orelse {
                        return .{ .err = .{ .message = "No intercepted request" } };
                    };
                    const ex_id = held_ptr.request.exchange_id;
                    var prepared_opt: ?@import("../http/mod.zig").PreparedRequest = null;
                    var is_modified = false;

                    if (self.held_editors.getPtr(ex_id)) |ed| {
                        const editor_bytes = ed.document.buffer.toOwnedSlice(self.allocator) catch {
                            return .{ .err = .{ .message = "Out of memory" } };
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
                                return .{ .err = .{ .message = msg } };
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
                    }

                    const listener = self.listener orelse return .{ .err = .{ .message = "Listener not initialized" } };
                    const event_ring = self.event_ring orelse return .{ .err = .{ .message = "Event ring not initialized" } };
                    if (prepared_opt) |prep| {
                        _ = ctrl.forwardHeldWithPrepared(prep, listener, self.session_store, event_ring);
                    } else {
                        _ = ctrl.forwardHeld(listener, self.session_store, event_ring);
                    }
                    self.mode = if (ctrl.queue.len > 0) .intercept else .normal;
                    return .{ .ok = "Forwarded request" };
                }
                return .{ .err = .{ .message = "Intercept controller not initialized" } };
            },
            .intercept_drop => {
                if (self.intercept_controller) |ctrl| {
                    if (ctrl.queue.len == 0) return .{ .err = .{ .message = "No intercepted request" } };
                    ctrl.clampSelection();
                    if (ctrl.queue.peek(ctrl.selected_queue_index)) |held| {
                        if (self.held_editors.fetchRemove(held.request.exchange_id)) |kv| {
                            var val = kv.value;
                            val.deinit();
                        }
                    }
                    const listener = self.listener orelse return .{ .err = .{ .message = "Listener not initialized" } };
                    const event_ring = self.event_ring orelse return .{ .err = .{ .message = "Event ring not initialized" } };
                    _ = ctrl.dropHeld(listener, self.session_store, event_ring);
                    self.mode = if (ctrl.queue.len > 0) .intercept else .normal;
                    return .{ .ok = "Dropped request" };
                }
                return .{ .err = .{ .message = "Intercept controller not initialized" } };
            },
            .intercept_forward_all => {
                if (self.intercept_controller) |ctrl| {
                    if (ctrl.queue.len == 0) return .{ .err = .{ .message = "No intercepted request" } };
                    var it = self.held_editors.valueIterator();
                    while (it.next()) |ed| ed.deinit();
                    self.held_editors.clearRetainingCapacity();
                    const listener = self.listener orelse return .{ .err = .{ .message = "Listener not initialized" } };
                    const event_ring = self.event_ring orelse return .{ .err = .{ .message = "Event ring not initialized" } };
                    _ = ctrl.forwardAll(listener, self.session_store, event_ring);
                    self.mode = .normal;
                    return .{ .ok = "Forwarded all held requests" };
                }
                return .{ .err = .{ .message = "Intercept controller not initialized" } };
            },
            .intercept_edit => {
                if (self.active_tab == .repeater) {
                    if (self.focus_ring.active() == .request) {
                        self.mode = .insert;
                    }
                    return .{ .ok = "" };
                }
                if (self.active_tab == .fuzzer) {
                    if (self.fuzzer_controller) |ctrl| {
                        if (ctrl.model.active_pane == .template) {
                            if (ctrl.model.state.isActive()) {
                                return .{ .err = .{ .message = "Pause is not sufficient; cancel the attack before changing configuration" } };
                            }
                            if (ctrl.model.state.isTerminal()) {
                                if (!(ctrl.beforeConfigOrTemplateEdit() catch false)) {
                                    if (ctrl.model.confirmation) |conf| {
                                        return .{ .needs_confirmation = .{
                                            .prompt = conf.prompt,
                                            .action = .fuzzer_mark_position,
                                        } };
                                    }
                                }
                            }
                            self.mode = .insert;
                        }
                    }
                    return .{ .ok = "" };
                }
                if (self.intercept_controller) |ctrl| {
                    if (ctrl.queue.len == 0) return .{ .err = .{ .message = "No intercepted request" } };
                    self.attachHeldResolutionCleanup(ctrl);
                    ctrl.clampSelection();
                    const held_ptr = ctrl.queue.peek(ctrl.selected_queue_index) orelse return .{ .err = .{ .message = "No intercepted request" } };
                    const ex_id = held_ptr.request.exchange_id;
                    if (self.held_editors.getPtr(ex_id)) |_| {
                        self.focus_ring.set(.request);
                        self.panes[0].focused = false;
                        self.panes[1].focused = true;
                        self.panes[2].focused = false;
                        self.mode = .insert;
                        return .{ .ok = "" };
                    } else {
                        editor_mod.checkEligibility(held_ptr.request.raw) catch |err| {
                            return .{ .err = .{ .message = editor_mod.getEligibilityErrorMessage(err) } };
                        };
                        var ed = editor_mod.Editor.init(self.allocator, held_ptr.request.raw, 1024 * 1024) catch |err| {
                            return .{ .err = .{ .message = @errorName(err) } };
                        };
                        self.held_editors.put(ex_id, ed) catch {
                            ed.deinit();
                            return .{ .err = .{ .message = "Out of memory" } };
                        };
                        self.focus_ring.set(.request);
                        self.panes[0].focused = false;
                        self.panes[1].focused = true;
                        self.panes[2].focused = false;
                        self.mode = .insert;
                        return .{ .ok = "" };
                    }
                }
                return .{ .err = .{ .message = "No intercepted request" } };
            },
            .intercept_edit_reset => {
                if (self.active_tab != .proxy) {
                    return .{ .err = .{ .message = "No intercepted request" } };
                }
                const ctrl = self.intercept_controller orelse return .{ .err = .{ .message = "No intercepted request" } };
                if (ctrl.queue.len == 0) return .{ .err = .{ .message = "No intercepted request" } };
                ctrl.clampSelection();
                const held_ptr = ctrl.queue.peek(ctrl.selected_queue_index) orelse return .{ .err = .{ .message = "No intercepted request" } };
                const ex_id = held_ptr.request.exchange_id;
                if (self.held_editors.fetchRemove(ex_id)) |kv| {
                    var val = kv.value;
                    val.deinit();
                    return .{ .ok = "Edits reset" };
                }
                return .{ .ok = "Nothing to reset" };
            },
            .intercept_previous => {
                if (self.intercept_controller) |ctrl| {
                    if (ctrl.queue.len > 0) {
                        ctrl.clampSelection();
                        ctrl.selected_queue_index = if (ctrl.selected_queue_index == 0) ctrl.queue.len - 1 else ctrl.selected_queue_index - 1;
                        return .{ .ok = "" };
                    }
                }
                return .{ .err = .{ .message = "No held requests" } };
            },
            .intercept_next => {
                if (self.intercept_controller) |ctrl| {
                    if (ctrl.queue.len > 0) {
                        ctrl.clampSelection();
                        ctrl.selected_queue_index = (ctrl.selected_queue_index + 1) % ctrl.queue.len;
                        return .{ .ok = "" };
                    }
                }
                return .{ .err = .{ .message = "No held requests" } };
            },
            .proxy_history => {
                if (self.active_tab != .proxy) {
                    return .{ .err = .{ .message = "/history is available on Proxy (use /replays in Repeater)" } };
                }
                self.proxy_list_mode = if (self.proxy_list_mode == .queue) .history else .queue;
                self.scroll_offset = 0;
                self.panes[0].scroll_offset = 0;
                switch (self.proxy_list_mode) {
                    .history => {
                        const count = self.getVisibleCount();
                        if (count == 0) {
                            self.selected_index = 0;
                        } else if (self.selected_index >= count) {
                            self.selected_index = count - 1;
                        }
                        self.reloadProxySelectedExchange();
                        const msg = std.fmt.bufPrint(&self.diag_msg_buf, "Proxy history — {d} events", .{self.getVisibleCount()}) catch "Proxy history";
                        return .{ .ok = msg };
                    },
                    .queue => {
                        const held_count = if (self.intercept_controller) |ctrl| ctrl.heldCount() else 0;
                        self.reloadProxySelectedExchange();
                        const msg = std.fmt.bufPrint(&self.diag_msg_buf, "Intercept queue — {d} held", .{held_count}) catch "Intercept queue";
                        return .{ .ok = msg };
                    },
                }
            },
            .proxy_open_repeater => {
                if (self.active_tab != .proxy) {
                    return .{ .ok = "" };
                }
                const ex_id = self.getProxySelectedExchangeId() orelse {
                    return .{ .err = .{ .message = "No request selected" } };
                };
                const mgr = self.repeater_manager orelse {
                    return .{ .err = .{ .message = "Repeater not initialized" } };
                };
                const store = self.session_store orelse {
                    return .{ .err = .{ .message = "Session store not initialized" } };
                };
                _ = mgr.createFromExchange(ex_id, store) catch |err| {
                    return .{ .err = .{ .message = switch (err) {
                        error.RequestTruncated => "Cannot clone: request was truncated",
                        error.ExchangeEvicted => "Cannot clone: exchange was evicted",
                        else => @errorName(err),
                    } } };
                };
                self.setActiveTab(.repeater);
                return .{ .ok = "Cloned to Repeater" };
            },
            .proxy_find => {
                if (self.active_tab == .proxy) {
                    const initial = if (request.args.len > 0) request.args[0] else "";
                    self.beginPicker(.find, initial);
                    return .{ .ok = "" };
                }
                if (self.active_tab == .repeater) {
                    self.syncRepeaterResponseView();
                    const initial = if (request.args.len > 0) request.args[0] else "";
                    self.beginPicker(.repeater_find, initial);
                    return .{ .ok = "" };
                }
                return .{ .err = .{ .message = "/find is available on Proxy and Repeater" } };
            },
            .proxy_filter, .global_filter => {
                if (request.id == .proxy_filter and self.active_tab == .proxy) {
                    var qbuf: [512]u8 = undefined;
                    var qlen: usize = 0;
                    for (request.args, 0..) |arg, idx| {
                        if (idx > 0 and qlen < qbuf.len) {
                            qbuf[qlen] = ' ';
                            qlen += 1;
                        }
                        const n = @min(arg.len, qbuf.len - qlen);
                        @memcpy(qbuf[qlen .. qlen + n], arg[0..n]);
                        qlen += n;
                    }
                    self.beginPicker(.filter, qbuf[0..qlen]);
                    return .{ .ok = "" };
                }
                if (request.args.len == 0) {
                    if (self.active_filter) |f| {
                        return .{ .ok = f.source };
                    } else {
                        return .{ .ok = "Filter: none" };
                    }
                }
                if (request.args.len == 1 and std.mem.eql(u8, request.args[0], "clear")) {
                    self.replaceActiveFilter(null);
                    return .{ .ok = "Filter cleared" };
                }

                const parse_res = filter_mod.parseFilter(self.allocator, request.located_args);
                switch (parse_res) {
                    .ok => |compiled| {
                        self.replaceActiveFilter(compiled);
                        return .{ .ok = "Filter applied" };
                    },
                    .err => |diag| {
                        return .{ .err = .{ .message = diag.message, .offset = diag.offset } };
                    },
                }
            },
            .proxy_scope => {
                self.setActiveTab(.settings);
                return .{ .ok = "" };
            },
            .repeater_send => {
                if (self.active_tab != .repeater) {
                    return .{ .err = .{ .message = "Send is available in Repeater" } };
                }
                if (self.repeater_manager) |mgr| {
                    mgr.sendSelected() catch |err| {
                        if (err == error.ValidationFailed) {
                            return .{ .err = .{ .message = mgr.last_diagnostic orelse "Validation failed" } };
                        } else if (err == error.RequestAlreadyInFlight) {
                            return .{ .err = .{ .message = "A request is already in flight" } };
                        } else {
                            return .{ .err = .{ .message = @errorName(err) } };
                        }
                    };
                    self.repeater_response_scroll_offset = 0;
                    return .{ .ok = "Request sent" };
                }
                return .{ .err = .{ .message = "Repeater not initialized" } };
            },
            .repeater_new => {
                if (self.repeater_manager) |mgr| {
                    _ = mgr.createEmpty() catch |err| {
                        return .{ .err = .{ .message = @errorName(err) } };
                    };
                    return .{ .ok = "Created empty Repeater tab" };
                }
                return .{ .err = .{ .message = "Repeater not initialized" } };
            },
            .repeater_history => {
                if (self.active_tab != .repeater) {
                    return .{ .err = .{ .message = "/replays is available in Repeater" } };
                }
                if (self.repeater_manager == null) {
                    return .{ .err = .{ .message = "Repeater not initialized" } };
                }
                self.syncRepeaterResponseView();
                self.beginPicker(.replays, "");
                return .{ .ok = "" };
            },
            .repeater_pretty => {
                if (self.active_tab != .repeater) {
                    return .{ .err = .{ .message = "/render is available in Repeater" } };
                }
                const mgr = self.repeater_manager orelse return .{ .err = .{ .message = "Repeater not initialized" } };
                const tab = mgr.getSelectedTab() orelse return .{ .err = .{ .message = "No Repeater tab selected" } };
                tab.render_mode = !tab.render_mode;
                self.syncRepeaterResponseView();
                return .{ .ok = if (tab.render_mode) "Render mode on" else "Render mode off" };
            },
            .repeater_diff => {
                const ctrl_mgr = self.repeater_manager orelse return .{ .err = .{ .message = "Repeater not initialized" } };
                const tab = ctrl_mgr.getSelectedTab() orelse return .{ .err = .{ .message = "No Repeater tab selected" } };

                // Spec 403 §3.2: `/diff` toggles; `/diff i j` compares two
                // history entries by 1-based display index (newest-first).
                if (tab.diff_pair != null and request.args.len == 0) {
                    ctrl_mgr.closeDiff(tab);
                    return .{ .ok = "Diff closed" };
                }

                if (request.args.len == 0) {
                    const indices = @import("../repeater/manager.zig").RepeaterManager.latestDiffDisplayIndices(tab) orelse return .{ .err = .{ .message = "Diff needs two successful sends" } };
                    const text_a = self.readableHistoryResponse(tab, indices.older) catch |err| {
                        return .{ .err = .{ .message = switch (err) {
                            error.DiffNeedsResponses => "Diff needs two successful sends",
                            error.DiffIndexOutOfRange => "Diff index out of range",
                            else => @errorName(err),
                        } } };
                    };
                    defer self.allocator.free(text_a);
                    const text_b = self.readableHistoryResponse(tab, indices.newer) catch |err| {
                        return .{ .err = .{ .message = switch (err) {
                            error.DiffNeedsResponses => "Diff needs two successful sends",
                            error.DiffIndexOutOfRange => "Diff index out of range",
                            else => @errorName(err),
                        } } };
                    };
                    defer self.allocator.free(text_b);
                    ctrl_mgr.openDiffReadable(tab, indices.older, indices.newer, text_a, text_b) catch |err| {
                        return .{ .err = .{ .message = switch (err) {
                            error.DiffNeedsResponses => "Diff needs two successful sends",
                            error.DiffIndexOutOfRange => "Diff index out of range",
                            else => @errorName(err),
                        } } };
                    };
                    tab.history_open = false;
                    self.focus_ring.set(.response);
                    return .{ .ok = "Diffing latest two responses" };
                }

                if (request.args.len == 2) {
                    const i = std.fmt.parseInt(usize, request.args[0], 10) catch {
                        return .{ .err = .{ .message = "Usage: /diff [i j]" } };
                    };
                    const j = std.fmt.parseInt(usize, request.args[1], 10) catch {
                        return .{ .err = .{ .message = "Usage: /diff [i j]" } };
                    };
                    const text_i = self.readableHistoryResponse(tab, i) catch |err| {
                        return .{ .err = .{ .message = switch (err) {
                            error.DiffNeedsResponses => "Diff needs two successful sends",
                            error.DiffIndexOutOfRange => "Diff index out of range",
                            else => @errorName(err),
                        } } };
                    };
                    defer self.allocator.free(text_i);
                    const text_j = self.readableHistoryResponse(tab, j) catch |err| {
                        return .{ .err = .{ .message = switch (err) {
                            error.DiffNeedsResponses => "Diff needs two successful sends",
                            error.DiffIndexOutOfRange => "Diff index out of range",
                            else => @errorName(err),
                        } } };
                    };
                    defer self.allocator.free(text_j);
                    ctrl_mgr.openDiffReadable(tab, i, j, text_i, text_j) catch |err| {
                        return .{ .err = .{ .message = switch (err) {
                            error.DiffNeedsResponses => "Diff needs two successful sends",
                            error.DiffIndexOutOfRange => "Diff index out of range",
                            else => @errorName(err),
                        } } };
                    };
                    tab.history_open = false;
                    self.focus_ring.set(.response);
                    return .{ .ok = "Diff opened" };
                }

                return .{ .err = .{ .message = "Usage: /diff [i j]" } };
            },
            .repeater_redirects => {
                self.repeater_follow_redirects = !self.repeater_follow_redirects;
                return .{ .ok = if (self.repeater_follow_redirects) "Redirects: on (not followed in Stage 200)" else "Redirects: off" };
            },
            .repeater_previous => {
                if (self.repeater_manager) |mgr| {
                    mgr.selectPrev();
                    return .{ .ok = "" };
                }
                return .{ .err = .{ .message = "Repeater not initialized" } };
            },
            .repeater_next => {
                if (self.repeater_manager) |mgr| {
                    mgr.selectNext();
                    return .{ .ok = "" };
                }
                return .{ .err = .{ .message = "Repeater not initialized" } };
            },
            .repeater_close => {
                if (self.repeater_manager) |mgr| {
                    if (mgr.tabs.items.len == 0) {
                        return .{ .err = .{ .message = "No Repeater tab selected" } };
                    }
                    const idx = @min(mgr.selected_index, mgr.tabs.items.len - 1);
                    mgr.selected_index = idx;
                    mgr.pending_close_index = idx;
                    const tab = &mgr.tabs.items[idx];
                    const prompt: []const u8 = if (tab.state != .idle and tab.state != .complete and tab.state != .failed)
                        "Close Repeater instance while a request is in flight? [y/N]"
                    else if (tab.editor.dirty)
                        "Close Repeater instance with unsent edits? [y/N]"
                    else
                        std.fmt.bufPrint(&self.diag_msg_buf, "Close Repeater instance {d}? [y/N]", .{idx + 1}) catch "Close Repeater instance? [y/N]";
                    return .{ .needs_confirmation = .{ .prompt = prompt, .action = .repeater_close } };
                }
                return .{ .err = .{ .message = "Repeater not initialized" } };
            },
            .app_quit => {
                const ctx = self.getActionContext();
                if (ctx.repeater_has_dirty_tabs) {
                    return .{ .needs_confirmation = .{ .prompt = "Quit and discard unsent edits? [y/N]", .action = .app_quit } };
                }
                self.should_quit = true;
                return .{ .ok = "Quitting..." };
            },
            .export_write => {
                const target_path: []const u8 = if (request.args.len > 0)
                    request.args[0]
                else blk: {
                    if (self.export_manager.last_successful_path) |p| {
                        break :blk p;
                    } else {
                        return .{ .err = .{ .message = "No export path has been set" } };
                    }
                };

                const fmt: @import("../export/mod.zig").ExportFormat = if (std.mem.endsWith(u8, target_path, ".jsonl"))
                    .jsonl
                else
                    .har;

                const store = self.session_store orelse return .{ .err = .{ .message = "Session store not initialized" } };
                const snap = @import("../export/mod.zig").takeSnapshot(self.allocator, store) catch |err| {
                    return .{ .err = .{ .message = @errorName(err) } };
                };
                self.export_manager.startExport(.{ .format = fmt, .path = target_path }, snap) catch |err| {
                    if (err == error.ExportAlreadyInProgress) {
                        return .{ .err = .{ .message = "Export already in progress" } };
                    }
                    return .{ .err = .{ .message = @errorName(err) } };
                };
                return .{ .ok = "" };
            },
            .config_set => {
                if (request.args.len < 2) return .{ .err = .{ .message = "Usage: :set <key> <value>" } };
                const key = request.args[0];
                const val = request.args[1];

                if (std.mem.eql(u8, key, "tls.ca_cert_path") or std.mem.eql(u8, key, "tls.ca_key_path")) {
                    return .{ .err = .{ .message = "CA path changes require restart" } };
                }

                if (std.mem.eql(u8, key, "ui.color_mode")) {
                    const mode = @import("theme.zig").ColorMode.fromString(val) orelse {
                        return .{ .err = .{ .message = "Invalid color_mode (expected auto, truecolor, ansi256, ansi16, mono)" } };
                    };
                    self.theme_manager.setColorMode(mode);
                    self.allocator.free(self.config.ui.color_mode);
                    self.config.ui.color_mode = self.allocator.dupe(u8, val) catch return .{ .err = .{ .message = "Out of memory" } };
                    const msg = std.fmt.bufPrint(&self.diag_msg_buf, "Theme: {s} ({s})", .{
                        self.theme_manager.active_theme.name,
                        @tagName(self.theme_manager.active_mode),
                    }) catch return .{ .err = .{ .message = "Buffer overflow" } };
                    return .{ .ok = msg };
                }

                if (std.mem.eql(u8, key, "ui.theme")) {
                    self.theme_manager.setTheme(val) catch {
                        return .{ .err = .{ .message = "Unknown theme" } };
                    };
                    self.allocator.free(self.config.ui.theme);
                    self.config.ui.theme = self.allocator.dupe(u8, self.theme_manager.active_theme.name) catch return .{ .err = .{ .message = "Out of memory" } };
                    const msg = std.fmt.bufPrint(&self.diag_msg_buf, "Theme: {s} ({s})", .{
                        self.theme_manager.active_theme.name,
                        @tagName(self.theme_manager.active_mode),
                    }) catch return .{ .err = .{ .message = "Buffer overflow" } };
                    return .{ .ok = msg };
                }

                if (std.mem.startsWith(u8, key, "ui.colors.")) {
                    const token_name = key[10..];
                    if (val.len != 7 or val[0] != '#') {
                        return .{ .err = .{ .message = "Color must be #RRGGBB hex" } };
                    }
                    var hex: [7]u8 = undefined;
                    @memcpy(&hex, val[0..7]);
                    for (hex[1..7]) |c| {
                        if (!std.ascii.isHex(c)) return .{ .err = .{ .message = "Color must contain valid hexadecimal characters" } };
                    }

                    if (std.mem.eql(u8, token_name, "bg")) {
                        self.config.ui.colors.bg = hex;
                    } else if (std.mem.eql(u8, token_name, "panel")) {
                        self.config.ui.colors.panel = hex;
                    } else if (std.mem.eql(u8, token_name, "border")) {
                        self.config.ui.colors.border = hex;
                    } else if (std.mem.eql(u8, token_name, "border_focus")) {
                        self.config.ui.colors.border_focus = hex;
                    } else if (std.mem.eql(u8, token_name, "text")) {
                        self.config.ui.colors.text = hex;
                    } else if (std.mem.eql(u8, token_name, "text_muted")) {
                        self.config.ui.colors.text_muted = hex;
                    } else if (std.mem.eql(u8, token_name, "accent")) {
                        self.config.ui.colors.accent = hex;
                    } else if (std.mem.eql(u8, token_name, "success")) {
                        self.config.ui.colors.success = hex;
                    } else if (std.mem.eql(u8, token_name, "warning")) {
                        self.config.ui.colors.warning = hex;
                    } else if (std.mem.eql(u8, token_name, "error") or std.mem.eql(u8, token_name, "error_color")) {
                        self.config.ui.colors.error_color = hex;
                    } else if (std.mem.eql(u8, token_name, "selection_bg")) {
                        self.config.ui.colors.selection_bg = hex;
                    } else if (std.mem.eql(u8, token_name, "selection_text")) {
                        self.config.ui.colors.selection_text = hex;
                    } else {
                        return .{ .err = .{ .message = "Unknown color token" } };
                    }
                    return .{ .ok = "Color updated" };
                }

                if (std.mem.eql(u8, key, "proxy.port")) {
                    const p = std.fmt.parseInt(u16, val, 10) catch return .{ .err = .{ .message = "Invalid port (1..65535)" } };
                    if (p == 0) return .{ .err = .{ .message = "Port must be in range 1..65535" } };
                    self.port = p;
                    self.config.proxy.port = p;
                    return .{ .ok = "Proxy port updated" };
                } else if (std.mem.eql(u8, key, "proxy.host")) {
                    if (val.len == 0 or val.len > 253) return .{ .err = .{ .message = "Host must be nonempty and at most 253 bytes" } };
                    self.allocator.free(self.config.proxy.host);
                    self.config.proxy.host = self.allocator.dupe(u8, val) catch return .{ .err = .{ .message = "Out of memory" } };
                    return .{ .ok = "Proxy host updated" };
                } else if (std.mem.eql(u8, key, "proxy.max_connections")) {
                    const mc = std.fmt.parseInt(u16, val, 10) catch return .{ .err = .{ .message = "Invalid max_connections (1..65535)" } };
                    if (mc == 0) return .{ .err = .{ .message = "Max connections must be in range 1..65535" } };
                    const cur = if (self.listener) |l| l.activeConnectionCount() else 0;
                    if (mc < cur) return .{ .err = .{ .message = "Cannot decrease max connections below active connections" } };
                    self.config.proxy.max_connections = mc;
                    return .{ .ok = "Proxy max connections updated" };
                } else if (std.mem.eql(u8, key, "intercept.enabled")) {
                    const b = if (std.mem.eql(u8, val, "true")) true else if (std.mem.eql(u8, val, "false")) false else return .{ .err = .{ .message = "Expected true/false" } };
                    self.config.intercept.enabled = b;
                    if (self.intercept_controller) |ctrl| ctrl.enabled = b;
                    return .{ .ok = "Intercept enabled updated" };
                } else if (std.mem.eql(u8, key, "repeater.follow_redirects")) {
                    const b = if (std.mem.eql(u8, val, "true")) true else if (std.mem.eql(u8, val, "false")) false else return .{ .err = .{ .message = "Expected true/false" } };
                    self.config.repeater.follow_redirects = b;
                    self.repeater_follow_redirects = b;
                    return .{ .ok = "Follow redirects updated" };
                } else if (std.mem.eql(u8, key, "export.default_format")) {
                    if (std.mem.eql(u8, val, "har")) {
                        self.config.export_config.default_format = .har;
                    } else if (std.mem.eql(u8, val, "jsonl")) {
                        self.config.export_config.default_format = .jsonl;
                    } else {
                        return .{ .err = .{ .message = "export.default_format must be 'har' or 'jsonl'" } };
                    }
                    return .{ .ok = "Default export format updated" };
                } else if (std.mem.startsWith(u8, key, "fuzzer.")) {
                    if (self.fuzzer_controller) |ctrl| {
                        if (ctrl.model.state.isActive()) {
                            return .{ .err = .{ .message = "Cannot change configuration during active attack" } };
                        }
                    }
                    const field_name = key[7..];
                    if (std.mem.eql(u8, field_name, "payload_kind")) {
                        if (!std.mem.eql(u8, val, "wordlist") and !std.mem.eql(u8, val, "numeric") and !std.mem.eql(u8, val, "charset")) {
                            return .{ .err = .{ .message = "payload_kind must be 'wordlist', 'numeric', or 'charset'" } };
                        }
                        self.allocator.free(self.config.fuzzer.payload_kind);
                        self.config.fuzzer.payload_kind = self.allocator.dupe(u8, val) catch return .{ .err = .{ .message = "Out of memory" } };
                        return .{ .ok = "Fuzzer payload_kind updated" };
                    } else if (std.mem.eql(u8, field_name, "wordlist_path")) {
                        self.allocator.free(self.config.fuzzer.wordlist_path);
                        self.config.fuzzer.wordlist_path = self.allocator.dupe(u8, val) catch return .{ .err = .{ .message = "Out of memory" } };
                        return .{ .ok = "Fuzzer wordlist_path updated" };
                    } else if (std.mem.eql(u8, field_name, "numeric_start")) {
                        const n = std.fmt.parseInt(i64, val, 10) catch return .{ .err = .{ .message = "Invalid integer for numeric_start" } };
                        self.config.fuzzer.numeric_start = n;
                        return .{ .ok = "Fuzzer numeric_start updated" };
                    } else if (std.mem.eql(u8, field_name, "numeric_end")) {
                        const n = std.fmt.parseInt(i64, val, 10) catch return .{ .err = .{ .message = "Invalid integer for numeric_end" } };
                        self.config.fuzzer.numeric_end = n;
                        return .{ .ok = "Fuzzer numeric_end updated" };
                    } else if (std.mem.eql(u8, field_name, "numeric_step")) {
                        const n = std.fmt.parseInt(i64, val, 10) catch return .{ .err = .{ .message = "Invalid integer for numeric_step" } };
                        if (n == 0) return .{ .err = .{ .message = "numeric_step must be non-zero" } };
                        self.config.fuzzer.numeric_step = n;
                        return .{ .ok = "Fuzzer numeric_step updated" };
                    } else if (std.mem.eql(u8, field_name, "charset")) {
                        if (val.len == 0) return .{ .err = .{ .message = "charset cannot be empty" } };
                        self.allocator.free(self.config.fuzzer.charset);
                        self.config.fuzzer.charset = self.allocator.dupe(u8, val) catch return .{ .err = .{ .message = "Out of memory" } };
                        return .{ .ok = "Fuzzer charset updated" };
                    } else if (std.mem.eql(u8, field_name, "min_length")) {
                        const n = std.fmt.parseInt(u8, val, 10) catch return .{ .err = .{ .message = "Invalid min_length (1..12)" } };
                        if (n < 1 or n > 12) return .{ .err = .{ .message = "min_length must be between 1 and 12" } };
                        self.config.fuzzer.min_length = n;
                        return .{ .ok = "Fuzzer min_length updated" };
                    } else if (std.mem.eql(u8, field_name, "max_length")) {
                        const n = std.fmt.parseInt(u8, val, 10) catch return .{ .err = .{ .message = "Invalid max_length (1..12)" } };
                        if (n < 1 or n > 12) return .{ .err = .{ .message = "max_length must be between 1 and 12" } };
                        self.config.fuzzer.max_length = n;
                        return .{ .ok = "Fuzzer max_length updated" };
                    } else {
                        return .{ .err = .{ .message = "Unknown fuzzer config key" } };
                    }
                } else {
                    return .{ .err = .{ .message = "Unknown config key" } };
                }
            },
            .scope_add => {
                if (request.args.len == 0) {
                    return .{ .err = .{ .message = "Usage: :scope add [include|exclude] <pattern>" } };
                }
                var is_exclude = false;
                var pattern: []const u8 = "";
                if (request.args.len == 1) {
                    pattern = request.args[0];
                } else if (std.mem.eql(u8, request.args[0], "include")) {
                    pattern = request.args[1];
                } else if (std.mem.eql(u8, request.args[0], "exclude")) {
                    is_exclude = true;
                    pattern = request.args[1];
                } else {
                    return .{ .err = .{ .message = "Usage: :scope add [include|exclude] <pattern>" } };
                }

                var candidate = self.scope.clone(self.allocator) catch return .{ .err = .{ .message = "Out of memory" } };
                errdefer candidate.deinit();

                const add_res = if (is_exclude)
                    candidate.addExclude(pattern, .runtime)
                else
                    candidate.addInclude(pattern, .runtime);

                if (add_res) |_| {
                    self.scope.deinit();
                    self.scope = candidate;
                    return .{ .ok = "Scope rule added" };
                } else |err| {
                    candidate.deinit();
                    return .{ .err = .{ .message = switch (err) {
                        error.DuplicatePattern => "Duplicate pattern",
                        error.RuleLimitExceeded => "Scope rule limit exceeded (max 256)",
                        error.EmptyPattern => "Empty pattern",
                        error.PatternTooLong => "Pattern exceeds maximum length of 512 bytes",
                        error.InvalidPattern => "Invalid host pattern",
                        else => @errorName(err),
                    } } };
                }
            },
            .scope_remove => {
                if (request.args.len == 0) {
                    return .{ .err = .{ .message = "Usage: :scope remove [include|exclude] <pattern>" } };
                }
                var mode: enum { auto, include, exclude } = .auto;
                var pattern: []const u8 = "";
                if (request.args.len == 1) {
                    pattern = request.args[0];
                } else if (std.mem.eql(u8, request.args[0], "include")) {
                    mode = .include;
                    pattern = request.args[1];
                } else if (std.mem.eql(u8, request.args[0], "exclude")) {
                    mode = .exclude;
                    pattern = request.args[1];
                } else {
                    return .{ .err = .{ .message = "Usage: :scope remove [include|exclude] <pattern>" } };
                }

                var candidate = self.scope.clone(self.allocator) catch return .{ .err = .{ .message = "Out of memory" } };
                errdefer candidate.deinit();

                const rem_res = switch (mode) {
                    .auto => candidate.removeInclude(pattern) catch |e| switch (e) {
                        error.ScopePatternNotFound => candidate.removeExclude(pattern),
                        else => return .{ .err = .{ .message = @errorName(e) } },
                    },
                    .include => candidate.removeInclude(pattern),
                    .exclude => candidate.removeExclude(pattern),
                };

                if (rem_res) |_| {
                    self.scope.deinit();
                    self.scope = candidate;
                    return .{ .ok = "Scope rule removed" };
                } else |err| {
                    candidate.deinit();
                    return .{ .err = .{ .message = switch (err) {
                        error.ScopePatternNotFound => "Scope pattern not found",
                        else => @errorName(err),
                    } } };
                }
            },
            .scope_clear => {
                if (request.args.len == 0) {
                    return .{ .err = .{ .message = "Usage: :scope clear <include|exclude|all>" } };
                }
                const target = request.args[0];
                var candidate = self.scope.clone(self.allocator) catch return .{ .err = .{ .message = "Out of memory" } };
                errdefer candidate.deinit();

                if (std.mem.eql(u8, target, "include")) {
                    candidate.clearInclude();
                } else if (std.mem.eql(u8, target, "exclude")) {
                    candidate.clearExclude();
                } else if (std.mem.eql(u8, target, "all")) {
                    candidate.clearAll();
                } else {
                    candidate.deinit();
                    return .{ .err = .{ .message = "Usage: :scope clear <include|exclude|all>" } };
                }

                self.scope.deinit();
                self.scope = candidate;
                return .{ .ok = "Scope rules cleared" };
            },
            .scope_list => {
                self.setActiveTab(.settings);
                return .{ .ok = "Scope rules listed" };
            },
            .sessions_clear => {
                return .{ .needs_confirmation = .{ .prompt = "Clear all captured sessions? [y/N]", .action = .sessions_clear } };
            },
            .proxy_port => {
                if (request.args.len == 0) return .{ .err = .{ .message = ":port <1..65535>" } };
                const p = std.fmt.parseInt(u16, request.args[0], 10) catch {
                    return .{ .err = .{ .message = "Invalid port number: must be 1..65535" } };
                };
                if (p == 0) return .{ .err = .{ .message = "Port must be in range 1..65535" } };
                self.port = p;
                self.config.proxy.port = p;
                return .{ .ok = "Proxy port updated" };
            },
            .theme_select => {
                if (request.args.len == 0) {
                    return .{ .err = .{ .message = "Usage: :theme <name>" } };
                }
                const name = request.args[0];
                self.theme_manager.setTheme(name) catch {
                    return .{ .err = .{ .message = "Unknown theme" } };
                };
                self.allocator.free(self.config.ui.theme);
                self.config.ui.theme = self.allocator.dupe(u8, self.theme_manager.active_theme.name) catch return .{ .err = .{ .message = "Out of memory" } };
                const msg = std.fmt.bufPrint(&self.diag_msg_buf, "Theme: {s} ({s})", .{
                    self.theme_manager.active_theme.name,
                    @tagName(self.theme_manager.active_mode),
                }) catch return .{ .err = .{ .message = "Buffer overflow" } };
                return .{ .ok = msg };
            },
            .export_har => {
                if (request.args.len == 0) return .{ .err = .{ .message = "Usage: :export har <path>" } };
                const path = request.args[0];
                const store = self.session_store orelse return .{ .err = .{ .message = "Session store not initialized" } };
                const snap = @import("../export/mod.zig").takeSnapshot(self.allocator, store) catch |err| {
                    return .{ .err = .{ .message = @errorName(err) } };
                };
                self.export_manager.startExport(.{ .format = .har, .path = path }, snap) catch |err| {
                    if (err == error.ExportAlreadyInProgress) {
                        return .{ .err = .{ .message = "Export already in progress" } };
                    }
                    return .{ .err = .{ .message = @errorName(err) } };
                };
                return .{ .ok = "" };
            },
            .export_jsonl => {
                if (request.args.len == 0) return .{ .err = .{ .message = "Usage: :export jsonl <path>" } };
                const path = request.args[0];
                const store = self.session_store orelse return .{ .err = .{ .message = "Session store not initialized" } };
                const snap = @import("../export/mod.zig").takeSnapshot(self.allocator, store) catch |err| {
                    return .{ .err = .{ .message = @errorName(err) } };
                };
                self.export_manager.startExport(.{ .format = .jsonl, .path = path }, snap) catch |err| {
                    if (err == error.ExportAlreadyInProgress) {
                        return .{ .err = .{ .message = "Export already in progress" } };
                    }
                    return .{ .err = .{ .message = @errorName(err) } };
                };
                return .{ .ok = "" };
            },
            .import_har => {
                if (request.args.len != 1) return .{ .err = .{ .message = "Usage: :import har <path>" } };
                return self.runHarImport(request.args[0], false);
            },
            .import_curl => {
                return self.runCurlImport(request.args);
            },
            .import_confirm => {
                const path = self.pending_import_har_path orelse return .{ .err = .{ .message = "No pending import" } };
                const res = self.runHarImport(path, true);
                if (self.pending_import_har_path != null) {
                    self.allocator.free(self.pending_import_har_path.?);
                    self.pending_import_har_path = null;
                }
                return res;
            },
            .help => {
                const topic_name = if (request.args.len > 0) request.args[0] else "index";
                if (self.findHelpTopic(topic_name)) |topic| {
                    const prev_p = if (self.help_overlay) |hov| hov.previous_pane else self.focus_ring.active();
                    self.help_overlay = .{
                        .topic = topic,
                        .scroll_offset = 0,
                        .previous_pane = prev_p,
                    };
                    return .{ .ok = "" };
                } else {
                    const msg = std.fmt.bufPrint(&self.diag_msg_buf, "Unknown help topic: {s}", .{topic_name}) catch "Unknown help topic";
                    return .{ .err = .{ .message = msg } };
                }
            },
            .docs_open => {
                // Spec 507 §2.1: ':docs' opens (or focuses) the Docs tab at
                // the index; ':docs <topic>' jumps to a canonical topic or
                // alias; ':docs close' closes it and restores the workspace.
                if (request.args.len > 0 and std.mem.eql(u8, request.args[0], "close")) {
                    self.closeDocs();
                    return .{ .ok = "Docs closed" };
                }
                if (request.args.len > 0) {
                    const topic_name = request.args[0];
                    if (self.findHelpTopic(topic_name)) |topic| {
                        self.docs_topic = topic;
                        self.docs_scroll_offset = 0;
                    } else {
                        const msg = std.fmt.bufPrint(&self.diag_msg_buf, "Unknown docs topic: {s}", .{topic_name}) catch "Unknown docs topic";
                        return .{ .err = .{ .message = msg } };
                    }
                } else {
                    self.docs_topic = @import("../help/mod.zig").findTopic("index");
                    self.docs_scroll_offset = 0;
                }
                self.docs_open = true;
                self.setActiveTab(.docs);
                return .{ .ok = "Docs" };
            },
            .docs_close => {
                self.closeDocs();
                return .{ .ok = "Docs closed" };
            },
            .ca_install => {
                return .{ .err = .{ .message = "Not available in this build" } };
            },
            .ca_regen => {
                return .{ .needs_confirmation = .{ .prompt = "Regenerate the interception CA? [y/N]", .action = .ca_regen } };
            },
            .fuzzer_open_from_proxy => {
                const ctrl = self.fuzzer_controller orelse return .{ .err = .{ .message = "Fuzzer not initialized" } };
                const store = self.session_store orelse return .{ .err = .{ .message = "Session store not initialized" } };

                var ex_id: ?u64 = null;
                if (self.active_tab == .proxy and self.proxy_list_mode == .history) {
                    ex_id = self.getSelectedExchangeId();
                } else if (self.intercept_controller) |ic| {
                    if (ic.queue.len > 0) {
                        const idx = @min(ic.selected_queue_index, ic.queue.len - 1);
                        if (ic.queue.peek(idx)) |held| {
                            ex_id = held.request.exchange_id;
                        }
                    }
                }
                if (ex_id == null) {
                    ex_id = self.getSelectedExchangeId();
                }

                const target_id = ex_id orelse return .{ .err = .{ .message = "No selected request to fuzz" } };

                ctrl.cloneFromExchange(target_id, store, false) catch |err| {
                    switch (err) {
                        error.AttackActive, error.ReplacementDeclined => {
                            if (ctrl.model.confirmation) |conf| {
                                return .{ .needs_confirmation = .{
                                    .prompt = conf.prompt,
                                    .action = .fuzzer_open_from_proxy,
                                } };
                            }
                            return .{ .err = .{ .message = "Attack active" } };
                        },
                        error.ExchangeEvicted => return .{ .err = .{ .message = "Selected request is no longer stored" } },
                        error.RequestTruncated => return .{ .err = .{ .message = "Truncated requests cannot be fuzzed" } },
                        error.RequestNotEditable => return .{ .err = .{ .message = "Request is not editable" } },
                        else => return .{ .err = .{ .message = @errorName(err) } },
                    }
                };

                self.setActiveTab(.fuzzer);
                return .{ .ok = "Cloned to Fuzzer" };
            },
            .fuzzer_start => {
                const ctrl = self.fuzzer_controller orelse return .{ .err = .{ .message = "Fuzzer not initialized" } };
                ctrl.startAttackWithStore(self.session_store) catch |err| {
                    // Spec 401 §3.3: cluster bomb in the 10k band stages a
                    // confirmation with the exact total instead of starting.
                    if (err == error.NeedsConfirmation) {
                        if (ctrl.model.confirmation) |conf| {
                            self.confirmation_modal = .{
                                .prompt = conf.prompt,
                                .action = .fuzzer_start,
                            };
                            return .{ .needs_confirmation = self.confirmation_modal.? };
                        }
                    }
                    return .{ .err = .{ .message = switch (err) {
                        error.AttackIdExhausted => "Attack ID space exhausted",
                        error.InvalidState => blk: {
                            break :blk if (ctrl.model.diagnostic) |d| d else "Cannot start attack in current state";
                        },
                        error.EmptyPayloadSource => blk: {
                            break :blk if (ctrl.model.diagnostic) |d| d else "Payload source is not configured";
                        },
                        error.SourceCountMismatch => "Payload sources must match positions",
                        error.TooManyRequests => "Attack exceeds the 10,000,000 request cap",
                        else => @errorName(err),
                    } } };
                };
                return .{ .ok = "Attack started" };
            },
            .fuzzer_pause => {
                const ctrl = self.fuzzer_controller orelse return .{ .err = .{ .message = "Fuzzer not initialized" } };
                ctrl.pauseAttack() catch |err| {
                    return .{ .err = .{ .message = @errorName(err) } };
                };
                return .{ .ok = "Attack paused" };
            },
            .fuzzer_resume => {
                const ctrl = self.fuzzer_controller orelse return .{ .err = .{ .message = "Fuzzer not initialized" } };
                ctrl.resumeAttack() catch |err| {
                    return .{ .err = .{ .message = @errorName(err) } };
                };
                return .{ .ok = "Attack resumed" };
            },
            .fuzzer_cancel => {
                const ctrl = self.fuzzer_controller orelse return .{ .err = .{ .message = "Fuzzer not initialized" } };
                ctrl.cancelAttack() catch |err| {
                    return .{ .err = .{ .message = @errorName(err) } };
                };
                return .{ .ok = "Attack cancelled" };
            },
            .fuzzer_mark_position => {
                const ctrl = self.fuzzer_controller orelse return .{ .err = .{ .message = "Fuzzer not initialized" } };
                if (ctrl.model.confirmation) |conf| {
                    return .{ .needs_confirmation = .{
                        .prompt = conf.prompt,
                        .action = .fuzzer_mark_position,
                    } };
                }
                ctrl.wrapVisualSelection() catch |err| {
                    if (ctrl.model.confirmation) |conf| {
                        return .{ .needs_confirmation = .{
                            .prompt = conf.prompt,
                            .action = .fuzzer_mark_position,
                        } };
                    }
                    if (err == error.InvalidState and !ctrl.model.editor.isVisualActive()) {
                        return .{ .err = .{ .message = "No visual selection" } };
                    }
                    const msg = if (ctrl.model.diagnostic) |d| d else @errorName(err);
                    return .{ .err = .{ .message = msg } };
                };
                self.mode = .normal;
                return .{ .ok = "Position marked" };
            },
            .fuzzer_clear_positions => {
                const ctrl = self.fuzzer_controller orelse return .{ .err = .{ .message = "Fuzzer not initialized" } };
                if (ctrl.model.confirmation) |conf| {
                    return .{ .needs_confirmation = .{
                        .prompt = conf.prompt,
                        .action = .fuzzer_clear_positions,
                    } };
                }
                ctrl.clearPositions() catch |err| {
                    if (ctrl.model.confirmation) |conf| {
                        return .{ .needs_confirmation = .{
                            .prompt = conf.prompt,
                            .action = .fuzzer_clear_positions,
                        } };
                    }
                    const msg = if (ctrl.model.diagnostic) |d| d else @errorName(err);
                    return .{ .err = .{ .message = msg } };
                };
                return .{ .ok = "Positions cleared" };
            },
            .fuzzer_validate_positions => {
                const ctrl = self.fuzzer_controller orelse return .{ .err = .{ .message = "Fuzzer not initialized" } };
                const count = ctrl.validatePositions() catch |err| {
                    const msg = if (ctrl.model.diagnostic) |d| d else @errorName(err);
                    return .{ .err = .{ .message = msg } };
                };
                const msg = std.fmt.bufPrint(&self.diag_msg_buf, "{d} payload positions", .{count}) catch "Validated positions";
                return .{ .ok = msg };
            },
            .fuzzer_load_wordlist => {
                const ctrl = self.fuzzer_controller orelse return .{ .err = .{ .message = "Fuzzer not initialized" } };
                if (ctrl.model.state.isActive()) {
                    return .{ .err = .{ .message = "Cannot configure payloads during active attack" } };
                }

                if (request.args.len == 0) {
                    return .{ .ok = "Payload configuration" };
                }

                const subcmd = request.args[0];
                if (std.mem.eql(u8, subcmd, "wordlist")) {
                    if (request.args.len < 2) return .{ .err = .{ .message = "Usage: /payloads wordlist <path>" } };
                    const path = request.args[1];
                    ctrl.startIndexingWordlist(path) catch |err| {
                        return .{ .err = .{ .message = @errorName(err) } };
                    };
                    return .{ .ok = "Indexing wordlist..." };
                } else if (std.mem.eql(u8, subcmd, "range")) {
                    if (request.args.len < 4) return .{ .err = .{ .message = "Usage: /payloads range <start> <end> <step>" } };
                    const start = std.fmt.parseInt(i64, request.args[1], 10) catch return .{ .err = .{ .message = "Invalid start integer" } };
                    const end = std.fmt.parseInt(i64, request.args[2], 10) catch return .{ .err = .{ .message = "Invalid end integer" } };
                    const step = std.fmt.parseInt(i64, request.args[3], 10) catch return .{ .err = .{ .message = "Invalid step integer" } };
                    ctrl.setNumericRange(start, end, step) catch |err| {
                        return .{ .err = .{ .message = @errorName(err) } };
                    };
                    return .{ .ok = "Numeric range configured" };
                } else if (std.mem.eql(u8, subcmd, "charset")) {
                    if (request.args.len < 4) return .{ .err = .{ .message = "Usage: /payloads charset <symbols> <min> <max>" } };
                    const symbols = request.args[1];
                    const min_len = std.fmt.parseInt(u8, request.args[2], 10) catch return .{ .err = .{ .message = "Invalid min length" } };
                    const max_len = std.fmt.parseInt(u8, request.args[3], 10) catch return .{ .err = .{ .message = "Invalid max length" } };
                    ctrl.setCharset(symbols, min_len, max_len) catch |err| {
                        return .{ .err = .{ .message = @errorName(err) } };
                    };
                    return .{ .ok = "Charset configured" };
                } else {
                    // Fallback for path argument without "wordlist" keyword
                    const path = subcmd;
                    ctrl.startIndexingWordlist(path) catch |err| {
                        return .{ .err = .{ .message = @errorName(err) } };
                    };
                    return .{ .ok = "Indexing wordlist..." };
                }
            },
            .fuzzer_sort => {
                // Spec 503 §5.6 (BUG-24): a command either performs the
                // action or says it is unavailable; it must not report
                // success while doing nothing.
                const ctrl = self.fuzzer_controller orelse return .{ .err = .{ .message = "Fuzzer not initialized" } };
                ctrl.cycleSort();
                return .{ .ok = "Results sorted" };
            },
            .fuzzer_extract => {
                const ctrl = self.fuzzer_controller orelse return .{ .err = .{ .message = "Fuzzer not initialized" } };
                if (request.args.len == 0) {
                    if (ctrl.model.extract_pattern) |*pat| {
                        const msg = std.fmt.bufPrint(&self.diag_msg_buf, "Extract: {s} ({d} matches)", .{
                            pat.patternSlice(),
                            ctrl.extractMatchCount(),
                        }) catch "Extract: active";
                        return .{ .ok = msg };
                    }
                    return .{ .ok = "Extract: none" };
                }
                if (request.args.len == 1 and std.mem.eql(u8, request.args[0], "clear")) {
                    ctrl.clearExtractPattern() catch |err| {
                        const msg = if (ctrl.model.diagnostic) |d| d else @errorName(err);
                        return .{ .err = .{ .message = msg } };
                    };
                    return .{ .ok = "Extract cleared" };
                }
                var pat_buf: [256]u8 = undefined;
                var pat_len: usize = 0;
                for (request.args, 0..) |arg, i| {
                    if (i > 0) {
                        if (pat_len >= pat_buf.len) return .{ .err = .{ .message = "extract pattern exceeds 128 bytes" } };
                        pat_buf[pat_len] = ' ';
                        pat_len += 1;
                    }
                    if (pat_len + arg.len > pat_buf.len) {
                        return .{ .err = .{ .message = "extract pattern exceeds 128 bytes" } };
                    }
                    @memcpy(pat_buf[pat_len .. pat_len + arg.len], arg);
                    pat_len += arg.len;
                }
                ctrl.setExtractPattern(pat_buf[0..pat_len]) catch |err| {
                    const msg = if (ctrl.model.diagnostic) |d| d else @errorName(err);
                    return .{ .err = .{ .message = msg } };
                };
                const msg = std.fmt.bufPrint(&self.diag_msg_buf, "Extract: {s}", .{ctrl.model.extract_pattern.?.patternSlice()}) catch "Extract pattern set";
                return .{ .ok = msg };
            },
            .fuzzer_chain_start => {
                const ctrl = self.fuzzer_controller orelse return .{ .err = .{ .message = "Fuzzer not initialized" } };
                ctrl.startChain(false) catch |err| {
                    if (err == error.NeedsConfirmation) {
                        if (ctrl.model.confirmation) |conf| {
                            self.confirmation_modal = .{
                                .prompt = conf.prompt,
                                .action = .fuzzer_chain_start,
                            };
                            return .{ .needs_confirmation = self.confirmation_modal.? };
                        }
                    }
                    const msg = if (ctrl.model.diagnostic) |d| d else @errorName(err);
                    return .{ .err = .{ .message = msg } };
                };
                const count: u64 = if (ctrl.model.chain_source) |*ch| ch.count() else 0;
                const msg = std.fmt.bufPrint(&self.diag_msg_buf, "Chained draft: {d} extracts", .{count}) catch "Chained draft created";
                return .{ .ok = msg };
            },
            .fuzzer_chain_status => {
                const ctrl = self.fuzzer_controller orelse return .{ .err = .{ .message = "Fuzzer not initialized" } };
                return .{ .ok = ctrl.formatChainStatus(&self.diag_msg_buf) };
            },
            .cookies_clear => {
                self.cookie_jar.clear();
                return .{ .ok = "Cookies cleared" };
            },
            .cookies => {
                if (request.args.len > 1) return .{ .err = .{ .message = "Usage: /cookies [list|clear]" } };
                if (request.args.len == 1) {
                    const sub = request.args[0];
                    if (std.ascii.eqlIgnoreCase(sub, "list")) {
                        var raw_opt: ?[]u8 = null;
                        if (self.active_tab == .repeater) {
                            if (self.repeater_manager) |mgr| {
                                if (mgr.getSelectedTab()) |tab| {
                                    raw_opt = tab.editor.document.buffer.toOwnedSlice(self.allocator) catch null;
                                }
                            }
                        } else if (self.active_tab == .fuzzer) {
                            if (self.fuzzer_controller) |ctrl| {
                                raw_opt = ctrl.model.editor.document.buffer.toOwnedSlice(self.allocator) catch null;
                            }
                        }
                        defer if (raw_opt) |raw| self.allocator.free(raw);
                        var host_buf: [256]u8 = undefined;
                        var host: ?[]const u8 = null;
                        if (raw_opt) |raw| {
                            if (@import("../cookies/apply.zig").extractHost(raw)) |h| {
                                const n = @min(h.len, host_buf.len);
                                @memcpy(host_buf[0..n], h[0..n]);
                                host = host_buf[0..n];
                            }
                        }
                        const list = self.cookie_jar.formatList(&self.cookie_list_buf, host, std.time.timestamp());
                        return .{ .ok = list };
                    }
                    if (std.ascii.eqlIgnoreCase(sub, "clear")) {
                        return .{ .needs_confirmation = .{
                            .prompt = "Clear all stored cookies? [y/N]",
                            .action = .cookies_clear,
                        } };
                    }
                    return .{ .err = .{ .message = "Usage: /cookies [list|clear]" } };
                }

                switch (self.active_tab) {
                    .repeater => {
                        const mgr = self.repeater_manager orelse return .{ .err = .{ .message = "Repeater not initialized" } };
                        const tab = mgr.getSelectedTab() orelse return .{ .err = .{ .message = "No Repeater tab selected" } };
                        tab.cookies_enabled = !tab.cookies_enabled;
                        return .{ .ok = if (tab.cookies_enabled) "Cookie auto-attach: on" else "Cookie auto-attach: off" };
                    },
                    .fuzzer => {
                        const ctrl = self.fuzzer_controller orelse return .{ .err = .{ .message = "Fuzzer not initialized" } };
                        ctrl.model.cookies_enabled = !ctrl.model.cookies_enabled;
                        return .{ .ok = if (ctrl.model.cookies_enabled) "Cookie auto-attach: on" else "Cookie auto-attach: off" };
                    },
                    else => return .{ .err = .{ .message = "Cookie toggle applies in Repeater or Fuzzer" } },
                }
            },
        }
    }

    fn currentKeybindContext(self: *App) keybind.Context {
        if (self.mode == .action or self.mode == .command or self.mode == .search) return .dock;
        if (self.active_tab == .settings) return .settings;
        if (self.getNormalEditorTarget() != null) return .editor;
        if (self.active_tab == .fuzzer) {
            if (self.fuzzer_controller) |ctrl| {
                if (ctrl.model.active_pane == .results) return .results;
            }
        }
        return .history;
    }

    fn isLegacySendKey(key: KeyEvent) bool {
        if (key.key == .enter and (key.modifiers.ctrl or key.modifiers.alt)) return true;
        if (key.modifiers.ctrl and key.key == .char and (key.ch == 's' or key.ch == 'S')) return true;
        return false;
    }

    fn handleKeybindSendOverride(self: *App, key: KeyEvent) bool {
        if (self.keymap.len == 0) return false;
        if (!isLegacySendKey(key)) return false;
        const tok = keybind.tokenFromEvent(key) orelse return false;
        const spec = keybind.KeySpec{ .tokens = .{ tok, .{} }, .len = 1 };
        switch (self.keymap.resolve(.global, spec)) {
            .action => |a| {
                self.dispatchKeybindAction(.global, a);
                return true;
            },
            .unbound => return true,
            else => return false,
        }
    }

    fn handleKeybindNormal(self: *App, key: KeyEvent) bool {
        if (self.keymap.len == 0) return false;
        if (self.mode != .normal and self.mode != .intercept) return false;
        const tok = keybind.tokenFromEvent(key) orelse return false;
        const now_ms = std.time.milliTimestamp();
        self.kb_accum.push(tok, now_ms);
        const ctx = self.currentKeybindContext();
        const seq = self.kb_accum.spec();
        switch (self.keymap.resolve(ctx, seq)) {
            .pending => return true,
            .action => |a| {
                self.kb_accum.reset();
                self.dispatchKeybindAction(ctx, a);
                return true;
            },
            .unbound => {
                self.kb_accum.reset();
                return true;
            },
            .none => {
                const had_multi = self.kb_accum.len > 1;
                self.kb_accum.reset();
                if (had_multi) {
                    self.kb_accum.push(tok, now_ms);
                    switch (self.keymap.resolve(ctx, self.kb_accum.spec())) {
                        .pending => return true,
                        .action => |a| {
                            self.kb_accum.reset();
                            self.dispatchKeybindAction(ctx, a);
                            return true;
                        },
                        .unbound => {
                            self.kb_accum.reset();
                            return true;
                        },
                        .none => {
                            self.kb_accum.reset();
                            return false;
                        },
                    }
                }
                return false;
            },
        }
    }

    fn keybindToVim(id: keybind.ActionId) ?vim.Action {
        return switch (id) {
            .move_up => .move_up,
            .move_down => .move_down,
            .jump_top => .jump_top,
            .jump_bottom => .jump_bottom,
            .page_up, .scroll_page_up => .scroll_page_up,
            .page_down, .scroll_page_down => .scroll_page_down,
            .scroll_half_up => .scroll_half_up,
            .scroll_half_down => .scroll_half_down,
            .cycle_focus => .cycle_focus,
            .cycle_focus_previous => .cycle_focus_previous,
            .focus_left => .focus_left,
            .focus_right => .focus_right,
            .focus_up => .focus_up,
            .focus_down => .focus_down,
            .next_workspace => .next_workspace,
            .previous_workspace => .previous_workspace,
            .select_workspace_1 => .{ .select_workspace = 1 },
            .select_workspace_2 => .{ .select_workspace = 2 },
            .select_workspace_3 => .{ .select_workspace = 3 },
            .select_workspace_4 => .{ .select_workspace = 4 },
            .select_workspace_5 => .{ .select_workspace = 5 },
            .select_workspace_6 => .{ .select_workspace = 6 },
            .close_context => .close_context,
            .quit => .quit,
            .open_action_dock => .open_action_dock,
            .open_command_dock => .open_command_dock,
            .search_next => .search_next,
            .search_prev => .search_prev,
            .move_word_forward => .move_word_forward,
            .move_word_backward => .move_word_backward,
            .move_line_start => .move_line_start,
            .move_first_non_whitespace => .move_first_non_whitespace,
            .move_line_end => .move_line_end,
            .enter_visual_char => .enter_visual_char,
            .enter_visual_line => .enter_visual_line,
            .toggle_intercept => .toggle_intercept,
            .forward_held => .forward_held,
            .drop_held => .drop_held,
            .forward_all => .forward_all,
            .edit_held => .edit_held,
            .clone_fuzzer => .clone_fuzzer,
            .next_held => .next_held,
            .previous_held => .previous_held,
            .open_repeater => .open_repeater,
            .repeater_send => .repeater_send,
            .new_repeater_tab => .new_repeater_tab,
            .close_repeater_tab => .close_repeater_tab,
            .toggle_history => .toggle_history,
            .next_repeater_instance => .next_repeater_instance,
            .previous_repeater_instance => .previous_repeater_instance,
            .select_repeater_instance_1 => .{ .select_repeater_instance = 1 },
            .select_repeater_instance_2 => .{ .select_repeater_instance = 2 },
            .select_repeater_instance_3 => .{ .select_repeater_instance = 3 },
            .select_repeater_instance_4 => .{ .select_repeater_instance = 4 },
            .select_repeater_instance_5 => .{ .select_repeater_instance = 5 },
            .select_repeater_instance_6 => .{ .select_repeater_instance = 6 },
            .yank => .yank_document,
            else => null,
        };
    }

    fn applyEditorKeybindAction(self: *App, ed: *@import("editor/mod.zig").Editor, id: keybind.ActionId) bool {
        const vp_h: usize = if (self.terminal.rows > 6) self.terminal.rows - 6 else 1;
        const vp_w: usize = if (self.terminal.cols > 4) self.terminal.cols - 4 else 1;
        switch (id) {
            .move_left => _ = ed.applyAction(.move_left, vp_h, vp_w) catch false,
            .move_right => _ = ed.applyAction(.move_right, vp_h, vp_w) catch false,
            .move_up => _ = ed.applyAction(.move_up, vp_h, vp_w) catch false,
            .move_down => _ = ed.applyAction(.move_down, vp_h, vp_w) catch false,
            .move_word_forward => _ = ed.applyAction(.move_word_forward, vp_h, vp_w) catch false,
            .move_word_backward => _ = ed.applyAction(.move_word_backward, vp_h, vp_w) catch false,
            .move_word_end => _ = ed.applyAction(.move_word_end, vp_h, vp_w) catch false,
            .move_line_start => _ = ed.applyAction(.move_home, vp_h, vp_w) catch false,
            .move_first_non_whitespace => _ = ed.applyAction(.move_first_non_whitespace, vp_h, vp_w) catch false,
            .move_line_end => _ = ed.applyAction(.move_end, vp_h, vp_w) catch false,
            .jump_top => _ = ed.applyAction(.move_top, vp_h, vp_w) catch false,
            .jump_bottom => _ = ed.applyAction(.move_bottom, vp_h, vp_w) catch false,
            .delete_char => {
                _ = ed.applyAction(.delete, vp_h, vp_w) catch false;
                ed.dirty = true;
            },
            .enter_insert => {
                self.mode = .insert;
                self.status_message = null;
            },
            .append_insert => {
                _ = ed.applyAction(.move_right, vp_h, vp_w) catch false;
                self.mode = .insert;
                self.status_message = null;
            },
            .insert_line_start => {
                _ = ed.applyAction(.move_first_non_whitespace, vp_h, vp_w) catch false;
                self.mode = .insert;
                self.status_message = null;
            },
            .append_line_end => {
                _ = ed.applyAction(.move_end, vp_h, vp_w) catch false;
                self.mode = .insert;
                self.status_message = null;
            },
            .open_line_below => {
                _ = ed.applyAction(.move_end, vp_h, vp_w) catch false;
                _ = ed.applyAction(.{ .insert_codepoint = '\n' }, vp_h, vp_w) catch false;
                ed.dirty = true;
                self.mode = .insert;
                self.status_message = null;
            },
            .open_line_above => {
                _ = ed.applyAction(.move_home, vp_h, vp_w) catch false;
                _ = ed.applyAction(.{ .insert_codepoint = '\n' }, vp_h, vp_w) catch false;
                _ = ed.applyAction(.move_up, vp_h, vp_w) catch false;
                ed.dirty = true;
                self.mode = .insert;
                self.status_message = null;
            },
            else => return false,
        }
        return true;
    }

    fn dispatchKeybindAction(self: *App, ctx: keybind.Context, id: keybind.ActionId) void {
        if (ctx == .editor) {
            if (self.getNormalEditorTarget()) |ed| {
                if (self.applyEditorKeybindAction(ed, id)) return;
            }
        }
        switch (id) {
            .delete_char, .enter_insert, .append_insert, .insert_line_start, .append_line_end, .open_line_below, .open_line_above, .move_left, .move_right, .move_word_end => return,
            .cycle_sort => {
                if (self.fuzzer_controller) |ctrl| ctrl.cycleSort();
                return;
            },
            else => {},
        }
        if (keybindToVim(id)) |va| self.performVimAction(va);
    }

    pub fn dispatchAction(self: *App, action: vim.Action) void {
        // Proxy and Repeater actions are workspace-scoped. Keystrokes in the
        // wrong workspace are inert instead of leaking generic "no held
        // request" / "cloned" diagnostics from another workspace.
        const proxy_only = switch (action) {
            .toggle_intercept, .forward_held, .drop_held, .forward_all, .clone_fuzzer, .previous_held, .next_held, .open_repeater => true,
            else => false,
        };
        if (proxy_only and self.active_tab != .proxy) return;
        const repeater_only = switch (action) {
            .repeater_send, .new_repeater_tab, .close_repeater_tab, .toggle_history, .next_repeater_instance, .previous_repeater_instance => true,
            else => false,
        };
        if (repeater_only and self.active_tab != .repeater) return;

        const act_id: ?@import("command.zig").ActionId = switch (action) {
            .toggle_intercept => .intercept_toggle,
            .forward_held => .intercept_forward,
            .drop_held => .intercept_drop,
            .forward_all => .intercept_forward_all,
            .edit_held => .intercept_edit,
            .clone_fuzzer => .fuzzer_open_from_proxy,
            .previous_held => .intercept_previous,
            .next_held => .intercept_next,
            .open_repeater => .proxy_open_repeater,
            .repeater_send => .repeater_send,
            .new_repeater_tab => .repeater_new,
            .close_repeater_tab => .repeater_close,
            .toggle_history => .repeater_history,
            .next_repeater_instance => .repeater_next,
            .previous_repeater_instance => .repeater_previous,
            .quit, .close_context => .app_quit,
            else => null,
        };

        if (act_id) |id| {
            const res = self.executeAction(.{ .id = id });
            switch (res) {
                .ok => |msg| self.status_message = if (msg.len > 0) msg else null,
                .needs_confirmation => |conf| {
                    self.confirmation_modal = conf;
                    self.status_message = conf.prompt;
                },
                .err => |diag| self.status_message = diag.message,
            }
        }
    }

    fn pickerPrefix(kind: picker_mod.Kind) []const u8 {
        return switch (kind) {
            .find, .repeater_find => "/find ",
            .filter => "/filter ",
            .replays => "/replays ",
        };
    }

    fn appendDockText(self: *App, text: []const u8) void {
        if (std.unicode.Utf8View.init(text)) |view_const| {
            var view = view_const;
            var it = view.iterator();
            while (it.nextCodepoint()) |cp| self.dock.appendChar(cp);
        } else |_| {
            for (text) |b| self.dock.appendChar(b);
        }
    }

    fn beginPicker(self: *App, kind: picker_mod.Kind, initial: []const u8) void {
        if (kind == .repeater_find) self.syncRepeaterResponseView();
        if (kind == .replays) self.repeater_find_match = null;
        self.picker.clear();
        self.picker.active = true;
        self.picker.kind = kind;
        self.mode = .search;
        self.dock.clear();
        self.dock.setText(pickerPrefix(kind));
        self.appendDockText(initial);
        self.refreshPicker();
    }

    pub fn pickerQuery(self: *const App) []const u8 {
        if (!self.picker.active) return "";
        const prefix = pickerPrefix(self.picker.kind);
        const text = self.dock.getText();
        if (text.len < prefix.len) return "";
        if (!std.mem.eql(u8, text[0..prefix.len], prefix)) return "";
        return text[prefix.len..];
    }

    fn closePicker(self: *App) void {
        self.picker.clear();
        self.mode = .normal;
        self.dock.clear();
        self.key_accum.clear();
        self.editor_g_pending = false;
    }

    fn cancelPicker(self: *App) void {
        self.closePicker();
    }

    fn pickerMaxVisibleRows(self: *const App) usize {
        const rows = self.terminal.rows;
        if (rows <= 14) return 3;
        return @min(@as(usize, rows - 14), 10);
    }

    fn pickerTextMatches(label: []const u8, detail: []const u8, query: []const u8) bool {
        if (query.len == 0) return true;
        if (std.ascii.indexOfIgnoreCase(label, query) != null) return true;
        return std.ascii.indexOfIgnoreCase(detail, query) != null;
    }

    fn sanitizeSnippet(src: []const u8, out: []u8) []const u8 {
        var n: usize = 0;
        for (src) |b| {
            if (n >= out.len) break;
            out[n] = if (b < 0x20 or b == 0x7f) ' ' else b;
            n += 1;
        }
        return out[0..n];
    }

    fn addRawOccurrences(
        self: *App,
        ev: *const Event,
        raw: []const u8,
        location: []const u8,
        focus: picker_mod.Focus,
        query: []const u8,
        added: *bool,
    ) void {
        var start: usize = 0;
        var line_no: usize = 1;
        while (start < raw.len and self.picker.items_len < picker_mod.max_items) {
            const nl = std.mem.indexOfScalarPos(u8, raw, start, '\n') orelse raw.len;
            var end = nl;
            if (end > start and raw[end - 1] == '\r') end -= 1;
            const line = raw[start..end];
            if (std.ascii.indexOfIgnoreCase(line, query)) |pos| {
                const item = self.picker.addItem() orelse break;
                item.kind = .find_occurrence;
                item.exchange_id = ev.id;
                item.is_tunnel = false;
                item.focus = focus;
                item.setLabelFmt("#{d} {s} {s} {s}{s}", .{ ev.id, location, ev.getMethod(), ev.getHost(), ev.getPath() });
                const pre: usize = 28;
                const post: usize = 64;
                const slice_start = if (pos > pre) pos - pre else 0;
                const slice_end = @min(line.len, pos + query.len + post);
                var clean_buf: [180]u8 = undefined;
                const clean = sanitizeSnippet(line[slice_start..slice_end], &clean_buf);
                item.setDetailFmt("L{d} {s}{s}{s}", .{
                    line_no,
                    if (slice_start > 0) "..." else "",
                    clean,
                    if (slice_end < line.len) "..." else "",
                });
                added.* = true;
            }
            if (nl >= raw.len) break;
            start = nl + 1;
            line_no += 1;
        }
    }

    fn buildFindPickerItems(self: *App, query: []const u8) void {
        const events = self.getVisibleEvents();
        if (query.len == 0) {
            for (events) |*ev| {
                const item = self.picker.addItem() orelse break;
                item.kind = .find_occurrence;
                item.exchange_id = ev.id;
                item.is_tunnel = ev.isConnectMethod();
                item.focus = .request;
                item.setLabelFmt("#{d} {s} {s}{s}", .{ ev.id, ev.getMethod(), ev.getHost(), ev.getPath() });
                if (ev.status) |st| {
                    item.setDetailFmt("{s}  status {d}", .{ @tagName(ev.state), st });
                } else {
                    item.setDetailFmt("{s}", .{@tagName(ev.state)});
                }
            }
            return;
        }

        for (events) |*ev| {
            if (self.picker.items_len >= picker_mod.max_items) break;
            var added = false;
            if (!ev.isConnectMethod()) {
                if (self.session_store) |store| {
                    if (store.get(ev.id)) |ex| {
                        self.addRawOccurrences(ev, ex.request_raw, "REQ", .request, query, &added);
                        if (ex.response_raw) |raw| {
                            self.addRawOccurrences(ev, raw, "RES", .response, query, &added);
                        }
                    }
                }
            }
            if (!added and search.eventMatches(ev, query)) {
                const item = self.picker.addItem() orelse break;
                item.kind = .find_occurrence;
                item.exchange_id = ev.id;
                item.is_tunnel = ev.isConnectMethod();
                item.focus = .request;
                item.setLabelFmt("#{d} {s} {s}{s}", .{ ev.id, ev.getMethod(), ev.getHost(), ev.getPath() });
                if (ev.status) |st| {
                    item.setDetailFmt("summary match  status {d}", .{st});
                } else {
                    item.setDetail("summary match");
                }
            }
        }
    }

    fn parsePickerFilter(self: *App, text: []const u8) filter_mod.ParseFilterResult {
        var args: [17]filter_mod.LocatedArg = undefined;
        var n: usize = 0;
        var i: usize = 0;
        while (i < text.len and n < args.len) {
            while (i < text.len and (text[i] == ' ' or text[i] == '\t' or text[i] == '\n' or text[i] == '\r')) : (i += 1) {}
            if (i >= text.len) break;
            const start = i;
            while (i < text.len and text[i] != ' ' and text[i] != '\t' and text[i] != '\n' and text[i] != '\r') : (i += 1) {}
            args[n] = .{ .bytes = text[start..i], .start_byte = @intCast(start) };
            n += 1;
        }
        return filter_mod.parseFilter(self.allocator, args[0..n]);
    }

    fn filterQueryMatchCount(self: *const App, filter: *const filter_mod.CompiledFilter) usize {
        var count: usize = 0;
        for (self.events.items) |*ev| {
            const item = self.filterSessionItem(ev);
            if (filter_mod.matchesSessionItem(filter, item)) count += 1;
        }
        return count;
    }

    fn addFilterOptionItem(self: *App, query: []const u8, label: []const u8, detail: []const u8) void {
        if (self.picker.items_len >= picker_mod.max_items) return;
        if (!pickerTextMatches(label, detail, query)) return;
        const item = self.picker.addItem() orelse return;
        item.kind = .filter_option;
        item.setLabel(label);
        item.setDetail(detail);
    }

    fn buildFilterPickerItems(self: *App, raw_query: []const u8) void {
        const query = std.mem.trim(u8, raw_query, " \t\r\n");

        if (query.len > 0) {
            const parse_res = self.parsePickerFilter(query);
            switch (parse_res) {
                .ok => |compiled_val| {
                    var compiled = compiled_val;
                    defer compiled.deinit();
                    const count = self.filterQueryMatchCount(&compiled);
                    if (self.picker.addItem()) |item| {
                        item.kind = .apply_filter;
                        item.setLabelFmt("Apply filter: {s}", .{query});
                        item.setDetailFmt("{d} matching request{s}", .{ count, if (count == 1) "" else "s" });
                    }
                    for (self.events.items) |*ev| {
                        if (self.picker.items_len >= picker_mod.max_items) break;
                        const sitem = self.filterSessionItem(ev);
                        if (!filter_mod.matchesSessionItem(&compiled, sitem)) continue;
                        const item = self.picker.addItem() orelse break;
                        item.kind = .filter_request;
                        item.exchange_id = ev.id;
                        item.is_tunnel = ev.isConnectMethod();
                        item.focus = .request;
                        item.setLabelFmt("#{d} {s} {s}{s}", .{ ev.id, ev.getMethod(), ev.getHost(), ev.getPath() });
                        if (ev.status) |st| {
                            item.setDetailFmt("{s}  status {d}", .{ @tagName(ev.state), st });
                        } else {
                            item.setDetailFmt("{s}", .{@tagName(ev.state)});
                        }
                    }
                    return;
                },
                .err => {},
            }
        }

        const query_is_clear = std.ascii.eqlIgnoreCase(query, "clear");
        if (query_is_clear or (self.active_filter != null and pickerTextMatches("clear", "Remove active filter", query))) {
            if (self.picker.addItem()) |item| {
                item.kind = .clear_filter;
                item.setLabel("clear");
                item.setDetail("Remove active filter");
            }
        }

        var statuses: [32]u16 = undefined;
        var status_counts: [32]usize = [_]usize{0} ** 32;
        var status_n: usize = 0;
        var methods: [16][]const u8 = undefined;
        var method_counts: [16]usize = [_]usize{0} ** 16;
        var method_n: usize = 0;
        var hosts: [24][]const u8 = undefined;
        var host_counts: [24]usize = [_]usize{0} ** 24;
        var host_n: usize = 0;

        for (self.events.items) |*ev| {
            const sitem = self.filterSessionItem(ev);
            if (sitem.status) |st| {
                var found = false;
                for (statuses[0..status_n], 0..) |sv, i| {
                    if (sv == st) {
                        status_counts[i] += 1;
                        found = true;
                        break;
                    }
                }
                if (!found and status_n < statuses.len) {
                    statuses[status_n] = st;
                    status_counts[status_n] = 1;
                    status_n += 1;
                }
            }
            if (sitem.method.len > 0) {
                var found = false;
                for (methods[0..method_n], 0..) |mv, i| {
                    if (std.ascii.eqlIgnoreCase(mv, sitem.method)) {
                        method_counts[i] += 1;
                        found = true;
                        break;
                    }
                }
                if (!found and method_n < methods.len) {
                    methods[method_n] = sitem.method;
                    method_counts[method_n] = 1;
                    method_n += 1;
                }
            }
            if (sitem.host.len > 0) {
                var found = false;
                for (hosts[0..host_n], 0..) |hv, i| {
                    if (std.ascii.eqlIgnoreCase(hv, sitem.host)) {
                        host_counts[i] += 1;
                        found = true;
                        break;
                    }
                }
                if (!found and host_n < hosts.len) {
                    hosts[host_n] = sitem.host;
                    host_counts[host_n] = 1;
                    host_n += 1;
                }
            }
        }

        var label_buf: [192]u8 = undefined;
        var detail_buf: [240]u8 = undefined;
        for (statuses[0..status_n], 0..) |st, i| {
            const label = std.fmt.bufPrint(&label_buf, "status={d}", .{st}) catch continue;
            const detail = std.fmt.bufPrint(&detail_buf, "{d} request{s}", .{ status_counts[i], if (status_counts[i] == 1) "" else "s" }) catch "";
            self.addFilterOptionItem(query, label, detail);
        }
        for (methods[0..method_n], 0..) |method, i| {
            const label = std.fmt.bufPrint(&label_buf, "method={s}", .{method}) catch continue;
            const detail = std.fmt.bufPrint(&detail_buf, "{d} request{s}", .{ method_counts[i], if (method_counts[i] == 1) "" else "s" }) catch "";
            self.addFilterOptionItem(query, label, detail);
        }
        for (hosts[0..host_n], 0..) |host, i| {
            const label = std.fmt.bufPrint(&label_buf, "host={s}", .{host}) catch continue;
            const detail = std.fmt.bufPrint(&detail_buf, "{d} request{s}", .{ host_counts[i], if (host_counts[i] == 1) "" else "s" }) catch "";
            self.addFilterOptionItem(query, label, detail);
        }

        const FilterTemplate = struct { label: []const u8, detail: []const u8 };
        const templates = [_]FilterTemplate{
            .{ .label = "status=", .detail = "HTTP status code or range, e.g. 200, 400..499" },
            .{ .label = "method=", .detail = "HTTP method, e.g. GET, POST" },
            .{ .label = "host=", .detail = "Host glob, e.g. *.example.com" },
            .{ .label = "path=", .detail = "Exact path or path~regex, e.g. path=/login" },
            .{ .label = "content_type=", .detail = "MIME alias: json, html, form, xml, or type/subtype" },
            .{ .label = "error_state=true", .detail = "Only failed or timed-out exchanges" },
            .{ .label = "error_state=false", .detail = "Only exchanges without terminal errors" },
        };
        for (templates) |tmpl| {
            if (!pickerTextMatches(tmpl.label, tmpl.detail, query)) continue;
            if (self.picker.items_len >= picker_mod.max_items) break;
            const item = self.picker.addItem() orelse break;
            item.kind = .filter_template;
            item.setLabel(tmpl.label);
            item.setDetail(tmpl.detail);
        }
    }

    fn addRepeaterFindItem(
        self: *App,
        line: []const u8,
        line_no: usize,
        line_start: usize,
        rel_pos: usize,
        match_len: usize,
    ) void {
        if (self.picker.items_len >= picker_mod.max_items) return;
        const item = self.picker.addItem() orelse return;
        item.kind = .repeater_find_occurrence;
        item.response_line = line_no;
        item.match_start = line_start + rel_pos;
        item.match_len = match_len;
        if (match_len > 0) {
            item.setLabelFmt("L{d} col {d}", .{ line_no, rel_pos + 1 });
            const pre: usize = 32;
            const post: usize = 72;
            const slice_start = if (rel_pos > pre) rel_pos - pre else 0;
            const slice_end = @min(line.len, rel_pos + match_len + post);
            var clean_buf: [180]u8 = undefined;
            const clean = sanitizeSnippet(line[slice_start..slice_end], &clean_buf);
            item.setDetailFmt("{s}{s}{s}", .{
                if (slice_start > 0) "..." else "",
                clean,
                if (slice_end < line.len) "..." else "",
            });
        } else {
            item.setLabelFmt("L{d}", .{line_no});
            var clean_buf: [160]u8 = undefined;
            const clean = sanitizeSnippet(line[0..@min(line.len, 120)], &clean_buf);
            item.setDetail(if (clean.len > 0) clean else "(empty line)");
        }
    }

    fn buildRepeaterFindItems(self: *App, query: []const u8) void {
        const text = self.repeaterDisplayText();
        if (text.len == 0) return;
        var line_start: usize = 0;
        var line_no: usize = 1;
        while (line_start < text.len and self.picker.items_len < picker_mod.max_items) {
            const nl = std.mem.indexOfScalarPos(u8, text, line_start, '\n') orelse text.len;
            var line_end = nl;
            if (line_end > line_start and text[line_end - 1] == '\r') line_end -= 1;
            const line = text[line_start..line_end];

            if (query.len == 0) {
                if (line.len > 0) self.addRepeaterFindItem(line, line_no, line_start, 0, 0);
            } else {
                var search_from: usize = 0;
                while (search_from <= line.len and self.picker.items_len < picker_mod.max_items) {
                    const pos_rel = std.ascii.indexOfIgnoreCase(line[search_from..], query) orelse break;
                    const pos = search_from + pos_rel;
                    self.addRepeaterFindItem(line, line_no, line_start, pos, query.len);
                    search_from = pos + @max(query.len, 1);
                }
            }
            if (nl >= text.len) break;
            line_start = nl + 1;
            line_no += 1;
        }
    }

    fn buildReplaysPickerItems(self: *App, raw_query: []const u8) void {
        const query = std.mem.trim(u8, raw_query, " \t\r\n");
        const mgr = self.repeater_manager orelse return;
        const tab = mgr.getSelectedTab() orelse return;
        const total = tab.history.items.len;
        var display_idx: usize = 0;
        while (display_idx < total and self.picker.items_len < picker_mod.max_items) : (display_idx += 1) {
            const actual = total - 1 - display_idx;
            const rec = &tab.history.items[actual];
            var req_end = rec.request_raw.len;
            if (std.mem.indexOfAny(u8, rec.request_raw, "\r\n")) |idx| req_end = idx;
            const req_line = rec.request_raw[0..req_end];
            var clean_req_buf: [140]u8 = undefined;
            const clean_req = sanitizeSnippet(req_line[0..@min(req_line.len, 110)], &clean_req_buf);

            var stat_buf: [16]u8 = undefined;
            var dur_buf: [24]u8 = undefined;
            var bytes_buf: [16]u8 = undefined;
            var stat_str: []const u8 = "ERR";
            var dur_str: []const u8 = "---";
            var bytes_str: []const u8 = "0 B";
            if (rec.response) |*resp| {
                if (resp.status) |st| {
                    stat_str = std.fmt.bufPrint(&stat_buf, "{d}", .{st}) catch "---";
                } else {
                    stat_str = "RESP";
                }
                const ms = resp.duration_ns / std.time.ns_per_ms;
                dur_str = std.fmt.bufPrint(&dur_buf, "{d}ms", .{ms}) catch "---";
                bytes_str = view_mod.formatSize(&bytes_buf, resp.raw.len);
            } else if (rec.error_message) |msg| {
                var clean_err_buf: [64]u8 = undefined;
                const clean_err = sanitizeSnippet(msg[0..@min(msg.len, 48)], &clean_err_buf);
                bytes_str = clean_err;
            }

            var label_buf: [192]u8 = undefined;
            var detail_buf: [240]u8 = undefined;
            const label = std.fmt.bufPrint(&label_buf, "#{d}  {s}", .{ display_idx + 1, clean_req }) catch "replay";
            const detail = std.fmt.bufPrint(&detail_buf, "{s} · {s} · {s}", .{ stat_str, dur_str, bytes_str }) catch "replay";
            if (!pickerTextMatches(label, detail, query)) continue;

            const item = self.picker.addItem() orelse break;
            item.kind = .replay_history;
            item.history_index = display_idx;
            item.setLabel(label);
            item.setDetail(detail);
        }
    }

    fn refreshPicker(self: *App) void {
        if (!self.picker.active) return;
        self.picker.items_len = 0;
        const query = self.pickerQuery();
        switch (self.picker.kind) {
            .find => self.buildFindPickerItems(query),
            .filter => self.buildFilterPickerItems(query),
            .repeater_find => self.buildRepeaterFindItems(query),
            .replays => self.buildReplaysPickerItems(query),
        }
        self.picker.clampSelection();
        if (self.picker.kind == .repeater_find) self.scrollRepeaterResponseToSelectedFind();
    }

    fn repeaterResponsePaneWidth(self: *const App) usize {
        const cols: usize = self.terminal.cols;
        if (cols < 100) return cols;
        const left = (cols - 1) / 2;
        return cols - left - 1;
    }

    fn scrollRepeaterResponseToOffset(self: *App, offset: usize) void {
        const text = self.repeaterDisplayText();
        if (text.len == 0) {
            self.repeater_response_scroll_offset = 0;
            return;
        }
        const row = @import("views/repeater_response.zig").rowForOffset(text, self.repeaterResponsePaneWidth(), true, offset);
        self.repeater_response_scroll_offset = if (row > 2) row - 2 else 0;
    }

    fn scrollRepeaterResponseToSelectedFind(self: *App) void {
        if (!self.picker.active or self.picker.kind != .repeater_find) return;
        const item = self.picker.selectedItem() orelse return;
        if (item.kind != .repeater_find_occurrence) return;
        if (item.match_len > 0) self.scrollRepeaterResponseToOffset(item.match_start);
    }

    fn repeaterMatchForRender(self: *const App) ?RepeaterFindMatch {
        if (self.picker.active and self.picker.kind == .repeater_find) {
            if (self.picker.selected >= self.picker.items_len) return null;
            const item = &self.picker.items[self.picker.selected];
            if (item.kind == .repeater_find_occurrence and item.match_len > 0) {
                return .{ .start = item.match_start, .len = item.match_len };
            }
            return null;
        }
        return self.repeater_find_match;
    }

    fn applyPickerFilter(self: *App, raw_expr: []const u8) bool {
        const expr = std.mem.trim(u8, raw_expr, " \t\r\n");
        if (expr.len == 0) return false;
        const parse_res = self.parsePickerFilter(expr);
        switch (parse_res) {
            .ok => |compiled_val| {
                self.proxy_list_mode = .history;
                self.scroll_offset = 0;
                self.panes[0].scroll_offset = 0;
                self.focus_ring.set(.history);
                self.panes[0].focused = true;
                self.panes[1].focused = false;
                self.panes[2].focused = false;
                self.replaceActiveFilter(compiled_val);
                while (self.filter_rebuild_in_progress) self.stepFilterRebuild();
                return true;
            },
            .err => |diag| {
                self.status_message = diag.message;
                return false;
            },
        }
    }

    fn selectPickerExchange(self: *App, item: *const picker_mod.Item) void {
        const exchange_id = item.exchange_id orelse return;
        self.active_tab = .proxy;
        self.proxy_list_mode = .history;
        self.scroll_offset = 0;
        self.panes[0].scroll_offset = 0;

        const vis = self.getVisibleEvents();
        var found_idx: ?usize = null;
        for (vis, 0..) |*ev, i| {
            if (ev.id == exchange_id and ev.isConnectMethod() == item.is_tunnel) {
                found_idx = i;
                break;
            }
        }
        if (found_idx == null) {
            // Fallback when the list is unfiltered but old history selection
            // was still on queue mode.
            const all = self.events.items;
            for (all, 0..) |*ev, i| {
                if (ev.id == exchange_id and ev.isConnectMethod() == item.is_tunnel) {
                    found_idx = i;
                    break;
                }
            }
        }
        if (found_idx) |idx| {
            self.selected_index = idx;
            self.adjustScroll();
            self.reloadProxySelectedExchange();
            const pane: PaneType = if (item.focus == .response) .response else .request;
            self.focus_ring.set(pane);
            self.panes[0].focused = false;
            self.panes[1].focused = (pane == .request);
            self.panes[2].focused = (pane == .response);
        }
    }

    fn acceptRepeaterFind(self: *App, item: *const picker_mod.Item) void {
        self.repeater_find_match = if (item.match_len > 0)
            .{ .start = item.match_start, .len = item.match_len }
        else
            null;
        self.focus_ring.set(.response);
        self.panes[0].focused = false;
        self.panes[1].focused = false;
        self.panes[2].focused = true;
        self.scrollRepeaterResponseToOffset(item.match_start);
        self.closePicker();
        if (item.match_len > 0) {
            self.status_message = std.fmt.bufPrint(&self.diag_msg_buf, "Match highlighted on line {d}", .{item.response_line}) catch "Match highlighted";
        } else {
            self.status_message = std.fmt.bufPrint(&self.diag_msg_buf, "Jumped to line {d}", .{item.response_line}) catch "Jumped";
        }
    }

    fn commitReplaySelection(self: *App, display_index: usize) void {
        const mgr = self.repeater_manager orelse return;
        const tab = mgr.getSelectedTab() orelse return;
        mgr.loadHistory(tab, display_index, false) catch |err| {
            if (err == error.DirtyRequiresConfirmation) {
                mgr.pending_load_history_index = display_index;
                const prompt = "Replace unsent edits with selected replay? [y/N]";
                self.confirmation_modal = .{
                    .prompt = prompt,
                    .action = .repeater_history,
                };
                self.status_message = prompt;
            } else {
                self.status_message = @errorName(err);
            }
            return;
        };
        mgr.pending_load_history_index = null;
        self.focus_ring.set(.request);
        self.repeater_response_scroll_offset = 0;
        self.closePicker();
        self.status_message = "Replay loaded";
    }

    fn acceptPickerSelection(self: *App) void {
        if (!self.picker.active) return;
        const item_ptr = self.picker.selectedItem() orelse {
            if (self.picker.kind == .filter) {
                const query = std.mem.trim(u8, self.pickerQuery(), " \t\r\n");
                if (query.len > 0) {
                    const parse_res = self.parsePickerFilter(query);
                    switch (parse_res) {
                        .ok => |compiled_val| {
                            var compiled = compiled_val;
                            compiled.deinit();
                        },
                        .err => |diag| self.status_message = diag.message,
                    }
                }
            }
            return;
        };
        const item = item_ptr.*;

        switch (item.kind) {
            .find_occurrence => {
                self.selectPickerExchange(&item);
                self.closePicker();
            },
            .filter_template => {
                self.dock.setText(pickerPrefix(.filter));
                self.appendDockText(item.label());
                self.picker.selected = 0;
                self.refreshPicker();
            },
            .clear_filter => {
                self.replaceActiveFilter(null);
                while (self.filter_rebuild_in_progress) self.stepFilterRebuild();
                self.proxy_list_mode = .history;
                self.focus_ring.set(.history);
                self.panes[0].focused = true;
                self.panes[1].focused = false;
                self.panes[2].focused = false;
                self.status_message = "Filter cleared";
                self.closePicker();
            },
            .filter_option => {
                self.dock.setText(pickerPrefix(.filter));
                self.appendDockText(item.label());
                self.picker.selected = 0;
                self.refreshPicker();
            },
            .apply_filter => {
                if (self.applyPickerFilter(self.pickerQuery())) {
                    self.status_message = "Filter applied";
                    self.closePicker();
                }
            },
            .filter_request => {
                var expr_buf: [512]u8 = undefined;
                const raw = std.mem.trim(u8, self.pickerQuery(), " \t\r\n");
                const n = @min(raw.len, expr_buf.len);
                @memcpy(expr_buf[0..n], raw[0..n]);
                if (self.applyPickerFilter(expr_buf[0..n])) {
                    self.selectPickerExchange(&item);
                    self.status_message = "Filter applied";
                    self.closePicker();
                }
            },
            .repeater_find_occurrence => self.acceptRepeaterFind(&item),
            .replay_history => {
                if (item.history_index) |idx| self.commitReplaySelection(idx);
            },
        }
    }

    pub fn focusedSearchTarget(self: *const App) search.Target {
        if (self.active_tab == .proxy) {
            switch (self.focus_ring.active()) {
                .history => return .proxy_history,
                .request => {
                    if (self.getProxySelectedExchangeId()) |ex_id| {
                        return .{ .proxy_request = ex_id };
                    }
                    return .proxy_history;
                },
                .response => {
                    if (self.getProxySelectedExchangeId()) |ex_id| {
                        return .{ .proxy_response = ex_id };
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
        self.search_state.original_selected_event_id = self.getSelectedExchangeId();
        self.search_state.original_scroll_offset = self.scroll_offset;
        self.dock.clear();
        self.dock.setText("/find ");
    }

    pub fn cancelSearch(self: *App) void {
        if (self.search_state.original_selected_event_id) |orig_id| {
            const vis = self.getVisibleEvents();
            for (vis, 0..) |ev, i| {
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
                        const vis = self.getVisibleEvents();
                        for (vis, 0..) |ev, i| {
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
                    try self.search_state.updateEventMatches(self.getVisibleEvents());
                    self.jumpToCurrentMatch();
                },
                .proxy_request, .proxy_response => {
                    // In-pane text matches will be evaluated during rendering or query update
                },
                else => {},
            }
        }
    }

    /// The editable buffer that owns Normal-mode keys, per Spec 505 §4.
    /// Unlike getActiveEditor (Insert-mode target), this is focus-aware so
    /// Proxy history keeps its list keys while a held request is not focused.
    fn getNormalEditorTarget(self: *App) ?*@import("editor/mod.zig").Editor {
        switch (self.active_tab) {
            .repeater => {
                if (self.focus_ring.active() != .request) return null;
                if (self.repeater_manager) |mgr| {
                    if (mgr.getSelectedTab()) |tab| return &tab.editor;
                }
                return null;
            },
            .fuzzer => {
                if (self.fuzzer_controller) |ctrl| {
                    if (ctrl.model.active_pane == .template) return &ctrl.model.editor;
                }
                return null;
            },
            .proxy => {
                // Only the held request's pane routes editor keys; History
                // keeps its list navigation and `x` keeps its intercept toggle.
                if (self.focus_ring.active() != .request) return null;
                if (self.proxy_list_mode != .queue) return null;
                if (self.intercept_controller) |ctrl| {
                    if (ctrl.queue.len > 0) {
                        const idx = @min(ctrl.selected_queue_index, ctrl.queue.len - 1);
                        if (ctrl.queue.peek(idx)) |held| {
                            return self.held_editors.getPtr(held.request.exchange_id);
                        }
                    }
                }
                return null;
            },
            else => return null,
        }
    }

    /// Routes one Normal-mode key to the focused editable buffer.
    /// Returns true when the key was consumed by the editor.
    fn routeEditorNormalKey(self: *App, ed: *@import("editor/mod.zig").Editor, key: KeyEvent) bool {
        const vp_h: usize = if (self.terminal.rows > 6) self.terminal.rows - 6 else 1;
        const vp_w: usize = if (self.terminal.cols > 4) self.terminal.cols - 4 else 1;

        if (key.key != .char) {
            // Arrow keys move the buffer cursor in an editor.
            switch (key.key) {
                .up => {
                    _ = ed.applyAction(.move_up, vp_h, vp_w) catch false;
                    return true;
                },
                .down => {
                    _ = ed.applyAction(.move_down, vp_h, vp_w) catch false;
                    return true;
                },
                .left => {
                    _ = ed.applyAction(.move_left, vp_h, vp_w) catch false;
                    return true;
                },
                .right => {
                    _ = ed.applyAction(.move_right, vp_h, vp_w) catch false;
                    return true;
                },
                else => return false,
            }
        }

        if (key.modifiers.ctrl or key.modifiers.alt) return false;

        // 'gg' chord: first g arms, second g jumps to the buffer top.
        if (self.editor_g_pending) {
            self.editor_g_pending = false;
            if (key.ch == 'g' or key.ch == 'G') {
                _ = ed.applyAction(.move_top, vp_h, vp_w) catch false;
                return true;
            }
            // Non-matching second key: fall through and process it normally
            // (Spec 306 §4); do not swallow the keystroke.
        }

        switch (key.ch) {
            'h' => {
                _ = ed.applyAction(.move_left, vp_h, vp_w) catch false;
                return true;
            },
            'l' => {
                _ = ed.applyAction(.move_right, vp_h, vp_w) catch false;
                return true;
            },
            'j' => {
                _ = ed.applyAction(.move_down, vp_h, vp_w) catch false;
                return true;
            },
            'k' => {
                _ = ed.applyAction(.move_up, vp_h, vp_w) catch false;
                return true;
            },
            'w' => {
                _ = ed.applyAction(.move_word_forward, vp_h, vp_w) catch false;
                return true;
            },
            'b' => {
                _ = ed.applyAction(.move_word_backward, vp_h, vp_w) catch false;
                return true;
            },
            'e' => {
                _ = ed.applyAction(.move_word_end, vp_h, vp_w) catch false;
                return true;
            },
            '0' => {
                _ = ed.applyAction(.move_home, vp_h, vp_w) catch false;
                return true;
            },
            '^' => {
                _ = ed.applyAction(.move_first_non_whitespace, vp_h, vp_w) catch false;
                return true;
            },
            '$' => {
                _ = ed.applyAction(.move_end, vp_h, vp_w) catch false;
                return true;
            },
            'G' => {
                _ = ed.applyAction(.move_bottom, vp_h, vp_w) catch false;
                return true;
            },
            'g' => {
                self.editor_g_pending = true;
                return true;
            },
            'x' => {
                // Spec 505 §4.5: in an editor, x deletes the character under
                // the cursor; it does not toggle interception.
                _ = ed.applyAction(.delete, vp_h, vp_w) catch false;
                ed.dirty = true;
                return true;
            },
            'i' => {
                self.mode = .insert;
                self.status_message = null;
                return true;
            },
            'a' => {
                _ = ed.applyAction(.move_right, vp_h, vp_w) catch false;
                self.mode = .insert;
                self.status_message = null;
                return true;
            },
            'I' => {
                _ = ed.applyAction(.move_first_non_whitespace, vp_h, vp_w) catch false;
                self.mode = .insert;
                self.status_message = null;
                return true;
            },
            'A' => {
                _ = ed.applyAction(.move_end, vp_h, vp_w) catch false;
                self.mode = .insert;
                self.status_message = null;
                return true;
            },
            'o' => {
                _ = ed.applyAction(.move_end, vp_h, vp_w) catch false;
                _ = ed.applyAction(.{ .insert_codepoint = '\n' }, vp_h, vp_w) catch false;
                ed.dirty = true;
                self.mode = .insert;
                self.status_message = null;
                return true;
            },
            'O' => {
                _ = ed.applyAction(.move_home, vp_h, vp_w) catch false;
                _ = ed.applyAction(.{ .insert_codepoint = '\n' }, vp_h, vp_w) catch false;
                _ = ed.applyAction(.move_up, vp_h, vp_w) catch false;
                ed.dirty = true;
                self.mode = .insert;
                self.status_message = null;
                return true;
            },
            else => return false,
        }
    }

    pub fn handleKey(self: *App, key: KeyEvent) void {
        // Confirmation modal handling (Spec 205 & 301)
        if (self.confirmation_modal) |conf| {
            if (key.key == .char and (key.ch == 'y' or key.ch == 'Y')) {
                switch (conf.action) {
                    .sessions_clear => {
                        self.events.clearRetainingCapacity();
                        self.visible_exchange_ids.clearRetainingCapacity();
                        self.visible_events.clearRetainingCapacity();
                        self.clearProxyViewers();
                        if (self.session_store) |store| store.clear();
                        self.status_message = "All captured sessions cleared";
                    },
                    .ca_regen => {
                        self.status_message = "Not available in this build";
                    },
                    .cookies_clear => {
                        self.cookie_jar.clear();
                        self.status_message = "Cookies cleared";
                    },
                    .import_confirm => {
                        self.confirmation_modal = null;
                        if (self.pending_import_har_path) |path| {
                            const res = self.runHarImport(path, true);
                            if (self.pending_import_har_path != null) {
                                self.allocator.free(self.pending_import_har_path.?);
                                self.pending_import_har_path = null;
                            }
                            switch (res) {
                                .ok => |msg| self.status_message = msg,
                                .err => |diag| self.status_message = diag.message,
                                .needs_confirmation => self.status_message = "Import still requires confirmation",
                            }
                        } else {
                            self.status_message = "No pending import";
                        }
                        return;
                    },
                    .app_quit => {
                        self.should_quit = true;
                    },
                    .repeater_close => {
                        if (self.repeater_manager) |mgr| {
                            if (mgr.pending_close_index) |idx| {
                                mgr.closeTab(idx, true) catch {};
                            } else {
                                mgr.closeTab(mgr.selected_index, true) catch {};
                            }
                            mgr.pending_close_index = null;
                        }
                        self.status_message = null;
                    },
                    .repeater_history => {
                        if (self.repeater_manager) |mgr| {
                            if (mgr.getSelectedTab()) |tab| {
                                if (mgr.pending_load_history_index) |idx| {
                                    mgr.loadHistory(tab, idx, true) catch {};
                                    mgr.pending_load_history_index = null;
                                    self.focus_ring.set(.request);
                                    self.repeater_response_scroll_offset = 0;
                                    if (self.picker.active and self.picker.kind == .replays) self.closePicker();
                                }
                            }
                        }
                    },
                    .fuzzer_open_from_proxy => {
                        if (self.fuzzer_controller) |ctrl| {
                            ctrl.handleConfirmation(true, self.session_store) catch |err| {
                                self.status_message = @errorName(err);
                                self.confirmation_modal = null;
                                return;
                            };
                            self.setActiveTab(.fuzzer);
                            self.status_message = "Cloned to Fuzzer";
                        }
                    },
                    .fuzzer_mark_position, .fuzzer_clear_positions, .fuzzer_start, .fuzzer_chain_start => {
                        if (self.fuzzer_controller) |ctrl| {
                            ctrl.handleConfirmation(true, self.session_store) catch |err| {
                                self.status_message = if (ctrl.model.diagnostic) |d| d else @errorName(err);
                            };
                        }
                    },
                    else => {},
                }
            } else {
                if (conf.action == .fuzzer_open_from_proxy or conf.action == .fuzzer_mark_position or conf.action == .fuzzer_clear_positions or conf.action == .fuzzer_start or conf.action == .fuzzer_chain_start) {
                    if (self.fuzzer_controller) |ctrl| {
                        ctrl.handleConfirmation(false, self.session_store) catch {};
                    }
                }
                if (conf.action == .import_confirm) {
                    if (self.pending_import_har_path) |p| {
                        self.allocator.free(p);
                        self.pending_import_har_path = null;
                    }
                }
                if (conf.action == .repeater_close) {
                    if (self.repeater_manager) |mgr| mgr.pending_close_index = null;
                }
                if (conf.action == .repeater_history) {
                    if (self.repeater_manager) |mgr| mgr.pending_load_history_index = null;
                }
            }
            self.confirmation_modal = null;
            self.status_message = null;
            return;
        }

        // Legacy confirmation prompt handling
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

        // Spec 409: user keybinding overlay (only active when [[keybindings]]
        // entries exist; an empty config keeps the legacy path byte-identical).
        if (self.keymap.len > 0) {
            if (self.mode == .normal or self.mode == .intercept) {
                if (self.handleKeybindNormal(key)) return;
            } else if (self.handleKeybindSendOverride(key)) {
                return;
            }
        }

        // Send gestures from any mode in Repeater (Spec 505 §5): Ctrl+Enter via
        // enhanced keyboard protocols, Alt+Enter (ESC CR), and Ctrl-S as the
        // documented legacy fallback.
        if (key.key == .enter and (key.modifiers.ctrl or key.modifiers.alt)) {
            if (self.active_tab == .repeater) {
                self.dispatchAction(.repeater_send);
                return;
            }
        }
        if (key.modifiers.ctrl and (key.ch == 's' or key.ch == 'S') and self.active_tab == .repeater) {
            self.dispatchAction(.repeater_send);
            return;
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
                        if (self.active_tab == .fuzzer and self.fuzzer_controller != null) {
                            self.fuzzer_controller.?.model.template_dirty = true;
                        }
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

        // Visual mode handling (Spec 306 Section 4 & 7)
        if (self.mode == .visual or self.mode == .visual_line) {
            const active_pane_opt = self.getActiveTextPane();
            if (active_pane_opt) |pane| {
                if (key.key == .escape) {
                    pane.clearVisual();
                    self.mode = .normal;
                    self.status_message = null;
                    return;
                }
                if (key.key == .char and (key.ch == 0x00A7 or key.ch == '§')) {
                    if (self.active_tab == .fuzzer and self.fuzzer_controller != null) {
                        const ctrl = self.fuzzer_controller.?;
                        ctrl.wrapVisualSelection() catch |err| {
                            const msg = if (ctrl.model.diagnostic) |d| d else @errorName(err);
                            self.status_message = msg;
                            return;
                        };
                        self.mode = .normal;
                        self.status_message = "Position marked";
                        return;
                    }
                }
                if (key.key == .char and key.ch == 'y') {
                    _ = self.yankVisualSelection(pane);
                    return;
                }
                if (key.key == .char and key.ch == 'v') {
                    if (self.mode == .visual) {
                        pane.clearVisual();
                        self.mode = .normal;
                    } else {
                        pane.setVisualKind(.character);
                        self.mode = .visual;
                    }
                    return;
                }
                if (key.key == .char and key.ch == 'V') {
                    if (self.mode == .visual_line) {
                        pane.clearVisual();
                        self.mode = .normal;
                    } else {
                        pane.setVisualKind(.line);
                        self.mode = .visual_line;
                    }
                    return;
                }
                if (key.key == .char and key.ch == ':') {
                    self.mode = .command;
                    self.dock.clear();
                    self.dock.appendChar(':');
                    return;
                }
                if (key.key == .char and key.ch == '/') {
                    self.mode = .action;
                    self.dock.clear();
                    self.dock.appendChar('/');
                    return;
                }
                const vp_h = if (self.terminal.rows > 6) self.terminal.rows - 6 else 1;
                const vp_w = if (self.terminal.cols > 4) self.terminal.cols - 4 else 1;

                var is_motion = true;
                const edit_act: ?@import("editor/editor.zig").EditAction = switch (key.key) {
                    .up => .move_up,
                    .down => .move_down,
                    .left => .move_left,
                    .right => .move_right,
                    .home => .move_home,
                    .end => .move_end,
                    .page_up => .page_up,
                    .page_down => .page_down,
                    .char => switch (key.ch) {
                        'h' => .move_left,
                        'j' => .move_down,
                        'k' => .move_up,
                        'l' => .move_right,
                        'w' => .move_word_forward,
                        'b' => .move_word_backward,
                        '0' => .move_home,
                        '^' => .move_first_non_whitespace,
                        '$' => .move_end,
                        'G' => .move_bottom,
                        'g' => blk: {
                            const now_ms = std.time.milliTimestamp();
                            self.key_accum.push('g', now_ms);
                            if (self.key_accum.len == 2 and std.mem.eql(u8, self.key_accum.sequence[0..2], "gg")) {
                                self.key_accum.clear();
                                break :blk .move_top;
                            }
                            return;
                        },
                        4 => .page_down, // Ctrl-D
                        21 => .page_up, // Ctrl-U
                        6 => .page_down, // Ctrl-F
                        2 => .page_up, // Ctrl-B
                        else => blk: {
                            is_motion = false;
                            break :blk null;
                        },
                    },
                    else => blk: {
                        is_motion = false;
                        break :blk null;
                    },
                };
                if (edit_act) |ea| {
                    pane.applyAction(ea, vp_h, vp_w);
                    return;
                }
                if (!is_motion) {
                    self.status_message = "Unsupported in Visual mode";
                }
                return;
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
                if (self.picker.active) {
                    self.cancelPicker();
                } else {
                    self.cancelSearch();
                }
                return;
            }
            if (self.help_overlay) |help_ov| {
                self.focus_ring.set(help_ov.previous_pane);
                self.help_overlay = null;
                self.status_message = null;
                return;
            }
            // Spec 507: Esc closes the Docs workspace back to the previous tab.
            if (self.active_tab == .docs) {
                self.closeDocs();
                self.status_message = null;
                return;
            }
            // Spec 403: Esc closes the diff view, restoring the response pane.
            if (self.active_tab == .repeater) {
                if (self.repeater_manager) |mgr| {
                    if (mgr.getSelectedTab()) |tab| {
                        if (tab.diff_pair != null) {
                            mgr.closeDiff(tab);
                            self.status_message = "Diff closed";
                            return;
                        }
                    }
                }
            }
            // Esc from the Proxy queue Request pane returns focus to the list.
            if (self.active_tab == .proxy and self.proxy_list_mode == .queue and self.focus_ring.active() == .request and (self.mode == .normal or self.mode == .intercept)) {
                self.focus_ring.set(.history);
                self.panes[0].focused = true;
                self.panes[1].focused = false;
                self.panes[2].focused = false;
                self.status_message = "Back to the intercept queue";
                self.dock.clear();
                self.key_accum.clear();
                self.editor_g_pending = false;
                return;
            }
            if (self.active_tab == .proxy and self.proxy_list_mode == .history and self.focus_ring.active() != .history and (self.mode == .normal or self.mode == .intercept)) {
                self.focus_ring.set(.history);
                self.panes[0].focused = true;
                self.panes[1].focused = false;
                self.panes[2].focused = false;
                self.status_message = "Back to the history list";
                self.dock.clear();
                self.key_accum.clear();
                self.editor_g_pending = false;
                return;
            }
            self.mode = .normal;
            self.dock.clear();
            self.key_accum.clear();
            return;
        }

        // Spec 507: q closes the Docs workspace (it is a reading surface,
        // not a list); it must not quit the application.
        if (self.active_tab == .docs and self.mode == .normal and key.key == .char and (key.ch == 'q' or key.ch == 'Q')) {
            self.closeDocs();
            self.status_message = null;
            return;
        }

        // Search / interactive picker mode handling
        if (self.mode == .search) {
            if (self.picker.active) {
                const prefix = pickerPrefix(self.picker.kind);
                switch (key.key) {
                    .enter => {
                        self.acceptPickerSelection();
                        return;
                    },
                    .up => {
                        self.picker.moveSelection(-1);
                        if (self.picker.kind == .repeater_find) self.scrollRepeaterResponseToSelectedFind();
                        return;
                    },
                    .down => {
                        self.picker.moveSelection(1);
                        if (self.picker.kind == .repeater_find) self.scrollRepeaterResponseToSelectedFind();
                        return;
                    },
                    .backspace => {
                        if (self.dock.input_len <= prefix.len) {
                            self.cancelPicker();
                        } else {
                            self.dock.backspace();
                            self.picker.selected = 0;
                            self.refreshPicker();
                        }
                        return;
                    },
                    .char => {
                        if (!key.modifiers.ctrl and !key.modifiers.alt) {
                            self.dock.appendChar(key.ch);
                            self.picker.selected = 0;
                            self.refreshPicker();
                        }
                        return;
                    },
                    else => return,
                }
            }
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
                    // Spec 504 §5.2: Enter accepts the highlighted suggestion
                    // first; with no highlight it executes the typed text.
                    if (self.dock.selected_suggestion != null) {
                        if (self.acceptDockSuggestion()) return;
                    }
                    self.executeDockCommand();
                    return;
                },
                .up => {
                    const sigil: u8 = if (self.mode == .action) '/' else ':';
                    if (self.command_history.navigateUp(self.dock.getText(), sigil)) |nav_text| {
                        self.dock.setText(nav_text);
                    }
                    return;
                },
                .down => {
                    const sigil: u8 = if (self.mode == .action) '/' else ':';
                    if (self.command_history.navigateDown(sigil)) |nav_text| {
                        self.dock.setText(nav_text);
                    }
                    return;
                },
                .left => {
                    self.dock.cursorLeft();
                    return;
                },
                .right => {
                    self.dock.cursorRight();
                    return;
                },
                .home => {
                    self.dock.cursorHome();
                    return;
                },
                .end => {
                    self.dock.cursorEnd();
                    return;
                },
                .delete => {
                    self.dock.deleteForward();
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
                .tab => {
                    // Spec 504 §5.1/§5.2: a physical Tab arrives as `.tab`,
                    // not `.char('\t')`; route it through the same completion
                    // state machine. Tab selects then cycles forward;
                    // Shift+Tab cycles backward. No input rewriting on the
                    // first Tab — the user sees the highlight first.
                    self.cycleDockSuggestions(key.modifiers.shift);
                    return;
                },
                .char => {
                    if (key.ch == '\t') {
                        // Synthetic Tab form (tests); same behavior.
                        self.cycleDockSuggestions(key.modifiers.shift);
                        return;
                    }
                    self.dock.appendChar(key.ch);
                    if (std.mem.eql(u8, self.dock.getText(), "/find ")) {
                        if (self.active_tab == .repeater) {
                            self.beginPicker(.repeater_find, "");
                        } else {
                            self.beginPicker(.find, "");
                        }
                        return;
                    }
                    if (std.mem.eql(u8, self.dock.getText(), "/replays ") and self.active_tab == .repeater) {
                        self.beginPicker(.replays, "");
                        return;
                    }
                    if (std.mem.eql(u8, self.dock.getText(), "/filter ")) {
                        self.beginPicker(.filter, "");
                        return;
                    }
                    return;
                },
                else => return,
            }
        }

        // Enter on the Proxy list selects the active row: history reloads
        // its captured exchange into the detail panes; the queue focuses the
        // selected held request (Review).
        if (key.key == .enter and self.active_tab == .proxy and self.focus_ring.active() == .history) {
            if (self.proxy_list_mode == .history) {
                const events = self.getVisibleEvents();
                if (events.len > 0) {
                    if (self.selected_index >= events.len) self.selected_index = events.len - 1;
                    self.reloadProxySelectedExchange();
                }
                return;
            }
            if (self.intercept_controller) |ctrl| {
                if (ctrl.queue.len > 0) {
                    const sel = @min(ctrl.selected_queue_index, ctrl.queue.len - 1);
                    ctrl.selected_queue_index = sel;
                    self.focus_ring.set(.request);
                    self.panes[0].focused = false;
                    self.panes[1].focused = true;
                    self.panes[2].focused = false;
                    self.status_message = null;
                    return;
                }
            }
        }

        if ((key.key == .enter or (key.key == .char and key.ch == ' ')) and self.active_tab == .fuzzer) {
            if (self.fuzzer_controller) |ctrl| {
                if (ctrl.model.active_pane == .payload_config) {
                    ctrl.cycleFieldValue() catch |err| {
                        if (err == error.AttackActive) {
                            self.status_message = "Pause is not sufficient; cancel the attack before changing configuration";
                        } else {
                            self.status_message = @errorName(err);
                        }
                        return;
                    };
                    if (ctrl.model.confirmation) |conf| {
                        self.confirmation_modal = .{
                            .prompt = conf.prompt,
                            .action = .fuzzer_mark_position,
                        };
                        self.status_message = conf.prompt;
                    }
                    return;
                }
            }
        }

        // Normal mode in Fuzzer: visual mode trigger, '§' typing, and 's' sort cycling
        if (self.mode == .normal and self.active_tab == .fuzzer and self.fuzzer_controller != null) {
            const ctrl = self.fuzzer_controller.?;
            if (key.key == .char and key.ch == 's') {
                ctrl.cycleSort();
                return;
            }
            if (ctrl.model.active_pane == .template) {
                if (key.key == .char and (key.ch == 0x00A7 or key.ch == '§')) {
                    if (!(ctrl.beforeConfigOrTemplateEdit() catch false)) {
                        if (ctrl.model.confirmation) |conf| {
                            self.confirmation_modal = .{
                                .prompt = conf.prompt,
                                .action = .fuzzer_mark_position,
                            };
                            self.status_message = conf.prompt;
                        }
                        return;
                    }
                    self.mode = .insert;
                    const vp_h = if (self.terminal.rows > 6) self.terminal.rows - 6 else 1;
                    const vp_w = if (self.terminal.cols > 4) self.terminal.cols - 4 else 1;
                    _ = ctrl.model.editor.applyAction(.{ .insert_codepoint = 0x00A7 }, vp_h, vp_w) catch false;
                    ctrl.model.template_dirty = true;
                    return;
                }
            }
        }

        // Spec 505 §4: when an editable text buffer has focus, Normal-mode
        // keys belong to the editor (motions, x, i/a/I/A/o/O), not to global
        // navigation. Keys not handled here fall through to the Vim FSM, so
        // global bindings (1-5, gt/gT, Tab, Ctrl-w, /, :, q, Ctrl-c) still work.
        if ((self.mode == .normal or self.mode == .intercept)) {
            if (self.getNormalEditorTarget()) |ed| {
                // Proxy Review is read-only: intercept keys and the i/e edit
                // triggers stay owned by the Vim action map.
                var proxy_review_key = false;
                if (self.active_tab == .proxy and key.key == .char and !key.modifiers.ctrl and !key.modifiers.alt) {
                    proxy_review_key = switch (key.ch) {
                        'x', 'f', 'd', 'a', 'n', 'p', 'r', 'e', 'i', 'I', 'A', 'o', 'O' => true,
                        else => false,
                    };
                }
                if (!proxy_review_key and self.routeEditorNormalKey(ed, key)) {
                    return;
                }
            } else {
                self.editor_g_pending = false;
            }
        }

        // Routing in Normal mode via Vim FSM
        const now_ms = std.time.milliTimestamp();
        const action = vim.handleKey(self.mode, key, &self.key_accum, now_ms);
        self.performVimAction(action);
    }

    fn performVimAction(self: *App, action: vim.Action) void {
        switch (action) {
            .yank_document => {
                if (self.getActiveTextPane()) |pane| {
                    _ = self.yankDocument(pane);
                } else {
                    self.status_message = "Yank requires a text pane";
                }
            },
            .enter_visual_char => {
                if (self.getActiveTextPane()) |pane| {
                    pane.startVisual(.character);
                    self.mode = .visual;
                } else {
                    self.status_message = "Visual mode requires a text pane";
                }
            },
            .enter_visual_line => {
                if (self.getActiveTextPane()) |pane| {
                    pane.startVisual(.line);
                    self.mode = .visual_line;
                } else {
                    self.status_message = "Visual mode requires a text pane";
                }
            },
            .move_word_forward => {
                if (self.getActiveTextPane()) |pane| {
                    const vp_h = if (self.terminal.rows > 6) self.terminal.rows - 6 else 1;
                    const vp_w = if (self.terminal.cols > 4) self.terminal.cols - 4 else 1;
                    pane.applyAction(.move_word_forward, vp_h, vp_w);
                }
            },
            .move_word_backward => {
                if (self.getActiveTextPane()) |pane| {
                    const vp_h = if (self.terminal.rows > 6) self.terminal.rows - 6 else 1;
                    const vp_w = if (self.terminal.cols > 4) self.terminal.cols - 4 else 1;
                    pane.applyAction(.move_word_backward, vp_h, vp_w);
                }
            },
            .move_line_start => {
                if (self.getActiveTextPane()) |pane| {
                    const vp_h = if (self.terminal.rows > 6) self.terminal.rows - 6 else 1;
                    const vp_w = if (self.terminal.cols > 4) self.terminal.cols - 4 else 1;
                    pane.applyAction(.move_home, vp_h, vp_w);
                }
            },
            .move_first_non_whitespace => {
                if (self.getActiveTextPane()) |pane| {
                    const vp_h = if (self.terminal.rows > 6) self.terminal.rows - 6 else 1;
                    const vp_w = if (self.terminal.cols > 4) self.terminal.cols - 4 else 1;
                    pane.applyAction(.move_first_non_whitespace, vp_h, vp_w);
                }
            },
            .move_line_end => {
                if (self.getActiveTextPane()) |pane| {
                    const vp_h = if (self.terminal.rows > 6) self.terminal.rows - 6 else 1;
                    const vp_w = if (self.terminal.cols > 4) self.terminal.cols - 4 else 1;
                    pane.applyAction(.move_end, vp_h, vp_w);
                }
            },
            .move_down => self.moveDown(1),
            .move_up => self.moveUp(1),
            .jump_top => self.jumpToTop(),
            .jump_bottom => self.jumpToBottom(),
            .scroll_half_down => self.moveDown(10),
            .scroll_half_up => self.moveUp(10),
            .scroll_page_down => self.moveDown(20),
            .scroll_page_up => self.moveUp(20),
            .cycle_focus => self.cycleFocus(false),
            .cycle_focus_previous => self.cycleFocus(true),
            .focus_left => self.moveFocus(.left),
            .focus_right => self.moveFocus(.right),
            .focus_up => self.moveFocus(.up),
            .focus_down => self.moveFocus(.down),
            .search_next => {
                _ = self.search_state.moveMatch(.next);
                self.jumpToCurrentMatch();
            },
            .search_prev => {
                _ = self.search_state.moveMatch(.previous);
                self.jumpToCurrentMatch();
            },
            .toggle_intercept, .forward_held, .drop_held, .forward_all, .edit_held, .clone_fuzzer, .previous_held, .open_repeater, .repeater_send, .new_repeater_tab, .close_repeater_tab, .toggle_history, .next_repeater_instance, .previous_repeater_instance => {
                self.dispatchAction(action);
            },
            .select_repeater_instance => |slot| self.selectRepeaterInstance(slot),
            .next_held => {
                if (self.active_tab == .proxy and self.proxy_list_mode == .queue and self.intercept_controller != null and self.focus_ring.active() == .history) {
                    self.dispatchAction(.next_held);
                } else if (self.search_state.matchCount() > 0) {
                    _ = self.search_state.moveMatch(.next);
                    self.jumpToCurrentMatch();
                } else {
                    self.dispatchAction(.next_held);
                }
            },
            .next_workspace => {
                const cur = @intFromEnum(self.active_tab);
                const next_val: u8 = if (cur >= 5) 1 else cur + 1;
                self.setActiveTab(@enumFromInt(next_val));
            },
            .previous_workspace => {
                const cur = @intFromEnum(self.active_tab);
                const prev_val: u8 = if (cur <= 1) 5 else cur - 1;
                self.setActiveTab(@enumFromInt(prev_val));
            },
            .select_workspace => |ws| {
                if (ws >= 1 and ws <= 5) {
                    self.setActiveTab(@enumFromInt(ws));
                } else if (ws == 6) {
                    // Spec 507: '6' selects Docs only while it is open.
                    if (self.docs_open) {
                        self.setActiveTab(.docs);
                    } else {
                        self.status_message = "Docs is not open — use :docs";
                    }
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

    fn selectRepeaterInstance(self: *App, slot: u3) void {
        if (self.active_tab != .repeater) return;
        const mgr = self.repeater_manager orelse return;
        const idx: usize = @as(usize, slot) - 1;
        if (idx >= mgr.tabs.items.len) {
            self.status_message = "No Repeater instance";
            return;
        }
        mgr.selected_index = idx;
        self.repeater_response_scroll_offset = 0;
        self.status_message = std.fmt.bufPrint(&self.diag_msg_buf, "Repeater {d}/{d}", .{
            idx + 1,
            mgr.tabs.items.len,
        }) catch "Repeater";
    }

    fn adjustQueueScroll(self: *App, queue_len: usize, sel: usize) void {
        if (queue_len == 0) {
            self.scroll_offset = 0;
            self.panes[0].scroll_offset = 0;
            return;
        }
        const usable_rows: usize = if (self.terminal.rows > 5) self.terminal.rows - 5 else 1;
        if (sel < self.scroll_offset) {
            self.scroll_offset = sel;
        } else if (sel >= self.scroll_offset + usable_rows) {
            self.scroll_offset = sel - usable_rows + 1;
        }
        if (self.scroll_offset >= queue_len) self.scroll_offset = queue_len - 1;
        self.panes[0].scroll_offset = self.scroll_offset;
    }

    pub fn moveDown(self: *App, count: usize) void {
        if (self.help_overlay) |*help_ov| {
            const vp_h = if (self.terminal.rows > 4) self.terminal.rows - 4 else 1;
            const max_scroll = @import("views/help.zig").computeMaxScroll(help_ov.topic, vp_h);
            help_ov.scroll_offset = @min(help_ov.scroll_offset + count, max_scroll);
            return;
        }
        if (self.active_tab == .docs) {
            const vp_h = if (self.terminal.rows > 3) self.terminal.rows - 3 else 1;
            const topic = self.docs_topic orelse @import("../help/mod.zig").findTopic("index") orelse return;
            const max_scroll = @import("views/help.zig").computeMaxScroll(topic, vp_h);
            self.docs_scroll_offset = @min(self.docs_scroll_offset + count, max_scroll);
            return;
        }
        if (self.active_tab == .proxy and self.proxy_list_mode == .queue) {
            if (self.intercept_controller) |ctrl| {
                if (self.focus_ring.active() != .history) return;
                if (ctrl.queue.len == 0) return;
                ctrl.clampSelection();
                const len = ctrl.queue.len;
                const step = count % len;
                ctrl.selected_queue_index = (ctrl.selected_queue_index + step) % len;
                self.adjustQueueScroll(len, ctrl.selected_queue_index);
                self.reloadProxySelectedExchange();
                return;
            }
        }
        if (self.active_tab == .repeater) {
            if (self.repeater_manager) |mgr| {
                if (mgr.getSelectedTab()) |tab| {
                    if (tab.diff_pair != null and (self.focus_ring.active() == .response or self.focus_ring.active() == .history)) {
                        for (0..count) |_| mgr.diffMoveBlock(tab, true);
                        return;
                    }
                    if (tab.history_open and (self.focus_ring.active() == .response or self.focus_ring.active() == .history)) {
                        if (tab.history.items.len > 0 and tab.history_selection + count < tab.history.items.len) {
                            tab.history_selection += count;
                        } else if (tab.history.items.len > 0) {
                            tab.history_selection = tab.history.items.len - 1;
                        }
                        return;
                    }
                    // Scroll response pane when focused on response (not history)
                    if (self.focus_ring.active() == .response and !tab.history_open) {
                        self.repeater_response_scroll_offset += count;
                        return;
                    }
                }
            }
        }
        if (self.active_tab == .fuzzer) {
            if (self.fuzzer_controller) |ctrl| {
                switch (ctrl.model.active_pane) {
                    .payload_config => {
                        var i: usize = 0;
                        while (i < count) : (i += 1) {
                            ctrl.moveFieldDown();
                        }
                        return;
                    },
                    .results => {
                        ctrl.moveResultsDown(count);
                        return;
                    },
                    .template => {
                        var i: usize = 0;
                        while (i < count) : (i += 1) {
                            _ = ctrl.model.editor.applyAction(.move_down, 20, 80) catch false;
                        }
                        return;
                    },
                }
            }
        }
        const vis_count = self.getVisibleCount();
        if (vis_count == 0) return;
        if (self.selected_index + count < vis_count) {
            self.selected_index += count;
        } else {
            self.selected_index = vis_count - 1;
        }
        self.adjustScroll();
        if (self.active_tab == .proxy and self.proxy_list_mode == .history) {
            self.reloadProxySelectedExchange();
        }
    }

    pub fn moveUp(self: *App, count: usize) void {
        if (self.help_overlay) |*help_ov| {
            if (help_ov.scroll_offset >= count) {
                help_ov.scroll_offset -= count;
            } else {
                help_ov.scroll_offset = 0;
            }
            return;
        }
        if (self.active_tab == .docs) {
            if (self.docs_scroll_offset >= count) {
                self.docs_scroll_offset -= count;
            } else {
                self.docs_scroll_offset = 0;
            }
            return;
        }
        if (self.active_tab == .proxy and self.proxy_list_mode == .queue) {
            if (self.intercept_controller) |ctrl| {
                if (self.focus_ring.active() != .history) return;
                if (ctrl.queue.len == 0) return;
                ctrl.clampSelection();
                const len = ctrl.queue.len;
                const step = count % len;
                ctrl.selected_queue_index = (ctrl.selected_queue_index + len - step) % len;
                self.adjustQueueScroll(len, ctrl.selected_queue_index);
                self.reloadProxySelectedExchange();
                return;
            }
        }
        if (self.active_tab == .repeater) {
            if (self.repeater_manager) |mgr| {
                if (mgr.getSelectedTab()) |tab| {
                    if (tab.diff_pair != null and (self.focus_ring.active() == .response or self.focus_ring.active() == .history)) {
                        for (0..count) |_| mgr.diffMoveBlock(tab, false);
                        return;
                    }
                    if (tab.history_open and (self.focus_ring.active() == .response or self.focus_ring.active() == .history)) {
                        if (tab.history_selection >= count) {
                            tab.history_selection -= count;
                        } else {
                            tab.history_selection = 0;
                        }
                        return;
                    }
                    // Scroll response pane when focused on response (not history)
                    if (self.focus_ring.active() == .response and !tab.history_open) {
                        if (self.repeater_response_scroll_offset >= count) {
                            self.repeater_response_scroll_offset -= count;
                        } else {
                            self.repeater_response_scroll_offset = 0;
                        }
                        return;
                    }
                }
            }
        }
        if (self.active_tab == .fuzzer) {
            if (self.fuzzer_controller) |ctrl| {
                switch (ctrl.model.active_pane) {
                    .payload_config => {
                        var i: usize = 0;
                        while (i < count) : (i += 1) {
                            ctrl.moveFieldUp();
                        }
                        return;
                    },
                    .results => {
                        ctrl.moveResultsUp(count);
                        return;
                    },
                    .template => {
                        var i: usize = 0;
                        while (i < count) : (i += 1) {
                            _ = ctrl.model.editor.applyAction(.move_up, 20, 80) catch false;
                        }
                        return;
                    },
                }
            }
        }
        if (self.selected_index >= count) {
            self.selected_index -= count;
        } else {
            self.selected_index = 0;
        }
        self.adjustScroll();
        if (self.active_tab == .proxy and self.proxy_list_mode == .history) {
            self.reloadProxySelectedExchange();
        }
    }

    pub fn jumpToTop(self: *App) void {
        if (self.help_overlay) |*help_ov| {
            help_ov.scroll_offset = 0;
            return;
        }
        if (self.active_tab == .docs) {
            self.docs_scroll_offset = 0;
            return;
        }
        if (self.active_tab == .proxy and self.proxy_list_mode == .queue) {
            if (self.intercept_controller) |ctrl| {
                if (self.focus_ring.active() != .history) return;
                if (ctrl.queue.len == 0) return;
                ctrl.clampSelection();
                ctrl.selected_queue_index = 0;
                self.adjustQueueScroll(ctrl.queue.len, 0);
                self.reloadProxySelectedExchange();
                return;
            }
        }
        if (self.active_tab == .repeater) {
            if (self.repeater_manager) |mgr| {
                if (mgr.getSelectedTab()) |tab| {
                    if (tab.diff_pair != null) {
                        mgr.diffJumpBlock(tab, false);
                        return;
                    }
                    if (self.focus_ring.active() == .response and !tab.history_open and tab.response != null) {
                        self.repeater_response_scroll_offset = 0;
                        return;
                    }
                }
            }
        }
        if (self.active_tab == .fuzzer) {
            if (self.fuzzer_controller) |ctrl| {
                switch (ctrl.model.active_pane) {
                    .payload_config => {
                        ctrl.selected_field = 0;
                        return;
                    },
                    .results => {
                        ctrl.jumpResultsTop();
                        return;
                    },
                    .template => {
                        ctrl.model.editor.document.buffer.setCursor(0) catch {};
                        ctrl.model.editor.viewport_first_line = 0;
                        ctrl.model.editor.viewport_left_column = 0;
                        return;
                    },
                }
            }
        }
        self.selected_index = 0;
        self.scroll_offset = 0;
        self.adjustScroll();
        if (self.active_tab == .proxy and self.proxy_list_mode == .history) {
            self.reloadProxySelectedExchange();
        }
    }

    pub fn jumpToBottom(self: *App) void {
        if (self.help_overlay) |*help_ov| {
            const vp_h = if (self.terminal.rows > 4) self.terminal.rows - 4 else 1;
            help_ov.scroll_offset = @import("views/help.zig").computeMaxScroll(help_ov.topic, vp_h);
            return;
        }
        if (self.active_tab == .docs) {
            const vp_h = if (self.terminal.rows > 3) self.terminal.rows - 3 else 1;
            const topic = self.docs_topic orelse @import("../help/mod.zig").findTopic("index") orelse return;
            self.docs_scroll_offset = @import("views/help.zig").computeMaxScroll(topic, vp_h);
            return;
        }
        if (self.active_tab == .proxy and self.proxy_list_mode == .queue) {
            if (self.intercept_controller) |ctrl| {
                if (self.focus_ring.active() != .history) return;
                if (ctrl.queue.len == 0) return;
                ctrl.clampSelection();
                ctrl.selected_queue_index = ctrl.queue.len - 1;
                self.adjustQueueScroll(ctrl.queue.len, ctrl.selected_queue_index);
                self.reloadProxySelectedExchange();
                return;
            }
        }
        if (self.active_tab == .repeater) {
            if (self.repeater_manager) |mgr| {
                if (mgr.getSelectedTab()) |tab| {
                    if (tab.diff_pair != null) {
                        mgr.diffJumpBlock(tab, true);
                        return;
                    }
                    if (self.focus_ring.active() == .response and !tab.history_open and tab.response != null) {
                        const text = self.repeaterDisplayText();
                        const width = @import("views/repeater_response.zig").contentWidth(self.repeaterResponsePaneWidth(), true);
                        var rows_iter = @import("views/repeater_response.zig").RowIter.init(text, width);
                        const total = rows_iter.count();
                        const visible: usize = if (self.terminal.rows > 10) @as(usize, self.terminal.rows) - 8 else 4;
                        self.repeater_response_scroll_offset = if (total > visible) total - visible else 0;
                        return;
                    }
                }
            }
        }
        if (self.active_tab == .fuzzer) {
            if (self.fuzzer_controller) |ctrl| {
                switch (ctrl.model.active_pane) {
                    .payload_config => {
                        ctrl.selected_field = 6;
                        return;
                    },
                    .results => {
                        ctrl.jumpResultsBottom();
                        return;
                    },
                    .template => {
                        const len = ctrl.model.editor.document.buffer.len();
                        ctrl.model.editor.document.buffer.setCursor(len) catch {};
                        return;
                    },
                }
            }
        }
        const vis_count = self.getVisibleCount();
        if (vis_count > 0) {
            self.selected_index = vis_count - 1;
            self.adjustScroll();
        }
        if (self.active_tab == .proxy and self.proxy_list_mode == .history) {
            self.reloadProxySelectedExchange();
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

    fn tryExecutePluginCommand(self: *App, text: []const u8) bool {
        const preg = self.plugins orelse return false;
        if (!preg.enabled and preg.plugins.items.len == 0) return false;
        const rest = std.mem.trim(u8, text[1..], " \t");
        if (rest.len == 0) return false;
        var tok_end: usize = 0;
        while (tok_end < rest.len and rest[tok_end] != ' ' and rest[tok_end] != '\t') : (tok_end += 1) {}
        const token = rest[0..tok_end];
        if (preg.findCommand(token) == null) return false;
        const args = std.mem.trim(u8, rest[tok_end..], " \t");
        const out = preg.executeCommand(token, args, &self.plugin_msg_buf) orelse return false;
        self.command_history.push(text);
        self.mode = .normal;
        self.dock.clear();
        if (out.len > 0) {
            self.status_message = out;
        } else {
            self.status_message = null;
        }
        return true;
    }

    const DockSuggestionMeta = union(enum) {
        builtin: @import("command.zig").RegistryEntry,
        plugin_token: []const u8,
    };

    fn collectDockSuggestions(
        self: *const App,
        mode: vim.Mode,
        query: []const u8,
        items: []ActionItem,
        meta: ?[]DockSuggestionMeta,
    ) usize {
        if (mode != .action and mode != .command) return 0;
        const sigil: u8 = if (mode == .action) '/' else ':';
        const q = if (query.len > 0 and (query[0] == '/' or query[0] == ':')) query[1..] else query;
        var entries: [@import("command.zig").max_suggestions]@import("command.zig").RegistryEntry = undefined;
        const count = @import("command.zig").getSuggestions(sigil, q, self.getActionContext(), &entries);
        var i: usize = 0;
        while (i < count and i < items.len) : (i += 1) {
            const ent = entries[i];
            items[i] = .{
                .command = ent.usage,
                .label = ent.name,
                .shortcut = ent.shortcut orelse "",
                .description = ent.summary,
                .scope = if (ent.sigil == '/') .workspace else .global,
                .is_destructive = (ent.id == .intercept_drop or ent.id == .sessions_clear),
            };
            if (meta) |m| m[i] = .{ .builtin = ent };
        }
        if (mode == .command) {
            if (self.plugins) |preg| {
                if (preg.enabled or preg.plugins.items.len > 0) {
                    var psugs: [8]@import("../plugin/mod.zig").PluginSuggestion = undefined;
                    const pn = preg.appendSuggestions(q, &psugs);
                    for (psugs[0..pn]) |ps| {
                        if (i >= items.len) break;
                        items[i] = .{
                            .command = ps.command,
                            .label = ps.command,
                            .shortcut = "",
                            .description = ps.description,
                            .scope = .plugin,
                            .is_destructive = false,
                        };
                        if (meta) |m| m[i] = .{ .plugin_token = if (ps.command.len > 0 and ps.command[0] == ':') ps.command[1..] else ps.command };
                        i += 1;
                    }
                }
            }
        }
        return i;
    }

    /// Parses and executes the current dock text (Spec 504 §7): a successful
    /// command is pushed to history, closes the dock, and returns to Normal;
    /// a parse error keeps the dock open with the diagnostic visible.
    fn executeDockCommand(self: *App) void {
        const text = self.dock.getText();
        if (text.len > 0 and text[0] == ':' and self.tryExecutePluginCommand(text)) return;
        var scratch: [512]u8 = undefined;
        const ctx = self.getActionContext();
        const parse_res = @import("command.zig").parseCommand(text, ctx, &scratch);
        switch (parse_res) {
            .ok => |req| {
                self.command_history.push(text);
                self.mode = .normal;
                self.dock.clear();
                const cmd_res = self.executeAction(req);
                switch (cmd_res) {
                    .ok => |msg| self.status_message = if (msg.len > 0) msg else null,
                    .needs_confirmation => |conf| {
                        self.confirmation_modal = conf;
                        self.status_message = conf.prompt;
                    },
                    .err => |diag| self.status_message = diag.message,
                }
            },
            .err => |diag| {
                self.status_message = diag.message;
            },
        }
    }

    /// Spec 504 §5.2 Tab behavior: first Tab highlights the first suggestion
    /// without rewriting the input; further Tabs cycle forward, Shift+Tab
    /// cycles backward, wrapping at both ends.
    fn cycleDockSuggestions(self: *App, shift: bool) void {
        const cur_text = self.dock.getText();
        var items: [16]ActionItem = undefined;
        const count = self.collectDockSuggestions(self.mode, cur_text, &items, null);
        if (count == 0) return;

        if (self.dock.selected_suggestion) |sel| {
            if (shift) {
                self.dock.selected_suggestion = if (sel == 0) count - 1 else sel - 1;
            } else {
                self.dock.selected_suggestion = (sel + 1) % count;
            }
        } else {
            self.dock.selected_suggestion = 0;
        }
    }

    /// Spec 504 §5.2 Enter-with-selection behavior. Returns true when the
    /// keystroke was consumed: either the no-argument command was executed, or
    /// the canonical name was filled and the dock stays open at the argument
    /// position. Returns false when there was no valid selection.
    fn acceptDockSuggestion(self: *App) bool {
        const sel = self.dock.selected_suggestion orelse return false;
        const sigil: u8 = if (self.mode == .action) '/' else ':';
        const cur_text = self.dock.getText();
        var items: [16]ActionItem = undefined;
        var meta: [16]DockSuggestionMeta = undefined;
        const count = self.collectDockSuggestions(self.mode, cur_text, &items, &meta);
        if (count == 0) {
            self.dock.selected_suggestion = null;
            return false;
        }
        const picked = meta[@min(sel, count - 1)];
        switch (picked) {
            .plugin_token => |tok| {
                var filled_buf: [512]u8 = undefined;
                const filled = std.fmt.bufPrint(&filled_buf, ":{s}", .{tok}) catch {
                    self.dock.selected_suggestion = null;
                    return false;
                };
                self.dock.setText(filled);
                self.executeDockCommand();
                return true;
            },
            .builtin => |entry| {
                // Fill the canonical name; this also clears the selection (setText).
                var filled_buf: [512]u8 = undefined;
                const filled = std.fmt.bufPrint(&filled_buf, "{c}{s}", .{ sigil, entry.name }) catch {
                    self.dock.selected_suggestion = null;
                    return false;
                };
                self.dock.setText(filled);

                const min_args: usize = switch (entry.arity) {
                    .exact => |n| n,
                    .range => |r| r.min,
                };
                if (min_args == 0) {
                    // Complete command: execute immediately.
                    self.executeDockCommand();
                    return true;
                }

                // Command needs arguments: keep the dock open with the cursor ready.
                self.dock.appendChar(' ');
                return true;
            },
        }
    }

    /// Display column (0-based) where the dock caret should sit: after the
    /// prompt (3 cells) plus the display width of the input before the cursor
    /// (Spec 504 §3.3). The sigil byte is rendered by the prompt symbol, not
    /// by the input, so it is excluded from the caret offset.
    fn dockCursorColumn(self: *const App) usize {
        if (self.mode != .action and self.mode != .command and self.mode != .search) return 0;
        const text = self.dock.getText();
        const cursor = @min(self.dock.cursor_byte_offset, text.len);
        const has_sigil = (self.mode == .action and text.len > 0 and text[0] == '/') or
            (self.mode == .command and text.len > 0 and text[0] == ':');
        const prefix: []const u8 = if (has_sigil) text[1..cursor] else text[0..cursor];
        return 3 + @import("cells.zig").width(prefix);
    }

    pub fn draw(self: *App) !void {
        self.tick();
        self.terminal.updateSize();

        // Ensure selection stays within valid bounds on event eviction or filtering
        const vis_count = self.getVisibleCount();
        if (vis_count > 0 and self.selected_index >= vis_count) {
            self.selected_index = vis_count - 1;
            self.adjustScroll();
        } else if (vis_count == 0 and self.events.items.len > 0) {
            self.selected_index = 0;
            self.clearProxyViewers();
            self.loaded_proxy_res_ex_id = null;
        }

        var buffer: [131072]u8 = undefined;
        var fbs = std.io.fixedBufferStream(&buffer);
        try self.renderFrame(fbs.writer());

        _ = self.clipboard_output_queue.flush(1);
        // Spec 502 (BUG-04): only write the frame to a real terminal. When
        // stdout is a pipe (tests, `zig build test`), composing the frame is
        // harmless but writing it would corrupt the consumer's stream.
        if (@import("../platform.zig").stdoutIsTty()) {
            _ = try @import("../platform.zig").writeStdout(fbs.getWritten());
        }
    }

    /// Spec 410: composes the current frame into any writer. `draw` uses this
    /// for stdout; benchmarks and (future) golden-frame tests use it to
    /// measure rendering without touching the terminal. The caller must NOT
    /// call `tick` more often than intended — this is pure composition.
    pub fn renderFrame(self: *App, writer: anytype) !void {
        // Autocomplete suggestions if dock is active
        var suggestions_buf: [16]ActionItem = undefined;
        var sug_count: usize = 0;
        const proxy_state = self.getProxyState();
        if (self.mode == .action or self.mode == .command) {
            sug_count = self.collectDockSuggestions(self.mode, self.dock.getText(), &suggestions_buf, null);
        }

        const is_search_active = if (self.picker.active)
            true
        else
            (self.mode == .search or (self.search_state.phase == .committed and self.search_state.matchCount() > 0));
        var disp_current: usize = 0;
        var disp_total: usize = 0;
        if (self.picker.active) {
            disp_current = if (self.picker.items_len > 0) self.picker.selected + 1 else 0;
            disp_total = self.picker.items_len;
        } else {
            const disp = self.search_state.currentMatchDisplay();
            disp_current = disp.current;
            disp_total = disp.total;
        }

        var tele_extra: ?@import("status_bar.zig").TelemetryInfo = null;
        if (self.intercept_controller) |ctrl| {
            const now_ns = std.time.nanoTimestamp();
            const rem_sec = ctrl.getRemainingTimeoutSeconds(now_ns);
            tele_extra = .{
                .is_intercept_held = (ctrl.queue.len > 0),
                .intercept_current = if (ctrl.queue.len > 0) @min(ctrl.selected_queue_index, ctrl.queue.len - 1) + 1 else 0,
                .intercept_total = ctrl.queue.len,
                .auto_forward_sec = rem_sec,
                .status_message = self.status_message,
            };
        } else if (self.status_message != null) {
            tele_extra = .{
                .status_message = self.status_message,
            };
        }

        var tele_byte_count: ?usize = null;
        if (self.mode == .visual or self.mode == .visual_line) {
            if (self.getActiveTextPane()) |pane| {
                if (pane.getSelection()) |sel| {
                    tele_byte_count = sel.selectedByteCount(pane.getDocument()) catch null;
                }
            }
        }

        const rep_tab = if (self.repeater_manager) |mgr| mgr.getSelectedTab() else null;
        const rep_sending = if (rep_tab) |tab| (tab.state != .idle and tab.state != .complete and tab.state != .failed) else false;
        const rep_state = if (rep_tab) |tab| tab.state.toUppercase() else "";

        const cookie_count = self.cookie_jar.count();
        if (tele_extra) |*te| {
            te.cookie_count = cookie_count;
            te.is_repeater_sending = rep_sending;
            te.repeater_send_state = rep_state;
            te.is_exporting = self.export_manager.is_busy;
            te.export_count = self.export_manager.exchange_count;
            te.visual_byte_count = tele_byte_count;
            if (self.active_filter != null) {
                te.total_event_count = self.events.items.len;
            }
            if (self.filter_rebuild_in_progress) {
                te.filter_in_progress = true;
                te.filter_processed = self.filter_rebuild_idx;
                te.filter_total = self.filter_total_sessions;
            }
        } else {
            tele_extra = .{
                .cookie_count = cookie_count,
                .is_repeater_sending = rep_sending,
                .repeater_send_state = rep_state,
                .is_exporting = self.export_manager.is_busy,
                .export_count = self.export_manager.exchange_count,
                .status_message = self.status_message,
                .visual_byte_count = tele_byte_count,
                .total_event_count = if (self.active_filter != null) self.events.items.len else null,
                .filter_in_progress = self.filter_rebuild_in_progress,
                .filter_processed = self.filter_rebuild_idx,
                .filter_total = self.filter_total_sessions,
            };
        }

        if (tele_extra) |*te| {
            if (self.plugins) |preg| {
                te.plugin_count = preg.stats.loaded;
                if (preg.lastEvent().len > 0) te.plugin_event = preg.lastEvent();
            }
        }

        const rep_inst = if (self.repeater_manager) |mgr| mgr.selected_index + 1 else 1;
        const rep_tot = if (self.repeater_manager) |mgr| mgr.tabs.items.len else 1;

        if (self.active_tab == .proxy) {
            if (self.proxy_list_mode == .queue) {
                if (self.intercept_controller) |ctrl| {
                    if (ctrl.queue.len > 0) {
                        const sel = @min(ctrl.selected_queue_index, ctrl.queue.len - 1);
                        self.adjustQueueScroll(ctrl.queue.len, sel);
                    } else {
                        self.scroll_offset = 0;
                        self.panes[0].scroll_offset = 0;
                    }
                }
            }
            if (self.getProxySelectedExchangeId()) |ex_id| {
                if (self.loaded_proxy_res_ex_id != ex_id) {
                    self.loaded_proxy_res_ex_id = ex_id;
                    self.updateProxyResponseView();
                }
            } else {
                if (self.loaded_proxy_res_ex_id != null or self.loaded_proxy_req_ex_id != null) {
                    self.clearProxyViewers();
                }
            }
        } else if (self.active_tab == .repeater) {
            if (self.repeater_manager) |mgr| {
                if (mgr.getSelectedTab()) |tab| {
                    if (self.loaded_rep_res_id != tab.id or self.loaded_rep_res_gen != tab.generation or self.loaded_rep_res_rev != tab.response_revision) {
                        self.loaded_rep_res_id = tab.id;
                        self.loaded_rep_res_gen = tab.generation;
                        self.loaded_rep_res_rev = tab.response_revision;
                        self.updateRepeaterResponseView();
                    }
                }
            }
        }

        const resp_badge = if (self.active_tab == .proxy)
            self.getProxyResponseBadge()
        else if (self.active_tab == .repeater)
            self.getRepeaterResponseBadge()
        else
            null;

        const resp_override = self.repeaterDisplayOverride();

        var replay_preview: ?[]const u8 = null;
        var replay_preview_label_buf: [64]u8 = undefined;
        var replay_preview_label: []const u8 = "";
        if (self.picker.active and self.picker.kind == .replays) {
            if (rep_tab) |tab| {
                if (self.picker.selectedItem()) |item| {
                    if (item.history_index) |display_idx| {
                        if (display_idx < tab.history.items.len) {
                            const rec = &tab.history.items[tab.history.items.len - 1 - display_idx];
                            replay_preview = rec.request_raw;
                            replay_preview_label = std.fmt.bufPrint(&replay_preview_label_buf, "Preview #{d} · Enter to load", .{display_idx + 1}) catch "Preview";
                        }
                    }
                }
            }
        }

        var rep_error: ?[]const u8 = null;
        if (rep_tab) |tab| {
            if (tab.state == .failed) {
                if (self.repeater_manager) |mgr| {
                    if (mgr.last_diagnostic) |d| {
                        rep_error = d;
                    }
                }
                if (rep_error == null and tab.history.items.len > 0) {
                    if (tab.history.items[tab.history.items.len - 1].error_message) |m| rep_error = m;
                }
                if (rep_error == null) rep_error = "Request failed";
            }
        }

        const find_match = self.repeaterMatchForRender();
        const rep_display: ?view_mod.RepeaterDisplay = if (self.active_tab == .repeater) .{
            .highlight_cache = &self.repeater_response_viewer.highlight_cache,
            .match_start = if (find_match) |m| m.start else null,
            .match_len = if (find_match) |m| m.len else 0,
            .request_preview = replay_preview,
            .request_preview_label = replay_preview_label,
            .error_message = rep_error,
        } else null;

        const help_display: ?@import("view.zig").HelpOverlayDisplay = if (self.help_overlay) |hov| .{
            .topic = hov.topic,
            .scroll_offset = hov.scroll_offset,
        } else null;
        const docs_display: ?@import("view.zig").HelpOverlayDisplay = blk: {
            if (self.active_tab != .docs) break :blk null;
            const topic = self.docs_topic orelse
                @import("../help/mod.zig").findTopic("index") orelse
                break :blk null;
            break :blk .{
                .topic = topic,
                .scroll_offset = self.docs_scroll_offset,
            };
        };

        var overlay_lines_buf: [10]view_mod.OverlayLine = undefined;
        var overlay_line_count: usize = 0;
        var overlay_title_buf: [160]u8 = undefined;
        var frame_overlay: ?view_mod.FrameOverlay = null;
        if (self.confirmation_modal) |conf| {
            frame_overlay = .{
                .kind = .confirm,
                .message = conf.prompt,
                .footer = "Press y to confirm · n / Esc to cancel",
            };
        } else if (self.picker.active) {
            const max_visible = self.pickerMaxVisibleRows();
            var start: usize = 0;
            if (self.picker.selected >= max_visible) start = self.picker.selected - max_visible + 1;
            const end = @min(self.picker.items_len, start + max_visible);
            for (self.picker.items[start..end], 0..) |*item, offset| {
                overlay_lines_buf[overlay_line_count] = .{
                    .label = item.label(),
                    .detail = item.detail(),
                    .selected = (start + offset) == self.picker.selected,
                };
                overlay_line_count += 1;
            }
            const kind_label = switch (self.picker.kind) {
                .find, .repeater_find => "FIND",
                .filter => "FILTER",
                .replays => "REPLAYS",
            };
            const count_noun = if (self.picker.kind == .replays)
                (if (self.picker.items_len == 1) "entry" else "entries")
            else
                (if (self.picker.items_len == 1) "match" else "matches");
            const hint = if (self.picker.kind == .replays)
                "↑↓ preview · Enter load · Esc cancel"
            else
                "↑↓ select · Enter open · Esc cancel";
            const title = std.fmt.bufPrint(&overlay_title_buf, "{s}  {d} {s}  ·  {s}", .{
                kind_label,
                self.picker.items_len,
                count_noun,
                hint,
            }) catch kind_label;
            frame_overlay = .{
                .kind = .picker,
                .title = title,
                .lines = overlay_lines_buf[0..overlay_line_count],
            };
        }
        const active_query = if (self.picker.active) self.pickerQuery() else self.search_state.querySlice();

        try renderFullFrame(
            writer,
            self.terminal.cols,
            self.terminal.rows,
            self.port,
            self.active_tab,
            &self.panes,
            &self.focus_ring,
            self.getVisibleEvents(),
            self.selected_index,
            self.mode,
            self.dock.getText(),
            suggestions_buf[0..sug_count],
            self.dock.selected_suggestion,
            self.is_listening,
            is_search_active,
            disp_current,
            disp_total,
            active_query,
            proxy_state,
            tele_extra,
            self.getActiveEditor(),
            rep_tab,
            rep_inst,
            rep_tot,
            self.repeater_response_scroll_offset,
            self.fuzzer_controller,
            &self.config.ui,
            resp_badge,
            resp_override,
            &self.scope,
            &self.keymap,
            self.getActionContext(),
            help_display,
            docs_display,
            self.docs_open,
            self.dockCursorColumn(),
            self.intercept_controller,
            self.proxy_list_mode == .history,
            frame_overlay,
            rep_display,
        );
    }
};
