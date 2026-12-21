const std = @import("std");
const model = @import("model.zig");
const template_mod = @import("template.zig");
const payload_mod = @import("payload/mod.zig");
const position_mod = @import("position.zig");
const extract_mod = @import("extract.zig");
const Scheme = @import("../http/owned_request.zig").Scheme;

pub const default_workers: u8 = 10;
pub const max_workers: u8 = 64;
pub const max_planned_requests: u64 = 10_000_000;
/// Spec 401 §3.3: cluster bomb runs between this and the hard cap require
/// an explicit confirmation with the exact total displayed.
pub const cluster_bomb_confirm_threshold: u64 = 10_000;
pub const max_job_queue: usize = 4096;
pub const result_ring_capacity: usize = 1024; // power of two
pub const max_response_wire_bytes: usize = 64 * 1024 * 1024;

pub const AttackId = model.AttackId;
pub const AttackType = model.AttackType;
pub const CompiledTemplate = template_mod.CompiledTemplate;
pub const PayloadSource = payload_mod.PayloadSource;
pub const PayloadError = payload_mod.PayloadError;
pub const MAX_POSITIONS = position_mod.MAX_POSITIONS;

pub const WorkerErrorCode = enum(u16) {
    cancelled = 1,
    payload_read = 2,
    substitution = 3,
    request_invalid = 4,
    connect = 5,
    tls = 6,
    write = 7,
    response_parse = 8,
    response_limit = 9,
    timeout = 10,
    out_of_memory = 11,
    internal = 12,
};

pub const AttackError = error{
    InvalidState,
    NoPositions,
    EmptyPayloadSource,
    SourceCountMismatch,
    TooManyRequests,
    CountOverflow,
    WorkerSpawnFailed,
    QueueClosed,
    RateOverflow,
    BaselineFailed,
    DuplicateCompletion,
    ResultBackpressureTimeout,
    Cancelled,
    InternalInvariant,
    AttackIdExhausted,
} || PayloadError || std.mem.Allocator.Error || std.Thread.SpawnError;

pub const PreparedTarget = struct {
    scheme: Scheme,
    host: []u8,
    port: u16,
    is_head: bool,

    pub fn deinit(self: *PreparedTarget, allocator: std.mem.Allocator) void {
        allocator.free(self.host);
        self.host = &.{};
    }
};

pub const TaskIndices = struct {
    /// Sniper: the single position this job targets. Null for every other
    /// type (they substitute all positions in one request).
    position_index: ?u8,
    /// Primary payload index: sniper/battering_ram payload; for the
    /// multi-list types it stays the ordinal for bookkeeping.
    payload_index: u64,
    /// Pitchfork/cluster_bomb: per-position payload indices, valid for
    /// [0, counts.len). Sniper/battering_ram leave this undefined.
    multi_payloads: [MAX_POSITIONS]u64 = undefined,
};

/// Checked plan size for an attack type over per-source counts. All counts
/// must be > 0 (validated by createPlan; this function is also used by the
/// controller's pre-flight cluster-bomb gate).
pub fn planTotal(attack_type: AttackType, position_count: usize, counts: []const u64) AttackError!u64 {
    if (counts.len == 0) return error.EmptyPayloadSource;
    for (counts) |c| {
        if (c == 0) return error.EmptyPayloadSource;
    }

    const total_u128: u128 = switch (attack_type) {
        .sniper => blk: {
            if (position_count == 0) return error.NoPositions;
            const prod = @as(u128, position_count) * @as(u128, counts[0]);
            if (prod > max_planned_requests) return error.TooManyRequests;
            break :blk prod;
        },
        .battering_ram => blk: {
            if (counts[0] > max_planned_requests) return error.TooManyRequests;
            break :blk @as(u128, counts[0]);
        },
        .pitchfork => blk: {
            // Lockstep zip over all sources: total = min(counts).
            var min: u64 = counts[0];
            for (counts[1..]) |c| {
                if (c < min) min = c;
            }
            break :blk @as(u128, min);
        },
        .cluster_bomb => blk: {
            // Cartesian product with checked u128 arithmetic.
            var product: u128 = 1;
            for (counts) |c| {
                product *= @as(u128, c);
                if (product > max_planned_requests) return error.TooManyRequests;
            }
            break :blk product;
        },
    };

    return @intCast(total_u128);
}

/// Ordinal → per-position payload indices. Pure function so the exact
/// request sequences are unit-testable without any I/O (Spec 401 §4).
pub fn taskIndicesFor(attack_type: AttackType, ordinal: u64, counts: []const u64) TaskIndices {
    return switch (attack_type) {
        .sniper => .{
            .position_index = @intCast(ordinal / counts[0]),
            .payload_index = ordinal % counts[0],
        },
        .battering_ram => .{
            .position_index = null,
            .payload_index = ordinal,
        },
        .pitchfork => blk: {
            // Lockstep: every source contributes its ordinal-th payload.
            var t = TaskIndices{ .position_index = null, .payload_index = ordinal };
            for (0..counts.len) |i| t.multi_payloads[i] = ordinal;
            break :blk t;
        },
        .cluster_bomb => blk: {
            // Mixed-radix decomposition, last position fastest — the
            // documented Burp ordering.
            var t = TaskIndices{ .position_index = null, .payload_index = ordinal };
            var divisor: u64 = 1;
            var i = counts.len;
            while (i > 0) {
                i -= 1;
                t.multi_payloads[i] = (ordinal / divisor) % counts[i];
                divisor *%= counts[i];
            }
            break :blk t;
        },
    };
}

pub const AttackPlan = struct {
    allocator: std.mem.Allocator,
    attack_id: AttackId,
    attack_type: AttackType,
    template: CompiledTemplate,
    /// One source for sniper/battering_ram; one per position for the
    /// multi-list types. The plan owns the slice and every source in it.
    payloads: []PayloadSource,
    /// Parallel to `payloads`; counts[i] = payloads[i].count().
    counts: []u64,
    position_count: u8,
    total_jobs: u64,
    workers: u8,
    delay_ns: u64,
    timeout_ns: u64,
    target: PreparedTarget,
    addresses: []std.net.Address,
    /// Spec 402: optional worker-side extraction pattern, copied from the
    /// model at plan creation (workers only read it).
    extract_pattern: ?extract_mod.ExtractPattern = null,
    /// Spec 404: Cookie header value snapshot captured once at attack start
    /// (null when the jar is disabled/empty or auto-attach is off).
    cookie_header: ?[]u8 = null,

    pub fn multiList(self: *const AttackPlan) bool {
        return self.attack_type.isMultiList();
    }

    pub fn taskFor(self: *const AttackPlan, ordinal: u64) TaskIndices {
        return taskIndicesFor(self.attack_type, ordinal, self.counts);
    }

    pub fn deinit(self: *AttackPlan) void {
        self.template.deinit();
        for (self.payloads) |*p| {
            p.deinit(self.allocator);
        }
        self.allocator.free(self.payloads);
        self.allocator.free(self.counts);
        self.target.deinit(self.allocator);
        self.allocator.free(self.addresses);
        self.addresses = &.{};
        if (self.cookie_header) |hdr| {
            self.allocator.free(hdr);
            self.cookie_header = null;
        }
    }
};

pub fn createPlan(
    allocator: std.mem.Allocator,
    attack_id: AttackId,
    attack_type: AttackType,
    template: CompiledTemplate,
    payloads: []PayloadSource,
    workers: u8,
    delay_ms: u32,
    timeout_ms: u32,
    target: PreparedTarget,
    addresses: []const std.net.Address,
) AttackError!AttackPlan {
    const pos_count: u8 = @intCast(template.positions.len);
    if (pos_count == 0) return error.NoPositions;

    // Source count contract (Spec 401 §3.1): single-list types carry exactly
    // one source; pitchfork/cluster_bomb carry exactly one per position.
    const expected_sources: usize = if (attack_type.isMultiList()) pos_count else 1;
    if (payloads.len != expected_sources) return error.SourceCountMismatch;

    const counts = try allocator.alloc(u64, payloads.len);
    errdefer allocator.free(counts);
    for (payloads, 0..) |*p, i| {
        counts[i] = p.count();
    }

    const total_jobs = try planTotal(attack_type, pos_count, counts);

    const bounded_workers = @max(1, @min(workers, max_workers));

    const delay_ns: u64 = @as(u64, delay_ms) * std.time.ns_per_ms;
    const timeout_ns: u64 = @as(u64, timeout_ms) * std.time.ns_per_ms;

    const addrs_dupe = try allocator.alloc(std.net.Address, addresses.len);
    errdefer allocator.free(addrs_dupe);
    @memcpy(addrs_dupe, addresses);

    return AttackPlan{
        .allocator = allocator,
        .attack_id = attack_id,
        .attack_type = attack_type,
        .template = template,
        .payloads = payloads,
        .counts = counts,
        .position_count = pos_count,
        .total_jobs = total_jobs,
        .workers = bounded_workers,
        .delay_ns = delay_ns,
        .timeout_ns = timeout_ns,
        .target = target,
        .addresses = addrs_dupe,
    };
}
