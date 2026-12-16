# Stage 200 — Intercept & Repeater

**Phase:** 2  
**Timeline:** Weeks 11–16  
**Status:** Implemented (merged into `main` in Stage 500; preserved by tag `stage-200`); corrections tracked in Stage 500  
**PRD Reference:** [Phase 2: Intercept & Repeater](../PRD.md#phase-2-intercept--repeater-weeks-1116)  
**Design Reference:** [Charon TUI proposal](../../desing-reference/charon-tui-proposal.html)  
**Depends On:** [Stage 100 — MITM & Core TUI](../100_mitm_core_tui/100_mitm_core_tui.md)

---

## 1. Goal

Stage 200 changes Charon from a passive traffic viewer into an active request
manipulation tool. The completed stage must let the operator:

1. Enable interception from Proxy with `x` or `/intercept`.
2. Hold matching HTTP requests without blocking Charon's event loop.
3. Edit, forward, drop, or copy held requests to Repeater.
4. Open captured requests in independent Repeater tabs.
5. Edit and resend requests while viewing responses beside them.
6. Use the persistent slash-action and colon-command dock.
7. Export bounded session data as HAR 1.2 or JSONL.
8. Load configuration from `~/.config/charon/config.toml`.
9. Run the same listener lifecycle on Linux/epoll and macOS/kqueue.

### End-to-end demonstration

1. Start Charon with a rule matching `POST /login`.
2. In Proxy, press `x`. The action bar must read
   `Intercept: on [/intercept]`.
3. Send a matching request. It must appear as held; the client must not receive a
   response and the upstream must not receive request bytes.
4. Press `e`, change the body, then press `Escape`.
5. Press `f`. The upstream must receive the modified request with correct
   `Content-Length`.
6. Press `r` on the completed exchange. Repeater 1 must open with an independent
   request copy.
7. Edit the request and press `Ctrl-Enter`. Telemetry must show `WAIT`, then the
   response pane must show status, size, duration, and raw response.
8. Run `:export har session.har` and `:export jsonl session.jsonl`; both files
   must parse and contain the exchange.

---

## 2. Deliverables

| ID | Deliverable | Exact outcome |
|---|---|---|
| 200-01 | Intercept toggle | `x` and `/intercept` call the same action; action bar and telemetry reflect state |
| 200-02 | Request rule engine | Ordered rules match host glob, path POSIX ERE, method set, and Content-Type prefix |
| 200-03 | Held-request queue | Bounded FIFO, default 100 and hard maximum 1024; entries own request bytes |
| 200-04 | Intercept mode | `f/d/a/e/n/p/r` and corresponding slash actions have deterministic behavior |
| 200-05 | Intercept timeout | Default 120 s; expiry auto-forwards through the same path as manual forward |
| 200-06 | Insert editor | Bounded 1 MiB gap buffer, CRLF-atomic raw text, cursor/viewport, exact edit keys |
| 200-07 | Modification pipeline | Strictly parse editor text, normalize wire framing, update/remove length headers, send exact bytes |
| 200-08 | Repeater workspace | 50/50 Request/Response layout; one pane at a time in compact mode |
| 200-09 | Send from history | `r` and `/repeater` clone the selected captured request into a new Repeater tab |
| 200-10 | Execute request | `Ctrl-Enter` and `/send` share one asynchronous send action |
| 200-11 | Multiple Repeater tabs | Maximum 32 independent tabs; monotonic tab IDs; per-tab history and response |
| 200-12 | Action/command execution | Typed parser, shared registry, completion, bounded history, exact errors |
| 200-13 | HAR export | Deterministic HAR 1.2 JSON from a session snapshot |
| 200-14 | JSONL export | One schema-versioned exchange object per LF-terminated line |
| 200-15 | Configuration | Explicit TOML subset, defaults, validation, atomic apply, SIGHUP reload |
| 200-16 | macOS backend | Event-loop interface with epoll and kqueue implementations and backend contract tests |

Response interception by status code is **not** part of Stage 200. A request rule that
contains a response-status condition is a configuration error. Response interception
requires a separate future deliverable because the response does not exist at the
request gate.

---

## 3. Mandatory Architecture Decisions

These decisions apply to every Stage 200 sub-spec. An implementation must not replace
them with an alternative without first updating this parent and every dependent
sub-spec.

### 3.1 Stable exchange identity

- Add `pub const ExchangeId = u64` in `src/session/exchange.zig`.
- `SessionStore` owns a monotonic `next_id`, starting at 1. Zero is invalid.
- Every client request receives exactly one ID before interception evaluation.
- Request, response, `Event`, held queue entry, Repeater source metadata, and export
  record use that same ID.
- `RingBuffer.publish` must preserve caller-provided `Event.id`; its internal slot
  sequence remains private synchronization state.
- Incrementing from `maxInt(u64)` returns `error.ExchangeIdExhausted`; never wrap.

### 3.2 Bounded session store

`src/session/store.zig` is the sole long-lived owner of captured wire bytes:

- Default capacity: 10,000 exchanges.
- Configurable range: 1–65,536.
- Default maximum captured request: 1 MiB.
- Default maximum captured response: 10 MiB.
- Store owns allocator-duplicated request/response slices.
- A response larger than the capture maximum is truncated in storage, while
  `response_body_size` retains the observed wire size and `response_truncated=true`.
- FIFO eviction destroys owned slices and removes the ID lookup.
- Repeater clones request bytes; it never borrows a slice that eviction can invalidate.
- Export obtains an immutable deep-copy snapshot before writing.

### 3.3 Ownership

| Data | Owner | Lifetime |
|---|---|---|
| Parser slices | `Connection.buf` / connection arena | Current pipeline step only |
| Held request | `InterceptQueue` | Enqueue until forward/drop/disconnect |
| Captured exchange | `SessionStore` | Until store eviction/clear |
| Editable text | Intercept editor or Repeater tab | Until action/tab close |
| Repeater response | Repeater tab | Until next send/tab close |
| Export snapshot | Export job | Until job completes/fails |
| Parsed configuration | `ConfigManager.active` | Until successful replacement |

No long-lived object may retain a parser slice, a pointer into `Connection.buf`, or a
connection arena allocation.

### 3.4 Execution model

- Stage 200 retains the current single coordination loop in `main.zig`.
- All listener sockets remain non-blocking.
- A held connection is parked by disabling read/write interest, not by blocking a
  thread or sleeping.
- Repeater DNS/connect/write/read is advanced by the event loop state machine.
- Export always writes from an immutable snapshot on one owned, joinable export
  worker. It must not hold the session store locked or mutate application widgets.
- TUI rendering and input never call blocking network APIs.

### 3.5 Error policy

- Never use `catch {}`, `catch 0`, or `catch null` for Stage 200 operations.
- Every discarded request, failed send, failed export, invalid command, invalid
  configuration, and truncated capture produces a typed error and a user-visible
  command-dock or telemetry message.
- Destructors are idempotent and every successful allocation has one named owner.
- Unit tests use `std.testing.allocator` and must report zero leaks.

---

## 4. Fixed Limits and Defaults

| Setting | Default | Valid range / behavior |
|---|---:|---|
| Held queue depth | 100 | 1–1024 |
| Intercept timeout | 120 s | 1–3600 s; zero disables timeout only when explicitly configured |
| Configured rules | 0 | Maximum 256; zero means catch all non-CONNECT requests when enabled |
| Rule pattern bytes | 256 | Maximum 512 per pattern |
| Editable request | 1 MiB | Hard maximum |
| Repeater tabs | 8 | Hard maximum 32 |
| Repeater history/tab | 50 | 1–50 |
| Stored exchanges | 10,000 | 1–65,536 |
| Captured request bytes | 1 MiB | Larger request is not editable/repeatable |
| Captured response bytes | 10 MiB | Larger response is stored truncated |
| Command bytes | 512 | Valid UTF-8 |
| Command history | 100 | Oldest evicted first |
| Export path bytes | 4096 | NUL rejected |

---

## 5. Required Implementation Order

Implement in this exact order. Do not start a later item while an earlier item's tests
fail.

1. [201 — Intercept Gate](201_intercept_gate.md)
2. [202 — Insert Mode](202_insert_mode.md)
3. [203 — Request Modification](203_request_modification.md)
4. [204 — Repeater](204_repeater.md)
5. [205 — Action & Command Mode](205_command_mode.md)
6. [206 — Export](206_export.md)
7. [207 — Configuration](207_config.md)
8. [208 — kqueue Backend](208_kqueue_backend.md)

```mermaid
graph LR
    S201[201 Session store + intercept] --> S202[202 Editor]
    S201 --> S203[203 Parse + serialize]
    S202 --> S203
    S201 --> S204[204 Repeater]
    S202 --> S204
    S203 --> S204
    S204 --> S205[205 Commands]
    S201 --> S205
    S201 --> S206[206 Export]
    S205 --> S206
    S205 --> S207[207 Config]
    S201 --> S207
    S201 --> S208[208 Event loop]
    S204 --> S208
```

---

## 6. Sub-Spec Index

| Spec | Deliverables | Required implementation |
|---|---|---|
| [201_intercept_gate.md](201_intercept_gate.md) | 200-01–05 | Session store, request rules, held queue, park/resume, timeout |
| [202_insert_mode.md](202_insert_mode.md) | 200-06 | Gap buffer, canonical text, cursor, viewport, Insert input |
| [203_request_modification.md](203_request_modification.md) | 200-07 | Strict edited-request parser and wire serializer |
| [204_repeater.md](204_repeater.md) | 200-08–11 | Repeater manager, tabs, async jobs, layout, history |
| [205_command_mode.md](205_command_mode.md) | 200-12 | Registry, parser, completion, dispatch, messages |
| [206_export.md](206_export.md) | 200-13–14 | Snapshot, HAR 1.2 and JSONL encoders, atomic files |
| [207_config.md](207_config.md) | 200-15 | TOML subset, schema, validation, startup/reload |
| [208_kqueue_backend.md](208_kqueue_backend.md) | 200-16 | EventLoop API, epoll migration, kqueue backend |

---

## 7. Stage Exit Criteria

- [ ] `zig build test` passes on Linux with `std.testing.allocator`.
- [ ] Cross-compilation for `aarch64-macos` and `x86_64-macos` succeeds.
- [ ] No Stage 200 production path contains silent `catch {}`, `catch 0`, or
  `catch null`.
- [ ] Event-loop ticks remain responsive while requests are held and Repeater waits.
- [ ] Turning interception off drains held requests FIFO through normal forwarding.
- [ ] Queue overflow and timeout use the same tested forward path.
- [ ] Edited requests are either rejected before network I/O or serialized with
  correct framing.
- [ ] Repeater tabs own independent request, response, send state, and history.
- [ ] Action bar, slash suggestions, shortcuts, and command dispatch share one action
  ID per operation.
- [ ] HAR and JSONL fixtures parse and match their documented schemas.
- [ ] Invalid config leaves the previous active config untouched.
- [ ] Linux epoll and macOS kqueue satisfy the same backend tests.
- [ ] Full and compact TUI snapshots match the design reference hierarchy.

---

*Previous: [Stage 100 — MITM & Core TUI](../100_mitm_core_tui/100_mitm_core_tui.md)*  
*Next: [Stage 300 — Fuzzer & Polish](../300_fuzzer_polish/300_fuzzer_polish.md)*
