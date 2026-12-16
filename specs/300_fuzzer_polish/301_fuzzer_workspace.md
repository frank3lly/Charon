# Sub-Spec 301: Fuzzer Workspace and Application Model

**Spec ID:** `301_fuzzer_workspace`  
**Parent:** [300_fuzzer_polish.md](300_fuzzer_polish.md)  
**Depends on:** Stage 200 complete  
**Blocks:** Specs 302–305  
**Target Zig:** `0.14.0`

## 1. Objective

Implement the single Fuzzer workspace, its owned draft model, pane layout, focus
rules, and Proxy-to-Fuzzer cloning workflow. This spec does not generate payloads or
send attacks; those behaviors belong to Specs 302–305.

## 2. Required files

Create:

- `src/fuzzer/mod.zig`
- `src/fuzzer/model.zig`
- `src/fuzzer/controller.zig`
- `src/tui/views/fuzzer.zig`
- `src/tui/widgets/payload_config.zig`
- `src/tui/widgets/progress.zig`
- `src/fuzzer/workspace_test.zig`

Modify the application model, top module bar, action registry, input dispatcher,
telemetry renderer, root exports, and `build.zig`. Rendering widgets borrow immutable
state and own no request, payload, result, file, socket, or worker resource.

## 3. One-workspace rule

Stage 300 has exactly one Fuzzer draft. It does not have Fuzzer tabs. Opening a
request from Proxy replaces the draft only after the confirmation rules in Section
8. Repeater tabs and the Fuzzer draft never share byte storage.

The top module bar remains:

```text
1 Dashboard | 2 Proxy | 3 Repeater N | 4 Fuzzer | 5 Settings
```

`4` switches to Fuzzer. `gt` and `gT` retain top-level workspace navigation.

## 4. Identifiers and enums

```zig
pub const AttackId = u64;

pub const FuzzerPane = enum {
    template,
    payload_config,
    results,
};

pub const AttackType = enum {
    sniper,
    battering_ram,
};

pub const AttackState = enum {
    draft,
    preparing_baseline,
    running,
    paused,
    cancelling,
    completed,
    cancelled,
    failed,
};

pub const PayloadKind = enum {
    wordlist,
    numeric_range,
    charset,
};
```

Attack IDs start at 1, increment with checked addition when Start is accepted, and
are never reused during the process lifetime. Zero is invalid. Exhaustion returns
`error.AttackIdExhausted` before changing draft state.

## 5. Owned model

`model.zig` must define:

```zig
pub const FuzzerWorkspaceError = error {
    NoSelectedExchange,
    ExchangeEvicted,
    RequestTruncated,
    RequestNotEditable,
    ReplacementDeclined,
    AttackActive,
    InvalidPane,
    InvalidState,
} || TemplateError || PayloadError || AttackError || ResultError ||
    std.mem.Allocator.Error;

pub const FuzzerModel = struct {
    allocator: std.mem.Allocator,
    editor: Editor,
    source_exchange_id: ?ExchangeId,
    template_dirty: bool,
    config_dirty: bool,
    attack_type: AttackType,
    payload_kind: PayloadKind,
    payload_config: PayloadConfig,
    concurrency: u8,
    delay_ms: u32,
    request_timeout_ms: u32,
    active_pane: FuzzerPane,
    compact_pane_index: u2,
    compiled: ?CompiledTemplate,
    state: AttackState,
    active_attack_id: ?AttackId,
    runtime: ?*AttackRuntime,
    results: ResultViewState,
    diagnostic: ?[]u8,
    confirmation: ?Confirmation,

    pub fn deinit(self: *FuzzerModel) void;
};
```

`compact_pane_index` is exactly 0 template, 1 payload configuration, or 2 results;
value 3 is InvalidPane and must never be stored.

Defaults are:

```text
attack type        sniper
payload kind       wordlist
concurrency        10
delay              0 ms
request timeout    30,000 ms
focused pane       template
attack state       draft
```

The model owns and deinitializes every item above. `deinit` must cancel and drain an
active scheduler before freeing template, positions, payload source, or results.
The model must not retain a parser slice, SessionStore slice, command-buffer slice,
or pointer into a Repeater tab.

## 6. Layout contract

The five shell rows from the design reference remain visible. `workspace_width` and
`workspace_height` below exclude module bar, action bar, telemetry, and command dock.

### 6.1 Full layout

Use full layout when `workspace_width >= ui.compact_width` and
`workspace_height >= 12`.

- The upper region height is `max(7, floor(workspace_height * 45 / 100))`.
- One horizontal divider row follows the upper region.
- Results consume every remaining row.
- In the upper region, Request Template receives
  `floor((workspace_width - 1) * 60 / 100)` columns.
- One vertical divider column follows it.
- Payload Configuration receives all remaining columns.
- Never leave an unused terminal cell at the right or bottom edge.

Pane headers are exactly:

```text
1 Request Template · N positions
2 Payload Configuration · Sniper|Battering Ram
3 Results · COMPLETE/TOTAL
```

The focused pane header and border use `border_focus`; the other borders use
`border`. Do not encode pane identity by color alone: the focused header also ends
with `FOCUS`.

### 6.2 Compact layout

Use compact layout below either full-layout threshold. Render exactly one pane using
the entire workspace. `Tab`, `Ctrl-w l`, and `Ctrl-w j` advance
Template → Payload Configuration → Results → Template. `Ctrl-w h` and `Ctrl-w k`
move in reverse. Pane state, cursor, selection, and scroll offsets are retained.

Below `ui.minimum_width` or `ui.minimum_height`, replace the workspace with
`Terminal too small: need WIDTHxHEIGHT` using configured minima. The shell remains
rendered where physically possible; no model state changes.

## 7. Action bar and telemetry

The action registry gains these Stage 300 IDs:

```zig
fuzzer_open_from_proxy,
fuzzer_mark_position,
fuzzer_clear_positions,
fuzzer_load_wordlist,
fuzzer_start,
fuzzer_pause,
fuzzer_resume,
fuzzer_cancel,
fuzzer_sort,
```

Action bar content is state-derived:

- draft/completed/cancelled/failed: `FUZZER  Start [/start]  Positions [/position]  Payloads [/payloads]`
- running: `FUZZER  Pause [/pause]  Cancel [/cancel]`
- paused: `FUZZER  Resume [/resume]  Cancel [/cancel]`
- preparing/cancelling: `FUZZER  Cancel [/cancel]`

Do not show unavailable actions. The dock, key binding, and action-bar entry dispatch
the same ActionId.

Telemetry displays:

```text
MODE | Fuzzer | STATE | completed/total | active N | rate R/s | Pane NAME
```

`MODE` is `WAIT` while preparing/running/cancelling and otherwise the current input
mode. Counters are snapshots taken on the coordination thread; rendering never reads
worker-owned mutable memory.

## 8. Opening from Proxy

In Proxy History Normal mode, `f` and `/fuzzer` clone the selected captured request.
When a held Intercept request is selected, `f` retains its Stage-200 Forward meaning;
the operator must use `/fuzzer` or the action bar to clone that request. This
state-dependent key rule must be covered by dispatcher tests.

Cloning executes:

1. Resolve the selected ExchangeId in SessionStore.
2. Reject a missing/evicted exchange with `Selected request is no longer stored`.
3. Reject a truncated request with `Truncated requests cannot be fuzzed`.
4. Validate Stage-200 editor eligibility and request normalization.
5. Deep-copy raw request bytes into a candidate Editor.
6. Compile any existing section-sign markers using Spec 302.
7. Publish the candidate only after all allocations and validation succeed.
8. Set source ID, clear results and diagnostic, mark not dirty, and switch to Fuzzer.

If an attack is preparing, running, paused, or cancelling, require
`Cancel the current attack and replace the Fuzzer draft? [y/N]`. Acceptance requests
cancellation and defers replacement until every active request has reached a terminal
state. Rejection changes nothing.

If no attack is active but template/config is dirty or results are nonempty, require
`Replace the current Fuzzer draft? [y/N]`. `y` or `Y` accepts; every other key except
resize cancels. Resize redraws without resolving the prompt.

## 9. Configuration-pane interaction

The configuration pane is a form, not a text editor. `j`/`k` select fields. `Enter`
edits the selected scalar through the command dock. `h`/`l` cycle enumerations.
Fields appear in this fixed order:

1. Attack type
2. Payload source
3. Source-specific summary/edit action
4. Concurrency
5. Delay (ms)
6. Request timeout (ms)
7. Planned request count, read-only

Validation happens before model mutation. A running, paused, preparing, or cancelling
attack makes all fields read-only. Attempts return `Pause is not sufficient; cancel
the attack before changing configuration`.

## 10. State invariants

- `draft` has no scheduler and no active AttackId.
- preparing/running/paused/cancelling has one scheduler and nonzero AttackId.
- completed/cancelled/failed has no live sockets and retains its AttackId and results.
- Only running dispatches new fuzz requests.
- Paused permits in-flight requests to finish but dispatches none.
- Cancelling dispatches none and closes all in-flight transports.
- Results belong to exactly one AttackId.
- Editing the template or payload configuration after a terminal attack moves state
  to draft and clears results only after confirmation `Clear previous results? [y/N]`.

Violating an invariant is an internal error surfaced at the application boundary;
do not silently repair state.

## 11. Tests and acceptance criteria

Tests must cover exact full-layout arithmetic at threshold, compact cycling in both
directions, undersized rendering, focus markers, every action-bar state, Proxy `f`
context dispatch, all replacement confirmations, deep-copy isolation, allocation
failure before candidate publication, terminal-state editing confirmation, and leak-
free deinitialization from every AttackState.

This spec is complete when a captured request can become an independent Fuzzer draft,
the three panes match the design hierarchy at full and compact sizes, no replacement
loses state without confirmation, and `zig build test` passes.
