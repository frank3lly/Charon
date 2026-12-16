# Sub-Spec 101: Root CA Generation

**Spec ID:** `101_root_ca`  
**Parent Phase:** [100_mitm_core_tui](100_mitm_core_tui.md)  
**Deliverable ID:** `100-01`  
**Target Zig Version:** `0.14.0`  
**Target Files:**
- `src/crypto/ca.zig`
- `src/crypto/der.zig`
- `src/crypto/mod.zig`

---

## 1. Overview & Goal

The Root Certificate Authority (CA) is the trust anchor for Charon's MITM capabilities. On the very first run, Charon must automatically generate an ECDSA P-256 private key and a self-signed X.509v3 Root CA certificate. These will be persisted in `~/.config/charon/ca/` with strict `0600` file permissions to ensure security. Charon then prints the SHA-256 fingerprint of the certificate and provides OS-specific instructions for the user to install the CA into their local trust store.

```
┌──────────────────┐      First Run       ┌────────────────────────────────┐
│ Charon Startup   ├─────────────────────▶│ Generate ECDSA P-256 Key Pair  │
└────────┬─────────┘                      └──────────────┬─────────────────┘
         │                                               ▼
         │                                ┌────────────────────────────────┐
         │                                │ Build X.509v3 DER Certificate  │
         │                                │ (Self-signed, BasicConstraints)│
         │                                └──────────────┬─────────────────┘
         ▼                                               ▼
┌──────────────────┐                      ┌────────────────────────────────┐
│ Load Existing CA │◀─────────────────────┤ Write ~/.config/charon/ca/     │
│ (cert.pem, key)  │                      │ (chmod 0600)                   │
└────────┬─────────┘                      └──────────────┬─────────────────┘
         │                                               ▼
         ▼                                ┌────────────────────────────────┐
┌──────────────────┐                      │ Print SHA-256 Fingerprint &    │
│ CA Ready for Use │                      │ OS Install Instructions        │
└──────────────────┘                      └────────────────────────────────┘
```

---

## 2. Technical Constraints & Zig 0.14.0 API Specifics

1. **Cryptography:**
   - Key generation: `std.crypto.sign.ecdsa.EcdsaP256Sha256.KeyPair.create(null)`.
   - Fingerprint: `std.crypto.hash.sha2.Sha256`.
2. **X.509 Requirements:**
   - Format: X.509v3, ASN.1 DER encoded.
   - Fields: 
     - Subject CN: `Charon Root CA`
     - Validity: 10 years (from current time).
     - Basic Constraints: `CA:TRUE` (critical).
     - Key Usage: `keyCertSign`, `cRLSign` (critical).
3. **File I/O & Permissions:**
   - Directory creation: `std.fs.cwd().makeOpenPath` (or `std.fs.getAppDataDir`).
   - Permissions: Use `std.posix.fchmod` on the file descriptor or `std.fs.File.chmod` (ensure `0o600`).
4. **Encoding:**
   - The CA certificate must be saved in PEM format (`cert.pem`).
   - The private key must be saved in DER or PEM format (`charon-key.pem` or `charon.key`).

---

## 3. Data Structures & Types

### 3.1 `DerBuilder` (`src/crypto/der.zig`)

```zig
const std = @import("std");

pub const DerBuilder = struct {
    allocator: std.mem.Allocator,
    buffer: std.ArrayList(u8),

    pub fn init(allocator: std.mem.Allocator) DerBuilder {
        return .{
            .allocator = allocator,
            .buffer = std.ArrayList(u8).init(allocator),
        };
    }

    pub fn deinit(self: *DerBuilder) void {
        self.buffer.deinit();
    }

    /// Appends a raw byte array.
    pub fn append(self: *DerBuilder, bytes: []const u8) !void {
        try self.buffer.appendSlice(bytes);
    }

    /// Encodes an ASN.1 length field.
    pub fn encodeLength(self: *DerBuilder, len: usize) !void {
        if (len < 128) {
            try self.buffer.append(@intCast(len));
        } else {
            var temp: [8]u8 = undefined;
            var i: usize = 0;
            var l = len;
            while (l > 0) {
                temp[i] = @intCast(l & 0xFF);
                l >>= 8;
                i += 1;
            }
            try self.buffer.append(@as(u8, 0x80) | @as(u8, @intCast(i)));
            var j = i;
            while (j > 0) {
                j -= 1;
                try self.buffer.append(temp[j]);
            }
        }
    }

    /// Wraps the current buffer in a SEQUENCE tag and length.
    pub fn intoSequence(self: *DerBuilder) !DerBuilder {
        var parent = DerBuilder.init(self.allocator);
        errdefer parent.deinit();
        try parent.buffer.append(0x30); // SEQUENCE tag
        try parent.encodeLength(self.buffer.items.len);
        try parent.append(self.buffer.items);
        return parent;
    }
};
```

### 3.2 CA Configuration (`src/crypto/ca.zig`)

```zig
const std = @import("std");
const ecdsa = std.crypto.sign.ecdsa.EcdsaP256Sha256;

pub const RootCa = struct {
    key_pair: ecdsa.KeyPair,
    cert_pem: []const u8,

    pub fn init(allocator: std.mem.Allocator) !RootCa {
        // Implementation will check disk, or create and write.
        unreachable;
    }

    pub fn deinit(self: *RootCa, allocator: std.mem.Allocator) void {
        allocator.free(self.cert_pem);
    }
};
```

---

## 4. Core Implementation Logic

1. **Check for Existing CA:**
   - Attempt to open `~/.config/charon/ca/cert.pem` and `~/.config/charon/ca/charon.key`.
   - If both exist, read them, parse the key, and return the populated `RootCa`.
2. **Generate New Key Pair:**
   - `const kp = try ecdsa.KeyPair.create(null);`
3. **Build the TBSCertificate (To Be Signed):**
   - Instantiate `DerBuilder`.
   - Construct ASN.1 structures for Version (v3), Serial Number, Signature Algorithm (`ecdsa-with-SHA256`), Issuer (CN=Charon Root CA), Validity (current time to +10 years), Subject (CN=Charon Root CA), Subject Public Key Info (P-256).
   - Construct Extensions: Basic Constraints (CA:TRUE), Key Usage (keyCertSign, cRLSign).
   - Serialize TBSCertificate into bytes.
4. **Sign the TBSCertificate:**
   - Hash the TBSCertificate bytes using `std.crypto.hash.sha2.Sha256`.
   - Sign the hash with the private key `kp.sign(...)`.
5. **Construct the Final Certificate:**
   - Combine TBSCertificate, Signature Algorithm, and the Signature (BIT STRING) into a top-level SEQUENCE.
6. **Save to Disk:**
   - Create directory `~/.config/charon/ca/` with `makeOpenPath`.
   - Create files `cert.pem` (Base64 encoded DER with `-----BEGIN CERTIFICATE-----` wrappers) and `charon.key` (Base64 encoded DER with `-----BEGIN PRIVATE KEY-----`).
   - Use `std.fs.File.chmod` to set permissions to `0o600`.
7. **Print Instructions:**
   - Compute SHA-256 fingerprint of the DER cert and print it as hex.
   - Print installation instructions for Linux, macOS, and Firefox.

---

## 5. Secondary Components / Invariants

**Install Instructions:**
Should be printed to stdout ONLY when a new CA is generated.
- **macOS:** `sudo security add-trusted-cert -d -r trustRoot -k /Library/Keychains/System.keychain ~/.config/charon/ca/cert.pem`
- **Linux:** `sudo cp ~/.config/charon/ca/cert.pem /usr/local/share/ca-certificates/charon.crt && sudo update-ca-certificates`
- **Firefox:** Open `about:preferences#privacy`, scroll to Certificates, click "View Certificates", Import `cert.pem`, and check "Trust this CA to identify websites."

---

## 6. Edge Cases & Error Handling

| Scenario | Expected Behavior | Handling Mechanism |
|---|---|---|
| CA directory creation fails (e.g., read-only filesystem) | App fatal error. | Return error from `RootCa.init`, print friendly error. |
| Files exist but permissions are too open | Warn user, attempt to `chmod 0600`. | Use `stat` to check, `chmod` to fix. |
| Corrupt key/cert on disk | App fatal error. | Suggest user deletes `~/.config/charon/ca/` and restarts. |

---

## 7. Verification & Test Plan

Create `src/crypto/ca_test.zig`:

```zig
const std = @import("std");
const ca = @import("ca.zig");
const der = @import("der.zig");

test "der builder length encoding" {
    var builder = der.DerBuilder.init(std.testing.allocator);
    defer builder.deinit();

    try builder.encodeLength(5);
    try std.testing.expectEqualSlices(u8, &[_]u8{5}, builder.buffer.items);

    builder.buffer.clearRetainingCapacity();
    try builder.encodeLength(255);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0x81, 0xFF }, builder.buffer.items);
}

test "ca generation writes to disk and produces valid pem" {
    // Note: use a temporary test directory rather than actual ~/.config
    // Initialize RootCa, check if files are created, check permissions, parse PEM header.
}
```

---

## 8. Acceptance Criteria Checklist

- [x] `DerBuilder` correctly encodes ASN.1 tags and lengths (short and long form).
- [x] Root CA generates an ECDSA P-256 key pair.
- [x] Self-signed X.509v3 certificate is built with CA:TRUE basic constraint.
- [x] CA files are saved to `~/.config/charon/ca/` with `0600` permissions.
- [x] On subsequent runs, the existing CA is loaded.
- [x] Fingerprint and OS-specific install instructions are printed on first run.
- [x] Code compiles and tests pass via `zig build test`.
