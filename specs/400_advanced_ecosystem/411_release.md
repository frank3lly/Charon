# Sub-Spec 411 — Release Engineering and v1.0

**Spec ID:** `411_release`  
**Parent:** [Stage 400](400_advanced_ecosystem.md)  
**Deliverable:** 400-14  
**Status:** Implemented (2026-12-20) — single version source `src/version.zig` (`1.0.0`, man date December 2026) wired into `--version`, HAR creator, User-Agent/proxy server headers, man `.TH`, `build.zig.zon`, and enforced by `tools/check_docs.zig`; reproducible ReleaseSafe builds verified bit-identical (same SHA-256) locally and gated in CI/release workflows. `tools/package.zig` builds all release targets (`x86_64-linux`, `aarch64-linux`, `x86_64-macos`, `aarch64-macos`, `x86_64-windows-gnu`) with ReleaseSafe + strip, writes USTAR-with-fixed-mtime/gzip-mtime-0 deterministic `charon-<version>-<target>.tar.gz` bundles (binary, README, LICENSE, CHANGELOG, man page, install guide, minisign.pub), and emits sorted SHA-256 `checksums.txt`; `zig build package` wraps the tool. `build.zig` gains `-Dstrip`, optional `-Dopenssl-prefix`, build-option TLS stub selection for non-native cross targets, package step, and release-file gates in check-files/check-docs. Signing/provenance: committed `docs/minisign.pub`; `.github/workflows/release.yml` triggers on `v*`, refuses dirty trees, verifies annotated signed tag on main and green CI check-run, verifies Zig 0.14.0 + version/tag match, proves two ReleaseSafe builds + two package runs produce identical digests, builds per-runner (ubuntu linux native/aarch64 cross, macos both with OpenSSL prefix for native, windows native tests + artifact), smoke-tests native artifacts with honest labels for cross-compiled outputs, merges/verifies checksums, signs and verifies every artifact with minisign, generates release notes from CHANGELOG + provenance + public key + smoke table + checksums + packaging links, and publishes with `gh release create`. Distribution: MIT `LICENSE`, Keep-a-Changelog `CHANGELOG.md` (1.0.0 plus condensed Stage 500/400 history and known limitations), `docs/install.md` front-and-center MITM CA trust walkthroughs for Linux/macOS/Windows plus checksum/minisign verification, rewritten `README.md` with install/features/measured performance table/known gaps, and prepared packaging manifests for Homebrew, AUR (`charon-bin`), and Scoop under `packaging/` with submission instructions. Verified locally: Linux 489/489 tests, check-docs, check-files, integration, ReleaseSafe, two identical ReleaseSafe hashes, deterministic package checksums, all 5 target package artifacts + checksums, Windows cross/native tests; local-only `specs/STATUS.md` records the release engineering checklist and honest remaining Stage 500/600 gaps.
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
