# Sub-Spec 311: Built-In Help, Man Page, Shutdown, and Release Gates

**Spec ID:** `311_documentation_resilience`  
**Parent:** [300_fuzzer_polish.md](300_fuzzer_polish.md)  
**Depends on:** Specs 301–310  
**Target Zig:** `0.14.0`

## 1. Objective

Make Stage 300 self-documenting and operationally resilient: one help source, exact
CLI/man output, terminal restoration, ordered service teardown, fault-injection tests,
and measurable release gates.

## 2. Required files

Create:

- `src/help/mod.zig`
- `src/help/topics.zig`
- `src/tui/views/help.zig`
- `src/shutdown.zig`
- `docs/charon.1`
- `tests/integration/shutdown.zig`
- `tests/integration/stage300.zig`
- `bench/stage300.zig`

Modify command registry, CLI usage, application signal handling, build/install steps,
and CI workflow.

## 3. Single help source

```zig
pub const HelpTopic = struct {
    name: []const u8,
    aliases: []const []const u8,
    title: []const u8,
    summary: []const u8,
    body: []const u8,
};
```

Define these canonical topics in this order:

```text
index proxy intercept repeater fuzzer payloads results visual commands
filter scope themes decompression config export clipboard keys security
```

Names/aliases are ASCII lowercase, unique, and static. Body is UTF-8 plain text with
headings beginning `# `, bullet lines beginning `- `, and literal command examples
indented four spaces. No Markdown links, ANSI bytes, tabs, or line over 100 bytes.

The command registry remains the source for command name, usage, summary, availability,
and shortcut. Help topics reference registry ActionId; they must not duplicate usage
strings. A compile/test-time validator rejects a documented missing action or an
undocumented public command.

## 4. `:help` view

- `:help` opens index.
- `:help TOPIC` resolves exact canonical name then alias; no prefix/fuzzy matching.
- Unknown returns `Unknown help topic: TOPIC` and keeps prior view.
- Help is a modal workspace overlay; underlying workspace/model remains unchanged.
- `j/k`, arrows, PageUp/PageDown, `g/G` scroll; `/find QUERY` uses shared search;
  `Esc` returns to underlying workspace and restores its pane focus.
- Width wraps at available display cells without breaking UTF-8 or command tokens.
- Compact and full shell retain module/action/telemetry/dock; action label is `HELP`.

Help text is safely rendered through the same control-byte escaping path as HTTP.

## 5. Exact CLI help contract

`charon --help` writes usage to stdout and exits 0 before config, terminal, listener,
or worker initialization. It includes, in order:

```text
Usage: charon [options]

Local terminal HTTP/HTTPS inspection and resilience testing tool.

Options:
  --config PATH
  --host HOST
  --port PORT
  --max-connections N
  --ca-cert PATH
  --ca-key PATH
  --insecure-upstream
  --intercept
  --no-intercept
  -h, --help
  -V, --version
```

Each line adds its registry/config-derived description, wrapped to 80 columns. Short
flags exist only for help/version. `--version` writes `charon MAJOR.MINOR.PATCH\n`.
Unknown/duplicate/missing/invalid options write one diagnostic plus
`Try 'charon --help'.` to stderr and exit 2.

## 6. Man page

`docs/charon.1` is mdoc or man(7) source with sections NAME, SYNOPSIS, DESCRIPTION,
OPTIONS, WORKSPACES, COMMANDS, FUZZER, CONFIGURATION, FILES, ENVIRONMENT, SECURITY,
EXIT STATUS, EXAMPLES, SEE ALSO, AUTHORS. It documents Stage-300 behavior only and
explicitly states Pitchfork, Cluster Bomb, automatic redirects, import, and plugins
are not available.

`zig build install` installs it as `share/man/man1/charon.1`; Windows install skips the
man page. Add `zig build check-docs`: generate canonical CLI options/commands/topics
to memory and assert each appears in man page. The checked-in man page remains
reviewable and is not rewritten during normal build.

## 7. Signal and shutdown state machine

```zig
pub const ShutdownReason = enum { user_quit, sigint, sigterm, fatal_error };
pub const ShutdownPhase = enum {
    running, requested, stop_accepting, stop_producers, join_workers,
    flush_outputs, restore_terminal, complete,
};
```

SIGINT/SIGTERM handlers only release-store a signal number into an atomic and write one
byte to the existing nonblocking signal wake pipe. Ignore pipe WouldBlock. They do not
allocate, lock, log, close, call deinit, or touch widgets. Second signal while shutdown
is requested sets a force flag; it does not call `_exit` from handler.

The coordination thread owns transitions:

```text
running -> requested -> stop_accepting -> stop_producers -> join_workers
        -> flush_outputs -> restore_terminal -> complete
```

Exact order:

1. reject new commands except help/status and render `WAIT Shutting down`;
2. unregister/close proxy listener; existing proxy connections get up to 2 seconds;
3. request Fuzzer cancellation, cancel wordlist indexing/sorts/decompression/export,
   close their producer queues, and wake every pipe/condition;
4. close remaining proxy connections after deadline;
5. join Fuzzer producer, workers, ResultService, wordlist indexer, decompressor,
   exporter, resolver, in that order when present;
6. drain/deinitialize completion rings and remove ephemeral result/index files;
7. sync/close durable successful exports; delete only unpublished temp exports;
8. deinitialize app/session/config/theme/help/network resources;
9. write final ANSI reset, show cursor, leave alternate screen, and restore original
   termios through checked best-effort calls;
10. close signal pipe and return exit code.

Exit code is 0 for user quit/SIGINT/SIGTERM after clean teardown, 1 for fatal runtime
error or teardown failure, and 2 for CLI/config error. On second signal, connection
grace becomes zero but steps 3–10 still run.

Terminal restoration is installed with `defer` immediately after each successful raw-
mode/alternate-screen transition. Partial initialization tracks explicit booleans so
cleanup never assumes a later step succeeded.

## 8. Error and diagnostic rules

- Every public Stage-300 operation returns a named narrow error set documented by its
  subsystem; only the application boundary converts to text/exit status.
- Never use `catch {}`, `catch 0`, `catch null`, `unreachable` for external input, or
  `@panic` for allocation/network/file/config errors.
- Deinit functions do not allocate and are safe after documented partial init state;
  they are not generally callable twice unless explicitly stated.
- Diagnostics contain subsystem, operation, stable error name, and safe context. Do
  not include CA keys, Authorization/Cookie values, complete payloads, clipboard data,
  or response bodies.
- Worker fatal errors are delivered as owned messages; workers never print directly.

## 9. Release test matrix

Required CI jobs:

1. Linux x86_64 Debug `zig build test`.
2. Linux x86_64 ReleaseSafe `zig build test` plus 2,000,000-result scale test.
3. macOS x86_64 or arm64 Debug `zig build test`.
4. Linux ReleaseSafe deterministic fuzz-smoke job with 100,000 generated inputs for
   parsers, marker compiler, highlighters, decompressor wrappers, queues, and result
   decoder; every seed is printed on failure.
5. Cross-compile executable for the other macOS architecture.
6. `zig build check-docs` and forbidden-pattern scan.

Forbidden production patterns scan Stage-300 modules for silent catches, detached
threads, raw ANSI/RGB in widgets, unbounded `readToEndAlloc`, blocking socket calls on
coordination thread, and external clipboard/decompression commands.

## 10. Performance and memory gates

ReleaseSafe benchmarks on documented reference hardware record, without silently
relaxing:

- first interactive frame under 100 ms excluding first-run CA generation;
- idle redraw allocation count zero after warmup;
- Fuzzer scheduler sustains at least 5,000 synthetic no-network jobs/s with delay 0;
- Proxy event-loop latency p99 under 10 ms during a 64-worker synthetic attack;
- wordlist indexing resident working buffer <= 256 KiB excluding OS page cache;
- UI result model <= 4 MiB for ten million synthetic results;
- no live heap allocations after full shutdown under `std.testing.allocator` tests.

Benchmarks fail only when a machine-specific baseline file checked into CI is exceeded
by 20%; raw PRD aspirational targets are still printed for visibility.

## 11. End-to-end acceptance scenario

The automated test must:

1. start local HTTP and HTTPS fixture servers;
2. capture one login request through Proxy;
3. open Fuzzer, mark two positions, install three payloads;
4. run Sniper and assert six upstream requests/results;
5. run Battering Ram and assert three;
6. pause/resume a delayed attack and prove no start during pause;
7. cancel with active workers and prove every thread joins;
8. sort/scroll result pages;
9. filter history and verify scope bypass including non-MITM CONNECT;
10. display gzip/deflate/Brotli fixtures without wire mutation;
11. switch all themes/color modes, use Visual yank capture, and open every help topic;
12. send SIGTERM during an active attack and assert terminal reset, temp cleanup, and
    exit 0.

This spec is complete when help/man/registry remain synchronized, all partial-init and
active-work shutdown paths are leak-free and joinable, release gates run in CI, and
all Stage-300 tests pass.
