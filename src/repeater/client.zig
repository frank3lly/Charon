const std = @import("std");
const model = @import("model.zig");
const RepeaterTabId = model.RepeaterTabId;
const RepeaterTab = model.RepeaterTab;
const SendState = model.SendState;
const ResponseRecord = model.ResponseRecord;
const max_response_bytes = model.max_response_bytes;
const send_timeout_ns = model.send_timeout_ns;
const IncrementalResponseParser = @import("response_parser.zig").IncrementalResponseParser;
const Scheme = @import("../http/owned_request.zig").Scheme;
const engine = @import("../tls/engine.zig");
const TlsEngine = engine.TlsEngine;
const stream = @import("../tls/stream.zig");
const TlsStream = stream.TlsStream;

pub const TabOperation = struct {
    tab_id: RepeaterTabId,
    generation: u32,
    started_at_ns: i128,
    deadline_ns: i128,

    scheme: Scheme,
    host: []u8,
    port: u16,
    is_head: bool,

    addresses: ?[]std.net.Address = null,
    address_index: usize = 0,

    fd: i32 = -1,
    tls_ctx: ?*anyopaque = null,

    wire: []u8,
    write_offset: usize = 0,

    response_buf: std.ArrayListUnmanaged(u8) = .{},
    parser: IncrementalResponseParser,
    truncated: bool = false,

    pub fn deinit(self: *TabOperation, allocator: std.mem.Allocator) void {
        if (self.tls_ctx) |ctx| {
            TlsEngine.freeContext(ctx);
            self.tls_ctx = null;
        }
        if (self.fd >= 0) {
            std.posix.close(self.fd);
            self.fd = -1;
        }
        if (self.addresses) |addrs| {
            allocator.free(addrs);
            self.addresses = null;
        }
        allocator.free(self.host);
        self.host = &.{};
        allocator.free(self.wire);
        self.wire = &.{};
        self.response_buf.deinit(allocator);
        self.parser.deinit();
    }
};

pub const RepeaterClient = struct {
    allocator: std.mem.Allocator,
    operations: std.AutoHashMapUnmanaged(RepeaterTabId, TabOperation) = .{},

    pub fn init(allocator: std.mem.Allocator) RepeaterClient {
        return .{
            .allocator = allocator,
            .operations = .{},
        };
    }

    pub fn deinit(self: *RepeaterClient) void {
        var it = self.operations.valueIterator();
        while (it.next()) |op| {
            op.deinit(self.allocator);
        }
        self.operations.deinit(self.allocator);
    }

    pub fn startOperation(
        self: *RepeaterClient,
        tab_id: RepeaterTabId,
        generation: u32,
        scheme: Scheme,
        host: []const u8,
        port: u16,
        is_head: bool,
        wire: []const u8,
    ) !void {
        // Cancel existing if any
        self.cancelOperation(tab_id);

        const host_copy = try self.allocator.dupe(u8, host);
        errdefer self.allocator.free(host_copy);

        const wire_copy = try self.allocator.dupe(u8, wire);
        errdefer self.allocator.free(wire_copy);

        const now = std.time.nanoTimestamp();
        const deadline = now + send_timeout_ns;

        const op = TabOperation{
            .tab_id = tab_id,
            .generation = generation,
            .started_at_ns = now,
            .deadline_ns = deadline,
            .scheme = scheme,
            .host = host_copy,
            .port = port,
            .is_head = is_head,
            .addresses = null,
            .address_index = 0,
            .fd = -1,
            .tls_ctx = null,
            .wire = wire_copy,
            .write_offset = 0,
            .response_buf = .{},
            .parser = IncrementalResponseParser.init(self.allocator, is_head),
            .truncated = false,
        };

        try self.operations.put(self.allocator, tab_id, op);
    }

    pub fn cancelOperation(self: *RepeaterClient, tab_id: RepeaterTabId) void {
        if (self.operations.fetchRemove(tab_id)) |entry| {
            var op = entry.value;
            op.deinit(self.allocator);
        }
    }

    pub fn onDnsResult(
        self: *RepeaterClient,
        tab: *RepeaterTab,
        generation: u32,
        addresses: ?[]std.net.Address,
        error_msg: ?[]const u8,
    ) void {
        const op = self.operations.getPtr(tab.id) orelse return;
        if (op.generation != generation or tab.generation != generation) return;

        if (error_msg) |msg| {
            self.failOperation(tab, op, msg);
            return;
        }

        const addrs = addresses orelse {
            self.failOperation(tab, op, "No addresses found");
            return;
        };

        if (addrs.len == 0) {
            self.failOperation(tab, op, "No addresses found");
            return;
        }

        op.addresses = self.allocator.dupe(std.net.Address, addrs) catch {
            self.failOperation(tab, op, "Out of memory");
            return;
        };
        op.address_index = 0;

        tab.state = .connecting;
        self.startConnectNextAddress(tab, op);
    }

    pub fn tick(self: *RepeaterClient, tabs: []RepeaterTab) void {
        const now = std.time.nanoTimestamp();
        for (tabs) |*tab| {
            const op = self.operations.getPtr(tab.id) orelse continue;
            if (op.generation != tab.generation) {
                self.cancelOperation(tab.id);
                continue;
            }

            // Check overall 30s timeout
            if (now >= op.deadline_ns) {
                self.failOperation(tab, op, "Request timed out after 30s");
                continue;
            }

            switch (tab.state) {
                .resolving => {
                    // Waiting on AsyncResolver
                },
                .connecting => {
                    self.pollConnecting(tab, op);
                },
                .tls_handshake => {
                    self.stepTlsHandshake(tab, op);
                },
                .writing => {
                    self.stepWriting(tab, op);
                },
                .reading => {
                    self.stepReading(tab, op);
                },
                .idle, .complete, .failed => {
                    self.cancelOperation(tab.id);
                },
            }
        }
    }

    fn startConnectNextAddress(self: *RepeaterClient, tab: *RepeaterTab, op: *TabOperation) void {
        if (op.fd >= 0) {
            std.posix.close(op.fd);
            op.fd = -1;
        }

        const addrs = op.addresses orelse {
            self.failOperation(tab, op, "No addresses available");
            return;
        };

        if (op.address_index >= addrs.len) {
            self.failOperation(tab, op, "Connection failed to all resolved addresses");
            return;
        }

        const addr = addrs[op.address_index];
        op.address_index += 1;

        const sock_fd = std.posix.socket(
            addr.any.family,
            std.posix.SOCK.STREAM | std.posix.SOCK.NONBLOCK,
            0,
        ) catch |err| {
            self.failOperation(tab, op, @errorName(err));
            return;
        };
        op.fd = sock_fd;

        std.posix.connect(sock_fd, &addr.any, addr.getOsSockLen()) catch |err| switch (err) {
            error.WouldBlock => {
                // EINPROGRESS -> connecting
                return;
            },
            else => {
                // Immediate failure, advance address
                self.startConnectNextAddress(tab, op);
                return;
            },
        };

        // Connected immediately
        self.onConnected(tab, op);
    }

    fn pollConnecting(self: *RepeaterClient, tab: *RepeaterTab, op: *TabOperation) void {
        if (op.fd < 0) return;

        var pfd = [1]std.posix.pollfd{.{
            .fd = op.fd,
            .events = std.posix.POLL.OUT,
            .revents = 0,
        }};

        const count = std.posix.poll(&pfd, 0) catch return;
        if (count == 0) return;

        if (pfd[0].revents & (std.posix.POLL.ERR | std.posix.POLL.HUP | std.posix.POLL.NVAL) != 0) {
            self.startConnectNextAddress(tab, op);
            return;
        }

        if (pfd[0].revents & std.posix.POLL.OUT != 0) {
            std.posix.getsockoptError(op.fd) catch {
                self.startConnectNextAddress(tab, op);
                return;
            };

            self.onConnected(tab, op);
        }
    }

    fn onConnected(self: *RepeaterClient, tab: *RepeaterTab, op: *TabOperation) void {
        if (op.scheme == .https) {
            tab.state = .tls_handshake;
            // Create client TLS context without strict cert verify to allow testing/self-signed certs
            const ctx = TlsEngine.createClientContextWithVerify(op.host, false) catch |err| {
                self.failOperation(tab, op, @errorName(err));
                return;
            };
            op.tls_ctx = ctx;
            self.stepTlsHandshake(tab, op);
        } else {
            tab.state = .writing;
            self.stepWriting(tab, op);
        }
    }

    fn stepTlsHandshake(self: *RepeaterClient, tab: *RepeaterTab, op: *TabOperation) void {
        const ctx = op.tls_ctx orelse return;
        const res = TlsEngine.doHandshake(ctx, op.fd) catch |err| {
            self.failOperation(tab, op, @errorName(err));
            return;
        };

        if (res) {
            tab.state = .writing;
            self.stepWriting(tab, op);
        }
    }

    fn stepWriting(self: *RepeaterClient, tab: *RepeaterTab, op: *TabOperation) void {
        const pending = op.wire[op.write_offset..];
        if (pending.len == 0) {
            tab.state = .reading;
            self.stepReading(tab, op);
            return;
        }

        var written: usize = 0;
        if (op.tls_ctx) |ctx| {
            const tls_str = TlsStream{ .ctx = ctx, .fd = op.fd };
            written = tls_str.write(pending) catch |err| switch (err) {
                error.ReadWouldBlock, error.WriteWouldBlock => return,
                else => {
                    self.failOperation(tab, op, "TLS write failed");
                    return;
                },
            };
        } else {
            written = std.posix.write(op.fd, pending) catch |err| switch (err) {
                error.WouldBlock => return,
                else => {
                    self.failOperation(tab, op, "Socket write failed");
                    return;
                },
            };
        }

        if (written == 0) {
            self.failOperation(tab, op, "Connection closed by peer during write");
            return;
        }

        op.write_offset += written;
        if (op.write_offset >= op.wire.len) {
            tab.state = .reading;
            self.stepReading(tab, op);
        }
    }

    fn stepReading(self: *RepeaterClient, tab: *RepeaterTab, op: *TabOperation) void {
        var buf: [16384]u8 = undefined;

        while (true) {
            var n: usize = 0;
            if (op.tls_ctx) |ctx| {
                const tls_str = TlsStream{ .ctx = ctx, .fd = op.fd };
                n = tls_str.read(&buf) catch |err| switch (err) {
                    error.ReadWouldBlock, error.WriteWouldBlock => return,
                    error.ConnectionClosed => 0,
                    else => {
                        self.failOperation(tab, op, "TLS read failed");
                        return;
                    },
                };
            } else {
                n = std.posix.read(op.fd, &buf) catch |err| switch (err) {
                    error.WouldBlock => return,
                    else => {
                        self.failOperation(tab, op, "Socket read failed");
                        return;
                    },
                };
            }

            if (n == 0) {
                // EOF
                const status = op.parser.signalEof() catch |err| {
                    self.failOperation(tab, op, @errorName(err));
                    return;
                };
                if (status == .complete) {
                    self.completeOperation(tab, op);
                } else {
                    self.failOperation(tab, op, "Premature connection close");
                }
                return;
            }

            // Append up to max_response_bytes
            if (op.response_buf.items.len < max_response_bytes) {
                const can_add = @min(n, max_response_bytes - op.response_buf.items.len);
                op.response_buf.appendSlice(self.allocator, buf[0..can_add]) catch {
                    self.failOperation(tab, op, "Out of memory");
                    return;
                };
                if (can_add < n) {
                    op.truncated = true;
                }
            } else {
                op.truncated = true;
            }

            const parse_res = op.parser.feed(buf[0..n]) catch |err| {
                self.failOperation(tab, op, @errorName(err));
                return;
            };

            if (parse_res == .complete) {
                self.completeOperation(tab, op);
                return;
            } else if (parse_res == .informational_1xx) {
                // Interim 1xx handled, continuing read for final response
            }
        }
    }

    fn completeOperation(self: *RepeaterClient, tab: *RepeaterTab, op: *TabOperation) void {
        const now = std.time.nanoTimestamp();
        const duration: u64 = @intCast(@max(0, now - op.started_at_ns));

        const raw_copy = self.allocator.dupe(u8, op.response_buf.items) catch {
            self.failOperation(tab, op, "Out of memory");
            return;
        };

        // Update current tab response (separate allocation)
        if (tab.response) |*resp| {
            resp.deinit(tab.allocator);
            tab.response = null;
        }

        tab.response = ResponseRecord{
            .raw = raw_copy,
            .received_at_ns = now,
            .duration_ns = duration,
            .truncated = op.truncated,
            .status = op.parser.status_code,
        };
        tab.response_revision +%= 1;

        // Update active history record with deep copy
        if (tab.history.items.len > 0) {
            const rec = &tab.history.items[tab.history.items.len - 1];
            rec.response = tab.response.?.clone(tab.allocator) catch null;
        }

        tab.state = .complete;
        self.cancelOperation(tab.id);
    }

    fn failOperation(self: *RepeaterClient, tab: *RepeaterTab, op: *TabOperation, message: []const u8) void {
        _ = op;
        if (tab.history.items.len > 0) {
            const rec = &tab.history.items[tab.history.items.len - 1];
            rec.error_message = self.allocator.dupe(u8, message) catch null;
        }

        tab.state = .failed;
        self.cancelOperation(tab.id);
    }
};
