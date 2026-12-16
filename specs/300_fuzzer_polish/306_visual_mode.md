# Sub-Spec 306: Visual Selection and Clipboard Yank

**Spec ID:** `306_visual_mode`  
**Parent:** [300_fuzzer_polish.md](300_fuzzer_polish.md)  
**Depends on:** Stage-200 editor/viewers, `301_fuzzer_workspace`  
**Target Zig:** `0.14.0`

## 1. Objective

Add Vim-style character and line Visual modes to editable and read-only HTTP panes,
with byte-safe selection, scrolling, rendering, Fuzzer marker wrapping, and a
dependency-free OSC 52 clipboard path.

## 2. Required files

Create:

- `src/tui/selection.zig`
- `src/tui/clipboard.zig`
- `src/tui/visual_test.zig`

Modify mode enum, editor/viewer state, key dispatcher, HTTP pane renderer, telemetry,
config model, and action registry.

## 3. State and error set

```zig
pub const VisualKind = enum { character, line };

pub const VisualSelection = struct {
    kind: VisualKind,
    anchor: u32,
    cursor: u32,
    document_revision: u64,

    pub fn normalizedRange(self: VisualSelection, doc: *const Document) SelectionError!Range;
};

pub const Range = struct { start: u32, end: u32 }; // half-open

pub const SelectionError = error {
    StaleSelection,
    InvalidBoundary,
    SelectionTooLarge,
    ClipboardDisabled,
    ClipboardUnsupported,
    OutputWouldBlock,
} || std.mem.Allocator.Error;
```

Editor/viewer owns optional VisualSelection. Anchor and cursor are document byte
offsets at UTF-8/CRLF atom boundaries. A read-only viewer increments its revision when
display bytes change. A selection whose revision differs is discarded before render
or action and reports StaleSelection only to an invoked action.

## 4. Enter, movement, and exit

In Normal mode with an eligible focused HTTP text pane:

- `v` enters Visual character mode with anchor=cursor.
- `V` enters Visual line mode with anchor=cursor.
- In Visual character mode, `v` exits to Normal without changing cursor; `V` changes
  to line mode with the same anchor/cursor.
- In Visual line mode, `V` exits; `v` changes to character mode.
- `Esc` exits either Visual mode and clears selection.

All Normal motions supported by the pane remain active: `h/j/k/l`, arrows, `w`, `b`,
`0`, `^`, `$`, `g`, `G`, PageUp, PageDown, Home, End. Motion updates the selection
cursor and viewport. It never changes anchor. Unsupported edit/operator keys produce
`Unsupported in Visual mode` and retain selection.

Visual mode is unavailable in tables, forms, command dock, confirmation prompts, and
the Dashboard. Pressing `v` there follows the existing binding or does nothing with a
visible `Visual mode requires a text pane` message.

## 5. Range semantics

Character mode is inclusive of atoms at both anchor and cursor:

- normalized start is the smaller atom start;
- normalized end is the boundary immediately after the larger atom;
- when cursor equals logical EOF, end is EOF and an anchor at EOF yields an empty
  range;
- CRLF is one atom and is included/excluded as both bytes;
- no range begins inside UTF-8 or between CR/LF.

Line mode includes full logical lines:

- start is start of the lower-numbered selected line;
- end is start of the line after the higher-numbered line;
- if the final selected line has no following line, end is document length;
- existing newline bytes are included exactly; no newline is synthesized.

An empty range cannot be yanked or wrapped as a payload position.

## 6. Document mutation interaction

Visual selection is allowed in mutable Repeater, Intercept, and Fuzzer editors. Any
document mutation not explicitly operating on the selection first clears it. Payload
wrapping follows Spec 302. Stage 300 adds no delete/change/paste Visual operators.

Switching pane/workspace retains a selection in the pane model. Replacing the pane
document clears it. Compact layout cycling retains it. Search highlighting and syntax
highlighting do not change selection offsets.

## 7. Yank behavior

- `y` in Visual mode yanks normalized selected raw bytes, clears selection, and
  returns Normal mode.
- `yy` in Normal mode yanks the entire focused text document. The dispatcher waits for
  the second `y` using the existing finite key-sequence timeout; a nonmatching second
  key cancels the prefix and is processed normally.
- `/yank` yanks Visual selection when present, otherwise the whole focused text pane.
- Fuzzer result tables do not support `yy`; `/yank` on a selected result yanks its
  escaped payload preview only and reports when truncated.

Yank never modifies bytes. Maximum yank input is 100 KiB. A larger selection returns
`Selection exceeds clipboard limit (102400 bytes)` without clearing Visual mode.

## 8. OSC 52 encoder

Stage 300 uses no external clipboard process and adds no runtime dependency. When
`clipboard.method="osc52"`, encode exact raw bytes with padded RFC 4648 base64 and
write this terminal control sequence through the render-output serialization lock:

```text
ESC ] 52 ; c ; BASE64 BEL
```

Use clipboard selector `c`. Do not query clipboard contents. Compute encoded length
with checked arithmetic and allocate once. The sequence must be written completely
with checked partial writes; terminal `WouldBlock` queues the owning sequence in the
existing bounded output queue rather than dropping it or blocking the UI.

Configuration:

```toml
[clipboard]
enabled = true
method = "osc52"
max_bytes = 102400
```

Validation fixes `method` to `osc52` in Stage 300, `max_bytes` to `1..102400`, and
defaults as above. When disabled, return ClipboardDisabled. If `$TERM` is empty or
`dumb`, return ClipboardUnsupported. tmux/screen pass-through wrapping is not part of
Stage 300; users must configure terminal multiplexers to pass OSC 52.

Never log clipboard bytes or include them in diagnostics. Telemetry success is
`Yanked N bytes`; queued success is `Yank queued: N bytes`.

## 9. Rendering precedence

For each cell, apply styles in this order, later overriding earlier background/
attributes only where specified:

1. syntax highlighting foreground;
2. search match underline;
3. payload position background;
4. Visual selection background `selection` and foreground `selection_text`;
5. cursor reverse-video.

Selected line endings color the remaining cells through the pane content width in
line mode, but yank bytes remain only actual document bytes. Telemetry mode pill reads
`VISUAL` or `V-LINE` and includes selected byte count computed without allocation.

## 10. Tests and acceptance criteria

Tests must cover every enter/toggle/exit path, forward/reverse character ranges, EOF,
UTF-8, CRLF, bare LF/CR, line ranges with/without final newline, stale revisions,
scroll retention, workspace/pane switching, mutation clearing, marker wrapping,
empty/100 KiB/100 KiB+1 yanks, byte-exact OSC 52 output/base64/partial write queue,
disabled/dumb terminal behavior, `yy` prefix dispatch, and rendering precedence.

Snapshot tests must run in true-color, 256-color, 16-color, and monochrome modes.
This spec is complete when selection never splits an atom, yank output reproduces raw
bytes exactly, no clipboard data is logged, and `zig build test` passes.
