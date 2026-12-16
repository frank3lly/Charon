# Beej's Guide to Network Programming — Zig 0.14.0 Adaptation

> **Original guide by Brian "Beej Jorgensen" Hall — [beej.us/guide/bgnet](https://beej.us/guide/bgnet/)**
>
> This is an idiomatic **Zig 0.14.0** adaptation of Beej's classic guide. It teaches the same networking
> concepts using Zig's type-safe standard library (`std.net`, `std.posix`, `std.mem`) instead of raw C.
> This is **not** a literal translation — it is a modern adaptation tailored for building systems software like **Charon**.

---

## Table of Contents

1. [3.2 Byte Order](#32-byte-order)
2. [3.3 Addresses and Sockets Structs](#33-addresses-and-sockets-structs)
3. [3.4 IP Address Manipulation](#34-ip-address-manipulation)
4. [4.1 getaddrinfo() & Address Resolution](#41-getaddrinfo--address-resolution)
5. [4.2 socket() — Get the File Descriptor](#42-socket--get-the-file-descriptor)
6. [4.3 bind() — What Port Am I On?](#43-bind--what-port-am-i-on)
7. [4.4 connect() — Hey, You!](#44-connect--hey-you)
8. [4.5 listen() — Waiting for Incoming Connections](#45-listen--waiting-for-incoming-connections)
9. [4.6 accept() — Grabbing a Client Off the Queue](#46-accept--grabbing-a-client-off-the-queue)
10. [4.7 send() and recv() — Moving Data](#47-send-and-recv--moving-data)
11. [4.8 close() and shutdown()](#48-close-and-shutdown)
12. [5.1 Complete Stream Server (server.zig)](#51-complete-stream-server-serverzig)
13. [5.2 Complete Stream Client (client.zig)](#52-complete-stream-client-clientzig)
14. [6.1 Multiplexing I/O: poll() and epoll()](#61-multiplexing-io-poll-and-epoll)

---

## 3.2 Byte Order

In network programming, numbers traveling across the wire must be in **Network Byte Order** (which is **Big-Endian** — most significant byte first). 

Most consumer processors (x86_64, ARM in little-endian mode) store numbers in memory in **Host Byte Order** (which is **Little-Endian** — least significant byte first).

In C, you have four distinct functions with confusing names (`htons`, `htonl`, `ntohs`, `ntohl`). In Zig, **`std.mem`** provides generic, type-safe functions that work for any integer size:

```zig
const std = @import("std");

// Host to Network (Big-Endian)
const net_port = std.mem.nativeToBig(u16, 8080);
const net_ip   = std.mem.nativeToBig(u32, 0x7F000001);

// Network to Host
const host_port = std.mem.bigToNative(u16, net_port);
const host_ip   = std.mem.bigToNative(u32, net_ip);
```

### Cheat Sheet

| C Macro | What it means | Zig 0.14.0 Equivalent |
|---|---|---|
| `htons(val)` | Host to Network Short (16-bit) | `std.mem.nativeToBig(u16, val)` |
| `htonl(val)` | Host to Network Long (32-bit) | `std.mem.nativeToBig(u32, val)` |
| `ntohs(val)` | Network to Host Short (16-bit) | `std.mem.bigToNative(u16, val)` |
| `ntohl(val)` | Network to Host Long (32-bit) | `std.mem.bigToNative(u32, val)` |

---

## 3.3 Addresses and Sockets Structs

In C, you have to cast between `struct sockaddr`, `struct sockaddr_in` (IPv4), and `struct sockaddr_in6` (IPv6), dealing with `memset` and manual zero-padding (`sin_zero`).

In Zig 0.14.0, **`std.net.Address`** is a type-safe **tagged union** that holds both IPv4 and IPv6 addresses:

```zig
const std = @import("std");
const Address = std.net.Address;

// 1. Initialize IPv4 (127.0.0.1:8080)
const addr4 = Address.initIp4([4]u8{ 127, 0, 0, 1 }, 8080);

// 2. Initialize IPv6 (::1:8080)
const addr6 = Address.initIp6([16]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 }, 8080, 0, 0);

// Inspect the family safely
switch (addr4.any.family) {
    std.posix.AF.INET  => std.debug.print("IPv4 address\n", .{}),
    std.posix.AF.INET6 => std.debug.print("IPv6 address\n", .{}),
    else => unreachable,
}
```

### Passing to POSIX Syscalls

When a POSIX function (`bind`, `connect`, `accept`) requires a raw pointer to `sockaddr`, `Address` provides:
* **`addr.any`** — provides the underlying `std.posix.sockaddr`
* **`addr.getOsSockLen()`** — provides the OS-specific socket address length

```zig
const sock = try std.posix.socket(addr4.any.family, std.posix.SOCK.STREAM, 0);
try std.posix.bind(sock, &addr4.any, addr4.getOsSockLen());
```

---

## 3.4 IP Address Manipulation

In C, you use `inet_pton` and `inet_ntop` to convert between string IPs and binary structs.

In Zig:
* **String ➔ Binary**: Use `Address.parseIp()` (auto-detects IPv4 or IPv6!), `Address.parseIp4()`, or `Address.parseIp6()`.
* **Binary ➔ String**: `Address` natively implements Zig's `{}` formatting.

```zig
const std = @import("std");
const Address = std.net.Address;

pub fn main() !void {
    const port: u16 = 443;

    // Parse string to address (replaces inet_pton)
    const addr = try Address.parseIp("10.12.110.57", port);

    // Format address to string (replaces inet_ntop)
    std.debug.print("Address is: {}\n", .{addr}); // Prints "10.12.110.57:443"

    // Format into a buffer if you need a string slice
    var buf: [64]u8 = undefined;
    const str = try std.fmt.bufPrint(&buf, "{}", .{addr});
    std.debug.print("Formatted slice: {s}\n", .{str});
}
```

---

## 4.1 getaddrinfo() & Address Resolution

In C, `getaddrinfo()` performs DNS resolution and returns a dynamically allocated linked list that you must manually traverse and free with `freeaddrinfo()`.

In Zig 0.14.0, **`std.net.getAddressList`** resolves hostnames using Zig's standard allocator and returns a safe slice of addresses:

```zig
//! showip.zig — Resolve and print all IPs for a hostname
const std = @import("std");

pub fn main() !void {
    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    var args = try std.process.argsWithAllocator(allocator);
    defer args.deinit();

    _ = args.skip(); // Skip executable name
    const hostname = args.next() orelse {
        std.debug.print("usage: showip <hostname>\n", .{});
        return;
    };

    // Resolves hostname to all available IPv4 and IPv6 addresses
    const list = try std.net.getAddressList(allocator, hostname, 80);
    defer list.deinit();

    std.debug.print("IP addresses for {s}:\n\n", .{hostname});
    for (list.addrs) |addr| {
        if (addr.any.family == std.posix.AF.INET) {
            std.debug.print("  IPv4: {}\n", .{addr});
        } else if (addr.any.family == std.posix.AF.INET6) {
            std.debug.print("  IPv6: {}\n", .{addr});
        }
    }
}
```

---

## 4.2 socket() — Get the File Descriptor

Creating a network socket in Zig returns an open file descriptor (`std.posix.fd_t`) or a typed error:

```zig
const std = @import("std");

// Create a TCP stream socket
const sock = try std.posix.socket(
    std.posix.AF.INET,       // Domain: IPv4
    std.posix.SOCK.STREAM,   // Type: TCP stream
    std.posix.IPPROTO.TCP,   // Protocol: TCP
);
defer std.posix.close(sock); // Ensure fd is closed on scope exit
```

---

## 4.3 bind() — What Port Am I On?

Servers call `bind()` to attach their socket to a specific local port and interface:

```zig
const std = @import("std");
const Address = std.net.Address;

pub fn main() !void {
    // Bind to 0.0.0.0:3490 (all interfaces, port 3490)
    const addr = Address.initIp4([4]u8{ 0, 0, 0, 0 }, 3490);

    const sock = try std.posix.socket(addr.any.family, std.posix.SOCK.STREAM, 0);
    defer std.posix.close(sock);

    // Set SO_REUSEADDR to prevent "Address already in use" errors on restart
    try std.posix.setsockopt(
        sock,
        std.posix.SOL.SOCKET,
        std.posix.SO.REUSEADDR,
        &std.mem.toBytes(@as(c_int, 1)),
    );

    // Bind socket to address
    try std.posix.bind(sock, &addr.any, addr.getOsSockLen());
    std.debug.print("Successfully bound to port 3490\n", .{});
}
```

---

## 4.4 connect() — Hey, You!

Clients call `connect()` to establish a connection with a remote server:

```zig
const std = @import("std");
const Address = std.net.Address;

pub fn main() !void {
    // Connect to 127.0.0.1:3490
    const target = try Address.parseIp4("127.0.0.1", 3490);

    const sock = try std.posix.socket(target.any.family, std.posix.SOCK.STREAM, 0);
    defer std.posix.close(sock);

    try std.posix.connect(sock, &target.any, target.getOsSockLen());
    std.debug.print("Connected to server!\n", .{});
}
```

---

## 4.5 listen() — Waiting for Incoming Connections

`listen()` turns an ordinary socket into a listening server socket with a queue backlog:

```zig
// Backlog = 10 (queue up to 10 incoming connections)
try std.posix.listen(sock, 10);
std.debug.print("Listening for incoming connections...\n", .{});
```

---

## 4.6 accept() — Grabbing a Client Off the Queue

`accept()` blocks until a client connects, returning a **new socket descriptor** dedicated to communicating with that client:

```zig
var client_addr: std.posix.sockaddr.storage = undefined;
var addr_len: std.posix.socklen_t = @sizeOf(std.posix.sockaddr.storage);

// accept() returns the new client file descriptor
const client_fd = try std.posix.accept(
    listen_sock,
    @ptrCast(&client_addr),
    &addr_len,
    0,
);
defer std.posix.close(client_fd);

std.debug.print("Accepted connection on fd: {}\n", .{client_fd});
```

---

## 4.7 send() and recv() — Moving Data

### Sending Data
```zig
const msg = "Hello from Zig server!\n";
const bytes_sent = try std.posix.send(client_fd, msg, 0);
```

> **Helper: Sending All Bytes Safely**
> `send()` might not transmit all bytes in one call if the OS buffer is full. Here is a helper:
> ```zig
> fn sendAll(fd: std.posix.fd_t, data: []const u8) !void {
>     var total_sent: usize = 0;
>     while (total_sent < data.len) {
>         const sent = try std.posix.send(fd, data[total_sent..], 0);
>         if (sent == 0) return error.ConnectionClosed;
>         total_sent += sent;
>     }
> }
> ```

### Receiving Data
```zig
var buf: [1024]u8 = undefined;
const bytes_read = try std.posix.recv(client_fd, &buf, 0);

if (bytes_read == 0) {
    std.debug.print("Client disconnected cleanly.\n", .{});
} else {
    std.debug.print("Received: {s}\n", .{buf[0..bytes_read]});
}
```

---

## 4.8 close() and shutdown()

* **`std.posix.close(fd)`**: Closes the file descriptor completely.
* **`std.posix.shutdown(fd, how)`**: Half-closes connection (e.g. `.recv`, `.send`, or `.both`).

---

## 5.1 Complete Stream Server (server.zig)

Here is a full TCP server that listens on port 3490, accepts incoming connections, and replies:

```zig
//! server.zig — Complete TCP stream server
//! Run: zig run server.zig

const std = @import("std");
const Address = std.net.Address;

pub fn main() !void {
    const PORT: u16 = 3490;
    const bind_addr = Address.initIp4([4]u8{ 0, 0, 0, 0 }, PORT);

    const server_fd = try std.posix.socket(bind_addr.any.family, std.posix.SOCK.STREAM, 0);
    defer std.posix.close(server_fd);

    // Allow socket address reuse
    try std.posix.setsockopt(
        server_fd,
        std.posix.SOL.SOCKET,
        std.posix.SO.REUSEADDR,
        &std.mem.toBytes(@as(c_int, 1)),
    );

    // Bind and listen
    try std.posix.bind(server_fd, &bind_addr.any, bind_addr.getOsSockLen());
    try std.posix.listen(server_fd, 10);

    std.debug.print("Server listening on port {}...\n", .{PORT});

    while (true) {
        var client_addr: std.posix.sockaddr.storage = undefined;
        var addr_len: std.posix.socklen_t = @sizeOf(std.posix.sockaddr.storage);

        const client_fd = std.posix.accept(server_fd, @ptrCast(&client_addr), &addr_len, 0) catch |err| {
            std.debug.print("accept error: {}\n", .{err});
            continue;
        };
        defer std.posix.close(client_fd);

        std.debug.print("Got connection from client!\n", .{});

        // Send greeting
        const greeting = "Hello from Charon TCP server!\n";
        _ = try std.posix.send(client_fd, greeting, 0);
    }
}
```

---

## 5.2 Complete Stream Client (client.zig)

Here is the corresponding client that connects to the server and reads its response:

```zig
//! client.zig — Complete TCP stream client
//! Run: zig run client.zig

const std = @import("std");
const Address = std.net.Address;

pub fn main() !void {
    const target_addr = try Address.parseIp4("127.0.0.1", 3490);

    const sock = try std.posix.socket(target_addr.any.family, std.posix.SOCK.STREAM, 0);
    defer std.posix.close(sock);

    try std.posix.connect(sock, &target_addr.any, target_addr.getOsSockLen());
    std.debug.print("Connected to server!\n", .{});

    var buf: [1024]u8 = undefined;
    const n = try std.posix.recv(sock, &buf, 0);

    std.debug.print("Server says: {s}", .{buf[0..n]});
}
```

---

## 6.1 Multiplexing I/O: poll() and epoll()

For a high-throughput proxy like **Charon**, blocking in `accept()` or `recv()` on one thread blocks all other users. We use **I/O Multiplexing** (`epoll` on Linux).

### Linux epoll Event Loop Pattern

```zig
const std = @import("std");
const linux = std.os.linux;

pub fn runEventLoop(listen_sock: std.posix.fd_t) !void {
    // 1. Create epoll instance (with close-on-exec flag)
    const epfd = try std.posix.epoll_create1(linux.EPOLL.CLOEXEC);
    defer std.posix.close(epfd);

    // 2. Register listening socket for EPOLLIN (incoming connections)
    var ev = linux.epoll_event{
        .events = linux.EPOLL.IN,
        .data = .{ .fd = listen_sock },
    };
    try std.posix.epoll_ctl(epfd, linux.EPOLL_CTL_ADD, listen_sock, &ev);

    // 3. Event loop
    var event_buf: [64]linux.epoll_event = undefined;
    while (true) {
        // epoll_wait blocks until at least one event occurs (timeout = -1 for infinite)
        const ready_count = std.posix.epoll_wait(epfd, &event_buf, -1);

        for (event_buf[0..ready_count]) |ready_event| {
            const fd = ready_event.data.fd;

            if (fd == listen_sock) {
                // New connection arrival: accept and add to epoll
                var storage: std.posix.sockaddr.storage = undefined;
                var slen: std.posix.socklen_t = @sizeOf(std.posix.sockaddr.storage);
                const client_fd = try std.posix.accept(listen_sock, @ptrCast(&storage), &slen, std.posix.SOCK.NONBLOCK);

                var client_ev = linux.epoll_event{
                    .events = linux.EPOLL.IN | linux.EPOLL.ET, // Edge-triggered
                    .data = .{ .fd = client_fd },
                };
                try std.posix.epoll_ctl(epfd, linux.EPOLL_CTL_ADD, client_fd, &client_ev);
            } else {
                // Incoming traffic from an existing connection: read and proxy
                var buffer: [4096]u8 = undefined;
                const bytes = std.posix.recv(fd, &buffer, 0) catch 0;
                if (bytes == 0) {
                    // Connection closed by client: remove from epoll & close
                    try std.posix.epoll_ctl(epfd, linux.EPOLL_CTL_DEL, fd, null);
                    std.posix.close(fd);
                } else {
                    // Process captured HTTP packet
                }
            }
        }
    }
}
```

This `epoll` event loop directly feeds into **Stage 000** of Charon's architecture!
