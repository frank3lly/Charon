# Stage 100 — MITM & Core TUI: How It All Works

This guide explains what Stage 100 of Charon builds, how every piece fits together, and why each design decision was made. It is written for you, the human reader, as a continuous narrative. There are no code snippets or architecture diagrams here — just a thorough, clear explanation of what the software does at this stage and how it does it.

---

## What This Stage Accomplishes

Stage 000 built a plaintext HTTP proxy with a basic terminal interface. Stage 100 transforms Charon into something fundamentally more powerful: a man-in-the-middle HTTPS proxy with a fully navigable, Vim-style terminal user interface. By the end of this stage, you can configure your browser to route traffic through Charon, browse to any HTTPS website, and see the fully decrypted request and response in a multi-pane terminal interface — navigable with Vim keybindings, searchable, and organized with tabs.

This is the demo-able MVP. It is the first version of Charon worth showing to other people.

---

## Breaking Open TLS: The Concept

Every modern website uses HTTPS, which means the traffic between your browser and the server is encrypted with TLS (Transport Layer Security). When you visit https://example.com, your browser and the server perform a cryptographic handshake, agree on encryption keys, and then all subsequent communication is opaque ciphertext. A normal proxy sitting in between sees nothing but encrypted gibberish.

To inspect this traffic, Charon performs a man-in-the-middle attack — but a cooperative one. The idea is that you, the user, explicitly trust Charon by installing its custom root certificate authority into your browser or operating system. Once this trust is established, Charon can dynamically forge certificates for any website you visit, impersonate that website to your browser, decrypt the traffic, inspect it, re-encrypt it, and forward it to the real server. Your browser shows a green padlock because it trusts Charon's root CA, and the real server has no idea a proxy is involved.

This is the same technique used by professional security tools like Burp Suite and mitmproxy. It requires the user's active participation (installing the CA certificate), which is what makes it ethical and distinguishable from a malicious attack.

---

## The Root Certificate Authority

The foundation of the entire MITM capability is a root certificate authority that Charon generates on its very first run. A certificate authority is an entity that can sign digital certificates, vouching that a given public key belongs to a given domain name. Operating systems and browsers ship with a list of trusted root CAs — companies like DigiCert, Let's Encrypt, and GlobalSign. By installing Charon's root CA into this trust store, you are telling your system to trust any certificate that Charon signs.

When Charon launches for the first time, it generates an ECDSA P-256 key pair. ECDSA (Elliptic Curve Digital Signature Algorithm) with the P-256 curve was chosen because it produces small, fast signatures while providing security equivalent to a 3072-bit RSA key. The private key is the most sensitive piece of data in the entire system — anyone who possesses it can impersonate any website to your browser. It is stored on disk with restrictive file permissions (readable only by the owner) in a configuration directory under your home folder.

The root certificate itself is a self-signed X.509v3 certificate. X.509 is the standard format for digital certificates, and the data is encoded using ASN.1 DER — a compact binary encoding scheme. The certificate contains the subject name ("Charon Root CA"), the public key, a validity period of ten years, and critical extensions that mark it as a certificate authority with the authority to sign other certificates. Charon signs this certificate with its own private key (hence "self-signed") and writes it to disk in PEM format, which is simply the binary DER data encoded as Base64 text with header and footer lines.

After generating the CA, Charon prints the certificate's SHA-256 fingerprint — a unique hash that identifies it — along with instructions for installing it in Linux, macOS, and Firefox. This fingerprint lets you verify that the certificate your browser trusts is genuinely the one Charon generated, not something injected by an attacker.

On subsequent runs, Charon detects the existing CA files and loads them instead of regenerating. This means your browser only needs to trust the CA once.

---

## Forging Certificates On the Fly

With the root CA in place, Charon can now forge certificates for individual websites. When you browse to https://example.com through Charon, the proxy needs to present a certificate that claims to be example.com — and it needs to produce this certificate in milliseconds, before the TLS handshake times out.

The certificate forge generates a new ECDSA P-256 key pair for each hostname, constructs an X.509v3 leaf certificate with the hostname in the Subject Alternative Name extension (which is where modern browsers look for the domain name), sets a short validity period of 24 hours to minimize exposure if the CA key is ever compromised, and signs the certificate with the root CA's private key. The browser receives this certificate, verifies the signature chain back to the trusted root CA, and accepts it.

Because generating a key pair and constructing and signing a certificate involves real cryptographic computation, doing it for every single HTTPS request would be expensive. Charon avoids this with an LRU (Least Recently Used) cache. The cache holds up to 1024 forged certificates, keyed by hostname. When a request comes in for a hostname that already has a cached certificate, the cached version is returned instantly. When the cache is full, the hostname that hasn't been accessed for the longest time is evicted to make room.

The LRU cache is implemented as a combination of a hash map and a doubly-linked list. The hash map provides instant lookup by hostname, and the linked list maintains the access order. When a certificate is accessed, its node is moved to the front of the list. When eviction is needed, the node at the back of the list is removed. Both operations are constant-time. The cache is protected by a read-write lock because multiple proxy connections might request certificates for different hostnames simultaneously — many threads can read the cache at the same time, but only one can write to it.

---

## Extracting the Hostname from TLS

Before Charon can forge a certificate, it needs to know which hostname the client is trying to reach. This information comes from the TLS handshake itself, specifically from the Server Name Indication extension in the ClientHello message.

When a client initiates a TLS connection, the very first message it sends is the ClientHello. This message is partially unencrypted (in TLS 1.2, almost entirely so) and contains, among other things, the SNI extension — a field that tells the server which hostname the client wants to connect to. This extension was originally designed to allow a single server to host multiple HTTPS websites on the same IP address, but it is enormously useful for proxies because it reveals the intended destination before any encryption is established.

Charon parses the ClientHello message directly from the raw bytes in the connection buffer. The TLS record layer has a fixed structure: a content type byte (0x16 for handshake), a protocol version, and a length. Inside the handshake record, the ClientHello has a specific type code (0x01), followed by the protocol version, 32 bytes of random data, a variable-length session ID, a list of supported cipher suites, a list of compression methods, and finally the extensions.

Charon scans through the extensions looking for type 0x0000, which is the server_name extension. Inside it, there is a list of server names, each tagged with a type (0x00 for hostname). Charon extracts the hostname as a slice pointing directly into the connection buffer — no memory allocation required. This is the same zero-copy philosophy used throughout Stage 000.

If the ClientHello does not contain an SNI extension (which is rare but possible), Charon falls back to the hostname from the CONNECT request that preceded the TLS handshake. Between these two sources, Charon always knows which hostname to forge a certificate for.

---

## The TLS Handshake: Both Sides

The heart of the MITM operation is performing two TLS handshakes simultaneously — one with the client, where Charon acts as the TLS server, and one with the upstream server, where Charon acts as the TLS client.

On the client side, after extracting the SNI and forging the appropriate certificate, Charon completes a TLS handshake with the browser. The browser sends its ClientHello, Charon responds with a ServerHello containing the forged certificate, the two parties exchange keys using Elliptic Curve Diffie-Hellman Ephemeral (ECDHE) key agreement, and once the handshake completes, all further communication on that connection is encrypted with session keys known to both Charon and the browser. From the browser's perspective, it has established a secure connection to example.com. In reality, it has established a secure connection to Charon, which is holding a certificate that says "I am example.com" and is trusted because the root CA signed it.

On the upstream side, Charon opens a new TCP connection to the real example.com server and initiates a standard TLS handshake as a client. Charon sends its own ClientHello, the real server responds with its genuine certificate, Charon verifies the certificate chain (optionally — this can be disabled for pentesting against servers with self-signed certificates), and once the handshake completes, Charon has a second encrypted channel, this time to the real server.

Now Charon is sitting in the middle with two decrypted streams. When the browser sends an HTTP request over its TLS connection to Charon, Charon decrypts it, inspects it, re-encrypts it, and sends it over its TLS connection to the real server. The real server's response follows the reverse path. The existing HTTP parsers from Stage 000 work identically on this decrypted data — they don't know or care that the bytes were originally encrypted.

Zig's standard library includes a TLS client implementation, which Charon uses for the upstream (outbound) connection. However, Zig does not include a TLS server implementation, so Charon links against an external library for the client-facing (inbound) TLS server role. This dependency is managed through the Zig build system and is statically linked into the final binary.

---

## Handling the CONNECT Method

The entire MITM sequence is triggered by the HTTP CONNECT method. When a browser is configured to use an HTTP proxy and navigates to an HTTPS URL, it doesn't send the actual request through the proxy directly. Instead, it first sends a CONNECT request that says, in essence, "I want to establish a tunnel to example.com on port 443."

In Stage 000, the HTTP parser already recognized the CONNECT method, but it was not handled. Stage 100 adds a complete CONNECT handler that orchestrates the MITM pipeline.

The sequence of events is precise and must happen in exactly this order. First, the proxy receives the CONNECT request from the client and parses it to extract the target hostname and port. Second, the proxy sends back a "200 Connection Established" response to the client. This tells the browser that the tunnel is open and it can begin its TLS handshake. Third, the client sends a TLS ClientHello, which Charon reads from the connection buffer. Fourth, Charon extracts the SNI from the ClientHello to determine the hostname. Fifth, Charon obtains (forging if necessary) a certificate for that hostname from the certificate cache. Sixth, Charon completes the TLS handshake with the client using the forged certificate. Seventh, Charon opens a TCP connection to the real upstream server and completes a TLS handshake as a client. Eighth, Charon is now a decrypting bridge — it reads decrypted HTTP from the client, forwards it encrypted to the upstream, reads the encrypted response from the upstream, decrypts it, and forwards it decrypted to the client.

The connection state machine from Stage 000 is extended with new states to track this progression. A connection moves from reading the initial request, to recognizing it as a CONNECT, to performing the client-side TLS handshake, to performing the upstream TLS handshake, and finally to the steady state of forwarding decrypted HTTP traffic back and forth. Each state transition happens within the same epoll-driven event loop, so the proxy remains fully non-blocking throughout.

This handler is the integration point where all the preceding work comes together. The root CA provides the signing authority. The certificate forge produces the impersonation certificate. The SNI extractor identifies the target hostname. The TLS engine establishes encrypted channels on both sides. And the existing HTTP parsers and forwarding pipeline process the now-decrypted traffic exactly as they did with plaintext HTTP in Stage 000.

---

## The New Terminal Interface

Stage 000's TUI was minimal — a single scrollable list of captured events. Stage 100 transforms it into a professional, multi-pane interface inspired by tools like Burp Suite but navigated entirely with Vim keybindings.

### The Layout System

The terminal screen is divided into regions using a box-based layout system. Each region, called a pane, is a rectangle defined by its position and dimensions. The layout is computed dynamically based on the terminal's current size, so it adapts when you resize the window.

The screen is organized into four layers from top to bottom. The first row is the tab bar. Below it is the main content area, which occupies most of the screen. The last row is the status bar.

The content area is split vertically. The left side, taking roughly forty percent of the width, shows the history table — the same list of captured events from Stage 000, now rendered inside a pane. The right side is split horizontally into two halves. The upper half shows the full request details (headers and body) for the currently selected event. The lower half shows the full response details. This three-pane layout lets you browse the traffic history on the left while simultaneously reading the selected request and response on the right, without switching views or scrolling back and forth.

When the terminal is resized, a SIGWINCH signal triggers a recalculation of all pane dimensions, and the entire frame is re-rendered to fit the new size. The layout system supports both fixed-size constraints (the tab bar and status bar are always exactly one row tall) and proportional constraints (the content panes divide the remaining space by ratios).

### The Vim Input System

Charon's input handling is a finite state machine with multiple modes, modeled directly on Vim's modal editing philosophy. At any given moment, the interface is in one of three modes: Normal, Search, or Command.

In Normal mode, which is the default, keypresses navigate the interface. The j and k keys move the selection up and down in the history table. The G key jumps to the bottom of the list, and pressing g twice in quick succession (gg) jumps to the top. Ctrl-d and Ctrl-u scroll half a page down and up. Ctrl-f and Ctrl-b scroll a full page. Tab cycles the keyboard focus between the three content panes — when a pane has focus, scrolling keys affect that pane's content. The Ctrl-w prefix followed by h, j, k, or l moves focus to a specific pane directionally, mimicking Vim's window navigation.

The key sequence handling deserves special attention because some commands require multiple keystrokes. When you press g, Charon doesn't immediately jump to the top — it waits briefly (500 milliseconds) to see if you press g again. If you do, it executes the gg command (jump to top). If you press a different key or the timeout expires, Charon treats the first g as a standalone keypress. This is managed by a key accumulator that buffers partial sequences and resolves them on the next keypress or timeout. The same mechanism handles the gt and gT sequences for switching tabs, and the Ctrl-w prefix for pane navigation.

Each key combination maps to an action — an internal command like MoveUp, MoveDown, JumpTop, CycleFocus, EnterSearch, and so on. The mapping from keystrokes to actions is stored in a lookup structure, and the action is dispatched to the appropriate handler based on the current state. This decoupling of input parsing from action execution makes it easy to add new keybindings in future stages without modifying the core input loop.

### The Tab Bar

The top row of the screen shows a tab bar with four tabs: Proxy, Scanner, Repeater, and Settings. Only the Proxy tab is functional in this stage — the others are placeholders that will come alive in later stages. The active tab is highlighted with reverse video (swapped foreground and background colors). You can switch tabs using gt (next tab), gT (previous tab), or by pressing a number key (1 through 4) to jump directly to a tab.

### The Status Bar

The bottom row shows contextual information about the current state. It displays the current mode name (NORMAL, SEARCH, or COMMAND), the total number of captured events, the position of the selection within the list (e.g., "15/42"), and the port Charon is listening on. When in Search mode, the status bar transforms into a search input field showing the query as you type it.

---

## Search

The search feature lets you find specific requests in the traffic history. Pressing the forward slash key (/) transitions the interface from Normal mode to Search mode. The status bar becomes an input field where you type your search query. As you type each character, the search executes incrementally — the history table is filtered in real time to show only events that match the current query.

The search compares the query against the URL, hostname, path, headers, and status code of every captured event. The comparison is case-insensitive, so searching for "json" will match "Content-Type: application/JSON". Matching events are highlighted in the history pane, and matching text within the request and response viewers is visually emphasized.

Pressing Enter confirms the search and returns to Normal mode with the results locked in. Pressing Escape cancels the search and restores the original, unfiltered view. Once a search is confirmed, pressing n in Normal mode jumps to the next match and N jumps to the previous match, letting you cycle through the results without re-entering the query.

The search engine maintains a list of matching event indices and the index of the currently selected match. This state persists between mode transitions, so you can search, return to Normal mode, browse other events, and then press n to jump back to the next search result.

---

## How It All Flows Together

Let's trace a complete request from browser to server and back, through every component in Stage 100.

You open your browser, which is configured to use localhost:8080 as its HTTP proxy. You navigate to https://example.com. The browser connects to Charon and sends "CONNECT example.com:443 HTTP/1.1". Charon's TCP listener accepts the connection, reads the request into the connection buffer, and the HTTP parser identifies it as a CONNECT request.

The CONNECT handler takes over. It sends "200 Connection Established" back to the browser. The browser, believing the tunnel is open, begins a TLS handshake by sending a ClientHello. Charon reads the ClientHello from the connection buffer and the SNI extractor finds "example.com" in the server_name extension.

The certificate forge checks its LRU cache for "example.com". Finding none (this is the first visit), it generates a new ECDSA key pair, constructs an X.509 leaf certificate with "example.com" in the Subject Alternative Name, signs it with the root CA, inserts it into the cache, and returns it.

Charon completes the TLS handshake with the browser using the forged certificate. The browser verifies the certificate chain (forged leaf → Charon Root CA), trusts it because you installed the root CA earlier, and the client-side TLS channel is established.

Meanwhile, Charon opens a TCP connection to the real example.com on port 443 and performs a TLS handshake as a client. The real server presents its genuine certificate, Charon verifies it, and the upstream TLS channel is established.

Now both sides are decrypted. The browser sends "GET / HTTP/1.1" over its TLS connection. Charon decrypts it, parses it with the HTTP request parser, rewrites it to origin-form, re-encrypts it, and sends it to the real server. The real server responds with "HTTP/1.1 200 OK" and the HTML body. Charon decrypts the response, parses it, records an event (method: GET, host: example.com, path: /, status: 200, size: 1256 bytes, duration: 45ms), publishes the event to the lock-free ring buffer, re-encrypts the response, and forwards it to the browser.

The TUI thread, spinning in the main loop, drains the event from the ring buffer and adds it to the event list. On the next render cycle, the new event appears in the history table. You press j to select it, and the right-side panes populate with the full request headers and the full response headers and body. You press / and type "example" — the search highlights the matching event. You press Enter and then n to cycle through other matches.

The entire exchange took milliseconds. The browser shows example.com's webpage. Charon shows you everything that happened underneath.

---

## What Comes Next

With Stage 100 complete, Charon is a functional HTTPS intercepting proxy with a professional-grade terminal interface. Stage 200 will add the ability to intercept requests in flight — pausing them, modifying them, and forwarding them — along with a Repeater tool that lets you manually resend and modify requests for testing. The foundation built in this stage, particularly the TLS engine, the modular TUI layout, and the Vim input system, is designed to support these future capabilities without architectural changes.

---

*This concludes the guide for Stage 100. You should now have a complete mental model of how Charon intercepts HTTPS traffic, forges certificates, manages TLS sessions, and presents everything in a navigable terminal interface.*
