# Sub-Spec 307: Bounded HTTP and Body Syntax Highlighting

**Spec ID:** `307_syntax_highlighting`  
**Parent:** [300_fuzzer_polish.md](300_fuzzer_polish.md)  
**Depends on:** Stage-200 HTTP panes, `308_themes`, `309_decompression`  
**Target Zig:** `0.14.0`

## 1. Objective

Highlight HTTP start lines/headers and JSON, XML, HTML, or form bodies without full
DOM construction, unbounded spans, raw terminal-control injection, or reparsing the
entire document on every frame.

## 2. Required files

Create:

- `src/highlight/mod.zig`
- `src/highlight/http.zig`
- `src/highlight/json.zig`
- `src/highlight/markup.zig`
- `src/highlight/form.zig`
- `src/highlight/cache.zig`
- `src/highlight/tests.zig`

Modify HTTP editor/viewer rendering and theme token lookup. Highlighting never changes
the source bytes displayed, yanked, forwarded, or fuzzed.

## 3. Public model and bounds

```zig
pub const Syntax = enum { plain, http, json, xml, html, form };

pub const HighlightKind = enum {
    method, target, version, status_success, status_redirect,
    status_client_error, status_server_error, header_name, header_value,
    punctuation, key, string, number, keyword, tag, attribute,
    comment, entity, invalid,
};

pub const HighlightSpan = struct {
    start: u32,
    end: u32,
    kind: HighlightKind,
};

pub const HighlightError = error {
    TooManySpans,
    DocumentTooLarge,
    InvalidRange,
} || std.mem.Allocator.Error;
```

Spans use half-open source-byte offsets, are sorted, nonempty, non-overlapping, and
never split UTF-8. Maximum highlighted document is 10 MiB and maximum retained spans
is 100,000. Exceeding either changes syntax to plain and reports
`Highlighting disabled: document too complex`; it is not fatal.

## 4. Display safety comes first

Rendering raw data must never copy C0/C1 controls to terminal output except tab and
line ending handling performed by the pane. Before applying a style, map source atoms
to safe cells: ESC and other controls render as caret or `\xHH` notation. A span style
applies to every rendered cell derived from its source range. ANSI sequences are
emitted only by the renderer from trusted Theme values.

Invalid UTF-8 bytes render `\xHH` with `invalid` style. The highlighter must continue
at the next byte and never read past input.

## 5. HTTP segmentation

Find the first CRLF-CRLF. If absent, highlight the first line and all complete header
lines available; body syntax remains plain. Bare LF makes the affected line invalid
but does not abort safe rendering.

Request start line:

- first token → method;
- second token → target;
- final `HTTP/1.0` or `HTTP/1.1` → version;
- wrong token count/spacing → invalid for the whole line.

Response start line:

- HTTP version → version;
- exactly three ASCII status digits → status token selected by class;
- remaining reason phrase → plain;
- malformed line → invalid.

For each header line, the first colon separates name and value. A valid RFC tchar name
uses header_name; colon uses punctuation; optional whitespace/plain value uses
header_value. Continuation/folded lines and lines without colon use invalid.

## 6. Body syntax selection

Use normalized media type before the first semicolon, ASCII lowercase:

| Media type | Syntax |
|---|---|
| `application/json`, `application/*+json` | json |
| `application/xml`, `text/xml`, `application/*+xml` | xml |
| `text/html`, `application/xhtml+xml` | html |
| `application/x-www-form-urlencoded` | form |
| anything else or absent | plain |

The `*+json` and `*+xml` notation means a nonempty subtype ending in the literal
suffix; it is not a glob applied to the entire header.

For response viewers, syntax selection operates on the display body produced by Spec
309 while HTTP headers remain the original wire headers. Maintain separate offset
spaces/caches for head and display body. Selection/yank of original wire pane is not
silently redirected to decompressed bytes; the pane header explicitly identifies
`Decoded display` and `/yank` yanks currently displayed bytes.

## 7. JSON lexer

Implement a streaming lexical state machine, not a recursive parser. Recognize:

- punctuation `{ } [ ] : ,`;
- double-quoted strings with JSON escapes, including valid surrogate pairs;
- a string followed after whitespace by `:` as key;
- numbers matching `-?(0|[1-9][0-9]*)(\.[0-9]+)?([eE][+-]?[0-9]+)?`;
- exact keywords `true`, `false`, and `null`;
- whitespace as plain.

An invalid escape, isolated surrogate, control in string, malformed number, or unknown
non-whitespace token receives invalid style through the next delimiter. Highlighting
continues. Track `in_string`, escape, and Unicode-surrogate state across physical
lines. Do not validate nesting depth.

## 8. XML and HTML lexer

Use one non-recursive MarkupState enum: text, tag_open, tag_name, inside_tag,
attr_name, before_attr_value, quoted_attr_value, unquoted_attr_value, comment,
cdata, processing_instruction, declaration.

- `<name`, `</name`, and tag names use tag.
- Attribute names use attribute; quoted/unquoted values use string.
- `<!-- ... -->` uses comment.
- XML `<![CDATA[ ... ]]>` uses string.
- `<? ... ?>` and declarations use keyword.
- `&name;`, `&#digits;`, and `&#xhex;` use entity only when terminated by `;`.
- Delimiters use punctuation.

XML names are ASCII letters, digits, `_`, `-`, `.`, or `:` in Stage 300. HTML matching
is ASCII case-insensitive; XML is case-sensitive. The lexer does not execute entities,
scripts, styles, or DTDs. Unterminated constructs remain styled through EOF without
allocation.

## 9. Form lexer

Split raw bytes on `&`; within each field the first `=` separates key and value.
Keys use key, `=`/`&` punctuation, values string. A valid percent triplet `%HH` uses
number; `+` uses keyword. Invalid percent escapes use invalid. Do not URL-decode or
change bytes.

## 10. Cache and incremental updates

```zig
pub const HighlightCache = struct {
    revision: u64,
    syntax: Syntax,
    spans: std.ArrayListUnmanaged(HighlightSpan),
    line_states: std.ArrayListUnmanaged(LexState),
    dirty_from_line: usize,
};
```

Read-only response documents lex once after load/decompression. Editable documents
mark the earliest changed line dirty. Re-lex from that line until both produced spans
and outgoing LexState equal the previous cache for two consecutive lines; then retain
the unchanged suffix with adjusted byte offsets. If byte-length delta prevents safe
offset adjustment, re-lex through EOF.

Cache update occurs after editor mutation and before render. Build changed spans in a
scratch list, reserve all needed capacity first, and swap only on success. Allocation
failure retains the previous cache only when revision is still equal; otherwise render
plain until a later successful rebuild. Rendering itself performs no lexing and no
heap allocation.

## 11. Theme mapping and precedence

Map kinds only to semantic tokens from Spec 308. HTTP method/status also uses bold;
target uses underline; invalid uses danger plus underline. No lexer contains RGB or
ANSI codes.

Style precedence is the shared order from Spec 306: syntax, search, payload marker,
Visual selection, cursor. Theme change invalidates rendered Style values but not byte
spans.

## 12. Tests and acceptance criteria

Fixture tests must cover partial/malformed HTTP, duplicate headers, every status class,
media parameters/suffix types, valid/invalid JSON strings/numbers/surrogates, multiline
states, XML/HTML comments/CDATA/attributes/entities, form percent escapes, invalid
UTF-8/control bytes, span cap, document cap, allocation failure, incremental edit
convergence, offset shifts, decompressed-body offset separation, and style precedence.

Fuzz-test every lexer with arbitrary bytes and assert no panic, out-of-bounds read,
overlapping span, or raw ESC emission. Snapshot tests cover each built-in theme and
color capability.

This spec is complete when highlights are deterministic and bounded, editing does not
force a full parse for ordinary local changes, hostile body bytes cannot inject
terminal commands, and `zig build test` passes.
