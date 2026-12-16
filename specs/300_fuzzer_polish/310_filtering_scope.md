# Sub-Spec 310: History Filtering and Capture Scope

**Spec ID:** `310_filtering_scope`  
**Parent:** [300_fuzzer_polish.md](300_fuzzer_polish.md)  
**Depends on:** Stage-200 SessionStore, host glob, POSIX ERE, commands, configuration  
**Target Zig:** `0.14.0`

## 1. Objective

Implement two deliberately separate systems: a non-destructive predicate over already
captured Proxy history, and a pre-capture include/exclude scope that prevents new
out-of-scope traffic from entering SessionStore.

## 2. Required files

Create:

- `src/filter/mod.zig`
- `src/filter/parser.zig`
- `src/filter/predicate.zig`
- `src/filter/tests.zig`
- `src/scope/mod.zig`
- `src/scope/model.zig`
- `src/scope/tests.zig`

Modify Proxy history view/model, command registry, configuration transaction, and the
proxy gate before exchange-ID allocation.

## 3. Filter grammar

```zig
pub const FilterField = enum {
    host, method, status, content_type, path, error_state,
};
pub const FilterOp = enum { equal, not_equal, regex_match, regex_not_match };
pub const FilterTerm = struct {
    field: FilterField,
    op: FilterOp,
    value: FilterValue,
};
pub const CompiledFilter = struct {
    allocator: std.mem.Allocator,
    terms: []FilterTerm,
    source: []u8,
};
pub const FilterError = error {
    EmptyExpression, UnknownField, MissingOperator, MissingValue,
    InvalidOperator, InvalidStatus, InvalidMethod, InvalidMime,
    InvalidRegex, TooManyTerms, ExpressionTooLong,
} || std.mem.Allocator.Error;
```

Stage 300 changes command arguments to retain source locations:

```zig
pub const LocatedArg = struct {
    bytes: []const u8,
    start_byte: u16,
};
```

The Stage-200 command lexer still removes quotes/unescapes bytes, but now returns one
LocatedArg per token. Every existing command ignores start_byte except diagnostics.
Filter parser receives the remaining LocatedArg slice and never re-splits an argument,
so a quoted VALUE may contain whitespace.

Combined decoded argument length is 1–2048 bytes and maximum terms is 16. Every
LocatedArg is one term:

```text
FIELD OP VALUE
```

with no whitespace between FIELD and OP; decoded VALUE may contain whitespace. OP is exactly `=`, `!=`, `~`, or
`!~`. FIELD names are ASCII lowercase names in FilterField; matching field names is
ASCII case-insensitive. VALUE uses Stage-200 command quoting/escape rules when spaces
are needed. Empty values are forbidden. Multiple terms are logical AND in source
order. There is no OR or parentheses in Stage 300.

Errors include zero-based byte offset, term index, and stable message. Parse and
compile all terms into a candidate; failure leaves the active filter unchanged.

## 4. Field semantics

- `host`: `=`/`!=` use the exact Stage-200 host glob grammar against ASCII-lowercase
  normalized host without port. `~`/`!~` use POSIX ERE against that host.
- `method`: only `=`/`!=`; value is one RFC tchar token, ASCII case-insensitive.
- `status`: only `=`/`!=`; value is either one integer in `100..599` or inclusive
  `LOW..HIGH` with both in that range and LOW<=HIGH.
- `content_type`: only `=`/`!=`. Normalize captured MIME before semicolon. Values
  `json`, `xml`, `html`, and `form` map respectively to the media-type sets in Spec
  307; any other value must be a syntactically valid lowercase `type/subtype` and
  compares exactly.
- `path`: `=`/`!=` compare exact origin-form path including query; `~`/`!~` compile
  POSIX ERE and match that full value.
- `error_state`: only `=`/`!=`; value is `true` or `false` and tests terminal capture
  error presence.

For missing response status/content type, positive equality/range/regex is false and
negative comparison is true. Missing request host/path/method makes every term false,
including negative, because the captured request is structurally unusable.

POSIX regex compilation uses `REG_EXTENDED | REG_NOSUB`; matching is byte-oriented,
case-sensitive except host input is normalized lowercase. Pattern length max is 512
bytes. Call `regfree` exactly once for every successful `regcomp`.

## 5. Filter commands and model

- `:filter EXPR...` and Proxy `/filter EXPR...` consume every remaining command token
  as terms; quotes preserve whitespace inside a VALUE.
- `:filter clear` and `/filter clear` remove the active filter.
- `:filter` with no argument displays active source or `Filter: none`.

Filter is view-only. It never removes SessionStore entries, changes selection IDs, or
changes export. Build `visible_exchange_ids` in ascending ExchangeId order whenever
the filter or relevant session summary changes. Publish a rebuilt ID array only on
success. Preserve selection by ExchangeId if still visible; otherwise select the next
higher visible ID, else previous, else none.

Rebuild processes at most 2048 sessions per UI iteration and displays
`WAIT Filtering X/Y`; Proxy remains on the prior complete visible array until the
candidate finishes. Generation-tagged rebuilds discard stale candidates.

## 6. Scope model and precedence

```zig
pub const ScopeRule = struct {
    pattern_source: []u8,
    matcher: HostGlob,
};
pub const Scope = struct {
    includes: []ScopeRule,
    excludes: []ScopeRule,
};
```

Maximum is 256 include and 256 exclude rules. Pattern grammar, normalization, length,
and matching are exactly Stage-200 host glob rules.

For normalized host H:

```text
included = includes.len == 0 OR any include matches H
excluded = any exclude matches H
in_scope = included AND NOT excluded
```

Exclude always wins. Rule order affects display only, not result. An IP literal is
matched as its canonical text. A malformed/missing host is out of scope when include
is nonempty and in scope otherwise, unless a normalized exclude can match it (normally
not possible).

## 7. Pre-capture network behavior

Evaluate scope after target host normalization but before ExchangeId reservation,
SessionStore allocation, event publication, interception, decompression, or UI
notification.

- In-scope HTTP requests follow normal Stage-200 capture/intercept behavior.
- Out-of-scope plain HTTP is forwarded transparently but creates no ExchangeId,
  session, Event, metric detail, decompression job, or filter candidate.
- Out-of-scope HTTPS CONNECT becomes a byte-transparent TCP tunnel after returning 200;
  do not forge a leaf certificate, terminate client TLS, parse HTTP, or capture bytes.
- Once a CONNECT tunnel mode is selected, scope reload does not convert it. New
  connections use the new Scope.
- Dashboard total network byte counters include out-of-scope tunnel/HTTP bytes, while
  captured-request and in-scope counters do not.

Scope failure must fail closed for capture but open for forwarding: if normalization
or matcher evaluation has an internal recoverable error, forward without capture and
emit one rate-limited diagnostic. Allocation failure still propagates to application
policy; it must not silently enable capture.

## 8. Scope commands and configuration

Commands are exact:

```text
:scope add PATTERN              # add include
:scope add include PATTERN
:scope add exclude PATTERN
:scope remove PATTERN           # remove exact first include match
:scope remove include PATTERN
:scope remove exclude PATTERN
:scope list
:scope clear include
:scope clear exclude
:scope clear all
```

Duplicate exact patterns in one list are rejected. Remove missing returns
`Scope pattern not found`. Mutations compile a full candidate and transactionally swap
on success. They are runtime-only and do not edit config.

Config remains:

```toml
[scope]
include = ["*.target.test"]
exclude = ["static.target.test"]
```

Config reload precompiles both arrays before global transaction commit. Existing
captured entries remain stored/visible according to active history filter; scope is
not retroactive.

## 9. TUI behavior

Proxy action bar shows `Filter: off|N [/filter]` and `Scope: all|N/M [/scope]` where
N filter terms and include/exclude counts are decimal. Telemetry includes
`shown/total`. A filtered-out selected event must not remain rendered in inspector.

Settings Scope pane lists include then exclude rules, preserves file/runtime origin
label, and is read-only in Stage 300; mutation uses commands. Compact mode keeps the
same semantics.

## 10. Tests and acceptance criteria

Tests must cover tokenization/quotes/all operators/offsets/limits, each field and
missing-field behavior, MIME aliases, regex lifetime, transactional failures,
incremental rebuild/stale generation/selection preservation, host normalization,
empty/include/exclude precedence, duplicate/remove/clear commands, reload rollback,
HTTP bypass, CONNECT non-MITM tunnel, no ID/store/event for out-of-scope traffic,
existing tunnel after reload, and dashboard counters.

Integration tests send identical in-scope/out-of-scope HTTP and HTTPS requests and
assert upstream bytes remain correct while only in-scope requests appear in storage.

This spec is complete when filter affects only presentation, scope affects capture
before identity allocation, exclusions never trigger MITM, and `zig build test`
passes.
