# Sub-Spec 410 — Performance Audit and Gates

**Spec ID:** `410_performance`  
**Parent:** [Stage 400](400_advanced_ecosystem.md)  
**Deliverable:** 400-13  
**Status:** Implemented (2026-12-18) — bench suite, committed dev-machine baseline, 20% regression report tool, nightly CI gate (machine-consistent cache baseline; see `.github/workflows/bench.yml`). The PRD's aspirational targets are published as *measured gaps*, not claims: startup ~24 ms meets <100 ms; proxy p50 ~5.6 ms against <1 ms; throughput ~177 req/s against 10k; Debug binary ~10.9 MB. The dedicated profiling pass (§3.3) remains: it runs after the rest of Stage 400 lands, so wins are attributed to finished features.  
**Depends on:** Stage 500 exit; run before [406](406_plugin_api.md) (plugins are the main new risk to the hot path)  
**Target files:** `bench/stage400.zig` (new), `bench/stage300.zig`, `build.zig`, `tools/bench_report.zig` (new), `README.md`, `specs/STATUS.md` (baseline table), `.github/workflows/ci.yml` (nightly job), `docs/charon.1`

---

## 1. Objective

Turn the PRD's aspirational numbers into measured baselines with regression
gates, publish them honestly, and profile the hot paths once the Stage 500
correctness work has settled. Performance work without a gate is a mood; this
spec makes it a number.

## 2. Current reality

- `bench/stage300.zig` exists (`zig build bench`, ReleaseSafe) covering
  Stage 300 invariants (scheduler rate, event-loop latency, spool).
- Stage 502 fixed the biggest performance lie: the test suite now completes
  in ~30 s. The measured Debug binary is ~10.9 MB, dynamically linked to
  OpenSSL — the "single static binary < 5 MB" PRD claim is **not** current
  reality and must be reported honestly until someone does the work.
- The PRD targets (cold start < 100 ms, RSS < 15 MB, ≥ 10 K req/s) have never
  been measured in CI.

## 3. Requirements

### 3.1 Benchmark suite

1. `bench/stage400.zig` (ReleaseSafe, `zig build bench-400`) measures, on the
   reference machine noted in the output:
   - cold start to first rendered frame (spawn + probe, headless mode from
     [602](../600_agent_mode/602_headless_runtime.md) makes this measurable);
   - idle RSS after first frame and under 10k exchanges;
   - plaintext passthrough latency p50/p95/p99 and throughput
     (`wrk -t4 -c100 -d30s` through the proxy, scripted and reproducible);
   - HTTPS MITM first-request latency (cache miss) and steady-state
     (cache hit);
   - Repeater send round-trip to a loopback fixture;
   - Fuzzer: synthetic no-network jobs/s (Stage 300 gate) plus a
     64-worker synthetic attack event-loop latency p99.
2. Every run prints machine identifier, Zig version, commit SHA, and raw
   numbers as JSON (single line per metric) — machine-readable first,
   pretty table second.
3. One command: `zig build bench-400 --summary all`; it never requires
   network access beyond loopback.

### 3.2 Baselines and gates

4. `tools/bench_report.zig` compares a fresh run against the committed
   baseline file (`bench/baseline-<target>.json`) and fails on >20 %
   regression in any metric (Stage 508's threshold convention).
5. Baselines are committed per tier (linux-x86_64 first; macos when a runner
   exists) with the reference hardware documented in the file header.
6. Nightly CI job runs the suite + report gate; PRs run a smoke variant
   (latency p95 + start only) to keep the mandatory path fast.

### 3.3 Profiling pass

7. One deliberate profiling session (not a witch hunt) with documented
   method:
   - `perf record`/`hotspot` (or `valgrind --tool=callgrind` where perf is
     unavailable) on the passthrough path and the render loop;
   - findings land as issues/spec deltas with before/after numbers;
   - obvious wins only: allocation in the frame path, per-event formatting,
     string copies in the parser's hot loop. No speculative rewrites.
8. The render loop target from the reference skill is checked: exactly one
   `write` per frame (already true after Stage 504 — assert it in the bench:
   a byte-counting writer proves 1 syscall/frame).

### 3.4 Honest publishing

9. README gains a **Measured performance** table: metric, target, measured,
   status (met / gap / measuring). The PRD's aspirational table stays, but
   the README table is the truth and links to the baseline files.
10. Binary size and `ldd` output ship alongside (Stage 502's truth report
    becomes part of the release notes in [411](411_release.md)).
11. `specs/STATUS.md` links the live baseline; every perf-affecting PR must
    touch the baseline or justify why it didn't (PR template checklist item).

## 4. Acceptance tests

1. `zig build bench-400 --summary all` completes < 10 min on the reference
   machine, printing all metrics with SHA + Zig version.
2. Inject a 25 % latency regression in a scratch build → the report gate
   fails naming the metric and both numbers.
3. Byte-counting writer assertion: 1 syscall/frame at 60 FPS for 10 s.
4. A deliberate micro-optimization lands with before/after numbers and a
   baseline update in the same PR.
5. README table matches the latest baseline file (checked in CI by
   `check-docs`-style comparison).

## 5. Definition of done

- [ ] Suite runs one command, emits JSON + human table, no external network.
- [ ] Committed baselines per tier with hardware notes; nightly gate at 20 %.
- [ ] Profiling findings documented with numbers; landed fixes measured.
- [ ] README publishes measured truth vs PRD targets.
- [ ] Frame-path syscall assertion locked in.
