# Sub-Spec 409 — Configurable Keybindings

**Spec ID:** `409_keybindings`  
**Parent:** [Stage 400](400_advanced_ecosystem.md)  
**Deliverable:** 400-12  
**Status:** Implemented (2026-12-20) — `src/tui/keybind.zig` is the single definition site for 63 stable action ids, key syntax (printable, `<C-x>`/`<A-x>`/`<S-Tab>`/`<C-Enter>`, specials, `gg`/`gt`/`C-w h` chords with 500 ms accumulator), per-context default tables (editor, history/results/settings list defaults, global), and overlay resolution with precedence user active-context > user global > context defaults > fallback list defaults > global defaults; `unbound` suppresses a layer and falls through (e.g., editor x unbound falls to history x toggle_intercept). `[[keybindings]]` parsed with per-field file:line errors for unknown context/key/action and ambiguous prefix conflicts (g vs gt/gg); config validate/clone/reload wired; reload error messages include line/col/message and App.applyKeybindingConfig keeps the previous map on error. Runtime overlay only activates when config entries exist (empty config keeps the Stage 505 path untouched); maps to editor actions and vim actions; dock modes never see the overlay. Settings workspace renders a KEYBINDINGS section listing `[config]` overrides and `[default]` bindings; keys help topic lists all action ids and check-docs verifies coverage against keybind.zig; man KEYBINDINGS section + config example. Tests cover syntax/precedence/conflicts/config errors with lines/reload diagnostics/remaps x per context/send-gesture `<C-s>` unbound and `<C-Enter>` yank/dock isolation/Settings origin listing/help sync; 466/466 tests, check-docs, check-files, integration green; PTY verified remapped editor x falls through to intercept toggle without deleting text.  
**Depends on:** Stage 505 (the context-aware routing table is the remap surface)  
**Target files:** `src/config/model.zig`, `src/config/toml.zig`, `src/config/validate.zig`, `src/config/reload.zig`, `src/tui/keybind.zig` (new), `src/tui/vim.zig`, `src/tui/app.zig`, `src/tui/views/settings.zig` (Keybindings section), `src/help/topics.zig`, `docs/charon.1`, `src/tui/vim_test.zig`

---

## 1. Objective

Let users remap keys through `config.toml` instead of editing source. The
remap surface is exactly the Stage 505 context table (editor focus vs
list/history vs dock), so customization stays coherent with the modal model.

## 2. Current reality

- Bindings live in two places: `vim.zig` `mapSingleChar`/chord handling and
  the App-level routing added by Stage 505 (`routeEditorNormalKey`,
  send gestures, dock mode keys).
- The 500 context table is the single source of truth for *which context* a
  key belongs to; this spec adds a *user overlay* on top of the defaults.

## 3. Requirements

### 3.1 Configuration

1. New `[[keybindings]]` array entries:
   ```toml
   [[keybindings]]
   context = "editor"        # editor | history | results | settings | dock | global
   key = "x"
   action = "delete_char"   # stable action ids, see §3.2

   [[keybindings]]
   context = "global"
   key = "<C-s>"
   action = "repeater_send"
   ```
2. Key syntax: single printable, `<C-x>`/`<A-x>`/`<S-Tab>`/`<C-Enter>`,
   and two-key sequences `"gg"`, `"gt"`, `"C-w h"`. Chords reuse the existing
   500 ms accumulator; remapping may not create ambiguous prefixes
   (`"g"` alone conflicts with `"gg"` — validation error).
3. Unknown context/action/key tokens are **startup errors with file:line**
   (the config parser already reports positions — extend, don't invent).
4. A binding may map to `unbound` to free a key (e.g., make `x` available to
   the editor even in Proxy history).

### 3.2 Action registry

5. `src/tui/keybind.zig` holds the stable action-id table (strings):
   `move_up/move_down/jump_top/jump_bottom/page_*`, `move_left/right/…`
   (motions), `delete_char`, `enter_insert`, `append_insert`,
   `open_action_dock`, `open_command_dock`, `repeater_send`,
   `toggle_intercept`, `forward_held`, `drop_held`, `yank`, `cycle_focus`,
   `focus_left/…`, `next/previous_workspace`, `select_workspace_1..6`,
   `close_context`, `quit`, `scroll_half_up/down`, … — one id per existing
   default, no behavior invented by this spec.
6. Defaults are generated from the same table (one definition site), so
   `keybind.zig` cannot drift from `vim.zig`.

### 3.3 Runtime

7. The overlay applies per context at dispatch time; precedence:
   user binding > context default > global default. Unbound-in-context keys
   fall through to the next context, exactly like Stage 505's fall-through.
8. Reload (SIGHUP/`:reload`) applies remaps transactionally; invalid remaps
   keep the previous set and show the offending entry.
9. The Settings `Keybindings` section (Stage 503's settings work) lists
   active bindings per context with their origin (`default`/`config`) — read
   first, edit through config only in this spec.
10. Help topic `keys` renders from the action registry + overlay so it can
    never disagree with reality; `check-docs` verifies the topic covers every
    action id.

### 3.4 Out of scope

- Remapping dock-mode editing keys (arrows/Home/End — they follow platform
  conventions);
- multiple leader keys, macros, registers;
- per-workspace key sets beyond the defined contexts.

## 4. Acceptance tests

1. Default behavior with no `[[keybindings]]` is byte-identical to Stage 505
   (existing tests must pass untouched — this is the regression anchor).
2. Remap `x` in `history` to `delete_char` and in `editor` to `unbound`:
   PTY test shows the inverted behavior in both contexts.
3. Remap `<C-s>` away and `<C-Enter>` to `yank`: send gesture moves, yank
   moves; help reflects both.
4. Chord remap `gg`→`G` style conflicts are rejected at startup with the
   offending file:line.
5. Reload with a broken entry keeps the working set and shows the entry.
6. Help topic `keys` stays in sync: add an action id without a help mention →
   `check-docs` fails.
7. Overlay never affects the dock (regression test for §3.4).

## 5. Definition of done

- [ ] `[[keybindings]]` parsed, validated with positions, reload-safe.
- [ ] One action-id registry feeding defaults, dispatch, Settings, and help.
- [ ] Context precedence + `unbound` fall-through tested per context.
- [ ] Chord conflict validation with actionable errors.
- [ ] Help/`check-docs` cannot drift from the table.
- [ ] Zero behavior change with an empty config (anchor test green).
