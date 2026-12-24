const std = @import("std");
const sys = @import("../net/sys.zig");
const version_mod = @import("../version.zig");
const rule_mod = @import("rule.zig");
pub const Rule = rule_mod.Rule;
const queue_mod = @import("queue.zig");
pub const HeldQueue = queue_mod.HeldQueue;
pub const HeldRequest = queue_mod.HeldRequest;
pub const PushResult = queue_mod.PushResult;
const exchange_mod = @import("../session/exchange.zig");
pub const Outcome = exchange_mod.Outcome;

const SessionStore = @import("../session/store.zig").SessionStore;

pub const Decision = union(enum) {
    passthrough,
    held: u64, // exchange ID
};

pub const Resolution = enum {
    forward,
    drop,
    forward_all,
    timeout,
    overflow,
    disconnect,
};

pub const InterceptController = struct {
    allocator: std.mem.Allocator,
    enabled: bool,
    rules: []Rule,
    queue: HeldQueue,
    timeout_ns: ?u64,
    selected_queue_index: usize,
    /// Optional observer invoked after an entry is resolved (used by the TUI
    /// to drop held editors in the same tick; no ownership transfer).
    on_resolved: ?*const fn (ctx: ?*anyopaque, exchange_id: u64) void = null,
    on_resolved_ctx: ?*anyopaque = null,

    pub const Options = struct {
        enabled: bool = false,
        queue_capacity: usize = 100,
        timeout_ns: ?u64 = 120 * std.time.ns_per_s,
    };

    pub fn init(allocator: std.mem.Allocator, options: Options) !InterceptController {
        const queue = try HeldQueue.init(allocator, options.queue_capacity);
        return InterceptController{
            .allocator = allocator,
            .enabled = options.enabled,
            .rules = &.{},
            .queue = queue,
            .timeout_ns = options.timeout_ns,
            .selected_queue_index = 0,
        };
    }

    pub fn deinit(self: *InterceptController) void {
        for (self.rules) |*r| {
            r.deinit();
        }
        if (self.rules.len > 0) {
            self.allocator.free(self.rules);
            self.rules = &.{};
        }
        self.queue.deinit();
    }

    /// Spec 506 §7.2 (BUG-28): translate `[[intercept.rules]]` from the config
    /// model into owned controller rules. Rule.init clones every field, so
    /// the config may be freed afterwards. Empty host/path mean "match any".
    pub fn rulesFromConfig(
        allocator: std.mem.Allocator,
        cfg_rules: []const @import("../config/model.zig").InterceptRuleConfig,
    ) ![]Rule {
        const MethodT = @import("../http/types.zig").Method;
        const out = try allocator.alloc(Rule, cfg_rules.len);
        var n: usize = 0;
        errdefer {
            for (out[0..n]) |*r| r.deinit();
            allocator.free(out);
        }

        for (cfg_rules, 0..) |*rc, i| {
            var methods_buf: [16]MethodT = undefined;
            var methods_len: usize = 0;
            for (rc.methods) |m| {
                if (methods_len < methods_buf.len) {
                    methods_buf[methods_len] = MethodT.fromSlice(m);
                    methods_len += 1;
                }
            }

            const host_opt: ?[]const u8 = if (rc.host.len > 0) rc.host else null;
            const path_opt: ?[]const u8 = if (rc.path.len > 0) rc.path else null;
            const ct_opt: ?[]const u8 = if (rc.content_types.len > 0) rc.content_types[0] else null;

            var name_buf: [32]u8 = undefined;
            const name = std.fmt.bufPrint(&name_buf, "rule-{d}", .{i}) catch "rule";

            out[i] = try Rule.init(
                allocator,
                name,
                rc.enabled,
                host_opt,
                path_opt,
                methods_buf[0..methods_len],
                ct_opt,
            );
            n += 1;
        }

        return out;
    }

    pub fn setRules(self: *InterceptController, new_rules: []const Rule) !void {
        for (self.rules) |*r| {
            r.deinit();
        }
        if (self.rules.len > 0) {
            self.allocator.free(self.rules);
        }

        const cloned = try self.allocator.alloc(Rule, new_rules.len);
        var cloned_count: usize = 0;
        errdefer {
            for (cloned[0..cloned_count]) |*c| {
                c.deinit();
            }
            self.allocator.free(cloned);
        }

        for (new_rules, 0..) |*r, i| {
            cloned[i] = try r.clone(self.allocator);
            cloned_count += 1;
        }

        self.rules = cloned;
    }

    pub fn evaluate(
        self: *const InterceptController,
        host: []const u8,
        path: []const u8,
        method: []const u8,
        content_type: ?[]const u8,
    ) ?usize {
        if (!self.enabled) return null;
        if (std.mem.eql(u8, method, "CONNECT")) return null;

        if (self.rules.len == 0) {
            // If interception is enabled and the rule list is empty, every non-CONNECT request matches.
            return 0;
        }

        for (self.rules, 0..) |*rule, i| {
            if (rule.matches(host, path, method, content_type)) {
                return i;
            }
        }

        return null;
    }

    pub fn resolveEntry(
        self: *InterceptController,
        entry: HeldRequest,
        resolution: Resolution,
        listener: anytype,
        session_store: ?*SessionStore,
        event_ring: anytype,
    ) void {
        self.resolveEntryWithPrepared(entry, null, resolution, listener, session_store, event_ring);
    }

    pub fn resolveEntryWithPrepared(
        self: *InterceptController,
        entry: HeldRequest,
        prepared: ?@import("../http/editable_request.zig").PreparedRequest,
        resolution: Resolution,
        listener: anytype,
        session_store: ?*SessionStore,
        event_ring: anytype,
    ) void {
        const resolved_exchange_id = entry.request.exchange_id;
        switch (resolution) {
            .forward, .forward_all, .timeout, .overflow => {
                const conn_opt = listener.findConnectionById(entry.request.connection_id);
                if (conn_opt) |conn| {
                    if (prepared) |p| {
                        conn.prepared_request = p;
                    }
                    conn.pending_request = entry.request;
                    conn.state = .queued_for_upstream;
                    listener.@"resume"(conn) catch |err| {
                        std.log.err("Failed to resume connection #{d}: {}", .{ conn.id, err });
                    };

                    const outcome: Outcome = if (resolution == .timeout) .timed_out else .forwarded;
                    if (session_store) |store| {
                        store.setOutcome(entry.request.exchange_id, outcome) catch {};
                    }

                    var ev = entry.original_event;
                    ev.state = if (resolution == .timeout) .timed_out else .forwarded;
                    event_ring.publish(ev);

                    // Spec 506 §3.6 (BUG-28): keep the connection's event in
                    // sync so the final history row reflects the resolution
                    // instead of republishing `.intercepted` at completion.
                    if (conn.has_current_event and conn.current_event.id == entry.original_event.id) {
                        conn.current_event.state = ev.state;
                    }
                } else {
                    if (session_store) |store| {
                        store.setError(entry.request.exchange_id, "connection not found") catch {};
                    }
                    var ev = entry.original_event;
                    ev.state = .failed;
                    event_ring.publish(ev);

                    if (prepared) |p| {
                        var mut_p = p;
                        mut_p.deinit();
                    }
                    var mut_entry = entry;
                    mut_entry.deinit();
                }
            },
            .drop => {
                if (prepared) |p| {
                    var mut_p = p;
                    mut_p.deinit();
                }
                const drop_response =
                    "HTTP/1.1 502 Bad Gateway\r\n" ++
                    "Server: " ++ version_mod.server_token ++ "\r\n" ++
                    "Content-Type: text/plain; charset=utf-8\r\n" ++
                    "Content-Length: 26\r\n" ++
                    "Connection: close\r\n" ++
                    "\r\n" ++
                    "Request dropped by Charon\n";

                const conn_opt = listener.findConnectionById(entry.request.connection_id);
                if (conn_opt) |conn| {
                    if (conn.is_tls and conn.tls_client_ctx != null) {
                        const s = @import("../tls/mod.zig").TlsStream{
                            .ctx = conn.tls_client_ctx.?,
                            .fd = conn.client_fd,
                        };
                        _ = s.write(drop_response) catch {};
                    } else if (conn.client_fd >= 0) {
                        _ = sys.write(conn.client_fd, drop_response) catch {};
                    }
                    listener.closeConnection(conn);
                }

                if (session_store) |store| {
                    store.setOutcome(entry.request.exchange_id, .dropped) catch {};
                }
                var ev = entry.original_event;
                ev.state = .dropped;
                ev.status = 502;
                event_ring.publish(ev);

                var mut_entry = entry;
                mut_entry.deinit();
            },
            .disconnect => {
                if (session_store) |store| {
                    store.setError(entry.request.exchange_id, "client disconnected") catch {};
                }
                var ev = entry.original_event;
                ev.state = .failed;
                event_ring.publish(ev);

                var mut_entry = entry;
                mut_entry.deinit();
            },
        }
        if (self.on_resolved) |cb| cb(self.on_resolved_ctx, resolved_exchange_id);
    }

    pub fn forwardHeld(
        self: *InterceptController,
        listener: anytype,
        session_store: ?*SessionStore,
        event_ring: anytype,
    ) bool {
        return self.forwardHeldWithPrepared(null, listener, session_store, event_ring);
    }

    pub fn forwardHeldWithPrepared(
        self: *InterceptController,
        prepared: ?@import("../http/editable_request.zig").PreparedRequest,
        listener: anytype,
        session_store: ?*SessionStore,
        event_ring: anytype,
    ) bool {
        if (self.queue.len == 0) return false;
        self.clampSelection();

        const held_ptr = self.queue.peek(self.selected_queue_index) orelse return false;
        const exchange_id = held_ptr.request.exchange_id;
        const entry = self.queue.removeByExchangeId(exchange_id) orelse return false;

        self.resolveEntryWithPrepared(entry, prepared, .forward, listener, session_store, event_ring);

        self.clampSelection();
        return true;
    }

    pub fn dropHeld(
        self: *InterceptController,
        listener: anytype,
        session_store: ?*SessionStore,
        event_ring: anytype,
    ) bool {
        if (self.queue.len == 0) return false;
        self.clampSelection();

        const held_ptr = self.queue.peek(self.selected_queue_index) orelse return false;
        const exchange_id = held_ptr.request.exchange_id;
        const entry = self.queue.removeByExchangeId(exchange_id) orelse return false;

        self.resolveEntry(entry, .drop, listener, session_store, event_ring);

        self.clampSelection();
        return true;
    }

    pub fn forwardAll(
        self: *InterceptController,
        listener: anytype,
        session_store: ?*SessionStore,
        event_ring: anytype,
    ) usize {
        var count: usize = 0;
        while (self.queue.popFront()) |entry| {
            self.resolveEntry(entry, .forward_all, listener, session_store, event_ring);
            count += 1;
        }
        self.selected_queue_index = 0;
        return count;
    }

    pub fn toggle(
        self: *InterceptController,
        listener: anytype,
        session_store: ?*SessionStore,
        event_ring: anytype,
    ) bool {
        if (self.enabled) {
            self.enabled = false;
            _ = self.forwardAll(listener, session_store, event_ring);
            return false;
        } else {
            self.enabled = true;
            return true;
        }
    }

    pub fn sweepExpired(
        self: *InterceptController,
        now_ns: i128,
        listener: anytype,
        session_store: ?*SessionStore,
        event_ring: anytype,
    ) usize {
        var count: usize = 0;
        while (self.queue.len > 0) {
            const first = self.queue.peek(0) orelse break;
            if (first.deadline_ns) |dl| {
                if (dl <= now_ns) {
                    const entry = self.queue.popFront().?;
                    self.resolveEntry(entry, .timeout, listener, session_store, event_ring);
                    count += 1;
                    continue;
                }
            }
            break;
        }

        self.clampSelection();
        return count;
    }

    pub fn getRemainingTimeoutSeconds(self: *const InterceptController, now_ns: i128) ?u64 {
        if (self.queue.len == 0) return null;
        const idx = @min(self.selected_queue_index, self.queue.len - 1);
        const entry = self.queue.peek(idx) orelse return null;
        const dl = entry.deadline_ns orelse return null;
        if (dl > now_ns) {
            const rem_ns = dl - now_ns;
            return @intCast(@divTrunc(rem_ns + std.time.ns_per_s - 1, std.time.ns_per_s));
        } else {
            return 0;
        }
    }

    /// Read-only view of one held queue entry for TUI rendering.
    pub const HeldRequestView = struct {
        exchange_id: u64,
        method: []const u8,
        host: []const u8,
        path: []const u8,
        req_body_len: u64,
        remaining_ns: ?i128,
    };

    pub fn heldCount(self: *const InterceptController) usize {
        return self.queue.len;
    }

    pub fn heldAt(self: *const InterceptController, index: usize) ?HeldRequestView {
        return self.heldAtAt(index, std.time.nanoTimestamp());
    }

    pub fn heldAtAt(self: *const InterceptController, index: usize, now_ns: i128) ?HeldRequestView {
        const entry = self.queue.peek(index) orelse return null;
        const remaining: ?i128 = if (entry.deadline_ns) |dl| dl - now_ns else null;
        return .{
            .exchange_id = entry.request.exchange_id,
            .method = entry.original_event.getMethod(),
            .host = entry.original_event.getHost(),
            .path = entry.original_event.getPath(),
            .req_body_len = entry.original_event.req_body_len,
            .remaining_ns = remaining,
        };
    }

    /// Remove the held request owned by a client connection that went away,
    /// reporting the failed exchange through the normal resolution path.
    pub fn removeDisconnectedByConnectionId(
        self: *InterceptController,
        connection_id: u64,
        listener: anytype,
        session_store: ?*SessionStore,
        event_ring: anytype,
    ) bool {
        var removed_any = false;
        while (true) {
            var exchange_id: ?u64 = null;
            var i: usize = 0;
            while (i < self.queue.len) : (i += 1) {
                const entry = self.queue.peek(i) orelse break;
                if (entry.request.connection_id == connection_id) {
                    exchange_id = entry.request.exchange_id;
                    break;
                }
            }
            const ex_id = exchange_id orelse break;
            const entry = self.queue.removeByExchangeId(ex_id) orelse break;
            self.resolveEntry(entry, .disconnect, listener, session_store, event_ring);
            removed_any = true;
        }
        if (removed_any) self.clampSelection();
        return removed_any;
    }

    /// Keeps the selected queue position inside the live queue after any shrink.
    pub fn clampSelection(self: *InterceptController) void {
        if (self.queue.len == 0) {
            self.selected_queue_index = 0;
        } else if (self.selected_queue_index >= self.queue.len) {
            self.selected_queue_index = self.queue.len - 1;
        }
    }
};

/// Connects the listener's peer-disconnect hook to the intercept queue.
pub fn DisconnectBridge(comptime EventRing: type) type {
    return struct {
        const Self = @This();

        controller: *InterceptController,
        listener: *@import("../net/listener.zig").TcpListener,
        session_store: ?*SessionStore,
        event_ring: *EventRing,

        pub fn onDisconnect(ctx: ?*anyopaque, connection_id: u64) void {
            const raw = ctx orelse return;
            const self: *Self = @ptrCast(@alignCast(raw));
            _ = self.controller.removeDisconnectedByConnectionId(
                connection_id,
                self.listener,
                self.session_store,
                self.event_ring,
            );
        }
    };
}
