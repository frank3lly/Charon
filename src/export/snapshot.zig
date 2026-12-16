const std = @import("std");
const SessionStore = @import("../session/store.zig").SessionStore;
const CapturedExchange = @import("../session/exchange.zig").CapturedExchange;

pub const ExportFormat = enum { har, jsonl };

pub const ExportRequest = struct {
    format: ExportFormat,
    path: []const u8,
};

pub const SnapshotEntry = struct {
    allocator: std.mem.Allocator,
    exchange_id: u64,
    started_at_wall_ms: i64,
    duration_ns: ?u64,
    client_address: ?[]const u8,
    server_address: ?[]const u8,
    tls: bool,
    request_complete: bool,
    request_truncated: bool,
    response_complete: bool,
    response_truncated: bool,
    request_raw: []const u8,
    response_raw: ?[]const u8,
    terminal_error: ?[]const u8,

    pub fn deinit(self: *SnapshotEntry) void {
        if (self.client_address) |ca| self.allocator.free(ca);
        if (self.server_address) |sa| self.allocator.free(sa);
        self.allocator.free(self.request_raw);
        if (self.response_raw) |rr| self.allocator.free(rr);
        if (self.terminal_error) |te| self.allocator.free(te);
    }
};

pub const ExportSnapshot = struct {
    allocator: std.mem.Allocator,
    entries: []SnapshotEntry,

    pub fn deinit(self: *ExportSnapshot) void {
        for (self.entries) |*entry| {
            entry.deinit();
        }
        self.allocator.free(self.entries);
    }
};

fn lessThanByExchangeId(_: void, a: SnapshotEntry, b: SnapshotEntry) bool {
    return a.exchange_id < b.exchange_id;
}

pub fn takeSnapshot(allocator: std.mem.Allocator, store: *const SessionStore) !ExportSnapshot {
    var list = std.ArrayList(SnapshotEntry).init(allocator);
    errdefer {
        for (list.items) |*item| item.deinit();
        list.deinit();
    }

    var i: usize = 0;
    while (i < store.len) : (i += 1) {
        const slot_idx = (store.head + i) % store.slots.len;
        if (store.slots[slot_idx]) |*ex| {
            const req_copy = try allocator.dupe(u8, ex.request_raw);
            errdefer allocator.free(req_copy);

            const resp_copy = if (ex.response_raw) |r| try allocator.dupe(u8, r) else null;
            errdefer if (resp_copy) |r| allocator.free(r);

            const err_copy = if (ex.error_text) |e| try allocator.dupe(u8, e) else null;
            errdefer if (err_copy) |e| allocator.free(e);

            var server_addr: ?[]const u8 = null;
            if (ex.host.len > 0) {
                var s_buf: [256]u8 = undefined;
                const formatted = std.fmt.bufPrint(&s_buf, "{s}:{d}", .{ ex.host, ex.port }) catch null;
                if (formatted) |f| {
                    server_addr = try allocator.dupe(u8, f);
                }
            }
            errdefer if (server_addr) |sa| allocator.free(sa);

            const duration_ns: ?u64 = if (ex.completed_ns) |comp| blk: {
                if (comp >= ex.started_ns) {
                    break :blk @as(u64, @intCast(comp - ex.started_ns));
                }
                break :blk null;
            } else null;

            const started_wall_ms = @as(i64, @intCast(@divFloor(ex.started_ns, std.time.ns_per_ms)));

            try list.append(.{
                .allocator = allocator,
                .exchange_id = ex.id,
                .started_at_wall_ms = started_wall_ms,
                .duration_ns = duration_ns,
                .client_address = null,
                .server_address = server_addr,
                .tls = (ex.scheme == .https),
                .request_complete = true,
                .request_truncated = ex.request_truncated,
                .response_complete = (ex.response_raw != null),
                .response_truncated = ex.response_truncated,
                .request_raw = req_copy,
                .response_raw = resp_copy,
                .terminal_error = err_copy,
            });
        }
    }

    const slice = try list.toOwnedSlice();
    std.mem.sort(SnapshotEntry, slice, {}, lessThanByExchangeId);

    return ExportSnapshot{
        .allocator = allocator,
        .entries = slice,
    };
}
