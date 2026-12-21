# Sub-Spec 408 — Native Windows Support

**Spec ID:** `408_windows`  
**Parent:** [Stage 400](400_advanced_ecosystem.md)  
**Deliverable:** 400-11  
**Status:** Implemented (2026-12-20) — native Windows support and cross-compile gate. `src/net/iocp_loop.zig` implements the readiness contract (add/modify/remove/reset, read/write readiness via Windows sockets, ready events, IOCP handle association, and `PostQueuedCompletionStatus` wake completion key; `event_loop.zig` switches `.windows => IocpLoop` and unsupported targets keep `@compileError`). `src/net/sys.zig` provides the cross-platform socket abstraction (overlapped Winsock sockets, nonblocking accept/connect, send/recv, error mapping) used by connection/listener/upstream/proxy pipeline/connect/intercept; Linux/macOS/BSD keep epoll/kqueue and gain a wake pipe with the same signal token contract. `src/tui/terminal.zig` is split into `terminal_posix.zig` and `terminal_windows.zig` (VT probe via GetConsoleMode/SetConsoleMode, readable refusal suggesting Windows Terminal on pre-VT consoles, ENABLE_WINDOW_INPUT, raw ReadConsoleInputW translation, resize handling, native LEFT_CTRL_PRESSED Ctrl+Enter mapping to the shared enter+ctrl KeyEvent), with shared key/CSI parsing in `terminal_common.zig`. `shutdown.zig` uses SetConsoleCtrlHandler(CTRL_C/CTRL_BREAK/CTRL_CLOSE) with an event wake handle on Windows and preserves POSIX SIGINT/SIGTERM + pipe wake and unchanged teardown order. `platform.zig` provides cross-platform env/path/stdout/pid/WakePipe helpers; CA paths use `%APPDATA%\\charon\\ca\\`, config uses `%APPDATA%\\charon\\config.toml`; Windows builds use a focused `windows_root.zig` + `main_windows.zig` console proxy entry (IOCP listener/pipeline live dashboard, VT requirement, clean shutdown) and compile-safe `engine_windows.zig` TLS fallback when OpenSSL is unavailable. `build.zig` selects the Windows root, skips POSIX/OpenSSL link dependencies for Windows, guards POSIX-only plugin fixtures, adds Windows files to check-files; `.github/workflows/ci.yml` gains `windows-cross` (ubuntu cross-compile `zig build -Dtarget=x86_64-windows-gnu`) and `windows-native` (windows-latest build, `zig build test`, console version/help smoke, ReleaseSafe, charon-x86_64-windows.zip artifact). Docs: canonical `windows` help topic (22 topics) with Windows Terminal/quick-start/Ctrl+Enter/%APPDATA% paths, man WINDOWS section, config/FILES Windows paths, check-docs updated. Tests: backend-parity EventLoop lifecycle/readiness/level-trigger/hangup/wake tests across epoll and IOCP, Windows console key translation (Ctrl+Enter/shift-tab/arrows/key-up), Windows loopback fixture HTTP proxy through IOCP+listener+pipeline+session with CA generation and coordinator shutdown. Verified Linux 489/489 tests, check-docs, check-files, integration, ReleaseSafe; Windows cross Debug/Release build, 108/108 Windows tests (executed under WSL Windows interop), charon.exe --version/--help smoke, and binary string check for no termios/sigaction/tcgetattr references.  
**Depends on:** Stage 500 exit; natural order is after the portable EventLoop abstraction proved itself on Linux+kqueue  
**Target files:** `src/net/iocp_loop.zig` (new), `src/net/event_loop.zig`, `src/net/listener.zig`, `src/net/connection.zig`, `src/tui/terminal.zig`, `src/shutdown.zig`, `build.zig`, `.github/workflows/ci.yml`, `docs/charon.1`, `src/net/event_loop_tests.zig`

---

## 1. Objective

Run Charon natively on Windows: an IOCP-based readiness/completion backend,
Windows console handling, and CI cross-compile + smoke-test gates. WSL2 users
already work today; this spec makes `charon.exe` a first-class artifact.

## 2. Current reality

- `src/net/event_loop.zig` selects the backend at comptime:
  `linux → LinuxEpollLoop`, `bsd/macos → PosixKqueueLoop`; there is **no
  Windows branch**, so a Windows build fails at compile time rather than
  subtly misbehaving — good.
- `terminal.zig` uses `termios`/`ioctl` directly (POSIX-only).
- `shutdown.zig` installs POSIX signal handlers.
- Zig cross-compiles to `x86_64-windows-gnu` from Linux with zero extra
  setup, which is how CI stays honest.

## 3. Requirements

### 3.1 Event loop

1. Implement `IocpLoop` behind the **existing readiness-style interface**
   (add/modify/remove with read/write interest, `wait(events, timeout)`) so
   `listener.zig`/`pipeline.zig` remain backend-agnostic. Internally:
   - one IOCP handle; sockets associated with `CreateIoCompletionPort`;
   - posted overlapped WSARecv/WSASend operations with per-connection state;
   - completion events are translated into the readiness event shape
     (readable/writable/hangup/error) by the loop, hiding the
     completion-vs-readiness difference from the proxy layer;
   - a wake pipe equivalent via a dedicated completion key (the shutdown
     coordinator's contract from Spec 311 §7 must work unchanged).
2. Non-blocking `connect` maps `WSAEWOULDBLOCK` to the existing
   `connecting_upstream` state; connect completion arrives as an IOCP event.
3. The comptime switch in `event_loop.zig` gains `.windows => IocpLoop`;
   unsupported targets keep failing at compile time with a readable
   `@compileError`.

### 3.2 Terminal and signals

4. `terminal.zig` splits into `terminal_posix.zig` / `terminal_windows.zig`
   behind the same `Terminal` interface:
   - Windows 10+: `SetConsoleMode` with
     `ENABLE_VIRTUAL_TERMINAL_PROCESSING | DISABLE_NEWLINE_AUTO_RETURN` and
     input mode with `ENABLE_WINDOW_INPUT` for resize events;
   - pre-VT consoles (`GetConsoleOutputCP` probe fails): refuse with a
     readable message suggesting Windows Terminal; never emit garbage;
   - raw input via `ReadConsoleInput` translation to the existing
     `KeyEvent` model, including the enhanced-key sequences (Ctrl+Enter
     arrives natively as a key event with `LEFT_CTRL_PRESSED` — map it to
     the same `ctrl+enter` event the POSIX CSI parsers produce, Spec 505).
5. `shutdown.zig`: `SetConsoleCtrlHandler(CTRL_C/CTRL_BREAK/CTRL_CLOSE)` maps
   onto the same atomic reason + wake the loop contract; teardown order is
   unchanged.
6. CA paths use `%APPDATA%\charon\ca\`; all `posix.*` call sites are audited
   (comptime the platform split the way the event loop does — no runtime
   `if (windows)` scattered through the proxy).

### 3.3 Build and CI

7. `build.zig`: keep one module; guard the man-page install to non-Windows
   (already done); `check-files` gains a Windows branch for the console probe
   fixture if needed.
8. CI adds:
   - `zig build -Dtarget=x86_64-windows-gnu` cross-compile gate on Linux;
   - a windows-latest runner job: build + `zig build test` (unit) +
     PTY-equivalent smoke via the Windows console (headless tests only);
   - artifacts: `charon-x86_64-windows.zip`.
9. CI workflow changes ride the SSH path (the PAT workflow-scope constraint
   from the Stage 500 session still applies — see `specs/STATUS.md` history).

### 3.4 Tests

10. `event_loop_tests.zig` gains backend-parity tests: accept/read/write/
    hangup/wake-timing run against whichever loop the target selects, so
    Linux CI exercises the shared contract and the Windows runner exercises
    IOCP.
11. A Windows-only integration test exercises the fixture HTTP server
    (loopback), MITM with the test CA, and clean SIGTERM-equivalent shutdown.

## 4. Acceptance criteria

- [ ] `zig build -Dtarget=x86_64-windows-gnu` succeeds on Linux CI.
- [ ] windows-latest job: build + unit tests + fixture integration pass.
- [ ] Console: VT on, raw input, Ctrl+Enter send works on Windows Terminal.
- [ ] IOCP wake/shutdown path proven by the parity tests.
- [ ] No `termios`/`signal` references compiled into the Windows binary.
- [ ] Release artifact published by the [411](411_release.md) pipeline.

## 5. Definition of done

- [ ] IOCP loop implements the readiness contract; parity tests green.
- [ ] Terminal + signals split per platform; graceful degradation.
- [ ] Cross-compile gate in CI; native runner job green.
- [ ] CA/config paths per-platform; audit shows no stray POSIX calls.
- [ ] Docs: Windows quick start (Windows Terminal requirement) in the man
      page and Docs tab.
