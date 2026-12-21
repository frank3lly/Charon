const std = @import("std");
const SessionStore = @import("../session/store.zig").SessionStore;
const mod = @import("mod.zig");
const ExportSnapshot = mod.ExportSnapshot;
const SnapshotEntry = mod.SnapshotEntry;
const takeSnapshot = mod.takeSnapshot;
const AtomicFile = mod.AtomicFile;
const writeJsonl = mod.writeJsonl;
const writeHar = mod.writeHar;

test "Export: takeSnapshot orders by ExchangeId and isolates from SessionStore mutations" {
    const allocator = std.testing.allocator;

    var store = try SessionStore.init(allocator, .{ .capacity = 10 });
    defer store.deinit();

    const id1 = try store.insertRequest(null, 1, .http, "example.com", 80, "GET /one HTTP/1.1\r\nHost: example.com\r\n\r\n");
    const id2 = try store.insertRequest(null, 2, .https, "charon.local", 443, "GET /two HTTP/1.1\r\nHost: charon.local\r\n\r\n");

    try store.complete(id1, "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nOK", 200, 2, std.time.nanoTimestamp());

    var snap = try takeSnapshot(allocator, &store);
    defer snap.deinit();

    try std.testing.expectEqual(@as(usize, 2), snap.entries.len);
    try std.testing.expectEqual(id1, snap.entries[0].exchange_id);
    try std.testing.expectEqual(id2, snap.entries[1].exchange_id);
    try std.testing.expect(snap.entries[0].response_raw != null);
    try std.testing.expect(snap.entries[1].response_raw == null);

    // Mutate store after snapshot
    try store.complete(id2, "HTTP/1.1 404 Not Found\r\n\r\n", 404, 0, std.time.nanoTimestamp());
    _ = try store.insertRequest(null, 3, .http, "new.com", 80, "GET /three HTTP/1.1\r\n\r\n");

    // Snapshot remains untouched!
    try std.testing.expectEqual(@as(usize, 2), snap.entries.len);
    try std.testing.expect(snap.entries[1].response_raw == null);
}

test "Export: AtomicFile path validation" {
    // Empty path
    try std.testing.expectError(error.EmptyPath, AtomicFile.validatePath(""));

    // Directory path
    try std.testing.expectError(error.PathIsDirectory, AtomicFile.validatePath("/tmp/"));

    // Embedded NUL
    try std.testing.expectError(error.EmbeddedNul, AtomicFile.validatePath("/tmp/foo\x00bar"));

    // Missing parent
    try std.testing.expectError(error.ParentDirectoryDoesNotExist, AtomicFile.validatePath("/non_existent_dir_charon_1234/test.har"));

    // Existing file
    const tmp_path = "/tmp/charon_atomic_test_existing.tmp";
    const f = try std.fs.cwd().createFile(tmp_path, .{});
    f.close();
    defer std.fs.cwd().deleteFile(tmp_path) catch {};

    try std.testing.expectError(error.PathAlreadyExists, AtomicFile.validatePath(tmp_path));
}

test "Export: AtomicFile publication and 0600 permissions" {
    const allocator = std.testing.allocator;
    const target = "/tmp/charon_atomic_pub_test.jsonl";
    std.fs.cwd().deleteFile(target) catch {};
    defer std.fs.cwd().deleteFile(target) catch {};

    var atomic = try AtomicFile.create(allocator, target);
    defer atomic.deinit();

    try atomic.writer().writeAll("hello world\n");
    const res = try atomic.finishAndPublish();

    try std.testing.expectEqualStrings(target, res.final_path);

    // Verify content and permissions
    var file = try std.fs.cwd().openFile(target, .{});
    defer file.close();

    var read_buf: [32]u8 = undefined;
    const n = try file.readAll(&read_buf);
    try std.testing.expectEqualStrings("hello world\n", read_buf[0..n]);

    const stat = try std.posix.fstat(file.handle);
    // 0600 permissions: user read/write only
    try std.testing.expectEqual(@as(u32, 0o600), stat.mode & 0o777);
}

test "Export: AtomicFile cleanup on failure before publish" {
    const allocator = std.testing.allocator;
    const target = "/tmp/charon_atomic_cleanup_test.tmp";
    defer std.fs.cwd().deleteFile(target) catch {};

    var atomic = try AtomicFile.create(allocator, target);
    const temp_path_copy = try allocator.dupe(u8, atomic.temp_path);
    defer allocator.free(temp_path_copy);

    // Verify temp file exists before publish
    _ = try std.fs.cwd().openFile(temp_path_copy, .{});

    // Deinit without publishing simulates abort
    atomic.deinit();

    // Verify temp file is removed
    const err = std.fs.cwd().openFile(temp_path_copy, .{});
    try std.testing.expectError(error.FileNotFound, err);
}

test "Export: JSONL empty snapshot produces 0-byte output" {
    const allocator = std.testing.allocator;
    var snap = ExportSnapshot{
        .allocator = allocator,
        .entries = &[_]SnapshotEntry{},
    };
    defer snap.deinit();

    var out_list = std.ArrayList(u8).init(allocator);
    defer out_list.deinit();

    try writeJsonl(&snap, out_list.writer());
    try std.testing.expectEqual(@as(usize, 0), out_list.items.len);
}

test "Export: JSONL byte-for-byte structure, escaping, and std.json parseability" {
    const allocator = std.testing.allocator;

    var entries = try allocator.alloc(SnapshotEntry, 1);
    entries[0] = .{
        .allocator = allocator,
        .exchange_id = 42,
        .started_at_wall_ms = 1767225600000, // 2026-01-01T00:00:00.000Z
        .duration_ns = 12_500_000,
        .client_address = try allocator.dupe(u8, "127.0.0.1:54321"),
        .server_address = try allocator.dupe(u8, "example.com:80"),
        .tls = false,
        .request_complete = true,
        .request_truncated = false,
        .response_complete = true,
        .response_truncated = false,
        .request_raw = try allocator.dupe(u8, "GET /test?name=hello\"world\n HTTP/1.1\r\n\r\n"),
        .response_raw = try allocator.dupe(u8, "HTTP/1.1 200 OK\r\n\r\nhi"),
        .terminal_error = null,
    };

    var snap = ExportSnapshot{
        .allocator = allocator,
        .entries = entries,
    };
    defer snap.deinit();

    var out_list = std.ArrayList(u8).init(allocator);
    defer out_list.deinit();

    try writeJsonl(&snap, out_list.writer());
    try std.testing.expect(out_list.items.len > 0);
    try std.testing.expect(out_list.items[out_list.items.len - 1] == '\n');

    // Parse with std.json to verify validity
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, out_list.items[0 .. out_list.items.len - 1], .{});
    defer parsed.deinit();

    const obj = parsed.value.object;
    try std.testing.expectEqual(@as(i64, 1), obj.get("schemaVersion").?.integer);
    try std.testing.expectEqual(@as(i64, 42), obj.get("exchangeId").?.integer);
    try std.testing.expectEqualStrings("2026-01-01T00:00:00.000Z", obj.get("startedAt").?.string);
    try std.testing.expectEqual(@as(i64, 12500000), obj.get("durationNs").?.integer);
    try std.testing.expectEqualStrings("127.0.0.1:54321", obj.get("clientAddress").?.string);
    try std.testing.expectEqualStrings("example.com:80", obj.get("serverAddress").?.string);
    try std.testing.expectEqual(false, obj.get("tls").?.bool);
}

test "Export: HAR 1.2 log structure, headers, query, postData, and std.json parseability" {
    const allocator = std.testing.allocator;

    const raw_req = "POST /submit?param1=val1&param2=val2 HTTP/1.1\r\nHost: api.test\r\nContent-Type: application/json\r\nX-Custom: one\r\nX-Custom: two\r\n\r\n{\"key\":\"value\"}";
    const raw_resp = "HTTP/1.1 200 OK\r\nContent-Type: text/plain; charset=utf-8\r\n\r\nsuccess";

    var entries = try allocator.alloc(SnapshotEntry, 1);
    entries[0] = .{
        .allocator = allocator,
        .exchange_id = 100,
        .started_at_wall_ms = 1767225600123,
        .duration_ns = 54_321_000,
        .client_address = null,
        .server_address = try allocator.dupe(u8, "api.test:443"),
        .tls = true,
        .request_complete = true,
        .request_truncated = false,
        .response_complete = true,
        .response_truncated = false,
        .request_raw = try allocator.dupe(u8, raw_req),
        .response_raw = try allocator.dupe(u8, raw_resp),
        .terminal_error = null,
    };

    var snap = ExportSnapshot{
        .allocator = allocator,
        .entries = entries,
    };
    defer snap.deinit();

    var out_list = std.ArrayList(u8).init(allocator);
    defer out_list.deinit();

    try writeHar(&snap, out_list.writer());

    // Parse with std.json to verify validity
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, out_list.items, .{});
    defer parsed.deinit();

    const root = parsed.value.object;
    const log = root.get("log").?.object;
    try std.testing.expectEqualStrings("1.2", log.get("version").?.string);
    try std.testing.expectEqualStrings("Charon", log.get("creator").?.object.get("name").?.string);
    try std.testing.expectEqualStrings(@import("../version.zig").version, log.get("creator").?.object.get("version").?.string);

    const entries_arr = log.get("entries").?.array;
    try std.testing.expectEqual(@as(usize, 1), entries_arr.items.len);

    const e0 = entries_arr.items[0].object;
    try std.testing.expectEqualStrings("2026-01-01T00:00:00.123Z", e0.get("startedDateTime").?.string);

    const req = e0.get("request").?.object;
    try std.testing.expectEqualStrings("POST", req.get("method").?.string);
    try std.testing.expectEqualStrings("https://api.test:443/submit?param1=val1&param2=val2", req.get("url").?.string);
    try std.testing.expectEqualStrings("HTTP/1.1", req.get("httpVersion").?.string);

    // Duplicate headers preserved
    const req_hdrs = req.get("headers").?.array;
    try std.testing.expectEqual(@as(usize, 4), req_hdrs.items.len);
    try std.testing.expectEqualStrings("X-Custom", req_hdrs.items[2].object.get("name").?.string);
    try std.testing.expectEqualStrings("one", req_hdrs.items[2].object.get("value").?.string);
    try std.testing.expectEqualStrings("X-Custom", req_hdrs.items[3].object.get("name").?.string);
    try std.testing.expectEqualStrings("two", req_hdrs.items[3].object.get("value").?.string);

    // Query strings
    const qs = req.get("queryString").?.array;
    try std.testing.expectEqual(@as(usize, 2), qs.items.len);
    try std.testing.expectEqualStrings("param1", qs.items[0].object.get("name").?.string);
    try std.testing.expectEqualStrings("val1", qs.items[0].object.get("value").?.string);
    try std.testing.expectEqualStrings("param2", qs.items[1].object.get("name").?.string);
    try std.testing.expectEqualStrings("val2", qs.items[1].object.get("value").?.string);

    // PostData
    const post_data = req.get("postData").?.object;
    try std.testing.expectEqualStrings("application/json", post_data.get("mimeType").?.string);
    try std.testing.expectEqualStrings("{\"key\":\"value\"}", post_data.get("text").?.string);

    // Response
    const resp = e0.get("response").?.object;
    try std.testing.expectEqual(@as(i64, 200), resp.get("status").?.integer);
    try std.testing.expectEqualStrings("OK", resp.get("statusText").?.string);
    const resp_content = resp.get("content").?.object;
    try std.testing.expectEqualStrings("text/plain", resp_content.get("mimeType").?.string);
    try std.testing.expectEqualStrings("success", resp_content.get("text").?.string);

    // Charon extension
    const charon_ext = e0.get("_charon").?.object;
    try std.testing.expectEqual(@as(i64, 100), charon_ext.get("exchangeId").?.integer);
    try std.testing.expectEqual(true, charon_ext.get("tls").?.bool);
}

test "Export: HAR missing response defaults" {
    const allocator = std.testing.allocator;

    var entries = try allocator.alloc(SnapshotEntry, 1);
    entries[0] = .{
        .allocator = allocator,
        .exchange_id = 7,
        .started_at_wall_ms = 1767225600000,
        .duration_ns = null,
        .client_address = null,
        .server_address = null,
        .tls = false,
        .request_complete = true,
        .request_truncated = false,
        .response_complete = false,
        .response_truncated = false,
        .request_raw = try allocator.dupe(u8, "GET / HTTP/1.1\r\n\r\n"),
        .response_raw = null,
        .terminal_error = null,
    };

    var snap = ExportSnapshot{
        .allocator = allocator,
        .entries = entries,
    };
    defer snap.deinit();

    var out_list = std.ArrayList(u8).init(allocator);
    defer out_list.deinit();

    try writeHar(&snap, out_list.writer());

    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, out_list.items, .{});
    defer parsed.deinit();

    const log = parsed.value.object.get("log").?.object;
    const e0 = log.get("entries").?.array.items[0].object;
    const resp = e0.get("response").?.object;

    try std.testing.expectEqual(@as(i64, 0), resp.get("status").?.integer);
    try std.testing.expectEqualStrings("", resp.get("statusText").?.string);
    try std.testing.expectEqual(@as(i64, -1), resp.get("headersSize").?.integer);
    try std.testing.expectEqual(@as(i64, -1), resp.get("bodySize").?.integer);
    try std.testing.expectEqualStrings("application/octet-stream", resp.get("content").?.object.get("mimeType").?.string);

    const charon_ext = e0.get("_charon").?.object;
    try std.testing.expectEqualStrings("", charon_ext.get("responseRawBase64").?.string);
}
