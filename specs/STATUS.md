# Charon — Reality Dashboard

**Last verified:** 2026-12-16 (Stage 500 recovery session, on `main`)  
**Verified against:** local checkout at `main` after the Stage 000–300 merge, with build/test runs and live PTY sessions  
**Rule:** if this file disagrees with a stage document, this file wins until the stage document is updated with evidence.

---

## 1. The one-paragraph truth

`main` **is the working application now.** Stage 501 merged the linear stage chain
(000 → 300) into `main`, tagged every stage (`stage-000` … `stage-300`), deleted the
retired branches, removed the committed merge debris, and committed the map: `specs/`,
`docs/`, the design reference, and the agent skill are all tracked. Stage 502 pinned
Zig 0.14.0 (`.zigversion` + comptime guard), fixed the clean build, split the test
suite, and fixed the suite deadlock (raw ANSI writes to a piped fd 1 corrupted the
build runner's IPC; every raw terminal write is now isatty-guarded). The unit suite
runs in ~30 s (398/398) and integration passes. The biggest user-visible bugs from the
backlog are fixed and verified in a live PTY: the command dock no longer erases
itself, Tab/Shift-Tab/Enter behave like Neovim completion, the option bar is off by
default with no `FOCUS` text, Repeater/Fuzzer/Intercept editors have real Normal-mode
motions, `Ctrl+Enter`/`Ctrl-S`/`Alt+Enter` actually send, toggling interception clears
stale state, and `:docs` opens a real documentation tab.

**Not done yet (tracked below):** Proxy detail panes still render a synthetic summary
instead of captured bytes, the theme manager is still not wired into rendering,
Dashboard/Settings are still placeholders, `/find` is still history-only, proxy DNS
still blocks the UI thread, and the golden-frame/PTY test harness is not built.

---

## 2. Stage status

| Stage | Status | Evidence |
|---|---|---|
| 000 Foundation | **Implemented** (tag `stage-000`) | modules in `src/net`, `src/http`, `src/event`; 398-test suite green |
| 100 MITM & Core TUI | **Implemented** (tag `stage-100`) | CA/forge/SNI/TLS + shell; visual corrections in Stage 500 |
| 200 Intercept & Repeater | **Implemented** (tag `stage-200`) | intercept/repeater/config/export modules |
| 300 Fuzzer & Polish | **Implemented with known defects** (tag `stage-300`) | fuzzer engine real; data-path fixes from 510 landed |
| 400 Advanced Ecosystem | **Not started** | spec only |
| 500 Corrective Recovery | **In progress — see §5** | this file |
| 600 Agent Mode | **Not started** | specs complete (`601`–`603`) |

---

## 3. Repository and build truth

| Check | Result on 2026-12-16 |
|---|---|
| `main` contents | Full Stage 000–300 application + tracked specs/docs/design reference/README |
| Stage branches | Merged, tagged (`stage-000`…`stage-300`), deleted locally and on origin |
| Merge debris | **0** `.orig`/`.rej` files tracked; `*.orig`/`*.rej` now git-ignored |
| Specs/docs tracked | **Yes** (`git ls-files specs \| wc -l` > 0) |
| Toolchain | **Zig 0.14.0 pinned** (`.zigversion`, `build.zig.zon`, comptime guard; 0.17 fails with a readable message) |
| `zig build` on `main` | **Passes** (clean cache build verified) |
| `zig build test` | **Passes in ~30 s — 398/398** (bounded unit suite; deadlock fixed) |
| `zig build test-integration` | **Passes** (shutdown + stage300) |
| `zig build check-files` / `check-docs` | **Pass** (early missing-file guard; man page validated) |
| Debug binary | ~10.9 MB, dynamically linked to `libssl.so.3`/`libcrypto.so.3` (dependency documented; static TLS is a follow-up) |
| CI | Timeouts, libssl-dev, check-files/test/test-integration/check-docs steps, debris scan; runs on `main` only |
| Known flake | `net/listener_test` "Test 2" was timing-flaky under load; tick budget hardened (100 ticks) |

---

## 4. Defect ledger (post-2026-12-16 session)

| ID | Symptom | State | Evidence |
|---|---|---|---|
| BUG-01 | `main` is a stub | **FIXED** | merge commit on `main`; `src/` fully populated |
| BUG-02 | Specs/docs ignored by git | **FIXED** | `.gitignore` cleaned; map committed and pushed |
| BUG-03 | Clean build fails (missing `docs/charon.1`) | **FIXED** | man page tracked; `check-files` step fails early and readable |
| BUG-04 | `zig build test` hangs | **FIXED** | isatty guards on all raw stdout writes; suite ~30 s |
| BUG-05 | UI does not match the reference | **PARTIAL** | option bar off, `FOCUS` removed, `▸` markers; remaining: Proxy detail renders synthetic bytes, Dashboard/Settings placeholders, theme manager unwired, borders |
| BUG-06 | Action/option bar always visible | **FIXED** | `ui.action_bar` (default false), verified in PTY |
| BUG-07 | Literal `FOCUS` labels | **FIXED** | removed everywhere; `▸` marker + padding math corrected |
| BUG-08 | `/` and `:` flicker and erase the dock | **FIXED** | suggestions composed in-frame; `ESC[J` before the dock; PTY capture shows the dock on every keystroke; regression tests |
| BUG-09 | Tab/Enter completion wrong | **FIXED** | physical `.tab` routed; Tab selects/cycles; Enter accepts; doubled sigil fixed; caret positioned; regression tests |
| BUG-10 | `Ctrl+Enter` does not send | **FIXED** | kitty CSI-u + xterm modifyOtherKeys enabled and parsed; `Ctrl-S`/`Alt+Enter` fallbacks; live PTY send verified; 8 parser tests |
| BUG-11 | No Vim motions in editors | **MOSTLY FIXED** | h/j/k/l, w/b/e, 0/^/$, gg/G, x, i/a/I/A/o/O in Repeater/Fuzzer/Intercept; PTY-verified; remaining: counts, dd/yy/p, undo |
| BUG-12 | `x` conflicts with intercept toggle | **FIXED** | editor focus wins; Proxy history keeps the toggle |
| BUG-13 | Stale intercept state on toggle | **FIXED** | reset in both directions; regression test |
| BUG-14 | `:docs` missing | **FIXED** | Docs tab (6) with topics, close/restore; PTY-verified; regression test |
| BUG-15 | Dashboard placeholder / Settings fake nav | **OPEN** | spec 503 §5.1/§5.5 |
| BUG-16 | Fuzzer payload rows repeat; bar overflows | **PARTIAL** | `/sort` no longer lies; field-duplication row bug not yet fixed |
| BUG-17 | No agent mode | **OPEN** | Stage 600 (specs ready) |
| BUG-18 | "Done" without evidence | **PARTIAL** | CI gates + DoD exist; golden-frame/PTY harness not built |
| BUG-19 | Search is Proxy-history-only | **OPEN** | spec 509 (targets wired in code but text matches not rendered) |
| BUG-20 | Theme switching does nothing | **OPEN** | spec 503 §6.3 |
| BUG-21 | Proxy detail panes are synthetic | **OPEN** | spec 503 §5.6 (the biggest remaining visual lie) |
| BUG-22 | `.intercept` mode ignores all keys | **FIXED** | dispatchable mode; held-request keys work after forward/drop |
| BUG-23 | Frame overflow terminates the app | **FIXED** | render errors logged, app keeps running |
| BUG-24 | Commands lie / errors swallowed | **PARTIAL** | `/sort` fixed; `catch {}` scan is CI report-only (baseline cleanup open) |
| BUG-25 | Proxy DNS blocks the UI | **OPEN** | spec 510 §2 (the most impactful remaining data-path fix) |
| BUG-26 | 64 KiB limit vs config; HEAD hangs | **HEAD FIXED**; transport limit **OPEN** | HEAD completes after headers (2 tests); >64 KiB still 502s |
| BUG-27 | Event ID collisions; unbounded history | **PARTIAL** | (id, kind) keying + bounded `App.events` (tests); ring drop surfacing open |
| BUG-28 | Intercept rules ignored; held dies at 30 s | **FIXED** | rules installed at startup; sweep exempts parked; state written back; label from `enabled` |
| BUG-29 | SIGHUP reloads defaults | **FIXED** | single owner in `main`; app-side consumption removed |
| BUG-30 | HTTPS replay downgrades to HTTP | **FIXED** | captured scheme/port drive replays (test) |
| BUG-31 | Partial-init raw terminal; resolver join hang | **OPEN** | spec 510 §10 |

---

## 5. Stage 500 sub-spec progress

| Spec | State | Notes |
|---|---|---|
| 501 Truth and trunk | **DONE** | merged, tagged, debris removed, statuses corrected, pushed |
| 502 Build and toolchain | **DONE** | 0.14.0 pinned, check-files, bounded suites, CI gates; test deadlock root-caused and fixed |
| 503 Design fidelity | **PARTIAL** | action bar/FOCUS/markers/`/sort` done; Proxy detail bytes, Dashboard, Settings, themes, borders, golden frames open |
| 504 Command dock | **DONE** | in-frame composition, Tab/Enter state machine, caret, tests |
| 505 Editor motions + send | **MOSTLY DONE** | motions + send gestures done; counts, dd/yy/p, undo remain |
| 506 Intercept reset | **DONE** | reset, rules, sweep exemption, state writeback, label |
| 507 Docs workspace | **DONE (minimal)** | Docs tab with topic registry; markdown embedding/long-form docs remain |
| 508 Quality gates | **PARTIAL** | test split + CI + scan exist; golden-frame/PTY harness + real e2e fixture scenario remain |
| 509 Search and visual | **OPEN** | targets mapped in code; text match rendering open |
| 510 Proxy/Repeater correctness | **PARTIAL** | HEAD, HTTPS replay, event identity, bounded history, SIGHUP, rules done; async DNS, 64 KiB transport, resolver join, partial-init terminal remain |

---

## 6. What must be true before Stage 500 is done

- [x] A clean clone of `main` builds with pinned Zig 0.14.0.
- [x] `zig build test` completes under a timeout (398/398 in ~30 s).
- [x] `git ls-files specs` is non-empty; `.gitignore` no longer hides the map.
- [x] `main` contains all Stage 000–300 work; branches are tagged and deleted.
- [x] No `.orig`/`.rej` files are committed.
- [x] The option bar is off by default; no literal `FOCUS` text.
- [x] The dock never flickers or disappears; Tab cycles, Enter accepts, Esc closes.
- [x] `Ctrl+Enter`/`Ctrl-S`/`Alt+Enter` send in Repeater (PTY-verified).
- [x] Repeater/Fuzzer/Intercept editors pass the motion tests (MVP set).
- [x] Toggling interception leaves no stale held request or `INTERCEPT` state.
- [x] `:docs` opens a real tab with topic navigation.
- [ ] Proxy Request/Response panes display the captured bytes (BUG-21).
- [ ] Theme switching, `[ui.colors]`, and color modes actually change the UI (BUG-20).
- [ ] Dashboard metrics and real Settings sections (BUG-15).
- [ ] `/find` searches the focused pane with visible matches (BUG-19).
- [ ] Proxy DNS never freezes input (BUG-25).
- [ ] 128 KiB/1 MiB transport fixtures pass (BUG-26 remainder).
- [ ] Golden frames at 80×24 / 100×30 / 120×40 (BUG-18).
- [ ] Real end-to-end fixture scenario in CI (replaces the synthetic "acceptance" test).

---

## 7. Document precedence

1. `specs/STATUS.md` (observed reality, with evidence)
2. `specs/500_correction/*` and `specs/600_agent_mode/*` (corrective requirements)
3. `specs/PRD.md` (product intent; Stage 500 amendment note at the top)
4. Stage 000–400 specs (historical plans; statuses updated 2026-12-16)

When a corrective spec intentionally changes a PRD rule, it says so in its
**Amendments** section. The amendment wins until the PRD is updated.
