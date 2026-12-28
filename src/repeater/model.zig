const std = @import("std");
const Editor = @import("../tui/editor/mod.zig").Editor;
const diff = @import("diff.zig");

pub const RepeaterTabId = u32;
pub const max_tabs: usize = 32;
pub const default_max_tabs: usize = 8;
pub const max_history_per_tab: usize = 50;
pub const max_response_bytes: usize = 10 * 1024 * 1024;
pub const send_timeout_ns: u64 = 30 * std.time.ns_per_s;

pub const SendState = enum {
    idle,
    resolving,
    connecting,
    tls_handshake,
    writing,
    reading,
    complete,
    failed,

    pub fn toUppercase(self: SendState) []const u8 {
        return switch (self) {
            .idle => "IDLE",
            .resolving => "RESOLVING",
            .connecting => "CONNECTING",
            .tls_handshake => "TLS_HANDSHAKE",
            .writing => "WRITING",
            .reading => "READING",
            .complete => "COMPLETE",
            .failed => "FAILED",
        };
    }
};

pub const ResponseRecord = struct {
    raw: []u8,
    received_at_ns: i128,
    duration_ns: u64,
    truncated: bool,
    status: ?u16 = null,

    pub fn clone(self: *const ResponseRecord, allocator: std.mem.Allocator) !ResponseRecord {
        const copy = try allocator.dupe(u8, self.raw);
        return ResponseRecord{
            .raw = copy,
            .received_at_ns = self.received_at_ns,
            .duration_ns = self.duration_ns,
            .truncated = self.truncated,
            .status = self.status,
        };
    }

    pub fn deinit(self: *ResponseRecord, allocator: std.mem.Allocator) void {
        allocator.free(self.raw);
        self.raw = &.{};
    }
};

pub const SendRecord = struct {
    request_raw: []u8,
    response: ?ResponseRecord,
    started_at_ns: i128,
    error_message: ?[]u8,

    pub fn clone(self: *const SendRecord, allocator: std.mem.Allocator) !SendRecord {
        const req_copy = try allocator.dupe(u8, self.request_raw);
        errdefer allocator.free(req_copy);

        const resp_copy = if (self.response) |*resp| try resp.clone(allocator) else null;
        errdefer if (resp_copy) |*r| {
            var mut_r = r.*;
            mut_r.deinit(allocator);
        };

        const err_copy = if (self.error_message) |msg| try allocator.dupe(u8, msg) else null;

        return SendRecord{
            .request_raw = req_copy,
            .response = resp_copy,
            .started_at_ns = self.started_at_ns,
            .error_message = err_copy,
        };
    }

    pub fn deinit(self: *SendRecord, allocator: std.mem.Allocator) void {
        allocator.free(self.request_raw);
        self.request_raw = &.{};
        if (self.response) |*resp| {
            resp.deinit(allocator);
            self.response = null;
        }
        if (self.error_message) |msg| {
            allocator.free(msg);
            self.error_message = null;
        }
    }
};

pub const RepeaterTab = struct {
    allocator: std.mem.Allocator,
    id: RepeaterTabId,
    editor: Editor,
    source_exchange_id: ?u64,
    /// Spec 510 §9.1 (BUG-30): the captured exchange's scheme and port drive
    /// replays. Before Stage 500 every send hardcoded HTTP to 127.0.0.1:80,
    /// downgrading cloned HTTPS requests to plaintext.
    source_scheme: @import("../http/owned_request.zig").Scheme = .http,
    source_port: u16 = 80,
    state: SendState,
    generation: u32,
    dirty: bool,
    response: ?ResponseRecord,
    /// Bumped whenever the tab's displayed response changes (completion or
    /// history load) so the App refreshes decoded/badge state even though the
    /// request generation does not change at response arrival.
    response_revision: u64 = 0,
    history: std.ArrayListUnmanaged(SendRecord),
    history_open: bool,
    history_selection: usize,
    /// Spec 403: active response diff. Owned copies of the two compared
    /// responses (display indices are newest-first, matching /history);
    /// null when the diff view is closed.
    diff_pair: ?DiffPair = null,
    /// Spec 404: per-tab cookie auto-attach toggle (default on when the jar
    /// is enabled). Manual Cookie headers always win during merge.
    cookies_enabled: bool = true,
    /// Spec 405: import curl flag mappings. `upstream_verify` false maps
    /// -k/--insecure (verification override); `follow_redirects` maps -L.
    upstream_verify: bool = true,
    follow_redirects: bool = false,
    /// Repeater `/render` toggle: format structured response bodies
    /// (JSON/markup/form) and keep syntax highlighting + wrapping enabled.
    render_mode: bool = false,

    pub const DiffPair = struct {
        raw_a: []u8,
        raw_b: []u8,
        status_a: u16,
        status_b: u16,
        size_a: usize,
        size_b: usize,
        dur_a_ns: u64,
        dur_b_ns: u64,
        stale: bool,
        /// Side-by-side rows built once when the diff opens; the render
        /// loop never allocates or diffs.
        view: diff.DiffView,
        /// Display row at the top of the diff viewport.
        scroll: usize = 0,
        /// Index of the edit block navigation is parked on.
        block: usize = 0,

        pub fn deinit(self: *DiffPair, allocator: std.mem.Allocator) void {
            self.view.deinit(allocator);
            allocator.free(self.raw_a);
            allocator.free(self.raw_b);
            self.raw_a = &.{};
            self.raw_b = &.{};
        }
    };

    pub fn deinit(self: *RepeaterTab) void {
        self.editor.deinit();
        if (self.response) |*resp| {
            resp.deinit(self.allocator);
            self.response = null;
        }
        if (self.diff_pair) |*dp| {
            dp.deinit(self.allocator);
            self.diff_pair = null;
        }
        for (self.history.items) |*rec| {
            rec.deinit(self.allocator);
        }
        self.history.deinit(self.allocator);
    }

    pub fn addHistory(self: *RepeaterTab, record: SendRecord) !void {
        if (self.history.items.len >= max_history_per_tab) {
            var oldest = self.history.orderedRemove(0);
            oldest.deinit(self.allocator);
        }
        try self.history.append(self.allocator, record);
    }
};
