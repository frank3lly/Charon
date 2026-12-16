# Sub-Spec 502 — Build and Toolchain

**Spec ID:** `502_build_and_toolchain`  
**Parent:** [Stage 500](500_correction.md)  
**Deliverable:** 500-02  
**Status:** Required  
**Depends on:** [501](501_truth_and_trunk.md)  
**Target files:** `.zigversion`, `build.zig`, `build.zig.zon`, `.github/workflows/ci.yml`, `docs/charon.1`, `scripts/*`, `README.md`, `specs/STATUS.md`

---

## 1. Objective

Make the build boring. A new contributor should clone the trunk, see one Zig version,
run one command, and get a working binary and a finishing test suite.

At the end of this sub-spec:

- Zig **0.14.0** is the only supported toolchain for this recovery.
- `zig build` succeeds on a clean clone.
- `zig build test` finishes within a documented timeout.
- Slow and environment-dependent tests are separate steps.
- The OpenSSL dependency is explicit, checked, and documented.
- `docs/charon.1` is present and installed, or its absence is a hard, early, readable error.
- CI runs the same commands on the same version.

---

## 2. Why 0.14.0, not 0.17

The entire implementation and every stage spec target Zig 0.14.0. The installed
system compiler is 0.17.0; `~/.zvm/0.14.0/zig` is also available. `main` currently
contains a 0.16/0.17 project template (`std.process.Init`, `std.Io`, `minimum_zig_version = "0.16.0"`)
mixed with a build script that uses `b.args`, which was removed in 0.17.

Choosing 0.17 would force a rewrite of the app's I/O, process, and build APIs before
any user-visible bug can be fixed. That is a separate migration project. **Recovery
uses 0.14.0.**

### 2.1 Pin the version

Add `.zigversion` at the repository root:

```
0.14.0
```

Update `build.zig.zon`:

```zig
.minimum_zig_version = "0.14.0",
```

Update the README and `specs/STATUS.md` to say:

```
Charon currently builds with Zig 0.14.0.
A 0.17 migration is tracked separately and is not part of Stage 500.
```

Add a build-time check that fails with a readable message if the compiler major/minor
does not match. Zig exposes the version at comptime:

```zig
const builtin = @import("builtin");
comptime {
    if (builtin.zig_version.major != 0 or builtin.zig_version.minor != 14) {
        @compileError("Charon requires Zig 0.14.0; see .zigversion");
    }
}
```

If a hard compile error is too aggressive for experimentation, use a build-step
warning plus CI enforcement. Do not silently accept a different compiler.

---

## 3. Replace the main build script

`main`'s `build.zig` is a generated template that does not describe Charon. Replace it
with the Stage 300 build script (the one that builds the actual app) and fix it.

### 3.1 Required build graph

The build must define these steps:

| Step | Purpose | Must work on a clean clone |
|---|---|---|
| `zig build` | Build `charon` in Debug and install it | Yes |
| `zig build -Doptimize=ReleaseSafe` | Production-ish binary | Yes |
| `zig build run -- [args]` | Run the app | Yes |
| `zig build test` | Unit tests only, bounded | Yes |
| `zig build test-integration` | Fixture-server integration tests | Yes |
| `zig build test-golden` | PTY/golden-frame tests | Yes |
| `zig build test-scale` | Slow scale/benchmark tests | Optional / nightly |
| `zig build check-docs` | Docs/man/command coverage | Yes |
| `zig build check-files` | Required files exist before install | Yes |

`test` must not depend on `test-scale` by default. A developer should not wait for a
two-million-record test to learn that a parser unit test failed.

### 3.2 Required-file check

The current build fails late, during install, with:

```
error: unable to update file from '.../docs/charon.1' ... FileNotFound
```

Add an early `check-files` step that verifies:

- `docs/charon.1`
- `desing-reference/charon-tui-proposal.html`
- `.agents/skills/charon-tui-design/SKILL.md`
- `src/root.zig`, `src/main.zig`
- `vendor/brotli/include/brotli/decode.h`

and prints the missing path plus the recovery command. The install step should depend
on this check.

Alternatively, if the man page is generated, make generation a dependency of install
and fail in the generator, not in the copy. Either way, the error must be actionable.

### 3.3 Test timeouts

The current `zig build test` was observed running for more than 30 minutes with three
idle test processes (0% CPU). That is a deadlock, not a slow test.

Requirements:

1. Every integration test that starts a server, thread, pipe, or child process must
   have a deadline and a cleanup path.
2. The test runner must not wait forever on stdin. If a test constructs a `Terminal`,
   it must use a fake/PTY input, not the real stdin.
3. Add a CI step timeout (for example 10 minutes for `test`, 20 for
   `test-integration`).
4. Add a `--test-filter`-friendly layout so a single hanging test can be isolated.
5. Run unit tests with `std.testing.allocator` and fail on leaks.

### 3.4 Package metadata

`build.zig.zon` currently lists only `build.zig`, `build.zig.zon`, and `src` in
`.paths`. A packaged/fetched build would omit `vendor/brotli`, `tests`, `tools`,
`bench`, and `docs`, so it cannot build the real binary. Add every required path:

```zig
.paths = .{
    "build.zig",
    "build.zig.zon",
    "src",
    "vendor",
    "tests",
    "tools",
    "bench",
    "docs",
    "desing-reference",
    ".agents",
},
```

If a path is intentionally excluded (for size), document why and ensure the build does
not require it.

### 3.5 Test split

Recommended split:

| Suite | Contents | Time budget |
|---|---|---|
| `test` | Pure unit tests: parsers, ring buffer, editor, command parser, theme, filter, scope, help | ≤ 5 min |
| `test-integration` | Loopback HTTP/HTTPS fixtures, proxy pipeline, intercept, repeater, export, docs | ≤ 10 min |
| `test-golden` | PTY frames at 80×24 / 100×30 / 120×40 | ≤ 5 min |
| `test-scale` | Two-million-result ledger, large wordlist, benchmarks | nightly / manual |

The exact split may differ, but `test` must be reliable enough to run on every save.

---

## 4. OpenSSL and linking

The Stage 300 binary currently links dynamically:

```
libssl.so.3
libcrypto.so.3
libc.so.6
```

and is 10.8 MB in Debug. That contradicts the PRD's "single static binary" claim. The
recovery does not require solving static TLS today, but it requires honesty.

### 4.1 Decision for Stage 500

- **Document the dependency:** building requires OpenSSL development headers and
  libraries (`libssl-dev` on Debian/Ubuntu, `openssl` on Arch/macOS).
- **Check it early:** a `check-deps` step or a clear linker error in the README.
- **CI installs it explicitly.**
- **Stop claiming a static single binary** until `ldd` confirms it. Add an `ldd` line
  to the release notes and `STATUS.md`.
- **Spike a static/vendored TLS path** only if it does not block the recovery. Record
  the result in `specs/STATUS.md` as a follow-up; do not silently swap TLS libraries.

### 4.2 Release artifact check

Add a script that prints:

```
file zig-out/bin/charon
ldd zig-out/bin/charon
stat -c '%s bytes' zig-out/bin/charon
```

The release checklist records the output. A binary with unexpected dynamic libraries
is not a release blocker by itself, but it must be disclosed.

---

## 5. CI

### 5.1 Required jobs

```yaml
name: CI
on:
  push:
    branches: [main]
  pull_request:
    branches: [main]

jobs:
  linux-debug:
    runs-on: ubuntu-latest
    timeout-minutes: 20
    steps:
      - uses: actions/checkout@v4
      - uses: mlugg/setup-zig@v1
        with:
          version: 0.14.0
      - run: sudo apt-get update && sudo apt-get install -y libssl-dev
      - run: zig build
      - run: zig build test
      - run: zig build test-integration
      - run: zig build test-golden
      - run: zig build check-docs
      - run: zig build check-files

  linux-release:
    runs-on: ubuntu-latest
    timeout-minutes: 20
    steps:
      - uses: actions/checkout@v4
      - uses: mlugg/setup-zig@v1
        with:
          version: 0.14.0
      - run: sudo apt-get update && sudo apt-get install -y libssl-dev
      - run: zig build -Doptimize=ReleaseSafe
      - run: file zig-out/bin/charon
      - run: ldd zig-out/bin/charon || true
```

Add a macOS job if a runner is available. If not, document that macOS is untested in
CI and run it manually before release.

The current CI triggers only `main` and `feature/*`, so the stage branches
(`100_mitm_core_tui`, `200_intercept_repeater`, `300_fuzzer_polish`) were never tested.
It also has no `timeout-minutes`, no `check-docs`, no scale/bench, no macOS, and no
PTY/golden job. After Stage 501, `main` is the only branch that needs CI.

### 5.2 CI hygiene rules

- No job may depend on a branch that is not `main` after Stage 501.
- No job may download secrets or use network access for unit tests.
- A red CI must block merge.
- The test step has a timeout; a timeout is a failure, not "still running".
- Cache `.zig-cache` keyed by Zig version and `build.zig.zon`.
- Upload golden-frame diffs as artifacts when a visual test fails.

---

## 6. Developer commands

Document these in the README and `human.md`:

```bash
# Toolchain
~/.zvm/0.14.0/zig version        # or: zvm use 0.14.0 && zig version

# Build
zig build                         # Debug binary: zig-out/bin/charon
zig build -Doptimize=ReleaseSafe  # release-safe binary

# Test
zig build test                    # unit tests, bounded
zig build test-integration        # loopback fixtures
zig build test-golden             # PTY frames
zig build test-scale              # slow; not part of `test`

# Docs
zig build check-docs
zig build check-files

# Run
zig build run -- --port 8080
./zig-out/bin/charon --port 8080
```

Add `justfile` or `Makefile` aliases only if they are optional sugar; the Zig commands
remain the source of truth.

---

## 7. Build Doctor

Add this troubleshooting table to the README:

| Symptom | Cause | Fix |
|---|---|---|
| `no field named 'args' in struct 'Build'` | Using Zig 0.17 with a 0.14 build script | `~/.zvm/0.14.0/zig build` or `zvm use 0.14.0` |
| `unable to update file ... docs/charon.1` | Man page missing from branch | Restore `docs/charon.1`; run `zig build check-files` |
| `error: unable to find dynamic system library 'ssl'` | OpenSSL headers/libs missing | Install `libssl-dev` / `openssl` |
| Test hangs with no output | Integration test deadlock or stdin wait | Run `zig build test` with timeout; isolate with `--test-filter`; see §3.3 |
| `error: FileNotFound ... vendor/brotli` | Submodule/vendor tree missing | Restore `vendor/brotli` from Stage 300 |
| Release binary is unexpectedly large | Debug build or debug info | Use `-Doptimize=ReleaseSafe`; record size and `ldd` |

---

## 8. Acceptance tests

Run from a clean clone:

```bash
# Toolchain
test -f .zigversion
grep -q '^0.14.0$' .zigversion

# Build
zig build
test -x zig-out/bin/charon

# Tests
timeout 600 zig build test
timeout 1200 zig build test-integration
timeout 600 zig build test-golden

# Docs/files
zig build check-files
zig build check-docs

# Binary truth
file zig-out/bin/charon
ldd zig-out/bin/charon || true
```

All commands must exit 0 (except `ldd` on a static binary, which is allowed to report
"not a dynamic executable"). The PR records the `file`, `ldd`, and size output.

---

## 9. Definition of done

- [ ] `.zigversion` contains `0.14.0`; `build.zig.zon` agrees.
- [ ] `main`'s generated 0.16/0.17 template is gone; the real build script is used.
- [ ] `zig build` succeeds on a clean clone.
- [ ] `zig build test` completes under the documented timeout, with no deadlock.
- [ ] Slow tests are separated and documented.
- [ ] `docs/charon.1` is tracked and installed, or generated before install.
- [ ] Required-file check fails early with an actionable message.
- [ ] OpenSSL dependency is documented and installed in CI.
- [ ] CI uses Zig 0.14.0 and runs build, unit, integration, golden, docs, and files checks.
- [ ] Binary `file`/`ldd`/size are recorded in `STATUS.md`.
- [ ] Build Doctor is in the README.
- [ ] No `.orig`/`.rej` or generated `zig-out` artifacts are committed.
