# Charon — A Human's Guide to the Ferryman

> **Charon** (Χάρων) is the ferryman who carries souls across the river Styx.
> This Charon carries HTTP traffic across your terminal.
>
> This guide is the map I wish you had three stages ago. Read it once and the repo
> stops being a pile of files. Read it twice and you can explain it to someone else.

---

## 0. How to read this guide

You do not need to read all of it in one sitting. Pick a path:

| Time | Read | You will be able to… |
|---|---|---|
| 10 minutes | §1, §2, §3 | Explain what Charon is and why the repo feels confusing |
| 45 minutes | §1–§8 | Understand the architecture and every major bug |
| 2 hours | §1–§12 | Run it, navigate it, and give an agent a safe task |
| Reference | §13–§15 | Look up a concept, a term, or a resource |

**Legend used throughout:**

- ✅ **Real** — implemented and usable today.
- 🟡 **Partial** — works, but has known gaps listed in the specs.
- 🔴 **Placeholder / broken** — visible in the UI but not real yet.
- 🧭 **Recovery** — fixed by Stage 500/600, not yet in the app.

The one-sentence truth:

> **Update (Stage 500, in progress):** `main` is now the working application. The
> stage branches were merged and tagged, the map is committed, the build is pinned to
> Zig 0.14.0, the test suite runs in ~30 seconds, and the worst interaction bugs
> (dock flicker, Ctrl+Enter, editor motions, intercept toggle, `:docs`) are fixed.
> What remains — Proxy detail bytes, themes, Dashboard/Settings, async DNS, golden
> frames — is listed with evidence in [`STATUS.md §4`](STATUS.md#4-defect-ledger).

The pre-recovery truth, kept for context:

> **The app was real, but it lived on an unmerged branch; the specs were real, but
> they were never committed; and the UI drifted from the reference because nothing
> forced the two to agree.**

Everything else in this guide is detail.

---

## 1. What Charon is

Charon is a **terminal HTTP/HTTPS intercepting proxy** written in Zig. It sits between
a client (browser, `curl`, a mobile app) and a server, lets the traffic pass through,
and shows you what crossed the river.

It is aimed at the same jobs as Burp Suite's Proxy, Repeater, and Intruder, but as a
single keyboard-driven terminal program:

| Job | Burp | Charon |
|---|---|---|
| Watch HTTP traffic | Proxy history | Proxy workspace |
| Pause and edit a request | Intercept | Intercept mode |
| Re-send a modified request | Repeater | Repeater tabs |
| Try many payloads | Intruder | Fuzzer |
| Run over SSH | No | Yes |
| Start fast, use little memory | Not really | The goal |

### What it is not (yet)

- Not a finished Burp clone. Stage 400 features (Pitchfork, Cluster Bomb, diff,
  cookies, import, plugins, HTTP/2) are **not** implemented.
- Not a static single binary today. The app links OpenSSL dynamically.
- Not browser-friendly on every terminal until the keyboard-protocol work in Stage 500.
- Not trustworthy as a "done" project until Stage 500's build and test gates exist.

That is not a criticism of the idea. It is the difference between a promising app and
a product. Stage 500 is how we close it.

---

## 2. The 60-second tour

```
   ┌──────────────┐        ┌─────────────────────────────┐        ┌──────────────┐
   │   Browser    │  HTTP  │          CHARON             │  HTTP  │   Upstream   │
   │   or curl    │───────▶│  listener → parser → proxy  │───────▶│    server    │
   │              │◀───────│  events → session → TUI     │◀───────│              │
   └──────────────┘        └─────────────────────────────┘        └──────────────┘
                                   │
                                   ├─ Proxy history (what crossed)
                                   ├─ Intercept queue (what is waiting)
                                   ├─ Repeater tabs (what you re-send)
                                   └─ Fuzzer jobs (what you try in bulk)
```

There are five main workspaces:

1. **Dashboard** 🟡 — session metrics (placeholder today).
2. **Proxy** ✅ — history plus request/response detail.
3. **Repeater** ✅ — edit and re-send one request.
4. **Fuzzer** ✅ — mark positions and run payloads.
5. **Settings** 🟡 — today mostly a scope viewer; Stage 500 makes it real.

Three workflows cover 90% of use:

1. **Inspect:** configure your client to use `127.0.0.1:8080`, browse, read the history.
2. **Intercept:** enable `/intercept`, edit a held request, forward or drop it.
3. **Replay:** clone a request to Repeater, change it, send it, read the response.

If you only remember five things:

1. ~~The app is on `300_fuzzer_polish`, not `main`.~~ **Fixed:** `main` is the app;
   the old branch is tag `stage-300`.
2. The specs are in `specs/` and are the source of intent.
3. The reference design is `desing-reference/charon-tui-proposal.html`.
4. Zig **0.14.0** is the toolchain; `zig build` on `main` is not the app.
5. Stage 500 is the recovery plan; `specs/STATUS.md` is the truth dashboard.

---

## 3. The honest map of the repo

### 3.1 The trunk is a decoy

> **Update:** Stage 501 fixed this on 2026-12-16. `main` now contains the full
> Stage 000–300 application; the branch chain was merged, tagged
> (`stage-000` … `stage-300`), and deleted. This section stays as history.

Before the recovery, `main` contained five files:

```
.gitignore
build.zig
build.zig.zon
src/main.zig      (24 lines)
src/root.zig      (18 lines)
```

The working app is a **linear chain of stage branches**:

```
main (stub)
 └─ feature/100_foundation     ← Stage 000: plaintext proxy, parser, event ring, minimal TUI
     └─ 100_mitm_core_tui      ← Stage 100: TLS MITM, CA, cert forge, shell, search
         └─ 200_intercept_repeater ← Stage 200: intercept, Repeater, config, export
             └─ 300_fuzzer_polish  ← Stage 300: Fuzzer, themes, highlighting, help, shutdown
```

The chain is clean: each branch is an ancestor of the next, and `300` contains all
prior code. There are **no merge commits**. This is good news: recovering the trunk is
a fast-forward, not an archaeology project.

**What to run today:** `git switch main`. That is the app. (Before Stage 501 it was
`git switch 300_fuzzer_polish` — that branch is now tag `stage-300`.)

### 3.2 The map was ignored

> **Update:** the map is committed now — `specs/`, `docs/`, the design reference,
> and the agent skill are tracked on `main`, and `.gitignore` no longer hides them.
> This section stays as history.

Until the recovery pass, `.gitignore` ended with:

```
specs
docs
doc.zig
```

So the specs, the man page, the networking guide, and the design work were **not in
git**. `git ls-files specs` returned nothing. A clean clone had no map. This is the
single biggest process failure in the project.

The recovery work has now **unignored** `specs/`, `docs/`, and the design reference in
the working tree. They are still untracked until you run `git add specs docs
desing-reference .agents README.md` and commit. Do that before anything else. Do not
run `git clean -fdx` until the commit exists.

### 3.3 The status lines lie

| Stage | Document says | Reality |
|---|---|---|
| 000 Foundation | Completed | Implemented on a branch, unmerged; 0/8 exit criteria checked |
| 100 MITM & Core TUI | Not Started | Implemented on a branch; sub-specs 59/59 checked, stage exit 2/12 |
| 200 Intercept & Repeater | Not Started | Implemented on a branch; 0/13 exit criteria checked |
| 300 Fuzzer & Polish | Not Started | Implemented on a branch; 0/15 exit criteria checked, known defects |
| 400 Advanced Ecosystem | Not Started | Correct: no code |
| 500 Corrective Recovery | This plan | Active |
| 600 Agent Mode | This plan | Planned after 500 |

Why this happened: because `specs/` was ignored, no commit could ever update the
status. The branches moved; the map did not.

### 3.4 The toolchain is split three ways

| Thing | Version |
|---|---|
| Specs and branch 300 | Zig 0.14.0 |
| `main` (`build.zig.zon`) | Zig 0.16.0 template |
| Installed system default | Zig 0.17.0 |
| Available local toolchain | `~/.zvm/0.14.0/zig` |

`main` mixes a 0.16/0.17 project template with a build script that uses `b.args`,
removed in 0.17. The result: `zig build` on `main` fails immediately. Branch 300 is the
one that matches the specs.

Stage 502 pins **0.14.0** and makes that the only supported version. A 0.17 migration
is a separate project, not something to smuggle into a bug-fix stage.

### 3.5 The design reference is not in the trunk

The visual source of truth is:

- `desing-reference/charon-tui-proposal.html` (yes, "desing" is misspelled; keep it
  for now so links don't break)
- `.agents/skills/charon-tui-design/SKILL.md`

Both exist on branch 300, not on `main`. That is why "it doesn't look like the
reference": the reference was never in the same checkout as the trunk. Stage 501
restores it.

---

## 4. The big picture

```
┌────────────────────────────── CHARON PROCESS ──────────────────────────────┐
│                                                                            │
│  ┌─────────────┐   bytes   ┌─────────────┐   events   ┌─────────────────┐  │
│  │ TCP listener│──────────▶│ HTTP parser │───────────▶│  Event ring     │  │
│  │ epoll/kqueue│           │ zero-copy   │            │  (MPSC, 1024)   │  │
│  └──────┬──────┘           └──────┬──────┘            └────────┬────────┘  │
│         │                         │                            │           │
│         │ CONNECT                 │ request/response           │ drain     │
│         ▼                         ▼                            ▼           │
│  ┌─────────────┐           ┌─────────────┐            ┌─────────────────┐  │
│  │ TLS MITM    │           │ Proxy       │            │ Session store   │  │
│  │ CA + forge  │           │ pipeline    │───────────▶│ bounded history │  │
│  │ SNI         │           │ upstream    │            └────────┬────────┘  │
│  └─────────────┘           └──────┬──────┘                     │           │
│                                   │                            ▼           │
│                            ┌──────▼──────┐            ┌─────────────────┐  │
│                            │ Intercept   │            │  TUI (App)      │  │
│                            │ queue/rules │            │  shell + views  │  │
│                            └──────┬──────┘            └────────┬────────┘  │
│                                   │                            │           │
│                            ┌──────▼──────┐            ┌────────▼────────┐  │
│                            │ Repeater    │            │ Command dock    │  │
│                            │ Fuzzer      │            │ Editor / viewer │  │
│                            └─────────────┘            └─────────────────┘  │
└────────────────────────────────────────────────────────────────────────────┘
```

### 4.1 Modules and where to find them

| Module | Job | Key files | Stage |
|---|---|---|---|
| **net** | Sockets, epoll/kqueue, connection state machine | `src/net/listener.zig`, `connection.zig`, `upstream.zig`, `event_loop.zig` | 000/200 |
| **http** | Zero-copy request/response parsing, serialization | `src/http/request_parser.zig`, `response_parser.zig`, `types.zig` | 000/200 |
| **proxy** | Forwarding, CONNECT, intercept integration | `src/proxy/pipeline.zig`, `connect.zig` | 000/100 |
| **crypto** | Root CA, DER builder, certificate forge, LRU | `src/crypto/ca.zig`, `der.zig`, `forge.zig`, `lru.zig` | 100 |
| **tls** | SNI extraction, TLS engine, streams | `src/tls/sni.zig`, `engine.zig`, `stream.zig` | 100 |
| **event** | Event struct and MPSC ring buffer | `src/event/event.zig`, `ring_buffer.zig` | 000 |
| **session** | Bounded exchange store | `src/session/store.zig`, `exchange.zig` | 200 |
| **intercept** | Rules, queue, forward/drop | `src/intercept/controller.zig`, `rule.zig`, `queue.zig` | 200 |
| **repeater** | Tabs, editor, client, resolver, response parser | `src/repeater/manager.zig`, `client.zig`, `resolver.zig` | 200 |
| **fuzzer** | Positions, payloads, attack engine, results | `src/fuzzer/*` | 300 |
| **tui** | Shell, layout, panes, dock, editors, views | `src/tui/*` | 000–300 |
| **config** | TOML, CLI, validation, reload | `src/config/*` | 200 |
| **help** | In-app topics and validation | `src/help/*` | 300 |
| **shutdown** | Signals and ordered teardown | `src/shutdown.zig` | 300 |

### 4.2 The event bus

The proxy engine produces an `Event` for every exchange. The TUI consumes it. The bus
is a bounded ring buffer: when it is full, the oldest event is overwritten. That keeps
memory bounded, but it also means the TUI can miss events under load; Stage 510 makes
the drop visible and reconciles the TUI list with the session store.

The event is a **summary** (method, host, path, status, sizes, duration). The full
request/response bytes live in the session store. This distinction matters: the TUI
history row comes from the event; the detail pane must come from the store. Today the
Proxy detail pane ignores the store and prints a synthetic summary. That is one reason
it doesn't look like the reference; Stage 503 fixes it.

### 4.3 The TUI is a pure-ish function of state

`App` holds the state (events, selection, focus, mode, dock, editors). `view.zig`
renders a frame from that state. `main.zig` ticks the network, drains events, reads a
key, and draws. The renderer is not supposed to do I/O. In practice, several shortcuts
break that rule (synchronous DNS, catch-all errors); Stage 510 cleans up the worst.

---

## 5. A packet's journey

### 5.1 Plain HTTP

1. Your client connects to `127.0.0.1:8080` and sends:
   ```
   GET http://example.com/index.html HTTP/1.1
   Host: example.com
   ```
2. The listener accepts the connection and peeks at the bytes.
3. The request parser records slices into the receive buffer: method `GET`, target,
   headers, body. No copying.
4. The proxy pipeline extracts the host and port, applies scope, allocates an exchange
   ID, stores the exchange, and publishes a request event.
5. If intercept is enabled and the request matches a rule, the connection is parked
   and an `intercept.held` event is published. Otherwise…
6. DNS resolves the upstream (today synchronously, which can freeze the UI; Stage 510
   fixes it), a nonblocking socket connects, the request is rewritten to origin-form,
   proxy headers are stripped, and the bytes are sent.
7. The upstream response is read, parsed, stored, and published as a response event.
8. The response is forwarded to the client.
9. The TUI drains the events and shows the row; the detail panes should show the
   captured bytes (today they don't; Stage 503).

```
client ──▶ listener ──▶ parser ──▶ pipeline ──▶ upstream
                                      │
                                      ├──▶ session store (bytes)
                                      └──▶ event ring (summary) ──▶ TUI
```

### 5.2 HTTPS and the MITM trick

HTTPS is encrypted, so a normal proxy sees gibberish. Charon performs a **cooperative
MITM**:

1. The client sends `CONNECT example.com:443`.
2. Charon replies `200 Connection Established`.
3. The client starts a TLS handshake. Charon reads the `ClientHello` and extracts the
   **SNI** (the hostname).
4. Charon forges a certificate for `example.com`, signed by **Charon's Root CA**,
   which you installed in your trust store.
5. The client completes TLS with Charon, believing it is talking to `example.com`.
6. Charon opens its own TLS connection to the real `example.com`, verifies the real
   certificate, and now sits between two decrypted streams.
7. HTTP flows through the normal parser/pipeline, but the bytes are now readable.

```
client ⟷ TLS ⟷ Charon ⟷ TLS ⟷ upstream
              (forged cert)   (real cert)
```

The root CA lives at `~/.config/charon/ca/`:

- `cert.pem` — public certificate, safe to install/trust
- `charon.key` — private key, **never share it**

This is the same technique Burp and mitmproxy use. It is ethical only because you
explicitly trust the CA and control the machine. Remove the CA from your trust store
when you are done testing.

### 5.3 Intercept

When intercept is on and a request matches a rule:

1. The connection is parked; the request is queued.
2. The Proxy workspace shows `INTERCEPT`, the queue depth, and the held request.
3. You can edit the request in Insert mode, forward it, drop it, or open it in
   Repeater.
4. Forward resumes the connection; drop returns a 502.
5. The queue has a deadline; expired requests auto-forward.

Today, the toggle leaves stale UI state, rules are not installed, and held connections
die at 30 s before the 120 s intercept timeout. Stage 506/510 fix those.

### 5.4 Repeater

1. A captured request is cloned into a Repeater tab.
2. The request editor is a real gap-buffer document with an HTTP-aware syntax highlighter.
3. Send validates and serializes the edited request, resolves the host off-thread, and
   drives a nonblocking client (HTTP or TLS).
4. The response is parsed and shown; history keeps previous sends.

Today, `Ctrl+Enter` is not detectable from a real keyboard, the editor lacks most
Normal-mode motions, and HTTPS captures can replay as plaintext. Stage 505/510 fix
those.

### 5.5 Fuzzer

1. Clone a request into the Fuzzer template.
2. Wrap variable parts with `§…§`.
3. Choose Sniper (one position at a time) or Battering Ram (all positions with the
   same payload).
4. Choose a wordlist, numeric range, or charset.
5. The dispatcher runs N workers with a global delay, a job queue, and per-worker
   result rings.
6. Results are written to a disk ledger and virtualized in the TUI, so millions of
   rows don't have to fit in memory.

This is the most ambitious part of Stage 300 and it is largely real. It is also the
part with the least real end-to-end testing; Stage 508 fixes that.

---

## 6. The five-row stage (the TUI)

The reference defines a terminal-cell shell, not a web page:

```
┌ CHARON ─ 1 Dashboard │ 2 Proxy │ 3 Repeater 1 │ 4 Fuzzer │ 5 Settings ─ ● LISTENING :8080 ┐
├ PROXY ─ Intercept: off [/intercept] ─ Find ─ Filter ─ Scope ────────────────────────────────┤
│ 1 HISTORY  247 events             │ 2 REQUEST                                                │
│ #   METHOD  HOST         STATUS   │ GET /index.html HTTP/1.1                                 │
│ 245 GET     cdn.local    200      │ Host: cdn.local                                          │
│ 246 POST    api.local    401      ├──────────────────────────────────────────────────────────┤
│ 247 GET     api.local    200      │ 3 RESPONSE                                               │
│                                   │ HTTP/1.1 200 OK                                          │
├ NORMAL │ Workspace Proxy │ Events 247 │ Status 200 │ Size 347 B │ Time 83 ms │ Pane History ┤
│ › Type / for workspace actions or : for global commands        / contextual · : global · Esc │
└──────────────────────────────────────────────────────────────────────────────────────────────┘
```

### 6.1 The five regions

1. **Module bar** — brand, numbered workspaces, listener state.
2. **Contextual action bar** — workspace actions. **Stage 500 makes this off by
   default**, configurable with `ui.action_bar = true`.
3. **Workspace** — the active view.
4. **Telemetry bar** — mode, workspace, counts, HTTP metadata, active pane. Never
   accepts typing.
5. **Command dock** — idle `›`, `/` for workspace actions, `:` for global commands.
   Suggestions expand upward.

### 6.2 Modes

```
                 /                :
   ┌─────────┐ ─────▶ ┌────────┐ ─────▶ ┌─────────┐
   │ NORMAL  │        │ ACTION │        │ COMMAND │
   └────┬────┘ ◀───── └────────┘ ◀───── └─────────┘
        │ Esc / execute      Esc / execute
        │
        ├── e / i ──▶ INSERT ── Esc ──▶ NORMAL
        ├── v / V ──▶ VISUAL ── Esc / y ──▶ NORMAL
        ├── held request focused ──▶ INTERCEPT
        └── network action ──▶ WAIT ── completion ──▶ NORMAL
```

Stage 505 makes `INTERCEPT` a real input mode (today it is a dead end except for Esc).

### 6.3 Focus

The reference shows focus with a brighter border and a highlighted header. The
implementation added a literal `FOCUS` text badge instead. The backlog says remove it
and use pane/workspace rectangle highlighting. Stage 503 does:

- default `ui.focus_style = "border"` (no `FOCUS` text);
- focused border `accent_strong`, inactive `border`;
- focused header `surface_active`;
- active tab background + underline;
- optional `"label"` or `"both"` for accessibility/debugging.

### 6.4 Keybindings (current, with Stage 500 changes noted)

| Key | Current | After Stage 500 |
|---|---|---|
| `1`–`5` | Switch workspace | Same |
| `j`/`k` | Move list / scroll | In an editor, move lines; in a list, move rows |
| `h`/`l` | Focus left/right | In an editor, move characters; use `Ctrl-w h/l` for focus |
| `gg`/`G` | List top/bottom | Context-sensitive: editor buffer top/bottom |
| `w`/`b`/`e` | Word motions in text panes | Full word motions in all editors |
| `0`/`^`/`$` | Line motions | Same |
| `Tab`/`Shift-Tab` | Cycle panes | Same; also cycles dock suggestions when open |
| `Ctrl-w h/j/k/l` | Focus pane | Same |
| `i`/`e` | Enter Insert | `i/a/I/A/o/O` enter Insert in editors |
| `x` | Toggle intercept | Delete character in editors; `/intercept` toggles |
| `v`/`V` | Visual mode | Same, with visible selections in viewers |
| `/` | Action dock | Same, flicker-free |
| `:` | Command dock | Same, Neovim-style completion |
| `Ctrl+Enter` | Advertised send, doesn't work | Works with enhanced keys; `Ctrl-S`/`Alt+Enter` fallback |
| `Ctrl-c` | Quit | Same |
| `q` | Not mapped | Quits on the below-minimum screen; closes context |

### 6.5 Commands you will actually use

| Command | What it does |
|---|---|
| `/intercept` | Toggle interception |
| `/forward`, `/drop`, `/forward-all` | Resolve held requests |
| `/repeater` | Clone the selected request to Repeater |
| `/send` | Send the current Repeater request |
| `/new` | New Repeater tab |
| `/find <query>` | Search the focused pane |
| `/filter <expr>` | Filter Proxy history (view-only) |
| `:q` / `:quit` | Quit |
| `:clear` | Clear captured history (confirmation) |
| `:theme <name>` | Switch theme |
| `:export har <path>` / `:export jsonl <path>` | Export |
| `:help [topic]` | Quick help overlay |
| `:docs` 🧭 | Full Docs tab (Stage 507) |
| `:set <key> <value>` | Runtime config |
| `:scope add/remove/list` | Capture scope |

---

## 7. The stage saga

Think of the project as a serial novel. Each stage was supposed to end with a
demo-able app; each branch contains the work; none of them were merged.

### Stage 000 — Foundation ✅

**Promise:** plaintext HTTP proxy, zero-copy parser, event ring, minimal TUI.

**Reality:** implemented. The parser, ring buffer, connection state machine, and TUI
exist. The stage says "Completed" but its exit criteria were never checked; that is a
process lie, not a code lie. Read the story:
[`000_foundation/GUIDE.md`](000_foundation/GUIDE.md).

### Stage 100 — MITM and the shell ✅/🟡

**Promise:** root CA, certificate forge, SNI, TLS termination, CONNECT handler, the
five-row shell, search.

**Reality:** implemented, including a real MITM pipeline. The shell has the five rows,
but the visual details drifted (action bar always on, `FOCUS` text, theme manager not
wired). Search only works for Proxy history. Read the story:
[`100_mitm_core_tui/GUIDE.md`](100_mitm_core_tui/GUIDE.md).

### Stage 200 — Intercept and Repeater ✅/🟡

**Promise:** intercept gate, insert editing, request modification, Repeater tabs,
command dock, export, config, kqueue.

**Reality:** implemented in large part. The dock has a serious frame-composition bug;
intercept rules are not installed; Repeater can downgrade HTTPS to HTTP; config values
are often parsed but not applied. Stage 500 is where these become real.

### Stage 300 — Fuzzer and polish 🟡

**Promise:** Sniper/Battering Ram, payload sources, concurrent dispatcher, results,
visual mode, highlighting, themes, decompression, filtering, scope, help, shutdown.

**Reality:** the fuzzer engine and result ledger are substantial. The theming is not
connected to rendering; the "acceptance" test is synthetic; the build depends on an
ignored man page; the full test suite can hang. It is the most impressive branch and
the one with the most hidden debt.

### Stage 400 — Advanced ecosystem 🔴

**Promise:** Pitchfork, Cluster Bomb, grep/extract, diff, cookies, import, plugins,
HTTP/2, Windows, keybindings, release engineering.

**Reality:** spec only. Do not start this until Stage 500 is green.

### Stage 500 — Corrective recovery 🧭

This is the stage you asked for: truth, trunk, build, design fidelity, dock, editors,
intercept reset, docs, search/visual, core data-path correctness, and quality gates.
It is not a rewrite; it is the integration and correction pass that should have
happened between each stage.

### Stage 600 — Agent mode 🧭

A headless runtime plus a line-delimited JSON control protocol over a local socket, a
`charonctl` CLI, and a Python SDK. Agents stop scraping the TUI and start issuing
commands.

---

## 8. The rogues' gallery: why it feels broken

These are the actual causes behind the vague "too many bugs" feeling. Each one has a
spec and a regression test in Stage 500.

### 8.1 The app is on the wrong branch

You open the repo, run `zig build`, and get a compiler error from a 16/17 template.
That is not Charon. The app is on `300_fuzzer_polish`. Stage 501 fixes the trunk.

### 8.2 The specs were never committed

`.gitignore` hides `specs` and `docs`. Statuses can't be updated, agents can't read the
map, and `git clean` can erase it. Stage 501 unignores and commits them.

### 8.3 The clean build is broken

Branch 300 installs `docs/charon.1`, but `docs/` is ignored and the file is not in the
branch. On your machine it may work because an ignored copy is sitting there; on a
clean clone it fails. Stage 502 commits the file and adds an early check.

### 8.4 The test suite can hang

`zig build test` was observed running for over 30 minutes with idle test processes.
There is no timeout in CI. A hanging suite is not a gate. Stage 502 splits tests and
adds deadlines; Stage 508 makes CI enforce them.

### 8.5 The command dock erases itself

The renderer draws the frame, then draws suggestions with absolute cursor moves, then
writes `ESC[J` to clear "stale" content. That clear starts at the top suggestion row
and wipes the dock. Every redraw repeats it, so the input line flickers and disappears.
The fix is to composite suggestions into the frame before the single flush. Stage 504.

### 8.6 Ctrl+Enter is physically hard

Enter is byte `0x0D`. Legacy terminals send the same byte for Ctrl+Enter; the modifier
is lost. The code checks for a Ctrl+Enter event that the parser can never produce, and
it doesn't parse kitty/xterm enhanced sequences. Stage 505 enables the protocols and
provides `Ctrl-S`/`Alt+Enter` fallbacks.

### 8.7 Vim motions live in the editor, not in the routing

The editor core can move by word/line and delete ranges. But the application maps
`j`/`k` to list navigation, `h`/`l` to pane focus, and `x` to intercept toggle before
the editor sees them. The Repeater editor therefore feels like a text box with Insert
mode, not Vim. Stage 505 routes Normal-mode keys to the focused editor and resolves
the conflicts.

### 8.8 The visual contract was not enforced

The reference is precise. The implementation has an always-on action bar, literal
`FOCUS` badges, missing borders, a hardcoded 100-column breakpoint, an unwired theme
manager, a placeholder Dashboard, a fake Settings nav, and synthetic Proxy detail
panes. There was no golden-frame test to catch any of it. Stage 503.

### 8.9 The core data path has real bugs

Not everything is cosmetic:

- proxy DNS runs on the UI thread and freezes input;
- the 64 KiB receive buffer contradicts 1 MiB/10 MiB config limits;
- HEAD responses can hang;
- CONNECT and HTTP events can collide on the same numeric ID;
- the TUI history is unbounded while the session store evicts;
- `[[intercept.rules]]` is parsed but never installed;
- held connections expire at 30 s before the 120 s intercept timeout;
- SIGHUP reloads defaults, not the file;
- HTTPS Repeater captures replay as plaintext.

Stage 510. This is the least glamorous and most important sub-spec.

### 8.10 The acceptance test is not acceptance

`tests/integration/stage300.zig` is named "comprehensive end-to-end scenario" but
creates synthetic records instead of starting a server, proxy, TLS session, or attack.
It gives false confidence. Stage 508 replaces it with a real fixture-driven scenario.

### The pattern

None of this is because the authors were careless. It is **integration debt**: each
stage was built in isolation, against a spec that was not versioned, and merged into a
branch nobody used as the trunk. The bugs are the tax on that isolation. Stage 500 is
how we pay it down.

---

## 9. The recovery plan

### 9.1 The two corrective stages

```
Stage 500 — Recovery (human app)
  501  Truth and trunk
  502  Build and toolchain
  503  Design fidelity
  504  Command dock
  505  Editor motions and reliable send
  506  Intercept reset
  507  Docs workspace
  509  Search and visual selection
  510  Proxy/Repeater correctness
  508  Quality gates (last: it wires the gates for everything above)

Stage 600 — Agent mode (machine app)
  601  Control protocol
  602  Headless runtime
  603  Agent SDK and safety
```

The filenames are numbered by topic; the execution order is in
[`500_correction.md`](500_correction/500_correction.md) §7. Quality gates come last
because they turn the other specs into automated evidence.

### 9.2 What each spec buys you

| Spec | You get |
|---|---|
| 501 | One trunk, tracked specs/docs, honest statuses, no merge debris |
| 502 | Clean build, pinned Zig, bounded tests, documented OpenSSL |
| 503 | The app looks like the reference; action bar optional; focus by border; real Dashboard/Settings/Proxy details; themes work |
| 504 | `/` and `:` feel like Neovim; no flicker; Tab/Enter/Esc correct |
| 505 | Vim motions in every editor; Ctrl+Enter plus fallbacks; responsive send |
| 506 | Toggling intercept clears the stale tab; rules and timeouts work |
| 507 | `:docs` opens a real docs tab with search and navigation |
| 509 | `/find` works in the focused pane; matches and selections are visible |
| 510 | Async DNS, honest limits, event identity, bounded history, reload, HTTPS replay |
| 508 | CI that actually proves all of the above |
| 600 | Agents drive Charon via JSON, not keystrokes |

### 9.3 Definition of done

A spec is done when:

1. Its acceptance tests pass.
2. The evidence is in CI or attached to the PR.
3. `specs/STATUS.md` and the spec status line say so.
4. Help/`human.md` are updated.
5. No known regression was introduced.

Not when the code compiles. Not when the agent says "done". Not when the screenshot
looks plausible.

### 9.4 What not to do

- Do not start Stage 400.
- Do not add new features before the Stage 500 gates pass.
- Do not regenerate golden frames to make CI green.
- Do not "fix" a bug without a failing test or a captured broken frame.
- Do not merge a branch that isn't based on `main`.
- Do not let an agent rewrite three subsystems in one PR.

---

## 10. How to run Charon today

### 10.1 Prerequisites

- Linux or macOS.
- Zig **0.14.0**. On this machine: `~/.zvm/0.14.0/zig`.
- OpenSSL development headers/libraries (`libssl-dev` on Debian/Ubuntu, `openssl` on
  Arch/macOS).
- A terminal at least 80×24; 120×40 is better.

### 10.2 Get the app

```bash
cd ~/zig/Charon
git switch main
```

### 10.3 Build it

```bash
~/.zvm/0.14.0/zig build
ls -l zig-out/bin/charon
```

If the build fails with:

```
unable to update file from '.../docs/charon.1' ... FileNotFound
```

the man page is missing from the branch. On this machine it may exist as an ignored
file; on a clean clone, copy it from `main` before switching branches, or restore it
from Git history. Stage 501/502 fix this properly.

If you see:

```
no field named 'args' in struct 'Build'
```

you are using Zig 0.17. Use `~/.zvm/0.14.0/zig` (or `zvm use 0.14.0`).

### 10.4 Run it

```bash
HOME=/tmp/charon-demo ~/.zvm/0.14.0/zig build run
```

or:

```bash
./zig-out/bin/charon --port 8080
```

The first run generates a CA under `~/.config/charon/ca/` and prints its fingerprint
and install instructions. Use a throwaway `HOME` if you don't want to touch your real
config.

### 10.5 Capture a plain HTTP request

In another terminal:

```bash
curl -x http://127.0.0.1:8080 http://example.com
```

You should see a row appear in Proxy history. Press `j`/`k` to select it. Today the
detail panes show a synthetic summary; Stage 503 makes them show the real bytes.

### 10.6 Capture HTTPS (MITM)

1. Trust the generated CA:
   - **Debian/Ubuntu:**
     ```bash
     sudo cp ~/.config/charon/ca/cert.pem /usr/local/share/ca-certificates/charon.crt
     sudo update-ca-certificates
     ```
   - **macOS:** add `cert.pem` to the System keychain and mark it trusted.
   - **Firefox:** Settings → Privacy & Security → Certificates → View Certificates →
     Authorities → Import.
2. Run:
   ```bash
   curl -x http://127.0.0.1:8080 https://example.com
   ```
3. When done, remove the CA from your trust store. Do not leave a MITM CA trusted on a
   machine you use for anything else.

### 10.7 Run the UI in a controlled terminal

If you want to inspect the TUI without touching your main terminal:

```bash
tmux new -s charon -x 120 -y 40
./zig-out/bin/charon
# detach with Ctrl-b d; reattach with: tmux attach -t charon
```

### 10.8 Tests (honest version)

```bash
timeout 600 ~/.zvm/0.14.0/zig build test
echo "exit: $?"
```

If it hangs, that is a known Stage 500 defect (BUG-04). Kill it and report the last
test name. Do not assume a hang means your change broke it; the suite has no timeout
today.

After Stage 500:

```bash
zig build test              # bounded unit tests
zig build test-integration  # fixtures
zig build test-golden       # PTY frames
zig build check-docs
```

### 10.9 Troubleshooting

| Symptom | Likely cause | What to do |
|---|---|---|
| `no field named 'args'` | Zig 0.17 | Use `~/.zvm/0.14.0/zig` |
| `docs/charon.1` missing | Ignored file not in branch | Restore it; Stage 501/502 |
| `libssl` not found | OpenSSL dev package missing | Install `libssl-dev`/`openssl` |
| Tests hang | Known deadlock | Use `timeout`, isolate with `--test-filter` |
| TLS client rejects Charon | CA not trusted | Install `cert.pem`, restart client |
| Ctrl+Enter does nothing | Terminal can't report it | Use `/send` or `Ctrl-S` after Stage 505 |
| `:docs` is unknown | Not implemented yet | Use `:help`; Stage 507 |
| Proxy detail looks fake | Synthetic renderer | Stage 503 |

---

## 11. How to drive it

### 11.1 A five-minute session

1. Start Charon.
2. `2` — Proxy.
3. Send `curl -x http://127.0.0.1:8080 http://example.com`.
4. `j`/`k` — select the row.
5. `r` — clone it to Repeater (or `/repeater`).
6. `3` — Repeater.
7. `i` — Insert; change the path or a header.
8. `Esc` — Normal.
9. `/send` — send. (After Stage 505, `Ctrl+Enter` also works.)
10. Read the response on the right.
11. `:` then `:docs` (after Stage 507) when you forget a command.

### 11.2 Intercept workflow

1. `2` — Proxy.
2. `/intercept` — enable.
3. Send a request.
4. The telemetry shows `INTERCEPT`; the held request appears.
5. `i` or `e` — edit.
6. `/forward` — send it; `/drop` — 502 it.
7. `/intercept` again — disable; the queue should clear (Stage 506).

### 11.3 Fuzzer workflow

1. Select a captured request in Proxy.
2. Press `f` (or `/fuzzer`) to clone to Fuzzer.
3. In the template, wrap payload positions with `§…§`.
4. `/positions validate`.
5. `/payloads wordlist path/to/list.txt` (or range/charset).
6. Choose Sniper or Battering Ram in the payload panel.
7. `/start`; watch the results table.
8. `/pause`, `/resume`, `/cancel`.

The fuzzer is real, but its end-to-end exercise is part of Stage 508. Treat it as a
power tool with a safety guard, not a finished product.

### 11.4 Config

Default paths:

- `~/.config/charon/config.toml`
- `~/.config/charon/ca/`
- `~/.local/share/charon/` (autosave, if enabled)

Minimal config:

```toml
[proxy]
host = "127.0.0.1"
port = 8080
max_connections = 1024
request_timeout_ms = 30000

[history]
max_exchanges = 10000
max_request_bytes = 1048576
max_response_bytes = 10485760

[intercept]
enabled = false
queue_depth = 100
held_timeout_ms = 120000

[repeater]
max_tabs = 8
history_per_tab = 50
send_timeout_ms = 30000

[ui]
theme = "default"
color_mode = "auto"     # auto | truecolor | 256 | 16 | mono
compact_width = 100
action_bar = false      # Stage 503
focus_style = "border"  # Stage 503
```

Some of these are parsed but not applied today. Stage 510 makes them real.

---

## 12. How to read the specs (and work with agents)

### 12.1 The folder map

```
specs/
  PRD.md                 Product intent, personas, architecture, roadmap
  backlog.md             Raw user complaints (the "shit list")
  STATUS.md              Observed reality; start here every session
  human.md               This guide
  000_foundation/        Stage 000 spec + sub-specs + GUIDE.md
  100_mitm_core_tui/     Stage 100 spec + sub-specs + GUIDE.md
  200_intercept_repeater/ Stage 200 spec + sub-specs
  300_fuzzer_polish/     Stage 300 spec + sub-specs
  400_advanced_ecosystem/ Future features; do not start
  500_correction/        Corrective recovery (read this next)
  600_agent_mode/        Headless control protocol
```

### 12.2 Anatomy of a good spec

A spec that an agent can execute has:

1. **Goal** — one paragraph, one outcome.
2. **Context** — what exists, what is broken, file paths.
3. **Requirements** — numbered, testable, no "make it nice".
4. **Interfaces** — data shapes, config keys, CLI flags, protocol messages.
5. **Acceptance tests** — exact commands/key sequences and expected results.
6. **Definition of done** — a checklist with evidence.
7. **Dependencies and order** — what must be true first.

The Stage 500 specs follow this shape. The older stage specs often have excellent
detail but stale statuses; use them for intent, and `STATUS.md` for reality.

### 12.3 Status vocabulary

Use exactly these words:

- **Not Started** — no implementation.
- **In Progress** — code exists, exit criteria not met.
- **Implemented, unmerged** — code on a branch, not on `main`.
- **Implemented** — on `main`, exit criteria have evidence.
- **Superseded** — replaced; link the replacement.

If a status is not backed by a command or a test, it is a wish, not a status.

### 12.4 The one-spec rule

One PR should implement one sub-spec (or a small, coherent part of one). A PR that
rewrites the shell, the editor, and the build at once is unreviewable and unrollbackable.
If the agent wants to "clean up while I'm here", say no and write a follow-up spec.

### 12.5 How to give an agent a task

Bad:

> "Fix the TUI, it looks bad."

Good:

> "Implement `specs/500_correction/504_command_dock.md`. Start by reproducing the
> dock-erased-by-`ESC[J` bug in a PTY test. Then fix the frame composition and the
> Tab/Shift-Tab/Enter state machine. Do not change the registry or the theme. Run
> `zig build test` and the PTY test. Update the spec status and `STATUS.md`. Attach
> before/after frames."

The difference is not politeness. It is checkability.

### 12.6 The agent contract

Give every agent this preamble:

```
You are working on Charon. Read specs/STATUS.md and the owning sub-spec first.
- One sub-spec per change. Do not touch unrelated files.
- Write a failing test or capture the broken frame before fixing.
- No catch {}, catch 0, catch null, or unreachable on external input.
- Run the build and the relevant tests. Report exact commands and results.
- Update the spec status and STATUS.md in the same change.
- If you cannot reproduce the bug, stop and report what you observed.
- Do not commit .orig/.rej files or generated zig-out artifacts.
```

### 12.7 Red flags in an agent's output

- "It should work now" with no test output.
- A screenshot that only shows the happy path.
- A diff that touches 20 files for a one-line bug.
- New `catch {}` or `unreachable`.
- A status changed to "Done" without evidence.
- A golden frame regenerated with no explanation.
- A build command that uses the wrong Zig version.
- "I also refactored…" in a bug-fix PR.

---

## 13. The concepts decoder ring

Each section is the minimum you need to read the code, plus resources if you want
depth. You do not need to master all of this to be useful.

### 13.1 Event loops and nonblocking I/O

**Why it matters:** Charon handles many connections without a thread per connection.
`epoll` (Linux) / `kqueue` (macOS) report which sockets are ready; the loop reads,
parses, forwards, and repeats.

**Key idea:** A socket in nonblocking mode returns `EAGAIN` instead of waiting. The
event loop sleeps in `epoll_wait` until something is ready, so idle connections cost
almost nothing.

**Read:** [Beej's Guide to Network Programming](https://beej.us/guide/bgnet/) ·
[`epoll(7)`](https://man7.org/linux/man-pages/man7/epoll.7.html) · local
[`docs/Beej-guide.md`](../docs/Beej-guide.md).

### 13.2 HTTP/1.1

**Why it matters:** The parser is the heart of the proxy. It must handle partial reads,
`Content-Length`, chunked encoding, keep-alive, and malformed input without crashing.

**Key idea:** A message is a start line, headers, a blank line, and an optional body.
Chunked bodies are a sequence of hex-length chunks ending in `0`.

**Read:** [RFC 9110](https://www.rfc-editor.org/rfc/rfc9110) ·
[RFC 9112](https://www.rfc-editor.org/rfc/rfc9112) ·
[h11](https://github.com/python-hyper/h11) ·
[picohttpparser](https://github.com/h2o/picohttpparser).

### 13.3 TLS, MITM, SNI, and certificates

**Why it matters:** HTTPS interception is the feature that makes Charon a security
tool. It requires a root CA, per-host forged certificates, SNI extraction, and two TLS
sessions.

**Key idea:** The client trusts Charon's CA; Charon forges a leaf cert for the host;
Charon opens a separate TLS connection to the real server. SNI tells Charon which host
the client wants before encryption begins.

**Read:** [The Illustrated TLS 1.3 Connection](https://tls13.xargs.org/) ·
[Mozilla: TLS configuration](https://wiki.mozilla.org/Security/Server_Side_TLS) ·
[mitmproxy docs](https://docs.mitmproxy.org/stable/concepts-certificates/).

### 13.4 Zero-copy, arenas, and ring buffers

**Why it matters:** At high request rates, per-request allocation destroys throughput.
Charon parses into slices of the receive buffer and uses per-connection arenas; the
event bus is a bounded lock-free ring.

**Key idea:** An arena bumps a pointer and resets in O(1). A ring overwrites the oldest
event when full, so memory is bounded but events can be lost; the dropped count must be
visible.

**Read:** [What Every Programmer Should Know About Memory](https://people.freebsd.org/~lstewart/articles/cpumemory.pdf) ·
[LMAX Disruptor](https://lmax-exchange.github.io/disruptor/) ·
[Preshing on lock-free programming](https://preshing.com/20120612/an-introduction-to-lock-free-programming/).

### 13.5 Terminal UIs, raw mode, and ANSI

**Why it matters:** The TUI is the product. Raw mode gives you every keystroke; ANSI
escape sequences move the cursor and set colors; a single buffered write avoids flicker.

**Key idea:** Compose the whole frame in memory, then write it once. Do not draw
overlays with cursor jumps after the frame; that is how the dock bug happened.

**Read:** [Build Your Own Text Editor](https://viewsourcecode.org/snaptoken/kilo/) ·
[ANSI escape cheat sheet](https://gist.github.com/fnky/458719343aabd01cfb17a3a4f7296797) ·
[termios(3)](https://man7.org/linux/man-pages/man3/termios.3.html).

### 13.6 Vim modal editing

**Why it matters:** Users expect `h/j/k/l`, `w/b`, `gg/G`, operators, and visual mode.
The editor core supports many motions, but the application must route keys to the
focused buffer.

**Key idea:** Mode is state. Normal mode interprets keys as commands; Insert mode
inserts text; Visual mode extends a selection. The same key can mean different things
in different contexts (`x` deletes in an editor, toggles intercept in Proxy history).

**Read:** Vim's `:help` · [vimhelp.org](https://vimhelp.org/) ·
[`docs/charon.1`](../docs/charon.1).

### 13.7 Terminal keyboard protocols

**Why it matters:** Ctrl+Enter is not a universal key. Legacy terminals send the same
byte as Enter. Kitty and xterm have enhanced protocols that encode the modifier.

**Key idea:** Enable kitty keyboard (`CSI > 1 u`) and xterm `modifyOtherKeys`
(`CSI > 4 ; 2 m`), parse `CSI 13;5u` / `CSI 27;5;13~`, and provide fallbacks.

**Read:** [kitty keyboard protocol](https://sw.kovidgoyal.net/kitty/keyboard-protocol/) ·
[xterm control sequences](https://invisible-island.net/xterm/ctlseqs/ctlseqs.html).

### 13.8 Fuzzing and Intruder-style attacks

**Why it matters:** The fuzzer is what differentiates Charon from a simple proxy.
Positions, payload sources, concurrency, rate limits, and result ledgers are the core.

**Key idea:** Sniper replaces one position at a time; Battering Ram replaces all
positions with the same value. Results are streamed to disk so millions of rows don't
need to fit in memory.

**Read:** [Burp Intruder attack types](https://portswigger.net/burp/documentation/desktop/tools/intruder/configure-attack/attack-type) ·
[OWASP WSTG](https://owasp.org/www-project-web-security-testing-guide/).

### 13.9 Zig build, allocators, and errors

**Why it matters:** Zig has no hidden runtime; you choose allocators and handle errors
explicitly. The build script is Zig code.

**Key idea:** `Debug` keeps safety checks; `ReleaseSafe` optimizes but keeps them;
`ReleaseFast` removes them. Use `std.testing.allocator` to catch leaks. Never ignore an
error from external input.

**Read:** [Zig language reference](https://ziglang.org/documentation/0.14.0/) ·
[Zig build system](https://ziglang.org/learn/build-system/) ·
[Zig allocators](https://ziglang.org/documentation/0.14.0/#Choosing-an-Allocator).

---

## 14. Resources worth your time

### Local (in this repo)

| Resource | Why read it |
|---|---|
| [`PRD.md`](PRD.md) | The product vision, personas, and full requirements |
| [`STATUS.md`](STATUS.md) | The truth dashboard; start every session here |
| [`backlog.md`](backlog.md) | The raw user complaints that became Stage 500 |
| [`000_foundation/GUIDE.md`](000_foundation/GUIDE.md) | A narrative explanation of the proxy foundation |
| [`100_mitm_core_tui/GUIDE.md`](100_mitm_core_tui/GUIDE.md) | A narrative explanation of TLS MITM and the TUI |
| [`500_correction/500_correction.md`](500_correction/500_correction.md) | The recovery master plan |
| [`600_agent_mode/600_agent_mode.md`](600_agent_mode/600_agent_mode.md) | The agent-mode plan |
| [`../docs/Beej-guide.md`](../docs/Beej-guide.md) | Networking concepts adapted to Zig |
| [`../docs/charon.1`](../docs/charon.1) | The man page |
| [`../desing-reference/charon-tui-proposal.html`](../desing-reference/charon-tui-proposal.html) | The visual source of truth |
| [`../.agents/skills/charon-tui-design/SKILL.md`](../.agents/skills/charon-tui-design/SKILL.md) | The design contract for agents |

### Networking and systems

- [Beej's Guide to Network Programming](https://beej.us/guide/bgnet/)
- [The Linux Programming Interface](https://man7.org/tlpi/) — especially epoll/sockets
- [The C10K Problem](http://www.kegel.com/c10k.html)
- [io_uring](https://unixism.net/loti/)

### HTTP

- [RFC 9110 — HTTP Semantics](https://www.rfc-editor.org/rfc/rfc9110)
- [RFC 9112 — HTTP/1.1](https://www.rfc-editor.org/rfc/rfc9112)
- [HTTP Made Really Easy](https://www.jmarshall.com/easy/http/)
- [h11](https://github.com/python-hyper/h11) and [picohttpparser](https://github.com/h2o/picohttpparser)

### TLS and security

- [The Illustrated TLS 1.3 Connection](https://tls13.xargs.org/)
- [mitmproxy certificate concepts](https://docs.mitmproxy.org/stable/concepts-certificates/)
- [OWASP Web Security Testing Guide](https://owasp.org/www-project-web-security-testing-guide/)
- [Burp Intruder documentation](https://portswigger.net/burp/documentation/desktop/tools/intruder)

### Zig

- [Zig 0.14.0 language reference](https://ziglang.org/documentation/0.14.0/)
- [Zig build system](https://ziglang.org/learn/build-system/)
- [Zig allocators](https://ziglang.org/documentation/0.14.0/#Choosing-an-Allocator)
- [zig-cookbook](https://github.com/zigcc/zig-cookbook)

### TUI and terminal

- [Build Your Own Text Editor](https://viewsourcecode.org/snaptoken/kilo/)
- [ANSI escape cheat sheet](https://gist.github.com/fnky/458719343aabd01cfb17a3a4f7296797)
- [termios(3)](https://man7.org/linux/man-pages/man3/termios.3.html)
- [kitty keyboard protocol](https://sw.kovidgoyal.net/kitty/keyboard-protocol/)
- [xterm control sequences](https://invisible-island.net/xterm/ctlseqs/ctlseqs.html)

### Concurrency and performance

- [Preshing: lock-free programming](https://preshing.com/20120612/an-introduction-to-lock-free-programming/)
- [LMAX Disruptor](https://lmax-exchange.github.io/disruptor/)
- [What Every Programmer Should Know About Memory](https://people.freebsd.org/~lstewart/articles/cpumemory.pdf)

### Testing

- [Zig testing](https://ziglang.org/documentation/0.14.0/#Zig-Test)
- [`man 7 pty`](https://man7.org/linux/man-pages/man7/pty.7.html) and
  [`openpty(3)`](https://man7.org/linux/man-pages/man3/openpty.3.html)
- [Golden testing / snapshot testing](https://en.wikipedia.org/wiki/Software_testing#Golden_master_testing)

### Reading order if you have one weekend

1. This guide.
2. `PRD.md` §1–§9 (skip the roadmap dates).
3. `000_foundation/GUIDE.md`.
4. `100_mitm_core_tui/GUIDE.md`.
5. `500_correction/500_correction.md`.
6. Click through `src/tui/view.zig` and `src/proxy/pipeline.zig` with the architecture
   diagram open.
7. Run the app and capture one HTTP and one HTTPS request.

You will not understand every line. You will understand the shape, which is what
matters.

---

## 15. Glossary

| Term | Meaning |
|---|---|
| **Charon** | This project; also the ferryman of the dead in Greek myth |
| **MITM** | Man-in-the-middle; Charon deliberately terminates and re-originates TLS |
| **CONNECT** | The HTTP method a client uses to ask a proxy for a tunnel |
| **SNI** | Server Name Indication; the hostname in the TLS ClientHello |
| **Root CA** | The certificate authority you trust so Charon can forge leaf certs |
| **Leaf certificate** | The per-host certificate Charon signs for a target |
| **HAR** | HTTP Archive; a JSON format for recorded HTTP transactions |
| **MPSC** | Multi-producer, single-consumer; the event ring's concurrency model |
| **Ring buffer** | Fixed-size circular buffer that overwrites the oldest entry |
| **Arena** | Bump allocator; free everything at once by resetting |
| **Zero-copy** | Parsing with slices into the original buffer, not copies |
| **TUI** | Terminal user interface |
| **Raw mode** | Terminal mode where every keystroke is delivered immediately, no echo |
| **ANSI escape** | Control sequences for cursor movement, color, screen modes |
| **PTY** | Pseudo-terminal; how tests drive a real TUI |
| **OSC 52** | Escape sequence for setting the system clipboard |
| **Vim motion** | A cursor/edit command like `w`, `dd`, `gg`, `ciw` |
| **Sniper** | Fuzzer attack: one payload at one position per request |
| **Battering Ram** | Fuzzer attack: one payload at every position per request |
| **Scope** | Include/exclude rules that decide what is captured |
| **Filter** | View-only predicate over captured history; never hides rows from search |
| **Intercept gate** | The queue that pauses matching requests for review |
| **Repeater** | A tab that edits and re-sends a request |
| **Fuzzer** | The Intruder-style payload engine |
| **Agent mode** | Headless JSON control interface (Stage 600) |
| **Golden frame** | A checked-in rendered screen used for visual regression tests |
| **Definition of Done** | Evidence checklist that makes "done" mean something |

---

## 16. Where to go next

### If you have 15 minutes

Read `specs/STATUS.md` and §8 of this guide. You will know why the app feels broken.

### If you have an hour

Run the app on branch 300, capture one HTTP request, open `:help`, and read
`500_correction/500_correction.md`. You will know what recovery means.

### If you have a weekend

Do Stage 501 and 502 in a worktree:

1. Fast-forward `main` to `300_fuzzer_polish`.
2. Unignore `specs/`, `docs/`, `desing-reference/`, `.agents/`.
3. Commit `docs/charon.1` and the design reference.
4. Pin Zig 0.14.0.
5. Make `zig build` and `zig build test` honest.

That single weekend removes half the confusion.

### If you have a month

Work through Stage 500 in order. Do not skip the quality gates. When the gate is
green, update `STATUS.md` and move on. Then decide whether Stage 400 or Stage 600 is
more valuable; the plan assumes agent mode first, but the product may disagree.

### The pep talk

You did not lose the project. You lost the **map**. The code is there, the stages are
there, the design is there, and the bugs are understandable. The recovery plan is not
"rewrite everything"; it is "connect what already exists, prove it, and stop letting
the map drift".

Charon's job is to ferry things across a river. Your job is to keep the ferry pointed
at the other bank. This guide is the compass.

---

## Appendix A — File map

```
Charon/
├── build.zig                    build graph (Zig 0.14.0)
├── build.zig.zon                package metadata
├── src/
│   ├── main.zig                 process entry, runtime loop, TUI wiring
│   ├── root.zig                 module exports + test aggregator
│   ├── shutdown.zig             signals and ordered teardown
│   ├── net/                     listener, connections, upstream, event loop
│   ├── http/                    parsers, types, request serialization
│   ├── proxy/                   pipeline, CONNECT, intercept integration
│   ├── crypto/                  CA, DER, forge, LRU
│   ├── tls/                     SNI, engine, stream
│   ├── event/                   Event and ring buffer
│   ├── session/                 exchange store
│   ├── intercept/               rules, queue, controller
│   ├── repeater/                manager, client, resolver, response parser
│   ├── fuzzer/                  positions, payloads, attack engine, results
│   ├── tui/                     shell, views, editor, theme, command dock
│   ├── config/                  TOML, CLI, validation, reload
│   ├── help/                    in-app topics
│   ├── export/                  HAR/JSONL
│   ├── filter/                  history predicates
│   ├── scope/                   capture scope
│   ├── highlight/               HTTP/JSON/XML/HTML highlighting
│   └── decompress/              gzip/deflate/Brotli display decoding
├── tests/                       integration and scale tests
├── docs/                        man page, networking guide, agent docs
├── desing-reference/            HTML design source of truth
├── .agents/skills/              agent-facing design skill
└── specs/                       this map
```

## Appendix B — Stage/spec index

| Stage | Master spec | Guides | Status |
|---|---|---|---|
| 000 | [`000_foundation.md`](000_foundation/000_foundation.md) | [`GUIDE.md`](000_foundation/GUIDE.md) | Implemented, unmerged |
| 100 | [`100_mitm_core_tui.md`](100_mitm_core_tui/100_mitm_core_tui.md) | [`GUIDE.md`](100_mitm_core_tui/GUIDE.md) | Implemented, unmerged |
| 200 | [`200_intercept_repeater.md`](200_intercept_repeater/200_intercept_repeater.md) | — | Implemented, unmerged |
| 300 | [`300_fuzzer_polish.md`](300_fuzzer_polish/300_fuzzer_polish.md) | — | Implemented with defects |
| 400 | [`400_advanced_ecosystem.md`](400_advanced_ecosystem/400_advanced_ecosystem.md) | — | Not started |
| 500 | [`500_correction.md`](500_correction/500_correction.md) | this guide | Active recovery |
| 600 | [`600_agent_mode.md`](600_agent_mode/600_agent_mode.md) | §9 | Planned |

## Appendix C — The one-page cheat sheet

```
BUILD
  ~/.zvm/0.14.0/zig build
  ~/.zvm/0.14.0/zig build test   (may hang today; use timeout)

RUN
  ./zig-out/bin/charon --port 8080
  curl -x http://127.0.0.1:8080 http://example.com
  curl -x http://127.0.0.1:8080 https://example.com

WORKSPACES
  1 Dashboard   2 Proxy   3 Repeater   4 Fuzzer   5 Settings   (6 Docs after Stage 507)

NAVIGATION
  j/k move      gg/G top/bottom      Tab focus      Ctrl-w h/j/k/l focus
  / action dock      : command dock      Esc cancel

REPEATER
  i/e insert    Esc normal    /send    Ctrl+Enter (after Stage 505) / Ctrl-S

PROXY
  /intercept    /forward /drop /forward-all    /repeater    /find

COMMANDS
  :help    :clear    :theme NAME    :export har PATH    :set key value
  :scope add/remove/list    :docs (Stage 507)

TRUTH
  specs/STATUS.md          reality
  specs/human.md           this guide
  500_correction/          recovery plan
  600_agent_mode/          agent plan

REMEMBER
  main is the app. Branch tips are tags (stage-000..stage-300).
  Zig 0.14.0. Specs are the map. Tests are the proof.
```

---

*End of guide. Go capture something.*
