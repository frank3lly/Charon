const std = @import("std");
const pipeline = @import("pipeline.zig");
const Connection = @import("../net/connection.zig").Connection;
const Event = @import("../event/event.zig").Event;

const TestListener = struct {
    closed: bool = false,

    pub fn closeConnection(self: *@This(), conn: *Connection) void {
        self.closed = true;
        conn.reset();
    }

    pub fn park(self: *@This(), conn: *Connection) !void {
        _ = self;
        _ = conn;
    }

    pub fn @"resume"(self: *@This(), conn: *Connection) !void {
        _ = self;
        _ = conn;
    }

    pub fn findConnectionById(self: *@This(), id: u64) ?*Connection {
        _ = self;
        _ = id;
        return null;
    }
};

const TestRing = struct {
    count: usize = 0,
    last: Event = Event.init(),

    pub fn publish(self: *@This(), event: Event) void {
        self.count += 1;
        self.last = event;
    }
};

test "pipeline resumes nonblocking writes and reads before closing" {
    var client_pair: [2]std.posix.fd_t = undefined;
    var upstream_pair: [2]std.posix.fd_t = undefined;
    if (std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM | std.posix.SOCK.NONBLOCK, 0, &client_pair) != 0)
        return error.Unexpected;
    if (std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM | std.posix.SOCK.NONBLOCK, 0, &upstream_pair) != 0) {
        std.posix.close(client_pair[0]);
        std.posix.close(client_pair[1]);
        return error.Unexpected;
    }
    defer std.posix.close(client_pair[1]);
    defer std.posix.close(upstream_pair[1]);

    var conn = Connection.init(std.testing.allocator);
    defer conn.deinit();
    conn.client_fd = client_pair[0];
    conn.upstream_fd = upstream_pair[0];
    conn.state = .forwarding_to_upstream;
    conn.pending_write = "GET / HTTP/1.1\r\nHost: test\r\n\r\n";
    conn.current_event = Event.init();
    conn.current_event.id = 42;
    conn.current_event.timestamp_ns = std.time.nanoTimestamp();
    conn.current_event.setMethod("GET");
    conn.has_current_event = true;

    var listener = TestListener{};
    var ring = TestRing{};

    pipeline.processConnection(&listener, &conn, &ring, null, null, null, null, null);
    try std.testing.expectEqual(@import("../net/connection.zig").ConnectionState.reading_response, conn.state);

    var request_buf: [128]u8 = undefined;
    const request_len = try std.posix.read(upstream_pair[1], &request_buf);
    try std.testing.expectEqualStrings(conn.pending_write, request_buf[0..request_len]);

    const response = "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: 5\r\n\r\nhello";
    _ = try std.posix.write(upstream_pair[1], response);

    pipeline.processConnection(&listener, &conn, &ring, null, null, null, null, null);
    try std.testing.expectEqual(@import("../net/connection.zig").ConnectionState.forwarding_to_client, conn.state);
    try std.testing.expect(!listener.closed);

    pipeline.processConnection(&listener, &conn, &ring, null, null, null, null, null);
    try std.testing.expect(listener.closed);
    try std.testing.expectEqual(@as(usize, 1), ring.count);
    try std.testing.expectEqual(@as(?u16, 200), ring.last.status);
    try std.testing.expectEqual(@as(u64, 5), ring.last.res_body_len);

    var response_buf: [256]u8 = undefined;
    const response_len = try std.posix.read(client_pair[1], &response_buf);
    try std.testing.expectEqualStrings(response, response_buf[0..response_len]);
}

test "pipeline: prepared request forwarding and session store recording" {
    const allocator = std.testing.allocator;

    var client_pair: [2]std.posix.fd_t = undefined;
    var upstream_pair: [2]std.posix.fd_t = undefined;
    if (std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM | std.posix.SOCK.NONBLOCK, 0, &client_pair) != 0)
        return error.Unexpected;
    if (std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM | std.posix.SOCK.NONBLOCK, 0, &upstream_pair) != 0) {
        std.posix.close(client_pair[0]);
        std.posix.close(client_pair[1]);
        return error.Unexpected;
    }
    defer std.posix.close(client_pair[1]);
    defer std.posix.close(upstream_pair[1]);

    var store = try @import("../session/store.zig").SessionStore.init(allocator, .{});
    defer store.deinit();

    const ex_id = try store.insertRequest(null, 1, .http, "127.0.0.1", 80, "GET /original HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n");

    const wire_copy = try allocator.dupe(u8, "POST /modified HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: 4\r\n\r\ntest");
    const host_copy = try allocator.dupe(u8, "127.0.0.1");
    const target_copy = try allocator.dupe(u8, "/modified");

    const prep = @import("../http/editable_request.zig").PreparedRequest{
        .allocator = allocator,
        .wire = wire_copy,
        .scheme = .http,
        .host = host_copy,
        .port = 80,
        .method = .POST,
        .origin_target = target_copy,
        .body_offset = wire_copy.len - 4,
    };

    try store.updateRequest(ex_id, prep.scheme, prep.host, prep.port, prep.wire, true);

    var conn = Connection.init(allocator);
    defer conn.deinit();
    conn.client_fd = client_pair[0];
    conn.upstream_fd = upstream_pair[0];
    conn.prepared_request = prep;
    conn.state = .queued_for_upstream;
    conn.current_event = Event.init();
    conn.current_event.id = ex_id;

    var listener = TestListener{};
    var ring = TestRing{};

    // First step: transitions queued_for_upstream -> forwarding_to_upstream
    pipeline.processConnection(&listener, &conn, &ring, &store, null, null, null, null);
    try std.testing.expectEqual(@import("../net/connection.zig").ConnectionState.forwarding_to_upstream, conn.state);
    try std.testing.expect(conn.write_offset == 0);

    // Second step: writes upstream -> reading_response
    pipeline.processConnection(&listener, &conn, &ring, &store, null, null, null, null);
    try std.testing.expectEqual(@import("../net/connection.zig").ConnectionState.reading_response, conn.state);

    // Verify written wire bytes
    var read_buf: [256]u8 = undefined;
    const n = try std.posix.read(upstream_pair[1], &read_buf);
    try std.testing.expectEqualStrings(wire_copy, read_buf[0..n]);

    // Verify session store has updated request and modified = true
    const captured = store.get(ex_id).?;
    try std.testing.expectEqualStrings(wire_copy, captured.request_raw);
    try std.testing.expect(captured.modified);
}

test "pipeline: out-of-scope plain HTTP forwards without event or session store allocation" {
    const allocator = std.testing.allocator;

    var client_pair: [2]std.posix.fd_t = undefined;
    var upstream_pair: [2]std.posix.fd_t = undefined;
    if (std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM | std.posix.SOCK.NONBLOCK, 0, &client_pair) != 0)
        return error.Unexpected;
    if (std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM | std.posix.SOCK.NONBLOCK, 0, &upstream_pair) != 0) {
        std.posix.close(client_pair[0]);
        std.posix.close(client_pair[1]);
        return error.Unexpected;
    }
    defer std.posix.close(client_pair[1]);
    defer std.posix.close(upstream_pair[1]);

    var store = try @import("../session/store.zig").SessionStore.init(allocator, .{});
    defer store.deinit();

    var scope = @import("../scope/mod.zig").Scope.init(allocator);
    defer scope.deinit();
    try scope.addInclude("*.inscope.test", .file);

    var conn = Connection.init(allocator);
    defer conn.deinit();
    conn.client_fd = client_pair[0];
    conn.upstream_fd = upstream_pair[0];
    conn.state = .reading_request;

    // Client writes an out-of-scope plain HTTP request
    const raw_req = "GET /pub HTTP/1.1\r\nHost: outscope.test\r\n\r\n";
    _ = try std.posix.write(client_pair[1], raw_req);
    @memcpy(conn.buf[0..raw_req.len], raw_req);
    conn.buf_len = raw_req.len;

    var listener = TestListener{};
    var ring = TestRing{};

    // Process reading_request with scope
    pipeline.processConnection(&listener, &conn, &ring, &store, null, &scope, null, null);

    // conn should be marked out-of-scope, and NOT have an event or session store record
    try std.testing.expect(!conn.in_scope);
    try std.testing.expectEqual(@as(usize, 0), ring.count);
    try std.testing.expectEqual(@as(usize, 0), store.len);
}

test "pipeline: tunneling state forwards raw socket bytes without capture" {
    const allocator = std.testing.allocator;

    var client_pair: [2]std.posix.fd_t = undefined;
    var upstream_pair: [2]std.posix.fd_t = undefined;
    if (std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM | std.posix.SOCK.NONBLOCK, 0, &client_pair) != 0)
        return error.Unexpected;
    if (std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM | std.posix.SOCK.NONBLOCK, 0, &upstream_pair) != 0) {
        std.posix.close(client_pair[0]);
        std.posix.close(client_pair[1]);
        return error.Unexpected;
    }
    defer std.posix.close(client_pair[1]);
    defer std.posix.close(upstream_pair[1]);

    var store = try @import("../session/store.zig").SessionStore.init(allocator, .{});
    defer store.deinit();

    var conn = Connection.init(allocator);
    defer conn.deinit();
    conn.client_fd = client_pair[0];
    conn.upstream_fd = upstream_pair[0];
    conn.state = .tunneling;
    conn.in_scope = false;

    var listener = TestListener{};
    var ring = TestRing{};

    // Client sends raw data
    _ = try std.posix.write(client_pair[1], "opaque-client-bytes");
    pipeline.processConnection(&listener, &conn, &ring, &store, null, null, null, null);

    // Upstream receives raw data
    var up_buf: [64]u8 = undefined;
    const up_n = try std.posix.read(upstream_pair[1], &up_buf);
    try std.testing.expectEqualStrings("opaque-client-bytes", up_buf[0..up_n]);

    // Upstream sends raw data back
    _ = try std.posix.write(upstream_pair[1], "opaque-server-bytes");
    pipeline.processConnection(&listener, &conn, &ring, &store, null, null, null, null);

    // Client receives raw data
    var cl_buf: [64]u8 = undefined;
    const cl_n = try std.posix.read(client_pair[1], &cl_buf);
    try std.testing.expectEqualStrings("opaque-server-bytes", cl_buf[0..cl_n]);

    // No event published, no store records
    try std.testing.expectEqual(@as(usize, 0), ring.count);
    try std.testing.expectEqual(@as(usize, 0), store.len);
}

test "Spec 404: pipeline captures in-scope Set-Cookie and counts out-of-scope ignores" {
    const allocator = std.testing.allocator;
    const cookies_mod = @import("../cookies/mod.zig");
    var jar = cookies_mod.CookieJar.init(allocator, .{});
    defer jar.deinit();

    var client_pair: [2]std.posix.fd_t = undefined;
    var upstream_pair: [2]std.posix.fd_t = undefined;
    if (std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM | std.posix.SOCK.NONBLOCK, 0, &client_pair) != 0)
        return error.Unexpected;
    if (std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM | std.posix.SOCK.NONBLOCK, 0, &upstream_pair) != 0) {
        std.posix.close(client_pair[0]);
        std.posix.close(client_pair[1]);
        return error.Unexpected;
    }
    defer std.posix.close(client_pair[1]);
    defer std.posix.close(upstream_pair[1]);

    var conn = Connection.init(allocator);
    defer conn.deinit();
    conn.client_fd = client_pair[0];
    conn.upstream_fd = upstream_pair[0];
    conn.is_tls = false;
    conn.state = .reading_response;
    conn.in_scope = true;
    conn.current_event = Event.init();
    conn.current_event.id = 7;
    conn.current_event.timestamp_ns = std.time.nanoTimestamp();
    conn.current_event.setMethod("GET");
    conn.current_event.setHost("example.com");
    conn.current_event.setPath("/login");
    conn.has_current_event = true;

    const response = "HTTP/1.1 200 OK\r\nSet-Cookie: session=abc123; Path=/; HttpOnly\r\nContent-Length: 2\r\n\r\nok";
    _ = try std.posix.write(upstream_pair[1], response);

    var listener = TestListener{};
    var ring = TestRing{};
    pipeline.processConnection(&listener, &conn, &ring, null, null, null, &jar, null);
    try std.testing.expectEqual(@import("../net/connection.zig").ConnectionState.forwarding_to_client, conn.state);

    var count: usize = 0;
    const hdr = (try jar.snapshotHeader(allocator, "example.com", "/login", false, std.time.timestamp(), &count)).?;
    defer allocator.free(hdr);
    try std.testing.expectEqual(@as(usize, 1), count);
    try std.testing.expectEqualStrings("session=abc123", hdr);

    // Second connection: out-of-scope response is parsed and ignored with a counter.
    var client_pair2: [2]std.posix.fd_t = undefined;
    var upstream_pair2: [2]std.posix.fd_t = undefined;
    if (std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM | std.posix.SOCK.NONBLOCK, 0, &client_pair2) != 0)
        return error.Unexpected;
    if (std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM | std.posix.SOCK.NONBLOCK, 0, &upstream_pair2) != 0) {
        std.posix.close(client_pair2[0]);
        std.posix.close(client_pair2[1]);
        return error.Unexpected;
    }
    defer std.posix.close(client_pair2[1]);
    defer std.posix.close(upstream_pair2[1]);

    var conn2 = Connection.init(allocator);
    defer conn2.deinit();
    conn2.client_fd = client_pair2[0];
    conn2.upstream_fd = upstream_pair2[0];
    conn2.state = .reading_response;
    conn2.in_scope = false;
    conn2.has_current_event = false;
    const out_response = "HTTP/1.1 200 OK\r\nSet-Cookie: other=1; Path=/\r\nContent-Length: 0\r\n\r\n";
    _ = try std.posix.write(upstream_pair2[1], out_response);
    pipeline.processConnection(&listener, &conn2, &ring, null, null, null, &jar, null);
    try std.testing.expectEqual(@as(u64, 1), jar.stats().out_of_scope_ignored);
    const still = (try jar.snapshotHeader(allocator, "example.com", "/login", false, std.time.timestamp(), &count)).?;
    allocator.free(still);
    try std.testing.expectEqual(@as(usize, 1), count);
    // Out-of-scope cookie was not stored.
    try std.testing.expect(jar.countAt(std.time.timestamp()) == 1);
}

const plugin_mod = @import("../plugin/mod.zig");

fn loadPluginFixture(allocator: std.mem.Allocator, reg: *plugin_mod.PluginRegistry, path: []const u8) !void {
    const paths = try allocator.alloc([]u8, 1);
    paths[0] = try allocator.dupe(u8, path);
    var cfg = @import("../config/model.zig").PluginsConfig{
        .enabled = true,
        .paths = paths,
        .hook_timeout_ms = 25,
    };
    defer cfg.deinit(allocator);
    reg.loadFromConfig(cfg, null);
}

const LocalHttpFixture = struct {
    listen_fd: std.posix.fd_t,
    port: u16,

    fn start() !LocalHttpFixture {
        const fd = try std.posix.socket(std.posix.AF.INET, std.posix.SOCK.STREAM | std.posix.SOCK.CLOEXEC, std.posix.IPPROTO.TCP);
        errdefer std.posix.close(fd);
        var bind_addr = try std.net.Address.parseIp4("127.0.0.1", 0);
        try std.posix.bind(fd, &bind_addr.any, bind_addr.getOsSockLen());
        try std.posix.listen(fd, 8);
        var storage: std.posix.sockaddr.storage = undefined;
        var slen: std.posix.socklen_t = @sizeOf(std.posix.sockaddr.storage);
        try std.posix.getsockname(fd, @ptrCast(&storage), &slen);
        const bound = std.net.Address.initPosix(@ptrCast(&storage));
        return .{ .listen_fd = fd, .port = bound.getPort() };
    }

    fn deinit(self: *LocalHttpFixture) void {
        std.posix.close(self.listen_fd);
    }

    fn accept(self: *LocalHttpFixture) !std.posix.fd_t {
        return std.posix.accept(self.listen_fd, null, null, std.posix.SOCK.CLOEXEC);
    }
};

fn pumpUntilState(
    conn: *Connection,
    listener: *TestListener,
    ring: *TestRing,
    store: ?*@import("../session/store.zig").SessionStore,
    reg: *plugin_mod.PluginRegistry,
    want: @import("../net/connection.zig").ConnectionState,
) !void {
    var tries: usize = 0;
    while (conn.state != want and tries < 200) : (tries += 1) {
        pipeline.processConnection(listener, conn, ring, store, null, null, null, reg);
        if (conn.state != want) std.time.sleep(1 * std.time.ns_per_ms);
    }
    try std.testing.expectEqual(want, conn.state);
}

test "Spec 406: modify hooks rewrite request and response through validated writers" {
    const allocator = std.testing.allocator;
    var client_pair: [2]std.posix.fd_t = undefined;
    if (std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM | std.posix.SOCK.NONBLOCK, 0, &client_pair) != 0)
        return error.Unexpected;
    defer std.posix.close(client_pair[1]);

    var fixture = try LocalHttpFixture.start();
    defer fixture.deinit();

    var reg = plugin_mod.PluginRegistry.init(allocator);
    defer reg.deinit();
    try loadPluginFixture(allocator, &reg, "zig-out/lib/fixture_modify.so");
    try std.testing.expectEqual(@as(usize, 1), reg.stats.loaded);

    var store = try @import("../session/store.zig").SessionStore.init(allocator, .{});
    defer store.deinit();

    var conn = Connection.init(allocator);
    defer conn.deinit();
    conn.client_fd = client_pair[0];
    conn.is_tls = false;
    conn.state = .reading_request;
    const raw_req = try std.fmt.allocPrint(allocator, "GET /rewrite HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nX-Mark: original\r\n\r\n", .{fixture.port});
    defer allocator.free(raw_req);
    @memcpy(conn.buf[0..raw_req.len], raw_req);
    conn.buf_len = raw_req.len;

    var listener = TestListener{};
    var ring = TestRing{};
    pipeline.processConnection(&listener, &conn, &ring, &store, null, null, null, &reg);
    try std.testing.expectEqual(@import("../net/connection.zig").ConnectionState.forwarding_to_upstream, conn.state);
    try std.testing.expect(std.mem.indexOf(u8, conn.pending_write, "X-Mark: rewritten\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, conn.pending_write, "X-Mark: original") == null);
    try std.testing.expectEqual(@import("../event/event.zig").EventState.modified, conn.current_event.state);
    try std.testing.expectEqual(@as(u64, 1), reg.stats.modifications);

    // Modified bytes pass the standard editable-request validator.
    const prep = @import("../http/editable_request.zig").parseEditable(conn.pending_write, .{
        .scheme = .http,
        .host = "127.0.0.1",
        .port = fixture.port,
    });
    try std.testing.expect(prep == .ok);

    const captured_req = store.get(conn.current_event.id).?;
    try std.testing.expect(captured_req.modified);
    try std.testing.expect(std.mem.indexOf(u8, captured_req.request_raw, "X-Mark: rewritten") != null);

    // Flush request upstream and accept the fixture connection.
    try pumpUntilState(&conn, &listener, &ring, &store, &reg, .reading_response);
    const upstream_fd = try fixture.accept();
    defer std.posix.close(upstream_fd);
    var up_buf: [2048]u8 = undefined;
    const up_n = try std.posix.read(upstream_fd, &up_buf);
    try std.testing.expect(std.mem.indexOf(u8, up_buf[0..up_n], "X-Mark: rewritten\r\n") != null);

    // Upstream response carries a header the fixture rewrites.
    const upstream_resp = "HTTP/1.1 200 OK\r\nX-Resp: original\r\nContent-Length: 2\r\n\r\nok";
    _ = try std.posix.write(upstream_fd, upstream_resp);
    try pumpUntilState(&conn, &listener, &ring, &store, &reg, .forwarding_to_client);
    try std.testing.expect(conn.response_override != null);
    try std.testing.expect(std.mem.indexOf(u8, conn.response_override.?, "X-Resp: rewritten\r\n") != null);
    try std.testing.expectEqual(@as(u64, 2), reg.stats.modifications);
    try std.testing.expect(std.mem.indexOf(u8, reg.lastEvent(), "invalid") == null);

    // Forward modified response to client.
    pipeline.processConnection(&listener, &conn, &ring, &store, null, null, null, &reg);
    try std.testing.expect(listener.closed);
    var cli_buf: [1024]u8 = undefined;
    const cli_n = try std.posix.read(client_pair[1], &cli_buf);
    try std.testing.expect(std.mem.indexOf(u8, cli_buf[0..cli_n], "X-Resp: rewritten\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, cli_buf[0..cli_n], "X-Resp: original") == null);
    try std.testing.expect(std.mem.endsWith(u8, cli_buf[0..cli_n], "\r\n\r\nok"));
    const captured_resp = store.get(captured_req.id).?;
    try std.testing.expect(std.mem.indexOf(u8, captured_resp.response_raw.?, "X-Resp: rewritten") != null);
}

test "Spec 406: invalid hook modification rejected; original request and response continue" {
    const allocator = std.testing.allocator;
    var client_pair: [2]std.posix.fd_t = undefined;
    if (std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM | std.posix.SOCK.NONBLOCK, 0, &client_pair) != 0)
        return error.Unexpected;
    defer std.posix.close(client_pair[1]);

    var fixture = try LocalHttpFixture.start();
    defer fixture.deinit();

    var reg = plugin_mod.PluginRegistry.init(allocator);
    defer reg.deinit();
    try loadPluginFixture(allocator, &reg, "zig-out/lib/fixture_invalid.so");

    var conn = Connection.init(allocator);
    defer conn.deinit();
    conn.client_fd = client_pair[0];
    conn.is_tls = false;
    conn.state = .reading_request;
    const raw_req = try std.fmt.allocPrint(allocator, "GET /valid HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nX-Keep: yes\r\n\r\n", .{fixture.port});
    defer allocator.free(raw_req);
    @memcpy(conn.buf[0..raw_req.len], raw_req);
    conn.buf_len = raw_req.len;

    var listener = TestListener{};
    var ring = TestRing{};
    pipeline.processConnection(&listener, &conn, &ring, null, null, null, null, &reg);
    try std.testing.expectEqual(@import("../net/connection.zig").ConnectionState.forwarding_to_upstream, conn.state);
    try std.testing.expect(std.mem.indexOf(u8, conn.pending_write, "X-Keep: yes\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, conn.pending_write, "NOT AN HTTP") == null);
    try std.testing.expectEqual(@as(u64, 0), reg.stats.modifications);
    try std.testing.expectEqual(@as(u64, 0), reg.stats.drops);

    try pumpUntilState(&conn, &listener, &ring, null, &reg, .reading_response);
    const upstream_fd = try fixture.accept();
    defer std.posix.close(upstream_fd);
    var up_buf: [2048]u8 = undefined;
    const up_n = try std.posix.read(upstream_fd, &up_buf);
    try std.testing.expect(std.mem.indexOf(u8, up_buf[0..up_n], "X-Keep: yes\r\n") != null);

    const upstream_resp = "HTTP/1.1 200 OK\r\nX-Resp: original\r\nContent-Length: 2\r\n\r\nok";
    _ = try std.posix.write(upstream_fd, upstream_resp);
    try pumpUntilState(&conn, &listener, &ring, null, &reg, .forwarding_to_client);
    try std.testing.expect(conn.response_override == null);
    try std.testing.expectEqual(@as(u64, 0), reg.stats.modifications);

    pipeline.processConnection(&listener, &conn, &ring, null, null, null, null, &reg);
    var cli_buf: [1024]u8 = undefined;
    const cli_n = try std.posix.read(client_pair[1], &cli_buf);
    try std.testing.expectEqualStrings(upstream_resp, cli_buf[0..cli_n]);
}

test "Spec 406: request Drop returns standard 502 and marks plugin in telemetry" {
    const allocator = std.testing.allocator;
    var client_pair: [2]std.posix.fd_t = undefined;
    if (std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM | std.posix.SOCK.NONBLOCK, 0, &client_pair) != 0)
        return error.Unexpected;
    defer std.posix.close(client_pair[1]);

    var reg = plugin_mod.PluginRegistry.init(allocator);
    defer reg.deinit();
    try loadPluginFixture(allocator, &reg, "zig-out/lib/fixture_drop_request.so");

    var store = try @import("../session/store.zig").SessionStore.init(allocator, .{});
    defer store.deinit();

    var conn = Connection.init(allocator);
    defer conn.deinit();
    conn.client_fd = client_pair[0];
    conn.upstream_fd = -1;
    conn.state = .reading_request;
    const raw_req = "GET /blocked HTTP/1.1\r\nHost: example.com\r\n\r\n";
    @memcpy(conn.buf[0..raw_req.len], raw_req);
    conn.buf_len = raw_req.len;

    var listener = TestListener{};
    var ring = TestRing{};
    pipeline.processConnection(&listener, &conn, &ring, &store, null, null, null, &reg);

    try std.testing.expect(listener.closed);
    try std.testing.expectEqual(@as(usize, 1), store.len);
    const captured = store.get(1).?;
    try std.testing.expectEqual(@import("../session/store.zig").Outcome.dropped, captured.outcome);
    try std.testing.expectEqual(@import("../event/event.zig").EventState.dropped, ring.last.state);
    try std.testing.expectEqual(@as(?u16, 502), ring.last.status);
    try std.testing.expectEqual(@as(u64, 1), reg.stats.drops);
    try std.testing.expect(std.mem.indexOf(u8, reg.lastEvent(), "fixture_drop_request") != null);

    var cli_buf: [512]u8 = undefined;
    const cli_n = try std.posix.read(client_pair[1], &cli_buf);
    const wire = cli_buf[0..cli_n];
    try std.testing.expect(std.mem.startsWith(u8, wire, "HTTP/1.1 502 Bad Gateway\r\n"));
    try std.testing.expect(std.mem.indexOf(u8, wire, "Request dropped by plugin") != null);
    try std.testing.expect(std.mem.indexOf(u8, wire, "Connection: close\r\n") != null);
}

test "Spec 406: response Drop closes client without forwarding bytes" {
    const allocator = std.testing.allocator;
    var client_pair: [2]std.posix.fd_t = undefined;
    var upstream_pair: [2]std.posix.fd_t = undefined;
    if (std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM | std.posix.SOCK.NONBLOCK, 0, &client_pair) != 0)
        return error.Unexpected;
    if (std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM | std.posix.SOCK.NONBLOCK, 0, &upstream_pair) != 0) {
        std.posix.close(client_pair[0]);
        std.posix.close(client_pair[1]);
        return error.Unexpected;
    }
    defer std.posix.close(client_pair[1]);
    defer std.posix.close(upstream_pair[1]);

    var reg = plugin_mod.PluginRegistry.init(allocator);
    defer reg.deinit();
    try loadPluginFixture(allocator, &reg, "zig-out/lib/fixture_drop_response.so");

    var conn = Connection.init(allocator);
    defer conn.deinit();
    conn.client_fd = client_pair[0];
    conn.upstream_fd = upstream_pair[0];
    conn.state = .reading_response;
    conn.in_scope = true;
    conn.current_event = Event.init();
    conn.current_event.id = 9;
    conn.current_event.timestamp_ns = std.time.nanoTimestamp();
    conn.current_event.setMethod("GET");
    conn.current_event.setHost("example.com");
    conn.current_event.setPath("/");
    conn.has_current_event = true;

    const response = "HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nhello";
    _ = try std.posix.write(upstream_pair[1], response);

    var listener = TestListener{};
    var ring = TestRing{};
    pipeline.processConnection(&listener, &conn, &ring, null, null, null, null, &reg);
    try std.testing.expect(listener.closed);
    try std.testing.expectEqual(@import("../event/event.zig").EventState.dropped, ring.last.state);
    try std.testing.expectEqual(@as(u64, 1), reg.stats.drops);
    try std.testing.expect(std.mem.indexOf(u8, reg.lastEvent(), "fixture_drop_response") != null);

    var cli_buf: [64]u8 = undefined;
    const cli_n = std.posix.read(client_pair[1], &cli_buf) catch 0;
    try std.testing.expectEqual(@as(usize, 0), cli_n);
}
