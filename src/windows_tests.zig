const std = @import("std");
const builtin = @import("builtin");
const Charon = struct {
    pub const net = @import("net/mod.zig");
    pub const proxy = @import("proxy/mod.zig");
    pub const session = @import("session/mod.zig");
    pub const event = @import("event/mod.zig");
    pub const intercept = @import("intercept/mod.zig");
    pub const crypto = @import("crypto/mod.zig");
    pub const shutdown = @import("shutdown.zig");
    pub const platform = @import("platform.zig");
};

const terminal_windows = @import("tui/terminal_windows.zig");

test "Windows: console key translation maps Ctrl+Enter, arrows, and resize-safe keys" {
    const ctrl_enter = terminal_windows.Terminal.translateKey(0x0D, '\r', 0x0008, true);
    try std.testing.expectEqual(terminal_windows.Key.enter, ctrl_enter.key);
    try std.testing.expect(ctrl_enter.modifiers.ctrl);
    try std.testing.expect(!ctrl_enter.modifiers.alt);
    try std.testing.expect(!ctrl_enter.modifiers.shift);

    const plain_enter = terminal_windows.Terminal.translateKey(0x0D, '\r', 0, true);
    try std.testing.expectEqual(terminal_windows.Key.enter, plain_enter.key);
    try std.testing.expect(!plain_enter.modifiers.ctrl);

    const up = terminal_windows.Terminal.translateKey(0x26, 0, 0, true);
    try std.testing.expectEqual(terminal_windows.Key.up, up.key);
    const shift_tab = terminal_windows.Terminal.translateKey(0x09, '\t', 0x0010, true);
    try std.testing.expectEqual(terminal_windows.Key.tab, shift_tab.key);
    try std.testing.expect(shift_tab.modifiers.shift);

    const key_up_event = terminal_windows.Terminal.translateKey(0x0D, '\r', 0, false);
    try std.testing.expectEqual(terminal_windows.Key.none, key_up_event.key);
}

const FixtureServer = struct {
    listen_fd: Charon.net.sys.Sock,
    port: u16,
    stop: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    done: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    thread: ?std.Thread = null,

    fn start() !FixtureServer {
        const sys = Charon.net.sys;
        const fd = try sys.socket(
            @intCast(std.posix.AF.INET),
            @intCast(std.posix.SOCK.STREAM | std.posix.SOCK.NONBLOCK),
            @intCast(std.posix.IPPROTO.TCP),
        );
        errdefer sys.close(fd);
        var addr = try std.net.Address.parseIp4("127.0.0.1", 0);
        try sys.bind(fd, &addr.any, addr.getOsSockLen());
        try sys.listen(fd, 4);
        var storage: std.posix.sockaddr.storage = undefined;
        var slen: std.posix.socklen_t = @sizeOf(std.posix.sockaddr.storage);
        try sys.getsockname(fd, @ptrCast(&storage), &slen);
        const bound = std.net.Address.initPosix(@ptrCast(&storage));
        return .{ .listen_fd = fd, .port = bound.getPort() };
    }

    fn run(self: *FixtureServer) void {
        const sys = Charon.net.sys;
        defer self.done.store(true, .release);
        var tries: usize = 0;
        var fd: sys.Sock = sys.invalid_sock;
        while (!self.stop.load(.acquire) and tries < 5000) : (tries += 1) {
            fd = sys.accept(self.listen_fd, null, null, std.posix.SOCK.NONBLOCK) catch |err| switch (err) {
                error.WouldBlock => {
                    std.time.sleep(1 * std.time.ns_per_ms);
                    continue;
                },
                else => return,
            };
            break;
        }
        if (!sys.isValid(fd)) return;
        defer sys.close(fd);

        var req_buf: [2048]u8 = undefined;
        var req_len: usize = 0;
        tries = 0;
        while (tries < 3000 and req_len < req_buf.len) : (tries += 1) {
            const n = sys.read(fd, req_buf[req_len..]) catch |err| switch (err) {
                error.WouldBlock => {
                    std.time.sleep(1 * std.time.ns_per_ms);
                    continue;
                },
                else => break,
            };
            if (n == 0) break;
            req_len += n;
            if (std.mem.indexOf(u8, req_buf[0..req_len], "\r\n\r\n") != null) break;
        }
        const response = "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok";
        var sent: usize = 0;
        tries = 0;
        while (sent < response.len and tries < 3000) : (tries += 1) {
            const n = sys.write(fd, response[sent..]) catch |err| switch (err) {
                error.WouldBlock => {
                    std.time.sleep(1 * std.time.ns_per_ms);
                    continue;
                },
                else => break,
            };
            if (n == 0) break;
            sent += n;
        }
        std.time.sleep(5 * std.time.ns_per_ms);
    }

    fn deinit(self: *FixtureServer) void {
        if (self.listen_fd == Charon.net.sys.invalid_sock) return;
        self.stop.store(true, .release);
        if (self.thread) |t| t.join();
        self.thread = null;
        Charon.net.sys.close(self.listen_fd);
        self.listen_fd = Charon.net.sys.invalid_sock;
    }
};

test "Windows: loopback fixture HTTP proxy via IOCP loop and clean shutdown" {
    if (comptime builtin.os.tag != .windows) return;
    const allocator = std.testing.allocator;
    const sys = Charon.net.sys;
    sys.init();

    var fixture = try FixtureServer.start();
    defer fixture.deinit();
    fixture.thread = try std.Thread.spawn(.{}, FixtureServer.run, .{&fixture});

    var listener = try Charon.net.TcpListener.init(allocator, .{
        .bind_address = "127.0.0.1",
        .port = 0,
        .max_connections = 8,
    });
    var listener_owned = true;
    defer if (listener_owned) listener.deinit();
    try listener.start();
    const proxy_port = try listener.getPort();

    var store = try Charon.session.SessionStore.init(allocator, .{});
    defer store.deinit();
    const RB = Charon.event.RingBuffer(1024);
    const ring = try RB.init(allocator);
    defer ring.deinit();
    var intercept = try Charon.intercept.InterceptController.init(allocator, .{});
    defer intercept.deinit();

    const client = try sys.socket(
        @intCast(std.posix.AF.INET),
        @intCast(std.posix.SOCK.STREAM | std.posix.SOCK.NONBLOCK),
        @intCast(std.posix.IPPROTO.TCP),
    );
    defer sys.close(client);
    var proxy_addr = try std.net.Address.parseIp4("127.0.0.1", proxy_port);
    sys.connect(client, &proxy_addr.any, proxy_addr.getOsSockLen()) catch |err| switch (err) {
        error.WouldBlock => {},
        else => return err,
    };

    const request = try std.fmt.allocPrint(allocator, "GET http://127.0.0.1:{d}/win HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nConnection: close\r\n\r\n", .{ fixture.port, fixture.port });
    defer allocator.free(request);
    var sent: usize = 0;
    var tries: usize = 0;
    while (sent < request.len and tries < 2000) : (tries += 1) {
        const n = sys.write(client, request[sent..]) catch |err| switch (err) {
            error.WouldBlock => {
                std.time.sleep(1 * std.time.ns_per_ms);
                continue;
            },
            else => return err,
        };
        sent += n;
    }
    try std.testing.expectEqual(request.len, sent);

    var resp_buf: [2048]u8 = undefined;
    var resp_len: usize = 0;
    var ev_buf: [16]Charon.event.Event = undefined;
    tries = 0;
    while (tries < 5000 and resp_len < resp_buf.len) : (tries += 1) {
        _ = try listener.tick(10);
        for (listener.connections) |*conn| {
            Charon.proxy.processConnection(&listener, conn, ring, &store, &intercept, null, null, null);
        }
        _ = intercept.sweepExpired(std.time.nanoTimestamp(), &listener, &store, ring);
        _ = ring.read(&ev_buf);
        const n = sys.read(client, resp_buf[resp_len..]) catch |err| switch (err) {
            error.WouldBlock => {
                std.time.sleep(1 * std.time.ns_per_ms);
                continue;
            },
            error.ConnectionClosed => break,
            else => return err,
        };
        if (n == 0) break;
        resp_len += n;
        if (std.mem.indexOf(u8, resp_buf[0..resp_len], "\r\n\r\nok") != null) break;
    }
    try std.testing.expect(std.mem.startsWith(u8, resp_buf[0..resp_len], "HTTP/1.1 200 OK\r\n"));
    try std.testing.expect(std.mem.endsWith(u8, resp_buf[0..resp_len], "\r\n\r\nok"));
    try std.testing.expectEqual(@as(usize, 1), store.len);
    try std.testing.expectEqual(@as(?u16, 200), store.get(1).?.status);

    // CA generation/loading uses the platform path layer and works on Windows.
    const ca_dir = try std.fmt.allocPrint(allocator, "{s}\\charon-test-ca-{d}", .{ Charon.platform.tmpDirFallback(), Charon.platform.pid() });
    defer allocator.free(ca_dir);
    defer std.fs.cwd().deleteTree(ca_dir) catch {};
    var root_ca = try Charon.crypto.RootCa.initWithConfig(allocator, .{ .dir_path = ca_dir, .print_instructions = false });
    root_ca.deinit(allocator);

    // SIGTERM-equivalent Windows shutdown path: console control handler state
    // and coordinator teardown order are identical to POSIX.
    try Charon.shutdown.installSignalHandlers();
    defer Charon.shutdown.resetStateForTesting();
    Charon.shutdown.requestShutdown(.user_quit);
    try std.testing.expect(Charon.shutdown.isShutdownRequested());

    var coord = Charon.shutdown.Coordinator{
        .allocator = allocator,
        .listener = &listener,
        .listener_bound = true,
    };
    listener_owned = false;
    const code = coord.teardown(.sigterm);
    try std.testing.expectEqual(@as(u8, 0), code);
    try std.testing.expectEqual(Charon.shutdown.ShutdownPhase.complete, Charon.shutdown.getPhase());
}
