const std = @import("std");
const Event = @import("../event/event.zig").Event;
const OwnedRequest = @import("../http/owned_request.zig").OwnedRequest;

pub const HeldRequest = struct {
    request: OwnedRequest,
    rule_index: ?u16,
    enqueued_ns: i128,
    deadline_ns: ?i128,
    original_event: Event,

    pub fn deinit(self: *HeldRequest) void {
        self.request.deinit();
    }
};

pub const PushResult = union(enum) {
    ok,
    evicted: HeldRequest,
};

pub const HeldQueue = struct {
    allocator: std.mem.Allocator,
    slots: []?HeldRequest,
    head: usize,
    len: usize,

    pub fn init(allocator: std.mem.Allocator, capacity: usize) !HeldQueue {
        if (capacity == 0) return error.InvalidCapacity;
        const slots = try allocator.alloc(?HeldRequest, capacity);
        @memset(slots, null);
        return HeldQueue{
            .allocator = allocator,
            .slots = slots,
            .head = 0,
            .len = 0,
        };
    }

    pub fn deinit(self: *HeldQueue) void {
        while (self.popFront()) |*item| {
            var mut_item = item.*;
            mut_item.deinit();
        }
        self.allocator.free(self.slots);
    }

    pub fn push(self: *HeldQueue, entry: HeldRequest) PushResult {
        if (self.len == self.slots.len) {
            const evicted = self.slots[self.head].?;
            self.slots[self.head] = entry;
            self.head = (self.head + 1) % self.slots.len;
            return PushResult{ .evicted = evicted };
        } else {
            const slot_idx = (self.head + self.len) % self.slots.len;
            self.slots[slot_idx] = entry;
            self.len += 1;
            return .ok;
        }
    }

    pub fn popFront(self: *HeldQueue) ?HeldRequest {
        if (self.len == 0) return null;
        const entry = self.slots[self.head].?;
        self.slots[self.head] = null;
        self.head = (self.head + 1) % self.slots.len;
        self.len -= 1;
        return entry;
    }

    pub fn removeByExchangeId(self: *HeldQueue, exchange_id: u64) ?HeldRequest {
        var found_offset: ?usize = null;
        for (0..self.len) |i| {
            const slot_idx = (self.head + i) % self.slots.len;
            if (self.slots[slot_idx].?.request.exchange_id == exchange_id) {
                found_offset = i;
                break;
            }
        }

        const offset = found_offset orelse return null;
        const removed_slot = (self.head + offset) % self.slots.len;
        const removed = self.slots[removed_slot].?;

        var j = offset;
        while (j + 1 < self.len) : (j += 1) {
            const curr_slot = (self.head + j) % self.slots.len;
            const next_slot = (self.head + j + 1) % self.slots.len;
            self.slots[curr_slot] = self.slots[next_slot];
        }

        const last_slot = (self.head + self.len - 1) % self.slots.len;
        self.slots[last_slot] = null;
        self.len -= 1;

        return removed;
    }

    pub fn peek(self: *const HeldQueue, index: usize) ?*const HeldRequest {
        if (index >= self.len) return null;
        const slot_idx = (self.head + index) % self.slots.len;
        return &self.slots[slot_idx].?;
    }

    pub fn peekMut(self: *HeldQueue, index: usize) ?*HeldRequest {
        if (index >= self.len) return null;
        const slot_idx = (self.head + index) % self.slots.len;
        return &self.slots[slot_idx].?;
    }

    pub const DrainIterator = struct {
        queue: *HeldQueue,

        pub fn next(self: *DrainIterator) ?HeldRequest {
            return self.queue.popFront();
        }
    };

    pub fn drain(self: *HeldQueue) DrainIterator {
        return .{ .queue = self };
    }
};
