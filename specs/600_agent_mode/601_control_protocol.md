# Sub-Spec 601 — Agent Control Protocol

**Spec ID:** `601_control_protocol`  
**Parent:** [Stage 600](600_agent_mode.md)  
**Deliverable:** 600-02  
**Status:** Required  
**Depends on:** [602](602_headless_runtime.md)  
**Target files:** `src/control/*` (new), `src/agent/protocol.zig`, `src/agent/schema.zig`, `src/main.zig`, `docs/agent-mode.md`, `tests/control/*`

---

## 1. Objective

Define a stable, machine-readable command interface for Charon. An agent should be
able to discover the state, drive the proxy, and observe events using line-delimited
JSON over a local socket, without knowing Zig, terminal escape sequences, or TUI
layout.

The protocol is intentionally small and boring. It is not a REST API, not gRPC, and
not a plugin ABI. It is newline-delimited JSON with one request per line and one
response per line, plus an event stream.

---

## 2. Transport

| Property | Value |
|---|---|
| Transport | Unix domain socket, `SOCK_STREAM` |
| Default path | `$XDG_RUNTIME_DIR/charon/charon.sock`; fallback `/tmp/charon-$UID/charon.sock` |
| Permissions | socket `0600`; parent directory `0700` |
| Encoding | UTF-8 JSON, one object per line (`\n`), no BOM |
| Max line | 1 MiB request/response; larger is an error and the connection closes |
| Max clients | 8 (configurable; default 4) |
| Concurrency | Multiple clients; commands are serialized through the core runtime |
| Ordering | Responses may be interleaved; `id` correlates them |
| Idle timeout | 300 s; server sends `ping`? No; client may send `ping` |

No TCP control listener in v1. A future TCP mode requires explicit
`--allow-remote-control` plus token authentication and TLS; it is not part of Stage 600.

---

## 3. Connection lifecycle

### 3.1 Hello

The first message from the client must be:

```json
{"id":1,"cmd":"hello","args":{"client":"my-agent","protocol":1}}
```

Server response:

```json
{
  "id": 1,
  "ok": true,
  "result": {
    "protocol": 1,
    "charon_version": "0.1.0",
    "instance_id": "01J...",
    "pid": 12345,
    "listen": "127.0.0.1:8080",
    "socket": "/run/user/1000/charon/charon.sock",
    "features": ["proxy","history","intercept","repeater","fuzzer","export","events"],
    "mode": "headless"
  }
}
```

Rules:

- A command before `hello` returns `error.handshake_required` and closes the connection.
- `protocol` must be `1`; a mismatch returns `error.protocol_mismatch` with the
  supported range.
- `instance_id` is stable for the process lifetime and is included in events.

### 3.2 Shutdown

`shutdown` requires `confirm: true`:

```json
{"id":9,"cmd":"shutdown","args":{"confirm":true}}
```

The server responds with `{"ok":true,"result":{"shutting_down":true}}`, flushes the
event stream, closes client sockets, and performs the ordered teardown from the
shutdown spec. Exit code 0 for a clean request.

### 3.3 Errors and reconnects

- A malformed JSON line returns `error.invalid_json` and keeps the connection open if
  the framing is still valid; an overlong line closes it.
- A command error does not close the connection.
- A client disconnect does not stop Charon.
- On reconnect, the client sends `hello` again and may resume events with
  `events.subscribe {from_seq: N}`.

---

## 4. Message shapes

### 4.1 Request

```json
{
  "id": 42,
  "cmd": "history.list",
  "args": {}
}
```

- `id`: integer or string, unique per connection; echoed in the response.
- `cmd`: dot-separated lowercase command name.
- `args`: object; omitted means `{}`.
- Unknown fields are rejected with `error.unknown_field` unless the command says
  otherwise. This catches agent typos early.

### 4.2 Success response

```json
{"id":42,"ok":true,"result":{...}}
```

### 4.3 Error response

```json
{
  "id": 42,
  "ok": false,
  "error": {
    "code": "not_found",
    "message": "exchange 999 does not exist",
    "retryable": false,
    "details": {}
  }
}
```

Stable error codes:

| Code | Meaning |
|---|---|
| `handshake_required` | Send `hello` first |
| `protocol_mismatch` | Unsupported protocol version |
| `unknown_command` | Command not in the catalog |
| `unknown_field` | Unexpected argument |
| `invalid_argument` | Wrong type/range/format |
| `not_found` | Object ID does not exist |
| `conflict` | State does not allow this operation |
| `confirmation_required` | Destructive command without `confirm: true` |
| `unavailable` | Feature not built/enabled |
| `timeout` | Operation exceeded its deadline |
| `busy` | Another operation is in progress |
| `limit_exceeded` | Queue/backlog/size limit |
| `internal` | Unexpected failure; includes a diagnostic id, not a stack trace |

### 4.4 Events

Events are server-initiated lines with no `id`:

```json
{"event":"proxy.response","seq":1042,"ts":"2026-12-09T20:00:00.123Z","instance_id":"01J...","data":{...}}
```

- `seq` is monotonic per instance and starts at 1.
- The server buffers up to 4096 events. A slow client receives
  `{"event":"events.dropped","from_seq":...,"to_seq":...}` and continues at the newest
  event.
- Subscribe with:

```json
{"id":10,"cmd":"events.subscribe","args":{"types":["proxy.*","intercept.*"],"from_seq":0}}
```

- `types` uses exact names or `prefix.*`; empty means all.
- `events.unsubscribe` removes the subscription.

---

## 5. Command catalog

All commands are synchronous unless noted. "State" results are snapshots, not live
references.

### 5.1 Status and config

| Command | Args | Result |
|---|---|---|
| `status` | none | version, mode, listen, connections, exchange count, intercept state, repeater tabs, fuzzer state, control clients, socket |
| `config.get` | `key?` | full config or one dotted key; secrets redacted |
| `config.set` | `key`, `value` | validated new value; transactional; `conflict` if an active attack prevents it |
| `config.reload` | none | reload from disk; same transactional rules as SIGHUP |
| `ping` | none | `{"pong":true}` |

### 5.2 Proxy and history

| Command | Args | Result |
|---|---|---|
| `proxy.status` | none | listener state, bound address, active connections |
| `proxy.start` | none | starts the listener if stopped |
| `proxy.stop` | none | stops accepting new connections; existing connections drain or close per config |
| `history.list` | `limit` (default 100, max 1000), `offset`, `method?`, `host?`, `status?`, `filter?` | `{total, items:[ExchangeSummary]}` |
| `history.get` | `id`, `include?` (`"bodies"`) | `Exchange` with raw request/response; bodies redacted unless `include:"bodies"` and config allows |
| `history.clear` | `confirm:true` | clears the session store and TUI event list |

`ExchangeSummary`:

```json
{
  "id": 247,
  "seq": 247,
  "ts": "2026-12-09T20:00:00.123Z",
  "method": "POST",
  "scheme": "https",
  "host": "api.target.local",
  "path": "/api/v1/session",
  "status": 401,
  "request_bytes": 412,
  "response_bytes": 347,
  "duration_ms": 83,
  "tls": "1.3",
  "intercepted": false,
  "in_scope": true
}
```

`Exchange` adds `request_raw`, `response_raw` (optional), parsed headers, and tags.
IDs are stable for the process lifetime; after eviction, `not_found`.

### 5.3 Intercept

| Command | Args | Result |
|---|---|---|
| `intercept.enable` | none | `{enabled:true}` |
| `intercept.disable` | `on_disable?` (`"forward"`/`"drop"`) | `{enabled:false, resolved:N}` |
| `intercept.status` | none | enabled, queue length, queue depth, selected |
| `intercept.list` | none | held summaries + selection |
| `intercept.get` | `id` | held exchange + editable request |
| `intercept.forward` | `id?` (default selected), `request?` (edited raw) | resolved exchange summary |
| `intercept.drop` | `id?` | `{dropped:true}` |
| `intercept.forward_all` | `confirm:true` | `{resolved:N}` |

Rules:

- `id` must be in the queue; otherwise `not_found`.
- `forward` with `request` validates the raw request; invalid returns
  `invalid_argument` and leaves the item held.
- `disable` applies the same reset semantics as [506](../500_correction/506_intercept_reset.md).
- Held items have a deadline; auto-forward emits `intercept.resolved` with
  `reason:"timeout"`.

### 5.4 Repeater

| Command | Args | Result |
|---|---|---|
| `repeater.list` | none | tabs: id, name, dirty, history count, last status |
| `repeater.create` | `request?` (raw), `name?` | new tab summary |
| `repeater.get` | `id`, `include?` | tab with request, response, history metadata |
| `repeater.update` | `id`, `request` | validated tab summary; `conflict` if sending |
| `repeater.send` | `id`, `request?`, `timeout_ms?` | `{sent:true, generation, exchange?}`; response arrives as `repeater.response` event if async |
| `repeater.close` | `id`, `confirm?` if dirty | `{closed:true}` |

- `send` is asynchronous by default; `wait_ms` (optional) can wait for completion up
  to the configured timeout. A wait timeout returns `timeout`, not a lost request.
- A send while sending returns `busy`.
- The request is validated exactly like the TUI editor.

### 5.5 Fuzzer

| Command | Args | Result |
|---|---|---|
| `fuzzer.status` | none | state, plan, progress, workers, queued/started/finished/committed, rate |
| `fuzzer.configure` | attack type, positions, payload source, concurrency, delay | validated plan summary |
| `fuzzer.start` | `confirm:true` for >10k requests | `{state:"preparing"}` |
| `fuzzer.pause` | none | `{state:"paused"}` |
| `fuzzer.resume` | none | `{state:"running"}` |
| `fuzzer.cancel` | `confirm:true` | `{state:"cancelling"}` |
| `fuzzer.results` | `limit`, `offset`, `sort?`, `order?` | result page with `total`, `items` |

Events: `fuzzer.progress` (throttled to 4/s), `fuzzer.result` (optional, if subscribed),
`fuzzer.done` with final counters.

### 5.6 Export, scope, filter

| Command | Args | Result |
|---|---|---|
| `export.har` | `path`, `confirm?` if overwrite | `{path, exchanges, bytes, sha256}` |
| `export.jsonl` | `path`, `confirm?` if overwrite | same |
| `scope.list` | none | includes/excludes |
| `scope.add` | `kind` (`include`/`exclude`), `pattern` | updated counts |
| `scope.remove` | `kind`, `pattern` | updated counts |
| `filter.set` | `expression` | compiled summary; view-only |
| `filter.clear` | none | `{cleared:true}` |

Export paths are resolved relative to the process working directory; the response
returns the absolute path. Refuse to write outside an allowed directory if configured.

### 5.7 Events

| Command | Args | Result |
|---|---|---|
| `events.subscribe` | `types?`, `from_seq?` | `{subscribed:true, from_seq}` |
| `events.unsubscribe` | `types?` | `{subscribed:false}` |
| `events.status` | none | subscriptions, buffered range, dropped count |

Event types:

```
proxy.request
proxy.response
intercept.held
intercept.resolved
repeater.sent
repeater.response
fuzzer.progress
fuzzer.result
fuzzer.done
config.reloaded
shutdown
events.dropped
```

Every event has `event`, `seq`, `ts`, `instance_id`, `data`.

---

## 6. Types and redaction

- `ts` is RFC 3339 UTC with milliseconds.
- Byte counts are integers; sizes are not strings.
- Headers are an array of `{name, value}` to preserve duplicates and order.
- `request_raw`/`response_raw` are base64? No: JSON strings with UTF-8 escapes are
  acceptable for text traffic. For binary bodies, use
  `{encoding:"base64", data:"..."}`.
- Redaction defaults:
  - `Authorization`, `Proxy-Authorization`, `Cookie`, `Set-Cookie` values → `[REDACTED]`
  - CA private key material is never exposed
  - body capture is off unless `include:"bodies"` and `config.control.expose_bodies=true`
- Diagnostics include a stable `code`, a human message, and optionally a `log_id`;
  they never include secrets.

---

## 7. Limits and backpressure

| Resource | Limit |
|---|---|
| Request line | 1 MiB |
| Response line | 1 MiB (truncate large pages with `truncated:true`) |
| Clients | 8 |
| Event backlog | 4096 events per client |
| History page | 1000 items |
| Fuzzer result page | 1000 items |
| Command timeout | 30 s default; send/attack overrides |
| Concurrent mutating commands | 1 (others return `busy`) |

Read-only commands may run concurrently with a mutation unless they would observe a
torn state; in that case the core returns a consistent snapshot before/after.

---

## 8. Schema validation

- Publish `docs/agent-protocol.schema.json` (JSON Schema) for requests, responses, and
  events.
- CI validates the schema is self-consistent and that every command has a schema.
- Every example in `docs/agent-mode.md` is validated against the schema.
- Version the protocol with an integer; additive fields are allowed within v1; removing
  or renaming a field requires v2.
- Unknown response fields must be ignored by clients; unknown request fields are
  rejected.

---

## 9. Tests

### 9.1 Protocol unit tests

- Frame splitting: multiple JSON objects in one read, one object split across reads,
  overlong line.
- `hello` required; protocol mismatch; duplicate `id`; unknown command/field.
- Error codes and retryable flags.
- Redaction of Authorization/Cookie; base64 bodies.
- Event sequence monotonicity; `from_seq` replay; dropped notice.
- Backpressure: slow client does not block the proxy.

### 9.2 Integration tests

- Start headless Charon; run the Stage 600 acceptance scenario.
- Kill a client mid-command; server remains healthy.
- Two clients: one read-only, one mutating; `busy` semantics.
- Shutdown with an active fuzzer; workers join; socket removed.
- Reconnect with `from_seq`; no duplicate events.

### 9.3 Compatibility tests

- A Python client using only the schema can drive the whole scenario.
- The `charonctl` client and the Python SDK produce the same commands.
- Interactive TUI mode still works with the same core; no socket by default.

---

## 10. Definition of done

- [ ] Transport, handshake, request/response, and event framing are implemented.
- [ ] The full command catalog is implemented or returns `unavailable` explicitly.
- [ ] Error codes are stable and documented.
- [ ] Redaction, body opt-in, confirmation, and limits are enforced.
- [ ] Event replay and dropped-gap notices work.
- [ ] JSON Schema exists and is validated in CI.
- [ ] An agent can complete the acceptance scenario using only the protocol.
- [ ] `docs/agent-mode.md` contains working examples.
- [ ] No TUI regression; interactive mode does not open a control socket by default.
