# Sub-Spec 305: Result Ledger, Diffing, Sorting, and Virtualized Table

**Spec ID:** `305_results_table`  
**Parent:** [300_fuzzer_polish.md](300_fuzzer_polish.md)  
**Depends on:** `303_attack_engine`  
**Target Zig:** `0.14.0`

## 1. Objective

Persist up to ten million Fuzzer outcomes with bounded resident memory, accept
lock-free worker handoff, compute stable baseline differences, sort deterministically
off the UI thread, and render only visible rows.

## 2. Required files

Create:

- `src/fuzzer/result.zig`
- `src/fuzzer/result_spool.zig`
- `src/fuzzer/result_service.zig`
- `src/fuzzer/result_sort.zig`
- `src/tui/widgets/fuzzer_results.zig`
- `src/fuzzer/result_test.zig`

## 3. Result envelope

```zig
pub const ResultError = error {
    ResultSpoolCorrupt,
    ResultSpoolFull,
    DuplicateOrdinal,
    WrongAttack,
    InvalidRecord,
    InvalidPage,
    StaleGeneration,
    SortCancelled,
    SortFailed,
    ChannelFull,
} || std.fs.File.OpenError || std.fs.File.ReadError ||
    std.fs.File.WriteError || std.mem.Allocator.Error;
```

Workers publish the `fuzz` branch containing this owning value through the Spec-303
SPSC rings:

```zig
pub const ResultEnvelope = struct {
    attack_id: AttackId,
    ordinal: u64,
    position_index: ?u8,
    payload_index: u64,
    payload_length: u32,
    payload_preview: [128]u8,
    payload_preview_length: u8,
    payload_digest: [32]u8,
    status: ?u16,
    response_body_length: ?u64,
    response_digest: ?[32]u8,
    duration_ns: u64,
    response_truncated: bool,
    outcome: ResultOutcome,
};

pub const ResultOutcome = union(enum) {
    http,
    payload_error: WorkerErrorCode,
    request_error: WorkerErrorCode,
    transport_error: WorkerErrorCode,
};
```

Payload preview is the first `min(payload.len,128)` raw bytes, zero-filling the
remainder. Digests are BLAKE3 over full bytes. Status/body/digest are present together
only for `http`. `duration_ns` measures from rate permit to terminal outcome and is
present for every started job. WorkerErrorCode is the closed numeric enum from Spec
303; do not store
allocator-owned diagnostic strings in the hot result path.

## 4. Fixed disk record

Use one fixed-size, little-endian 256-byte record. Do not write native Zig structs
directly because padding and endianness are not stable.

```text
offset size field
0      8    attack_id
8      8    ordinal
16     8    payload_index
24     8    response_body_length; max u64 means null
32     8    duration_ns
40     4    payload_length
44     2    status; max u16 means null
46     1    position_index; 255 means null
47     1    payload_preview_length
48     1    outcome_tag: 0 HTTP, 1 payload, 2 request, 3 transport
49     1    response_truncated: 0 or 1
50     2    error_code; 0 for HTTP
52     1    diff_kind enum value
53     3    reserved zero
56     32   payload_digest
88     32   response_digest; all zero when null
120    128  payload_preview
248    8    CRC64-ECMA of bytes 0..247
```

CRC64 is CRC-64/ECMA-182 with polynomial `0x42F0E1EBA9EA3693`, initial value 0,
no reflection, and xor-out 0. Reject any invalid sentinel combination, DiffKind value,
reserved byte, or CRC mismatch as `error.ResultSpoolCorrupt`.
The payload preview is data and may be invalid UTF-8.

## 5. Spool format and ownership

Create a `0600` temporary regular file under the resolved runtime directory:

```text
charon-fuzzer-<pid>-<attack-id>.results.tmp
```

Reject symlinks and exclusive-create collisions. The first 4096 bytes are a
little-endian header containing magic `CHARONR1`, header size 4096, record size 256,
AttackId, planned count, baseline metadata/digest, and zero reserved bytes. Records
begin at offset 4096 in completion order.

Only ResultService writes the file. For each envelope it:

1. validate AttackId and ordinal range;
2. reject an ordinal already committed using the ordinal bitmap below;
3. derive DiffKind;
4. encode one record and CRC into a stack buffer;
5. append with checked partial writes;
6. set the ordinal bit;
7. release-store committed count;
8. deinitialize/move-clear the envelope.

The duplicate bitmap contains one bit per planned ordinal, rounded up to bytes; for
10,000,000 jobs it consumes 1.25 MB. It is preallocated before workers spawn and owned
only by ResultService, so it requires no lock.

Sync the spool every 4096 records and at terminal completion. On write/sync failure,
set runtime failed and cancel workers; never claim the unwritten record committed.
Spools are ephemeral and deleted after all reader/sorter handles close when the draft
is cleared or Charon exits. Stage 300 does not add result persistence/import.

## 6. Difference classification

Compare successful HTTP results with the successful baseline in this priority order:

```zig
pub const DiffKind = enum(u8) {
    transport_error,
    status_changed,
    length_outlier,
    body_changed,
    identical,
};
```

- non-HTTP outcome → transport_error;
- status differs → status_changed;
- absolute body-length delta is at least
  `max(16, ceil(baseline_length * 5 / 100))` → length_outlier;
- BLAKE3 body digest differs → body_changed;
- otherwise identical.

Use checked u128 for percentage arithmetic. A zero-length baseline threshold is 16.
Hash the full framed body even when retained display bytes are truncated, so
truncation does not weaken comparison.

Table symbols are `!`, `S`, `L`, `H`, and `=` respectively. Color is supplementary:
each symbol remains visible in monochrome.

## 7. ResultService thread and message rings

The result-writer thread from Spec 303 is the ResultService. Besides worker rings, it
owns two bounded SPSC channels with the UI coordination thread:

```zig
pub const ResultRequest = union(enum) {
    page: PageRequest,
    sort: SortRequest,
    cancel_sort,
    shutdown,
};

pub const ResultReply = union(enum) {
    page: OwnedPage,
    sort_progress: SortProgress,
    sort_ready: SortGeneration,
    err: ResultDiagnostic,
};
```

The coordination-thread view model is:

```zig
pub const SortKey = enum { number, payload, position, status, length, time, diff };
pub const SortDirection = enum { ascending, descending };
pub const ResultViewState = struct {
    attack_id: ?AttackId,
    view_generation: u64,
    sort_key: SortKey,
    sort_direction: SortDirection,
    selected_view_row: u64,
    top_view_row: u64,
    committed_snapshot: u64,
    current_page: ?OwnedPage,
    prefetch_page: ?OwnedPage,
    request_pending: bool,
    sort_pending: bool,

    pub fn deinit(self: *ResultViewState) void;
};
```

Defaults are number/ascending, both row indices zero, null pages, and false pending
flags. Deinit destroys both pages exactly once.

Each channel has 16 slots and the same acquire/release SPSC algorithm as Spec 303.
UI request push is nonblocking: if full, replace an older pending page request for the
same AttackId; never replace shutdown or sort. Replies are owning and deinitialized by
the UI after application or staleness rejection.

ResultService priority per wake is:

1. drain up to 4096 worker envelopes;
2. process shutdown/cancel-sort;
3. process one page request;
4. advance sorting for at most 10 ms;
5. publish progress/replies;
6. repeat immediately if budgets were reached.

The UI never opens, reads, writes, seeks, mmaps, syncs, or sorts the spool.

## 8. Virtual page model

```zig
pub const PageRequest = struct {
    attack_id: AttackId,
    view_generation: u64,
    first_row: u64,
    row_count: u16,
};

pub const OwnedPage = struct {
    attack_id: AttackId,
    view_generation: u64,
    first_row: u64,
    rows: []DisplayResult,
};
```

`row_count` range is `1..512`. FuzzerModel retains at most two pages: current and one
prefetch page, for a maximum 1024 DisplayResult values. Each DisplayResult is decoded
metadata plus escaped payload preview capped at 256 display cells.

Table selection identity is result ordinal, not completion row. Scroll state stores
selected view row and top view row as u64. On viewport change:

- if visible range is cached, render immediately;
- otherwise keep old rows dimmed, display `Loading results…`, and enqueue a page;
- discard a reply whose AttackId or view_generation is stale;
- prefetch the immediately following page after current-page success.

`j/k` move one row, `g/G` first/last, PageUp/PageDown move
`max(1, visible_rows-1)`. Clamp using acquire-loaded committed/view count. No operation
casts total row count to usize without a checked bounds proof.

## 9. Escaped rendering

Columns in fixed order:

```text
# | Payload | Pos | Status | Length | Time | Δ
```

- `#`: ordinal+1.
- Payload: preview; printable UTF-8 as-is, `\n`, `\r`, `\t`, `\\`, and `\xHH` for
  invalid/control bytes. Append `… (+N B)` when payload exceeds 128 bytes.
- Pos: Sniper position index+1, or `all` for Battering Ram.
- Status: three digits or `ERR`.
- Length: observed body bytes or `—`.
- Time: `<1 ms`, integer ms below 1000, seconds with two decimals otherwise.
- Δ: symbol from Section 6.

Column minimum widths are `8,12,4,6,8,8,1`. Payload receives all spare width. When
width is insufficient, hide Pos, then Time, then Length; never hide #, Payload,
Status, or Δ. Truncate by display-cell width, never through a UTF-8 sequence or escape.

## 10. Sorting

Sort keys are number, payload, position, status, length, time, and diff. `s` opens a
key chooser; repeating the selected key toggles ascending/descending. Default view is
completion order ascending and requires no index.

Sorting snapshots `committed_count` as `N` and assigns a checked nonzero
view_generation. Results committed after N appear after the sorted prefix in
completion order; header shows `sorted N + live M`. On terminal attack completion,
automatically rebuild the active sort to include all rows.

For N <= 250,000, allocate an in-memory array of `{sort_key, file_record_index}` and
stable-sort with ordinal ascending as final tie-breaker. For larger N, perform external
merge sort:

1. memory budget exactly 32 MiB;
2. read the largest whole-record chunk whose key/index array fits the budget;
3. stable-sort and write a `0600` sorted run of little-endian u64 record indices;
4. merge runs with a min-heap containing one entry per run;
5. write final index file and sync;
6. delete runs;
7. atomically replace the active in-process index handle only after full success.

Sort compares raw payload preview bytes then payload digest/length, null values after
non-null in ascending order, DiffKind enum order shown in Section 6, and ordinal as
final tie-breaker. Descending reverses primary comparison but still uses ordinal
ascending for ties. Cancel checks occur every 4096 records and delete all candidate
files without changing active view.

## 11. Table concurrency invariants

- `committed` release store happens after full record write and bitmap set.
- UI acquire-loads counters but obtains record data only through ResultService replies.
- ResultService is sole spool/index/bitmap owner.
- Sort never reads beyond its snapshotted N.
- Clearing results first cancels attack/sort, joins workers, closes page channels,
  deinitializes UI pages, closes spool/index files, then unlinks files.
- No result row references payload-source, worker arena, or ring slot storage.

## 12. Tests and acceptance criteria

Tests must cover byte-exact encoding/decoding/CRC, every invalid sentinel, duplicate
ordinal, partial write/sync failure, 0600 creation, spool cleanup, all DiffKind
boundaries, 10,000,000-bit bitmap, concurrent ring drain, request/reply saturation,
stale page replies, two-page memory cap, u64 scrolling, compact columns, escape width,
all sort keys/directions/nulls/ties, live suffix behavior, external multi-run merge,
sort cancellation/failure cleanup, and final rebuild.

`zig build test-scale -Doptimize=ReleaseSafe` must generate exactly 2,000,000 synthetic
fixed records, scroll to first, middle, and last pages, and sort by status while
asserting bounded model heap usage. The ordinary Debug `zig build test` excludes this
single scale target; ReleaseSafe CI must invoke it explicitly.

This spec is complete when millions of outcomes do not become millions of heap
objects, the UI performs no result-file I/O, sorting is deterministic, no committed
result is lost, and `zig build test` passes.
