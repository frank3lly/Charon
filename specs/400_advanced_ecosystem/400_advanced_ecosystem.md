# Stage 400 — Advanced Fuzzer & Ecosystem

**Phase:** 4  
**Timeline:** Weeks 25–36  
**Status:** Not Started  
**PRD Reference:** [Phase 4: Advanced Fuzzer & Ecosystem](../PRD.md#phase-4-advanced-fuzzer--ecosystem-weeks-2536)  
**Depends On:** [Stage 300 — Fuzzer & Polish](../300_fuzzer_polish/300_fuzzer_polish.md)

---

## Goal

Complete Charon's feature set to achieve full parity with Burp Suite's core tools, build ecosystem integrations, and prepare for community adoption. This stage adds **Pitchfork and Cluster Bomb** attack types, **response diffing**, **grep/extract** on fuzz results, a **cookie jar**, **import** capabilities (HAR, curl), a **plugin API** with a stable C ABI, **HTTP/2 awareness**, **Windows native** support, and **custom keybindings**. At the end of this stage, Charon is a production-quality tool ready for public v1.0 release.

> **The test:** Import a HAR file from a previous engagement. Send a request to the Fuzzer. Configure a Cluster Bomb attack with two payload lists — usernames from a file and passwords from a numeric range. Launch. Grep results for the string "Welcome" in response bodies. Extract CSRF tokens with a regex. Use the diff view to compare two interesting responses. Export findings. Ship.

---

## What You'll Build

### Deliverables

| ID | Deliverable | Description |
|---|---|---|
| 400-01 | **Attack Type: Pitchfork** | Multiple payload lists, one per position, iterated in lockstep. Requests = min(lengths). |
| 400-02 | **Attack Type: Cluster Bomb** | Multiple payload lists, cartesian product of all combinations. Warn user on large combinatorial space. |
| 400-03 | **Grep / Extract** | Regex-based extraction from fuzz responses. Results table gains an "Extract" column with matched groups. |
| 400-04 | **Recursive Grep** | Use extracted values from one fuzz stage as payloads for a subsequent stage (chained fuzzing). |
| 400-05 | **Response Diffing** | Side-by-side diff view in Repeater. Select two responses, view character-level or line-level diff with additions/deletions highlighted. |
| 400-06 | **Cookie Jar** | Automatic cookie management. Cookies from Proxy responses are stored and auto-attached to Repeater/Fuzzer requests for the same domain. |
| 400-07 | **Import: HAR** | `:import har <file>` loads HAR entries into Proxy history. |
| 400-08 | **Import: curl** | `:import curl '<curl command>'` parses a `curl` command string into a Repeater tab. Supports common flags: `-X`, `-H`, `-d`, `-b`, `-k`. |
| 400-09 | **Plugin API** | Loadable `.so` / `.dylib` modules with a stable C ABI. Plugins can: register event hooks (on_request, on_response), add commands, add TUI tabs. |
| 400-10 | **HTTP/2 Awareness** | Detect HTTP/2 via ALPN negotiation. Downgrade to HTTP/1.1 internally for processing. Display an H2 badge in the history table. |
| 400-11 | **Windows Native** | IOCP-based event loop backend. Native Windows console rendering with ANSI escape support (Windows 10+). |
| 400-12 | **Custom Keybindings** | Config-based key remapping. `[keybindings]` table in `config.toml`. |
| 400-13 | **Performance Audit** | Profile under sustained load. Optimize hot paths. Publish benchmarks in README. |
| 400-14 | **Release Engineering** | Reproducible builds. Binary signing (minisign). Release automation (GitHub Actions). Installation instructions (brew, scoop, AUR, nixpkgs). |

---

## Concepts You Need to Understand

### 1. Advanced Fuzzing Strategies

**Why it matters:** Pitchfork and Cluster Bomb unlock multi-parameter attacks — testing username/password combinations, IDOR with different user IDs and endpoints, etc. These are the attack types that find real vulnerabilities.

**Key Concepts:**
- **Pitchfork** — parallel iteration. Position 1 uses list 1, position 2 uses list 2, both advance together. Request count = `min(len(list1), len(list2))`. Use case: testing known username/password pairs from a credential dump.
- **Cluster Bomb** — cartesian product. Every combination of payloads across all positions. Request count = `len(list1) × len(list2) × ...`. **Combinatorial explosion warning**: 1000 × 1000 = 1,000,000 requests. Always display the total count before starting and require confirmation for > 10,000 requests.
- **Payload processing** — before substitution, payloads can be transformed: URL-encode, Base64-encode, hash (MD5, SHA), add prefix/suffix, case modification. Implement as a pipeline of transforms.
- **Response grep** — apply a regex to each response body. The first capture group is displayed in the results table. Example: extract CSRF tokens with `name="csrf_token" value="([^"]+)"`.
- **Recursive / chained fuzzing** — extracted values from one fuzz run become the payload list for the next. Example: fuzz for valid usernames (stage 1), then brute-force passwords for each discovered username (stage 2). This is a powerful but complex feature.

**Resources:**
- 📖 [Burp Intruder: Pitchfork & Cluster Bomb](https://portswigger.net/burp/documentation/desktop/tools/intruder/configure-attack/attack-type) — Definitive reference with visual examples.
- 📖 [Burp Intruder: Payload Processing](https://portswigger.net/burp/documentation/desktop/tools/intruder/configure-attack/payload-processing) — Payload transform pipeline.
- 📖 [Burp Intruder: Grep - Extract](https://portswigger.net/burp/documentation/desktop/tools/intruder/configure-attack/settings#grep-extract) — How Burp handles response extraction.
- 📖 [OWASP Testing Guide: Session Management](https://owasp.org/www-project-web-security-testing-guide/latest/4-Web_Application_Security_Testing/06-Session_Management_Testing/) — Real-world context for why you'd extract tokens.

---

### 2. Diff Algorithms

**Why it matters:** Response diffing is how security engineers spot subtle differences — a different error message, an extra header, a changed JSON field. A good diff view makes these differences jump out.

**Key Concepts:**
- **Myers diff algorithm** — the standard diff algorithm (used by `git diff`). Finds the shortest edit script (SES) — the minimum set of insertions and deletions to transform text A into text B. O(ND) time where N is the total length and D is the edit distance.
- **Line-level vs. character-level diff** — line-level is faster and cleaner for most HTTP traffic. Character-level is useful for spotting single-character changes in JSON values.
- **Unified diff format** — the standard format showing context lines, additions (`+`), and deletions (`-`). Users are familiar with this from `git diff`.
- **Side-by-side rendering** — two columns, aligned lines, with additions highlighted on the right and deletions on the left. More space-intensive but easier to read.
- **Semantic cleanup** — post-process the diff to merge small edits and make the output more human-readable (e.g., don't split a word across add/delete).

**Resources:**
- 📖 [An O(ND) Difference Algorithm (Myers, 1986)](http://www.xmailserver.org/diff2.pdf) — The original paper. Dense but foundational.
- 📖 [Myers Diff Algorithm — Code & Interactive Visualization](https://blog.jcoglan.com/2017/02/12/the-myers-diff-algorithm-part-1/) — Excellent 3-part blog series walking through Myers with visuals.
- 📖 [Patience Diff Algorithm](https://alfedenzo.livejournal.com/170301.html) — Alternative algorithm that produces more readable diffs. Used by `git diff --patience`.
- 🔍 [Google's diff-match-patch](https://github.com/google/diff-match-patch) — Reference implementation in multiple languages.

**Zig-Specific Notes:**
- Implement Myers diff operating on `[]const []const u8` (array of lines). The output is a list of edit operations: `Keep(line)`, `Insert(line)`, `Delete(line)`.
- For side-by-side rendering, align the edit operations and render into two column buffers.

---

### 3. Plugin Architecture & C ABI

**Why it matters:** A plugin system lets the community extend Charon without forking it. The C ABI ensures plugins can be written in any language that can produce a shared library (Zig, C, Rust, Go with cgo).

**Key Concepts:**
- **Stable C ABI** — define a set of C-compatible function signatures that Charon exposes to plugins and plugins expose to Charon. Use `extern "C"` functions, opaque pointers, and no Zig-specific types in the interface.
- **Plugin lifecycle:** `init(api: *CharonAPI) → PluginHandle`, `deinit(handle: PluginHandle)`. The `CharonAPI` struct contains function pointers the plugin can call.
- **Event hooks** — plugins register callbacks: `on_request(event: *Event) → Action`, `on_response(event: *Event) → Action`. Actions: `Pass`, `Modify`, `Drop`.
- **Dynamic loading** — use `dlopen` / `dlsym` (POSIX) or `LoadLibrary` / `GetProcAddress` (Windows) to load plugins at runtime.
- **Sandboxing** — plugins run in the same process. A crash in a plugin crashes Charon. Document this clearly. Consider `seccomp` sandboxing as a future enhancement.
- **Discovery** — plugins are `.so` / `.dylib` files in `~/.config/charon/plugins/`. Charon scans this directory on startup.

**Resources:**
- 📖 [Stable ABI Design for C Libraries (Oracle)](https://docs.oracle.com/cd/E36784_01/html/E36857/chapter5-1.html) — Principles of ABI stability.
- 📖 [How Neovim's Plugin System Works](https://neovim.io/doc/user/remote_plugin.html) — Neovim uses RPC-based plugins. Different approach, but study the interface design.
- 📖 [HashiCorp go-plugin](https://github.com/hashicorp/go-plugin) — Go's gRPC-based plugin system. Over-engineered for Charon, but the design docs are excellent.
- 📖 [Lua as an Extension Language](https://www.lua.org/pil/24.html) — If you later decide to embed Lua (OQ-4 from PRD), start here.
- 📄 [dlopen(3) man page](https://man7.org/linux/man-pages/man3/dlopen.3.html) — POSIX dynamic loading API.

**Zig-Specific Notes:**
- Use `@cImport` and `export fn` for C ABI functions.
- Zig can produce C-compatible shared libraries with `zig build-lib -dynamic`.
- Define the API as a struct of function pointers:
  ```zig
  pub const CharonAPI = extern struct {
      register_hook: *const fn (HookType, HookFn) callconv(.C) void,
      log: *const fn ([*]const u8, usize) callconv(.C) void,
      // ...
  };
  ```

---

### 4. HTTP/2 Protocol

**Why it matters:** Many modern web services use HTTP/2 (or HTTP/3). Charon must at least detect and handle HTTP/2 connections without crashing, even if full H2 support is a stretch goal.

**Key Concepts:**
- **Binary framing** — unlike HTTP/1.1's text-based format, HTTP/2 uses binary frames. Each frame has a type (HEADERS, DATA, SETTINGS, etc.), a stream ID, and a length.
- **Multiplexing** — multiple HTTP requests/responses can be in-flight on a single TCP connection, interleaved as frames. This is fundamentally different from HTTP/1.1's sequential model.
- **HPACK** — HTTP/2's header compression algorithm. Headers are encoded using a static table, dynamic table, and Huffman coding.
- **ALPN** — Application-Layer Protocol Negotiation. During the TLS handshake, client and server agree on the application protocol (`h2` for HTTP/2, `http/1.1` for HTTP/1.1). Charon can force `http/1.1` in its ALPN preference to avoid HTTP/2.
- **Downgrade proxy** — the simplest H2 strategy: negotiate `http/1.1` with the client (via ALPN), communicate with the upstream using HTTP/2 if needed, and translate between the two. This is how many proxies handle H2.

**Resources:**
- 📖 [RFC 9113 — HTTP/2](https://www.rfc-editor.org/rfc/rfc9113) — The spec. Focus on sections 3 (Starting HTTP/2), 4 (Frames), 5 (Streams), 8 (HTTP Message Exchanges).
- 📖 [High Performance Browser Networking, Ch. 12: HTTP/2](https://hpbn.co/http2/) — Excellent practical introduction by Ilya Grigorik.
- 📖 [The Illustrated HTTP/2](https://http2.akamai.com/demo) — Visual walkthrough.
- 📖 [nghttp2](https://nghttp2.org/) — C library implementing HTTP/2. Study for reference if you later build a full H2 proxy.

---

### 5. Cookie Management

**Why it matters:** Cookies are the primary session management mechanism on the web. Auto-managing cookies means Repeater and Fuzzer requests automatically carry session tokens, making authenticated testing seamless.

**Key Concepts:**
- **Cookie jar** — a data structure that stores cookies keyed by domain and path. When sending a request, the jar selects applicable cookies based on the request's host and path.
- **Set-Cookie parsing** — parse `Set-Cookie` headers from responses: name, value, domain, path, expires, secure, httponly, samesite.
- **Cookie matching** — a cookie applies to a request if: the domain matches (including subdomain rules), the path is a prefix, and security constraints are met (Secure flag → HTTPS only).
- **Scope** — the cookie jar should respect the proxy's scope settings. Only store cookies for in-scope domains.

**Resources:**
- 📖 [RFC 6265 — HTTP State Management (Cookies)](https://www.rfc-editor.org/rfc/rfc6265) — The cookie spec. Sections 4 (Server Requirements) and 5 (User Agent Requirements) are most relevant.
- 📖 [Tough Cookie (npm)](https://github.com/salesforce/tough-cookie) — JavaScript cookie jar with excellent RFC compliance. Study its matching algorithm.
- 📖 [MDN: Using HTTP Cookies](https://developer.mozilla.org/en-US/docs/Web/HTTP/Cookies) — Practical overview.

---

### 6. IOCP (Windows I/O Completion Ports)

**Why it matters:** Windows native support requires a completely different async I/O backend. IOCP is Windows' high-performance async I/O API, conceptually similar to `io_uring`.

**Key Concepts:**
- **Completion-based vs. readiness-based** — `epoll`/`kqueue` tell you when a socket is *ready* for I/O (readiness-based). IOCP tells you when an I/O operation has *completed* (completion-based). This is a fundamentally different model.
- **Overlapped I/O** — I/O operations are submitted with an `OVERLAPPED` structure. When the operation completes, the completion is posted to the IOCP.
- **Completion port** — a kernel object that queues completions. Worker threads wait on the port with `GetQueuedCompletionStatus`.
- **Windows console** — modern Windows Terminal supports ANSI escape sequences (enable with `SetConsoleMode(..., ENABLE_VIRTUAL_TERMINAL_PROCESSING)`). Legacy `cmd.exe` does not.

**Resources:**
- 📖 [I/O Completion Ports (Microsoft)](https://learn.microsoft.com/en-us/windows/win32/fileio/i-o-completion-ports) — Official documentation.
- 📖 [Windows Sockets: Using Completion Routines](https://learn.microsoft.com/en-us/windows/win32/winsock/overlapped-i-o-2) — Winsock overlapped I/O guide.
- 📖 [libuv internals: Windows](https://github.com/libuv/libuv/blob/v1.x/src/win/core.c) — How libuv wraps IOCP.
- 📄 [Zig's `std.os.windows`](https://ziglang.org/documentation/master/std/#std.os.windows) — Zig's Windows API bindings.

**Zig-Specific Notes:**
- Zig can cross-compile to Windows from Linux/macOS: `zig build -Dtarget=x86_64-windows-gnu`.
- Use `std.os.windows.CreateIoCompletionPort`, `GetQueuedCompletionStatus`, etc.
- The event loop abstraction from Stage 200 (`EventLoop` comptime switch) extends naturally with an `IocpLoop` variant.

---

### 7. Release Engineering & Distribution

**Why it matters:** Getting the binary into users' hands easily is as important as the code itself. A single-command install drives adoption.

**Key Concepts:**
- **Reproducible builds** — same source + same compiler version = bit-for-bit identical binary. Zig makes this relatively easy since it includes its own libc.
- **Binary signing** — sign release binaries with `minisign` or `cosign`. Users can verify authenticity.
- **Distribution channels:**
  - GitHub Releases (universal)
  - Homebrew (macOS / Linux): `brew install charon`
  - AUR (Arch Linux): `yay -S charon`
  - Scoop (Windows): `scoop install charon`
  - Nix (NixOS / any): `nix profile install nixpkgs#charon`
- **CI matrix** — build on all Tier 1 platforms in GitHub Actions. Run tests. Publish artifacts.
- **Changelog** — maintain `CHANGELOG.md` following [Keep a Changelog](https://keepachangelog.com/) format.

**Resources:**
- 📖 [Keep a Changelog](https://keepachangelog.com/) — Changelog formatting standard.
- 📖 [Semantic Versioning](https://semver.org/) — Versioning convention.
- 📖 [Creating a Homebrew Formula](https://docs.brew.sh/Formula-Cookbook) — How to create a Homebrew package.
- 📖 [AUR Submission Guidelines](https://wiki.archlinux.org/title/AUR_submission_guidelines) — Arch User Repository.
- 🔍 [Zig cross-compilation](https://ziglang.org/learn/overview/#cross-compiling) — Zig's killer feature for release engineering.

---

## Upcoming Sub-Specs

All sub-specs are written and linked below. None are implemented; they are
executable against the post-Stage-500 codebase (real module paths, real
registries, real test commands).

| Spec | Deliverable | Description |
|---|---|---|
| [401_pitchfork_clusterbomb.md](401_pitchfork_clusterbomb.md) | 400-01, 400-02 | Multi-list attack types, checked enumeration, confirmation gates |
| [402_grep_extract.md](402_grep_extract.md) | 400-03, 400-04 | Bounded regex extraction, Extract column, chained attacks |
| [403_response_diff.md](403_response_diff.md) | 400-05 | Myers diff, side-by-side Repeater view, `/diff` made real |
| [404_cookie_jar.md](404_cookie_jar.md) | 400-06 | RFC 6265 subset jar, auto-attach, worker snapshots |
| [405_import.md](405_import.md) | 400-07, 400-08 | HAR 1.2 import, curl parser into Repeater tabs |
| [406_plugin_api.md](406_plugin_api.md) | 400-09 | Versioned C ABI, deadline-bounded hooks, example plugin |
| [407_http2.md](407_http2.md) | 400-10 | ALPN detection, H2 badge, H2→H1 downgrade with retry |
| [408_windows.md](408_windows.md) | 400-11 | IOCP loop, Windows console, cross-compile + native CI |
| [409_keybindings.md](409_keybindings.md) | 400-12 | `[[keybindings]]` overlay on the Stage 505 context table |
| [410_performance.md](410_performance.md) | 400-13 | Bench suite, committed baselines, 20% regression gates |
| [411_release.md](411_release.md) | 400-14 | Reproducible signed artifacts, changelog, v1.0 checklist |

### Execution order and gates

1. **Do not start Stage 400 until the Stage 500 remaining column is empty**
   (see [`STATUS.md §5`](../STATUS.md)). Building features on a dishonest
   trunk is how this project got lost the first time.
2. Order: [410](410_performance.md) (baseline the current truth) →
   [401](401_pitchfork_clusterbomb.md) →
   [402](402_grep_extract.md) → [403](403_response_diff.md) →
   [404](404_cookie_jar.md) → [405](405_import.md) →
   [409](409_keybindings.md) → [406](406_plugin_api.md) (after perf, per its
   dependency) → [407](407_http2.md) → [408](408_windows.md) →
   [411](411_release.md) last.
3. One sub-spec per PR, evidence attached, STATUS updated in the same PR —
   the Stage 500 process rules apply unchanged.
4. Workflow-file changes ([408](408_windows.md),
   [411](411_release.md)) ride the SSH-push path; the HTTPS PAT lacks
   `workflow` scope (see the Stage 500 session history in `STATUS.md`).

---

## Exit Criteria

Before declaring v1.0, all of the following must be true:

- [ ] Pitchfork and Cluster Bomb attack types work correctly
- [ ] Cluster Bomb warns and requires confirmation for > 10,000 combinations
- [ ] Grep/extract shows regex matches in the results table
- [ ] Response diff view shows additions/deletions between two responses
- [ ] Cookie jar stores cookies from Proxy responses and auto-attaches to Repeater/Fuzzer
- [ ] `:import har session.har` loads entries into history
- [ ] `:import curl 'curl -X POST ...'` creates a Repeater tab
- [ ] At least one example plugin (e.g., "log all requests to file") works via the plugin API
- [ ] HTTP/2 connections are detected (H2 badge in history); traffic proxied via H1 downgrade
- [ ] Charon builds and runs natively on Windows (IOCP backend, ANSI console)
- [ ] Custom keybindings work via `config.toml`
- [ ] Benchmarks published: startup < 100 ms, RSS < 15 MB, throughput > 10K req/s
- [ ] Release binaries signed and published to GitHub Releases
- [ ] Homebrew formula submitted
- [ ] README includes: installation, quick start, feature overview, benchmarks, contributing guide
- [ ] CHANGELOG.md follows Keep a Changelog format

---

## Dependencies

| Dependency | Stage | Required Deliverables |
|---|---|---|
| Fuzzer Engine (Sniper, Battering Ram) | 300 | 300-01 to 300-09 |
| Visual Mode | 300 | 300-10 |
| Syntax Highlighting & Themes | 300 | 300-11, 300-12 |
| Command Mode | 200 | 200-12 |
| Config System | 200 | 200-15 |
| Event Loop Abstraction | 200 | 200-16 (kqueue) |

## Blocks

| Blocked Stage | Reason |
|---|---|
| None | Stage 400 is the final stage |

---

## Post-v1.0 Ideas (Out of Scope)

These are ideas that have been discussed but are explicitly **not** in scope for v1.0. They are captured here to prevent scope creep.

- WebSocket frame inspection and editing
- HTTP/3 (QUIC) support
- GraphQL-aware request/response parsing
- Collaborative mode (multiple users sharing a proxy session)
- Built-in vulnerability scanner (SQLi, XSS detection)
- Embedded scripting runtime (Lua, WASM)
- REST API for headless control
- Browser extension for one-click proxy configuration

---

*Previous: [Stage 300 — Fuzzer & Polish](../300_fuzzer_polish/300_fuzzer_polish.md)*
