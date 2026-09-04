const std = @import("std");
const plan_mod = @import("plan.zig");
pub const AttackError = plan_mod.AttackError;

pub const Phase = enum(u8) {
    baseline,
    running,
    paused,
    cancelling,
    completed,
    cancelled,
    failed,
};

pub const ControlState = struct {
    mutex: std.Thread.Mutex = .{},
    changed: std.Thread.Condition = .{},
    phase: Phase = .baseline,
    phase_atomic: std.atomic.Value(u8) = std.atomic.Value(u8).init(@intFromEnum(Phase.baseline)),
    cancel: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    pub fn setPhase(self: *ControlState, new_phase: Phase, limiter: ?*RateLimiter) void {
        self.mutex.lock();
        self.phase = new_phase;
        self.phase_atomic.store(@intFromEnum(new_phase), .release);
        self.changed.broadcast();
        self.mutex.unlock();

        if (limiter) |lim| {
            lim.mutex.lock();
            lim.changed.broadcast();
            lim.mutex.unlock();
        }
    }
};

pub const RateLimiter = struct {
    mutex: std.Thread.Mutex = .{},
    changed: std.Thread.Condition = .{},
    next_start_ns: u64 = 0,
    interval_ns: u64 = 0,

    pub fn init(interval_ns: u64) RateLimiter {
        return .{
            .mutex = .{},
            .changed = .{},
            .next_start_ns = 0,
            .interval_ns = interval_ns,
        };
    }

    pub fn acquire(
        self: *RateLimiter,
        control: *ControlState,
    ) AttackError!u64 {
        while (true) {
            // 1. Acquire-load cancel
            if (control.cancel.load(.acquire)) return error.Cancelled;

            // 2. Acquire-load phase. If paused, wait on control.changed
            const cur_phase_int = control.phase_atomic.load(.acquire);
            const cur_phase: Phase = @enumFromInt(cur_phase_int);
            if (cur_phase == .paused) {
                control.mutex.lock();
                while (control.phase == .paused and !control.cancel.load(.acquire)) {
                    control.changed.wait(&control.mutex);
                }
                control.mutex.unlock();
                continue;
            }

            // 3. If phase is not running, return InvalidState or Cancelled
            if (cur_phase != .running) {
                if (cur_phase == .cancelled or control.cancel.load(.acquire)) return error.Cancelled;
                return error.InvalidState;
            }

            // 4. Lock limiter.mutex and read monotonic now
            self.mutex.lock();
            const now = @as(u64, @intCast(@max(0, std.time.nanoTimestamp())));

            // 5. If now < next_start, wait on limiter.changed
            if (now < self.next_start_ns) {
                const wait_ns = self.next_start_ns - now;
                self.changed.timedWait(&self.mutex, wait_ns) catch {};
                self.mutex.unlock();
                continue;
            }

            // 6. Recheck cancel and phase with acquire loads while limiter.mutex is held
            if (control.cancel.load(.acquire)) {
                self.mutex.unlock();
                return error.Cancelled;
            }
            const re_phase: Phase = @enumFromInt(control.phase_atomic.load(.acquire));
            if (re_phase != .running) {
                self.mutex.unlock();
                continue;
            }

            // 7. Set actual_start=now and next_start=now+interval with checked addition
            const actual_start = now;
            const add_res = @addWithOverflow(now, self.interval_ns);
            self.next_start_ns = if (add_res[1] == 0) add_res[0] else std.math.maxInt(u64);

            self.mutex.unlock();
            return actual_start;
        }
    }
};
