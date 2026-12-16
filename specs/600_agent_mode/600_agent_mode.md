# Stage 600 — Agent Mode: Command-Driven Charon

**Phase:** Agent-ready (after Stage 500)  
**Timeline:** Two sprints after Stage 500 is green  
**Status:** Not Started  
**Depends on:** Stage 500 (trunk, build, dock, editors, docs, quality gates)  
**Read first:** [Reality Dashboard](../STATUS.md) · [Human guide](../human.md)

---

## 1. Why this stage exists

The backlog says: *"We need a mode for agents, they need to be able to use Charon on a
command-base matter."*

Today an agent has two bad options:

1. Drive the TUI with synthetic keystrokes and scrape the screen. This is brittle,
   terminal-dependent, and cannot distinguish a redraw from a state change.
2. Import Charon's modules into a custom Zig program. This requires source access and
   bypasses the runtime (proxy loop, session store, intercept queue, repeater client).

Stage 600 gives agents a **first-class command interface**: a headless runtime with a
stable, line-delimited JSON control protocol over a local socket, plus an event stream
for observations. The TUI becomes one client of the same core; an agent is another.

> **The test:** an agent starts Charon headless, subscribes to events, captures a
> request through a fixture proxy, lists it, sends a modified request through Repeater,
> holds and forwards a request through Intercept, starts a Fuzzer attack, exports HAR,
> asserts each result from JSON, and shuts down cleanly — with no terminal, no screen
> scraping, and no source imports.

---

## 2. What this stage is and is not

### 2.1 In scope

- A headless runtime mode (`--headless`) with no raw terminal, alternate screen, or TUI.
- A local control socket with NDJSON request/response and event streams.
- Commands for the workflows that already exist in Stage 300/500: proxy, history,
  intercept, repeater, fuzzer, export, scope, filter, config, shutdown.
- A small `charonctl` client and a Python SDK for agents.
- Security: socket permissions, local-only default, redaction, destructive confirmations.
- Documentation inside `:docs` and `docs/agent-mode.md`.
- Tests that prove an agent can drive the whole loop.

### 2.2 Out of scope

- Remote/multi-user control over the network (v2; requires auth/TLS design).
- A plugin API (Stage 400).
- Replacing the TUI or making the TUI a thin client in this stage (architecturally
  desirable, but Stage 600 only extracts the runtime boundary; the TUI may keep its
  in-process wiring).
- HTTP/2, WebSocket, cookie jar, import, or other Stage 400 features.
- An LLM integration. Charon exposes commands; the agent decides how to use them.

---

## 3. Architecture

### 3.1 Split the runtime from the TUI

Today `src/main.zig` constructs the listener, session store, intercept controller,
event ring, TUI, and the coordination loop in one function. Extract a `CoreRuntime`
that owns the non-TUI state and exposes operations:

```zig
pub const CoreRuntime = struct {
    allocator: std.mem.Allocator,
    config: Config,
    listener: TcpListener,
    session_store: SessionStore,
    intercept: InterceptController,
    repeater: RepeaterManager,
    fuzzer: ?FuzzerController,
    event_ring: RingBuffer(1024),
    scope: Scope,
    // ...
    pub fn start(self: *CoreRuntime) !void;
    pub fn tick(self: *CoreRuntime) !void;
    pub fn shutdown(self: *CoreRuntime, reason: ShutdownReason) !u8;
};
```

The TUI reads the same core state (or a thin adapter). The headless runtime runs
`tick()` in a loop and feeds events to the control server.

```
┌──────────────────────────── Charon process ────────────────────────────┐
│                                                                        │
│  ┌──────────────┐   events   ┌──────────────────┐   JSON    ┌────────┐ │
│  │ Proxy engine │───────────▶│   CoreRuntime    │──────────▶│ Control│ │
│  │ TLS, parser  │◀───────────│ session/intercept│◀──────────│ server │ │
│  └──────────────┘  commands  │ repeater/fuzzer  │  commands └────────┘ │
│                              └──────────────────┘                ▲     │
│                                       │                          │     │
│                                  ┌────▼────┐              Unix socket │
│                                  │   TUI   │              (0600)     │
│                                  └─────────┘                          │
└────────────────────────────────────────────────────────────────────────┘
```

### 3.2 Process modes

| Mode | CLI | Terminal | Control socket | Use |
|---|---|---|---|---|
| Interactive | `charon` | TUI | Off by default | Human |
| Headless | `charon --headless` | None | On | Agent / CI / SSH automation |
| Hybrid | `charon --control` | TUI | On | Human + agent observing |
| Client | `charonctl ...` | None | Connects to a running Charon | Scripting |

Hybrid mode is useful for demos and debugging but must not let an agent steal the
keyboard. Read-only commands are allowed; mutating commands require
`--allow-remote-control` or a config flag. Default: off.

### 3.3 Event flow

The existing event ring is the source of truth. The control server subscribes to a
durable projection:

- `proxy.request` / `proxy.response` — a captured exchange (summary + IDs);
- `intercept.held` / `intercept.resolved` — queue changes;
- `repeater.sent` / `repeater.response` — send lifecycle;
- `fuzzer.progress` / `fuzzer.result` / `fuzzer.done`;
- `config.reloaded`, `shutdown`.

Events have a monotonically increasing `seq` and are replayable from a bounded buffer.
If the client falls behind, the server sends a `events.dropped` notice with the gap;
it never blocks the proxy.

---

## 4. Deliverables

| ID | Deliverable | Spec | Exact outcome |
|---|---|---|---|
| 600-01 | Headless runtime | [602](602_headless_runtime.md) | `charon --headless` runs without a terminal; readiness, logs, shutdown |
| 600-02 | Control protocol | [601](601_control_protocol.md) | NDJSON command/response + event stream over a 0600 Unix socket |
| 600-03 | Agent SDK and safety | [603](603_agent_sdk_and_safety.md) | `charonctl`, Python client, redaction, confirmations, docs, threat model |

---

## 5. Command surface (summary)

The full schema is in [601](601_control_protocol.md). At a glance:

```
status
shutdown
proxy.start / proxy.stop / proxy.status
history.list / history.get / history.clear
intercept.enable / intercept.disable / intercept.status
intercept.list / intercept.get / intercept.forward / intercept.drop / intercept.forward_all
repeater.list / repeater.create / repeater.get / repeater.update / repeater.send / repeater.close
fuzzer.configure / fuzzer.start / fuzzer.pause / fuzzer.resume / fuzzer.cancel
fuzzer.status / fuzzer.results
export.har / export.jsonl
scope.list / scope.add / scope.remove
filter.set / filter.clear
config.get / config.set
events.subscribe / events.unsubscribe
```

Every mutating command returns the new state (or a stable reference) so an agent does
not need a second query. Every destructive command accepts `confirm: true`; without it
the response is `confirmation_required`.

---

## 6. Security model

| Risk | Control |
|---|---|
| Local process snooping | Unix socket mode `0600`; directory `0700` |
| Accidental network exposure | No TCP listener for control in v1; `--control=tcp:...` requires `--allow-remote` and a token (v2) |
| Prompt injection via captured traffic | Agents must treat response bodies as untrusted data; docs and examples say so; no automatic command execution from traffic |
| Secret leakage in logs/events | Redact `Authorization`, `Cookie`, `Set-Cookie`, tokens, and CA key material; bodies are opt-in |
| Destructive commands | `history.clear`, `shutdown`, `fuzzer.cancel`, `intercept.forward_all` require explicit `confirm: true` |
| Denial of service | Max clients, max line size, max event backlog, rate limit per command |
| Wrong socket | PID/instance file plus a `hello` handshake that returns the listen port, version, and instance id |

Charon is a MITM tool; the control socket is equivalent to handing someone the proxy.
Treat it accordingly.

---

## 7. Documentation and UX

- `docs/agent-mode.md` — quick start, protocol, examples, safety.
- `:docs agent-mode` — the same content in the Docs tab.
- `charonctl --help` — human-friendly command map.
- `examples/agent/` — a Python script and a shell script that capture and replay.
- The TUI telemetry shows `HEADLESS` or `CONTROL` when a control client is connected.
- `status` includes `control_clients`, `socket_path`, `instance_id`, `version`, and
  `protocol_version`.

---

## 8. Acceptance scenario

The automated test must:

1. Start a fixture HTTP server.
2. Start `charon --headless --control=unix:/tmp/.../charon.sock --control-token-file ...`.
3. Connect a client; send `hello`; assert protocol version and `status`.
4. Subscribe to events.
5. Send a request through the proxy; assert `proxy.request` and `proxy.response`
   events and `history.list` contains it.
6. `history.get` returns the raw request/response (redacted fields marked).
7. Create a Repeater tab; update the request; send; assert `repeater.response` and the
   response body.
8. `intercept.enable`; send a request; wait for `intercept.held`; `intercept.forward`;
   assert `intercept.resolved`.
9. Configure and start a Sniper attack against the fixture; assert progress and results;
   cancel; assert all workers joined.
10. `export.har`; validate the file.
11. `shutdown confirm:true`; assert exit code 0, socket removed, no temp files.

---

## 9. Exit criteria

- [ ] `charon --headless` runs with no terminal and no TUI escapes.
- [ ] The control socket is created with 0600 permissions and removed on shutdown.
- [ ] `hello`, `status`, `shutdown` and the command catalog work with schema validation.
- [ ] Event subscription delivers proxy/intercept/repeater/fuzzer events with sequence gaps reported.
- [ ] `history`, `intercept`, `repeater`, `fuzzer`, `export`, `scope`, `filter`, `config` commands work.
- [ ] Destructive commands require `confirm: true`.
- [ ] Secrets are redacted by default; raw bodies are opt-in.
- [ ] `charonctl` and the Python example drive the acceptance scenario.
- [ ] `docs/agent-mode.md` and `:docs agent-mode` are in place.
- [ ] The full acceptance test runs in CI.
- [ ] No TUI regression: interactive mode still works and does not create a socket by default.
- [ ] `specs/STATUS.md` records BUG-15 as fixed with evidence.

---

*Next: [601 — Control Protocol](601_control_protocol.md)*
