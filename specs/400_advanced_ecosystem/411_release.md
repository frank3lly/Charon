# Sub-Spec 411 — Release Engineering and v1.0

**Spec ID:** `411_release`  
**Parent:** [Stage 400](400_advanced_ecosystem.md)  
**Deliverable:** 400-14  
**Status:** Required for Stage 400 (final)  
**Depends on:** all other 400 sub-specs, Stage 500/600 exit criteria  
**Target files:** `.github/workflows/release.yml` (new; SSH-push discipline per STATUS history), `tools/package.zig` (new), `CHANGELOG.md` (new), `LICENSE` (new, MIT), `README.md`, `docs/charon.1`, `docs/install.md`, `specs/STATUS.md`, `bench/baseline-*.json`

---

## 1. Objective

Ship v1.0: reproducible signed binaries for Linux/macOS (and Windows via
[408](408_windows.md)), a changelog, an install story, and a checklist that
makes "1.0" mean something. This is the last sub-spec; it runs only when the
rest of Stage 400's exit criteria are green.

## 2. Release definition

v1.0 is legitimate when:

- Stage 500 exit criteria: all met (STATUS checklist fully checked).
- Stage 600 (agent mode): shipped — the PRD's differentiation needs it.
- All 400 sub-specs: implemented with their acceptance tests in CI.
- CI on `main`: build, unit, integration, golden/PTY, check-files,
  check-docs, bench smoke — all green.
- Known-defects ledger: no S0/S1 open; S2s documented in the release notes.

## 3. Requirements

### 3.1 Reproducible builds

1. `zig build -Doptimize=ReleaseSafe` must be bit-for-bit reproducible for a
   given (source, Zig version, target) — verified by building twice in CI and
   comparing SHA-256. Any non-reproducible element (embedded timestamps,
   paths) is fixed or documented.
2. Release targets: `x86_64-linux`, `aarch64-linux`, `x86_64-macos`,
   `aarch64-macos`, `x86_64-windows-gnu`.
3. `tools/package.zig` builds each target, strips debug info, emits
   `charon-<version>-<target>.tar.gz` with a bundled `README` + `LICENSE` +
   man page and writes an `checksums.txt` (SHA-256 per artifact).

### 3.2 Signing and provenance

4. All artifacts signed with **minisign** (or cosign keyless if the repo
   adopts GitHub OIDC); the public key is committed as
   `docs/minisign.pub` and printed in the release notes.
5. CI attests the exact Zig version and commit SHA for each artifact; the
   release workflow refuses to run on a dirty tree.

### 3.3 Automation

6. `.github/workflows/release.yml` (pushed via the SSH route — see the
   workflow-scope note in STATUS history):
   - triggers on tag `v*`;
   - builds + signs + attaches artifacts + generates release notes from
     `CHANGELOG.md`;
   - smoke-tests each artifact on its runner (linux native, macos native,
     windows via [408]; cross-compiled aarch64 binaries get an
     emulation-free sanity check: run `charon --version` + a loopback
     capture where a runner exists, otherwise record `cross-compiled, not
     smoke-tested` honestly in the notes).
7. Tags are annotated and signed; the workflow verifies the tag exists on
   `main` with green CI.

### 3.4 Changelog and versioning

8. `CHANGELOG.md` follows Keep a Changelog; entries start at the Stage 500
   recovery (the honest restart) — a condensed history from `git log` by
   scope, not a wall of every commit.
9. SemVer from 0.x → **1.0.0**; the version string moves from hardcoded
   `charon 0.1.0` to a generated constant (`--version` reads it; the HAR
   creator field and the man page .TH date use it too — one source).

### 3.5 Distribution

10. `README.md` quick install: download from Releases + `docs/install.md`
    with per-OS CA install walkthroughs (the MITM story must be front and
    center — trusting a proxy CA is a big deal).
11. Package-manager submissions (PR, not merge, is the deliverable):
    - Homebrew tap (`charon` formula);
    - AUR (`charon-bin`);
    - Scoop manifest for Windows.
12. `LICENSE` (MIT) — it's referenced by README/PRD but doesn't exist yet;
    adding it is a precondition for any external distribution.

## 4. Acceptance criteria

- [ ] Two CI builds of the same commit produce identical artifact hashes.
- [ ] Tag `v1.0.0-rc1` produces a complete release: 5 artifacts, signatures,
      checksums, generated notes, all smoke tests green or honestly labeled.
- [ ] `charon --version`, HAR creator, and man page share one version source.
- [ ] `CHANGELOG.md`, `LICENSE`, `docs/install.md` present and accurate.
- [ ] Packaging PRs opened (brew/AUR/scoop) with links recorded in the
      release notes.
- [ ] README install instructions verified by a contributor on a clean
      machine (fresh VM/clean clone).
- [ ] STATUS's v1.0 checklist fully checked; no S0/S1 open.

## 5. Definition of done

- [ ] Reproducibility proven; artifacts signed; provenance in notes.
- [ ] Release automation one-tag-to-publish with verification gates.
- [ ] Honest smoke-test labeling per artifact.
- [ ] Docs complete; LICENSE in place; changelog current.
- [ ] The v1.0 checklist in §2 is all green — measured, not asserted.
