# Sub-Spec 003: Upstream Connector & Forwarding Pipeline

**Spec ID:** `003_upstream_connector`  
**Parent Phase:** [000_foundation](000_foundation.md)  
**Deliverable ID:** `000-04`  
**Target Zig Version:** `0.14.0`  
**Target Files:**
- `src/net/upstream.zig`
- `src/proxy/pipeline.zig`
- `src/proxy/mod.zig`

---

## 1. Overview & Goal

The Upstream Connector is responsible for taking a parsed client HTTP request, determining the target destination (host and port), resolving DNS, establishing a non-blocking TCP connection to the upstream server, rewriting the request into standard origin-form, transmitting it upstream, and streaming the upstream server's response back to the client while tapping the stream to publish captured events.

```
┌──────────────┐                  ┌─────────────────────────────────┐                  ┌─────────────────┐
│ Client (TCP) │                  │ Charon Proxy Engine             │                  │ Upstream Server │
└──────┬───────┘                  └────────────────┬────────────────┘                  └────────┬────────┘
       │                                           │                                            │
       │ 1. GET http://example.com/api HTTP/1.1    │                                            │
       ├──────────────────────────────────────────▶│                                            │
       │                                           │ 2. Resolve DNS (example.com -> 93.184.216.34)
       │                                           │ 3. Non-blocking TCP connect to :80         │
       │                                           ├───────────────────────────────────────────▶│
       │                                           │ 4. epoll waits for EPOLLOUT (connected)    │
       │                                           │◀───────────────────────────────────────────┤
       │                                           │ 5. Send rewritten: GET /api HTTP/1.1       │
       │                                           ├───────────────────────────────────────────▶│
       │                                           │ 6. Receive HTTP/1.1 200 OK + Body          │
       │                                           │◀───────────────────────────────────────────┤
       │                                           │ 7. Tap response & publish Event to RingBuf │
       │ 8. Forward raw response bytes             │                                            │
       │◀──────────────────────────────────────────┤                                            │
```

---

## 2. Technical Constraints & Rules

1. **Non-blocking Upstream Sockets:** Upstream connections MUST be non-blocking. Never perform blocking `connect()` on the event loop thread.
2. **Request Rewriting (Proxy to Origin Form):**
   - Standard forward proxies receive absolute URIs: `GET http://example.com:8080/path?query HTTP/1.1`.
   - Upstream servers expect origin-form: `GET /path?query HTTP/1.1`.
   - Proxy-specific headers (`Proxy-Connection`, `Proxy-Authorization`) MUST be stripped before forwarding.
3. **Synthetic Error Responses:** If upstream connection or DNS resolution fails, Charon MUST return a valid HTTP error response (`502 Bad Gateway` or `504 Gateway Timeout`) to the client before closing the connection.
4. **Memory Hygiene:** Upstream buffer and rewritten request strings MUST be allocated from the connection's `arena` and reclaimed upon request completion.

---

## 3. Data Structures & Types (`src/net/upstream.zig`)

```zig
const std = @import("std");

pub const UpstreamTarget = struct {
    host: []const u8, // e.g. "example.com" or "192.168.1.1"
    port: u16,        // e.g. 80
    path: []const u8, // e.g. "/index.html?v=1" or "/"

    pub fn parse(allocator: std.mem.Allocator, target_uri: []const u8, host_header: ?[]const u8) !UpstreamTarget {
        // Case 1: Absolute URI (e.g. "http://example.com:8080/path")
        if (std.mem.startsWith(u8, target_uri, "http://")) {
            const after_scheme = target_uri["http://".len..];
            const slash_idx = std.mem.indexOfScalar(u8, after_scheme, '/') orelse after_scheme.len;
            const host_port_part = after_scheme[0..slash_idx];
            const path_part = if (slash_idx < after_scheme.len) after_scheme[slash_idx..] else "/";

            var host_slice: []const u8 = host_port_part;
            var port: u16 = 80;

            if (std.mem.indexOfScalar(u8, host_port_part, ':')) |colon_idx| {
                host_slice = host_port_part[0..colon_idx];
                const port_str = host_port_part[colon_idx + 1 ..];
                port = try std.fmt.parseInt(u16, port_str, 10);
            }

            return UpstreamTarget{
                .host = host_slice,
                .port = port,
                .path = path_part,
            };
        }

        // Case 2: Origin Form (e.g. "/path") + Host header
        if (host_header) |host_hdr| {
            var host_slice: []const u8 = host_hdr;
            var port: u16 = 80;

            if (std.mem.indexOfScalar(u8, host_hdr, ':')) |colon_idx| {
                host_slice = host_hdr[0..colon_idx];
                const port_str = host_hdr[colon_idx + 1 ..];
                port = try std.fmt.parseInt(u16, port_str, 10);
            }

            return UpstreamTarget{
                .host = host_slice,
                .port = port,
                .path = target_uri,
            };
        }

        return error.MissingHost;
    }
};

pub const UpstreamConnectState = enum {
    resolving_dns,
    connecting,
    connected,
    failed,
};
```

---

## 4. DNS Resolution & Non-Blocking TCP Connection

### 4.1 DNS Resolution (`resolveHost`)

```zig
pub fn resolveHost(allocator: std.mem.Allocator, hostname: []const u8, port: u16) !std.net.Address {
    // In Zig 0.14.0, std.net.getAddressList handles DNS resolution
    var address_list = try std.net.getAddressList(allocator, hostname, port);
    defer address_list.deinit();

    if (address_list.addrs.len == 0) {
        return error.UnknownHostName;
    }

    // Prefer IPv4 for Phase 0
    for (address_list.addrs) |addr| {
        if (addr.any.family == std.posix.AF.INET) {
            return addr;
        }
    }

    return address_list.addrs[0];
}
```

### 4.2 Establishing Non-Blocking Upstream Socket (`connectUpstream`)

```zig
pub fn startConnectUpstream(target_addr: std.net.Address) !i32 {
    const sock = try std.posix.socket(
        std.posix.AF.INET,
        std.posix.SOCK.STREAM | std.posix.SOCK.NONBLOCK | std.posix.SOCK.CLOEXEC,
        std.posix.IPPROTO.TCP,
    );
    errdefer std.posix.close(sock);

    // Initiate non-blocking connection
    const connect_res = std.posix.connect(sock, &target_addr.any, target_addr.getOsSockLen());
    if (connect_res) {
        // Connected immediately (rare for non-blocking, but possible on loopback)
        return sock;
    } else |err| switch (err) {
        error.WouldBlock => {
            // Connection is in progress, epoll will notify with EPOLLOUT when complete
            return sock;
        },
        else => return err,
    }
}
```

### 4.3 Verifying Upstream Connection Completion in Epoll

When `epoll_wait` fires with `EPOLLOUT` on `upstream_fd`:

```zig
pub fn checkConnectResult(sock: i32) !void {
    var err_code: c_int = 0;
    var len: std.posix.socklen_t = @sizeOf(c_int);
    
    // Check SO_ERROR socket option
    try std.posix.getsockopt(sock, std.posix.SOL.SOCKET, std.posix.SO.ERROR, std.mem.asBytes(&err_code));
    if (err_code != 0) {
        return error.ConnectionRefused;
    }
}
```

---

## 5. Request Rewriter (`src/proxy/pipeline.zig`)

### 5.1 Rewriting Request to Origin Form

When forwarding to upstream, rebuild the HTTP request line and filter unwanted headers:

```zig
pub fn serializeUpstreamRequest(
    allocator: std.mem.Allocator,
    req: @import("../http/types.zig").Request,
    target: UpstreamTarget,
) ![]const u8 {
    var out = std.ArrayList(u8).init(allocator);
    errdefer out.deinit();

    const writer = out.writer();

    // 1. Write Request Line in origin form: e.g. "GET /path HTTP/1.1\r\n"
    try writer.print("{s} {s} HTTP/1.1\r\n", .{
        req.request_line.raw_method,
        target.path,
    });

    // 2. Write Headers (filtering out proxy headers)
    var host_written = false;
    for (req.headers) |h| {
        // Strip proxy headers
        if (h.is("Proxy-Connection") or h.is("Proxy-Authorization")) {
            continue;
        }

        if (h.is("Host")) {
            try writer.print("Host: {s}\r\n", .{target.host});
            host_written = true;
        } else {
            try writer.print("{s}: {s}\r\n", .{ h.name, h.value });
        }
    }

    if (!host_written) {
        try writer.print("Host: {s}\r\n", .{target.host});
    }

    // End of headers
    try writer.writeAll("\r\n");

    // 3. Append Body
    if (req.body.len > 0) {
        try writer.writeAll(req.body);
    }

    return out.toOwnedSlice();
}
```

---

## 6. Synthetic Error Response Generator

When upstream connection or DNS fails, Charon responds directly to the client:

```zig
pub fn sendBadGateway(client_fd: i32, message: []const u8) void {
    var buf: [512]u8 = undefined;
    const body = message;
    const response = std.fmt.bufPrint(&buf,
        "HTTP/1.1 502 Bad Gateway\r\n" ++
        "Server: Charon/0.1.0\r\n" ++
        "Content-Type: text/plain; charset=utf-8\r\n" ++
        "Content-Length: {d}\r\n" ++
        "Connection: close\r\n" ++
        "\r\n" ++
        "{s}",
        .{ body.len, body },
    ) catch return;

    _ = std.posix.write(client_fd, response) catch {};
}

pub fn sendGatewayTimeout(client_fd: i32) void {
    const response =
        "HTTP/1.1 504 Gateway Timeout\r\n" ++
        "Server: Charon/0.1.0\r\n" ++
        "Content-Type: text/plain; charset=utf-8\r\n" ++
        "Content-Length: 24\r\n" ++
        "Connection: close\r\n" ++
        "\r\n" ++
        "Gateway Timeout (Charon)\n";

    _ = std.posix.write(client_fd, response) catch {};
}
```

---

## 7. Verification & Test Plan

Create `src/proxy/upstream_test.zig`:

```zig
test "Parse UpstreamTarget from absolute URI" {
    const allocator = std.testing.allocator;
    const uri = "http://example.com:8080/api/v1/resource?id=123";
    const target = try UpstreamTarget.parse(allocator, uri, null);
    
    try std.testing.expectEqualStrings("example.com", target.host);
    try std.testing.expectEqual(@as(u16, 8080), target.port);
    try std.testing.expectEqualStrings("/api/v1/resource?id=123", target.path);
}

test "Parse UpstreamTarget from relative URI and Host header" {
    const allocator = std.testing.allocator;
    const uri = "/index.html";
    const host_hdr = "my-site.org";
    const target = try UpstreamTarget.parse(allocator, uri, host_hdr);
    
    try std.testing.expectEqualStrings("my-site.org", target.host);
    try std.testing.expectEqual(@as(u16, 80), target.port);
    try std.testing.expectEqualStrings("/index.html", target.path);
}

test "Rewrite request strips Proxy-Connection and rewrites request line" {
    const allocator = std.testing.allocator;
    var req_parser = @import("../http/request_parser.zig").RequestParser.init();
    const raw_req = "GET http://example.com/foo HTTP/1.1\r\nHost: example.com\r\nProxy-Connection: keep-alive\r\nUser-Agent: test\r\n\r\n";
    const req = (try req_parser.parse(raw_req)).?;
    
    const target = try UpstreamTarget.parse(allocator, req.request_line.target, req.getHeader("Host"));
    const rewritten = try serializeUpstreamRequest(allocator, req, target);
    defer allocator.free(rewritten);
    
    try std.testing.expect(std.mem.startsWith(u8, rewritten, "GET /foo HTTP/1.1\r\n"));
    try std.testing.expect(std.mem.indexOf(u8, rewritten, "Proxy-Connection") == null);
    try std.testing.expect(std.mem.indexOf(u8, rewritten, "Host: example.com\r\n") != null);
}
```

---

## 8. Acceptance Criteria Checklist

- [ ] `UpstreamTarget.parse` correctly extracts host, port, and path from absolute URIs and Host headers.
- [ ] Non-blocking TCP connect initiates connection without blocking the event loop.
- [ ] `serializeUpstreamRequest` translates proxy URIs to origin form and strips proxy headers.
- [ ] Returns 502 on DNS resolution error, 504 on timeout/connect failure.
- [ ] Passes all unit tests in `upstream_test.zig` via `zig build test`.
