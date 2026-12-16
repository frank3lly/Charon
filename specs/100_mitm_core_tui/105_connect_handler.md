# Sub-Spec 105: CONNECT Handler

**Spec ID:** `105_connect_handler`
**Parent Phase:** [100_mitm_core_tui](100_mitm_core_tui.md)
**Deliverable ID:** `100-06`
**Target Zig Version:** `0.14.0`
**Target Files:**
- `src/proxy/connect.zig` (new)
- `src/proxy/pipeline.zig`
- `src/net/connection.zig`

---

## 1. Overview & Goal

The CONNECT handler is the integration point that bridges the plaintext HTTP proxy pipeline with the TLS MITM pipeline. When a client wants to talk HTTPS, it sends a `CONNECT host:port HTTP/1.1` request. This spec dictates how Charon intercepts that request, establishes the MITM environment (extracting SNI, forging certs, terminating TLS), and resumes parsing the now-decrypted HTTP traffic.

```
┌────────┐               ┌──────────────┐               ┌─────────┐
│ Client │   CONNECT     │ Proxy Engine │               │Upstream │
│        │ ─────────────▶│              │               │         │
│        │◀───────────── │ 200 OK       │               │         │
│        │  ClientHello  │              │               │         │
│        │ ─────────────▶│ SNI Extract  │               │         │
│        │               │ Forge Cert   │               │         │
│        │◀──────────────│ TLS Server   │   TLS Client  │         │
│        │  HTTP GET     │ Handshake    │──────────────▶│         │
│        │ ─────────────▶│ Decrypt      │ Encrypt       │         │
│        │               │             ─┼──────────────▶│         │
└────────┘               └──────────────┘               └─────────┘
```

---

## 2. Technical Constraints & Zig 0.14.0 API Specifics

1. **State Machine Additions:** Must transition the connection state smoothly through `.connect_received` -> `.tls_handshake_client` -> `.tls_handshake_upstream` -> `.reading_request` (decrypted).
2. **Buffer Management:** After the `200 OK` response, the remaining bytes in `conn.buf` (if the client pipelined the ClientHello) must be preserved for SNI extraction.
3. **Dependencies:** Relies on Spec 102 (Cert Forge), Spec 103 (SNI Extraction), and Spec 104 (TLS Termination).

---

## 3. Data Structures & Types

Create `src/proxy/connect.zig`:

```zig
const std = @import("std");
const connection = @import("../net/connection.zig");
const Connection = connection.Connection;

pub const ConnectHandler = struct {
    // Sends the 200 OK and prepares for TLS intercept
    pub fn handleConnect(conn: *Connection) !void;
    
    // Progresses the client-side TLS handshake
    pub fn advanceClientHandshake(conn: *Connection) !bool;

    // Progresses the upstream TLS handshake
    pub fn advanceUpstreamHandshake(conn: *Connection) !bool;
};
```

---

## 4. Core Implementation Logic

Modify `processConnection` in `src/proxy/pipeline.zig`:

1. **Detect CONNECT Request:**
   Inside `processConnection`, after parsing the request:
   ```zig
   if (std.mem.eql(u8, req.request_line.raw_method, "CONNECT")) {
       try @import("connect.zig").ConnectHandler.handleConnect(conn);
       return;
   }
   ```

2. **`handleConnect` Implementation:**
   - Extract `host:port` from `req.request_line.target`.
   - Send response: `"HTTP/1.1 200 Connection Established\r\n\r\n"`.
   - Update state: `conn.state = .connect_received`.
   - Mark connection as TLS: `conn.is_tls = true`.
   - Shift any unparsed bytes in `conn.buf` to the front (these might be the ClientHello).
   
3. **Event Loop Hook for TLS States:**
   In `src/net/listener.zig` or wherever I/O events are handled, check the state:
   - If `.connect_received`: Wait for `EPOLL.IN` or process existing bytes. Attempt SNI extraction (`extractSni`). If it returns `IncompleteMessage`, wait. Once extracted (or fallback to CONNECT host), generate cert, init Server context, set state to `.tls_handshake_client`.
   - If `.tls_handshake_client`: Call `advanceClientHandshake`. If true, resolve upstream, connect socket, init Client context, set state to `.tls_handshake_upstream`.
   - If `.tls_handshake_upstream`: Call `advanceUpstreamHandshake`. If true, set state to `.reading_request`.

4. **Transparent Decryption/Encryption:**
   Modify the read/write paths. If `conn.is_tls == true`, use `TlsStream.read/write` instead of `std.posix.read/write`.
   - `pipeline.zig` must use the correct read/write wrapper based on `conn.is_tls`.

---

## 5. Secondary Components / Invariants

- **Fallback Hostname:** If the `ClientHello` does not contain an SNI extension, use the host specified in the original `CONNECT` target line to forge the certificate.
- **State Segregation:** Keep plaintext reads and TLS reads distinct in the listener loop to avoid accidentally sending plaintext HTTP data through the `TlsStream`.

---

## 6. Edge Cases & Error Handling

| Scenario | Expected Behavior | Handling Mechanism |
|---|---|---|
| Invalid CONNECT target | 400 Bad Request | Close connection immediately after sending error. |
| ClientHello SNI missing, CONNECT IP target | Cert uses IP | Generate a certificate with the IP as the Common Name/SAN. |
| Upstream DNS resolution fails | 502 Bad Gateway | Send error over client TLS (if handshake done) or drop. |
| Client drops during handshake | Clean cleanup | Free TLS contexts, reset connection slot. |

---

## 7. Verification & Test Plan

Create `src/proxy/connect_test.zig`:

```zig
test "CONNECT method parsing and fallback" {
    // Mock a Connection struct and a CONNECT request buffer.
    // Call handleConnect and assert that the response buffer contains 200 OK
    // and that the state transitions to .connect_received.
}
```

---

## 8. Acceptance Criteria Checklist

- [x] `src/proxy/connect.zig` implemented.
- [x] `pipeline.zig` modified to intercept `CONNECT` requests and delegate to `ConnectHandler`.
- [x] State machine correctly walks through client handshake and upstream handshake.
- [x] Read/Write wrappers apply TLS decryption/encryption conditionally based on `conn.is_tls`.
- [x] Fails gracefully if SNI is missing and CONNECT host is malformed.
- [x] TUI Event bus correctly logs the CONNECT method prior to intercept.
