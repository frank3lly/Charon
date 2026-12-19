# Sub-Spec 403 — Response Diffing in Repeater

**Spec ID:** `403_response_diff`  
**Parent:** [Stage 400](400_advanced_ecosystem.md)  
**Deliverable:** 400-05  
**Status:** Implemented (2026-12-19) — Myers line diff (`src/repeater/diff.zig`) with 100k-line and edit-distance bounds, semantic cleanup pass, ±3 context collapse, aligned change/delete/insert rows; `/diff [i j]` (`/diff` compares the two most recent successful sends, older left / newer right), toggles closed, Esc restores the response pane, `j/k/gg/G` navigate edit blocks, `y` yanks the newer response, new sends mark the open diff `[STALE]` without replacing it; full 120×40 and compact 80×24 frames verified exact-width with textual `+`/`-` gutters; grammar/help/man/check-docs synced. Doc block `y` yanks the newer whole response (no per-side hunk copy yet).  
**Depends on:** Stage 500 exit ([503](../500_correction/503_design_fidelity.md) makes response panes render real bytes)  
**Target files:** `src/repeater/diff.zig` (new), `src/repeater/model.zig`, `src/repeater/manager.zig`, `src/tui/views/repeater_diff.zig` (new), `src/tui/view.zig`, `src/tui/app.zig`, `src/tui/command_registry.zig`, `src/help/topics.zig`, `docs/charon.1`, `src/repeater/tests.zig`

---

## 1. Objective

Give the Repeater the ability to compare two responses line-by-line, with a
side-by-side view that highlights additions and deletions. This is how subtle
differences (an error message, an extra header, a changed JSON field) become
obvious.

The existing `/diff` command (Spec 205) currently returns `Not available in
this build`. This spec makes it real.

## 2. Current reality

- Each Repeater tab keeps its own send history (`SendRecord`: request raw,
  response record, timing, error) — two comparable responses already exist
  after ≥ 2 successful sends.
- `renderFullRepeaterWorkspace` renders request/response split; a compact
  single-pane variant exists. A diff view is a third render mode for the
  workspace, not a new workspace.

## 3. Requirements

### 3.1 Diff core (`src/repeater/diff.zig`)

1. Myers O(ND) line-level diff over `[]const []const u8` (split on CRLF,
   treating `\r\n` as atomic, matching the editor's atom rules).
2. Output is a list of edit ops: `Equal(line)`, `Insert(line)`,
   `Delete(line)`; N ≤ 100,000 lines input (bounded arena; refuse larger with
   a stable message).
3. Post-process pass (semantic cleanup): merge adjacent single-line edits
   when a line-level pair is clearer; never split a UTF-8 sequence.
4. Pure function, no I/O; testable without a tab.

### 3.2 Selection model

5. `/diff` with no arguments compares the two most recent *successful*
  responses of the selected tab (usage message if fewer than two).
6. `/diff <i> <j>` compares history entries by 1-based display index
   (newest-first, matching `/history`). Out-of-range returns a usage error.
7. The pair is stored on the tab (`diff_pair: ?[2]usize` with the resolved
   records copied by reference into a `DiffModel`); a new send does not
   silently change an open diff view — it shows a stale marker.

### 3.3 Rendering

8. A diff view replaces the Response pane when open (Request editor stays on
   the left; the diff renders in the right pane, full width in compact mode):
   - two aligned columns, `+`/`-` gutters;
   - Insertions highlighted with `success`/`insert` role, deletions with
     `danger`; the role never relies on color alone (the `+`/`-` gutter is
     textual);
   - unchanged context lines collapse beyond ±3 around edits (`j/k` moves
     between edit blocks, `gg/G` to the ends);
   - header shows both status codes, sizes, and durations:
     `401 538B 83ms ↔ 200 1.2K 61ms`.
9. `/diff` toggles: pressing it again closes the view and restores the
   response pane. `Esc` in the diff view closes it without clearing the
   selection.
10. `y` yanks the current side's visible diff hunk or the whole response.

### 3.4 Commands, help, validation

11. Registry usage `"/diff [i j]"`, availability: Repeater with ≥ 2
    successful sends (the current stub returns `Not available in this build`
    — replace it). TOPIC_ACTIONS `repeater` gains `.repeater_diff`; man page
    and `check-docs` stay in sync.

## 4. Acceptance tests

1. Unit: Myers fixtures (identical, disjoint, interleaved, single-char
   changes inside a line, CRLF and UTF-8 boundaries).
2. Two fixture sends with differing bodies → `/diff` shows only the changed
   lines with correct gutters.
3. `/diff 1 3` compares the chosen pair; `/diff 1 99` is a usage error.
4. New send while a diff is open → stale marker, view not replaced.
5. Golden frames: full 120×40 and compact 80×24 diff views; focus follows
   the reference; no color-only state.
6. Response pane restored after `/diff` toggle and after `Esc`.

## 5. Definition of done

- [ ] Myers core with cleanup and bounds; property tests green.
- [ ] `/diff` and `/diff i j` work; the stub is gone.
- [ ] Side-by-side rendering with textual gutters and edit-block navigation.
- [ ] Stale-diff behavior on new sends.
- [ ] Help/man/`check-docs` synchronized; TOPIC_ACTIONS updated.
- [ ] No allocation in the render loop; diff computation bounded.
