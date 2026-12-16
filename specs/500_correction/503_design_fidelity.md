# Sub-Spec 503 — Design Fidelity

**Spec ID:** `503_design_fidelity`  
**Parent:** [Stage 500](500_correction.md)  
**Deliverable:** 500-03  
**Status:** Required  
**Depends on:** [501](501_truth_and_trunk.md), [502](502_build_and_toolchain.md)  
**Visual source of truth:** `desing-reference/charon-tui-proposal.html`  
**Design contract:** `.agents/skills/charon-tui-design/SKILL.md`  
**Target files:** `src/tui/layout.zig`, `pane.zig`, `tab_bar.zig`, `action_bar.zig`, `status_bar.zig`, `command_dock.zig`, `view.zig`, `views/*.zig`, `theme/*.zig`, `src/config/model.zig`, `src/config/toml.zig`

---

## 1. Objective

Make the app look and behave like the reference, and make that agreement enforceable.

The reference is not "inspiration". It is a precise terminal-cell design: five
regions, consecutive module tabs, square borders, semantic color roles, pane headers,
a persistent telemetry bar, and an upward-expanding command dock. This sub-spec turns
the reference into concrete acceptance criteria and golden frames.

At the end of this sub-spec:

- The action/option bar is **off by default** and enabled through config.
- Focus is shown by **pane/rectangle highlighting**, not a literal `FOCUS` label.
- The shell, Proxy, Repeater, Fuzzer, Settings, and Dashboard match the reference at
  80×24, 100×30, and 120×40 (with documented compact behavior).
- Dashboard is real, not a placeholder.
- Settings has real sections, not a fake navigation column.
- The Fuzzer layout has correct fields and no repeated rows.
- Themes use semantic roles only.

---

## 2. Amendment: the action bar is optional

### 2.1 Decision

The user's backlog says: *"we need to get rid of the option bar (the bar that has the
options for the current workspace) … it should be off by default, enable it in config."*

This supersedes PRD §8.1, CC-10, and Sub-Spec 106's "always visible" rule.

Config:

```toml
[ui]
action_bar = false   # default: hidden
```

When `action_bar = false`, the shell renders four visible rows:

```
Row 1  Module bar
Row 2  Workspace (all remaining rows)
Row 3  Telemetry bar
Row 4  Command dock
```

When `action_bar = true`, the five-row reference layout is used. The technical
five-region model remains in the code; only the visible row is optional.

### 2.2 Consequences

- Update the workspace-height calculation (`rows - 4` becomes `rows - 3` when the bar
  is hidden).
- Update the suggestion overlay's `dock_row` calculation.
- Update all golden frames to include both variants.
- The `/` registry remains the discoverable action surface. Hiding the bar must not
  hide capabilities.
- `Settings` gets a `ui.action_bar` toggle; `:set ui.action_bar true` works at runtime.

### 2.3 Acceptance

At 120×40 with default config, the frame contains no contextual action row; the
workspace starts immediately below the module bar. With `ui.action_bar = true`, the
row appears exactly as in Sub-Spec 106. Both variants pass layout tests.

---

## 3. Focus and workspace highlight

### 3.1 Decision

The literal `FOCUS` badge is removed by default. Focus is communicated by geometry and
color:

| Element | Focused | Unfocused |
|---|---|---|
| Pane border | `accent_strong` (1 cell) | `border` |
| Pane header background | `surface_active` | `surface_raised` |
| Pane title | `text_strong` + bold | `text` |
| Workspace tab | `surface_active` + `accent` underline | `surface_raised` + `text` |
| Active workspace label in telemetry | `accent_strong` | `muted` |

Optional config:

```toml
[ui]
focus_style = "border"   # "border" (default) | "label" | "both"
```

- `border`: highlight only.
- `label`: legacy `FOCUS` text (kept for accessibility/debugging).
- `both`: both.

No state may be communicated by color alone. The border is a shape change, so
monochrome terminals still see it.

### 3.2 Pane frames

Every pane has a one-cell frame and a header row:

```
┌ 1 HISTORY  247 events ─────────────────────────────┐
│ #   METHOD   HOST                  STATUS           │
│ 245 GET      cdn.target.local      200              │
└─────────────────────────────────────────────────────┘
```

Requirements:

- The frame is drawn with box-drawing characters; `--ascii` uses `+-|`.
- The focused pane's frame uses `accent_strong`; inactive frames use `border`.
- The header occupies exactly one content row and does not overlap the body.
- Dividers occupy their own cells; child content widths subtract them.
- No floating overlays except the command suggestions and confirmation modal.
- No rounded corners, shadows, or browser-card styling.

### 3.3 Workspace rectangle highlight

The active workspace must be obvious without reading the tab label:

- active tab background `surface_active`;
- active tab underline in `accent` or a leading `▸`;
- inactive tabs remain legible;
- the module bar's listener state is at the far right;
- `CHARON` brand hides before any numbered tab clips at narrow widths.

---

## 4. Shell geometry

### 4.1 Module bar

Reference order and labels:

```
CHARON │ 1 Dashboard │ 2 Proxy │ 3 Repeater 1 │ 4 Fuzzer │ 5 Settings │ ● LISTENING :8080
```

- Brand in `accent_strong`, bold.
- Numbered tabs, consecutive rectangles.
- Repeater includes the instance number (`Repeater 1`, `Repeater 2`, …).
- Listener state is symbol + word + port (`● LISTENING :8080`, `○ STOPPED :8080`).
- At widths below 100 columns, hide `CHARON` first; never clip a module name before
  the brand is hidden.
- When Docs is open, append `6 Docs` (see [507](507_docs_workspace.md)).

### 4.2 Telemetry bar

Reference fields, in priority order:

```
NORMAL │ Workspace Proxy │ Events 247 │ Status 401 │ Size 347 B │ Time 83 ms │ TLS 1.3 │ ... │ Pane History │ Ctrl-w h/l
```

- Mode pill first: `NORMAL`, `ACTION`, `COMMAND`, `SEARCH`, `WAIT`, `INTERCEPT`,
  `INSERT`, `VISUAL`.
- Workspace, event/queue count, selected status, size, time, TLS.
- Flexible spacer, active pane, navigation hint.
- Never accepts text input.
- Elide optional fields in the documented order on narrow screens; keep mode,
  workspace/queue state, and active pane.

### 4.3 Command dock

Exact appearance:

```
› Type / for workspace actions or : for global commands          / contextual · : global · Esc cancel
```

- Prompt `›` idle, `/` action, `:` command.
- Suggestions expand upward and never replace the dock row.
- The right hint hides below 100 columns.
- Cursor visible while editing.

---

## 5. Workspace layouts

### 5.1 Dashboard

Replace the placeholder with real session metrics from the session store:

- Four metric cards: `Session requests`, `In scope`, `Intercepted`, `Data transferred`.
- Activity table by host: `Host`, `Requests`, `2xx`, `4xx`, `5xx`, `Avg`.
- Empty state: `No traffic yet — configure your client to use 127.0.0.1:8080`.
- Values update from the event stream, not on a timer that blocks input.
- At compact widths, stack cards 2×2 or 1×4; keep the table readable.

Acceptance: capture three fixture requests; Dashboard shows 3 requests, scope count,
intercept count, byte total, and a host row.

### 5.2 Proxy

- Preferred split: History 36%, detail inspector 64%.
- Detail stack: Request 50%, Response 50%.
- Headers: `1 HISTORY`, `2 REQUEST`, `3 RESPONSE` with metadata.
- History columns: `#`, `Method`, `Host`, `Status`.
- Selected row uses `selection` background plus a visible cursor; not color alone.
- Request/Response render the **actual captured bytes** from `SessionStore` (headers
  and body), not a synthesized summary. The current implementation fabricates
  `User-Agent: charon/0.1.0` and only shows `Content-Length`; remove that path.
- Request/Response support independent vertical and horizontal scrolling, with a
  visible scroll indicator when content is clipped.
- Request/Response show line numbers; the response pane can show decoded bytes with a
  `Raw`/`Decoded` badge.
- Compact (<100 cols): one full-width pane at a time (History → Request → Response);
  `Tab` / `Ctrl-w h/l` cycles.

### 5.3 Repeater

- Preferred split: Request 50%, Response 50%.
- Request header: `1 Request`, `Editable · Raw`, history count, dirty marker.
- Response header: `2 Response`, `Pretty`/`Raw`, elapsed time.
- Line numbers in both panes (config `ui.line_numbers`, default on).
- Syntax highlighting for headers, methods, JSON/XML/HTML/form bodies.
- Compact: one full-width pane at a time.
- Empty response state: `No response received yet`.

### 5.4 Fuzzer

Reference quadrant:

```
┌ 1 Request Template ──────────────┬ 2 Payload Configuration ──────────────┐
│ POST /login HTTP/1.1             │ Attack type: Sniper                   │
│ Host: ...                        │ Payload source: ./wordlists/top.txt   │
│ ... §admin§ ... §password§ ...   │ Concurrency: 8                        │
│                                  │ Delay: 0 ms                           │
├──────────────────────────────────┴───────────────────────────────────────┤
│ 3 Results  #  Payload  Status  Length  Time  Δ                           │
└──────────────────────────────────────────────────────────────────────────┘
```

Requirements:

- Payload Configuration renders **each field exactly once**. The current repeated
  `Attack type: Sniper` rows are a bug.
- Fields: Attack type (Sniper/Battering Ram), Payload source, Concurrency, Delay,
  Start/Pause/Cancel state, progress.
- Results table columns: `#`, `Payload`, `Pos`, `Status`, `Length`, `Time`, `Δ`.
- Compact: one pane at a time; results remain readable.
- Action bar items (when enabled) are clipped as whole items; never truncate a label
  mid-word. Prefer a `+N more` indicator over an overflowing row.

### 5.5 Settings

- Real left navigation: Appearance, Proxy listener, TLS & certificates, Scope,
  Keybindings, Storage.
- Navigation is focusable (`j/k`, `Tab`, `Enter`) and changes the right pane.
- Appearance: theme, color capability, line numbers, compact width, action bar.
- Proxy listener: host, port, max connections, timeout (read-only display plus
  `:set` hints in Stage 500; editing UI is a later deliverable).
- TLS: CA path, fingerprint, upstream verify, install/regenerate commands.
- Scope: existing include/exclude rules with add/remove hints.
- Keybindings: read-only table with the active send gesture and fallback.
- Storage: history limits, autosave path (if implemented), export defaults.
- Values mirror `~/.config/charon/config.toml`; no fake toggles that do nothing.
- Empty/unavailable values show `—`, not a misleading default.

### 5.6 Cross-workspace rendering defects to fix

The visual pass must also correct these concrete defects found in the Stage 300
implementation. They are not optional polish; each one makes the reference look wrong.

| Defect | Required behavior |
|---|---|
| Proxy Request/Response panes are synthetic (method/path + hard-coded `User-Agent: charon/0.1.0` + `Content-Length`) | Render the actual captured request/response bytes from `SessionStore` via the viewers; no fabricated headers |
| Proxy detail panes cannot scroll | Vertical and horizontal scroll, with focus and visible scroll indicators |
| Response panes have no line numbers | Line-number gutter in Repeater Response and Proxy Request/Response, matching the reference |
| No horizontal scroll despite `viewport_left_column` state | Render from the horizontal offset; cursor stays visible |
| No horizontal rules between shell bars/stacked panes | Draw the reference's 1-cell rules; reserve their rows in layout |
| Focus border is not drawn; primary divider is always "strong" | Focused pane border uses `accent_strong`; inactive uses `border`; no always-strong divider |
| Repeater can show `FOCUS` on Response while History is focused and closed | Focus badge/highlight follows the actual active pane; hidden History does not mark Response focused |
| Selection is color-only | Add a visible row cursor (`▶` or inverse gutter) in addition to background |
| Status color misses pending/1xx and compact mode | One `statusStyle(status)` used by full and compact rows; pending is muted, not warning |
| Two size formatters (`347B` vs `347 B`) | One formatter with the reference's `347 B` / `4.8 KB` / `2.0 MB` style |
| Proxy header fixed at 49 cells clips `Status` at 100–135 cols | Width-aware columns; header and rows share the same computed widths |
| Repeater fixed-width rows can exceed the pane | Clip every row to the pane width; no bleed/wrap |
| Below-minimum message says "press q" but `q` is unmapped | Map `q` to quit in the below-minimum state (or change the message to `Ctrl-C`) |
| `/sort` reports success without sorting; `/pretty`/`/diff` are advertised stubs | A command either performs the action or returns `Not available in this build`; no false success |
| Fuzzer compact renderers use `unreachable` for index 3 | Render a safe fallback; no `unreachable` on mutable UI state |
| 128 KiB frame buffer overflow terminates the app | Render into a bounded buffer; on overflow keep the previous frame and show `UI frame too large` |

The `FOCUS`-text removal and action-bar default are in §2 and §3. Everything in this
table is part of the visual acceptance gate.

---

## 6. Theme and color contract

### 6.1 Tokens

Use the semantic roles from Sub-Spec 106 §6 and the reference:

`bg`, `surface`, `surface_raised`, `surface_active`, `border`, `border_strong`,
`text`, `text_strong`, `muted`, `accent`, `accent_strong`, `selection`, `success`,
`warning`, `danger`, `info`, `method_get`, `method_post`, `syntax_key`,
`syntax_string`, `syntax_number`.

Rules:

- Components request roles; they never hardcode `\x1b[38;2;...` or hex values.
- The default dark theme matches the reference tokens.
- 256-color and 16-color quantization preserve contrast and textual meaning.
- Monochrome terminals still show status through text (`200`, `401`, `5xx`) and
  symbols.
- Config overrides live under `[ui.colors]` and `[ui.themes.NAME]`.

### 6.3 Runtime wiring

The Stage 300 renderer uses static truecolor constants and never reads
`ThemeManager`, so `:theme`, `:set ui.color_mode`, and `[ui.colors]` currently do
nothing visible. This sub-spec requires:

- `App` renders from the active palette/style table, not static constants.
- `:theme <name>` immediately re-renders with the new palette.
- `ui.color_mode = auto|truecolor|256|16|mono` selects the output quantization.
- `[ui.colors]` and `[ui.themes.NAME]` apply at startup and after SIGHUP reload.
- `NO_COLOR` and a non-color terminal fall back to mono while preserving text state.
- Startup and reload rebuild the theme manager from the loaded config; do not keep
  the default-config theme manager created before `main` loads the real config.
- Golden frames exist for truecolor, 256, 16, and mono.

### 6.2 Accessibility

- No red/green as the only difference; status text is always present.
- Focus is a border change, not only color.
- Selection has a visible cursor row.
- Box-drawing falls back to ASCII with `--ascii`.
- Minimum 80×24; below that, render the size message, not a broken layout.

---

## 7. Golden-frame tests

### 7.1 Harness

Add a render-to-buffer test harness that:

1. Constructs an `App` with deterministic fixture state (fixed session store, fixed
   clock, fixed size).
2. Renders a full frame into a buffer.
3. Compares against a checked-in golden snapshot.
4. Reports a readable diff with row/column and expected/actual cells.

Snapshots must include both plain text and attribute runs (color/bold/underline) so a
layout change or a token regression is caught.

### 7.2 Required snapshots

| Snapshot | Size | Config |
|---|---|---|
| Proxy default | 120×40 | action bar off, dark, truecolor |
| Proxy default | 100×30 | action bar off, dark, 256-color |
| Proxy default | 80×24 | action bar off, compact |
| Proxy with action bar | 120×40 | `ui.action_bar = true` |
| Proxy focused request | 120×40 | focus border, no `FOCUS` label |
| Proxy focused response | 120×40 | focus border |
| Repeater editing | 120×40 | dirty request, response present |
| Repeater compact | 80×24 | request visible, response hidden |
| Fuzzer draft | 120×40 | two positions, config fields |
| Fuzzer results | 120×40 | 100 results, selected row |
| Settings appearance | 120×40 | theme section |
| Dashboard traffic | 120×40 | fixture metrics |
| Help/Docs | 120×40 | after [507](507_docs_workspace.md) |
| ASCII fallback | 80×24 | `--ascii` |

### 7.3 Review rules

- A golden diff must be attached to the PR.
- A snapshot change requires a design-reference citation or a written justification.
- Do not blindly regenerate snapshots to make CI green.

---

## 8. Manual visual checklist

Run the app in a real terminal at 120×40 and compare side-by-side with the reference:

- [ ] Module bar tabs are consecutive and the active tab is unmistakable.
- [ ] Listener state reads `● LISTENING :8080`.
- [ ] No action row by default; `ui.action_bar = true` restores it.
- [ ] Pane borders are square and align on every row.
- [ ] Focused pane border is brighter; no `FOCUS` text by default.
- [ ] Proxy is 36/64 with Request over Response.
- [ ] Repeater is 50/50 with line numbers and syntax colors.
- [ ] Fuzzer has three regions and each config field appears once.
- [ ] Settings navigation changes the right pane.
- [ ] Dashboard has metrics and a host table.
- [ ] Telemetry fields match the reference order.
- [ ] Dock prompt and hint match; suggestions expand upward.
- [ ] Resize to 100×30 and 80×24; the compact layout is readable and does not overlap.
- [ ] Resize below 80×24; the size message appears.
- [ ] Switch themes; colors change but status text remains readable.

---

## 9. Definition of done

- [ ] `ui.action_bar` exists, defaults to `false`, and is honored at runtime.
- [ ] `ui.focus_style` exists and defaults to `border`.
- [ ] All pane frames and headers follow the reference geometry.
- [ ] Dashboard metrics and host table are real.
- [ ] Settings sections are selectable and mirror config honestly.
- [ ] Fuzzer payload fields render once; results columns match.
- [ ] Proxy Request/Response render real captured bytes and scroll in both axes.
- [ ] Response panes have line numbers; selection has a visible row cursor.
- [ ] Theme switching, `[ui.colors]`, and color modes work at runtime and after reload.
- [ ] No raw color escapes in view/components; semantic roles only.
- [ ] Oversized frames and safe Fuzzer fallbacks cannot terminate the app.
- [ ] Golden snapshots exist for the required sizes and configs and pass.
- [ ] Manual checklist is completed and attached to the PR.
- [ ] PRD/Sub-Spec 106 amendments from [500 §8](500_correction.md#8-amendments-to-existing-documents) are applied.
- [ ] `specs/STATUS.md` records the visual gate as passing.
