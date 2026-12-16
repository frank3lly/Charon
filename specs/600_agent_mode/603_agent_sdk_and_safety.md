# Sub-Spec 603 — Agent SDK, Client, and Safety

**Spec ID:** `603_agent_sdk_and_safety`  
**Parent:** [Stage 600](600_agent_mode.md)  
**Deliverable:** 600-03  
**Status:** Required  
**Depends on:** [601](601_control_protocol.md), [602](602_headless_runtime.md)  
**Target files:** `tools/charonctl/*` (new), `examples/agent/*` (new), `docs/agent-mode.md`, `docs/agent-protocol.schema.json`, `src/control/*`, `tests/control/*`

---

## 1. Objective

Make the control protocol pleasant and safe for agents and the humans supervising
them. A command interface is only useful if an agent can discover it, call it, handle
errors, and avoid leaking secrets or issuing destructive commands by accident.

At the end of this sub-spec:

- `charonctl` drives a running Charon from the shell.
- A Python SDK (single file, stdlib only) exposes the same commands and events.
- Examples show capture, inspect, replay, intercept, fuzz, and export.
- Destructive commands require `confirm: true`; the client makes this explicit.
- Secrets are redacted by default; raw bodies are opt-in.
- The socket is local, permissioned, and documented.
- A threat model explains what the control socket can do and what it cannot.

---

## 2. `charonctl`

A small Zig or Python CLI. Python stdlib is acceptable for Stage 600 because it is
the fastest path to an agent-friendly client and does not affect the Charon binary.

### 2.1 Commands

```bash
charonctl status
charonctl proxy start|stop|status
charonctl history list [--limit N] [--method GET] [--host HOST] [--status 200]
charonctl history get ID [--bodies]
charonctl intercept on|off|status
charonctl intercept list
charonctl intercept forward [ID] [--request-file FILE]
charonctl intercept drop [ID]
charonctl repeater list
charonctl repeater new --request-file FILE
charonctl repeater send ID [--request-file FILE] [--wait]
charonctl fuzzer status
charonctl fuzzer configure --attack sniper --position ... --payload-file ...
charonctl fuzzer start|pause|resume|cancel
charonctl fuzzer results [--limit N]
charonctl export har PATH
charonctl export jsonl PATH
charonctl events [--types proxy.*,intercept.*]
charonctl shutdown --confirm
```

Global flags:

```
--socket PATH      default: $XDG_RUNTIME_DIR/charon/charon.sock
--json             output raw JSON (default: human table)
--timeout SEC      command timeout (default 30)
--id ID            request correlation id (default: auto)
```

### 2.2 Behavior

- `charonctl` is a thin protocol client. It does not import Charon modules.
- Human output is a readable table; `--json` is exactly the protocol response.
- `events` streams NDJSON until Ctrl-C; it reconnects with `from_seq` after a drop.
- Non-zero exit codes:

| Code | Meaning |
|---|---|
| 0 | Success |
| 1 | Command error (`ok:false`) |
| 2 | Connection/handshake error |
| 3 | Timeout |
| 4 | Confirmation required / refused |
| 5 | Schema/protocol mismatch |

- `--confirm` is required for destructive commands; without it, the client prints the
  server's `confirmation_required` message and exits 4.
- The client never prints Authorization/Cookie/CA-key values; it prints `[REDACTED]`.

---

## 3. Python SDK

A single-file `examples/agent/charon_client.py` using only the standard library:

```python
from charon_client import CharonClient

with CharonClient(socket_path="/run/user/1000/charon/charon.sock") as c:
    print(c.status())
    c.intercept.enable()
    held = c.intercept.wait_next(timeout=10)
    c.intercept.forward(held["id"])
    tab = c.repeater.create(request="GET / HTTP/1.1\r\nHost: example.com\r\n\r\n")
    result = c.repeater.send(tab["id"], wait=True)
    print(result["response"]["status"])
    print(c.history.list(limit=10))
```

Requirements:

- Context manager connects, sends `hello`, closes on exit.
- Methods map 1:1 to protocol commands; no hidden retries for mutating commands.
- Events are an iterator with reconnect/`from_seq`.
- Errors raise `CharonError(code, message, details)`.
- Redaction is respected; `include_bodies` is explicit.
- The SDK validates responses against the JSON schema (optional, but recommended).
- No external dependencies; documented Python 3.10+.

---

## 4. Examples

`examples/agent/` must contain runnable scripts:

| Example | What it shows |
|---|---|
| `capture.sh` | Start headless, proxy `curl`, list history, export HAR |
| `replay.py` | Find a request, clone to Repeater, modify a header, send, print status |
| `intercept.py` | Hold a request, edit the body, forward it, assert upstream received it |
| `fuzz.py` | Mark positions, run Sniper against a fixture, filter results by 200 |
| `events.py` | Subscribe to `proxy.*`, print a live one-line summary |

Each example must work against the Stage 600 test fixture and be referenced in
`docs/agent-mode.md`.

---

## 5. Safety model

### 5.1 Threat model

The control socket is equivalent to local access to the proxy plaintext. An attacker
with access to the socket can:

- read captured requests/responses (subject to redaction/body opt-in);
- modify and replay requests;
- hold/drop traffic;
- run fuzz attacks;
- shut Charon down;
- read configuration (secrets redacted).

It cannot (in v1):

- read the CA private key;
- execute arbitrary shell commands;
- load plugins (Stage 400);
- connect over the network by default.

### 5.2 Required controls

| Control | Requirement |
|---|---|
| Local-only | Unix socket only; no TCP control in v1 |
| Permissions | Socket `0600`; parent `0700`; refuse world/group-readable |
| Peer check | Optionally verify `SO_PEERCRED` UID matches the process UID |
| Handshake | `hello` required; protocol/version checked |
| Destructive confirm | `history.clear`, `shutdown`, `fuzzer.cancel`, `intercept.forward_all`, overwrite export |
| Redaction | Auth/Cookie/Set-Cookie/CA key never emitted by default |
| Body opt-in | `include_bodies` + config `expose_bodies=true` |
| Limits | Max clients, line size, event backlog, command timeout, rate limit |
| Audit | Optional JSONL audit log of mutating commands (no secrets) |
| Prompt injection | Docs warn that captured traffic is untrusted; no auto-execution from response content |
| Shutdown | Socket unlinked, clients closed, exit code 0 |

### 5.3 Confirmation UX

Server response when confirmation is missing:

```json
{
  "ok": false,
  "error": {
    "code": "confirmation_required",
    "message": "history.clear requires confirm:true",
    "retryable": false,
    "details": {"confirm_field": "confirm"}
  }
}
```

The client must not auto-add `confirm:true`. A human or an explicit policy decides.
Agent frameworks should require an allowlist for destructive commands.

### 5.4 Audit log

Optional `[control] audit = "path"` writes one JSON line per mutating command:

```json
{"ts":"...","client_uid":1000,"cmd":"intercept.forward","id":42,"ok":true}
```

No bodies, headers, tokens, or key material. Rotation is the user's responsibility.
Document that the audit log itself may reveal metadata (hosts, paths, timing).

---

## 6. Documentation

`docs/agent-mode.md` must include:

1. Why use agent mode (no TUI scraping, stable protocol).
2. Quick start: start headless, connect, capture a request, list it.
3. Protocol reference (link to 601 / schema).
4. `charonctl` command reference.
5. Python SDK quick start.
6. Safety: socket permissions, redaction, confirmations, prompt injection.
7. Troubleshooting: socket not found, permission denied, protocol mismatch, stale
   socket, tmux/SSH notes.
8. A complete worked example (capture → inspect → replay → intercept → fuzz → export).
9. Exit codes and log format.

`:docs agent-mode` must render the same content in the Docs tab.

---

## 7. Tests

### 7.1 Client tests

- `charonctl` connects, handshakes, and runs every read-only command.
- `--json` output validates against the schema.
- Destructive command without `--confirm` exits 4 and does not mutate.
- `--confirm` succeeds.
- Event stream reconnects with `from_seq` and reports gaps.
- Redaction: Authorization/Cookie bodies are never printed by default.
- Timeout and protocol mismatch produce the documented exit codes.

### 7.2 SDK tests

- Context manager connects/closes.
- Every command method maps to the right request/response.
- `CharonError` carries code/message/details.
- `include_bodies` is explicit and works only when the server allows it.
- Example scripts run against the fixture.

### 7.3 Safety tests

- Socket is `0600`; a group/world-readable socket is refused at startup.
- A second user cannot connect (if the test environment supports it).
- `shutdown` without confirm is refused; with confirm exits 0.
- Audit log contains no secrets.
- A captured response containing `{"cmd":"shutdown"}` is not executed by anything.

---

## 8. Definition of done

- [ ] `charonctl` implements the command catalog and documented exit codes.
- [ ] The Python SDK is single-file, stdlib-only, and documented.
- [ ] The five examples run against the fixture.
- [ ] Destructive commands require explicit confirmation at both client and server.
- [ ] Socket permissions and peer checks are enforced.
- [ ] Redaction and body opt-in are tested.
- [ ] `docs/agent-mode.md` and `:docs agent-mode` are complete.
- [ ] The acceptance scenario in [600 §8](600_agent_mode.md#8-acceptance-scenario) runs end-to-end.
- [ ] `STATUS.md` records BUG-15 as fixed with evidence.
