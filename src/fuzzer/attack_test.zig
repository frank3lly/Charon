const std = @import("std");
const plan_mod = @import("plan.zig");
const job_queue_mod = @import("job_queue.zig");
const rate_limiter_mod = @import("rate_limiter.zig");
const result_ring_mod = @import("result_ring.zig");
const worker_mod = @import("worker.zig");
const dispatcher_mod = @import("dispatcher.zig");
const attack_runtime_mod = @import("attack_runtime.zig");
const template_mod = @import("template.zig");
const payload_mod = @import("payload/mod.zig");
const Scheme = @import("../http/owned_request.zig").Scheme;

const AttackPlan = plan_mod.AttackPlan;
const createPlan = plan_mod.createPlan;
const PreparedTarget = plan_mod.PreparedTarget;
const taskIndicesFor = plan_mod.taskIndicesFor;
const planTotal = plan_mod.planTotal;
const cluster_bomb_confirm_threshold = plan_mod.cluster_bomb_confirm_threshold;
const JobQueue = job_queue_mod.JobQueue;
const Job = job_queue_mod.Job;
const RateLimiter = rate_limiter_mod.RateLimiter;
const ControlState = rate_limiter_mod.ControlState;
const Phase = rate_limiter_mod.Phase;
const WakePipe = result_ring_mod.WakePipe;
const ResultRing = result_ring_mod.ResultRing;
const WorkerMessage = result_ring_mod.WorkerMessage;
const ResultEnvelope = result_ring_mod.ResultEnvelope;
const ResultSpool = dispatcher_mod.ResultSpool;
const AttackRuntime = attack_runtime_mod.AttackRuntime;
const Worker = worker_mod.Worker;
const TransportResult = worker_mod.TransportResult;
const MemorySource = payload_mod.MemorySource;
const NumericSource = payload_mod.NumericSource;
const PayloadSource = payload_mod.PayloadSource;

/// Test helper: single-source plans take a one-element slice now.
fn singleSourceSlice(allocator: std.mem.Allocator, src: PayloadSource) ![]PayloadSource {
    const slice = try allocator.alloc(PayloadSource, 1);
    errdefer allocator.free(slice);
    slice[0] = src;
    return slice;
}

test "JobQueue: FIFO push/pop and wrap" {
    const allocator = std.testing.allocator;
    var queue = try JobQueue.init(allocator, 8);
    defer queue.deinit();

    const cancel = std.atomic.Value(bool).init(false);

    try queue.push(.baseline, &cancel);
    for (0..10) |i| {
        try queue.push(.{ .fuzz = i }, &cancel);
    }

    const j0 = queue.pop(&cancel);
    try std.testing.expect(j0 != null);
    try std.testing.expectEqual(Job.baseline, j0.?);

    for (0..10) |i| {
        const j = queue.pop(&cancel);
        try std.testing.expect(j != null);
        try std.testing.expectEqual(Job{ .fuzz = i }, j.?);
    }

    // Now test wrap around
    for (100..150) |i| {
        try queue.push(.{ .fuzz = i }, &cancel);
        const j = queue.pop(&cancel);
        try std.testing.expect(j != null);
        try std.testing.expectEqual(Job{ .fuzz = i }, j.?);
    }
}

test "JobQueue: capacity backpressure and close" {
    const allocator = std.testing.allocator;
    var queue = try JobQueue.init(allocator, 1); // capacity 64
    defer queue.deinit();

    const cancel = std.atomic.Value(bool).init(false);

    for (0..64) |i| {
        try queue.push(.{ .fuzz = i }, &cancel);
    }

    // Spawn thread to push 65th item which will block until a pop or close
    const WorkerThread = struct {
        fn run(q: *JobQueue, c: *const std.atomic.Value(bool)) void {
            _ = q.push(.{ .fuzz = 64 }, c) catch {};
        }
    };

    var thread = try std.Thread.spawn(.{}, WorkerThread.run, .{ &queue, &cancel });
    std.time.sleep(5 * std.time.ns_per_ms);

    // Pop one item, allowing thread to proceed
    const j = queue.pop(&cancel);
    try std.testing.expect(j != null);
    thread.join();

    // Now close queue
    queue.close();
    try std.testing.expectError(error.QueueClosed, queue.push(.baseline, &cancel));
}

test "JobQueue: cancel unblocks waiting push and pop" {
    const allocator = std.testing.allocator;
    var queue = try JobQueue.init(allocator, 1);
    defer queue.deinit();

    var cancel = std.atomic.Value(bool).init(false);

    const PopWaiter = struct {
        fn run(q: *JobQueue, c: *const std.atomic.Value(bool), res: *?Job) void {
            res.* = q.pop(c);
        }
    };

    var popped: ?Job = Job.baseline;
    var thread = try std.Thread.spawn(.{}, PopWaiter.run, .{ &queue, &cancel, &popped });

    std.time.sleep(5 * std.time.ns_per_ms);
    cancel.store(true, .release);
    queue.close(); // also wakes condition
    thread.join();

    try std.testing.expectEqual(@as(?Job, null), popped);
}

test "RateLimiter: acquisition serialization and interval" {
    var limiter = RateLimiter.init(5 * std.time.ns_per_ms);
    var control = ControlState{};
    control.setPhase(.running, &limiter);

    const t0 = try limiter.acquire(&control);
    const t1 = try limiter.acquire(&control);
    const t2 = try limiter.acquire(&control);

    try std.testing.expect(t1 >= t0 + 4 * std.time.ns_per_ms);
    try std.testing.expect(t2 >= t1 + 4 * std.time.ns_per_ms);
}

test "RateLimiter: pause blocks, resume unblocks" {
    var limiter = RateLimiter.init(0);
    var control = ControlState{};
    control.setPhase(.paused, &limiter);

    const Acquirer = struct {
        fn run(l: *RateLimiter, c: *ControlState, res: *AttackPlan_u64) void {
            res.* = l.acquire(c) catch 0;
        }
        const AttackPlan_u64 = u64;
    };

    var acquired_time: u64 = 0;
    var thread = try std.Thread.spawn(.{}, Acquirer.run, .{ &limiter, &control, &acquired_time });

    std.time.sleep(10 * std.time.ns_per_ms);
    try std.testing.expectEqual(@as(u64, 0), acquired_time);

    // Resume
    control.setPhase(.running, &limiter);
    thread.join();

    try std.testing.expect(acquired_time > 0);
}

test "RateLimiter: cancel aborts acquisition" {
    var limiter = RateLimiter.init(1000 * std.time.ns_per_ms);
    var control = ControlState{};
    control.setPhase(.running, &limiter);

    _ = try limiter.acquire(&control);

    const CancelWait = struct {
        fn run(l: *RateLimiter, c: *ControlState, err_out: *?anyerror) void {
            if (l.acquire(c)) |_| {
                err_out.* = null;
            } else |err| {
                err_out.* = err;
            }
        }
    };

    var out_err: ?anyerror = null;
    var thread = try std.Thread.spawn(.{}, CancelWait.run, .{ &limiter, &control, &out_err });

    std.time.sleep(10 * std.time.ns_per_ms);
    control.cancel.store(true, .release);
    limiter.mutex.lock();
    limiter.changed.broadcast();
    limiter.mutex.unlock();
    thread.join();

    try std.testing.expectEqual(@as(?anyerror, error.Cancelled), out_err);
}

test "ResultRing: lock-free SPSC push/pop order" {
    var ring = ResultRing{};
    try std.testing.expect(ring.isEmpty());

    for (0..100) |i| {
        ring.push(.{ .fuzz = .{
            .attack_id = 1,
            .ordinal = i,
            .position_index = null,
            .payload_index = i,
            .payload_length = 4,
            .payload_preview = [_]u8{0} ** 128,
            .payload_preview_length = 0,
            .payload_digest = [_]u8{0} ** 32,
            .status = 200,
            .response_body_length = 10,
            .response_digest = null,
            .duration_ns = 500,
            .response_truncated = false,
            .outcome = .http,
        } }, null);
    }

    try std.testing.expect(!ring.isEmpty());

    for (0..100) |i| {
        const msg = ring.pop();
        try std.testing.expect(msg != null);
        try std.testing.expectEqual(i, msg.?.fuzz.ordinal);
    }

    try std.testing.expect(ring.isEmpty());
}

test "WakePipe: nonblocking notify and drain" {
    var wp = try WakePipe.init();
    defer wp.deinit();

    // Saturate wake pipe
    for (0..2000) |_| {
        wp.notify();
    }

    // Drain to WouldBlock
    wp.drain();

    // Drain when empty does not block
    wp.drain();
}

test "ResultSpool: duplicate completion detection" {
    const allocator = std.testing.allocator;
    var spool = try ResultSpool.init(allocator, null, 42, 10, null);
    defer spool.deinit();

    const env = ResultEnvelope{
        .attack_id = 42,
        .ordinal = 5,
        .position_index = 0,
        .payload_index = 5,
        .payload_length = 4,
        .payload_preview = [_]u8{0} ** 128,
        .payload_preview_length = 0,
        .payload_digest = [_]u8{0} ** 32,
        .status = 200,
        .response_body_length = 0,
        .response_digest = null,
        .duration_ns = 100,
        .response_truncated = false,
        .outcome = .http,
    };

    try spool.recordEnvelope(env);
    try std.testing.expect(spool.isCommitted(5));
    try std.testing.expect(!spool.isCommitted(4));

    try std.testing.expectError(error.DuplicateOrdinal, spool.recordEnvelope(env));

    // Mismatched attack id
    var env_wrong_id = env;
    env_wrong_id.attack_id = 999;
    env_wrong_id.ordinal = 6;
    try std.testing.expectError(error.WrongAttack, spool.recordEnvelope(env_wrong_id));

    // Out of bounds ordinal
    var env_oob = env;
    env_oob.ordinal = 10;
    try std.testing.expectError(error.InvalidRecord, spool.recordEnvelope(env_oob));
}

test "plan: Sniper and Battering Ram task mapping" {
    // Sniper: 2 positions, 3 payloads (total 6 jobs)
    const counts = [_]u64{3};

    const t0 = taskIndicesFor(.sniper, 0, &counts);
    try std.testing.expectEqual(@as(?u8, 0), t0.position_index);
    try std.testing.expectEqual(@as(u64, 0), t0.payload_index);

    const t1 = taskIndicesFor(.sniper, 1, &counts);
    try std.testing.expectEqual(@as(?u8, 0), t1.position_index);
    try std.testing.expectEqual(@as(u64, 1), t1.payload_index);

    const t2 = taskIndicesFor(.sniper, 2, &counts);
    try std.testing.expectEqual(@as(?u8, 0), t2.position_index);
    try std.testing.expectEqual(@as(u64, 2), t2.payload_index);

    const t3 = taskIndicesFor(.sniper, 3, &counts);
    try std.testing.expectEqual(@as(?u8, 1), t3.position_index);
    try std.testing.expectEqual(@as(u64, 0), t3.payload_index);

    const t5 = taskIndicesFor(.sniper, 5, &counts);
    try std.testing.expectEqual(@as(?u8, 1), t5.position_index);
    try std.testing.expectEqual(@as(u64, 2), t5.payload_index);

    // Battering Ram: position_index is null, payload_index = ordinal
    const b0 = taskIndicesFor(.battering_ram, 0, &counts);
    try std.testing.expectEqual(@as(?u8, null), b0.position_index);
    try std.testing.expectEqual(@as(u64, 0), b0.payload_index);

    const b2 = taskIndicesFor(.battering_ram, 2, &counts);
    try std.testing.expectEqual(@as(?u8, null), b2.position_index);
    try std.testing.expectEqual(@as(u64, 2), b2.payload_index);
}

test "plan: createPlan bounds and error handling" {
    const allocator = std.testing.allocator;

    const raw_no_pos = "GET / HTTP/1.1\r\nHost: localhost\r\n\r\n";
    var compiled_no_pos = try template_mod.compile(allocator, raw_no_pos, 0, false, null);
    defer compiled_no_pos.deinit();

    const target = PreparedTarget{
        .scheme = .http,
        .host = try allocator.dupe(u8, "localhost"),
        .port = 80,
        .is_head = false,
    };

    const payload_one = PayloadSource{ .numeric = try NumericSource.init(1, 10, 1) };
    const payloads = try singleSourceSlice(allocator, payload_one);
    const dummy_addr = [_]std.net.Address{try std.net.Address.parseIp4("127.0.0.1", 80)};

    // Error: NoPositions — ownership stays with the caller.
    const res_no_pos = createPlan(allocator, 1, .sniper, compiled_no_pos, payloads, 10, 0, 5000, target, &dummy_addr);
    try std.testing.expectError(error.NoPositions, res_no_pos);

    // Clean up the still-owned slice and target after the error.
    payloads[0].deinit(allocator);
    allocator.free(payloads);
    var target_mut = target;
    target_mut.deinit(allocator);
}

// Mock transport helper
fn mockTransportSuccess(
    worker: *Worker,
    scheme: Scheme,
    host: []const u8,
    wire: []const u8,
    is_head: bool,
    addresses: []const std.net.Address,
    deadline_ns: i128,
) TransportResult {
    _ = worker;
    _ = scheme;
    _ = host;
    _ = wire;
    _ = is_head;
    _ = addresses;
    _ = deadline_ns;
    return .{
        .status = 200,
        .body_length = 24,
        .body_digest = [_]u8{1} ** 32,
        .duration_ns = 500,
        .truncated = false,
        .error_code = null,
    };
}

fn mockTransportBaselineFail(
    worker: *Worker,
    scheme: Scheme,
    host: []const u8,
    wire: []const u8,
    is_head: bool,
    addresses: []const std.net.Address,
    deadline_ns: i128,
) TransportResult {
    _ = worker;
    _ = scheme;
    _ = host;
    _ = wire;
    _ = is_head;
    _ = addresses;
    _ = deadline_ns;
    return .{
        .status = null,
        .body_length = 0,
        .body_digest = [_]u8{0} ** 32,
        .duration_ns = 100,
        .truncated = false,
        .error_code = .connect,
    };
}

test "attack runtime: baseline failure prevents any fuzz job" {
    const allocator = std.testing.allocator;

    const raw = "GET /test?p=§val§ HTTP/1.1\r\nHost: example.com\r\n\r\n";
    const template = try template_mod.compile(allocator, raw, 0, true, null);

    const target = PreparedTarget{
        .scheme = .http,
        .host = try allocator.dupe(u8, "example.com"),
        .port = 80,
        .is_head = false,
    };

    const dummy_addr = [_]std.net.Address{try std.net.Address.parseIp4("127.0.0.1", 80)};
    const payload_one = PayloadSource{ .numeric = try NumericSource.init(1, 5, 1) };
    const payloads = try singleSourceSlice(allocator, payload_one);

    const plan = try createPlan(allocator, 1, .sniper, template, payloads, 2, 0, 5000, target, &dummy_addr);
    const runtime = try AttackRuntime.create(allocator, plan, true);
    defer runtime.destroy();

    for (runtime.workers) |*w| {
        w.transport_override = mockTransportBaselineFail;
    }

    try runtime.start();

    // Wait for failure
    while (runtime.control.phase_atomic.load(.acquire) != @intFromEnum(Phase.failed)) {
        std.time.sleep(1 * std.time.ns_per_ms);
    }
    runtime.joinAll();

    try std.testing.expectEqual(Phase.failed, @as(Phase, @enumFromInt(runtime.control.phase_atomic.load(.acquire))));
    try std.testing.expectEqual(@as(u64, 0), runtime.counters.started.load(.acquire));
    try std.testing.expectEqual(@as(u64, 0), runtime.counters.committed.load(.acquire));
}

// Request recording mock transport for Sniper and Battering Ram integration
const RequestRecorder = struct {
    mutex: std.Thread.Mutex = .{},
    requests: std.ArrayList([]u8),

    fn init(allocator: std.mem.Allocator) RequestRecorder {
        return .{
            .mutex = .{},
            .requests = std.ArrayList([]u8).init(allocator),
        };
    }

    fn deinit(self: *RequestRecorder, allocator: std.mem.Allocator) void {
        for (self.requests.items) |req| {
            allocator.free(req);
        }
        self.requests.deinit();
    }

    fn record(self: *RequestRecorder, allocator: std.mem.Allocator, wire: []const u8) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        const copy = allocator.dupe(u8, wire) catch return;
        self.requests.append(copy) catch {
            allocator.free(copy);
        };
    }
};

var global_recorder: ?*RequestRecorder = null;
var global_allocator: ?std.mem.Allocator = null;

fn mockRecordingTransport(
    worker: *Worker,
    scheme: Scheme,
    host: []const u8,
    wire: []const u8,
    is_head: bool,
    addresses: []const std.net.Address,
    deadline_ns: i128,
) TransportResult {
    _ = worker;
    _ = scheme;
    _ = host;
    _ = is_head;
    _ = addresses;
    _ = deadline_ns;

    if (global_recorder) |rec| {
        if (global_allocator) |alloc| {
            rec.record(alloc, wire);
        }
    }

    return .{
        .status = 200,
        .body_length = 20,
        .body_digest = [_]u8{7} ** 32,
        .duration_ns = 500,
        .truncated = false,
        .error_code = null,
    };
}

test "attack runtime: Sniper exact enumeration (2 positions x 3 payloads = 6 requests)" {
    const allocator = std.testing.allocator;

    var recorder = RequestRecorder.init(allocator);
    defer recorder.deinit(allocator);
    global_recorder = &recorder;
    global_allocator = allocator;
    defer {
        global_recorder = null;
        global_allocator = null;
    }

    const raw = "GET /test?a=§x§&b=§y§ HTTP/1.1\r\nHost: example.com\r\n\r\n";
    const template = try template_mod.compile(allocator, raw, 0, true, null);

    const target = PreparedTarget{
        .scheme = .http,
        .host = try allocator.dupe(u8, "example.com"),
        .port = 80,
        .is_head = false,
    };

    const dummy_addr = [_]std.net.Address{try std.net.Address.parseIp4("127.0.0.1", 80)};
    const payload_one = PayloadSource{ .memory = try MemorySource.init(allocator, &[_][]const u8{ "alpha", "beta", "gamma" } ) };
    const payloads = try singleSourceSlice(allocator, payload_one);

    const plan = try createPlan(allocator, 100, .sniper, template, payloads, 4, 0, 5000, target, &dummy_addr);
    try std.testing.expectEqual(@as(u64, 6), plan.total_jobs);

    const runtime = try AttackRuntime.create(allocator, plan, true);
    defer runtime.destroy();

    for (runtime.workers) |*w| {
        w.transport_override = mockRecordingTransport;
    }

    try runtime.start();

    // Wait for completion
    while (runtime.control.phase_atomic.load(.acquire) != @intFromEnum(Phase.completed)) {
        std.time.sleep(1 * std.time.ns_per_ms);
    }
    runtime.joinAll();

    try std.testing.expectEqual(Phase.completed, @as(Phase, @enumFromInt(runtime.control.phase_atomic.load(.acquire))));
    try std.testing.expectEqual(@as(u64, 6), runtime.counters.started.load(.acquire));
    try std.testing.expectEqual(@as(u64, 6), runtime.counters.finished.load(.acquire));
    try std.testing.expectEqual(@as(u64, 6), runtime.counters.succeeded.load(.acquire));
    try std.testing.expectEqual(@as(u64, 6), runtime.counters.committed.load(.acquire));

    // Exactly 7 requests: 1 baseline + 6 fuzz requests
    try std.testing.expectEqual(@as(usize, 7), recorder.requests.items.len);

    // Verify baseline request (unmarked template base)
    const baseline_req = recorder.requests.items[0];
    try std.testing.expect(std.mem.indexOf(u8, baseline_req, "GET /test?a=x&b=y HTTP/1.1") != null);

    // Verify no section markers in ANY request
    for (recorder.requests.items) |req| {
        try std.testing.expect(std.mem.indexOf(u8, req, "§") == null);
        try std.testing.expect(std.mem.indexOf(u8, req, "\xC2\xA7") == null);
    }

    // Verify captured envelopes in spool
    try std.testing.expectEqual(@as(usize, 6), runtime.spool.envelopes.items.len);
    for (0..6) |ord| {
        try std.testing.expect(runtime.spool.isCommitted(ord));
    }
}

test "attack runtime: Battering Ram exact enumeration (2 positions, 3 payloads = 3 requests)" {
    const allocator = std.testing.allocator;

    var recorder = RequestRecorder.init(allocator);
    defer recorder.deinit(allocator);
    global_recorder = &recorder;
    global_allocator = allocator;
    defer {
        global_recorder = null;
        global_allocator = null;
    }

    const raw = "GET /test?a=§x§&b=§y§ HTTP/1.1\r\nHost: example.com\r\n\r\n";
    const template = try template_mod.compile(allocator, raw, 0, true, null);

    const target = PreparedTarget{
        .scheme = .http,
        .host = try allocator.dupe(u8, "example.com"),
        .port = 80,
        .is_head = false,
    };

    const dummy_addr = [_]std.net.Address{try std.net.Address.parseIp4("127.0.0.1", 80)};
    const payload_one = PayloadSource{ .memory = try MemorySource.init(allocator, &[_][]const u8{ "alpha", "beta", "gamma" } ) };
    const payloads = try singleSourceSlice(allocator, payload_one);

    const plan = try createPlan(allocator, 101, .battering_ram, template, payloads, 3, 0, 5000, target, &dummy_addr);
    try std.testing.expectEqual(@as(u64, 3), plan.total_jobs);

    const runtime = try AttackRuntime.create(allocator, plan, true);
    defer runtime.destroy();

    for (runtime.workers) |*w| {
        w.transport_override = mockRecordingTransport;
    }

    try runtime.start();

    while (runtime.control.phase_atomic.load(.acquire) != @intFromEnum(Phase.completed)) {
        std.time.sleep(1 * std.time.ns_per_ms);
    }
    runtime.joinAll();

    try std.testing.expectEqual(Phase.completed, @as(Phase, @enumFromInt(runtime.control.phase_atomic.load(.acquire))));
    try std.testing.expectEqual(@as(u64, 3), runtime.counters.committed.load(.acquire));

    // 1 baseline + 3 fuzz requests = 4 requests
    try std.testing.expectEqual(@as(usize, 4), recorder.requests.items.len);

    // Verify all markers replaced together in fuzz requests
    var found_alpha = false;
    var found_beta = false;
    var found_gamma = false;

    for (recorder.requests.items[1..]) |req| {
        try std.testing.expect(std.mem.indexOf(u8, req, "§") == null);
        if (std.mem.indexOf(u8, req, "GET /test?a=alpha&b=alpha HTTP/1.1") != null) found_alpha = true;
        if (std.mem.indexOf(u8, req, "GET /test?a=beta&b=beta HTTP/1.1") != null) found_beta = true;
        if (std.mem.indexOf(u8, req, "GET /test?a=gamma&b=gamma HTTP/1.1") != null) found_gamma = true;
    }

    try std.testing.expect(found_alpha);
    try std.testing.expect(found_beta);
    try std.testing.expect(found_gamma);
}

test "attack runtime: concurrency 1 and 64" {
    const allocator = std.testing.allocator;

    // Test concurrency 1
    {
        const raw = "GET /item?id=§1§ HTTP/1.1\r\nHost: example.com\r\n\r\n";
        const template = try template_mod.compile(allocator, raw, 0, true, null);
        const target = PreparedTarget{
            .scheme = .http,
            .host = try allocator.dupe(u8, "example.com"),
            .port = 80,
            .is_head = false,
        };
        const dummy_addr = [_]std.net.Address{try std.net.Address.parseIp4("127.0.0.1", 80)};
        const payload_one = PayloadSource{ .numeric = try NumericSource.init(1, 10, 1) };
    const payloads = try singleSourceSlice(allocator, payload_one);
        const plan = try createPlan(allocator, 1, .sniper, template, payloads, 1, 0, 5000, target, &dummy_addr);
        const runtime = try AttackRuntime.create(allocator, plan, false);
        defer runtime.destroy();

        for (runtime.workers) |*w| {
            w.transport_override = mockTransportSuccess;
        }
        try runtime.start();

        while (runtime.control.phase_atomic.load(.acquire) != @intFromEnum(Phase.completed)) {
            std.time.sleep(1 * std.time.ns_per_ms);
        }
        runtime.joinAll();

        try std.testing.expectEqual(@as(u64, 10), runtime.counters.committed.load(.acquire));
    }

    // Test concurrency 64
    {
        const raw = "GET /item?id=§1§ HTTP/1.1\r\nHost: example.com\r\n\r\n";
        const template = try template_mod.compile(allocator, raw, 0, true, null);
        const target = PreparedTarget{
            .scheme = .http,
            .host = try allocator.dupe(u8, "example.com"),
            .port = 80,
            .is_head = false,
        };
        const dummy_addr = [_]std.net.Address{try std.net.Address.parseIp4("127.0.0.1", 80)};
        const payload_one = PayloadSource{ .numeric = try NumericSource.init(1, 64, 1) };
    const payloads = try singleSourceSlice(allocator, payload_one);
        const plan = try createPlan(allocator, 2, .sniper, template, payloads, 64, 0, 5000, target, &dummy_addr);
        const runtime = try AttackRuntime.create(allocator, plan, false);
        defer runtime.destroy();

        for (runtime.workers) |*w| {
            w.transport_override = mockTransportSuccess;
        }
        try runtime.start();

        while (runtime.control.phase_atomic.load(.acquire) != @intFromEnum(Phase.completed)) {
            std.time.sleep(1 * std.time.ns_per_ms);
        }
        runtime.joinAll();

        try std.testing.expectEqual(@as(u64, 64), runtime.counters.committed.load(.acquire));
    }
}

test "attack runtime: pause, resume, and cancel" {
    const allocator = std.testing.allocator;

    const raw = "GET /item?id=§1§ HTTP/1.1\r\nHost: example.com\r\n\r\n";
    const template = try template_mod.compile(allocator, raw, 0, true, null);
    const target = PreparedTarget{
        .scheme = .http,
        .host = try allocator.dupe(u8, "example.com"),
        .port = 80,
        .is_head = false,
    };
    const dummy_addr = [_]std.net.Address{try std.net.Address.parseIp4("127.0.0.1", 80)};
    // 500 jobs with small delay
    const payload_one = PayloadSource{ .numeric = try NumericSource.init(1, 500, 1) };
    const payloads = try singleSourceSlice(allocator, payload_one);
    const plan = try createPlan(allocator, 3, .sniper, template, payloads, 4, 1, 5000, target, &dummy_addr);
    const runtime = try AttackRuntime.create(allocator, plan, false);
    defer runtime.destroy();

    for (runtime.workers) |*w| {
        w.transport_override = mockTransportSuccess;
    }

    try runtime.start();

    // Wait until running
    while (runtime.control.phase_atomic.load(.acquire) != @intFromEnum(Phase.running)) {
        std.time.sleep(1 * std.time.ns_per_ms);
    }

    // Pause attack
    try runtime.pause();
    try std.testing.expectEqual(Phase.paused, @as(Phase, @enumFromInt(runtime.control.phase_atomic.load(.acquire))));

    const committed_at_pause = runtime.counters.committed.load(.acquire);
    std.time.sleep(10 * std.time.ns_per_ms);
    // In-flight may have completed, but no new starts should have happened
    const committed_after_sleep = runtime.counters.committed.load(.acquire);
    try std.testing.expect(committed_after_sleep <= committed_at_pause + 4);

    // Resume attack
    try runtime.@"resume"();
    try std.testing.expectEqual(Phase.running, @as(Phase, @enumFromInt(runtime.control.phase_atomic.load(.acquire))));

    // Cancel attack
    runtime.cancel();
    runtime.joinAll();

    const final_phase: Phase = @enumFromInt(runtime.control.phase_atomic.load(.acquire));
    try std.testing.expect(final_phase == .cancelled or final_phase == .completed);
}

test "attack runtime: stress 10,000 jobs throughput" {
    const allocator = std.testing.allocator;

    const raw = "GET /item?id=§1§ HTTP/1.1\r\nHost: example.com\r\n\r\n";
    const template = try template_mod.compile(allocator, raw, 0, true, null);
    const target = PreparedTarget{
        .scheme = .http,
        .host = try allocator.dupe(u8, "example.com"),
        .port = 80,
        .is_head = false,
    };
    const dummy_addr = [_]std.net.Address{try std.net.Address.parseIp4("127.0.0.1", 80)};
    const payload_one = PayloadSource{ .numeric = try NumericSource.init(1, 10_000, 1) };
    const payloads = try singleSourceSlice(allocator, payload_one);
    const plan = try createPlan(allocator, 4, .sniper, template, payloads, 16, 0, 5000, target, &dummy_addr);
    const runtime = try AttackRuntime.create(allocator, plan, false);
    defer runtime.destroy();

    for (runtime.workers) |*w| {
        w.transport_override = mockTransportSuccess;
    }

    try runtime.start();

    while (runtime.control.phase_atomic.load(.acquire) != @intFromEnum(Phase.completed)) {
        std.time.sleep(1 * std.time.ns_per_ms);
    }
    runtime.joinAll();

    try std.testing.expectEqual(Phase.completed, @as(Phase, @enumFromInt(runtime.control.phase_atomic.load(.acquire))));
    try std.testing.expectEqual(@as(u64, 10_000), runtime.counters.committed.load(.acquire));
    try std.testing.expectEqual(@as(u64, 10_000), runtime.counters.succeeded.load(.acquire));
}

// ---------------------------------------------------------------------------
// Spec 401: Pitchfork and Cluster Bomb
// ---------------------------------------------------------------------------

/// Test helper: two per-position sources (multi-list plans).
fn twoSourceSlice(allocator: std.mem.Allocator, a: PayloadSource, b: PayloadSource) ![]PayloadSource {
    const slice = try allocator.alloc(PayloadSource, 2);
    errdefer allocator.free(slice);
    slice[0] = a;
    slice[1] = b;
    return slice;
}

test "plan: Pitchfork enumeration is lockstep over every source" {
    // Two sources of 2 and 3 payloads: total = min(2, 3) = 2, and every
    // source contributes its ordinal-th payload (Spec 401 §3.1).
    const counts = [_]u64{ 2, 3 };

    try std.testing.expectEqual(@as(u64, 2), try planTotal(.pitchfork, 2, &counts));

    const t0 = taskIndicesFor(.pitchfork, 0, &counts);
    try std.testing.expectEqual(@as(?u8, null), t0.position_index);
    try std.testing.expectEqual(@as(u64, 0), t0.multi_payloads[0]);
    try std.testing.expectEqual(@as(u64, 0), t0.multi_payloads[1]);

    const t1 = taskIndicesFor(.pitchfork, 1, &counts);
    try std.testing.expectEqual(@as(u64, 1), t1.multi_payloads[0]);
    try std.testing.expectEqual(@as(u64, 1), t1.multi_payloads[1]);
}

test "plan: Cluster Bomb enumeration is mixed-radix, last position fastest" {
    // 2 x 3 = 6 requests in the documented Burp order: the last position
    // is the fastest-varying digit (Spec 401 §3.1).
    const counts = [_]u64{ 2, 3 };

    try std.testing.expectEqual(@as(u64, 6), try planTotal(.cluster_bomb, 2, &counts));

    const expected = [_][2]u64{
        .{ 0, 0 }, .{ 0, 1 }, .{ 0, 2 },
        .{ 1, 0 }, .{ 1, 1 }, .{ 1, 2 },
    };
    for (expected, 0..) |pair, ordinal| {
        const t = taskIndicesFor(.cluster_bomb, ordinal, &counts);
        try std.testing.expectEqual(@as(?u8, null), t.position_index);
        try std.testing.expectEqual(pair[0], t.multi_payloads[0]);
        try std.testing.expectEqual(pair[1], t.multi_payloads[1]);
    }
}

test "plan: multi-list source count contract" {
    const allocator = std.testing.allocator;

    const raw = "GET /test?a=§x§&b=§y§ HTTP/1.1\r\nHost: example.com\r\n\r\n";
    var compiled = try template_mod.compile(allocator, raw, 0, true, null);
    defer compiled.deinit();

    const target = PreparedTarget{
        .scheme = .http,
        .host = try allocator.dupe(u8, "example.com"),
        .port = 80,
        .is_head = false,
    };
    const dummy_addr = [_]std.net.Address{try std.net.Address.parseIp4("127.0.0.1", 80)};

    // One source for a two-position pitchfork is a contract violation.
    const payload_one = PayloadSource{ .memory = try MemorySource.init(allocator, &[_][]const u8{ "a", "b" }) };
    const payloads = try singleSourceSlice(allocator, payload_one);

    const res = createPlan(allocator, 9, .pitchfork, compiled, payloads, 2, 0, 5000, target, &dummy_addr);
    try std.testing.expectError(error.SourceCountMismatch, res);

    // Ownership stays with the caller after the error.
    payloads[0].deinit(allocator);
    allocator.free(payloads);
    var target_mut = target;
    target_mut.deinit(allocator);
}

test "plan: Cluster Bomb refuses totals over the hard cap" {
    const counts = [_]u64{ 1000, 1000, 1000 };
    try std.testing.expectError(error.TooManyRequests, planTotal(.cluster_bomb, 3, &counts));

    // The confirmation band stays legal at the plan level (the gate is the
    // controller's job, Spec 401 §3.3).
    const band = [_]u64{ 50, 40, 30 };
    try std.testing.expectEqual(@as(u64, 60_000), try planTotal(.cluster_bomb, 3, &band));
    try std.testing.expect(cluster_bomb_confirm_threshold < 60_000);
}

test "attack runtime: Pitchfork exact sequence (lockstep, 1 worker)" {
    const allocator = std.testing.allocator;

    var recorder = RequestRecorder.init(allocator);
    defer recorder.deinit(allocator);
    global_recorder = &recorder;
    global_allocator = allocator;
    defer {
        global_recorder = null;
        global_allocator = null;
    }

    const raw = "GET /login?u=§user§&p=§pass§ HTTP/1.1\r\nHost: example.com\r\n\r\n";
    const template = try template_mod.compile(allocator, raw, 0, true, null);

    const target = PreparedTarget{
        .scheme = .http,
        .host = try allocator.dupe(u8, "example.com"),
        .port = 80,
        .is_head = false,
    };
    const dummy_addr = [_]std.net.Address{try std.net.Address.parseIp4("127.0.0.1", 80)};

    const src_a = PayloadSource{ .memory = try MemorySource.init(allocator, &[_][]const u8{ "alice", "bob" }) };
    const src_b = PayloadSource{ .memory = try MemorySource.init(allocator, &[_][]const u8{ "x", "y", "z" }) };
    const payloads = try twoSourceSlice(allocator, src_a, src_b);

    // min(2, 3) = 2 requests: the longer list is truncated with a plan-level
    // total, never a partial job (Spec 401 acceptance 3).
    const plan = try createPlan(allocator, 200, .pitchfork, template, payloads, 1, 0, 5000, target, &dummy_addr);
    try std.testing.expectEqual(@as(u64, 2), plan.total_jobs);

    const runtime = try AttackRuntime.create(allocator, plan, true);
    defer runtime.destroy();

    for (runtime.workers) |*w| {
        w.transport_override = mockRecordingTransport;
    }

    try runtime.start();
    while (runtime.control.phase_atomic.load(.acquire) != @intFromEnum(Phase.completed)) {
        std.time.sleep(1 * std.time.ns_per_ms);
    }
    runtime.joinAll();

    try std.testing.expectEqual(@as(u64, 2), runtime.counters.committed.load(.acquire));
    // 1 baseline + 2 fuzz requests.
    try std.testing.expectEqual(@as(usize, 3), recorder.requests.items.len);

    // One worker => completion order == ordinal order.
    try std.testing.expect(std.mem.indexOf(u8, recorder.requests.items[1], "u=alice&p=x") != null);
    try std.testing.expect(std.mem.indexOf(u8, recorder.requests.items[2], "u=bob&p=y") != null);
}

test "attack runtime: Cluster Bomb exact sequence (cartesian, 1 worker)" {
    const allocator = std.testing.allocator;

    var recorder = RequestRecorder.init(allocator);
    defer recorder.deinit(allocator);
    global_recorder = &recorder;
    global_allocator = allocator;
    defer {
        global_recorder = null;
        global_allocator = null;
    }

    const raw = "GET /login?u=§user§&p=§pass§ HTTP/1.1\r\nHost: example.com\r\n\r\n";
    const template = try template_mod.compile(allocator, raw, 0, true, null);

    const target = PreparedTarget{
        .scheme = .http,
        .host = try allocator.dupe(u8, "example.com"),
        .port = 80,
        .is_head = false,
    };
    const dummy_addr = [_]std.net.Address{try std.net.Address.parseIp4("127.0.0.1", 80)};

    const src_a = PayloadSource{ .memory = try MemorySource.init(allocator, &[_][]const u8{ "alice", "bob" }) };
    const src_b = PayloadSource{ .memory = try MemorySource.init(allocator, &[_][]const u8{ "x", "y", "z" }) };
    const payloads = try twoSourceSlice(allocator, src_a, src_b);

    // 2 x 3 = 6 requests, last position fastest.
    const plan = try createPlan(allocator, 201, .cluster_bomb, template, payloads, 1, 0, 5000, target, &dummy_addr);
    try std.testing.expectEqual(@as(u64, 6), plan.total_jobs);

    const runtime = try AttackRuntime.create(allocator, plan, true);
    defer runtime.destroy();

    for (runtime.workers) |*w| {
        w.transport_override = mockRecordingTransport;
    }

    try runtime.start();
    while (runtime.control.phase_atomic.load(.acquire) != @intFromEnum(Phase.completed)) {
        std.time.sleep(1 * std.time.ns_per_ms);
    }
    runtime.joinAll();

    try std.testing.expectEqual(@as(u64, 6), runtime.counters.committed.load(.acquire));
    // 1 baseline + 6 fuzz requests.
    try std.testing.expectEqual(@as(usize, 7), recorder.requests.items.len);

    const expected = [_][]const u8{
        "u=alice&p=x", "u=alice&p=y", "u=alice&p=z",
        "u=bob&p=x",   "u=bob&p=y",   "u=bob&p=z",
    };
    for (expected, 0..) |frag, i| {
        try std.testing.expect(std.mem.indexOf(u8, recorder.requests.items[i + 1], frag) != null);
    }
}

test "controller: Cluster Bomb confirmation gate (10k band)" {
    const controller_mod = @import("controller.zig");
    const allocator = std.testing.allocator;

    var ctrl = try controller_mod.FuzzerController.init(allocator);
    defer ctrl.deinit();

    // Two positions in the template. Replace the draft editor content via
    // the gap-buffer API: delete everything, insert the new template, bump
    // the revision so positionCount() sees the compiled result.
    const raw = "GET /t?u=§user§&p=§pass§ HTTP/1.1\r\nHost: localhost\r\n\r\n";
    _ = ctrl.model.editor.document.buffer.deleteBefore(ctrl.model.editor.document.buffer.len());
    try ctrl.model.editor.document.buffer.insert(raw);
    ctrl.model.editor.document.revision +%= 1;
    try ctrl.recompileTemplate(true);

    ctrl.model.attack_type = .cluster_bomb;

    // Arm slot 0 and slot 1 (200 x 100 = 20,000 requests: in the band).
    try ctrl.setNumericRange(1, 200, 1);
    try ctrl.setNumericRange(1, 100, 1);
    try std.testing.expect(ctrl.model.payload_slots[0] != null);
    try std.testing.expect(ctrl.model.payload_slots[1] != null);

    // The gate fires before any plan/network work.
    const res = ctrl.startAttackWithStore(null);
    try std.testing.expectError(error.NeedsConfirmation, res);
    try std.testing.expect(ctrl.model.confirmation != null);
    try std.testing.expectEqual(@import("model.zig").ConfirmationKind.cluster_bomb_confirm, ctrl.model.confirmation.?.kind);
    try std.testing.expect(std.mem.indexOf(u8, ctrl.model.confirmation.?.prompt, "20") != null);

    // Declining leaves the draft untouched and clears the confirmation.
    try ctrl.handleConfirmation(false, null);
    try std.testing.expect(ctrl.model.confirmation == null);
    try std.testing.expect(ctrl.model.state == .draft);
}

// ---------------------------------------------------------------------------
// Spec 402: Grep/Extract and Chained Fuzzing
// ---------------------------------------------------------------------------

const extract_mod = @import("extract.zig");
const ExtractPattern = extract_mod.ExtractPattern;
const fuzzer_controller_mod = @import("controller.zig");
const result_service_mod = @import("result_service.zig");

fn mockExtractFixtureTransport(
    worker: *Worker,
    scheme: Scheme,
    host: []const u8,
    wire: []const u8,
    is_head: bool,
    addresses: []const std.net.Address,
    deadline_ns: i128,
) TransportResult {
    _ = worker;
    _ = scheme;
    _ = host;
    _ = is_head;
    _ = addresses;
    _ = deadline_ns;

    if (global_recorder) |rec| {
        if (global_allocator) |alloc| rec.record(alloc, wire);
    }

    const fixture_1 = "HTTP/1.1 200 OK\r\nContent-Length: 52\r\n\r\n<input name=\"csrf\" value=\"E1\" type=\"hidden\">";
    const fixture_2 = "HTTP/1.1 200 OK\r\nContent-Length: 52\r\n\r\n<input name=\"csrf\" value=\"E2\" type=\"hidden\">";
    const fixture_3 = "HTTP/1.1 200 OK\r\nContent-Length: 52\r\n\r\n<input name=\"csrf\" value=\"E3\" type=\"hidden\">";
    const fixture_none = "HTTP/1.1 200 OK\r\nContent-Length: 9\r\n\r\nno-extract";

    const captured: []const u8 = if (std.mem.indexOf(u8, wire, "q=1 ") != null)
        fixture_1
    else if (std.mem.indexOf(u8, wire, "q=2 ") != null)
        fixture_2
    else if (std.mem.indexOf(u8, wire, "q=3 ") != null)
        fixture_3
    else
        fixture_none;

    return .{
        .status = 200,
        .body_length = captured.len,
        .body_digest = [_]u8{9} ** 32,
        .duration_ns = 250,
        .truncated = false,
        .error_code = null,
        .captured_body = captured,
        .captured_body_storage = null,
    };
}

test "attack runtime: worker extraction fills extracts only on matching rows (spec 402)" {
    const allocator = std.testing.allocator;

    var recorder = RequestRecorder.init(allocator);
    defer recorder.deinit(allocator);
    global_recorder = &recorder;
    global_allocator = allocator;
    defer {
        global_recorder = null;
        global_allocator = null;
    }

    const raw = "GET /v?q=\xC2\xA7q\xC2\xA7 HTTP/1.1\r\nHost: example.com\r\n\r\n";
    const template = try template_mod.compile(allocator, raw, 0, true, null);
    const target = PreparedTarget{
        .scheme = .http,
        .host = try allocator.dupe(u8, "example.com"),
        .port = 80,
        .is_head = false,
    };
    const dummy_addr = [_]std.net.Address{try std.net.Address.parseIp4("127.0.0.1", 80)};
    const payload_one = PayloadSource{ .memory = try MemorySource.init(allocator, &[_][]const u8{ "1", "2", "x" }) };
    const payloads = try singleSourceSlice(allocator, payload_one);

    var plan = try createPlan(allocator, 402, .battering_ram, template, payloads, 1, 0, 5000, target, &dummy_addr);
    plan.extract_pattern = try ExtractPattern.init(allocator, "value=\"([^\"]+)\"");
    try std.testing.expectEqual(@as(u64, 3), plan.total_jobs);

    const runtime = try AttackRuntime.create(allocator, plan, false);
    defer runtime.destroy();
    for (runtime.workers) |*w| w.transport_override = mockExtractFixtureTransport;

    try runtime.start();
    while (runtime.control.phase_atomic.load(.acquire) != @intFromEnum(Phase.completed)) {
        std.time.sleep(1 * std.time.ns_per_ms);
    }
    runtime.joinAll();

    try std.testing.expectEqual(@as(u64, 3), runtime.counters.committed.load(.acquire));
    try std.testing.expectEqual(@as(u64, 2), runtime.counters.extract_matches.load(.acquire));

    // Single worker => committed order equals ordinal order.
    const rec0 = try runtime.spool.readRecord(0);
    try std.testing.expect(rec0.extract_present);
    try std.testing.expectEqualStrings("E1", rec0.extract[0..rec0.extract_length]);

    const rec1 = try runtime.spool.readRecord(1);
    try std.testing.expect(rec1.extract_present);
    try std.testing.expectEqualStrings("E2", rec1.extract[0..rec1.extract_length]);

    const rec2 = try runtime.spool.readRecord(2);
    try std.testing.expect(!rec2.extract_present);
    try std.testing.expectEqual(@as(u8, 0), rec2.extract_length);

    // Fixed-record ledger invariants: 256-byte main records + 130-byte
    // parallel extract slots.
    const main_stat = try std.posix.fstat(runtime.spool.file.handle);
    try std.testing.expectEqual(@as(u64, 4096 + 3 * 256), @as(u64, @intCast(main_stat.size)));
    const ex_stat = try std.posix.fstat(runtime.spool.extract_file.handle);
    try std.testing.expectEqual(@as(u64, 3 * @import("result_spool.zig").EXTRACT_ENTRY_SIZE), @as(u64, @intCast(ex_stat.size)));
}

test "ResultService: extracts survive paging, sorting, and ledger reads (spec 402)" {
    const allocator = std.testing.allocator;
    const attack_id: plan_mod.AttackId = 777;
    var spool = try ResultSpool.init(allocator, null, attack_id, 3, null);
    defer spool.deinit();

    var env = ResultEnvelope{
        .attack_id = attack_id,
        .ordinal = 0,
        .position_index = 0,
        .payload_index = 0,
        .payload_length = 1,
        .payload_preview = [_]u8{0} ** 128,
        .payload_preview_length = 1,
        .payload_digest = [_]u8{1} ** 32,
        .status = 500,
        .response_body_length = 10,
        .response_digest = [_]u8{2} ** 32,
        .duration_ns = 100,
        .response_truncated = false,
        .outcome = .http,
        .extract_present = true,
        .extract_length = 6,
    };
    @memcpy(env.extract[0..6], "alpha1");
    try spool.recordEnvelope(env);

    env.ordinal = 1;
    env.status = 200;
    env.extract_present = false;
    env.extract_length = 0;
    try spool.recordEnvelope(env);

    env.ordinal = 2;
    env.status = 404;
    env.extract_present = true;
    env.extract_length = 6;
    @memcpy(env.extract[0..6], "gamma2");
    try spool.recordEnvelope(env);

    var svc = try result_service_mod.ResultService.init(allocator, attack_id, spool);
    defer svc.deinit();

    // Sort by status ascending: record 1 (200), record 2 (404), record 0 (500).
    svc.handleSortRequest(.{
        .attack_id = attack_id,
        .view_generation = 1,
        .sort_key = .status,
        .sort_direction = .ascending,
    });
    var sort_reply = svc.reply_channel.pop().?;
    defer sort_reply.deinit(allocator);
    try std.testing.expect(sort_reply == .sort_ready);

    svc.handlePageRequest(.{
        .attack_id = attack_id,
        .view_generation = 1,
        .first_row = 0,
        .row_count = 10,
    });
    var page_reply = svc.reply_channel.pop().?;
    defer page_reply.deinit(allocator);
    switch (page_reply) {
        .page => |p| {
            try std.testing.expectEqual(@as(usize, 3), p.rows.len);
            try std.testing.expectEqual(@as(u64, 1), p.rows[0].ordinal);
            try std.testing.expect(!p.rows[0].extract_present);
            try std.testing.expectEqual(@as(u64, 2), p.rows[1].ordinal);
            try std.testing.expect(p.rows[1].extract_present);
            try std.testing.expectEqualStrings("gamma2", p.rows[1].extractValue());
            try std.testing.expectEqual(@as(u64, 0), p.rows[2].ordinal);
            try std.testing.expect(p.rows[2].extract_present);
            try std.testing.expectEqualStrings("alpha1", p.rows[2].extractValue());
        },
        else => return error.TestUnexpectedResult,
    }
}

test "controller: /extract validation preserves state and /chain start replays extracts" {
    const allocator = std.testing.allocator;

    var recorder = RequestRecorder.init(allocator);
    defer recorder.deinit(allocator);
    global_recorder = &recorder;
    global_allocator = allocator;
    defer {
        global_recorder = null;
        global_allocator = null;
    }

    var ctrl = try fuzzer_controller_mod.FuzzerController.init(allocator);
    defer ctrl.deinit();
    worker_mod.test_transport_override = mockExtractFixtureTransport;
    defer worker_mod.test_transport_override = null;
    ctrl.model.concurrency = 1;

    // One marked position in the template.
    const raw = "GET /v?q=\xC2\xA7q\xC2\xA7 HTTP/1.1\r\nHost: localhost\r\n\r\n";
    _ = ctrl.model.editor.document.buffer.deleteBefore(ctrl.model.editor.document.buffer.len());
    try ctrl.model.editor.document.buffer.insert(raw);
    ctrl.model.editor.document.revision +%= 1;
    try ctrl.recompileTemplate(true);

    // Invalid patterns fail at configuration time with a stable message and
    // leave the existing pattern untouched.
    try ctrl.setExtractPattern("value=\"([^\"]+)\"");
    const before = ctrl.model.extract_pattern.?.patternSlice();
    try std.testing.expectError(error.TooManyCaptureGroups, ctrl.setExtractPattern("(a)(b)"));
    try std.testing.expectEqualStrings(before, ctrl.model.extract_pattern.?.patternSlice());
    try std.testing.expect(ctrl.model.diagnostic != null);
    try std.testing.expect(std.mem.indexOf(u8, ctrl.model.diagnostic.?, "at most one capture group") != null);

    // Clear and restore.
    try ctrl.clearExtractPattern();
    try std.testing.expect(ctrl.model.extract_pattern == null);
    try ctrl.setExtractPattern("value=\"([^\"]+)\"");
    try std.testing.expect(ctrl.model.extract_pattern != null);

    try ctrl.setNumericRange(1, 3, 1);
    try ctrl.startAttackWithStore(null);
    var waited: usize = 0;
    while (ctrl.model.state != .completed and waited < 5000) : (waited += 1) {
        ctrl.tick();
        std.time.sleep(1 * std.time.ns_per_ms);
    }
    try std.testing.expectEqual(@import("model.zig").AttackState.completed, ctrl.model.state);
    try std.testing.expectEqual(@as(u64, 3), ctrl.extractMatchCount());

    // Dirty-draft chain start needs confirmation; decline leaves run intact.
    ctrl.model.template_dirty = true;
    try std.testing.expectError(error.NeedsConfirmation, ctrl.startChain(false));
    try std.testing.expectEqual(@import("model.zig").ConfirmationKind.chain_start, ctrl.model.confirmation.?.kind);
    try ctrl.handleConfirmation(false, null);
    try std.testing.expect(ctrl.model.confirmation == null);
    try std.testing.expectEqual(@import("model.zig").AttackState.completed, ctrl.model.state);

    // Clean chain start promotes the 3 extracts into a new draft.
    ctrl.model.template_dirty = false;
    try ctrl.startChain(false);
    try std.testing.expectEqual(@import("model.zig").AttackState.draft, ctrl.model.state);
    try std.testing.expect(ctrl.model.runtime == null);
    try std.testing.expect(ctrl.model.chain_source != null);
    try std.testing.expectEqual(@as(u64, 1), ctrl.model.chain_source.?.source_attack_id);
    try std.testing.expectEqual(@as(u64, 3), ctrl.model.chain_source.?.count());
    try std.testing.expectEqual(@as(u8, 0), ctrl.model.chain_source.?.target_position);

    var status_buf: [128]u8 = undefined;
    const status = ctrl.formatChainStatus(&status_buf);
    try std.testing.expect(std.mem.indexOf(u8, status, "attack #1") != null);
    try std.testing.expect(std.mem.indexOf(u8, status, "3 extracts") != null);
    try std.testing.expect(std.mem.indexOf(u8, status, "position 1") != null);

    // The chained source becomes the payload source of the next run and the
    // plan length is exactly the extract count.
    const requests_before = recorder.requests.items.len;
    try ctrl.startAttackWithStore(null);
    const runtime = ctrl.model.runtime.?;
    try std.testing.expectEqual(@as(u64, 3), runtime.plan.total_jobs);
    waited = 0;
    while (ctrl.model.state != .completed and waited < 5000) : (waited += 1) {
        ctrl.tick();
        std.time.sleep(1 * std.time.ns_per_ms);
    }
    try std.testing.expectEqual(@import("model.zig").AttackState.completed, ctrl.model.state);

    var saw_e1 = false;
    var saw_e2 = false;
    var saw_e3 = false;
    for (recorder.requests.items[requests_before..]) |wire| {
        if (std.mem.indexOf(u8, wire, "q=E1 ") != null) saw_e1 = true;
        if (std.mem.indexOf(u8, wire, "q=E2 ") != null) saw_e2 = true;
        if (std.mem.indexOf(u8, wire, "q=E3 ") != null) saw_e3 = true;
    }
    try std.testing.expect(saw_e1 and saw_e2 and saw_e3);

    // The chained source survives the new run until the draft is cleared.
    try std.testing.expect(ctrl.model.chain_source != null);
    try ctrl.cloneFromRaw("GET /other HTTP/1.1\r\nHost: localhost\r\n\r\n", null, true);
    try std.testing.expect(ctrl.model.chain_source == null);
    try std.testing.expectEqualStrings("Chain source: none", ctrl.formatChainStatus(&status_buf));
}

test "extract fuzz-smoke: 100k adversarial pattern/subject pairs stay bounded (spec 402)" {
    const seed: u64 = 0x402_5EED;
    std.debug.print("extract fuzz-smoke seed=0x{x}\n", .{seed});
    var prng = std.Random.DefaultPrng.init(seed);
    const rand = prng.random();

    const pat_alphabet = "abcABC012()[]|*+?{}^$.\\\\\"',=_-:; ";
    const subj_alphabet = "abcABC012()[]|*+?{}^$.\\\\\"',=_-:;\r\n\t\x00\xff\xc3\xa9";

    var pat_buf: [48]u8 = undefined;
    var subj_buf: [128]u8 = undefined;

    for (0..100_000) |iter| {
        const plen = rand.intRangeAtMost(usize, 0, pat_buf.len);
        for (pat_buf[0..plen]) |*b| b.* = pat_alphabet[rand.uintLessThan(usize, pat_alphabet.len)];
        const slen = rand.intRangeAtMost(usize, 0, subj_buf.len);
        for (subj_buf[0..slen]) |*b| b.* = subj_alphabet[rand.uintLessThan(usize, subj_alphabet.len)];

        const pattern = ExtractPattern.init(std.testing.allocator, pat_buf[0..plen]) catch continue;
        _ = pattern.matchFirst(subj_buf[0..slen]);

        // Progress marker keeps the seed context visible if a later step fails.
        if (iter == 50_000) {
            std.debug.print("extract fuzz-smoke seed=0x{x} mid=50000\n", .{seed});
        }
    }
}

test "controller: chained source mixes with payload slots in Pitchfork (spec 402)" {
    const allocator = std.testing.allocator;

    var recorder = RequestRecorder.init(allocator);
    defer recorder.deinit(allocator);
    global_recorder = &recorder;
    global_allocator = allocator;
    defer {
        global_recorder = null;
        global_allocator = null;
    }

    var ctrl = try fuzzer_controller_mod.FuzzerController.init(allocator);
    defer ctrl.deinit();
    worker_mod.test_transport_override = mockExtractFixtureTransport;
    defer worker_mod.test_transport_override = null;
    ctrl.model.concurrency = 1;

    const raw = "GET /x?a=\xC2\xA7a\xC2\xA7&b=\xC2\xA7b\xC2\xA7 HTTP/1.1\r\nHost: localhost\r\n\r\n";
    _ = ctrl.model.editor.document.buffer.deleteBefore(ctrl.model.editor.document.buffer.len());
    try ctrl.model.editor.document.buffer.insert(raw);
    ctrl.model.editor.document.revision +%= 1;
    try ctrl.recompileTemplate(true);
    ctrl.model.attack_type = .pitchfork;

    const chain_items = [_][]const u8{ "E1", "E2" };
    ctrl.model.chain_source = .{
        .source_attack_id = 9,
        .target_position = 0,
        .values = try MemorySource.init(allocator, &chain_items),
    };

    // /payloads arms the next empty position (slot 1), skipping the chained
    // source already occupying position 0.
    try ctrl.setNumericRange(1, 2, 1);
    try std.testing.expect(ctrl.model.payload_slots[0] == null);
    try std.testing.expect(ctrl.model.payload_slots[1] != null);

    const before = recorder.requests.items.len;
    try ctrl.startAttackWithStore(null);
    const runtime = ctrl.model.runtime.?;
    try std.testing.expectEqual(@as(u64, 2), runtime.plan.total_jobs);
    try std.testing.expectEqual(@as(u64, 2), runtime.plan.counts[0]);
    try std.testing.expectEqual(@as(u64, 2), runtime.plan.counts[1]);

    var waited: usize = 0;
    while (ctrl.model.state != .completed and waited < 5000) : (waited += 1) {
        ctrl.tick();
        std.time.sleep(1 * std.time.ns_per_ms);
    }
    try std.testing.expectEqual(@import("model.zig").AttackState.completed, ctrl.model.state);

    var saw_first = false;
    var saw_second = false;
    for (recorder.requests.items[before..]) |wire| {
        if (std.mem.indexOf(u8, wire, "a=E1&b=1") != null) saw_first = true;
        if (std.mem.indexOf(u8, wire, "a=E2&b=2") != null) saw_second = true;
    }
    try std.testing.expect(saw_first and saw_second);
    try std.testing.expect(ctrl.model.chain_source != null);
}

test "controller: jar snapshot applied to baseline and workers, cookie count badge (spec 404)" {
    const allocator = std.testing.allocator;
    const cookies_mod = @import("../cookies/mod.zig");

    var recorder = RequestRecorder.init(allocator);
    defer recorder.deinit(allocator);
    global_recorder = &recorder;
    global_allocator = allocator;
    defer {
        global_recorder = null;
        global_allocator = null;
    }

    var jar = cookies_mod.CookieJar.init(allocator, .{});
    defer jar.deinit();
    var malformed: u64 = 0;
    const now = std.time.timestamp();
    const sc = cookies_mod.parse.parseSetCookie("sid=session123; Path=/", now, &malformed).?;
    try jar.storeSetCookie("localhost", "/", sc, now);

    var ctrl = try fuzzer_controller_mod.FuzzerController.init(allocator);
    defer ctrl.deinit();
    worker_mod.test_transport_override = mockExtractFixtureTransport;
    defer worker_mod.test_transport_override = null;
    ctrl.cookie_jar = &jar;
    ctrl.model.concurrency = 1;

    const raw = "GET /v?q=\xC2\xA7q\xC2\xA7 HTTP/1.1\r\nHost: localhost\r\n\r\n";
    _ = ctrl.model.editor.document.buffer.deleteBefore(ctrl.model.editor.document.buffer.len());
    try ctrl.model.editor.document.buffer.insert(raw);
    ctrl.model.editor.document.revision +%= 1;
    try ctrl.recompileTemplate(true);
    try ctrl.setNumericRange(1, 2, 1);

    try ctrl.startAttackWithStore(null);
    try std.testing.expectEqual(@as(usize, 1), ctrl.model.baseline_cookie_count);
    const runtime = ctrl.model.runtime.?;
    try std.testing.expect(runtime.plan.cookie_header != null);
    try std.testing.expectEqualStrings("sid=session123", runtime.plan.cookie_header.?);

    // Clearing the live jar after the snapshot must not change the attack's
    // baseline/worker cookie header.
    jar.clear();
    var waited: usize = 0;
    while (ctrl.model.state != .completed and waited < 5000) : (waited += 1) {
        ctrl.tick();
        std.time.sleep(1 * std.time.ns_per_ms);
    }
    try std.testing.expectEqual(@import("model.zig").AttackState.completed, ctrl.model.state);

    // Baseline + 2 fuzz jobs all carry the snapshotted cookie header.
    try std.testing.expect(recorder.requests.items.len >= 3);
    for (recorder.requests.items) |wire| {
        try std.testing.expect(std.mem.indexOf(u8, wire, "Cookie: sid=session123\r\n") != null);
    }
}

test "attack runtime: cookie merge preserves payload-overridden Cookie header (spec 404)" {
    const allocator = std.testing.allocator;

    var recorder = RequestRecorder.init(allocator);
    defer recorder.deinit(allocator);
    global_recorder = &recorder;
    global_allocator = allocator;
    defer {
        global_recorder = null;
        global_allocator = null;
    }

    const raw = "GET / HTTP/1.1\r\nHost: example.com\r\nCookie: sid=\xC2\xA7s\xC2\xA7\r\n\r\n";
    const template = try template_mod.compile(allocator, raw, 0, true, null);
    const target = PreparedTarget{
        .scheme = .http,
        .host = try allocator.dupe(u8, "example.com"),
        .port = 80,
        .is_head = false,
    };
    const dummy_addr = [_]std.net.Address{try std.net.Address.parseIp4("127.0.0.1", 80)};
    const payload_one = PayloadSource{ .memory = try MemorySource.init(allocator, &[_][]const u8{"override"}) };
    const payloads = try singleSourceSlice(allocator, payload_one);
    var plan = try createPlan(allocator, 404, .battering_ram, template, payloads, 1, 0, 5000, target, &dummy_addr);
    plan.cookie_header = try allocator.dupe(u8, "sid=jar; extra=1");

    const runtime = try AttackRuntime.create(allocator, plan, true);
    defer runtime.destroy();
    for (runtime.workers) |*w| w.transport_override = mockRecordingTransport;

    try runtime.start();
    while (runtime.control.phase_atomic.load(.acquire) != @intFromEnum(Phase.completed)) {
        std.time.sleep(1 * std.time.ns_per_ms);
    }
    runtime.joinAll();

    // Requests[0] is baseline ("s"), requests[1] is the fuzz job ("override").
    try std.testing.expect(recorder.requests.items.len >= 2);
    const fuzz_req = recorder.requests.items[1];
    try std.testing.expect(std.mem.indexOf(u8, fuzz_req, "Cookie: sid=override; extra=1\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, fuzz_req, "sid=jar") == null);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, fuzz_req, "sid="));
}
