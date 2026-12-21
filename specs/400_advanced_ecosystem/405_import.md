# Sub-Spec 405 — Session Import (HAR and curl)

**Spec ID:** `405_import`  
**Parent:** [Stage 400](400_advanced_ecosystem.md)  
**Deliverables:** 400-07, 400-08  
**Status:** Implemented (2026-12-20) — streaming HAR 1.2 importer (`src/import/har.zig`, fixed 8 KiB `std.json.Reader` tokenizer, no `readToEndAlloc`; validates version 1.2 with 1.1 warning; tolerates malformed entries with per-entry diagnostics; caps request/response bodies by `[history]` limits and counts truncation; sorts by HAR `startedDateTime`; base64 response content decoded; requests re-serialized through the request serializer; responses re-serialized with recomputed Content-Length; commits through normal exchange allocator with `origin = imported` and imported timestamps; malformed JSON/invalid root aborts before any store mutation; history-cap confirmation and filter-rebuild busy refusal in the app). curl importer (`src/import/curl.zig`) covers `-X/--request`, `-H/--header` (last duplicate wins), `-d/--data/--data-raw/--data-binary` (joined with `&`, form Content-Type default), `-b/--cookie`, `-u/--user` (Basic), `--compressed` (ignored + noted), `-k/--insecure` (tab upstream_verify false), `-L/--location` (tab follow_redirects true), quoted/escaped args, unknown flag diagnostics naming the flag, usage error for unquoted multi-token commands; creates a Repeater tab via `createWithContent` with URL scheme/port and CRLF editor text (Content-Length left to serializer), verified replaying over TLS against a forged-cert fixture. Commands `:import har <path>` / `:import curl '<command>'`, canonical `import` help topic after `export` with examples, index/repeater TOPIC_ACTIONS, man IMPORT section + command entries, check-docs updated to 20 topics. Live PTY verified curl import into Repeater and HAR import into Proxy (`Imported 1 exchanges (skipped 0, truncated 0)`); 459/459 tests, check-docs, check-files, integration green.  
**Depends on:** Stage 500 exit  
**Target files:** `src/import/har.zig` (new), `src/import/curl.zig` (new), `src/import/mod.zig` (new), `src/import/tests.zig` (new), `src/session/store.zig`, `src/repeater/manager.zig`, `src/tui/command_registry.zig`, `src/tui/app.zig`, `src/help/topics.zig`, `docs/charon.1`

---

## 1. Objective

Bring outside sessions into Charon:

1. **HAR 1.2 import** — load a `.har` file (from Charon's own export or from
   any tool) into the Proxy history.
2. **curl import** — turn a pasted `curl …` command into a ready-to-send
   Repeater tab.

Together with export (Spec 206) this closes the round-trip: capture → export →
re-import on another machine, or a colleague's HAR/`curl` becomes your test.

## 2. Current reality

- `src/export/har.zig` writes HAR 1.2 (`writeHar(snapshot, writer)`) — the
  importer is the mirror image and can share its entry model.
- `SessionStore.insertRequest/complete` is the only sanctioned way to add an
  exchange; imported entries use the same path with a marked origin so they
  are distinguishable.
- The command dock already supports quoted arguments (Spec 205 parser), so
  `:import curl 'curl -H "X: y" …'` parses without new tokenizer work.

## 3. Requirements

### 3.1 HAR import

1. `:import har <path>`:
   - validates `log.version == "1.2"` (warn-and-continue on 1.1);
   - iterates `entries[]`; each entry becomes an exchange with request
     (method, url → host/path/scheme/port, headers, body) and, when present,
     response (status, headers, body);
   - request/response bytes are stored raw (re-serialized through the
     existing serializer so `SessionStore` invariants hold);
   - sizes honor `[history]` limits; oversized bodies import truncated with
     a count;
   - skips malformed entries with a per-entry diagnostic and continues;
     a totally invalid file aborts with a stable message and no partial
     import.
2. Imported exchanges get a `source: imported` flag (extend the event state
   or the exchange record) and appear in history ordered by their HAR
   timestamps; IDs come from the normal exchange allocator (no ID reuse).
3. `:import har` refuses to run while a filter rebuild is in progress
   (`busy`), and requires confirmation when it would exceed the history cap.
4. Deterministic and bounded: parse with a streaming tokenizer over the file
   (no `readToEndAlloc` — Spec 311's forbidden pattern), body buffers capped
   by config.

### 3.2 curl import

5. `:import curl '<command>'`:
   - supports `-X/--request`, `-H/--header`, `-d/--data/--data-raw/--data-binary`,
     `-b/--cookie`, `-u/--user`, `--compressed` (ignored, noted), `-k/--insecure`
     (mapped to the tab's upstream-verify override), `-L/--location`
     (mapped to the follow-redirects toggle), and a URL (http/https);
   - unsupported flags produce a diagnostic naming the flag; they never
     silently change semantics;
   - the result is a new Repeater tab via `createEmpty` + editor content +
     `source_scheme/source_port` from the URL (the Stage 510 replay fix);
   - `-d` sets `Content-Type: application/x-www-form-urlencoded` unless a
     header already provides one; `-H` wins over generated headers;
   - body/CRLF rules match the editor's (CRLF line endings, `Content-Length`
     computed by the serializer, never copied from curl's assumptions).
6. Argument forms: the whole command is one quoted argument; an unquoted
   multi-token command is a usage error with an example in the message.

### 3.3 Documentation and validation

7. Commands: `:import har <path>`, `:import curl '<command>'`; help topic
   `import` (canonical order: insert after `export`), TOPIC_ACTIONS
   `index`/`repeater`, man page section; `check-docs` green.
8. The Docs tab (Spec 507) gains an `import` topic with copy-paste examples.

## 4. Acceptance tests

1. Round-trip: `:export har` → `:import har` on a fresh store reproduces the
   same exchange count, hosts, statuses, and bodies (byte comparison where
   not truncated).
2. Third-party HAR fixture (Chrome capture) imports with ≥ 1 skipped entry
   handled gracefully.
3. Oversized body truncates with a counter; history cap respected with
   confirmation.
4. curl matrix: GET, POST with `-d`, custom headers, `--data-raw` with
   spaces/quotes, `-H` duplicates (last wins), cookies, https URL → tab shows
   `source_scheme = https` and replays over TLS against a fixture.
5. Unknown flag produces the named-flag diagnostic; no tab is created.
6. Malformed JSON aborts with no partial history changes.
7. `check-docs` + help + man synchronized.

## 5. Definition of done

- [ ] HAR 1.2 (tolerating 1.1) imports through `SessionStore` with an
      `imported` origin flag.
- [ ] Streaming parse, config-capped buffers, per-entry skip diagnostics.
- [ ] curl parser covers the documented flag set with explicit errors.
- [ ] Imported curl tabs replay with the correct scheme/port.
- [ ] Help/man/Docs topic updated; no `readToEndAlloc` anywhere new.
