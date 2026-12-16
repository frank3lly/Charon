# Stage 000 — Foundation

**Phase:** 0  
**Timeline:** Weeks 1–4  
**Status:** Implemented, unmerged — code on `feature/100_foundation`; Stage 500 merges it into `main`  
**PRD Reference:** [Phase 0: Foundation](../PRD.md#phase-0-foundation-weeks-14)  
**Comprehensive Code & Concepts Guide:** [GUIDE.md](GUIDE.md)

---

## Goal

Build the skeleton that everything else hangs on. At the end of this stage, Charon can accept TCP connections, parse plaintext HTTP/1.1 requests, forward them upstream, capture request/response pairs into an event ring buffer, and display a scrollable list in a barebones TUI. No TLS. No interception. Just a working data path from client → Charon → upstream → Charon → client, with events flowing to the screen.

> **The test:** run `curl -x http://localhost:8080 http://example.com` and see the request appear in the TUI.

---

## What You'll Build

### Deliverables

| ID | Deliverable | Description |
|---|---|---|
| 000-01 | **TCP Listener** | `epoll`-based (Linux) non-blocking event loop that accepts client connections on a configurable port (default `127.0.0.1:8080`) |
| 000-02 | **HTTP/1.1 Request Parser** | Zero-copy, incremental parser that extracts method, URI, headers, and body from raw bytes — handles chunked Transfer-Encoding |
| 000-03 | **HTTP/1.1 Response Parser** | Same as above but for response status lines and headers |
| 000-04 | **Upstream Connector** | Resolve DNS, open TCP connection to upstream, forward the raw request, read the response, forward it back to the client |
| 000-05 | **Event Model** | `Event` struct definition + MPSC lock-free ring buffer (bounded, power-of-2 capacity) |
| 000-06 | **Minimal TUI** | Raw terminal mode, single pane showing a scrollable list of captured events (method, host, path, status, size) |
| 000-07 | **Build System** | `build.zig` with `Debug` and `ReleaseSafe` modes |
| 000-08 | **CI Pipeline** | GitHub Actions: build + test on Linux x86_64 |

### Architecture at End of Stage 0

```
┌─────────┐     ┌──────────────────────────────────────────┐     ┌──────────┐
│  Client  │────▶│  Charon (Stage 0)                        │────▶│ Upstream │
│  (curl)  │◀────│                                          │◀────│  Server  │
└─────────┘     │  ┌────────────┐  ┌────────┐  ┌────────┐ │     └──────────┘
                │  │ TCP Listen  │─▶│ Parser │─▶│ Forward│ │
                │  └────────────┘  └───┬────┘  └────────┘ │
                │                      │                   │
                │                 ┌────▼────┐              │
                │                 │  Event   │              │
                │                 │  Ring    │              │
                │                 │  Buffer  │              │
                │                 └────┬────┘              │
                │                      │                   │
                │                 ┌────▼────┐              │
                │                 │ Minimal │              │
                │                 │   TUI   │              │
                │                 └─────────┘              │
                └──────────────────────────────────────────┘
```

---

## Concepts You Need to Understand

Before writing code, work through these concepts. Each section has a **why it matters** callout, key ideas, and curated resources.

---

### 1. Non-Blocking I/O and Event Loops

**Why it matters:** Charon must handle hundreds of concurrent connections without spawning a thread per connection. The event loop is the heartbeat of the entire proxy — every request and response flows through it.

**Key Concepts:**
- **Blocking vs. non-blocking I/O** — blocking `read()` stalls the thread; non-blocking returns `EAGAIN` immediately if no data is ready.
- **I/O multiplexing** — a single thread monitors many file descriptors for readiness (`epoll` on Linux, `kqueue` on macOS).
- **epoll** — Linux's scalable I/O event notification mechanism. You register file descriptors and wait for events (`EPOLLIN`, `EPOLLOUT`, `EPOLLERR`).
- **Edge-triggered vs. level-triggered** — edge-triggered notifies once per state change (more efficient, harder to use correctly); level-triggered notifies as long as the condition holds.
- **io_uring** — Linux 5.6+ async I/O interface using shared submission/completion ring buffers. Higher throughput than epoll but more complex. We'll use `epoll` first and migrate later.

**Resources:**
- 📖 [Beej's Guide to Network Programming](https://beej.us/guide/bgnet/) — The classic. Read chapters on sockets, `select`, and non-blocking I/O.
- 📖 [The Linux Programming Interface, Ch. 63: Alternative I/O Models](https://man7.org/tlpi/) — Deep dive into `epoll`, by Michael Kerrisk.
- 📄 [epoll(7) man page](https://man7.org/linux/man-pages/man7/epoll.7.html) — Primary reference.
- 📄 [io_uring intro by Lord of the io_uring](https://unixism.net/loti/) — Excellent tutorial; save this for the Stage 0 → Stage 1 migration.
- 📹 [Talk: The Secret Life of Event Loops (Bryan Cantrill)](https://www.youtube.com/watch?v=IVSz3ij1lpk) — Systems-level understanding of why event loops work the way they do.
- 🔧 [Zig's `std.os.linux.epoll`](https://ziglang.org/documentation/master/std/#std.os.linux.epoll) — The API you'll actually use. Read the stdlib source.

**Zig-Specific Notes:**
- Zig's `std.posix` provides raw `epoll_create1`, `epoll_ctl`, `epoll_wait` wrappers.
- Use `std.posix.socket` with `SOCK.NONBLOCK` flag.
- Zig has no hidden runtime — you are the event loop. This is a feature, not a limitation.

---

### 2. The HTTP/1.1 Protocol

**Why it matters:** Charon lives and dies by its ability to correctly parse, understand, and forward HTTP messages. A bug in the parser means corrupted traffic, missed requests, or crashes.

**Key Concepts:**
- **Request format:** `METHOD SP URI SP HTTP/1.1 CRLF headers CRLF CRLF [body]`
- **Response format:** `HTTP/1.1 SP STATUS SP REASON CRLF headers CRLF CRLF [body]`
- **Headers** — case-insensitive names, colon-separated, may span multiple lines (obs-fold, deprecated but must handle).
- **Content-Length** — declares body size in bytes. If present, read exactly that many bytes after the header block.
- **Transfer-Encoding: chunked** — body sent as a series of chunks, each prefixed with its hex size. Critical to handle correctly.
- **Connection: keep-alive vs. close** — HTTP/1.1 defaults to keep-alive; multiple requests can share one TCP connection.
- **The CONNECT method** — used for HTTPS proxying. The proxy establishes a TCP tunnel. We'll handle this in Stage 100 (TLS), but the parser must recognize it now.
- **Proxy-specific headers** — `Proxy-Authorization`, `Proxy-Connection`, etc. Must be stripped before forwarding.

**Resources:**
- 📖 [RFC 9110 — HTTP Semantics](https://www.rfc-editor.org/rfc/rfc9110) — The definitive spec. Dense but essential. Focus on sections 4 (Identifiers), 6 (Message Abstraction), 8 (Methods), 10 (Message Context), 15 (Status Codes).
- 📖 [RFC 9112 — HTTP/1.1](https://www.rfc-editor.org/rfc/rfc9112) — Wire format. Sections 2 (Message), 3 (Request Line), 4 (Status Line), 5 (Field Syntax), 6 (Message Body), 7 (Transfer Coding).
- 📖 [HTTP Made Really Easy](https://www.jmarshall.com/easy/http/) — Quick practical overview if the RFCs feel overwhelming.
- 📄 [How HTTP Proxies Work (MDN)](https://developer.mozilla.org/en-US/docs/Web/HTTP/Proxy_servers_and_tunneling) — Proxy-specific behavior.
- 🔍 [h11 — a pure-Python HTTP/1.1 library](https://github.com/python-hyper/h11) — Excellent reference implementation. Small, well-documented, and its state machine is a great model for your Zig parser.
- 🔍 [picohttpparser](https://github.com/h2o/picohttpparser) — Ultra-fast C HTTP parser. Study its zero-copy approach — you'll want to replicate this pattern in Zig.

**Zig-Specific Notes:**
- Use `[]const u8` slices pointing into the receive buffer — this is your zero-copy strategy. The parser never owns the bytes.
- Zig's `std.mem.indexOf` and `std.mem.startsWith` are your friends for scanning.
- Consider a state machine with an enum: `Idle`, `ParsingRequestLine`, `ParsingHeaders`, `ParsingBody`, `Done`, `Error`.

---

### 3. Zero-Copy Parsing & Buffer Management

**Why it matters:** Allocating memory per-request kills throughput. At 10,000 req/s, even small allocations become a bottleneck. Zero-copy parsing lets you operate directly on the kernel's receive buffer.

**Key Concepts:**
- **Zero-copy** — the parser produces slices (`[]const u8`) that point directly into the receive buffer. No `memcpy`, no `allocator.alloc`.
- **Arena allocators** — per-connection arena that's reset (not freed) between requests. All per-request allocations come from the arena. Reset is O(1).
- **Ring buffers for I/O** — use a circular buffer for reads. When data wraps around the end, either linearize (rare, small cost) or handle split reads.
- **Buffer ownership** — the receive buffer is owned by the connection. Event structs store *copies* of key fields (method, host, path) because the receive buffer will be reused. Only copy what you need.

**Resources:**
- 📖 [What Every Programmer Should Know About Memory (Ulrich Drepper)](https://people.freebsd.org/~lstewart/articles/cpumemory.pdf) — Deep understanding of cache lines, locality, and why zero-copy matters.
- 📄 [Zig Allocators Guide](https://ziglang.org/documentation/master/#Choosing-an-Allocator) — Understand `ArenaAllocator`, `FixedBufferAllocator`, and the general purpose allocator.
- 🔍 [Zig's `std.RingBuffer`](https://ziglang.org/documentation/master/std/#std.RingBuffer) — Zig's built-in ring buffer implementation; study it even if you write your own.
- 📖 [The C10K Problem (Dan Kegel)](http://www.kegel.com/c10k.html) — Classic paper on handling many concurrent connections. Still relevant for understanding the design space.

---

### 4. Lock-Free Data Structures (MPSC Ring Buffer)

**Why it matters:** The event bus connects the proxy engine (multi-threaded) to the TUI (single-threaded). It must be fast, bounded, and lock-free to avoid blocking the proxy's hot path.

**Key Concepts:**
- **MPSC** — Multiple producers (proxy worker threads), single consumer (TUI thread).
- **Lock-free ring buffer** — uses atomic CAS (compare-and-swap) operations instead of mutexes. Producers and consumer coordinate via atomic head/tail pointers.
- **Bounded capacity** — fixed power-of-2 size enables bitwise AND for index wrapping (fast modulo).
- **Overwrite semantics** — when full, the oldest slot is overwritten. The consumer must detect when it's been lapped.
- **Memory ordering** — `Acquire` / `Release` semantics on atomic loads/stores to ensure producers' writes are visible to the consumer.
- **Cache-line padding** — put head and tail pointers on separate cache lines to avoid false sharing.

**Resources:**
- 📖 [Lock-Free Programming (Preshing)](https://preshing.com/20120612/an-introduction-to-lock-free-programming/) — Best introduction to the topic. Read the entire series.
- 📖 [Memory Barriers Are Like Source Control Operations (Preshing)](https://preshing.com/20120710/memory-barriers-are-like-source-control-operations/) — Critical for understanding Acquire/Release.
- 📖 [LMAX Disruptor paper](https://lmax-exchange.github.io/disruptor/disruptor.html) — The gold standard for high-perf ring buffers. Java-centric but the concepts are universal.
- 📄 [Zig `std.atomic`](https://ziglang.org/documentation/master/std/#std.atomic) — Zig's atomic operations API. You'll use `@atomicLoad`, `@atomicStore`, `@cmpxchgWeak`.
- 🔍 [rigtorp/SPSCQueue](https://github.com/rigtorp/SPSCQueue) — Simple C++ SPSC queue. Good starting point; extend to MPSC.

**Zig-Specific Notes:**
- Use `@atomicLoad(.acquire)` in the consumer, `@atomicStore(.release)` in producers.
- Zig's `@alignOf` and struct layout give you control over cache-line alignment. Use `align(64)` on head/tail fields.
- Test with `std.Thread` + `std.testing` — spawn producer threads and verify no data loss.

---

### 5. Terminal User Interfaces (Raw Mode & ANSI Escapes)

**Why it matters:** The TUI is the user's entire experience. Getting raw terminal I/O right means responsive input, flicker-free rendering, and correct behavior across terminal emulators.

**Key Concepts:**
- **Raw mode** — disable the terminal's line buffering and echo. You read keystrokes one at a time, and you control all output.
- **termios** — the POSIX API for configuring terminal attributes. `tcgetattr` / `tcsetattr` with `TCSAFLUSH`.
- **ANSI escape sequences** — control cursor position, colors, and screen clearing. `ESC[H` = home, `ESC[2J` = clear screen, `ESC[31m` = red text.
- **Alternate screen buffer** — `ESC[?1049h` switches to an alternate screen (like Vim does). Restoring `ESC[?1049l` brings back the previous terminal content.
- **Double buffering** — render to an in-memory buffer, diff against the previous frame, and only write the changed cells. Eliminates flicker.
- **SIGWINCH** — signal sent when the terminal is resized. Catch it, query the new size with `ioctl(TIOCGWINSZ)`, and re-render.

**Resources:**
- 📖 [Build Your Own Text Editor (antirez)](https://viewsourcecode.org/snaptoken/kilo/) — Build a minimal text editor in C from scratch. Covers raw mode, escape sequences, and input handling. Directly applicable to TUI work.
- 📄 [ANSI Escape Sequences Reference](https://gist.github.com/fnky/458719343aabd01cfb17a3a4f7296797) — Comprehensive cheat sheet.
- 📄 [termios(3) man page](https://man7.org/linux/man-pages/man3/termios.3.html) — POSIX terminal I/O reference.
- 📖 [Terminal Guide (Xterm Control Sequences)](https://invisible-island.net/xterm/ctlseqs/ctlseqs.html) — The deep reference when you need to understand exactly what a sequence does.
- 🔍 [zig-spoon](https://github.com/eharik/zig-spoon) — Zig terminal library. Study its approach to raw mode and rendering even if you build your own.

**Zig-Specific Notes:**
- Use `std.posix.tcgetattr` / `std.posix.tcsetattr` for raw mode.
- Use `std.posix.system.ioctl` with `TIOCGWINSZ` to get terminal dimensions.
- Write output with `std.posix.write` to `STDOUT_FILENO`. Buffer writes to minimize syscalls.
- Register a `SIGWINCH` handler with `std.posix.sigaction`.

---

### 6. Zig Build System

**Why it matters:** A clean build system means fast iteration. Zig's `build.zig` is code, not config — you'll use it to define targets, manage dependencies, run tests, and cross-compile.

**Key Concepts:**
- **`build.zig`** — Zig's native build script, written in Zig. It defines build steps, dependencies, and compile options.
- **Build modes** — `Debug` (safety checks + debug info), `ReleaseSafe` (optimized + safety checks), `ReleaseFast` (maximum optimization, no safety), `ReleaseSmall` (size-optimized).
- **Cross-compilation** — Zig can cross-compile to any target from any host with zero extra setup. Specify target with `-Dtarget=x86_64-linux-gnu`.
- **Testing** — `zig build test` runs all `test` blocks in your source. Use `std.testing.expect` for assertions.

**Resources:**
- 📖 [Zig Build System Guide](https://ziglang.org/learn/build-system/) — Official documentation.
- 📖 [Zig Language Reference](https://ziglang.org/documentation/master/) — Sections on build system, testing, and comptime.
- 📹 [Andrew Kelley: Zig Build System Explained (talk)](https://www.youtube.com/watch?v=bJXZ_MlqXdI) — From the language creator.
- 🔍 [zig-cookbook build examples](https://github.com/zigcc/zig-cookbook) — Practical build.zig patterns.

---

## Detailed Implementation Sub-Specs

Each sub-spec below covers a single deliverable in exhaustive detail, tailored for deterministic implementation in Zig 0.14.0:

| Spec | Deliverable | Description |
|---|---|---|
| [`001_tcp_listener.md`](001_tcp_listener.md) | 000-01 | Socket setup, epoll integration, connection state machine |
| [`002_http_parser.md`](002_http_parser.md) | 000-02, 000-03 | Parser state machine, zero-copy strategy, chunked TE, error handling |
| [`003_upstream_connector.md`](003_upstream_connector.md) | 000-04 | DNS resolution, upstream connect, proxy-to-origin rewriting |
| [`004_event_model.md`](004_event_model.md) | 000-05 | Event struct layout, MPSC lock-free ring buffer, memory ordering |
| [`005_minimal_tui.md`](005_minimal_tui.md) | 000-06 | Raw mode setup, ANSI frame renderer, event table, keyboard input |
| [`006_build_system.md`](006_build_system.md) | 000-07, 000-08 | `build.zig` layout, CLI flags, main coordination loop, CI pipeline |

---

## Exit Criteria

Before moving to Stage 100, all of the following must be true:

- [ ] `charon` starts and listens on `127.0.0.1:8080`
- [ ] `curl -x http://localhost:8080 http://example.com` returns the correct response
- [ ] The request/response pair appears in the TUI event list
- [ ] TUI scrolls with `j` / `k` without visual artifacts
- [ ] `Ctrl-C` gracefully shuts down (no zombie connections)
- [ ] `zig build test` passes with ≥ 80% coverage on the HTTP parser
- [ ] The binary is < 2 MB (Debug mode; < 1 MB ReleaseSafe)
- [ ] RSS at idle is < 5 MB

---

## Dependencies

| Dependency | Stage | Notes |
|---|---|---|
| None | — | Stage 0 has no dependencies on other stages |

## Blocks

| Blocked Stage | Reason |
|---|---|
| Stage 100 (MITM & Core TUI) | Requires TCP listener, HTTP parser, and event model from Stage 0 |
| Stage 200 (Intercept & Repeater) | Transitive dependency via Stage 100 |

---

*Next: [Stage 100 — MITM & Core TUI](../100_mitm_core_tui/100_mitm_core_tui.md)*
