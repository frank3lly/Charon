# Sub-Spec 309: Bounded Display-Only Body Decompression

**Spec ID:** `309_decompression`  
**Parent:** [300_fuzzer_polish.md](300_fuzzer_polish.md)  
**Depends on:** Stage-200 captured responses and worker notifications  
**Target Zig:** `0.14.0`

## 1. Objective

Decode gzip, zlib/raw deflate, and Brotli response bodies for display without changing
wire bytes, blocking the coordination thread, or permitting decompression bombs.

## 2. Required files and pinned dependency

Create `src/decompress/{mod,encoding,decoder,service,cache,tests}.zig`. Vendor only
decoder/common C sources and the license from official `google/brotli` tag `v1.2.0`,
commit `028fb5a23661f123017c060daa546b55cf4bde29`, under `vendor/brotli/`.
Compile `brotlicommon` and `brotlidec` statically through `build.zig`; do not link a
system library, build the encoder, run a subprocess, or download during build. Record
tag/commit in `vendor/brotli/README.charon`.

Use Zig 0.14 standard-library gzip/zlib/deflate streaming APIs behind `decoder.zig`;
no concrete library type may escape that module.

## 3. Types and errors

```zig
pub const ContentCoding = enum { identity, gzip, deflate, br };
pub const DecodeKey = struct {
    exchange_id: ExchangeId,
    body_digest: [32]u8,
    coding_digest: [32]u8,
};
pub const DecodedBody = struct {
    allocator: std.mem.Allocator,
    bytes: []u8,
    codings_removed: []ContentCoding,
    pub fn deinit(self: *DecodedBody) void;
};
pub const DecodeError = error {
    InvalidContentEncoding, UnsupportedContentEncoding, TooManyEncodings,
    CorruptStream, TrailingData, OutputLimitExceeded, ExpansionRatioExceeded,
    Cancelled, StaleRequest, QueueFull,
} || std.mem.Allocator.Error;
```

DecodedBody owns both slices. It aliases no SessionStore, Repeater, Fuzzer worker, or
decoder scratch memory.

## 4. Content-Encoding grammar

Combine multiple field values in captured order with commas, split on commas, trim
OWS, validate RFC token bytes, and ASCII-lowercase. Reject empty token, quotes,
parameters, or invalid bytes. Accept `identity`, `gzip`, `x-gzip`, `deflate`, `br`;
normalize x-gzip to gzip. Any other token is UnsupportedContentEncoding. Maximum is
four tokens including identity. Decode non-identity tokens in reverse order. Example:
`deflate, gzip` decodes gzip then deflate. Absent header creates no job.

## 5. Bounds and configuration

```toml
[display.decompression]
enabled = true
max_input_bytes = 10485760
max_output_bytes = 20971520
max_expansion_ratio = 100
cache_bytes = 67108864
```

Validate input `4096..16777216`; output `4096..67108864` and not below input;
ratio `1..1000`; cache `0..268435456`. At every decoder stage require:

```text
total_output <= max_output_bytes
total_output <= max(4096, compressed_input_length * max_expansion_ratio)
```

Use checked u128 multiplication. First violation returns OutputLimitExceeded or
ExpansionRatioExceeded respectively, destroys partial output, and caches nothing.

## 6. Decode procedure

Decode lazily only when a compressed response becomes visible and no cache entry
exists. Require a complete, non-truncated body within input limit; otherwise display
wire bytes and `Cannot decode a truncated response`.

For each reverse-order stage:

1. initialize streaming decoder on immutable stage input;
2. produce 32 KiB chunks into a bounded owned builder;
3. after each chunk check cancel and both limits;
4. require end-of-stream;
5. require all input consumed, except concatenate valid gzip members until EOF;
6. publish stage output only after success, then free the prior owned intermediate.

Gzip validates header, CRC, and size trailer. Brotli calls
`BrotliDecoderDecompressStream`: NEEDS_MORE_OUTPUT supplies another bounded chunk,
NEEDS_MORE_INPUT at physical EOF is CorruptStream, ERROR is CorruptStream, and only
SUCCESS completes. For deflate, try zlib-wrapped first. Only invalid zlib header before
any output permits one raw RFC-1951 retry from byte zero; never retry after output,
checksum error, limit error, or cancellation.

## 7. DecompressionService synchronization

Own exactly one joinable decoder thread, one mutex-protected FIFO request queue of 8,
one condition, one 8-slot SPSC completion ring, and one nonblocking wake pipe to the
coordination thread.

```zig
pub const DecodeRequest = struct {
    key: DecodeKey,
    generation: u64,
    body: []u8,
    codings: []ContentCoding,
    limits: DecodeLimits,
};
```

Request owns deep-copied body/codings. Queue full returns QueueFull. Worker is sole
request consumer/completion producer; coordination is sole completion consumer. Ring
uses Spec-303 acquire/release SPSC rules. Queue lock is held only for push/pop, never
during decode. Cancel marks generation stale; worker checks each 32 KiB. Stale result
is deinitialized without UI/cache mutation.

Shutdown sets stop under mutex, broadcasts, joins worker, drains/destroys both queues,
then closes pipe. No detached thread and no pointer publication through atomics.

## 8. Cache

Coordination thread owns an LRU keyed by DecodeKey. Cost is body bytes plus coding/key
storage. Insert evicts least-recently-used until within `cache_bytes`; zero disables.
An entry larger than capacity is delivered once but not cached. Session eviction
removes its entries. Capacity reload evicts only after all fallible candidate-config
work succeeds.

## 9. Display and wire invariants

- Proxy forwards/stores original compressed bytes unchanged.
- Fuzzer baseline/diff hashes wire body, not decoded display.
- Pane header reads `Decoded CODINGS · DISPLAY ONLY` when decoded.
- `/raw` toggles wire/decoded; default decoded after success.
- `/yank` yanks current display and reports `decoded` or `wire`.
- Stage-200 export remains wire representation.
- Failure displays safe escaped/hex wire bytes and the exact DecodeError.

## 10. Tests and acceptance criteria

Use known-answer vectors for gzip, zlib, raw deflate, Brotli, nested coding, and
concatenated gzip. Cover parsing/order/identity/unknown/five tokens, CRC/checksum/
trailing/truncated failures, raw fallback boundary, each limit at N/N+1, cancellation,
queue/ring full, stale completion, LRU/zero/oversized entries, allocation failures,
and shutdown with queued/active work. Fuzz wrappers with arbitrary bounded bytes.

Integration tests prove byte-identical forwarding/export, decoded display, raw toggle,
and responsive UI ticks. This spec is complete when all algorithms decode off-thread
within both limits, wire bytes never change, and `zig build test` passes.
