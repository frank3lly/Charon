# Sub-Spec 205: Command Dock and Action Registry

**Spec ID:** `205_command_mode`  
**Parent:** [200_intercept_repeater.md](200_intercept_repeater.md)  
**Depends on:** `201_intercept_gate`, `204_repeater`  
**Status:** Required for Stage 200

## 1. Objective

Implement one typed action registry shared by the action bar, keyboard shortcuts, `/` contextual commands, and `:` global commands. Parsing must not perform I/O or mutate application state.

## 2. Required files

Create:

- `src/tui/action.zig`
- `src/tui/command.zig`
- `src/tui/command_parser.zig`
- `src/tui/command_registry.zig`
- `src/tui/command_history.zig`
- `src/tui/command_tests.zig`

Modify the input dispatcher, command-dock widget, action-bar widget, application reducer, and root exports. Remove duplicate string-to-action switches after migration.

## 3. Fixed limits

```zig
pub const max_command_bytes: usize = 512;
pub const max_history_entries: usize = 100;
pub const max_suggestions: usize = 8;
pub const max_tokens: usize = 16;
```

The command buffer must always contain valid UTF-8. Reject an insertion that would exceed 512 bytes without changing the buffer. History is process-local and ordered oldest to newest; entry 101 evicts the oldest.

## 4. Typed actions

Define `ActionId` with exactly these Stage 200 values:

```zig
pub const ActionId = enum {
    workspace_dashboard, workspace_proxy, workspace_repeater,
    workspace_fuzzer, workspace_settings, focus_next_pane,
    intercept_toggle, intercept_forward, intercept_drop, intercept_forward_all,
    intercept_edit, intercept_previous, intercept_next,
    proxy_open_repeater, proxy_find, proxy_filter, proxy_scope,
    repeater_send, repeater_new, repeater_history, repeater_pretty,
    repeater_diff, repeater_redirects, repeater_previous, repeater_next,
    repeater_close,
    app_quit, export_write, config_set, global_filter,
    scope_add, scope_remove, scope_list, sessions_clear,
    proxy_port, theme_select, export_har, export_jsonl,
    help, ca_install, ca_regen,
};
```

Each registry entry contains ID, sigil, canonical name, usage text, summary, argument schema, availability predicate, and optional shortcut label. There is exactly one registry entry per accepted command spelling. Aliases point to the same ActionId.

The action bar queries this registry and shows only actions whose availability predicate is true in the active workspace and mode. Clicking, pressing the displayed shortcut, or executing its command creates the same typed `ActionRequest`.

## 5. Command syntax

Commands begin with `/` or `:`. `/` commands are contextual; `:` commands are global. Parsing follows these rules exactly:

1. Ignore leading and trailing Unicode whitespace.
2. The first non-whitespace byte must be `/` or `:`.
3. A command name contains ASCII letters, digits, `_`, or `-`; matching is ASCII case-insensitive.
4. One or more Unicode whitespace characters separate tokens.
5. Unquoted tokens end at whitespace.
6. Single-quoted text treats every byte except `'` literally; no escapes are recognized.
7. Double-quoted text accepts `\\`, `\"`, `\n`, `\r`, and `\t`. Any other escape is an error.
8. In an unquoted token, backslash escapes the immediately following UTF-8 codepoint. A final backslash is an error.
9. Adjacent quoted and unquoted fragments form one token: `ab" cd"` is `ab cd`.
10. Empty quoted strings produce an empty token.
11. More than 16 tokens, invalid UTF-8, unmatched quotes, an invalid escape, or an unknown command is a typed parse error.

Every parse error includes a zero-based byte offset and a stable human-readable message. The rendered caret is placed under that byte after accounting for the sigil.

## 6. Exact command registry

The following commands are mandatory. Brackets denote optional syntax and are not typed literally.

| Command | Arguments | Availability | Action |
|---|---:|---|---|
| `/intercept` | none | Proxy | toggle interception |
| `/forward` | none | held request selected | forward selected |
| `/drop` | none | held request selected | drop selected |
| `/forward-all` | none | held queue nonempty | forward FIFO queue |
| `/edit` | none | editable held request selected | enter Insert mode |
| `/previous` | none | held queue nonempty | select previous held request, wrapping |
| `/next` | none | held queue nonempty | select next held request, wrapping |
| `/repeater` | none | captured request selected | clone to Repeater |
| `/find <query>` | exactly 1 | Proxy or Repeater | set active-pane search |
| `/filter <expr>` | exactly 1 | Proxy | set Proxy filter |
| `/scope` | none | Proxy | toggle in-scope-only view |
| `/send` | none | Repeater | send selected instance |
| `/new` | none | Repeater | create empty instance |
| `/history` | none | Repeater | toggle instance history |
| `/pretty` | none | Repeater response | toggle raw/pretty display |
| `/diff` | none | Repeater with 2+ successful sends | compare latest two responses |
| `/redirects` | none | Repeater | toggle future redirect preference only |
| `:q`, `:quit` | none | global | request application exit |
| `:w [path]`, `:write [path]` | 0 or 1 | global | write using configured format |
| `:set <key> <value>` | exactly 2 | global | validate and set runtime config |
| `:filter <expr>` | exactly 1 | global | set shared capture filter |
| `:scope add <pattern>` | exactly 2 after `scope` | global | add scope pattern |
| `:scope remove <pattern>` | exactly 2 after `scope` | global | remove exact scope pattern |
| `:scope list` | exactly 1 after `scope` | global | display ordered scope list |
| `:clear` | none | global | clear stored sessions after confirmation |
| `:port <1..65535>` | exactly 1 | global | rebind proxy listener transactionally |
| `:theme <name>` | exactly 1 | global | select loaded theme |
| `:export har <path>` | exactly 2 after `export` | global | HAR export |
| `:export jsonl <path>` | exactly 2 after `export` | global | JSONL export |
| `:help [topic]` | 0 or 1 | global | show help |
| `:ca install` | exactly 1 after `ca` | global | display platform install procedure |
| `:ca regen` | exactly 1 after `ca` | global | regenerate CA after confirmation |

In Stage 200, `/pretty`, `/diff`, `:ca install`, and accepted `:ca regen` dispatch
directly to the typed error `Not available in this build`; they must not change
state. `/redirects` updates and displays the preference, but the Repeater client
does not follow redirects in Stage 200.

Wrong arity returns the registry usage text. Numeric parsing rejects signs, separators, trailing text, and overflow. Paths and expressions containing spaces must be quoted.

## 7. Dock modes and input

- `/` in Normal mode opens the dock with `/` and contextual suggestions.
- `:` in Normal mode opens it with `:` and global suggestions.
- Text insertion and deletion operate on UTF-8 codepoint boundaries.
- `Left`/`Right`, `Home`/`End`, `Backspace`, and `Delete` edit the buffer.
- `Esc` closes the dock without dispatch.
- `Enter` parses and dispatches; a successful command is added to history and closes the dock. A parse or validation failure keeps the dock open.
- `Up`/`Down` navigate entries matching the current sigil. Moving past the newest restores the draft present when history navigation began.
- `Tab` accepts the selected suggestion. If multiple candidates remain, it inserts their longest common byte prefix and keeps suggestions open.
- `Shift+Tab` cycles suggestions backward; `Tab` cycles forward after the common prefix is exhausted.

Suggestions are case-insensitive prefix matches against command names and aliases, filtered by sigil and availability, ordered first by canonical registry order and then by alias order, and capped at 8. Do not fuzzy-match.

## 8. Parse/execute boundary

The parser returns only:

```zig
pub const ActionRequest = struct {
    id: ActionId,
    args: []const []const u8,
};
```

The returned arguments borrow command-buffer memory and are valid only until the next buffer mutation. The application reducer must copy any argument retained beyond dispatch.

The reducer returns:

```zig
pub const CommandResult = union(enum) {
    ok: []const u8,
    needs_confirmation: Confirmation,
    err: Diagnostic,
};
```

The parser must never open files, change configuration, touch sockets, clear data, or call an action callback.

## 9. Confirmation state

Only one modal confirmation may exist. It stores the fully owned pending action and exact prompt. `y` or `Y` accepts; every other key except resize cancels. Resize redraws without resolving it.

Confirmation is mandatory for:

- `:clear`: `Clear all captured sessions? [y/N]`
- `:ca regen`: `Regenerate the interception CA? [y/N]`
- quitting with dirty Repeater tabs: `Quit and discard unsent edits? [y/N]`
- closing/replacing dirty or active Repeater state as specified in Spec 204.

No destructive action runs before acceptance.

## 10. Tests and acceptance criteria

Tests must cover every lexer rule, byte-offset error, command alias, arity, availability predicate, numeric boundary, quoting form, history eviction/draft restoration, autocomplete ordering/common prefix, 512-byte limit, and confirmation branch.

For every action visible in the action bar, assert that command, shortcut, and click dispatch identical ActionId and arguments. Assert unavailable commands never appear in suggestions. Assert the parser performs no allocations after its caller supplies a fixed token scratch buffer, except when unescaping requires owned scratch storage supplied by that caller.

This spec is complete when there is one registry, one reducer entry point, no duplicate command switch, and all tests pass under `zig build test`.
