const std = @import("std");
const exchange_mod = @import("exchange.zig");
pub const CapturedExchange = exchange_mod.CapturedExchange;
pub const Outcome = exchange_mod.Outcome;
pub const Scheme = exchange_mod.Scheme;
pub const OwnedRequest = exchange_mod.OwnedRequest;
pub const Alpn = exchange_mod.Alpn;
pub const TlsVersion = exchange_mod.TlsVersion;
pub const H2Badge = exchange_mod.H2Badge;

pub const SessionStore = struct {
    allocator: std.mem.Allocator,
    slots: []?CapturedExchange,
    id_to_slot: std.AutoHashMap(u64, usize),
    head: usize,
    len: usize,
    next_id: u64,
    max_request_bytes: usize,
    max_response_bytes: usize,

    pub const Options = struct {
        capacity: usize = 10000,
        max_request_bytes: usize = 1024 * 1024,
        max_response_bytes: usize = 10 * 1024 * 1024,
    };

    pub fn init(allocator: std.mem.Allocator, options: Options) !SessionStore {
        if (options.capacity < 1 or options.capacity > 65536) {
            return error.InvalidCapacity;
        }

        const slots = try allocator.alloc(?CapturedExchange, options.capacity);
        errdefer allocator.free(slots);
        @memset(slots, null);

        const id_map = std.AutoHashMap(u64, usize).init(allocator);

        return SessionStore{
            .allocator = allocator,
            .slots = slots,
            .id_to_slot = id_map,
            .head = 0,
            .len = 0,
            .next_id = 1,
            .max_request_bytes = options.max_request_bytes,
            .max_response_bytes = options.max_response_bytes,
        };
    }

    pub fn deinit(self: *SessionStore) void {
        self.clear();
        self.allocator.free(self.slots);
        self.id_to_slot.deinit();
    }

    pub fn reserveId(self: *SessionStore) !u64 {
        if (self.next_id == std.math.maxInt(u64)) {
            return error.ExchangeIdExhausted;
        }
        const id = self.next_id;
        self.next_id += 1;
        return id;
    }

    pub fn insertRequest(
        self: *SessionStore,
        id: ?u64,
        connection_id: u64,
        scheme: Scheme,
        host: []const u8,
        port: u16,
        raw: []const u8,
    ) !u64 {
        const exchange_id = id orelse try self.reserveId();

        try self.id_to_slot.ensureUnusedCapacity(1);

        const is_truncated = raw.len > self.max_request_bytes;
        const captured_raw = if (is_truncated) raw[0..self.max_request_bytes] else raw;

        const host_copy = try self.allocator.dupe(u8, host);
        errdefer self.allocator.free(host_copy);

        const raw_copy = try self.allocator.dupe(u8, captured_raw);
        errdefer self.allocator.free(raw_copy);

        const record = CapturedExchange{
            .allocator = self.allocator,
            .id = exchange_id,
            .connection_id = connection_id,
            .started_ns = std.time.nanoTimestamp(),
            .completed_ns = null,
            .scheme = scheme,
            .host = host_copy,
            .port = port,
            .request_raw = raw_copy,
            .request_truncated = is_truncated,
            .response_raw = null,
            .response_truncated = false,
            .response_body_size = 0,
            .status = null,
            .outcome = .pending,
            .error_text = null,
        };

        if (self.len == self.slots.len) {
            // Full: evict slots[head], remove its map entry, deinit, insert new record at that slot, advance head
            const slot_idx = self.head;
            if (self.slots[slot_idx]) |*old| {
                _ = self.id_to_slot.remove(old.id);
                old.deinit();
            }
            self.slots[slot_idx] = record;
            self.id_to_slot.putAssumeCapacity(exchange_id, slot_idx);
            self.head = (self.head + 1) % self.slots.len;
        } else {
            // Not full: insert at (head + len) % slots.len, increment len
            const slot_idx = (self.head + self.len) % self.slots.len;
            self.slots[slot_idx] = record;
            self.id_to_slot.putAssumeCapacity(exchange_id, slot_idx);
            self.len += 1;
        }

        return exchange_id;
    }

    pub fn setOutcome(self: *SessionStore, id: u64, outcome: Outcome) !void {
        const slot_idx = self.id_to_slot.get(id) orelse return error.UnknownExchange;
        self.slots[slot_idx].?.outcome = outcome;
    }

    pub fn updateRequest(
        self: *SessionStore,
        id: u64,
        scheme: Scheme,
        host: []const u8,
        port: u16,
        raw: []const u8,
        modified: bool,
    ) !void {
        const slot_idx = self.id_to_slot.get(id) orelse return error.UnknownExchange;
        const record = &self.slots[slot_idx].?;

        const is_truncated = raw.len > self.max_request_bytes;
        const captured_raw = if (is_truncated) raw[0..self.max_request_bytes] else raw;

        const new_host = try self.allocator.dupe(u8, host);
        errdefer self.allocator.free(new_host);

        const new_raw = try self.allocator.dupe(u8, captured_raw);
        errdefer self.allocator.free(new_raw);

        self.allocator.free(record.host);
        self.allocator.free(record.request_raw);

        record.scheme = scheme;
        record.host = new_host;
        record.port = port;
        record.request_raw = new_raw;
        record.request_truncated = is_truncated;
        record.modified = modified;
    }

    pub fn complete(
        self: *SessionStore,
        id: u64,
        response_raw: []const u8,
        status: u16,
        body_size: u64,
        now_ns: i128,
    ) !void {
        const slot_idx = self.id_to_slot.get(id) orelse return error.UnknownExchange;
        const record = &self.slots[slot_idx].?;

        const is_truncated = response_raw.len > self.max_response_bytes;
        const captured_raw = if (is_truncated) response_raw[0..self.max_response_bytes] else response_raw;

        const resp_copy = try self.allocator.dupe(u8, captured_raw);

        if (record.response_raw) |old_resp| {
            self.allocator.free(old_resp);
        }

        record.response_raw = resp_copy;
        record.response_truncated = is_truncated;
        record.response_body_size = body_size;
        record.status = status;
        record.completed_ns = now_ns;
        if (record.outcome == .pending) {
            record.outcome = .forwarded;
        }
    }

    /// Spec 407: persist negotiated protocol truth / H2 badge with an exchange.
    pub fn setProtocol(
        self: *SessionStore,
        id: u64,
        alpn: @import("exchange.zig").Alpn,
        tls_version: @import("exchange.zig").TlsVersion,
        h2_badge: @import("exchange.zig").H2Badge,
    ) !void {
        const slot_idx = self.id_to_slot.get(id) orelse return error.UnknownExchange;
        const record = &self.slots[slot_idx].?;
        record.alpn = alpn;
        record.tls_version = tls_version;
        record.h2_badge = h2_badge;
    }

    pub fn setError(self: *SessionStore, id: u64, error_text: []const u8) !void {
        const slot_idx = self.id_to_slot.get(id) orelse return error.UnknownExchange;
        const record = &self.slots[slot_idx].?;
        const err_copy = try self.allocator.dupe(u8, error_text);
        if (record.error_text) |old_err| {
            self.allocator.free(old_err);
        }
        record.error_text = err_copy;
        record.outcome = .failed;
    }

    pub fn get(self: *const SessionStore, id: u64) ?*const CapturedExchange {
        const slot_idx = self.id_to_slot.get(id) orelse return null;
        return &self.slots[slot_idx].?;
    }

    pub fn getMut(self: *SessionStore, id: u64) ?*CapturedExchange {
        const slot_idx = self.id_to_slot.get(id) orelse return null;
        return &self.slots[slot_idx].?;
    }

    pub fn cloneRequest(self: *const SessionStore, id: u64, allocator: std.mem.Allocator) !OwnedRequest {
        const record = self.get(id) orelse return error.UnknownExchange;
        return OwnedRequest.init(
            allocator,
            record.id,
            record.connection_id,
            record.scheme,
            record.host,
            record.port,
            record.request_raw,
        );
    }

    pub fn snapshot(self: *const SessionStore, allocator: std.mem.Allocator) ![]CapturedExchange {
        const result = try allocator.alloc(CapturedExchange, self.len);
        var cloned_count: usize = 0;
        errdefer {
            for (result[0..cloned_count]) |*item| {
                item.deinit();
            }
            allocator.free(result);
        }

        for (0..self.len) |i| {
            const slot_idx = (self.head + i) % self.slots.len;
            result[i] = try self.slots[slot_idx].?.clone(allocator);
            cloned_count += 1;
        }

        return result;
    }

    pub fn clear(self: *SessionStore) void {
        for (self.slots) |*slot| {
            if (slot.*) |*rec| {
                rec.deinit();
                slot.* = null;
            }
        }
        self.id_to_slot.clearRetainingCapacity();
        self.head = 0;
        self.len = 0;
    }
};
