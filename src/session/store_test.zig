const std = @import("std");
const store_mod = @import("store.zig");
const SessionStore = store_mod.SessionStore;
const Outcome = store_mod.Outcome;

test "SessionStore IDs start at 1, are monotonic, and error before wrap" {
    const allocator = std.testing.allocator;
    var store = try SessionStore.init(allocator, .{ .capacity = 10 });
    defer store.deinit();

    const id1 = try store.reserveId();
    const id2 = try store.reserveId();
    const id3 = try store.reserveId();

    try std.testing.expectEqual(@as(u64, 1), id1);
    try std.testing.expectEqual(@as(u64, 2), id2);
    try std.testing.expectEqual(@as(u64, 3), id3);

    // Simulate near-wrap behavior
    store.next_id = std.math.maxInt(u64);
    try std.testing.expectError(error.ExchangeIdExhausted, store.reserveId());
}

test "SessionStore circular insertion and eviction for capacity 3" {
    const allocator = std.testing.allocator;
    var store = try SessionStore.init(allocator, .{ .capacity = 3 });
    defer store.deinit();

    // Insert 3 requests
    const id1 = try store.insertRequest(null, 1, .http, "host1.com", 80, "REQ1");
    const id2 = try store.insertRequest(null, 2, .http, "host2.com", 80, "REQ2");
    const id3 = try store.insertRequest(null, 3, .http, "host3.com", 80, "REQ3");

    try std.testing.expectEqual(@as(usize, 3), store.len);
    try std.testing.expect(store.get(id1) != null);
    try std.testing.expect(store.get(id2) != null);
    try std.testing.expect(store.get(id3) != null);

    // Insert 4th: should evict id1
    const id4 = try store.insertRequest(null, 4, .http, "host4.com", 80, "REQ4");
    try std.testing.expectEqual(@as(usize, 3), store.len);
    try std.testing.expect(store.get(id1) == null); // Evicted!
    try std.testing.expect(store.get(id2) != null);
    try std.testing.expect(store.get(id3) != null);
    try std.testing.expect(store.get(id4) != null);

    // Verify oldest-first snapshot order: id2, id3, id4
    const snap = try store.snapshot(allocator);
    defer {
        for (snap) |*item| item.deinit();
        allocator.free(snap);
    }
    try std.testing.expectEqual(@as(usize, 3), snap.len);
    try std.testing.expectEqual(id2, snap[0].id);
    try std.testing.expectEqual(id3, snap[1].id);
    try std.testing.expectEqual(id4, snap[2].id);
}

test "SessionStore circular insertion and eviction for capacity 5" {
    const allocator = std.testing.allocator;
    var store = try SessionStore.init(allocator, .{ .capacity = 5 });
    defer store.deinit();

    var ids: [8]u64 = undefined;
    for (0..8) |i| {
        var hbuf: [16]u8 = undefined;
        const host = std.fmt.bufPrint(&hbuf, "h{d}.com", .{i}) catch "h.com";
        ids[i] = try store.insertRequest(null, i, .https, host, 443, "REQ");
    }

    try std.testing.expectEqual(@as(usize, 5), store.len);
    // 0, 1, 2 should be evicted
    try std.testing.expect(store.get(ids[0]) == null);
    try std.testing.expect(store.get(ids[1]) == null);
    try std.testing.expect(store.get(ids[2]) == null);
    // 3, 4, 5, 6, 7 should be present
    for (3..8) |i| {
        try std.testing.expect(store.get(ids[i]) != null);
    }

    const snap = try store.snapshot(allocator);
    defer {
        for (snap) |*item| item.deinit();
        allocator.free(snap);
    }
    try std.testing.expectEqual(@as(usize, 5), snap.len);
    for (0..5) |i| {
        try std.testing.expectEqual(ids[3 + i], snap[i].id);
    }
}

test "SessionStore ID map resolves correct slots after wrap" {
    const allocator = std.testing.allocator;
    var store = try SessionStore.init(allocator, .{ .capacity = 2 });
    defer store.deinit();

    const id1 = try store.insertRequest(null, 1, .http, "host1", 80, "R1");
    const id2 = try store.insertRequest(null, 2, .http, "host2", 80, "R2");
    const id3 = try store.insertRequest(null, 3, .http, "host3", 80, "R3");

    try std.testing.expect(store.get(id1) == null);
    const rec2 = store.get(id2).?;
    try std.testing.expectEqualStrings("host2", rec2.host);
    const rec3 = store.get(id3).?;
    try std.testing.expectEqualStrings("host3", rec3.host);

    try store.setOutcome(id2, .dropped);
    try std.testing.expectEqual(Outcome.dropped, store.get(id2).?.outcome);

    try store.complete(id3, "RESP3", 200, 5, 12345678);
    try std.testing.expectEqual(@as(?u16, 200), store.get(id3).?.status);
    try std.testing.expectEqualStrings("RESP3", store.get(id3).?.response_raw.?);
}

test "SessionStore request/response bytes are deep copies" {
    const allocator = std.testing.allocator;
    var store = try SessionStore.init(allocator, .{ .capacity = 5 });
    defer store.deinit();

    var req_buf = [_]u8{ 'A', 'B', 'C' };
    var host_buf = [_]u8{ 'f', 'o', 'o', '.', 'c', 'o', 'm' };
    const id = try store.insertRequest(null, 10, .http, &host_buf, 80, &req_buf);

    // Mutate source buffers
    req_buf[0] = 'Z';
    host_buf[0] = 'b';

    const rec = store.get(id).?;
    try std.testing.expectEqualStrings("foo.com", rec.host);
    try std.testing.expectEqualStrings("ABC", rec.request_raw);

    var resp_buf = [_]u8{ 'H', 'E', 'L', 'L', 'O' };
    try store.complete(id, &resp_buf, 200, 5, 100);
    resp_buf[0] = 'Y';
    try std.testing.expectEqualStrings("HELLO", store.get(id).?.response_raw.?);
}

test "SessionStore response truncation preserves observed size and flag" {
    const allocator = std.testing.allocator;
    var store = try SessionStore.init(allocator, .{
        .capacity = 5,
        .max_response_bytes = 10,
    });
    defer store.deinit();

    const id = try store.insertRequest(null, 1, .http, "host", 80, "REQ");
    const long_resp = "0123456789ABCDEF"; // 16 bytes > 10 max
    try store.complete(id, long_resp, 200, 1000, 500);

    const rec = store.get(id).?;
    try std.testing.expect(rec.response_truncated);
    try std.testing.expectEqual(@as(u64, 1000), rec.response_body_size);
    try std.testing.expectEqual(@as(usize, 10), rec.response_raw.?.len);
    try std.testing.expectEqualStrings("0123456789", rec.response_raw.?);
}

test "SessionStore snapshot is oldest-first and independent after store clear" {
    const allocator = std.testing.allocator;
    var store = try SessionStore.init(allocator, .{ .capacity = 5 });
    defer store.deinit();

    const id1 = try store.insertRequest(null, 1, .http, "host1", 80, "REQ1");
    const id2 = try store.insertRequest(null, 2, .http, "host2", 80, "REQ2");

    const snap = try store.snapshot(allocator);
    defer {
        for (snap) |*item| item.deinit();
        allocator.free(snap);
    }

    // Now clear store completely
    store.clear();
    try std.testing.expectEqual(@as(usize, 0), store.len);
    try std.testing.expect(store.get(id1) == null);
    try std.testing.expect(store.get(id2) == null);

    // Snapshot remains valid and intact
    try std.testing.expectEqual(@as(usize, 2), snap.len);
    try std.testing.expectEqual(id1, snap[0].id);
    try std.testing.expectEqualStrings("host1", snap[0].host);
    try std.testing.expectEqualStrings("REQ1", snap[0].request_raw);
    try std.testing.expectEqual(id2, snap[1].id);
    try std.testing.expectEqualStrings("host2", snap[1].host);
    try std.testing.expectEqualStrings("REQ2", snap[1].request_raw);
}

test "SessionStore cloneRequest creates independent OwnedRequest" {
    const allocator = std.testing.allocator;
    var store = try SessionStore.init(allocator, .{ .capacity = 5 });
    defer store.deinit();

    const id = try store.insertRequest(null, 10, .http, "target.com", 8080, "RAW_BYTES");
    var req = try store.cloneRequest(id, allocator);
    defer req.deinit();

    try std.testing.expectEqual(id, req.exchange_id);
    try std.testing.expectEqual(@as(u64, 10), req.connection_id);
    try std.testing.expectEqualStrings("target.com", req.host);
    try std.testing.expectEqual(@as(u16, 8080), req.port);
    try std.testing.expectEqualStrings("RAW_BYTES", req.raw);
}
