# Charon

Charon is a terminal HTTP/HTTPS intercepting proxy and resilience testing tool
written in Zig. It brings the core workflows of Burp Suite's Proxy, Repeater,
and Intruder to a keyboard-driven TUI, with a Vim-like editor, a scriptable
command dock, and a built-in documentation workspace.

**Version:** 1.0.0 ([CHANGELOG.md](CHANGELOG.md)) · **License:** [MIT](LICENSE)

> **MITM trust warning:** to inspect HTTPS, Charon generates a local Root CA
> and forges leaf certificates on the fly. Installing that CA means anyone who
> obtains its private key can impersonate any HTTPS site on that machine. Only
> install the CA on machines you control and remove it when you are done.
> See [docs/install.md](docs/install.md) for per-OS trust-store walkthroughs.

## Install

Download verified archives from the GitHub Releases page for your platform
(`x86_64-linux`, `aarch64-linux`, `x86_64-macos`, `aarch64-macos`, or
`x86_64-windows-gnu` / `charon-x86_64-windows.zip`). Verify
`checksums.txt` and the minisign signature with
[`docs/minisign.pub`](docs/minisign.pub), then install:

```sh
# Linux/macOS
tar -xzf charon-1.0.0-x86_64-linux.tar.gz
sudo install -m 0755 charon-1.0.0-x86_64-linux/charon /usr/local/bin/charon
charon --version   # charon 1.0.0
```

Windows users should run `charon.exe` from **Windows Terminal** (Windows 10+
with virtual terminal support); legacy consoles are refused with a readable
message. See [docs/install.md](docs/install.md) for:
- checksum and minisign verification;
- Linux (Debian/Fedora/Arch), macOS, and Windows CA trust-store instructions;
- Homebrew tap, AUR (`charon-bin`), and Scoop manifests under
  [`packaging/`](packaging/README.md);
- verifier steps for contributors.

Build from source with **Zig 0.14.0** (Linux also needs OpenSSL development
headers/libraries, e.g. `libssl-dev`):

```sh
zig build -Doptimize=ReleaseSafe
./zig-out/bin/charon --port 8080
```

## Quick start

```sh
# Plain HTTP through the proxy
NO_PROXY= no_proxy= curl -x http://127.0.0.1:8080 http://example.com

# HTTPS MITM (after trusting the generated Root CA)
NO_PROXY= no_proxy= curl -x http://127.0.0.1:8080 https://example.com
```

The first run generates a Root CA and prints its fingerprint and trust-store
instructions:
- Linux/macOS: `~/.config/charon/ca/cert.pem` and `charon.key`
- Windows: `%APPDATA%\charon\ca\cert.pem` and `charon.key`

## Features

- **Proxy** workspace with an intercept queue as the default list, `/history`
  for bounded exchange capture, selection-bound `/edit [reset]` request editing,
  request/response panes, scope include/exclude rules, view-only filters, and
  the live interception gate.
- **Repeater** with tabbed manual replay, a six-slot instance strip under the
  Repeater tab, `t1`–`t6` instance switching, `tq` close with confirmation
  popup, Vim editor motions, Ctrl+Enter send, syntax-highlighted and wrapped
  response viewing, `/find` and `/replays` fuzzy bottom pickers (history preview
  on the request side), `/render` formatted bodies, and a dedicated side-by-side
  decoded diff modal.
- **Fuzzer** with Sniper, Battering Ram, Pitchfork, and Cluster Bomb attacks,
  wordlist/numeric/charset sources, response grep/extract, and chained attacks.
- **Session import/export**: streaming HAR 1.2 import, curl command import,
  HAR/JSONL export, and atomic file publishing.
- **Cookies**: bounded RFC 6265 cookie jar with Repeater/Fuzzer auto-attach and
  manual `Cookie` precedence.
- **HTTP/2 awareness**: `http/1.1`-only downstream ALPN, upstream ALPN/TLS
  truth, H1-forced retry with per-host caching, strict `h2-only` 502
  degradation, prior-knowledge CONNECT tunneling, and textual H2 badges.
- **Plugin API**: stable C ABI v1 traffic hooks (`Pass`/`Modify`/`Drop`),
  deadline-bounded hooks with 3-strike disable, namespaced `:plugin:command`
  registration, plugin help topics, opt-in config, hot reload, and an example
  plugin (`examples/plugins/logger.zig`); trust model and review checklist in
  [docs/plugins.md](docs/plugins.md).
- **Configurable keybindings**: 70 stable action ids, per-context defaults and
  overlay precedence, chord support, conflict validation, and reload support.
- **Documentation workspace** (`:docs`, 22 canonical topics), man page
  [`docs/charon.1`](docs/charon.1), and opt-in configured keybindings.
- **Native Windows support**: IOCP readiness loop, Windows console terminal
  backend (VT probe, `ReadConsoleInputW`, native Ctrl+Enter), and
  `SetConsoleCtrlHandler` shutdown.

## Measured performance

Honest baseline from `bench/stage400.zig` / `bench/baseline-linux-x86_64.json`
(dev workstation, Zig 0.14.0, ReleaseSafe). These measure current reality, not
aspirational targets:

| Metric | Target | Measured | Status |
|---|---|---|---|
| Cold start to listening | < 100 ms | 23.9 ms | met |
| First rendered frame | — | 2.2 ms | measured |
| Idle RSS | < 15 MB | 9.1 MB | met |
| RSS after 10k exchanges | < 15 MB | 13.7 MB | met |
| Plaintext proxy latency p50 | < 1 ms | 5.59 ms | gap |
| Plaintext proxy latency p99 | — | 6.56 ms | measured |
| Proxy throughput | ≥ 10,000 req/s | 176.5 req/s | gap |
| Render frames/s | — | 8,989 | measured |
| Fuzzer synthetic jobs/s | — | 8.34M | measured |

The nightly benchmark gate compares fresh runs against a machine-consistent
cached baseline and fails on >20% regression. Run `zig build bench-400` locally
and compare with `zig build bench-report -- fresh.json bench/baseline-linux-x86_64.json`.

## Build, test, and release

```sh
zig build test --summary all      # bounded unit suite
zig build test-integration        # shutdown + Stage 300 acceptance fixtures
zig build check-files             # required files present
zig build check-docs              # man page / commands / topics / version sync
zig build bench-400               # performance baseline JSON
zig build package -- --out-dir dist   # 5 target archives + checksums.txt
```

Cross-compile gates: `zig build -Dtarget=x86_64-windows-gnu`,
`zig build -Dtarget=aarch64-linux-gnu`, `zig build -Dtarget=x86_64-macos`,
`zig build -Dtarget=aarch64-macos`. Release tagging (`v*`) runs
[`.github/workflows/release.yml`](.github/workflows/release.yml): clean-tree
check, tag-on-main + green-CI check, reproducible build verification, artifact
signing, smoke labels, and `gh release create`.

## Documentation

| Document | Purpose |
|---|---|
| [`docs/charon.1`](docs/charon.1) | Man page (commands, config, workspaces, protocols, platforms) |
| [`docs/install.md`](docs/install.md) | Install, verify, and trust-store CA walkthroughs |
| [`docs/plugins.md`](docs/plugins.md) | Plugin ABI, trust model, example, review checklist |
| [`CHANGELOG.md`](CHANGELOG.md) | Keep a Changelog release history |
| [`specs/400_advanced_ecosystem/`](specs/400_advanced_ecosystem/400_advanced_ecosystem.md) | Stage 400 specifications + statuses |
| [`specs/500_correction/`](specs/500_correction/500_correction.md) | Recovery plan and verification history |

## License

MIT — see [LICENSE](LICENSE).
