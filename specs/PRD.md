# Charon — Product Requirement Document (PRD)

**Version:** 1.1.0-draft  
**Author:** Lead Technical Product Manager  
**Date:** 2026-09-02  
**Status:** Draft — Pending Engineering Review  

---

> [!NOTE]
> **Charon** (Χάρων) — the ferryman who carries souls across the river Styx. In our context, Charon ferries HTTP traffic across your terminal, letting you inspect every packet that crosses the threshold.

> [!IMPORTANT]
> **Stage 500 amendments.** The corrective stage intentionally changes three UI rules
> in this document: the contextual action bar is optional and **off by default**
> (`ui.action_bar`), focus is shown by a pane/rectangle highlight instead of a literal
> `FOCUS` label (`ui.focus_style`), and `:docs` opens an additional Docs tab (`6`).
> When this PRD and the corrective specs disagree, the specs in
> [`500_correction/`](500_correction/500_correction.md) win until this document is
> updated. See [§8 Amendments](500_correction/500_correction.md#8-amendments-to-existing-documents).

---

## Table of Contents

1. [Executive Summary](#1-executive-summary)
2. [Problem Statement](#2-problem-statement)
3. [Product Vision & Goals](#3-product-vision--goals)
4. [User Personas](#4-user-personas)
5. [Core Architecture](#5-core-architecture)
6. [Functional Requirements](#6-functional-requirements)
7. [Non-Functional Requirements](#7-non-functional-requirements)
8. [UI/UX Interaction Model](#8-uiux-interaction-model)
9. [Phased MVP Roadmap](#9-phased-mvp-roadmap)
10. [Error Handling & Resilience](#10-error-handling--resilience)
11. [Technical Constraints & Dependencies](#11-technical-constraints--dependencies)
12. [Security Considerations](#12-security-considerations)
13. [Success Metrics](#13-success-metrics)
14. [Open Questions & Risks](#14-open-questions--risks)
15. [Appendices](#15-appendices)

---

## 1. Executive Summary

Charon is a **lightweight, high-performance terminal user interface (TUI) HTTP/HTTPS intercepting proxy** built entirely in **Zig**. It targets security engineers, penetration testers, and developers who demand a mouse-free, keyboard-driven workflow with full Vim motion support, minimal resource utilization, and near-zero latency.

Charon provides core functionality analogous to Burp Suite's most critical features — **Proxy**, **Repeater**, and **Intruder/Fuzzer** — but as a single statically-linked binary that runs entirely in the terminal with no JVM, no Electron shell, and no GUI framework overhead.

### Key Differentiators

| Dimension | Burp Suite | mitmproxy | **Charon** |
|---|---|---|---|
| Language / Runtime | Java / JVM | Python / CPython | **Zig / Native** |
| Memory Baseline | ~500 MB+ | ~80 MB | **< 15 MB target** |
| Startup Time | 5–15 s | 1–3 s | **< 100 ms target** |
| Interface | Swing GUI | CLI + TUI (urwid) | **Native TUI (Vim-modal)** |
| Binary Distribution | JAR + JRE | pip + deps | **Single static binary** |
| Intercept + Edit | ✓ | ✓ | **✓ (Vim motions)** |
| Fuzzer / Intruder | ✓ (Pro $$) | ✗ (scripted) | **✓ (built-in, free)** |
| License | Proprietary / Freemium | MIT | **MIT** |

---

## 2. Problem Statement

### 2.1 Pain Points in Existing Tooling

1. **Resource bloat.** Burp Suite consumes 500 MB–2 GB of RAM and requires a JVM. Running it alongside browsers, VMs, and other pentest tooling on a typical engagement laptop causes significant resource contention.

2. **Slow feedback loops.** JVM startup, Swing rendering lag, and Python interpreter overhead introduce latency that compounds during time-sensitive engagements.

3. **Mouse-dependent workflows.** Burp Suite and most GUI proxies require constant mouse interaction — switching tabs, clicking fields, selecting payloads — which breaks flow for terminal-native operators.

4. **SSH / headless inaccessibility.** GUI-based proxies cannot run over SSH sessions, in containers, or on headless VMs without X forwarding or VNC, which are fragile and bandwidth-intensive.

5. **Cost.** Burp Suite Professional (the version with Intruder and advanced features) costs $449/year per user. Many independent researchers and small teams cannot justify this.

6. **Extensibility friction.** Burp's extension API is Java-only. mitmproxy scripting requires Python. Neither is zero-cost at runtime.

### 2.2 Opportunity

A native, statically-compiled TUI proxy that starts instantly, runs over SSH, uses Vim keybindings natively, and provides Proxy + Repeater + Fuzzer in a single < 5 MB binary would dramatically improve the workflow of keyboard-first security practitioners.

---

## 3. Product Vision & Goals

### Vision Statement

> *The fastest, most ergonomic intercepting proxy that lives where security engineers already work — the terminal.*

### Goals

| # | Goal | Measurable Target |
|---|---|---|
| G1 | Near-zero startup latency | Cold start < 100 ms |
| G2 | Minimal memory footprint | Baseline RSS < 15 MB; < 100 MB under 10 K concurrent connections |
| G3 | Vim-native interaction | All core workflows achievable without mouse ( mouse optional aproach ) |
| G4 | Feature parity with Burp core | Proxy (intercept + passthrough), Repeater, Intruder  |
| G5 | Single binary distribution | `zig build` produces one static ELF/Mach-O/PE binary, zero runtime deps |
| G6 | SSH-friendly | Full functionality over a standard `ssh -t` session at 80×24 minimum |
| G7 | Open source (MIT) | Community-driven development; no freemium gating |

---

## 4. User Personas

### 4.1 Persona: **Kai — Senior Penetration Tester**

| Attribute | Detail |
|---|---|
| Role | Senior Pentest Consultant, boutique security firm |
| Experience | 8 years in offensive security |
| Environment | Arch Linux, i3wm, kitty terminal, tmux, Neovim |
| Pain Points | Burp is slow to start, eats RAM when running alongside Hashcat/VMs; hates leaving the terminal |
| Goals | Intercept and modify requests without leaving tmux; fuzz parameters from the same interface |
| Quote | *"I want my proxy to feel like Neovim, not like Eclipse."* |

### 4.2 Persona: **Priya — Application Security Engineer**

| Attribute | Detail |
|---|---|
| Role | AppSec Engineer at a mid-stage startup |
| Experience | 4 years in security, strong development background |
| Environment | macOS, Alacritty, zsh, VS Code + terminal |
| Pain Points | Needs to proxy internal microservices during code review; Burp Free lacks Intruder; mitmproxy requires|
| Goals | Quickly re-send modified API requests during code review; run lightweight fuzz passes against staging APIs |
| Quote | *"I don't need a full pentest suite — I need a scalpel."* |

### 4.3 Persona: **Tomás — Backend Developer / Bug Bounty Hunter**

| Attribute | Detail |
|---|---|
| Role | Full-stack developer by day, bug bounty by night |
| Experience | 2 years in security, expert developer |
| Environment | Ubuntu on WSL2, Windows Terminal |
| Pain Points | Cannot run Burp GUI natively in WSL2 without hacks; mitmproxy lacks built-in fuzzing; switching between terminal tools and a GUI proxy is jarring |
| Goals | Proxy traffic from `curl` / browser through WSL2, intercept & fuzz — all in the same terminal window |
| Quote | *"If it doesn't run in my WSL terminal, it doesn't exist."* |

### 4.4 Persona: **Suki — Red Team Operator**

| Attribute | Detail |
|---|---|
| Role | Red Team Lead, enterprise security |
| Experience | 12 years, advanced tradecraft |
| Environment | Headless Kali VMs accessed via SSH, heavy scripting |
| Pain Points | Cannot run GUI proxies on pivot hosts; needs to inspect traffic on compromised machines with minimal footprint |
| Goals | Drop a single static binary on a pivot host, proxy traffic, exfil interesting requests — all over SSH |
| Quote | *"My proxy shouldn't have more dependencies than my implant."* |

---

## 5. Core Architecture

### 5.1 High-Level Architecture Diagram

```mermaid
graph TB
    subgraph Client["Client (Browser / curl / Application)"]
        C[HTTP/HTTPS Client]
    end

    subgraph Charon["Charon Process"]
        direction TB
        
        subgraph ProxyEngine["Proxy Engine"]
            L[TCP Listener<br/>io_uring / epoll / kqueue]
            TLS[TLS Termination<br/>zig-tls / BearSSL]
            CA[Root CA<br/>Certificate Forge]
            Parser[HTTP/1.1 Parser<br/>Zero-Copy]
        end

        subgraph EventBus["Event Bus (Lock-Free Ring Buffer)"]
            EB[Request/Response Events]
        end

        subgraph Core["Core Modules"]
            direction LR
            Proxy[Proxy Module<br/>Intercept / Passthrough]
            Repeater[Repeater Module<br/>Request Editor + Sender]
            Fuzzer[Intruder/Fuzzer Module<br/>Payload Engine]
        end

        subgraph TUI["TUI Renderer"]
            direction LR
            Layout[Layout Manager<br/>Panel / Split / Tab]
            Input[Input Handler<br/>Vim Modal FSM]
            Render[Diff Renderer<br/>ANSI Escape]
        end

        subgraph Storage["Storage Layer"]
            Ring[In-Memory Ring Buffer<br/>Bounded History]
            Export[Export Engine<br/>HAR / JSON / Raw]
        end
    end

    subgraph Target["Target Server"]
        S[Upstream HTTP/HTTPS Server]
    end

    C -->|"TCP Connect<br/>(CONNECT for HTTPS)"| L
    L --> TLS
    TLS --> CA
    CA -->|"Forged Cert<br/>(per-host)"| TLS
    TLS --> Parser
    Parser --> EB
    EB --> Proxy
    Proxy -->|"Forward"| S
    S -->|"Response"| Proxy
    Proxy --> EB
    EB --> TUI
    EB --> Ring
    Proxy --> Repeater
    Proxy --> Fuzzer
    Repeater -->|"Re-send"| S
    Fuzzer -->|"Fuzz Requests"| S
    TUI --> Layout
    TUI --> Input
    TUI --> Render
```

### 5.2 Proxy Engine

#### 5.2.1 TCP Listener

- **Linux:** `io_uring` as primary async I/O backend; fallback to `epoll` on older kernels (< 5.6).
- **macOS:** `kqueue`-based event loop.
- **Windows:** IOCP (phase 3+).
- Configurable listen address and port (default: `127.0.0.1:8080`).
- Support for `SO_REUSEPORT` to enable multi-threaded accept (phase 2+).

#### 5.2.2 TLS Termination & MITM (Root CA)

The MITM engine is the cryptographic heart of Charon. Its job is to transparently terminate TLS from the client, forge a certificate for the target domain signed by Charon's Root CA, and establish a separate TLS session to the upstream server.

**Certificate Authority Lifecycle:**

```mermaid
sequenceDiagram
    participant Client
    participant Charon
    participant CertCache
    participant RootCA
    participant Upstream

    Client->>Charon: CONNECT example.com:443
    Charon->>Client: 200 Connection Established
    Client->>Charon: TLS ClientHello (SNI: example.com)
    
    Charon->>CertCache: Lookup "example.com"
    
    alt Cache Hit
        CertCache-->>Charon: Return cached cert + key
    else Cache Miss
        Charon->>RootCA: Forge cert for "example.com"
        RootCA-->>Charon: Signed cert + ephemeral key
        Charon->>CertCache: Store (TTL: configurable)
    end

    Charon->>Client: TLS ServerHello (forged cert)
    Note over Client,Charon: Client-side TLS session established

    Charon->>Upstream: TLS ClientHello
    Upstream->>Charon: TLS ServerHello
    Note over Charon,Upstream: Upstream TLS session established

    Client->>Charon: HTTP Request (encrypted)
    Charon->>Charon: Decrypt, parse, log
    Charon->>Upstream: HTTP Request (re-encrypted)
    Upstream->>Charon: HTTP Response (encrypted)
    Charon->>Charon: Decrypt, parse, log
    Charon->>Client: HTTP Response (re-encrypted)
```

**Root CA Details:**

| Property | Specification |
|---|---|
| Key Algorithm | ECDSA P-256 (default) or RSA-2048 (configurable) |
| CA Certificate Validity | 10 years |
| Leaf Certificate Validity | 24 hours (short-lived to reduce risk) |
| Certificate Cache | LRU cache, max 1024 entries, configurable |
| Storage | CA key + cert persisted to `~/.config/charon/ca/` (0600 perms) |
| First-Run | Auto-generate CA on first launch; print fingerprint + install instructions |

**SNI Extraction:**

- Parse the TLS `ClientHello` to extract the Server Name Indication (SNI) extension.
- If SNI is absent, fall back to the `CONNECT` host header.
- If both are absent, use the destination IP (with a warning).

#### 5.2.3 HTTP/1.1 Parser

- **Zero-copy parsing**: operate directly on the receive buffer without allocating intermediate strings.
- Incremental / streaming parser that handles partial reads gracefully.
- Supports `Transfer-Encoding: chunked` decoding/re-encoding.
- Supports `Content-Encoding: gzip, deflate, br` decompression for display (re-compress on forward).
- Request/response represented as a `struct` with slices into the original buffer.
- Maximum header size: 64 KB (configurable). Requests exceeding this are rejected with `431 Request Header Fields Too Large`.
- Maximum body size for in-memory buffering: 10 MB (configurable). Larger bodies are streamed and not captured for history (with a configurable override).

### 5.3 Event-Driven System

The event bus is the central nervous system of Charon. Every captured request/response pair is modeled as an **event** and published to subscribers.

#### 5.3.1 Event Model

```
Event {
    id:           u64          // monotonic sequence number
    timestamp:    i128         // nanosecond precision (std.time)
    direction:    enum { Request, Response }
    connection:   *Connection  // backref to connection metadata
    method:       []const u8
    uri:          []const u8
    host:         []const u8
    status:       ?u16         // null for requests
    headers:      []Header     // slice of {name, value} pairs
    body:         ?[]const u8  // null if body exceeds capture threshold
    body_len:     u64          // always set, even if body is null
    tls:          ?TlsInfo     // SNI, cipher suite, protocol version
    tags:         TagSet       // user-applied tags / highlights
    state:        enum { Passthrough, Intercepted, Dropped, Modified }
}
```

#### 5.3.2 Event Bus Implementation

- **Lock-free MPSC (multi-producer, single-consumer) ring buffer.**
  - Proxy worker threads produce events.
  - The TUI thread consumes events for rendering.
- Bounded capacity: 65,536 events (configurable power-of-2).
- When full, oldest events are overwritten (ring semantics). A `dropped_count` metric is incremented and displayed in the persistent telemetry bar.
- Zero-allocation steady-state: events are written into pre-allocated slots.

#### 5.3.3 Subscriber Model

| Subscriber | Behavior |
|---|---|
| TUI Renderer | Reads new events, updates the request history table |
| History Ring Buffer | Persists events for scrollback and search |
| Intercept Gate | Checks intercept rules; blocks matching events for user review |
| Export Engine | Optionally streams events to a file (HAR / JSONL) |

### 5.4 Modular TUI Layout

```
┌ CHARON ─ [1 Dashboard] [2 Proxy] [3 Repeater] [4 Fuzzer] [5 Settings] ─ ● :8080 ┐
├ PROXY ─ Intercept: off [/intercept] ─ Forward [/forward] ─ Filter [/filter] ─────┤
│ 1 HISTORY                       │ 2 REQUEST                                     │
│ #   METHOD  HOST         STATUS │ POST /api/v1/session HTTP/1.1                 │
│ 245 GET     cdn.local       200 │ Host: api.target.local                        │
│ 246 POST    api.local       401 ├───────────────────────────────────────────────┤
│ 247 GET     api.local       200 │ 3 RESPONSE                                    │
│                                 │ HTTP/1.1 401 Unauthorized                      │
├ NORMAL │ Proxy │ Events 247 │ Status 401 │ Pane History ───────── Ctrl-w h/l ┤
│ ›                                      / contextual · : global · Esc cancel    │
└────────────────────────────────────────────────────────────────────────────────┘
```

**Layout Principles:**

1. **Module bar**: Consecutive numbered workspaces, active indicator, and textual listener state with bound port.
2. **Contextual action bar**: Workspace-specific actions with discoverable slash commands, such as `Send [/send]` and `Filter [/filter]`.
3. **Workspace**: Proxy uses a 36/64 split—History on the left, Request and Response stacked on the right. Repeater uses equal Request/Response columns.
4. **Telemetry bar**: Persistent mode, workspace, event/queue count, HTTP metadata, active pane, and navigation hint. It never accepts text input.
5. **Unified command dock**: Always-visible idle prompt. `/` opens contextual actions; `:` opens global Ex commands. Suggestions expand upward.
6. **Compact layout**: At approximately 80×24, preserve readable full-width panes and cycle them rather than compressing HTTP content into narrow columns.

Panes are resizable with `Ctrl-w` + `<>` (horizontal) and `Ctrl-w` + `+-` (vertical), following Vim split conventions.
The HTML behavioral and visual source of truth is `desing-reference/charon-tui-proposal.html`.

---

## 6. Functional Requirements

### 6.1 Module: Proxy

| ID | Requirement | Priority | Details |
|---|---|---|---|
| PRX-01 | HTTP/1.1 forward proxy | P0 | Handle `GET`, `POST`, `PUT`, `DELETE`, `PATCH`, `HEAD`, `OPTIONS` |
| PRX-02 | HTTPS CONNECT tunneling | P0 | Full MITM with forged certificates via Root CA |
| PRX-03 | Passthrough mode | P0 | All traffic forwarded without interception (default) |
| PRX-04 | Intercept mode | P0 | Matching requests are paused for user review/edit before forwarding |
| PRX-05 | Intercept rules | P0 | Filter by: host (glob), path (regex), method, content-type, status code |
| PRX-06 | Request history | P0 | All proxied request/response pairs stored in bounded ring buffer |
| PRX-07 | Contextual search | P1 | `/find <query>` searches the focused History, Request, or Response pane without hiding rows |
| PRX-08 | History filtering | P1 | Filter history table by host, method, status code, MIME type, regex |
| PRX-09 | Scope definition | P1 | Include/exclude hosts from capture (reduces noise) |
| PRX-10 | WebSocket passthrough | P2 | Pass WebSocket frames through without interpretation |
| PRX-11 | WebSocket inspection | P3 | Decode and display WebSocket frames |
| PRX-12 | HTTP/2 support | P3 | Proxy HTTP/2 traffic (downgrade to HTTP/1.1 internally in MVP) |

### 6.2 Module: Repeater

| ID | Requirement | Priority | Details |
|---|---|---|---|
| RPT-01 | Send request from history | P0 | Select a request from Proxy history, open in Repeater |
| RPT-02 | Edit request | P0 | Full Vim-motion editing of method, URL, headers, body |
| RPT-03 | Send and view response | P0 | Execute the request; display response in adjacent pane |
| RPT-04 | Multiple tabs | P1 | Open multiple Repeater tabs for parallel request editing |
| RPT-05 | Request history per tab | P1 | Each Repeater tab maintains its own send history (undo with `u`) |
| RPT-06 | Follow redirects toggle | P1 | Optionally auto-follow 3xx redirects |
| RPT-07 | TLS configuration | P2 | Override TLS version, ciphers per Repeater tab |
| RPT-08 | Response diffing | P2 | Diff two responses side-by-side |
| RPT-09 | Cookie jar | P2 | Auto-attach cookies from Proxy session to Repeater requests |

### 6.3 Module: Intruder / Fuzzer

| ID | Requirement | Priority | Details |
|---|---|---|---|
| FZZ-01 | Payload positions | P1 | Mark insertion points in request with `§` delimiters (Burp-style) |
| FZZ-02 | Attack type: Sniper | P1 | Single payload list, one position at a time |
| FZZ-03 | Attack type: Battering Ram | P1 | Single payload list, all positions simultaneously |
| FZZ-04 | Attack type: Pitchfork | P2 | Multiple payload lists, one per position, iterated in parallel |
| FZZ-05 | Attack type: Cluster Bomb | P2 | Multiple payload lists, all combinations (cartesian product) |
| FZZ-06 | Payload types | P1 | Wordlist file, numeric range, character set brute-force |
| FZZ-07 | Results table | P1 | Tabular view: payload, status, length, response time, diff indicator |
| FZZ-08 | Concurrency control | P1 | Configurable thread pool size (default: 10) |
| FZZ-09 | Throttle / rate limit | P1 | Configurable delay between requests (ms) |
| FZZ-10 | Grep/extract | P2 | Extract patterns from responses (regex capture groups) |
| FZZ-11 | Recursive grep | P3 | Use extracted values as payloads for subsequent stages |

### 6.4 Cross-Cutting Features

| ID | Requirement | Priority | Details |
|---|---|---|---|
| CC-01 | Syntax highlighting | P0 | JSON, XML, HTML, form-urlencoded bodies; HTTP headers |
| CC-02 | Request/response encoding | P1 | URL-encode/decode, Base64, HTML entities — toggle in-place |
| CC-03 | Copy to clipboard | P0 | Yank request/response (or selection) to system clipboard |
| CC-04 | Export session | P1 | Export history to HAR 1.2, JSONL, or raw request/response files |
| CC-05 | Import session | P2 | Import from HAR, raw files, or `curl` commands |
| CC-06 | Configuration file | P1 | TOML config at `~/.config/charon/config.toml` |
| CC-07 | Custom keybindings | P2 | Override default keybindings via config |
| CC-08 | Semantic colorscheme support | P2 | Built-in themes plus configurable `[ui.colors]` roles with true-color, 256-color, and 16-color mappings |
| CC-09 | Mouse support | P2 | Optional mouse click for pane selection and scrolling (off by default) |
| CC-10 | Five-row application shell | P0 | Persistent module bar, contextual action bar, workspace, telemetry bar, and command dock |
| CC-11 | Contextual action registry | P0 | Action bar and slash autocomplete share one workspace/state-aware registry |
| CC-12 | Compact terminal layout | P0 | At 80×24, preserve one readable full-width pane and cycle focus instead of crushing splits |

---

## 7. Non-Functional Requirements

### 7.1 Performance

| Metric | Target | Measurement Method |
|---|---|---|
| Cold start time | < 100 ms | `time charon` to first render |
| Proxy latency overhead | < 1 ms per request (HTTP) | Benchmark: `wrk` through proxy vs. direct |
| TLS MITM latency overhead | < 5 ms per new connection (cache miss) | Benchmark: first request to new host |
| TLS MITM latency (cache hit) | < 0.5 ms | Benchmark: subsequent requests to same host |
| Throughput (passthrough) | ≥ 10,000 req/s sustained | `wrk -t4 -c100 -d30s` through proxy |
| Throughput (intercept UI) | ≥ 1,000 req/s capture without UI lag | Flood proxy while observing TUI responsiveness |
| Memory baseline | < 15 MB RSS | `ps -o rss` after startup with no traffic |
| Memory under load | < 100 MB RSS | 10,000 events in ring buffer, 100 concurrent connections |
| Binary size | < 5 MB (stripped) | `ls -la charon` after `zig build -Doptimize=ReleaseSafe` |
| TUI frame rate | ≥ 30 FPS, ≤ 60 FPS | Measured during active traffic; avoid unnecessary redraws |

### 7.2 Reliability

| Requirement | Details |
|---|---|
| Crash-free proxy path | Proxy engine must never panic on malformed input; all parsing is failable |
| Graceful degradation | If TUI render fails, proxy engine continues operating; log to stderr |
| Signal handling | `SIGTERM` / `SIGINT`: graceful shutdown (close connections, flush exports). `SIGHUP`: reload config. `SIGWINCH`: resize TUI |
| No data loss in export | Export flushes buffered data on shutdown; fsync before exit |

### 7.3 Portability

| Platform | Tier | Notes |
|---|---|---|
| Linux x86_64 | Tier 1 | Primary development platform; `io_uring` + `epoll` fallback |
| Linux aarch64 | Tier 1 | ARM64 servers and SBCs |
| macOS x86_64 | Tier 1 | `kqueue` backend |
| macOS aarch64 (Apple Silicon) | Tier 1 | Native ARM build |
| Windows x86_64 (WSL2) | Tier 2 | Linux binary under WSL2 |
| Windows native | Tier 3 | IOCP backend; phase 3+ |
| FreeBSD | Tier 3 | `kqueue` backend; community-maintained |

### 7.4 Accessibility

- Color-blind safe default palette (avoid red/green as sole differentiators; use shape + color).
- All information conveyed by color is also conveyed by text or icon.
- Minimum terminal size: 80 columns × 24 rows. Graceful layout at 120×40+.
- Focus uses both a semantic border role and a literal `FOCUS` label; listener state uses symbol, text, and port.
- Narrow telemetry preserves mode, queue/match state, and active pane before optional HTTP metadata.
- Unicode box-drawing preferred; ASCII fallback for non-Unicode terminals (`--ascii` flag).

---

## 8. UI/UX Interaction Model

Charon's interaction model combines a stable Burp-style workspace shell with a
Vim-inspired modal input system. The shell never changes its five-row hierarchy when
the active workspace or mode changes.

### 8.1 Persistent Shell

| Row | Region | Responsibility |
|---:|---|---|
| 1 | Module bar | `CHARON`, numbered Dashboard/Proxy/Repeater/Fuzzer/Settings tabs, listener symbol/text/port |
| 2 | Contextual action bar | Active workspace label and state-aware actions with slash command hints |
| 3 | Workspace | Pane layout and content for the selected module |
| 4 | Telemetry bar | Persistent mode, workspace, queue/event/match data, HTTP metadata and active pane |
| 5 | Unified command dock | Idle `›`, contextual `/`, global `:`, and upward-opening suggestions |

The Dashboard summarizes Session requests, In scope, Intercepted and Data transferred,
with a host activity table. Proxy uses History plus Request/Response. Repeater uses
side-by-side Request/Response panes. Fuzzer uses Request Template, Payload
Configuration and Results. Settings mirrors `~/.config/charon/config.toml`.

### 8.2 Mode Overview

```mermaid
stateDiagram-v2
    [*] --> Normal
    Normal --> Action: "/"
    Normal --> Command: ":"
    Normal --> Visual: "v / V"
    Normal --> Insert: "e in editable pane"
    Normal --> Intercept: "held request focused"

    Action --> Search: "/find "
    Action --> Normal: "Escape / action executed"
    Command --> Normal: "Escape / command executed"
    Search --> Normal: "Escape / Enter"
    Visual --> Normal: "Escape / yank"
    Insert --> Normal: "Escape"
    Intercept --> Insert: "e"
    Insert --> Intercept: "Escape when editing intercept"
    Intercept --> Normal: "forward / drop / Escape"

    Normal --> Wait: "asynchronous action"
    Wait --> Normal: "completion / failure"
```

### 8.3 Normal Mode (Default)

The user navigates and reads. No text input is accepted.

| Key | Action |
|---|---|
| `j` / `k` | Move cursor down / up in the active list |
| `h` / `l` | Move horizontally within the focused pane where applicable |
| `gg` / `G` | Jump to top / bottom of list |
| `Ctrl-d` / `Ctrl-u` | Half-page down / up |
| `Ctrl-f` / `Ctrl-b` | Full page down / up |
| `gt` / `gT` | Next / previous workspace |
| `1`–`5` | Dashboard / Proxy / Repeater / Fuzzer / Settings |
| `Tab` / `Shift-Tab` | Cycle focus between panes |
| `Enter` | Open or activate the selected item |
| `r` | Send selected request to Repeater (new tab) |
| `f` | Send selected request to Fuzzer |
| `/` | Open contextual Action mode in the command dock |
| `:` | Open global Command mode in the command dock |
| `q` | Close current pane / tab; quit if last |
| `?` | Open in-app keybinding help overlay |
| `Ctrl-w` + `h/j/k/l` | Navigate between splits |
| `Ctrl-w` + `</>/+/-` | Resize splits |
| `x` | Toggle intercept on/off (in Proxy tab) |
| `m{a-z}` | Set named mark at current position |
| `'{a-z}` | Jump to named mark |
| `y` | Yank (copy) current request/response to clipboard |

### 8.4 Action Mode

Activated with `/`. The command dock receives the `/` prefix, changes telemetry to
`ACTION`, and opens contextual suggestions upward. Suggestions show command,
description, and workspace scope. Arrow keys select, `Tab` completes, `Enter`
executes, and `Escape` cancels.

| Workspace | Contextual actions |
|---|---|
| Dashboard | `/refresh`, `/hosts` |
| Proxy | `/intercept`, `/forward`, `/drop`, `/scope`, `/filter`, `/repeater`, `/find` |
| Repeater | `/send`, `/new`, `/history`, `/pretty`, `/diff`, `/redirects`, `/find` |
| Fuzzer | `/start`, `/pause`, `/stop`, `/positions`, `/payloads` |
| Settings | `/appearance`, `/keybindings` |

Action availability depends on workspace state. For example, `/forward` and
`/drop` appear only when an intercepted request is held. The action bar and dock
must use the same registry.

### 8.5 Command Mode

Activated with `:`. The persistent dock receives the `:` prefix and telemetry
shows `COMMAND`. These commands are global rather than scoped to the active
workspace.

| Command | Action |
|---|---|
| `:q` / `:quit` | Quit Charon |
| `:w <file>` | Write/export the active session or buffer |
| `:set <option> <value>` | Change a runtime option |
| `:filter <expr>` | Apply a global display filter |
| `:scope add/remove <host>` | Modify host scope |
| `:clear` | Clear the history ring buffer |
| `:port <n>` | Rebind the listener |
| `:theme <name>` | Switch colorscheme |
| `:export har/jsonl <file>` | Export captured traffic |
| `:help [topic]` | Open help |
| `:ca install/regen` | Manage Root CA setup |
| `:<n>` | Jump to event number |

### 8.6 Intercept Mode

When interception is enabled and a request matches a rule, it is paused and the
Proxy workspace enters Intercept mode. The telemetry bar shows `INTERCEPT` and queue
depth; the action bar exposes the same actions as the slash registry.

| Key / action | Behavior |
|---|---|
| `e` | Enter Insert mode for the held request |
| `f` / `/forward` | Forward the current request |
| `d` / `/drop` | Drop the current request and respond with `502 Bad Gateway` |
| `a` / `/forward-all` | Forward all held requests |
| `n` / `p` | Next / previous held request |
| `r` / `/repeater` | Open the request in Repeater |
| `Escape` | Return to Normal while leaving the request held |

Held requests form a bounded FIFO queue. The telemetry bar displays
`Intercepted current/total`. Requests auto-forward after the configured timeout and
show a textual warning before expiry.

### 8.7 Insert Mode

Available in Repeater Request, Fuzzer Request Template, and Intercept editing.

| Key | Action |
|---|---|
| Printable input | Insert at cursor |
| `Backspace` / `Delete` | Delete before / at cursor |
| `Ctrl-w` | Delete previous word |
| `Ctrl-u` | Delete to beginning of line |
| Arrow keys | Move cursor |
| `Escape` | Return to Normal or Intercept |

Insert mode is intentionally smaller than Vim: macros, registers and substitution
commands are outside the MVP.

### 8.8 Visual Mode

Activated from Normal mode with `v` (character) or `V` (line). Allows selecting ranges of text in request/response viewers.

| Key | Action |
|---|---|
| `v` | Begin character-wise selection |
| `V` | Begin line-wise selection |
| `j/k/h/l` | Extend selection |
| `y` | Yank selection to clipboard |
| `Escape` | Cancel selection, return to Normal |

### 8.9 Search Mode

Search begins when Action mode recognizes `/find `. It captures the focused
searchable pane; the command dock keeps the query while telemetry shows `SEARCH`
and `Match current/total`.

| Key | Action |
|---|---|
| Type query | Incremental search with live highlighting |
| `Enter` | Commit search and return to Normal |
| `Escape` | Cancel and restore the previous selection/scroll |
| `n` / `N` in Normal | Next / previous committed match |

Search supports:
- Plain text (case-insensitive by default)
- Proxy History fields: method, host, path, URL and status
- Raw Request/Response buffer text in Proxy and Repeater

`/find` never hides rows. `/filter` is the distinct operation for reducing Proxy
history. Regex and field-expression search are post-MVP extensions.

### 8.10 Wait State and Responsive Behavior

Network actions such as `/send` transition telemetry to `WAIT` without blocking
input or rendering. Completion or failure returns to the previous interactive mode
and emits a textual result.

At approximately 80×24, Repeater and Proxy show one readable full-width pane rather
than narrow simultaneous panes. `Tab` and `Ctrl-w h/l` reveal/cycle panes. The
brand and dock hint may be elided before module names, listener state, mode, active
pane, queue/match count, or command input.

---

## 9. Phased MVP Roadmap

### Phase 0: Foundation (Weeks 1–4)

**Goal:** Proxy engine works; traffic flows through Charon.

| Deliverable | Details |
|---|---|
| TCP listener | `epoll`-based event loop (Linux first) |
| HTTP/1.1 parser | Zero-copy, streaming, handles chunked TE |
| Plaintext proxy | Forward HTTP requests/responses, no TLS |
| Event model | Define `Event` struct, MPSC ring buffer |
| Minimal TUI | Single-pane request list; no interaction beyond scrolling |
| Build system | `build.zig` with ReleaseSafe and Debug modes |
| CI | GitHub Actions: build + test on Linux x86_64 |

### Phase 1: MITM & Core TUI (Weeks 5–10)

**Goal:** HTTPS interception works; TUI is usable for basic inspection.

| Deliverable | Details |
|---|---|
| Root CA generation | Auto-generate ECDSA P-256 CA on first run |
| Certificate forge | Per-host leaf cert generation with LRU cache |
| TLS termination | Client-side and upstream TLS sessions |
| CONNECT handling | Full HTTPS MITM pipeline |
| TUI: Application shell + Proxy | Five-row shell; History plus Request/Response detail |
| TUI: Vim navigation | `j/k/gg/G/Ctrl-d/Ctrl-u`, tab switching |
| TUI: Telemetry + command dock | Persistent runtime telemetry; `/` contextual and `:` global commands |
| Search | `/find` in focused Proxy/Repeater panes |

> [!TIP]
> **Phase 1 is the "demo-able MVP."** At the end of Phase 1, Charon can be shown to users as a functional HTTPS intercepting proxy with a navigable TUI. This is the first external feedback checkpoint.

### Phase 2: Intercept & Repeater (Weeks 11–16)

**Goal:** Users can intercept, modify, and re-send requests.

| Deliverable | Details |
|---|---|
| Intercept mode | Toggle intercept; rule-based matching; FIFO queue |
| Intercept editing | Insert mode for modifying intercepted requests |
| Forward / Drop | `f` / `d` keybindings |
| Repeater module | Full tab with request editor + response viewer |
| Repeater: send | Execute edited request, display response |
| Repeater: tabs | Multiple Repeater tabs |
| Action + Command modes | Slash action registry with autocomplete; `:` global commands |
| Export | HAR 1.2 and JSONL export |
| Config file | `~/.config/charon/config.toml` parsing |
| macOS support | `kqueue` backend; cross-compile in CI |

### Phase 3: Fuzzer & Polish (Weeks 17–24)

**Goal:** Intruder/Fuzzer module; production-quality UX.

| Deliverable | Details |
|---|---|
| Fuzzer: positions | `§` delimiter marking in request template |
| Fuzzer: Sniper | Single payload list, one position at a time |
| Fuzzer: Battering Ram | Single payload list, all positions |
| Fuzzer: results | Results table with status, length, timing |
| Concurrency control | Thread pool with configurable parallelism |
| Rate limiting | Per-request delay |
| Visual mode | `v` / `V` selection + yank |
| Syntax highlighting | JSON, XML, HTML in request/response bodies |
| Colorschemes | Dark (default), light, gruvbox, solarized |
| Scope management | `:scope add/remove`, config-based |
| History filtering | `:filter` by host, method, status, MIME |
| Decompression | gzip, deflate, Brotli body decompression for display |
| Man page / help | Built-in `:help`, `--help` CLI |

### Phase 4: Advanced Fuzzer & Ecosystem (Weeks 25–36)

**Goal:** Feature parity with Burp Intruder; ecosystem integration.

| Deliverable | Details |
|---|---|
| Fuzzer: Pitchfork | Multiple lists, parallel iteration |
| Fuzzer: Cluster Bomb | Cartesian product of lists |
| Fuzzer: extract | Regex grep on responses; extract tokens |
| Response diffing | Side-by-side diff in Repeater |
| Cookie jar | Automatic cookie management |
| Import | HAR, `curl` command import |
| Plugin API (Zig) | Loadable `.so`/`.dylib` modules with stable C ABI |
| Windows native | IOCP backend |
| HTTP/2 awareness | Protocol detection; H2→H1 downgrade proxy |
| Custom keybindings | Config-based key remapping |
| Performance audit | Profile under sustained load; optimize hot paths |

### Roadmap Visualization

```mermaid
gantt
    title Charon Development Roadmap
    dateFormat  YYYY-MM-DD
    axisFormat  %b %Y

    section Phase 0 - Foundation
    TCP Listener + Event Loop     :p0a, 2026-08-01, 2w
    HTTP/1.1 Parser               :p0b, after p0a, 1w
    Event Model + Ring Buffer     :p0c, after p0a, 1w
    Minimal TUI Shell             :p0d, after p0b, 1w
    CI + Build System             :p0e, 2026-08-01, 1w

    section Phase 1 - MITM + Core TUI
    Root CA + Cert Forge          :p1a, 2026-09-01, 2w
    TLS Termination               :p1b, after p1a, 2w
    CONNECT Handler               :p1c, after p1b, 1w
    TUI Proxy Tab + Vim Nav       :p1d, 2026-09-01, 4w
    Search                        :p1e, after p1d, 1w
    MVP Demo Checkpoint           :milestone, after p1e, 0d

    section Phase 2 - Intercept + Repeater
    Intercept Mode                :p2a, 2026-10-13, 2w
    Repeater Module               :p2b, after p2a, 3w
    Command Mode                  :p2c, 2026-10-13, 2w
    Export (HAR/JSONL)            :p2d, after p2c, 1w
    Config + macOS                :p2e, after p2b, 1w

    section Phase 3 - Fuzzer + Polish
    Fuzzer Sniper + Battering Ram :p3a, 2026-12-01, 3w
    Results Table + Concurrency   :p3b, after p3a, 2w
    Visual Mode + Highlighting    :p3c, 2026-12-01, 2w
    Themes + Filtering            :p3d, after p3c, 2w
    Decompression + Docs          :p3e, after p3b, 2w

    section Phase 4 - Advanced + Ecosystem
    Pitchfork + Cluster Bomb      :p4a, 2027-02-01, 3w
    Extract + Diff                :p4b, after p4a, 2w
    Plugin API                    :p4c, after p4b, 4w
    HTTP/2 + Windows              :p4d, after p4c, 4w
```

---

## 10. Error Handling & Resilience

### 10.1 Design Principles

1. **The proxy must never crash.** The proxy engine is the data path. A panic in the proxy engine drops active connections. All proxy-path code must use `catch` / error unions, never `unreachable` on external input.

2. **The TUI may degrade, but must recover.** Terminal resize, rendering errors, and Unicode issues should be caught and handled with a re-render. If rendering fails catastrophically, fall back to a minimal error screen.

3. **Backpressure over data loss.** When the system is overloaded, prefer slowing down (backpressure to clients) over silently dropping events.

### 10.2 Error Categories & Strategies

| Category | Example | Strategy |
|---|---|---|
| **Malformed HTTP** | Invalid request line, missing Host header | Return `400 Bad Request` to client; log event with `state: .Error`; do not crash |
| **TLS handshake failure** | Client rejects forged cert; unsupported cipher | Close connection gracefully; log warning; increment `tls_error` counter |
| **Upstream unreachable** | DNS failure, connection refused, timeout | Return `502 Bad Gateway` to client; display error in response pane |
| **Upstream timeout** | No response within configurable deadline | Return `504 Gateway Timeout`; default deadline: 30 s |
| **Ring buffer overflow** | Event production > consumption | Overwrite oldest events (ring semantics); increment `events_dropped` counter in telemetry |
| **Memory pressure** | Large response bodies | Stream bodies > 10 MB without buffering; display `[body too large: 150 MB]` in UI |
| **File I/O failure** | Export file write fails, config read fails | Display error in the command dock/telemetry; retry with exponential backoff for transient errors |
| **Terminal I/O failure** | Broken pipe, terminal closed | Catch `SIGPIPE`; if stdout is closed, run proxy in headless mode (log to file) |
| **Certificate generation failure** | RNG failure, invalid key | Fatal on startup (cannot operate without CA); clear error message with remediation steps |

### 10.3 High-Throughput Traffic Handling

When Charon is used as a passthrough proxy under heavy load (e.g., proxying an entire browser session with 100+ concurrent connections):

```mermaid
flowchart TD
    A[Incoming Request Rate > Processing Rate] --> B{Intercept Enabled?}
    
    B -->|No - Passthrough| C[Fast Path: Zero-Copy Forward]
    C --> D[Event published to ring buffer]
    D --> E{Ring Buffer Full?}
    E -->|No| F[Event stored]
    E -->|Yes| G[Overwrite oldest event]
    G --> H[Increment dropped_count]
    H --> I[Display warning in telemetry and command dock]
    
    B -->|Yes - Intercept| J{Matches intercept rule?}
    J -->|No| C
    J -->|Yes| K[Enqueue to intercept queue]
    K --> L{Queue depth > max_intercept_queue?}
    L -->|No| M[Block connection, wait for user action]
    L -->|Yes| N[Auto-forward oldest intercepted request]
    N --> O[Display warning: queue overflow]
    
    F --> P[TUI update batched at 30-60 FPS]
```

**Key decisions:**

| Decision | Rationale |
|---|---|
| Ring buffer with overwrite semantics | Bounded memory; old events are less valuable than new ones in live analysis |
| TUI update batching | Rendering every event at 10 K req/s is impossible; batch updates at 30–60 FPS |
| Intercept queue max depth (default: 100) | Prevents unbounded memory growth when many requests match intercept rules |
| Intercept timeout (default: 120 s) | Prevents connections from hanging indefinitely |
| Fast-path passthrough | Requests not matching any intercept/scope rule bypass detailed processing |

### 10.4 Crash Recovery

- **Session autosave:** Every 60 seconds (configurable), Charon writes the current history ring buffer to `~/.local/share/charon/autosave.bin`.
- **On next start:** If an autosave file exists, Charon offers to restore the session: `Previous session found (142 events). Restore? [Y/n]`.
- **Core dump:** In the extremely unlikely event of a Zig safety check triggering (e.g., integer overflow in ReleaseSafe), the process produces a core dump for debugging. The proxy is stateless enough that restarting is instant.

---

## 11. Technical Constraints & Dependencies

### 11.1 Language & Toolchain

| Constraint | Value |
|---|---|
| Language | Zig (stable release; currently targeting 0.14.x) |
| Build system | `build.zig` (Zig's native build system) |
| Compiler target | `x86_64-linux-gnu`, `aarch64-linux-gnu`, `x86_64-macos`, `aarch64-macos` |
| Optimization | `ReleaseSafe` for production (retains safety checks); `ReleaseFast` available for benchmarks |
| Linking | Static by default; no dynamic library dependencies |

### 11.2 Third-Party Dependencies

> [!WARNING]
> Zig's package ecosystem is young. Each dependency must be vetted for quality, maintenance status, and Zig version compatibility. Prefer Zig-native implementations over C library bindings.

| Dependency | Purpose | Candidate | Fallback |
|---|---|---|---|
| TLS library | Client/server TLS sessions | `std.crypto.tls` (Zig stdlib) | `zig-bearssl` (BearSSL binding) |
| X.509 / ASN.1 | Certificate generation & signing | Custom implementation (ASN.1 DER builder) | `zig-bearssl` x509 |
| Async I/O | Event loop abstraction | `std.os.linux.io_uring` / custom | `epoll` / `kqueue` wrapper |
| Compression | gzip/deflate/Brotli decompression | `std.compress` (gzip, deflate) | `zig-brotli` for Brotli |
| Terminal | Raw terminal I/O, ANSI escape | Custom (direct `ioctl` + escape codes) | `zig-spoon` (terminal library) |
| TOML parser | Configuration file | `zig-toml` | Custom minimal TOML parser |

### 11.3 Development Constraints

| Constraint | Details |
|---|---|
| No allocator in hot path | Proxy fast path must be zero-allocation after startup; use arena allocators for per-request work, reset between requests |
| No global state | All state is explicitly threaded through function parameters or contained in module structs |
| Comptime for perf | Use Zig's `comptime` for HTTP method dispatch tables, lookup tables, and ANSI escape code generation |
| Test coverage | ≥ 80% coverage on parser, certificate generation, and event bus; fuzz testing on HTTP parser |
| Fuzz testing | Use `zig build fuzz` with AFL++ or Zig's built-in fuzzer on the HTTP parser and TLS certificate parser |

### 11.4 System Requirements

| Requirement | Minimum | Recommended |
|---|---|---|
| OS | Linux 4.19+ / macOS 12+ | Linux 5.6+ (io_uring) / macOS 14+ |
| Terminal | VT100-compatible, 80×24 | 256-color, 120×40+, Unicode |
| Memory | 32 MB free | 128 MB free |
| Disk | 5 MB (binary) + 10 MB (CA + config) | 100 MB (with large session exports) |

---

## 12. Security Considerations

> [!CAUTION]
> Charon is a MITM proxy by design. It terminates TLS, forges certificates, and has access to all plaintext traffic. The following security measures are critical.

### 12.1 Root CA Protection

| Measure | Details |
|---|---|
| File permissions | CA private key stored with `0600` permissions; directory with `0700` |
| Key at rest | Optional passphrase encryption of CA key (prompted on startup) |
| Key rotation | `:ca regen` command to rotate the CA; old certs are invalidated |
| Fingerprint display | CA fingerprint displayed on startup; user can verify against installed cert |

### 12.2 Operational Security

| Measure | Details |
|---|---|
| Bind address | Default `127.0.0.1` (loopback only); binding to `0.0.0.0` requires `--allow-remote` flag with a warning |
| Authentication | Optional basic auth or token for remote access (phase 4+) |
| Memory hygiene | Sensitive data (passwords, tokens in requests) cleared from memory on eviction from ring buffer (`@memset(buf, 0, len)`) |
| No telemetry | Zero network calls except explicit user-initiated proxy traffic |
| Audit log | Optional audit log of all intercepted/modified/dropped requests |

### 12.3 Supply Chain

| Measure | Details |
|---|---|
| Dependency count | Minimize; target ≤ 5 non-stdlib dependencies |
| Vendoring | All dependencies vendored in-tree via `zig fetch` |
| Reproducible builds | `zig build` produces bit-for-bit identical binaries given the same source and Zig version |
| Binary signing | Release binaries signed with minisign or cosign |

---

## 13. Success Metrics

### 13.1 Adoption Metrics (6 months post-launch)

| Metric | Target |
|---|---|
| GitHub stars | 2,000+ |
| Monthly unique clones | 500+ |
| Active contributors | 10+ |
| Bug reports from real usage | 50+ (indicates actual adoption) |
| Conference mentions / blog posts | 3+ |

### 13.2 Performance Benchmarks (published in README)

| Benchmark | Charon Target | mitmproxy Baseline | Burp Free Baseline |
|---|---|---|---|
| Cold start time | < 100 ms | ~2 s | ~10 s |
| RSS at idle | < 15 MB | ~80 MB | ~500 MB |
| Passthrough throughput | > 10 K req/s | ~2 K req/s | ~1 K req/s |
| Binary size | < 5 MB | ~50 MB (installed) | ~500 MB (with JRE) |

### 13.3 User Satisfaction (qualitative)

- Users report completing common proxy workflows (intercept → modify → forward) in fewer keystrokes than Burp.
- Users report Charon "feels like home" alongside Neovim, tmux, and other terminal tools.
- Users successfully run Charon over SSH on remote engagement machines.

---

## 14. Open Questions & Risks

### 14.1 Open Questions

| # | Question | Owner | Due Date |
|---|---|---|---|
| OQ-1 | Should Charon support transparent proxy mode (iptables redirect) in addition to explicit proxy? | Engineering | Phase 1 review |
| OQ-2 | What is the right abstraction for a plugin API? C ABI? WASM? Lua? | Architect | Phase 3 planning |
| OQ-3 | Should the Fuzzer support distributed execution across multiple Charon instances? | Product | Phase 4 planning |
| OQ-4 | Should Charon embed a Lua/WASM runtime for scripting, or rely on external tooling (pipes, JSONL output)? | Engineering | Phase 3 planning |
| OQ-5 | How should Charon handle certificate pinning in clients? Silent bypass? Warning? | Security | Phase 1 review |
| OQ-6 | Is `std.crypto.tls` mature enough for production MITM use, or should we start with BearSSL? | Engineering | Phase 0 spike |

### 14.2 Risks

| Risk | Likelihood | Impact | Mitigation |
|---|---|---|---|
| Zig stdlib TLS is immature for MITM use case | Medium | High | Spike in Phase 0; BearSSL as fallback; contribute upstream fixes |
| Zig compiler breaking changes | Medium | Medium | Pin Zig version; test against nightly in CI; maintain compat shims |
| Scope creep toward "full Burp clone" | High | Medium | Ruthless prioritization; MVP = Proxy + Repeater; Fuzzer is Phase 3 |
| Performance regression under real-world traffic patterns | Low | High | Continuous benchmarking in CI; `wrk`-based regression tests |
| Terminal compatibility issues | Medium | Low | Test against: kitty, alacritty, iTerm2, GNOME Terminal, Windows Terminal, tmux, screen |
| Adoption blocked by lack of HTTP/2 support | Medium | Medium | Most pentest traffic is HTTP/1.1; H2 downgrade proxy as stopgap |

---

## 15. Appendices

### Appendix A: Glossary

| Term | Definition |
|---|---|
| **MITM** | Man-in-the-Middle — intercepting communication between two parties |
| **Root CA** | Certificate Authority whose certificate is trusted by the client, allowing Charon to sign forged leaf certs |
| **SNI** | Server Name Indication — TLS extension that specifies the hostname the client is connecting to |
| **Ring Buffer** | Fixed-size circular buffer where new data overwrites the oldest data |
| **MPSC** | Multi-Producer, Single-Consumer — a concurrency pattern for the event bus |
| **HAR** | HTTP Archive — standardized JSON format for recording HTTP transactions |
| **TUI** | Terminal User Interface |
| **Zero-copy** | Processing data without copying it between buffers |
| **Backpressure** | Mechanism to slow down producers when consumers cannot keep up |

### Appendix B: Keybinding Quick Reference Card

```
╔══════════════════════════════════════════════════════════════════════╗
║                       CHARON QUICK REFERENCE                        ║
╠══════════════════════════════════════════════════════════════════════╣
║ NAVIGATION             │ DOCK & MODES          │ DIRECT ACTIONS     ║
║ j/k      up/down       │ /   contextual ACTION │ r   to Repeater    ║
║ gg/G     top/bottom    │ :   global COMMAND    │ f   to Fuzzer      ║
║ C-d/u    half page     │ /find   SEARCH        │ y   yank           ║
║ C-f/b    full page     │ e   INSERT            │ x   intercept      ║
║ gt/gT    workspace     │ v/V VISUAL            │ ?   help           ║
║ 1..5     select module │ Esc NORMAL            │ q   close context  ║
║ Tab/S-Tab cycle pane   │ C-Enter /send         │ n/N find match     ║
║ C-w h/j/k/l focus pane │ WAIT is asynchronous  │                    ║
╠══════════════════════════════════════════════════════════════════════╣
║ CONTEXTUAL /                         │ GLOBAL :                     ║
║ /intercept /forward /drop /repeater  │ :q :w :set :port            ║
║ /send /history /pretty /find         │ :scope :filter :export       ║
║ /start /pause /stop /payloads        │ :theme :help :ca             ║
╚══════════════════════════════════════════════════════════════════════╝
```

### Appendix C: Configuration File Example

```toml
# ~/.config/charon/config.toml

[proxy]
listen = "127.0.0.1:8080"
max_connections = 1024
request_timeout_secs = 30
max_header_size = 65536       # 64 KB
max_body_capture = 10485760   # 10 MB

[tls]
ca_dir = "~/.config/charon/ca"
key_algorithm = "ecdsa-p256"  # or "rsa-2048"
leaf_cert_validity_hours = 24
cert_cache_size = 1024

[intercept]
enabled = false
auto_forward_timeout_secs = 120
max_queue_depth = 100

[[intercept.rules]]
host = "*.example.com"
method = ["POST", "PUT"]
path = "/api/.*"

[history]
ring_buffer_size = 65536
autosave_interval_secs = 60
autosave_path = "~/.local/share/charon/autosave.bin"

[fuzzer]
default_threads = 10
default_delay_ms = 0

[ui]
theme = "charon-dark"
mouse = false
ascii_mode = false
fps_limit = 60
color_capability = "auto" # auto, truecolor, 256, or 16
compact_mode = "auto"

[ui.colors]
bg = "#0b0d10"
surface = "#11151a"
surface_raised = "#171c22"
surface_active = "#202833"
border = "#343d48"
border_strong = "#5d6a79"
text = "#d8dee7"
text_strong = "#f3f6fa"
muted = "#7f8a99"
accent = "#d7a84b"
accent_strong = "#f0c66d"
selection = "#243c50"
success = "#69c38f"
warning = "#e3aa59"
danger = "#ef746f"
info = "#73a9df"
method_get = "#78b6e5"
method_post = "#75c596"
syntax_key = "#9bb9dd"
syntax_string = "#a9cf9b"
syntax_number = "#e0b879"

[scope]
include = ["*.target.com", "api.target.com"]
exclude = ["*.google.com", "*.gstatic.com"]

[export]
default_format = "har"  # or "jsonl"
```

### Appendix D: CLI Interface

```
USAGE:
    charon [OPTIONS]

OPTIONS:
    -p, --port <PORT>          Proxy listen port [default: 8080]
    -b, --bind <ADDR>          Bind address [default: 127.0.0.1]
        --allow-remote         Allow non-loopback bind addresses
    -c, --config <FILE>        Config file path [default: ~/.config/charon/config.toml]
        --ca-dir <DIR>         CA certificate directory [default: ~/.config/charon/ca]
        --no-tui               Run in headless mode (proxy only, log to stdout)
        --ascii                Use ASCII box-drawing characters
        --theme <THEME>        Colorscheme [dark, light, gruvbox, solarized]
    -v, --verbose              Increase log verbosity (repeatable: -vvv)
    -V, --version              Print version and exit
    -h, --help                 Print help

EXAMPLES:
    charon                     Start with defaults (localhost:8080)
    charon -p 9090             Listen on port 9090
    charon --no-tui 2>err.log  Headless mode, errors to file
    charon -c ./project.toml   Use project-specific config
```

---

> [!NOTE]
> This document is a living artifact. It should be updated as architectural decisions are made and user feedback is incorporated. All stakeholders are encouraged to comment on open questions before Phase 0 development begins.

---

*End of Document*
