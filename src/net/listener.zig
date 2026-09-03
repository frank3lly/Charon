const std = @import("std");
const Connection = @import("connection.zig").Connection;
const ConnectionState = @import("connection.zig").ConnectionState;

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
    epoll_fd: i32,
    connections: []Connection,
    next_connection_id: u64,
    running: bool,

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

        const epoll_fd = try std.posix.epoll_create1(0);
        errdefer std.posix.close(epoll_fd);

        return TcpListener{
            .allocator = allocator,
            .config = config,
            .listen_fd = -1,
            .epoll_fd = epoll_fd,
            .connections = connections,
            .next_connection_id = 1,
            .running = false,
        };
    }

    pub fn deinit(self: *TcpListener) void {
        self.stop();
        if (self.epoll_fd >= 0) {
            std.posix.close(self.epoll_fd);
            self.epoll_fd = -1;
        }
        for (self.connections) |*conn| {
            conn.deinit();
        }
        self.allocator.free(self.connections);
    }

    pub fn start(self: *TcpListener) !void {
        if (self.running) return;

        if (self.epoll_fd < 0) {
            self.epoll_fd = try std.posix.epoll_create1(0);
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

        var ev = std.os.linux.epoll_event{
            .events = std.os.linux.EPOLL.IN,
            .data = .{ .fd = sock },
        };
        try std.posix.epoll_ctl(self.epoll_fd, std.os.linux.EPOLL.CTL_ADD, sock, &ev);

        self.listen_fd = sock;
        self.running = true;
    }

    pub fn stop(self: *TcpListener) void {
        if (!self.running) return;
        self.running = false;

        if (self.listen_fd >= 0) {
            if (self.epoll_fd >= 0) {
                _ = std.posix.epoll_ctl(self.epoll_fd, std.os.linux.EPOLL.CTL_DEL, self.listen_fd, null) catch {};
            }
            std.posix.close(self.listen_fd);
            self.listen_fd = -1;
        }

        for (self.connections) |*conn| {
            if (conn.state != .idle) {
                self.closeConnection(conn);
            }
        }
    }

    pub fn tick(self: *TcpListener, timeout_ms: i32) !usize {
        if (!self.running or self.epoll_fd < 0) return error.NotRunning;

        var events_buf: [64]std.os.linux.epoll_event = undefined;
        const max_events = @min(events_buf.len, self.config.epoll_max_events);
        const count = std.posix.epoll_wait(self.epoll_fd, events_buf[0..max_events], timeout_ms);

        for (events_buf[0..count]) |ev| {
            const fd = ev.data.fd;
            if (fd == self.listen_fd) {
                try self.acceptNewConnections();
            } else {
                self.handleFdEvent(fd, ev.events);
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
        var count: usize = 0;
        for (self.connections) |*conn| {
            if (conn.state != .idle) {
                count += 1;
            }
        }
        return count;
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

            const conn = self.allocConnectionSlot() orelse {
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

            var ev = std.os.linux.epoll_event{
                .events = std.os.linux.EPOLL.IN | std.os.linux.EPOLL.RDHUP | std.os.linux.EPOLL.HUP | std.os.linux.EPOLL.ERR,
                .data = .{ .fd = client_fd },
            };
            std.posix.epoll_ctl(self.epoll_fd, std.os.linux.EPOLL.CTL_ADD, client_fd, &ev) catch |err| {
                std.log.err("epoll_ctl add client_fd error: {}", .{err});
                self.closeConnection(conn);
            };
        }
    }

    fn allocConnectionSlot(self: *TcpListener) ?*Connection {
        for (self.connections) |*conn| {
            if (conn.state == .idle) {
                return conn;
            }
        }
        return null;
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
        if (self.epoll_fd >= 0 and conn.client_fd >= 0) {
            var ev = std.os.linux.epoll_event{
                .events = std.os.linux.EPOLL.RDHUP | std.os.linux.EPOLL.HUP | std.os.linux.EPOLL.ERR,
                .data = .{ .fd = conn.client_fd },
            };
            try std.posix.epoll_ctl(self.epoll_fd, std.os.linux.EPOLL.CTL_MOD, conn.client_fd, &ev);
        }
    }

    pub fn @"resume"(self: *TcpListener, conn: *Connection) !void {
        if (self.epoll_fd >= 0 and conn.client_fd >= 0) {
            var ev = std.os.linux.epoll_event{
                .events = std.os.linux.EPOLL.IN | std.os.linux.EPOLL.RDHUP | std.os.linux.EPOLL.HUP | std.os.linux.EPOLL.ERR,
                .data = .{ .fd = conn.client_fd },
            };
            try std.posix.epoll_ctl(self.epoll_fd, std.os.linux.EPOLL.CTL_MOD, conn.client_fd, &ev);
        }
    }

    fn findConnectionByFd(self: *TcpListener, fd: i32) ?*Connection {
        for (self.connections) |*conn| {
            if (conn.state != .idle and (conn.client_fd == fd or conn.upstream_fd == fd)) {
                return conn;
            }
        }
        return null;
    }

    fn handleFdEvent(self: *TcpListener, fd: i32, events: u32) void {
        const conn = self.findConnectionByFd(fd) orelse return;

        // Process readable data BEFORE checking hangup/error flags.
        // When a peer sends final bytes and closes, both IN and RDHUP are set.
        if (events & std.os.linux.EPOLL.IN != 0) {
            if (fd == conn.client_fd) {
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
            } else if (fd == conn.upstream_fd) {
                if (conn.buf_len < Connection.BUFFER_SIZE) {
                    const read_bytes = std.posix.read(conn.upstream_fd, conn.buf[conn.buf_len..]) catch |err| switch (err) {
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
                    conn.buf_len += read_bytes;
                    conn.last_activity_ns = std.time.nanoTimestamp();
                }
            }
        }

        if (events & std.os.linux.EPOLL.OUT != 0) {
            // Upstream write or client write readiness (extended in later stages)
        }

        if (events & (std.os.linux.EPOLL.ERR | std.os.linux.EPOLL.HUP | std.os.linux.EPOLL.RDHUP) != 0) {
            conn.state = .closing;
            self.closeConnection(conn);
            return;
        }
    }

    pub fn closeConnection(self: *TcpListener, conn: *Connection) void {
        if (conn.client_fd >= 0) {
            if (self.epoll_fd >= 0) {
                _ = std.posix.epoll_ctl(self.epoll_fd, std.os.linux.EPOLL.CTL_DEL, conn.client_fd, null) catch {};
            }
        }
        if (conn.upstream_fd >= 0) {
            if (self.epoll_fd >= 0) {
                _ = std.posix.epoll_ctl(self.epoll_fd, std.os.linux.EPOLL.CTL_DEL, conn.upstream_fd, null) catch {};
            }
        }
        conn.reset();
    }

    fn sweepTimeouts(self: *TcpListener) void {
        if (self.config.connection_timeout_ms == 0) return;
        const now_ns = std.time.nanoTimestamp();
        const timeout_ns: i128 = @as(i128, @intCast(self.config.connection_timeout_ms)) * std.time.ns_per_ms;

        for (self.connections) |*conn| {
            if (conn.state != .idle) {
                if (now_ns - conn.last_activity_ns >= timeout_ns) {
                    self.closeConnection(conn);
                }
            }
        }
    }
};
