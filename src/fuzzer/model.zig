const std = @import("std");
const Editor = @import("../tui/editor/mod.zig").Editor;
const checkEligibility = @import("../tui/editor/mod.zig").checkEligibility;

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

    pub fn label(self: AttackType) []const u8 {
        return switch (self) {
            .sniper => "Sniper",
            .battering_ram => "Battering Ram",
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

pub const PayloadKind = enum {
    wordlist,
    numeric_range,
    charset,

    pub fn label(self: PayloadKind) []const u8 {
        return switch (self) {
            .wordlist => "Wordlist",
            .numeric_range => "Numeric Range",
            .charset => "Character Set",
        };
    }
};

pub const TemplateError = error{
    InvalidUtf8,
    InvalidHttp,
    UnclosedMarker,
    MarkerForbiddenHere,
    TooManyPositions,
    NoPositions,
    StaleRevision,
    InvalidReplacementOrder,
    InvalidPositionIndex,
    PayloadContainsNul,
    GeneratedRequestTooLarge,
    SizeOverflow,
};

pub const PayloadError = error{
    EmptySource,
    InvalidUtf8,
    ContainsNul,
    PayloadTooLong,
    TooManyPayloads,
    FileTooLarge,
    FileChanged,
    InvalidRange,
    RangeOverflow,
    EmptyCharset,
    DuplicateCharacter,
    InvalidLength,
    UnsupportedFileType,
    IndexCorrupt,
};

pub const AttackError = error{
    InvalidState,
    NoPositions,
    EmptyPayloadSource,
    TooManyRequests,
    CountOverflow,
    WorkerSpawnFailed,
    QueueClosed,
    AttackIdExhausted,
};

pub const ResultError = error{
    ResultSpoolCorrupt,
    ResultSpoolFull,
    DuplicateOrdinal,
    WrongAttack,
    InvalidRecord,
    InvalidPage,
    StaleGeneration,
    SortCancelled,
    SortFailed,
    ChannelFull,
};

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
} || TemplateError || PayloadError || AttackError || ResultError ||
    std.mem.Allocator.Error;

pub const Position = struct {
    index: u8,
    start: u32,
    end: u32,
    original: []const u8,
};

pub const CompiledTemplate = struct {
    allocator: std.mem.Allocator,
    marked_revision: u64 = 0,
    base_request: []u8,
    positions: []Position,

    pub fn deinit(self: *CompiledTemplate) void {
        self.allocator.free(self.base_request);
        self.allocator.free(self.positions);
    }
};

pub const WordlistConfig = struct {
    path: ?[]u8 = null,
};

pub const NumericSource = struct {
    start: i64 = 0,
    end: i64 = 100,
    step: i64 = 1,
};

pub const CharsetSource = struct {
    charset: []const u8 = "abcdefghijklmnopqrstuvwxyz",
    min_len: usize = 1,
    max_len: usize = 3,
};

pub const PayloadConfig = union(PayloadKind) {
    wordlist: WordlistConfig,
    numeric_range: NumericSource,
    charset: CharsetSource,

    pub fn deinit(self: *PayloadConfig, allocator: std.mem.Allocator) void {
        switch (self.*) {
            .wordlist => |*wl| {
                if (wl.path) |p| allocator.free(p);
                wl.path = null;
            },
            else => {},
        }
    }
};

pub const AttackRuntime = struct {
    // Stage 303 will populate runtime
    state: AttackState = .draft,
};

pub const SortKey = enum {
    ordinal,
    payload,
    status,
    length,
    time,
};

pub const SortDirection = enum {
    ascending,
    descending,
};

pub const DisplayResult = struct {
    ordinal: u64,
    payload: []const u8,
    status: ?u16,
    length: ?u64,
    time_ms: u64,
};

pub const OwnedPage = struct {
    attack_id: AttackId,
    view_generation: u64,
    first_row: u64,
    rows: []DisplayResult,

    pub fn deinit(self: *OwnedPage, allocator: std.mem.Allocator) void {
        allocator.free(self.rows);
    }
};

pub const ResultViewState = struct {
    allocator: std.mem.Allocator,
    view_generation: u64 = 0,
    sort_key: SortKey = .ordinal,
    sort_direction: SortDirection = .ascending,
    selected_view_row: u64 = 0,
    top_view_row: u64 = 0,
    committed_snapshot: u64 = 0,
    current_page: ?OwnedPage = null,
    prefetch_page: ?OwnedPage = null,
    request_pending: bool = false,
    sort_pending: bool = false,

    pub fn init(allocator: std.mem.Allocator) ResultViewState {
        return .{ .allocator = allocator };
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
        if (self.diagnostic) |d| self.allocator.free(d);
        self.results.deinit();
        if (self.confirmation) |conf| {
            if (conf.target_raw) |raw| {
                self.allocator.free(raw);
            }
            self.confirmation = null;
        }
        if (self.runtime) |rt| {
            self.allocator.destroy(rt);
            self.runtime = null;
        }
    }

    pub fn positionCount(self: *const FuzzerModel) usize {
        if (self.compiled) |*c| {
            return c.positions.len;
        }
        // Count U+00A7 (§: 0xC2 0xA7) marker pairs in editor buffer
        var count: usize = 0;
        var in_pos = false;
        const buf = &self.editor.document.buffer;
        var i: usize = 0;
        const total = buf.len();
        while (i < total) {
            if (i + 1 < total and buf.byteAt(i) == 0xC2 and buf.byteAt(i + 1) == 0xA7) {
                // Check if escaped §§ (0xC2 0xA7 0xC2 0xA7)
                if (i + 3 < total and buf.byteAt(i + 2) == 0xC2 and buf.byteAt(i + 3) == 0xA7) {
                    i += 4;
                    continue;
                }
                if (!in_pos) {
                    in_pos = true;
                } else {
                    in_pos = false;
                    count += 1;
                }
                i += 2;
            } else {
                i += 1;
            }
        }
        return count;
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
