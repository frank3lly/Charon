# Sub-Spec 602 — Headless Runtime

**Spec ID:** `602_headless_runtime`  
**Parent:** [Stage 600](600_agent_mode.md)  
**Deliverable:** 600-01  
**Status:** Required  
**Depends on:** [601](601_control_protocol.md) (interface), Stage 500 build/toolchain  
**Target files:** `src/main.zig`, `src/runtime/*` (new), `src/control/*` (new), `src/shutdown.zig`, `src/config/load.zig`, `src/config/model.zig`, `src/config/toml.zig`, `tests/headless/*`

---

## 1. Objective

Run Charon without a terminal. The proxy, session store, intercept queue, repeater,
and fuzzer must work exactly as they do under the TUI, but with no raw mode, no
alternate screen, no cursor queries, and no keyboard loop.

At the end of this sub-spec:

- `charon --headless` starts, prints a machine-readable readiness line, and serves the
  control socket.
- SIGINT/SIGTERM shut down cleanly with a stable exit code.
- Logs go to stderr or a file in a documented format; stdout stays clean for readiness
  or is unused.
- The core runtime is testable without a terminal.
- Interactive mode still works and does not open a control socket by default.

---

## 2. CLI contract

Add flags:

```
--headless                 run without the TUI
--control <PATH|off>       Unix socket path, or "off" (default: XDG runtime path)
--control-mode <ro|rw>     read-only or read-write control (default: rw when headless)
--log-format <text|json>   stderr log format (default: text; json for agents)
--log-level <error|warn|info|debug>  (default: info)
--ready-file <PATH>        write readiness JSON atomically when serving
--exit-after <SECONDS>     optional test/CI self-termination
--allow-remote-control     reserved for v2; must be rejected in v1
```

Behavior:

- `--headless` implies no TUI and no terminal escape output.
- `--headless` without `--control` uses the default socket path.
- `--control off` starts a headless proxy with no control socket (useful for pure
  traffic capture to an export).
- `--control-mode ro` accepts only status/history/events commands; mutations return
  `unavailable`.
- `--allow-remote-control` is rejected with `unsupported` in v1; do not silently accept.
- Invalid combinations return exit code 2 with a readable usage error.

### 2.1 Readiness

When the listener and control socket are ready, write one line to stdout:

```json
{"ready":true,"pid":12345,"listen":"127.0.0.1:8080","socket":"/run/user/1000/charon/charon.sock","protocol":1,"instance_id":"01J..."}
```

If `--ready-file` is set, write the same JSON atomically (`tmp` + rename) and fsync.

Readiness means:

- the TCP listener is bound and accepting;
- the control socket is bound and accepting;
- the core runtime tick loop is running;
- the CA is loaded/generated.

If startup fails, print a JSON error to stderr (or text) and exit 2. Do not write a
partial readiness line.

### 2.2 Logs

- stdout is reserved for readiness/structured results.
- stderr carries logs. `--log-format json` emits one JSON object per line with `ts`,
  `level`, `subsystem`, `message`, and optional safe fields.
- Never log Authorization/Cookie values, request/response bodies by default, CA keys,
  or clipboard data.
- Log file rotation is out of scope; users can redirect stderr.

---

## 3. Runtime split

### 3.1 CoreRuntime

Extract from `src/main.zig` a `CoreRuntime` that owns:

- config + scope + filter;
- TCP listener + proxy pipeline;
- session store + event ring;
- intercept controller;
- repeater manager;
- fuzzer controller;
- CA/cert forge + TLS global init;
- export manager;
- shutdown coordinator.

`CoreRuntime.init(config)`, `start()`, `tick(timeout_ms)`, `shutdown(reason)`.

The tick performs, in order:

1. listener tick + connection processing;
2. intercept timeout sweep;
3. ring drain into the session projection;
4. fuzzer/repeater/decompression service ticks;
5. control server accept/read/command dispatch;
6. event fan-out to subscribed clients;
7. shutdown checks.

The TUI, when present, consumes the same core state and calls `core.tick()` before
rendering. The headless loop is the same minus rendering and input.

### 3.2 Ownership

- `CoreRuntime` owns services; `App` (TUI) holds pointers, not copies.
- No global mutable state; the existing "thread state through module structs" rule
  applies.
- The control server never touches TUI widgets.
- A command that needs a UI-only confirmation is rejected in headless mode with
  `unavailable`; the protocol has its own `confirm:true` for destructive actions.

### 3.3 No terminal assumptions

Headless mode must not:

- call `tcgetattr`/`tcsetattr`;
- write `ESC[?1049h` / `ESC[?25l`;
- read stdin;
- require `$TERM`;
- fail if stdout is a pipe.

Add a test that runs with stdin/stdout/stderr as pipes and a minimal environment.

---

## 4. Main loop and signals

### 4.1 Loop

```zig
while (!shutdown.requested) {
    core.tick(50) catch |err| { log; shutdown.request(.fatal_error); };
}
const code = core.shutdown(reason);
```

- Use a bounded tick timeout so signals and control commands are responsive.
- Do not busy-spin; when there is no work, wait on the event loop with a timeout.
- `--exit-after` requests shutdown at the deadline; useful for CI.

### 4.2 Signals

- SIGINT/SIGTERM: request graceful shutdown, same state machine as the TUI.
- SIGHUP: reload config transactionally; emit `config.reloaded` or an error event.
- SIGPIPE: ignore; writes to a closed control client must not kill the process.
- SIGWINCH: ignored in headless mode.
- Second signal: force the connection grace to zero, still run teardown.

### 4.3 Exit codes

| Code | Meaning |
|---|---|
| 0 | Clean shutdown (user, SIGINT/SIGTERM, control `shutdown`) |
| 1 | Runtime failure (listener died, fatal service error) |
| 2 | CLI/config/startup error |
| 3 | Control socket bind/permission error |
| 4 | CA/certificate startup failure |

Document the codes in `charon --help` and `docs/agent-mode.md`.

---

## 5. Control socket lifecycle

- Create the parent directory `0700` if missing.
- Refuse to reuse an existing socket unless it is stale; if another Charon responds to
  a handshake, fail with `already_running` and print the instance id/pid.
- Bind with `0600`.
- On shutdown: stop accepting, close clients, unlink the socket, remove the PID/instance
  file, fsync the parent directory if practical.
- On crash: stale socket is detected by connect + handshake timeout; do not delete a
  live socket.

Default paths:

```
$XDG_RUNTIME_DIR/charon/charon.sock
else /tmp/charon-$UID/charon.sock
```

If `XDG_RUNTIME_DIR` is unset/invalid, use the fallback and log a warning.

---

## 6. Configuration

Add `[control]`:

```toml
[control]
enabled = false          # interactive default; headless implies true unless --control off
socket = ""              # empty = default path
mode = "rw"              # "ro" | "rw"
max_clients = 4
max_line_bytes = 1048576
event_backlog = 4096
expose_bodies = false
confirm_destructive = true
```

CLI overrides config. `--headless` sets `enabled=true` unless `--control off`.

Validation:

- mode must be `ro`/`rw`;
- max clients 1..8;
- max line 4 KiB..1 MiB;
- event backlog 128..4096;
- socket path length and directory permissions are checked at startup.

---

## 7. Tests

### 7.1 Startup/shutdown

- `--headless` with pipes for stdin/stdout/stderr starts and writes readiness.
- Missing CA generates one with correct permissions; corrupt CA exits 4.
- Port already in use exits 2 with a clear message.
- Socket directory not writable exits 3.
- Existing live socket exits 3 with `already_running`.
- SIGTERM exits 0; socket removed; no temp files; no leaked allocations.
- `--exit-after 1` exits 0.

### 7.2 Runtime

- Plain HTTP request works through the headless proxy.
- HTTPS CONNECT works with a test CA.
- Intercept hold/forward/drop works via the control client.
- Repeater send works via the control client.
- Fuzzer start/pause/cancel works; workers join.
- History and events match the TUI's view for the same fixture.

### 7.3 No-terminal guarantee

Run with:

```bash
env -i HOME=/tmp/charon-home PATH=/usr/bin:/bin \
  ./zig-out/bin/charon --headless --control off --exit-after 1 \
  </dev/null >/tmp/out.json 2>/tmp/err.log
```

Assert:

- exit 0;
- `/tmp/out.json` has one readiness line (or is empty with `--control off`? define);
- `/tmp/err.log` has no ANSI escape (`grep -P '\x1b'` finds nothing);
- no `tcgetattr` failure.

### 7.4 TUI regression

- `charon` with a PTY still renders the TUI.
- Interactive mode does not create a control socket by default.
- `charon --control` starts both; read-only clients cannot mutate.

---

## 8. Definition of done

- [ ] `--headless` runs with no terminal and no TUI escapes.
- [ ] Readiness line/file is emitted only after listener + socket + runtime are ready.
- [ ] Logs are structured, redacted, and on stderr/file.
- [ ] CoreRuntime is separate from the TUI and shared by both modes.
- [ ] Signals produce the documented exit codes and ordered teardown.
- [ ] Socket permissions/lifecycle/stale-socket handling are correct.
- [ ] `[control]` config is parsed, validated, and reloadable.
- [ ] Headless proxy, intercept, repeater, and fuzzer work against fixtures.
- [ ] Interactive mode is not regressed and does not open a socket by default.
- [ ] Tests run in CI with pipes and a minimal environment.
