# Stage 300 — Automated Resilience Testing and TUI Polish

**Phase:** 3  
**Timeline:** Weeks 17–24  
**Status:** Implemented with known defects (merged into `main` in Stage 500; preserved by tag `stage-300`); recovery in Stage 500  
**PRD Reference:** [Phase 3](../PRD.md#phase-3-fuzzer--polish-weeks-1724)  
**Design Reference:** [Charon TUI proposal](../../desing-reference/charon-tui-proposal.html)  
**Depends on:** [Stage 200](../200_intercept_repeater/200_intercept_repeater.md)

## 1. Goal and boundary

Stage 300 adds a bounded automated request-variation engine for local developer,
staging, and authorized resilience testing, plus the remaining production-quality TUI
features. A user can clone a captured request, mark variable positions, stream a large
input source, execute Sniper or Battering Ram jobs concurrently, and inspect millions
of outcomes without loading them all into memory.

Stage 300 includes only:

- Sniper: one value at one position per request;
- Battering Ram: one value at every position per request;
- wordlist, signed numeric range, and character-set sources;
- result metadata/diff/sort/virtualization;
- Visual selection/yank, highlighting, themes, display decompression, filtering,
  scope, help, man page, and shutdown hardening.

Pitchfork, Cluster Bomb, response extraction/recursive inputs, automatic redirect
following, response diff panes, cookie jars, import, plugins, Windows IOCP, and HTTP/2
remain Stage 400 or later. A Stage-300 command for an unavailable feature returns
`Not available in this build`; it never pretends to succeed.

## 2. End-to-end demonstration

1. Capture a local fixture `POST /login` request in Proxy.
2. In ordinary Proxy History mode press `f`; Fuzzer opens with an independent copy.
3. Select `admin` and `secret`, press `§` around each, and validate two positions.
4. Run `/payloads wordlist "fixture values.txt"`; its on-disk index builds with bounded
   memory.
5. Select Sniper, workers 10, delay 20 ms, and run `/start`.
6. Baseline completes before the first fuzz request. Telemetry displays workers,
   queued/started/finished/committed, rate, and progress.
7. Pause: in-flight jobs finish but no new request starts. Resume, then cancel a second
   run and observe all threads join.
8. Sort Results by status/length and jump to a row beyond one million without loading
   intervening rows into the TUI model.
9. Verify gzip, deflate, and Brotli bodies display decoded while upstream/export bytes
   remain compressed.
10. Switch all built-in themes, Visual-yank a selection, filter history, apply scope,
    open `:help fuzzer`, and exit during active work with terminal restoration.

## 3. Deliverables

| ID | Deliverable | Exact outcome |
|---|---|---|
| 300-01 | Fuzzer workspace | Full quadrant and compact single-pane layouts; one owned draft |
| 300-02 | Position compiler | Byte-exact U+00A7 grammar, immutable offsets, linear reconstruction |
| 300-03 | Sniper | Position-major deterministic enumeration |
| 300-04 | Battering Ram | Same payload simultaneously replaces every position |
| 300-05 | Payload sources | Bounded wordlist index plus numeric and charset random access |
| 300-06 | Concurrent dispatcher | 1–64 joinable workers, central FIFO, private nonblocking EventLoops |
| 300-07 | Rate/control | Global actual-start delay and exact pause/resume/cancel transitions |
| 300-08 | Result aggregation | Per-worker lock-free SPSC rings and sole writer service |
| 300-09 | Virtual results | Fixed disk ledger, two cached pages, deterministic external sort |
| 300-10 | Visual/yank | UTF-8/CRLF-safe v/V selections and bounded OSC 52 |
| 300-11 | Highlighting | Bounded HTTP/JSON/XML/HTML/form lexers with safe rendering |
| 300-12 | Themes | dark/light/gruvbox/solarized, custom inheritance, color fallback |
| 300-13 | Decompression | Off-thread bounded gzip/deflate/Brotli display decoding |
| 300-14 | History filter | Transactional AND predicate over stored session summaries |
| 300-15 | Capture scope | Include/exclude before ID allocation; out-of-scope CONNECT tunnels |
| 300-16 | Documentation/resilience | Registry-backed help/man, signal-safe request, ordered teardown/CI |

## 4. Mandatory architecture

### 4.1 Thread topology

During an active attack, owned joinable threads are:

```text
coordination/UI thread
  ├─ existing resolver worker
  ├─ Fuzzer producer thread
  ├─ Fuzzer worker 0..N-1 (N = configured concurrency)
  ├─ Fuzzer ResultService thread
  └─ optional single decompression/export/index worker per existing service contract
```

Fuzzer worker count is concurrency, default 10 and maximum 64. Workers share one
mutex/condition bounded FIFO JobQueue; Stage 300 has no per-worker deque or work
stealing. Each worker owns one readiness EventLoop, wake pipe, payload scratch, bounded
arena, and at most one network operation. Workers never access widgets or mutable
FuzzerModel.

Worker results move through one SPSC ring per worker to ResultService. ResultService
is sole spool/index writer. UI communicates with it through bounded request/reply SPSC
rings and never performs result-file I/O.

### 4.2 State flow

```mermaid
stateDiagram-v2
    [*] --> Draft
    Draft --> Preparing: /start
    Preparing --> Baseline: plan + threads ready
    Baseline --> Running: valid HTTP baseline
    Baseline --> Failed: baseline error
    Running --> Paused: /pause
    Paused --> Running: /resume
    Running --> Cancelling: /cancel
    Paused --> Cancelling: /cancel
    Preparing --> Cancelling: /cancel
    Cancelling --> Cancelled: workers + writer joined
    Running --> Completed: producer done + all committed
    Paused --> Completed: no remaining work
    Completed --> Preparing: confirmed /start
    Cancelled --> Preparing: confirmed /start
    Failed --> Preparing: corrected /start
```

No unlisted transition is legal. State mutation occurs under the control mutex or on
coordination thread as assigned by Spec 303. Atomic cancel uses release-store/acquire-
load. Counters use release publication and acquire UI snapshots.

### 4.3 Request/template ownership

| Data | Sole owner | Lifetime / sharing |
|---|---|---|
| Marked editor bytes | FuzzerModel Editor | Draft replacement/clear |
| Compiled base/positions | immutable AttackPlan | Until every attack thread joins |
| Frozen payload source/index FDs | AttackPlan | Read-only positional access by workers |
| Job ordinal | JobQueue slot, then Worker | Moved on pop |
| Generated request/response head | Worker arena | One job; body is streamed/hash-only |
| ResultEnvelope | Worker, SPSC slot, ResultService | Explicit move in that order |
| Result ledger/index | ResultService | Until draft clear/shutdown |
| UI result page | FuzzerModel | At most current+prefetch page |
| Decoded display body | decompression completion/cache | Coordination-thread LRU |

An ArenaAllocator is per worker, not shared. It resets only after the transport and
ResultEnvelope copies are complete. Ring slots store fully initialized values and use
release/acquire indices; a consumer alone deinitializes a moved envelope.

### 4.4 Error policy

- Public subsystem APIs expose named error sets in sub-specs.
- Expected per-request failures become result rows; plan/baseline/thread/spool/
  invariant failures fail/cancel the attack.
- No `catch {}`, `catch 0`, `catch null`, external-input `unreachable`, or detached
  thread is allowed.
- Allocation failure never publishes a partial candidate or loses the prior draft.
- Diagnostics omit credentials, bodies, full payloads, clipboard bytes, and key data.
- Cleanup does not allocate and follows the fixed join-before-free order.

### 4.5 Boundedness

| Resource | Default | Hard bound |
|---|---:|---:|
| Payload positions | — | 32 |
| Generated request | — | 1 MiB |
| Workers/concurrency | 10 | 64 |
| Job FIFO | `max(64,N*8)` | 4096 |
| Worker result ring | 1024 | 1024 |
| Planned requests | — | 10,000,000 |
| Wordlist file | — | 16 GiB, streamed/indexed |
| One payload | — | 64 KiB |
| Worker arena | — | 2 MiB |
| Response wire/job | — | 64 MiB streamed, not retained |
| UI result pages | 2×512 | 1024 rows |
| Decode output | 20 MiB | 64 MiB configurable |
| Clipboard yank | 100 KiB | 100 KiB |
| Highlight spans | — | 100,000/document |

All multiplication/addition involving file offsets, counts, record indexes, lengths,
or nanoseconds uses checked u128/intermediate arithmetic before narrowing.

## 5. Commands and action registry extensions

The shared Stage-200 registry gains these accepted forms:

```text
/fuzzer
/position
/positions clear
/positions validate
/payloads wordlist PATH
/payloads range START END STEP
/payloads charset SYMBOLS MIN MAX
/start
/pause
/resume
/cancel
/sort COLUMN [asc|desc]
/raw
/yank
:attack start|pause|resume|cancel
:filter [EXPRESSION...|clear]
:scope add [include|exclude] PATTERN
:scope remove [include|exclude] PATTERN
:scope list
:scope clear include|exclude|all
:theme NAME
:help [TOPIC]
```

Canonical `/start` and `:attack start` map to the same ActionId; likewise pause,
resume, and cancel. Wrong arity returns exact usage. Context/availability predicates
are specified in owning sub-spec. Parser performs no work; reducer copies retained
arguments before dispatch.

## 6. Configuration extension

Stage-300 Config adds `[fuzzer]`, payload fields, `[clipboard]`,
`[display.decompression]`, `ui.color_mode`, dynamic `[ui.themes.NAME]`, and complete
theme tokens. Parsing, validation, precompilation, and service replacement participate
in the Stage-200 transactional reload. A reload that lowers workers or limits does not
alter an active attack; the active AttackPlan retains its snapshot and the next attack
uses new values.

Wordlist path/config changes do not open/index a file during general config parse;
they validate syntax/path length. `/start` or explicit `/payloads wordlist` opens and
indexes it. CA startup-only behavior remains unchanged.

## 7. Required implementation order

Implement in this order; do not start the next item while prior tests fail:

1. [301 — Fuzzer Workspace](301_fuzzer_workspace.md)
2. [302 — Payload Positions](302_payload_positions.md)
3. [304 — Payload Sources](304_payload_sources.md)
4. [303 — Concurrent Attack Dispatcher](303_attack_engine.md)
5. [305 — Results](305_results_table.md)
6. [306 — Visual Mode](306_visual_mode.md)
7. [308 — Themes](308_themes.md)
8. [309 — Decompression](309_decompression.md)
9. [307 — Syntax Highlighting](307_syntax_highlighting.md)
10. [310 — Filtering and Scope](310_filtering_scope.md)
11. [311 — Documentation and Resilience](311_documentation_resilience.md)

## 8. Sub-spec index

| Spec | Scope |
|---|---|
| [301_fuzzer_workspace.md](301_fuzzer_workspace.md) | model, panes, cloning, UI state |
| [302_payload_positions.md](302_payload_positions.md) | marker grammar, offsets, substitution |
| [303_attack_engine.md](303_attack_engine.md) | queue, workers, polling, rate, cancellation, rings |
| [304_payload_sources.md](304_payload_sources.md) | bounded wordlist/range/charset |
| [305_results_table.md](305_results_table.md) | disk ledger, aggregation, diff, sort, virtualization |
| [306_visual_mode.md](306_visual_mode.md) | v/V selection and OSC 52 yank |
| [307_syntax_highlighting.md](307_syntax_highlighting.md) | safe incremental lexers |
| [308_themes.md](308_themes.md) | semantic palettes and fallback |
| [309_decompression.md](309_decompression.md) | bounded display decoders |
| [310_filtering_scope.md](310_filtering_scope.md) | history predicate and pre-capture scope |
| [311_documentation_resilience.md](311_documentation_resilience.md) | help/man/shutdown/CI |

## 9. Stage exit criteria

- [ ] Exact Sniper/Battering request sequences pass upstream-byte fixtures.
- [ ] Multi-gigabyte sparse wordlist preparation has bounded resident buffers.
- [ ] Global delay constrains actual start time across workers.
- [ ] Pause starts no jobs; cancellation wakes queue/rate/event/ring waits.
- [ ] All threads are joinable and plan memory is freed only after joins.
- [ ] Every started ordinal commits exactly one fixed record; duplicates fail loudly.
- [ ] Two-million-result scale test scrolls/sorts with <=4 MiB UI model memory.
- [ ] Visual selection never splits UTF-8/CRLF and OSC 52 is bounded/safe.
- [ ] Highlighting emits no untrusted terminal control bytes.
- [ ] Themes retain textual meaning in monochrome.
- [ ] gzip/deflate/Brotli display decoding never changes wire/export bytes.
- [ ] Filter is view-only; out-of-scope traffic receives no ExchangeId/capture/MITM.
- [ ] SIGINT/SIGTERM during every active phase joins workers and restores terminal.
- [ ] Linux and macOS Debug/ReleaseSafe CI and documentation checks pass.
- [ ] `std.testing.allocator` reports zero leaks for unit/integration failure paths.

---

*Previous: [Stage 200](../200_intercept_repeater/200_intercept_repeater.md)*  
*Next: [Stage 400](../400_advanced_ecosystem/400_advanced_ecosystem.md)*
