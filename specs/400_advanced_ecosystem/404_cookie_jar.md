# Sub-Spec 404 — Cookie Jar

**Spec ID:** `404_cookie_jar`  
**Parent:** [Stage 400](400_advanced_ecosystem.md)  
**Deliverable:** 400-06  
**Status:** Implemented (2026-12-20) — RFC 6265 subset parser (`src/cookies/parse.zig`: pairs, quoted values, Domain/Path/Expires/Max-Age/Secure/HttpOnly/SameSite, RFC1123/850/asctime dates, malformed counter) and mutex-guarded bounded jar (`src/cookies/jar.zig`: host-only exact/domain dot matching, path prefix longest-first ordering, TLS-only Secure, lazy expiry + sweep, 1024-cookie/4 KiB caps, in-place LRU eviction and flood-stable capacity, host-scoped redacted list, stats). Proxy captures in-scope Set-Cookie into the jar and counts out-of-scope ignores; Repeater attaches/merges cookies per tab with manual-header precedence and `/cookies` toggle; Fuzzer snapshots applicable cookies once per attack into the plan (`cookie_header`, `baseline_cookie_count`), workers replay it with payload-overridden Cookie headers preserved; Proxy pass-through never rewrites client cookies. `[cookies]` config parses/validates/reloads transactionally via `applyCookieConfig` (lower caps evict immediately); `/cookies [list|clear]` and `:cookies` commands with clear confirmation; telemetry shows `Cookies N`, Payload Configuration shows `Baseline: cookies: N · auto-attach on/off`; `cookies` help topic (in canonical order) + man section + check-docs updated. Live PTY verified: proxy capture -> `/cookies list` redacted (`127.0.0.1/ sid=***`) -> Repeater send carries `Cookie: sid=abc123` upstream -> telemetry `Cookies 1`. 447/447 tests, check-docs, check-files, integration green.  
**Depends on:** Stage 500 exit  
**Target files:** `src/cookies/jar.zig` (new), `src/cookies/parse.zig` (new), `src/cookies/mod.zig` (new), `src/cookies/tests.zig` (new), `src/proxy/pipeline.zig`, `src/repeater/manager.zig`, `src/fuzzer/worker.zig`, `src/config/model.zig`, `src/config/toml.zig`, `src/config/validate.zig`, `src/config/reload.zig`, `src/tui/views/settings.zig` (future Appearance/Storage sections), `src/help/topics.zig`, `docs/charon.1`

---

## 1. Objective

Automatic cookie management: `Set-Cookie` responses update a per-session jar,
and Repeater/Fuzzer requests automatically carry the applicable cookies. This
is what makes authenticated testing seamless instead of copy-pasting session
tokens between tabs.

## 2. Current reality

- Proxy responses are stored raw in the `SessionStore`; `Set-Cookie` headers
  are visible but never parsed or reapplied.
- Repeater sends serialize the edited request as-is
  (`request_serializer.zig`); Fuzzer workers substitute `§…§` payloads only.
- A jar must be single-threaded-owned (UI thread) or mutex-protected: the
  Fuzzer worker pool reads it concurrently.

## 3. Requirements

### 3.1 Parsing and storage

1. `parse.zig`: RFC 6265 subset — `name=value` pairs plus attributes
   `Domain`, `Path`, `Expires`, `Max-Age`, `Secure`, `HttpOnly`, `SameSite`.
   Malformed pairs are skipped with a counter, never an error.
2. `Jar` keyed by `(host, path-prefix, name)`:
   - host matching per RFC 6265 §5.1.3 (dot-domain rules, exact match
     otherwise);
   - path prefix matching, longest path first for ordering;
   - expired entries evict lazily on access and on a periodic sweep;
   - bounded: max 1024 cookies, max 4 KiB per cookie value; eviction is
     LRU-by-last-use;
   - one mutex-guarded instance owned by the app; workers snapshot the
     applicable subset at job start (no per-request locking on the hot path).
3. Scope integration: only in-scope hosts are stored (capture scope from
   Spec 310); out-of-scope `Set-Cookie` is ignored with a telemetry counter.

### 3.2 Application

4. Proxy pass-through never rewrites client cookies (the jar is for
   Repeater/Fuzzer only) — capture-only, per the Stage 300 boundary.
5. Repeater `sendSelected`: when the jar has applicable cookies and the tab
   did not edit a `Cookie` header manually, attach/merge them before
   serialization; a manual `Cookie` header always wins (documented).
   Auto-attachment is a per-tab toggle (`/cookies`, default on when the jar
   is enabled).
6. Fuzzer: the baseline request captures applicable cookies once; workers
   replay that header (payload positions can still override it with `§…§`).
7. Redaction: `Cookie` and `Set-Cookie` values are redacted in logs and
   telemetry exactly like the existing clipboard/auth rules (Spec 311 §8).

### 3.3 Configuration and UI

8. Config:
   ```toml
   [cookies]
   enabled = true        # default true
   max_cookies = 1024
   max_value_bytes = 4096
   ```
   Parsed, validated, reloadable through the transactional reload path
   (Spec 510 §8 rules — one owner, apply atomically).
9. `/cookies` toggles auto-attach for the current Repeater/Fuzzer context;
   `/cookies list` shows host-scoped names (values redacted);
   `/cookies clear` requires confirmation.
10. Telemetry gains a `Cookies N` field; the Fuzzer baseline badge shows
    `cookies: N`.
11. Docs: `cookies` help topic + man page section; `check-docs` covers the new
    commands.

## 4. Acceptance tests

1. Parsing fixtures: simple pair, attributes, quoted values, multiple
   `Set-Cookie` headers, malformed lines (skipped, counted).
2. Matching matrix: exact host, dot-domain, subdomain, path prefix,
   `Secure`-only over TLS, expiry via `Max-Age` and `Expires`.
3. End-to-end: fixture server sets a session cookie; Proxy captures it;
   Repeater `/send` on the same host carries it upstream (fixture asserts
   the header); Fuzzer baseline includes it.
4. Manual `Cookie` header wins; auto-attach never duplicates a name.
5. Bounded: 2000-Set-Cookie flood keeps the jar at the cap without growth
   (RSS check under the Stage 508 gates).
6. `:cookies clear` confirm gate; reload changes take effect without restart.
7. Worker concurrency: 64-worker attack against a cookie-setting fixture
   shows no data race (thread-sanitizer-style stress test or deterministic
   snapshot verification).

## 5. Definition of done

- [ ] RFC 6265 subset parse + match with tests and malformed-input tolerance.
- [ ] Bounded, mutex-guarded jar with worker snapshots.
- [ ] Repeater/Fuzzer auto-attach with manual-header precedence.
- [ ] Scope + TLS constraints honored; redaction in all diagnostics.
- [ ] Config wired through validate/reload; `/cookies` family documented.
- [ ] No `catch {}` in new paths; `std.testing.allocator` leak-free.
