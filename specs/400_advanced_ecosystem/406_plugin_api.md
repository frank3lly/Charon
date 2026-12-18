# Sub-Spec 406 — Plugin API (Stable C ABI)

**Spec ID:** `406_plugin_api`  
**Parent:** [Stage 400](400_advanced_ecosystem.md)  
**Deliverable:** 400-09  
**Status:** Required for Stage 400  
**Depends on:** [410](410_performance.md) (profiling first: plugins are the biggest safety risk to the hot path)  
**Target files:** `src/plugin/api.zig` (new), `src/plugin/loader.zig` (new), `src/plugin/registry.zig` (new), `src/plugin/mod.zig` (new), `src/plugin/tests.zig` (new), `examples/plugins/*.zig`, `src/proxy/pipeline.zig` (hook points), `src/main.zig`, `src/config/model.zig`, `src/help/topics.zig`, `docs/charon1`, `docs/plugins.md` (new)

---

## 1. Objective

Let the community extend Charon without forking it: loadable `.so`/`.dylib`
modules with a stable C ABI that can observe and act on traffic, register
commands, and add help topics.

The design center is **traffic hooks** (the plugin analog of Proxy/Repeater
workflows), not arbitrary UI takeover. UI extension is explicitly deferred.

## 2. Scope decision

- In: `on_request`, `on_response` hooks with `Pass/Modify/Drop` actions;
  command registration (`:plugin <name> <args…>` style); help topics;
  lifecycle `init/deinit`; a first-party example plugin.
- Out: threads created by plugins; TUI widget registration; a scripting
  runtime (Lua/WASM — see PRD OQ-4, still open); sandboxing beyond documented
  trust boundaries; Windows `LoadLibrary` (ships with [408](408_windows.md)).

## 3. Requirements

### 3.1 ABI

1. `src/plugin/api.zig` defines the versioned surface:
   ```zig
   pub const ABI_VERSION: u32 = 1;

   pub const CharonApi = extern struct {
       abi_version: u32,
       // Read-only accessors into the exchange (borrowed, no ownership)
       get_method: *const fn (h: ExchangeHandle, out: [*]u8, cap: usize) callconv(.C) usize,
       get_header: *const fn (h: ExchangeHandle, name: [*:0]const u8, idx: usize, out: [*]u8, cap: usize) callconv(.C) usize,
       get_body: *const fn (h: ExchangeHandle, out: [*]u8, cap: usize) callconv(.C) usize,
       // Registration
       register_command: *const fn (p: PluginHandle, name: [*:0]const u8, usage: [*:0]const u8) callconv(.C) bool,
       register_help_topic: *const fn (p: PluginHandle, slug: [*:0]const u8, body: [*]const u8, len: usize) callconv(.C) bool,
       log: *const fn (p: PluginHandle, level: u8, msg: [*]const u8, len: usize) callconv(.C) void,
       alloc/…
   };

   pub const HookResult = extern enum(u8) { pass, modify, drop };
   ```
2. Plugin exports: `charon_plugin_abi() u32`, `charon_plugin_init(*CharonApi,
   PluginHandle) bool`, `charon_plugin_deinit() void`,
   `charon_on_request(ExchangeHandle) HookResult`,
   `charon_on_response(ExchangeHandle) HookResult`.
3. All strings are length-capped (≤ 4 KiB) and copied by the caller before
   the hook returns; a plugin never borrows Charon memory beyond the call.
4. ABI mismatches (wrong version) refuse to load with a readable log line;
   the app continues without the plugin.

### 3.2 Loader and lifecycle

5. `loader.zig` uses `dlopen`/`dlsym` (POSIX only in this spec); discovery
   from `<config>/plugins/*.so` plus `[plugins] paths = [...]` in config.
6. Load order is deterministic (sorted paths); a failing plugin is skipped,
   never fatal.
7. Hooks run on the **worker/connection thread that owns the exchange**, not
   the UI thread. A plugin that blocks stalls only that connection — but
   plugin hooks carry a deadline (default 25 ms, configurable): exceeding it
   logs a warning and continues with `pass`; repeat offenders (3 strikes)
   are disabled with a telemetry message.
8. `Modify` operates through a copy-then-replace API: the plugin builds the
   modified request/response through `CharonApi` writers, which enforce the
   same validation/serialization as the editor (an invalid modification is
   rejected, the original flows, a diagnostic is logged).
9. `Drop` maps to the existing drop path (502 for requests, close for
   responses).

### 3.3 Commands, help, safety

10. Plugin commands appear in the registry as `:<plugin>:<name>` (namespaced,
    no collisions with built-ins) and show in dock suggestions with a
    `PLUGIN` scope label; they are documented automatically in `check-docs`
    via the registered help topic.
11. Config:
    ```toml
    [plugins]
    enabled = false   # opt-in; default off
    paths = []
    hook_timeout_ms = 25
    ```
12. Docs must state the trust model plainly: plugins run in-process with full
    access; Charon is a MITM tool, so a malicious plugin could read all
    traffic. Only install plugins you audit.
13. Example plugin (`examples/plugins/logger.zig`): logs method/host/status
    to a file through `log`, registers `:logger:stats`, builds with
    `zig build-lib -dynamic`.

## 4. Acceptance tests

1. Example plugin builds, loads, and its command appears in the dock with a
   `PLUGIN` label and works end-to-end.
2. `Modify` hook rewrites a header; upstream fixture receives the rewrite;
   serialized bytes pass the standard validator.
3. Invalid modification is rejected without dropping the original.
4. `Drop` produces the standard 502 path; telemetry marks the plugin.
5. A plugin that sleeps 100 ms per hook trips the deadline, logs, and is
   disabled after 3 strikes; traffic continues.
6. ABI-1 vs ABI-0 mismatch refuses load; the app runs without it.
7. Load failure at startup is a warning; `SIGHUP` reload picks up newly
   added plugins (opt-in enabled).
8. `check-docs` passes with plugin topics; `docs/plugins.md` review checklist
   included.

## 5. Definition of done

- [ ] Versioned C ABI, documented, with the example plugin as the reference.
- [ ] Deadline-bounded hooks on worker threads; strikes disable repeat
      offenders.
- [ ] Modify validated through the standard serializer; Drop on the standard
      path.
- [ ] Namespaced commands + help topics visible in dock/docs/`check-docs`.
- [ ] Opt-in config; reload-aware; failing plugin never fatal.
- [ ] Trust model documented; no plugin may allocate unbounded (all API
      writes length-checked).
