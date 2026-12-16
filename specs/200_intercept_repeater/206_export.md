# Sub-Spec 206: Deterministic HAR and JSONL Export

**Spec ID:** `206_export`  
**Parent:** [200_intercept_repeater.md](200_intercept_repeater.md)  
**Depends on:** `201_intercept_gate`, `205_command_mode`  
**Status:** Required for Stage 200

## 1. Objective

Export an immutable snapshot of captured exchanges to valid HAR 1.2 or Charon JSONL without blocking capture, corrupting an existing file, losing binary bytes, or emitting nondeterministic output.

## 2. Required files

Create:

- `src/export/mod.zig`
- `src/export/snapshot.zig`
- `src/export/atomic_file.zig`
- `src/export/har.zig`
- `src/export/jsonl.zig`
- `src/export/tests.zig`

Modify command dispatch and root exports. Use `std.json` or a small streaming JSON encoder that escapes every control character correctly. Do not build the entire encoded export in memory.

## 3. Export request and snapshot

```zig
pub const ExportFormat = enum { har, jsonl };

pub const ExportRequest = struct {
    format: ExportFormat,
    path: []const u8,
};
```

On dispatch, validate and copy the path, then deep-copy the current SessionStore entries into `ExportSnapshot` in ascending `ExchangeId` order. Hold the SessionStore lock, if one exists, only while copying. Release it before opening or writing any file.

Each snapshot entry owns:

- exchange ID and timestamps;
- client and upstream address strings when known;
- TLS flag;
- complete/truncated flags;
- raw request bytes;
- raw response bytes if present;
- duration if present;
- terminal error text if present.

Snapshot failure changes no file. Later store mutation must not change the snapshot.

Only one export may run at a time. A second request returns `Export already in
progress`. Every export runs on one owned, joinable worker thread. The worker receives
only the snapshot and copied request, and posts one owned completion result to the
application loop; it must never access SessionStore or mutate widgets.

## 4. Path and atomic-file rules

The caller supplies a file path, not a directory. Reject an empty path, a path ending in a separator, an embedded NUL, a missing parent directory, a symlink as the final path, and an existing final path. Stage 200 never overwrites an existing file.

Create a temporary sibling named:

```text
.<final-basename>.charon-tmp-<pid>-<counter>
```

Open it with exclusive creation and permissions `0600`. The counter starts at 1 for the process and increments until a nonexistent name is found; stop after 100 attempts with `error.TempNameExhausted`.

Write this sequence:

1. encode all bytes with checked partial writes;
2. flush userspace buffers if used;
3. sync the temporary file;
4. close it;
5. publish without replacement by creating a hard link from the temporary sibling to
   the final name, then unlinking the temporary name;
6. sync the parent directory on POSIX.

The hard-link operation is atomic at the directory-entry level and fails with
`error.PathAlreadyExists` if the final name exists. Because both names are siblings,
cross-device linking is impossible. If the filesystem does not support hard links,
return `error.AtomicPublishUnsupported`; do not fall back to replacement rename.

If any step before publish fails, close and delete the temporary file and preserve
the original error. If unlinking the temporary name fails after the link succeeds,
the export is successful but report `Export created; temporary link cleanup failed`.
If parent-directory sync fails after publish, report `Export created but directory
sync failed` and include the final path. Never delete the completed final file in
either case. On process shutdown, join the worker and remove its known temporary name
when no final link was published.

## 5. Common derivation rules

- Parse request and response start lines and headers from raw bytes using the same strict parser rules as the application.
- Preserve header order and duplicates.
- Header names are emitted exactly as captured.
- Header values exclude optional whitespace surrounding the captured value.
- If structured parsing fails, still export the raw bytes in the Charon extension fields and mark `parseError`; do not omit the entry.
- Durations use monotonic timestamps. Wall-clock timestamps are only for absolute dates.
- Convert wall time to UTC RFC 3339 with exactly millisecond precision: `YYYY-MM-DDTHH:mm:ss.sssZ`.
- JSON object key order is the literal order specified below. Array order is stable.
- Never redact or transform credentials. Export is an explicit user action; the completion message must state that the file can contain secrets.

## 6. HAR 1.2 output

The root key order is `log`; `log` key order is `version`, `creator`, `entries`.

```json
{
  "log": {
    "version": "1.2",
    "creator": { "name": "Charon", "version": "<build version>" },
    "entries": []
  }
}
```

Each entry uses this exact key order:

1. `startedDateTime`
2. `time`
3. `request`
4. `response`
5. `cache`
6. `timings`
7. optional `serverIPAddress`
8. optional `connection`
9. `_charon`

`time` is total duration in milliseconds as a JSON number with three fractional digits. Unknown duration is `0.000`.

Request object key order and mapping:

- `method`: parsed method or empty string;
- `url`: absolute URL derived by Spec 203, or empty string on parse failure;
- `httpVersion`: parsed version or empty string;
- `cookies`: always `[]` in Stage 200;
- `headers`: objects `{ "name", "value" }` in captured order;
- `queryString`: decoded neither in names nor values; split the raw query on `&`, then the first `=`; missing value is empty;
- optional `postData`: present when body length is nonzero, with `mimeType` and `text`; valid UTF-8 text is literal, otherwise base64 text plus `encoding: "base64"`;
- `headersSize`: bytes from message start through the final header terminator, or `-1` on parse failure;
- `bodySize`: captured body byte length, or `-1` on parse failure.

Response object uses `status`, `statusText`, `httpVersion`, `cookies: []`, ordered `headers`, `content`, `redirectURL`, `headersSize`, and `bodySize`. Missing response uses status `0`, empty text/version/URL, empty headers, content size `0` and MIME type `application/octet-stream`, and sizes `-1`.

`content` key order is `size`, `mimeType`, `text`, optional `encoding`. `size` is captured decoded-body bytes. Use the captured Content-Type without parameters only when syntactically nonempty; otherwise use `application/octet-stream`. Emit valid UTF-8 body literally; otherwise emit RFC 4648 padded base64 and `encoding: "base64"`.

`cache` is `{}`. `timings` is `{ "send": 0.000, "wait": <duration-ms>, "receive": 0.000 }`; unknown duration uses `0.000`.

`_charon` has this exact key order:

```json
{
  "exchangeId": 1,
  "tls": false,
  "requestComplete": true,
  "requestTruncated": false,
  "responseComplete": true,
  "responseTruncated": false,
  "requestRawBase64": "...",
  "responseRawBase64": "...",
  "parseError": null,
  "terminalError": null
}
```

Use JSON null for absent errors. Raw fields always exist and use RFC 4648 padded base64.

## 7. JSONL output

Write one compact JSON object plus `\n` per exchange. An empty snapshot produces a zero-byte file. There is no header line.

Every object uses schema version `1` and this exact key order:

```json
{
  "schemaVersion": 1,
  "exchangeId": 1,
  "startedAt": "2026-01-01T00:00:00.000Z",
  "durationNs": 0,
  "clientAddress": null,
  "serverAddress": null,
  "tls": false,
  "requestComplete": true,
  "requestTruncated": false,
  "responseComplete": true,
  "responseTruncated": false,
  "requestRawBase64": "...",
  "responseRawBase64": null,
  "terminalError": null
}
```

Unknown duration is null, not zero. Unknown strings and response are null. Base64 is RFC 4648 padded encoding. Unsigned 64-bit IDs and durations are JSON integers.

## 8. Command behavior

- `:export har <path>` selects HAR.
- `:export jsonl <path>` selects JSONL.
- `:w <path>` uses `export.default_format` from Spec 207.
- `:w` uses the last successful explicit path in this process. If none exists, return `No export path has been set`.
- Remember a path only after a successful rename.

While running, telemetry displays `WAIT Exporting N exchanges`. Success displays the count and final path plus `Export may contain credentials and private data`. Failure displays the typed diagnostic and leaves the last-successful path unchanged.

## 9. Tests and acceptance criteria

Use fixed timestamps and fixture bytes. Tests must cover empty output, duplicate headers, queries, UTF-8 and binary bodies, base64 padding, no response, malformed messages, truncation, duration formatting, JSON escaping, deterministic byte-for-byte output, and parseability by `std.json`.

Atomic-file tests must cover existing destination, final symlink, missing parent, exclusive temp collision, partial write, sync failure injection, rename failure, cleanup, mode `0600`, and successful parent sync. A concurrency test must mutate SessionStore after snapshot and prove output is unchanged.

This spec is complete only when both formats match these schemas byte-for-byte for fixtures, no existing destination is replaced, no failed pre-rename export leaves a temporary file, and all tests pass under `zig build test`.
