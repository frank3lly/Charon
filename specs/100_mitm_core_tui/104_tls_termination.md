# Sub-Spec 104: TLS Termination & Origination

**Spec ID:** `104_tls_termination`
**Parent Phase:** [100_mitm_core_tui](100_mitm_core_tui.md)
**Deliverable ID:** `100-04, 100-05`
**Target Zig Version:** `0.14.0`
**Target Files:**
- `src/tls/engine.zig`
- `src/tls/stream.zig`
- `src/net/connection.zig`

---

## 1. Overview & Goal

For Charon to MITM HTTPS, it must intercept the TLS stream by acting as a TLS Server (to the client) and a TLS Client (to the upstream server). This spec wraps the underlying cryptographic operations in an interface that handles both sides, enabling the proxy pipeline to read and write plaintext HTTP on top of standard file descriptors.

```
┌─────────┐      ┌─────────────────────────┐      ┌────────────┐
│         │      │          Charon         │      │            │
│ Client  │◀────▶│ Client TLS   Upstream   │◀────▶│  Upstream  │
│ Browser │      │ Server       TLS Client │      │  Server    │
│         │      │ (BearSSL)    (std.crypto)      │            │
└─────────┘      └─────────────────────────┘      └────────────┘
```

---

## 2. Technical Constraints & Zig 0.14.0 API Specifics

1. **Client-side TLS Server:** Zig 0.14.0's `std.crypto.tls` does *not* provide a Server implementation. We must use an external C dependency for the Server role. **Decision:** We will use `zig-bearssl` or system OpenSSL via `@cImport("openssl/ssl.h")`. For this specification, assume standard OpenSSL/BoringSSL C API.
2. **Upstream TLS Client:** We *could* use Zig's `std.crypto.tls.Client`, but for symmetry and connection pooling simplicity, we will use the same external library for both Server and Client roles in the MVP.
3. **Non-blocking I/O:** The TLS engine must support state machines that can return `EAGAIN`/`EWOULDBLOCK`. Decryption/encryption should happen over the existing connection buffer.
4. **Integration with `Connection`:** The `Connection` struct must be updated to track TLS state.

---

## 3. Data Structures & Types

### 3.1 Connection Modifications (`src/net/connection.zig`)

Modify `ConnectionState`:
```zig
pub const ConnectionState = enum {
    idle,
    reading_request,
    connect_received,       // New
    tls_handshake_client,   // New
    tls_handshake_upstream, // New
    connecting_upstream,
    forwarding_to_upstream,
    reading_response,
    forwarding_to_client,
    closing,
};
```

Add fields to `Connection`:
```zig
    // Inside Connection struct
    is_tls: bool,
    tls_client_ctx: ?*anyopaque,   // Opaque pointer to OpenSSL/BearSSL SSL struct
    tls_upstream_ctx: ?*anyopaque,
```

### 3.2 TlsEngine Interface (`src/tls/engine.zig`)

```zig
const std = @import("std");

pub const TlsError = error{
    HandshakeFailed,
    CertificateError,
    ReadWouldBlock,
    WriteWouldBlock,
    ConnectionClosed,
    UnknownContext,
};

pub const TlsEngine = struct {
    // Global initialization for the underlying crypto library.
    pub fn initGlobal() !void;
    pub fn deinitGlobal() void;
    
    // Creates a Server context with the forged cert and private key
    pub fn createServerContext(cert_pem: []const u8, key_pem: []const u8) !*anyopaque;
    
    // Creates a Client context to connect to an upstream host
    pub fn createClientContext(hostname: []const u8) !*anyopaque;
    
    pub fn freeContext(ctx: *anyopaque) void;

    // Perform handshake step. Returns true if complete, false if EAGAIN
    pub fn doHandshake(ctx: *anyopaque, fd: i32) TlsError!bool;
};
```

### 3.3 TlsStream Interface (`src/tls/stream.zig`)

```zig
const std = @import("std");
const TlsError = @import("engine.zig").TlsError;

pub const TlsStream = struct {
    ctx: *anyopaque,
    fd: i32,
    
    pub fn read(self: TlsStream, buffer: []u8) TlsError!usize;
    pub fn write(self: TlsStream, buffer: []const u8) TlsError!usize;
};
```

---

## 4. Core Implementation Logic

1. **Global Initialization:**
   - In `initGlobal()`, call `SSL_library_init()`, `SSL_load_error_strings()`, and `OpenSSL_add_all_algorithms()` (or BearSSL equivalents).
   
2. **Server Context (`createServerContext`):**
   - Create an `SSL_CTX` using `TLS_server_method()`.
   - Load the `cert_pem` and `key_pem` (e.g. using `SSL_CTX_use_certificate_chain_file` via memory bio, or `SSL_CTX_use_certificate_ASN1`).
   - Create an `SSL` instance from the `SSL_CTX`.
   - Return the pointer cast to `*anyopaque`.
   
3. **Client Context (`createClientContext`):**
   - Create an `SSL_CTX` using `TLS_client_method()`.
   - Set SNI: `SSL_set_tlsext_host_name(ssl, hostname.ptr)`.
   - Create an `SSL` instance.
   - Return pointer.
   
4. **Handshake Logic (`doHandshake`):**
   - Bind `fd` to the SSL context: `SSL_set_fd(ssl, fd)`.
   - Call `SSL_do_handshake(ssl)`.
   - If return == 1, return `true` (success).
   - If return < 0, call `SSL_get_error()`.
     - If `SSL_ERROR_WANT_READ` or `SSL_ERROR_WANT_WRITE`, return `false` (EAGAIN).
     - Otherwise, return `error.HandshakeFailed`.

5. **Read/Write (`TlsStream`):**
   - `read`: call `SSL_read()`. Handle WANT_READ -> `ReadWouldBlock`.
   - `write`: call `SSL_write()`. Handle WANT_WRITE -> `WriteWouldBlock`. Handle WANT_READ -> `WriteWouldBlock` (re-negotiation).

---

## 5. Secondary Components / Invariants

- **Non-blocking FDs:** The OpenSSL wrapper must correctly interpret WANT_READ and WANT_WRITE, ensuring that Charon's main epoll loop can continue tick processing without thread blocking.
- **Memory Management:** The `SSL` contexts must be freed (`SSL_free`) when the `Connection` resets or is closed.

---

## 6. Edge Cases & Error Handling

| Scenario | Expected Behavior | Handling Mechanism |
|---|---|---|
| Upstream uses unsupported cipher | Handshake fails cleanly | `doHandshake` returns `error.HandshakeFailed`. Proxy returns 502 Bad Gateway to client. |
| Client disconnects during handshake | Detect EOF | `SSL_do_handshake` returns `SSL_ERROR_SYSCALL` with EOF. Close connection. |
| Read/Write on closed TLS session | Return error | Map `SSL_ERROR_ZERO_RETURN` to `error.ConnectionClosed`. |

---

## 7. Verification & Test Plan

Create a mock test in `src/tls/stream_test.zig` (if full openssl isn't linked for unit tests, mock the TlsEngine interface):

```zig
test "TlsStream read/write error mapping" {
    // This test ensures that the wrapping logic correctly maps 
    // internal errors to the Zig TlsError enum.
    // E.g., simulating SSL_read returning WANT_READ.
}
```
*Note: Full integration testing of TLS termination requires the CONNECT handler, which is addressed in Spec 105.*

---

## 8. Acceptance Criteria Checklist

- [x] `src/tls/engine.zig` defines the Server and Client context initialization.
- [x] `src/tls/stream.zig` provides transparent `read` and `write` wrapping.
- [x] `Connection` struct is updated to store TLS contexts and new states.
- [x] Proper error mapping from C library errors to Zig `error{}` sets.
- [x] Memory leaks avoided by freeing TLS contexts on connection reset.
