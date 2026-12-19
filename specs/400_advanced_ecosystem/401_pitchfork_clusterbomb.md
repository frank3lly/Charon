# Sub-Spec 401 — Pitchfork and Cluster Bomb Attack Types

**Spec ID:** `401_pitchfork_clusterbomb`  
**Parent:** [Stage 400](400_advanced_ecosystem.md)  
**Deliverables:** 400-01, 400-02  
**Status:** Implemented (2026-12-18) — both types produce byte-exact fixture sequences (lockstep zip and mixed-radix cartesian, last position fastest); per-position sources arm in order via repeated `/payloads`; cluster bomb shows the exact total and requires confirmation in the 10k–10M band, refuses beyond 10M; pitchfork truncation is a diagnostic; the payload pane lists every configured slot (also fixes the duplicated field rows, BUG-16). Remaining polish: results-table per-position payload display currently shows position 1's payload for multi-list rows.  
**Depends on:** Stage 500 exit (the fuzzer engine from Stage 300 is real and tested; do not start before the Stage 500 remaining column is empty)  
**Target files:** `src/fuzzer/model.zig`, `plan.zig`, `payload/source.zig`, `payload/mod.zig`, `controller.zig`, `dispatcher.zig`, `attack_runtime.zig`, `src/tui/widgets/payload_config.zig`, `src/tui/views/fuzzer.zig`, `src/config/model.zig`, `src/tui/command_registry.zig`, `src/help/topics.zig`, `docs/charon.1`, `src/fuzzer/attack_test.zig`

---

## 1. Objective

Add the two multi-list attack types that make the Fuzzer useful for real
multi-parameter testing:

- **Pitchfork** — one payload list per position, iterated in lockstep.
  Total requests = `min(list lengths)`.
- **Cluster Bomb** — the cartesian product of all lists.
  Total requests = `len(list1) × len(list2) × …`.

At the end, all four Burp attack types are available and produce byte-exact
request sequences verified against fixtures.

## 2. Current reality

- `AttackType` (`src/fuzzer/model.zig`) has `sniper` and `battering_ram`.
- `plan.zig` already centralizes enumeration in `taskForOrdinal(attack_type,
  ordinal, payload_count)` returning `TaskIndices`; extend it rather than
  scattering per-type logic into workers.
- Payload configuration today is a single source for all positions
  (`PayloadConfig` union in `payload/source.zig`); multi-list types need one
  source per position.
- The 2,000,000-result ledger, worker pool, and bounded payload sources from
  Stage 300/305 are the foundation — this spec changes *enumeration*, not
  storage or concurrency.

## 3. Requirements

### 3.1 Model and plan

1. Extend `AttackType` with `pitchfork` and `cluster_bomb` (stable labels
   `"Pitchfork"`, `"Cluster Bomb"`).
2. The draft model holds `payload_sources: []PayloadSource`, one per
   compiled position:
   - Pitchfork/Cluster Bomb: exactly one source per position (validation error
     otherwise).
   - Sniper/Battering Ram: keep the single-source form; empty extra slots are
     an error, not silently ignored.
3. `plan.zig` gains a checked enumeration:
   - Pitchfork: `ordinal` maps to the `ordinal`-th element of each list;
     the plan length is `min(lengths)`.
   - Cluster Bomb: mixed-radix decomposition of `ordinal` over the list
     lengths (last position fastest-varying, matching Burp); the plan length
     is the checked product (`u128` intermediate, refuse > 10,000,000 per the
     Stage 300 bounds).
   - All count arithmetic uses checked multiplication before narrowing.
4. Baseline request behavior is unchanged: one baseline send before the first
   attack request for every attack type.

### 3.2 Sources

5. `PayloadSource` is cloneable and immutable once the attack starts, exactly
   like the Stage 300/304 contract. Wordlist indexes remain bounded and
   built off-thread; `/payloads wordlist` can be repeated to assign a source
   per position in position order:
   - `/payloads wordlist PATH` with one position → old behavior.
   - With N positions and N sources configured → Pitchfork/Cluster Bomb armed.
6. Each source may be a different kind (wordlist + numeric range mix is legal).

### 3.3 Safety gate for Cluster Bomb

7. `/start` (and `:attack start`) with `cluster_bomb`:
   - computes and displays the exact total before starting;
   - refuses to start when the product exceeds 10,000,000 (`Too many requests`);
   - requires a confirmation between 10,000 and 10,000,000
     (`Cluster bomb will send N requests. Continue? [y/N]`).
8. Pause/resume/cancel semantics are identical to Sniper/Battering Ram,
   including worker join on cancel.

### 3.4 UI

9. The Payload Configuration pane lists each position's source (e.g.
   `Pos 1: wordlist users.txt (1000)`, `Pos 2: range 1..100`). Fields render
   exactly once (BUG-16 hygiene).
10. Telemetry shows the attack type label and the planned total.
11. Registry/usage strings: `/start` unchanged; the attack type is selected
    in the payload pane (cycle with `Enter`) — no new commands required.
    `check-docs` and the `fuzzer` help topic must cover both new types.

## 4. Acceptance tests

1. **Pitchrock fixture:** positions `§user§`, `§pass§`; lists
   `alice/bob` and `x/y/z`. Assert 2 requests: `alice:x`, `bob:y` — upstream
   byte fixtures, in order.
2. **Cluster bomb fixture:** same lists. Assert 6 requests in the documented
   order (`alice:x`, `alice:y`, `alice:z`, `bob:x`, …) — upstream byte
   fixtures.
3. Uneven Pitchfork: lengths 3 and 2 → exactly 2 requests; the longer list is
   truncated, and a diagnostic says so.
4. Cluster bomb of 50 × 40 × 30 (= 60,000) requires confirmation; `n` keeps
   the draft; `y` runs.
5. Cluster bomb of 1000 × 1000 × 1000 is refused without a network call.
6. Cancel during a Cluster Bomb run: all workers join; ledger count equals
   sent requests; no partial spool records.
7. Deterministic result ordering for both types survives sort + page fetch.

## 5. Definition of done

- [ ] Both types produce byte-exact fixture sequences.
- [ ] Checked arithmetic on all product/zip math; over-limit refused.
- [ ] Confirmation gate for 10k–10M; hard cap at 10M.
- [ ] Per-position sources validated; mixed kinds allowed.
- [ ] Payload pane renders one row per position with counts.
- [ ] Cancel/pause/resume pass with joins and no leaks
      (`std.testing.allocator`).
- [ ] Help topic `fuzzer`, man page, and `check-docs` updated.
