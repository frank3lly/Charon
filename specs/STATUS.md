# Charon — Reality Dashboard

**Last verified:** 2026-12-09  
**Verified against:** local checkout at `main` + branch tips listed below  
**Rule:** if this file disagrees with a stage document, this file wins until the stage document is updated with evidence.

---

## 1. The one-paragraph truth

`main` is a two-source-file stub. The working application lives on a linear chain of
stage branches (`feature/100_foundation` → `100_mitm_core_tui` →
`200_intercept_repeater` → `300_fuzzer_polish`). The branch chain is clean: each stage
descends from the previous one, and `300_fuzzer_polish` contains all prior work. The
specs and docs folders were ignored by `.gitignore`; they are now unignored in the
working tree but still need to be committed before a clean clone contains the map.
The design reference and a root README have been restored in the working tree. Several
stage documents claimed "Not Started" for code that exists; those status lines have
been corrected. The default build of the newest branch still fails because
`docs/charon.1` was never carried over.

---

## 2. Stage status

| Stage | Document status | Reality | Honest status |
|---|---|---|---|
| 000 Foundation | Implemented, unmerged | Implemented on `feature/100_foundation`; not merged to `main` | **Implemented, unmerged** |
| 100 MITM & Core TUI | Implemented, unmerged | Implemented on `100_mitm_core_tui`; not merged | **Implemented, unmerged** |
| 200 Intercept & Repeater | Implemented, unmerged | Implemented on `200_intercept_repeater`; not merged | **Implemented, unmerged** |
| 300 Fuzzer & Polish | Implemented with defects, unmerged | Implemented on `300_fuzzer_polish`; not merged; known UX and build defects | **Implemented with defects, unmerged** |
| 400 Advanced Ecosystem | Not Started | No implementation | **Not started** |
| 500 Corrective Recovery | This document | Active recovery plan | **In progress** |
| 600 Agent Mode | This document | Planned after 500 | **Not started** |

---

## 3. Repository and build truth

| Check | Result on 2026-12-09 |
|---|---|
| `main` contents | Tracked HEAD has `.gitignore`, `build.zig`, `build.zig.zon`, `src/main.zig`, `src/root.zig` only; recovery files are untracked |
| Working app branch | `origin/300_fuzzer_polish` at `75330ed` |
| Branch ancestry | linear: foundation → 100 → 200 → 300 |
| Specs tracked by git | **No, but unignored** — `.gitignore` no longer hides `specs`; run `git add specs` |
| Docs tracked by git | **No, but unignored** — run `git add docs` |
| Design reference in main | **Restored in working tree** — `desing-reference/` and `.agents/`; needs commit |
| Root README | **Restored in working tree** — needs commit |
| Zig version in specs | 0.14.0 |
| Zig version installed system-wide | 0.17.0 (`~/.zvm/0.14.0/zig` also available) |
| `zig build` on `main` | **Fails** (`b.args` removed in Zig 0.17; main mixes 0.16/0.17 templates with an older build script) |
| `zig build` on branch 300 | **Fails** until `docs/charon.1` is copied into the branch |
| `zig build test` on branch 300 | **Hangs** (observed >30 minutes with three idle test processes) |
| Debug binary on branch 300 | Runs; 10.8 MB; dynamically linked to `libssl.so.3` / `libcrypto.so.3` |
| Committed merge debris | 18 files (15 `.orig`, 3 `.rej`) on branch 300 |
| `build.zig.zon` package paths | Only `build.zig`, `build.zig.zon`, `src` — omits `vendor`, `tests`, `tools`, `bench`, `docs` |
| Stage exit criteria | 000: 0/8; 100: 2/12; 200: 0/13; 300: 0/15 |
| "Stage 300 Acceptance" test | Synthetic: no fixture server, proxy, TLS, or attack runtime |

---

## 4. User-visible defects (the canonical IDs)

The full ledger lives in [Stage 500 §5](500_correction/500_correction.md#5-bug-ledger).
This is the short list a human should know.

| ID | Symptom | Owner spec |
|---|---|---|
| BUG-01 | The app on `main` is a stub; the real app is on an unmerged branch | [501](500_correction/501_truth_and_trunk.md) |
| BUG-02 | Specs/docs/design references were ignored by git | [501](500_correction/501_truth_and_trunk.md) |
| BUG-03 | Default build fails on a clean checkout | [502](500_correction/502_build_and_toolchain.md) |
| BUG-04 | `zig build test` hangs; no timeout | [502](500_correction/502_build_and_toolchain.md) |
| BUG-05 | The UI does not match the reference | [503](500_correction/503_design_fidelity.md) |
| BUG-06 | The contextual action/option bar is always visible | [503](500_correction/503_design_fidelity.md) |
| BUG-07 | Literal `FOCUS` labels instead of pane/workspace highlight | [503](500_correction/503_design_fidelity.md) |
| BUG-08 | `/` and `:` flicker and erase the command dock | [504](500_correction/504_command_dock.md) |
| BUG-09 | Tab/Shift-Tab/Enter do not behave like Neovim completion | [504](500_correction/504_command_dock.md) |
| BUG-10 | `Ctrl+Enter` does not send in Repeater | [505](500_correction/505_editor_motions.md) |
| BUG-11 | No Vim motions in Repeater/Fuzzer/Intercept editors | [505](500_correction/505_editor_motions.md) |
| BUG-12 | `x` toggles intercept when the user means "delete character" | [505](500_correction/505_editor_motions.md) |
| BUG-13 | Toggling interception leaves stale state in the Proxy tab | [506](500_correction/506_intercept_reset.md) |
| BUG-14 | `:docs` does not exist | [507](500_correction/507_docs_workspace.md) |
| BUG-15 | Dashboard placeholder; Settings fake navigation | [503](500_correction/503_design_fidelity.md) |
| BUG-16 | Fuzzer payload rows repeat; action bar overflows | [503](500_correction/503_design_fidelity.md) |
| BUG-17 | No agent/headless command interface | [600](600_agent_mode/600_agent_mode.md) |
| BUG-18 | No golden-frame, PTY, or real end-to-end gates | [508](500_correction/508_quality_gates.md) |
| BUG-19 | Search only works for Proxy history; text matches invisible | [509](500_correction/509_search_and_visual.md) |
| BUG-20 | Theme switching and `[ui.colors]` do nothing | [503](500_correction/503_design_fidelity.md) |
| BUG-21 | Proxy detail panes show synthetic data, not captured bytes | [503](500_correction/503_design_fidelity.md) |
| BUG-22 | `.intercept` input mode ignores every key except Esc | [505](500_correction/505_editor_motions.md) |
| BUG-23 | A 128 KiB frame overflow can terminate the app | [508](500_correction/508_quality_gates.md) |
| BUG-24 | Advertised commands lie (`/sort`); errors are swallowed | [503](500_correction/503_design_fidelity.md) / [508](500_correction/508_quality_gates.md) |
| BUG-25 | Proxy DNS blocks the UI | [510](500_correction/510_proxy_repeater_correctness.md) |
| BUG-26 | 64 KiB transport limit contradicts config; HEAD can hang | [510](500_correction/510_proxy_repeater_correctness.md) |
| BUG-27 | Event IDs collide; TUI history is unbounded | [510](500_correction/510_proxy_repeater_correctness.md) |
| BUG-28 | Intercept rules ignored; held requests die at 30 s | [510](500_correction/510_proxy_repeater_correctness.md) / [506](500_correction/506_intercept_reset.md) |
| BUG-29 | SIGHUP reloads defaults and misses settings | [510](500_correction/510_proxy_repeater_correctness.md) |
| BUG-30 | HTTPS Repeater replay is downgraded to HTTP | [510](500_correction/510_proxy_repeater_correctness.md) |
| BUG-31 | Partial init can leave the terminal raw; resolver join hangs | [510](500_correction/510_proxy_repeater_correctness.md) |

---

## 5. What must be true before Stage 500 is done

- [ ] A clean clone of `main` builds with pinned Zig 0.14.0 and `zig build test` completes under a timeout.
- [ ] `git ls-files specs` is non-empty and `.gitignore` no longer hides specs/docs.
- [ ] `main` contains all Stage 000–300 work; branches are tagged and safe to delete.
- [ ] The reference design lives in the trunk and the TUI matches it at 80×24, 100×30, and 120×40.
- [ ] The action/option bar is off by default and can be enabled in config.
- [ ] No literal `FOCUS` label is required to see focus.
- [ ] The command dock never flickers or disappears; Tab cycles, Enter accepts, Esc closes.
- [ ] Repeater/Fuzzer/Intercept editors have real Vim motions; `Ctrl+Enter` (and a documented fallback) sends.
- [ ] Toggling interception leaves no stale held request or `INTERCEPT` state.
- [ ] `:docs` opens a real Docs tab.
- [ ] `/find` searches the focused pane and highlights matches.
- [ ] Visual selections are visible in viewers; theme switching works.
- [ ] Proxy detail panes show captured bytes; Proxy DNS does not freeze input.
- [ ] Event IDs cannot collide; history is bounded; intercept rules work.
- [ ] SIGHUP reloads the file; HTTPS Repeater replay stays HTTPS.
- [ ] Oversized frames and safe renderer fallbacks cannot terminate the app.
- [ ] Every fix above has an automated regression test and an updated spec status.

---

## 6. Document precedence

1. `specs/STATUS.md` (observed reality, with evidence)
2. `specs/500_correction/*` and `specs/600_agent_mode/*` (corrective requirements)
3. `specs/PRD.md` (product intent)
4. Stage 000–400 specs (historical plans; update them when they lie)

When a corrective spec intentionally changes a PRD rule, it says so in its
**Amendments** section. The amendment wins until the PRD is updated.
