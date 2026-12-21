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
const request_serializer = @import("../http/request_serializer.zig");
const plan_mod = @import("plan.zig");
const AttackRuntime = @import("attack_runtime.zig").AttackRuntime;
const RuntimePhase = @import("rate_limiter.zig").Phase;
pub const template_mod = @import("template.zig");
pub const position_mod = @import("position.zig");
pub const substitute_mod = @import("substitute.zig");
pub const payload_mod = @import("payload/mod.zig");
const extract_mod = @import("extract.zig");
const cookie_mod = @import("../cookies/mod.zig");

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
    /// Spec 404: optional shared cookie jar; snapshotted once per attack.
    cookie_jar: ?*cookie_mod.CookieJar = null,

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
        if (self.model.chain_source) |*chain| {
            chain.deinit(self.model.allocator);
            self.model.chain_source = null;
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
            // Spec 401: the cluster-bomb prompt is the only heap-owned
            // prompt; it must be freed with the confirmation.
            if (conf.kind == .cluster_bomb_confirm) {
                self.model.allocator.free(conf.prompt);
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
            .cluster_bomb_confirm => {
                // Spec 401 §3.3: accept retries the start with the gate
                // satisfied; decline leaves the draft untouched.
                self.model.cluster_bomb_confirmed = true;
                try self.startAttackWithStore(store);
            },
            .chain_start => {
                // Spec 402 §3.3: accept proceeds with the chained draft.
                try self.startChain(true);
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
                // Spec 401: four attack types, cycled in a fixed order.
                self.model.attack_type = self.model.attack_type.next();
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
                self.model.attack_type = self.model.attack_type.prev();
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

        self.clearChainIfSingleList();
        self.model.payload_config.deinit(self.model.allocator);
        self.model.payload_kind = .wordlist;
        self.model.payload_config = .{
            .wordlist = .{
                .path = duped,
                .indexed = indexed,
            },
        };
        self.model.config_dirty = true;
        // A wordlist config is only usable as a slot once its index exists
        // (Spec 401 §3.2: wordlists complete asynchronously).
        if (indexed != null) try self.commitPayloadSlot();
    }

    pub fn setNumericRange(self: *FuzzerController, start: i64, end: i64, step: i64) FuzzerWorkspaceError!void {
        if (self.model.state.isActive()) return error.AttackActive;
        if (self.model.state.isTerminal()) {
            if (!try self.beforeConfigOrTemplateEdit()) return;
        }
        const source = try payload_mod.NumericSource.init(start, end, step);
        self.clearChainIfSingleList();
        self.model.payload_config.deinit(self.model.allocator);
        self.model.payload_kind = .numeric_range;
        self.model.payload_config = .{ .numeric_range = source };
        self.model.config_dirty = true;
        try self.commitPayloadSlot();
    }

    pub fn setCharset(self: *FuzzerController, symbols: []const u8, min_length: u8, max_length: u8) FuzzerWorkspaceError!void {
        if (self.model.state.isActive()) return error.AttackActive;
        if (self.model.state.isTerminal()) {
            if (!try self.beforeConfigOrTemplateEdit()) return;
        }
        const source = try payload_mod.CharsetSource.init(self.model.allocator, symbols, min_length, max_length);
        self.clearChainIfSingleList();
        self.model.payload_config.deinit(self.model.allocator);
        self.model.payload_kind = .charset;
        self.model.payload_config = .{ .charset = source };
        self.model.config_dirty = true;
        try self.commitPayloadSlot();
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

    pub fn pollIndexing(self: *FuzzerController) ?FuzzerWorkspaceError {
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
            self.setWordlist(it.path, src) catch |err| {
                var owned_source = src;
                owned_source.deinit(self.model.allocator);
                it.deinit();
                self.indexing_task = null;
                return err;
            };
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

    /// Deep copy of a payload config (Spec 401 slot storage). The slot owns
    /// its clone; the working config stays live for the next `/payloads`.
    fn clonePayloadConfig(allocator: std.mem.Allocator, cfg: *const payload_mod.PayloadConfig) FuzzerWorkspaceError!payload_mod.PayloadConfig {
        return switch (cfg.*) {
            .wordlist => |wl| blk: {
                var cloned = payload_mod.WordlistConfig{};
                errdefer cloned.deinit(allocator);
                if (wl.path) |p| {
                    cloned.path = try allocator.dupe(u8, p);
                }
                if (wl.indexed) |*idx| {
                    cloned.indexed = try idx.cloneFrozen(allocator);
                }
                break :blk .{ .wordlist = cloned };
            },
            .numeric_range => |*n| .{ .numeric_range = try n.cloneFrozen(allocator) },
            .charset => |*c| .{ .charset = try c.cloneFrozen(allocator) },
        };
    }

    /// Spec 401 §3.2: for pitchfork/cluster_bomb, a completed payload
    /// config is cloned into the first empty per-position slot, in position
    /// order. Repeated `/payloads` commands arm each position in turn.
    fn commitPayloadSlot(self: *FuzzerController) FuzzerWorkspaceError!void {
        if (!self.model.attack_type.isMultiList()) return;

        const pos_count = self.model.positionCount() orelse {
            self.setDiagnostic("Mark payload positions before configuring sources");
            return error.InvalidState;
        };

        for (&self.model.payload_slots, 0..) |*slot, i| {
            if (i >= pos_count) break;
            if (self.chainAt(i)) continue;
            if (slot.* == null) {
                slot.* = try clonePayloadConfig(self.model.allocator, &self.model.payload_config);
                return;
            }
        }

        var msg_buf: [96]u8 = undefined;
        const msg = std.fmt.bufPrint(&msg_buf, "All {d} payload slots are set; attack is fully configured", .{pos_count}) catch "All payload slots are set";
        self.setDiagnostic(msg);
        return error.InvalidState;
    }

    fn setDiagnostic(self: *FuzzerController, msg: []const u8) void {
        if (self.model.diagnostic) |d| self.model.allocator.free(d);
        self.model.diagnostic = self.model.allocator.dupe(u8, msg) catch null;
    }

    /// Payload count of a slot config without building a source (used by the
    /// cluster-bomb pre-flight gate and the pitchfork truncation notice).
    fn slotCount(cfg: *const payload_mod.PayloadConfig) u64 {
        return switch (cfg.*) {
            .wordlist => |wl| if (wl.indexed) |*idx| idx.count() else 0,
            .numeric_range => |*n| n.count(),
            .charset => |*c| c.count(),
        };
    }

    /// Frozen source for slot `i` (Spec 401 §3.1); the caller owns the clone.
    fn getPayloadSourceAt(self: *const FuzzerController, allocator: std.mem.Allocator, slot_index: usize) !payload_mod.PayloadSource {
        if (self.model.chain_source) |*chain| {
            if (chain.target_position == slot_index) {
                return .{ .memory = try chain.values.cloneFrozen(allocator) };
            }
        }
        const cfg = self.model.payload_slots[slot_index] orelse return error.EmptyPayloadSource;
        return switch (cfg) {
            .wordlist => |wl| blk: {
                if (wl.indexed == null) return error.EmptyPayloadSource;
                break :blk .{ .wordlist = try wl.indexed.?.cloneFrozen(allocator) };
            },
            .numeric_range => |n| .{ .numeric = try n.cloneFrozen(allocator) },
            .charset => |c| .{ .charset = try c.cloneFrozen(allocator) },
        };
    }

    /// Number of configured slots within [0, pos_count).
    fn chainAt(self: *const FuzzerController, slot_index: usize) bool {
        if (self.model.chain_source) |*chain| {
            return chain.target_position == slot_index;
        }
        return false;
    }

    fn clearChainIfSingleList(self: *FuzzerController) void {
        if (self.model.attack_type.isMultiList()) return;
        if (self.model.chain_source) |*chain| {
            chain.deinit(self.model.allocator);
            self.model.chain_source = null;
        }
    }

    fn configuredSlotCount(self: *const FuzzerController, pos_count: usize) usize {
        var n: usize = 0;
        for (0..pos_count) |i| {
            if (self.chainAt(i)) {
                n += 1;
            } else if (self.model.payload_slots[i] != null) {
                n += 1;
            }
        }
        return n;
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
        return self.startAttackWithStore(null);
    }

    pub fn startAttackWithStore(self: *FuzzerController, store: ?*SessionStore) FuzzerWorkspaceError!void {
        if (self.model.state.isActive()) return error.InvalidState;
        if (self.next_attack_id == std.math.maxInt(AttackId)) return error.AttackIdExhausted;

        // Keep the previous spool alive until every fallible preparation step succeeds.
        const previous_runtime = self.model.runtime;

        const marked = try self.model.editor.document.buffer.toOwnedSlice(self.model.allocator);
        defer self.model.allocator.free(marked);

        var diag: ?template_mod.TemplateDiagnostic = null;
        var attack_template = try template_mod.compile(
            self.model.allocator,
            marked,
            self.model.editor.document.revision,
            true,
            &diag,
        );
        var template_owned = true;
        errdefer if (template_owned) attack_template.deinit();

        var payloads_slice: []payload_mod.PayloadSource = undefined;
        {
            const pos_count: usize = attack_template.positions.len;

            if (self.model.attack_type.isMultiList()) {
                // Spec 401 §3.1: one source per position, every slot armed.
                const configured = self.configuredSlotCount(pos_count);
                if (configured < pos_count) {
                    var msg_buf: [96]u8 = undefined;
                    const msg = std.fmt.bufPrint(&msg_buf, "Configure all {d} payload sources ({d} set)", .{ pos_count, configured }) catch "Payload sources incomplete";
                    self.setDiagnostic(msg);
                    return error.EmptyPayloadSource;
                }

                // Pre-flight the plan total before cloning sources, so a
                // refusal costs no allocations (Spec 401 §3.3).
                var counts_buf: [position_mod.MAX_POSITIONS]u64 = undefined;
                for (0..pos_count) |i| {
                    if (self.model.chain_source) |*chain| {
                        if (chain.target_position == i) {
                            counts_buf[i] = chain.count();
                            continue;
                        }
                    }
                    counts_buf[i] = slotCount(&self.model.payload_slots[i].?);
                }
                const counts = counts_buf[0..pos_count];

                const total = plan_mod.planTotal(self.model.attack_type, pos_count, counts) catch |err| {
                    if (err == error.TooManyRequests) {
                        self.setDiagnostic("Cluster bomb exceeds the 10,000,000 request cap");
                    }
                    return err;
                };

                if (self.model.attack_type == .cluster_bomb and
                    total > plan_mod.cluster_bomb_confirm_threshold and
                    !self.model.cluster_bomb_confirmed)
                {
                    var msg_buf: [96]u8 = undefined;
                    const msg = std.fmt.bufPrint(&msg_buf, "Cluster bomb will send {d} requests. Continue? [y/N]", .{total}) catch "Cluster bomb: confirm request count [y/N]";
                    if (self.model.confirmation) |old| {
                        if (old.target_raw) |r| self.model.allocator.free(r);
                        if (old.kind == .cluster_bomb_confirm) self.model.allocator.free(old.prompt);
                    }
                    self.model.confirmation = .{ .prompt = self.model.allocator.dupe(u8, msg) catch "Cluster bomb: confirm [y/N]", .kind = .cluster_bomb_confirm };
                    return error.NeedsConfirmation;
                }

                // Pitchfork lockstep truncation is a diagnostic, never a
                // refusal (Spec 401 acceptance 3).
                if (self.model.attack_type == .pitchfork) {
                    var max_count: u64 = counts[0];
                    var min_count: u64 = counts[0];
                    for (counts[1..]) |c| {
                        if (c > max_count) max_count = c;
                        if (c < min_count) min_count = c;
                    }
                    if (max_count > min_count) {
                        var msg_buf: [96]u8 = undefined;
                        const msg = std.fmt.bufPrint(&msg_buf, "Pitchfork: lists truncated to {d} requests (longest {d})", .{ min_count, max_count }) catch "Pitchfork: lists truncated to the shortest";
                        self.setDiagnostic(msg);
                    }
                }

                const slice = try self.model.allocator.alloc(payload_mod.PayloadSource, pos_count);
                var cloned: usize = 0;
                errdefer {
                    for (slice[0..cloned]) |*src| src.deinit(self.model.allocator);
                    self.model.allocator.free(slice);
                }
                for (0..pos_count) |i| {
                    slice[i] = try self.getPayloadSourceAt(self.model.allocator, i);
                    cloned += 1;
                }
                payloads_slice = slice;
            } else {
                const slice = try self.model.allocator.alloc(payload_mod.PayloadSource, 1);
                errdefer {
                    slice[0].deinit(self.model.allocator);
                    self.model.allocator.free(slice);
                }
                if (self.model.chain_source) |*chain| {
                    slice[0] = .{ .memory = try chain.values.cloneFrozen(self.model.allocator) };
                } else {
                    slice[0] = try self.getPayloadSource(self.model.allocator);
                }
                payloads_slice = slice;
            }
        }
        var payloads_owned = true;
        errdefer if (payloads_owned) {
            for (payloads_slice) |*src| src.deinit(self.model.allocator);
            self.model.allocator.free(payloads_slice);
        };

        var source_target = request_serializer.SourceTarget{
            .scheme = .http,
            .host = "",
            .port = 80,
        };
        if (self.model.source_exchange_id) |exchange_id| {
            const session = store orelse return error.ExchangeEvicted;
            const exchange = session.get(exchange_id) orelse return error.ExchangeEvicted;
            source_target = .{
                .scheme = exchange.scheme,
                .host = exchange.host,
                .port = exchange.port,
            };
        }

        var prepared = switch (request_serializer.prepareRequest(
            self.model.allocator,
            attack_template.base_request,
            source_target,
        )) {
            .ok => |request| request,
            .err => return error.InvalidHttp,
        };
        defer prepared.deinit();

        const target_host = try self.model.allocator.dupe(u8, prepared.host);
        var target = plan_mod.PreparedTarget{
            .scheme = prepared.scheme,
            .host = target_host,
            .port = prepared.port,
            .is_head = prepared.method == .HEAD,
        };
        var target_owned = true;
        errdefer if (target_owned) target.deinit(self.model.allocator);

        const attack_id = self.next_attack_id;

        var plan = try plan_mod.createPlan(
            self.model.allocator,
            attack_id,
            self.model.attack_type,
            attack_template,
            payloads_slice,
            self.model.concurrency,
            self.model.delay_ms,
            self.model.request_timeout_ms,
            target,
            &.{},
        );
        template_owned = false;
        payloads_owned = false;
        target_owned = false;
        var plan_owned = true;
        errdefer if (plan_owned) plan.deinit();
        plan.extract_pattern = self.model.extract_pattern;
        self.model.baseline_cookie_count = 0;
        if (self.cookie_jar) |jar| {
            if (self.model.cookies_enabled) {
                var cookie_count: usize = 0;
                const header = try jar.snapshotHeader(
                    self.model.allocator,
                    prepared.host,
                    prepared.origin_target,
                    prepared.scheme == .https,
                    std.time.timestamp(),
                    &cookie_count,
                );
                if (header) |hdr| {
                    if (hdr.len > 0) {
                        plan.cookie_header = hdr;
                        self.model.baseline_cookie_count = cookie_count;
                    } else {
                        self.model.allocator.free(hdr);
                    }
                }
            }
        }

        // The confirmed flag gates exactly one start; a later cluster bomb
        // must ask again.
        self.model.cluster_bomb_confirmed = false;

        const runtime = try AttackRuntime.create(self.model.allocator, plan, false);
        plan_owned = false;
        errdefer runtime.destroy();
        try runtime.start();

        if (previous_runtime) |old_runtime| old_runtime.destroy();
        self.next_attack_id += 1;
        self.model.results.deinit();
        self.model.results = ResultViewState.init(self.model.allocator);
        self.model.results.attack_id = attack_id;
        self.model.active_attack_id = attack_id;
        self.model.runtime = runtime;
        self.model.state = .preparing_baseline;
        self.model.template_dirty = false;
        self.model.config_dirty = false;
    }

    /// Spec 402 §3.2: validate and install an extract pattern at
    /// configuration time; the stored pattern is unchanged on error.
    pub fn setExtractPattern(self: *FuzzerController, pattern: []const u8) FuzzerWorkspaceError!void {
        if (self.model.state.isActive()) {
            self.setDiagnostic("Cannot configure extraction during active attack");
            return error.AttackActive;
        }
        const compiled = extract_mod.ExtractPattern.init(self.model.allocator, pattern) catch |err| {
            self.setDiagnostic(extract_mod.describeError(err));
            return err;
        };
        self.model.extract_pattern = compiled;
        if (self.model.diagnostic) |d| {
            self.model.allocator.free(d);
            self.model.diagnostic = null;
        }
    }

    pub fn clearExtractPattern(self: *FuzzerController) FuzzerWorkspaceError!void {
        if (self.model.state.isActive()) {
            self.setDiagnostic("Cannot configure extraction during active attack");
            return error.AttackActive;
        }
        self.model.extract_pattern = null;
    }

    pub fn extractMatchCount(self: *const FuzzerController) u64 {
        if (self.model.runtime) |rt| {
            return rt.counters.extract_matches.load(.acquire);
        }
        return 0;
    }

    pub fn formatChainStatus(self: *const FuzzerController, buf: []u8) []const u8 {
        if (self.model.chain_source) |*chain| {
            return std.fmt.bufPrint(buf, "Chain source: attack #{d}, {d} extracts, position {d}", .{
                chain.source_attack_id,
                chain.count(),
                chain.target_position + 1,
            }) catch "Chain source: active";
        }
        return "Chain source: none";
    }

    /// Spec 402 §3.3: promote the extracted values of the completed run
    /// into an in-memory payload source on a fresh draft from the same
    /// template. Dirty drafts require confirmation.
    pub fn startChain(self: *FuzzerController, force: bool) FuzzerWorkspaceError!void {
        if (self.model.state != .completed) {
            self.setDiagnostic("Chain start requires a completed attack");
            return error.InvalidState;
        }
        const rt = self.model.runtime orelse {
            self.setDiagnostic("Chain start requires a completed attack");
            return error.InvalidState;
        };

        if (!force and (self.model.template_dirty or self.model.config_dirty)) {
            if (self.model.confirmation) |old| {
                if (old.target_raw) |r| self.model.allocator.free(r);
                if (old.kind == .cluster_bomb_confirm) self.model.allocator.free(old.prompt);
            }
            self.model.confirmation = .{
                .prompt = "Overwrite the dirty draft with the chained attack? [y/N]",
                .kind = .chain_start,
            };
            return error.NeedsConfirmation;
        }

        const allocator = self.model.allocator;
        var temp = std.ArrayList([]u8).init(allocator);
        defer {
            for (temp.items) |item| allocator.free(item);
            temp.deinit();
        }

        const spool = rt.spool;
        const total_records = spool.records_committed;
        var record_idx: u64 = 0;
        while (record_idx < total_records and temp.items.len < model_mod.max_chain_values) : (record_idx += 1) {
            const rec = spool.readRecord(record_idx) catch |err| {
                self.setDiagnostic("Failed to read the extraction ledger");
                return err;
            };
            if (!rec.extract_present) continue;
            const value = rec.extract[0..rec.extract_length];
            const owned = try allocator.dupe(u8, value);
            temp.append(owned) catch |err| {
                allocator.free(owned);
                return err;
            };
        }

        if (temp.items.len == 0) {
            self.setDiagnostic("Chain start requires at least one extracted value");
            return error.EmptyPayloadSource;
        }

        var memory = try payload_mod.MemorySource.init(allocator, temp.items);
        errdefer memory.deinit(allocator);

        if (self.model.chain_source) |*old| {
            old.deinit(allocator);
            self.model.chain_source = null;
        }
        self.model.chain_source = .{
            .source_attack_id = rt.plan.attack_id,
            .target_position = 0,
            .values = memory,
        };

        const old_runtime = self.model.runtime;
        self.model.runtime = null;
        if (old_runtime) |r| r.destroy();

        self.model.results.deinit();
        self.model.results = ResultViewState.init(allocator);
        if (self.model.confirmation) |old| {
            if (old.target_raw) |r| allocator.free(r);
            if (old.kind == .cluster_bomb_confirm) allocator.free(old.prompt);
            self.model.confirmation = null;
        }
        self.model.active_attack_id = null;
        self.model.state = .draft;
        self.model.template_dirty = false;
        self.model.config_dirty = false;
        self.model.cluster_bomb_confirmed = false;
        self.model.baseline_cookie_count = 0;
        if (self.model.diagnostic) |d| {
            allocator.free(d);
            self.model.diagnostic = null;
        }
        if (record_idx < total_records) {
            self.setDiagnostic("Chain source capped at 100,000 extracted values");
        }
    }

    pub fn pauseAttack(self: *FuzzerController) FuzzerWorkspaceError!void {
        if (self.model.state != .running) return error.InvalidState;
        const runtime = self.model.runtime orelse return error.InvalidState;
        runtime.pause() catch return error.InvalidState;
        self.model.state = .paused;
    }

    pub fn resumeAttack(self: *FuzzerController) FuzzerWorkspaceError!void {
        if (self.model.state != .paused) return error.InvalidState;
        const runtime = self.model.runtime orelse return error.InvalidState;
        runtime.@"resume"() catch return error.InvalidState;
        self.model.state = .running;
    }

    pub fn cancelAttack(self: *FuzzerController) FuzzerWorkspaceError!void {
        if (!self.model.state.isActive()) return error.InvalidState;
        const runtime = self.model.runtime orelse return error.InvalidState;
        runtime.cancel();
        self.model.state = .cancelling;
    }

    pub fn moveResultsDown(self: *FuzzerController, count: usize) void {
        const total = self.model.results.committed_snapshot;
        if (total == 0) return;
        self.model.results.selected_view_row = @min(self.model.results.selected_view_row + count, total - 1);
        self.adjustResultsViewport(20);
    }

    pub fn moveResultsUp(self: *FuzzerController, count: usize) void {
        self.model.results.selected_view_row = self.model.results.selected_view_row -| count;
        self.adjustResultsViewport(20);
    }

    pub fn pageResultsDown(self: *FuzzerController, visible_rows: usize) void {
        const delta = @max(1, visible_rows -| 1);
        self.moveResultsDown(delta);
    }

    pub fn pageResultsUp(self: *FuzzerController, visible_rows: usize) void {
        const delta = @max(1, visible_rows -| 1);
        self.moveResultsUp(delta);
    }

    pub fn jumpResultsTop(self: *FuzzerController) void {
        self.model.results.selected_view_row = 0;
        self.model.results.top_view_row = 0;
        self.adjustResultsViewport(20);
    }

    pub fn jumpResultsBottom(self: *FuzzerController) void {
        const total = self.model.results.committed_snapshot;
        if (total > 0) {
            self.model.results.selected_view_row = total - 1;
        }
        self.adjustResultsViewport(20);
    }

    pub fn adjustResultsViewport(self: *FuzzerController, visible_rows: usize) void {
        const total = self.model.results.committed_snapshot;
        if (total == 0) {
            self.model.results.selected_view_row = 0;
            self.model.results.top_view_row = 0;
            return;
        }

        if (self.model.results.selected_view_row >= total) {
            self.model.results.selected_view_row = total - 1;
        }

        if (self.model.results.selected_view_row < self.model.results.top_view_row) {
            self.model.results.top_view_row = self.model.results.selected_view_row;
        } else if (visible_rows > 0 and self.model.results.selected_view_row >= self.model.results.top_view_row + visible_rows) {
            self.model.results.top_view_row = self.model.results.selected_view_row - visible_rows + 1;
        }

        self.checkAndRequestPage(visible_rows);
    }

    pub fn checkAndRequestPage(self: *FuzzerController, visible_rows: usize) void {
        const attack_id = self.model.active_attack_id orelse return;
        const view_gen = self.model.results.view_generation;
        const top = self.model.results.top_view_row;
        const needed_rows = @max(1, visible_rows);

        // Check current_page
        if (self.model.results.current_page) |cp| {
            if (cp.attack_id == attack_id and cp.view_generation == view_gen and
                cp.first_row <= top and top + needed_rows <= cp.first_row + cp.rows.len)
            {
                return;
            }
        }

        // Check prefetch_page
        if (self.model.results.prefetch_page) |pref| {
            if (pref.attack_id == attack_id and pref.view_generation == view_gen and
                pref.first_row <= top and top + needed_rows <= pref.first_row + pref.rows.len)
            {
                if (self.model.results.current_page) |*cur| cur.deinit(self.model.allocator);
                self.model.results.current_page = pref;
                self.model.results.prefetch_page = null;
                self.enqueuePrefetch(pref.first_row + pref.rows.len);
                return;
            }
        }

        // Not cached: enqueue page request if not pending
        if (!self.model.results.request_pending) {
            if (self.model.runtime) |rt| {
                const req_count = @min(@as(u16, 512), @as(u16, @intCast(@max(64, needed_rows))));
                _ = rt.result_service.request_channel.push(.{
                    .page = .{
                        .attack_id = attack_id,
                        .view_generation = view_gen,
                        .first_row = top,
                        .row_count = req_count,
                    },
                }) catch {};
                rt.writer_wakeup.notify();
                self.model.results.request_pending = true;
            }
        }
    }

    pub fn enqueuePrefetch(self: *FuzzerController, next_row: u64) void {
        const attack_id = self.model.active_attack_id orelse return;
        const total = self.model.results.committed_snapshot;
        if (next_row >= total) return;

        if (self.model.runtime) |rt| {
            _ = rt.result_service.request_channel.push(.{
                .page = .{
                    .attack_id = attack_id,
                    .view_generation = self.model.results.view_generation,
                    .first_row = next_row,
                    .row_count = 512,
                },
            }) catch {};
            rt.writer_wakeup.notify();
        }
    }

    pub fn tick(self: *FuzzerController) void {
        const rt = self.model.runtime orelse return;

        self.model.state = switch (@as(RuntimePhase, @enumFromInt(rt.control.phase_atomic.load(.acquire)))) {
            .baseline => .preparing_baseline,
            .running => .running,
            .paused => .paused,
            .cancelling => .cancelling,
            .completed => .completed,
            .cancelled => .cancelled,
            .failed => .failed,
        };

        self.model.results.committed_snapshot = rt.counters.committed.load(.acquire);

        while (rt.result_service.reply_channel.pop()) |reply| {
            switch (reply) {
                .page => |p| {
                    const cur_att = self.model.active_attack_id orelse 0;
                    if (p.attack_id != cur_att or p.view_generation != self.model.results.view_generation) {
                        var p_mut = p;
                        p_mut.deinit(self.model.allocator);
                        continue;
                    }

                    self.model.results.request_pending = false;

                    if (self.model.results.current_page == null or
                        (p.first_row <= self.model.results.top_view_row and
                            p.first_row + p.rows.len > self.model.results.top_view_row))
                    {
                        if (self.model.results.current_page) |*cur| cur.deinit(self.model.allocator);
                        self.model.results.current_page = p;
                        self.enqueuePrefetch(p.first_row + p.rows.len);
                    } else {
                        if (self.model.results.prefetch_page) |*pref| pref.deinit(self.model.allocator);
                        self.model.results.prefetch_page = p;
                    }
                },
                .sort_ready => |sr| {
                    if (sr.attack_id == (self.model.active_attack_id orelse 0) and
                        sr.view_generation == self.model.results.view_generation)
                    {
                        self.model.results.sort_pending = false;
                        self.model.results.sort_progress_pct = null;
                        self.model.results.sorted_prefix_count = sr.sorted_count;
                        if (self.model.results.current_page) |*cur| cur.deinit(self.model.allocator);
                        if (self.model.results.prefetch_page) |*pref| pref.deinit(self.model.allocator);
                        self.model.results.current_page = null;
                        self.model.results.prefetch_page = null;
                        self.checkAndRequestPage(20);
                    }
                },
                .sort_progress => |sp| {
                    const pct: u8 = if (sp.total > 0) @intCast(@min(100, (sp.processed * 100) / sp.total)) else 0;
                    self.model.results.sort_progress_pct = pct;
                },
                .err => |_| {
                    self.model.results.request_pending = false;
                    self.model.results.sort_pending = false;
                    self.model.results.sort_progress_pct = null;
                },
            }
        }

        if (self.model.results.current_page == null and self.model.results.committed_snapshot > 0 and !self.model.results.request_pending) {
            self.checkAndRequestPage(20);
        }
    }

    pub fn cycleSort(self: *FuzzerController) void {
        const next_key: model_mod.SortKey = switch (self.model.results.sort_key) {
            .number => .payload,
            .payload => .position,
            .position => .status,
            .status => .length,
            .length => .time,
            .time => .diff,
            .diff => .number,
        };
        self.setSort(next_key, .ascending);
    }

    pub fn triggerSortKey(self: *FuzzerController, key: model_mod.SortKey) void {
        if (self.model.results.sort_key == key) {
            const new_dir: model_mod.SortDirection = if (self.model.results.sort_direction == .ascending) .descending else .ascending;
            self.setSort(key, new_dir);
        } else {
            self.setSort(key, .ascending);
        }
    }

    pub fn setSort(self: *FuzzerController, key: model_mod.SortKey, dir: model_mod.SortDirection) void {
        self.model.results.sort_key = key;
        self.model.results.sort_direction = dir;
        self.model.results.view_generation += 1;
        self.model.results.sort_pending = true;

        if (self.model.runtime) |rt| {
            _ = rt.result_service.request_channel.push(.{
                .sort = .{
                    .attack_id = self.model.active_attack_id orelse 0,
                    .view_generation = self.model.results.view_generation,
                    .sort_key = key,
                    .sort_direction = dir,
                },
            }) catch {};
            rt.writer_wakeup.notify();
        } else {
            self.model.results.sort_pending = false;
        }
    }
};
