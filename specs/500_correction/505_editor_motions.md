# Sub-Spec 505 — Editor Motions and Reliable Send

**Spec ID:** `505_editor_motions`  
**Parent:** [Stage 500](500_correction.md)  
**Deliverable:** 500-05  
**Status:** Required  
**Depends on:** [503](503_design_fidelity.md), [504](504_command_dock.md)  
**Target files:** `src/tui/editor/*`, `src/tui/selection.zig`, `src/tui/vim.zig`, `src/tui/app.zig`, `src/tui/terminal.zig`, `src/repeater/*`, `src/tui/views/*.zig`, `src/config/model.zig`, `src/help/topics.zig`

---

## 1. Objective

Make every editable buffer behave like a real Vim buffer, and make sending a Repeater
request reliable on real terminals.

At the end of this sub-spec:

- Repeater Request, Fuzzer Request Template, and Intercept Request share one editor
  behavior and one keymap.
- Normal-mode motions (`h/j/k/l`, `w/b/e`, `0/^/$`, `gg/G`, counts, page motions)
  work in those buffers.
- Insert mode (`i/a/I/A/o/O`), delete (`x`, `dd`, `dw`, `d$`), yank/paste, undo/redo,
  and visual selection work.
- `Ctrl+Enter` sends in Repeater on terminals that can report it, and a documented
  fallback always works.
- Sending never freezes the UI; the telemetry shows `WAIT` and the app stays
  responsive.

---

## 2. Current reality

The editor core already implements many motions (`src/tui/editor/editor.zig`), but the
application does not route Normal-mode keys to it consistently:

- `vim.handleKey` maps `j`/`k` to `move_down`/`move_up`.
- `App.moveDown`/`moveUp` special-case Repeater history/response scrolling and then
  fall through to Proxy history selection. They never move the Repeater editor cursor.
- `x` is globally mapped to `toggle_intercept` (`vim.zig:178`), so it cannot delete a
  character.
- `h`/`l` are globally mapped to `focus_left`/`focus_right`, not cursor movement.
- `e` is mapped to `edit_held`; in a Repeater editor it should mean "end of word".
- `Ctrl+Enter` is checked in `app.zig:2598` and `vim.zig:199`, but
  `src/tui/terminal.zig` maps both `\r` and `\n` to `.enter` with no modifier. Legacy
  terminals send the same byte for Enter and Ctrl+Enter, so the condition can never be
  true from a real keyboard.
- When a held request is forwarded or dropped and another remains, the app sets
  `mode = .intercept`. The Vim FSM only handles `.normal`, and `App.handleKey` has no
  `.intercept` branch, so every key except `Esc` is dead in that state.
- Editor viewport heights are approximated from the terminal size (`rows - 6`), and
  the Fuzzer uses hard-coded `20x80`; they must come from the actual pane rectangle.
- Read-only viewers track a cursor and selection but do not render the selection;
  [509](509_search_and_visual.md) owns that fix.

This is a routing problem plus a terminal-protocol problem, not an editor-core
rewrite.

---

## 3. Editor model

### 3.1 One editable surface

All editable buffers use `src/tui/editor/editor.zig` + `document.zig`:

| Workspace | Buffer | Focus rule |
|---|---|---|
| Repeater | Request pane | `focus_ring.active() == .request` |
| Fuzzer | Request Template | `fuzzer_controller.model.active_pane == .template` |
| Proxy (intercepted) | Held request editor | held queue non-empty and Request pane focused |
| Proxy / Repeater response | Read-only `Viewer` | same motions, no edits |

`selection.Viewer` may keep read-only selection/scrolling, but motion behavior should
be shared with the editor where practical. Do not maintain two divergent motion
implementations.

### 3.2 Per-buffer state

Each editor owns:

- `document` (gap buffer), `cursor`, `preferred_column`, `viewport_*`
- `dirty`, `validation_error`
- `selection` (visual anchor/cursor/revision)
- `undo_stack` / `redo_stack` (new in this sub-spec)
- `highlight_cache`
- `last_saved_revision` (for dirty marking)

Undo stack rules:

- Cap at 100 entries.
- Coalesce consecutive insertions within 500 ms into one entry.
- A motion does not create an undo entry.
- `u` undoes; `Ctrl-r` redoes; redo is cleared by a new edit.
- Undo/redo updates the dirty flag relative to `last_saved_revision`.

---

## 4. Normal-mode keymap

### 4.1 Context precedence

The focused pane decides. A key is resolved in this order:

1. **Modal/dock**: confirmation, search, command/action dock.
2. **Editable focus**: if the focused pane is an editable editor, Normal-mode keys
   below belong to the editor.
3. **List/table focus**: history, results, settings nav use list keys.
4. **Global**: workspace switching, focus cycling, dock opening, quit.

Global keys that remain available from an editor:

| Key | Behavior |
|---|---|
| `1`–`5` | Switch workspace |
| `gt` / `gT` | Next / previous workspace |
| `Tab` / `Shift-Tab` | Cycle pane focus |
| `Ctrl-w h/j/k/l` | Move focus |
| `/` | Open action dock |
| `:` | Open command dock |
| `Esc` | Insert/visual → Normal; Normal → clear selection |
| `q` | Close context; quit only when nothing can close |
| `Ctrl-c` | Graceful shutdown |

`.intercept` is a **telemetry/context state**, not a dead input mode. When a held
request is focused, Normal and Insert keys behave as they do in Repeater; only the
available actions differ (forward/drop rather than send). Do not gate the entire FSM
on `mode == .normal`; treat `.intercept` as Normal for dispatch.

### 4.2 Motions

| Key | Behavior |
|---|---|
| `h` / `j` / `k` / `l` | Character left / line down / line up / character right |
| `w` / `b` / `e` | Next word / previous word / end of word |
| `W` / `B` / `E` | Same, WORD semantics |
| `0` / `^` / `$` | Line start / first non-blank / line end |
| `gg` / `G` | Buffer top / buffer bottom |
| `Ctrl-d` / `Ctrl-u` | Half page down / up |
| `Ctrl-f` / `Ctrl-b` | Full page down / up |
| `{count}` prefix | Repeat the next motion/edit (`3j`, `2w`, `5x`) |
| `PageUp` / `PageDown` | Page up / down |
| `Home` / `End` | Line start / end |

`gg` is context-sensitive: in a list it jumps the list to the top; in an editor it
jumps the buffer to the top. `G` behaves the same way.

### 4.3 Entering Insert

| Key | Behavior |
|---|---|
| `i` | Insert before cursor |
| `a` | Insert after cursor |
| `I` | Insert at first non-blank |
| `A` | Insert at line end |
| `o` | Open line below and insert |
| `O` | Open line above and insert |
| `Esc` | Return to Normal, move cursor left one cell if not at line start |

Insert mode adds:

| Key | Behavior |
|---|---|
| Printable | Insert codepoint |
| `Enter` | Newline |
| `Tab` | Insert tab (or spaces per config; do not move focus) |
| `Backspace` / `Delete` | Delete before / at cursor |
| `Ctrl-w` | Delete previous word |
| `Ctrl-u` | Delete to line start |
| Arrow keys | Move cursor |
| `Esc` | Normal |

### 4.4 Operators and edits

Stage 500 requires this MVP operator set:

| Key | Behavior |
|---|---|
| `x` | Delete character under cursor |
| `X` | Delete character before cursor |
| `dd` | Delete current line |
| `dw` / `de` / `d$` / `d0` | Delete word / to word end / to line end / to line start |
| `yy` | Yank current line |
| `yw` / `y$` | Yank word / to line end |
| `p` / `P` | Paste after / before cursor |
| `r{char}` | Replace one character |
| `u` | Undo |
| `Ctrl-r` | Redo |
| `v` / `V` | Character / line visual mode |
| `y` in visual | Yank selection |
| `d` / `c` in visual | Delete / change selection |
| `Esc` | Cancel visual |

Operators accept a count (`d2w`, `2dd`). A failed operator shows a status message and
does not modify the buffer.

### 4.5 Conflict resolutions

| Key | Old global behavior | New behavior |
|---|---|---|
| `x` | Toggle intercept | In editable focus: delete char. In Proxy history/list: toggle intercept. Prefer `/intercept` in docs. |
| `e` | Edit held request | In editable focus: end of word. In Proxy held request: edit. |
| `r` | Open Repeater | In editable focus: replace char. In Proxy history: open Repeater. |
| `f` | Forward held | In editable focus: unbound (future find-char). In Proxy held: forward. |
| `d` | Drop held | In editable focus: operator prefix. In Proxy held: drop. |
| `a` | Forward all | In editable focus: append insert. In Proxy held: forward all. |
| `p` | Previous held | In editable focus: paste. In Proxy held: previous. |
| `j`/`k` | Move list | In editable focus: move line. |
| `h`/`l` | Focus left/right | In editable focus: move char. Use `Ctrl-w h/l` for focus. |

The help topic `keys` and the README cheat sheet must show the context-dependent
bindings.

---

## 5. Ctrl+Enter: the terminal problem

### 5.1 Why it fails today

In raw mode, Enter is byte `0x0D` (`CR`). A legacy terminal sends the same `0x0D` for
Ctrl+Enter; the modifier is not encoded. The parser therefore returns `.enter` with
`modifiers.ctrl = false`. The app's `if (ctrl and enter)` branch is unreachable from a
real keyboard.

### 5.2 Enhanced keyboard protocols

On entering raw mode, Charon should request enhanced key reporting:

| Protocol | Enable | Disable/restore | Ctrl+Enter report |
|---|---|---|---|
| Kitty keyboard | `CSI > u` (push) then `CSI > 1 u` (disambiguate) | `CSI < u` (pop) | `CSI 13;5u` |
| xterm modifyOtherKeys | `CSI > 4 ; 2 m` | `CSI > 4 ; 0 m` | `CSI 27;5;13~` |
| Legacy | — | — | same as Enter (unreliable) |

Also support the common variants:

- `CSI 13;5u` (kitty)
- `CSI 27;5;13~` (xterm)
- `CSI 1;5A` style for modified arrows (not required for Enter, but parse generally)
- `ESC CR` (Alt+Enter fallback)

The parser must decode the modifier bitmask: `1 + (shift?1:0) + (alt?2:0) + (ctrl?4:0)`.
Ctrl+Enter is codepoint 13, modifier 5.

On exit, restore both protocols. If a terminal ignores the request, nothing breaks.

### 5.3 Fallbacks

Always provide a reliable fallback:

| Gesture | Why |
|---|---|
| `Ctrl+Enter` | Preferred; works on kitty, alacritty, wezterm, foot, recent iTerm2 |
| `Ctrl-S` | Byte `0x13`; IXON is disabled in raw mode, so it reaches the app |
| `Alt+Enter` | `ESC CR`; widely available |
| `/send` | Always works; discoverable through the dock |

Config:

```toml
[keys]
send = "ctrl-enter"   # "ctrl-enter" | "ctrl-s" | "alt-enter"
```

The help topic and action-bar hint must show the active gesture and the `/send`
alternative.

### 5.4 Terminal matrix

Document the tested behavior:

| Terminal | Ctrl+Enter | Notes |
|---|---|---|
| kitty | ✅ `CSI 13;5u` | enhanced protocol |
| alacritty | ✅ | recent versions |
| wezterm | ✅ | enhanced protocol |
| foot | ✅ | enhanced protocol |
| iTerm2 | ✅ | modifyOtherKeys |
| GNOME Terminal / VTE | ⚠️ | may send CR; use `Ctrl-S` |
| xterm | ⚠️ | depends on modifyOtherKeys |
| tmux | ⚠️ | requires `set -g extended-keys on`; document |
| screen | ❌ | use `Ctrl-S` |

The app must never claim Ctrl+Enter works everywhere. It shows the fallback.

---

## 6. Send flow

### 6.1 Behavior

- `/send` and the configured send gesture are equivalent.
- Available only in Repeater. Elsewhere, show `Send is available in Repeater` and do
  not mutate state.
- In Normal, Insert, or Visual mode, send the current buffer without changing mode
  (Insert keeps the cursor and stays in Insert).
- Validate the request first: parse, reject CONNECT/transfer-encoded/binary bodies per
  the existing eligibility rules, and show the exact validation message.
- Set telemetry to `WAIT` and keep processing input/rendering. Do not block the UI
  thread on DNS, connect, TLS, or response read.
- On completion, display the response in the Response pane and append to the tab's
  history; on error/timeout, show a stable diagnostic and keep the request.
- Timeout: configured `repeater.send_timeout_ms` (default 30 s).
- A second send while one is in flight is rejected with `WAIT: send already in progress`
  or queued explicitly; do not corrupt the tab.

### 6.2 Implementation constraint

If the current `RepeaterManager.sendSelected` is synchronous, move it to a worker or
the existing event loop. The UI thread may only enqueue and poll. Tests must prove
that a request to a deliberately slow fixture still allows `j`/`k` and `Esc` to be
processed and the telemetry to render.

### 6.3 Result state

The tab tracks:

- `sending` bool / generation id
- `last_error: ?[]const u8`
- `last_response`: raw bytes + parsed summary
- `last_duration_ms`
- `history` entries with request/response/error

A stale response from a previous generation must not overwrite a newer request.

---

## 7. Tests

### 7.1 Motion matrix

For each editable buffer (Repeater, Fuzzer template, Intercept held):

- Load a fixture request with headers and a JSON body.
- Run: `j j k`, `w w b`, `0 $`, `gg G`, `3j`, `x`, `dd`, `yy p`, `u Ctrl-r`,
  `v j j y`, `V y`, `i/a/I/A/o/O` + text + `Esc`.
- Assert exact buffer content, cursor position, dirty flag, and mode after each step.
- Assert no key leaks to Proxy history or global actions.

### 7.2 Conflict tests

- Focus Repeater Request; press `x`; buffer loses a character and intercept stays off.
- Focus Proxy History; press `x`; intercept toggles.
- Focus Repeater Request; press `e`; cursor moves to word end.
- Focus Proxy held request; press `e`; enters Insert.
- Press `Ctrl-w l`; focus moves; press `l`; cursor moves.

### 7.3 Ctrl+Enter tests

- Synthetic `CSI 13;5u` → `.enter` + ctrl → send action.
- Synthetic `CSI 27;5;13~` → same.
- Synthetic `ESC CR` → Alt+Enter → send action (fallback).
- Synthetic `0x13` → Ctrl-S → send action (fallback).
- Plain `\r` → Enter, not send (in Insert, inserts newline).
- PTY test with a real terminal that supports enhanced keys (if CI supports it);
  otherwise document the manual matrix.

### 7.4 Send tests

- Fixture HTTP server: send a valid request, response appears, history grows.
- Invalid request: no network call, validation message.
- Slow server: `WAIT` visible, input responsive, timeout produces a stable error.
- Two rapid sends: one in flight, the second rejected or queued per the chosen policy.

### 7.5 UTF-8 / CRLF

- Cursor never enters the middle of a UTF-8 sequence or a `\r\n` pair.
- Delete/yank never splits a codepoint.
- Visual selection normalizes correctly.

---

## 8. Definition of done

- [ ] One editor behavior is used by Repeater, Fuzzer, and Intercept.
- [ ] Normal-mode motions and the MVP operator set work in all three.
- [ ] `x`, `e`, `r`, `f`, `d`, `a`, `p`, `j`, `k`, `h`, `l` follow the context table.
- [ ] A held-request forward/drop leaves `.intercept` input fully usable; no dead mode.
- [ ] Viewport dimensions come from the actual pane rectangle, not `rows - 6`/`20x80`.
- [ ] Read-only viewers render visual selections (see [509](509_search_and_visual.md)).
- [ ] Undo/redo works with coalescing and dirty tracking.
- [ ] `Ctrl+Enter`, `Ctrl-S`, and `Alt+Enter` send according to config; `/send` always works.
- [ ] Enhanced keyboard protocols are enabled and restored safely.
- [ ] Sending is asynchronous; the UI stays responsive and shows `WAIT`.
- [ ] Stale responses cannot overwrite newer sends.
- [ ] Motion, conflict, send, and UTF-8/CRLF tests pass.
- [ ] Help/README show the terminal matrix and fallback.
- [ ] `STATUS.md` records BUG-10/BUG-11/BUG-12 as fixed with evidence.
