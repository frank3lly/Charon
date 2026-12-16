# Charon

A terminal HTTP/HTTPS intercepting proxy written in Zig. Charon is aimed at the same
core workflows as Burp Suite's Proxy, Repeater, and Intruder, but as a keyboard-driven
terminal application.

> **Read this first:** [`specs/human.md`](specs/human.md) is the map of the project:
> what it is, how it works, why it currently feels broken, and the recovery plan.

## Current status (honest)

The working application lives on the stage branch `300_fuzzer_polish`. The `main`
branch is a stub until Stage 500 merges the stage chain. The specs and docs are now
unignored and ready to commit, and [`specs/STATUS.md`](specs/STATUS.md) is the source
of truth for what is real, partial, or broken.

- **Stage 500** — corrective recovery: trunk, build, design fidelity, command dock,
  editors, intercept reset, docs, search, core correctness, quality gates.
- **Stage 600** — agent mode: headless JSON control protocol.

Do not start Stage 400 features until Stage 500 is green.

## Build

Charon currently targets **Zig 0.14.0**. A 0.17 migration is a separate project.

```bash
~/.zvm/0.14.0/zig build
./zig-out/bin/charon --port 8080
```

Requirements: Zig 0.14.0, OpenSSL development headers/libraries (`libssl-dev` on
Debian/Ubuntu), and a terminal of at least 80x24.

> Until Stage 502, a clean checkout of `300_fuzzer_polish` may fail at install because
> `docs/charon.1` was ignored by git. See `specs/STATUS.md` and the Build Doctor in
> `specs/500_correction/502_build_and_toolchain.md`.

## Quick start

```bash
# Plain HTTP
curl -x http://127.0.0.1:8080 http://example.com

# HTTPS MITM: install ~/.config/charon/ca/cert.pem in your trust store first
curl -x http://127.0.0.1:8080 https://example.com
```

The first run generates a Root CA under `~/.config/charon/ca/` and prints its
fingerprint and install instructions.

## Test

```bash
~/.zvm/0.14.0/zig build test
```

The default suite is known to hang on the Stage 300 branch (BUG-04); use `timeout` and
see `specs/500_correction/502_build_and_toolchain.md`. Stage 508 makes the gates real.

## Documentation

| Document | Purpose |
|---|---|
| [`specs/human.md`](specs/human.md) | The human guide: architecture, bugs, recovery, resources |
| [`specs/STATUS.md`](specs/STATUS.md) | Reality dashboard and stage status |
| [`specs/500_correction/500_correction.md`](specs/500_correction/500_correction.md) | Recovery master plan |
| [`specs/600_agent_mode/600_agent_mode.md`](specs/600_agent_mode/600_agent_mode.md) | Agent control plan |
| [`desing-reference/charon-tui-proposal.html`](desing-reference/charon-tui-proposal.html) | Visual source of truth |
| [`docs/charon.1`](docs/charon.1) | Man page |

## License

MIT (per the PRD). See the eventual `LICENSE` file; it is not present yet.
