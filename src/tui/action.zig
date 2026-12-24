const std = @import("std");
const Tab = @import("tab_bar.zig").Tab;

pub const ActionId = enum {
    workspace_dashboard,
    workspace_proxy,
    workspace_repeater,
    workspace_fuzzer,
    workspace_settings,
    focus_next_pane,
    intercept_toggle,
    intercept_forward,
    intercept_drop,
    intercept_forward_all,
    intercept_edit,
    intercept_edit_reset,
    intercept_previous,
    intercept_next,
    proxy_open_repeater,
    proxy_history,
    proxy_find,
    proxy_filter,
    proxy_scope,
    repeater_send,
    repeater_new,
    repeater_history,
    repeater_pretty,
    repeater_diff,
    repeater_redirects,
    repeater_previous,
    repeater_next,
    repeater_close,
    app_quit,
    export_write,
    config_set,
    global_filter,
    scope_add,
    scope_remove,
    scope_list,
    scope_clear,
    sessions_clear,
    proxy_port,
    theme_select,
    export_har,
    export_jsonl,
    help,
    /// Spec 507: `:docs [topic]` opens the Docs workspace tab; `:docs close`
    /// closes it and returns to the previous workspace.
    docs_open,
    docs_close,
    ca_install,
    ca_regen,
    yank,
    toggle_raw,

    // Fuzzer actions (Spec 301 Section 7)
    fuzzer_open_from_proxy,
    fuzzer_mark_position,
    fuzzer_clear_positions,
    fuzzer_validate_positions,
    fuzzer_load_wordlist,
    fuzzer_start,
    fuzzer_pause,
    fuzzer_resume,
    fuzzer_cancel,
    fuzzer_sort,
    /// Spec 402: response extraction pattern + chained attack.
    fuzzer_extract,
    fuzzer_chain_start,
    fuzzer_chain_status,
    /// Spec 404: cookie jar controls.
    cookies,
    cookies_clear,
    /// Spec 405: HAR/curl session import.
    import_har,
    import_curl,
    import_confirm,
};

pub const LocatedArg = @import("../located_arg.zig").LocatedArg;
const AttackState = @import("../attack_state.zig").AttackState;

pub const ActionRequest = struct {
    id: ActionId,
    args: []const []const u8 = &.{},
    located_args: []const LocatedArg = &.{},
};

pub const ActionContext = struct {
    workspace: Tab,
    is_response_pane: bool = false,
    held_queue_len: usize = 0,
    has_held_request: bool = false,
    held_request_editable: bool = false,
    /// Spec 506 §3.6: the intercept toggle's label must derive from the
    /// controller's enabled state, not from queue occupancy, or the bar says
    /// "Intercept: off" right after enabling.
    intercept_enabled: bool = false,
    has_captured_request: bool = false,
    repeater_successful_sends: usize = 0,
    repeater_has_dirty_tabs: bool = false,
    fuzzer_state: AttackState = .draft,
    filter_active: bool = false,
    filter_term_count: usize = 0,
    scope_include_count: usize = 0,
    scope_exclude_count: usize = 0,
};

pub const Confirmation = struct {
    prompt: []const u8,
    action: ActionId,
    args: [2][256]u8 = undefined,
    args_lens: [2]usize = .{ 0, 0 },
    args_count: usize = 0,

    pub fn setArg(self: *Confirmation, idx: usize, arg: []const u8) void {
        if (idx >= 2) return;
        const len = @min(arg.len, 256);
        @memcpy(self.args[idx][0..len], arg[0..len]);
        self.args_lens[idx] = len;
        if (idx >= self.args_count) {
            self.args_count = idx + 1;
        }
    }

    pub fn getArg(self: *const Confirmation, idx: usize) ?[]const u8 {
        if (idx >= self.args_count) return null;
        return self.args[idx][0..self.args_lens[idx]];
    }
};

pub const Diagnostic = struct {
    message: []const u8,
    offset: ?usize = null,
};

pub const CommandResult = union(enum) {
    ok: []const u8,
    needs_confirmation: Confirmation,
    err: Diagnostic,
};
