const std = @import("std");
const sys = @import("sys.zig");
const Event = @import("../event/event.zig").Event;
const OwnedRequest = @import("../http/owned_request.zig").OwnedRequest;

pub const ConnectionState = enum {
    /// Slot is empty and available for allocation.
    idle,
    /// Connected to client; reading client's HTTP request.
    reading_request,
    /// HTTP CONNECT method received; preparing TLS MITM tunnel.
    connect_received,
    /// Performing TLS handshake with the downstream client.
    tls_handshake_client,
    /// Performing TLS handshake with the upstream server.
    tls_handshake_upstream,
    /// Client request complete; opening upstream connection.
    connecting_upstream,
    /// Forwarding client request bytes to upstream server.
    forwarding_to_upstream,
    /// Waiting for and reading upstream response.
    reading_response,
    /// Forwarding upstream response bytes back to client.
    forwarding_to_client,
    /// Request held by intercept gate; connection parked.
    intercepted_request,
    /// Request resolved from gate and queued for upstream transmission.
    queued_for_upstream,
    /// Byte-transparent TCP tunnel for out-of-scope CONNECT requests.
    tunneling,
    /// Connection is finishing and ready to be closed/reclaimed.
    closing,
};

pub const Connection = struct {
    pub const BUFFER_SIZE: usize = 65536; // 64 KB per connection receive buffer

    id: u64,
    state: ConnectionState,
    client_fd: sys.Sock,
    client_addr: std.net.Address,
    upstream_fd: sys.Sock,
    upstream_addr: ?std.net.Address,

    /// Whether this request / connection is in scope for capture and MITM.
    in_scope: bool = true,

    /// Whether this connection is upgraded to TLS.
    is_tls: bool,
    /// Opaque pointer to downstream client TLS session (SslHandle).
    tls_client_ctx: ?*anyopaque,
    /// Opaque pointer to upstream server TLS session (SslHandle).
    tls_upstream_ctx: ?*anyopaque,

    /// Target host and port for HTTP CONNECT tunnels.
    target_host: [128]u8,
    target_host_len: usize,
    target_port: u16,

    /// Receive buffer for incoming client/upstream bytes.
    buf: [BUFFER_SIZE]u8,
    buf_len: usize,

    /// Number of bytes already consumed by parser/forwarder.
    buf_consumed: usize,

    /// Bounded pending buffers for byte-transparent CONNECT tunneling.
    tunnel_to_upstream: [8192]u8,
    tunnel_to_upstream_len: usize,
    tunnel_to_upstream_offset: usize,
    tunnel_to_client: [8192]u8,
    tunnel_to_client_len: usize,
    tunnel_to_client_offset: usize,

    /// Per-connection arena for ephemeral allocations (reset between requests).
    arena: std.heap.ArenaAllocator,

    /// Serialized request waiting to be written and the current write cursor.
    pending_write: []const u8,
    write_offset: usize,

    /// Spec 406: request bytes/host/port retained for response hooks.
    plugin_request_raw: []const u8 = &.{},
    plugin_request_host: []const u8 = &.{},
    plugin_request_port: u16 = 80,
    /// Spec 406: plugin-modified response bytes owned by the connection arena;
    /// writeClient prefers this over conn.buf when set.
    response_override: ?[]const u8 = null,

    /// Spec 407: upstream ALPN / TLS truth, h2 downgrade retry state, and
    /// CONNECT tunnel prior-knowledge preface detection.
    upstream_alpn: @import("../event/event.zig").Alpn = .none,
    upstream_tls_version: @import("../event/event.zig").TlsVersion = .unknown,
    downstream_tls_version: @import("../event/event.zig").TlsVersion = .unknown,
    upstream_h1_only: bool = false,
    h2_retry_attempted: bool = false,
    h2_retry_pending: bool = false,
    h2_tunnel_scanned: bool = false,
    h2_tunnel_scan_len: u8 = 0,
    h2_prior_tagged: bool = false,

    /// Pending owned request resolved from intercept gate waiting for upstream connect/write.
    pending_request: ?OwnedRequest = null,

    /// Validated prepared request from editor/modification.
    prepared_request: ?@import("../http/editable_request.zig").PreparedRequest = null,
    /// Spec 510 §4: set from the parsed request method; suppresses response
    /// body parsing for HEAD.
    request_is_head: bool = false,

    /// Event summary retained until the complete response reaches the client.
    current_event: Event,
    has_current_event: bool,

    /// Timestamp in ns when connection was opened or last I/O occurred.
    last_activity_ns: i128,

    pub fn init(child_allocator: std.mem.Allocator) Connection {
        return .{
            .id = 0,
            .state = .idle,
            .client_fd = sys.invalid_sock,
            .client_addr = undefined,
            .upstream_fd = sys.invalid_sock,
            .upstream_addr = null,
            .in_scope = true,
            .is_tls = false,
            .pending_write = &.{},
            .write_offset = 0,
            .pending_request = null,
            .prepared_request = null,
            .current_event = Event.init(),
            .has_current_event = false,
            .tls_client_ctx = null,
            .tls_upstream_ctx = null,
            .target_host = undefined,
            .target_host_len = 0,
            .target_port = 443,
            .buf = undefined,
            .buf_len = 0,
            .buf_consumed = 0,
            .tunnel_to_upstream = undefined,
            .tunnel_to_upstream_len = 0,
            .tunnel_to_upstream_offset = 0,
            .tunnel_to_client = undefined,
            .tunnel_to_client_len = 0,
            .tunnel_to_client_offset = 0,
            .arena = std.heap.ArenaAllocator.init(child_allocator),
            .last_activity_ns = 0,
        };
    }

    pub fn setTargetHost(self: *Connection, host: []const u8, port: u16) void {
        const len = @min(host.len, self.target_host.len);
        @memcpy(self.target_host[0..len], host[0..len]);
        self.target_host_len = len;
        self.target_port = port;
    }

    pub fn getTargetHost(self: *const Connection) []const u8 {
        return self.target_host[0..self.target_host_len];
    }

    pub fn reset(self: *Connection) void {
        if (self.pending_request) |*req| {
            req.deinit();
            self.pending_request = null;
        }

        if (self.prepared_request) |*pr| {
            pr.deinit();
            self.prepared_request = null;
        }

        if (self.tls_client_ctx) |ctx| {
            @import("../tls/engine.zig").TlsEngine.freeContext(ctx);
            self.tls_client_ctx = null;
        }
        if (self.tls_upstream_ctx) |ctx| {
            @import("../tls/engine.zig").TlsEngine.freeContext(ctx);
            self.tls_upstream_ctx = null;
        }
        self.is_tls = false;
        self.target_host_len = 0;
        self.target_port = 443;

        self.pending_write = &.{};
        self.write_offset = 0;
        self.plugin_request_raw = &.{};
        self.plugin_request_host = &.{};
        self.plugin_request_port = 80;
        self.response_override = null;
        self.upstream_alpn = .none;
        self.upstream_tls_version = .unknown;
        self.downstream_tls_version = .unknown;
        self.upstream_h1_only = false;
        self.h2_retry_attempted = false;
        self.h2_retry_pending = false;
        self.h2_tunnel_scanned = false;
        self.h2_tunnel_scan_len = 0;
        self.h2_prior_tagged = false;
        self.current_event = Event.init();
        self.has_current_event = false;

        if (sys.isValid(self.client_fd)) {
            sys.close(self.client_fd);
            self.client_fd = sys.invalid_sock;
        }
        if (sys.isValid(self.upstream_fd)) {
            sys.close(self.upstream_fd);
            self.upstream_fd = sys.invalid_sock;
        }
        _ = self.arena.reset(.retain_capacity);
        self.state = .idle;
        self.buf_len = 0;
        self.buf_consumed = 0;
        self.tunnel_to_upstream_len = 0;
        self.tunnel_to_upstream_offset = 0;
        self.tunnel_to_client_len = 0;
        self.tunnel_to_client_offset = 0;
        self.upstream_addr = null;
        self.in_scope = true;
        self.last_activity_ns = 0;
    }

    pub fn deinit(self: *Connection) void {
        self.reset();
        self.arena.deinit();
    }
};

test "Connection lifecycle and arena reset" {
    const testing = std.testing;
    var conn = Connection.init(testing.allocator);
    defer conn.deinit();

    try testing.expectEqual(ConnectionState.idle, conn.state);
    try testing.expectEqual(sys.invalid_sock, conn.client_fd);
    try testing.expectEqual(sys.invalid_sock, conn.upstream_fd);
    try testing.expectEqual(@as(usize, 0), conn.buf_len);
    try testing.expectEqual(@as(usize, 0), conn.buf_consumed);

    // Test arena allocation
    const arena_allocator = conn.arena.allocator();
    const slice = try arena_allocator.alloc(u8, 128);
    @memset(slice, 0x42);
    try testing.expectEqual(@as(u8, 0x42), slice[0]);

    // Simulate active connection state
    conn.state = .reading_request;
    conn.buf_len = 50;
    conn.buf_consumed = 10;
    conn.last_activity_ns = 123456789;

    conn.reset();

    try testing.expectEqual(ConnectionState.idle, conn.state);
    try testing.expectEqual(@as(usize, 0), conn.buf_len);
    try testing.expectEqual(@as(usize, 0), conn.buf_consumed);
    try testing.expectEqual(@as(i128, 0), conn.last_activity_ns);
    try testing.expectEqual(sys.invalid_sock, conn.client_fd);
    try testing.expectEqual(sys.invalid_sock, conn.upstream_fd);

    // Arena should still be usable after reset(.retain_capacity)
    const slice2 = try arena_allocator.alloc(u8, 64);
    @memset(slice2, 0x99);
    try testing.expectEqual(@as(u8, 0x99), slice2[0]);
}
