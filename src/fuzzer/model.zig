const std = @import("std");
const Editor = @import("../tui/editor/mod.zig").Editor;
const checkEligibility = @import("../tui/editor/mod.zig").checkEligibility;
const extract_mod = @import("extract.zig");

pub const AttackId = u64;

pub const FuzzerPane = enum {
    template,
    payload_config,
    results,

    pub fn name(self: FuzzerPane) []const u8 {
        return switch (self) {
            .template => "Template",
            .payload_config => "Payload Config",
            .results => "Results",
        };
    }
};

pub const AttackType = enum {
    sniper,
    battering_ram,
    pitchfork,
    cluster_bomb,

    pub fn label(self: AttackType) []const u8 {
        return switch (self) {
            .sniper => "Sniper",
            .battering_ram => "Battering Ram",
            .pitchfork => "Pitchfork",
            .cluster_bomb => "Cluster Bomb",
        };
    }

    /// Spec 401: pitchfork/cluster_bomb carry one payload source per
    /// position; the single-list types carry one source for all positions.
    pub fn isMultiList(self: AttackType) bool {
        return switch (self) {
            .pitchfork, .cluster_bomb => true,
            .sniper, .battering_ram => false,
        };
    }

    pub fn next(self: AttackType) AttackType {
        return switch (self) {
            .sniper => .battering_ram,
            .battering_ram => .pitchfork,
            .pitchfork => .cluster_bomb,
            .cluster_bomb => .sniper,
        };
    }

    pub fn prev(self: AttackType) AttackType {
        return switch (self) {
            .sniper => .cluster_bomb,
            .battering_ram => .sniper,
            .pitchfork => .battering_ram,
            .cluster_bomb => .pitchfork,
        };
    }
};

pub const AttackState = enum {
    draft,
    preparing_baseline,
    running,
    paused,
    cancelling,
    completed,
    cancelled,
    failed,

    pub fn label(self: AttackState) []const u8 {
        return switch (self) {
            .draft => "Draft",
            .preparing_baseline => "Preparing",
            .running => "Running",
            .paused => "Paused",
            .cancelling => "Cancelling",
            .completed => "Completed",
            .cancelled => "Cancelled",
            .failed => "Failed",
        };
    }

    pub fn isActive(self: AttackState) bool {
        return switch (self) {
            .preparing_baseline, .running, .paused, .cancelling => true,
            else => false,
        };
    }

    pub fn isTerminal(self: AttackState) bool {
        return switch (self) {
            .completed, .cancelled, .failed => true,
            else => false,
        };
    }
};

pub const position = @import("position.zig");
pub const template = @import("template.zig");
pub const Position = position.Position;
pub const CompiledTemplate = template.CompiledTemplate;
pub const TemplateError = template.TemplateError;
pub const TemplateDiagnostic = template.TemplateDiagnostic;

pub const payload_mod = @import("payload/mod.zig");
pub const plan_mod = @import("plan.zig");
pub const PayloadError = payload_mod.PayloadError;
pub const AttackError = plan_mod.AttackError;
pub const PayloadKind = payload_mod.PayloadKind;
pub const WordlistConfig = payload_mod.WordlistConfig;
pub const NumericSource = payload_mod.NumericSource;
pub const CharsetSource = payload_mod.CharsetSource;
pub const PayloadConfig = payload_mod.PayloadConfig;
pub const PayloadSource = payload_mod.PayloadSource;

pub const result_mod = @import("result.zig");
pub const result_service_mod = @import("result_service.zig");
pub const result_sort_mod = @import("result_sort.zig");

pub const ResultError = result_mod.ResultError;
pub const DisplayResult = result_mod.DisplayResult;
pub const OwnedPage = result_mod.OwnedPage;
pub const SortKey = result_sort_mod.SortKey;
pub const SortDirection = result_sort_mod.SortDirection;

pub const FuzzerWorkspaceError = error{
    NoSelectedExchange,
    ExchangeEvicted,
    RequestTruncated,
    RequestNotEditable,
    ReplacementDeclined,
    AttackActive,
    InvalidPane,
    InvalidState,
    DocumentTooLarge,
    OutOfBounds,
    /// Spec 401: the cluster-bomb total requires confirmation; the
    /// confirmation is already staged on the model.
    NeedsConfirmation,
} || TemplateError || PayloadError || AttackError || ResultError ||
    extract_mod.ExtractError || std.mem.Allocator.Error;

pub const AttackRuntime = @import("attack_runtime.zig").AttackRuntime;

pub const ResultViewState = struct {
    attack_id: ?AttackId = null,
    view_generation: u64 = 0,
    sort_key: SortKey = .number,
    sort_direction: SortDirection = .ascending,
    selected_view_row: u64 = 0,
    top_view_row: u64 = 0,
    committed_snapshot: u64 = 0,
    current_page: ?OwnedPage = null,
    prefetch_page: ?OwnedPage = null,
    request_pending: bool = false,
    sort_pending: bool = false,
    sorted_prefix_count: u64 = 0,
    sort_progress_pct: ?u8 = null,
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator) ResultViewState {
        return .{
            .attack_id = null,
            .view_generation = 0,
            .sort_key = .number,
            .sort_direction = .ascending,
            .selected_view_row = 0,
            .top_view_row = 0,
            .committed_snapshot = 0,
            .current_page = null,
            .prefetch_page = null,
            .request_pending = false,
            .sort_pending = false,
            .sorted_prefix_count = 0,
            .sort_progress_pct = null,
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *ResultViewState) void {
        if (self.current_page) |*p| p.deinit(self.allocator);
        if (self.prefetch_page) |*p| p.deinit(self.allocator);
        self.current_page = null;
        self.prefetch_page = null;
    }
};

pub const ConfirmationKind = enum {
    cancel_and_replace,
    replace_draft,
    clear_previous_results,
    /// Spec 401 §3.3: cluster bomb between the confirm threshold and the
    /// hard cap must display the exact total and be accepted explicitly.
    cluster_bomb_confirm,
    /// Spec 402 §3.3: chain start overwrites a dirty draft only on confirm.
    chain_start,
};

/// Spec 402: upper bound on chained payload values promoted from a run.
pub const max_chain_values: usize = 100_000;

pub const ChainSource = struct {
    source_attack_id: AttackId,
    /// Position slot the chained values fill (0 = first position).
    target_position: u8 = 0,
    values: payload_mod.MemorySource,

    pub fn count(self: *const ChainSource) u64 {
        return self.values.count();
    }

    pub fn deinit(self: *ChainSource, allocator: std.mem.Allocator) void {
        self.values.deinit(allocator);
    }
};

pub const Confirmation = struct {
    prompt: []const u8,
    kind: ConfirmationKind,
    target_exchange_id: ?u64 = null,
    target_raw: ?[]u8 = null,
};

pub const FuzzerModel = struct {
    allocator: std.mem.Allocator,
    editor: Editor,
    source_exchange_id: ?u64,
    template_dirty: bool,
    config_dirty: bool,
    attack_type: AttackType,
    payload_kind: PayloadKind,
    payload_config: PayloadConfig,
    /// Spec 401 §3.1: per-position sources for pitchfork/cluster_bomb.
    /// Slots are filled in position order by repeated `/payloads` commands;
    /// slot i applies to compiled position i.
    payload_slots: [position.MAX_POSITIONS]?PayloadConfig = [_]?PayloadConfig{null} ** position.MAX_POSITIONS,
    /// Set by the confirmation flow so the retried `/start` passes the
    /// cluster-bomb gate; cleared once the attack is created.
    cluster_bomb_confirmed: bool = false,
    /// Spec 402 §3.1: optional single-group extract pattern compiled at
    /// configuration time and copied into each attack plan.
    extract_pattern: ?extract_mod.ExtractPattern = null,
    /// Spec 402 §3.3: extracted values promoted from a completed run and
    /// installed as an in-memory payload source until the draft is cleared.
    chain_source: ?ChainSource = null,
    /// Spec 404: per-context cookie auto-attach toggle and the baseline
    /// cookie snapshot size captured at the last attack start.
    cookies_enabled: bool = true,
    baseline_cookie_count: usize = 0,
    concurrency: u8,
    delay_ms: u32,
    request_timeout_ms: u32,
    active_pane: FuzzerPane,
    compact_pane_index: u2,
    compiled: ?CompiledTemplate,
    state: AttackState,
    active_attack_id: ?AttackId,
    runtime: ?*AttackRuntime,
    results: ResultViewState,
    diagnostic: ?[]u8,
    confirmation: ?Confirmation,

    pub fn init(allocator: std.mem.Allocator) !FuzzerModel {
        const initial_req = "GET / HTTP/1.1\r\nHost: localhost\r\n\r\n";
        const editor = try Editor.init(allocator, initial_req, 1024 * 1024);
        return .{
            .allocator = allocator,
            .editor = editor,
            .source_exchange_id = null,
            .template_dirty = false,
            .config_dirty = false,
            .attack_type = .sniper,
            .payload_kind = .wordlist,
            .payload_config = .{ .wordlist = .{} },
            .concurrency = 10,
            .delay_ms = 0,
            .request_timeout_ms = 30_000,
            .active_pane = .template,
            .compact_pane_index = 0,
            .compiled = null,
            .state = .draft,
            .active_attack_id = null,
            .runtime = null,
            .results = ResultViewState.init(allocator),
            .diagnostic = null,
            .confirmation = null,
        };
    }

    pub fn deinit(self: *FuzzerModel) void {
        self.editor.deinit();
        if (self.compiled) |*c| c.deinit();
        self.payload_config.deinit(self.allocator);
        for (&self.payload_slots) |*slot| {
            if (slot.*) |*cfg| {
                cfg.deinit(self.allocator);
                slot.* = null;
            }
        }
        if (self.chain_source) |*chain| {
            chain.deinit(self.allocator);
            self.chain_source = null;
        }
        if (self.diagnostic) |d| self.allocator.free(d);
        self.results.deinit();
        if (self.confirmation) |conf| {
            if (conf.target_raw) |raw| {
                self.allocator.free(raw);
            }
            self.confirmation = null;
        }
        if (self.runtime) |rt| {
            rt.destroy();
            self.runtime = null;
        }
    }

    pub fn positionCount(self: *const FuzzerModel) ?usize {
        if (self.compiled) |c| {
            if (c.marked_revision == self.editor.document.revision) {
                return c.positions.len;
            }
        }
        return null;
    }

    pub fn setCompactPaneIndex(self: *FuzzerModel, idx: u2) FuzzerWorkspaceError!void {
        if (idx > 2) return error.InvalidPane;
        self.compact_pane_index = idx;
        self.active_pane = switch (idx) {
            0 => .template,
            1 => .payload_config,
            2 => .results,
            else => return error.InvalidPane,
        };
    }

    pub fn cycleCompactForward(self: *FuzzerModel) void {
        self.compact_pane_index = if (self.compact_pane_index >= 2) 0 else self.compact_pane_index + 1;
        self.active_pane = switch (self.compact_pane_index) {
            0 => .template,
            1 => .payload_config,
            2 => .results,
            else => .template,
        };
    }

    pub fn cycleCompactBackward(self: *FuzzerModel) void {
        self.compact_pane_index = if (self.compact_pane_index == 0) 2 else self.compact_pane_index - 1;
        self.active_pane = switch (self.compact_pane_index) {
            0 => .template,
            1 => .payload_config,
            2 => .results,
            else => .template,
        };
    }

    pub fn cycleFocus(self: *FuzzerModel, backwards: bool) void {
        if (backwards) {
            self.active_pane = switch (self.active_pane) {
                .template => .results,
                .payload_config => .template,
                .results => .payload_config,
            };
        } else {
            self.active_pane = switch (self.active_pane) {
                .template => .payload_config,
                .payload_config => .results,
                .results => .template,
            };
        }
        self.compact_pane_index = switch (self.active_pane) {
            .template => 0,
            .payload_config => 1,
            .results => 2,
        };
    }

    pub fn moveFocus(self: *FuzzerModel, dir: enum { left, right, up, down }) void {
        switch (self.active_pane) {
            .template => switch (dir) {
                .right => self.active_pane = .payload_config,
                .down => self.active_pane = .results,
                .left, .up => {},
            },
            .payload_config => switch (dir) {
                .left => self.active_pane = .template,
                .down => self.active_pane = .results,
                .right, .up => {},
            },
            .results => switch (dir) {
                .up => self.active_pane = .template,
                .left, .right, .down => {},
            },
        }
        self.compact_pane_index = switch (self.active_pane) {
            .template => 0,
            .payload_config => 1,
            .results => 2,
        };
    }
};
