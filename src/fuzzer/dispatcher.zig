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

pub const ResultSpool = @import("result_spool.zig").ResultSpool;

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
    runtime.result_service.run(runtime);
}

