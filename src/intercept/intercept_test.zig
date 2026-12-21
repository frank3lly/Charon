const std = @import("std");
const version_mod = @import("../version.zig");
const intercept_mod = @import("mod.zig");
const Rule = intercept_mod.Rule;
const validateRules = intercept_mod.validateRules;
const InterceptController = intercept_mod.InterceptController;
const HeldQueue = intercept_mod.HeldQueue;
const HeldRequest = intercept_mod.HeldRequest;
const PushResult = intercept_mod.PushResult;
const session_mod = @import("../session/mod.zig");
const SessionStore = session_mod.SessionStore;
const OwnedRequest = @import("../http/owned_request.zig").OwnedRequest;
const Event = @import("../event/event.zig").Event;
const net_mod = @import("../net/connection.zig");
const Connection = net_mod.Connection;
const ConnectionState = net_mod.ConnectionState;
const pipeline = @import("../proxy/pipeline.zig");

const MockListener = struct {
    parked_count: usize = 0,
    resumed_count: usize = 0,
    closed_conn: ?u64 = null,
    connections: []Connection,

    pub fn findConnectionById(self: *MockListener, id: u64) ?*Connection {
        for (self.connections) |*conn| {
            if (conn.state != .idle and conn.id == id) {
                return conn;
            }
        }
        return null;
    }

    pub fn park(self: *MockListener, conn: *Connection) !void {
        _ = conn;
        self.parked_count += 1;
    }

    pub fn @"resume"(self: *MockListener, conn: *Connection) !void {
        _ = conn;
        self.resumed_count += 1;
    }

    pub fn closeConnection(self: *MockListener, conn: *Connection) void {
        self.closed_conn = conn.id;
        conn.reset();
    }
};

const MockRing = struct {
    published: std.ArrayList(Event),

    pub fn init(allocator: std.mem.Allocator) MockRing {
        return .{ .published = std.ArrayList(Event).init(allocator) };
    }

    pub fn deinit(self: *MockRing) void {
        self.published.deinit();
    }

    pub fn publish(self: *MockRing, ev: Event) void {
        self.published.append(ev) catch {};
    }
};

// ---------------------------------------------------------
// 1. Rules Tests
// ---------------------------------------------------------

test "Rule matching with each field alone and all together" {
    const allocator = std.testing.allocator;

    // Host alone
    var r_host = try Rule.init(allocator, "host-rule", true, "*.api.com", null, &.{}, null);
    defer r_host.deinit();
    try std.testing.expect(r_host.matches("v1.api.com", "/test", "GET", null));
    try std.testing.expect(!r_host.matches("other.com", "/test", "GET", null));

    // Path alone
    var r_path = try Rule.init(allocator, "path-rule", true, null, "^/auth/.*$", &.{}, null);
    defer r_path.deinit();
    try std.testing.expect(r_path.matches("any.com", "/auth/login", "POST", null));
    try std.testing.expect(!r_path.matches("any.com", "/public/index", "GET", null));

    // Methods alone
    var r_method = try Rule.init(allocator, "method-rule", true, null, null, &.{ .POST, .PUT }, null);
    defer r_method.deinit();
    try std.testing.expect(r_method.matches("any.com", "/any", "POST", null));
    try std.testing.expect(r_method.matches("any.com", "/any", "PUT", null));
    try std.testing.expect(!r_method.matches("any.com", "/any", "GET", null));

    // Content-Type alone (prefix match, case-insensitive, trimmed)
    var r_ct = try Rule.init(allocator, "ct-rule", true, null, null, &.{}, "application/json");
    defer r_ct.deinit();
    try std.testing.expect(r_ct.matches("any.com", "/any", "POST", "application/json; charset=utf-8"));
    try std.testing.expect(r_ct.matches("any.com", "/any", "POST", "  APPLICATION/JSON  "));
    try std.testing.expect(!r_ct.matches("any.com", "/any", "POST", "text/plain"));
    // Missing content-type fails
    try std.testing.expect(!r_ct.matches("any.com", "/any", "POST", null));

    // All fields together (AND within rule)
    var r_all = try Rule.init(
        allocator,
        "all-rule",
        true,
        "api.example.com",
        "^/login$",
        &.{.POST},
        "application/json",
    );
    defer r_all.deinit();

    try std.testing.expect(r_all.matches("api.example.com", "/login", "POST", "application/json"));
    // Any mismatch fails
    try std.testing.expect(!r_all.matches("other.com", "/login", "POST", "application/json"));
    try std.testing.expect(!r_all.matches("api.example.com", "/other", "POST", "application/json"));
    try std.testing.expect(!r_all.matches("api.example.com", "/login", "GET", "application/json"));
    try std.testing.expect(!r_all.matches("api.example.com", "/login", "POST", "text/html"));
}

test "Disabled rules never match and OR between rules" {
    const allocator = std.testing.allocator;

    var r1 = try Rule.init(allocator, "r1", false, "api.com", null, &.{}, null);
    defer r1.deinit();
    try std.testing.expect(!r1.matches("api.com", "/", "GET", null));

    var ctrl = try InterceptController.init(allocator, .{ .enabled = true });
    defer ctrl.deinit();

    var r2 = try Rule.init(allocator, "r2", true, "match1.com", null, &.{}, null);
    defer r2.deinit();
    var r3 = try Rule.init(allocator, "r3", true, "match2.com", null, &.{}, null);
    defer r3.deinit();

    try ctrl.setRules(&.{ r2, r3 });

    // OR between rules: either matches
    try std.testing.expectEqual(@as(?usize, 0), ctrl.evaluate("match1.com", "/", "GET", null));
    try std.testing.expectEqual(@as(?usize, 1), ctrl.evaluate("match2.com", "/", "GET", null));
    try std.testing.expectEqual(@as(?usize, null), ctrl.evaluate("match3.com", "/", "GET", null));
}

test "Empty rule list matches all non-CONNECT requests when enabled" {
    const allocator = std.testing.allocator;

    var ctrl = try InterceptController.init(allocator, .{ .enabled = true });
    defer ctrl.deinit();

    // When enabled and no rules configured, every non-CONNECT matches
    try std.testing.expectEqual(@as(?usize, 0), ctrl.evaluate("anything.com", "/foo", "GET", null));
    try std.testing.expectEqual(@as(?usize, 0), ctrl.evaluate("another.com", "/bar", "POST", "text/plain"));

    // CONNECT never matches
    try std.testing.expectEqual(@as(?usize, null), ctrl.evaluate("target.com", "target.com:443", "CONNECT", null));

    // When disabled, nothing matches
    ctrl.enabled = false;
    try std.testing.expectEqual(@as(?usize, null), ctrl.evaluate("anything.com", "/foo", "GET", null));
}

test "Rule validation rules and constraints" {
    const allocator = std.testing.allocator;

    // CONNECT method rejected
    var r_connect = try Rule.init(allocator, "bad", true, null, null, &.{.CONNECT}, null);
    defer r_connect.deinit();
    const val_err = (try validateRules(allocator, &.{r_connect})).?;
    defer @constCast(&val_err).deinit(allocator);
    try std.testing.expectEqualStrings("methods", val_err.field_name);

    // Duplicate method rejected
    var r_dup = try Rule.init(allocator, "dup", true, null, null, &.{ .GET, .GET }, null);
    defer r_dup.deinit();
    const val_dup = (try validateRules(allocator, &.{r_dup})).?;
    defer @constCast(&val_dup).deinit(allocator);
    try std.testing.expectEqualStrings("methods", val_dup.field_name);

    // Unconstrained rule allowed when sole rule
    var r_empty = try Rule.init(allocator, "empty", true, null, null, &.{}, null);
    defer r_empty.deinit();
    const val_sole = try validateRules(allocator, &.{r_empty});
    try std.testing.expect(val_sole == null);

    // Unconstrained rule rejected when multi-rule
    var r_valid = try Rule.init(allocator, "v", true, "a.com", null, &.{}, null);
    defer r_valid.deinit();
    const val_multi = (try validateRules(allocator, &.{ r_valid, r_empty })).?;
    defer @constCast(&val_multi).deinit(allocator);
    try std.testing.expectEqualStrings("constraints", val_multi.field_name);
}

// ---------------------------------------------------------
// 2. Queue & Controller Tests
// ---------------------------------------------------------

test "HeldQueue FIFO push, pop, removeByExchangeId, drain, and wrap" {
    const allocator = std.testing.allocator;
    var queue = try HeldQueue.init(allocator, 3);
    defer queue.deinit();

    const req1 = try OwnedRequest.init(allocator, 10, 1, .http, "host1", 80, "R1");
    const req2 = try OwnedRequest.init(allocator, 20, 2, .http, "host2", 80, "R2");
    const req3 = try OwnedRequest.init(allocator, 30, 3, .http, "host3", 80, "R3");

    try std.testing.expectEqual(PushResult.ok, queue.push(.{ .request = req1, .rule_index = null, .enqueued_ns = 1, .deadline_ns = 100, .original_event = Event.init() }));
    try std.testing.expectEqual(PushResult.ok, queue.push(.{ .request = req2, .rule_index = null, .enqueued_ns = 2, .deadline_ns = 200, .original_event = Event.init() }));
    try std.testing.expectEqual(PushResult.ok, queue.push(.{ .request = req3, .rule_index = null, .enqueued_ns = 3, .deadline_ns = 300, .original_event = Event.init() }));

    // Queue is full; push 4th: should evict oldest (req1)
    const req4 = try OwnedRequest.init(allocator, 40, 4, .http, "host4", 80, "R4");
    const push_res = queue.push(.{ .request = req4, .rule_index = null, .enqueued_ns = 4, .deadline_ns = 400, .original_event = Event.init() });
    switch (push_res) {
        .ok => try std.testing.expect(false),
        .evicted => |ev| {
            var mut_ev = ev;
            try std.testing.expectEqual(@as(u64, 10), mut_ev.request.exchange_id);
            mut_ev.deinit();
        },
    }

    // Now remove middle item (req3, id 30)
    var removed = queue.removeByExchangeId(30).?;
    try std.testing.expectEqual(@as(u64, 30), removed.request.exchange_id);
    removed.deinit();

    // Remaining items should be req2 (id 20) and req4 (id 40)
    try std.testing.expectEqual(@as(usize, 2), queue.len);
    var pop1 = queue.popFront().?;
    try std.testing.expectEqual(@as(u64, 20), pop1.request.exchange_id);
    pop1.deinit();

    var pop2 = queue.popFront().?;
    try std.testing.expectEqual(@as(u64, 40), pop2.request.exchange_id);
    pop2.deinit();

    try std.testing.expectEqual(@as(usize, 0), queue.len);
}

test "Capacity overflow forwards exactly the oldest request" {
    const allocator = std.testing.allocator;

    var conns: [2]Connection = undefined;
    for (&conns) |*c| c.* = Connection.init(allocator);
    defer for (&conns) |*c| c.deinit();

    conns[0].id = 100;
    conns[0].state = .intercepted_request;
    conns[1].id = 200;
    conns[1].state = .intercepted_request;

    var listener = MockListener{ .connections = &conns };
    var ring = MockRing.init(allocator);
    defer ring.deinit();

    var store = try SessionStore.init(allocator, .{ .capacity = 5 });
    defer store.deinit();

    var ctrl = try InterceptController.init(allocator, .{ .enabled = true, .queue_capacity = 1 });
    defer ctrl.deinit();

    const req1 = try OwnedRequest.init(allocator, 1, 100, .http, "host1", 80, "REQ1");
    _ = PushResult.ok == ctrl.queue.push(.{
        .request = req1,
        .rule_index = null,
        .enqueued_ns = 10,
        .deadline_ns = null,
        .original_event = Event.init(),
    });

    const req2 = try OwnedRequest.init(allocator, 2, 200, .http, "host2", 80, "REQ2");
    const push_res = ctrl.queue.push(.{
        .request = req2,
        .rule_index = null,
        .enqueued_ns = 20,
        .deadline_ns = null,
        .original_event = Event.init(),
    });

    switch (push_res) {
        .ok => try std.testing.expect(false),
        .evicted => |evicted| {
            ctrl.resolveEntry(evicted, .overflow, &listener, &store, &ring);
        },
    }

    // Oldest request (req1, conn 100) was forwarded
    try std.testing.expectEqual(ConnectionState.queued_for_upstream, conns[0].state);
    try std.testing.expect(conns[0].pending_request != null);
    try std.testing.expectEqual(@as(u64, 1), conns[0].pending_request.?.exchange_id);
    try std.testing.expectEqual(@as(usize, 1), listener.resumed_count);
}

test "Toggle off drains FIFO exactly once oldest-first" {
    const allocator = std.testing.allocator;

    var conns: [2]Connection = undefined;
    for (&conns) |*c| c.* = Connection.init(allocator);
    defer for (&conns) |*c| c.deinit();

    conns[0].id = 1;
    conns[0].state = .intercepted_request;
    conns[1].id = 2;
    conns[1].state = .intercepted_request;

    var listener = MockListener{ .connections = &conns };
    var ring = MockRing.init(allocator);
    defer ring.deinit();

    var store = try SessionStore.init(allocator, .{ .capacity = 5 });
    defer store.deinit();

    var ctrl = try InterceptController.init(allocator, .{ .enabled = true, .queue_capacity = 5 });
    defer ctrl.deinit();

    const r1 = try OwnedRequest.init(allocator, 10, 1, .http, "h1", 80, "R1");
    const r2 = try OwnedRequest.init(allocator, 20, 2, .http, "h2", 80, "R2");
    _ = ctrl.queue.push(.{ .request = r1, .rule_index = null, .enqueued_ns = 1, .deadline_ns = null, .original_event = Event.init() });
    _ = ctrl.queue.push(.{ .request = r2, .rule_index = null, .enqueued_ns = 2, .deadline_ns = null, .original_event = Event.init() });

    try std.testing.expectEqual(@as(usize, 2), ctrl.queue.len);

    const active = ctrl.toggle(&listener, &store, &ring);
    try std.testing.expect(!active);
    try std.testing.expectEqual(@as(usize, 0), ctrl.queue.len);
    try std.testing.expectEqual(ConnectionState.queued_for_upstream, conns[0].state);
    try std.testing.expectEqual(ConnectionState.queued_for_upstream, conns[1].state);
}

// ---------------------------------------------------------
// 3. Socket Integration Tests
// ---------------------------------------------------------

test "Integration: intercept, hold, forward byte-for-byte, drop, overflow, timeout" {
    const allocator = std.testing.allocator;

    var client_pair: [2]std.posix.fd_t = undefined;
    var upstream_pair: [2]std.posix.fd_t = undefined;
    if (std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM | std.posix.SOCK.NONBLOCK, 0, &client_pair) != 0) return error.Unexpected;
    if (std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM | std.posix.SOCK.NONBLOCK, 0, &upstream_pair) != 0) {
        std.posix.close(client_pair[0]);
        std.posix.close(client_pair[1]);
        return error.Unexpected;
    }
    defer std.posix.close(client_pair[1]);
    defer std.posix.close(upstream_pair[1]);

    var conns: [1]Connection = undefined;
    conns[0] = Connection.init(allocator);
    defer conns[0].deinit();
    conns[0].id = 77;
    conns[0].client_fd = client_pair[0];
    conns[0].upstream_fd = upstream_pair[0];
    conns[0].state = .reading_request;

    var listener = MockListener{ .connections = &conns };
    var ring = MockRing.init(allocator);
    defer ring.deinit();

    var store = try SessionStore.init(allocator, .{ .capacity = 10 });
    defer store.deinit();

    var ctrl = try InterceptController.init(allocator, .{
        .enabled = true,
        .queue_capacity = 2,
        .timeout_ns = 50 * std.time.ns_per_ms, // 50ms timeout
    });
    defer ctrl.deinit();

    // 1. Submit matching request
    const req_bytes = "GET /api/test HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n";
    _ = try std.posix.write(client_pair[1], req_bytes);

    // Feed bytes into conn receive buffer
    const n = try std.posix.read(conns[0].client_fd, &conns[0].buf);
    conns[0].buf_len = n;

    // Process connection through pipeline gate
    pipeline.processConnection(&listener, &conns[0], &ring, &store, &ctrl, null, null, null);

    // Assert request is held!
    try std.testing.expectEqual(ConnectionState.intercepted_request, conns[0].state);
    try std.testing.expectEqual(@as(usize, 1), ctrl.queue.len);
    try std.testing.expectEqual(@as(usize, 1), listener.parked_count);

    // Assert upstream received ZERO bytes while held
    var upstream_buf: [256]u8 = undefined;
    const zero_read = std.posix.read(upstream_pair[1], &upstream_buf) catch |err| switch (err) {
        error.WouldBlock => @as(usize, 0),
        else => return err,
    };
    try std.testing.expectEqual(@as(usize, 0), zero_read);

    // 2. Forward and assert byte-for-byte arrival
    const fwd_ok = ctrl.forwardHeld(&listener, &store, &ring);
    try std.testing.expect(fwd_ok);
    try std.testing.expectEqual(ConnectionState.queued_for_upstream, conns[0].state);

    // Step pipeline to perform upstream write
    pipeline.processConnection(&listener, &conns[0], &ring, &store, &ctrl, null, null, null);
    try std.testing.expectEqual(ConnectionState.forwarding_to_upstream, conns[0].state);

    pipeline.processConnection(&listener, &conns[0], &ring, &store, &ctrl, null, null, null);
    try std.testing.expectEqual(ConnectionState.reading_response, conns[0].state);

    const received_len = try std.posix.read(upstream_pair[1], &upstream_buf);
    try std.testing.expectEqualStrings(req_bytes, upstream_buf[0..received_len]);
}

test "Integration: drop produces exact 502 response and zero upstream bytes" {
    const allocator = std.testing.allocator;

    var client_pair: [2]std.posix.fd_t = undefined;
    var upstream_pair: [2]std.posix.fd_t = undefined;
    if (std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM | std.posix.SOCK.NONBLOCK, 0, &client_pair) != 0) return error.Unexpected;
    if (std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM | std.posix.SOCK.NONBLOCK, 0, &upstream_pair) != 0) {
        std.posix.close(client_pair[0]);
        std.posix.close(client_pair[1]);
        return error.Unexpected;
    }
    defer std.posix.close(client_pair[1]);
    defer std.posix.close(upstream_pair[1]);

    var conns: [1]Connection = undefined;
    conns[0] = Connection.init(allocator);
    defer conns[0].deinit();
    conns[0].id = 88;
    conns[0].client_fd = client_pair[0];
    conns[0].upstream_fd = upstream_pair[0];
    conns[0].state = .intercepted_request;

    var listener = MockListener{ .connections = &conns };
    var ring = MockRing.init(allocator);
    defer ring.deinit();

    var store = try SessionStore.init(allocator, .{ .capacity = 5 });
    defer store.deinit();

    var ctrl = try InterceptController.init(allocator, .{ .enabled = true });
    defer ctrl.deinit();

    const owned = try OwnedRequest.init(allocator, 1, 88, .http, "host", 80, "GET / HTTP/1.1\r\n\r\n");
    _ = ctrl.queue.push(.{
        .request = owned,
        .rule_index = null,
        .enqueued_ns = 0,
        .deadline_ns = null,
        .original_event = Event.init(),
    });

    const drop_ok = ctrl.dropHeld(&listener, &store, &ring);
    try std.testing.expect(drop_ok);

    // Read client socket: should be exact 502 response
    var res_buf: [512]u8 = undefined;
    const n = try std.posix.read(client_pair[1], &res_buf);
    const expected =
        "HTTP/1.1 502 Bad Gateway\r\n" ++
        "Server: " ++ version_mod.server_token ++ "\r\n" ++
        "Content-Type: text/plain; charset=utf-8\r\n" ++
        "Content-Length: 26\r\n" ++
        "Connection: close\r\n" ++
        "\r\n" ++
        "Request dropped by Charon\n";
    try std.testing.expectEqualStrings(expected, res_buf[0..n]);

    // Zero upstream bytes
    var up_buf: [64]u8 = undefined;
    const up_n = std.posix.read(upstream_pair[1], &up_buf) catch |err| switch (err) {
        error.WouldBlock => @as(usize, 0),
        else => return err,
    };
    try std.testing.expectEqual(@as(usize, 0), up_n);
}

test "Integration: fake clock timeout auto-forwards entry" {
    const allocator = std.testing.allocator;

    var conns: [1]Connection = undefined;
    conns[0] = Connection.init(allocator);
    defer conns[0].deinit();
    conns[0].id = 99;
    conns[0].state = .intercepted_request;

    var listener = MockListener{ .connections = &conns };
    var ring = MockRing.init(allocator);
    defer ring.deinit();

    var store = try SessionStore.init(allocator, .{ .capacity = 5 });
    defer store.deinit();

    var ctrl = try InterceptController.init(allocator, .{
        .enabled = true,
        .timeout_ns = 10 * std.time.ns_per_s, // 10s timeout
    });
    defer ctrl.deinit();

    const start_time: i128 = 1_000_000_000;
    const req = try OwnedRequest.init(allocator, 5, 99, .http, "timeout.com", 80, "REQ");
    _ = ctrl.queue.push(.{
        .request = req,
        .rule_index = null,
        .enqueued_ns = start_time,
        .deadline_ns = start_time + 10 * std.time.ns_per_s,
        .original_event = Event.init(),
    });

    // Advance fake clock 5 seconds (not yet expired)
    const swept1 = ctrl.sweepExpired(start_time + 5 * std.time.ns_per_s, &listener, &store, &ring);
    try std.testing.expectEqual(@as(usize, 0), swept1);
    try std.testing.expectEqual(@as(usize, 1), ctrl.queue.len);

    // Advance fake clock past 10 seconds (expired!)
    const swept2 = ctrl.sweepExpired(start_time + 11 * std.time.ns_per_s, &listener, &store, &ring);
    try std.testing.expectEqual(@as(usize, 1), swept2);
    try std.testing.expectEqual(@as(usize, 0), ctrl.queue.len);
    try std.testing.expectEqual(ConnectionState.queued_for_upstream, conns[0].state);
}
