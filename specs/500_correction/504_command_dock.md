# Sub-Spec 504 — Command Dock and Completion

**Spec ID:** `504_command_dock`  
**Parent:** [Stage 500](500_correction.md)  
**Deliverable:** 500-04  
**Status:** Required  
**Depends on:** [503](503_design_fidelity.md) (shell geometry)  
**Target files:** `src/tui/command_dock.zig`, `src/tui/view.zig`, `src/tui/app.zig`, `src/tui/command.zig`, `src/tui/command_registry.zig`, `src/tui/command_tests.zig`, `src/tui/tui_test.zig`

---

## 1. Objective

Make `/` and `:` feel like Neovim completion: the input line never disappears, the
suggestion list is stable, Tab cycles the highlighted option, Enter accepts it, and
Esc closes cleanly. Fix the flicker at its cause, not with a redraw delay.

At the end of this sub-spec:

- The dock row is present in every captured frame while the dock is open.
- Suggestions expand upward and never overwrite the dock or the telemetry bar.
- `Tab` cycles forward, `Shift+Tab` cycles backward, `Enter` accepts the selected
  suggestion, `Esc` closes.
- Typing filters suggestions and resets the selection predictably.
- The frame is still a single buffered write; no cursor-addressed patch after the
  frame flush.

---

## 2. The actual bug

The current render path (`src/tui/view.zig`) does this:

1. Render the whole frame, including the dock row.
2. Call `renderSuggestionsOverlay`, which uses absolute cursor positioning
   (`ESC[{row};1H`) to draw suggestion rows **after** the frame.
3. Write `ESC[J` to clear "stale content below the rendered frame".

`ESC[J` clears from the current cursor position (the topmost suggestion row) to the
end of the screen. That erases the dock and most of the suggestion list on every
frame. The next frame redraws them, producing visible flicker and, in a static
capture, a missing input line.

The overlay also has no page/selection model tied to the actual suggestion count, so
`Tab` can complete text without the user seeing which option is selected.

A second, independent bug: the terminal parser emits `Key.tab` for a physical Tab, but
the dock's Action/Command handler only checks `key.ch == '\t'` inside its `.char` branch.
A real Tab therefore falls through and does nothing. `Shift+Tab` is emitted as
`Key.tab` with `shift=true` and is likewise not routed. Synthetic tests that call
`KeyEvent.char('\t')` do not catch this.

This is a frame-composition bug plus a key-routing bug. The fix belongs in the renderer
and the dock dispatcher, not in a timer.

---

## 3. Rendering architecture

### 3.1 One frame, one write

The command dock and its suggestions are part of the frame buffer, not a post-frame
overlay.

Render order:

1. Module bar
2. Action bar (if enabled)
3. Workspace (height reduced by the visible suggestion rows)
4. Telemetry bar
5. Suggestion block (if open)
6. Command dock row
7. `ESC[J` (only once, at the very end, after the dock)

The suggestion block occupies the rows immediately above the dock. It must not move
the shell rows; the workspace clips to the remaining height.

### 3.2 Layout rules

- Maximum visible suggestions: 8 (registry limit).
- Suggestion row height: 1 cell.
- If the workspace would become smaller than its minimum, show fewer suggestions
  (minimum 3 at 80×24; scroll within the list).
- Suggestion columns:
  `command` (≤ 20 cells), `description` (flex), `scope` (10 cells, right-aligned).
- Truncate descriptions with `…`; never split UTF-8.
- Selected row uses `selection` background and a leading `▸`.
- Unselected rows use `surface_raised` and `text`.
- The dock row is always the last row and always contains the prompt and input.

### 3.3 Cursor and flicker

- The hardware cursor is shown only in the dock, positioned inside the input text.
  The current renderer never emits a cursor-position sequence and never uses
  `cursor_byte_offset`, so the caret appears at the bottom-right or on the last
  suggestion row. The fix must compute the dock cell from the prompt width, the input
  prefix, and the display width of the text, then emit `ESC[{row};{col}H`.
- No `ESC[J` or other destructive clear after the dock is drawn.
- The whole frame is flushed in one `write` when possible.
- A frame counter test must prove there is exactly one frame write per input event
  (no intermediate partial frame).
- Optional: a dirty-cell diff renderer may be added later, but it must preserve the
  "dock always visible" invariant.

---

## 4. State model

```zig
pub const CompletionState = struct {
    open: bool = false,
    sigil: u8 = 0,              // '/' or ':'
    input: [512]u8 = undefined,
    input_len: usize = 0,
    cursor: usize = 0,          // byte offset, UTF-8 boundary
    selected: ?usize = null,    // null = no highlighted suggestion
    suggestions: [8]ActionItem = undefined,
    suggestion_count: usize = 0,
    page_start: usize = 0,      // for >8 / compact lists
    history_index: ?usize = null,
};
```

Rules:

- Opening `/` or `:` clears the input, sets the sigil, computes suggestions, and sets
  `selected = null`.
- Editing the input recomputes suggestions and sets `selected = null` unless the
  highlighted command is still an exact prefix match.
- Suggestion list is filtered by sigil and availability, ordered by registry order,
  capped at 8, no fuzzy matching.
- Unavailable commands never appear.
- The command buffer never exceeds 512 bytes; reject insertions that would overflow.
- The buffer is always valid UTF-8.

---

## 5. Key behavior

### 5.1 Normal editing

| Key | Behavior |
|---|---|
| Printable | Insert at cursor; recompute suggestions |
| `Backspace` | Delete previous codepoint; recompute |
| `Delete` | Delete at cursor |
| `Left` / `Right` | Move cursor by codepoint |
| `Home` / `End` | Start/end of input, after the sigil for Home |
| `Up` / `Down` | Navigate command history for the current sigil |
| `Esc` | Close dock, return to Normal, restore previous selection/scroll |
| `Enter` | Execute current input, or accept selected suggestion (see below) |
| `Tab` | Select first suggestion, then cycle forward |
| `Shift+Tab` | Cycle backward |
| `Ctrl-n` / `Ctrl-p` | Optional aliases for Tab/Shift+Tab (documented) |

Physical Tab arrives as `Key.tab` (Shift as `Key.tab` + `shift`), not `Key.char('\t')`.
The dock dispatcher must handle `.tab` directly **before** the generic `.char` branch.
Add a unit test that constructs `.tab` and `.tab+shift`, not only the synthetic char
form.

### 5.2 Completion semantics

This is the behavior the backlog asked for ("like Neovim suggestions"):

1. **No selection yet:**
   - `Tab` highlights the first suggestion (`selected = 0`).
   - It must not immediately rewrite the input. The user sees the highlight first.
2. **Selection active:**
   - `Tab` moves to the next suggestion, wrapping.
   - `Shift+Tab` moves to the previous suggestion, wrapping.
   - `Enter` accepts the highlighted suggestion:
     - if the command takes no arguments, execute it immediately;
     - if it takes arguments, replace the input with the canonical usage minus the
       placeholder, append a space, and keep the dock open with the cursor at the
       argument position.
   - Typing any character clears the selection and filters from the new input.
3. **No selection, Enter:**
   - Parse and execute the current input exactly as today.
   - A parse/validation error keeps the dock open and shows the diagnostic.
4. **Tab with exactly one candidate:**
   - Select it; a second `Tab` or `Enter` accepts it. Do not silently execute on the
     first Tab.
5. **Common prefix:**
   - If multiple candidates share a longer prefix than the typed query, the first
     `Tab` may insert the common prefix and keep suggestions open. It must not
     auto-select an arbitrary candidate.
6. **Unavailable command:**
   - Never shown. If the text exactly matches an unavailable command, Enter returns a
     clear "not available in this context" diagnostic.

### 5.3 Mouse

Mouse is optional and off by default. If enabled, clicking a suggestion selects it;
double-click/Enter accepts. Do not add mouse-only behavior.

---

## 6. Suggestion content

Each row shows:

```
▸ /intercept          toggle interception                       WORKSPACE
  /find <query>       set active-pane search                    WORKSPACE
  :export har <path>  export captured history as HAR            GLOBAL
```

- `command` is the canonical usage string.
- `description` comes from the registry summary.
- `scope` is `WORKSPACE` or `GLOBAL`.
- Aliases are not shown as separate rows; the canonical row wins.
- A destructive action gets a textual `!` or `DROP` marker, not color alone.

The dock and action bar (when enabled) must use the same registry. No duplicate
string-to-action switches.

---

## 7. Command execution boundary

- Parsing performs no I/O and mutates no application state.
- The reducer receives an owned copy of any retained argument.
- `Enter` on a successful command:
  - appends to history,
  - closes the dock,
  - returns to Normal,
  - shows the result/error in telemetry.
- A confirmation action keeps the dock/modal state consistent and never executes
  before `y`/`Y`.
- `Esc` during a confirmation cancels only the confirmation, not the whole app.

---

## 8. Tests

### 8.1 Unit tests

- Suggestion ordering, filtering by sigil, availability, and prefix.
- 512-byte limit, UTF-8 boundary edits, history eviction.
- Selection reset on edit; wrap-around on Tab/Shift+Tab.
- Common-prefix insertion.
- Enter with/without selection; argument-required commands keep the dock open.
- Parse errors keep the dock open and preserve input.
- No allocation after the fixed scratch buffer is supplied (steady state).

### 8.2 PTY/frame tests

Spawn the app in a pseudo-terminal at 120×40 and 80×24. For each key sequence:

1. Send the key.
2. Read one full frame (or a bounded number of writes).
3. Assert:
   - the dock row is present;
   - the input text is visible;
   - the suggestion block is above the dock, not over it;
   - no frame contains a destructive clear after the dock;
   - the selected row matches `selected`.

Sequences:

```
/                 → suggestions, dock visible
/s                → filtered, dock visible
Tab               → first suggestion highlighted, dock visible
Tab               → next highlighted
Shift+Tab         → previous highlighted
Enter             → accepted/executed per rules
Esc               → dock closed, workspace restored
:                 → global suggestions
:set ui.action_bar true Enter → config applied, action bar appears
:unknown Enter    → error, dock remains open
```

### 8.3 Regression capture

Keep a before/after capture of the broken sequence in the PR:

- Before: `/` then `s` → dock missing, one suggestion visible.
- After: `/` then `s` → dock visible, filtered suggestions, no flicker.

---

## 9. Performance

- Suggestion recomputation is O(registry size) with a fixed registry (< 100 entries).
- No heap allocation per keystroke in steady state.
- Frame composition is O(rows × cols) and one terminal write.
- At 30–60 FPS, typing must not allocate or syscall per character beyond the frame
  write.

---

## 10. Definition of done

- [ ] Suggestions are rendered inside the frame buffer, above the dock.
- [ ] No `ESC[J` or cursor patch occurs after the dock is drawn.
- [ ] Dock row is visible in every PTY capture while open.
- [ ] Tab/Shift+Tab cycle the highlight; Enter accepts; Esc closes.
- [ ] Typing filters and resets selection.
- [ ] Command input is never erased by the suggestion overlay.
- [ ] Action bar and dock share the registry.
- [ ] Unit and PTY tests pass at 120×40 and 80×24.
- [ ] Before/after frames are attached to the PR.
- [ ] `specs/STATUS.md` records BUG-08/BUG-09 as fixed with evidence.
