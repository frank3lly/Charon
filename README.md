# Charon

A terminal HTTP/HTTPS intercepting proxy written in Zig. Charon is aimed at the same
core workflows as Burp Suite's Proxy, Repeater, and Intruder, but as a keyboard-driven
terminal application.

> **Read this first:** [`specs/500_correction/500_correction.md`](specs/500_correction/500_correction.md)
> is the recovery plan and its verified progress table. A personal guide
> (`specs/human.md`) and a live status dashboard (`specs/STATUS.md`) are kept
> local-only on the maintainer's machine by design; the repo itself carries the
> specs and the man page.

## Current status (honest)

> **2026-12-16 — Stage 500 recovery landed on `main`.** The stage chain
> (000–300) is merged, tagged (`stage-000`…`stage-300`), and the retired branches are
> deleted. The build is pinned to Zig 0.14.0 and passes on a clean clone; the unit
> suite runs in ~30 s (398/398, deadlock fixed) and integration passes. The worst
> backlog bugs are fixed: dock flicker, Tab/Enter completion, editor motions,
> Ctrl+Enter/Ctrl-S sends, intercept toggle reset, intercept rules, HEAD hangs,
> HTTPS replay, the always-on option bar, literal FOCUS labels, and `:docs`.
>
> Still open (tracked in the Stage 500 master's progress table):
> Proxy detail panes render synthetic bytes, themes are unwired, Dashboard/Settings
> are placeholders, proxy DNS blocks the UI, and the golden-frame harness is unbuilt.

- **Stage 500** — corrective recovery: trunk ✅, build ✅, dock ✅, editors ✅,
  intercept ✅, docs ✅; design fidelity and quality gates in progress.
- **Stage 600** — agent mode: headless JSON control protocol (specs ready).

## Build

Charon currently targets **Zig 0.14.0**. A 0.17 migration is a separate project.

```bash
~/.zvm/0.14.0/zig build
./zig-out/bin/charon --port 8080
```

Requirements: Zig 0.14.0, OpenSSL development headers/libraries (`libssl-dev` on
Debian/Ubuntu), and a terminal of at least 80x24.

> Until Stage 502, a clean checkout of `300_fuzzer_polish` may fail at install because
> `docs/charon.1` was ignored by git. That is fixed on `main`; the Build Doctor lives in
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
~/.zvm/0.14.0/zig build test              # bounded unit suite (~30 s)
~/.zvm/0.14.0/zig build test-integration  # fixtures, shutdown, acceptance
~/.zvm/0.14.0/zig build check-files       # required files present
~/.zvm/0.14.0/zig build check-docs        # man page / command coverage
```

The suite deadlock (raw ANSI writes to a piped fd 1) is fixed; every raw terminal
write is isatty-guarded. `test-scale` stays separate.

## Documentation

| Document | Purpose |
|---|---|
| [`specs/500_correction/500_correction.md`](specs/500_correction/500_correction.md) | Recovery master plan + verified progress |
| [`specs/600_agent_mode/600_agent_mode.md`](specs/600_agent_mode/600_agent_mode.md) | Agent control plan |
| [`specs/400_advanced_ecosystem/400_advanced_ecosystem.md`](specs/400_advanced_ecosystem/400_advanced_ecosystem.md) | Stage 400 master + 11 sub-specs |
| [`desing-reference/charon-tui-proposal.html`](desing-reference/charon-tui-proposal.html) | Visual source of truth |
| [`docs/charon.1`](docs/charon.1) | Man page |

## License

MIT (per the PRD). See the eventual `LICENSE` file; it is not present yet.
