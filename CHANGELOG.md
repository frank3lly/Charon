# Changelog

All notable changes to Charon are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/)
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Added

- Proxy `/history` toggles the left pane between the intercept queue and the
  captured traffic history list; Repeater `/history` keeps its existing
  send-history behavior.
- Proxy `/edit [reset]` introduces a selection-bound editor lifecycle: `/edit`
  enters Insert on the selected held request, Esc moves Insert -> Review ->
  List with the editor content readable and edits preserved, and `/edit reset`
  discards edits and restores the original request bytes.
- Proxy `/find` and `/filter` now open fzf-style bottom pickers: `/find`
  lists matching occurrences across captured request/response lines and opens
  the selected request/response pane; `/filter` lists filter parameters,
  observed values, and templates, previews matching requests, and lets you
  apply a filter or open a selected request.
- Repeater shows a six-slot instance strip below the module-bar Repeater tab
  when more than one instance exists; `t1`–`t6` selects an instance directly
  and `tq` closes the active instance after a bordered confirmation popup.
- Repeater `/find` opens the fuzzy occurrence picker over the active response
  and highlights the selected match; `/replays` replaces Repeater `/history`
  with a fuzzy picker that previews the selected replay request on the left and
  loads it permanently; `/render` (alias `/pretty`) formats structured response
  bodies. Repeater responses are syntax-highlighted and soft-wrapped.
- Repeater `/diff` is now a dedicated full-width modal comparing decoded,
  human-readable responses side by side; compressed bodies are decoded before
  diffing.

### Changed

- Repeater defaults replace the `]r`/`[r` instance cycle with `t1`–`t6`
  selection and `tq` close (`select_repeater_instance_1..6` and
  `close_repeater_tab` action ids, all remappable via `[[keybindings]]`).
- Repeater responses refresh decoded display as soon as a response arrives,
  `response_revision` replaces stale generation-only tracking, and rendered
  response bytes sanitize control characters and invalid UTF-8 so binary
  payloads cannot drive terminal escapes or bells.
- Proxy-only key actions are inert on Repeater instead of surfacing
  `Cloned to Repeater` or held-queue diagnostics; Proxy cloning with no
  selection reports `No request selected` without creating a tab. The
  `/repeater` clone action is hidden from Repeater command suggestions.
- Repeater failed sends show the validation/connection diagnostic over any
  stale response, unsent-edit replay confirmation uses the bordered CONFIRM
  popup, and pasted input is drained before one redraw to prevent blinking.

- The Proxy list now shows only requests currently held by the intercept queue
  by default; completed traffic no longer accumulates there. Rows disappear in
  the same tick on forward, forward-all, drop, timeout, overflow, disconnect,
  and `/intercept` toggle-off.
- Queue-list `f` forwards the selected held request or reports
  `No intercepted request`; cloning to the Fuzzer now lives in Proxy history
  mode. Proxy history `r` clones the selected completed exchange to the
  Repeater, and a newly held request pops the Proxy list back to the queue.
- Held editors are released with their request on every resolution path, and
  Esc from a held request returns to the queue list with
  `Back to the intercept queue`.
- Proxy history cloning to the Fuzzer moved from `f` to `F` (Shift+F); plain
  `f` remains forward-only. The `:clear` confirmation is rendered as a
  prominent bordered popup, and the Proxy filter no longer mixes CONNECT tunnel
  rows with HTTP exchanges that share the same numeric exchange ID.

## [1.0.0] - 2026-12-20

### Added

- **Pitchfork and Cluster Bomb** attack modes for the Fuzzer, with per-position
  payload sources, bounded combination warning/confirmation, and mixed
  wordlist/numeric/charset/extract sources (Spec 401).
- **Grep/Extract and chained attacks**: bounded one-capture-group regex
  extraction in worker threads, parallel Extract results ledger, `/extract`,
  `/chain start`, and `/chain status` (Spec 402).
- **Repeater response diffing**: Myers diff engine, full and compact
  side-by-side rendering, change-block navigation, stale marking, Esc restore,
  and `y` yanking of the newer response (Spec 403).
- **Bounded cookie jar**: RFC 6265 domain/path/expiry matching, Secure-only
  transport, Set-Cookie capture from in-scope Proxy traffic, auto-attach for
  Repeater/Fuzzer with manual-header precedence, `/cookies` and `:cookies`
  controls, `[cookies]` config, and telemetry (Spec 404).
- **Session import**: streaming HAR 1.2 import (no whole-file read) with
  per-entry diagnostics, history-cap confirmation, imported-origin markers, and
  curl command import into Repeater tabs covering common flags (Spec 405).
- **Plugin API**: stable C ABI v1 with on_request/on_response hooks, Pass/
  Modify/Drop outcomes, validated copy-then-replace writers, deadline-bounded
  hooks with 3-strike auto-disable, namespaced `:plugin:command` registration,
  plugin help topics, opt-in `[plugins]` configuration, deterministic
  discovery, hot reload, first-party logger example, and trust-model/checklist
  documentation in `docs/plugins.md` (Spec 406).
- **HTTP/2 awareness**: downstream ALPN restricted to `http/1.1`, upstream ALPN
  offering `http/1.1`/`h2` with negotiated protocol truth recorded on events
  and exchanges, single h1-only retry with per-host decision cache, strict
  `h2-only` degradation to 502, prior-knowledge H2 preface detection and
  transparent CONNECT tunneling, textual H2 badges, and TLS/ALPN telemetry
  (Spec 407).
- **Native Windows support**: IOCP-backed readiness loop, Windows console
  terminal backend (VT probe, ReadConsoleInputW raw input, resize events,
  native Ctrl+Enter translation), SetConsoleCtrlHandler shutdown, `%APPDATA%`
  config/CA paths, cross-compile and windows-latest CI gates, and Windows
  packaging artifact (Spec 408).
- **Configurable keybindings**: single registry of 63 stable action ids,
  per-context defaults and overlay precedence, chord support, conflict
  validation with config line numbers, reload transactionality, Settings
  keybinding view, and help/man documentation (Spec 409).
- **Performance baseline**: `zig build bench-400` suite, committed linux-x86_64
  baseline, 20% regression report gate, and nightly CI workflow (Spec 410).
- **Release engineering**: single version source (`src/version.zig`),
  reproducible ReleaseSafe builds, deterministic `zig build package` archives
  for five release targets with checksums, minisign public key and release
  workflow, MIT LICENSE, installation/CA walkthroughs, and package-manager
  manifests (Spec 411).

### Changed

- Recovered trunk and restored a clean, buildable `main` from the Stage 000–300
  chain; removed merge debris and retired branches (Stage 500).
- Pinned Zig 0.14.0, added bounded unit/integration test steps, early
  required-file checks, documentation gates, and CI timeouts.
- Reworked the command dock for in-frame suggestions/completion (Tab/Enter/Esc),
  added editor Vim motions and reliable Ctrl+Enter/Ctrl-S/Alt+Enter send.
- Intercept toggle now resets stale held-session state; interrupt rules load at
  startup; parked held requests are exempt from the idle sweep.
- Fixed HEAD response hangs, HTTPS replay scheme/port handling, CONNECT tunnel
  event identity collisions, bounded history, and SIGHUP reload behavior.
- Added the Docs workspace tab (`:docs`): 22 canonical help topics including
  plugins, HTTP/2 awareness, Windows support, import, cookies, keybindings.

### Fixed

- Client/proxy memory-safety and resource-lifecycle fixes across TLS, net,
  intercept, import/export, and config reload paths.
- Correct protocol truth in telemetry (negotiated TLS version and ALPN instead
  of hardcoded values) and no raw terminal writes to piped output.
- Cross-platform file/config/CA path checks and Windows path handling.

### Known limitations

- Agent mode (Stage 600 control protocol/headless runtime) is specified in
  `specs/600_agent_mode/` but is not part of this release.
- Stage 500 design-fidelity items tracked in the private status dashboard
  remain: theme switching and `[ui.colors]` wiring, Dashboard/Settings depth,
  async DNS in the proxy loop, and the remaining transport size limit beyond
  64 KiB.
- Native Windows builds use the compile-safe TLS fallback when OpenSSL is not
  available at build time; Linux builds link system OpenSSL.
- The committed `bench/baseline-linux-x86_64.json` is a dev-workstation
  reference; CI uses a machine-consistent cached baseline for regression gates.

## [0.1.0] - 2026-12-16

### Added

- Initial Stage 000–300 implementation: HTTP/1.1 capturing proxy, TLS MITM
  with dynamic certificate forging, intercept gate, Repeater, Fuzzer
  (Sniper/Battering Ram), scope/filter, export (HAR/JSONL), themes, Brotli
  decompression, and TUI workspaces.
