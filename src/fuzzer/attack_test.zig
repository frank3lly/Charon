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
const taskForOrdinal = plan_mod.taskForOrdinal;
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
    var spool = try ResultSpool.init(allocator, 42, 10, false);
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

    // Duplicate ordinal 5
    try std.testing.expectError(error.DuplicateCompletion, spool.recordEnvelope(env));

    // Mismatched attack id
    var env_wrong_id = env;
    env_wrong_id.attack_id = 999;
    env_wrong_id.ordinal = 6;
    try std.testing.expectError(error.InternalInvariant, spool.recordEnvelope(env_wrong_id));

    // Out of bounds ordinal
    var env_oob = env;
    env_oob.ordinal = 10;
    try std.testing.expectError(error.InternalInvariant, spool.recordEnvelope(env_oob));
}

test "plan: Sniper and Battering Ram task mapping" {
    // Sniper: 2 positions, 3 payloads (total 6 jobs)
    const t0 = taskForOrdinal(.sniper, 0, 3);
    try std.testing.expectEqual(@as(?u8, 0), t0.position_index);
    try std.testing.expectEqual(@as(u64, 0), t0.payload_index);

    const t1 = taskForOrdinal(.sniper, 1, 3);
    try std.testing.expectEqual(@as(?u8, 0), t1.position_index);
    try std.testing.expectEqual(@as(u64, 1), t1.payload_index);

    const t2 = taskForOrdinal(.sniper, 2, 3);
    try std.testing.expectEqual(@as(?u8, 0), t2.position_index);
    try std.testing.expectEqual(@as(u64, 2), t2.payload_index);

    const t3 = taskForOrdinal(.sniper, 3, 3);
    try std.testing.expectEqual(@as(?u8, 1), t3.position_index);
    try std.testing.expectEqual(@as(u64, 0), t3.payload_index);

    const t5 = taskForOrdinal(.sniper, 5, 3);
    try std.testing.expectEqual(@as(?u8, 1), t5.position_index);
    try std.testing.expectEqual(@as(u64, 2), t5.payload_index);

    // Battering Ram: position_index is null, payload_index = ordinal
    const b0 = taskForOrdinal(.battering_ram, 0, 3);
    try std.testing.expectEqual(@as(?u8, null), b0.position_index);
    try std.testing.expectEqual(@as(u64, 0), b0.payload_index);

    const b2 = taskForOrdinal(.battering_ram, 2, 3);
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

    const payloads = PayloadSource{ .numeric = try NumericSource.init(1, 10, 1) };
    const dummy_addr = [_]std.net.Address{try std.net.Address.parseIp4("127.0.0.1", 80)};

    // Error: NoPositions
    const res_no_pos = createPlan(allocator, 1, .sniper, compiled_no_pos, payloads, 10, 0, 5000, target, &dummy_addr);
    try std.testing.expectError(error.NoPositions, res_no_pos);

    // Clean target after error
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
    const payloads = PayloadSource{ .numeric = try NumericSource.init(1, 5, 1) };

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
    const payloads = PayloadSource{ .memory = try MemorySource.init(allocator, &[_][]const u8{ "alpha", "beta", "gamma" }) };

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
    const payloads = PayloadSource{ .memory = try MemorySource.init(allocator, &[_][]const u8{ "alpha", "beta", "gamma" }) };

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
        const payloads = PayloadSource{ .numeric = try NumericSource.init(1, 10, 1) };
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
        const payloads = PayloadSource{ .numeric = try NumericSource.init(1, 64, 1) };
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
    const payloads = PayloadSource{ .numeric = try NumericSource.init(1, 500, 1) };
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
    const payloads = PayloadSource{ .numeric = try NumericSource.init(1, 10_000, 1) };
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
