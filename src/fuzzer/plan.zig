const std = @import("std");
const model = @import("model.zig");
const template_mod = @import("template.zig");
const payload_mod = @import("payload/mod.zig");
const Scheme = @import("../http/owned_request.zig").Scheme;

pub const default_workers: u8 = 10;
pub const max_workers: u8 = 64;
pub const max_planned_requests: u64 = 10_000_000;
pub const max_job_queue: usize = 4096;
pub const result_ring_capacity: usize = 1024; // power of two
pub const max_response_wire_bytes: usize = 64 * 1024 * 1024;

pub const AttackId = model.AttackId;
pub const AttackType = model.AttackType;
pub const CompiledTemplate = template_mod.CompiledTemplate;
pub const PayloadSource = payload_mod.PayloadSource;
pub const PayloadError = payload_mod.PayloadError;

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
    position_index: ?u8,
    payload_index: u64,
};

pub fn taskForOrdinal(attack_type: AttackType, ordinal: u64, payload_count: u64) TaskIndices {
    return switch (attack_type) {
        .sniper => .{
            .position_index = if (payload_count > 0) @intCast(ordinal / payload_count) else 0,
            .payload_index = if (payload_count > 0) ordinal % payload_count else 0,
        },
        .battering_ram => .{
            .position_index = null,
            .payload_index = ordinal,
        },
    };
}

pub const AttackPlan = struct {
    allocator: std.mem.Allocator,
    attack_id: AttackId,
    attack_type: AttackType,
    template: CompiledTemplate,
    payloads: PayloadSource,
    payload_count: u64,
    position_count: u8,
    total_jobs: u64,
    workers: u8,
    delay_ns: u64,
    timeout_ns: u64,
    target: PreparedTarget,
    addresses: []std.net.Address,

    pub fn deinit(self: *AttackPlan) void {
        self.template.deinit();
        self.payloads.deinit(self.allocator);
        self.target.deinit(self.allocator);
        self.allocator.free(self.addresses);
        self.addresses = &.{};
    }
};

pub fn createPlan(
    allocator: std.mem.Allocator,
    attack_id: AttackId,
    attack_type: AttackType,
    template: CompiledTemplate,
    payloads: PayloadSource,
    workers: u8,
    delay_ms: u32,
    timeout_ms: u32,
    target: PreparedTarget,
    addresses: []const std.net.Address,
) AttackError!AttackPlan {
    const pos_count: u8 = @intCast(template.positions.len);
    if (pos_count == 0) return error.NoPositions;

    const p_count = payloads.count();
    if (p_count == 0) return error.EmptyPayloadSource;

    const bounded_workers = @max(1, @min(workers, max_workers));

    const total_u128: u128 = switch (attack_type) {
        .sniper => @as(u128, pos_count) * @as(u128, p_count),
        .battering_ram => @as(u128, p_count),
    };

    if (total_u128 > max_planned_requests) {
        return error.TooManyRequests;
    }
    if (total_u128 == 0) {
        return error.EmptyPayloadSource;
    }

    const total_jobs: u64 = @intCast(total_u128);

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
        .payload_count = p_count,
        .position_count = pos_count,
        .total_jobs = total_jobs,
        .workers = bounded_workers,
        .delay_ns = delay_ns,
        .timeout_ns = timeout_ns,
        .target = target,
        .addresses = addrs_dupe,
    };
}
