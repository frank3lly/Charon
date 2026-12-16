# Sub-Spec 303: Concurrent Attack Dispatcher

**Spec ID:** `303_attack_engine`  
**Parent:** [300_fuzzer_polish.md](300_fuzzer_polish.md)  
**Depends on:** `301_fuzzer_workspace`, `302_payload_positions`, `304_payload_sources`  
**Blocks:** `305_results_table`  
**Target Zig:** `0.14.0`

## 1. Objective

Execute deterministic Sniper and Battering Ram plans on a bounded worker-thread pool.
Each worker owns nonblocking network state and its own readiness poller. The design
must provide exact queue synchronization, rate limiting, pause/resume/cancel behavior,
lock-free result handoff, and a joinable teardown path.

## 2. Required files

Create:

- `src/fuzzer/plan.zig`
- `src/fuzzer/job_queue.zig`
- `src/fuzzer/rate_limiter.zig`
- `src/fuzzer/result_ring.zig`
- `src/fuzzer/worker.zig`
- `src/fuzzer/dispatcher.zig`
- `src/fuzzer/attack_runtime.zig`
- `src/fuzzer/attack_test.zig`

Refactor the Stage-200 Repeater transport into a reusable operation that accepts an
EventLoop, immutable prepared bytes, address list, response bound, and deadline. It
must contain no main-thread or widget pointer.

## 3. Bounds and error set

```zig
pub const default_workers: u8 = 10;
pub const max_workers: u8 = 64;
pub const max_planned_requests: u64 = 10_000_000;
pub const max_job_queue: usize = 4096;
pub const result_ring_capacity: usize = 1024; // power of two
pub const max_response_wire_bytes: usize = 64 * 1024 * 1024;

pub const AttackError = error {
    InvalidState,
    NoPositions,
    EmptyPayloadSource,
    TooManyRequests,
    CountOverflow,
    WorkerSpawnFailed,
    QueueClosed,
    RateOverflow,
    BaselineFailed,
    DuplicateCompletion,
    ResultBackpressureTimeout,
    Cancelled,
    InternalInvariant,
} || PayloadError || PrepareRequestError || TransportError ||
    std.mem.Allocator.Error || std.Thread.SpawnError;

pub const WorkerErrorCode = enum(u16) {
    cancelled = 1,
    payload_read = 2,
    substitution = 3,
    request_invalid = 4,
    connect = 5,
    tls = 6,
    write = 7,
    response_parse = 8,
    response_limit = 9,
    timeout = 10,
    out_of_memory = 11,
    internal = 12,
};
```

Configuration ranges:

- workers/concurrency: `1..64`, default 10;
- global inter-request delay: `0..60,000` ms, default 0;
- request timeout: `100..600,000` ms, default 30,000;
- planned fuzz requests: `1..10,000,000`.

Never convert one AttackError into a zero status, empty response, or successful state.
Per-request PrepareRequestError and TransportError become error result rows; plan,
baseline, thread, queue, and invariant errors fail the attack.

## 4. Immutable plan and enumeration

```zig
pub const AttackPlan = struct {
    allocator: std.mem.Allocator,
    attack_id: AttackId,
    attack_type: AttackType,
    template: CompiledTemplate,
    payloads: PayloadSource,
    payload_count: u64,
    position_count: u8,
    total_jobs: u64,
    workers: u8,
    delay_ns: u64,
    timeout_ns: u64,
    target: PreparedTarget,
    addresses: []std.net.Address,
};
```

Start creates the plan transactionally before spawning any thread:

1. Require draft/completed/cancelled/failed state.
2. Compile current markers.
3. Freeze payload source.
4. Parse/normalize the unmarked base request and extract scheme/host/port.
5. Resolve addresses asynchronously using the Stage-200 resolver; copy the ordered
   result into the candidate plan.
6. Compute total with checked u128 and reject outside `1..10,000,000`:
   - Sniper: `position_count * payload_count`.
   - Battering Ram: `payload_count`.
7. Pre-create result-spool resources from Spec 305.
8. Allocate runtime, queue, per-worker rings/wakeup pipes, thread handles, and scratch
   storage. No thread is spawned yet.
9. Allocate the next AttackId and assign it to the candidate.
10. Publish runtime, then spawn result writer, workers, and producer in that order.
11. If any spawn fails, set cancel, close the queue, wake/join already spawned threads,
    destroy runtime, retain the draft, and report WorkerSpawnFailed.

AttackId is consumed once step 9 succeeds even if later thread spawning fails. Plan
bytes and payload source are immutable until every thread joins.

Task enumeration is independent of worker scheduling:

```text
Sniper:
  position_index = ordinal / payload_count
  payload_index  = ordinal % payload_count

Battering Ram:
  position_index = null
  payload_index  = ordinal
```

Ordinals are zero-based. Result display IDs are ordinal + 1. Sniper replaces only the
active position. Battering Ram replaces every position with the same payload.

## 5. Runtime structure and ownership

```mermaid
sequenceDiagram
    participant UI as Coordination/UI
    participant P as Producer
    participant Q as Bounded JobQueue
    participant W as Worker N
    participant R as Worker SPSC Ring
    participant S as ResultService
    UI->>P: publish immutable plan, spawn
    P->>Q: baseline job
    Q->>W: pop baseline
    W->>R: baseline completion
    R->>S: acquire-pop
    S-->>P: baseline condition
    loop ordinal order
        P->>Q: fuzz ordinal
        Q->>W: FIFO pop
        W->>W: rate permit + nonblocking request
        W->>R: release-push fixed completion
        R->>S: acquire-pop
        S->>S: append fixed ledger record
        S-->>UI: release committed count/page reply
    end
```

```zig
pub const AttackRuntime = struct {
    allocator: std.mem.Allocator,
    plan: AttackPlan,
    control: ControlState,
    jobs: JobQueue,
    limiter: RateLimiter,
    workers: []Worker,
    producer_thread: ?std.Thread,
    result_writer_thread: ?std.Thread,
    writer_wakeup: WakePipe,
    counters: Counters,
    spool: ResultSpool,
};

pub const ControlState = struct {
    mutex: std.Thread.Mutex,
    changed: std.Thread.Condition,
    phase: Phase,
    phase_atomic: std.atomic.Value(u8),
    cancel: std.atomic.Value(bool),
};

pub const Phase = enum(u8) {
    baseline,
    running,
    paused,
    cancelling,
    completed,
    cancelled,
    failed,
};

pub const Counters = struct {
    queued: std.atomic.Value(u64),
    started: std.atomic.Value(u64),
    finished: std.atomic.Value(u64),
    succeeded: std.atomic.Value(u64),
    failed: std.atomic.Value(u64),
    committed: std.atomic.Value(u64),
    workers_exited: std.atomic.Value(u8),
    producer_done: std.atomic.Value(bool),
};
```

Every field initializes to zero/false before thread spawn. A worker release-increments
workers_exited as its final action after its last ring publication. Producer release-
stores producer_done after its last queue action. ResultService uses acquire loads.

Runtime owns the plan, threads, descriptors, queues, rings, transport buffers, and
spool. The UI owns only an AttackId and acquire-loaded counter snapshots. No worker
stores a pointer to FuzzerModel or a widget.

## 6. Central bounded JobQueue

Use one shared FIFO ring protected by one mutex and two conditions. Do not implement
per-worker deques or work stealing; a central queue already lets the next idle worker
take the next ordinal without job affinity and is the only Stage-300 scheduling model.

```zig
pub const Job = union(enum) {
    baseline,
    fuzz: u64,
};

pub const JobQueue = struct {
    mutex: std.Thread.Mutex,
    not_empty: std.Thread.Condition,
    not_full: std.Thread.Condition,
    slots: []Job,
    head: usize,
    len: usize,
    closed: bool,
};
```

Capacity is `min(4096, max(64, workers * 8))`. All fields except condition objects are
read/written only while holding mutex. Producer waits on not_full in a predicate loop;
workers wait on not_empty in a predicate loop. Spurious wakeups are permitted.

- `push`: if closed return QueueClosed; otherwise wait while full and not cancelled,
  write at `(head + len) % capacity`, increment len, signal not_empty.
- `pop`: wait while empty and not closed/cancelled; remove head, decrement len, signal
  not_full. Closed+empty returns null.
- `close`: under lock set closed once, broadcast both conditions.

The producer queues exactly one baseline first and waits until its outcome is
published. On baseline success it queues fuzz ordinals 0..total-1 in order. On pause
it stops pushing but does not remove queued jobs; workers also block before starting a
queued job, so pause cannot leak starts. On cancellation it closes queue and discards
queued Jobs without producing result rows.

## 7. Worker pool and nonblocking I/O

Spawn exactly `plan.workers` joinable OS threads. Each Worker owns:

- its thread handle and stable worker index;
- one Stage-200 EventLoop instance;
- one nonblocking close-on-exec WakePipe read/write pair;
- one 64 KiB PayloadScratch;
- one request reconstruction arena reset after each job;
- one active transport at a time;
- one SPSC ResultRing whose producer is this worker and consumer is result writer.

Worker loop:

```text
initialize EventLoop and register wake-read descriptor
while cancel is false:
    pop one Job from central queue
    if none: break
    waitForRunPermission()
    acquire global rate permit (fuzz only; baseline bypasses delay)
    increment started (fuzz only)
    read payload by index into worker scratch
    substitute once into arena, then prepareRequest
    drive one nonblocking transport with EventLoop until terminal
    create owned ResultEnvelope
    publish envelope to this worker's ResultRing
    notify result-writer pipe
    reset arena only after envelope no longer aliases it
close active transport and deinitialize thread-owned resources
```

The arena is thread-local and capped at 2 MiB: at most 1 MiB normalized request,
256 KiB response head/framing buffer, and remaining substitution/parser scratch.
Response body bytes are counted and hashed incrementally and are not retained. Close
and emit `response_limit` before observed response wire bytes exceed 64 MiB. An arena
allocation exceeding 2 MiB emits `out_of_memory`. WorkerMessage contains only fixed
metadata/copies and never aliases the arena when it resets.

Each worker event loop handles its active socket plus wake pipe. Connect, TLS
handshake, partial write, and response framing are exactly the shared Stage-200
transport contract. Event wait timeout is the smaller of request deadline and 250 ms.
On wake readiness, drain pipe to WouldBlock and recheck cancel/phase. No worker calls
blocking DNS, connect, socket read/write, or TLS APIs.

Each request uses a new connection and has no retry. DNS is frozen in the plan. Try
addresses in plan order. Redirects are not followed. Response bodies are never
retained: framing, length, and BLAKE3 update incrementally until completion or the
64 MiB wire limit.

## 8. Rate limiter

One RateLimiter serializes actual fuzz-request start times across all workers:

```zig
pub const RateLimiter = struct {
    mutex: std.Thread.Mutex,
    changed: std.Thread.Condition,
    next_start_ns: u64,
    interval_ns: u64,
};
```

`phase` and `phase_atomic` are always changed together while holding control.mutex:
write phase, release-store its enum value, then broadcast both `control.changed` and
`limiter.changed`. Workers use phase_atomic only for lock-free snapshots.

`acquire` performs this exact loop and never holds both mutexes:

1. Acquire-load cancel; if true return Cancelled.
2. Acquire-load phase. If paused, lock control.mutex, wait on control.changed in a
   predicate loop while phase is paused and cancel false, unlock, and restart.
3. If phase is not running, return InvalidState.
4. Lock limiter.mutex and read monotonic now.
5. If now < next_start, call `limiter.changed.timedWait(&limiter.mutex,
   next_start-now)`, treating Timeout as a normal wake; unlock and restart.
6. Recheck cancel and phase with acquire loads while limiter.mutex is held. If either
   forbids a start, unlock and restart/return.
7. Set `actual_start=now` and `next_start=now+interval` with checked addition, then
   unlock and return actual_start.

The update in step 7 is the linearization point for a request start. A pause accepted
after that point does not retroactively cancel that request; a pause accepted before
it prevents the start. Delay zero permits immediate serialized acquisitions. No UI or
coordination thread sleeps.

## 9. Lock-free result rings

Each per-worker ring is single-producer/single-consumer and has 1024 power-of-two
slots:

```zig
pub const BaselineHttp = struct {
    status: u16,
    body_length: u64,
    body_digest: [32]u8,
    duration_ns: u64,
};
pub const BaselineEnvelope = union(enum) {
    http: BaselineHttp,
    failed: WorkerErrorCode,
};
pub const WorkerFatal = struct {
    worker_index: u8,
    code: WorkerErrorCode,
};
pub const WorkerMessage = union(enum) {
    baseline: BaselineEnvelope,
    fuzz: ResultEnvelope,
    fatal: WorkerFatal,
};

pub const ResultRing = struct {
    slots: [1024]WorkerMessage = undefined,
    write_index: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    read_index: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
};
```

Producer algorithm:

1. acquire-load read_index;
2. if `write-read == 1024`, retain the message locally, execute
   `std.atomic.spinLoopHint()` for 64 checks, then sleep exactly 100 microseconds and
   retry; cancellation does not discard an already-started fuzz completion;
3. initialize slot `write & 1023` by assigning the complete WorkerMessage value;
4. release-store write_index+1;
5. write one byte to nonblocking writer-wakeup pipe. `WouldBlock` is success because a
   notification is already pending.

Consumer acquire-loads write_index, reads only an index below that published value,
moves initialized slots in order, and release-stores read_index. Only
producer initializes a slot; only consumer destroys a moved message. Unsigned index
subtraction is valid only while distance <=1024; checked
debug assertions enforce it. Index wrap is forbidden: before `maxInt(u64)` the attack
fails with InternalInvariant.

The result writer owns the sole consumer side of every ring and the spool in Spec 305.
It routes baseline to the baseline condition, fuzz to the spool, and fatal to the
runtime failure transition. WorkerMessage itself owns no arena-backed slice.
It polls its wake pipe, drains all rings in ascending worker index with a maximum 4096
envelopes per pass, commits them, and release-stores committed. When budget is reached,
it polls again with zero timeout. This is lock-free aggregation between workers and
writer; result ordering in the spool is completion order, while canonical identity is
ordinal.

## 10. Baseline and per-request outcome

Baseline sends the normalized unmarked base request once. It bypasses rate delay and
does not increment fuzz counters. Its result contains status, captured body length,
BLAKE3 body digest, duration, and truncation. Any preparation/transport failure sets
phase failed, cancels runtime, and permits no fuzz job. Any valid HTTP status succeeds.

Every started fuzz job publishes exactly one terminal ResultEnvelope, including
payload read, substitution, preparation, and transport errors. It increments finished
once; successful HTTP responses increment succeeded, all error rows increment failed.
Duplicate ordinal completion is detected by the spool and fails the runtime.
Cancellation of an already-started job publishes a transport error with code
`cancelled`; queued jobs that never receive a rate permit publish no row.

## 11. State transitions

Only these transitions are legal:

```text
draft/terminal -> baseline
baseline       -> running | failed | cancelling
running        -> paused | cancelling | completed | failed
paused         -> running | cancelling | completed | failed
cancelling     -> cancelled | failed
```

- Pause: under control lock change running→paused and broadcast. In-flight transports
  continue; workers holding queued jobs block before rate permit.
- Resume: paused→running, set limiter next_start to current time under limiter lock,
  broadcast both conditions, and wake every worker pipe.
- Cancel: set cancel release=true first, then phase cancelling under lock, close queue,
  broadcast all conditions, and write every worker/writer wake pipe.
- Worker checks cancel with acquire before job pop, after every wake, before network
  start, and between bounded I/O operations.

When producer is done, it release-stores `producer_done=true` and closes the queue.
Completion requires producer_done, workers_exited==plan.workers, finished==started,
every ring empty, committed==finished, and no active transport.
ResultService then publishes completed/cancelled and signals main through the existing
application notification channel. It stops consuming worker rings after all workers
join but remains alive in `serving_results` state to answer page/sort requests. It
exits only on draft clear/replacement or application shutdown.

## 12. Deinitialization order

`AttackRuntime.deinit` is idempotent only after initialization success and runs:

1. request cancellation;
2. close JobQueue;
3. wake all conditions and pipes;
4. join producer;
5. join workers in ascending index;
6. notify and join result writer after workers cannot publish;
7. drain/deinit any remaining envelopes;
8. close wake pipes and per-worker EventLoops;
9. finalize/delete spool according to Spec 305;
10. deinit queue, plan, payload descriptors/index, arenas, arrays, and runtime.

Never free immutable plan bytes while a worker can read them. Never close a wake write
descriptor before its target thread joins.

After a terminal notification, the coordination thread joins producer and worker
handles and sets each optional handle to null; these joins must be immediately ready
because producer_done/workers_exited were part of the terminal predicate. Later deinit
skips null handles and shuts down/joins the still-serving ResultService.

## 13. Tests and acceptance criteria

Use injected clock, fake positional payload source, fake transport, and forced thread/
allocation failures. Cover FIFO queue wrap/full/close/spurious wake, no work stealing,
exact enumeration, baseline gating, 10,000,000 cap, spawn rollback, concurrency 1/64,
actual-start delay, pause before/after pop, resume, cancellation from every state,
wake-pipe saturation, ring full backpressure, acquire/release visibility, out-of-order
completion, duplicate completion, index wrap guard, partial network I/O, TLS, timeout,
no retry, result-writer fairness, and teardown from every partially initialized state.

ReleaseSafe CI must run the queue/ring/control stress tests for one million jobs. An integration test
with two positions and three payloads must observe exactly six Sniper requests and
three Battering Ram requests with correct bodies and no marker bytes.

This spec is complete when concurrency is bounded by joinable workers, actual request
starts honor the global interval, cancellation wakes every blocking point, each
started ordinal commits exactly once, and `zig build test` passes.
