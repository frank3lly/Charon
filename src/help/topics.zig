const std = @import("std");
const action_mod = @import("../tui/action.zig");
pub const ActionId = action_mod.ActionId;

pub const HelpTopic = struct {
    name: []const u8,
    aliases: []const []const u8,
    title: []const u8,
    summary: []const u8,
    body: []const u8,
};

pub const TopicActions = struct {
    topic_name: []const u8,
    actions: []const ActionId,
};

pub const TOPICS = [_]HelpTopic{
    .{
        .name = "index",
        .aliases = &.{ "toc", "overview" },
        .title = "Charon Help Index",
        .summary = "Overview of documentation topics and quick start guidance",
        .body =
        \\# Charon Help
        \\
        \\Charon is a native terminal HTTP/HTTPS inspection proxy and resilience
        \\testing tool designed for security engineers and developers.
        \\
        \\# Available Topics
        \\
        \\- index          This help overview and topic index
        \\- proxy          HTTP/HTTPS capturing proxy, exchange history, and details
        \\- intercept      Request interception gate, hold queue, and editing
        \\- repeater       Manual request crafting, replay tabs, and response comparison
        \\- fuzzer         Target resilience testing: Sniper, Battering Ram, Pitchfork, Cluster Bomb
        \\- payloads       Wordlist files, character sets, and parameter markers
        \\- results        Attack results table, paging, metrics, and sorting
        \\- visual         Vim-like visual character and line selection modes
        \\- commands       Command dock usage, ':' commands, and '/' actions
        \\- filter         View-only predicate filtering over captured history
        \\- scope          Pre-capture include and exclude rules, TCP tunneling
        \\- themes         Visual themes, semantic tokens, and color modes
        \\- decompression  Transparent gzip, deflate, and Brotli decoding
        \\- config         TOML configuration files, flags, and runtime reload
        \\- export         Exporting captured sessions to HAR and JSONL formats
        \\- import         Importing HAR sessions and curl commands
        \\- plugins        Native traffic hooks, commands, and trust model
        \\- clipboard      OSC 52 terminal clipboard integration and copy actions
        \\- cookies        Cookie jar capture, matching bounds, and auto-attach
        \\- keys           Keyboard navigation, Vim motions, and global shortcuts
        \\- windows        Native Windows console, IOCP loop, and %APPDATA% paths
        \\- security       Local Root CA authority, certificate forging, and safety
        \\
        \\# Usage
        \\
        \\To view a specific topic, type the help command followed by the topic name:
        \\
        \\    :help <topic>
        \\
        \\Press Escape to close this help screen and return to the active workspace.
        ,
    },
    .{
        .name = "proxy",
        .aliases = &.{ "history", "traffic" },
        .title = "Proxy Workspace",
        .summary = "Capturing and inspecting downstream HTTP and HTTPS traffic",
        .body =
        \\# Proxy Workspace
        \\
        \\The Proxy workspace captures HTTP/1.1 and HTTPS connections passing through
        \\the Charon listener. Traffic is recorded in an append-only in-memory
        \\session store without writing sensitive credentials to disk.
        \\
        \\# Panes
        \\
        \\- Intercept: Requests currently held by the interception gate
        \\- History:   Captured HTTP exchanges, toggled with /history
        \\- Request:   Raw wire representation of the selected request
        \\- Response:  Raw wire or decoded body representation of the response
        \\
        \\# Operations
        \\
        \\- Navigate the active list with j/k or arrow keys
        \\- Toggle queue/history with /history
        \\- History mode: F clones selected completed request to Fuzzer; r to Repeater
        \\- /find [query] opens an occurrence picker; on Repeater it searches
        \\  the active response and highlights the chosen match
        \\- /filter opens a filter-options picker on Proxy (type, select, Enter)
        \\- Switch panes with Tab or Ctrl+W followed by h/j/k/l
        \\- Send request to Repeater for editing and manual replay
        \\- Send request to Fuzzer as a baseline attack template
        \\- Clear all captured sessions from memory
        \\
        \\# HTTP/2 Awareness
        \\
        \\Charon speaks HTTP/1.1 to clients and always selects http/1.1 in the
        \\downstream ALPN offer. Upstream TLS offers ["http/1.1", "h2"] and
        \\records the negotiated ALPN/TLS version (for example TLS 1.3 h2).
        \\History rows show a textual H2 badge when upstream negotiated h2 or a
        \\CONNECT tunnel carried the HTTP/2 prior-knowledge preface; the latter
        \\is tagged h2-prior-knowledge and tunneled transparently.
        \\Exchanges that negotiate h2 are still sent as HTTP/1.1 upstream. If
        \\the server rejects H1, Charon closes the abandoned connection and
        \\retries once over a fresh h1-only TLS connection, caching that choice
        \\per host. Strictly h2-only sites degrade to a clean 502 with an
        \\H2-only badge and error; force a browser to HTTP/1.1 via
        \\chrome://flags (HTTP/2 setting) or use an H1-capable endpoint.
        \\
        \\# Related Commands
        \\
        \\    /history
        \\    /repeater
        \\    /fuzzer
        \\    :clear
        \\    :port <number>
        ,
    },
    .{
        .name = "intercept",
        .aliases = &.{ "gate", "hold" },
        .title = "Request Interception Gate",
        .summary = "Holding, inspecting, editing, forwarding, and dropping requests",
        .body =
        \\# Intercept Gate
        \\
        \\When interception is enabled, matching requests are held in memory before
        \\reaching the upstream server. You can inspect wire bytes, modify headers
        \\or parameters, forward requests individually, or drop them entirely.
        \\
        \\# Queue Management
        \\
        \\- Forward:     Send current held request upstream
        \\- Drop:        Close connection immediately without sending upstream
        \\- Forward All: Flush all held requests in FIFO order
        \\- Edit:        Enter Insert on the selected held request (/edit, e, i)
        \\- Next/Prev:   Navigate through pending held requests in queue
        \\
        \\# Edit Lifecycle (Proxy Queue)
        \\
        \\- Edit:     /edit, e, i -> editor focused in Insert mode; Esc -> Review
        \\- Review:   Request pane read-only; Esc -> List; i, e, /edit -> Edit
        \\- List:     Esc from Review focuses the queue list; Enter/e/i -> Review/Edit
        \\- Resolved: forward/drop/forward-all, timeout, overflow, disconnect,
        \\             /intercept toggle deinitializes the editor
        \\- /edit reset discards edits and restores the original request bytes
        \\- Esc from Review returns to the queue with "Back to the intercept queue"
        \\
        \\# Auto-Forward Timeout
        \\
        \\A configurable timeout ensures held requests are automatically forwarded
        \\if not acted upon, preventing client timeouts during debugging.
        \\
        \\# Related Actions
        \\
        \\    /intercept
        \\    /forward
        \\    /drop
        \\    /forward-all
        \\    /edit
        \\    /edit reset
        ,
    },
    .{
        .name = "repeater",
        .aliases = &.{ "replay", "tabs" },
        .title = "Repeater Workspace",
        .summary = "Manual request crafting, replay instances, and history",
        .body =
        \\# Repeater Workspace
        \\
        \\Repeater enables iterative request manipulation and replaying. Each tab
        \\maintains its own request buffer, response viewer, and execution history.
        \\
        \\# Features
        \\
        \\- Multiple tabs: Isolate independent testing workflows
        \\- Instance strip: with 2+ tabs, six slots under the 3 Repeater tab
        \\  light for existing instances (the selected slot is brighter)
        \\- Response view: syntax highlighting (HTTP, HTML, JSON, XML, form),
        \\  soft-wrapped lines with line numbers, and readable failure errors
        \\- /find [query]: bottom picker over the active response; Enter jumps
        \\  to the match and highlights the matched text in the response
        \\- /replays: bottom picker over this instance's past replays; moving
        \\  the selection previews the request on the left, Enter loads it
        \\  permanently (unsent edits require a CONFIRM popup)
        \\- /render (alias /pretty): format JSON/HTML/XML/form response bodies
        \\- /raw: toggle decoded versus wire response display
        \\- /diff [i j]: dedicated full-width modal comparing decoded responses
        \\  side by side; newest-first indices, no args shows latest two
        \\- Diff controls: j/k move between edit blocks, gg/G jump, y yanks the
        \\  newer response, and /diff or Esc closes the modal; new send = stale
        \\- Decompression: automatic decoding of compressed response bodies
        \\
        \\# Key Actions
        \\
        \\- Ctrl+Enter or /send to dispatch request
        \\- /new to create a clean empty tab
        \\- t1..t6 switches directly to that Repeater instance
        \\- tq closes the active instance after a confirmation popup
        \\  (default binding; remap close_repeater_tab / select_repeater_instance_N)
        \\- /replays browses replay history (Proxy /history stays Proxy-only)
        \\- /raw toggles wire bytes versus decoded body
        \\- /render formats structured bodies; /diff opens the diff modal
        \\
        \\# Related Actions
        \\
        \\    /send
        \\    /new
        \\    /replays
        \\    /find
        \\    /raw
        \\    /render
        \\    /diff
        ,
    },
    .{
        .name = "fuzzer",
        .aliases = &.{ "attack", "fuzz" },
        .title = "Fuzzer Resilience Engine",
        .summary = "Automated parameter injection and service resilience testing",
        .body =
        \\# Fuzzer Engine
        \\
        \\Charon includes an integrated fuzzer for testing web application resilience
        \\against malformed, unexpected, or high-volume parameter injections.
        \\
        \\# Attack Modes
        \\
        \\- Sniper: Replaces marked positions one by one using a single payload set
        \\- Battering Ram: Injects the identical payload into all positions simultaneously
        \\- Pitchfork: One payload set per position, iterated in lockstep
        \\- Cluster Bomb: Cartesian product; large runs ask for confirmation
        \\
        \\# Workflow
        \\
        \\1. Clone request from Proxy or Repeater into Fuzzer Template pane
        \\2. Set insertion markers around parameters using visual selection or §
        \\3. Select attack mode and load wordlist file or generate payloads
        \\4. Configure worker concurrency and optional per-request delay
        \\5. Start attack and inspect streaming results in the Results table
        \\
        \\# Controls
        \\
        \\    /start
        \\    /pause
        \\    /resume
        \\    /cancel
        \\
        \\# Extraction and Chaining
        \\
        \\- /extract <pattern> compiles a bounded one-group regex (max 128 bytes)
        \\- /extract clear removes it; /extract shows the pattern and match count
        \\- Matching runs on workers; the Results table adds an Extract column
        \\- /chain start promotes a completed run's extracts into a new draft
        \\- /chain status shows the source attack, extract count, and position
        \\- Chained sources mix with normal payloads in Pitchfork and Cluster Bomb
        ,
    },
    .{
        .name = "payloads",
        .aliases = &.{ "wordlist", "markers" },
        .title = "Payload Sources and Positions",
        .summary = "Configuring injection markers, wordlists, and generators",
        .body =
        \\# Injection Markers
        \\
        \\Parameters to fuzz are delimited by marker characters (§). You can toggle
        \\markers around selected text or type them directly into the request template.
        \\
        \\# Wordlist Sources
        \\
        \\- Simple Wordlist: Plain text file with one payload per line
        \\- Character Set:   Permutations of alphanumeric or custom symbols
        \\- Number Range:    Sequential integers with step and format padding
        \\
        \\# Memory Efficiency
        \\
        \\Wordlists are indexed into line offsets rather than loaded wholly into RAM.
        \\Large dictionary files with millions of entries operate within a fixed
        \\resident buffer under 256 KiB.
        \\
        \\# Related Commands
        \\
        \\    /position
        \\    /positions clear
        \\    /positions validate
        \\    /payloads <source>
        ,
    },
    .{
        .name = "results",
        .aliases = &.{ "spool", "table" },
        .title = "Fuzzer Results Table",
        .summary = "Managing, inspecting, filtering, and sorting attack responses",
        .body =
        \\# Results Table
        \\
        \\Attack responses stream directly into an append-only disk spool with a memory
        \\cache window. Millions of results can be indexed without exhausting heap.
        \\
        \\# Metrics Tracked
        \\
        \\- Status Code: HTTP status returned by target
        \\- Response Length: Byte count of response headers and body
        \\- Duration: Round-trip response time in milliseconds
        \\- Errors: Transport failures, timeouts, and connection drops
        \\
        \\# Sorting and Filtering
        \\
        \\Use the sort command or column header shortcuts to sort results by status,
        \\duration, or size to identify anomalies and potential vulnerabilities.
        \\
        \\# Related Commands
        \\
        \\    /sort <column> [asc|desc]
        ,
    },
    .{
        .name = "visual",
        .aliases = &.{ "select", "yank" },
        .title = "Visual Selection Mode",
        .summary = "Vim-style text selection and clipboard copying",
        .body =
        \\# Visual Modes
        \\
        \\Charon provides modal text selection across all request and response viewers:
        \\
        \\- Character Visual ('v'): Select text character by character
        \\- Line Visual ('V'):      Select whole lines
        \\
        \\# Navigation in Visual Mode
        \\
        \\All standard Vim motions operate while in visual mode:
        \\
        \\- h/j/k/l: Move cursor left, down, up, right
        \\- w/b:     Jump word forward, backward
        \\- 0/$:     Jump to start, end of line
        \\- g/G:     Jump to top, bottom of document
        \\
        \\# Copying Text
        \\
        \\Press 'y' to copy the active selection to system clipboard via OSC 52.
        \\
        \\# Related Actions
        \\
        \\    /yank
        ,
    },
    .{
        .name = "commands",
        .aliases = &.{ "dock", "actions" },
        .title = "Command Dock and Actions",
        .summary = "Using ex-commands with ':' and contextual actions with '/'",
        .body =
        \\# Command Dock
        \\
        \\The command dock at the bottom of the screen offers two operational modes:
        \\
        \\# Action Mode ('/')
        \\
        \\Press '/' to open the action dock. Actions execute contextual operations
        \\relevant to the active workspace (e.g., /forward, /send, /start).
        \\Type to filter suggestions, use Tab or Up/Down to choose, Enter to run.
        \\
        \\# Command Mode (':')
        \\
        \\Press ':' to open the ex-command dock. Commands configure settings, export
        \\files, filter traffic, and manage application state (e.g., :help, :quit).
        \\
        \\# Plugin Commands
        \\
        \\Plugins register namespaced commands such as :logger:stats. They appear
        \\in dock suggestions with a PLUGIN scope label and never shadow built-ins.
        \\
        \\# Command History
        \\
        \\Use Up and Down arrow keys in the dock to navigate through command history.
        \\Press Escape to cancel the dock without executing.
        ,
    },
    .{
        .name = "filter",
        .aliases = &.{ "query", "history-filter" },
        .title = "History Predicate Filtering",
        .summary = "Non-destructive view-only filtering of captured exchanges",
        .body =
        \\# History Filter
        \\
        \\The filter predicate narrows the visible exchanges in the Proxy history table
        \\without deleting records or altering session store data.
        \\
        \\# Fields and Operators
        \\
        \\- host:         host=*.api.com, host!=static.test, host~^api[0-9]+
        \\- method:       method=GET, method!=POST
        \\- status:       status=200, status=400..499, status!=500
        \\- content_type: content_type=json, content_type=html, content_type=form
        \\- path:         path=/v1/login, path~^/admin/.*
        \\- error_state:  error_state=true, error_state=false
        \\
        \\# Interactive Filter Picker (Proxy)
        \\
        \\On the Proxy tab, /filter opens an fzf-style bottom menu listing observed
        \\values (status, method, host) plus field templates. Type to narrow; Up/Down
        \\select; Enter on a value fills the query; a valid query shows "Apply filter"
        \\and matching requests; selecting a request opens it in the Proxy panes.
        \\Esc cancels. /find offers the same bottom picker for matched occurrences.
        \\
        \\# Commands
        \\
        \\    :filter <expression>
        \\    :filter clear
        \\    /filter [clear|<expression>]
        ,
    },
    .{
        .name = "scope",
        .aliases = &.{ "target", "include", "exclude" },
        .title = "Target Capture Scope",
        .summary = "Pre-capture include/exclude rules and CONNECT tunneling",
        .body =
        \\# Capture Scope
        \\
        \\Scope rules determine whether incoming traffic is captured into SessionStore
        \\or forwarded transparently before identity allocation.
        \\
        \\# Precedence
        \\
        \\- Exclude rules always win over include rules
        \\- When include rules exist, only matching hosts are captured
        \\- When include rules are empty, all hosts are captured unless excluded
        \\
        \\# Out-of-Scope Forwarding
        \\
        \\- Plain HTTP: Forwarded upstream without allocating an ExchangeId or Event
        \\- HTTPS CONNECT: Returns 200 and transitions into byte-transparent TCP tunnel
        \\  without certificate forging, TLS termination, or byte inspection
        \\
        \\# Commands
        \\
        \\    :scope add [include|exclude] <pattern>
        \\    :scope remove [include|exclude] <pattern>
        \\    :scope clear <include|exclude|all>
        \\    :scope list
        ,
    },
    .{
        .name = "themes",
        .aliases = &.{ "colors", "style" },
        .title = "Themes and Color Modes",
        .summary = "Semantic color tokens, TrueColor, and 16-color ANSI support",
        .body =
        \\# Color System
        \\
        \\Charon uses semantic design tokens mapped to 24-bit TrueColor RGB palettes
        \\with automatic detection and high-contrast 16-color ANSI fallbacks.
        \\
        \\# Built-In Themes
        \\
        \\- default: High-contrast dark theme optimized for terminals
        \\- light:   Crisp light background for bright environments
        \\- dracula: Classic purple and pink syntax styling
        \\- nord:    Cool arctic blue palette
        \\- solarized: Low-contrast designer palette
        \\
        \\# Commands
        \\
        \\    :theme <name>
        \\    :set ui.theme <name>
        \\    :set ui.color_mode <auto|truecolor|ansi16>
        ,
    },
    .{
        .name = "decompression",
        .aliases = &.{ "brotli", "gzip", "deflate" },
        .title = "Response Decompression",
        .summary = "Transparent on-demand decoding of gzip, deflate, and Brotli",
        .body =
        \\# Response Decompression
        \\
        \\Responses encoded with gzip, deflate, or Brotli are captured verbatim on
        \\the wire, preserving exact byte integrity for security analysis.
        \\
        \\# Viewing Modes
        \\
        \\- Decoded View: Body is decompressed on demand and rendered in viewer
        \\- Wire View:    Displays raw compressed payload bytes as transmitted
        \\
        \\# Toggle Action
        \\
        \\Use the /raw action in Proxy or Repeater response pane to toggle between
        \\decompressed content and raw wire bytes.
        \\
        \\# Commands
        \\
        \\    /raw
        ,
    },
    .{
        .name = "config",
        .aliases = &.{ "options", "toml", "reload" },
        .title = "Configuration and Live Reload",
        .summary = "TOML configuration file, CLI overrides, and SIGHUP reload",
        .body =
        \\# Configuration File
        \\
        \\Charon loads settings from ~/.config/charon/config.toml or the file
        \\specified by the --config command-line option.
        \\
        \\# Key Sections
        \\
        \\- [proxy]:     Listening host, port, and maximum concurrent connections
        \\- [tls]:       Root CA certificate and key paths, upstream TLS validation
        \\- [intercept]: Default enabled state, queue capacity, auto-forward timeout
        \\- [scope]:     Default include and exclude host pattern lists
        \\- [plugins]:   Plugin enabled flag, paths, and hook_timeout_ms
        \\- [ui]:        Theme name, color mode, and layout preferences
        \\
        \\# Live Reload
        \\
        \\Send SIGHUP to the Charon process to trigger a transactional reload:
        \\
        \\    kill -HUP <pid>
        \\
        \\Invalid configuration changes are rejected without dropping connections.
        ,
    },
    .{
        .name = "export",
        .aliases = &.{ "har", "jsonl", "save" },
        .title = "Session Exporting",
        .summary = "Exporting captured HTTP exchanges to HAR and JSONL formats",
        .body =
        \\# Session Export
        \\
        \\Captured sessions can be exported to standard formats for analysis, sharing,
        \\or offline automated testing.
        \\
        \\# Formats Supported
        \\
        \\- HAR (HTTP Archive v1.2): Standard format compatible with browsers
        \\- JSONL: Line-delimited JSON objects for streaming pipelines and jq
        \\
        \\# Atomic Writes
        \\
        \\Export files are written to temporary files and atomically renamed upon
        \\successful completion, preventing corrupted partial files.
        \\
        \\# Commands
        \\
        \\    :export har <filename>
        \\    :export jsonl <filename>
        \\    :write <filename>
        ,
    },
    .{
        .name = "import",
        .aliases = &.{ "har", "curl" },
        .title = "Session Import",
        .summary = "Importing HAR 1.2 sessions and curl commands into Charon",
        .body =
        \\# Session Import
        \\
        \\Charon imports outside sessions into Proxy history (HAR) or a new
        \\Repeater tab (curl), closing the capture/export/import round-trip.
        \\
        \\# HAR Import
        \\
        \\    :import har 'session.har'
        \\
        \\- Validates HAR 1.2 (HAR 1.1 is imported with a warning)
        \\- Each entry becomes an exchange marked with imported origin
        \\- Entries are ordered by their HAR startedDateTime timestamps
        \\- Malformed entries are skipped with per-entry diagnostics
        \\- Oversized bodies are truncated by the configured history limits
        \\- Malformed JSON aborts before any history changes
        \\- Exceeding the history cap asks for confirmation first
        \\- Refused while a Proxy filter rebuild is in progress
        \\
        \\# curl Import
        \\
        \\    :import curl 'curl -X POST https://api.example.com/login -d "u=a"'
        \\
        \\- Quote the entire curl command as one argument
        \\- Supports -X/--request, -H/--header, -d/--data/--data-raw/--data-binary,
        \\  -b/--cookie, -u/--user, --compressed (noted, ignored), -k/--insecure,
        \\  and -L/--location
        \\- Unknown flags fail with a diagnostic naming the flag and no tab
        \\- -d defaults Content-Type to application/x-www-form-urlencoded; -H wins
        \\- The new tab keeps the URL scheme/port for HTTPS replay
        ,
    },
    .{
        .name = "plugins",
        .aliases = &.{ "plugin", "extensions" },
        .title = "Native Plugin API",
        .summary = "Traffic hooks, namespaced commands, help topics, and trust model",
        .body =
        \\# Plugin API
        \\
        \\Charon loads opt-in native shared libraries (.so/.dylib) through a stable
        \\C ABI. Plugins can observe and rewrite traffic, register commands, and add
        \\help topics. UI takeover and plugin-created threads are out of scope.
        \\
        \\# Hooks
        \\
        \\- on_request / on_response return Pass, Modify, or Drop
        \\- Modify replaces traffic through validated copy-then-replace writers
        \\- Invalid modifications are rejected; the original traffic continues
        \\- Drop returns 502 for requests and closes the client for responses
        \\- Hooks run on the connection owner thread with a deadline (default 25 ms)
        \\- Three deadline strikes disable a slow plugin; traffic keeps flowing
        \\
        \\# Commands and Help
        \\
        \\- Plugin commands are namespaced as :<plugin>:<name>
        \\- Dock suggestions show plugin commands with a PLUGIN scope label
        \\- :help <slug> displays help topics registered by plugins
        \\
        \\# Configuration
        \\
        \\    [plugins]
        \\    enabled = false
        \\    paths = []
        \\    hook_timeout_ms = 25
        \\
        \\Discovery also scans <config>/plugins/*.so in sorted path order.
        \\Configuration reload is transactional and picks up new plugins.
        \\
        \\# Trust Model
        \\
        \\Plugins run in-process with full access to Charon memory, including all
        \\intercepted plaintext traffic. Only install plugins you have audited.
        ,
    },
    .{
        .name = "clipboard",
        .aliases = &.{ "osc52", "copy" },
        .title = "Clipboard Integration",
        .summary = "OSC 52 terminal clipboard copy integration",
        .body =
        \\# Clipboard Architecture
        \\
        \\Charon copies text directly to your system clipboard using the standard
        \\ANSI OSC 52 escape sequence supported by modern terminal emulators.
        \\
        \\# Features
        \\
        \\- Works over SSH and inside tmux without external clipboard utilities
        \\- Large copy payloads are chunked safely through bounded write buffers
        \\- Visual mode 'y' copies active selection
        \\- /yank action in command dock copies focused pane content
        \\
        \\# Fallback
        \\
        \\If the terminal does not support OSC 52, yanked text remains stored in
        \\the internal Charon register for in-app navigation and search.
        ,
    },
    .{
        .name = "cookies",
        .aliases = &.{ "cookie", "jar" },
        .title = "Cookie Jar",
        .summary = "Bounded cookie capture, matching, and Repeater/Fuzzer auto-attach",
        .body =
        \\# Cookie Jar
        \\
        \\Charon maintains a bounded, mutex-guarded cookie jar populated from in-scope
        \\Set-Cookie response headers captured by the Proxy. Repeater and Fuzzer requests
        \\automatically carry applicable cookies. The Proxy never rewrites client cookies.
        \\
        \\# Matching and Bounds
        \\
        \\- Host-only cookies match the exact host; Domain attributes use dot-domain
        \\  matching (example.com also matches sub.example.com)
        \\- Path prefix matching applies, longest path first in the Cookie header
        \\- Secure cookies are sent only over TLS; expiry follows Max-Age then Expires
        \\- Limits: 1024 cookies, 4 KiB per value; overflow evicts least-recently-used
        \\- Out-of-scope Set-Cookie headers are ignored with a telemetry counter
        \\
        \\# Commands
        \\
        \\- /cookies toggles auto-attach for the current Repeater tab or Fuzzer draft
        \\- /cookies list shows host-scoped names (values redacted as ***)
        \\- /cookies clear asks for confirmation before clearing the jar
        \\- :cookies accepts the same subcommands from the command dock
        \\
        \\# Configuration
        \\
        \\    [cookies]
        \\    enabled = true
        \\    max_cookies = 1024
        \\    max_value_bytes = 4096
        \\
        \\A manual Cookie header always wins; jar cookies only fill missing names.
        ,
    },
    .{
        .name = "keys",
        .aliases = &.{ "keybindings", "shortcuts", "vim" },
        .title = "Keyboard Navigation and Shortcuts",
        .summary = "Vim motions, pane cycling, workspace switching, and hotkeys",
        .body =
        \\# Workspaces
        \\
        \\- 1..5:        Switch to Dashboard, Proxy, Repeater, Fuzzer, Settings
        \\- Ctrl+6:      Toggle between current and previous workspace
        \\
        \\# Navigation
        \\
        \\- j/k:         Move down / up in tables and lists
        \\- h/l:         Move left / right or scroll horizontally
        \\- g/G:         Jump to first / last line
        \\- Ctrl+D / U:  Scroll half page down / up
        \\- Tab:         Cycle forward through panes in active workspace
        \\- Shift+Tab:   Cycle backward through panes in active workspace
        \\- Ctrl+W + dir:Move focus in specified direction (h/j/k/l)
        \\
        \\# Search
        \\
        \\- /find [q]:   Proxy traffic picker; on Repeater searches the response
        \\- n / N:       Jump to next / previous search match (legacy search)
        \\
        \\# Remapping
        \\
        \\- [[keybindings]] in config.toml maps context/key/action strings
        \\- Contexts: editor, history, results, settings, dock, global
        \\- Precedence: user binding > context default > global default
        \\- action "unbound" frees a key; bad chords fail with file:line
        \\- Settings > Keybindings lists active bindings and origins
        \\
        \\# Action IDs
        \\
        \\- move_up, move_down, jump_top, jump_bottom, page_up, page_down, scroll_half_up,
        \\  scroll_half_down, scroll_page_up, scroll_page_down, cycle_focus, cycle_focus_previous,
        \\  focus_left, focus_right, focus_up, focus_down, next_workspace, previous_workspace,
        \\  select_workspace_1, select_workspace_2, select_workspace_3, select_workspace_4,
        \\  select_workspace_5, select_workspace_6, close_context, quit, open_action_dock,
        \\  open_command_dock, search_next, search_prev, move_left, move_right, move_word_forward,
        \\  move_word_backward, move_word_end, move_line_start, move_first_non_whitespace, move_line_end,
        \\  delete_char, enter_insert, append_insert, insert_line_start, append_line_end,
        \\  open_line_below, open_line_above, enter_visual_char, enter_visual_line, toggle_intercept,
        \\  forward_held, drop_held, forward_all, edit_held, clone_fuzzer, next_held,
        \\  previous_held, open_repeater, repeater_send, new_repeater_tab, close_repeater_tab,
        \\  toggle_history, next_repeater_instance,
        \\  previous_repeater_instance, select_repeater_instance_1,
        \\  select_repeater_instance_2, select_repeater_instance_3,
        \\  select_repeater_instance_4, select_repeater_instance_5,
        \\  select_repeater_instance_6, yank, cycle_sort
        ,
    },
    .{
        .name = "windows",
        .aliases = &.{ "win32", "console" },
        .title = "Native Windows Support",
        .summary = "Windows Terminal console, IOCP event loop, and %APPDATA% paths",
        .body =
        \\# Windows Native Support
        \\
        \\Charon runs natively on Windows 10+ with an IOCP readiness backend,
        \\SetConsoleCtrlHandler shutdown handling, and a Windows console terminal
        \\backend (ENABLE_VIRTUAL_TERMINAL_PROCESSING + ReadConsoleInputW).
        \\
        \\# Quick Start
        \\
        \\1. Install Windows Terminal (recommended) or use a VT-capable console.
        \\2. Build: zig build (or zig build -Dtarget=x86_64-windows-gnu on Linux).
        \\3. Run charon.exe --port 8080 and configure your client proxy.
        \\
        \\Legacy consoles without virtual terminal support are refused with a
        \\readable message suggesting Windows Terminal; Charon never emits raw
        \\escape garbage into a non-VT console.
        \\
        \\# Console and Keys
        \\
        \\Raw input uses ReadConsoleInputW with ENABLE_WINDOW_INPUT for resize
        \\events. Ctrl+Enter arrives natively as VK_RETURN with LEFT_CTRL_PRESSED
        \\and maps to the same ctrl+enter send gesture as POSIX CSI-u parsers.
        \\
        \\# Paths
        \\
        \\- Config: %APPDATA%\\charon\\config.toml
        \\- Root CA: %APPDATA%\\charon\\ca\\ (cert.pem, charon.key)
        \\
        \\# Shutdown
        \\
        \\SetConsoleCtrlHandler handles CTRL_C_EVENT, CTRL_BREAK_EVENT, and
        \\CTRL_CLOSE_EVENT through the same atomic reason and wake contract as
        \\POSIX SIGINT/SIGTERM; teardown order is unchanged.
        ,
    },
    .{
        .name = "security",
        .aliases = &.{ "tls", "ca", "certs" },
        .title = "Security Architecture",
        .summary = "Local Root CA authority, leaf certificate forging, and safety",
        .body =
        \\# Security Model
        \\
        \\Charon generates a unique, local Root Certificate Authority (CA) upon first
        \\run, stored with 0600 file permissions in ~/.local/share/charon/.
        \\
        \\# Certificate Forging
        \\
        \\- Leaf certificates are dynamically forged with exact Subject Alternative
        \\  Names (SANs) extracted from client TLS ClientHello SNI
        \\- Certificates are cached in memory for rapid repeated connections
        \\- CA private keys never leave local host memory or storage
        \\
        \\# Out-of-Scope Isolation
        \\
        \\Out-of-scope HTTPS CONNECT requests bypass TLS termination entirely,
        \\guaranteeing that untargeted connections (e.g. banking, personal traffic)
        \\are never decrypted or inspected.
        \\
        \\# Plugins
        \\
        \\Plugins run in-process with full access to Charon memory and all
        \\plaintext proxy traffic. Only install plugins you have audited.
        \\
        \\# Commands
        \\
        \\    :ca install
        \\    :ca regen
        ,
    },
};

pub const TOPIC_ACTIONS = [_]TopicActions{
    .{
        .topic_name = "index",
        .actions = &.{ .help, .docs_open, .app_quit, .import_har, .import_curl },
    },
    .{
        .topic_name = "proxy",
        .actions = &.{ .proxy_open_repeater, .proxy_history, .fuzzer_open_from_proxy, .sessions_clear, .proxy_port },
    },
    .{
        .topic_name = "intercept",
        .actions = &.{ .intercept_toggle, .intercept_forward, .intercept_drop, .intercept_forward_all, .intercept_edit, .intercept_previous, .intercept_next },
    },
    .{
        .topic_name = "repeater",
        .actions = &.{ .repeater_send, .repeater_new, .repeater_history, .toggle_raw, .repeater_pretty, .repeater_diff, .repeater_redirects, .import_har, .import_curl },
    },
    .{
        .topic_name = "fuzzer",
        .actions = &.{ .fuzzer_start, .fuzzer_pause, .fuzzer_resume, .fuzzer_cancel, .fuzzer_extract, .fuzzer_chain_start, .fuzzer_chain_status },
    },
    .{
        .topic_name = "payloads",
        .actions = &.{ .fuzzer_mark_position, .fuzzer_clear_positions, .fuzzer_validate_positions, .fuzzer_load_wordlist },
    },
    .{
        .topic_name = "results",
        .actions = &.{.fuzzer_sort},
    },
    .{
        .topic_name = "visual",
        .actions = &.{.yank},
    },
    .{
        .topic_name = "commands",
        .actions = &.{ .help, .app_quit },
    },
    .{
        .topic_name = "filter",
        .actions = &.{ .proxy_filter, .global_filter },
    },
    .{
        .topic_name = "scope",
        .actions = &.{ .proxy_scope, .scope_add, .scope_remove, .scope_clear, .scope_list },
    },
    .{
        .topic_name = "themes",
        .actions = &.{.theme_select},
    },
    .{
        .topic_name = "decompression",
        .actions = &.{.toggle_raw},
    },
    .{
        .topic_name = "config",
        .actions = &.{.config_set},
    },
    .{
        .topic_name = "export",
        .actions = &.{ .export_write, .export_har, .export_jsonl },
    },
    .{
        .topic_name = "import",
        .actions = &.{ .import_har, .import_curl },
    },
    .{
        .topic_name = "plugins",
        .actions = &.{},
    },
    .{
        .topic_name = "clipboard",
        .actions = &.{.yank},
    },
    .{
        .topic_name = "cookies",
        .actions = &.{.cookies},
    },
    .{
        .topic_name = "keys",
        .actions = &.{.proxy_find},
    },
    .{
        .topic_name = "windows",
        .actions = &.{},
    },
    .{
        .topic_name = "security",
        .actions = &.{ .ca_install, .ca_regen },
    },
};
