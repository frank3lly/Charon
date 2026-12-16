# Sub-Spec 106: Application Shell & Proxy Workspace

**Spec ID:** `106_proxy_tab_tui`  
**Parent Phase:** [100_mitm_core_tui](100_mitm_core_tui.md)  
**Deliverable ID:** `100-07, 100-08, 100-09, 100-10`  
**Target Zig Version:** `0.14.0`  
**Design Reference:** [Charon TUI proposal](../../desing-reference/charon-tui-proposal.html)  
> **Stage 500 amendment:** the contextual action bar is optional and off by default,
> focus uses a pane/rectangle highlight instead of a literal `FOCUS` label, and the
> Docs tab is added on demand. See
> [500 §8](../500_correction/500_correction.md#8-amendments-to-existing-documents).  
**Target Files:**
- `src/tui/layout.zig`
- `src/tui/pane.zig`
- `src/tui/vim.zig`
- `src/tui/tab_bar.zig` (module bar)
- `src/tui/action_bar.zig`
- `src/tui/status_bar.zig` (telemetry bar)
- `src/tui/command_dock.zig`
- `src/tui/theme.zig`
- `src/tui/app.zig` (modified)
- `src/tui/view.zig` (modified)

---

## 1. Overview & Goal

This deliverable establishes Charon's persistent application shell and implements the
Proxy workspace inside it. The shell combines Burp-style consecutive module tabs
with keyboard-first Vim navigation and an agent-style command dock.

The interface uses five stable terminal regions:

```text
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

The five rows are structural, not decorative:

1. **Module bar:** brand, numbered workspaces and listener state.
2. **Contextual action bar:** actions for the active workspace.
3. **Workspace:** all remaining rows; Proxy uses History plus Request/Response.
4. **Telemetry bar:** persistent runtime and focus information.
5. **Unified command dock:** idle prompt, contextual slash actions and global Ex
   commands; suggestions expand upward.

The renderer must remain terminal-native: integer cell geometry, square box-drawing
borders, no simulated browser cards, and no color-only state.

---

## 2. Scope

### 2.1 Included

- Five-row application shell.
- Module bar entries for Dashboard, Proxy, Repeater, Fuzzer and Settings.
- Proxy 36/64 split with History on the left and Request/Response stacked on the
  right.
- Pane focus ring and scrolling state.
- Normal, Action and Command input routing needed by the shell.
- Telemetry bar and idle command dock.
- Contextual action metadata and autocomplete presentation.
- Semantic theme roles with true-color, 256-color and 16-color mappings.
- Full and compact terminal layouts.
- Vim motions, multi-key chords and direct workspace switching.

Dashboard, Repeater, Fuzzer and Settings content may render informative placeholders
until their own deliverables, but their module tabs and shell-level navigation are
real.

### 2.2 Excluded

- Search matching behavior, defined in [Sub-Spec 107](107_search.md).
- Intercept queue operations and request editing, defined in Stage 200.
- Repeater, Fuzzer and Settings workspace internals.
- TOML parser implementation. This spec defines semantic theme fields consumed later
  by `~/.config/charon/config.toml`.

---

## 3. Technical Constraints

1. **Integer cell layout:** all `Rect` coordinates and dimensions use `u16`.
   Ratios are evaluated as integer numerator/denominator pairs.
2. **Render bounds:** every component is clipped to its assigned `Rect`. A renderer
   may not write outside the frame buffer even when terminal dimensions change
   between layout and flush.
3. **Minimum supported terminal:** 80x24. Below this size, render a centered,
   actionable size message rather than overlapping or shrinking panes below usable
   bounds.
4. **Chord timeout:** partial sequences such as `gg`, `gt` and `Ctrl-w h`
   expire after 500 ms using a monotonic millisecond clock.
5. **Single action registry:** labels, slash names, descriptions and availability
   predicates are defined once and consumed by both the action bar and command dock.
6. **State/render separation:** input mutates `App`; renderers read immutable state.
   No renderer initiates proxy, DNS, TLS or file I/O.
7. **Buffered frame:** compose one frame into a bounded buffer and perform a single
   terminal write when possible. Avoid full redraw when a safe diff is available.
8. **Display width:** clipping and cursor placement use terminal display cells, not
   raw UTF-8 byte length. Box drawing falls back to ASCII when configured.
9. **Theme isolation:** components request semantic roles. Raw RGB and ANSI palette
   numbers live only in theme/palette mapping code.

---

## 4. Layout System

### 4.1 Primitives (`src/tui/layout.zig`)

```zig
pub const Rect = struct {
    x: u16,
    y: u16,
    width: u16,
    height: u16,
};

pub const Direction = enum {
    vertical,   // children laid out left-to-right
    horizontal, // children laid out top-to-bottom
};

pub const Constraint = union(enum) {
    fixed: u16,
    ratio: struct { num: u16, den: u16 },
    min: u16,
};

pub const Layout = struct {
    direction: Direction,
    constraints: []const Constraint,
};
```

`computeLayout(parent, layout, out)` must:

1. Return empty rectangles when the parent has no usable cells.
2. Reserve fixed constraints first.
3. Satisfy minimums when space permits.
4. Distribute remaining cells across ratio constraints.
5. Assign rounding remainder deterministically from first child to last.
6. Guarantee that child rectangles do not overlap or extend past the parent.

### 4.2 Shell rows

For a supported terminal, allocate the outer screen horizontally:

| Region | Height | Behavior |
|---|---:|---|
| Module bar | 1 row | Always visible |
| Contextual action bar | 1 row | Always visible; horizontally clipped |
| Workspace | Remaining rows | Receives all rows not reserved by the four shell bars |
| Telemetry bar | 1 row | Always visible |
| Command dock | 1 row | Always visible |

Autocomplete suggestions are a transient overlay drawn upward from the command dock
and clipped to the workspace. They do not move shell rows or change pane geometry.

### 4.3 Proxy workspace

At preferred widths, split the workspace vertically:

- History: `36/100`.
- Detail inspector: `64/100`.

Split the detail inspector horizontally:

- Request: `1/2`.
- Response: `1/2`.

The right inspector receives any rounding remainder. Primary split borders occupy
their own cell and must be deducted before calculating child content widths.

### 4.4 Compact selection

Compact mode is selected by available pane minimums, not a browser-pixel breakpoint.
If History plus a readable inspector cannot coexist, show one full-width Proxy view
at a time:

1. History
2. Request
3. Response

`Tab` or `Ctrl-w h/l` cycles these views. The module bar hides `CHARON` first;
the command dock hides its right-side help hint. It must retain numbered module names,
listener state, mode, active pane and dock prompt for as long as the terminal is at
least 80x24.

---

## 5. Shell Components

### 5.1 Module bar (`src/tui/tab_bar.zig`)

The module bar renders consecutive rectangular tabs in this fixed order:

| Shortcut | Workspace | MVP behavior |
|---:|---|---|
| `1` | Dashboard | Shell destination; content may be a placeholder |
| `2` | Proxy | Implemented by this spec |
| `3` | Repeater | Shell destination; instances may display `Repeater 1`, etc. |
| `4` | Fuzzer | Shell destination; content may be a placeholder |
| `5` | Settings | Shell destination; content may be a placeholder |

The active tab uses `surface-active` plus an `accent` underline or terminal-cell
equivalent. Inactive tabs remain legible. Reverse video is not the sole required
active indicator.

At the far right, render listener state as symbol + text + port, for example
`● LISTENING :8080`. Use `○ STOPPED :8080` when inactive so the distinction does
not depend on color.

### 5.2 Contextual action bar (`src/tui/action_bar.zig`)

The left cell group is the uppercase active workspace name using `accent-strong`.
Following items show label and slash command:

| Proxy state | Actions |
|---|---|
| Passthrough | `Intercept: off [/intercept]`, `Scope [/scope]`, `Filter [/filter]` |
| Intercept active, no held request | `Intercept: on [/intercept]`, `Scope [/scope]`, `Filter [/filter]` |
| Held request | `Forward [/forward]`, `Drop [/drop]`, `Forward all [/forward-all]`, `Repeater [/repeater]` |

Actions are clipped as complete items from the right. The active or destructive state
is communicated through both text and semantic color.

### 5.3 Proxy panes (`src/tui/pane.zig`)

```zig
pub const PaneType = enum {
    history,
    request,
    response,
};

pub const Pane = struct {
    rect: Rect,
    pane_type: PaneType,
    focused: bool = false,
    visible: bool = true,
    scroll_offset: usize = 0,
    scroll_x_offset: usize = 0,
};

pub const FocusRing = struct {
    panes: [3]PaneType = .{ .history, .request, .response },
    current_index: usize = 0,

    pub fn active(self: *const FocusRing) PaneType {
        return self.panes[self.current_index];
    }
};
```

Each pane begins with a one-row header:

- `1 HISTORY` plus event count.
- `2 REQUEST` plus representation (`Raw`, later `Pretty`).
- `3 RESPONSE` plus representation and latency when known.
- The focused header includes literal `FOCUS`.

The focused pane additionally uses `accent-strong` on its border. In compact mode,
the focus ring skips hidden panes only when they are not available as alternate views;
cycling focus may reveal the next compact view.

History columns are `#`, `Method`, `Host` and `Status`. Selection uses the
`selection` role and a visible row cursor. Request and Response show plain HTTP data
with safe clipping and independent vertical/horizontal scroll offsets.

### 5.4 Telemetry bar (`src/tui/status_bar.zig`)

The telemetry bar never accepts text input. Render fields in priority order:

1. Mode pill: `NORMAL`, `ACTION`, `COMMAND`, `SEARCH`, `WAIT`,
   `INTERCEPT`, `INSERT` or `VISUAL`.
2. Workspace.
3. Event or queue count.
4. Selected HTTP status.
5. Size.
6. Time.
7. TLS version.
8. Flexible spacer.
9. Active pane.
10. `Ctrl-w h/l` hint.

On narrow screens, elide Time, TLS, Size, HTTP Status and nonessential hints in that
order. Preserve mode, workspace/queue state and active pane.

### 5.5 Unified command dock (`src/tui/command_dock.zig`)

The dock is always visible:

- `›`: idle.
- `/`: contextual Action mode.
- `:`: global Command mode.

Typing `/` or `:` opens suggestions upward. Each suggestion has a command,
description and scope. Arrow keys change selection, `Tab` completes, `Enter`
executes, and `Escape` clears and returns to Normal mode.

The dock and action bar consume the same action registry. Contextual actions are
enabled by workspace and state; global Ex commands are always resolved by the global
command registry.

---

## 6. Theme Contract (`src/tui/theme.zig`)

These semantic roles map to future `[ui.colors]` configuration:

| Role | Default | Purpose |
|---|---|---|
| `bg` | `#0b0d10` | Root background |
| `surface` | `#11151a` | Workspace pane |
| `surface_raised` | `#171c22` | Headers and bars |
| `surface_active` | `#202833` | Active tab and telemetry |
| `border` | `#343d48` | Normal dividers |
| `border_strong` | `#5d6a79` | Primary dividers |
| `text` | `#d8dee7` | Body text |
| `text_strong` | `#f3f6fa` | Active labels and values |
| `muted` | `#7f8a99` | Hints and metadata |
| `accent` | `#d7a84b` | Active indicator and Normal mode |
| `accent_strong` | `#f0c66d` | Focus and highlighted action |
| `selection` | `#243c50` | Selected history row |
| `success` | `#69c38f` | Listener and HTTP 2xx |
| `warning` | `#e3aa59` | HTTP 4xx and warnings |
| `danger` | `#ef746f` | HTTP 5xx, errors and Drop |
| `info` | `#73a9df` | HTTP 3xx and Wait mode |
| `method_get` | `#78b6e5` | GET |
| `method_post` | `#75c596` | POST |
| `syntax_key` | `#9bb9dd` | Header names and JSON keys |
| `syntax_string` | `#a9cf9b` | String values |
| `syntax_number` | `#e0b879` | Numbers and sizes |

Theme mappings provide true-color, 256-color and 16-color forms. State remains
understandable when color is unavailable.

---

## 7. Vim FSM and Action Routing

### 7.1 Modes and actions (`src/tui/vim.zig`)

```zig
pub const Mode = enum {
    normal,
    action,
    command,
    search,
    wait,
    intercept,
    insert,
    visual,
};

pub const Action = union(enum) {
    none,
    move_up,
    move_down,
    jump_top,
    jump_bottom,
    scroll_half_up,
    scroll_half_down,
    scroll_page_up,
    scroll_page_down,
    cycle_focus,
    focus_left,
    focus_right,
    focus_up,
    focus_down,
    open_action_dock,
    open_command_dock,
    next_workspace,
    previous_workspace,
    select_workspace: u3,
    close_context,
    quit,
};
```

Normal-mode bindings:

| Input | Action |
|---|---|
| `j` / `k`, arrows | Move down / up |
| `gg` / `G` | Jump to top / bottom |
| `Ctrl-d` / `Ctrl-u` | Half-page down / up |
| `Ctrl-f` / `Ctrl-b` | Full-page down / up |
| `Tab` / `Shift-Tab` | Next / previous focus |
| `Ctrl-w h/j/k/l` | Move focus geometrically |
| `gt` / `gT` | Next / previous workspace |
| `1` through `5` | Select numbered workspace |
| `/` | Open contextual Action dock |
| `:` | Open global Command dock |
| `q` | Close current context; quit only when nothing else can close |
| `Ctrl-c` | Request graceful shutdown |

The FSM emits actions only. `App` determines whether an action is available in the
current workspace and state.

### 7.2 Key accumulator

```zig
pub const KeyAccumulator = struct {
    sequence: [4]u8 = .{0} ** 4,
    len: usize = 0,
    last_press_ms: i64 = 0,
    timeout_ms: i64 = 500,
};
```

When a sequence times out, the next key starts a new sequence and is evaluated again
as a possible prefix. Invalid sequences clear the accumulator and must not leak input
into the command dock.

---

## 8. Rendering and State Invariants

| Invariant | Required behavior |
|---|---|
| Shell stability | Module, action, telemetry and command rows never move when workspaces change |
| Dock ownership | Only the command dock accepts slash/colon command text |
| Focus visibility | Border plus literal `FOCUS`; never color alone |
| Listener visibility | Symbol, word and port communicate state |
| Action consistency | Action bar and autocomplete use one registry |
| Pane isolation | Each pane clips all writes and owns independent scroll offsets |
| Theme isolation | Views request semantic roles and never hardcode color escapes |
| Compact readability | One full-width Proxy pane replaces unreadable narrow splits |
| Async safety | WAIT state does not block input or rendering |
| Resize safety | A stale layout is never flushed after `SIGWINCH` |

---

## 9. Edge Cases & Error Handling

| Scenario | Expected behavior |
|---|---|
| Terminal below 80x24 | Render required/current size and retain quit/resize handling |
| Width cannot fit brand | Hide `CHARON` before clipping numbered tabs |
| Width cannot fit full Proxy layout | Switch to compact single-pane view |
| Action items overflow | Clip whole items from the right; do not split command labels |
| Telemetry overflows | Elide optional fields in the documented priority order |
| Partial chord expires | Clear prefix and treat the next key as fresh input |
| Focus leaves edge pane | Stay at edge for directional motion; Tab may wrap |
| Selected event is evicted | Select nearest surviving event and refresh details |
| Listener stops | Show `○ STOPPED :port` with warning/error role |
| Theme color unsupported | Use nearest palette mapping while preserving textual state |
| Frame buffer capacity exceeded | Abort the frame, keep the previous frame and report a UI error |

---

## 10. Verification & Test Plan

### 10.1 Layout tests

- Exact shell rectangles at 80x24, 100x30 and 120x40.
- Proxy 36/64 split and 50/50 right stack, including odd-width remainder.
- Divider cells do not overlap pane content.
- Compact mode activates when pane minimums cannot be satisfied.
- Below-minimum screen renders the size message.
- Suggestion overlay clips to workspace without moving shell rows.

### 10.2 Input tests

- `gg`, `gt`, `gT` and `Ctrl-w h/j/k/l` recognize within 500 ms.
- Expired and invalid chords reset without dropping the next valid key.
- `1`–`5` select the expected workspace.
- `/` emits `open_action_dock`; `:` emits `open_command_dock`.
- `Tab` wraps focus; directional focus remains at a geometric edge.
- Input in Action/Command mode routes to the dock, not the focused pane.

### 10.3 Rendering tests

- Golden frames for full Proxy, compact History, compact Request and compact Response.
- Active tab, focused pane and listener state remain clear without color.
- Every component remains inside its rectangle at boundary sizes.
- Semantic theme roles map successfully to true-color, 256-color and 16-color output.
- Telemetry elision preserves mode, workspace/queue state and active pane.
- Unicode and ASCII border snapshots have identical geometry.

### 10.4 Integration sequence

1. Start Charon at 120x40 and confirm the five shell rows.
2. Press `1`–`5` and confirm shell stability while workspace content changes.
3. Return to Proxy, navigate History, and confirm Request/Response update.
4. Cycle all Proxy panes with Tab and `Ctrl-w h/j/k/l`.
5. Enter `/` and `:`; confirm scoped/global suggestions expand upward.
6. Resize through full, compact, 80x24 and below-minimum dimensions.
7. Stop/restart the listener and verify symbol, text and semantic color update.

---

## 11. Acceptance Criteria Checklist

- [x] The application renders a stable five-row shell.
- [x] The module bar shows numbered Dashboard, Proxy, Repeater, Fuzzer and Settings tabs.
- [x] Listener state includes symbol, text and bound port.
- [x] Proxy uses 36/64 History/Inspector and 50/50 Request/Response splits when space permits.
- [x] Compact mode presents one readable full-width pane and supports pane cycling.
- [x] The contextual action bar reflects Proxy state from a single action registry.
- [x] The telemetry bar is persistent and never accepts command input.
- [x] The command dock is persistent and distinguishes `›`, `/` and `:`.
- [x] Slash and colon suggestions expand upward with command, description and scope.
- [x] Vim chords, focus navigation and workspace shortcuts follow this spec.
- [x] Focus, selection and listener state are understandable without color.
- [x] Components use semantic theme roles with true-color and palette fallbacks.
- [x] All rendering is clipped to integer-cell rectangles and survives resize.
- [x] Full, compact, minimum-size and below-minimum tests pass under Zig `0.14.0`.
