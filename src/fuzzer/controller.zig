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

    pub fn init(allocator: std.mem.Allocator) !FuzzerController {
        const model = try FuzzerModel.init(allocator);
        return .{
            .allocator = allocator,
            .model = model,
            .selected_field = 0,
            .next_attack_id = 1,
        };
    }

    pub fn deinit(self: *FuzzerController) void {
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
                self.model.payload_kind = switch (self.model.payload_kind) {
                    .wordlist => .numeric_range,
                    .numeric_range => .charset,
                    .charset => .wordlist,
                };
                self.model.config_dirty = true;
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
                self.model.payload_kind = switch (self.model.payload_kind) {
                    .wordlist => .charset,
                    .numeric_range => .wordlist,
                    .charset => .numeric_range,
                };
                self.model.config_dirty = true;
            },
            else => {},
        }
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
        if (self.model.state.isActive()) return error.AttackActive;
        if (self.model.state.isTerminal()) {
            if (!try self.beforeConfigOrTemplateEdit()) return;
        }
        const duped = try self.model.allocator.dupe(u8, path);
        if (self.model.payload_config.wordlist.path) |p| {
            self.model.allocator.free(p);
        }
        self.model.payload_config.wordlist.path = duped;
        self.model.config_dirty = true;
    }

    pub fn startAttack(self: *FuzzerController) FuzzerWorkspaceError!void {
        if (self.model.state.isActive()) return error.InvalidState;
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
        self.model.state = .paused;
    }

    pub fn resumeAttack(self: *FuzzerController) FuzzerWorkspaceError!void {
        if (self.model.state != .paused) return error.InvalidState;
        self.model.state = .running;
    }

    pub fn cancelAttack(self: *FuzzerController) FuzzerWorkspaceError!void {
        if (!self.model.state.isActive()) return error.InvalidState;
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
