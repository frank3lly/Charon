# Sub-Spec 203: Edited Request Validation & Wire Serialization

**Spec ID:** `203_request_modification`  
**Parent:** [Stage 200](200_intercept_repeater.md)  
**Deliverable:** `200-07`  
**Depends On:** [201](201_intercept_gate.md), [202](202_insert_mode.md)  
**Blocks:** [204](204_repeater.md)  
**Target Zig:** `0.14.0`

## 1. Required Files

Create:

- `src/http/editable_request.zig`
- `src/http/request_serializer.zig`
- `src/http/editable_request_test.zig`
- `src/http/request_serializer_test.zig`

Modify:

- `src/http/mod.zig`: export new types.
- `src/proxy/pipeline.zig`: accept validated `PreparedRequest`.
- `src/net/connection.zig`: own pending wire bytes and write offset.
- `src/intercept/controller.zig`: validate edited bytes before forward.
- `src/session/store.zig`: record the actual forwarded request.

Do not modify the original streaming parser to accept malformed editor input. The
editor submission parser is deliberately stricter to prevent request smuggling.

---

## 2. Input and Output Contract

`prepareRequest` is the only Stage 200 entry point that converts editor bytes into
network bytes.

```zig
pub const SourceTarget = struct {
    scheme: Scheme,
    host: []const u8,
    port: u16,
};

pub const PreparedRequest = struct {
    allocator: std.mem.Allocator,
    wire: []u8,
    scheme: Scheme,
    host: []u8,
    port: u16,
    method: Method,
    origin_target: []u8,
    body_offset: usize,

    pub fn deinit(self: *PreparedRequest) void;
};

pub fn prepareRequest(
    allocator: std.mem.Allocator,
    editor_bytes: []const u8,
    source: SourceTarget,
) PrepareError!PreparedRequest;
```

Success guarantees:

- `wire` contains exactly one complete HTTP/1.0 or HTTP/1.1 request.
- Request/header line endings are CRLF.
- The request target is origin form, except `OPTIONS *`.
- Host exists exactly once and matches the resolved destination.
- Transfer-Encoding and proxy-only headers are absent.
- Content-Length exists exactly once when required and equals body byte length.
- All returned slices are owned by `PreparedRequest`.

Failure guarantees:

- No DNS lookup, socket creation, write, session mutation, or queue removal occurs.
- Every partial allocation is freed.
- Error includes a stable code, 1-based line, 1-based column when applicable, and a
  message suitable for the command dock.

---

## 3. Accepted Grammar

### 3.1 Overall structure

```text
request-line CRLF
header-line CRLF
...
CRLF
body-bytes
```

- Header section must use CRLF only.
- First `CRLF CRLF` terminates headers.
- Bare LF or bare CR before the body is `error.InvalidLineEnding`.
- Body is every byte after the delimiter, including NUL or CR/LF if present.
- Maximum total input is 1 MiB.
- Maximum header section including delimiter is 65,536 bytes.
- Maximum headers is 64.
- Trailing bytes are body, not a second request.

### 3.2 Request line

The line contains exactly three non-empty tokens separated by one or more SP bytes:

```text
METHOD SP REQUEST_TARGET SP HTTP_VERSION
```

- HTAB is not a separator.
- METHOD is 1–16 RFC 9110 `tchar` bytes and may not be CONNECT.
- Version is exactly `HTTP/1.0` or `HTTP/1.1`.
- No bytes follow the version except CRLF.

Accepted targets:

1. Origin form: `/path?query`; must begin with `/`.
2. Absolute form: `http://host[:port]/path` or `https://host[:port]/path`.
3. Asterisk form: `*`, only with OPTIONS.

Reject authority form, fragments (`#...`), userinfo (`user@host`), empty authority,
whitespace/control bytes, and schemes other than lowercase ASCII `http`/`https`.
An absolute URI with no path serializes as `/`.

### 3.3 Headers

`header-name ":" OWS header-value OWS CRLF`

- Header name is 1–128 RFC `tchar` bytes.
- Reject whitespace before colon.
- OWS is SP or HTAB.
- Trim leading/trailing OWS from value.
- Value may contain HTAB and bytes 0x20–0x7E or valid UTF-8 >=0x80.
- Reject NUL, DEL, other controls, CR, and LF in values.
- Reject obsolete folding: a line beginning with SP/HTAB is invalid.
- Reject more than one Host.
- Reject more than one Content-Length, even if values agree.
- Reject every Transfer-Encoding value in edited requests.
- Reject `Proxy-Connection` and `Proxy-Authorization` from output; accepting them as
  input is allowed only so they can be removed.
- Reject `Connection` tokens that nominate another header for removal. Stage 200
  supports only `Connection: close` and `Connection: keep-alive`.

### 3.4 Destination resolution

**Absolute target:**

- URI scheme determines scheme.
- URI authority determines host/port.
- Default port: HTTP 80, HTTPS 443.
- If Host exists, its normalized host and effective port must equal URI authority or
  return `error.ConflictingHost`.
- Output Host is normalized from the URI authority.

**Origin or asterisk target:**

- Exactly one Host is required for HTTP/1.1; Stage 200 also requires it for HTTP/1.0.
- Scheme comes from `SourceTarget`.
- Host/port come from Host, not `SourceTarget`.
- `SourceTarget` is used only to choose a default port when Host omits it.

Host syntax:

- DNS name: 1–253 ASCII bytes, no empty labels, label 1–63, alphanumeric at each
  label edge, hyphen allowed inside.
- IPv4: parse with `std.net.Address.parseIp4`.
- IPv6: must be bracketed; parse inside brackets with `parseIp6`.
- Optional decimal port is 1–65535.
- Preserve DNS host spelling for Host output but compare ASCII case-insensitively.
- Output IPv6 remains bracketed.
- Include `:port` in Host only when port is not the scheme default.

---

## 4. Content Framing Normalization

Calculate `body_len` from editor bytes after `CRLF CRLF`; never trust the submitted
Content-Length.

Always remove:

- Every `Content-Length`.
- Every `Transfer-Encoding`.
- `Proxy-Connection`.
- `Proxy-Authorization`.

Then emit one Content-Length as follows:

| Condition | Output |
|---|---|
| `body_len > 0` | `Content-Length: <decimal body_len>` |
| Empty body and method POST, PUT, or PATCH | `Content-Length: 0` |
| Empty body and any other method | No Content-Length |

Insert Content-Length where the first submitted Content-Length appeared. If absent,
insert immediately before the terminating blank line.

Other headers retain input order and original name casing. Values are emitted trimmed
as `Name: value\r\n`. Host is emitted at the original Host position with normalized
authority. The output request line is:

```text
<METHOD> <origin-target-or-*> <VERSION>\r\n
```

The body is copied byte-for-byte. Do not add a final newline.

---

## 5. Error Type

```zig
pub const PrepareCode = enum {
    empty_request,
    request_too_large,
    headers_too_large,
    invalid_line_ending,
    invalid_request_line,
    invalid_method,
    unsupported_method,
    invalid_target,
    unsupported_scheme,
    invalid_version,
    too_many_headers,
    invalid_header_name,
    invalid_header_value,
    folded_header,
    missing_host,
    duplicate_host,
    conflicting_host,
    invalid_host,
    invalid_port,
    duplicate_content_length,
    transfer_encoding_unsupported,
    nominated_connection_header_unsupported,
    out_of_memory,
};

pub const PrepareDiagnostic = struct {
    code: PrepareCode,
    line: usize,
    column: usize,
};
```

Zig error returns cannot carry diagnostics. Store the diagnostic in a caller-provided
`*PrepareDiagnostic` or return a tagged result union. Use one approach consistently;
do not use global/thread-local error state.

Messages are defined in one `messageForCode` switch. Tests compare both code and
position; they do not compare allocator-specific errors.

---

## 6. Non-Blocking Pipeline Integration

Extend `Connection`:

```zig
pending_wire: ?[]u8,
pending_wire_allocator: ?std.mem.Allocator,
write_offset: usize,
```

Prefer storing `PreparedRequest` as one owned field if that makes ownership clearer.
There must still be one owner and one write offset.

Forwarding sequence:

1. Prepare before removing a held request or changing its state.
2. On success, transfer prepared ownership to connection.
3. Create/connect upstream using prepared scheme/host/port.
4. On writable readiness, write
   `wire[write_offset..]` through plain socket or `TlsStream`.
5. Add returned byte count with checked arithmetic.
6. On WouldBlock, retain state and wait for the next writable event.
7. Only after `write_offset == wire.len` transition to reading response.
8. Store the actual prepared wire request in `SessionStore`, replacing the original
   request capture and marking `modified` when bytes differ.
9. Free prepared request after response completion or terminal connection failure.

Do not call one blocking `write` and assume all bytes were sent. Zero-byte write
without WouldBlock is treated as `error.UpstreamClosed`.

For a held edit validation failure:

- Keep request in queue.
- Keep editor and cursor unchanged.
- Return to Intercept mode.
- Show `Request not sent: <message> (line L, column C)`.

For Repeater failure, keep the tab and previous response, set send state failed, and
show the same diagnostic in the Request pane/dock.

---

## 7. Security Invariants

- Reject ambiguous Content-Length/Transfer-Encoding combinations before network I/O.
- Never forward Proxy-Authorization upstream.
- Never follow a destination from stale source metadata when the edited Host/absolute
  target specifies another valid destination.
- TLS upstream verification policy comes from active configuration; editing a target
  cannot disable it.
- Host and request bytes used for DNS/write are owned until operation completes.
- Logged diagnostics never include header values or body content.
- Before freeing prepared/editor request memory, zero its logical bytes.

---

## 8. Required Tests

### Table-driven parser tests

One case for every `PrepareCode`, including exact line/column. Add positive cases:

- HTTP/1.0 and HTTP/1.1.
- Origin, absolute, OPTIONS asterisk.
- DNS, IPv4, bracketed IPv6, explicit/default ports.
- Custom valid method.
- Header OWS and UTF-8 value.
- Empty and non-empty bodies.

### Golden serialization tests

- Existing Content-Length smaller/larger than body is corrected.
- POST empty body emits zero; GET empty body omits length.
- Content-Length retains first location; absent length is added last.
- Absolute target becomes origin form and Host is normalized.
- Proxy headers are stripped.
- Body containing CRLF, NUL, and non-ASCII bytes remains byte-identical.
- Output contains CRLF in head and no unintended final newline.

### Pipeline tests

Use an injected writer that returns chunks `[1, 2, WouldBlock, 3, remainder]`.
Assert:

- No byte is skipped or duplicated.
- State changes only after complete write.
- Error before first write leaves held queue intact.
- Disconnect frees prepared ownership once.
- SessionStore records actual wire bytes and modified state.
- Plain and TLS writer adapters have identical partial-write semantics.

Run all tests with `std.testing.allocator`.

---

## 9. Acceptance Criteria

- [ ] Only `prepareRequest` turns editor text into network bytes.
- [ ] Grammar, target, header, and framing rules match this document.
- [ ] Every rejection occurs before DNS/socket/write/session replacement.
- [ ] Serialized head uses CRLF and body remains byte-identical.
- [ ] Partial writes resume correctly for plain and TLS upstreams.
- [ ] Invalid intercept edit remains held and correctable.
- [ ] Session capture contains actual forwarded bytes.
- [ ] Anti-smuggling and ownership tests pass with zero leaks.

