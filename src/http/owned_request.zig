const std = @import("std");

pub const Scheme = enum {
    http,
    https,
};

pub const OwnedRequest = struct {
    allocator: std.mem.Allocator,
    exchange_id: u64,
    connection_id: u64,
    scheme: Scheme,
    host: []u8,
    port: u16,
    raw: []u8,

    pub fn init(
        allocator: std.mem.Allocator,
        exchange_id: u64,
        connection_id: u64,
        scheme: Scheme,
        host: []const u8,
        port: u16,
        raw: []const u8,
    ) !OwnedRequest {
        if (exchange_id == 0) return error.InvalidExchangeId;
        if (host.len == 0) return error.EmptyHost;
        if (host.len > 253) return error.HostTooLong;
        if (port == 0) return error.InvalidPort;
        if (raw.len == 0) return error.EmptyRequest;
        if (raw.len > 1024 * 1024) return error.RequestTooLarge;

        const host_copy = try allocator.dupe(u8, host);
        errdefer allocator.free(host_copy);

        const raw_copy = try allocator.dupe(u8, raw);
        errdefer allocator.free(raw_copy);

        return OwnedRequest{
            .allocator = allocator,
            .exchange_id = exchange_id,
            .connection_id = connection_id,
            .scheme = scheme,
            .host = host_copy,
            .port = port,
            .raw = raw_copy,
        };
    }

    pub fn clone(self: *const OwnedRequest, allocator: std.mem.Allocator) !OwnedRequest {
        return init(
            allocator,
            self.exchange_id,
            self.connection_id,
            self.scheme,
            self.host,
            self.port,
            self.raw,
        );
    }

    pub fn take(self: *OwnedRequest) OwnedRequest {
        const moved = self.*;
        self.host = &.{};
        self.raw = &.{};
        self.exchange_id = 0;
        self.connection_id = 0;
        return moved;
    }

    pub fn deinit(self: *OwnedRequest) void {
        if (self.host.len > 0) {
            self.allocator.free(self.host);
            self.host = &.{};
        }
        if (self.raw.len > 0) {
            self.allocator.free(self.raw);
            self.raw = &.{};
        }
    }
};

test "OwnedRequest valid lifecycle and clone" {
    const allocator = std.testing.allocator;
    var req = try OwnedRequest.init(
        allocator,
        1,
        100,
        .http,
        "example.com",
        80,
        "GET / HTTP/1.1\r\nHost: example.com\r\n\r\n",
    );
    defer req.deinit();

    try std.testing.expectEqual(@as(u64, 1), req.exchange_id);
    try std.testing.expectEqual(@as(u64, 100), req.connection_id);
    try std.testing.expectEqual(Scheme.http, req.scheme);
    try std.testing.expectEqualStrings("example.com", req.host);
    try std.testing.expectEqual(@as(u16, 80), req.port);
    try std.testing.expectEqualStrings("GET / HTTP/1.1\r\nHost: example.com\r\n\r\n", req.raw);

    var cloned = try req.clone(allocator);
    defer cloned.deinit();
    try std.testing.expectEqual(req.exchange_id, cloned.exchange_id);
    try std.testing.expectEqualStrings(req.host, cloned.host);
    try std.testing.expectEqualStrings(req.raw, cloned.raw);

    var moved = req.take();
    defer moved.deinit();
    try std.testing.expectEqual(@as(usize, 0), req.host.len);
    try std.testing.expectEqual(@as(usize, 0), req.raw.len);
    try std.testing.expectEqual(@as(u64, 0), req.exchange_id);
}

test "OwnedRequest validation rejections" {
    const allocator = std.testing.allocator;
    const raw = "GET / HTTP/1.1\r\n\r\n";

    // exchange_id == 0
    try std.testing.expectError(error.InvalidExchangeId, OwnedRequest.init(allocator, 0, 1, .http, "a.com", 80, raw));
    // empty host
    try std.testing.expectError(error.EmptyHost, OwnedRequest.init(allocator, 1, 1, .http, "", 80, raw));
    // host > 253 bytes
    const long_host = "a" ** 254;
    try std.testing.expectError(error.HostTooLong, OwnedRequest.init(allocator, 1, 1, .http, long_host, 80, raw));
    // port 0
    try std.testing.expectError(error.InvalidPort, OwnedRequest.init(allocator, 1, 1, .http, "a.com", 0, raw));
    // empty raw
    try std.testing.expectError(error.EmptyRequest, OwnedRequest.init(allocator, 1, 1, .http, "a.com", 80, ""));
    // raw > 1 MiB
    const large_raw = try allocator.alloc(u8, 1024 * 1024 + 1);
    defer allocator.free(large_raw);
    @memset(large_raw, 'x');
    try std.testing.expectError(error.RequestTooLarge, OwnedRequest.init(allocator, 1, 1, .http, "a.com", 80, large_raw));
}
