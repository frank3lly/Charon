# Sub-Spec 208: Portable Readiness Event Loop

**Spec ID:** `208_kqueue_backend`  
**Parent:** [200_intercept_repeater.md](200_intercept_repeater.md)  
**Depends on:** `201_intercept_gate`, `204_repeater`  
**Status:** Required for Stage 200

## 1. Objective

Replace backend-specific readiness calls with one compile-time-selected interface backed by epoll on Linux and kqueue on macOS and BSD. Proxy and Repeater networking must use only this interface.

## 2. Required files

Create:

- `src/net/event_loop.zig`
- `src/net/linux_epoll.zig`
- `src/net/posix_kqueue.zig`
- `src/net/event_loop_tests.zig`

Refactor listener, connection pipeline, Repeater client, and `build.zig`. After this change, no application module outside `linux_epoll.zig` may import Linux epoll types or constants, and no module outside `posix_kqueue.zig` may use kqueue types or constants.

## 3. Public interface

`event_loop.zig` must export:

```zig
pub const Token = u64;

pub const Interest = packed struct {
    read: bool = false,
    write: bool = false,
};

pub const ReadyEvent = struct {
    token: Token,
    readable: bool,
    writable: bool,
    hangup: bool,
    error_ready: bool,
    backend_error_code: i64,
};

pub const EventLoop = struct {
    pub fn init(allocator: std.mem.Allocator) !EventLoop;
    pub fn deinit(self: *EventLoop) void;
    pub fn add(self: *EventLoop, fd: std.posix.fd_t, token: Token, interest: Interest) !void;
    pub fn modify(self: *EventLoop, fd: std.posix.fd_t, token: Token, interest: Interest) !void;
    pub fn remove(self: *EventLoop, fd: std.posix.fd_t) !void;
    pub fn wait(self: *EventLoop, out: []ReadyEvent, timeout_ns: ?u64) !usize;
};
```

`out.len` must be nonzero. `timeout_ns == null` waits indefinitely, `0` polls, and a positive value waits no longer than that duration except for scheduler delay and interrupted-system-call retry. `wait` returns no more than `out.len` initialized events.

`add` with an already registered descriptor returns `error.AlreadyRegistered`. `modify` on an unknown descriptor returns `error.NotRegistered`. `remove` on an unknown or already-closed descriptor succeeds. Registering neither read nor write is valid and keeps only backend metadata; it produces no data-readiness events.

## 4. Token contract

Never use a raw pointer as a kernel user-data value. The owner creates a token containing a resource kind, table slot, and generation:

```text
bits 63..56: ResourceKind
bits 55..32: generation (24 bits)
bits 31..0 : slot index
```

`ResourceKind` values are fixed: `1` listener, `2` proxy connection, `3` Repeater connection, `4` resolver notification, `5` signal notification. Zero is invalid. Generation starts at 1 per slot, increments before slot reuse, and may not wrap to zero; exhausted slots are retired.

The dispatcher decodes the token and verifies kind, slot bounds, live state, and generation before accessing a resource. A stale event is ignored. Closing follows this order: remove registration, close descriptor, increment/retire generation, then free resource state.

## 5. Common readiness semantics

- Readiness is level-triggered on both backends.
- A handler drains `accept`, `read`, or `write` until it completes, reaches its protocol limit, or returns `WouldBlock`.
- `hangup` and `error_ready` do not imply all buffered input was consumed. The owner must attempt its state-appropriate read or read `SO_ERROR` before closing.
- Multiple native events for one token in one wait call are coalesced by OR-ing flags. Preserve first-seen token order.
- Kernel-reported errors become `error_ready`. `backend_error_code` is zero for
  epoll readiness and the nonzero kqueue `EV_ERROR` data value when present;
  structural syscall failures from `wait`, `add`, or `modify` are returned as Zig
  errors.
- Retry `wait`, add/modify operations, accept, connect, read, and write on `EINTR`.
- File descriptors must be nonblocking before `add`.

The wrapper may allocate during `init` and registration-table growth. `wait` must not allocate after `init` has reserved capacity for the maximum configured descriptors.

## 6. Linux epoll mapping

`linux_epoll.zig` uses `epoll_create1(EPOLL_CLOEXEC)` and level-triggered registrations. It maps:

- read to `EPOLLIN`;
- write to `EPOLLOUT`;
- hangup to `EPOLLHUP | EPOLLRDHUP`;
- error readiness to `EPOLLERR`.

Do not set `EPOLLET` or `EPOLLONESHOT`. Always request `EPOLLERR | EPOLLHUP | EPOLLRDHUP` for a registered descriptor, even when Interest contains neither data flag. Store Token in `epoll_event.data.u64`. `remove` ignores `ENOENT` and `EBADF` to satisfy the common idempotent contract.

Convert positive nanoseconds to epoll milliseconds by rounding up. Clamp to `std.math.maxInt(i32)`. Null maps to `-1`; zero maps to `0`.

## 7. kqueue mapping

`posix_kqueue.zig` uses `std.posix.kqueue` and `std.posix.kevent`. It maintains per-descriptor registration metadata because read and write are separate filters.

- read uses `EVFILT_READ`;
- write uses `EVFILT_WRITE`;
- adding an enabled filter uses `EV_ADD | EV_ENABLE`;
- disabling an existing filter uses `EV_DISABLE`, not `EV_DELETE`;
- removal deletes both filters with `EV_DELETE`, ignoring `ENOENT` and `EBADF` only;
- `EV_EOF` maps to hangup;
- `EV_ERROR` maps to error readiness, and a nonzero event `data` is retained as the backend diagnostic for tests/logging;
- Token is copied through `udata` using an integer-pointer round trip and is never
  dereferenced. Assert at compile time that `@bitSizeOf(usize) >= 64` for a supported
  kqueue build.

On initial `add`, install both read and write filters in a disabled state, then enable requested filters in the same changelist. `modify` only enables or disables filters whose state changed and updates Token on both filters. If any changelist operation fails, query/reapply the previous enabled state before returning; metadata changes only after the whole operation succeeds.

Convert nanoseconds to `timespec` seconds and nanoseconds exactly. Null passes a null timeout pointer. Retry `kevent` on `EINTR` with a recomputed remaining deadline.

Unlike epoll, kqueue cannot report socket EOF while both data filters are disabled without also waking repeatedly for unread data. Therefore a parked intercepted connection disables both filters. Disconnect is detected when it is resumed or when the held-request timeout removes it. Code must not leave EVFILT_READ enabled merely to observe EOF while intentionally refusing to read.

## 8. Compile-time selection

Selection must be compile-time only:

- `.linux` imports and aliases `linux_epoll.zig`;
- `.macos`, `.freebsd`, `.netbsd`, `.openbsd`, and `.dragonfly` import and alias `posix_kqueue.zig`;
- every other target fails compilation with `@compileError("Charon requires epoll or kqueue")` when the executable is built.

Backend files must guard target-specific declarations so `zig build test -Dtarget=<target>` does not semantically analyze unavailable OS APIs. Common model and parser unit tests must remain buildable for supported cross targets even when they cannot run.

## 9. Main-loop integration

There is exactly one readiness loop on the main thread. In each iteration it:

1. drains resolver and signal notifications;
2. computes the nearest held-request, connection, Repeater, and status-message deadline;
3. calls `wait` with that duration;
4. dispatches all returned events after token validation;
5. advances expired timers in deterministic order: held requests by ExchangeId, proxy connections by token, Repeater sends by tab ID;
6. applies queued application actions;
7. renders at most once if state is dirty.

Newly created descriptors are registered before their state becomes externally selectable. Interest is modified immediately after every state transition:

- listener: read;
- receiving request/response: read;
- nonblocking connect and pending write: write;
- TLS handshake: whichever read/write direction the TLS engine reports; if it cannot distinguish, both;
- held request: neither, subject to the kqueue rule above;
- closed/terminal: removed.

Never block the loop on DNS, connect, TLS handshake, socket I/O, export I/O, or sleeps. Work budgets per iteration are fixed at 64 accepts, 256 KiB read per connection, 256 KiB write per connection, and 256 dispatched native events; reaching a budget marks the resource for the next zero-timeout iteration.

## 10. Error and shutdown behavior

Registration failure closes the new descriptor and deinitializes its pending resource. A recoverable per-socket error terminates only that socket and emits one diagnostic. Event-loop creation or persistent wait failure is fatal and reaches the application boundary.

Shutdown stops accepting, cancels active operations, removes registrations, closes owned descriptors, joins resolver/export workers, deinitializes backend metadata, and finally closes the backend descriptor. No worker may enqueue after its notification descriptor is closed.

## 11. Tests and acceptance criteria

The backend-independent contract suite must run against the native backend using nonblocking `socketpair`/loopback sockets and cover add, duplicate add, modify, remove twice, zero interest, read readiness, write readiness, hangup, stale token rejection, coalescing, zero timeout, positive timeout, and EINTR injection where practical.

Linux tests must assert level-triggering, RDHUP, timeout round-up, and absence of `EPOLLET`. macOS/BSD tests must assert dual-filter state, enable/disable transitions, EOF mapping, stale events after descriptor reuse, timeout conversion, and no busy wake for a parked socket with unread input.

CI must run `zig build test` on Linux and macOS. It must also compile the executable for at least one supported kqueue target from Linux or document why the installed Zig sysroot cannot do so. Unsupported-target compilation must fail with the exact compile error.

This spec is complete only when all proxy and Repeater sockets use EventLoop, Linux-specific imports do not escape their backend file, a parked kqueue connection does not spin, and native test suites pass.
