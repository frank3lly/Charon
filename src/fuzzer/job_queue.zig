const std = @import("std");
const plan_mod = @import("plan.zig");
pub const AttackError = plan_mod.AttackError;

pub const Job = union(enum) {
    baseline,
    fuzz: u64,
};

pub const JobQueue = struct {
    allocator: std.mem.Allocator,
    mutex: std.Thread.Mutex = .{},
    not_empty: std.Thread.Condition = .{},
    not_full: std.Thread.Condition = .{},
    slots: []Job,
    head: usize = 0,
    len: usize = 0,
    closed: bool = false,

    pub fn init(allocator: std.mem.Allocator, workers: u8) !JobQueue {
        const capacity = @min(@as(usize, plan_mod.max_job_queue), @max(@as(usize, 64), @as(usize, workers) * 8));
        const slots = try allocator.alloc(Job, capacity);
        return .{
            .allocator = allocator,
            .slots = slots,
            .head = 0,
            .len = 0,
            .closed = false,
        };
    }

    pub fn deinit(self: *JobQueue) void {
        self.close();
        self.allocator.free(self.slots);
        self.slots = &.{};
    }

    pub fn push(self: *JobQueue, job: Job, cancel: *const std.atomic.Value(bool)) AttackError!void {
        self.mutex.lock();
        defer self.mutex.unlock();

        while (self.len == self.slots.len and !self.closed and !cancel.load(.acquire)) {
            self.not_full.wait(&self.mutex);
        }

        if (self.closed) return error.QueueClosed;
        if (cancel.load(.acquire)) return error.Cancelled;

        const write_idx = (self.head + self.len) % self.slots.len;
        self.slots[write_idx] = job;
        self.len += 1;
        self.not_empty.signal();
    }

    pub fn pop(self: *JobQueue, cancel: *const std.atomic.Value(bool)) ?Job {
        self.mutex.lock();
        defer self.mutex.unlock();

        while (self.len == 0 and !self.closed and !cancel.load(.acquire)) {
            self.not_empty.wait(&self.mutex);
        }

        if (self.len == 0) return null;

        const job = self.slots[self.head];
        self.head = (self.head + 1) % self.slots.len;
        self.len -= 1;
        self.not_full.signal();
        return job;
    }

    pub fn close(self: *JobQueue) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.closed = true;
        self.not_empty.broadcast();
        self.not_full.broadcast();
    }
};
