# Stage 500 — Corrective Recovery: Truth, Trunk, Design, and UX

**Phase:** Corrective (between Stage 300 and Stage 400)  
**Timeline:** Immediate — two focused sprints  
**Status:** Active  
**Depends on:** Stage 300 branch tip (`origin/300_fuzzer_polish`)  
**Blocks:** Stage 400 and Stage 600  
**Read first:** [Charon — A Human's Guide](../human.md) · [Reality Dashboard](../STATUS.md)  
**Source complaint:** [backlog.md](../backlog.md)

---

## 1. Why this stage exists

Charon did not fail because the idea was bad. It failed because the map and the
territory separated. The product grew through stage branches while the trunk stayed
a two-file stub, the specs were ignored by git, and "done" became a claim instead of
a test result. The result is predictable: the app on the newest branch is impressive
in places, but it is hard to build, hard to trust, and visibly different from the
reference the team agreed on.

This stage is not a rewrite and it is not Stage 400. It is the recovery pass that
makes everything after it possible.

> **The test:** a new contributor clones `main`, runs three documented commands,
> sees the app from the reference design, captures a request, sends a Repeater
> request with `Ctrl+Enter`, opens `:docs`, and can explain what is real and what is
> not without reading the entire branch history.

---

## 1a. Progress (verified 2026-12-16)

The trunk, build, and top interaction bugs are done. Current state with evidence:

| Done | Remaining |
|---|---|
| 501 merged and tagged; debris removed; map committed | 503: Proxy detail panes still render synthetic bytes (BUG-21) |
| 502: Zig 0.14.0 pinned; clean build; 398/398 unit tests in ~30 s; suite deadlock fixed | 503: theme manager unwired; Dashboard/Settings placeholders |
| 504: dock composed in-frame; Tab/Shift-Tab/Enter; caret | 505: counts, dd/yy/p operators, undo stack |
| 505: kitty/xterm key protocols; Ctrl+Enter/Ctrl-S/Alt+Enter send; editor motions | 508: golden-frame/PTY harness; real e2e fixture scenario |
| 506: intercept reset, rules install, sweep exemption, state writeback | 509: text search rendering in focused panes |
| 507: `:docs` tab with topic navigation | 510: async proxy DNS; >64 KiB transport; resolver join; partial-init terminal |

Full per-bug state: [`STATUS.md §4`](../STATUS.md). Do not start Stage 400 or 600
implementation while the §1a remaining column is non-empty.

---

## 2. The failure modes this stage fixes

### 2.1 The trunk is a decoy

`main` contains only `.gitignore`, `build.zig`, `build.zig.zon`, `src/main.zig`, and
`src/root.zig`. The working app lives on a linear chain of branches:

```
main
 └─ feature/100_foundation
     └─ 100_mitm_core_tui
         └─ 200_intercept_repeater
             └─ 300_fuzzer_polish   ← the app people actually run
```

Because the chain is linear, this is recoverable with a fast-forward merge. Because
nobody did it, every new session starts in the wrong place.

### 2.2 The map is not in the repository

`.gitignore` ended with:

```
specs
docs
doc.zig
```

The specs, the man page, the networking guide, and the design work were therefore
untracked. A clean clone had no map. Agents regenerate context from scratch, humans
lose the thread, and contradictory documents survive because nothing forces a
reconciliation.

The recovery working tree now unignores them and restores the design reference, but
they still need to be committed. A clean clone does not get the map until that commit
exists.

### 2.3 The status lines lie

The stage documents say:

| Stage | Document status | Actual state |
|---|---|---|
| 000 | Completed | Implemented on a branch, never merged |
| 100 | Not Started | Implemented on a branch, never merged |
| 200 | Not Started | Implemented on a branch, never merged |
| 300 | Not Started | Implemented on a branch, never merged, with known defects |

A status line is a promise. If it is not backed by a reproducible command, it is
fiction.

### 2.4 The build is broken in two different ways

- `main` mixes a Zig 0.16/0.17 project template with a build script that uses APIs
  removed in 0.17. `zig build` fails immediately with `no field named 'args' in struct 'Build'`.
- The newest branch expects `docs/charon.1`, but that file only exists on `main`
  (because `docs` is ignored). `zig build` fails during the install step.
- `zig build test` on the newest branch was observed hanging for more than thirty
  minutes with idle test processes. A test suite that never finishes is not a gate.

### 2.5 The visual contract was not enforced

The reference (`desing-reference/charon-tui-proposal.html` plus the
`charon-tui-design` skill) defines a five-region shell, semantic color tokens, square
cell borders, pane focus through border/selection treatment, and specific workspace
layouts. The implementation drifted:

- the contextual action bar is always visible, although the user wants it off by default;
- focused panes are marked with a literal `FOCUS` label, not a highlighted rectangle;
- Dashboard is a "planned for Stage 200+" placeholder;
- Settings has a fake navigation column and only renders Scope rules;
- the Fuzzer payload panel repeats `Attack type: Sniper` many times;
- Fuzzer action labels overflow and clip mid-thought;
- borders and pane geometry do not match the reference at common terminal sizes.

### 2.6 The interaction bugs are concrete

These are not vague "polish" items. Each has a reproducible cause and a regression
test in this stage:

- Typing `/` or `:` renders suggestions with direct cursor writes *after* the frame,
  then executes `ESC[J`, which erases the dock. The user sees flicker and loses the
  input line.
- `Tab` and `Enter` do not implement the requested Neovim-style completion cycle.
- `Ctrl+Enter` is checked in code but cannot be produced by the terminal parser:
  legacy terminals send the same `CR` byte for Enter and Ctrl+Enter, and the app
  never enables an enhanced keyboard protocol.
- Vim motions exist in the editor core but Normal-mode `j`/`k` are intercepted by
  list navigation, so the Repeater editor does not behave like Vim.
- `x` is globally bound to intercept toggle, which makes "delete character" impossible
  in an editor.
- Toggling interception forwards the queue but leaves the app in `.intercept` mode
  with a stale held-request view.
- `:docs` does not exist; `:help` is an overlay with unrelated workspace actions still
  rendered in the action bar.

---

## 3. What "on track" means

At the end of Stage 500:

1. **One trunk.** `main` is the app. Stage tags preserve history. Nobody needs to
   know which branch is "the real one".
2. **One toolchain.** Zig 0.14.0 is pinned and used by every developer and CI job.
   The 0.16/0.17 template experiment is removed from the trunk.
3. **One build command.** `zig build` works on a clean clone. `zig build test`
   finishes under a documented timeout. Slow tests are separate.
4. **One design source.** The reference HTML and design skill live in the trunk.
   The TUI is checked against golden frames at 80×24, 100×30, and 120×40.
5. **Honest status.** Every stage document says what is actually true, with a link to
   evidence. `specs/STATUS.md` is the dashboard.
6. **The backlog is empty of showstoppers.** Every BUG in §5 is fixed and has a
   regression test.
7. **A human can recover context.** `specs/human.md` explains the project from zero,
   with resources, a running demo, and a map of what to read next.

---

## 4. Deliverables

| ID | Deliverable | Spec | Exact outcome |
|---|---|---|---|
| 500-01 | Truth and trunk | [501](501_truth_and_trunk.md) | Stage 000–300 work merged to `main`; specs/docs tracked; honest status; no merge debris |
| 500-02 | Build and toolchain | [502](502_build_and_toolchain.md) | Zig 0.14.0 pinned; clean-clone build; bounded test suite; documented OpenSSL dependency |
| 500-03 | Design fidelity | [503](503_design_fidelity.md) | Reference restored; shell, panes, focus, dashboard, settings, fuzzer, themes match the visual contract |
| 500-04 | Command dock | [504](504_command_dock.md) | Flicker-free dock; Neovim-style Tab/Shift-Tab/Enter; suggestions never erase input |
| 500-05 | Editor motions and send | [505](505_editor_motions.md) | Real Vim motions in Repeater/Fuzzer/Intercept; reliable send gesture with terminal fallbacks |
| 500-06 | Intercept reset | [506](506_intercept_reset.md) | Toggling interception leaves no stale queue, mode, or Proxy-tab view |
| 500-07 | Docs workspace | [507](507_docs_workspace.md) | `:docs` opens a real Docs tab; topics, search, navigation, and `:help` integration |
| 500-08 | Search and visual selection | [509](509_search_and_visual.md) | `/find` works in the focused pane; matches are visible; viewers render visual selections |
| 500-09 | Proxy and Repeater correctness | [510](510_proxy_repeater_correctness.md) | Async proxy DNS, honest limits, event identity, bounded history, intercept rules, reload, HTTPS replay |
| 500-10 | Quality gates | [508](508_quality_gates.md) | Unit, integration, PTY/golden, end-to-end, and performance gates that actually run |

---

## 5. Bug ledger

Every user complaint must map to a spec and a test. No orphan fixes.

| ID | Symptom | Spec | Regression test |
|---|---|---|---|
| BUG-01 | `main` is a stub | 501 | Clean clone contains Stage 300 app and builds |
| BUG-02 | Specs/docs ignored | 501 | `git check-ignore specs/PRD.md` fails; `git ls-files specs` non-empty |
| BUG-03 | Missing `docs/charon.1` breaks build | 502 | Clean-clone `zig build` |
| BUG-04 | `zig build test` hangs | 502 | Bounded test step completes with timeout |
| BUG-05 | UI does not match reference | 503 | Golden frames at 80×24 / 100×30 / 120×40 |
| BUG-06 | Action/option bar always visible | 503 | Default frame has no action row; config enables it |
| BUG-07 | Literal `FOCUS` labels | 503 | Focused pane is distinguishable by border/background; no `FOCUS` text by default |
| BUG-08 | Dock flicker/erase | 504 | PTY frame capture: dock visible after every entered character |
| BUG-09 | Tab/Enter completion wrong | 504 | Tab cycles selected suggestion; Enter accepts; Esc closes |
| BUG-10 | `Ctrl+Enter` does not send | 505 | Synthetic kitty/xterm sequence and PTY test send a request |
| BUG-11 | No Vim motions in editors | 505 | Motion/operator test matrix for every editor |
| BUG-12 | `x` conflict | 505 | `x` deletes in editable focus; `/intercept` still toggles |
| BUG-13 | Stale intercept state | 506 | Two held requests + toggle; queue empty, mode normal, no stale pane |
| BUG-14 | `:docs` missing | 507 | `:docs` opens a tab; topic navigation works |
| BUG-15 | Dashboard placeholder / Settings fake nav | 503 | Dashboard metrics render; Settings sections are selectable |
| BUG-16 | Fuzzer payload rows repeat; action bar overflows | 503 | Golden Fuzzer frame; action bar clips whole items |
| BUG-17 | No agent mode | 600 | Headless control session captures and replays a request |
| BUG-18 | "Done" without evidence | 508 | Definition-of-Done checklist enforced by PR template |
| BUG-19 | Search only works for Proxy history; text matches are invisible | 509 | `/find` in focused pane; highlight ranges rendered |
| BUG-20 | Theme switching and `[ui.colors]` do nothing; all output is fixed truecolor | 503 | Runtime theme change and 256/16/mono golden frames |
| BUG-21 | Proxy Request/Response panes show synthetic data, not captured bytes | 503 | Detail panes render `SessionStore` bytes and scroll |
| BUG-22 | `.intercept` input mode ignores every key except Esc | 505 | Held-request navigation/editing works after a forward/drop |
| BUG-23 | A 128 KiB frame overflow can terminate the app | 508 | Oversized frame falls back to the previous frame with a status message |
| BUG-24 | Advertised commands lie (`/sort`) or errors are silently swallowed | 503/508 | No false-success commands; forbidden-pattern scan |
| BUG-25 | Proxy DNS blocks the UI and all requests | 510 | Slow-DNS fixture keeps input responsive |
| BUG-26 | 64 KiB transport limit contradicts 1/10 MiB config; HEAD can hang | 510 | 128 KiB/1 MiB and HEAD fixtures pass |
| BUG-27 | CONNECT and HTTP event IDs collide; history grows unbounded | 510 | Collision fixture and capacity+1 test |
| BUG-28 | Intercept rules are ignored; held requests die at 30 s | 510/506 | Rule match matrix and >30 s hold |
| BUG-29 | SIGHUP reloads defaults and misses most settings | 510 | Valid/invalid/port/rule/theme reload tests |
| BUG-30 | HTTPS Repeater replay is downgraded to HTTP | 510 | HTTPS fixture replay |
| BUG-31 | Partial init can leave the terminal raw; resolver join can hang | 510 | Injected-failure and shutdown tests |

---

## 6. Non-negotiable recovery rules

These rules apply to every sub-spec and every agent working in this repository.

1. **One trunk.** Work happens on short-lived branches from `main`; merge back with a
   green CI. No new long-lived stage branches after Stage 500.
2. **Status is evidence.** A spec is only "Done" when the stated command/test is
   reproduced in CI or attached to the PR. Update `STATUS.md` in the same PR.
3. **Spec before code.** If a change is not in a spec, write the spec delta first.
   If the code and spec disagree, stop and reconcile; do not "fix it later".
4. **Design reference is law.** New UI work cites a reference region or token. If the
   reference is wrong, change the reference in the same PR and explain why.
5. **No silent failures.** `catch {}`, `catch 0`, `catch null`, and `unreachable` on
   external input are forbidden in production paths. Errors get a name and a visible
   diagnostic.
6. **One bug, one regression test.** A fix without a failing-before/passing-after test
   is not a fix.
7. **Small PRs.** One sub-spec per PR where possible. A PR that rewrites the shell,
   the editor, and the build at once cannot be reviewed.
8. **No merge debris.** `.orig`, `.rej`, and conflict markers are never committed.
9. **No hidden toolchain.** The Zig version is pinned in `.zigversion` and CI. A
   developer should not need to guess.
10. **Leave the map better.** Every PR updates the relevant spec, help topic, and
    `human.md` when behavior changes.

---

## 7. Execution order

Do not start a later item while an earlier gate fails.

1. **501 — Truth and trunk.** Merge the stage chain, unignore specs/docs, restore the
   reference, remove debris, add `STATUS.md`. Gate: clean clone builds eventually;
   for now, the app is on `main`.
2. **502 — Build and toolchain.** Pin 0.14.0, fix the docs install, split tests, make
   `zig build` and `zig build test` honest. Gate: clean-clone build and bounded test.
3. **503 — Design fidelity.** Restore the shell and the reference look. This is the
   largest visual PR; split by workspace if needed. Gate: golden frames.
4. **504 — Command dock.** Fix the frame composition and completion state machine.
   Gate: PTY capture with the dock visible on every keystroke.
5. **505 — Editor motions and send.** Unify editor routing and enhanced keys. Gate:
   motion matrix + send test.
6. **506 — Intercept reset.** Fix the stale-state path. Gate: two-request toggle test.
7. **507 — Docs workspace.** Build the real Docs tab on top of the help registry.
   Gate: `:docs` end-to-end.
8. **509 — Search and visual selection.** Wire `/find` to the focused pane and render
   matches/selections in viewers. Gate: search/visual PTY frames.
9. **510 — Proxy and Repeater correctness.** Async DNS, honest limits, event identity,
   bounded history, intercept rules, reload, HTTPS replay. Gate: data-path fixtures.
10. **508 — Quality gates.** Wire everything into CI and the PR template. Gate: all
    above run automatically.

---

## 8. Amendments to existing documents

Stage 500 intentionally changes the following earlier decisions. Until the PRD and
Stage 100/200 specs are edited, these amendments take precedence.

### 8.1 Contextual action bar

- **Old:** PRD §8.1 and Sub-Spec 106 say the contextual action bar is a permanent
  row.
- **New:** the action bar is **optional and off by default**. Config key:
  `ui.action_bar = false` (default). When hidden, the workspace gains one row and the
  shell is four visible rows: module bar, workspace, telemetry, command dock. The
  slash registry and the help/docs surface remain discoverable through `:`, `/`, and
  `:help`.

### 8.2 Focus indication

- **Old:** PRD §7.4 and Sub-Spec 106 require a literal `FOCUS` label.
- **New:** focus is shown by a pane/rectangle highlight: focused border in
  `accent_strong`, focused header background in `surface_active`, and workspace/tab
  highlight. A literal label is opt-in via `ui.focus_style = "label"` or `"both"`.
  The default is `"border"`.

### 8.3 Editor key precedence

- **Old:** PRD §8.3 binds `x` globally to intercept toggle and `j`/`k` to list
  movement.
- **New:** when the focused pane is an editable text buffer, Normal-mode keys belong
  to the editor (`x` deletes a character, `j`/`k` move lines). Intercept toggle is
  available through `/intercept`, `:intercept`, or the Proxy history context. The
  precedence table lives in [505](505_editor_motions.md).

### 8.4 Five workspaces, plus Docs

- **Old:** exactly five numbered workspaces.
- **New:** five numbered workspaces remain; `:docs` opens an additional **Docs**
  tab (`6`) on demand. The Docs tab is not part of the default five and can be
  closed. This keeps the mental model while satisfying the documentation request.

### 8.5 Send gesture

- **Old:** `Ctrl+Enter` is assumed to be universally available.
- **New:** Charon enables the kitty keyboard protocol and xterm `modifyOtherKeys`
  when the terminal supports it, parses the resulting sequences, and provides
  `Ctrl-S` and `Alt+Enter` as documented fallbacks. The expected gesture is shown in
  help and the action bar.

---

## 9. Exit criteria

Stage 500 is done only when all of these are true:

- [ ] `main` contains all Stage 000–300 work and the reference design.
- [ ] `specs/` and `docs/` are tracked; `.gitignore` no longer hides them.
- [ ] `specs/STATUS.md` matches the repository; stage status lines are honest.
- [ ] A clean clone builds with Zig 0.14.0 using one documented command.
- [ ] `zig build test` completes under the documented timeout; slow tests are separate.
- [ ] No `.orig` or `.rej` files are committed.
- [ ] Golden frames at 80×24, 100×30, and 120×40 match the reference (within the
      documented deviations for color quantization and terminal capability).
- [ ] The action bar is off by default and can be enabled in config.
- [ ] The dock never flickers or disappears during `/` or `:` entry.
- [ ] Tab/Shift-Tab cycle suggestions; Enter accepts; Esc closes; typing filters.
- [ ] `Ctrl+Enter` sends in Repeater on kitty/alacritty/wezterm and a documented
      fallback works on legacy terminals.
- [ ] Repeater, Fuzzer, and Intercept editors pass the motion matrix.
- [ ] Toggling interception twice leaves no stale request, mode, or telemetry.
- [ ] `:docs` opens a tab, navigates topics, searches, and returns to the workspace.
- [ ] `/find` searches the focused pane and shows visible match highlights.
- [ ] Visual selections are visible in Request and Response viewers, not only editors.
- [ ] Theme switching, `[ui.colors]`, and 256/16/mono output actually change the UI.
- [ ] Proxy Request/Response panes display the captured bytes and scroll correctly.
- [ ] Proxy DNS never freezes input; 128 KiB/1 MiB and HEAD fixtures pass.
- [ ] Event IDs cannot collide; history is bounded; intercept rules work; held requests survive >30 s.
- [ ] SIGHUP reloads the file transactionally; HTTPS Repeater replay stays HTTPS.
- [ ] A held-request forward/drop leaves the intercept queue usable without pressing Esc first.
- [ ] An oversized frame or a bad Fuzzer state cannot terminate the process.
- [ ] Every BUG in §5 has a regression test.
- [ ] `specs/human.md` is readable end-to-end and its run instructions work on a
      clean clone.

---

## 10. How to use this stage with an agent

1. Give the agent **one sub-spec** and the relevant reference section, not the whole
   repo.
2. Require the agent to start by restating the acceptance tests it will run.
3. Require a failing test (or a captured broken frame) before the fix.
4. Require the agent to update the spec status and `STATUS.md` in the same change.
5. Review the diff against the "Non-negotiable recovery rules" in §6.
6. If the agent cannot reproduce the bug, it must stop and write down what it
   observed; do not let it "fix" by guesswork.
7. Merge only when CI is green and the evidence is attached.

> The goal is not to make agents slower. The goal is to make their output
> **checkable**. A spec with a test is checkable; a vague task is not.

---

*Next: [501 — Truth and Trunk](501_truth_and_trunk.md)*
