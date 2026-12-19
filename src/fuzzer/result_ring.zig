const std = @import("std");
const plan_mod = @import("plan.zig");
const extract_mod = @import("extract.zig");
pub const AttackId = plan_mod.AttackId;
pub const WorkerErrorCode = plan_mod.WorkerErrorCode;
pub const result_ring_capacity: usize = 1024;

pub const WakePipe = struct {
    read_fd: std.posix.fd_t = -1,
    write_fd: std.posix.fd_t = -1,

    pub fn init() !WakePipe {
        const fds = try std.posix.pipe2(.{ .NONBLOCK = true, .CLOEXEC = true });
        return .{
            .read_fd = fds[0],
            .write_fd = fds[1],
        };
    }

    pub fn notify(self: *const WakePipe) void {
        if (self.write_fd < 0) return;
        const b = [1]u8{1};
        _ = std.posix.write(self.write_fd, &b) catch {};
    }

    pub fn drain(self: *const WakePipe) void {
        if (self.read_fd < 0) return;
        var buf: [64]u8 = undefined;
        while (true) {
            const n = std.posix.read(self.read_fd, &buf) catch |err| switch (err) {
                error.WouldBlock => break,
                else => break,
            };
            if (n == 0) break;
        }
    }

    pub fn deinit(self: *WakePipe) void {
        if (self.read_fd >= 0) {
            std.posix.close(self.read_fd);
            self.read_fd = -1;
        }
        if (self.write_fd >= 0) {
            std.posix.close(self.write_fd);
            self.write_fd = -1;
        }
    }
};

pub const BaselineHttp = struct {
    status: u16,
    body_length: u64,
    body_digest: [32]u8,
    duration_ns: u64,
};

pub const BaselineEnvelope = union(enum) {
    http: BaselineHttp,
    failed: WorkerErrorCode,
};

pub const WorkerFatal = struct {
    worker_index: u8,
    code: WorkerErrorCode,
};

pub const ResultOutcome = union(enum) {
    http,
    payload_error: WorkerErrorCode,
    request_error: WorkerErrorCode,
    transport_error: WorkerErrorCode,
};

pub const ResultEnvelope = struct {
    attack_id: AttackId,
    ordinal: u64,
    position_index: ?u8,
    payload_index: u64,
    payload_length: u32,
    payload_preview: [128]u8,
    payload_preview_length: u8,
    payload_digest: [32]u8,
    status: ?u16,
    response_body_length: ?u64,
    response_digest: ?[32]u8,
    duration_ns: u64,
    response_truncated: bool,
    outcome: ResultOutcome,
    /// Spec 402: captured extract from the worker's regex pass.
    extract: [extract_mod.max_extract_bytes]u8 = [_]u8{0} ** extract_mod.max_extract_bytes,
    extract_length: u8 = 0,
    extract_present: bool = false,
};

pub const WorkerMessage = union(enum) {
    baseline: BaselineEnvelope,
    fuzz: ResultEnvelope,
    fatal: WorkerFatal,
};

pub const ResultRing = struct {
    slots: [result_ring_capacity]WorkerMessage = undefined,
    write_index: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    read_index: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),

    pub fn push(self: *ResultRing, msg: WorkerMessage, wake_pipe: ?*const WakePipe) void {
        const write = self.write_index.load(.monotonic);
        var read = self.read_index.load(.acquire);

        while (write - read >= result_ring_capacity) {
            for (0..64) |_| {
                std.atomic.spinLoopHint();
            }
            std.time.sleep(100 * 1000); // 100 µs backpressure sleep
            read = self.read_index.load(.acquire);
        }

        self.slots[write & (result_ring_capacity - 1)] = msg;
        self.write_index.store(write + 1, .release);

        if (wake_pipe) |wp| {
            wp.notify();
        }
    }

    pub fn pop(self: *ResultRing) ?WorkerMessage {
        const write = self.write_index.load(.acquire);
        const read = self.read_index.load(.monotonic);

        if (read == write) return null;

        const msg = self.slots[read & (result_ring_capacity - 1)];
        self.read_index.store(read + 1, .release);
        return msg;
    }

    pub fn isEmpty(self: *const ResultRing) bool {
        const write = self.write_index.load(.acquire);
        const read = self.read_index.load(.acquire);
        return read == write;
    }
};
