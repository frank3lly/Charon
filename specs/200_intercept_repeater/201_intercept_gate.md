# Sub-Spec 201: Session Store & Request Intercept Gate

**Spec ID:** `201_intercept_gate`  
**Parent:** [Stage 200](200_intercept_repeater.md)  
**Deliverables:** `200-01` through `200-05`  
**Depends On:** Stage 100 complete  
**Blocks:** Specs 202–208  
**Target Zig:** `0.14.0`

## 1. Required Files

Create:

- `src/session/mod.zig`
- `src/session/exchange.zig`
- `src/session/store.zig`
- `src/session/store_test.zig`
- `src/http/owned_request.zig`
- `src/intercept/mod.zig`
- `src/intercept/pattern.zig`
- `src/intercept/rule.zig`
- `src/intercept/queue.zig`
- `src/intercept/controller.zig`
- `src/intercept/intercept_test.zig`

Modify:

- `src/root.zig`: export `session` and `intercept`.
- `src/event/event.zig`: extend states; keep `id` as exchange ID.
- `src/event/ring_buffer.zig`: do not overwrite `Event.id`.
- `src/net/connection.zig`: add held/forward state and owned pending request.
- `src/net/listener.zig`: add park/resume and checked connection lookup.
- `src/proxy/pipeline.zig`: place gate before DNS/upstream connection.
- `src/tui/app.zig`: upsert events by ID and expose intercept UI state.
- `src/main.zig`: own `SessionStore` and `InterceptController`.

Do not add an external package. Path regex uses the platform POSIX ERE API through
`@cImport("regex.h")`; Linux and macOS are the supported Stage 200 platforms.

---

## 2. Session Data Contract

### 2.1 Owned request

`OwnedRequest` is the transferable request value used by the held queue, connection
forwarding, Repeater, and tests.

```zig
pub const Scheme = enum { http, https };

pub const OwnedRequest = struct {
    allocator: std.mem.Allocator,
    exchange_id: u64,
    connection_id: u64,
    scheme: Scheme,
    host: []u8,
    port: u16,
    raw: []u8,

    pub fn clone(self: *const OwnedRequest, allocator: std.mem.Allocator) !OwnedRequest;
    pub fn deinit(self: *OwnedRequest) void;
};
```

Constructor requirements:

- Duplicate `host` and `raw` using the passed allocator.
- Reject empty host, port 0, empty request, request over 1 MiB, host over 253 bytes,
  and `exchange_id == 0`.
- On partial allocation failure, free every earlier allocation.
- `deinit` frees both slices, sets them to empty static slices, and may be called
  exactly once by the current owner.
- Copying the struct with assignment does not transfer ownership. Ownership transfer
  must use a named `take()`/move helper that clears the source.

### 2.2 Captured exchange

```zig
pub const Outcome = enum {
    pending,
    held,
    forwarded,
    dropped,
    timed_out,
    failed,
};

pub const CapturedExchange = struct {
    allocator: std.mem.Allocator,
    id: u64,
    connection_id: u64,
    started_ns: i128,
    completed_ns: ?i128,
    scheme: Scheme,
    host: []u8,
    port: u16,
    request_raw: []u8,
    request_truncated: bool,
    response_raw: ?[]u8,
    response_truncated: bool,
    response_body_size: u64,
    status: ?u16,
    outcome: Outcome,
    error_text: ?[]u8,
};
```

`SessionStore` is a circular array plus ID map:

```zig
pub const SessionStore = struct {
    allocator: std.mem.Allocator,
    slots: []?CapturedExchange,
    id_to_slot: std.AutoHashMap(u64, usize),
    head: usize,
    len: usize,
    next_id: u64,
    max_request_bytes: usize,
    max_response_bytes: usize,
};
```

Required operations:

| Function | Exact behavior |
|---|---|
| `init(allocator, options)` | Validate limits, allocate slots, set `next_id=1` |
| `reserveId()` | Return current nonzero ID and checked-increment; error before wrap |
| `insertRequest(...)` | Deep-copy request; evict oldest if full; return ID |
| `setOutcome(id, outcome)` | Update existing record or return `error.UnknownExchange` |
| `complete(id, response, status, body_size, now)` | Deep-copy up to response cap and set truncation/outcome |
| `get(id)` | Borrow until next mutating store call; return null if evicted |
| `cloneRequest(id, allocator)` | Return independent `OwnedRequest` |
| `snapshot(allocator)` | Deep-copy records oldest-to-newest |
| `clear()` | Destroy every record/map entry; preserve allocated capacity |
| `deinit()` | Destroy records, map, and slots |

When full, evict `slots[head]`, remove its map entry, deinitialize it, insert the new
record at that slot, then advance `head = (head + 1) % slots.len`. When not full,
insert at `(head + len) % slots.len` and increment `len`.

### 2.3 Event identity

Change `RingBuffer.publish` so these lines are removed:

```zig
slot.event.id = current_head;
```

The ring's `Slot.sequence` remains the producer/consumer ticket. `Event.id` is
assigned by `SessionStore.reserveId()` and preserved. Add a ring-buffer test that
publishes IDs 41 and 99 and reads exactly 41 and 99.

`App` must use:

```zig
pub fn upsertEvent(self: *App, event: Event) !void
```

If an event with the same ID exists, replace its summary in place and preserve current
selection by ID. Otherwise append it. Do not display duplicate history rows for held,
forwarded, and completed updates of one exchange.

---

## 3. Rule Engine

### 3.1 Rule schema

```zig
pub const Rule = struct {
    allocator: std.mem.Allocator,
    name: []u8,
    enabled: bool,
    host: ?HostGlob,
    path: ?PathRegex,
    methods: []Method,
    content_type_prefix: ?[]u8,
};
```

An omitted field is unconstrained. Present fields inside one rule use AND. Enabled
rules use OR. Evaluate in configuration order and return the first matching rule
index. If interception is enabled and the rule list is empty, every non-CONNECT
request matches.

Exact field semantics:

- Host comes from the normalized upstream target without port.
- Host matching is ASCII case-insensitive.
- Path is the origin-form target including query, beginning with `/`.
- Method matching is ASCII case-sensitive against uppercase configured methods.
- Content-Type matches the trimmed header value by ASCII case-insensitive prefix;
  `application/json` therefore matches `application/json; charset=utf-8`.
- CONNECT never enters this gate.
- A missing Content-Type fails a rule that specifies one.

### 3.2 Host glob

Supported syntax:

- Literal ASCII bytes.
- `*` matches zero or more bytes except `.`.
- `**` matches zero or more bytes including `.`.
- `?` matches exactly one byte except `.`.
- Backslash escapes `*`, `?`, and backslash.

Examples:

| Pattern | Matches | Does not match |
|---|---|---|
| `api.example.com` | `API.EXAMPLE.COM` | `x.api.example.com` |
| `*.example.com` | `api.example.com` | `a.b.example.com` |
| `**.example.com` | `a.b.example.com` | `example.net` |
| `api?.example.com` | `api1.example.com` | `api12.example.com` |

Match the entire host; there is no implicit leading/trailing wildcard. Reject an
unterminated escape and patterns over 512 bytes.

### 3.3 Path POSIX ERE

`PathRegex.init` must:

1. Reject an empty pattern or pattern over 512 bytes.
2. Copy into a 513-byte NUL-terminated buffer.
3. Call `regcomp` with `REG_EXTENDED | REG_NOSUB`.
4. On failure, call `regerror` and return an owned human-readable error.
5. Call `regfree` exactly once in `deinit`.

`matches(path)` copies a path of at most 4096 bytes to a NUL-terminated scratch
buffer and calls `regexec`. A longer path cannot match and emits a diagnostic
counter; it must not be truncated silently. POSIX ERE is byte-oriented.

Configuration examples use anchors when full-path matching is intended:
`^/api/v[0-9]+/login(?:\\?.*)?$` is invalid because POSIX ERE has no non-capturing
groups; the valid form is `^/api/v[0-9]+/login(\\?.*)?$`.

### 3.4 Rule validation

Reject:

- More than 256 rules.
- A rule with no constraints unless it is the only intentional catch-all.
- Duplicate method names inside one rule.
- CONNECT in `methods`.
- Unknown methods longer than 16 bytes.
- A response status condition; response interception is out of scope.

Return the rule index, field name, and reason in every validation error.

---

## 4. Held Queue and Controller

### 4.1 Queue entry

```zig
pub const HeldRequest = struct {
    request: OwnedRequest,
    rule_index: ?u16,
    enqueued_ns: i128,
    deadline_ns: ?i128,
    original_event: Event,
};
```

The FIFO uses a circular `[]?HeldRequest` with `head` and `len`. It must not use
`orderedRemove(0)`. Queue capacity is fixed until a successful config reload.

Operations:

- `push`: takes ownership. If full, return the oldest entry to the caller as
  `PushResult.evicted`; insert the new entry only after the caller accepts ownership
  of the evicted entry.
- `popFront`: return oldest by ownership transfer.
- `removeByExchangeId`: preserve relative order of remaining entries.
- `peek(index)`: borrowed reference, where index 0 is oldest.
- `drain`: ownership iterator in FIFO order.
- `deinit`: destroy every remaining owned request.

### 4.2 Intercept controller

```zig
pub const InterceptController = struct {
    allocator: std.mem.Allocator,
    enabled: bool,
    rules: []Rule,
    queue: HeldQueue,
    timeout_ns: ?u64,
    selected_queue_index: usize,
};

pub const Decision = union(enum) {
    passthrough,
    held: u64, // exchange ID
};

pub const Resolution = enum {
    forward,
    drop,
    forward_all,
    timeout,
    overflow,
    disconnect,
};
```

All controller methods execute on the coordination thread.

### 4.3 Gate sequence

For each fully parsed non-CONNECT request, execute exactly:

1. Normalize scheme, host, port, and origin-form path.
2. Reserve exchange ID.
3. Insert the original request into `SessionStore` with outcome `pending`.
4. Build and publish an Event using the same ID.
5. If controller disabled, continue normal forwarding.
6. Evaluate enabled rules.
7. If no match, continue normal forwarding.
8. Deep-copy an `OwnedRequest` into a `HeldRequest`.
9. Set session outcome and Event state to held/intercepted.
10. Set connection state to `.intercepted_request`.
11. Disable client/upstream READ and WRITE data interest. Retain independent
    hangup/error notification only on backends that can do so without also
    reporting unread data. On kqueue, disable both filters as required by Spec 208;
    disconnect is then discovered on resume or held-request timeout.
12. Insert into queue.
13. If insertion evicts the oldest entry, resolve that entry with `.overflow`
    through the normal forward path before returning.
14. Return without DNS resolution, upstream connect, or upstream write.

If allocation fails before step 10, fail open: publish a visible error and forward the
original request. Never park a connection unless its queue entry exists.

### 4.4 Connection changes

Add:

```zig
intercepted_request,
queued_for_upstream,
```

to `ConnectionState`, and:

```zig
pending_request: ?OwnedRequest = null,
```

to `Connection`. `reset` deinitializes `pending_request`.

`TcpListener` adds:

- `findConnectionById(id) ?*Connection`.
- `park(conn) !void`: remove IN/OUT interest; keep RDHUP/HUP/ERR.
- `resume(conn) !void`: register the interests required by the next connection state.

Never retain `*Connection` in a queue. A queue stores `connection_id`; resolve it
immediately before an action. If not found, remove/deinit the entry and mark the
exchange failed.

### 4.5 Resolution behavior

**Forward/manual, timeout, overflow, or intercept-off drain:**

1. Remove the queue entry by ownership transfer.
2. Resolve connection ID.
3. Transfer `OwnedRequest` into `conn.pending_request`.
4. Set state `.queued_for_upstream`.
5. Resume event-loop interest.
6. Update outcome: `timed_out` only for timeout; otherwise `forwarded`.
7. Publish an Event update with the same exchange ID.
8. The normal pipeline performs DNS/connect/write and later completes the session.

**Drop:**

1. Remove the entry.
2. Send exactly:

```http
HTTP/1.1 502 Bad Gateway\r\n
Server: Charon/0.2.0\r\n
Content-Type: text/plain; charset=utf-8\r\n
Content-Length: 26\r\n
Connection: close\r\n
\r\n
Request dropped by Charon\n
```

3. Mark outcome `dropped`, publish update, close connection, and free request.

**Toggle off:** set `enabled=false`, then drain and forward every entry oldest-first.
**Toggle on:** set `enabled=true`; do not affect already-passthrough requests.
**Disconnect:** remove/free queue entry and mark `failed` with `client disconnected`.

### 4.6 Timeout

`sweepExpired(now_ns)` is called once after every event-loop tick:

- Deadline is `enqueued_ns + timeout_ns` using checked arithmetic.
- Timeout zero means `deadline_ns=null`.
- Resolve all entries with `deadline <= now_ns` oldest-first.
- Use the same forward function as manual forwarding.
- At 10 seconds remaining, telemetry/action state includes literal
  `AUTO-FORWARD 10s`; update once per displayed second without a timer thread.

---

## 5. TUI Contract

Proxy actions come from `action_bar.getProxyActions`:

- Passthrough: `/intercept`, `/find`, `/scope`, `/filter`.
- Enabled/no queue: same list with label `Intercept: on`.
- Held: `/forward`, `/drop`, `/forward-all`, `/repeater`.

Direct keys and slash actions dispatch identical typed action IDs:

| Direct key | Action ID | Slash alias |
|---|---|---|
| `x` | `toggle_intercept` | `/intercept` |
| `f` | `forward_held` | `/forward` |
| `d` | `drop_held` | `/drop` |
| `a` | `forward_all` | `/forward-all` |
| `e` | `edit_held` | none |
| `n` / `p` | `next_held` / `previous_held` | none |
| `r` | `open_repeater` | `/repeater` |

When held, telemetry must include `INTERCEPT`, `Intercepted current/total`, active
pane, and countdown when <=10 seconds. Queue selection wraps. Actions that require a
held request return `No intercepted request` when the queue is empty.

---

## 6. Required Tests

### Session store

- IDs start at 1, are monotonic, and never wrap.
- Circular insertion/eviction order for capacity 3 and 5.
- ID map resolves correct slots after wrap.
- Request/response bytes are deep copies.
- Response truncation preserves observed size and flag.
- Snapshot is oldest-first and independent after store clear.
- All failure paths leak zero bytes.

### Rules

- Every host glob example above plus escaping and invalid patterns.
- POSIX ERE compile success/failure and `regfree` under repeated init/deinit.
- Each field alone, all fields together, AND within rule, OR between rules.
- Disabled rules never match.
- Empty rule list matches all only when interception is enabled.
- CONNECT never matches.
- Content-Type prefix and missing-header behavior.

### Queue/controller

- FIFO push/pop/remove, wrap, drain, and ownership.
- Capacity overflow forwards exactly the oldest request.
- Toggle off drains FIFO exactly once.
- Manual forward, drop, timeout, disconnect, and missing connection.
- No upstream socket exists while held.
- Park removes read/write readiness; resume restores required interest.
- Allocation failure before enqueue fails open and leaves connection unparked.
- Timeout disabled and checked deadline overflow.

### Integration

Use `std.posix.socketpair` and a loopback upstream:

1. Submit one matching request and assert upstream receives zero bytes for 100 ms of
   non-blocking ticks.
2. Forward and assert byte-for-byte request arrival.
3. Drop and assert exact 502 response and zero upstream bytes.
4. Enqueue three requests in capacity two and assert only the first auto-forwards.
5. Advance an injected fake clock past deadline and assert timeout forward.
6. Disconnect a held client and assert queue/session cleanup.

Tests must inject `now_ns`; they must not sleep.

---

## 7. Acceptance Criteria

- [ ] Stable exchange IDs survive Event ring publication and state updates.
- [ ] SessionStore owns bounded request/response captures with deterministic eviction.
- [ ] Rule semantics and POSIX ERE behavior match this document exactly.
- [ ] A matched request is parked before DNS or upstream connection.
- [ ] Queue entries own bytes and never contain a Connection pointer.
- [ ] Every resolution path transfers or frees ownership exactly once.
- [ ] Overflow, timeout, and toggle-off use the manual forward path.
- [ ] Direct keys and slash actions share typed action IDs.
- [ ] Telemetry/action bar expose text plus semantic state.
- [ ] Unit and socket integration tests pass with zero leaks.
