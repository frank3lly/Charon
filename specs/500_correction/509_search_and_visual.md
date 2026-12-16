# Sub-Spec 509 — Search and Visual Selection

**Spec ID:** `509_search_and_visual`  
**Parent:** [Stage 500](500_correction.md)  
**Deliverable:** 500-09  
**Status:** Required  
**Depends on:** [503](503_design_fidelity.md), [505](505_editor_motions.md)  
**Target files:** `src/tui/search.zig`, `src/tui/selection.zig`, `src/tui/view.zig`, `src/tui/app.zig`, `src/tui/search_test.zig`, `src/tui/visual_test.zig`, `src/session/store.zig`

---

## 1. Objective

Make `/find` mean the same thing everywhere: search the focused pane, highlight the
matches, keep the rows visible, and let `n`/`N` move through them. Make visual
selection visible in every pane that supports it, including read-only responses.

At the end of this sub-spec:

- Proxy History, Proxy Request, Proxy Response, Repeater Request, and Repeater
  Response are searchable.
- Search highlights are rendered, not just counted.
- `/find` in Repeater searches Repeater, not hidden Proxy history.
- Visual selections are rendered in editors and viewers.
- Errors are visible, not swallowed.
- `n`/`N` do not unexpectedly navigate the intercept queue when a search is active.

---

## 2. Current defects

| Defect | Evidence |
|---|---|
| Text search is a stub | `updateSearchMatches` returns without work for `proxy_request`/`proxy_response`; `updateTextMatches` is only called by tests |
| Repeater `/find` targets Proxy history | `focusedSearchTarget` returns `.proxy_history` for every non-Proxy workspace |
| Match ranges are never rendered | `SearchState` is read only by telemetry; no renderer receives ranges |
| Search errors are swallowed | `catch {}` in `updateSearchMatches` call sites |
| `n` falls back to intercept navigation | `next_held` is used when `matchCount() == 0` |
| Visual selection is invisible in responses | Only `renderEditorLine` consults the visual range; viewers render plain slices |
| Proxy detail panes are synthetic | They do not receive the captured request/response `Viewer` at all |

This sub-spec fixes the behavior and the rendering. The actual captured bytes for the
Proxy details are a [503](503_design_fidelity.md) requirement.

---

## 3. Search model

### 3.1 Targets

```zig
pub const Target = enum {
    proxy_history,
    proxy_request,
    proxy_response,
    repeater_request,
    repeater_response,
};
```

`focusedSearchTarget` must map:

| Workspace | Focus | Target |
|---|---|---|
| Proxy | History | `proxy_history` |
| Proxy | Request | `proxy_request` |
| Proxy | Response | `proxy_response` |
| Repeater | Request | `repeater_request` |
| Repeater | Response or History | `repeater_response` (history uses the response pane) |
| Fuzzer/Dashboard/Settings | any | `null`; `/find` returns a clear unavailable message |

### 3.2 Search state

```zig
pub const SearchState = struct {
    target: ?Target,
    phase: enum { editing, committed, none },
    query: [256]u8,
    query_len: usize,
    matches: std.ArrayList(Match), // sorted, stable IDs/byte ranges
    current: usize,
    original_selection: ?u64,
    original_scroll: usize,
};
```

Rules:

- Plain text, case-insensitive by default; no regex in Stage 500.
- Query max 256 bytes; UTF-8 validated.
- History matches store event IDs and a list of field spans for highlighting.
- Text matches store byte ranges in the document revision; a revision change
  invalidates them and recomputes or clears with a visible status.
- Matches are sorted by document/row order. Duplicate/overlapping matches are
  coalesced.
- `current` wraps at the ends.
- Search never hides rows. Filtering is a separate `/filter` operation.

### 3.3 Entering and leaving

- `/find ` is a registry action, not a string special case. Typing it (or accepting
  the completion) enters Search mode through the same parser path.
- Typing updates matches incrementally; the telemetry shows `SEARCH` and
  `Match current/total`.
- `Enter` commits and returns to Normal; matches remain highlighted.
- `Esc` cancels and restores the original selection and scroll.
- `/find` with no query or an empty query returns a usage error and keeps the dock
  open.
- A query with no matches shows `No matches` and keeps rows visible.

### 3.4 n/N

- If a search is committed and has matches: `n` next, `N` previous.
- If no search is active: `n`/`p` may navigate intercept held requests as before, but
  the behavior must be documented and shown in the action bar/help.
- If a search is committed with zero matches: `n`/`N` show `No matches`; do not fall
  through to intercept navigation.
- Search state is per-workspace and survives pane focus changes until cancelled.

---

## 4. Highlighting

### 4.1 History

- Highlight matching substrings in Method, Host, Path, and Status text.
- Do not change the row background for a match; use a `search` foreground/background
  role that remains readable on the selection row.
- The current match gets a stronger marker (inverse or a `▶` gutter cell) in addition
  to color.

### 4.2 Text panes

Render match ranges with a `search` style:

- precedence: visual selection > current search match > other search matches > syntax
  highlighting;
- the cursor cell remains visible;
- matches never split UTF-8 or CRLF;
- horizontal scroll applies to both text and highlight ranges.

### 4.3 Visual selection

- Editors: existing selection rendering is kept.
- Viewers (Proxy/Repeater response): render the selection range with `selection`
  background and a visible cursor/endpoint.
- Both panes must be able to yank the selected bytes via OSC 52.
- A stale selection (document revision changed) is cleared with a status message, not
  silently ignored.

---

## 5. Error handling

- Replace `catch {}` in search update paths with a visible `status_message` and a
  stable error name.
- Allocation failure keeps the previous match set and shows `Search unavailable: out
  of memory`; it must not leave a half-updated list.
- Invalid UTF-8 in a captured body does not crash search; match on bytes with a safe
  display fallback, or skip the pane with a message.
- A document revision change invalidates ranges safely; no out-of-bounds slicing.

---

## 6. Tests

### 6.1 Unit

- History matching: method, host, path, URL, status; case-insensitive; no rows hidden.
- Text matching: byte ranges, overlapping/adjacent runs, UTF-8 boundaries, CRLF.
- Target resolution for every workspace/focus combination.
- `n`/`N` wrap, zero matches, no active search.
- Cancel restores selection and scroll.
- Revision change invalidates ranges.
- Allocation failure returns a visible diagnostic and preserves prior state.

### 6.2 Golden/PTY

- Proxy History search: matching rows highlighted; current match marked.
- Proxy Request search: text match visible; horizontal scroll keeps it in view.
- Proxy Response search: same.
- Repeater Request/Response search: same; no Proxy selection change.
- Visual selection in Repeater Response: highlight visible; yank works.
- Search + visual overlap: visual wins; no flicker.
- 80×24 compact: search bar and matches remain readable.
- Esc restores the original state; Enter commits.

### 6.3 Regression

- `/find` in Repeater does not move hidden Proxy history.
- `n` after a zero-match search does not navigate held requests.
- No `catch {}` remains in search paths.

---

## 7. Definition of done

- [ ] `/find` targets the focused pane in Proxy and Repeater.
- [ ] History and text search both work, with visible highlights.
- [ ] Search never hides rows and never changes unrelated workspaces.
- [ ] `n`/`N` follow the committed-search rules.
- [ ] Visual selection renders in editors and viewers.
- [ ] Search/visual precedence is implemented and documented.
- [ ] Errors are visible; no silent search failures.
- [ ] Unit, golden, and PTY tests pass at 120×40 and 80×24.
- [ ] Help topic `commands`/`keys` documents the behavior.
- [ ] `STATUS.md` records the search/visual gaps as fixed with evidence.
