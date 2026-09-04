const std = @import("std");
const model_mod = @import("model.zig");
pub const FuzzerModel = model_mod.FuzzerModel;
pub const FuzzerWorkspaceError = model_mod.FuzzerWorkspaceError;
pub const AttackId = model_mod.AttackId;
pub const AttackState = model_mod.AttackState;
pub const AttackType = model_mod.AttackType;
pub const PayloadKind = model_mod.PayloadKind;
pub const FuzzerPane = model_mod.FuzzerPane;
pub const ResultViewState = model_mod.ResultViewState;
pub const Confirmation = model_mod.Confirmation;
const Editor = @import("../tui/editor/mod.zig").Editor;
const checkEligibility = @import("../tui/editor/mod.zig").checkEligibility;
const SessionStore = @import("../session/store.zig").SessionStore;
pub const template_mod = @import("template.zig");
pub const position_mod = @import("position.zig");
pub const substitute_mod = @import("substitute.zig");
pub const payload_mod = @import("payload/mod.zig");

pub const WordlistIndexer = struct {
    allocator: std.mem.Allocator,
    thread: ?std.Thread = null,
    cancel_signal: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    progress: payload_mod.IndexProgress = .{},
    path: []u8,
    result_source: ?payload_mod.WordlistSource = null,
    err: ?payload_mod.PayloadError = null,
    is_done: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    pub fn start(allocator: std.mem.Allocator, path: []const u8) !*WordlistIndexer {
        const indexer = try allocator.create(WordlistIndexer);
        errdefer allocator.destroy(indexer);

        const duped_path = try allocator.dupe(u8, path);
        errdefer allocator.free(duped_path);

        indexer.* = .{
            .allocator = allocator,
            .thread = null,
            .cancel_signal = std.atomic.Value(bool).init(false),
            .progress = .{},
            .path = duped_path,
            .result_source = null,
            .err = null,
            .is_done = std.atomic.Value(bool).init(false),
        };

        indexer.thread = try std.Thread.spawn(.{}, workerRun, .{indexer});
        return indexer;
    }

    fn workerRun(self: *WordlistIndexer) void {
        const res = payload_mod.WordlistSource.init(
            self.allocator,
            self.path,
            null,
            &self.cancel_signal,
            &self.progress,
        );
        if (res) |src| {
            self.result_source = src;
        } else |err| {
            self.err = err;
        }
        self.is_done.store(true, .release);
    }

    pub fn cancel(self: *WordlistIndexer) void {
        self.cancel_signal.store(true, .release);
    }

    pub fn deinit(self: *WordlistIndexer) void {
        if (self.thread) |th| {
            th.join();
            self.thread = null;
        }
        if (self.result_source) |*src| {
            src.deinit(self.allocator);
            self.result_source = null;
        }
        self.allocator.free(self.path);
        self.allocator.destroy(self);
    }
};

pub const ConfigField = enum(u3) {
    attack_type = 0,
    payload_source = 1,
    source_summary = 2,
    concurrency = 3,
    delay = 4,
    timeout = 5,
    planned_requests = 6,

    pub fn label(self: ConfigField) []const u8 {
        return switch (self) {
            .attack_type => "Attack type",
            .payload_source => "Payload source",
            .source_summary => "Source config",
            .concurrency => "Concurrency",
            .delay => "Delay (ms)",
            .timeout => "Request timeout (ms)",
            .planned_requests => "Planned requests",
        };
    }
};

pub const FuzzerController = struct {
    allocator: std.mem.Allocator,
    model: FuzzerModel,
    selected_field: u3 = 0,
    next_attack_id: AttackId = 1,
    indexing_task: ?*WordlistIndexer = null,

    pub fn init(allocator: std.mem.Allocator) !FuzzerController {
        const model = try FuzzerModel.init(allocator);
        return .{
            .allocator = allocator,
            .model = model,
            .selected_field = 0,
            .next_attack_id = 1,
            .indexing_task = null,
        };
    }

    pub fn deinit(self: *FuzzerController) void {
        if (self.indexing_task) |it| {
            it.cancel();
            it.deinit();
            self.indexing_task = null;
        }
        self.model.deinit();
    }

    pub fn cloneFromExchange(self: *FuzzerController, exchange_id: u64, store: *SessionStore, force: bool) FuzzerWorkspaceError!void {
        const exchange = store.get(exchange_id) orelse return error.ExchangeEvicted;
        if (exchange.request_truncated) {
            return error.RequestTruncated;
        }
        return self.cloneFromRaw(exchange.request_raw, exchange_id, force);
    }

    pub fn cloneFromRaw(self: *FuzzerController, raw: []const u8, source_exchange_id: ?u64, force: bool) FuzzerWorkspaceError!void {
        checkEligibility(raw) catch return error.RequestNotEditable;

        if (!force) {
            if (self.model.state.isActive()) {
                const duped_raw = try self.model.allocator.dupe(u8, raw);
                if (self.model.confirmation) |c| {
                    if (c.target_raw) |r| self.model.allocator.free(r);
                }
                self.model.confirmation = .{
                    .prompt = "Cancel the current attack and replace the Fuzzer draft? [y/N]",
                    .kind = .cancel_and_replace,
                    .target_exchange_id = source_exchange_id,
                    .target_raw = duped_raw,
                };
                return error.AttackActive;
            }
            if (self.model.template_dirty or self.model.config_dirty or self.model.results.committed_snapshot > 0 or self.model.results.current_page != null) {
                const duped_raw = try self.model.allocator.dupe(u8, raw);
                if (self.model.confirmation) |c| {
                    if (c.target_raw) |r| self.model.allocator.free(r);
                }
                self.model.confirmation = .{
                    .prompt = "Replace the current Fuzzer draft? [y/N]",
                    .kind = .replace_draft,
                    .target_exchange_id = source_exchange_id,
                    .target_raw = duped_raw,
                };
                return error.ReplacementDeclined;
            }
        }

        var candidate = Editor.init(self.model.allocator, raw, 1024 * 1024) catch |err| {
            return err;
        };
        errdefer candidate.deinit();

        self.model.editor.deinit();
        self.model.editor = candidate;
        self.model.source_exchange_id = source_exchange_id;
        self.model.template_dirty = false;
        self.model.config_dirty = false;
        if (self.model.compiled) |*c| {
            c.deinit();
            self.model.compiled = null;
        }
        if (self.model.diagnostic) |d| {
            self.model.allocator.free(d);
            self.model.diagnostic = null;
        }
        self.model.results.deinit();
        self.model.results = ResultViewState.init(self.model.allocator);
        self.model.state = .draft;
        self.model.active_attack_id = null;
        if (self.model.confirmation) |conf| {
            if (conf.target_raw) |r| self.model.allocator.free(r);
            self.model.confirmation = null;
        }
    }

    pub fn handleConfirmation(self: *FuzzerController, accept: bool, store: ?*SessionStore) FuzzerWorkspaceError!void {
        const conf = self.model.confirmation orelse return;
        self.model.confirmation = null;
        defer {
            if (conf.target_raw) |r| {
                self.model.allocator.free(r);
            }
        }

        if (!accept) return;

        switch (conf.kind) {
            .cancel_and_replace, .replace_draft => {
                if (conf.target_exchange_id) |ex_id| {
                    if (store) |s| {
                        try self.cloneFromExchange(ex_id, s, true);
                        return;
                    }
                }
                if (conf.target_raw) |r| {
                    try self.cloneFromRaw(r, conf.target_exchange_id, true);
                    return;
                }
                if (conf.kind == .cancel_and_replace) {
                    self.model.state = .cancelled;
                }
            },
            .clear_previous_results => {
                self.model.results.deinit();
                self.model.results = ResultViewState.init(self.model.allocator);
                self.model.state = .draft;
                self.model.active_attack_id = null;
            },
        }
    }

    pub fn beforeConfigOrTemplateEdit(self: *FuzzerController) FuzzerWorkspaceError!bool {
        if (self.model.state.isActive()) {
            return error.AttackActive;
        }
        if (self.model.state.isTerminal()) {
            self.model.confirmation = .{
                .prompt = "Clear previous results? [y/N]",
                .kind = .clear_previous_results,
            };
            return false;
        }
        return true;
    }

    pub fn moveFieldDown(self: *FuzzerController) void {
        self.selected_field = @min(self.selected_field + 1, 6);
    }

    pub fn moveFieldUp(self: *FuzzerController) void {
        self.selected_field = self.selected_field -| 1;
    }

    pub fn cycleFieldForward(self: *FuzzerController) FuzzerWorkspaceError!void {
        if (self.model.state.isActive()) return error.AttackActive;
        if (self.model.state.isTerminal()) {
            if (!try self.beforeConfigOrTemplateEdit()) return;
        }
        switch (self.selected_field) {
            0 => {
                self.model.attack_type = if (self.model.attack_type == .sniper) .battering_ram else .sniper;
                self.model.config_dirty = true;
            },
            1 => {
                const next_kind: PayloadKind = switch (self.model.payload_kind) {
                    .wordlist => .numeric_range,
                    .numeric_range => .charset,
                    .charset => .wordlist,
                };
                self.syncPayloadKind(next_kind);
            },
            else => {},
        }
    }

    pub fn cycleFieldValue(self: *FuzzerController) FuzzerWorkspaceError!void {
        return self.cycleFieldForward();
    }

    pub fn cycleFieldBackward(self: *FuzzerController) FuzzerWorkspaceError!void {
        if (self.model.state.isActive()) return error.AttackActive;
        if (self.model.state.isTerminal()) {
            if (!try self.beforeConfigOrTemplateEdit()) return;
        }
        switch (self.selected_field) {
            0 => {
                self.model.attack_type = if (self.model.attack_type == .sniper) .battering_ram else .sniper;
                self.model.config_dirty = true;
            },
            1 => {
                const prev_kind: PayloadKind = switch (self.model.payload_kind) {
                    .wordlist => .charset,
                    .numeric_range => .wordlist,
                    .charset => .numeric_range,
                };
                self.syncPayloadKind(prev_kind);
            },
            else => {},
        }
    }

    fn syncPayloadKind(self: *FuzzerController, kind: PayloadKind) void {
        if (self.model.payload_kind == kind) return;
        self.model.payload_config.deinit(self.model.allocator);
        self.model.payload_kind = kind;
        switch (kind) {
            .wordlist => {
                self.model.payload_config = .{ .wordlist = .{} };
            },
            .numeric_range => {
                self.model.payload_config = .{
                    .numeric_range = payload_mod.NumericSource.init(0, 100, 1) catch unreachable,
                };
            },
            .charset => {
                self.model.payload_config = .{
                    .charset = payload_mod.CharsetSource.init(self.model.allocator, "abcdefghijklmnopqrstuvwxyz0123456789", 1, 4) catch unreachable,
                };
            },
        }
        self.model.config_dirty = true;
    }

    pub fn setConcurrency(self: *FuzzerController, count: u8) FuzzerWorkspaceError!void {
        if (self.model.state.isActive()) return error.AttackActive;
        if (self.model.state.isTerminal()) {
            if (!try self.beforeConfigOrTemplateEdit()) return;
        }
        if (count < 1 or count > 64) return error.InvalidState;
        self.model.concurrency = count;
        self.model.config_dirty = true;
    }

    pub fn setDelay(self: *FuzzerController, delay_ms: u32) FuzzerWorkspaceError!void {
        if (self.model.state.isActive()) return error.AttackActive;
        if (self.model.state.isTerminal()) {
            if (!try self.beforeConfigOrTemplateEdit()) return;
        }
        self.model.delay_ms = delay_ms;
        self.model.config_dirty = true;
    }

    pub fn setTimeout(self: *FuzzerController, timeout_ms: u32) FuzzerWorkspaceError!void {
        if (self.model.state.isActive()) return error.AttackActive;
        if (self.model.state.isTerminal()) {
            if (!try self.beforeConfigOrTemplateEdit()) return;
        }
        self.model.request_timeout_ms = timeout_ms;
        self.model.config_dirty = true;
    }

    pub fn setWordlistPath(self: *FuzzerController, path: []const u8) FuzzerWorkspaceError!void {
        return self.setWordlist(path, null);
    }

    pub fn setWordlist(self: *FuzzerController, path: []const u8, indexed: ?payload_mod.WordlistSource) FuzzerWorkspaceError!void {
        if (self.model.state.isActive()) return error.AttackActive;
        if (self.model.state.isTerminal()) {
            if (!try self.beforeConfigOrTemplateEdit()) return;
        }
        const duped = try self.model.allocator.dupe(u8, path);
        errdefer self.model.allocator.free(duped);

        self.model.payload_config.deinit(self.model.allocator);
        self.model.payload_kind = .wordlist;
        self.model.payload_config = .{
            .wordlist = .{
                .path = duped,
                .indexed = indexed,
            },
        };
        self.model.config_dirty = true;
    }

    pub fn setNumericRange(self: *FuzzerController, start: i64, end: i64, step: i64) FuzzerWorkspaceError!void {
        if (self.model.state.isActive()) return error.AttackActive;
        if (self.model.state.isTerminal()) {
            if (!try self.beforeConfigOrTemplateEdit()) return;
        }
        const source = try payload_mod.NumericSource.init(start, end, step);
        self.model.payload_config.deinit(self.model.allocator);
        self.model.payload_kind = .numeric_range;
        self.model.payload_config = .{ .numeric_range = source };
        self.model.config_dirty = true;
    }

    pub fn setCharset(self: *FuzzerController, symbols: []const u8, min_length: u8, max_length: u8) FuzzerWorkspaceError!void {
        if (self.model.state.isActive()) return error.AttackActive;
        if (self.model.state.isTerminal()) {
            if (!try self.beforeConfigOrTemplateEdit()) return;
        }
        const source = try payload_mod.CharsetSource.init(self.model.allocator, symbols, min_length, max_length);
        self.model.payload_config.deinit(self.model.allocator);
        self.model.payload_kind = .charset;
        self.model.payload_config = .{ .charset = source };
        self.model.config_dirty = true;
    }

    pub fn startIndexingWordlist(self: *FuzzerController, path: []const u8) FuzzerWorkspaceError!void {
        if (self.model.state.isActive()) return error.AttackActive;
        if (self.model.state.isTerminal()) {
            if (!try self.beforeConfigOrTemplateEdit()) return;
        }
        if (self.indexing_task) |it| {
            it.cancel();
            it.deinit();
            self.indexing_task = null;
        }
        self.indexing_task = try WordlistIndexer.start(self.model.allocator, path);
    }

    pub fn loadWordlistSync(self: *FuzzerController, path: []const u8) FuzzerWorkspaceError!void {
        if (self.model.state.isActive()) return error.AttackActive;
        if (self.model.state.isTerminal()) {
            if (!try self.beforeConfigOrTemplateEdit()) return;
        }
        if (self.indexing_task) |it| {
            it.cancel();
            it.deinit();
            self.indexing_task = null;
        }
        var progress = payload_mod.IndexProgress{};
        const src = try payload_mod.WordlistSource.init(self.model.allocator, path, null, null, &progress);
        try self.setWordlist(path, src);
    }

    pub fn cancelIndexing(self: *FuzzerController) void {
        if (self.indexing_task) |it| {
            it.cancel();
            it.deinit();
            self.indexing_task = null;
        }
    }

    pub fn isIndexing(self: *const FuzzerController) bool {
        if (self.indexing_task) |it| {
            return !it.is_done.load(.acquire);
        }
        return false;
    }

    pub fn getIndexingLineCount(self: *const FuzzerController) u64 {
        if (self.indexing_task) |it| {
            return it.progress.line_count.load(.acquire);
        }
        return 0;
    }

    pub fn pollIndexing(self: *FuzzerController) ?payload_mod.PayloadError {
        const it = self.indexing_task orelse return null;
        if (!it.is_done.load(.acquire)) return null;

        if (it.thread) |th| {
            th.join();
            it.thread = null;
        }

        if (it.err) |err| {
            const returned_err = err;
            it.deinit();
            self.indexing_task = null;
            return returned_err;
        }

        if (it.result_source) |src| {
            it.result_source = null;
            self.setWordlist(it.path, src) catch {};
        }

        it.deinit();
        self.indexing_task = null;
        return null;
    }

    pub fn getPayloadSource(self: *const FuzzerController, allocator: std.mem.Allocator) !payload_mod.PayloadSource {
        return switch (self.model.payload_kind) {
            .wordlist => {
                if (self.model.payload_config != .wordlist) return error.EmptyPayloadSource;
                if (self.model.payload_config.wordlist.indexed) |*idx| {
                    return .{ .wordlist = try idx.cloneFrozen(allocator) };
                }
                return error.EmptyPayloadSource;
            },
            .numeric_range => {
                if (self.model.payload_config != .numeric_range) return error.EmptyPayloadSource;
                return .{ .numeric = try self.model.payload_config.numeric_range.cloneFrozen(allocator) };
            },
            .charset => {
                if (self.model.payload_config != .charset) return error.EmptyPayloadSource;
                return .{ .charset = try self.model.payload_config.charset.cloneFrozen(allocator) };
            },
        };
    }

    pub fn recompileTemplate(self: *FuzzerController, require_positions: bool) FuzzerWorkspaceError!void {
        const raw_bytes = try self.model.editor.document.buffer.toOwnedSlice(self.model.allocator);
        defer self.model.allocator.free(raw_bytes);

        var diag: ?template_mod.TemplateDiagnostic = null;
        const compiled = template_mod.compile(self.model.allocator, raw_bytes, self.model.editor.document.revision, require_positions, &diag) catch |err| {
            if (self.model.compiled) |*c| {
                c.deinit();
                self.model.compiled = null;
            }
            if (self.model.diagnostic) |d| self.model.allocator.free(d);
            self.model.diagnostic = if (diag) |d| self.model.allocator.dupe(u8, d.message) catch null else null;
            return err;
        };

        if (self.model.compiled) |*c| c.deinit();
        self.model.compiled = compiled;
        if (self.model.diagnostic) |d| {
            self.model.allocator.free(d);
            self.model.diagnostic = null;
        }
    }

    pub fn wrapSelectionWithMarkers(self: *FuzzerController, start_offset: usize, end_offset: usize) FuzzerWorkspaceError!void {
        if (self.model.state.isActive()) return error.AttackActive;
        if (self.model.state.isTerminal()) {
            if (!try self.beforeConfigOrTemplateEdit()) return;
        }

        // 1. Half-open range [start, end)
        if (start_offset >= end_offset) return error.InvalidState;

        const raw_bytes = try self.model.editor.document.buffer.toOwnedSlice(self.model.allocator);
        defer self.model.allocator.free(raw_bytes);

        if (start_offset >= raw_bytes.len or end_offset > raw_bytes.len) return error.OutOfBounds;
        const sel = raw_bytes[start_offset..end_offset];

        // 2. Reject empty range or one containing only line endings
        if (sel.len == 0 or std.mem.trim(u8, sel, "\r\n").len == 0) {
            return error.InvalidState;
        }

        // 3. Reject selection containing marker bytes or in forbidden zones
        if (std.mem.indexOf(u8, sel, "\xC2\xA7") != null) {
            return error.MarkerForbiddenHere;
        }
        var o = start_offset;
        while (o < end_offset) : (o += 1) {
            if (!template_mod.isMarkerAllowedAt(raw_bytes, o)) {
                return error.MarkerForbiddenHere;
            }
        }

        // 4. Reserve editor gap and line-index capacity for four inserted UTF-8 bytes
        if (raw_bytes.len + 4 > 1024 * 1024) return error.GeneratedRequestTooLarge;
        try self.model.editor.document.ensureCapacity(4);

        // 5. Insert closing marker first, opening marker second
        try self.model.editor.document.buffer.setCursor(end_offset);
        try self.model.editor.document.buffer.insert("\xC2\xA7");

        try self.model.editor.document.buffer.setCursor(start_offset);
        try self.model.editor.document.buffer.insert("\xC2\xA7");

        // 6. Increment revision once, set dirty, clear visual mode, move cursor after closing marker
        self.model.editor.document.revision += 1;
        try self.model.editor.document.rebuildLineIndex();
        self.model.template_dirty = true;
        self.model.editor.clearVisual();
        try self.model.editor.document.buffer.setCursor(end_offset + 4);

        _ = self.recompileTemplate(false) catch {};
    }

    pub fn wrapVisualSelection(self: *FuzzerController) FuzzerWorkspaceError!void {
        const range = self.model.editor.getVisualRange() orelse return error.InvalidState;
        return self.wrapSelectionWithMarkers(range.start, range.end);
    }

    pub fn clearPositions(self: *FuzzerController) FuzzerWorkspaceError!void {
        if (self.model.state.isActive()) return error.AttackActive;
        if (self.model.state.isTerminal()) {
            if (!try self.beforeConfigOrTemplateEdit()) return;
        }

        const raw_bytes = try self.model.editor.document.buffer.toOwnedSlice(self.model.allocator);
        defer self.model.allocator.free(raw_bytes);

        var diag: ?template_mod.TemplateDiagnostic = null;
        var compiled = try template_mod.compile(self.model.allocator, raw_bytes, self.model.editor.document.revision, false, &diag);
        defer compiled.deinit();

        const new_editor = try Editor.init(self.model.allocator, compiled.base_request, 1024 * 1024);
        self.model.editor.deinit();
        self.model.editor = new_editor;
        self.model.template_dirty = true;
        if (self.model.compiled) |*c| {
            c.deinit();
            self.model.compiled = null;
        }
        _ = self.recompileTemplate(false) catch {};
    }

    pub fn validatePositions(self: *FuzzerController) FuzzerWorkspaceError!usize {
        const raw_bytes = try self.model.editor.document.buffer.toOwnedSlice(self.model.allocator);
        defer self.model.allocator.free(raw_bytes);

        var diag: ?template_mod.TemplateDiagnostic = null;
        const compiled = template_mod.compile(self.model.allocator, raw_bytes, self.model.editor.document.revision, false, &diag) catch |err| {
            if (diag) |d| {
                if (self.model.diagnostic) |old_d| self.model.allocator.free(old_d);
                self.model.diagnostic = self.model.allocator.dupe(u8, d.message) catch null;
            }
            return err;
        };

        if (self.model.compiled) |*c| c.deinit();
        self.model.compiled = compiled;
        if (self.model.diagnostic) |d| {
            self.model.allocator.free(d);
            self.model.diagnostic = null;
        }
        return compiled.positions.len;
    }

    pub fn startAttack(self: *FuzzerController) FuzzerWorkspaceError!void {
        if (self.model.state.isActive()) return error.InvalidState;
        try self.recompileTemplate(true);
        if (self.next_attack_id == std.math.maxInt(AttackId)) {
            return error.AttackIdExhausted;
        }
        const new_id = self.next_attack_id;
        self.next_attack_id += 1;
        self.model.active_attack_id = new_id;
        self.model.state = .preparing_baseline;
    }

    pub fn pauseAttack(self: *FuzzerController) FuzzerWorkspaceError!void {
        if (self.model.state != .running) return error.InvalidState;
        if (self.model.runtime) |rt| {
            rt.pause() catch return error.InvalidState;
        }
        self.model.state = .paused;
    }

    pub fn resumeAttack(self: *FuzzerController) FuzzerWorkspaceError!void {
        if (self.model.state != .paused) return error.InvalidState;
        if (self.model.runtime) |rt| {
            rt.@"resume"() catch return error.InvalidState;
        }
        self.model.state = .running;
    }

    pub fn cancelAttack(self: *FuzzerController) FuzzerWorkspaceError!void {
        if (!self.model.state.isActive()) return error.InvalidState;
        if (self.model.runtime) |rt| {
            rt.cancel();
        }
        self.model.state = .cancelled;
    }

    pub fn moveResultsDown(self: *FuzzerController, count: usize) void {
        const total = self.model.results.committed_snapshot;
        if (total == 0) return;
        self.model.results.selected_view_row = @min(self.model.results.selected_view_row + count, total - 1);
    }

    pub fn moveResultsUp(self: *FuzzerController, count: usize) void {
        self.model.results.selected_view_row = self.model.results.selected_view_row -| count;
    }

    pub fn jumpResultsTop(self: *FuzzerController) void {
        self.model.results.selected_view_row = 0;
        self.model.results.top_view_row = 0;
    }

    pub fn jumpResultsBottom(self: *FuzzerController) void {
        const total = self.model.results.committed_snapshot;
        if (total > 0) {
            self.model.results.selected_view_row = total - 1;
        }
    }
};
