# Sub-Spec 302: Payload Position Grammar and Substitution

**Spec ID:** `302_payload_positions`  
**Parent:** [300_fuzzer_polish.md](300_fuzzer_polish.md)  
**Depends on:** `301_fuzzer_workspace`, Stage-200 editor and request serializer  
**Blocks:** `303_attack_engine`  
**Target Zig:** `0.14.0`

## 1. Objective

Define one byte-precise grammar for `§` markers, compile a marked request into an
immutable template plus ordered positions, substitute arbitrary payload bytes without
index drift, and integrate marking with Insert and Visual modes.

## 2. Required files

Create:

- `src/fuzzer/position.zig`
- `src/fuzzer/template.zig`
- `src/fuzzer/substitute.zig`
- `src/fuzzer/position_test.zig`

Modify the editor action layer and Fuzzer request-template renderer. Do not search and
replace marker text independently for each generated request.

## 3. Marker encoding and grammar

```zig
pub const TemplateError = error {
    InvalidUtf8,
    InvalidHttp,
    UnclosedMarker,
    MarkerForbiddenHere,
    TooManyPositions,
    NoPositions,
    StaleRevision,
    InvalidReplacementOrder,
    InvalidPositionIndex,
    PayloadContainsNul,
    GeneratedRequestTooLarge,
    SizeOverflow,
} || std.mem.Allocator.Error;
```

The marker is Unicode U+00A7 SECTION SIGN encoded as UTF-8 bytes `C2 A7`. A valid
marked template must be valid UTF-8 under the Stage-200 editor eligibility rules.
Markers are recognized in request target, header values, and body. They are forbidden
in method, HTTP version, and header names.

Parse left to right with these exact rules:

1. A single unescaped `§` opens a position.
2. The next single unescaped `§` closes that position.
3. `§§` outside a position encodes one literal section sign in the compiled base
   request and does not open a position.
4. `§§` inside a position encodes one literal section sign in that position's
   original value and does not close it.
5. A position must contain at least one decoded byte after `§§` collapsing.
6. Positions must not overlap or nest.
7. An opening marker without a closing marker is an error at the opening marker.
8. More than 32 positions is `error.TooManyPositions` at the 33rd opening marker.
9. A compiled template used to start an attack must contain at least one position.

Because `§§` represents a literal, adjacent empty positions and immediately adjacent
positions are intentionally not representable. A literal backslash has no special
meaning to this grammar.

Examples:

| Marked bytes | Compiled base bytes | Positions |
|---|---|---|
| `a=§one§` | `a=one` | value `one` |
| `a=§one§&b=§two§` | `a=one&b=two` | `one`, `two` |
| `a=§one§§two§` | `a=one§two` | one position with value `one§two` |
| `a=§one§&x=§§` | `a=one&x=§` | one position; final pair is literal |
| `a=§x§§§` | `a=x§` | one position with value `x§` |

Diagnostics include a zero-based byte offset into marked editor bytes and one of the
stable messages `Unclosed payload marker`, `Payload marker
not allowed here`, `Too many payload positions`, or `No payload positions defined`.

## 4. Compiled representation

```zig
pub const Position = struct {
    index: u8,
    start: u32,
    end: u32,
    original: []const u8,
};

pub const CompiledTemplate = struct {
    allocator: std.mem.Allocator,
    marked_revision: u64,
    base_request: []u8,
    positions: []Position,

    pub fn deinit(self: *CompiledTemplate) void;
};
```

`start` and `end` are a half-open range in `base_request` after all marker bytes have
been removed and all `§§` pairs collapsed. `original` aliases exactly
`base_request[start..end]`; it is not separately allocated. Positions are ordered by
opening-marker occurrence and use zero-based indices. Ranges are disjoint and satisfy
`start < end <= base_request.len`.

Compilation uses two passes:

1. Validate UTF-8, HTTP structural zones, marker balance/count, decoded lengths, and
   compute exact output size with checked arithmetic.
2. Allocate base request and position array once, copy/collapse bytes, and fill
   offsets.

Publish the compiled object only after both passes succeed. Allocation or validation
failure leaves the previously compiled object unchanged. Compilation is stale when
`Editor.document.revision != marked_revision`; Start must recompile.

## 5. Substitution plan

```zig
pub const Replacement = struct {
    position_index: u8,
    bytes: []const u8,
};

pub fn substitute(
    allocator: std.mem.Allocator,
    compiled: *const CompiledTemplate,
    replacements: []const Replacement,
    max_output_bytes: usize,
) TemplateError![]u8;
```

Rules:

- Replacements must be strictly increasing by position index.
- Reject duplicate, descending, or out-of-range indices.
- A position not listed retains its original bytes.
- A listed replacement may be empty and may contain arbitrary non-NUL bytes,
  including invalid UTF-8 and section signs.
- Reject a replacement containing NUL with `error.PayloadContainsNul` because the
  Stage-200 HTTP serializer rejects NUL-bearing header/request syntax and source types
  cannot identify whether the target range is body-only without reparsing.
- Compute final length with checked addition/subtraction before allocation.
- Reject output over 1 MiB with `error.GeneratedRequestTooLarge`.
- Allocate exactly the computed size and copy base segments in ascending order.
- After substitution, call Stage-200 `prepareRequest`; its returned normalized bytes,
  not the direct substitution buffer, are sent. This recalculates Content-Length and
  performs request-smuggling checks.

For Sniper, replacements contains exactly one entry. For Battering Ram, it contains
one entry for every position, all borrowing the same payload bytes.

## 6. Marking interactions

In Fuzzer Template Normal mode:

- `§` enters Insert mode and inserts one section sign at the cursor.
- `/position` requires an active Visual selection and wraps it with one marker on
  each side.
- Pressing `§` in Visual character or line mode performs the same wrap action.
- `/positions clear` removes marker delimiters while preserving decoded original
  values and collapsing every literal `§§` to `§`.
- `/positions validate` compiles without starting and reports `N payload positions`.

Wrapping is transactional:

1. Convert the Visual selection to a half-open byte range.
2. Reject an empty range or one containing only a line ending.
3. Reject a selection that includes method bytes, HTTP version bytes, any header name,
   or any existing marker byte.
4. Reserve editor gap and line-index capacity for four inserted UTF-8 bytes.
5. Insert the closing marker first and opening marker second so the selection offsets
   remain valid.
6. Increment revision once, set dirty, clear Visual mode, and move cursor after the
   closing marker.

If either insertion could fail after mutation, the implementation is invalid; all
fallible reservation must occur before step 5.

`/positions clear` first compiles and materializes the exact base request into a new
Editor, then swaps it into the model. If compilation fails, no bytes change.

## 7. Rendering

Marker bytes remain part of the editable document and are never sent. Render opening
and closing markers using `accent_strong` plus underline. Render bytes inside each
position using `selection` background when not already covered by a Visual selection.
Visual selection takes precedence over position background; cursor style takes final
precedence.

The pane header position count is derived only from a successful compile of the
current revision. When stale or invalid, display `? positions` and the first marker
diagnostic in telemetry.

## 8. Security and bounds

- Maximum marked editor document: 1 MiB.
- Maximum compiled positions: 32.
- Maximum generated normalized request: 1 MiB.
- All size calculations use checked arithmetic.
- Payload bytes are data; never interpret them as a format string, command, path, or
  terminal escape during request generation or result rendering.
- Render payload control bytes using the escaping rules in Spec 305.

## 9. Tests and acceptance criteria

Table-driven tests must cover every example, UTF-8 offsets, literal marker pairs
inside/outside positions, unclosed/empty/33rd positions, forbidden HTTP zones, markers
in target/header value/body, stale revision, allocation failure in each pass, and full
deinitialization.

Substitution tests must cover shorter/equal/longer/empty payloads, multiple ordered
replacements, invalid indices/order, NUL, size overflow, marker bytes in payload,
Content-Length recalculation, and preservation of inactive Sniper positions.

Editor tests must prove Visual wrapping increments revision once, never partially
mutates on allocation failure, and Clear preserves literal values.

This spec is complete when marked display bytes compile into one unambiguous base
request, every generated request passes the Stage-200 serializer before I/O, and all
tests pass under `zig build test`.
