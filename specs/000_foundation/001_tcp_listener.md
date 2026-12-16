# Sub-Spec 001: TCP Listener & Connection State Machine

**Spec ID:** `001_tcp_listener`  
**Parent Phase:** [000_foundation](000_foundation.md)  
**Deliverable ID:** `000-01`  
**Target Zig Version:** `0.14.0`  
**Target Files:**
- `src/net/listener.zig`
- `src/net/connection.zig`
- `src/net/mod.zig`

---

## 1. Overview & Goal

The TCP Listener is the network entry point for Charon. It creates a non-blocking TCP socket bound to a configurable IPv4 address and port (default `127.0.0.1:8080`), registers the socket with Linux's `epoll` subsystem, accepts inbound client connections in an event loop without blocking, manages per-connection state machines, and buffers raw incoming data.

```
┌──────────────┐
│ Client (TCP) │
└──────┬───────┘
       │ connect() / send()
       ▼
┌─────────────────────────────────────────────────────────────┐
│ Charon TcpListener (epoll loop)                             │
│                                                             │
│  ┌───────────────────────┐       ┌──────────────────────┐   │
│  │ Listener Socket       │       │ epoll Instance       │   │
│  │ (non-blocking, 8080)  ├──────▶│ (epoll_create1)      │   │
│  └──────────┬────────────┘       └──────────┬───────────┘   │
│             │ accept4                       │ epoll_wait    │
│             ▼                               ▼               │
│  ┌──────────────────────────────────────────────────────┐   │
│  │ Connection Pool (Fixed array of Connection slots)    │   │
│  │  - Slot 0: [ Client FD | State | RecvBuf | Arena ]   │   │
│  │  - Slot 1: [ Client FD | State | RecvBuf | Arena ]   │   │
│  │  - Slot N: ...                                       │   │
│  └──────────────────────────────────────────────────────┘   │
└─────────────────────────────────────────────────────────────┘
```

---

## 2. Technical Constraints & Zig 0.14.0 API Specifics

1. **No thread-per-connection:** Single-threaded or worker-threaded non-blocking I/O via `epoll`.
2. **Standard Library Imports:**
   - Epoll constants are in `std.os.linux.EPOLL` (e.g. `std.os.linux.EPOLL.IN`, `std.os.linux.EPOLL.OUT`, `std.os.linux.EPOLL.CTL_ADD`, `std.os.linux.EPOLL.CTL_DEL`, `std.os.linux.EPOLL.CTL_MOD`, `std.os.linux.EPOLL.ET`).
   - Epoll functions and structs:
     - `std.posix.epoll_create1(0)` returning `i32` or error.
     - `std.posix.epoll_ctl(epfd: i32, op: u32, fd: i32, event: ?*std.os.linux.epoll_event)` returning error or void.
     - `std.posix.epoll_wait(epfd: i32, events: []std.os.linux.epoll_event, timeout: i32)` returning `usize` count of ready events.
   - Sockets in `std.posix`:
     - `std.posix.socket(std.posix.AF.INET, std.posix.SOCK.STREAM | std.posix.SOCK.NONBLOCK | std.posix.SOCK.CLOEXEC, std.posix.IPPROTO.TCP)`
     - `std.posix.setsockopt(sock, std.posix.SOL.SOCKET, std.posix.SO.REUSEADDR, &std.mem.toBytes(@as(c_int, 1)))`
     - `std.posix.bind(sock, &addr.any, addr.getOsSockLen())`
     - `std.posix.listen(sock, backlog)`
     - `std.posix.accept(sock, &client_addr.any, &client_addr_len, std.posix.SOCK.NONBLOCK | std.posix.SOCK.CLOEXEC)`
     - `std.posix.read(fd, buffer)`
     - `std.posix.write(fd, buffer)`
     - `std.posix.close(fd)`

---

## 3. Data Structures & Types

### 3.1 Connection State Enum (`src/net/connection.zig`)

```zig
pub const ConnectionState = enum {
    /// Slot is empty and available for allocation.
    idle,
    /// Connected to client; reading client's HTTP request.
    reading_request,
    /// Client request complete; opening upstream connection.
    connecting_upstream,
    /// Forwarding client request bytes to upstream server.
    forwarding_to_upstream,
    /// Waiting for and reading upstream response.
    reading_response,
    /// Forwarding upstream response bytes back to client.
    forwarding_to_client,
    /// Connection is finishing and ready to be closed/reclaimed.
    closing,
};
```

### 3.2 Connection Struct (`src/net/connection.zig`)

```zig
pub const Connection = struct {
    pub const BUFFER_SIZE: usize = 65536; // 64 KB per connection receive buffer

    id: u64,
    state: ConnectionState,
    client_fd: i32,
    client_addr: std.net.Address,
    upstream_fd: i32,
    upstream_addr: ?std.net.Address,

    /// Receive buffer for incoming client/upstream bytes.
    buf: [BUFFER_SIZE]u8,
    buf_len: usize,

    /// Number of bytes already consumed by parser/forwarder.
    buf_consumed: usize,

    /// Per-connection arena for ephemeral allocations (reset between requests).
    arena: std.heap.ArenaAllocator,

    /// Timestamp in ns when connection was opened or last I/O occurred.
    last_activity_ns: i128,

    pub fn init(child_allocator: std.mem.Allocator) Connection {
        return .{
            .id = 0,
            .state = .idle,
            .client_fd = -1,
            .client_addr = undefined,
            .upstream_fd = -1,
            .upstream_addr = null,
            .buf = undefined,
            .buf_len = 0,
            .buf_consumed = 0,
            .arena = std.heap.ArenaAllocator.init(child_allocator),
            .last_activity_ns = 0,
        };
    }

    pub fn reset(self: *Connection) void {
        if (self.client_fd >= 0) {
            std.posix.close(self.client_fd);
            self.client_fd = -1;
        }
        if (self.upstream_fd >= 0) {
            std.posix.close(self.upstream_fd);
            self.upstream_fd = -1;
        }
        _ = self.arena.reset(.retain_capacity);
        self.state = .idle;
        self.buf_len = 0;
        self.buf_consumed = 0;
        self.upstream_addr = null;
        self.last_activity_ns = 0;
    }

    pub fn deinit(self: *Connection) void {
        self.reset();
        self.arena.deinit();
    }
};
```

### 3.3 TcpListener Config & Struct (`src/net/listener.zig`)

```zig
pub const ListenerConfig = struct {
    bind_address: []const u8 = "127.0.0.1",
    port: u16 = 8080,
    backlog: u31 = 512,
    max_connections: usize = 1024,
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

    pub fn init(allocator: std.mem.Allocator, config: ListenerConfig) !TcpListener;
    pub fn deinit(self: *TcpListener) void;
    pub fn start(self: *TcpListener) !void;
    pub fn tick(self: *TcpListener, timeout_ms: i32) !usize;
    pub fn stop(self: *TcpListener) void;
    
    // Internal helpers
    fn acceptNewConnections(self: *TcpListener) !void;
    fn allocConnectionSlot(self: *TcpListener) ?*Connection;
    fn handleFdEvent(self: *TcpListener, fd: i32, events: u32) void;
    fn closeConnection(self: *TcpListener, conn: *Connection) void;
};
```

---

## 4. Step-by-Step Implementation Logic

### 4.1 Listener Initialization (`init` & `start`)

1. **Allocate Connection Pool:**
   `self.connections = try allocator.alloc(Connection, config.max_connections);`
   Initialize each slot with `Connection.init(allocator)`.
2. **Create Epoll Instance:**
   `self.epoll_fd = try std.posix.epoll_create1(0);`
3. **Parse Bind Address & Create Listen Socket:**
   - Parse IP string to `std.net.Address.parseIp4(config.bind_address, config.port)`.
   - Call `std.posix.socket(std.posix.AF.INET, std.posix.SOCK.STREAM | std.posix.SOCK.NONBLOCK | std.posix.SOCK.CLOEXEC, std.posix.IPPROTO.TCP)`.
   - Set `SO_REUSEADDR` using `std.posix.setsockopt(self.listen_fd, std.posix.SOL.SOCKET, std.posix.SO.REUSEADDR, &std.mem.toBytes(@as(c_int, 1)))`.
   - Call `std.posix.bind(self.listen_fd, &addr.any, addr.getOsSockLen())`.
   - Call `std.posix.listen(self.listen_fd, config.backlog)`.
4. **Register Listen Socket in Epoll:**
   - Create `std.os.linux.epoll_event`:
     ```zig
     var ev = std.os.linux.epoll_event{
         .events = std.os.linux.EPOLL.IN,
         .data = .{ .fd = self.listen_fd },
     };
     try std.posix.epoll_ctl(self.epoll_fd, std.os.linux.EPOLL.CTL_ADD, self.listen_fd, &ev);
     ```
   - Set `self.running = true;`

### 4.2 Handling New Connections (`acceptNewConnections`)

Because the listen socket is non-blocking, incoming connections must be accepted in a loop until `EAGAIN` / `EWOULDBLOCK`:

```zig
while (true) {
    var client_addr: std.net.Address = undefined;
    var client_addr_len: std.posix.socklen_t = @sizeOf(std.posix.sockaddr.storage);

    const client_fd = std.posix.accept(
        self.listen_fd,
        &client_addr.any,
        &client_addr_len,
        std.posix.SOCK.NONBLOCK | std.posix.SOCK.CLOEXEC,
    ) catch |err| switch (err) {
        error.WouldBlock => break, // All pending connections accepted
        error.ConnectionAborted => continue,
        else => {
            std.log.err("accept error: {}", .{err});
            break;
        },
    };

    // Find free connection slot
    const conn = self.allocConnectionSlot() orelse {
        std.log.warn("Max connections ({d}) reached, dropping incoming connection", .{self.config.max_connections});
        std.posix.close(client_fd);
        break;
    };

    // Populate connection slot
    conn.id = self.next_connection_id;
    self.next_connection_id +%= 1;
    conn.client_fd = client_fd;
    conn.client_addr = client_addr;
    conn.state = .reading_request;
    conn.buf_len = 0;
    conn.buf_consumed = 0;
    conn.last_activity_ns = std.time.nanoTimestamp();

    // Register client_fd in epoll for reading (EPOLL.IN | EPOLL.RDHUP | EPOLL.ERR | EPOLL.HUP)
    var ev = std.os.linux.epoll_event{
        .events = std.os.linux.EPOLL.IN | std.os.linux.EPOLL.RDHUP | std.os.linux.EPOLL.HUP | std.os.linux.EPOLL.ERR,
        .data = .{ .fd = client_fd },
    };
    std.posix.epoll_ctl(self.epoll_fd, std.os.linux.EPOLL.CTL_ADD, client_fd, &ev) catch |err| {
        std.log.err("epoll_ctl add client_fd error: {}", .{err});
        self.closeConnection(conn);
    };
}
```

### 4.3 The Event Loop Tick (`tick`)

`tick` executes one non-blocking or timed poll of the epoll instance:

```zig
pub fn tick(self: *TcpListener, timeout_ms: i32) !usize {
    var events: [64]std.os.linux.epoll_event = undefined;
    const count = std.posix.epoll_wait(self.epoll_fd, &events, timeout_ms);

    for (events[0..count]) |ev| {
        const fd = ev.data.fd;
        if (fd == self.listen_fd) {
            try self.acceptNewConnections();
        } else {
            self.handleFdEvent(fd, ev.events);
        }
    }

    // Sweep for timed-out connections if needed
    self.sweepTimeouts();

    return count;
}
```

### 4.4 Handling Connection I/O Events (`handleFdEvent`)

1. Find the `Connection` associated with `fd` (search by `client_fd` or `upstream_fd`).
2. If `events & (EPOLL.ERR | EPOLL.HUP | EPOLL.RDHUP) != 0`:
   - Connection hung up or errored on peer side. Close the connection.
3. If `events & EPOLL.IN != 0`:
   - If `fd == conn.client_fd`:
     - Read into `conn.buf[conn.buf_len..]`:
       ```zig
       const read_bytes = std.posix.read(conn.client_fd, conn.buf[conn.buf_len..]) catch |err| switch (err) {
           error.WouldBlock => return,
           else => {
               self.closeConnection(conn);
               return;
           },
       };
       if (read_bytes == 0) {
           // Peer sent EOF
           self.closeConnection(conn);
           return;
       }
       conn.buf_len += read_bytes;
       conn.last_activity_ns = std.time.nanoTimestamp();
       // Notify HTTP parser (covered in Spec 002)
       ```
4. If `events & EPOLL.OUT != 0`:
   - Upstream socket connected or client/upstream socket ready to accept writes.

### 4.5 Closing a Connection (`closeConnection`)

1. Remove `client_fd` from epoll:
   ```zig
   if (conn.client_fd >= 0) {
       _ = std.posix.epoll_ctl(self.epoll_fd, std.os.linux.EPOLL.CTL_DEL, conn.client_fd, null) catch {};
   }
   ```
2. Remove `upstream_fd` from epoll if active:
   ```zig
   if (conn.upstream_fd >= 0) {
       _ = std.posix.epoll_ctl(self.epoll_fd, std.os.linux.EPOLL.CTL_DEL, conn.upstream_fd, null) catch {};
   }
   ```
3. Call `conn.reset()`.

---

## 5. Edge Cases & Error Handling

| Scenario | Handling Strategy |
|---|---|
| `epoll_wait` interrupted by signal (`EINTR`) | Handled automatically by `std.posix.epoll_wait` (returns 0 or retries). |
| Client sends 0 bytes on `read` | Peer cleanly closed socket. Transition state to `.closing` and invoke `closeConnection`. |
| Client socket returns `EAGAIN` / `EWOULDBLOCK` | Not an error. Leave bytes in buffer and wait for next `EPOLL.IN`. |
| Buffer overflow (client sends > 64 KB before header completion) | Return `HTTP 431 Request Header Fields Too Large` to client, then close connection. |
| Max connections reached | Inbound connection is accepted and immediately closed, with a rate-limited log warning. |
| Stale/hung connections | `sweepTimeouts()` checks `last_activity_ns` against `config.connection_timeout_ms` and closes expired connections. |

---

## 6. Verification & Test Plan

Create `src/net/listener_test.zig` (or inline `test` blocks in `src/net/listener.zig`):

1. **Test 1: Listener Socket Binding & Non-Blocking State**
   - Initialize `TcpListener` on `127.0.0.1:0` (ephemeral port) or a high test port (e.g. `18080`).
   - Call `start()`. Verify `listen_fd >= 0` and `epoll_fd >= 0`.
   - Call `deinit()`. Verify all sockets closed cleanly.

2. **Test 2: Epoll Accept & Read Flow**
   - Start listener on `127.0.0.1:18081`.
   - Connect using standard client socket `std.net.tcpConnectToAddress`.
   - Client sends `"PING\r\n"`.
   - Run `listener.tick(100)`.
   - Verify connection slot is allocated, `conn.client_fd >= 0`, `conn.buf_len == 6`, and `conn.buf[0..6]` equals `"PING\r\n"`.
   - Close client. Run `listener.tick(100)`. Verify slot is reclaimed to `.idle`.

3. **Test 3: Max Connection Limit**
   - Initialize listener with `max_connections = 2`.
   - Open 3 connections. Verify first 2 are active, 3rd is rejected/closed.

---

## 7. Acceptance Criteria Checklist

- [ ] `src/net/connection.zig` defines `ConnectionState` and `Connection` struct with 64 KB buffer and arena.
- [ ] `src/net/listener.zig` implements non-blocking `epoll` socket listener on Linux x86_64.
- [ ] Accepts connections in loop until `WouldBlock`.
- [ ] Correctly registers and deregisters file descriptors in `epoll`.
- [ ] Zero memory leaks on connection opening, I/O, reset, and listener deinit (verified with `std.testing.allocator`).
- [ ] Passes `zig build test`.
