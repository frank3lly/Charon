# Charon Plugin API (Spec 406)

Charon plugins are opt-in native shared libraries (`.so` on Linux/macOS,
`.dylib` on macOS) loaded in-process through a versioned C ABI. The design
center is traffic hooks; an extension cannot take over the TUI, register
widgets, or spawn threads.

## Trust model

**Plugins run in-process with full access to the Charon address space and all
intercepted traffic.** Charon is a MITM proxy, so a malicious plugin could read
every plaintext request and response, inspect credentials, or corrupt process
memory. There is no sandbox beyond the documented length caps on API writes.

**Only install plugins you audit.** Treat plugin `.so` files like executable
code from an untrusted network: review the source and build it yourself.

## ABI version 1

A plugin must export these C symbols:

| Symbol | Signature | Purpose |
| --- | --- | --- |
| `charon_plugin_abi` | `u32 (void)` | Return `ABI_VERSION` (1). A mismatch refuses load with a warning. |
| `charon_plugin_init` | `bool (*CharonApi, PluginHandle)` | Register commands/help topics; return false to skip loading. |
| `charon_plugin_deinit` | `void (void)` | Release plugin-owned resources. |
| `charon_on_request` | `HookResult (ExchangeHandle)` | Return 0 Pass, 1 Modify, or 2 Drop. |
| `charon_on_response` | `HookResult (ExchangeHandle)` | Return 0 Pass, 1 Modify, or 2 Drop. |
| `charon_plugin_on_command` | `usize (name, args, out, cap)` | Optional command handler (registered command name). |

`CharonApi` provides borrowed, length-capped accessors (`get_method`,
`get_host`, `get_status`, `get_header`, `get_body`, `get_raw`), registration
(`register_command`, `register_help_topic`), logging (`log`), bounded
allocation (`alloc`, `free`), and copy-then-replace writers
(`begin_replace`, `writer_append`, `writer_commit`, `writer_cancel`).
All strings are capped at 4 KiB and writer buffers at 4 MiB. A plugin never
borrows Charon memory beyond the hook call.

Modify builds a complete replacement request or response through the writer;
`writer_commit` validates it with the same serializer as the editor. Invalid
modifications are rejected with a diagnostic log and the original traffic
continues. Drop maps to the standard 502 path for requests and closes the
client connection for responses; telemetry records the plugin name.

Hooks run on the connection-owning thread with a deadline (`hook_timeout_ms`,
default 25 ms). Exceeding the deadline logs a warning and treats the result as
Pass. After 3 strikes the plugin is disabled and a telemetry marker is shown;
traffic continues normally.

## Configuration

```toml
[plugins]
enabled = false   # opt-in; default off
paths = []
hook_timeout_ms = 25
```

Discovery scans `<config-dir>/plugins/*.so` (plus `.dylib`) and the configured
`paths`, sorted lexicographically and de-duplicated. A failing plugin, missing
symbol, or ABI mismatch is a warning, never fatal. SIGHUP reload swaps the
plugin set transactionally and picks up newly added plugins when enabled.

## Commands and help

Plugin commands are namespaced as `:<plugin>:<name>` (for example
`:logger:stats`) so they cannot collide with built-ins. They appear in dock
suggestions with a `PLUGIN` scope label. Plugins can register help topics
shown by `:help <slug>`; check-docs verifies the static plugin documentation
and the plugin tests verify runtime topic registration.

## Example plugin

`examples/plugins/logger.zig` logs method/host/status through the API `log`
callback (and appends to `charon-logger.log`), registers `:logger:stats`,
and registers the `logger` help topic. Build it with:

```sh
zig build-lib -dynamic examples/plugins/logger.zig -femit-bin=logger.so
cp logger.so ~/.config/charon/plugins/logger.so
```

Enable `[plugins] enabled = true` in config.toml, then open the dock and run
`:logger:stats`. The suggestion appears with a `PLUGIN` label. See
`zig build plugins` for a build-integrated copy.

## Plugin review checklist

Use this review checklist before installing any plugin:

1. Audit the source and build reproducibility; pin the commit or hash.
2. Confirm the plugin exports only the documented ABI symbols and returns
   `charon_plugin_abi() == 1`.
3. Verify all writer paths stay within the 4 MiB cap and validate through
   `writer_commit`; invalid traffic must be rejected, not crash the process.
4. Check that hooks cannot block indefinitely and that slow/error paths return
   Pass without leaking allocations.
5. Confirm command names are namespaced and help topics are accurate; commands
   must not spoof built-ins or output untrusted terminal escapes.
6. Verify deinit releases plugin resources and that load failures are handled
   as warnings with the proxy still running.
7. Remember the trust model: plugins run in-process with full access to
   traffic. Only install plugins you audit.
