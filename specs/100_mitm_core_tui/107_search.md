# Sub-Spec 107: Contextual Search

**Spec ID:** `107_search`  
**Parent Phase:** [100_mitm_core_tui](100_mitm_core_tui.md)  
**Deliverable ID:** `100-11`  
**Target Zig Version:** `0.14.0`  
**Design Reference:** [Charon TUI proposal](../../desing-reference/charon-tui-proposal.html)  
**Target Files:**
- `src/tui/search.zig`
- `src/tui/search_test.zig`
- `src/tui/vim.zig` (modified)
- `src/tui/command_dock.zig` (modified or introduced by the shell implementation)
- `src/tui/app.zig` (modified)
- `src/tui/view.zig` (modified)

---

## 1. Overview & Goal

Search is a contextual action in Charon's five-row application shell. Pressing `/`
from Normal mode focuses the unified command dock and opens workspace-specific
suggestions above it. Selecting or typing `/find ` begins incremental search within
the focused pane.

The persistent telemetry bar is never replaced by an input field. While the user is
choosing a slash action, its mode pill displays `ACTION`. After `/find ` is
recognized, the pill displays `SEARCH`, the command dock contains the query, and a
match counter is shown in telemetry. `Enter` commits the query, `Escape` cancels it,
and `n` / `N` navigate committed matches in Normal mode.

Search and filtering are deliberately separate:

- `/find <query>` locates and highlights matches without hiding rows.
- `/filter <expression>` changes which Proxy history rows are visible and belongs
  to the filtering/command subsystem, not this deliverable.

### 1.1 Proxy example

```text
┌ CHARON ─ [1 Dashboard] [2 Proxy] [3 Repeater] [4 Fuzzer] [5 Settings] ─ ● :8080 ┐
├ PROXY ─ Intercept: off [/intercept] ─ Scope [/scope] ─ Filter [/filter] ─────────┤
│ 1 HISTORY                 │ 2 REQUEST                                           │
│ #   METHOD  HOST   STATUS │ POST /api/v1/session HTTP/1.1                       │
│ 245 GET     cdn     200   │ Host: api.target.local                              │
│ 246 POST    api     401   ├─────────────────────────────────────────────────────┤
│ 247 GET     api     200   │ 3 RESPONSE                                          │
│                           │ HTTP/1.1 401 Unauthorized                            │
├ SEARCH │ Proxy │ Match 2/3 │ Pane History ───────────────────────── Ctrl-w h/l ┤
│ /find api.target.local_                                                       2/3 │
└──────────────────────────────────────────────────────────────────────────────────┘
```

Exact widths depend on the layout engine. The invariant is the shell hierarchy:
module bar, contextual action bar, workspace, telemetry, then command dock.

---

## 2. Interaction Contract

### 2.1 Opening search

1. `/` in Normal mode enters `.action` mode and focuses the command dock with `/`
   already present.
2. The suggestion list expands upward and contains only actions valid for the active
   workspace. Repeater exposes `/find`; Proxy may expose `/find` when a searchable
   pane is focused in addition to its distinct `/filter` action.
3. Arrow keys select suggestions. `Tab` completes the selected command.
4. Once the command parser recognizes `/find` followed by a space, the FSM enters
   `.search` mode and captures the currently focused pane as the search target.
5. Additional printable input becomes the query and updates matches incrementally.

Direct input such as `/find token` uses the same dock and parser path. Do not add a
second search input widget or replace the telemetry bar.

### 2.2 Search targets

The target is fixed when Search mode begins so changing focus cannot silently alter
the meaning of an in-progress query.

| Workspace / focused pane | Search domain | Match navigation |
|---|---|---|
| Proxy / History | Method, host, path, URL and decimal response status for every captured event | Select matching event and keep it visible |
| Proxy / Request | Selected event's rendered request line, headers and body | Scroll to matching byte range |
| Proxy / Response | Selected event's rendered status line, headers and body | Scroll to matching byte range |
| Repeater / Request | Active Repeater tab's editable request buffer | Move cursor/viewport to matching byte range |
| Repeater / Response | Active Repeater tab's response buffer | Scroll to matching byte range |

Dashboard, Fuzzer and Settings search are not part of deliverable `100-11`. Their
future `/find` implementations may reuse `TextMatch` and the command-dock flow.

### 2.3 Commit, cancel and navigation

| Input | Search-mode behavior |
|---|---|
| Printable text | Append UTF-8 bytes if capacity permits and recompute matches |
| `Backspace` | Remove the previous complete UTF-8 codepoint and recompute |
| `Enter` | Commit non-empty search, close suggestions, return to Normal mode |
| `Escape` | Restore the pre-search selection/scroll position, clear the draft and return to Normal mode |
| `n` in Normal mode | Select the next committed match, wrapping at the end |
| `N` in Normal mode | Select the previous committed match, wrapping at the beginning |
| `/find` with no query + `Enter` | Reuse the most recent query for the same target kind; warn if none exists |

Starting a search does not destroy the last committed search until the new one is
committed. This makes `Escape` a true cancel operation.

---

## 3. Visual and Layout Requirements

### 3.1 Five-row shell behavior

- **Module bar:** remains visible and unchanged during search.
- **Contextual action bar:** remains visible; `/find` may be shown when the focused
  pane supports it.
- **Workspace:** keeps its normal geometry. Search must not cause pane reflow.
- **Telemetry bar:** remains persistent. Its pill changes from `ACTION` to `SEARCH`,
  and `Match current/total` appears without displacing active-pane context.
- **Command dock:** shows `/find <query>` and owns the caret. Suggestions expand
  upward, never in a floating modal.

### 3.2 Highlighting

Components consume semantic roles from `[ui.colors]`; they must not embed raw RGB or
ANSI constants.

| Element | Semantic role |
|---|---|
| Current history row | `selection` background plus the normal focused-row marker |
| Text match | `accent-strong` foreground and underline or reverse attribute |
| Current text match | `accent-strong` foreground plus `selection` background |
| Match counter and `/` prompt | `accent` / `accent-strong` |
| No-match message | `warning` plus literal text `No matches` |
| Input/allocator error | `danger` plus a human-readable message |

Color is not the sole indicator. The active row retains its cursor marker, and the
telemetry counter identifies the current match numerically.

### 3.3 Compact terminal contract (~80x24)

- The command dock remains visible and owns search input.
- Its right-side hint may be hidden, matching the design reference.
- Only the visible/focused pane is searched in compact Repeater and Proxy layouts.
  A hidden pane must not receive matches or scroll updates.
- If telemetry cannot fit every field, preserve `SEARCH`, match count and active
  pane; size, timing and TLS may be elided first.

---

## 4. Technical Constraints

1. **Incremental matching:** Recompute on each completed edit. Matching is ASCII
   case-insensitive for MVP and does not allocate per event or candidate field.
2. **Retained capacity:** Clear match lists with `clearRetainingCapacity()` and
   repopulate them. Do not recreate an `ArrayList` on every keystroke.
3. **Bounded input:** The query holds at most 128 bytes and always remains valid UTF-8.
   Reject a codepoint when its complete encoding does not fit.
4. **Stable event identity:** Proxy matches refer to a stable event sequence ID, not
   only a ring-buffer offset. Discard stale matches if history rotates.
5. **Explicit allocation failure:** Search functions return allocation errors to the
   caller. Never use `catch {}` to silently truncate results.
6. **No network blocking:** Search uses the UI's immutable event snapshot or existing
   buffers and never waits on proxy, DNS or TLS work.
7. **Render isolation:** The view renderer produces highlights from match ranges.
   Search state never injects ANSI sequences into HTTP data.

---

## 5. Data Structures & Types

### 5.1 Search state (`src/tui/search.zig`)

This is an implementation-shaped contract. Exact ownership may be adapted to the
event store and command dock already present in `App`.

```zig
const std = @import("std");

pub const Target = union(enum) {
    proxy_history,
    proxy_request: u64,  // stable event sequence ID
    proxy_response: u64, // stable event sequence ID
    repeater_request: u32,
    repeater_response: u32,
};

pub const TextMatch = struct {
    start: usize,
    end: usize, // exclusive byte offset
};

pub const EventMatch = struct {
    sequence_id: u64,
};

pub const Phase = enum {
    idle,
    editing,
    committed,
};

pub const SearchState = struct {
    allocator: std.mem.Allocator,
    query: [128]u8 = .{0} ** 128,
    query_len: usize = 0,
    target: ?Target = null,
    phase: Phase = .idle,

    event_matches: std.ArrayList(EventMatch),
    text_matches: std.ArrayList(TextMatch),
    current_match_idx: usize = 0,

    // Captured so Escape can restore the exact pre-search UI state.
    original_selected_event_id: ?u64 = null,
    original_scroll_offset: usize = 0,

    pub fn init(allocator: std.mem.Allocator) SearchState {
        return .{
            .allocator = allocator,
            .event_matches = std.ArrayList(EventMatch).init(allocator),
            .text_matches = std.ArrayList(TextMatch).init(allocator),
        };
    }

    pub fn deinit(self: *SearchState) void {
        self.event_matches.deinit();
        self.text_matches.deinit();
    }

    pub fn querySlice(self: *const SearchState) []const u8 {
        return self.query[0..self.query_len];
    }
};
```

`App` keeps the previous committed query separately or retains a committed snapshot
when beginning a new draft. This avoids overloading `clear()` with both cancel and
destructive-reset semantics.

---

## 6. Core Implementation Logic

### 6.1 Command-dock handoff

The command dock owns `/`, command-name completion and bytes before the query.
`SearchState` owns only the query after the exact `/find ` prefix.

```zig
pub fn submitSlashPrefix(app: *App, input: []const u8) !void {
    if (std.mem.eql(u8, input, "/find ")) {
        try app.beginSearch(app.focusedSearchTarget());
        app.mode = .search;
    }
}
```

The parser may instead emit `Action{ .begin_find = target }`. Do not detect
`/find` independently in both `command_dock.zig` and `search.zig`.

### 6.2 Search input

```zig
pub const InputResult = enum { editing, commit, cancel, unchanged };

pub fn handleInput(self: *SearchState, key: KeyEvent) InputResult {
    switch (key.key) {
        .char => {
            // appendCodepoint validates UTF-8 and enforces the 128-byte bound.
            if (self.appendCodepoint(key.codepoint)) return .editing;
            return .unchanged;
        },
        .backspace => {
            if (self.removeLastCodepoint()) return .editing;
            return .unchanged;
        },
        .enter => return .commit,
        .escape => return .cancel,
        else => return .unchanged,
    }
}
```

On `.editing`, `App` invokes the updater for the captured target and ensures the
first match is visible. `.commit` keeps matches for `n` / `N`; `.cancel`
restores the saved selection and scroll.

### 6.3 Proxy history matching

```zig
pub fn updateEventMatches(
    self: *SearchState,
    events: []const Event,
) !void {
    self.event_matches.clearRetainingCapacity();
    self.current_match_idx = 0;

    const query = self.querySlice();
    if (query.len == 0) return;

    for (events) |event| {
        if (eventMatches(event, query)) {
            try self.event_matches.append(.{
                .sequence_id = event.sequence_id,
            });
        }
    }
}
```

`eventMatches` checks method, host, path, URL and a stack-formatted decimal status
code. It short-circuits on the first field and does not allocate a combined string.

### 6.4 Text-buffer matching

Request and response searches store non-overlapping byte ranges in `text_matches`.
Begin the next scan at the previous match's `end` so an empty or pathological query
cannot loop forever. Search the underlying plain buffer, not syntax-highlighted or
ANSI-decorated output.

### 6.5 Navigating matches

```zig
pub const Direction = enum { next, previous };

pub fn moveMatch(self: *SearchState, direction: Direction) ?usize {
    const count = self.matchCount();
    if (self.phase != .committed or count == 0) return null;

    self.current_match_idx = switch (direction) {
        .next => (self.current_match_idx + 1) % count,
        .previous => if (self.current_match_idx == 0)
            count - 1
        else
            self.current_match_idx - 1,
    };
    return self.current_match_idx;
}
```

After movement, `App` resolves the stable event ID or text range, updates selection,
and clamps the pane viewport so the match is visible.

---

## 7. State and Rendering Invariants

| Invariant | Required behavior |
|---|---|
| Slash ownership | `/` always enters the contextual action dock; only `/find ` enters Search mode |
| Telemetry persistence | Search never replaces or hides the telemetry bar |
| Target stability | Focus changes do not retarget an active or committed search |
| Non-destructive find | `/find` never hides Proxy history rows |
| Case sensitivity | MVP matching is ASCII case-insensitive |
| Match wrap-around | `n` after the last match selects the first; `N` before the first selects the last |
| Empty incremental query | Shows no highlight and a `0/0` counter; it does not match every byte |
| Cancel | Restores selection/scroll and leaves the previous committed query usable |
| New events | Recompute Proxy matches from a fresh snapshot without blocking rendering |
| Theme compliance | Renderer uses semantic roles; no hardcoded search-specific ANSI colors |

---

## 8. Edge Cases & Error Handling

| Scenario | Expected behavior | Handling mechanism |
|---|---|---|
| Query reaches 128-byte capacity | Ignore the complete codepoint and show `Query limit: 128 bytes` | Validate before copying bytes |
| Invalid UTF-8 input | Ignore it and preserve the previous valid query | Decode before mutation |
| Zero matches | Keep content visible; show `No matches` and `0/0` | Empty list; navigation is a no-op |
| Event evicted from ring buffer | Skip stale match and recompute | Resolve stable sequence ID before selection |
| Event arrives during search | Remain responsive and refresh from the next snapshot | Never read a mutating producer buffer |
| Allocation failure | Preserve the last complete result and show a `danger` error | Propagate; do not silently truncate |
| Hidden compact-layout pane | Reject it or search only the visible pane | Resolve target from rendered focus |
| `n` / `N` without committed search | No-op | Check phase and match count |

---

## 9. Verification & Test Plan

Create `src/tui/search_test.zig` and test the state machine independently of terminal
rendering.

### 9.1 Unit tests

- `/find ` captures the focused pane and transitions `ACTION → SEARCH`.
- Case-insensitive matching covers method, host, path, URL and status.
- Text matches return correct exclusive byte ranges.
- Editing reuses match-list capacity.
- Backspace removes an entire multi-byte codepoint.
- A codepoint exceeding 128 bytes is rejected atomically.
- `Enter` commits and enables `n` / `N`; `Escape` restores prior UI state.
- Next/previous navigation wraps in both directions.
- Empty and zero-result queries do not underflow or divide by zero.
- Stale event IDs are skipped after ring-buffer eviction.
- Allocation failure is returned without publishing partial results.

### 9.2 Rendering tests

- The five-row shell keeps telemetry and the command dock visible during search.
- Suggestions render above the dock while `/find` is selected.
- `SEARCH`, `Match current/total`, and active pane appear in telemetry.
- Current row and text ranges use semantic theme roles, not raw ANSI constants.
- At 80x24, the visible pane remains searchable and telemetry elides optional fields
  in the documented order.

### 9.3 Integration sequence

1. Open Proxy with History focused.
2. Press `/`, select `/find`, and enter `api.target.local`.
3. Confirm matches update on every edit without hiding non-matches.
4. Press `Enter`, then `n` and `N`; confirm wrap-around and viewport adjustment.
5. Start another search, press `Escape`, and confirm the previous committed query
   and original UI position are restored.
6. Switch to Repeater Request, run `/find password`, and confirm the matching
   request-buffer range is selected and visible.

---

## 10. Acceptance Criteria Checklist

- [x] `/` opens the contextual command dock in `ACTION`; it does not enter Search directly.
- [x] `/find ` enters `SEARCH` and captures the focused searchable pane.
- [x] The command dock owns the query while telemetry remains persistent.
- [x] Suggestions expand upward and show command, description and workspace scope.
- [x] Incremental matching is case-insensitive and does not allocate per field.
- [x] Proxy History `/find` navigates without filtering or hiding rows.
- [x] Request/response `/find` highlights undecorated-buffer byte ranges.
- [x] `Enter` commits; `Escape` restores; `n` / `N` wrap committed matches.
- [x] Match count and no-match/error states remain understandable without color.
- [x] Rendering uses semantic `[ui.colors]` roles with terminal palette fallback.
- [x] Compact 80x24 behavior searches only the visible pane and preserves the dock.
- [x] Capacity, UTF-8 boundaries, stale event IDs and allocation errors are tested.
- [x] `src/tui/search_test.zig` passes under Zig `0.14.0`.

