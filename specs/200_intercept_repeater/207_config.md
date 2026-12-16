# Sub-Spec 207: Configuration, Themes, and Transactional Reload

**Spec ID:** `207_config`  
**Parent:** [200_intercept_repeater.md](200_intercept_repeater.md)  
**Depends on:** `201_intercept_gate`, `204_repeater`, `205_command_mode`, `206_export`  
**Status:** Required for Stage 200

## 1. Objective

Load one predictable user configuration, validate every value, apply command-line precedence, expose semantic color tokens, and reload mutable settings atomically without leaving subsystems partially updated.

## 2. Required files

Create:

- `src/config/mod.zig`
- `src/config/model.zig`
- `src/config/toml.zig`
- `src/config/load.zig`
- `src/config/validate.zig`
- `src/config/reload.zig`
- `src/config/tests.zig`

Modify startup argument handling, signal integration, command dispatch, listener coordination, intercept-rule compilation, and TUI theme lookup. Do not add a TOML package dependency for Stage 200.

## 3. Path resolution and precedence

Resolve exactly one configuration path in this order:

1. `--config <path>` if provided;
2. `$XDG_CONFIG_HOME/charon/config.toml` when `XDG_CONFIG_HOME` is set to a nonempty absolute path;
3. `$HOME/.config/charon/config.toml` when `HOME` is set to a nonempty absolute path;
4. no path when neither variable is usable.

An explicit `--config` path that does not exist is an error. A default path that does not exist selects defaults without creating a file. A relative explicit path is resolved against the startup working directory and normalized lexically; do not follow a final symlink during validation.

Effective precedence is:

```text
compiled defaults < configuration file < command-line flags < successful runtime commands
```

On reload, re-read the file and then reapply the original command-line overrides. Successful runtime settings are not reapplied; reload intentionally replaces them with file/CLI values.

### 3.1 Exact command-line configuration flags

Stage 200 recognizes these configuration flags:

| Flag | Config field/value |
|---|---|
| `--config PATH` | configuration source path only |
| `--host HOST` | `proxy.host` |
| `--port N` | `proxy.port` |
| `--max-connections N` | `proxy.max_connections` |
| `--ca-cert PATH` | `tls.ca_cert_path` |
| `--ca-key PATH` | `tls.ca_key_path` |
| `--insecure-upstream` | `tls.upstream_verify=false` |
| `--intercept` | `intercept.enabled=true` |
| `--no-intercept` | `intercept.enabled=false` |

Each value-taking flag must have exactly one following argument. Reject a duplicate
flag, the simultaneous use of `--intercept` and `--no-intercept`, an unknown flag,
or a positional argument. `--help` prints usage and exits zero without loading
configuration; `--version` prints the build version and exits zero. A parse or
validation error prints one diagnostic to stderr and exits nonzero before opening a
listener or initializing the terminal.

## 4. Supported TOML subset

`toml.zig` implements only this grammar:

- blank lines and comments beginning with `#` outside strings;
- table headers `[name]` and `[name.child]`;
- array-of-table headers `[[intercept.rules]]` only;
- keys containing ASCII letters, digits, `_`, or `-`;
- basic double-quoted strings with escapes `\\`, `\"`, `\n`, `\r`, `\t`, and
  `\uXXXX`; combine an adjacent high-then-low surrogate escape into one scalar and
  reject isolated, reversed, or malformed surrogates;
- literal single-quoted strings with no escapes and no newline;
- base-10 unsigned integers without sign or separators;
- lowercase booleans `true` and `false`;
- arrays of homogeneous strings or unsigned integers, with optional trailing comma.

Whitespace around `=`, commas, brackets, and values is allowed. Each assignment occupies one physical line. Dotted assignment keys, multiline strings, floats, signed integers, dates, inline tables, heterogeneous arrays, Unicode bare keys, redefined keys, redefined tables, and every array-of-table path other than `intercept.rules` are errors.

The parser returns line and one-based Unicode column for all errors. An unknown table or key is an error, not a warning. No valid prefix may be applied after a later parse error.

## 5. Configuration model and defaults

`model.zig` must define these fields and no implicit environment-derived behavior:

```toml
[proxy]
host = "127.0.0.1"
port = 8080
max_connections = 1024
request_timeout_ms = 30000

[tls]
ca_cert_path = ""
ca_key_path = ""
upstream_verify = true

[intercept]
enabled = false
queue_depth = 100
held_timeout_ms = 120000

[history]
max_exchanges = 10000
max_request_bytes = 1048576
max_response_bytes = 10485760

[repeater]
max_tabs = 8
history_per_tab = 50
send_timeout_ms = 30000
follow_redirects = false

[ui]
theme = "default"
compact_width = 100
minimum_width = 60
minimum_height = 18

[ui.colors]
bg = "#101218"
panel = "#171a22"
border = "#3a4050"
border_focus = "#d19a66"
text = "#d8dee9"
text_muted = "#7f8799"
accent = "#d19a66"
success = "#98c379"
warning = "#e5c07b"
error = "#e06c75"
selection_bg = "#2b303b"
selection_text = "#ffffff"

[export]
default_format = "har"

[scope]
include = []
exclude = []
```

`[[intercept.rules]]` has keys `enabled`, `host`, `path`, `methods`, and `content_types`. Defaults are `true`, `"*"`, `".*"`, `[]`, and `[]`. Rule order is file order and first match wins. As required by Spec 201, an empty rule list is an implicit catch-all for every non-CONNECT request when interception is enabled.

## 6. Validation

Validate all fields before applying any:

- `proxy.host`: nonempty IP literal or hostname, at most 253 bytes;
- `proxy.port`: `1..65535`;
- `proxy.max_connections`: `1..65535`;
- `proxy.request_timeout_ms` and `repeater.send_timeout_ms`: `100..600000` ms;
- `intercept.held_timeout_ms`: `0` to disable, otherwise `1000..3600000` ms;
- `intercept.queue_depth`: `1..1024`;
- `history.max_exchanges`: `1..65536`;
- request byte limit: `4096..16777216`;
- response byte limit: `4096..67108864` and not smaller than request limit;
- `repeater.max_tabs`: `1..32`;
- `repeater.history_per_tab`: `1..50`;
- `ui.compact_width`: `80..400`;
- `ui.minimum_width`: `40..ui.compact_width`;
- `ui.minimum_height`: `12..100`;
- `ui.theme`: exactly `default` in Stage 200;
- `export.default_format`: exactly `har` or `jsonl`;
- scope patterns: host-glob grammar from Spec 201, maximum 256 entries per list;
- intercept rules: grammar and compilation from Spec 201, maximum 256 rules;
- paths: at most 4096 bytes and no embedded NUL;
- colors: exactly `#RRGGBB`, ASCII hexadecimal, converted to 24-bit RGB.

Reject a CA certificate path without a key path or a key path without a certificate path. When both are nonempty, require readable regular files during startup; never print key contents.

Every validation diagnostic contains the full dotted key and rejected value, except secret/key contents.

## 7. Semantic theme contract

TUI code may request only these tokens:

```zig
pub const ColorToken = enum {
    bg, panel, border, border_focus, text, text_muted, accent,
    success, warning, error_color, selection_bg, selection_text,
};
```

Widgets must not embed RGB values. The default theme is the values in Section 5. Terminals without true color use a deterministic nearest-color mapping to the ANSI 256 palette; terminals without 256 colors use this fixed mapping: background/panel/selection background to black, text/selection text to white, border/text muted to bright black, accent/warning to yellow, success to green, and error to red.

`:theme default` restores the compiled defaults. Any other name returns `Unknown theme` in Stage 200 because named external theme files are out of scope. `:set ui.colors.<token> <#RRGGBB>` updates one token after validation.

## 8. Runtime mutation

`:set` accepts only the dotted scalar keys listed in Section 5; it does not accept tables, arrays, or `intercept.rules`. Values use TOML scalar syntax. The following convenience commands update the same typed candidate configuration:

- `:port N` updates `proxy.port`;
- `/intercept` updates `intercept.enabled`;
- `/redirects` updates `repeater.follow_redirects`;
- `:filter EXPR` updates the runtime capture filter outside this file model;
- `:scope add/remove` updates ordered runtime scope lists.

Runtime mutation uses the same validator and transactional apply path as reload. It is process-local and does not edit `config.toml`. `:write` exports sessions under Spec 206; it never writes configuration.

## 9. Reload trigger and transaction

On POSIX, install a `SIGHUP` handler that performs only an atomic flag store. It must not allocate, log, lock, parse, or call application code. The main loop observes and clears the flag, then starts reload. Non-POSIX builds expose an internal `requestReload()` used by tests; no signal behavior is required.

Reload executes in this order:

1. parse into a new owned Config;
2. apply original CLI overrides;
3. validate all values;
4. precompile every host glob, POSIX ERE, filter, scope matcher, and color conversion;
5. reject if the new session capacity is below the current session count, new intercept queue depth is below the held count, new Repeater tab limit is below the active tab count, or new per-tab history limit is below any current history count;
6. when listener address changes, create and bind the replacement listener while the old listener remains active;
7. create any replacement TLS resources;
8. swap the complete config and precompiled resources into the application;
9. register the replacement listener, stop accepting on the old listener, then close the old listener;
10. deinitialize old resources.

If steps 1–7 fail, destroy the candidate and leave all live state unchanged. Steps 8–10 form one main-loop operation with no fallible allocation. Capacity decreases never evict live state automatically.

Existing connections, held requests, and in-flight Repeater sends retain the timeout/TLS/rule snapshot with which they began. New operations use the new configuration.

`tls.ca_cert_path` and `tls.ca_key_path` are startup-only. A reload or runtime command that changes either returns `CA path changes require restart` and applies nothing. `proxy.max_connections` may change only when it is not below current connections.

## 10. Security and file handling

If Charon creates `$XDG_CONFIG_HOME/charon` or `$HOME/.config/charon` in a future write flow, mode must be `0700`; config files must be `0600`. Stage 200 does not create or rewrite config files.

Reject a config file that is not a regular file or whose final path is a symlink. On POSIX, warn but continue when group or other permission bits are nonzero. Diagnostics may include path, line, column, and key but not CA private-key contents.

## 11. Tests and acceptance criteria

Tests must cover every accepted TOML construct, every rejected construct, duplicate and unknown keys, Unicode columns, defaults, environment path choice, precedence, every validation boundary, rule ordering, color fallback, and full deinitialization.

Fault-injection tests must fail each reload step and prove the active config, listener, compiled rules, theme, and TLS resources remain unchanged. Test successful listener replacement while an old connection stays alive, capacity-shrink rejection, SIGHUP flag coalescing, startup-only CA rejection, and original CLI override reapplication.


This spec is complete only when invalid configuration is never partially applied, widgets contain no hard-coded colors, a listener rebind cannot create an acceptance gap, and all tests pass under `zig build test`.
