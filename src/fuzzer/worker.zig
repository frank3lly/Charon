const std = @import("std");
const plan_mod = @import("plan.zig");
const result_ring_mod = @import("result_ring.zig");
const payload_mod = @import("payload/mod.zig");
const template_mod = @import("template.zig");
const substitute_mod = @import("substitute.zig");
const extract_mod = @import("extract.zig");
const cookies_apply = @import("../cookies/apply.zig");
const net = @import("../net/mod.zig");
const upstream = @import("../net/upstream.zig");
const EventLoop = net.EventLoop;
const Scheme = @import("../http/owned_request.zig").Scheme;
const engine = @import("../tls/engine.zig");
const TlsEngine = engine.TlsEngine;
const stream = @import("../tls/stream.zig");
const TlsStream = stream.TlsStream;
const IncrementalResponseParser = @import("../repeater/response_parser.zig").IncrementalResponseParser;

pub const WorkerErrorCode = plan_mod.WorkerErrorCode;
pub const WakePipe = result_ring_mod.WakePipe;
pub const ResultRing = result_ring_mod.ResultRing;
pub const ResultEnvelope = result_ring_mod.ResultEnvelope;
pub const ResultOutcome = result_ring_mod.ResultOutcome;
pub const BaselineHttp = result_ring_mod.BaselineHttp;
pub const WorkerMessage = result_ring_mod.WorkerMessage;
pub const PayloadScratch = payload_mod.PayloadScratch;
pub const Phase = @import("rate_limiter.zig").Phase;
pub const AttackRuntime = @import("attack_runtime.zig").AttackRuntime;

pub const TransportResult = struct {
    status: ?u16 = null,
    body_length: u64 = 0,
    body_digest: [32]u8 = [_]u8{0} ** 32,
    duration_ns: u64 = 0,
    truncated: bool = false,
    error_code: ?WorkerErrorCode = null,
    /// Spec 402: bounded copy of the response bytes captured for worker-side
    /// extraction. `captured_body_storage` owns the page-allocated buffer
    /// returned by the real transport; test transports may point at static
    /// bytes with no storage.
    captured_body: []const u8 = &.{},
    captured_body_storage: ?[]u8 = null,
};

pub const TransportFn = *const fn (
    worker: *Worker,
    scheme: Scheme,
    host: []const u8,
    wire: []const u8,
    is_head: bool,
    addresses: []const std.net.Address,
    deadline_ns: i128,
) TransportResult;

/// Test seam: when set, workers created afterwards inherit this transport
/// override (used by controller-level tests; production leaves it null).
pub var test_transport_override: ?TransportFn = null;

const BodyCapture = struct {
    storage: ?[]u8 = null,
    len: usize = 0,

    fn init(enabled: bool) BodyCapture {
        if (!enabled) return .{};
        const buf = std.heap.page_allocator.alloc(u8, extract_mod.max_subject_bytes + 1) catch return .{};
        return .{ .storage = buf, .len = 0 };
    }

    fn append(self: *BodyCapture, chunk: []const u8) void {
        const buf = self.storage orelse return;
        if (self.len >= buf.len) return;
        const n = @min(buf.len - self.len, chunk.len);
        @memcpy(buf[self.len .. self.len + n], chunk[0..n]);
        self.len += n;
    }

    const Taken = struct {
        bytes: []const u8 = &.{},
        storage: ?[]u8 = null,
    };

    fn take(self: *BodyCapture) Taken {
        const buf = self.storage orelse return .{};
        self.storage = null;
        return .{ .bytes = buf[0..self.len], .storage = buf };
    }

    fn deinit(self: *BodyCapture) void {
        if (self.storage) |buf| {
            std.heap.page_allocator.free(buf);
            self.storage = null;
        }
    }
};

pub const Worker = struct {
    allocator: std.mem.Allocator,
    worker_index: u8,
    thread: ?std.Thread = null,
    wake_pipe: WakePipe,
    scratch: PayloadScratch = .{},
    arena: std.heap.ArenaAllocator,
    ring: ResultRing = .{},
    transport_override: ?TransportFn = null,
    resolved_address: ?std.net.Address = null,

    pub fn init(allocator: std.mem.Allocator, worker_index: u8) !Worker {
        const wp = try WakePipe.init();
        errdefer {
            var wp_mut = wp;
            wp_mut.deinit();
        }

        return Worker{
            .allocator = allocator,
            .worker_index = worker_index,
            .thread = null,
            .wake_pipe = wp,
            .scratch = .{},
            .arena = std.heap.ArenaAllocator.init(allocator),
            .ring = .{},
            .transport_override = test_transport_override,
            .resolved_address = null,
        };
    }

    pub fn deinit(self: *Worker) void {
        self.wake_pipe.deinit();
        self.arena.deinit();
    }

    pub fn run(self: *Worker, runtime: *AttackRuntime) void {
        const plan = &runtime.plan;

        while (!runtime.control.cancel.load(.acquire)) {
            const job = runtime.jobs.pop(&runtime.control.cancel) orelse break;

            // Wait for run permission if paused
            while (runtime.control.phase_atomic.load(.acquire) == @intFromEnum(Phase.paused) and !runtime.control.cancel.load(.acquire)) {
                runtime.control.mutex.lock();
                if (runtime.control.phase == .paused and !runtime.control.cancel.load(.acquire)) {
                    runtime.control.changed.wait(&runtime.control.mutex);
                }
                runtime.control.mutex.unlock();
            }

            if (runtime.control.cancel.load(.acquire)) break;

            switch (job) {
                .baseline => {
                    // Baseline bypasses rate limiter and does not increment started
                    const start_ns = std.time.nanoTimestamp();
                    const deadline = start_ns + @as(i128, @intCast(plan.timeout_ns));
                    const baseline_wire = if (plan.cookie_header) |hdr|
                        cookies_apply.applyCookieHeader(self.arena.allocator(), plan.template.base_request, hdr) catch plan.template.base_request
                    else
                        plan.template.base_request;

                    const tr = self.executeTransport(
                        plan.target.scheme,
                        plan.target.host,
                        plan.target.port,
                        baseline_wire,
                        plan.target.is_head,
                        plan.addresses,
                        deadline,
                        &runtime.control.cancel,
                        false,
                    );
                    _ = self.arena.reset(.retain_capacity);

                    if (tr.error_code) |ec| {
                        self.ring.push(.{ .baseline = .{ .failed = ec } }, &runtime.writer_wakeup);
                    } else if (tr.status) |st| {
                        const dur = @as(u64, @intCast(@max(0, std.time.nanoTimestamp() - start_ns)));
                        self.ring.push(.{
                            .baseline = .{
                                .http = .{
                                    .status = st,
                                    .body_length = tr.body_length,
                                    .body_digest = tr.body_digest,
                                    .duration_ns = dur,
                                },
                            },
                        }, &runtime.writer_wakeup);
                    } else {
                        self.ring.push(.{ .baseline = .{ .failed = .internal } }, &runtime.writer_wakeup);
                    }
                },

                .fuzz => |ordinal| {
                    const start_ns = runtime.limiter.acquire(&runtime.control) catch |err| {
                        if (err == error.Cancelled) break;
                        continue;
                    };

                    _ = runtime.counters.started.fetchAdd(1, .release);

                    const task = plan.taskFor(ordinal);
                    const arena_alloc = self.arena.allocator();

                    if (plan.multiList()) {
                        // Spec 401: pitchfork/cluster_bomb read one payload
                        // per position. Each payload is copied into the
                        // worker arena before the next read because the
                        // scratch holds only one payload at a time; the
                        // bound is MAX_POSITIONS x max_payload_bytes =
                        // 32 x 64 KiB = 2 MiB, exactly the arena cap.
                        const reps = arena_alloc.alloc(substitute_mod.Replacement, plan.position_count) catch {
                            _ = self.arena.reset(.retain_capacity);
                            continue;
                        };
                        var preview_bytes: []const u8 = &.{};
                        var read_failed = false;
                        for (0..plan.position_count) |p| {
                            const lease = plan.payloads[p].readAt(task.multi_payloads[p], &self.scratch) catch {
                                read_failed = true;
                                break;
                            };
                            const copy = arena_alloc.dupe(u8, lease.bytes) catch {
                                read_failed = true;
                                break;
                            };
                            reps[p] = .{ .position_index = @intCast(p), .bytes = copy };
                            if (p == 0) preview_bytes = copy;
                        }

                        if (read_failed) {
                            const env = self.makeEnvelope(
                                plan.attack_id,
                                ordinal,
                                null,
                                task.payload_index,
                                preview_bytes,
                                0,
                                start_ns,
                                .{ .error_code = .payload_read },
                            );
                            self.ring.push(.{ .fuzz = env }, &runtime.writer_wakeup);
                            _ = self.arena.reset(.retain_capacity);
                            continue;
                        }

                        const prep_res = self.substituteReps(arena_alloc, plan, reps);
                        const prepared_bytes = prep_res catch |err| {
                            const code: WorkerErrorCode = switch (err) {
                                error.PayloadContainsNul => .payload_read,
                                error.SizeOverflow, error.GeneratedRequestTooLarge => .substitution,
                                error.OutOfMemory => .out_of_memory,
                                else => .request_invalid,
                            };
                            const env = self.makeEnvelope(
                                plan.attack_id,
                                ordinal,
                                null,
                                task.payload_index,
                                preview_bytes,
                                preview_bytes.len,
                                start_ns,
                                .{ .error_code = code },
                            );
                            self.ring.push(.{ .fuzz = env }, &runtime.writer_wakeup);
                            _ = self.arena.reset(.retain_capacity);
                            continue;
                        };

                        self.finishFuzzJob(runtime, plan, ordinal, task, preview_bytes, prepared_bytes, start_ns);
                        continue;
                    }

                    // Single-list path (sniper / battering_ram).
                    const lease = plan.payloads[0].readAt(task.payload_index, &self.scratch) catch {
                        const env = self.makeEnvelope(
                            plan.attack_id,
                            ordinal,
                            task.position_index,
                            task.payload_index,
                            &self.scratch.buffer,
                            0,
                            start_ns,
                            .{ .error_code = .payload_read },
                        );
                        self.ring.push(.{ .fuzz = env }, &runtime.writer_wakeup);
                        continue;
                    };

                    // Substitute into arena
                    const prep_res = self.substituteAndPrepare(
                        arena_alloc,
                        plan,
                        task.position_index,
                        lease.bytes,
                    );

                    const prepared_bytes = prep_res catch |err| {
                        const code: WorkerErrorCode = switch (err) {
                            error.PayloadContainsNul => .payload_read,
                            error.SizeOverflow, error.GeneratedRequestTooLarge => .substitution,
                            error.OutOfMemory => .out_of_memory,
                            else => .request_invalid,
                        };
                        const env = self.makeEnvelope(
                            plan.attack_id,
                            ordinal,
                            task.position_index,
                            task.payload_index,
                            lease.bytes,
                            lease.bytes.len,
                            start_ns,
                            .{ .error_code = code },
                        );
                        self.ring.push(.{ .fuzz = env }, &runtime.writer_wakeup);
                        _ = self.arena.reset(.retain_capacity);
                        continue;
                    };

                    self.finishFuzzJob(runtime, plan, ordinal, task, lease.bytes, prepared_bytes, start_ns);
                },
            }
        }

        _ = runtime.counters.workers_exited.fetchAdd(1, .release);
        runtime.writer_wakeup.notify();
    }

    /// Shared tail of both fuzz paths: transport, envelope, ring publish,
    /// arena reset. Keeping it in one place guarantees multi-list and
    /// single-list jobs behave identically after substitution.
    fn finishFuzzJob(
        self: *Worker,
        runtime: *AttackRuntime,
        plan: *const plan_mod.AttackPlan,
        ordinal: u64,
        task: plan_mod.TaskIndices,
        payload_bytes: []const u8,
        prepared_bytes: []const u8,
        start_ns: u64,
    ) void {
        const deadline = @as(i128, @intCast(start_ns)) + @as(i128, @intCast(plan.timeout_ns));

        const job_wire = if (plan.cookie_header) |hdr|
            cookies_apply.applyCookieHeader(self.arena.allocator(), prepared_bytes, hdr) catch prepared_bytes
        else
            prepared_bytes;
        const tr = self.executeTransport(
            plan.target.scheme,
            plan.target.host,
            plan.target.port,
            job_wire,
            plan.target.is_head,
            plan.addresses,
            deadline,
            &runtime.control.cancel,
            plan.extract_pattern != null,
        );
        defer if (tr.captured_body_storage) |storage| std.heap.page_allocator.free(storage);

        var env = self.makeEnvelope(
            plan.attack_id,
            ordinal,
            task.position_index,
            task.payload_index,
            payload_bytes,
            payload_bytes.len,
            start_ns,
            tr,
        );
        if (tr.error_code == null) {
            if (plan.extract_pattern) |*pattern| {
                if (pattern.matchFirst(tr.captured_body)) |value| {
                    const copy_len = @min(value.len, extract_mod.max_extract_bytes);
                    if (copy_len > 0) @memcpy(env.extract[0..copy_len], value[0..copy_len]);
                    env.extract_length = @intCast(copy_len);
                    env.extract_present = true;
                }
            }
        }

        self.ring.push(.{ .fuzz = env }, &runtime.writer_wakeup);
        _ = self.arena.reset(.retain_capacity);
    }

    fn substituteReps(
        self: *Worker,
        allocator: std.mem.Allocator,
        plan: *const plan_mod.AttackPlan,
        reps: []const substitute_mod.Replacement,
    ) ![]const u8 {
        _ = self;
        const source_target: substitute_mod.SourceTarget = .{
            .scheme = plan.target.scheme,
            .host = plan.target.host,
            .port = plan.target.port,
        };
        const prep = try substitute_mod.substituteAndPrepare(allocator, &plan.template, reps, source_target, 1024 * 1024);
        return prep.wire;
    }

    fn substituteAndPrepare(
        self: *Worker,
        allocator: std.mem.Allocator,
        plan: *const plan_mod.AttackPlan,
        pos_idx: ?u8,
        payload_bytes: []const u8,
    ) ![]const u8 {
        _ = self;
        const source_target: substitute_mod.SourceTarget = .{
            .scheme = plan.target.scheme,
            .host = plan.target.host,
            .port = plan.target.port,
        };

        if (pos_idx) |idx| {
            // Sniper: 1 replacement
            const reps = [_]substitute_mod.Replacement{.{ .position_index = idx, .bytes = payload_bytes }};
            const prep = try substitute_mod.substituteAndPrepare(allocator, &plan.template, &reps, source_target, 1024 * 1024);
            return prep.wire;
        } else {
            // Battering Ram: replace every position with the same payload
            const reps = try allocator.alloc(substitute_mod.Replacement, plan.position_count);
            for (0..plan.position_count) |p| {
                reps[p] = .{ .position_index = @intCast(p), .bytes = payload_bytes };
            }
            const prep = try substitute_mod.substituteAndPrepare(allocator, &plan.template, reps, source_target, 1024 * 1024);
            return prep.wire;
        }
    }

    fn makeEnvelope(
        self: *Worker,
        attack_id: plan_mod.AttackId,
        ordinal: u64,
        pos_idx: ?u8,
        payload_idx: u64,
        payload_bytes: []const u8,
        payload_len: usize,
        start_ns: u64,
        tr: TransportResult,
    ) ResultEnvelope {
        _ = self;
        var preview: [128]u8 = [_]u8{0} ** 128;
        const copy_len = @min(payload_bytes.len, 128);
        if (copy_len > 0) {
            @memcpy(preview[0..copy_len], payload_bytes[0..copy_len]);
        }

        var digest: [32]u8 = [_]u8{0} ** 32;
        std.crypto.hash.Blake3.hash(payload_bytes, &digest, .{});

        const now_ns = @as(u64, @intCast(@max(0, std.time.nanoTimestamp())));
        const duration = if (now_ns >= start_ns) now_ns - start_ns else 0;

        const outcome: ResultOutcome = if (tr.error_code) |ec| switch (ec) {
            .payload_read => .{ .payload_error = ec },
            .substitution, .request_invalid => .{ .request_error = ec },
            else => .{ .transport_error = ec },
        } else .http;

        return ResultEnvelope{
            .attack_id = attack_id,
            .ordinal = ordinal,
            .position_index = pos_idx,
            .payload_index = payload_idx,
            .payload_length = @intCast(@min(payload_len, std.math.maxInt(u32))),
            .payload_preview = preview,
            .payload_preview_length = @intCast(copy_len),
            .payload_digest = digest,
            .status = tr.status,
            .response_body_length = if (tr.error_code == null) tr.body_length else null,
            .response_digest = if (tr.error_code == null) tr.body_digest else null,
            .duration_ns = duration,
            .response_truncated = tr.truncated,
            .outcome = outcome,
        };
    }

    pub fn executeTransport(
        self: *Worker,
        scheme: Scheme,
        host: []const u8,
        port: u16,
        wire: []const u8,
        is_head: bool,
        addresses: []const std.net.Address,
        deadline_ns: i128,
        cancel: *const std.atomic.Value(bool),
        capture_body: bool,
    ) TransportResult {
        if (self.transport_override) |override_fn| {
            return override_fn(self, scheme, host, wire, is_head, addresses, deadline_ns);
        }

        if (addresses.len > 0) {
            return executeRealTransport(scheme, host, wire, is_head, addresses, deadline_ns, &self.wake_pipe, cancel, capture_body);
        }

        if (cancel.load(.acquire)) return .{ .error_code = .cancelled };
        if (self.resolved_address == null) {
            self.resolved_address = upstream.resolveHost(self.allocator, host, port) catch return .{ .error_code = .connect };
        }
        const resolved = [_]std.net.Address{self.resolved_address.?};
        return executeRealTransport(scheme, host, wire, is_head, &resolved, deadline_ns, &self.wake_pipe, cancel, capture_body);
    }
};

pub fn executeRealTransport(
    scheme: Scheme,
    host: []const u8,
    wire: []const u8,
    is_head: bool,
    addresses: []const std.net.Address,
    deadline_ns: i128,
    wake_pipe: *const WakePipe,
    cancel: *const std.atomic.Value(bool),
    capture_body: bool,
) TransportResult {
    if (addresses.len == 0) return .{ .error_code = .connect };

    var event_loop = EventLoop.init(std.heap.page_allocator) catch return .{ .error_code = .internal };
    defer event_loop.deinit();

    // Register wake pipe
    event_loop.add(wake_pipe.read_fd, 0, .{ .read = true, .write = false }) catch return .{ .error_code = .internal };

    for (addresses) |addr| {
        if (cancel.load(.acquire)) return .{ .error_code = .cancelled };

        const sock_fd = std.posix.socket(
            addr.any.family,
            std.posix.SOCK.STREAM | std.posix.SOCK.NONBLOCK,
            0,
        ) catch continue;
        errdefer std.posix.close(sock_fd);

        // Register socket with write interest for connect completion
        event_loop.add(sock_fd, 1, .{ .read = false, .write = true }) catch {
            std.posix.close(sock_fd);
            continue;
        };

        const conn_res = std.posix.connect(sock_fd, &addr.any, addr.getOsSockLen());
        var connected = false;

        if (conn_res) |_| {
            connected = true;
        } else |err| switch (err) {
            error.WouldBlock => {
                // Wait for connect completion in event loop
                var events: [8]net.ReadyEvent = undefined;
                while (true) {
                    if (cancel.load(.acquire)) {
                        std.posix.close(sock_fd);
                        return .{ .error_code = .cancelled };
                    }
                    const now = std.time.nanoTimestamp();
                    if (now >= deadline_ns) {
                        std.posix.close(sock_fd);
                        return .{ .error_code = .timeout };
                    }
                    const wait_ns: u64 = @intCast(@min(250 * std.time.ns_per_ms, @max(1, deadline_ns - now)));
                    const num_ev = event_loop.wait(&events, wait_ns) catch return .{ .error_code = .internal };
                    var connect_ready = false;

                    for (events[0..num_ev]) |ev| {
                        if (ev.token == 0) {
                            wake_pipe.drain();
                        } else if (ev.token == 1) {
                            connect_ready = true;
                        }
                    }

                    if (connect_ready) {
                        std.posix.getsockoptError(sock_fd) catch {
                            break; // connect failed, try next addr
                        };
                        connected = true;
                        break;
                    }
                }
            },
            else => {},
        }

        if (!connected) {
            std.posix.close(sock_fd);
            continue;
        }

        // Handle TLS if HTTPS
        var tls_ctx: ?*anyopaque = null;
        defer if (tls_ctx) |ctx| TlsEngine.freeContext(ctx);

        if (scheme == .https) {
            tls_ctx = TlsEngine.createClientContextWithVerify(host, false) catch {
                std.posix.close(sock_fd);
                return .{ .error_code = .tls };
            };

            // Nonblocking TLS handshake
            while (true) {
                if (cancel.load(.acquire)) {
                    std.posix.close(sock_fd);
                    return .{ .error_code = .cancelled };
                }
                const now = std.time.nanoTimestamp();
                if (now >= deadline_ns) {
                    std.posix.close(sock_fd);
                    return .{ .error_code = .timeout };
                }

                const hs = TlsEngine.doHandshake(tls_ctx.?, sock_fd) catch {
                    std.posix.close(sock_fd);
                    return .{ .error_code = .tls };
                };
                if (hs) break;

                var events: [8]net.ReadyEvent = undefined;
                const wait_ns: u64 = @intCast(@min(250 * std.time.ns_per_ms, @max(1, deadline_ns - now)));
                const num_ev = event_loop.wait(&events, wait_ns) catch return .{ .error_code = .internal };
                for (events[0..num_ev]) |ev| {
                    if (ev.token == 0) wake_pipe.drain();
                }
            }
        }

        // Write request bytes
        var written_total: usize = 0;
        while (written_total < wire.len) {
            if (cancel.load(.acquire)) {
                std.posix.close(sock_fd);
                return .{ .error_code = .cancelled };
            }
            const now = std.time.nanoTimestamp();
            if (now >= deadline_ns) {
                std.posix.close(sock_fd);
                return .{ .error_code = .timeout };
            }

            const pending = wire[written_total..];
            var n: usize = 0;
            if (tls_ctx) |ctx| {
                const s = TlsStream{ .ctx = ctx, .fd = sock_fd };
                n = s.write(pending) catch |err| switch (err) {
                    error.ReadWouldBlock, error.WriteWouldBlock => 0,
                    else => {
                        std.posix.close(sock_fd);
                        return .{ .error_code = .write };
                    },
                };
            } else {
                n = std.posix.write(sock_fd, pending) catch |err| switch (err) {
                    error.WouldBlock => 0,
                    else => {
                        std.posix.close(sock_fd);
                        return .{ .error_code = .write };
                    },
                };
            }

            if (n == 0) {
                var events: [8]net.ReadyEvent = undefined;
                const wait_ns: u64 = @intCast(@min(250 * std.time.ns_per_ms, @max(1, deadline_ns - now)));
                const num_ev = event_loop.wait(&events, wait_ns) catch return .{ .error_code = .internal };
                for (events[0..num_ev]) |ev| {
                    if (ev.token == 0) wake_pipe.drain();
                }
            } else {
                written_total += n;
            }
        }

        // Read response framing and calculate body length / digest
        var parser = IncrementalResponseParser.init(std.heap.page_allocator, is_head);
        defer parser.deinit();

        // Spec 402: bounded prefix of the raw response for worker-side
        // extraction (only allocated when a pattern is active).
        var body_capture = BodyCapture.init(capture_body);
        defer body_capture.deinit();

        var body_hasher = std.crypto.hash.Blake3.init(.{});
        var total_wire_read: usize = 0;
        var total_body_read: u64 = 0;
        var buf: [16384]u8 = undefined;

        // Switch socket to read interest
        event_loop.modify(sock_fd, 1, .{ .read = true, .write = false }) catch return .{ .error_code = .internal };

        while (true) {
            if (cancel.load(.acquire)) {
                std.posix.close(sock_fd);
                return .{ .error_code = .cancelled };
            }
            const now = std.time.nanoTimestamp();
            if (now >= deadline_ns) {
                std.posix.close(sock_fd);
                return .{ .error_code = .timeout };
            }

            var n: usize = 0;
            if (tls_ctx) |ctx| {
                const s = TlsStream{ .ctx = ctx, .fd = sock_fd };
                n = s.read(&buf) catch |err| switch (err) {
                    error.ReadWouldBlock, error.WriteWouldBlock => 0,
                    error.ConnectionClosed => {
                        const status = parser.signalEof() catch {
                            std.posix.close(sock_fd);
                            return .{ .error_code = .response_parse };
                        };
                        std.posix.close(sock_fd);
                        if (status == .complete) {
                            var digest: [32]u8 = undefined;
                            body_hasher.final(&digest);
                            const cap = body_capture.take();
                            return .{
                                .status = parser.status_code,
                                .body_length = total_body_read,
                                .body_digest = digest,
                                .captured_body = cap.bytes,
                                .captured_body_storage = cap.storage,
                            };
                        }
                        return .{ .error_code = .response_parse };
                    },
                    else => {
                        std.posix.close(sock_fd);
                        return .{ .error_code = .response_parse };
                    },
                };
            } else {
                n = std.posix.read(sock_fd, &buf) catch |err| switch (err) {
                    error.WouldBlock => 0,
                    else => {
                        std.posix.close(sock_fd);
                        return .{ .error_code = .response_parse };
                    },
                };
            }

            if (n == 0) {
                // Wait on event loop
                var events: [8]net.ReadyEvent = undefined;
                const wait_ns: u64 = @intCast(@min(250 * std.time.ns_per_ms, @max(1, deadline_ns - now)));
                const num_ev = event_loop.wait(&events, wait_ns) catch return .{ .error_code = .internal };
                for (events[0..num_ev]) |ev| {
                    if (ev.token == 0) wake_pipe.drain();
                }
            } else {
                total_wire_read += n;
                if (total_wire_read > plan_mod.max_response_wire_bytes) {
                    std.posix.close(sock_fd);
                    return .{ .error_code = .response_limit };
                }

                const chunk = buf[0..n];
                const status = parser.feed(chunk) catch {
                    std.posix.close(sock_fd);
                    return .{ .error_code = .response_parse };
                };
                body_capture.append(chunk);

                // Track body bytes incrementally
                if (parser.state == .body_fixed or parser.state == .body_chunked or parser.state == .body_close_delimited or parser.state == .complete) {
                    body_hasher.update(chunk);
                    total_body_read += chunk.len;
                }

                if (status == .complete) {
                    std.posix.close(sock_fd);
                    var digest: [32]u8 = undefined;
                    body_hasher.final(&digest);
                    const cap = body_capture.take();
                    return .{
                        .status = parser.status_code,
                        .body_length = total_body_read,
                        .body_digest = digest,
                        .captured_body = cap.bytes,
                        .captured_body_storage = cap.storage,
                    };
                }
            }
        }
    }

    return .{ .error_code = .connect };
}
