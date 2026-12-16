# Sub-Spec 510 — Proxy and Repeater Correctness

**Spec ID:** `510_proxy_repeater_correctness`  
**Parent:** [Stage 500](500_correction.md)  
**Deliverable:** 500-10  
**Status:** Required  
**Depends on:** [501](501_truth_and_trunk.md), [502](502_build_and_toolchain.md)  
**Target files:** `src/proxy/*`, `src/net/*`, `src/session/*`, `src/event/*`, `src/tui/app.zig`, `src/repeater/*`, `src/config/*`, `src/shutdown.zig`, `tests/integration/*`

---

## 1. Objective

Fix the data-path bugs that make Charon unreliable even when the UI looks correct.
These are not visual polish; they cause wrong rows, dead held requests, hangs, and
silent data loss.

At the end of this sub-spec:

- Proxy DNS/connect work no longer block the TUI/input loop.
- Configured request/response limits are honest; a sub-limit response does not fail
  with a 64 KiB "capture limit" error.
- HEAD responses cannot hang the proxy.
- Event identity cannot collide between CONNECT and HTTP exchanges.
- The TUI event list is bounded and stays consistent with `SessionStore` eviction.
- Intercept rules from config actually apply.
- Held connections do not expire before the intercept timeout.
- SIGHUP reloads the file once, transactionally, and applies the documented settings.
- Repeater preserves the captured scheme/port and uses configured limits/timeouts.
- Partial initialization cannot leave the terminal in raw mode.
- Resolver/worker joins cannot hang shutdown forever.

---

## 2. Proxy DNS and the UI thread

### 2.1 Problem

`pipeline.resolveHost` calls `std.net.getAddressList` synchronously from the main
loop. A slow DNS lookup freezes the proxy, TUI input, SIGHUP, Repeater progress, and
signal handling. This violates the design contract that network work never runs on the
input/render thread.

### 2.2 Required

- Move proxy DNS to the existing async resolver pattern (or a dedicated worker) with
  a bounded queue and generation IDs.
- The main loop enqueues a resolution and continues ticking; the connection state
  becomes `resolving`.
- On result: `connecting` with the resolved address; on failure: 502 with a stable
  error and an event.
- A connection can be cancelled/timed out while resolving; the result is dropped if
  the generation/connection no longer matches.
- Shutdown cancels outstanding resolutions and joins within a bounded time.
- Test: a resolver that delays 2 s must not prevent `j`/`k`, `Esc`, or another request
  from being processed; telemetry stays responsive.

---

## 3. Buffer and body limits

### 3.1 Problem

Every connection has a fixed 64 KiB receive buffer. The pipeline treats a full buffer
as a 502 ("exceeded the Stage 100 capture limit"), while config allows 1 MiB requests
and 10 MiB responses. The advertised limits are therefore false for anything over
64 KiB.

### 3.2 Required

Choose one honest model and implement it:

**Option A (preferred for Stage 500):** stream bodies larger than the capture limit
through the proxy without buffering them for display; capture up to
`history.max_request_bytes`/`max_response_bytes`; show `[body too large: N bytes]` in
the inspector. The transport must not fail solely because the body exceeds 64 KiB.

**Option B (acceptable if streaming is too large):** enforce a documented 64 KiB
transport limit at config validation and in the docs; reject larger limits with a
clear error. Do not claim 1 MiB/10 MiB support.

Either way:

- A request/response under the configured limit must succeed.
- A response over the capture limit still reaches the client; only the captured copy
  is truncated.
- The event carries `body_len` even when `body` is null.
- Backpressure is applied, not a silent drop.
- Tests: 1 KiB, 64 KiB, 128 KiB, and 1 MiB fixtures; chunked and Content-Length.

---

## 4. HEAD and bodyless responses

### 4.1 Problem

The proxy response parser only suppresses bodies for 1xx/204/304. It does not know
the request method, so a HEAD response with `Content-Length: 123` is treated as a
123-byte body that never arrives. The connection hangs until the idle sweep.

### 4.2 Required

- Pass the request method (or `is_head`) into the response parser.
- HEAD responses never wait for a body, regardless of headers.
- 1xx/204/304 keep the existing no-body behavior.
- CONNECT 2xx is a tunnel, not a normal response body.
- Tests: HEAD with Content-Length, HEAD with chunked, 204, 304, 101.

---

## 5. Event identity and upsert

### 5.1 Problem

CONNECT events use `connection_id`; HTTP events use `SessionStore.next_id`. Both start
at 1. The TUI `upsertEvent` merges by `id` alone, so a CONNECT row can be overwritten
by an unrelated HTTP exchange, or vice versa. The displayed ID may not map to the
SessionStore record.

### 5.2 Required

- Give every event a stable composite identity: `(kind, id, connection_id)` or a
  globally unique `event_id` separate from `exchange_id`.
- The TUI keys rows by that identity, not by `id` alone.
- `id` remains the exchange ID for history/detail lookup; CONNECT/tunnel rows have a
  distinct kind and no fake exchange.
- `upsertEvent` updates request→response for the same exchange, never merges across
  kinds.
- Tests: concurrent CONNECT + HTTP with overlapping numeric IDs; request/response
  update; filtered view; selected row.

---

## 6. Bounded TUI history and ring behavior

### 6.1 Problem

`SessionStore` evicts at `history.max_exchanges`, but `App.events` grows without bound.
Selecting an evicted row yields a blank/stale detail. The event ring overwrites at
1024 events and the TUI never sees the dropped count. `:clear` does not clear the ring
or in-flight events, so rows can reappear.

### 6.2 Required

- Bound `App.events` to the same limit as `SessionStore` (or derive the view from the
  store). Evict together, selection moves to the nearest surviving row.
- A selected ID that no longer exists shows an explicit empty state, not stale bytes.
- Surface `events_dropped` in telemetry when the ring overwrites.
- `:clear` uses an event generation/epoch: events from an older epoch are ignored;
  clear the ring (or advance the epoch) and the store atomically from the UI's view.
- In-flight connections may finish, but their old-epoch events do not repopulate a
  cleared tab.
- Filter rebuild is bounded and cannot go O(n²) under sustained traffic; batch/throttle.
- Tests: capacity+1, evicted selection, ring overflow, clear during in-flight
  requests, filter at 10k events.

---

## 7. Intercept rules and timeouts

### 7.1 Problem

- `[[intercept.rules]]` is parsed and validated but never installed on the controller.
  Enabling interception matches every non-CONNECT request.
- The listener's idle sweep (30 s) closes parked held connections before the intercept
  timeout (120 s), so forward/drop fails and the advertised auto-forward cannot happen.
- Forwarded/dropped events do not update `conn.current_event`, so the final row can
  still say `intercepted`.

### 7.2 Required

- Install rules at startup and after reload; `setRules` is called exactly once with an
  owned copy.
- A request holds only if it matches an enabled rule (or the documented "match all"
  default when rules are empty).
- Parked held connections are exempt from the idle sweep; the intercept deadline is
  the only timeout until forward/drop/auto-forward.
- Forward/drop/timeout updates both the published event and `conn.current_event` with
  the same final state.
- Tests: rule host/path/method/content-type; non-matching passthrough; held >30 s;
  forward/drop state; reload rules.

---

## 8. SIGHUP and transactional reload

### 8.1 Problem

`App.tick` consumes the reload flag before `main` sees it, then calls
`prepareReload(..., null, .{}, ...)`, which reloads defaults instead of the file. The
carefully written transactional reload in `main` is dead. Reload also misses listener,
intercept, repeater, theme, and store settings.

### 8.2 Required

- One owner consumes the reload flag: either `main` or `App`, not both.
- The reload reads the resolved config path and reapplies CLI overrides.
- Build all candidate state first, then commit atomically; on any failure keep the old
  state and show a diagnostic.
- Apply: listener rebind if needed, scope, filter, interceptor config/rules/timeouts,
  session store limits, repeater limits/timeout, theme/palette, decompression cache,
  UI options.
- Active fuzzer attacks keep their snapshot; the next attack uses new values.
- Tests: valid/invalid config, port change, intercept rule change, theme change,
  active attack, no partial state.

---

## 9. Repeater correctness

### 9.1 HTTPS scheme/port

`sendSelected` hardcodes `scheme = .http, host = 127.0.0.1, port = 80`. A captured
HTTPS exchange replays as plaintext, often to port 80 or plaintext to 443.

Required:

- Carry the source exchange's scheme/host/port into the Repeater tab.
- An origin-form request cloned from HTTPS uses TLS and port 443 (unless the Host
  header or absolute URI overrides).
- Absolute-form requests keep their explicit scheme/host/port.
- Tests: HTTP and HTTPS fixtures; origin-form and absolute-form; explicit `:8443`.

### 9.2 Config wiring

- Use `repeater.max_tabs`, `history_per_tab`, and `send_timeout_ms` from config.
- A validation failure clears the previous response or marks it stale; the user must
  not see an old 200 next to a new validation error.
- Cancellation removes queued resolver work or marks it cancelled; a closed tab's
  result cannot be displayed.
- Shutdown joins the resolver with a bounded timeout; a stuck DNS lookup cannot prevent
  exit forever (cancel or detach with a documented warning).
- Tests: max tabs, history eviction, timeout, validation, close during send, shutdown
  during DNS.

---

## 10. Terminal and shutdown correctness

- If raw mode was enabled but `App` initialization failed, teardown must restore the
  terminal. Track raw-mode ownership separately and always attempt
  `tcsetattr`/show-cursor/leave-alt-screen.
- The 2 s connection grace must service the event loop, not sleep; or remove the grace
  and close immediately with a clear message.
- `q` must work on the below-minimum screen if the message says `q`.
- Tests: injected failure after raw mode, SIGTERM during active connections, resolver
  join timeout, terminal state restored.

---

## 11. Acceptance tests

Add integration fixtures for:

1. Slow DNS (2 s) with a responsive UI.
2. 1 KiB / 64 KiB / 128 KiB / 1 MiB HTTP response.
3. HEAD with Content-Length, chunked, 204, 304.
4. CONNECT + HTTP ID collision.
5. History capacity + eviction + selection.
6. Ring overflow + dropped telemetry.
7. `:clear` during in-flight requests (no reappearing rows).
8. Intercept rules (match/non-match) and >30 s hold.
9. Forward/drop final event state.
10. SIGHUP valid/invalid/port/rule/theme.
11. Repeater HTTP/HTTPS replay.
12. Partial-init terminal restore.
13. Shutdown during DNS/send.

Each test asserts both the data path and the visible state (event row, detail pane,
telemetry) where applicable.

---

## 12. Definition of done

- [ ] Proxy DNS/connect never blocks the UI loop.
- [ ] Request/response limits are honest and tested at the documented sizes.
- [ ] HEAD/bodyless responses cannot hang.
- [ ] Event identity cannot collide; upsert never merges across kinds.
- [ ] TUI history is bounded and consistent with `SessionStore` eviction.
- [ ] Ring drops are visible; `:clear` uses an epoch and does not repopulate.
- [ ] Intercept rules are installed and honored; held connections outlive the idle sweep.
- [ ] Forward/drop updates the final event state.
- [ ] SIGHUP has one owner and applies the file transactionally.
- [ ] Repeater preserves HTTPS and uses configured limits/timeouts.
- [ ] Partial-init terminal restore is safe.
- [ ] Shutdown cannot hang indefinitely on a resolver.
- [ ] All acceptance fixtures pass in CI.
- [ ] `STATUS.md` records the data-path defects as fixed with evidence.
