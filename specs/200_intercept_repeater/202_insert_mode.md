# Sub-Spec 202: Bounded Request Editor & Insert Mode

**Spec ID:** `202_insert_mode`  
**Parent:** [Stage 200](200_intercept_repeater.md)  
**Deliverable:** `200-06`  
**Depends On:** [201](201_intercept_gate.md)  
**Blocks:** [203](203_request_modification.md), [204](204_repeater.md)  
**Target Zig:** `0.14.0`

## 1. Required Files

Create:

- `src/tui/editor/gap_buffer.zig`
- `src/tui/editor/document.zig`
- `src/tui/editor/editor.zig`
- `src/tui/editor/mod.zig`
- `src/tui/editor/gap_buffer_test.zig`
- `src/tui/editor/editor_test.zig`

Modify:

- `src/tui/mod.zig`: export `editor`.
- `src/tui/vim.zig`: route Insert-mode keys as typed edit actions.
- `src/tui/terminal.zig`: represent Unicode input codepoints and modifier keys.
- `src/tui/app.zig`: own the active editor and mode transitions.
- `src/tui/view.zig`: render cursor, line numbers, scroll, and validation message.

Do not implement undo/redo, registers, macros, Visual editing, syntax-aware
completion, or multi-cursor editing in this deliverable.

---

## 2. Editable-Request Eligibility

Editing is allowed only when all conditions are true:

1. Raw request length is 1–1,048,576 bytes.
2. Request parser completes exactly one request and consumes all provided bytes.
3. Request line and header block contain no NUL byte.
4. Request line and headers are valid UTF-8.
5. Body is empty or valid UTF-8.
6. Content-Type is absent or is one of:
   - `text/*`
   - `application/json`
   - `application/*+json`
   - `application/xml`
   - `application/*+xml`
   - `application/x-www-form-urlencoded`
   - `application/javascript`
   - `application/graphql`
7. Request is not CONNECT.
8. Request has no `Transfer-Encoding` header. Spec 203 rejects transfer-coded
   outbound requests in Stage 200, so the editor must not offer a sendable state
   for one.

Parameter matching is ASCII case-insensitive and ignores everything beginning at the
first semicolon. For example, `Application/JSON; Charset=UTF-8` is editable.

If eligibility fails, leave the pane readable, keep mode Normal/Intercept, and show
one exact reason:

- `Editing unavailable: request exceeds 1 MiB`
- `Editing unavailable: incomplete or invalid HTTP request`
- `Editing unavailable: binary or unsupported body`
- `Editing unavailable: CONNECT requests cannot be edited`
- `Editing unavailable: transfer-encoded requests cannot be edited`

Do not guess text encoding and do not replace invalid bytes.

---

## 3. Gap Buffer Contract

### 3.1 Representation

```zig
pub const GapBuffer = struct {
    allocator: std.mem.Allocator,
    storage: []u8,
    gap_start: usize,
    gap_end: usize,
    max_len: usize,

    pub fn init(
        allocator: std.mem.Allocator,
        initial: []const u8,
        max_len: usize,
    ) !GapBuffer;
    pub fn deinit(self: *GapBuffer) void;
    pub fn len(self: *const GapBuffer) usize;
    pub fn cursor(self: *const GapBuffer) usize;
    pub fn setCursor(self: *GapBuffer, logical_offset: usize) !void;
    pub fn insert(self: *GapBuffer, bytes: []const u8) !void;
    pub fn deleteBefore(self: *GapBuffer, count: usize) usize;
    pub fn deleteAfter(self: *GapBuffer, count: usize) usize;
    pub fn byteAt(self: *const GapBuffer, logical_offset: usize) ?u8;
    pub fn copyRange(self: *const GapBuffer, out: []u8, start: usize, end: usize) !void;
    pub fn toOwnedSlice(self: *const GapBuffer, allocator: std.mem.Allocator) ![]u8;
};
```

Invariants after every public operation:

- `gap_start <= gap_end <= storage.len`.
- Logical length is `storage.len - (gap_end - gap_start)`.
- Cursor logical offset equals `gap_start`.
- Bytes before the gap are document prefix; bytes after gap are suffix.
- Logical length never exceeds `max_len`.
- No method reads uninitialized gap bytes.

Initialization:

- Require `max_len <= 1 MiB` and `initial.len <= max_len`.
- Initial gap size is `min(4096, max_len - initial.len)`.
- If `initial.len == max_len`, a zero-size gap is valid.
- Storage capacity must never exceed `max_len`.

Growth:

- When the gap is too small, allocate
  `min(max_len, max(old_capacity * 2, logical_len + insertion_len + 4096))`.
- Copy prefix and suffix to one new allocation.
- Publish the new allocation only after both copies succeed.
- Return `error.DocumentTooLarge` before allocation when insertion exceeds
  `max_len - len()`.

Moving the gap uses `std.mem.copyForwards` when moving left and
`std.mem.copyBackwards` when moving right. `setCursor` rejects offsets greater
than logical length.

### 3.2 HTTP newline atoms

The document preserves raw request bytes. It does not normalize the body or rewrite
line endings while editing.

- `\r\n` is one logical newline atom for cursor-left/right and deletion.
- A bare `\n` is one newline atom so malformed input can still be displayed, but
  Spec 203 rejects it before sending.
- A bare `\r` is an ordinary visible control byte rendered as `^M`.
- Enter inserts exactly `\r\n`.
- Backspace immediately after `\r\n` deletes both bytes.
- Delete immediately before `\r\n` deletes both bytes.
- Left/right never place the cursor between `\r` and `\n`.

### 3.3 UTF-8 atoms

Requests admitted by Section 2 are valid UTF-8 outside CRLF atoms:

- Printable insertion accepts one Unicode scalar value and encodes it using
  `std.unicode.utf8Encode`.
- Reject NUL, C0/C1 controls, surrogate values, and U+007F.
- Tab is accepted only through the Tab key and inserts `\t`.
- Left, right, Backspace, and Delete move/delete one complete UTF-8 sequence.
- If internal validation ever finds an invalid sequence, return
  `error.CorruptDocument`; do not continue at an arbitrary byte.

---

## 4. Document and Line Index

```zig
pub const Document = struct {
    buffer: GapBuffer,
    line_starts: std.ArrayList(usize),
    scratch_line_starts: std.ArrayList(usize),
    revision: u64,

    pub fn rebuildLineIndex(self: *Document) !void;
    pub fn lineCount(self: *const Document) usize;
    pub fn lineForOffset(self: *const Document, offset: usize) usize;
    pub fn lineRange(self: *const Document, line: usize) ?struct {
        start: usize,
        content_end: usize,
        next_start: usize,
    };
};
```

Line index rules:

- `line_starts[0] == 0` even for an empty document.
- Add an entry for the byte after every LF, including final LF.
- `content_end` excludes CRLF or LF.
- `next_start` includes the newline bytes.
- Rebuild after each mutation in Stage 200; do not incrementally patch offsets.
- `scratch_line_starts` is retained between edits. Before an insertion, reserve
  `new_logical_length + 1` entries in it; before a deletion, its existing capacity
  from the current document is sufficient. Build the new index in scratch without
  allocation, then swap the two lists. Initialization builds both lists and gives
  scratch capacity of at least `initial.len + 1`.
- Increment `revision` with checked addition after a successful mutation. Return
  `error.RevisionExhausted` before wrap.

---

## 5. Editor State and Movement

```zig
pub const Editor = struct {
    document: Document,
    viewport_first_line: usize,
    viewport_left_column: usize,
    preferred_column: usize,
    dirty: bool,
    validation_error: ?ValidationMessage,
};
```

Column definition for Stage 200:

- ASCII printable codepoint: width 1.
- Tab: advances to next multiple of 4.
- Valid non-ASCII codepoint: width 1.
- Rendered `^M` for bare CR: width 2.

Movement:

- Left/right move one atom and update `preferred_column`.
- Up/down choose previous/next line and place cursor at the greatest atom boundary
  whose rendered column is <= `preferred_column`.
- Up on first line and down on last line do nothing.
- Home moves to line start.
- End moves to `content_end`.
- Page up/down moves by `max(1, viewport_height - 1)` lines.
- After every movement/edit, clamp vertical scroll so cursor line is visible.
- Clamp horizontal scroll so cursor column is visible; reserve one cell for cursor.

Mutation is transactional:

1. Compute the resulting logical length and reject size or revision overflow.
2. Reserve the required scratch line-index capacity. On failure, return without
   changing the document.
3. Apply the mutation to `GapBuffer`; its own allocation path is transactional.
4. Rebuild into scratch without allocation and swap the line-index lists.
5. Increment revision, mark `dirty=true`, clear old validation message, and update
   the viewport.

After step 3 no fallible operation is permitted. Do not implement mutation rollback
by attempting a second allocation or by reconstructing deleted bytes.

---

## 6. Edit Actions

Define typed actions; do not edit inside `App.handleKey` directly:

```zig
pub const EditAction = union(enum) {
    insert_codepoint: u21,
    insert_tab,
    insert_newline,
    backspace,
    delete,
    delete_word_before,
    delete_to_line_start,
    move_left,
    move_right,
    move_up,
    move_down,
    move_home,
    move_end,
    page_up,
    page_down,
    exit_insert,
};
```

Exact deletion:

- Backspace at offset 0 is a no-op.
- Delete at document end is a no-op.
- `delete_word_before` first deletes ASCII spaces/tabs before cursor, then deletes
  bytes backward until line start or another ASCII space/tab. It never crosses a
  newline.
- `delete_to_line_start` deletes from line start to cursor and preserves newline.
- Neither word operation applies Unicode word classification in Stage 200.

Key mapping in Insert mode:

| Key | Edit action |
|---|---|
| Printable Unicode | `insert_codepoint` |
| Tab | `insert_tab` |
| Enter | `insert_newline` |
| Backspace | `backspace` |
| Delete | `delete` |
| Arrow keys | corresponding move |
| Home / End | corresponding move |
| PageUp / PageDown | corresponding page move |
| `Ctrl-w` | `delete_word_before` |
| `Ctrl-u` | `delete_to_line_start` |
| Escape | `exit_insert` |
| Every other Ctrl/Alt chord | no-op plus `Unsupported Insert key` telemetry message |

Extend `terminal.KeyEvent` so modifiers and a `u21` codepoint are not overloaded
into one `u8 ch`. All existing ASCII tests must continue to pass through helper
constructors.

---

## 7. Mode Transitions and Ownership

### Intercept

1. `e` on held request checks eligibility.
2. Clone held raw bytes into a new `Editor`; queue ownership remains unchanged.
3. Set `mode=.insert`, active pane Request, cursor initially at byte 0.
4. Escape keeps Editor attached to the held exchange and returns `.intercept`.
5. Forward uses editor bytes only when `dirty=true`; otherwise original held bytes.
6. Drop destroys Editor without serializing.
7. Moving to another held request preserves an editor per exchange or prompts
   `Discard unsent edits? [y/N]`; the MVP implementation must choose the simpler
   required behavior: preserve editors in a map keyed by exchange ID.

### Repeater

Each Repeater tab owns its own `Editor`. `e` with Request focused enters Insert;
Escape returns Normal. Switching tabs never destroys edits. Sending snapshots the
editor bytes and does not lock further editing.

On editor destruction, zero the logical request bytes with `@memset` before freeing
because requests may contain credentials.

---

## 8. Rendering Contract

- Header: `1 REQUEST`, `Editable · Raw`, history position when in Repeater, and
  literal `FOCUS`.
- Insert telemetry pill uses `accent` and literal `INSERT`.
- Render 1-based line numbers in `muted`; reserve width
  `digits(line_count) + 1`.
- Cursor is reverse-video `accent-strong` on the atom under cursor. At end of line,
  render a one-cell cursor on a space.
- Do not render the gap or ANSI inside document bytes.
- Tabs expand to four-column stops. C0 controls render as caret notation.
- Validation/error text appears in the command dock message area and `danger`.
- In compact 80x24 mode, the Request pane is full width; the editor state and cursor
  are identical when switching panes.

---

## 9. Required Tests

### Gap buffer

- Empty, full-capacity, insert at start/middle/end, grow, and max-size failure.
- Move gap left/right with overlapping source/destination.
- Delete before/after across storage gap.
- `toOwnedSlice` equality after every operation.
- Allocation failure at every allocation point leaves original buffer valid.
- Random deterministic edit sequence compared after each step to an
  `std.ArrayList(u8)` reference model.

### Document/editor

- CRLF treated as one atom; cursor never enters its middle.
- Bare LF and bare CR behavior.
- Multi-byte UTF-8 insert/move/delete and invalid scalar rejection.
- Line starts for empty, one line, final CRLF, and consecutive blank lines.
- Up/down preferred column across short and tabbed lines.
- Exact Ctrl-w and Ctrl-u boundaries.
- Viewport clamping at first/last line and narrow widths.
- Eligibility table for every allowed and rejected Content-Type.
- 1 MiB exact success and 1 MiB + 1 failure.
- Destruction zeroes logical bytes (test through an injected allocator/wipe hook).

### TUI integration

- `e` enters Insert only for eligible Request pane.
- Escape returns to correct prior mode.
- Intercept edits remain attached when queue selection changes.
- Repeater tabs preserve independent cursors, scroll, dirty flags, and bytes.
- Compact pane switching preserves editor state.

---

## 10. Acceptance Criteria

- [ ] GapBuffer satisfies all representation and ownership invariants.
- [ ] Raw request bytes are preserved until the user actually edits them.
- [ ] CRLF and UTF-8 atoms cannot be split by cursor or deletion.
- [ ] Every required Insert key maps to one typed EditAction.
- [ ] Unsupported/binary requests remain readable and cannot enter Insert.
- [ ] Editor state survives pane/tab/held-request switching as specified.
- [ ] Cursor, line numbers, focus, and errors render without relying only on color.
- [ ] All editor tests pass with `std.testing.allocator` and zero leaks.
