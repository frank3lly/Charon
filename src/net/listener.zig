const std = @import("std");
const Connection = @import("connection.zig").Connection;
const ConnectionState = @import("connection.zig").ConnectionState;
const event_loop_mod = @import("event_loop.zig");
const EventLoop = event_loop_mod.EventLoop;
const Token = event_loop_mod.Token;
const Interest = event_loop_mod.Interest;
const ReadyEvent = event_loop_mod.ReadyEvent;
const ResourceKind = event_loop_mod.ResourceKind;
const makeToken = event_loop_mod.makeToken;
const decodeToken = event_loop_mod.decodeToken;

pub const ListenerConfig = struct {
    bind_address: []const u8 = "127.0.0.1",
    port: u16 = 8080,
    backlog: u31 = 512,
    max_connections: usize = 256,
    epoll_max_events: u32 = 64,
    connection_timeout_ms: u64 = 30000, // 30s timeout for inactive connections
};

pub const TcpListener = struct {
    allocator: std.mem.Allocator,
    config: ListenerConfig,
    listen_fd: i32,
    event_loop: ?EventLoop,
    connections: []Connection,
    next_connection_id: u64,
    running: bool,
    ready_buf: [256]ReadyEvent = undefined,

    pub fn init(allocator: std.mem.Allocator, config: ListenerConfig) !TcpListener {
        const connections = try allocator.alloc(Connection, config.max_connections);
        errdefer allocator.free(connections);

        var initialized_count: usize = 0;
        errdefer {
            for (connections[0..initialized_count]) |*conn| {
                conn.deinit();
            }
        }

        for (connections) |*conn| {
            conn.* = Connection.init(allocator);
            initialized_count += 1;
        }

        var loop = try EventLoop.init(allocator);
        errdefer loop.deinit();

        return TcpListener{
            .allocator = allocator,
            .config = config,
            .listen_fd = -1,
            .event_loop = loop,
            .connections = connections,
            .next_connection_id = 1,
            .running = false,
        };
    }

    pub fn deinit(self: *TcpListener) void {
        self.stop();
        if (self.event_loop) |*loop| {
            loop.deinit();
            self.event_loop = null;
        }
        for (self.connections) |*conn| {
            conn.deinit();
        }
        self.allocator.free(self.connections);
    }

    pub fn start(self: *TcpListener) !void {
        if (self.running) return;

        if (self.event_loop == null) {
            self.event_loop = try EventLoop.init(self.allocator);
        }

        const addr = try std.net.Address.parseIp4(self.config.bind_address, self.config.port);
        const sock = try std.posix.socket(
            std.posix.AF.INET,
            std.posix.SOCK.STREAM | std.posix.SOCK.NONBLOCK | std.posix.SOCK.CLOEXEC,
            std.posix.IPPROTO.TCP,
        );
        errdefer std.posix.close(sock);

        try std.posix.setsockopt(
            sock,
            std.posix.SOL.SOCKET,
            std.posix.SO.REUSEADDR,
            &std.mem.toBytes(@as(c_int, 1)),
        );

        try std.posix.bind(sock, &addr.any, addr.getOsSockLen());
        try std.posix.listen(sock, self.config.backlog);

        const listener_token = makeToken(.listener, 1, 0);
        try self.event_loop.?.add(sock, listener_token, .{ .read = true });

        self.listen_fd = sock;
        self.running = true;
    }

    pub fn stopListening(self: *TcpListener) void {
        if (self.listen_fd >= 0) {
            if (self.event_loop) |*loop| {
                loop.remove(self.listen_fd) catch {};
            }
            std.posix.close(self.listen_fd);
            self.listen_fd = -1;
        }
    }

    pub fn closeAllConnections(self: *TcpListener) void {
        for (self.connections) |*conn| {
            if (conn.state != .idle) {
                self.closeConnection(conn);
            }
        }
    }

    pub fn stop(self: *TcpListener) void {
        if (!self.running) return;
        self.running = false;
        self.stopListening();
        self.closeAllConnections();
    }

    pub fn tick(self: *TcpListener, timeout_ms: i32) !usize {
        if (!self.running) return error.NotRunning;
        var loop = &(self.event_loop orelse return error.NotRunning);

        const timeout_ns: ?u64 = if (timeout_ms < 0)
            null
        else if (timeout_ms == 0)
            0
        else
            @as(u64, @intCast(timeout_ms)) * std.time.ns_per_ms;

        const count = try loop.wait(&self.ready_buf, timeout_ns);

        for (self.ready_buf[0..count]) |ev| {
            const decoded = decodeToken(ev.token);
            const kind = decoded.kind orelse continue;

            switch (kind) {
                .listener => {
                    if (ev.readable) {
                        try self.acceptNewConnections();
                    }
                },
                .proxy_connection => {
                    const slot: usize = @intCast(decoded.slot);
                    if (slot >= self.connections.len) continue;
                    const conn = &self.connections[slot];
                    if (conn.state == .idle) continue;

                    self.handleConnectionEvent(conn, ev);
                },
                else => {},
            }
        }

        self.sweepTimeouts();

        return count;
    }

    pub fn getListenAddress(self: *const TcpListener) !std.net.Address {
        if (self.listen_fd < 0) return error.NotListening;
        var addr: std.net.Address = undefined;
        var len: std.posix.socklen_t = @sizeOf(std.net.Address);
        try std.posix.getsockname(self.listen_fd, &addr.any, &len);
        return addr;
    }

    pub fn getPort(self: *const TcpListener) !u16 {
        const addr = try self.getListenAddress();
        return addr.getPort();
    }

    pub fn activeConnectionCount(self: *const TcpListener) usize {
        var cnt: usize = 0;
        for (self.connections) |*conn| {
            if (conn.state != .idle) {
                cnt += 1;
            }
        }
        return cnt;
    }

    fn acceptNewConnections(self: *TcpListener) !void {
        while (true) {
            var client_addr: std.net.Address = undefined;
            var client_addr_len: std.posix.socklen_t = @sizeOf(std.net.Address);

            const client_fd = std.posix.accept(
                self.listen_fd,
                &client_addr.any,
                &client_addr_len,
                std.posix.SOCK.NONBLOCK | std.posix.SOCK.CLOEXEC,
            ) catch |err| switch (err) {
                error.WouldBlock => break,
                error.ConnectionAborted => continue,
                else => {
                    std.log.err("accept error: {}", .{err});
                    break;
                },
            };

            const slot_result = self.allocConnectionSlotIndexed();
            const slot_index = slot_result.index;
            const conn = slot_result.conn orelse {
                std.log.warn("Max connections ({d}) reached, dropping incoming connection", .{self.config.max_connections});
                std.posix.close(client_fd);
                break;
            };

            conn.id = self.next_connection_id;
            self.next_connection_id +%= 1;
            conn.client_fd = client_fd;
            conn.client_addr = client_addr;
            conn.upstream_fd = -1;
            conn.upstream_addr = null;
            conn.state = .reading_request;
            conn.buf_len = 0;
            conn.buf_consumed = 0;
            conn.last_activity_ns = std.time.nanoTimestamp();

            const conn_token = makeToken(.proxy_connection, 1, @intCast(slot_index));
            if (self.event_loop) |*loop| {
                loop.add(client_fd, conn_token, .{ .read = true }) catch |err| {
                    std.log.err("EventLoop add client_fd error: {}", .{err});
                    self.closeConnection(conn);
                };
            }
        }
    }

    fn allocConnectionSlotIndexed(self: *TcpListener) struct { conn: ?*Connection, index: usize } {
        for (self.connections, 0..) |*conn, i| {
            if (conn.state == .idle) {
                return .{ .conn = conn, .index = i };
            }
        }
        return .{ .conn = null, .index = 0 };
    }

    /// Legacy API preserved for compatibility with proxy processing
    fn allocConnectionSlot(self: *TcpListener) ?*Connection {
        return self.allocConnectionSlotIndexed().conn;
    }

    pub fn findConnectionById(self: *TcpListener, id: u64) ?*Connection {
        for (self.connections) |*conn| {
            if (conn.state != .idle and conn.id == id) {
                return conn;
            }
        }
        return null;
    }

    pub fn park(self: *TcpListener, conn: *Connection) !void {
        if (self.event_loop != null and conn.client_fd >= 0) {
            const slot = self.findSlotIndex(conn) orelse return;
            const token = makeToken(.proxy_connection, 1, @intCast(slot));
            try self.event_loop.?.modify(conn.client_fd, token, .{ .read = false, .write = false });
        }
    }

    pub fn @"resume"(self: *TcpListener, conn: *Connection) !void {
        if (self.event_loop != null and conn.client_fd >= 0) {
            const slot = self.findSlotIndex(conn) orelse return;
            const token = makeToken(.proxy_connection, 1, @intCast(slot));
            try self.event_loop.?.modify(conn.client_fd, token, .{ .read = true });
        }
    }

    fn findSlotIndex(self: *const TcpListener, target: *const Connection) ?usize {
        for (self.connections, 0..) |*conn, i| {
            if (conn == target) return i;
        }
        return null;
    }

    fn findConnectionByFd(self: *TcpListener, fd: i32) ?*Connection {
        for (self.connections) |*conn| {
            if (conn.state != .idle and (conn.client_fd == fd or conn.upstream_fd == fd)) {
                return conn;
            }
        }
        return null;
    }

    fn handleConnectionEvent(self: *TcpListener, conn: *Connection, ev: ReadyEvent) void {
        // Process readable data BEFORE checking hangup/error flags.
        // When a peer sends final bytes and closes, both readable and hangup may be set.
        if (ev.readable) {
            // OpenSSL must consume encrypted bytes itself. For plaintext,
            // peek so a pipelined ClientHello is not swallowed with CONNECT.
            if (conn.state != .reading_request or conn.is_tls) return;
            if (conn.buf_len >= Connection.BUFFER_SIZE) {
                const response = "HTTP/1.1 431 Request Header Fields Too Large\r\nContent-Length: 0\r\nConnection: close\r\n\r\n";
                _ = std.posix.write(conn.client_fd, response) catch {};
                self.closeConnection(conn);
                return;
            }
            const read_bytes = std.posix.recv(conn.client_fd, &conn.buf, std.posix.MSG.PEEK) catch |err| switch (err) {
                error.WouldBlock => return,
                else => {
                    self.closeConnection(conn);
                    return;
                },
            };
            if (read_bytes == 0) {
                conn.state = .closing;
                self.closeConnection(conn);
                return;
            }
            conn.buf_len = read_bytes;
            conn.last_activity_ns = std.time.nanoTimestamp();
        }

        if (ev.hangup or ev.error_ready) {
            conn.state = .closing;
            self.closeConnection(conn);
            return;
        }
    }

    pub fn closeConnection(self: *TcpListener, conn: *Connection) void {
        if (conn.client_fd >= 0) {
            if (self.event_loop) |*loop| {
                loop.remove(conn.client_fd) catch {};
            }
        }
        if (conn.upstream_fd >= 0) {
            if (self.event_loop) |*loop| {
                loop.remove(conn.upstream_fd) catch {};
            }
        }
        conn.reset();
    }

    fn sweepTimeouts(self: *TcpListener) void {
        if (self.config.connection_timeout_ms == 0) return;
        const now_ns = std.time.nanoTimestamp();
        const timeout_ns: i128 = @as(i128, @intCast(self.config.connection_timeout_ms)) * std.time.ns_per_ms;

        for (self.connections) |*conn| {
            // Spec 506 §3.6 (BUG-28): a connection parked in the intercept
            // gate is exempt from the idle sweep. Its only deadline is the
            // intercept held timeout; sweeping it at 30 s made forward/drop
            // fail before the 120 s auto-forward could fire.
            if (conn.state == .idle or conn.state == .intercepted_request) continue;
            if (now_ns - conn.last_activity_ns >= timeout_ns) {
                self.closeConnection(conn);
            }
        }
    }
};
