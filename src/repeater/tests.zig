const std = @import("std");
const model = @import("model.zig");
const manager_mod = @import("manager.zig");
const resolver_mod = @import("resolver.zig");
const client_mod = @import("client.zig");
const response_parser_mod = @import("response_parser.zig");

const RepeaterManager = manager_mod.RepeaterManager;
const SessionStore = @import("../session/store.zig").SessionStore;
const IncrementalResponseParser = response_parser_mod.IncrementalResponseParser;

test "Repeater: monotonic IDs, wrap navigation, tab limit, and last-tab replacement" {
    const allocator = std.testing.allocator;

    var mgr = try RepeaterManager.init(allocator);
    defer mgr.deinit();

    // Startup tab has ID 1
    try std.testing.expectEqual(@as(usize, 1), mgr.tabs.items.len);
    try std.testing.expectEqual(@as(u32, 1), mgr.tabs.items[0].id);

    // Create 2nd tab has ID 2
    const t2 = try mgr.createEmpty();
    try std.testing.expectEqual(@as(u32, 2), t2.id);
    try std.testing.expectEqual(@as(usize, 1), mgr.selected_index);

    // Create 3rd tab has ID 3
    const t3 = try mgr.createEmpty();
    try std.testing.expectEqual(@as(u32, 3), t3.id);
    try std.testing.expectEqual(@as(usize, 2), mgr.selected_index);

    // Wrap navigation: selectNext wraps to 0
    mgr.selectNext();
    try std.testing.expectEqual(@as(usize, 0), mgr.selected_index);
    // selectPrev wraps back to 2
    mgr.selectPrev();
    try std.testing.expectEqual(@as(usize, 2), mgr.selected_index);

    // Tab limit
    mgr.max_tabs_limit = 3;
    const err = mgr.createEmpty();
    try std.testing.expectError(error.TabLimitReached, err);

    // Close tabs until last tab is closed
    try mgr.closeTab(2, false);
    try std.testing.expectEqual(@as(usize, 2), mgr.tabs.items.len);

    try mgr.closeTab(1, false);
    try std.testing.expectEqual(@as(usize, 1), mgr.tabs.items.len);

    // Closing the last tab immediately creates one empty replacement tab!
    try mgr.closeTab(0, false);
    try std.testing.expectEqual(@as(usize, 1), mgr.tabs.items.len);
    // Replacement tab gets monotonically increasing ID (ID 4)
    try std.testing.expectEqual(@as(u32, 4), mgr.tabs.items[0].id);
}

test "Repeater: deep-copy isolation from SessionStore and response records" {
    const allocator = std.testing.allocator;

    var store = try SessionStore.init(allocator, .{});
    defer store.deinit();

    const original_raw = "GET /test HTTP/1.1\r\nHost: mytarget.com\r\n\r\n";
    const ex_id = try store.insertRequest(null, 1, .http, "mytarget.com", 80, original_raw);

    var mgr = try RepeaterManager.init(allocator);
    defer mgr.deinit();

    const tab = try mgr.createFromExchange(ex_id, &store);
    try std.testing.expectEqual(@as(?u64, ex_id), tab.source_exchange_id);

    // Verify deep copy isolation: mutating tab's editor does not affect SessionStore
    try tab.editor.document.buffer.insert("X-Injected: yes\r\n");
    const session_rec = store.get(ex_id).?;
    try std.testing.expectEqualStrings(original_raw, session_rec.request_raw);

    // Verify response cloning isolation
    const resp_raw = try allocator.dupe(u8, "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nOK");
    var resp1 = model.ResponseRecord{
        .raw = resp_raw,
        .received_at_ns = 100,
        .duration_ns = 50,
        .truncated = false,
    };
    defer resp1.deinit(allocator);

    var resp2 = try resp1.clone(allocator);
    defer resp2.deinit(allocator);

    // Mutating resp2 does not mutate resp1
    resp2.raw[0] = 'Z';
    try std.testing.expect(resp1.raw[0] == 'H');
    try std.testing.expect(resp2.raw[0] == 'Z');
}

test "Repeater: history eviction at 50 entries and full deinitialization" {
    const allocator = std.testing.allocator;

    var tab = model.RepeaterTab{
        .allocator = allocator,
        .id = 1,
        .editor = try @import("../tui/editor/mod.zig").Editor.init(allocator, "GET / HTTP/1.1\r\nHost: a.com\r\n\r\n", 1024),
        .source_exchange_id = null,
        .state = .idle,
        .generation = 1,
        .dirty = false,
        .response = null,
        .history = .{},
        .history_open = false,
        .history_selection = 0,
    };
    defer tab.deinit();

    // Push 55 history records
    for (0..55) |i| {
        const req = try std.fmt.allocPrint(allocator, "GET /{d} HTTP/1.1\r\nHost: a.com\r\n\r\n", .{i});
        const resp_str = try std.fmt.allocPrint(allocator, "HTTP/1.1 200 OK\r\nContent-Length: {d}\r\n\r\n", .{i});
        const resp = model.ResponseRecord{
            .raw = resp_str,
            .received_at_ns = @intCast(i),
            .duration_ns = 10,
            .truncated = false,
        };
        const rec = model.SendRecord{
            .request_raw = req,
            .response = resp,
            .started_at_ns = @intCast(i),
            .error_message = null,
        };
        try tab.addHistory(rec);
    }

    // Must be capped at max_history_per_tab (50)
    try std.testing.expectEqual(model.max_history_per_tab, tab.history.items.len);
    // Oldest 5 (0..4) evicted, first remaining is 5
    try std.testing.expect(std.mem.indexOf(u8, tab.history.items[0].request_raw, "/5 ") != null);
    // Newest is 54
    try std.testing.expect(std.mem.indexOf(u8, tab.history.items[49].request_raw, "/54 ") != null);
}

test "Repeater: dirty-close, active-close, and history-load confirmation paths" {
    const allocator = std.testing.allocator;

    var mgr = try RepeaterManager.init(allocator);
    defer mgr.deinit();

    const tab = mgr.getSelectedTab().?;

    // 1. Dirty close confirmation
    tab.editor.dirty = true;
    try std.testing.expectError(error.DirtyRequiresConfirmation, mgr.closeTab(0, false));
    // Force close succeeds
    try mgr.closeTab(0, true);
    try std.testing.expectEqual(@as(usize, 1), mgr.tabs.items.len); // re-created replacement

    // 2. Active send close confirmation
    const tab2 = mgr.getSelectedTab().?;
    tab2.state = .writing;
    try std.testing.expectError(error.ActiveSendRequiresConfirmation, mgr.closeTab(0, false));
    try mgr.closeTab(0, true);
    try std.testing.expectEqual(@as(usize, 1), mgr.tabs.items.len);

    // 3. History load dirty confirmation
    const tab3 = mgr.getSelectedTab().?;
    const h_req = try allocator.dupe(u8, "GET /history HTTP/1.1\r\nHost: h.com\r\n\r\n");
    const rec = model.SendRecord{
        .request_raw = h_req,
        .response = null,
        .started_at_ns = 0,
        .error_message = null,
    };
    try tab3.addHistory(rec);

    tab3.editor.dirty = true;
    try std.testing.expectError(error.DirtyRequiresConfirmation, mgr.loadHistory(tab3, 0, false));
    // Force load succeeds
    try mgr.loadHistory(tab3, 0, true);
    try std.testing.expect(!tab3.editor.dirty);
}

test "Repeater: request normalization failure without history insertion" {
    const allocator = std.testing.allocator;

    var mgr = try RepeaterManager.init(allocator);
    defer mgr.deinit();

    const tab = mgr.getSelectedTab().?;
    // Set invalid request in editor (bare LF, invalid line ending)
    _ = tab.editor.document.buffer.deleteBefore(tab.editor.document.buffer.len());
    try tab.editor.document.buffer.insert("INVALID METHOD WITHOUT VERSION\n\n");

    const err = mgr.sendSelected();
    try std.testing.expectError(error.ValidationFailed, err);

    // State becomes failed
    try std.testing.expectEqual(model.SendState.failed, tab.state);
    // History must NOT have received an entry!
    try std.testing.expectEqual(@as(usize, 0), tab.history.items.len);
    // Diagnostic message must be set
    try std.testing.expect(mgr.last_diagnostic != null);
}

test "Repeater: incremental response parser (fixed, chunked, 1xx, no-body, close-delimited, conflicting)" {
    const allocator = std.testing.allocator;

    // 1. Fixed-length response
    {
        var parser = IncrementalResponseParser.init(allocator, false);
        defer parser.deinit();

        try std.testing.expectEqual(response_parser_mod.ParseStatus.incomplete, try parser.feed("HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nhel"));
        try std.testing.expectEqual(response_parser_mod.ParseStatus.complete, try parser.feed("lo"));
    }

    // 2. Chunked response with trailer
    {
        var parser = IncrementalResponseParser.init(allocator, false);
        defer parser.deinit();

        try std.testing.expectEqual(response_parser_mod.ParseStatus.incomplete, try parser.feed("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n4\r\nWiki\r\n0\r\n"));
        try std.testing.expectEqual(response_parser_mod.ParseStatus.complete, try parser.feed("X-Trailer: test\r\n\r\n"));
    }

    // 3. Informational 1xx followed by 200 OK
    {
        var parser = IncrementalResponseParser.init(allocator, false);
        defer parser.deinit();

        try std.testing.expectEqual(response_parser_mod.ParseStatus.informational_1xx, try parser.feed("HTTP/1.1 100 Continue\r\n\r\n"));
        try std.testing.expectEqual(response_parser_mod.ParseStatus.complete, try parser.feed("HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n"));
    }

    // 4. No-body for HEAD and 204
    {
        var p_head = IncrementalResponseParser.init(allocator, true);
        defer p_head.deinit();
        try std.testing.expectEqual(response_parser_mod.ParseStatus.complete, try p_head.feed("HTTP/1.1 200 OK\r\nContent-Length: 1000\r\n\r\n"));

        var p_204 = IncrementalResponseParser.init(allocator, false);
        defer p_204.deinit();
        try std.testing.expectEqual(response_parser_mod.ParseStatus.complete, try p_204.feed("HTTP/1.1 204 No Content\r\n\r\n"));
    }

    // 5. Close-delimited response
    {
        var parser = IncrementalResponseParser.init(allocator, false);
        defer parser.deinit();

        try std.testing.expectEqual(response_parser_mod.ParseStatus.incomplete, try parser.feed("HTTP/1.0 200 OK\r\n\r\nsome body bytes"));
        try std.testing.expectEqual(response_parser_mod.ParseStatus.complete, try parser.signalEof());
    }

    // 6. Conflicting framing
    {
        var parser = IncrementalResponseParser.init(allocator, false);
        defer parser.deinit();

        const err = parser.feed("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nContent-Length: 10\r\n\r\n");
        try std.testing.expectError(error.ConflictingFraming, err);
    }
}

test "Repeater: async resolver thread worker lifecycle" {
    const allocator = std.testing.allocator;

    var resolver = try resolver_mod.AsyncResolver.init(allocator);
    defer resolver.deinit();

    // Enqueue an IPv4 literal resolution
    try resolver.enqueue(1, 1, "127.0.0.1", 8080);

    // Wait a brief moment for worker thread to process
    var waited: usize = 0;
    while (waited < 100) : (waited += 1) {
        if (resolver.popResult()) |res| {
            var mut_res = res;
            defer mut_res.deinit(allocator);

            try std.testing.expectEqual(@as(u32, 1), mut_res.tab_id);
            try std.testing.expectEqual(@as(u32, 1), mut_res.generation);
            try std.testing.expect(mut_res.addresses != null);
            try std.testing.expectEqual(@as(usize, 1), mut_res.addresses.?.len);
            break;
        }
        std.time.sleep(10 * std.time.ns_per_ms);
    }
    try std.testing.expect(waited < 100);
}
