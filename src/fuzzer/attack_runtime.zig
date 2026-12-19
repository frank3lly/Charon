const std = @import("std");
const plan_mod = @import("plan.zig");
const job_queue_mod = @import("job_queue.zig");
const rate_limiter_mod = @import("rate_limiter.zig");
const result_ring_mod = @import("result_ring.zig");
const worker_mod = @import("worker.zig");
const dispatcher_mod = @import("dispatcher.zig");

const result_spool_mod = @import("result_spool.zig");
const result_service_mod = @import("result_service.zig");

pub const AttackId = plan_mod.AttackId;
pub const AttackType = plan_mod.AttackType;
pub const AttackError = plan_mod.AttackError;
pub const AttackPlan = plan_mod.AttackPlan;
pub const JobQueue = job_queue_mod.JobQueue;
pub const Job = job_queue_mod.Job;
pub const ControlState = rate_limiter_mod.ControlState;
pub const Phase = rate_limiter_mod.Phase;
pub const RateLimiter = rate_limiter_mod.RateLimiter;
pub const Worker = worker_mod.Worker;
pub const WakePipe = result_ring_mod.WakePipe;
pub const BaselineHttp = result_ring_mod.BaselineHttp;
pub const BaselineEnvelope = result_ring_mod.BaselineEnvelope;
pub const ResultEnvelope = result_ring_mod.ResultEnvelope;
pub const WorkerMessage = result_ring_mod.WorkerMessage;
pub const ResultSpool = result_spool_mod.ResultSpool;
pub const ResultService = result_service_mod.ResultService;

pub const Counters = struct {
    queued: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    started: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    finished: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    succeeded: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    failed: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    committed: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    workers_exited: std.atomic.Value(u8) = std.atomic.Value(u8).init(0),
    producer_done: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// Spec 402: per-run count of results carrying an extract.
    extract_matches: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
};

pub const AttackRuntime = struct {
    allocator: std.mem.Allocator,
    plan: AttackPlan,
    control: ControlState,
    jobs: JobQueue,
    limiter: RateLimiter,
    workers: []Worker,
    producer_thread: ?std.Thread = null,
    result_writer_thread: ?std.Thread = null,
    writer_wakeup: WakePipe,
    counters: Counters = .{},
    spool: *ResultSpool,
    result_service: *ResultService,

    // Baseline synchronization
    baseline_mutex: std.Thread.Mutex = .{},
    baseline_cond: std.Thread.Condition = .{},
    baseline_done: bool = false,
    baseline_success: bool = false,
    baseline_http: ?BaselineHttp = null,
    baseline_envelope: ?BaselineEnvelope = null,

    // Stop signal for writer
    writer_stop: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    deinited: bool = false,

    pub fn create(
        allocator: std.mem.Allocator,
        plan: AttackPlan,
        capture_envelopes: bool,
    ) !*AttackRuntime {
        const runtime = try allocator.create(AttackRuntime);
        errdefer allocator.destroy(runtime);

        const spool = try ResultSpool.initFull(allocator, null, plan.attack_id, plan.total_jobs, null, capture_envelopes);
        errdefer spool.deinit();

        const result_service = try ResultService.init(allocator, plan.attack_id, spool);
        errdefer result_service.deinit();

        const jobs = try JobQueue.init(allocator, plan.workers);
        errdefer {
            var jobs_mut = jobs;
            jobs_mut.deinit();
        }

        const writer_wakeup = try WakePipe.init();
        errdefer {
            var wp = writer_wakeup;
            wp.deinit();
        }

        const workers = try allocator.alloc(Worker, plan.workers);
        var workers_inited: usize = 0;
        errdefer {
            for (0..workers_inited) |i| {
                workers[i].deinit();
            }
            allocator.free(workers);
        }

        for (0..plan.workers) |i| {
            workers[i] = try Worker.init(allocator, @intCast(i));
            workers_inited += 1;
        }

        runtime.* = .{
            .allocator = allocator,
            .plan = plan,
            .control = .{},
            .jobs = jobs,
            .limiter = RateLimiter.init(plan.delay_ns),
            .workers = workers,
            .producer_thread = null,
            .result_writer_thread = null,
            .writer_wakeup = writer_wakeup,
            .counters = .{},
            .spool = spool,
            .result_service = result_service,
            .baseline_mutex = .{},
            .baseline_cond = .{},
            .baseline_done = false,
            .baseline_success = false,
            .baseline_http = null,
            .baseline_envelope = null,
            .writer_stop = std.atomic.Value(bool).init(false),
            .deinited = false,
        };

        return runtime;
    }

    pub fn start(self: *AttackRuntime) !void {
        // Step 10: Spawn result writer, workers, and producer in that order.
        self.result_writer_thread = std.Thread.spawn(.{}, dispatcher_mod.resultWriterThreadMain, .{self}) catch {
            self.rollbackSpawn();
            return error.WorkerSpawnFailed;
        };

        for (self.workers) |*worker| {
            worker.thread = std.Thread.spawn(.{}, Worker.run, .{ worker, self }) catch {
                self.rollbackSpawn();
                return error.WorkerSpawnFailed;
            };
        }

        self.producer_thread = std.Thread.spawn(.{}, dispatcher_mod.producerThreadMain, .{self}) catch {
            self.rollbackSpawn();
            return error.WorkerSpawnFailed;
        };
    }

    pub fn rollbackSpawn(self: *AttackRuntime) void {
        self.control.cancel.store(true, .release);

        self.control.mutex.lock();
        self.control.phase = .failed;
        self.control.phase_atomic.store(@intFromEnum(Phase.failed), .release);
        self.control.changed.broadcast();
        self.control.mutex.unlock();

        self.jobs.close();

        self.limiter.mutex.lock();
        self.limiter.changed.broadcast();
        self.limiter.mutex.unlock();

        self.baseline_mutex.lock();
        self.baseline_cond.broadcast();
        self.baseline_mutex.unlock();

        for (self.workers) |*worker| {
            worker.wake_pipe.notify();
        }

        if (self.producer_thread) |t| {
            t.join();
            self.producer_thread = null;
        }

        for (self.workers) |*worker| {
            if (worker.thread) |t| {
                t.join();
                worker.thread = null;
            }
        }

        if (self.result_writer_thread) |t| {
            self.writer_stop.store(true, .release);
            self.writer_wakeup.notify();
            t.join();
            self.result_writer_thread = null;
        }
    }

    pub fn pause(self: *AttackRuntime) !void {
        self.control.mutex.lock();
        defer self.control.mutex.unlock();

        if (self.control.phase != .running) {
            return error.InvalidState;
        }

        self.control.phase = .paused;
        self.control.phase_atomic.store(@intFromEnum(Phase.paused), .release);
        self.control.changed.broadcast();

        self.limiter.mutex.lock();
        self.limiter.changed.broadcast();
        self.limiter.mutex.unlock();
    }

    pub fn @"resume"(self: *AttackRuntime) !void {
        self.control.mutex.lock();
        defer self.control.mutex.unlock();

        if (self.control.phase != .paused) {
            return error.InvalidState;
        }

        self.control.phase = .running;
        self.control.phase_atomic.store(@intFromEnum(Phase.running), .release);

        self.limiter.mutex.lock();
        self.limiter.next_start_ns = @as(u64, @intCast(@max(0, std.time.nanoTimestamp())));
        self.limiter.changed.broadcast();
        self.limiter.mutex.unlock();

        self.control.changed.broadcast();

        for (self.workers) |*worker| {
            worker.wake_pipe.notify();
        }
    }

    pub fn cancel(self: *AttackRuntime) void {
        self.control.cancel.store(true, .release);

        self.control.mutex.lock();
        if (self.control.phase != .completed and self.control.phase != .failed and self.control.phase != .cancelled) {
            self.control.phase = .cancelling;
            self.control.phase_atomic.store(@intFromEnum(Phase.cancelling), .release);
        }
        self.control.changed.broadcast();
        self.control.mutex.unlock();

        self.jobs.close();

        self.limiter.mutex.lock();
        self.limiter.changed.broadcast();
        self.limiter.mutex.unlock();

        self.baseline_mutex.lock();
        self.baseline_cond.broadcast();
        self.baseline_mutex.unlock();

        self.writer_wakeup.notify();

        for (self.workers) |*worker| {
            worker.wake_pipe.notify();
        }
    }

    pub fn failAttack(self: *AttackRuntime) void {
        self.control.cancel.store(true, .release);

        self.control.mutex.lock();
        if (self.control.phase != .failed) {
            self.control.phase = .failed;
            self.control.phase_atomic.store(@intFromEnum(Phase.failed), .release);
        }
        self.control.changed.broadcast();
        self.control.mutex.unlock();

        self.jobs.close();

        self.limiter.mutex.lock();
        self.limiter.changed.broadcast();
        self.limiter.mutex.unlock();

        self.baseline_mutex.lock();
        self.baseline_cond.broadcast();
        self.baseline_mutex.unlock();

        self.writer_wakeup.notify();

        for (self.workers) |*worker| {
            worker.wake_pipe.notify();
        }
    }

    pub fn allRingsEmpty(self: *const AttackRuntime) bool {
        for (self.workers) |*w| {
            if (!w.ring.isEmpty()) return false;
        }
        return true;
    }

    pub fn joinAll(self: *AttackRuntime) void {
        if (self.producer_thread) |t| {
            t.join();
            self.producer_thread = null;
        }
        for (self.workers) |*w| {
            if (w.thread) |t| {
                t.join();
                w.thread = null;
            }
        }
        self.writer_stop.store(true, .release);
        self.writer_wakeup.notify();
        if (self.result_writer_thread) |t| {
            t.join();
            self.result_writer_thread = null;
        }
    }

    pub fn deinit(self: *AttackRuntime) void {
        if (self.deinited) return;
        self.deinited = true;

        // 1. request cancellation
        self.cancel();

        // 2. close JobQueue
        self.jobs.close();

        // 3. wake all conditions and pipes
        self.writer_wakeup.notify();
        for (self.workers) |*worker| {
            worker.wake_pipe.notify();
        }
        self.control.changed.broadcast();
        self.limiter.changed.broadcast();
        self.baseline_cond.broadcast();

        // 4. join producer
        if (self.producer_thread) |t| {
            t.join();
            self.producer_thread = null;
        }

        // 5. join workers in ascending index
        for (self.workers) |*worker| {
            if (worker.thread) |t| {
                t.join();
                worker.thread = null;
            }
        }

        // 6. notify and join result writer after workers cannot publish
        self.writer_stop.store(true, .release);
        self.writer_wakeup.notify();
        if (self.result_writer_thread) |t| {
            t.join();
            self.result_writer_thread = null;
        }

        // 7. drain/deinit any remaining envelopes
        for (self.workers) |*worker| {
            while (worker.ring.pop()) |_| {}
        }

        // 8. close wake pipes and per-worker EventLoops
        for (self.workers) |*worker| {
            worker.deinit();
        }
        self.allocator.free(self.workers);
        self.writer_wakeup.deinit();

        // 9. finalize/delete spool and result service
        self.result_service.deinit();
        self.spool.deinit();

        // 10. deinit queue, plan, payload descriptors/index, arenas, arrays
        self.jobs.deinit();
        self.plan.deinit();
    }

    pub fn destroy(self: *AttackRuntime) void {
        const alloc = self.allocator;
        self.deinit();
        alloc.destroy(self);
    }
};
