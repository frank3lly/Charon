# Sub-Spec 204: Repeater Workspace

**Spec ID:** `204_repeater`  
**Parent:** [200_intercept_repeater.md](200_intercept_repeater.md)  
**Depends on:** `201_intercept_gate`, `202_insert_mode`, `203_request_modification`  
**Status:** Required for Stage 200

## 1. Objective

Implement a multi-instance Repeater workspace that can clone a captured request, edit it, send it asynchronously, retain per-instance history, and render the latest response without blocking proxy traffic or keyboard input.

## 2. Required files

Create:

- `src/repeater/mod.zig`
- `src/repeater/model.zig`
- `src/repeater/manager.zig`
- `src/repeater/resolver.zig`
- `src/repeater/client.zig`
- `src/repeater/response_parser.zig`
- `src/repeater/tests.zig`

Modify the application model, input dispatcher, action bar, tab bar, Repeater view, root exports, and `build.zig` only where required to expose and test this module. Do not put socket state inside rendering widgets.

## 3. Fixed limits and identifiers

```zig
pub const RepeaterTabId = u32;
pub const max_tabs: usize = 32;
pub const default_max_tabs: usize = 8;
pub const max_history_per_tab: usize = 50;
pub const max_response_bytes: usize = 10 * 1024 * 1024;
pub const send_timeout_ns: u64 = 30 * std.time.ns_per_s;
```

`RepeaterTabId` values start at `1`, increase monotonically, and are not reused during the process lifetime. Integer wrap is a fatal internal error. Configuration may set the active tab limit from `1` through `32`; the default is `8`.

## 4. Data model and ownership

`model.zig` must define:

```zig
pub const SendState = enum {
    idle,
    resolving,
    connecting,
    tls_handshake,
    writing,
    reading,
    complete,
    failed,
};

pub const ResponseRecord = struct {
    raw: []u8,
    received_at_ns: i128,
    duration_ns: u64,
    truncated: bool,
};

pub const SendRecord = struct {
    request_raw: []u8,
    response: ?ResponseRecord,
    started_at_ns: i128,
    error_message: ?[]u8,
};

pub const RepeaterTab = struct {
    id: RepeaterTabId,
    editor: Editor,
    source_exchange_id: ?ExchangeId,
    state: SendState,
    generation: u32,
    dirty: bool,
    response: ?ResponseRecord,
    history: std.ArrayListUnmanaged(SendRecord),
    history_open: bool,
    history_selection: usize,
    // Transport state is owned by client.zig, never by a widget.
};
```

All byte slices above are allocator-owned. Every owning type must expose `deinit`. A tab owns its editor bytes, current response, history records, error strings, and transport operation. The current response and a history response must be separate allocations; neither may alias SessionStore or editor storage.

When history reaches 50 entries, inserting entry 51 deinitializes and removes the oldest entry before appending. History is ordered oldest to newest. Closing a tab deinitializes every owned allocation and cancels its active operation.

## 5. Manager behavior

`RepeaterManager` owns an ordered list of tabs and the selected list index.

- `createEmpty()` creates an editor containing `GET / HTTP/1.1\r\nHost: example.com\r\n\r\n`.
- `createFromExchange(exchange_id)` performs a deep copy from SessionStore. It must fail with a visible diagnostic if the exchange was evicted, the request was truncated, or the request is not editable under Spec 202.
- Creating beyond the configured limit returns `error.TabLimitReached`; it must not close another tab.
- Closing the last tab immediately creates one empty replacement tab.
- Previous and next selection wrap at the list ends.
- A tab with an active send may be closed only after cancellation confirmation. Cancellation closes the socket, invalidates its generation, and discards later results bearing the old generation.
- A dirty tab may be closed only after the exact prompt `Discard unsent edits? [y/N]` is answered with `y` or `Y`.

At application startup, create exactly one empty Repeater tab.

## 6. Workspace and navigation contract

The top workspace bar remains the five fixed workspaces specified by the design reference. Repeater instances are not additional top-level rectangles.

- When Repeater is active, its top label is `3 Repeater N`, where `N` is the one-based selected instance number.
- The action bar begins with `REPEATER N/TOTAL`.
- `gt` and `gT` continue to navigate top-level workspaces and must not be reassigned.
- `]r` selects the next Repeater instance.
- `[r` selects the previous Repeater instance.
- `/new` creates and selects an empty instance.
- `/history` toggles history mode for the selected instance.
- Proxy action `Repeater` and command `/repeater` clone the selected exchange, switch to Repeater, and select the new instance.

The key dispatcher must wait for the second key of `]r` and `[r` using the same finite key-sequence mechanism used for other multi-key commands. A nonmatching second key cancels the sequence and is then processed normally.

## 7. Sending state machine

`/send` and `Ctrl+Enter` dispatch the same `ActionId.repeater_send`. If the selected tab is not `idle`, `complete`, or `failed`, reject the action with `A request is already in flight`.

The action executes these exact steps:

1. Deep-copy the editor document.
2. Call `prepareRequest` from Spec 203. On validation failure, keep the old response, set state to `failed`, and display the parser diagnostic. Do not add history.
3. Increment the tab generation. Generation wrap is a fatal internal error.
4. Create and append a `SendRecord` containing the normalized request, start time, null response, and null error.
5. Extract scheme, host, and port from `PreparedRequest`.
6. Enqueue DNS resolution and enter `resolving`.
7. Attempt addresses in resolver order. For each address, use a nonblocking socket and treat `EINPROGRESS` as `connecting`. On writable readiness, read `SO_ERROR`; zero means connected and nonzero advances to the next address.
8. For HTTPS, create a client TLS context using the request hostname and advance the existing nonblocking TLS handshake on readiness. For HTTP, skip to `writing`.
9. Write the full normalized request with a byte offset. Partial writes advance the offset. `WouldBlock` retains the offset. Zero-byte success is treated as connection failure.
10. Read the response incrementally. Append no more than 10 MiB. If more bytes arrive, mark `truncated`, stop retaining bytes, but continue parsing framing until the response completes or the timeout expires.
11. Complete on a fully framed fixed-length or chunked response. A close-delimited response completes only on EOF. A response to `HEAD`, or a status that forbids a body, completes at the end of its headers.
12. Store duration, deep-copy the response into both the history record and current response, close transport resources, and enter `complete`.

The 30-second deadline starts before DNS is enqueued and covers all states. On timeout or any terminal error, close resources, keep the previous successful current response unchanged, set the active history record's `error_message`, and enter `failed`.

Every resolver and I/O completion carries `{ tab_id, generation }`. Ignore and deinitialize results whose tab is gone or whose generation differs.

## 8. Resolver thread

`resolver.zig` must own exactly one worker thread, one mutex, one condition variable, a FIFO request queue, and a FIFO result queue. The UI/event-loop thread must never call blocking `getAddressList`.

A request contains owned hostname text, port, tab ID, and generation. A result contains either an owned ordered address list or an owned diagnostic. The main loop drains results before rendering. Shutdown sets a stop flag, signals the condition, joins the worker, and frees both queues. No detached thread is permitted.

## 9. Response parsing

Implement the incremental framing state machine in `response_parser.zig`. It may call
existing parser helpers, but the framing state and retained partial input belong to
this module. It must support:

- informational `1xx` responses followed by the final response;
- `Content-Length`;
- `Transfer-Encoding: chunked`, including trailers;
- no-body responses for `HEAD`, `1xx`, `204`, and `304`;
- close-delimited bodies;
- malformed or conflicting framing as an error.

Do not automatically follow redirects. `/redirects` only changes the future configuration flag defined in Spec 207; redirect following remains out of scope for Stage 200.

## 10. Rendering

At widths where both panes satisfy the shared minimum pane width, render request editor on the left and latest response on the right with an exact 50/50 split after the divider cell. The focused pane uses the focus border token. While sending, telemetry displays `WAIT` and the uppercase state name.

In compact mode, render one pane at a time. `Tab` toggles Request and Response. Insert mode is possible only in Request. The Response pane is read-only.

History mode replaces the Response pane with a table ordered newest first. Columns are `#`, `Started`, `Duration`, `Status`, and `Bytes`. `j`/`k` move selection. `Enter` loads a deep copy of the selected request and response. If the current editor is dirty and differs from the selected request, require the exact prompt `Replace unsent edits? [y/N]`; any answer other than `y` or `Y` cancels. Loading clears `dirty`.

## 11. Error handling

User, parse, DNS, connect, TLS, timeout, and capacity failures are recoverable and become typed diagnostics in the status/telemetry area. Allocation failure propagates to the application boundary. Do not use `catch {}`, `catch 0`, `catch null`, or replace a real error with an empty response.

## 12. Tests and acceptance criteria

Tests must cover:

1. monotonic IDs, wrap navigation, tab limit, and last-tab replacement;
2. deep-copy isolation from SessionStore and between history/current response;
3. history eviction and full deinitialization under a testing allocator;
4. dirty-close, active-close, and history-load confirmation paths;
5. request normalization failure without history insertion;
6. resolver result ignored after close or generation change;
7. partial connect/write/read and `WouldBlock` transitions using a local test server;
8. HTTP, HTTPS with a test CA, fixed-length, chunked, informational, no-body, close-delimited, malformed, oversized, and timeout responses;
9. the UI remains responsive while a resolver fixture is blocked;
10. exact key and command dispatch equivalence for send/new/history/navigation;
11. 50/50 and compact rendering at boundary widths.

This spec is complete only when proxy capture continues during an in-flight Repeater request, no request or response aliases another owner's bytes, and all tests pass under `zig build test`.
