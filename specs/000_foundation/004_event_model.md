# Sub-Spec 004: Event Model & Lock-Free MPSC Ring Buffer

**Spec ID:** `004_event_model`  
**Parent Phase:** [000_foundation](000_foundation.md)  
**Deliverable ID:** `000-05`  
**Target Zig Version:** `0.14.0`  
**Target Files:**
- `src/event/event.zig`
- `src/event/ring_buffer.zig`
- `src/event/mod.zig`

---

## 1. Overview & Goal

The Event Bus connects the multi-threaded proxy network engine to the single-threaded TUI and storage components. It must satisfy three non-negotiable requirements:
1. **Multi-Producer, Single-Consumer (MPSC):** Multiple proxy worker threads can publish events concurrently without locking or blocking.
2. **Lock-Free Bounded Ring Buffer:** Uses atomic operations with explicit Acquire/Release memory ordering and power-of-2 capacity.
3. **Bounded & Overwriting:** If the buffer fills up, the oldest events are cleanly overwritten and a `dropped_count` metric is incremented.

```
Proxy Worker Thread 1 ──┐
Proxy Worker Thread 2 ──┼──▶ [ Lock-Free MPSC Ring Buffer ] ──▶ Single Consumer (TUI Thread)
Proxy Worker Thread N ──┘     (Capacity: 65,536 power-of-2)
```

---

## 2. Technical Constraints & Zig 0.14.0 API Specifics

1. **Atomics in Zig 0.14.0:** Use `std.atomic.Value(T)` with memory orderings:
   - `std.builtin.AtomicOrder.acquire`
   - `std.builtin.AtomicOrder.release`
   - `std.builtin.AtomicOrder.monotonic`
   - `std.builtin.AtomicOrder.seq_cst`
2. **Cache-Line Alignment:** Producer index (`head`) and consumer index (`tail`) MUST be separated onto different 64-byte cache lines using `align(64)` to eliminate false sharing.
3. **Fixed-Size Inline Event Payload:** Event slots store copies of key summary fields (method, host, path, status, sizes) using fixed inline byte arrays (`[N]u8`) so that ring buffer entries are self-contained values requiring zero pointer dereferences or heap allocations.

---

## 3. Data Structures & Types (`src/event/event.zig`)

```zig
const std = @import("std");

pub const Direction = enum(u8) {
    request,
    response,
};

pub const EventState = enum(u8) {
    passthrough,
    intercepted,
    dropped,
    modified,
};

pub const Event = struct {
    pub const MAX_METHOD_LEN = 16;
    pub const MAX_HOST_LEN = 128;
    pub const MAX_PATH_LEN = 256;
    pub const MAX_CONTENT_TYPE_LEN = 64;

    id: u64,
    timestamp_ns: i128,
    duration_ns: u64,
    direction: Direction,
    state: EventState,

    // Inline summary strings
    method: [MAX_METHOD_LEN]u8,
    method_len: u8,

    host: [MAX_HOST_LEN]u8,
    host_len: u16,

    path: [MAX_PATH_LEN]u8,
    path_len: u16,

    status: ?u16, // null for standalone request events

    content_type: [MAX_CONTENT_TYPE_LEN]u8,
    content_type_len: u8,

    req_body_len: u64,
    res_body_len: u64,

    pub fn init() Event {
        return .{
            .id = 0,
            .timestamp_ns = 0,
            .duration_ns = 0,
            .direction = .request,
            .state = .passthrough,
            .method = undefined,
            .method_len = 0,
            .host = undefined,
            .host_len = 0,
            .path = undefined,
            .path_len = 0,
            .status = null,
            .content_type = undefined,
            .content_type_len = 0,
            .req_body_len = 0,
            .res_body_len = 0,
        };
    }

    pub fn setMethod(self: *Event, slice: []const u8) void {
        const copy_len = @min(slice.len, MAX_METHOD_LEN);
        @memcpy(self.method[0..copy_len], slice[0..copy_len]);
        self.method_len = @intCast(copy_len);
    }

    pub fn getMethod(self: Event) []const u8 {
        return self.method[0..self.method_len];
    }

    pub fn setHost(self: *Event, slice: []const u8) void {
        const copy_len = @min(slice.len, MAX_HOST_LEN);
        @memcpy(self.host[0..copy_len], slice[0..copy_len]);
        self.host_len = @intCast(copy_len);
    }

    pub fn getHost(self: Event) []const u8 {
        return self.host[0..self.host_len];
    }

    pub fn setPath(self: *Event, slice: []const u8) void {
        const copy_len = @min(slice.len, MAX_PATH_LEN);
        @memcpy(self.path[0..copy_len], slice[0..copy_len]);
        self.path_len = @intCast(copy_len);
    }

    pub fn getPath(self: Event) []const u8 {
        return self.path[0..self.path_len];
    }

    pub fn setContentType(self: *Event, slice: []const u8) void {
        const copy_len = @min(slice.len, MAX_CONTENT_TYPE_LEN);
        @memcpy(self.content_type[0..copy_len], slice[0..copy_len]);
        self.content_type_len = @intCast(copy_len);
    }

    pub fn getContentType(self: Event) []const u8 {
        return self.content_type[0..self.content_type_len];
    }
};
```

---

## 4. Lock-Free MPSC Ring Buffer Implementation (`src/event/ring_buffer.zig`)

### 4.1 Slot & Ring Layout

```zig
const std = @import("std");
const Event = @import("event.zig").Event;

pub fn RingBuffer(comptime Capacity: usize) type {
    comptime {
        if (!std.math.isPowerOfTwo(Capacity)) {
            @compileError("RingBuffer Capacity must be a power of 2");
        }
    }

    return struct {
        const Self = @this();
        pub const CAPACITY = Capacity;
        pub const MASK = Capacity - 1;

        const Slot = struct {
            /// Sequence counter for synchronization between producers and consumer
            sequence: std.atomic.Value(u64),
            event: Event,
        };

        // Cache-line aligned fields to prevent false sharing
        head: std.atomic.Value(u64) align(64),
        _pad1: [64 - @sizeOf(std.atomic.Value(u64))]u8 = undefined,

        tail: u64 align(64), // Only accessed by single consumer
        _pad2: [64 - @sizeOf(u64)]u8 = undefined,

        dropped_count: std.atomic.Value(u64) align(64),
        _pad3: [64 - @sizeOf(std.atomic.Value(u64))]u8 = undefined,

        slots: []Slot,
        allocator: std.mem.Allocator,

        pub fn init(allocator: std.mem.Allocator) !*Self {
            const self = try allocator.create(Self);
            errdefer allocator.destroy(self);

            const slots = try allocator.alloc(Slot, CAPACITY);
            errdefer allocator.free(slots);

            for (slots, 0..) |*slot, i| {
                slot.sequence = std.atomic.Value(u64).init(i);
                slot.event = Event.init();
            }

            self.* = .{
                .head = std.atomic.Value(u64).init(0),
                .tail = 0,
                .dropped_count = std.atomic.Value(u64).init(0),
                .slots = slots,
                .allocator = allocator,
            };

            return self;
        }

        pub fn deinit(self: *Self) void {
            self.allocator.free(self.slots);
            self.allocator.destroy(self);
        }

        /// Multi-Producer: Publish an event into the ring buffer.
        /// Overwrites oldest entry if buffer is full, incrementing dropped_count.
        pub fn publish(self: *Self, event: Event) void {
            var current_head = self.head.load(.monotonic);

            while (true) {
                const slot_idx = current_head & MASK;
                const slot = &self.slots[slot_idx];
                const seq = slot.sequence.load(.acquire);
                const diff = @as(i64, @bitCast(seq -% current_head));

                if (diff == 0) {
                    // Slot is ready for writing at this turn
                    if (self.head.cmpxchgWeak(current_head, current_head +% 1, .monotonic, .monotonic)) |next_head| {
                        current_head = next_head;
                        continue;
                    }

                    // Claimed ticket current_head! Write payload
                    slot.event = event;
                    slot.event.id = current_head;

                    // Publish write to consumer by updating sequence to current_head + 1
                    slot.sequence.store(current_head +% 1, .release);
                    return;
                } else if (diff < 0) {
                    // Buffer is full (producer is wrapping around)
                    _ = self.dropped_count.fetchAdd(1, .monotonic);

                    // Advance head forcefully to overwrite
                    if (self.head.cmpxchgWeak(current_head, current_head +% 1, .monotonic, .monotonic)) |next_head| {
                        current_head = next_head;
                        continue;
                    }

                    slot.event = event;
                    slot.event.id = current_head;
                    slot.sequence.store(current_head +% 1, .release);
                    return;
                } else {
                    // Sequence is ahead (another producer is working on it), reload head
                    current_head = self.head.load(.monotonic);
                }
            }
        }

        /// Single-Consumer (TUI): Read up to max_events into out_slice.
        /// Returns the number of events read.
        pub fn read(self: *Self, out_slice: []Event) usize {
            var count: usize = 0;

            while (count < out_slice.len) {
                const slot_idx = self.tail & MASK;
                const slot = &self.slots[slot_idx];
                const seq = slot.sequence.load(.acquire);
                const diff = @as(i64, @bitCast(seq -% (self.tail +% 1)));

                if (diff == 0) {
                    // Valid event ready
                    out_slice[count] = slot.event;
                    count += 1;
                    self.tail +%= 1;
                } else if (diff < 0) {
                    // No more ready events
                    break;
                } else {
                    // Consumer was lapped! Advance tail to catch up
                    const current_head = self.head.load(.acquire);
                    if (current_head > CAPACITY) {
                        self.tail = current_head - CAPACITY;
                    }
                    break;
                }
            }

            return count;
        }

        pub fn getDroppedCount(self: *Self) u64 {
            return self.dropped_count.load(.monotonic);
        }
    };
}
```

---

## 5. Concurrency & Memory Ordering Invariants

| Action | Variable | Memory Order | Reason |
|---|---|---|---|
| Claiming write ticket | `head` | `.monotonic` / CAS | Only need atomicity for index reservation |
| Slot read check | `slot.sequence` | `.acquire` | Ensures prior consumer/producer writes are visible |
| Publishing event | `slot.sequence` | `.release` | Guarantees event struct writes are visible before sequence increment |
| Consumer reading slot | `slot.sequence` | `.acquire` | Guarantees payload reads happen after sequence update |

---

## 6. Verification & Test Plan

Create `src/event/ring_buffer_test.zig`:

```zig
test "Single-threaded publish and read" {
    const allocator = std.testing.allocator;
    const RB = RingBuffer(8);
    const ring = try RB.init(allocator);
    defer ring.deinit();

    var ev = Event.init();
    ev.setMethod("GET");
    ev.setHost("example.com");
    ev.setPath("/test");
    ev.status = 200;

    ring.publish(ev);

    var read_buf: [4]Event = undefined;
    const read_count = ring.read(&read_buf);

    try std.testing.expectEqual(@as(usize, 1), read_count);
    try std.testing.expectEqualStrings("GET", read_buf[0].getMethod());
    try std.testing.expectEqualStrings("example.com", read_buf[0].getHost());
    try std.testing.expectEqualStrings("/test", read_buf[0].getPath());
    try std.testing.expectEqual(@as(?u16, 200), read_buf[0].status);
}

test "Multi-threaded concurrent producers test" {
    const allocator = std.testing.allocator;
    const RB = RingBuffer(1024);
    const ring = try RB.init(allocator);
    defer ring.deinit();

    const ThreadContext = struct {
        rb: *RB,
        thread_id: u8,
        count: usize,
        
        fn run(ctx: @This()) void {
            var i: usize = 0;
            while (i < ctx.count) : (i += 1) {
                var ev = Event.init();
                var method_buf: [16]u8 = undefined;
                const method = std.fmt.bufPrint(&method_buf, "T{d}_{d}", .{ ctx.thread_id, i }) catch "ERR";
                ev.setMethod(method);
                ctx.rb.publish(ev);
            }
        }
    };

    const NUM_THREADS = 4;
    const EVENTS_PER_THREAD = 250;
    var threads: [NUM_THREADS]std.Thread = undefined;

    for (0..NUM_THREADS) |i| {
        threads[i] = try std.Thread.spawn(.{}, ThreadContext.run, .{
            ThreadContext{
                .rb = ring,
                .thread_id = @intCast(i),
                .count = EVENTS_PER_THREAD,
            },
        });
    }

    for (threads) |t| {
        t.join();
    }

    var consumed_total: usize = 0;
    var drain_buf: [128]Event = undefined;
    while (true) {
        const read_count = ring.read(&drain_buf);
        if (read_count == 0) break;
        consumed_total += read_count;
    }

    try std.testing.expectEqual(@as(usize, NUM_THREADS * EVENTS_PER_THREAD), consumed_total);
}
```

---

## 7. Acceptance Criteria Checklist

- [ ] `src/event/event.zig` defines `Event`, `Direction`, and `EventState` with zero-allocation getter/setter methods.
- [ ] `src/event/ring_buffer.zig` implements lock-free MPSC `RingBuffer(Capacity)`.
- [ ] Head and tail variables are aligned to 64 bytes (`align(64)`).
- [ ] Memory ordering correctly uses `.acquire` and `.release`.
- [ ] Passes all concurrent thread tests in `ring_buffer_test.zig` via `zig build test`.
