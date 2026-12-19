# Sub-Spec 402 — Grep/Extract and Chained Fuzzing

**Spec ID:** `402_grep_extract`  
**Parent:** [Stage 400](400_advanced_ecosystem.md)  
**Deliverables:** 400-03, 400-04  
**Status:** Implemented (2026-12-19) — pure-Zig bounded one-capture-group regex (`src/fuzzer/extract.zig`, ≤128-byte pattern, init-time validation with stable errors for empty/oversized/>1 group/lookaround/backrefs/invalid/complex, zero-allocation match path with step cap and 256 KiB subject cap + oversized counter). Workers capture a bounded response prefix and extract before publishing; extracts persist in a parallel fixed 130-byte slot ledger alongside the unchanged 256-byte CRC record file, flow through sorting/paging/ResultService, and render in a new Extract column (after Time, clips with `…`, `—` for misses; column visibility computed). `/extract <pattern>` (rest-of-line verbatim), `/extract clear`, `/extract` status, `/chain start` (completed run with N>0 extracts, confirm gate for dirty draft, busy flag cleared on decline, source attack recorded, bounded at 100,000 values) and `/chain status` work; chained values install as an in-memory payload source that mixes with `/payloads` slots in Pitchfork/Cluster Bomb and survives the new attack until the draft is replaced. Payload Configuration shows Extract pattern/match count and Chain source/slot summary. 100k adversarial fuzz-smoke with printed seed passes; 434/434 tests, check-docs, check-files, integration green; live PTY verified extraction column (`ABC123`), 2 match count, `/chain start` draft, and chained run sending `q=ABC123` upstream.  
**Depends on:** [401](401_pitchfork_clusterbomb.md) (result plumbing), Stage 500 exit  
**Target files:** `src/fuzzer/result.zig`, `result_service.zig`, `result_spool.zig`, `src/intercept/pattern.zig` (new bounded regex module or extension), `src/fuzzer/extract.zig` (new), `src/tui/widgets/fuzzer_results.zig`, `src/tui/command_registry.zig`, `src/help/topics.zig`, `docs/char.1`, `src/fuzzer/attack_test.zig`

---

## 1. Objective

Let the Fuzzer answer *"which payloads produced an interesting response?"* and
*"can we chain that into a second attack?"*:

1. **Grep/extract** — run a bounded regex with one capture group over every
   fuzz response; store the match per result; show an `Extract` column.
2. **Recursive/chained fuzzing** — promote the extracted values of a finished
   attack into the payload source for the next attack on the same template.

## 2. Current reality

- Results are a fixed-record disk ledger written by `ResultService`
  (`result_spool.zig`); the TUI pages them. Any per-result extraction must be
  part of the fixed record or a parallel bounded store — do not break the
  ≤4 MiB UI-model contract from Spec 305.
- A bounded regex engine already exists: `intercept/pattern.zig` `PathRegex`
  (64-byte pattern, atomic oversized-path counter, no capture groups). Extend
  or extract it into a shared bounded module; do not add an unbounded engine
  or a C regex dependency.

## 3. Requirements

### 3.1 Bounded extraction engine

1. `src/fuzzer/extract.zig`:
   - `ExtractPattern.init(allocator, pattern) !ExtractPattern` — validates at
     configuration time, never at match time.
   - One capture group max; more is a configuration error.
   - Pattern length ≤ 128 bytes; subject capped at the fuzz response size
     already bounded by the worker contract.
   - `matchFirst(subject) ?[]const u8` returns a slice into the subject (zero
     copy) or null. No allocation on the match path.
   - Unsupported constructs (backreferences, lookahead) fail at `init` with a
     stable message, not at runtime.
2. Matching runs on the worker that produced the result, before the
   `ResultEnvelope` is published — extraction never runs on the UI thread.
3. The extract column is part of the result record: fixed inline buffer
   (≤ 128 bytes) or a parallel spool keyed by result ordinal; either way the
   paged UI never holds more than the current page's extracts.

### 3.2 Configuration and commands

4. Registry additions (documented in help `fuzzer` + man page, per
   `check-docs`):
   - `/extract <pattern>` — set the pattern; validated immediately.
   - `/extract clear` — remove it.
   - `/extract` — show the active pattern and per-run match count.
5. Payload Configuration shows the active pattern and whether the Extract
   column is populated.
6. Results table gains an `Extract` column (after `Time`): the captured group,
   or `—`. Column widths are computed; long values clip with `…`, never wrap.

### 3.3 Chained attacks

7. `/chain start` (only with a completed attack that has N > 0 extracts):
   - creates a new draft from the same template;
   - installs the previous run's extracts as an in-memory payload source
     (bounded by the extract cap, e.g. 100,000 values);
   - requires confirmation when it would overwrite a dirty draft;
   - the chain reference (source attack id) is recorded in the model.
8. Chained sources behave exactly like wordlists for enumeration, including
   Pitchfork/Cluster Bomb mixing.
9. `/chain status` shows the source attack, extract count, and target
   position. A chained source survives cancel of the *new* attack; it is
   freed when the draft is cleared.

### 3.4 Safety

10. Patterns are untrusted-adjacent input: match on the worker's bounded
    subject copy; a pathological pattern must hit the existing bounded-engine
    step cap (extend the `PathRegex` counter pattern), never hang.
11. Diagnostics never log response bodies or captured values; the UI shows
    them, logs do not.

## 4. Acceptance tests

1. Fixture responses containing `name="csrf" value="ABC123"`; pattern
   `value="([^"]+)"` → Extract column shows `ABC123` on matching rows only.
2. Non-matching rows show `—`; count matches the grep summary.
3. Invalid/unsupported pattern fails at `/extract` with a stable message and
   does not modify the run state.
4. Oversized subject: extraction truncates with a counter, no crash, no
   unbounded loop (fuzz-smoke corpus of 100k adversarial pattern/subject
   pairs with a seed printed on failure).
5. `/chain start` after a 3-extract run produces a draft whose plan length is
   exactly 3; upstream fixtures receive the extracted values.
6. Extract survives result paging, sorting, and app restart of the ledger
   files (records remain fixed-size; no UI-memory growth at 2M results).
7. `check-docs`, help topics, and the man page cover the new commands.

## 5. Definition of done

- [ ] Bounded one-group regex with init-time validation and a step cap.
- [ ] Extraction on workers; fixed-record storage; paged UI bounded.
- [ ] `/extract`, `/extract clear`, `/chain start`, `/chain status` work.
- [ ] Chained source is bounded, confirm-gated, and replayable.
- [ ] Adversarial fuzz-smoke passes with printed seeds.
- [ ] Docs/help/man synchronized; `catch {}`-free new code paths.
