const std = @import("std");
const model = @import("model.zig");
pub const RepeaterTabId = model.RepeaterTabId;
pub const RepeaterTab = model.RepeaterTab;
pub const SendState = model.SendState;
pub const SendRecord = model.SendRecord;
pub const ResponseRecord = model.ResponseRecord;
pub const default_max_tabs = model.default_max_tabs;
pub const max_tabs = model.max_tabs;

const Editor = @import("../tui/editor/mod.zig").Editor;
const checkEligibility = @import("../tui/editor/mod.zig").checkEligibility;
const getEligibilityErrorMessage = @import("../tui/editor/mod.zig").getEligibilityErrorMessage;
const prepareRequest = @import("../http/mod.zig").prepareRequest;
const SourceTarget = @import("../http/mod.zig").SourceTarget;
const formatDiagnostic = @import("../http/mod.zig").formatDiagnostic;
const Scheme = @import("../http/owned_request.zig").Scheme;
const SessionStore = @import("../session/store.zig").SessionStore;
const AsyncResolver = @import("resolver.zig").AsyncResolver;
const RepeaterClient = @import("client.zig").RepeaterClient;
const diff_mod = @import("diff.zig");
const cookie_mod = @import("../cookies/mod.zig");
const cookies_apply = @import("../cookies/apply.zig");

pub const RepeaterManagerError = error{
    TabLimitReached,
    ExchangeEvicted,
    RequestTruncated,
    RequestAlreadyInFlight,
    DirtyRequiresConfirmation,
    ActiveSendRequiresConfirmation,
    ValidationFailed,
    OutOfMemory,
};

pub const RepeaterManager = struct {
    allocator: std.mem.Allocator,
    tabs: std.ArrayListUnmanaged(RepeaterTab) = .{},
    selected_index: usize = 0,
    next_tab_id: RepeaterTabId = 1,
    max_tabs_limit: usize = default_max_tabs,
    resolver: *AsyncResolver,
    client: RepeaterClient,

    /// Spec 404: shared app-owned cookie jar, if enabled.
    cookie_jar: ?*cookie_mod.CookieJar = null,
    last_diagnostic: ?[]u8 = null,
    pending_close_index: ?usize = null,
    pending_load_history_index: ?usize = null,

    pub fn init(allocator: std.mem.Allocator) !*RepeaterManager {
        const resolver = try AsyncResolver.init(allocator);
        errdefer resolver.deinit();

        const self = try allocator.create(RepeaterManager);
        self.* = .{
            .allocator = allocator,
            .tabs = .{},
            .selected_index = 0,
            .next_tab_id = 1,
            .max_tabs_limit = default_max_tabs,
            .resolver = resolver,
            .client = RepeaterClient.init(allocator),
            .last_diagnostic = null,
            .pending_close_index = null,
            .pending_load_history_index = null,
        };

        // At application startup, create exactly one empty Repeater tab.
        _ = try self.createEmpty();

        return self;
    }

    pub fn deinit(self: *RepeaterManager) void {
        for (self.tabs.items) |*tab| {
            self.client.cancelOperation(tab.id);
            tab.deinit();
        }
        self.tabs.deinit(self.allocator);
        self.client.deinit();
        self.resolver.deinit();

        if (self.last_diagnostic) |diag| {
            self.allocator.free(diag);
            self.last_diagnostic = null;
        }

        self.allocator.destroy(self);
    }

    pub fn getSelectedTab(self: *RepeaterManager) ?*RepeaterTab {
        if (self.tabs.items.len == 0) return null;
        if (self.selected_index >= self.tabs.items.len) {
            self.selected_index = self.tabs.items.len - 1;
        }
        return &self.tabs.items[self.selected_index];
    }

    pub fn createEmpty(self: *RepeaterManager) !*RepeaterTab {
        if (self.tabs.items.len >= self.max_tabs_limit) {
            return error.TabLimitReached;
        }

        const id = self.next_tab_id;
        self.next_tab_id = std.math.add(u32, self.next_tab_id, 1) catch @panic("RepeaterTabId overflow");

        const initial_content = "GET / HTTP/1.1\r\nHost: example.com\r\n\r\n";
        var ed = try Editor.init(self.allocator, initial_content, 1024 * 1024);
        errdefer ed.deinit();

        const tab = RepeaterTab{
            .allocator = self.allocator,
            .id = id,
            .editor = ed,
            .source_exchange_id = null,
            .state = .idle,
            .generation = 1,
            .dirty = false,
            .response = null,
            .history = .{},
            .history_open = false,
            .history_selection = 0,
        };

        try self.tabs.append(self.allocator, tab);
        self.selected_index = self.tabs.items.len - 1;
        return &self.tabs.items[self.selected_index];
    }

    /// Spec 405: creates a new Repeater tab preloaded with imported curl
    /// request text and the URL's replay scheme/port plus per-tab flags.
    pub fn createWithContent(
        self: *RepeaterManager,
        raw: []const u8,
        source_scheme: Scheme,
        source_port: u16,
        upstream_verify: bool,
        follow_redirects: bool,
    ) !*RepeaterTab {
        if (self.tabs.items.len >= self.max_tabs_limit) {
            return error.TabLimitReached;
        }
        const id = self.next_tab_id;
        self.next_tab_id = std.math.add(u32, self.next_tab_id, 1) catch @panic("RepeaterTabId overflow");

        var ed = try Editor.init(self.allocator, raw, 1024 * 1024);
        errdefer ed.deinit();
        const tab = RepeaterTab{
            .allocator = self.allocator,
            .id = id,
            .editor = ed,
            .source_exchange_id = null,
            .source_scheme = source_scheme,
            .source_port = source_port,
            .state = .idle,
            .generation = 1,
            .dirty = false,
            .response = null,
            .history = .{},
            .history_open = false,
            .history_selection = 0,
            .upstream_verify = upstream_verify,
            .follow_redirects = follow_redirects,
        };
        try self.tabs.append(self.allocator, tab);
        self.selected_index = self.tabs.items.len - 1;
        return &self.tabs.items[self.selected_index];
    }

    pub fn createFromExchange(self: *RepeaterManager, exchange_id: u64, session_store: *SessionStore) !*RepeaterTab {
        if (self.tabs.items.len >= self.max_tabs_limit) {
            return error.TabLimitReached;
        }

        const exchange = session_store.get(exchange_id) orelse return error.ExchangeEvicted;

        if (exchange.request_truncated) {
            return error.RequestTruncated;
        }

        try checkEligibility(exchange.request_raw);

        const id = self.next_tab_id;
        self.next_tab_id = std.math.add(u32, self.next_tab_id, 1) catch @panic("RepeaterTabId overflow");

        var ed = try Editor.init(self.allocator, exchange.request_raw, 1024 * 1024);
        errdefer ed.deinit();

        const tab = RepeaterTab{
            .allocator = self.allocator,
            .id = id,
            .editor = ed,
            .source_exchange_id = exchange_id,
            .source_scheme = exchange.scheme,
            .source_port = exchange.port,
            .state = .idle,
            .generation = 1,
            .dirty = false,
            .response = null,
            .history = .{},
            .history_open = false,
            .history_selection = 0,
        };

        try self.tabs.append(self.allocator, tab);
        self.selected_index = self.tabs.items.len - 1;
        return &self.tabs.items[self.selected_index];
    }

    pub const DiffDisplayIndices = struct { older: usize, newer: usize };

    fn resolveDisplayIndex(hist_len: usize, display: usize) ?usize {
        if (display == 0 or display > hist_len) return null;
        return hist_len - display;
    }

    pub fn latestDiffDisplayIndices(tab: *const RepeaterTab) ?DiffDisplayIndices {
        var newest: ?usize = null;
        var older: ?usize = null;
        for (tab.history.items, 0..) |rec, i| {
            if (rec.response == null) continue;
            const display = i + 1;
            if (newest == null) {
                newest = display;
            } else {
                older = display;
                break;
            }
        }
        if (newest == null or older == null) return null;
        return .{ .older = older.?, .newer = newest.? };
    }

    /// Spec 403 §3.2: open a diff between two send-history entries by
    /// 1-based display index (newest-first, matching /history). Ownership:
    /// the tab owns the two response copies; a previously open diff is
    /// replaced.
    pub fn openDiff(self: *RepeaterManager, tab: *RepeaterTab, display_a: usize, display_b: usize) !void {
        try self.openDiffReadable(tab, display_a, display_b, null, null);
    }

    /// Open a diff using caller-prepared human-readable response text (for
    /// example decoded compressed bodies). Null text falls back to the raw
    /// stored response bytes.
    pub fn openDiffReadable(
        self: *RepeaterManager,
        tab: *RepeaterTab,
        display_a: usize,
        display_b: usize,
        text_a: ?[]const u8,
        text_b: ?[]const u8,
    ) !void {
        if (tab.history.items.len == 0) return error.DiffNeedsResponses;

        const actual_i = resolveDisplayIndex(tab.history.items.len, display_a) orelse return error.DiffIndexOutOfRange;
        const actual_j = resolveDisplayIndex(tab.history.items.len, display_b) orelse return error.DiffIndexOutOfRange;

        // Older response is always the left (baseline) column, newer is the
        // right (changed) column, regardless of argument order.
        const actual_a = @min(actual_i, actual_j);
        const actual_b = @max(actual_i, actual_j);
        const source_a = if (actual_i == actual_a) text_a else text_b;
        const source_b = if (actual_j == actual_b) text_b else text_a;

        const rec_a = &tab.history.items[actual_a];
        const rec_b = &tab.history.items[actual_b];

        const resp_a = rec_a.response orelse return error.DiffNeedsResponses;
        const resp_b = rec_b.response orelse return error.DiffNeedsResponses;

        const raw_a = try self.allocator.dupe(u8, source_a orelse resp_a.raw);
        errdefer self.allocator.free(raw_a);
        const raw_b = try self.allocator.dupe(u8, source_b orelse resp_b.raw);
        errdefer self.allocator.free(raw_b);

        const empty_lines = [_][]const u8{};
        const a_lines = if (raw_a.len == 0) &empty_lines else try diff_mod.splitLines(self.allocator, raw_a);
        defer self.allocator.free(a_lines);
        const b_lines = if (raw_b.len == 0) &empty_lines else try diff_mod.splitLines(self.allocator, raw_b);
        defer self.allocator.free(b_lines);

        const script = diff_mod.diffLines(self.allocator, a_lines, b_lines) catch |err| switch (err) {
            error.EmptyInput => return error.DiffNeedsResponses,
            else => return err,
        };
        defer diff_mod.deinitDiff(self.allocator, script);

        var view = try diff_mod.buildView(self.allocator, script.ops);
        errdefer view.deinit(self.allocator);

        if (tab.diff_pair) |*old| old.deinit(self.allocator);
        tab.diff_pair = .{
            .raw_a = raw_a,
            .raw_b = raw_b,
            .status_a = resp_a.status orelse 0,
            .status_b = resp_b.status orelse 0,
            .size_a = resp_a.raw.len,
            .size_b = resp_b.raw.len,
            .dur_a_ns = resp_a.duration_ns,
            .dur_b_ns = resp_b.duration_ns,
            .stale = false,
            .view = view,
        };
    }

    /// Spec 403 §3.3: `j`/`k` park navigation on the next/previous edit
    /// block and scroll its first row to the top of the diff viewport.
    pub fn diffMoveBlock(self: *RepeaterManager, tab: *RepeaterTab, forward: bool) void {
        _ = self;
        const dp = if (tab.diff_pair) |*dp| dp else return;
        if (dp.view.blockCount() == 0) return;
        if (forward) {
            if (dp.block + 1 < dp.view.blockCount()) dp.block += 1 else return;
        } else {
            if (dp.block > 0) dp.block -= 1 else return;
        }
        dp.scroll = dp.view.block_starts[dp.block];
    }

    /// Spec 403 §3.3: `gg`/`G` jump to the first/last edit block.
    pub fn diffJumpBlock(self: *RepeaterManager, tab: *RepeaterTab, to_end: bool) void {
        _ = self;
        const dp = if (tab.diff_pair) |*dp| dp else return;
        if (dp.view.blockCount() == 0) {
            dp.scroll = 0;
            return;
        }
        dp.block = if (to_end) dp.view.blockCount() - 1 else 0;
        dp.scroll = dp.view.block_starts[dp.block];
    }

    /// Spec 403 §3.2: `/diff` with no arguments compares the two most
    /// recent successful sends (failed sends without a response are skipped).
    pub fn openDiffLatest(self: *RepeaterManager, tab: *RepeaterTab) !void {
        const indices = latestDiffDisplayIndices(tab) orelse return error.DiffNeedsResponses;
        try self.openDiff(tab, indices.older, indices.newer);
    }

    pub fn closeDiff(self: *RepeaterManager, tab: *RepeaterTab) void {
        if (tab.diff_pair) |*dp| dp.deinit(self.allocator);
        tab.diff_pair = null;
    }

    /// Spec 403 §3.2: a new send never replaces an open diff silently —
    /// it only flags the view as stale.
    pub fn markDiffStale(self: *RepeaterManager, tab: *RepeaterTab) void {
        _ = self;
        if (tab.diff_pair) |*dp| dp.stale = true;
    }

    pub fn closeTab(self: *RepeaterManager, index: usize, force: bool) !void {
        if (index >= self.tabs.items.len) return;

        const tab = &self.tabs.items[index];

        if (tab.state != .idle and tab.state != .complete and tab.state != .failed) {
            if (!force) {
                self.pending_close_index = index;
                return error.ActiveSendRequiresConfirmation;
            }
            self.client.cancelOperation(tab.id);
        }

        if (tab.editor.dirty) {
            if (!force) {
                self.pending_close_index = index;
                return error.DirtyRequiresConfirmation;
            }
        }

        var removed = self.tabs.orderedRemove(index);
        self.client.cancelOperation(removed.id);
        removed.deinit();
        self.pending_close_index = null;

        if (self.tabs.items.len == 0) {
            _ = try self.createEmpty();
        }

        if (self.selected_index >= self.tabs.items.len) {
            self.selected_index = self.tabs.items.len - 1;
        }
    }

    pub fn selectNext(self: *RepeaterManager) void {
        if (self.tabs.items.len == 0) return;
        self.selected_index = (self.selected_index + 1) % self.tabs.items.len;
    }

    pub fn selectPrev(self: *RepeaterManager) void {
        if (self.tabs.items.len == 0) return;
        self.selected_index = if (self.selected_index == 0) self.tabs.items.len - 1 else self.selected_index - 1;
    }

    pub fn sendSelected(self: *RepeaterManager) !void {
        const tab = self.getSelectedTab() orelse return;

        if (tab.state != .idle and tab.state != .complete and tab.state != .failed) {
            return error.RequestAlreadyInFlight;
        }

        const editor_bytes = try tab.editor.document.buffer.toOwnedSlice(self.allocator);
        defer self.allocator.free(editor_bytes);

        // Spec 510 §9.1 (BUG-30): replay with the captured exchange's scheme
        // and port instead of hardcoded HTTP/127.0.0.1:80. Origin-form
        // requests take the host from the Host header and the port from the
        // header or this source; absolute-form requests carry their own.
        const default_source: SourceTarget = .{
            .scheme = tab.source_scheme,
            .host = "",
            .port = tab.source_port,
        };

        const prep_res = prepareRequest(self.allocator, editor_bytes, default_source);
        switch (prep_res) {
            .err => |diag| {
                tab.state = .failed;
                var diag_buf: [256]u8 = undefined;
                const formatted = formatDiagnostic(diag, &diag_buf);
                if (self.last_diagnostic) |old| self.allocator.free(old);
                self.last_diagnostic = self.allocator.dupe(u8, formatted) catch null;
                return error.ValidationFailed;
            },
            .ok => |prep| {
                var mut_prep = prep;
                defer mut_prep.deinit();
                if (self.last_diagnostic) |old| {
                    self.allocator.free(old);
                    self.last_diagnostic = null;
                }

                // Spec 404 §3.2: attach applicable jar cookies before
                // serialization; a manual Cookie header keeps its values and
                // jar cookies only fill names the manual header lacks.
                if (self.cookie_jar) |jar| {
                    if (tab.cookies_enabled) {
                        const header_opt = try jar.snapshotHeader(
                            self.allocator,
                            mut_prep.host,
                            mut_prep.origin_target,
                            mut_prep.scheme == .https,
                            std.time.timestamp(),
                            null,
                        );
                        if (header_opt) |hdr| {
                            defer self.allocator.free(hdr);
                            if (hdr.len > 0) {
                                const applied = try cookies_apply.applyCookieHeader(self.allocator, mut_prep.wire, hdr);
                                self.allocator.free(mut_prep.wire);
                                mut_prep.wire = applied;
                            }
                        }
                    }
                }

                tab.generation = std.math.add(u32, tab.generation, 1) catch @panic("Repeater generation overflow");

                const wire_copy = try self.allocator.dupe(u8, mut_prep.wire);
                errdefer self.allocator.free(wire_copy);

                const send_rec = SendRecord{
                    .request_raw = wire_copy,
                    .response = null,
                    .started_at_ns = std.time.nanoTimestamp(),
                    .error_message = null,
                };
                try tab.addHistory(send_rec);

                // Spec 403 §3.2: a new send flags an open diff as stale
                // instead of silently replacing it.
                self.markDiffStale(tab);

                tab.state = .resolving;
                try self.client.startOperation(
                    tab.id,
                    tab.generation,
                    mut_prep.scheme,
                    mut_prep.host,
                    mut_prep.port,
                    mut_prep.method == .HEAD,
                    mut_prep.wire,
                );

                try self.resolver.enqueue(tab.id, tab.generation, mut_prep.host, mut_prep.port);
            },
        }
    }

    pub fn loadHistory(self: *RepeaterManager, tab: *RepeaterTab, display_index: usize, force: bool) !void {
        if (tab.history.items.len == 0 or display_index >= tab.history.items.len) return;

        // Display index is newest first: index 0 is newest (last in history)
        const actual_idx = tab.history.items.len - 1 - display_index;
        const rec = &tab.history.items[actual_idx];

        if (tab.editor.dirty) {
            const current_bytes = try tab.editor.document.buffer.toOwnedSlice(self.allocator);
            defer self.allocator.free(current_bytes);

            if (!std.mem.eql(u8, current_bytes, rec.request_raw)) {
                if (!force) {
                    self.pending_load_history_index = display_index;
                    return error.DirtyRequiresConfirmation;
                }
            }
        }

        const new_ed = try Editor.init(tab.allocator, rec.request_raw, 1024 * 1024);
        tab.editor.deinit();
        tab.editor = new_ed;

        if (tab.response) |*resp| {
            resp.deinit(tab.allocator);
            tab.response = null;
        }
        tab.response = if (rec.response) |*r| try r.clone(tab.allocator) else null;
        tab.response_revision +%= 1;

        tab.editor.dirty = false;
        self.pending_load_history_index = null;
    }

    pub fn tick(self: *RepeaterManager) void {
        while (self.resolver.popResult()) |res| {
            var mut_res = res;
            defer mut_res.deinit(self.allocator);

            for (self.tabs.items) |*tab| {
                if (tab.id == mut_res.tab_id and tab.generation == mut_res.generation) {
                    self.client.onDnsResult(tab, mut_res.generation, mut_res.addresses, mut_res.error_msg);
                    break;
                }
            }
        }

        self.client.tick(self.tabs.items);
    }
};
