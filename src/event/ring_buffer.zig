const std = @import("std");
const Event = @import("event.zig").Event;

pub fn RingBuffer(comptime Capacity: usize) type {
    comptime {
        if (!std.math.isPowerOfTwo(Capacity)) {
            @compileError("RingBuffer Capacity must be a power of 2");
        }
    }

    return struct {
        const Self = @This();
        pub const CAPACITY = Capacity;
        pub const MASK = Capacity - 1;

        pub const Slot = struct {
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
                    if (current_head >= CAPACITY) {
                        self.tail = current_head -% CAPACITY;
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
