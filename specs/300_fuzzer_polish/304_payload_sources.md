# Sub-Spec 304: Bounded Payload Sources and Iterators

**Spec ID:** `304_payload_sources`  
**Parent:** [300_fuzzer_polish.md](300_fuzzer_polish.md)  
**Depends on:** `301_fuzzer_workspace`  
**Blocks:** `303_attack_engine`  
**Target Zig:** `0.14.0`

## 1. Objective

Provide deterministic, immutable payload sources for wordlist files, signed numeric
ranges, and character-set enumeration. Large wordlists must be indexed and read with
bounded resident memory; the implementation must never load the whole file.

## 2. Required files

Create:

- `src/fuzzer/payload/mod.zig`
- `src/fuzzer/payload/source.zig`
- `src/fuzzer/payload/wordlist.zig`
- `src/fuzzer/payload/numeric.zig`
- `src/fuzzer/payload/charset.zig`
- `src/fuzzer/payload/tests.zig`

## 3. Public interface and ownership

```zig
pub const PayloadError = error {
    EmptySource,
    InvalidUtf8,
    ContainsNul,
    PayloadTooLong,
    TooManyPayloads,
    FileTooLarge,
    FileChanged,
    InvalidRange,
    RangeOverflow,
    EmptyCharset,
    DuplicateCharacter,
    InvalidLength,
    UnsupportedFileType,
    IndexCorrupt,
} || std.fs.File.OpenError || std.fs.File.ReadError || std.mem.Allocator.Error;

pub const PayloadLease = struct {
    bytes: []const u8,
    // Exactly one source-specific scratch object owns bytes.
};

pub const WordlistConfig = struct {
    path: []u8,
    indexed: ?WordlistSource,
};
pub const PayloadConfig = union(PayloadKind) {
    wordlist: WordlistConfig,
    numeric_range: NumericSource,
    charset: CharsetSource,

    pub fn deinit(self: *PayloadConfig) void;
};

pub const PayloadSource = union(enum) {
    wordlist: WordlistSource,
    numeric: NumericSource,
    charset: CharsetSource,

    pub fn count(self: *const PayloadSource) u64;
    pub fn readAt(self: *const PayloadSource, index: u64, scratch: *PayloadScratch) PayloadError!PayloadLease;
    pub fn cloneFrozen(self: *const PayloadSource, allocator: std.mem.Allocator) PayloadError!PayloadSource;
    pub fn deinit(self: *PayloadSource) void;
};
```

`PayloadLease.bytes` is valid until the same `PayloadScratch` is used again or
deinitialized. It must never be retained in a request job or result; consumers copy
or substitute it before the next read. One worker owns one scratch object, so
`readAt` requires no shared allocator.

Every source is immutable after `cloneFrozen`. The attack owns the frozen clone until
all producer, worker, and result-writer threads are joined.

FuzzerModel owns PayloadConfig. WordlistConfig owns path and optional prepared source;
the other union branches own their slices. Changing union branch deinitializes the old
branch only after the replacement branch is fully constructed.

## 4. Common bounds

```zig
pub const max_payload_bytes: usize = 64 * 1024;
pub const max_payload_count: u64 = 10_000_000;
pub const max_wordlist_file_bytes: u64 = 16 * 1024 * 1024 * 1024;
pub const wordlist_scan_buffer_bytes: usize = 64 * 1024;
```

Payloads may be empty only when the source explicitly produces an empty wordlist
line. NUL is rejected by all sources. Other arbitrary bytes, including invalid UTF-8,
are allowed for wordlists; numeric and charset output are valid UTF-8. UI rendering
escapes invalid/control bytes under Spec 305.

## 5. Wordlist source

### 5.1 Accepted file

The path must name a regular file, not a directory, device, FIFO, or final symlink.
Open read-only with close-on-exec and record this identity from the open descriptor:

```zig
pub const FileIdentity = struct {
    device: u64,
    inode: u64,
    size: u64,
    mtime_ns: i128,
};
```

Reject size above 16 GiB. Keep the descriptor open for the attack. Before baseline
and before every 4096th payload read, `fstat` it; any identity change fails the attack
with `Wordlist changed during attack`. Reading is positional (`pread`) so workers do
not share a mutable file offset.

### 5.2 Streaming index build

Preparation scans sequentially with exactly one 64 KiB buffer and writes a temporary
index file next to Charon's runtime directory, not next to the wordlist. Index entries
are little-endian:

```zig
pub const WordlistIndexEntry = extern struct {
    start: u64,
    length: u32,
    flags: u32,
};
```

`flags & 1` means the physical line ended in CRLF; CR is excluded from length. LF is
always excluded. A final nonempty line without LF is included. Empty physical lines
produce empty payloads. A zero-byte file has zero payloads and is rejected.

Scan rules:

- LF (`0A`) terminates a line.
- If the immediately preceding byte is CR (`0D`), exclude that CR.
- A bare CR elsewhere remains payload data.
- Reject a decoded line longer than 64 KiB before writing its entry.
- Reject any line containing NUL and report one-based line number.
- Reject entry 10,000,001 before writing it.
- Use checked offsets and detect short reads.

The index file begins with a fixed header containing magic `CHARONWI`, version `1`,
the recorded FileIdentity, count, and BLAKE3 digest of all physical wordlist bytes.
Write entries to a temporary file, sync, finalize header, sync again, then publish to
the frozen source. A cancelled or failed build closes and deletes the index.

Resident memory during indexing is bounded by scan buffer, one index entry, hash
state, and path strings. Do not accumulate offsets in an ArrayList.

### 5.3 Random access

`readAt(i)` rejects `i >= count`. It `pread`s index entry `i`, validates its range
against recorded file size and the 64 KiB limit, then `pread`s exactly `length` bytes
into worker scratch. Short read is `error.FileChanged`. Empty entries return an
empty slice. Index descriptor access is also positional and thread-safe.

The frozen clone duplicates both open descriptors with independent ownership and
copies identity/path metadata. Index file lifetime is reference-counted by one
attack-owned object; unlink it only after all duplicated descriptors close.

## 6. Numeric range

```zig
pub const NumericSource = struct {
    start: i64,
    end: i64,
    step: i64,
    count_value: u64,
};
```

The range is inclusive. Step must be nonzero. Positive step requires `start <= end`;
negative step requires `start >= end`. Count is:

```text
floor(abs(end - start) / abs(step)) + 1
```

Compute with widened signed `i128`; reject overflow or count above 10,000,000. Values
that do not land exactly on end stop at the last value before crossing. `readAt`
computes `start + index * step` in i128, verifies i64 range, and formats canonical
base-10 ASCII: no plus sign, no leading zero except `0`, ASCII `-` for negatives.

Examples: `1,5,2` yields `1,3,5`; `5,0,-2` yields `5,3,1`; `1,5,-1` is invalid.

## 7. Character-set enumeration

```zig
pub const CharsetSource = struct {
    symbols_utf8: []u8,
    offsets: []u32,
    min_length: u8,
    max_length: u8,
    count_value: u64,
};
```

The configured charset is a valid UTF-8 string containing 1–128 distinct Unicode
scalar values. Reject NUL, controls, surrogate values, and duplicate scalars.
Preserve input order. Length means scalar count, not bytes, and satisfies
`1 <= min_length <= max_length <= 12`.

Enumeration order is increasing length, then lexicographic by charset input order
with the rightmost position changing fastest. For charset `ab`, lengths 1–2, output is
`a,b,aa,ab,ba,bb`.

Count is `sum(base^length)` from min through max, computed with checked u128 and
rejected above 10,000,000. `readAt` locates the length by subtracting each block size,
then converts the within-block index to base-N digits. It writes symbols directly to
worker scratch; no intermediate string allocation is allowed.

## 8. Configuration and commands

Stage 300 adds:

```toml
[fuzzer]
payload_kind = "wordlist"
wordlist_path = ""
numeric_start = 0
numeric_end = 100
numeric_step = 1
charset = "abcdefghijklmnopqrstuvwxyz0123456789"
min_length = 1
max_length = 4
```

The Stage-200 TOML subset expands signed integers only for the three numeric keys.
All other integer keys remain unsigned. `:set` uses the same rule.

Commands:

- `/payloads wordlist <path>` builds a candidate index asynchronously and swaps it
  into the draft only on success.
- `/payloads range <start> <end> <step>` validates and installs NumericSource.
- `/payloads charset <symbols> <min> <max>` validates and installs CharsetSource.

While indexing, telemetry displays `WAIT Indexing wordlist: L lines`. Cancel closes
the file and deletes the temporary index. Configuration changes are forbidden during
an active attack as specified in Spec 301.

## 9. Thread-safety rules

- Frozen scalar metadata is read-only and shared.
- File descriptors are read concurrently only with positional reads.
- No source method mutates a shared file offset or shared scratch buffer.
- One worker owns one `PayloadScratch` allocation of 64 KiB plus maximum charset
  encoded bytes.
- Source teardown occurs only after producer and all workers are joined.
- Index-build progress uses atomics: scanned bytes/count stores are release; UI loads
  acquire. No pointer is published through an atomic integer.

## 10. Tests and acceptance criteria

Use temporary regular files and injected read/fstat failures. Cover LF, CRLF, bare CR,
empty lines, final unterminated line, binary bytes, NUL, 64 KiB boundary, oversized
line/file/count, symlink/device rejection, exact index header/entries, short reads,
identity mutation, concurrent `readAt`, cancellation cleanup, and descriptor/index
lifetime.

Test signed range boundaries including minInt/maxInt, direction mismatch, non-dividing
steps, overflow, count cap, and exact formatting. Test charset Unicode, duplicates,
controls, order, every length boundary, count overflow, and random-access equivalence
to a small reference generator.

This spec is complete when a multi-gigabyte sparse wordlist can be prepared with
bounded resident memory, every source provides deterministic indexed access to up to
10,000,000 values, and all tests pass under `zig build test`.
