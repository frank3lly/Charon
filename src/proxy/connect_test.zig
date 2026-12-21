const std = @import("std");
const connection = @import("../net/connection.zig");
const Connection = connection.Connection;
const connect = @import("connect.zig");
const ConnectHandler = connect.ConnectHandler;
const ca = @import("../crypto/ca.zig");
const forge = @import("../crypto/forge.zig");
const tls = @import("../tls/mod.zig");

test "CONNECT method parsing and fallback" {
    const allocator = std.testing.allocator;

    // Create non-blocking socketpair to capture 200 response
    var sv: [2]std.posix.fd_t = undefined;
    if (std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM | std.posix.SOCK.NONBLOCK, 0, &sv) != 0) {
        return error.Unexpected;
    }
    defer std.posix.close(sv[1]);

    var conn = Connection.init(allocator);
    defer conn.deinit();

    conn.client_fd = sv[0];
    conn.state = .reading_request;

    const connect_req = "CONNECT example.com:443 HTTP/1.1\r\nHost: example.com:443\r\n\r\n";
    @memcpy(conn.buf[0..connect_req.len], connect_req);
    conn.buf_len = connect_req.len;

    try ConnectHandler.handleConnect(&conn);

    // Verify connection state and TLS flag
    try std.testing.expectEqual(connection.ConnectionState.connect_received, conn.state);
    try std.testing.expect(conn.is_tls);
    try std.testing.expectEqualStrings("example.com", conn.getTargetHost());
    try std.testing.expectEqual(@as(u16, 443), conn.target_port);

    // Verify 200 Connection Established response received on client end
    var resp_buf: [256]u8 = undefined;
    const n = try std.posix.read(sv[1], &resp_buf);
    try std.testing.expect(n > 0);
    try std.testing.expect(std.mem.indexOf(u8, resp_buf[0..n], "200 Connection Established") != null);
}

test "CONNECT target parsing with custom and default ports" {
    const allocator = std.testing.allocator;

    var sv: [2]std.posix.fd_t = undefined;
    if (std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM | std.posix.SOCK.NONBLOCK, 0, &sv) != 0) {
        return error.Unexpected;
    }
    defer std.posix.close(sv[1]);

    var conn = Connection.init(allocator);
    defer conn.deinit();
    conn.client_fd = sv[0];

    // 1. Custom port
    try ConnectHandler.handleConnectWithTarget(&conn, "api.internal.net:8443");
    try std.testing.expectEqualStrings("api.internal.net", conn.getTargetHost());
    try std.testing.expectEqual(@as(u16, 8443), conn.target_port);

    // 2. Default port (no colon)
    try ConnectHandler.handleConnectWithTarget(&conn, "plainhost.org");
    try std.testing.expectEqualStrings("plainhost.org", conn.getTargetHost());
    try std.testing.expectEqual(@as(u16, 443), conn.target_port);
}

test "CONNECT buffer shifts pipelined ClientHello bytes" {
    const allocator = std.testing.allocator;

    var sv: [2]std.posix.fd_t = undefined;
    if (std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM | std.posix.SOCK.NONBLOCK, 0, &sv) != 0) {
        return error.Unexpected;
    }
    defer std.posix.close(sv[1]);

    var conn = Connection.init(allocator);
    defer conn.deinit();
    conn.client_fd = sv[0];

    // Simulate 50 bytes of CONNECT request and 10 bytes of pipelined ClientHello
    conn.buf_len = 60;
    conn.buf_consumed = 50;
    @memset(conn.buf[50..60], 0x16); // TLS record bytes

    try ConnectHandler.handleConnectWithTarget(&conn, "example.com:443");

    // After handleConnect, the 10 remaining bytes should be at the front of conn.buf
    try std.testing.expectEqual(@as(usize, 10), conn.buf_len);
    try std.testing.expectEqual(@as(usize, 0), conn.buf_consumed);
    try std.testing.expectEqual(@as(u8, 0x16), conn.buf[0]);
    try std.testing.expectEqual(@as(u8, 0x16), conn.buf[9]);
}

test "End-to-end CONNECT to TLS intercept setup" {
    const allocator = std.testing.allocator;

    try tls.TlsEngine.initGlobal();
    defer tls.TlsEngine.deinitGlobal();

    // 1. Setup Root CA and Forge
    var random_val: u32 = undefined;
    std.crypto.random.bytes(std.mem.asBytes(&random_val));
    var dir_buf: [64]u8 = undefined;
    const test_dir = try std.fmt.bufPrint(&dir_buf, "/tmp/charon_connect_test_{x}", .{random_val});
    defer std.fs.cwd().deleteTree(test_dir) catch {};

    var root_ca = try ca.RootCa.initWithConfig(allocator, .{
        .dir_path = test_dir,
        .print_instructions = false,
    });
    defer root_ca.deinit(allocator);

    var cert_forge = forge.CertificateForge.init(allocator, &root_ca);
    defer cert_forge.deinit();

    ConnectHandler.init(&cert_forge);

    // 2. Setup client socket
    var sv: [2]std.posix.fd_t = undefined;
    if (std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM | std.posix.SOCK.NONBLOCK, 0, &sv) != 0) {
        return error.Unexpected;
    }
    defer std.posix.close(sv[1]);

    var conn = Connection.init(allocator);
    defer conn.deinit();
    conn.client_fd = sv[0];

    // 3. Handle CONNECT
    try ConnectHandler.handleConnectWithTarget(&conn, "intercept.local:443");
    try std.testing.expectEqual(connection.ConnectionState.connect_received, conn.state);

    // 4. Place synthetic ClientHello with SNI "intercept.local" in conn.buf
    // A minimal synthetic ClientHello
    const sni_name = "intercept.local";
    var ch_buf: [128]u8 = undefined;
    var fbs = std.io.fixedBufferStream(&ch_buf);
    const writer = fbs.writer();

    try writer.writeAll(&[_]u8{ 0x16, 0x03, 0x01, 0x00, 0x00 }); // Record
    try writer.writeAll(&[_]u8{ 0x01, 0x00, 0x00, 0x00 }); // Handshake
    try writer.writeAll(&[_]u8{ 0x03, 0x03 }); // Version
    try writer.writeByteNTimes(0, 32); // Random
    try writer.writeByte(0x00); // Session ID
    try writer.writeAll(&[_]u8{ 0x00, 0x02, 0x13, 0x01 }); // Ciphers
    try writer.writeAll(&[_]u8{ 0x01, 0x00 }); // Compression

    const ext_len_pos = fbs.pos;
    try writer.writeAll(&[_]u8{ 0x00, 0x00 }); // Ext len

    const sni_name_len: u16 = @intCast(sni_name.len);
    const sni_list_len: u16 = sni_name_len + 3;
    const sni_ext_len: u16 = sni_list_len + 2;

    try writer.writeInt(u16, 0x0000, .big); // SNI
    try writer.writeInt(u16, sni_ext_len, .big);
    try writer.writeInt(u16, sni_list_len, .big);
    try writer.writeByte(0x00);
    try writer.writeInt(u16, sni_name_len, .big);
    try writer.writeAll(sni_name);

    const total_len = fbs.pos;
    const record_len: u16 = @intCast(total_len - 5);
    const handshake_len: u32 = @intCast(total_len - 9);
    const ext_len: u16 = @intCast(total_len - ext_len_pos - 2);

    ch_buf[3] = @intCast((record_len >> 8) & 0xFF);
    ch_buf[4] = @intCast(record_len & 0xFF);
    ch_buf[6] = @intCast((handshake_len >> 16) & 0xFF);
    ch_buf[7] = @intCast((handshake_len >> 8) & 0xFF);
    ch_buf[8] = @intCast(handshake_len & 0xFF);
    ch_buf[ext_len_pos] = @intCast((ext_len >> 8) & 0xFF);
    ch_buf[ext_len_pos + 1] = @intCast(ext_len & 0xFF);

    @memcpy(conn.buf[0..total_len], ch_buf[0..total_len]);
    conn.buf_len = total_len;

    // 5. Try init server TLS
    const initialized = try ConnectHandler.tryInitServerTls(&conn, allocator);
    try std.testing.expect(initialized);
    try std.testing.expectEqual(connection.ConnectionState.tls_handshake_client, conn.state);
    try std.testing.expect(conn.tls_client_ctx != null);
}

// ---------------------------------------------------------------------------
// Spec 407: HTTP/2 awareness (ALPN, downgrade, prior knowledge, badges)
// ---------------------------------------------------------------------------

const event_mod = @import("../event/event.zig");
const pipeline_mod = @import("pipeline.zig");
const store_mod = @import("../session/store.zig");
const SessionStore = store_mod.SessionStore;

const H2TestListener = struct {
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

const H2TestRing = struct {
    count: usize = 0,
    last: event_mod.Event = event_mod.Event.init(),
    pub fn publish(self: *@This(), event: event_mod.Event) void {
        self.count += 1;
        self.last = event;
    }
};

const H2TestIdentity = struct {
    allocator: std.mem.Allocator,
    dir_path: []u8,
    root_ca: *ca.RootCa,
    cert_forge: *forge.CertificateForge,
    cert_pem: []u8,
    key_pem: []u8,

    fn init(allocator: std.mem.Allocator, hostname: []const u8) !H2TestIdentity {
        var random_val: u32 = undefined;
        std.crypto.random.bytes(std.mem.asBytes(&random_val));
        const dir_path = try std.fmt.allocPrint(allocator, "/tmp/opencode/charon_h2_{x}_{d}", .{ random_val, std.posix.system.getpid() });
        errdefer allocator.free(dir_path);
        const root_ca = try allocator.create(ca.RootCa);
        errdefer allocator.destroy(root_ca);
        root_ca.* = try ca.RootCa.initWithConfig(allocator, .{ .dir_path = dir_path, .print_instructions = false });
        errdefer root_ca.deinit(allocator);
        const cert_forge = try allocator.create(forge.CertificateForge);
        errdefer allocator.destroy(cert_forge);
        cert_forge.* = forge.CertificateForge.init(allocator, root_ca);
        const leaf = try cert_forge.getOrCreate(hostname);
        const cert_pem = try leaf.toPem(allocator);
        errdefer allocator.free(cert_pem);
        const key_pem = try ca.encodeEcPrivateKeyPem(allocator, leaf.key_pair);
        errdefer allocator.free(key_pem);
        return .{
            .allocator = allocator,
            .dir_path = dir_path,
            .root_ca = root_ca,
            .cert_forge = cert_forge,
            .cert_pem = cert_pem,
            .key_pem = key_pem,
        };
    }

    fn deinit(self: *H2TestIdentity) void {
        self.allocator.free(self.cert_pem);
        self.allocator.free(self.key_pem);
        self.cert_forge.deinit();
        self.allocator.destroy(self.cert_forge);
        self.root_ca.deinit(self.allocator);
        self.allocator.destroy(self.root_ca);
        std.fs.cwd().deleteTree(self.dir_path) catch {};
        self.allocator.free(self.dir_path);
    }
};

const FixtureMode = enum {
    h2_accept_h1,
    h2_reject_then_h1_ok,
    h2_only_strict,
};

const FixtureConn = struct {
    request: [4096]u8 = [_]u8{0} ** 4096,
    request_len: usize = 0,
    selected_alpn: event_mod.Alpn = .none,
    tls_version: event_mod.TlsVersion = .unknown,
    handshake_ok: bool = false,
};

fn fixtureReadHeaders(stream: tls.TlsStream, rec: *FixtureConn, stop: *const std.atomic.Value(bool), max_tries: usize) void {
    var tries: usize = 0;
    while (tries < max_tries and rec.request_len < rec.request.len) : (tries += 1) {
        if (stop.load(.acquire)) return;
        const n = stream.read(rec.request[rec.request_len..]) catch |err| switch (err) {
            error.ReadWouldBlock, error.WriteWouldBlock => {
                std.time.sleep(1 * std.time.ns_per_ms);
                continue;
            },
            else => return,
        };
        if (n == 0) return;
        rec.request_len += n;
        if (std.mem.indexOf(u8, rec.request[0..rec.request_len], "\r\n\r\n") != null) return;
    }
}

fn fixtureWriteAll(stream: tls.TlsStream, data: []const u8, stop: *const std.atomic.Value(bool), max_tries: usize) void {
    var sent: usize = 0;
    var tries: usize = 0;
    while (sent < data.len and tries < max_tries) : (tries += 1) {
        if (stop.load(.acquire)) return;
        const n = stream.write(data[sent..]) catch |err| switch (err) {
            error.ReadWouldBlock, error.WriteWouldBlock => {
                std.time.sleep(1 * std.time.ns_per_ms);
                continue;
            },
            else => return,
        };
        if (n == 0) return;
        sent += n;
    }
}

const HttpsFixture = struct {
    cert_pem: []const u8,
    key_pem: []const u8,
    mode: FixtureMode,
    max_tls12: bool,
    listen_fd: std.posix.fd_t,
    port: u16,
    stop: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    conn_count: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    conns: [8]FixtureConn = undefined,
    thread: ?std.Thread = null,

    fn init(cert_pem: []const u8, key_pem: []const u8, mode: FixtureMode, max_tls12: bool) !HttpsFixture {
        const listen_fd = try std.posix.socket(
            std.posix.AF.INET,
            std.posix.SOCK.STREAM | std.posix.SOCK.NONBLOCK | std.posix.SOCK.CLOEXEC,
            std.posix.IPPROTO.TCP,
        );
        errdefer std.posix.close(listen_fd);
        var bind_addr = try std.net.Address.parseIp4("127.0.0.1", 0);
        try std.posix.bind(listen_fd, &bind_addr.any, bind_addr.getOsSockLen());
        try std.posix.listen(listen_fd, 8);
        var storage: std.posix.sockaddr.storage = undefined;
        var slen: std.posix.socklen_t = @sizeOf(std.posix.sockaddr.storage);
        try std.posix.getsockname(listen_fd, @ptrCast(&storage), &slen);
        const bound = std.net.Address.initPosix(@ptrCast(&storage));
        return .{
            .cert_pem = cert_pem,
            .key_pem = key_pem,
            .mode = mode,
            .max_tls12 = max_tls12,
            .listen_fd = listen_fd,
            .port = bound.getPort(),
        };
    }

    fn start(self: *HttpsFixture) !void {
        self.thread = try std.Thread.spawn(.{}, run, .{self});
    }

    fn deinit(self: *HttpsFixture) void {
        self.stop.store(true, .release);
        if (self.thread) |t| t.join();
        self.thread = null;
        std.posix.close(self.listen_fd);
    }

    fn run(self: *HttpsFixture) void {
        const server_alpn: tls.engine.ServerAlpnMode = switch (self.mode) {
            .h2_only_strict => .h2_only,
            .h2_accept_h1, .h2_reject_then_h1_ok => .h2_and_http1,
        };
        while (!self.stop.load(.acquire)) {
            const idx = self.conn_count.load(.acquire);
            if (idx >= self.conns.len) return;
            const fd = std.posix.accept(
                self.listen_fd,
                null,
                null,
                std.posix.SOCK.NONBLOCK | std.posix.SOCK.CLOEXEC,
            ) catch |err| switch (err) {
                error.WouldBlock => {
                    std.time.sleep(1 * std.time.ns_per_ms);
                    continue;
                },
                else => return,
            };
            if (fd < 0) continue;
            defer std.posix.close(fd);

            const ctx = tls.TlsEngine.createServerContextWithOptions(self.cert_pem, self.key_pem, .{
                .alpn = server_alpn,
                .max_tls12 = self.max_tls12,
            }) catch {
                self.conn_count.store(idx + 1, .release);
                continue;
            };
            defer tls.TlsEngine.freeContext(ctx);

            var rec = FixtureConn{};
            var hs_done = false;
            var tries: usize = 0;
            while (tries < 5000 and !self.stop.load(.acquire)) : (tries += 1) {
                const res = tls.TlsEngine.doHandshake(ctx, fd);
                if (res) |done| {
                    if (done) {
                        hs_done = true;
                        break;
                    }
                } else |_| break;
                std.time.sleep(1 * std.time.ns_per_ms);
            }
            rec.handshake_ok = hs_done;
            if (hs_done) {
                rec.selected_alpn = tls.TlsEngine.getSelectedAlpn(ctx);
                rec.tls_version = tls.TlsEngine.getNegotiatedTlsVersion(ctx);
            }
            if (hs_done) {
                const stream = tls.TlsStream{ .ctx = ctx, .fd = fd };
                const reject_h1 = (self.mode == .h2_only_strict) or
                    (self.mode == .h2_reject_then_h1_ok and rec.selected_alpn == .h2);
                if (reject_h1) {
                    fixtureReadHeaders(stream, &rec, &self.stop, 500);
                } else {
                    fixtureReadHeaders(stream, &rec, &self.stop, 2000);
                    const response = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok";
                    fixtureWriteAll(stream, response, &self.stop, 2000);
                    std.time.sleep(2 * std.time.ns_per_ms);
                }
            }
            self.conns[idx] = rec;
            self.conn_count.store(idx + 1, .release);
        }
    }
};

fn waitFixtureCount(fx: *HttpsFixture, expected: usize) !void {
    var tries: usize = 0;
    while (fx.conn_count.load(.acquire) < expected and tries < 3000) : (tries += 1) {
        std.time.sleep(1 * std.time.ns_per_ms);
    }
    try std.testing.expectEqual(expected, fx.conn_count.load(.acquire));
}

const ProxyHttpsResult = struct {
    ring: H2TestRing = .{},
    response_len: usize = 0,
    client_downstream_alpn: event_mod.Alpn = .none,
    client_downstream_tls: event_mod.TlsVersion = .unknown,
    closed: bool = false,
};

fn runProxyHttpsExchange(
    allocator: std.mem.Allocator,
    port: u16,
    request_bytes: []const u8,
    store: *SessionStore,
    response_buf: []u8,
) !ProxyHttpsResult {
    var result = ProxyHttpsResult{};
    var pair: [2]std.posix.fd_t = undefined;
    if (std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM | std.posix.SOCK.NONBLOCK, 0, &pair) != 0)
        return error.Unexpected;
    defer std.posix.close(pair[1]);

    var conn = Connection.init(allocator);
    defer conn.deinit();
    conn.client_fd = pair[0];
    conn.id = 40;
    conn.state = .reading_request;

    const connect_req = try std.fmt.allocPrint(allocator, "CONNECT 127.0.0.1:{d} HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\n\r\n", .{ port, port });
    defer allocator.free(connect_req);
    @memcpy(conn.buf[0..connect_req.len], connect_req);
    conn.buf_len = connect_req.len;

    var listener = H2TestListener{};
    pipeline_mod.processConnection(&listener, &conn, &result.ring, store, null, null, null, null);
    try std.testing.expectEqual(connection.ConnectionState.connect_received, conn.state);

    // Consume the plaintext "200 Connection Established" response.
    var plain_buf: [512]u8 = undefined;
    var plain_len: usize = 0;
    var tries: usize = 0;
    while (tries < 1000) : (tries += 1) {
        const n = std.posix.read(pair[1], plain_buf[plain_len..]) catch |err| switch (err) {
            error.WouldBlock => {
                std.time.sleep(1 * std.time.ns_per_ms);
                continue;
            },
            else => return err,
        };
        plain_len += n;
        if (std.mem.indexOf(u8, plain_buf[0..plain_len], "\r\n\r\n") != null) break;
    }
    try std.testing.expect(std.mem.indexOf(u8, plain_buf[0..plain_len], "200 Connection Established") != null);

    const client_ctx = try tls.TlsEngine.createClientContextWithVerifyAndAlpn("127.0.0.1", false, .both);
    defer tls.TlsEngine.freeContext(client_ctx);

    var client_done = false;
    tries = 0;
    while (tries < 8000) : (tries += 1) {
        if (!client_done) {
            client_done = tls.TlsEngine.doHandshake(client_ctx, pair[1]) catch return error.ClientHandshakeFailed;
        }
        pipeline_mod.processConnection(&listener, &conn, &result.ring, store, null, null, null, null);
        if (client_done and conn.state == .reading_request) break;
        if (listener.closed) return error.ClosedDuringHandshake;
        std.time.sleep(1 * std.time.ns_per_ms);
    }
    try std.testing.expect(client_done);
    try std.testing.expectEqual(connection.ConnectionState.reading_request, conn.state);
    result.client_downstream_alpn = tls.TlsEngine.getSelectedAlpn(client_ctx);
    result.client_downstream_tls = tls.TlsEngine.getNegotiatedTlsVersion(client_ctx);

    const stream = tls.TlsStream{ .ctx = client_ctx, .fd = pair[1] };
    var sent: usize = 0;
    tries = 0;
    while (sent < request_bytes.len and tries < 4000) : (tries += 1) {
        const n = stream.write(request_bytes[sent..]) catch |err| switch (err) {
            error.ReadWouldBlock, error.WriteWouldBlock => {
                std.time.sleep(1 * std.time.ns_per_ms);
                continue;
            },
            else => return err,
        };
        if (n == 0) return error.WriteZero;
        sent += n;
        pipeline_mod.processConnection(&listener, &conn, &result.ring, store, null, null, null, null);
    }
    try std.testing.expectEqual(request_bytes.len, sent);

    tries = 0;
    while (!listener.closed and tries < 8000) : (tries += 1) {
        pipeline_mod.processConnection(&listener, &conn, &result.ring, store, null, null, null, null);
        std.time.sleep(1 * std.time.ns_per_ms);
    }
    result.closed = listener.closed;
    try std.testing.expect(listener.closed);

    // Drain decrypted response bytes from the client side.
    tries = 0;
    while (tries < 4000 and result.response_len < response_buf.len) : (tries += 1) {
        const n = stream.read(response_buf[result.response_len..]) catch |err| switch (err) {
            error.ReadWouldBlock, error.WriteWouldBlock => {
                std.time.sleep(1 * std.time.ns_per_ms);
                continue;
            },
            error.ConnectionClosed => break,
            else => break,
        };
        if (n == 0) break;
        result.response_len += n;
    }
    return result;
}

fn countOpenFds() !usize {
    var dir = try std.fs.openDirAbsolute("/proc/self/fd", .{ .iterate = true });
    defer dir.close();
    var count: usize = 0;
    var it = dir.iterate();
    while (try it.next()) |_| count += 1;
    return count;
}

test "Spec 407: downstream ALPN selects only http/1.1; upstream records truth" {
    const allocator = std.testing.allocator;
    try tls.TlsEngine.initGlobal();
    defer tls.TlsEngine.deinitGlobal();

    var identity = try H2TestIdentity.init(allocator, "127.0.0.1");
    defer identity.deinit();

    // Cooperative client offers both h2 and http/1.1 -> server selects http/1.1.
    const cooperative_modes = [_]tls.engine.ClientAlpnMode{ .both, .http1_only };
    for (cooperative_modes) |client_alpn| {
        const server_ctx = try tls.TlsEngine.createServerContext(identity.cert_pem, identity.key_pem);
        defer tls.TlsEngine.freeContext(server_ctx);
        const client_ctx = try tls.TlsEngine.createClientContextWithAlpn("127.0.0.1", false, client_alpn);
        defer tls.TlsEngine.freeContext(client_ctx);
        var sv: [2]std.posix.fd_t = undefined;
        if (std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM | std.posix.SOCK.NONBLOCK, 0, &sv) != 0)
            return error.Unexpected;
        defer {
            std.posix.close(sv[0]);
            std.posix.close(sv[1]);
        }
        var client_done = false;
        var server_done = false;
        var tries: usize = 0;
        while ((!client_done or !server_done) and tries < 5000) : (tries += 1) {
            if (!client_done) client_done = try tls.TlsEngine.doHandshake(client_ctx, sv[0]);
            if (!server_done) server_done = try tls.TlsEngine.doHandshake(server_ctx, sv[1]);
            if (!client_done or !server_done) std.time.sleep(1 * std.time.ns_per_ms);
        }
        try std.testing.expect(client_done and server_done);
        try std.testing.expectEqual(event_mod.Alpn.http1, tls.TlsEngine.getSelectedAlpn(client_ctx));
        try std.testing.expectEqual(event_mod.Alpn.http1, tls.TlsEngine.getSelectedAlpn(server_ctx));
    }

    // Client offering only h2 gets no h2 selection and handshake still degrades.
    {
        const server_ctx2 = try tls.TlsEngine.createServerContext(identity.cert_pem, identity.key_pem);
        defer tls.TlsEngine.freeContext(server_ctx2);
        const h2_only_client = try tls.TlsEngine.createClientContextWithAlpn("127.0.0.1", false, .h2_only);
        defer tls.TlsEngine.freeContext(h2_only_client);
        var sv: [2]std.posix.fd_t = undefined;
        if (std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM | std.posix.SOCK.NONBLOCK, 0, &sv) != 0)
            return error.Unexpected;
        defer {
            std.posix.close(sv[0]);
            std.posix.close(sv[1]);
        }
        var client_done = false;
        var server_done = false;
        var tries: usize = 0;
        while ((!client_done or !server_done) and tries < 5000) : (tries += 1) {
            if (!client_done) client_done = try tls.TlsEngine.doHandshake(h2_only_client, sv[0]);
            if (!server_done) server_done = try tls.TlsEngine.doHandshake(server_ctx2, sv[1]);
            if (!client_done or !server_done) std.time.sleep(1 * std.time.ns_per_ms);
        }
        try std.testing.expect(client_done and server_done);
        try std.testing.expectEqual(event_mod.Alpn.none, tls.TlsEngine.getSelectedAlpn(h2_only_client));
    }
}

test "Spec 407: h2-negotiated upstream accepts H1 capture with H2 badge and TLS 1.3 truth" {
    const allocator = std.testing.allocator;
    try tls.TlsEngine.initGlobal();
    defer tls.TlsEngine.deinitGlobal();
    ConnectHandler.resetH2Cache();
    defer ConnectHandler.resetH2Cache();

    var identity = try H2TestIdentity.init(allocator, "127.0.0.1");
    defer identity.deinit();
    ConnectHandler.init(identity.cert_forge);
    ConnectHandler.setUpstreamVerify(false);
    defer ConnectHandler.setUpstreamVerify(true);

    var fixture = try HttpsFixture.init(identity.cert_pem, identity.key_pem, .h2_accept_h1, false);
    defer fixture.deinit();
    try fixture.start();

    var store = try SessionStore.init(allocator, .{});
    defer store.deinit();
    var resp_buf: [2048]u8 = undefined;
    const result = try runProxyHttpsExchange(
        allocator,
        fixture.port,
        "GET /h2test HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n",
        &store,
        &resp_buf,
    );
    try waitFixtureCount(&fixture, 1);

    // Downstream client negotiated http/1.1 only; upstream negotiated h2.
    try std.testing.expectEqual(event_mod.Alpn.http1, result.client_downstream_alpn);
    const rec = fixture.conns[0];
    try std.testing.expect(rec.handshake_ok);
    try std.testing.expectEqual(event_mod.Alpn.h2, rec.selected_alpn);
    try std.testing.expectEqual(event_mod.TlsVersion.tls13, rec.tls_version);
    try std.testing.expect(std.mem.startsWith(u8, rec.request[0..rec.request_len], "GET /h2test HTTP/1.1\r\n"));
    var req_parser = @import("../http/request_parser.zig").RequestParser.init();
    const parsed_h1 = (try req_parser.parse(rec.request[0..rec.request_len])).?;
    try std.testing.expectEqualStrings("GET", parsed_h1.request_line.raw_method);

    try std.testing.expect(std.mem.startsWith(u8, resp_buf[0..result.response_len], "HTTP/1.1 200 OK\r\n"));
    try std.testing.expect(std.mem.endsWith(u8, resp_buf[0..result.response_len], "\r\n\r\nok"));
    try std.testing.expectEqual(event_mod.H2Badge.h2, result.ring.last.h2_badge);
    try std.testing.expectEqual(event_mod.Alpn.h2, result.ring.last.alpn);
    try std.testing.expectEqual(event_mod.TlsVersion.tls13, result.ring.last.tls_version);
    try std.testing.expectEqualStrings("H2", result.ring.last.h2BadgeLabel());
    try std.testing.expectEqualStrings("h2", result.ring.last.protocolTag());
    try std.testing.expectEqual(@as(?u16, 200), result.ring.last.status);

    const captured = store.get(1).?;
    try std.testing.expectEqual(event_mod.Alpn.h2, captured.alpn);
    try std.testing.expectEqual(event_mod.TlsVersion.tls13, captured.tls_version);
    try std.testing.expectEqual(event_mod.H2Badge.h2, captured.h2_badge);
    try std.testing.expectEqual(store_mod.Outcome.forwarded, captured.outcome);
    try std.testing.expectEqual(@as(?u16, 200), captured.status);
}

test "Spec 407: strictly h2-only upstream retries h1-only then degrades to 502 h2-only" {
    const allocator = std.testing.allocator;
    try tls.TlsEngine.initGlobal();
    defer tls.TlsEngine.deinitGlobal();
    ConnectHandler.resetH2Cache();
    defer ConnectHandler.resetH2Cache();

    var identity = try H2TestIdentity.init(allocator, "127.0.0.1");
    defer identity.deinit();
    ConnectHandler.init(identity.cert_forge);
    ConnectHandler.setUpstreamVerify(false);
    defer ConnectHandler.setUpstreamVerify(true);

    var fixture = try HttpsFixture.init(identity.cert_pem, identity.key_pem, .h2_only_strict, false);
    defer fixture.deinit();
    try fixture.start();

    var store = try SessionStore.init(allocator, .{});
    defer store.deinit();
    var resp_buf: [2048]u8 = undefined;
    const start_ms = std.time.milliTimestamp();
    const result = try runProxyHttpsExchange(
        allocator,
        fixture.port,
        "GET /strict HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n",
        &store,
        &resp_buf,
    );
    const elapsed_ms = std.time.milliTimestamp() - start_ms;
    try std.testing.expect(elapsed_ms < 3000);
    try waitFixtureCount(&fixture, 2);

    // First attempt negotiated h2; retry offered only h1 and was rejected.
    try std.testing.expectEqual(event_mod.Alpn.h2, fixture.conns[0].selected_alpn);
    try std.testing.expect(fixture.conns[0].handshake_ok);
    try std.testing.expect(std.mem.startsWith(u8, fixture.conns[0].request[0..fixture.conns[0].request_len], "GET /strict HTTP/1.1\r\n"));
    try std.testing.expect(!fixture.conns[1].handshake_ok);

    // Clean 502 to the client, no hang.
    try std.testing.expect(std.mem.startsWith(u8, resp_buf[0..result.response_len], "HTTP/1.1 502 Bad Gateway\r\n"));
    try std.testing.expect(std.mem.indexOf(u8, resp_buf[0..result.response_len], "h2-only") != null);
    try std.testing.expectEqual(event_mod.H2Badge.h2_only, result.ring.last.h2_badge);
    try std.testing.expectEqual(@as(?u16, 502), result.ring.last.status);
    try std.testing.expectEqual(event_mod.EventState.failed, result.ring.last.state);
    try std.testing.expectEqualStrings("H2-only", result.ring.last.h2BadgeLabel());
    try std.testing.expectEqualStrings("h2-only", result.ring.last.protocolTag());

    const captured = store.get(1).?;
    try std.testing.expectEqual(store_mod.Outcome.failed, captured.outcome);
    try std.testing.expectEqual(event_mod.H2Badge.h2_only, captured.h2_badge);
    try std.testing.expectEqual(@as(?u16, 502), captured.status);
    try std.testing.expect(captured.error_text != null);
    try std.testing.expectEqualStrings("h2-only", captured.error_text.?);
    try std.testing.expect(ConnectHandler.isH1OnlyCached("127.0.0.1", fixture.port));
}

test "Spec 407: H1 retry closes abandoned h2 socket, avoids duplicate writes, and caches h1-only" {
    const allocator = std.testing.allocator;
    try tls.TlsEngine.initGlobal();
    defer tls.TlsEngine.deinitGlobal();
    ConnectHandler.resetH2Cache();
    defer ConnectHandler.resetH2Cache();

    var identity = try H2TestIdentity.init(allocator, "127.0.0.1");
    defer identity.deinit();
    ConnectHandler.init(identity.cert_forge);
    ConnectHandler.setUpstreamVerify(false);
    defer ConnectHandler.setUpstreamVerify(true);

    var fixture = try HttpsFixture.init(identity.cert_pem, identity.key_pem, .h2_reject_then_h1_ok, false);
    defer fixture.deinit();
    try fixture.start();

    const fds_before = try countOpenFds();
    var store1 = try SessionStore.init(allocator, .{});
    defer store1.deinit();
    var resp_buf: [2048]u8 = undefined;
    const req1 = "GET /retry-one HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n";
    const result1 = try runProxyHttpsExchange(allocator, fixture.port, req1, &store1, &resp_buf);
    try waitFixtureCount(&fixture, 2);

    try std.testing.expect(std.mem.endsWith(u8, resp_buf[0..result1.response_len], "\r\n\r\nok"));
    try std.testing.expectEqual(event_mod.H2Badge.h2, result1.ring.last.h2_badge);
    try std.testing.expectEqual(event_mod.Alpn.h2, result1.ring.last.alpn);

    // Connection 1: h2 negotiated, one H1 request written then rejected.
    // Connection 2: fresh h1-only TLS connection, one request written, response ok.
    try std.testing.expectEqual(event_mod.Alpn.h2, fixture.conns[0].selected_alpn);
    try std.testing.expectEqual(event_mod.Alpn.http1, fixture.conns[1].selected_alpn);
    const first_req = fixture.conns[0].request[0..fixture.conns[0].request_len];
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, first_req, "GET /retry-one HTTP/1.1"));
    const second_req = fixture.conns[1].request[0..fixture.conns[1].request_len];
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, second_req, "GET /retry-one HTTP/1.1"));
    try std.testing.expect(std.mem.indexOf(u8, first_req, "Host: 127.0.0.1:") != null);
    try std.testing.expectEqual(store_mod.Outcome.forwarded, store1.get(1).?.outcome);
    try std.testing.expectEqual(event_mod.H2Badge.h2, store1.get(1).?.h2_badge);
    try std.testing.expect(ConnectHandler.isH1OnlyCached("127.0.0.1", fixture.port));

    // Second exchange to the same host uses the cached h1-only path directly:
    // only one new upstream connection is made and it negotiates http/1.1.
    var store2 = try SessionStore.init(allocator, .{});
    defer store2.deinit();
    const req2 = "GET /retry-two HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n";
    const result2 = try runProxyHttpsExchange(allocator, fixture.port, req2, &store2, &resp_buf);
    try waitFixtureCount(&fixture, 3);
    try std.testing.expect(std.mem.endsWith(u8, resp_buf[0..result2.response_len], "\r\n\r\nok"));
    try std.testing.expectEqual(event_mod.Alpn.http1, fixture.conns[2].selected_alpn);
    try std.testing.expectEqual(event_mod.H2Badge.none, result2.ring.last.h2_badge);
    try std.testing.expectEqual(event_mod.Alpn.http1, result2.ring.last.alpn);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, fixture.conns[2].request[0..fixture.conns[2].request_len], "GET /retry-two HTTP/1.1"));

    // No fd leak: fixture still open + test fds return to baseline.
    const fds_after = try countOpenFds();
    try std.testing.expectEqual(fds_before, fds_after);
}

test "Spec 407: prior-knowledge H2 preface on tunnel is tagged and forwarded transparently" {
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

    var conn = Connection.init(allocator);
    defer conn.deinit();
    conn.client_fd = client_pair[0];
    conn.upstream_fd = upstream_pair[0];
    conn.state = .tunneling;
    conn.in_scope = false;
    conn.has_current_event = true;
    conn.current_event = event_mod.Event.init();
    conn.current_event.id = 77;
    conn.current_event.setMethod("CONNECT");
    conn.current_event.setHost("example.com");
    conn.current_event.setPath("example.com:443");
    conn.current_event.state = .intercepted;
    conn.current_event.status = 200;

    var listener = H2TestListener{};
    var ring = H2TestRing{};

    const preface = "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n";
    const payload = preface ++ "\x00\x00\x00\x04\x00\x00\x00\x00\x00binarydata";
    _ = try std.posix.write(client_pair[1], payload);
    pipeline_mod.processConnection(&listener, &conn, &ring, null, null, null, null, null);

    var up_buf: [256]u8 = undefined;
    var up_len: usize = 0;
    var tries: usize = 0;
    while (up_len < payload.len and tries < 2000) : (tries += 1) {
        pipeline_mod.processConnection(&listener, &conn, &ring, null, null, null, null, null);
        const n = std.posix.read(upstream_pair[1], up_buf[up_len..]) catch |err| switch (err) {
            error.WouldBlock => {
                std.time.sleep(1 * std.time.ns_per_ms);
                continue;
            },
            else => return err,
        };
        up_len += n;
    }
    try std.testing.expectEqualStrings(payload, up_buf[0..up_len]);
    try std.testing.expectEqual(event_mod.H2Badge.h2_prior_knowledge, ring.last.h2_badge);
    try std.testing.expectEqualStrings("h2-prior-knowledge", ring.last.protocolTag());
    try std.testing.expectEqualStrings("H2", ring.last.h2BadgeLabel());

    // Tunnel response bytes are transparently relayed and bytes after the
    // preface are not corrupted by scanning.
    const reply = "SERVER-RESPONSE-\x01\x02\x03";
    _ = try std.posix.write(upstream_pair[1], reply);
    var cli_buf: [128]u8 = undefined;
    var cli_len: usize = 0;
    tries = 0;
    while (cli_len < reply.len and tries < 2000) : (tries += 1) {
        pipeline_mod.processConnection(&listener, &conn, &ring, null, null, null, null, null);
        const n = std.posix.read(client_pair[1], cli_buf[cli_len..]) catch |err| switch (err) {
            error.WouldBlock => {
                std.time.sleep(1 * std.time.ns_per_ms);
                continue;
            },
            else => return err,
        };
        cli_len += n;
    }
    try std.testing.expectEqualStrings(reply, cli_buf[0..cli_len]);
}

test "Spec 407: TLS 1.2 fixture truth propagates to event and exchange" {
    const allocator = std.testing.allocator;
    try tls.TlsEngine.initGlobal();
    defer tls.TlsEngine.deinitGlobal();
    ConnectHandler.resetH2Cache();
    defer ConnectHandler.resetH2Cache();

    var identity = try H2TestIdentity.init(allocator, "127.0.0.1");
    defer identity.deinit();
    ConnectHandler.init(identity.cert_forge);
    ConnectHandler.setUpstreamVerify(false);
    defer ConnectHandler.setUpstreamVerify(true);

    var fixture = try HttpsFixture.init(identity.cert_pem, identity.key_pem, .h2_accept_h1, true);
    defer fixture.deinit();
    try fixture.start();

    var store = try SessionStore.init(allocator, .{});
    defer store.deinit();
    var resp_buf: [2048]u8 = undefined;
    const result = try runProxyHttpsExchange(
        allocator,
        fixture.port,
        "GET /tls12 HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n",
        &store,
        &resp_buf,
    );
    try waitFixtureCount(&fixture, 1);
    try std.testing.expectEqual(event_mod.TlsVersion.tls12, fixture.conns[0].tls_version);
    try std.testing.expectEqual(event_mod.TlsVersion.tls12, result.ring.last.tls_version);
    try std.testing.expectEqual(event_mod.TlsVersion.tls12, store.get(1).?.tls_version);
    // Downstream client likely negotiated TLS 1.3; event truth follows upstream.
    try std.testing.expectEqual(event_mod.H2Badge.h2, result.ring.last.h2_badge);
    try std.testing.expectEqualStrings("1.2", result.ring.last.tlsVersionLabel());
    try std.testing.expectEqualStrings("h2", result.ring.last.alpnLabel());
}

test "Spec 407: in-scope CONNECT prior-knowledge preface switches to transparent tunnel" {
    const allocator = std.testing.allocator;

    // Raw TCP upstream listener.
    const listen_fd = try std.posix.socket(
        std.posix.AF.INET,
        std.posix.SOCK.STREAM | std.posix.SOCK.NONBLOCK | std.posix.SOCK.CLOEXEC,
        std.posix.IPPROTO.TCP,
    );
    defer std.posix.close(listen_fd);
    var bind_addr = try std.net.Address.parseIp4("127.0.0.1", 0);
    try std.posix.bind(listen_fd, &bind_addr.any, bind_addr.getOsSockLen());
    try std.posix.listen(listen_fd, 4);
    var storage: std.posix.sockaddr.storage = undefined;
    var slen: std.posix.socklen_t = @sizeOf(std.posix.sockaddr.storage);
    try std.posix.getsockname(listen_fd, @ptrCast(&storage), &slen);
    const bound = std.net.Address.initPosix(@ptrCast(&storage));
    const raw_port = bound.getPort();

    var pair: [2]std.posix.fd_t = undefined;
    if (std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM | std.posix.SOCK.NONBLOCK, 0, &pair) != 0)
        return error.Unexpected;
    defer std.posix.close(pair[1]);

    var conn = Connection.init(allocator);
    defer conn.deinit();
    conn.client_fd = pair[0];
    conn.state = .connect_received;
    conn.is_tls = true;
    conn.in_scope = true;
    conn.setTargetHost("127.0.0.1", raw_port);
    conn.has_current_event = true;
    conn.current_event = event_mod.Event.init();
    conn.current_event.id = 91;
    conn.current_event.setMethod("CONNECT");
    conn.current_event.setHost("127.0.0.1");
    conn.current_event.setPath("127.0.0.1:443");
    conn.current_event.state = .intercepted;
    conn.current_event.status = 200;

    var listener = H2TestListener{};
    var ring = H2TestRing{};

    const preface_payload = "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\nTUNNELED";
    _ = try std.posix.write(pair[1], preface_payload);
    pipeline_mod.processConnection(&listener, &conn, &ring, null, null, null, null, null);
    try std.testing.expectEqual(connection.ConnectionState.tunneling, conn.state);
    try std.testing.expect(!conn.is_tls);
    try std.testing.expect(!conn.in_scope);
    try std.testing.expectEqual(event_mod.H2Badge.h2_prior_knowledge, ring.last.h2_badge);
    try std.testing.expectEqualStrings("h2-prior-knowledge", ring.last.protocolTag());

    // Accept the raw upstream connection initiated by the tunnel switch.
    var up_fd: std.posix.fd_t = -1;
    var tries: usize = 0;
    while (up_fd < 0 and tries < 2000) : (tries += 1) {
        up_fd = std.posix.accept(listen_fd, null, null, std.posix.SOCK.NONBLOCK | std.posix.SOCK.CLOEXEC) catch |err| switch (err) {
            error.WouldBlock => {
                pipeline_mod.processConnection(&listener, &conn, &ring, null, null, null, null, null);
                std.time.sleep(1 * std.time.ns_per_ms);
                continue;
            },
            else => return err,
        };
    }
    try std.testing.expect(up_fd >= 0);
    defer std.posix.close(up_fd);

    var up_buf: [128]u8 = undefined;
    var up_len: usize = 0;
    tries = 0;
    while (up_len < preface_payload.len and tries < 2000) : (tries += 1) {
        pipeline_mod.processConnection(&listener, &conn, &ring, null, null, null, null, null);
        const n = std.posix.read(up_fd, up_buf[up_len..]) catch |err| switch (err) {
            error.WouldBlock => {
                std.time.sleep(1 * std.time.ns_per_ms);
                continue;
            },
            else => return err,
        };
        up_len += n;
    }
    try std.testing.expectEqualStrings(preface_payload, up_buf[0..up_len]);

    const reply = "RAW-UPSTREAM-REPLY";
    _ = try std.posix.write(up_fd, reply);
    var cli_buf: [128]u8 = undefined;
    var cli_len: usize = 0;
    tries = 0;
    while (cli_len < reply.len and tries < 2000) : (tries += 1) {
        pipeline_mod.processConnection(&listener, &conn, &ring, null, null, null, null, null);
        const n = std.posix.read(pair[1], cli_buf[cli_len..]) catch |err| switch (err) {
            error.WouldBlock => {
                std.time.sleep(1 * std.time.ns_per_ms);
                continue;
            },
            else => return err,
        };
        cli_len += n;
    }
    try std.testing.expectEqualStrings(reply, cli_buf[0..cli_len]);
}
