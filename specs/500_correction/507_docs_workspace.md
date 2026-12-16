# Sub-Spec 507 — Docs Workspace

**Spec ID:** `507_docs_workspace`  
**Parent:** [Stage 500](500_correction.md)  
**Deliverable:** 500-07  
**Status:** Required  
**Depends on:** [503](503_design_fidelity.md), [504](504_command_dock.md)  
**Target files:** `src/help/*`, `src/tui/views/help.zig`, `src/tui/views/docs.zig` (new), `src/tui/tab_bar.zig`, `src/tui/app.zig`, `src/tui/command_registry.zig`, `src/tui/action.zig`, `docs/*`, `tools/check_docs.zig`, `build.zig`

---

## 1. Objective

Give Charon a real in-app documentation browser. `:docs` must open a **new tab** with
the docs for Charon, not a small overlay and not a dead command. The browser should be
usable over SSH, searchable, and generated from the same files a human reads on disk.

At the end of this sub-spec:

- `:docs` opens the Docs workspace (tab `6`).
- `:docs <topic>` opens a specific topic.
- `:docs close` closes it and returns to the previous workspace.
- The topic list includes quick start, install/CA, proxy, intercept, repeater, fuzzer,
  command dock, keybindings, config, export, security, troubleshooting, and the
  recovery plan.
- `:help` remains a quick overlay for the current context, and links to the Docs tab.
- `zig build check-docs` verifies that every command, flag, and help topic is documented.

---

## 2. Product behavior

### 2.1 Opening and closing

| Command | Behavior |
|---|---|
| `:docs` | Open the Docs tab at the index (or focus it if already open) |
| `:docs <topic>` | Open the Docs tab at the exact canonical topic; aliases resolve |
| `:docs close` | Close the Docs tab, restore the previous workspace and focus |
| `6` | Select the Docs tab when it is open; otherwise show `Docs is not open — use :docs` |
| `q` / `Esc` in Docs | Close the tab (with the same restore behavior) |
| `:help` | Open the quick overlay; pressing `Enter` or `/docs` opens the full Docs tab |

The Docs tab is appended after Settings:

```
CHARON │ 1 Dashboard │ 2 Proxy │ 3 Repeater 1 │ 4 Fuzzer │ 5 Settings │ 6 Docs │ ● LISTENING :8080
```

When Docs is closed, the module bar returns to the five-tab layout. The tab is not a
sixth permanent workspace; it is an on-demand reading surface.

### 2.2 Layout

Preferred (≥ 100 columns):

```
┌ DOCS ─ index ─────────────────────────────────────────────── [Esc] close  [j/k] scroll ┐
│ TOPICS                  │ Charon Documentation                                      │
│ ▸ index                 │                                                           │
│   quick-start           │ Welcome to Charon.                                        │
│   install-ca            │                                                           │
│   proxy                 │ Charon is a terminal HTTP/HTTPS intercepting proxy...     │
│   intercept             │                                                           │
│   repeater              │ Quick start                                               │
│   fuzzer                │   1. Start Charon                                         │
│   commands              │   2. Point your client at 127.0.0.1:8080                  │
│   keys                  │   3. Capture a request                                    │
│   config                │                                                           │
│   troubleshooting       │                                                           │
│   recovery              │                                                           │
└─────────────────────────────────────────────────────────────────────────────────────────┘
```

Compact (< 100 columns): one pane at a time. `Tab` toggles Topics/Content; the header
shows the current topic and a `[Tab] topics` hint.

### 2.3 Navigation

| Key | Behavior |
|---|---|
| `j` / `k`, arrows | Scroll content |
| `gg` / `G` | Top / bottom |
| `Ctrl-d` / `Ctrl-u` | Half page |
| `Tab` / `Shift-Tab` | Switch Topics/Content focus |
| `Enter` | Follow link / open selected topic |
| `Backspace` | Back to previous topic |
| `[` / `]` | Previous / next topic in canonical order |
| `/` | Search topics and content (uses the dock; results are a topic list) |
| `n` / `N` | Next / previous search match |
| `y` | Yank the current code block/selection |
| `Esc` / `q` | Close Docs tab |
| `:docs <topic>` | Jump directly |

Links:

- Internal links use `docs://topic` or a `topic:` scheme; render them as visible text
  plus a follow action.
- External links are shown as plain text URLs (no browser launch in the TUI).
- Code blocks are selectable/yankable with OSC 52.

---

## 3. Content pipeline

### 3.1 Sources

There are two content layers:

1. **Quick help topics** — `src/help/topics.zig`, already used by `:help`. These remain
   short, context-specific pages.
2. **Long-form docs** — Markdown files under `docs/` and the recovery guide
   `specs/human.md`.

The Docs tab must show both. A topic can be a short help page or a long-form document.

### 3.2 Build-time embedding

The binary must remain a single artifact; do not require a docs directory at runtime.

Add a build step that generates `src/docs_generated.zig` from:

- `docs/*.md` (quick start, install, config, security, troubleshooting)
- `specs/human.md` (the human guide)
- `specs/500_correction/*.md` and `specs/600_agent_mode/*.md` (the recovery plan)
- `src/help/topics.zig` (short topics)

Generated shape:

```zig
pub const Doc = struct {
    slug: []const u8,
    title: []const u8,
    source_path: []const u8,
    body: []const u8,
};
pub const DOCS: []const Doc = &.{ ... };
```

If generated code is undesirable, `@embedFile` each file from a small manifest is
acceptable. The build must fail with a readable error if a manifest entry is missing.

### 3.3 Markdown subset

Implement a deliberately small renderer:

- ATX headings (`#`, `##`, `###`)
- paragraphs and hard line breaks
- unordered/ordered lists
- fenced code blocks (no syntax execution; optional highlighting)
- inline code
- bold/italic (optional; may render literally if not implemented)
- links (`[text](target)`, `target` starting with `docs:` or a local `.md` path)
- blockquotes and horizontal rules

Do not implement HTML, raw ANSI, images, tables, or arbitrary escape sequences in the
first version. Any unknown syntax renders literally. **Never pass untrusted escape
bytes to the terminal.**

### 3.4 Topic registry

Add a canonical list with stable slugs:

```
index
quick-start
install-ca
proxy
intercept
repeater
fuzzer
commands
keys
config
export
security
troubleshooting
recovery
human-guide
```

Aliases may point to the same slug (`start`, `setup`, `ca`, `keys`, `help`). The
existing `src/help/topics.zig` names remain valid for `:help`; the Docs registry can
map them to long-form pages.

### 3.5 Generated topic content

At minimum, write these docs:

| Slug | Contents |
|---|---|
| `quick-start` | Build, run, proxy a curl request, capture it |
| `install-ca` | Where the CA lives, Linux/macOS/Firefox install, fingerprint verification |
| `proxy` | History/request/response, filters, scope, export |
| `intercept` | Toggle, hold, edit, forward/drop, reset semantics |
| `repeater` | Tabs, editing, send gestures, history |
| `fuzzer` | Positions, payloads, Sniper/Battering Ram, results |
| `commands` | Every `/` and `:` command with usage |
| `keys` | Context-sensitive keymap, including the send gesture matrix |
| `config` | Full `config.toml` reference with defaults |
| `export` | HAR/JSONL, paths, determinism |
| `security` | MITM warning, CA protection, scope, logging |
| `troubleshooting` | Wrong Zig, missing docs, terminal send, CA trust, build doctor |
| `recovery` | Stage 500/600 status and what is real |
| `human-guide` | `specs/human.md` |

`specs/human.md` is the narrative guide; the Docs tab is its browsable form.

---

## 4. Commands and registry

Extend the typed action registry:

```text
:docs
:docs <topic>
:docs close
```

`ActionId.docs_open`, `docs_open_topic`, `docs_close`.

- `:docs` is a global command, available everywhere.
- `:docs <unknown>` returns `Unknown docs topic: <name>` and keeps the current page.
- `:docs close` is idempotent.
- The action is parsed by the existing command parser; no I/O in the parser.
- The Docs tab is not a confirmation action.

`check-docs` must verify:

- every registry command appears in `docs/commands.md` or the relevant topic;
- every CLI flag appears in `docs/config.md` or `docs/quick-start.md`;
- every `:docs` slug exists;
- every internal link resolves;
- every help topic has a mapped Docs page or an explicit `short-only` exemption;
- no raw ANSI/control bytes in doc sources.

---

## 5. Tests

### 5.1 Unit

- Markdown renderer: headings, lists, code fences, inline code, links, unknown syntax.
- No control bytes reach the writer; a doc containing `\x1b[31m` renders literally.
- Topic resolution: exact, alias, unknown, close, idempotent close.
- Search: case-insensitive, match count, n/N wrap.
- Regression: `:docs` is no longer "Unknown command".

### 5.2 PTY/golden

- Open `:docs` from Proxy; assert tab `6 Docs`, index content, focus in Topics.
- `j` moves the topic selection; `Enter` opens; `Backspace` returns.
- `Tab` switches to content; `j` scrolls content; `Tab` returns.
- `/` search finds `ctrl+enter`; `n` jumps to the next match.
- `:docs keys` opens the keys page directly.
- `:docs close` restores the previous workspace and focus.
- Resize to 80×24; compact one-pane layout works.
- `:help` still opens the overlay; Enter opens the Docs tab.

### 5.3 Content checks

- `zig build check-docs` passes.
- All doc links resolve.
- `docs/human-guide` renders `specs/human.md` without breaking tables/code fences.
- The docs are readable at 80×24 with wrapping.

---

## 6. Definition of done

- [ ] `:docs`, `:docs <topic>`, and `:docs close` work.
- [ ] Docs opens as a real tab (`6 Docs`), not an overlay.
- [ ] Topics, content, search, links, and back navigation work.
- [ ] Long-form docs + `specs/human.md` are embedded at build time.
- [ ] Markdown subset is safe: no ANSI/control bytes, no HTML, no arbitrary links.
- [ ] `:help` remains a quick overlay and links to Docs.
- [ ] `check-docs` covers commands, flags, topics, and links.
- [ ] PTY/golden tests pass at 120×40 and 80×24.
- [ ] `STATUS.md` records BUG-14 as fixed with evidence.
