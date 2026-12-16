# Stage 100 — MITM & Core TUI

**Phase:** 1  
**Timeline:** Weeks 5–10  
**Status:** Implemented (merged into `main` in Stage 500; preserved by tag `stage-100`); UI corrections tracked in Stage 500  
**PRD Reference:** [Phase 1: MITM & Core TUI](../PRD.md#phase-1-mitm--core-tui-weeks-510)  
**Depends On:** [Stage 000 — Foundation](../000_foundation/000_foundation.md)  
**Comprehensive Code & Concepts Guide:** [GUIDE.md](GUIDE.md)

---

## Goal

Make Charon a real HTTPS intercepting proxy. By the end of this stage, Charon can MITM TLS traffic using its own Root CA, forge per-host certificates on the fly, and present captured HTTPS traffic in a fully navigable, Vim-motion TUI with split panes, syntax highlighting foundations, and search. **This is the demo-able MVP** — the first version worth showing to users.

> **The test:** Configure your browser to use `localhost:8080` as its proxy. Browse to `https://example.com`. See the decrypted request/response in Charon's TUI. Navigate with `j/k/gg/G`. Search with `/`.

---

## What You'll Build

### Deliverables

| ID | Deliverable | Description |
|---|---|---|
| 100-01 | **Root CA Generation** | Auto-generate an ECDSA P-256 Root CA on first run. Store key + cert in `~/.config/charon/ca/` with `0600` permissions. Print SHA-256 fingerprint and install instructions. |
| 100-02 | **Certificate Forge** | Given a hostname (from SNI or CONNECT), generate a short-lived leaf certificate signed by the Root CA. Cache in an LRU (max 1024 entries). |
| 100-03 | **SNI Extraction** | Parse the TLS `ClientHello` message to extract the Server Name Indication extension. Fall back to CONNECT host if SNI is absent. |
| 100-04 | **TLS Termination (Client-Side)** | Complete a TLS handshake with the client using the forged certificate. Charon acts as the TLS server. |
| 100-05 | **TLS Origination (Upstream)** | Open a TLS connection to the real upstream server. Charon acts as the TLS client. Verify the upstream cert (configurable). |
| 100-06 | **CONNECT Handler** | Handle the `CONNECT` method: respond `200 Connection Established`, then transition the connection to the TLS MITM pipeline. |
| 100-07 | **TUI: Proxy Tab** | Split layout — history table (left), request detail (right-top), response detail (right-bottom). |
| 100-08 | **TUI: Vim Navigation** | Full Normal mode: `j/k`, `gg/G`, `Ctrl-d/Ctrl-u`, `Ctrl-f/Ctrl-b`, `Tab` for pane focus, `Ctrl-w` splits. |
| 100-09 | **TUI: Tab Bar** | Module tab bar at top. `gt/gT` and `1`–`4` to switch. Only Proxy tab is functional in this stage. |
| 100-10 | **TUI: Status Bar** | Mode indicator, event count, current position, listen port. |
| 100-11 | **Search** | `/` activates search mode. Incremental search across URL, headers, body. `n/N` for next/previous match. |

### Architecture at End of Stage 100

```mermaid
graph LR
    subgraph Client
        Browser[Browser / curl]
    end

    subgraph Charon
        direction TB
        Listen[TCP Listener]
        Connect[CONNECT Handler]
        SNI[SNI Extractor]
        CertForge[Certificate Forge]
        CA[Root CA]
        TLS_C[TLS Server<br/>client-side]
        TLS_U[TLS Client<br/>upstream-side]
        Parser[HTTP Parser]
        EventBus[Event Ring Buffer]
        
        subgraph TUI
            TabBar[Tab Bar]
            History[History Table]
            ReqView[Request Viewer]
            ResView[Response Viewer]
            StatusBar[Status Bar]
            VimInput[Vim Input FSM]
            Search[Search Engine]
        end
    end

    subgraph Upstream
        Server[HTTPS Server]
    end

    Browser -->|CONNECT host:443| Listen
    Listen --> Connect
    Connect -->|200 Established| Browser
    Browser -->|ClientHello| SNI
    SNI --> CertForge
    CertForge --> CA
    CA -->|Signed leaf cert| TLS_C
    TLS_C -->|Decrypted HTTP| Parser
    Parser --> EventBus
    EventBus --> History
    History --> ReqView
    History --> ResView
    TLS_U --> Server
    Parser -->|Re-encrypted| TLS_U
```

---

## Concepts You Need to Understand

### 1. TLS (Transport Layer Security)

**Why it matters:** TLS is the encryption layer you're breaking open. To MITM it, you need to deeply understand how the handshake works, what certificates are, and what trust means.

**Key Concepts:**
- **TLS handshake** — the multi-step protocol where client and server agree on a cipher suite, exchange keys, and establish an encrypted channel.
  - **ClientHello** — client sends supported protocol versions, cipher suites, and extensions (including SNI).
  - **ServerHello** — server selects a cipher suite and sends its certificate.
  - **Key Exchange** — ECDHE (Elliptic Curve Diffie-Hellman Ephemeral) is the modern standard.
  - **Finished** — both sides verify the handshake integrity.
- **TLS 1.2 vs. 1.3** — TLS 1.3 simplified the handshake (1-RTT), removed unsafe cipher suites, and encrypted more of the handshake. Your proxy must support both.
- **Cipher suites** — the combination of key exchange, authentication, encryption, and MAC algorithms. Example: `TLS_ECDHE_ECDSA_WITH_AES_128_GCM_SHA256`.
- **Session resumption** — TLS allows reusing previously negotiated parameters to speed up reconnection. Be aware of this but don't optimize for it in the MVP.

**Resources:**
- 📖 [The Illustrated TLS 1.2 Connection](https://tls12.xargs.org/) — **Start here.** Visual byte-by-byte walkthrough of every handshake message. Exceptional.
- 📖 [The Illustrated TLS 1.3 Connection](https://tls13.xargs.org/) — Same quality, for TLS 1.3.
- 📖 [RFC 8446 — TLS 1.3](https://www.rfc-editor.org/rfc/rfc8446) — The specification. Dense but the source of truth.
- 📖 [Bulletproof TLS and PKI (Ivan Ristić)](https://www.feistyduck.com/books/bulletproof-tls-and-pki/) — Comprehensive book on TLS from the creator of SSL Labs.
- 📹 [TLS 1.3: Better for Humans, Worse for Robots (Filippo Valsorda)](https://www.youtube.com/watch?v=CFJgCMFOuTY) — Practical talk on TLS 1.3 from a Go crypto engineer.

---

### 2. X.509 Certificates & PKI

**Why it matters:** You're building a Certificate Authority. You need to understand the anatomy of a certificate, how signing works, and what makes a browser trust (or reject) a certificate.

**Key Concepts:**
- **X.509 certificate** — a data structure (ASN.1 DER-encoded) containing: subject, issuer, public key, validity period, extensions, and a signature from the issuer.
- **Certificate chain** — Leaf cert → Intermediate CA → Root CA. Your chain will be: Forged leaf → Charon Root CA.
- **ASN.1 / DER** — Abstract Syntax Notation One is the data model; Distinguished Encoding Rules is the binary encoding. You'll need to construct DER-encoded certificates programmatically.
- **Key types** — ECDSA P-256 (small, fast) vs. RSA-2048 (compatible, larger). Default to ECDSA.
- **Subject Alternative Name (SAN)** — modern browsers require the hostname in the SAN extension, not just the Common Name (CN).
- **Certificate validity** — your forged leaf certs should be short-lived (24 hours) to minimize exposure if the CA key is compromised.
- **PEM vs. DER** — PEM is Base64-encoded DER with header/footer lines. You'll need both formats.

**Resources:**
- 📖 [A Gentle Introduction to X.509 (smallstep)](https://smallstep.com/blog/everything-pki/) — Excellent modern overview of PKI.
- 📖 [RFC 5280 — X.509 PKI Certificate Profile](https://www.rfc-editor.org/rfc/rfc5280) — The full spec. Focus on sections 4 (Certificate), 4.1 (Basic Certificate Fields), and 4.2 (Extensions).
- 📖 [A Layman's Guide to a Subset of ASN.1, BER, and DER](https://luca.ntop.org/Teaching/Appunti/asn1.html) — The best practical intro to ASN.1 encoding.
- 🔍 [mitmproxy's cert generation code](https://github.com/mitmproxy/mitmproxy/blob/main/mitmproxy/certs.py) — Python, but the logic is clear. Study what fields they set on forged certs.
- 🔧 `openssl x509 -text -noout -in cert.pem` — Use this to inspect certificates during development.

**Zig-Specific Notes:**
- You'll likely need a custom ASN.1 DER builder since Zig's stdlib doesn't have one.
- The `std.crypto.Certificate` namespace has X.509 parsing but limited generation capabilities. Evaluate whether it's sufficient.
- For signing, use `std.crypto.sign.ecdsa.EcdsaP256Sha256`.

---

### 3. MITM Proxy Architecture

**Why it matters:** The MITM pipeline is the sequence of operations that transforms an opaque TLS tunnel into readable plaintext. Getting the order of operations wrong means handshake failures, corrupted connections, or security bypasses.

**Key Concepts:**
- **Explicit proxy (CONNECT method)** — the client tells the proxy which server it wants to connect to, and the proxy creates a tunnel. The proxy sees the `CONNECT` request in plaintext, then the connection becomes encrypted.
- **The MITM sequence:**
  1. Client sends `CONNECT example.com:443 HTTP/1.1`
  2. Proxy responds `200 Connection Established`
  3. Client begins TLS handshake (sends `ClientHello`)
  4. Proxy extracts SNI from `ClientHello`
  5. Proxy forges a certificate for `example.com` signed by Root CA
  6. Proxy completes TLS handshake with client using forged cert
  7. Proxy opens a new TLS connection to real `example.com:443`
  8. HTTP traffic is now plaintext on both sides of Charon
- **Certificate caching** — forging a cert is expensive (key generation + signing). Cache forged certs in an LRU keyed by hostname.
- **Upstream certificate verification** — should Charon verify the upstream server's real certificate? Default yes (to warn the user), but allow overriding for pentesting (self-signed targets).
- **Connection lifecycle** — a single CONNECT tunnel may carry multiple HTTP/1.1 requests (keep-alive). The TLS sessions persist across them.

**Resources:**
- 📖 [How mitmproxy Works](https://docs.mitmproxy.org/stable/concepts-howmitmproxyworks/) — **Essential reading.** Clear explanation of the MITM pipeline with diagrams.
- 📖 [Burp Suite Proxy Documentation](https://portswigger.net/burp/documentation/desktop/tools/proxy) — Understand the user-facing model you're replicating.
- 📖 [RFC 9110 §9.3.6 — CONNECT](https://www.rfc-editor.org/rfc/rfc9110#name-connect) — The spec for the CONNECT method.
- 🔍 [mitmproxy source: proxy/server.py](https://github.com/mitmproxy/mitmproxy/blob/main/mitmproxy/proxy/server_hooks.py) — Reference implementation of the MITM pipeline.

---

### 4. LRU Cache Implementation

**Why it matters:** The certificate cache is hit on every HTTPS connection. A fast LRU cache with O(1) lookup and eviction keeps TLS overhead low.

**Key Concepts:**
- **LRU (Least Recently Used)** — eviction policy that removes the entry that hasn't been accessed for the longest time.
- **Classic implementation** — hashmap + doubly-linked list. Hashmap for O(1) lookup, linked list for O(1) eviction and move-to-front.
- **Bounded capacity** — fixed size (1024 entries). When full, evict the tail of the linked list.
- **Thread safety** — the cert cache is accessed from proxy worker threads. Use a read-write lock (many concurrent reads, rare writes).

**Resources:**
- 📖 [LRU Cache — LeetCode #146](https://leetcode.com/problems/lru-cache/) — Classic algorithm question. Implement it in Zig as a warm-up exercise.
- 📖 [Zig `std.HashMap`](https://ziglang.org/documentation/master/std/#std.hash_map.HashMap) — Zig's built-in hashmap. Combine with an intrusive linked list.
- 🔍 [Intrusive linked lists in Zig](https://ziglang.org/documentation/master/std/#std.DoublyLinkedList) — `std.DoublyLinkedList` is intrusive by design. Perfect for LRU.

---

### 5. Vim-Modal Input System

**Why it matters:** The modal input system is what makes Charon feel like Vim. It's a finite state machine that interprets the same keypress differently depending on the current mode.

**Key Concepts:**
- **Finite State Machine (FSM)** — the input handler is a state machine with states: `Normal`, `Visual`, `Command`, `Search`, (and later `Intercept`, `Insert`).
- **Key sequences** — some actions require multi-key input: `gg` (two key presses), `Ctrl-w h` (modifier + key sequence). You need a key sequence accumulator with a timeout.
- **Key mapping** — store keybindings as a trie or flat lookup table. Maps `(mode, key_sequence) → action`.
- **Action dispatch** — actions are enums: `MoveUp`, `MoveDown`, `ScrollHalfPageDown`, `FocusNextPane`, `EnterSearchMode`, etc.

**Resources:**
- 📖 [Vim's Modal Editing (Learn Vim the Smart Way, Ch. 1)](https://learnvim.irian.to/basics/starting_vim) — Understand the philosophy of modes.
- 📖 [Building a Text Editor (antirez)](https://viewsourcecode.org/snaptoken/kilo/) — Chapters on input handling are directly applicable.
- 📖 [Neatvi source code](https://github.com/nicm/neatvi) — Minimal vi clone in C. Study its input loop and mode handling.
- 📖 [Finite State Machines in Game Development](https://gameprogrammingpatterns.com/state.html) — Clear explanation of the state pattern.

**Zig-Specific Notes:**
- Model modes as a tagged union: `const Mode = union(enum) { normal: NormalState, search: SearchState, command: CommandState };`
- Use `std.StaticStringMap` for fast key-to-action lookup at comptime.

---

### 6. TUI Layout Management

**Why it matters:** Charon's multi-pane layout (history table, request viewer, response viewer) needs to be dynamically resizable, handle terminal resize events, and render efficiently.

**Key Concepts:**
- **Box model** — each pane is a rectangle defined by `(x, y, width, height)`. The layout manager divides available space among panes.
- **Split layout** — horizontal split (top/bottom) and vertical split (left/right). Panes can be nested.
- **Constraint-based layout** — define panes as ratios or fixed sizes. Example: left pane = 40%, right pane = 60%. Or: status bar = 1 row, remaining = content.
- **Focus management** — one pane has focus at a time. `Tab` cycles focus. Only the focused pane receives keyboard input.
- **Partial re-render** — only redraw panes whose content has changed. Use a dirty flag per pane.

**Resources:**
- 📖 [Tcell layout patterns](https://github.com/gdamore/tcell) — Go TUI library. Study its layout primitives.
- 📖 [tview (Go)](https://github.com/rivo/tview) — Higher-level Go TUI with flex layouts. Great model for Charon's layout.
- 🔍 [Zig TUI examples](https://github.com/xyaman/mibu) — `mibu` is a minimal Zig terminal library. Study its rendering approach.
- 📖 [CSS Flexbox mental model](https://css-tricks.com/snippets/css/a-guide-to-flexbox/) — The flex layout model applies conceptually to TUI layout.

---

## Detailed Implementation Sub-Specs

Each sub-spec below covers one or more deliverables in exhaustive detail, ordered for sequential execution by a Zig 0.14.0 implementation agent:

| Spec | Deliverable | Description |
|---|---|---|
| [`101_root_ca.md`](101_root_ca.md) | 100-01 | CA key generation, X.509v3 cert structure, ASN.1 DER builder, file storage, first-run UX |
| [`102_certificate_forge.md`](102_certificate_forge.md) | 100-02 | Leaf cert generation, SAN extension, LRU cache with RwLock thread safety |
| [`103_sni_extraction.md`](103_sni_extraction.md) | 100-03 | TLS ClientHello parsing, SNI extension extraction, CONNECT host fallback |
| [`104_tls_termination.md`](104_tls_termination.md) | 100-04, 100-05 | Client-side TLS server, upstream TLS client, TlsStream abstraction |
| [`105_connect_handler.md`](105_connect_handler.md) | 100-06 | CONNECT method handling, connection state transitions, MITM pipeline orchestration |
| [`106_proxy_tab_tui.md`](106_proxy_tab_tui.md) | 100-07, 100-08, 100-09, 100-10 | Multi-pane layout, Vim FSM, key sequences, tab bar, status bar |
| [`107_search.md`](107_search.md) | 100-11 | Search mode, incremental matching, result highlighting, n/N navigation |

---

## Exit Criteria

Before moving to Stage 200, all of the following must be true:

- [x] Charon generates a Root CA on first run; prints fingerprint and install instructions
- [ ] After installing the CA, `curl -x http://localhost:8080 https://example.com` returns the correct response
- [ ] Browser (Firefox/Chrome with proxy configured) can browse HTTPS sites through Charon
- [ ] Decrypted requests/responses appear in the TUI Proxy tab
- [ ] TUI has three panes: history list, request detail, response detail
- [ ] Navigation works: `j/k/gg/G/Ctrl-d/Ctrl-u/Tab`
- [ ] Search works: `/query` highlights matches, `n/N` cycles through them
- [ ] Tab bar renders (Proxy tab active; others are placeholders)
- [ ] Status bar shows: mode, event count, position, port
- [x] Certificate forge uses LRU cache; second request to same host is < 1 ms overhead
- [ ] No TLS errors in browser for sites using standard ciphers
- [ ] Memory under load (100 concurrent HTTPS connections) < 50 MB

---

## Dependencies

| Dependency | Stage | Required Deliverables |
|---|---|---|
| TCP Listener | 000 | 000-01 (listener), 000-05 (event model) |
| HTTP Parser | 000 | 000-02, 000-03 (request/response parsing) |
| Minimal TUI | 000 | 000-06 (raw mode, basic rendering) |

## Blocks

| Blocked Stage | Reason |
|---|---|
| Stage 200 (Intercept & Repeater) | Requires TLS MITM pipeline and full TUI from Stage 100 |

---

*Previous: [Stage 000 — Foundation](../000_foundation/000_foundation.md)*  
*Next: [Stage 200 — Intercept & Repeater](../200_intercept_repeater/200_intercept_repeater.md)*
