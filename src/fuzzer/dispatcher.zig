const std = @import("std");
const plan_mod = @import("plan.zig");
const result_ring_mod = @import("result_ring.zig");
const rate_limiter_mod = @import("rate_limiter.zig");
const attack_runtime_mod = @import("attack_runtime.zig");

pub const AttackId = plan_mod.AttackId;
pub const AttackError = plan_mod.AttackError;
pub const ResultEnvelope = result_ring_mod.ResultEnvelope;
pub const WorkerMessage = result_ring_mod.WorkerMessage;
pub const Phase = rate_limiter_mod.Phase;
pub const AttackRuntime = attack_runtime_mod.AttackRuntime;

pub const ResultSpool = struct {
    allocator: std.mem.Allocator,
    attack_id: AttackId,
    total_jobs: u64,
    bitmap: []u8,
    capture_envelopes: bool,
    envelopes: std.ArrayList(ResultEnvelope),
    records_committed: u64 = 0,

    pub fn init(
        allocator: std.mem.Allocator,
        attack_id: AttackId,
        total_jobs: u64,
        capture_envelopes: bool,
    ) !ResultSpool {
        const bitmap_bytes = if (total_jobs == 0) 1 else (total_jobs + 7) / 8;
        const bitmap = try allocator.alloc(u8, bitmap_bytes);
        @memset(bitmap, 0);

        return ResultSpool{
            .allocator = allocator,
            .attack_id = attack_id,
            .total_jobs = total_jobs,
            .bitmap = bitmap,
            .capture_envelopes = capture_envelopes,
            .envelopes = std.ArrayList(ResultEnvelope).init(allocator),
            .records_committed = 0,
        };
    }

    pub fn deinit(self: *ResultSpool) void {
        self.allocator.free(self.bitmap);
        self.bitmap = &.{};
        self.envelopes.deinit();
    }

    pub fn recordEnvelope(self: *ResultSpool, env: ResultEnvelope) AttackError!void {
        if (env.attack_id != self.attack_id) {
            return error.InternalInvariant;
        }
        if (env.ordinal >= self.total_jobs) {
            return error.InternalInvariant;
        }

        const byte_idx = env.ordinal / 8;
        const bit_mask = @as(u8, 1) << @intCast(env.ordinal % 8);

        if ((self.bitmap[byte_idx] & bit_mask) != 0) {
            return error.DuplicateCompletion;
        }

        self.bitmap[byte_idx] |= bit_mask;
        self.records_committed += 1;

        if (self.capture_envelopes) {
            self.envelopes.append(env) catch return error.OutOfMemory;
        }
    }

    pub fn isCommitted(self: *const ResultSpool, ordinal: u64) bool {
        if (ordinal >= self.total_jobs) return false;
        const byte_idx = ordinal / 8;
        const bit_mask = @as(u8, 1) << @intCast(ordinal % 8);
        return (self.bitmap[byte_idx] & bit_mask) != 0;
    }
};

pub fn producerThreadMain(runtime: *AttackRuntime) void {
    // 1. Queue exactly one baseline first
    runtime.jobs.push(.baseline, &runtime.control.cancel) catch {
        runtime.counters.producer_done.store(true, .release);
        runtime.jobs.close();
        return;
    };

    // 2. Wait until baseline outcome is published
    runtime.baseline_mutex.lock();
    while (!runtime.baseline_done and !runtime.control.cancel.load(.acquire)) {
        runtime.baseline_cond.wait(&runtime.baseline_mutex);
    }
    const baseline_succeeded = runtime.baseline_success;
    runtime.baseline_mutex.unlock();

    if (!baseline_succeeded or runtime.control.cancel.load(.acquire)) {
        // Baseline failed or cancelled: permit 0 fuzz jobs
        runtime.counters.producer_done.store(true, .release);
        runtime.jobs.close();
        return;
    }

    // 3. Baseline succeeded! Transition phase from baseline to running
    runtime.control.mutex.lock();
    if (runtime.control.phase == .baseline and !runtime.control.cancel.load(.acquire)) {
        runtime.control.phase = .running;
        runtime.control.phase_atomic.store(@intFromEnum(Phase.running), .release);
        runtime.control.changed.broadcast();
        runtime.limiter.changed.broadcast();
    }
    runtime.control.mutex.unlock();

    // 4. Queue fuzz ordinals 0..total_jobs-1 in order
    for (0..runtime.plan.total_jobs) |ordinal| {
        if (runtime.control.cancel.load(.acquire)) break;

        // Check if paused
        while (runtime.control.phase_atomic.load(.acquire) == @intFromEnum(Phase.paused) and !runtime.control.cancel.load(.acquire)) {
            runtime.control.mutex.lock();
            if (runtime.control.phase == .paused and !runtime.control.cancel.load(.acquire)) {
                runtime.control.changed.wait(&runtime.control.mutex);
            }
            runtime.control.mutex.unlock();
        }

        if (runtime.control.cancel.load(.acquire)) break;

        runtime.jobs.push(.{ .fuzz = ordinal }, &runtime.control.cancel) catch break;
        _ = runtime.counters.queued.fetchAdd(1, .release);
    }

    // 5. Done queuing jobs
    runtime.counters.producer_done.store(true, .release);
    runtime.jobs.close();
}

pub fn resultWriterThreadMain(runtime: *AttackRuntime) void {
    var pfd = [1]std.posix.pollfd{
        .{
            .fd = runtime.writer_wakeup.read_fd,
            .events = std.posix.POLL.IN,
            .revents = 0,
        },
    };

    while (true) {
        var drained_this_pass: usize = 0;

        // Drain up to 4096 envelopes in ascending worker index
        for (runtime.workers) |*worker| {
            while (drained_this_pass < 4096) {
                const msg = worker.ring.pop() orelse break;
                drained_this_pass += 1;

                switch (msg) {
                    .baseline => |env| {
                        runtime.baseline_mutex.lock();
                        runtime.baseline_done = true;
                        runtime.baseline_envelope = env;
                        switch (env) {
                            .http => |h| {
                                runtime.baseline_success = true;
                                runtime.baseline_http = h;
                            },
                            .failed => {
                                runtime.baseline_success = false;
                            },
                        }
                        runtime.baseline_cond.signal();
                        runtime.baseline_mutex.unlock();

                        if (!runtime.baseline_success) {
                            runtime.failAttack();
                        }
                    },

                    .fatal => |_| {
                        runtime.failAttack();
                    },

                    .fuzz => |env| {
                        _ = runtime.counters.finished.fetchAdd(1, .release);
                        if (env.outcome == .http) {
                            _ = runtime.counters.succeeded.fetchAdd(1, .release);
                        } else {
                            _ = runtime.counters.failed.fetchAdd(1, .release);
                        }

                        runtime.spool.recordEnvelope(env) catch {
                            runtime.failAttack();
                        };
                        _ = runtime.counters.committed.fetchAdd(1, .release);
                    },
                }
            }
            if (drained_this_pass >= 4096) break;
        }

        // Check completion condition
        const prod_done = runtime.counters.producer_done.load(.acquire);
        const workers_exited = (runtime.counters.workers_exited.load(.acquire) == runtime.workers.len);
        const rings_empty = runtime.allRingsEmpty();

        const fin = runtime.counters.finished.load(.acquire);
        const st = runtime.counters.started.load(.acquire);
        const comm = runtime.counters.committed.load(.acquire);

        if (prod_done and workers_exited and rings_empty and fin == st and comm == fin) {
            runtime.control.mutex.lock();
            if (runtime.control.phase == .running) {
                runtime.control.phase = .completed;
                runtime.control.phase_atomic.store(@intFromEnum(Phase.completed), .release);
                runtime.control.changed.broadcast();
                runtime.limiter.changed.broadcast();
            } else if (runtime.control.phase == .cancelling) {
                runtime.control.phase = .cancelled;
                runtime.control.phase_atomic.store(@intFromEnum(Phase.cancelled), .release);
                runtime.control.changed.broadcast();
                runtime.limiter.changed.broadcast();
            }
            runtime.control.mutex.unlock();
            break;
        }

        // If writer stop requested, drain any residual and exit
        if (runtime.writer_stop.load(.acquire)) {
            for (runtime.workers) |*worker| {
                while (worker.ring.pop()) |msg| {
                    switch (msg) {
                        .baseline => {},
                        .fatal => {},
                        .fuzz => |env| {
                            _ = runtime.counters.finished.fetchAdd(1, .release);
                            runtime.spool.recordEnvelope(env) catch {};
                            _ = runtime.counters.committed.fetchAdd(1, .release);
                        },
                    }
                }
            }
            break;
        }

        // If failed or cancelled and workers exited and rings empty, exit
        const cur_p = runtime.control.phase_atomic.load(.acquire);
        if ((cur_p == @intFromEnum(Phase.failed) or cur_p == @intFromEnum(Phase.cancelled)) and workers_exited and rings_empty) {
            break;
        }

        // Poll wake pipe (0 timeout if budget reached, 10ms otherwise)
        const poll_timeout: i32 = if (drained_this_pass >= 4096) 0 else 10;
        pfd[0].revents = 0;
        _ = std.posix.poll(&pfd, poll_timeout) catch {};
        if ((pfd[0].revents & std.posix.POLL.IN) != 0) {
            runtime.writer_wakeup.drain();
        }
    }
}
