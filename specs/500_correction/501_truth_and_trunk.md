# Sub-Spec 501 — Truth and Trunk

**Spec ID:** `501_truth_and_trunk`  
**Parent:** [Stage 500](500_correction.md)  
**Deliverable:** 500-01  
**Status:** Required  
**Depends on:** None (first recovery step)  
**Target files:** `.gitignore`, `specs/STATUS.md`, all stage `*.md` status lines, `README.md`, `.github/pull_request_template.md`, git tags/branches

---

## 1. Objective

Make the repository tell the truth. At the end of this sub-spec:

- `main` is the working application, not a stub.
- Every stage document says what is actually true.
- The specs, docs, design reference, and agent skill are tracked by git.
- The stage branch chain is merged, tagged, and safe to delete.
- Merge debris is gone.
- A new contributor or agent can start from `main` without asking "where is the real code?".

This is the first step. Do not fix UI bugs before the trunk is trustworthy.

---

## 2. Evidence to preserve

Record these facts in `specs/STATUS.md` before changing anything:

| Fact | Evidence |
|---|---|
| `main` is a stub | `git ls-tree -r --name-only main` shows 5 files |
| The app is on a branch | `origin/300_fuzzer_polish` contains `src/**` and `tests/**` |
| The chain is linear | `git merge-base --is-ancestor` returns 0 for each pair |
| Specs are ignored | `git check-ignore -v specs/PRD.md` points to `.gitignore:112` |
| Docs are ignored | `git check-ignore -v docs/charon.1` points to `.gitignore:113` |
| Build debris exists | `git ls-tree -r --name-only origin/300_fuzzer_polish \| grep -E '\.(orig\|rej)$'` lists 18 files (15 `.orig`, 3 `.rej`) |
| Statuses are stale | `000` says Completed; `100`/`200`/`300` say Not Started; all have branches |

---

## 3. Trunk strategy

### 3.1 The chosen model

- **`main` is the trunk.** It is always the best runnable application.
- **Stage tags are history.** `stage-000`, `stage-100`, `stage-200`, `stage-300`
  point at the merged stage tips.
- **Stage branches are retired after tagging.** No new commits go to
  `feature/100_foundation`, `100_mitm_core_tui`, `200_intercept_repeater`, or
  `300_fuzzer_polish` after the merge.
- **Future work uses short-lived branches** named by spec:
  `fix/500-504-dock`, `feat/600-601-protocol`, etc.
- **No long-lived "integration" branch.** If a merge is too large, split the work
  into smaller PRs; do not create another parallel trunk.

### 3.2 Merge procedure

The chain is linear, so prefer a fast-forward:

```bash
git switch main
git fetch origin
git merge --ff-only origin/300_fuzzer_polish
```

If the fast-forward fails because `main` has diverged:

1. Create a temporary branch: `git switch -c recovery/merge-stage-300`.
2. Merge the stage chain in order:
   `git merge --no-ff origin/feature/100_foundation`,
   then `origin/100_mitm_core_tui`, then `origin/200_intercept_repeater`, then
   `origin/300_fuzzer_polish`.
3. Resolve conflicts by taking the newer stage's behavior and preserving any
   main-only documentation.
4. Run the full build/test gate from [502](502_build_and_toolchain.md).
5. Fast-forward `main` to the recovery branch only after the gate is green.

Do **not** cherry-pick commit-by-commit. The branches are a linear history; preserve
it with a merge or fast-forward so the stage tags remain meaningful.

### 3.3 Tags and branch cleanup

After the merge is verified:

```bash
git tag -a stage-000 -m "Stage 000 foundation" origin/feature/100_foundation
git tag -a stage-100 -m "Stage 100 MITM and core TUI" origin/100_mitm_core_tui
git tag -a stage-200 -m "Stage 200 intercept and repeater" origin/200_intercept_repeater
git tag -a stage-300 -m "Stage 300 fuzzer and polish" origin/300_fuzzer_polish
git push origin main --tags
```

Then delete the merged remote branches (after confirming the tags exist):

```bash
git push origin --delete feature/100_foundation 100_mitm_core_tui \
  200_intercept_repeater 300_fuzzer_polish
```

Local branches may be deleted with `git branch -d`. Do not delete a branch until the
tag is pushed and visible in the remote.

---

## 4. Make the map trackable

### 4.1 `.gitignore`

Remove these lines:

```
specs
docs
doc.zig
```

Add debris and local artifacts instead:

```
*.orig
*.rej
*.rej.*
*.orig.*
/zig-out/
/.zig-cache/
```

Keep the existing secret-oriented ignores (`*.key`, `*.pem`, `*.crt`, `*.har`,
`*.pcap`, session logs, etc.). Do not accidentally un-ignore CA keys or captures.

After the change:

```bash
git check-ignore -v specs/PRD.md   # must exit non-zero
git check-ignore -v docs/charon.1  # must exit non-zero
git ls-files specs | wc -l          # must be > 0 after `git add specs`
```

### 4.2 Restore missing trunk files

These files exist on the stage branches or in the working tree but are missing from
a clean checkout of the newest branch:

| File | Source | Why it matters |
|---|---|---|
| `docs/charon.1` | `main` working tree / early commit | `build.zig` installs it; missing file breaks `zig build` |
| `docs/Beej-guide.md` | `main` working tree | Networking resource referenced by `human.md` |
| `desing-reference/charon-tui-proposal.html` | `origin/300_fuzzer_polish` | Visual source of truth |
| `.agents/skills/charon-tui-design/SKILL.md` + reference | `origin/300_fuzzer_polish` | Agent-facing design contract |
| `specs/human.md`, `specs/STATUS.md`, `specs/500_correction/**`, `specs/600_agent_mode/**` | this recovery work | The map |

`docs/` and `desing-reference/` must be present in a clean clone of `main`.

Create a root `README.md` (there is none today) that answers:

1. What Charon is.
2. The pinned Zig version and build/test commands.
3. How to run it and proxy `curl`.
4. Where the specs and the human guide live.
5. The current honest status (link to `specs/STATUS.md`).

Fix broken spec references while touching the files:

| File | Broken reference | Correct reference |
|---|---|---|
| `specs/000_foundation/000_foundation.md` | `../docs/PRD.md` | `../PRD.md` |
| `specs/100_mitm_core_tui/100_mitm_core_tui.md` | `../docs/PRD.md` | `../PRD.md` |
| `specs/400_advanced_ecosystem/400_advanced_ecosystem.md` | `../docs/PRD.md` | `../PRD.md` |

The design reference links use the misspelled directory `desing-reference/`. Keep the
spelling for now (the branch and skill references use it) and add a one-line note in
the README; renaming it is a separate mechanical change that must update every link.

### 4.3 Remove merge debris

Delete every `.orig` and `.rej` file. They are evidence of a failed conflict
resolution, not source code. If a `.rej` contains a change that still matters, port
it into the current file and add a test; do not commit the reject file.

```bash
git ls-files | grep -E '\.(orig|rej)$'
```

The command must print nothing after the cleanup.

---

## 5. Tell the truth in every stage document

Update the header of each stage document and add a short "Reality" note. The status
values are:

- **Not Started** — no implementation exists.
- **In Progress** — implementation exists but the exit criteria are not met.
- **Implemented, unmerged** — code exists on a branch, not on `main`.
- **Implemented** — code is on `main` and the exit criteria have evidence.
- **Superseded** — replaced by a newer spec (link it).

Recommended status lines after the merge:

| File | Status line |
|---|---|
| `000_foundation/000_foundation.md` | `**Status:** Implemented (merged in Stage 500)` |
| `100_mitm_core_tui/100_mitm_core_tui.md` | `**Status:** Implemented (merged in Stage 500; UI corrections tracked in Stage 500)` |
| `200_intercept_repeater/200_intercept_repeater.md` | `**Status:** Implemented (merged in Stage 500; UX corrections tracked in Stage 500)` |
| `300_fuzzer_polish/300_fuzzer_polish.md` | `**Status:** Implemented with known defects (merged in Stage 500; recovery in Stage 500)` |
| `400_advanced_ecosystem/400_advanced_ecosystem.md` | `**Status:** Not Started` |

Do not mark a stage "Implemented" until [508](508_quality_gates.md) provides the
evidence. Until then, use "Implemented, unmerged" or "Implemented with known defects".

### 5.1 Evidence you will find (and must record)

| Stage | Current claim | Evidence of implementation | Evidence still missing |
|---|---|---|---|
| 000 | Completed | 7 commits, 28 files, all 001–006 modules present | 0/8 stage exit criteria checked; no curl/TUI/RSS gate |
| 100 | Not Started | 7 commits, 65 files; sub-specs 101–107 have 59/59 boxes checked | Stage exit 2/12; no HTTPS MITM end-to-end or 100-connection test |
| 200 | Not Started | 9 commits, 75 files; 201–208 modules present | 0/13 stage exit criteria; no macOS/kqueue CI or golden snapshots |
| 300 | Not Started | 11 commits, 139 files; 301–311 modules present | 0/15 stage exit criteria; the "acceptance" test is synthetic, not e2e |

This table is the proof that "Not Started" is false. Update the stage files and
`STATUS.md` with the same table (or a link to it).

---

## 6. Create the status dashboard

`specs/STATUS.md` is the single page a human or agent reads before starting work. It
must contain, at minimum:

1. The one-paragraph truth (trunk vs branches).
2. Stage status table with evidence.
3. Build/test truth (Zig version, build command, known failures).
4. User-visible defect list linked to corrective specs.
5. The Stage 500 exit checklist.
6. Document precedence rules.

Update it in the same PR as any status change. A stale dashboard is worse than no
dashboard because it teaches people to distrust the map.

---

## 7. Repository hygiene

### 7.1 Commit messages

Use conventional commits:

```
fix(tui): keep dock visible while suggestions are open
feat(editor): route normal-mode motions to active buffer
docs(spec): mark stage 300 implemented with known defects
test(pty): add golden frame for proxy at 120x40
```

Forbidden: `correct stage 300`, `fix stuff`, `wip`, `final`, `final2`.

### 7.2 Pull request template

Create `.github/pull_request_template.md` with this checklist:

```markdown
## What changed
- Spec ID:
- User-visible behavior:
- Screenshots/PTY frames (before/after):

## Evidence
- [ ] Failing test/capture added first (or explanation why not possible)
- [ ] `zig build` passes
- [ ] `zig build test` passes within timeout
- [ ] Golden frames updated and reviewed
- [ ] `specs/STATUS.md` updated
- [ ] Relevant help topic / `human.md` updated
- [ ] No `.orig`, `.rej`, conflict markers, or silenced errors

## Risk
- Rollback plan:
- Known limitations:
```

### 7.3 Branch protection

Require on `main`:

- CI green (build, unit, integration, golden frames).
- At least one review.
- No force pushes.
- Linear history if possible.

If branch protection cannot be enabled in this environment, document the manual
equivalent in `STATUS.md`.

---

## 8. Acceptance tests

Run these from a fresh clone and record the output in the PR:

```bash
# 1. The trunk is the app
git clone <repo> charon-clean
cd charon-clean
ls src/net src/http src/tui src/proxy src/repeater src/fuzzer

# 2. The map is tracked
git ls-files specs | wc -l                 # > 0
git ls-files docs  | wc -l                 # > 0
git check-ignore specs/PRD.md; echo $?      # non-zero
git check-ignore docs/charon.1; echo $?     # non-zero

# 3. The reference is present
test -f desing-reference/charon-tui-proposal.html
test -f .agents/skills/charon-tui-design/SKILL.md

# 4. No debris
git ls-files | grep -E '\.(orig|rej)$'      # no output

# 5. History is preserved
git tag -l 'stage-*'                        # stage-000 ... stage-300
git merge-base --is-ancestor stage-300 main; echo $?  # 0

# 6. Status is honest
grep -n 'Status' specs/000_foundation/000_foundation.md
grep -n 'Status' specs/300_fuzzer_polish/300_fuzzer_polish.md
```

The build itself is covered by [502](502_build_and_toolchain.md); 501 is complete when
the repository layout, tracked files, statuses, tags, and debris checks pass.

---

## 9. Definition of done

- [ ] `main` contains the full Stage 000–300 application.
- [ ] Stage tags `stage-000` through `stage-300` exist and are pushed.
- [ ] Merged stage branches are deleted remotely (after tags are verified).
- [ ] `specs`, `docs`, `desing-reference`, and `.agents` are tracked.
- [ ] `docs/charon.1` is present on `main`.
- [ ] `.gitignore` ignores build debris and secrets, not the map.
- [ ] No `.orig`/`.rej` files remain.
- [ ] Stage status lines and `STATUS.md` match reality.
- [ ] PR template and branch protection/checklist are in place.
- [ ] A new contributor can answer "where is the app?" by reading `STATUS.md` and
      `human.md` only.
