# Sub-Spec 102: Certificate Forge & LRU Cache

**Spec ID:** `102_certificate_forge`  
**Parent Phase:** [100_mitm_core_tui](100_mitm_core_tui.md)  
**Deliverable ID:** `100-02`  
**Target Zig Version:** `0.14.0`  
**Target Files:**
- `src/crypto/forge.zig`
- `src/crypto/lru.zig`

---

## 1. Overview & Goal

To successfully intercept TLS traffic for a specific hostname (e.g., `example.com`), Charon must forge a leaf certificate on the fly. This forged certificate is signed by the Charon Root CA (built in Spec 101) and presented to the client during the TLS handshake. Because generating keys and signing certificates is computationally expensive, forged certificates must be cached in memory using a fast, thread-safe LRU (Least Recently Used) cache with a bounded capacity (e.g., 1024 entries).

```
┌──────────────┐         getOrCreate("example.com")
│ SNI Extractor├────────────────────────────────────┐
└──────────────┘                                    │
                                                    ▼
                                          ┌────────────────────┐
                                          │ Certificate Forge  │
                                          │ & LRU Cache        │
                                          └─────────┬──────────┘
                                                    │
                 ┌──────────────────────────────────┴──────────────────────────────────┐
                 ▼                                                                     ▼
      ┌────────────────────┐                                               ┌────────────────────┐
      │ Cache Hit?         │                                               │ Cache Miss?        │
      │ Return cached cert │                                               │ 1. Gen ECDSA key   │
      │ + key pair         │                                               │ 2. Build X.509 cert│
      └────────────────────┘                                               │    (SAN: example.com)│
                                                                           │ 3. Sign with Root CA│
                                                                           │ 4. Insert into LRU │
                                                                           └────────────────────┘
```

---

## 2. Technical Constraints & Zig 0.14.0 API Specifics

1. **Leaf Certificate Requirements:**
   - Key type: ECDSA P-256 (`std.crypto.sign.ecdsa.EcdsaP256Sha256`).
   - Subject CN: `<hostname>`.
   - SAN (Subject Alternative Name) Extension: `dns:<hostname>`. This is required by modern browsers.
   - Validity: 24 hours from current time.
   - Issuer: Copied exactly from the Charon Root CA subject.
2. **LRU Cache:**
   - Thread-safe: Must be protected by `std.Thread.RwLock` for concurrent access from proxy workers.
   - Capacity: Max 1024 entries.
   - Lookup: O(1) via `std.StringHashMap`.
   - Ordering: O(1) eviction and move-to-front via `std.DoublyLinkedList`.
   - The cache key is the allocated hostname string; the value is the forged certificate and private key.

---

## 3. Data Structures & Types

### 3.1 LRU Cache (`src/crypto/lru.zig`)

```zig
const std = @import("std");

pub fn LruCache(comptime K: type, comptime V: type) type {
    return struct {
        pub const Node = std.DoublyLinkedList(Entry).Node;
        pub const Entry = struct {
            key: K,
            value: V,
        };

        allocator: std.mem.Allocator,
        capacity: usize,
        map: std.StringHashMap(*Node),
        list: std.DoublyLinkedList(Entry),
        lock: std.Thread.RwLock,

        const Self = @This();

        pub fn init(allocator: std.mem.Allocator, capacity: usize) Self {
            return .{
                .allocator = allocator,
                .capacity = capacity,
                .map = std.StringHashMap(*Node).init(allocator),
                .list = .{},
                .lock = .{},
            };
        }

        pub fn deinit(self: *Self) void {
            var it = self.list.first;
            while (it) |node| {
                const next = node.next;
                self.allocator.destroy(node);
                it = next;
            }
            self.map.deinit();
        }

        pub fn get(self: *Self, key: K) ?V {
            self.lock.lockShared();
            defer self.lock.unlockShared();

            if (self.map.get(key)) |node| {
                // To move to front, we technically need an exclusive lock.
                // For a strict LRU, you might lock exclusive here, or do a lock upgrade.
                return node.data.value;
            }
            return null;
        }

        pub fn put(self: *Self, key: K, value: V) !void {
            self.lock.lock();
            defer self.lock.unlock();
            
            // Implementation detail: check if exists, move to front.
            // If at capacity, remove list.last, remove from map, insert new.
        }
    };
}
```

### 3.2 Certificate Forge (`src/crypto/forge.zig`)

```zig
const std = @import("std");
const ca = @import("ca.zig");
const lru = @import("lru.zig");
const ecdsa = std.crypto.sign.ecdsa.EcdsaP256Sha256;

pub const CertKeyPair = struct {
    key_pair: ecdsa.KeyPair,
    cert_der: []const u8,
};

pub const CertificateForge = struct {
    allocator: std.mem.Allocator,
    root_ca: *ca.RootCa,
    cache: lru.LruCache([]const u8, CertKeyPair),

    pub fn init(allocator: std.mem.Allocator, root_ca: *ca.RootCa) CertificateForge {
        return .{
            .allocator = allocator,
            .root_ca = root_ca,
            .cache = lru.LruCache([]const u8, CertKeyPair).init(allocator, 1024),
        };
    }

    pub fn deinit(self: *CertificateForge) void {
        // Free keys, certs, and cache entries
        self.cache.deinit();
    }

    pub fn getOrCreate(self: *CertificateForge, hostname: []const u8) !CertKeyPair {
        if (self.cache.get(hostname)) |cached| {
            // Note: need to upgrade to exclusive lock and move-to-front inside the LRU logic.
            return cached;
        }

        const new_pair = try self.forge(hostname);
        
        // Duplicate the hostname for the cache key since the input slice might be ephemeral
        const cache_key = try self.allocator.dupe(u8, hostname);
        try self.cache.put(cache_key, new_pair);
        
        return new_pair;
    }

    fn forge(self: *CertificateForge, hostname: []const u8) !CertKeyPair {
        // Implementation: generate key, build DER with DerBuilder, sign with root_ca
        unreachable;
    }
};
```

---

## 4. Core Implementation Logic

1. **`LruCache.put` Logic:**
   - Lock exclusive.
   - If `key` exists in `map`, update `value`, remove node from `list`, prepend node to `list`.
   - If not exists:
     - If `map.count() == capacity`: pop `list.last`, remove its key from `map`, free its key and node memory.
     - Allocate new `Node`. Set data. Prepend to `list`. Put into `map`.
2. **`CertificateForge.forge` Logic:**
   - Generate `kp = try ecdsa.KeyPair.create(null)`.
   - Use `DerBuilder` (from Spec 101) to construct the leaf TBSCertificate.
   - Set Subject CN to `hostname`.
   - Add SAN extension (OID `2.5.29.17`): must encode the DNS name (`hostname`) properly as an ASN.1 GeneralName (tag `[2]`).
   - Hash TBSCertificate and sign using `self.root_ca.key_pair.sign(...)`.
   - Assemble final certificate SEQUENCE.
3. **`getOrCreate` Coordination:**
   - Check cache (shared lock if possible, but move-to-front requires exclusive). A simple exclusive lock around the whole `get`/`put` is acceptable for the MVP if performance is adequate.
   - Return generated or cached `CertKeyPair`.

---

## 5. Secondary Components / Invariants

- **SAN Extension Encoding:** Modern browsers ignore the CN if SAN is missing. The SAN extension must be correctly constructed. It consists of a SEQUENCE of GeneralName. For a DNS name, the implicit tag is `[2]` followed by the ASCII hostname.
- **Memory Management:** The cache owns the hostname string (key) and the `cert_der` slice (value). On eviction or deinit, both must be freed.

---

## 6. Edge Cases & Error Handling

| Scenario | Expected Behavior | Handling Mechanism |
|---|---|---|
| Hostname exceeds max CN length (64 chars) | Store full name in SAN, truncate CN or omit CN entirely. | `forge` logic handles long hostnames gracefully by prioritizing SAN. |
| Cache reaches capacity | Evict oldest entry. | LRU guarantees eviction of tail node. |
| Concurrent requests for same hostname | Only one thread should ideally forge, others wait or both forge and last-writer wins. | Simplest MVP: Lock on cache check. If miss, generate (unlocked), then lock to insert. Last-writer-wins is fine. |

---

## 7. Verification & Test Plan

Create `src/crypto/forge_test.zig`:

```zig
const std = @import("std");
const lru = @import("lru.zig");
const forge = @import("forge.zig");

test "lru cache eviction" {
    var cache = lru.LruCache([]const u8, u32).init(std.testing.allocator, 2);
    defer cache.deinit();

    try cache.put("a", 1);
    try cache.put("b", 2);
    try cache.put("c", 3);

    try std.testing.expect(cache.get("a") == null);
    try std.testing.expect(cache.get("b").? == 2);
    try std.testing.expect(cache.get("c").? == 3);
}

test "forge certificate" {
    // 1. Initialize a dummy Root CA.
    // 2. Initialize CertificateForge.
    // 3. getOrCreate("example.com").
    // 4. Verify returned CertKeyPair has valid pointers and expected length.
}
```

---

## 8. Acceptance Criteria Checklist

- [x] LRU Cache implemented with `std.DoublyLinkedList` and `std.StringHashMap`.
- [x] LRU correctly evicts least recently used items when capacity is hit.
- [x] `CertificateForge` correctly generates ECDSA P-256 leaf certs.
- [x] Forged certs contain a valid SAN extension with the hostname.
- [x] Forged certs are signed by the Root CA.
- [x] `getOrCreate` successfully caches and retrieves certificates in O(1) time.
- [x] Thread safety is maintained using `std.Thread.RwLock`.
- [x] Passes `zig build test` without memory leaks.
