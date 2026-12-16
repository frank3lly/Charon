# Sub-Spec 508 — Quality Gates

**Spec ID:** `508_quality_gates`  
**Parent:** [Stage 500](500_correction.md)  
**Deliverable:** 500-08  
**Status:** Required  
**Depends on:** [501](501_truth_and_trunk.md), [502](502_build_and_toolchain.md), and the fixes in 503–507, [509](509_search_and_visual.md), and [510](510_proxy_repeater_correctness.md)  
**Target files:** `.github/workflows/ci.yml`, `.github/pull_request_template.md`, `tests/**`, `src/**/tests`, `build.zig`, `specs/STATUS.md`

---

## 1. Objective

Replace "it works on my machine" and "the agent said it's done" with reproducible
evidence. Every Stage 500 fix gets a test that fails before and passes after. Every
future stage inherits the same gates.

At the end of this sub-spec:

- Unit, integration, PTY/golden, and end-to-end tests run in CI.
- The default test suite finishes under a documented timeout.
- Visual regressions are caught as frame diffs, not opinions.
- Performance claims have a measured baseline.
- A PR cannot be marked done without evidence.
- `specs/STATUS.md` is updated in the same PR.

---

## 2. Test pyramid

### 2.1 Layer 1 — Unit tests

Fast, deterministic, no network, no real terminal.

Coverage areas:

| Area | Examples |
|---|---|
| HTTP parser | Request/response lines, headers, chunked encoding, incomplete input, malformed input, limits |
| TLS/CA | SNI extraction, DER builder, certificate forge, LRU eviction, PEM load |
| Event bus | MPSC ring buffer, wrap/overwrite, atomic ordering, dropped count |
| Proxy pipeline | URL rewrite, CONNECT state transitions, upstream errors, 502/504 |
| Session store | Bounded insert, eviction, lookup, clear, concurrent access |
| Intercept | Queue, rules, timeout, forward/drop, toggle reset |
| Repeater | Request validation, serialization, response parsing, history, generations |
| Fuzzer | Positions, payload sources, attack enumeration, result ledger, sort, pause/cancel |
| Command registry | Parser, aliases, arity, availability, completion, history, confirmations |
| Editor | Motions, operators, undo/redo, UTF-8/CRLF, eligibility, validation |
| TUI | Layout rectangles, clipping, theme quantization, telemetry elision, dock state |
| Config | TOML parse, validation, defaults, reload, CLI flags |
| Help/docs | Topic registry, command coverage, markdown subset, link resolution |

Rules:

- `std.testing.allocator` for anything that allocates; fail on leaks.
- No sleeps for synchronization; use a condition/event or a bounded poll.
- No real DNS; use loopback fixtures.
- Parser tests include a fuzz-smoke corpus (seeded, reproducible).
- A test name states the behavior, not the implementation.

### 2.2 Layer 2 — Integration tests

Loopback fixtures, real sockets, real threads, no external network.

Required scenarios:

1. **Plain HTTP capture**: start a fixture HTTP server, configure Charon's proxy,
   send a request through it, assert the upstream receives the correct origin-form
   request and the client receives the correct response.
2. **HTTPS MITM**: start a fixture TLS server with a test CA, run Charon with a test
   root CA, make a CONNECT request, assert the tunnel, SNI, forged certificate, and
   decrypted request/response.
3. **Intercept**: hold two requests, forward/drop, toggle off, assert exactly-once
   delivery and clean state ([506](506_intercept_reset.md)).
4. **Repeater**: send a valid request, response appears; send an invalid request, no
   network call; slow server shows WAIT and remains responsive.
5. **Fuzzer**: Sniper and Battering Ram against a fixture; pause/resume/cancel; all
   workers join; result count matches the plan.
6. **Export**: HAR/JSONL deterministic output; shutdown flush; no partial files.
7. **Docs**: `:docs` opens, topic navigation, search, close, resize.
8. **Shutdown**: SIGINT/SIGTERM during idle, intercept, repeater send, fuzzer attack;
   terminal restored, threads joined, no leaks.
9. **Config reload**: SIGHUP with valid/invalid config; transactional behavior.

Use ephemeral ports (`127.0.0.1:0`) and report the chosen port. Never hard-code 8080 in
tests.

### 2.3 Layer 3 — PTY and golden frames

Spawn the real app in a pseudo-terminal. This is the only way to catch terminal-specific
bugs like the dock flicker and Ctrl+Enter.

Harness requirements:

- A small Zig or C helper using `openpty`/`forkpty`, or a documented `script`/`tmux`
  wrapper if a helper is too much for Stage 500.
- Fixed terminal size: 80×24, 100×30, 120×40.
- Deterministic fixture state: fixed clock, fixed session store, fixed size.
- Capture:
  - raw bytes (to prove one frame write and no destructive clear);
  - plain text cells;
  - attribute runs (color/bold/underline).
- A frame parser that reconstructs the screen from ANSI and compares it to a golden
  snapshot.
- On mismatch, print a row/column diff and save the actual frame as an artifact.

Required sequences:

| Scenario | Keys | Assertion |
|---|---|---|
| Dock open | `/` | suggestions above dock; dock visible |
| Dock filter | `/s` | dock visible; filtered list |
| Tab cycle | `Tab`, `Tab`, `Shift+Tab` | highlight moves; input unchanged |
| Accept | `Enter` | command accepted/executed; dock state correct |
| Close | `Esc` | dock closed; workspace restored |
| Colon | `:` | global suggestions; dock visible |
| Docs | `:docs` + Enter | Docs tab; content; close |
| Repeater send | `Ctrl+Enter` sequence | request sent; response; WAIT transient |
| Resize | `SIGWINCH` 120×40 → 80×24 | no overlap; compact layout |
| Intercept reset | hold 2 + `/intercept` | no stale held view; queue zero |

Golden snapshots live under `tests/golden/` and are reviewed like code.

### 2.4 Layer 4 — End-to-end acceptance

Run the Stage 300 acceptance scenario plus the Stage 500 additions:

1. Start Charon with a test CA and fixture HTTP/HTTPS servers.
2. Capture one login request through Proxy.
3. Open Repeater, edit the body, send with the configured gesture, view the response.
4. Enable intercept, hold two requests, edit one, forward one, drop one, toggle off,
   assert clean state.
5. Open Fuzzer, mark two positions, run Sniper, pause, resume, cancel; assert counts
   and thread join.
6. Open `:docs`, search for `ctrl+enter`, open the keys page, close.
7. Export HAR and JSONL; validate JSON against the schema; re-import is a future stage.
8. Resize through 120×40, 100×30, 80×24, and below-minimum.
9. Send SIGTERM during an active fuzzer attack; assert exit code 0, terminal restored,
   temp files removed, no leaks.

This scenario must be runnable locally with one command and in CI.

### 2.5 The existing "acceptance" test is not end-to-end

`tests/integration/stage300.zig` contains one test named "Stage 300 Acceptance:
comprehensive end-to-end scenario". It creates a `SessionStore` with synthetic bytes,
computes Sniper/Battering Ram counts arithmetically, checks that pause/resume/cancel
fail when no runtime exists, and writes synthetic spool records. It never starts an
HTTP/HTTPS server, runs the proxy, performs TLS, or executes an attack runtime.

Replace it with the Layer 4 scenario above (or keep it as a unit test and add a real
e2e test). A test named "acceptance" that does not exercise the acceptance path is
worse than no test because it creates false confidence.

### 2.6 Frame safety and panic containment

The TUI must not terminate the process on a rendering problem:

- `App.draw` composes into a fixed 128 KiB buffer today. An oversized frame returns
  `NoSpaceLeft`, which propagates out of `main` and exits.
- Fuzzer compact/payload renderers use `unreachable` for mutable index values.
- `catch {}`/`catch false`/`catch null` appear throughout the TUI and can hide state
  errors.

Required:

- A bounded frame buffer with an explicit overflow path: keep the previous frame,
  show `UI frame too large`, and continue running.
- Every renderer switch over mutable state has a safe fallback, never `unreachable`.
- Production paths do not silently discard errors; show a diagnostic or degrade with
  a recorded counter.
- A test can inject a 1 MiB line/selection and assert the app still renders/responds.

---

## 3. Visual regression rules

- A golden frame is a contract. Changing it requires a design citation or a written
  justification in the PR.
- Do not regenerate all snapshots to make CI green.
- A snapshot includes both text and attributes; a color-only change must still be
  reviewable.
- Test at least:
  - dark theme, truecolor;
  - 256-color quantization;
  - 16-color/monochrome fallback;
  - ASCII borders;
  - action bar on/off;
  - focus on each pane;
  - compact and full layouts.
- The reference HTML is the tie-breaker. If the implementation and snapshot agree but
  both disagree with the reference, the reference wins.

---

## 4. Performance and memory gates

The PRD's aspirational numbers are not all achievable today. Stage 500 records a
baseline and sets gates that fail on regressions, not on day-one perfection.

### 4.1 Measured baseline

Record in `specs/STATUS.md`:

| Metric | How measured | Baseline |
|---|---|---|
| Cold start to first frame | `time` + a frame marker | TBD |
| Idle RSS | `ps -o rss` after first frame | TBD |
| RSS with 10k exchanges | fixture generator | TBD |
| HTTP passthrough latency p50/p99 | loopback benchmark | TBD |
| Repeater send latency | fixture server | TBD |
| Binary size Debug / ReleaseSafe | `stat` | Debug 10.8 MB (observed) |
| Dynamic deps | `ldd` | libssl, libcrypto, libc |

### 4.2 Gates

- No live heap allocations after full shutdown in tests.
- No unbounded allocation in the proxy hot path; body capture respects configured limits.
- The UI remains responsive (input processed within 50 ms) during a slow Repeater send
  and an active Fuzzer attack.
- The dock frame is one write per input event in the PTY harness.
- A regression of more than 20% against the checked-in baseline fails the perf job.
- Raw PRD targets are printed for visibility but do not fail the build until the
  baseline is established.

---

## 5. CI

See [502 §5](502_build_and_toolchain.md#5-ci) for the job skeleton. Add:

- `test-integration` and `test-golden` jobs.
- A nightly `test-scale` job (manual/nightly, not on every PR).
- Golden-frame artifact upload on failure.
- A `check-docs` job.
- A `check-files` job.
- A forbidden-pattern scan:

```bash
! grep -rnE 'catch \{\}|catch 0|catch null|unreachable' src --include='*.zig' \
  | grep -v 'test' | grep -v '// allowed:'
```

Adjust the pattern to avoid false positives, but the intent is: no silent failure in
production paths, no `unreachable` on external input.

- A merge-debris scan:

```bash
! git ls-files | grep -E '\.(orig|rej)$'
```

- A docs-link scan.
- A branch check: CI runs on `main` only after Stage 501.

---

## 6. Definition of Done

Every PR uses this template:

```markdown
## Spec
- ID:
- What changed:
- What did not change:

## Evidence
- [ ] Failing test or before-frame added first
- [ ] Unit test(s) pass
- [ ] Integration/PTY test(s) pass
- [ ] Golden frame diff attached (if UI)
- [ ] `zig build` passes
- [ ] `zig build test` passes within timeout
- [ ] `zig build check-docs` passes
- [ ] No `.orig`/`.rej`/conflict markers
- [ ] No silenced errors introduced
- [ ] `specs/STATUS.md` updated
- [ ] Help/`human.md` updated if behavior changed

## Risk
- User-visible risk:
- Rollback:
- Follow-up:
```

A spec is not "Done" because the code compiles. It is Done when:

1. The acceptance tests in the owning sub-spec pass.
2. The evidence is attached or in CI.
3. The status line and `STATUS.md` say so.
4. The docs/help are updated.
5. No known regression was introduced.

---

## 7. Bug triage

When a new bug is found:

1. Reproduce it with a minimal command or key sequence.
2. Add a failing test or a captured broken frame.
3. Assign it to a spec (existing or a new sub-spec).
4. Fix it.
5. Verify the failing test now passes.
6. Update `STATUS.md` and the bug ledger in [500 §5](500_correction.md#5-bug-ledger).

Severity:

| Severity | Meaning | Response |
|---|---|---|
| S0 | Data loss, CA key exposure, crash on normal traffic | Stop and fix immediately |
| S1 | Core workflow broken (proxy, intercept, repeater, send) | Fix before next release |
| S2 | Visual/interaction defect with a workaround | Fix in the current stage |
| S3 | Polish/ergonomics | Backlog with a spec link |

---

## 8. Acceptance checklist

- [ ] Unit tests run in CI and locally under the documented timeout.
- [ ] Integration tests cover HTTP, HTTPS, intercept, repeater, fuzzer, export, docs, shutdown.
- [ ] Core data-path tests from [510](510_proxy_repeater_correctness.md) run in CI.
- [ ] PTY/golden tests catch the dock flicker and layout regressions.
- [ ] The existing synthetic "acceptance" test is replaced by a real e2e scenario.
- [ ] Oversized frames and safe renderer fallbacks cannot terminate the app.
- [ ] End-to-end scenario runs with one command.
- [ ] Golden frames exist for the required sizes and configs.
- [ ] Performance baseline is recorded; gates fail on >20% regression.
- [ ] Forbidden-pattern and debris scans run in CI.
- [ ] PR template requires evidence and status updates.
- [ ] `STATUS.md` is current and honest.
- [ ] No default test hangs; a timeout is a failure.
