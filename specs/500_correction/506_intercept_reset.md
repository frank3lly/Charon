# Sub-Spec 506 — Intercept Toggle and Proxy Reset

**Spec ID:** `506_intercept_reset`  
**Parent:** [Stage 500](500_correction.md)  
**Deliverable:** 500-06  
**Status:** Required  
**Depends on:** [503](503_design_fidelity.md)  
**Target files:** `src/intercept/controller.zig`, `src/tui/app.zig`, `src/tui/view.zig`, `src/proxy/pipeline.zig`, `src/config/model.zig`, `src/config/toml.zig`, integration fixtures

---

## 1. Objective

Make interception toggling predictable. When the user turns interception off, the
Proxy tab must not keep showing a held request, an `INTERCEPT` pill, a stale editor,
or a queue that no longer exists. When the user turns it on, the app must not show
leftovers from the previous session.

The backlog phrase is: *"the proxy tab needs to clear when toggle interception."*
This sub-spec makes that concrete. It distinguishes three different things that could
be "cleared" and defines which one happens automatically:

| State | Cleared on toggle off? | Rationale |
|---|---|---|
| **Held queue and held editor** | **Yes, always** | They are intercept-session state, not history |
| **Intercept mode / selection / telemetry pill** | **Yes, always** | Stale mode is a lie |
| **Captured Proxy history** | **No, by default** | History is evidence; deleting it on a toggle is destructive |
| **Captured history, opt-in** | **Yes, if configured** | Some users want a clean slate per interception session |

---

## 2. Current behavior and why it feels broken

`InterceptController.toggle` (`src/intercept/controller.zig:295`) does this:

```zig
if (self.enabled) {
    self.enabled = false;
    _ = self.forwardAll(listener, session_store, event_ring);
    return false;
} else {
    self.enabled = true;
    return true;
}
```

It forwards the queue, but it does **not** reset:

- `App.mode` (can remain `.intercept`);
- `selected_queue_index`;
- held editors in `App.held_editors`;
- the Proxy Request pane's loaded held request;
- the response viewer / selected exchange;
- the action-bar state (if the action bar is enabled);
- the status message.

The queue length becomes zero, but the next render can still show the old held
request and an `INTERCEPT` telemetry pill. That is the stale tab the user sees.

There are three more intercept bugs in the same path:

- `[[intercept.rules]]` is parsed and validated but never installed on the controller,
  so enabling interception holds every non-CONNECT request.
- Parked held connections are still subject to the listener's 30 s idle sweep, while
  the intercept timeout defaults to 120 s. A request held longer than 30 s loses its
  connection before it can be forwarded/dropped.
- Forward/drop publishes a copied event but does not update `conn.current_event`, so
  the final history row can still say `intercepted` after the request was forwarded.

---

## 3. Required state machine

### 3.1 Toggle off

When `/intercept` (or `:intercept off`) is executed while enabled:

1. If the queue is non-empty, apply the configured disable policy:
   - `forward` (default): forward every held request in FIFO order, exactly once;
   - `drop`: drop every held request with a `502 Bad Gateway` response.
2. Clear the queue and reset `selected_queue_index` to 0.
3. Deinitialize and remove every held editor for the cleared requests.
4. Set `App.mode = .normal` unless a confirmation/dock is open.
5. Set Proxy focus to History.
6. Clear the Proxy Request viewer and reload it from the selected completed exchange,
   or show the empty state if no exchange is selected.
7. Reload/clear the Proxy Response viewer the same way.
8. Set the status message:
   - `Interception disabled — N forwarded`
   - `Interception disabled — N dropped`
   - `Interception disabled` when the queue was empty.
9. Recompute the action bar/telemetry state from live data.
10. Keep captured history unless the opt-in clear is enabled.

### 3.2 Toggle on

When interception is enabled:

1. Clear any stale held selection and held editor state.
2. Do not clear history.
3. Set the status message `Interception enabled`.
4. `App.mode` becomes `.intercept` only when the queue has a held request; otherwise
   it stays `.normal` and the telemetry shows the listener/intercept state from the
   controller.

### 3.3 Rapid toggles

- Off → on → off must not double-forward a request.
- A request forwarded by the first off must not reappear in the second queue.
- A held editor removed by the first off must not be used by the second on.
- If a forward fails, the request is resolved with an error event and the status
  message reports the failure; it is not silently lost.

### 3.5 Toggle while a request is being edited

- If the held request has unsaved edits, the disable policy still applies.
- Default policy forwards the **edited** bytes if they are valid; if invalid, do not
  forward an invalid request. Keep it held and show `Fix or drop the held request
  before disabling interception`, or drop it if the policy is `drop`.
- This must be explicit and tested.

### 3.6 Rules, timeouts, and final state

- Install `[[intercept.rules]]` on the controller at startup and after reload. A
  request is held only if it matches an enabled rule. Empty rules mean "match all"
  and that must be documented in the UI.
- Parked held connections are exempt from the listener idle sweep. The intercept
  deadline is the only timeout until forward/drop/auto-forward.
- Forward, drop, and timeout update both the published event and `conn.current_event`
  so the final history row reflects the terminal state.
- The action-bar label derives from `controller.enabled`, not only queue occupancy:
  `Intercept: on` must appear immediately after enabling, before the first request.

---

## 4. Configuration

Add to `[intercept]`:

```toml
[intercept]
enabled = false
queue_depth = 100
held_timeout_ms = 120000
on_disable = "forward"          # "forward" | "drop"
clear_history_on_toggle = false # opt-in destructive behavior
```

Add to `[ui]`:

```toml
[ui]
# Optional: show a confirmation before clearing history on toggle
confirm_clear_on_toggle = true
```

Semantics:

- `on_disable = "forward"` preserves the current intent and is the default.
- `on_disable = "drop"` is useful for red-team workflows where held traffic must not
  leak.
- `clear_history_on_toggle = true` clears the session store, event list, visible
  filtered list, selected index, and both Proxy viewers when interception is toggled
  **off or on**? Choose one: clear on **enable** is the "fresh session" reading; clear
  on **disable** is "clean up after intercepting". Define it as **on enable** to avoid
  deleting evidence immediately after the user forwards it. If the user means "clear
  when I toggle" generically, the config name makes the behavior explicit.
- Whichever direction is chosen, the confirmation prompt is shown when history is
  non-empty and `confirm_clear_on_toggle = true`.

Update `src/config/model.zig`, `toml.zig`, validation, and config tests. Unknown values
are a config error, not a silent fallback.

---

## 5. TUI reset details

### 5.1 Proxy tab empty state

When there is no selected exchange after a reset:

```
1 HISTORY  0 events
  No captured traffic yet.
2 REQUEST
  Select an exchange to inspect its request.
3 RESPONSE
  Select an exchange to inspect its response.
```

No stale held request text, no `INTERCEPT` pill, no countdown.

### 5.2 Telemetry

- `is_intercept_held` must be `queue.len > 0`, not "was held recently".
- `intercept_current/total` must be `0/0` when empty.
- `auto_forward_sec` must be `null` when empty.
- The mode pill is `NORMAL` unless a held request is actually selected.

### 5.3 Action bar (when enabled)

- Recompute from `getProxyState()` after the reset.
- No `Forward`/`Drop` actions when the queue is empty.
- `Intercept: off` reflects the controller, not a cached label.

### 5.4 Held editors

`App.held_editors` is keyed by exchange id. On reset:

- remove and deinit every entry for cleared requests;
- assert the map is empty when the queue is empty;
- do not leak allocations (test with `std.testing.allocator`).

---

## 6. Tests

### 6.1 Unit tests

- `toggle` off with 0, 1, and N held requests.
- Forward policy: every request reaches the fixture exactly once.
- Drop policy: every request gets a 502 and no upstream call.
- Queue, selected index, held editors are empty after reset.
- Double toggle does not duplicate.
- Invalid edited held request behavior.
- `clear_history_on_toggle` behavior and confirmation.
- Rule matching: host/path/method/content-type; non-matching passthrough; empty rules.
- Held >30 s: connection remains, auto-forward fires at the intercept deadline.
- Final event state after forward/drop/timeout is `forwarded`/`dropped`/`timeout`, not
  `intercepted`.

### 6.2 Integration/PTY test

1. Start a fixture server and Charon.
2. Enable intercept.
3. Send two requests through the proxy; both are held.
4. Capture the frame: `INTERCEPT`, `Intercepted 1/2`, held request visible.
5. Execute `/intercept` to disable.
6. Assert:
   - fixture received both requests exactly once;
   - `queue.len == 0`;
   - app mode is `normal`;
   - telemetry has no `INTERCEPT`, no `Intercepted`, no countdown;
   - Proxy Request/Response show the selected completed exchange or the empty state;
   - action bar (if enabled) shows `Intercept: off`, no Forward/Drop;
   - no held editors remain;
   - no allocations leak.
7. Toggle on/off again; assert no stale state and no double-forward.

### 6.3 Visual regression

Add golden frames for:

- Proxy with a held request (intercept on);
- Proxy immediately after toggle off (empty queue, no held text);
- Proxy after toggle off with captured history present.

---

## 7. Definition of done

- [ ] Toggle off clears queue, selection, held editors, mode, and stale viewers.
- [ ] Toggle on clears stale held state and does not clear history.
- [ ] `on_disable` forward/drop policies work and are tested.
- [ ] `clear_history_on_toggle` is opt-in, documented, and confirmed.
- [ ] Telemetry never shows `INTERCEPT` with an empty queue.
- [ ] Proxy empty state is explicit and readable.
- [ ] Rapid toggles do not duplicate or lose requests.
- [ ] No held-editor leaks.
- [ ] Integration test with two held requests passes.
- [ ] Golden frames for held and post-toggle states pass.
- [ ] `STATUS.md` records BUG-13 as fixed with evidence.
