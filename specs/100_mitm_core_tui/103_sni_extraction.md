# Sub-Spec 103: SNI Extraction

**Spec ID:** `103_sni_extraction`
**Parent Phase:** [100_mitm_core_tui](100_mitm_core_tui.md)
**Deliverable ID:** `100-03`
**Target Zig Version:** `0.14.0`
**Target Files:**
- `src/tls/sni.zig`
- `src/tls/mod.zig`

---

## 1. Overview & Goal

The goal of this spec is to parse the TLS `ClientHello` message to extract the Server Name Indication (SNI) extension. This is critical for knowing which certificate to forge when intercepting HTTPS traffic via MITM. The parsing must be zero-copy, reading directly from the connection buffer and returning a slice representing the hostname.

```
┌─────────────────┐       ┌──────────────────────┐       ┌─────────────┐
│ Client (Browser)│──────▶│ Charon SNI Extractor │──────▶│ Certificate │
└─────────────────┘       └──────────────────────┘       │    Forge    │
     ClientHello            - Parse Record Layer         └─────────────┘
                            - Parse Handshake Layer
                            - Find Extension 0x0000
                            - Extract HostName (0x00)
```

---

## 2. Technical Constraints & Zig 0.14.0 API Specifics

1. **Zero-copy parsing**: The function must take `[]const u8` and return a sub-slice `[]const u8`. It should not allocate memory.
2. **Bounds checking**: Every offset progression must be checked against the bounds of the input slice to prevent out-of-bounds reads or panics. If the buffer is incomplete, return an `IncompleteMessage` error.
3. **Big-endian formats**: All lengths in TLS are network byte order (big-endian). Use `std.mem.readInt(u16, slice, .big)` to read 2-byte lengths safely.
4. **No external dependencies**: This should be implemented entirely using Zig stdlib.

---

## 3. Data Structures & Types

Create `src/tls/sni.zig` with the following:

```zig
const std = @import("std");

pub const SniError = error{
    IncompleteMessage,
    NotHandshake,
    NotClientHello,
    InvalidFormat,
    ExtensionNotFound,
};

/// Zero-copy extraction of the SNI hostname from a TLS ClientHello.
/// Returns the hostname slice from the provided buffer, or an error.
pub fn extractSni(buffer: []const u8) SniError![]const u8 {
    // Implementation in Section 4
}
```

Add to `src/tls/mod.zig`:
```zig
pub const sni = @import("sni.zig");
pub const extractSni = sni.extractSni;
pub const SniError = sni.SniError;
```

---

## 4. Core Implementation Logic

Implement `extractSni` step by step (RFC 5246 and RFC 6066):

1. **Check TLS Record Header (5 bytes):**
   - Ensure `buffer.len >= 5`.
   - Content Type (`buffer[0]`): must be `0x16` (Handshake).
   - Protocol Version (`buffer[1..3]`): typically 0x0301 (TLS 1.0) to 0x0303 (TLS 1.2), but we don't strictly reject based on this.
   - Record Length (`buffer[3..5]`): `readInt(u16, ...)` - ensure `buffer.len >= 5 + record_length`. If not, return `error.IncompleteMessage`.

2. **Check Handshake Header (4 bytes):**
   - Offset: `5`. Ensure remaining length >= 4.
   - Handshake Type (`buffer[5]`): must be `0x01` (ClientHello).
   - Handshake Length (`buffer[6..9]`): 3 bytes. Can read as `(u32(buffer[6]) << 16) | (u32(buffer[7]) << 8) | buffer[8]`.
   - Ensure `buffer.len >= 5 + 4 + handshake_length`.

3. **Skip ClientHello Fixed Fields:**
   - Offset: `9`.
   - Client Version (2 bytes) -> Offset: `11`.
   - Client Random (32 bytes) -> Offset: `43`.
   - Ensure `buffer.len >= 43`.

4. **Skip Variable Length Fields:**
   - **Session ID:**
     - Read length `session_id_len = buffer[43]`.
     - Offset: `44 + session_id_len`. Ensure bounds.
   - **Cipher Suites:**
     - Read length `cipher_suites_len = readInt(u16, buffer[offset..offset+2])`.
     - Offset: `offset + 2 + cipher_suites_len`. Ensure bounds.
   - **Compression Methods:**
     - Read length `comp_methods_len = buffer[offset]`.
     - Offset: `offset + 1 + comp_methods_len`. Ensure bounds.

5. **Parse Extensions Length:**
   - If `offset == buffer.len`, return `error.ExtensionNotFound` (no extensions).
   - Ensure `offset + 2 <= buffer.len`.
   - Read `extensions_len = readInt(u16, buffer[offset..offset+2])`.
   - Offset: `offset + 2`.
   - Ensure `offset + extensions_len <= buffer.len`. Limit scanning to this end bound.

6. **Iterate Extensions:**
   - Loop while `offset + 4 <= end_bound`:
     - Read `ext_type = readInt(u16, buffer[offset..offset+2])`.
     - Read `ext_len = readInt(u16, buffer[offset+2..offset+4])`.
     - `ext_data_offset = offset + 4`.
     - Ensure `ext_data_offset + ext_len <= end_bound`.
     - If `ext_type == 0x0000` (Server Name):
       - Jump to step 7.
     - Else: `offset = ext_data_offset + ext_len`.
   - If loop ends without finding `0x0000`, return `error.ExtensionNotFound`.

7. **Parse SNI Extension Data:**
   - Inside the extension data (`buffer[ext_data_offset .. ext_data_offset + ext_len]`):
   - Ensure length >= 2.
   - Read `list_len = readInt(u16, ...)`. Offset +2.
   - Loop while there is data in the list (typically 1 entry):
     - Ensure length >= 3 for entry header.
     - Read `name_type = buffer[local_offset]`.
     - Read `name_len = readInt(u16, buffer[local_offset+1 .. local_offset+3])`.
     - If `name_type == 0x00` (host_name):
       - Ensure `local_offset + 3 + name_len <= list_len_end`.
       - Return `buffer[local_offset+3 .. local_offset+3+name_len]`.
     - Else: skip `3 + name_len`.
   - Return `error.ExtensionNotFound`.

---

## 5. Secondary Components / Invariants

- **Invariant:** The memory returned by `extractSni` is a slice of the input `buffer`. The caller must not mutate the buffer while holding the slice, and the lifetime of the slice is tied to the buffer.
- **Invariant:** If the connection delivers a partial `ClientHello`, the function must return `error.IncompleteMessage` instead of `error.InvalidFormat` so the caller knows to wait for more bytes.

---

## 6. Edge Cases & Error Handling

| Scenario | Expected Behavior | Handling Mechanism |
|---|---|---|
| Buffer contains incomplete Record Header (< 5 bytes) | Wait for more bytes | Return `error.IncompleteMessage` |
| Buffer contains partial ClientHello | Wait for more bytes | Check record length, return `error.IncompleteMessage` if `len < 5 + record_len` |
| First message is not Handshake (`!= 0x16`) | Fail early | Return `error.NotHandshake` |
| Handshake is not ClientHello (`!= 0x01`) | Fail early | Return `error.NotClientHello` |
| Invalid length parsing goes out of bounds | Fail safely | Return `error.InvalidFormat` |
| No SNI extension present | Return gracefully | Return `error.ExtensionNotFound`, proxy should fallback to CONNECT host |

---

## 7. Verification & Test Plan

Create a test block at the bottom of `src/tls/sni.zig`:

```zig
test "Extract SNI from valid ClientHello" {
    // A minimal synthetic ClientHello with SNI "example.com"
    const client_hello = &[_]u8{
        0x16, 0x03, 0x01, 0x00, 0x3d, // Record header
        0x01, 0x00, 0x00, 0x39,       // Handshake header
        0x03, 0x03,                   // Version
        0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, // Random
        0x00,                         // Session ID len
        0x00, 0x02, 0x13, 0x01,       // Cipher Suites (length 2, 1 suite)
        0x01, 0x00,                   // Compression (length 1, 1 method)
        0x00, 0x10,                   // Extensions length (16 bytes)
        0x00, 0x00, 0x00, 0x0c,       // Extension: SNI (type 0, length 12)
        0x00, 0x0a, 0x00, 0x00, 0x07, // SNI List len 10, Type 0, Name len 7
        'e', 'x', 'a', 'm', 'p', 'l', 'e', // "example"
    };
    
    const host = try extractSni(client_hello);
    try std.testing.expectEqualStrings("example", host);
}

test "Incomplete ClientHello" {
    const partial = &[_]u8{ 0x16, 0x03, 0x01, 0x00, 0x3d, 0x01 };
    try std.testing.expectError(error.IncompleteMessage, extractSni(partial));
}
```

---

## 8. Acceptance Criteria Checklist

- [x] `src/tls/sni.zig` is created and exports `extractSni`.
- [x] Parses standard TLS 1.2 and 1.3 `ClientHello` messages to find the SNI extension.
- [x] Strictly zero-copy; takes `[]const u8` and returns `[]const u8`.
- [x] Safe against out-of-bounds reads (panics are impossible with malformed data).
- [x] Returns explicit errors for non-handshake, non-client-hello, and missing SNI.
- [x] Passes the synthetic unit test using `zig build test`.
