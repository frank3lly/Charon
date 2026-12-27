---
name: charon-tui-design
description: >-
  Visual specifications, semantic color tokens, layout hierarchy, and keyboard interaction
  model for the Charon native Zig TUI based on the official design mock proposal. Use this
  skill when implementing, styling, refactoring, or extending Charon's TUI components,
  views (Dashboard, Proxy, Repeater, Fuzzer, Settings), Vim keybindings, command dock, or telemetry bar.
---

# Charon TUI Design System & Specification

> **Stage 500 amendments (authoritative for new work):**
>
> 1. The contextual **action bar is optional and off by default**
>    (`ui.action_bar = false`). The five-region model remains in the code; the row is
>    hidden unless enabled. Do not reintroduce an always-visible action bar.
> 2. Focus is shown by a **pane/rectangle highlight** (border + header background),
>    not a literal `FOCUS` label. `ui.focus_style = "border"` is the default;
>    `"label"`/`"both"` are opt-in.
> 3. `:docs` opens an additional **Docs** tab (`6`) on demand. It is not a sixth
>    permanent workspace.
> 4. `Ctrl+Enter` is preferred but not universal. Enable the kitty/xterm enhanced
>    keyboard protocols and provide `Ctrl-S`/`Alt+Enter` fallbacks; never claim it
>    works on every terminal.
>
> When this skill conflicts with the corrective stage documents, the corrective
> spec wins. Update this skill in the same PR that changes the contract.

This skill serves as the reference and implementation guide for Charon's native terminal user interface (TUI).
It is derived directly from the official HTML/CSS behavioral and visual mockup in [references/charon-tui-proposal.html](./references/charon-tui-proposal.html).

---

## 1. Top-Level Layout Architecture (5-Row Grid)

The interface is structured as a strict, fixed terminal cell grid (no floating browser cards, rounded corners, or drop shadows).

```text
┌──────────────────────────────────────────────────────────────────────────────┐
│ ROW 1: MODULE BAR (Brand, Tabs 1-5, Listener Status :8080)                   │
├──────────────────────────────────────────────────────────────────────────────┤
│ ROW 2: ACTION BAR (Contextual workspace label + action buttons / shortcuts)   │
├──────────────────────────────────────────────────────────────────────────────┤
│ ROW 3: WORKSPACE VIEW (Active tab: Dashboard, Proxy, Repeater, Fuzzer, etc.) │
│                                                                              │
│                                                                              │
│                                                                              │
├──────────────────────────────────────────────────────────────────────────────┤
│ ROW 4: TELEMETRY BAR (NORMAL/WAIT, Workspace, Status, Size, Time, TLS, Pane) │
├──────────────────────────────────────────────────────────────────────────────┤
│ ROW 5: UNIFIED COMMAND DOCK (› prompt, / contextual & : global commands)     │
└──────────────────────────────────────────────────────────────────────────────┘
```

### Row 1: Module Bar
* **Brand**: `CHARON` in bold accent (`#f0c66d`), right border separator.
* **Tabs (1 to 5)**: Consecutive block tabs with number shortcut prefix (e.g., `<span class="key">1</span> Dashboard`).
  * `1` Dashboard
  * `2` Proxy
  * `3` Repeater (with active tab indicator / underline)
  * `4` Fuzzer
  * `5` Settings
* **Listener State** (far right): Status dot (`#69c38f` when active), `LISTENING`, and bound port (e.g., `:8080`).

### Row 2: Contextual Action Bar
* Displays dynamic actions depending on the currently active workspace.
* Left label: Workspace name in accent bold (e.g., `REPEATER 1`, `PROXY`).
* Actions: Text label + command key badge (e.g., `Send [/send]`, `Intercept: off [/intercept]`, `Start [/start]`).

### Row 3: Workspace View (1fr)
* Occupies all remaining vertical terminal rows.
* Views are swapped based on the active tab.

### Row 4: Runtime Telemetry Bar
* Persistent status line (never used for typing commands).
* Contains:
  1. **Mode Pill**: `NORMAL` (accent gold), `WAIT` (blue info), `COMMAND` (dark), `ACTION` (dark).
  2. **Workspace**: e.g., `Repeater 1`, `Proxy`.
  3. **HTTP Status**: e.g., `401`, `200` (colored by status class).
  4. **Size**: Formatted payload size (e.g., `347 B`, `4.8 KB`).
  5. **Time**: Latency measurement (e.g., `83 ms`).
  6. **TLS**: Protocol version (e.g., `1.3`).
  7. **Spacer**: Pushes pane info to the right.
  8. **Active Pane & Navigation Hint**: e.g., `Pane Request`, `Ctrl-w h/l`.

### Row 5: Unified Command Dock
* Command row with prompt symbol:
  * `›` in default / idle state.
  * `:` for global Ex commands.
  * `/` for contextual workspace actions.
* Autocomplete suggestions box: Expands **upward** above the dock when typing `/` or `:`. Shows command name, description, and scope.
* Right hint: `/ contextual · : global · Esc cancel`.

---

## 2. Workspace View Specifications

### A. Dashboard (`1`)
* **Metric Cards Grid** (4 columns):
  * `Session requests`: Total request count.
  * `In scope`: Requests matching target scope rules.
  * `Intercepted`: Requests caught in intercept queue.
  * `Data transferred`: Aggregated network bandwidth.
* **Activity Table**:
  * Columns: `Host`, `Requests`, `2xx`, `4xx`, `5xx`, `Avg`.

### B. Proxy (`2`)
* Two-column split layout (36% / 64%):
  * **Left Pane (Intercept Queue by default; Stage 700 amendment):** shows only requests held by the interception gate (`1 INTERCEPT`, columns `#`, `Method`, `Host`, `State` with `HELD`/countdown). Captured traffic is behind `/history` (`1 HISTORY`, `#`, `Method`, `Host`, `Status`). Empty states split between interception off and on/waiting; selection row uses `#243c50`.
  * **Right Stack (Detail Inspector)**: Vertically split (1fr / 1fr):
    * Top: **Request Pane** (Method, URL, Headers, Body; held requests show the selection-bound editor with `Editable · Raw/Modified`, Review is read-only, `/edit reset` restores original bytes).
    * Bottom: **Response Pane** (Status line, Headers, Body; held requests show `Held — no response yet.`).

### C. Repeater (`3`)
* Two-column split layout (50% / 50%):
  * **Left Pane (Request)**:
    * Header: `1 Request`, `Editable · Raw`, `1/3 history`, `FOCUS` indicator.
    * Body: Editable raw HTTP buffer with line numbers (`1`, `2`, ...), syntax highlighting for headers, methods, and JSON bodies.
  * **Right Pane (Response)**:
    * Header: `2 Response`, `Pretty · JSON`, elapsed time (e.g., `83 ms`), `FOCUS` indicator.
    * Body: Formatted response buffer with status code highlighting and line numbers.

### D. Fuzzer (`4`)
* Quadrant layout:
  * Top-Left: **Request Template** with payload injection markers (e.g. `§password§`).
  * Top-Right: **Payload Configuration** (Attack type: Sniper/Battering ram, Source wordlist, Concurrency, Delay).
  * Bottom (full width): **Results Table** (`#`, `Payload`, `Status`, `Length`, `Time`).

### E. Settings (`5`)
* Two-column layout:
  * Left Nav: Sections (`Appearance`, `Proxy listener`, `TLS & certificates`, `Scope`, `Keybindings`, `Storage`).
  * Right Grid: Key-value options mirroring `~/.config/charon/config.toml` (Theme, Color capability, Line numbers, Compact mode).

---

## 3. Semantic Color Tokens

Colors should be configured semantically under `[ui.colors]` in `config.toml`. Never hardcode raw hex values in components:

| Token Name | Hex Value | Purpose | ANSI / Palette Mapping |
|---|---|---|---|
| `--bg` | `#0b0d10` | App root background | Terminal Default / Black |
| `--surface` | `#11151a` | Main workspace pane background | Dark grey |
| `--surface-raised` | `#171c22` | Headers, tabs, metric cards | Surface 1 |
| `--surface-active` | `#202833` | Active tab, selected list row, telemetry | Surface 2 |
| `--border` | `#343d48` | Standard cell & pane divider lines | Subdued border |
| `--border-strong`| `#5d6a79` | Outer terminal frame & primary dividers | Prominent border |
| `--text` | `#d8dee7` | Primary body text | Light grey |
| `--text-strong` | `#f3f6fa` | Headers, active titles, values | Bright white |
| `--muted` | `#7f8a99` | Labels, line numbers, shortcuts, hints | Dim grey |
| `--accent` | `#d7a84b` | Active indicators, prompt symbol, NORMAL mode | Gold / Ochre |
| `--accent-strong`| `#f0c66d` | Charon logo, active focus borders, highlights | Bright Amber |
| `--selection` | `#243c50` | Focused row / table selection highlight | Deep blue-grey |
| `--success` | `#69c38f` | HTTP 2xx, listener active dot, OK toast | Green |
| `--warning` | `#e3aa59` | HTTP 4xx, redirects, warnings | Yellow / Orange |
| `--danger` | `#ef746f` | HTTP 5xx, errors, drop action | Red |
| `--info` | `#73a9df` | HTTP 3xx, WAIT mode, info notices | Cyan / Sky Blue |
| `--method-get` | `#78b6e5` | GET method badge / text | Blue |
| `--method-post`| `#75c596` | POST method badge / text | Green |
| `--syntax-key` | `#9bb9dd` | JSON keys & HTTP header names | Light Blue |
| `--syntax-string`| `#a9cf9b`| JSON string values | Light Green |
| `--syntax-number`| `#e0b879`| JSON numbers, byte sizes | Light Amber |

---

## 4. Keyboard Navigation & Interaction Contract

Charon uses a Vim-inspired modal finite state machine (FSM).

### Global Shortcuts (Active in NORMAL Mode)
* `1` - `5`: Direct workspace switch (`1`: Dashboard, `2`: Proxy, `3`: Repeater, `4`: Fuzzer, `5`: Settings).
* `Ctrl-w h` / `Ctrl-w l` (or `Tab`): Cycle focused pane within the current workspace.
* `j` / `k` (or `↓` / `↑`): Move cursor down / up in tables or editors.
* `g` / `G`: Jump to top / bottom of lists.
* `:`: Focus command dock with `:` prefix (Global Ex Commands).
* `/`: Focus command dock with `/` prefix (Workspace Contextual Actions).
* `Esc`: Return to NORMAL mode, clear/dismiss command dock suggestions, blur inputs.

### Repeater Actions
* `Ctrl+Enter`: Trigger `/send` (execute current HTTP request).
* `/send`: Execute request.
* `/new`: Open new Repeater tab.
* `/history`: Open request history for current tab.
* `/pretty`: Toggle formatted / raw response rendering.

### Proxy Actions
* `/intercept`: Toggle active intercept mode on / off.
* `/forward`: Forward held intercepted request; `/forward-all` flushes the FIFO queue.
* `/drop`: Drop held intercepted request.
* `/edit [reset]`: Enter Insert on the selected held request, or restore its original bytes; Esc ladder is Edit → Review → List.
* `/history`: Toggle the left pane between the intercept queue and captured traffic history (history `f` clones to Fuzzer, `r` clones to Repeater).
* `/repeater`: Send selected request to Repeater tab.

### Global Commands (`:`)
* `:q` / `:quit`: Exit Charon (restore raw terminal state).
* `:w` / `:write`: Save active buffer / export session.
* `:theme <name>`: Switch active colorscheme.
* `:port <number>`: Rebind proxy listener port.
* `:scope <pattern>`: Add or modify host scope.
* `:clear`: Clear session history.
* `:help`: Display in-terminal manual and shortcut guide.

---

## 5. Compact Terminal Contract (~80x24)

When rendered on smaller terminals (e.g., standard 80 columns by 24 lines):
1. **Repeater**: Do **not** compress the two columns side-by-side (which makes HTTP lines illegible). Instead, show **only one pane at a time** (Request OR Response) at 100% width. The user toggles between them using `Ctrl-w h/l` or `Tab`.
2. **Proxy**: Show one pane at a time — intercept queue/history list (toggle with `/history`), Request (read-only or editor), or Response — using compact empty states and headers.
3. **Module Bar**: Hide the `CHARON` brand text to reserve columns for tabs.
4. **Command Dock**: Hide the right-side hint (`/ contextual · : global · Esc cancel`).

---

## 6. Implementation Principles for Zig

1. **State / Render Decoupling**: Keep UI state in `App` and render purely as a function of state (`render(app, &stdout)`).
2. **Non-blocking I/O**: Network proxying, DNS resolution, and TLS handshakes must never run synchronously on the UI input loop thread.
3. **True Color with Fallback**: Detect terminal capabilities via `$COLORTERM` / `$TERM` and gracefully downsample colors to 256 or 16 ANSI colors if true color is unavailable.
4. **ANSI Buffer Streaming**: Render into a fixed buffer stream (or arena-allocated slice) and issue a single `write()` per frame to eliminate terminal flicker.
