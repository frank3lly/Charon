const std = @import("std");
const result_mod = @import("result.zig");
const result_spool_mod = @import("result_spool.zig");
const result_sort_mod = @import("result_sort.zig");
const rate_limiter_mod = @import("rate_limiter.zig");
const attack_runtime_mod = @import("attack_runtime.zig");

pub const AttackId = result_mod.AttackId;
pub const ResultError = result_mod.ResultError;
pub const ResultEnvelope = result_mod.ResultEnvelope;
pub const PageRequest = result_mod.PageRequest;
pub const OwnedPage = result_mod.OwnedPage;
pub const DisplayResult = result_mod.DisplayResult;
pub const SortKey = result_sort_mod.SortKey;
pub const SortDirection = result_sort_mod.SortDirection;
pub const SortRequest = result_sort_mod.SortRequest;
pub const SortProgress = result_sort_mod.SortProgress;
pub const SortGeneration = result_sort_mod.SortGeneration;
pub const IndexHandle = result_sort_mod.IndexHandle;
pub const ResultSpool = result_spool_mod.ResultSpool;
pub const AttackRuntime = attack_runtime_mod.AttackRuntime;
pub const Phase = rate_limiter_mod.Phase;

pub const ResultDiagnostic = struct {
    attack_id: AttackId,
    err: ResultError,
    message: [128]u8 = [_]u8{0} ** 128,
    message_len: u8 = 0,
};

pub const ResultRequest = union(enum) {
    page: PageRequest,
    sort: SortRequest,
    cancel_sort,
    shutdown,
};

pub const ResultReply = union(enum) {
    page: OwnedPage,
    sort_progress: SortProgress,
    sort_ready: SortGeneration,
    err: ResultDiagnostic,

    pub fn deinit(self: *ResultReply, allocator: std.mem.Allocator) void {
        switch (self.*) {
            .page => |*p| p.deinit(allocator),
            else => {},
        }
    }
};

pub const RequestChannel = struct {
    pub const CAPACITY: usize = 16;
    slots: [CAPACITY]ResultRequest = undefined,
    write_index: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    read_index: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),

    pub fn push(self: *RequestChannel, req: ResultRequest) error{ChannelFull}!void {
        const write = self.write_index.load(.monotonic);
        const read = self.read_index.load(.acquire);

        if (write - read < CAPACITY) {
            self.slots[write & (CAPACITY - 1)] = req;
            self.write_index.store(write + 1, .release);
            return;
        }

        // Full: replace an older pending page request for the same AttackId
        switch (req) {
            .page => |new_pr| {
                var i = read;
                while (i < write) : (i += 1) {
                    const idx = i & (CAPACITY - 1);
                    switch (self.slots[idx]) {
                        .page => |old_pr| {
                            if (old_pr.attack_id == new_pr.attack_id) {
                                self.slots[idx] = req;
                                return;
                            }
                        },
                        else => {},
                    }
                }
                return error.ChannelFull;
            },
            else => return error.ChannelFull,
        }
    }

    pub fn pop(self: *RequestChannel) ?ResultRequest {
        const write = self.write_index.load(.acquire);
        const read = self.read_index.load(.monotonic);

        if (read == write) return null;

        const req = self.slots[read & (CAPACITY - 1)];
        self.read_index.store(read + 1, .release);
        return req;
    }
};

pub const ReplyChannel = struct {
    pub const CAPACITY: usize = 16;
    slots: [CAPACITY]ResultReply = undefined,
    write_index: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    read_index: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),

    pub fn push(self: *ReplyChannel, reply: ResultReply) error{ChannelFull}!void {
        const write = self.write_index.load(.monotonic);
        const read = self.read_index.load(.acquire);

        if (write - read < CAPACITY) {
            self.slots[write & (CAPACITY - 1)] = reply;
            self.write_index.store(write + 1, .release);
            return;
        }
        return error.ChannelFull;
    }

    pub fn pop(self: *ReplyChannel) ?ResultReply {
        const write = self.write_index.load(.acquire);
        const read = self.read_index.load(.monotonic);

        if (read == write) return null;

        const reply = self.slots[read & (CAPACITY - 1)];
        self.read_index.store(read + 1, .release);
        return reply;
    }
};

pub const ResultService = struct {
    allocator: std.mem.Allocator,
    attack_id: AttackId,
    spool: *ResultSpool,
    request_channel: RequestChannel = .{},
    reply_channel: ReplyChannel = .{},
    active_index: IndexHandle,
    active_view_gen: u64 = 0,
    active_sort_key: SortKey = .number,
    active_sort_direction: SortDirection = .ascending,
    cancel_sort_signal: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    pub fn init(
        allocator: std.mem.Allocator,
        attack_id: AttackId,
        spool: *ResultSpool,
    ) !*ResultService {
        const svc = try allocator.create(ResultService);
        svc.* = .{
            .allocator = allocator,
            .attack_id = attack_id,
            .spool = spool,
            .request_channel = .{},
            .reply_channel = .{},
            .active_index = IndexHandle.none(allocator),
            .active_view_gen = 0,
            .active_sort_key = .number,
            .active_sort_direction = .ascending,
            .cancel_sort_signal = std.atomic.Value(bool).init(false),
        };
        return svc;
    }

    pub fn deinit(self: *ResultService) void {
        self.active_index.deinit();
        // Drain any unconsumed replies in channel to prevent memory leaks
        while (self.reply_channel.pop()) |reply| {
            var reply_mut = reply;
            reply_mut.deinit(self.allocator);
        }
        self.allocator.destroy(self);
    }

    pub fn publishError(self: *ResultService, attack_id: AttackId, err: ResultError) void {
        const diag = ResultDiagnostic{
            .attack_id = attack_id,
            .err = err,
        };
        _ = self.reply_channel.push(.{ .err = diag }) catch {};
    }

    pub fn handlePageRequest(self: *ResultService, pr: PageRequest) void {
        if (pr.attack_id != self.attack_id) return;

        const committed = self.spool.records_committed;
        if (pr.first_row >= committed or pr.row_count == 0) {
            const reply = ResultReply{
                .page = .{
                    .attack_id = pr.attack_id,
                    .view_generation = pr.view_generation,
                    .first_row = pr.first_row,
                    .rows = &.{},
                },
            };
            _ = self.reply_channel.push(reply) catch {};
            return;
        }

        const count: usize = @intCast(@min(@as(u64, pr.row_count), committed - pr.first_row));
        const rows = self.allocator.alloc(DisplayResult, count) catch return;

        for (0..count) |i| {
            const view_row = pr.first_row + i;
            const rec_idx = self.active_index.getRecordIndex(view_row) catch {
                self.allocator.free(rows);
                return;
            };
            const rec = self.spool.readRecord(rec_idx) catch {
                self.allocator.free(rows);
                return;
            };
            rows[i] = result_mod.toDisplayResult(rec);
        }

        const reply = ResultReply{
            .page = .{
                .attack_id = pr.attack_id,
                .view_generation = pr.view_generation,
                .first_row = pr.first_row,
                .rows = rows,
            },
        };
        _ = self.reply_channel.push(reply) catch {
            self.allocator.free(rows);
        };
    }

    pub fn handleSortRequest(self: *ResultService, sr: SortRequest) void {
        if (sr.attack_id != self.attack_id) return;

        self.cancel_sort_signal.store(false, .release);
        self.active_sort_key = sr.sort_key;
        self.active_sort_direction = sr.sort_direction;

        const N = self.spool.records_committed;
        if (N == 0 or (sr.sort_key == .number and sr.sort_direction == .ascending)) {
            self.active_index.deinit();
            self.active_index = IndexHandle.none(self.allocator);
            self.active_view_gen = sr.view_generation;
            _ = self.reply_channel.push(.{
                .sort_ready = .{
                    .attack_id = sr.attack_id,
                    .view_generation = sr.view_generation,
                    .sorted_count = N,
                },
            }) catch {};
            return;
        }

        const new_index = result_sort_mod.sortRecords(
            self.allocator,
            self.spool,
            null,
            self.attack_id,
            sr.view_generation,
            N,
            sr.sort_key,
            sr.sort_direction,
            &self.cancel_sort_signal,
        ) catch |err| {
            self.publishError(sr.attack_id, err);
            return;
        };

        self.active_index.deinit();
        self.active_index = new_index;
        self.active_view_gen = sr.view_generation;

        _ = self.reply_channel.push(.{
            .sort_ready = .{
                .attack_id = sr.attack_id,
                .view_generation = sr.view_generation,
                .sorted_count = N,
            },
        }) catch {};
    }

    pub fn rebuildSort(self: *ResultService) void {
        const N = self.spool.records_committed;
        if (N == 0) return;
        if (self.active_sort_key == .number and self.active_sort_direction == .ascending) return;

        self.active_view_gen += 1;
        const new_index = result_sort_mod.sortRecords(
            self.allocator,
            self.spool,
            null,
            self.attack_id,
            self.active_view_gen,
            N,
            self.active_sort_key,
            self.active_sort_direction,
            &self.cancel_sort_signal,
        ) catch return;

        self.active_index.deinit();
        self.active_index = new_index;

        _ = self.reply_channel.push(.{
            .sort_ready = .{
                .attack_id = self.attack_id,
                .view_generation = self.active_view_gen,
                .sorted_count = N,
            },
        }) catch {};
    }

    pub fn run(self: *ResultService, runtime: *AttackRuntime) void {
        var pfd = [1]std.posix.pollfd{
            .{
                .fd = runtime.writer_wakeup.read_fd,
                .events = std.posix.POLL.IN,
                .revents = 0,
            },
        };

        var auto_rebuilt_terminal = false;

        while (true) {
            var budget_reached = false;

            // 1. Drain up to 4096 worker envelopes
            var drained: usize = 0;
            for (runtime.workers) |*worker| {
                while (drained < 4096) {
                    const msg = worker.ring.pop() orelse break;
                    drained += 1;

                    switch (msg) {
                        .baseline => |env| {
                            runtime.baseline_mutex.lock();
                            runtime.baseline_done = true;
                            runtime.baseline_envelope = env;
                            switch (env) {
                                .http => |h| {
                                    runtime.baseline_success = true;
                                    runtime.baseline_http = h;
                                    self.spool.setBaseline(h) catch |err| {
                                        self.publishError(runtime.plan.attack_id, err);
                                        runtime.baseline_success = false;
                                    };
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
                            if (env.extract_present) {
                                _ = runtime.counters.extract_matches.fetchAdd(1, .release);
                            }

                            var stored = true;
                            self.spool.recordEnvelope(env) catch |err| {
                                self.publishError(env.attack_id, err);
                                runtime.failAttack();
                                stored = false;
                            };
                            if (!stored) continue;
                            _ = runtime.counters.committed.fetchAdd(1, .release);
                        },
                    }
                }
                if (drained >= 4096) {
                    budget_reached = true;
                    break;
                }
            }

            // 2. Process requests from UI: shutdown, cancel_sort, sort, page
            while (self.request_channel.pop()) |req| {
                switch (req) {
                    .shutdown => {
                        self.cancel_sort_signal.store(true, .release);
                        return;
                    },
                    .cancel_sort => {
                        self.cancel_sort_signal.store(true, .release);
                    },
                    .sort => |sr| {
                        self.handleSortRequest(sr);
                    },
                    .page => |pr| {
                        self.handlePageRequest(pr);
                    },
                }
            }

            // 3. Check terminal completion and auto-rebuild sort if needed
            const prod_done = runtime.counters.producer_done.load(.acquire);
            const workers_exited = (runtime.counters.workers_exited.load(.acquire) == runtime.workers.len);
            const rings_empty = runtime.allRingsEmpty();

            const fin = runtime.counters.finished.load(.acquire);
            const st = runtime.counters.started.load(.acquire);
            const comm = runtime.counters.committed.load(.acquire);

            const is_terminal_complete = (prod_done and workers_exited and rings_empty and fin == st and comm == fin);

            if (is_terminal_complete and !auto_rebuilt_terminal) {
                auto_rebuilt_terminal = true;
                self.spool.sync() catch {};
                if (self.active_sort_key != .number or self.active_sort_direction != .ascending) {
                    self.rebuildSort();
                }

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
            }

            // If stop requested
            if (runtime.writer_stop.load(.acquire)) {
                for (runtime.workers) |*worker| {
                    while (worker.ring.pop()) |msg| {
                        switch (msg) {
                            .fuzz => |env| {
                                _ = runtime.counters.finished.fetchAdd(1, .release);
                                if (env.extract_present) {
                                    _ = runtime.counters.extract_matches.fetchAdd(1, .release);
                                }
                                self.spool.recordEnvelope(env) catch |err| {
                                    self.publishError(env.attack_id, err);
                                    runtime.failAttack();
                                    continue;
                                };
                                _ = runtime.counters.committed.fetchAdd(1, .release);
                            },
                            else => {},
                        }
                    }
                }
                self.spool.sync() catch {};
                return;
            }

            // If failed or cancelled and workers exited and rings empty, exit
            const cur_p = runtime.control.phase_atomic.load(.acquire);
            if ((cur_p == @intFromEnum(Phase.failed) or cur_p == @intFromEnum(Phase.cancelled)) and workers_exited and rings_empty) {
                return;
            }

            // Poll wakeup
            const poll_timeout: i32 = if (budget_reached) 0 else 10;
            pfd[0].revents = 0;
            _ = std.posix.poll(&pfd, poll_timeout) catch {};
            if ((pfd[0].revents & std.posix.POLL.IN) != 0) {
                runtime.writer_wakeup.drain();
            }
        }
    }
};

test "RequestChannel push, pop, and replace older page request when full" {
    var channel = RequestChannel{};

    // Fill with 16 requests: 15 dummy page requests and 1 other
    for (0..15) |i| {
        try channel.push(.{
            .page = .{
                .attack_id = 1,
                .view_generation = 1,
                .first_row = i,
                .row_count = 10,
            },
        });
    }
    try channel.push(.shutdown);

    // Ring is full (16 items). Pushing a new page request for attack_id = 1 should replace an older pending page request!
    try channel.push(.{
        .page = .{
            .attack_id = 1,
            .view_generation = 2,
            .first_row = 999,
            .row_count = 50,
        },
    });

    // Pushing another shutdown should fail with ChannelFull
    try std.testing.expectError(error.ChannelFull, channel.push(.shutdown));
}

test "ResultService standalone page request handling" {
    const allocator = std.testing.allocator;
    const attack_id: AttackId = 555;
    var spool = try ResultSpool.init(allocator, null, attack_id, 3, null);
    defer spool.deinit();

    var svc = try ResultService.init(allocator, attack_id, spool);
    defer svc.deinit();

    // Populate 2 records in spool
    for (0..2) |i| {
        try spool.recordEnvelope(.{
            .attack_id = attack_id,
            .ordinal = i,
            .position_index = 0,
            .payload_index = i,
            .payload_length = 3,
            .payload_preview = [_]u8{0} ** 128,
            .payload_preview_length = 3,
            .payload_digest = [_]u8{0} ** 32,
            .status = 200,
            .response_body_length = 50,
            .response_digest = [_]u8{0} ** 32,
            .duration_ns = 1_000_000,
            .response_truncated = false,
            .outcome = .http,
        });
    }

    // Request page of 2 rows starting at 0
    svc.handlePageRequest(.{
        .attack_id = attack_id,
        .view_generation = 0,
        .first_row = 0,
        .row_count = 10,
    });

    const reply_opt = svc.reply_channel.pop();
    try std.testing.expect(reply_opt != null);
    var reply = reply_opt.?;
    defer reply.deinit(allocator);

    switch (reply) {
        .page => |p| {
            try std.testing.expectEqual(@as(usize, 2), p.rows.len);
            try std.testing.expectEqual(@as(u64, 0), p.rows[0].ordinal);
            try std.testing.expectEqual(@as(u64, 1), p.rows[1].ordinal);
        },
        else => unreachable,
    }
}
