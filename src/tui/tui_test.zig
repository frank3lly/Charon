const std = @import("std");
const app_mod = @import("app.zig");
const view_mod = @import("view.zig");
const terminal_mod = @import("terminal.zig");
const cells = @import("cells.zig");
const Event = @import("../event/event.zig").Event;

const App = app_mod.App;
const ANSI = view_mod.ANSI;
const formatSize = view_mod.formatSize;
const renderFrame = view_mod.renderFrame;
fn visibleRowWidth(row: []const u8) usize {
    var plain: [4096]u8 = undefined;
    var plain_len: usize = 0;
    var i: usize = 0;
    while (i < row.len) {
        if (row[i] == 0x1b and i + 1 < row.len and row[i + 1] == '[') {
            i += 2;
            while (i < row.len) : (i += 1) {
                if (row[i] >= 0x40 and row[i] <= 0x7e) {
                    i += 1;
                    break;
                }
            }
            continue;
        }
        plain[plain_len] = row[i];
        plain_len += 1;
        i += 1;
    }
    return cells.width(plain[0..plain_len]);
}

fn expectExactFrameSize(frame: []const u8, expected_width: usize, expected_rows: usize) !void {
    var rows = std.mem.splitSequence(u8, frame, "\r\n");
    var count: usize = 0;
    while (rows.next()) |row| {
        if (count == expected_rows and row.len == 0) break;
        const actual_width = visibleRowWidth(row);
        if (actual_width != expected_width) {
            std.debug.print("frame row {d}: expected {d} cells, got {d}\n", .{ count + 1, expected_width, actual_width });
        }
        try std.testing.expectEqual(expected_width, actual_width);
        count += 1;
    }
    try std.testing.expectEqual(expected_rows, count);
}

test "TUI App navigation updates selection and scroll" {
    const allocator = std.testing.allocator;
    var app = try App.init(allocator, 8080);
    defer app.deinit();

    // Populate mock events
    var i: usize = 0;
    while (i < 30) : (i += 1) {
        var ev = Event.init();
        ev.id = i;
        ev.setMethod("GET");
        ev.setHost("example.com");
        ev.setPath("/test");
        ev.status = 200;
        try app.events.append(ev);
    }

    try std.testing.expectEqual(@as(usize, 0), app.selected_index);
    app.handleKey(.{ .key = .char, .ch = 'j' });
    try std.testing.expectEqual(@as(usize, 1), app.selected_index);
    app.handleKey(.{ .key = .down });
    try std.testing.expectEqual(@as(usize, 2), app.selected_index);
    app.handleKey(.{ .key = .up });
    try std.testing.expectEqual(@as(usize, 1), app.selected_index);
    app.handleKey(.{ .key = .char, .ch = 'G' });
    try std.testing.expectEqual(@as(usize, 29), app.selected_index);
    app.handleKey(.{ .key = .char, .ch = 'g' });
    app.handleKey(.{ .key = .char, .ch = 'g' });
    try std.testing.expectEqual(@as(usize, 0), app.selected_index);
}

test "Quit handling requires :q or Ctrl-C" {
    const allocator = std.testing.allocator;
    var app = try App.init(allocator, 8080);
    defer app.deinit();

    app.handleKey(.{ .key = .char, .ch = 'q' });
    try std.testing.expect(!app.should_quit);

    app.handleKey(.{ .key = .char, .ch = ':' });
    app.handleKey(.{ .key = .char, .ch = 'q' });
    app.handleKey(.{ .key = .enter });
    try std.testing.expect(app.should_quit);

    app.should_quit = false;
    app.handleKey(.{ .key = .ctrl_c });
    try std.testing.expect(app.should_quit);
}

test "Repeater focus is scoped and request editor enters Insert mode" {
    const allocator = std.testing.allocator;
    var app = try App.init(allocator, 8080);
    defer app.deinit();

    // Workspace switching must not carry Proxy's History pane into Repeater.
    app.handleKey(.{ .key = .char, .ch = '3' });
    try std.testing.expectEqual(@import("tab_bar.zig").Tab.repeater, app.active_tab);
    try std.testing.expectEqual(@import("pane.zig").PaneType.request, app.focus_ring.active());

    // A physical Tab event cycles only the two Repeater panes.
    app.handleKey(.{ .key = .tab, .ch = '\t' });
    try std.testing.expectEqual(@import("pane.zig").PaneType.response, app.focus_ring.active());
    app.handleKey(.{ .key = .tab, .ch = '\t' });
    try std.testing.expectEqual(@import("pane.zig").PaneType.request, app.focus_ring.active());

    // Editing through the public input dispatcher changes the selected tab's
    // owned request buffer and Escape returns to Normal mode.
    // Spec 505 §4.5: 'i' enters Insert in an editor; 'e' is now a motion
    // (end of word), not an insert trigger.
    app.handleKey(.{ .key = .char, .ch = 'e' });
    try std.testing.expectEqual(@import("vim.zig").Mode.normal, app.mode);
    try std.testing.expect(app.getActiveEditor().?.cursor() > 0);
    _ = app.getActiveEditor().?.applyAction(.move_top, 40, 80) catch false;
    try std.testing.expectEqual(@as(u32, 0), app.getActiveEditor().?.cursor());
    app.handleKey(.{ .key = .char, .ch = 'i' });
    try std.testing.expectEqual(@import("vim.zig").Mode.insert, app.mode);
    app.handleKey(.{ .key = .char, .ch = 'X' });
    const editor = app.getActiveEditor().?;
    try std.testing.expect(editor.dirty);
    const bytes = try editor.document.buffer.toOwnedSlice(allocator);
    defer allocator.free(bytes);
    try std.testing.expectEqualStrings("XGET / HTTP/1.1\r\nHost: example.com\r\n\r\n", bytes);
    app.handleKey(.{ .key = .escape });
    try std.testing.expectEqual(@import("vim.zig").Mode.normal, app.mode);
}

test "focus input is ignored by workspaces without panes" {
    const allocator = std.testing.allocator;
    var app = try App.init(allocator, 8080);
    defer app.deinit();

    app.handleKey(.{ .key = .char, .ch = '1' });
    const original = app.focus_ring.active();
    app.handleKey(.{ .key = .tab, .ch = '\t' });
    app.handleKey(.{ .key = .char, .ch = 'w', .modifiers = .{ .ctrl = true } });
    app.handleKey(.{ .key = .char, .ch = 'l' });
    try std.testing.expectEqual(original, app.focus_ring.active());
}
test "View renderFrame writes valid ANSI without panic" {
    var buffer: [16384]u8 = undefined;
    var fbs = std.io.fixedBufferStream(&buffer);
    const writer = fbs.writer();

    var sample_events: [2]Event = undefined;
    sample_events[0] = Event.init();
    sample_events[0].id = 1;
    sample_events[0].setMethod("GET");
    sample_events[0].setHost("example.com");
    sample_events[0].setPath("/index.html");
    sample_events[0].status = 200;
    sample_events[0].res_body_len = 1024;

    sample_events[1] = Event.init();
    sample_events[1].id = 2;
    sample_events[1].setMethod("POST");
    sample_events[1].setHost("api.example.com");
    sample_events[1].setPath("/submit");
    sample_events[1].status = 500;
    sample_events[1].res_body_len = 500;

    try renderFrame(writer, 120, 24, 8080, &sample_events, 0, 0);
    const written = fbs.getWritten();
    try std.testing.expect(written.len > 0);
    try std.testing.expect(std.mem.indexOf(u8, written, "CHARON") != null);
    try std.testing.expect(std.mem.indexOf(u8, written, "8080") != null);
    try std.testing.expect(std.mem.indexOf(u8, written, "1 INTERCEPT") != null);
    try std.testing.expect(std.mem.indexOf(u8, written, "Interception is off.") != null);
    try std.testing.expect(std.mem.indexOf(u8, written, "example.com") == null);
}

test "renderer emits exact compact and full terminal dimensions" {
    var sample = Event.init();
    sample.id = 42;
    sample.setMethod("CONNECT");
    sample.setHost("an-intentionally-very-long-subdomain-for-clipping.example.com");
    sample.setPath("/an/intentionally/very/long/path/that/must/not/wrap/across/terminal/rows?query=value");
    sample.status = 200;
    sample.res_body_len = 8192;
    var events = [_]Event{sample};

    const dimensions = [_][2]u16{ .{ 80, 24 }, .{ 120, 30 } };
    for (dimensions) |size| {
        var buffer: [131072]u8 = undefined;
        var fbs = std.io.fixedBufferStream(&buffer);
        try renderFrame(fbs.writer(), size[0], size[1], 8080, &events, 0, 0);
        try expectExactFrameSize(fbs.getWritten(), size[0], size[1]);
    }
}

test "formatSize formatting utility" {
    var buf: [16]u8 = undefined;

    try std.testing.expectEqualStrings("500B", formatSize(&buf, 500));
    try std.testing.expectEqualStrings("1.0K", formatSize(&buf, 1024));
    try std.testing.expectEqualStrings("1.5K", formatSize(&buf, 1536));
    try std.testing.expectEqualStrings("2.0M", formatSize(&buf, 2 * 1024 * 1024));
}

test "statusColor helper" {
    try std.testing.expectEqualStrings(ANSI.FG_GREEN, ANSI.statusColor(200));
    try std.testing.expectEqualStrings(ANSI.FG_CYAN, ANSI.statusColor(302));
    try std.testing.expectEqualStrings(ANSI.FG_YELLOW, ANSI.statusColor(404));
    try std.testing.expectEqualStrings(ANSI.FG_RED, ANSI.statusColor(500));
    try std.testing.expectEqualStrings(ANSI.FG_YELLOW, ANSI.statusColor(null));
}

test "TUI App: filter rebuild, selection preservation, and clear" {
    const allocator = std.testing.allocator;
    var app = try App.init(allocator, 8080);
    defer app.deinit();

    // Populate mock events: 1 (200), 2 (404), 3 (200), 4 (500), 5 (200)
    const statuses = [_]u16{ 200, 404, 200, 500, 200 };
    for (statuses, 1..) |st, id| {
        var ev = Event.init();
        ev.id = id;
        ev.setMethod("GET");
        ev.setHost("api.test");
        ev.setPath("/item");
        ev.status = st;
        try app.events.append(ev);
    }

    try std.testing.expectEqual(@as(usize, 5), app.getVisibleCount());

    // Select index 1 (ID 2 with status 404)
    app.selected_index = 1;
    try std.testing.expectEqual(@as(?u64, 2), app.getSelectedExchangeId());

    // Apply filter: status=200
    app.handleKey(.{ .key = .char, .ch = ':' });
    const filter_cmd = ":filter status=200";
    for (filter_cmd[1..]) |c| {
        app.handleKey(.{ .key = .char, .ch = c });
    }
    app.handleKey(.{ .key = .enter });

    // Step rebuild in tick
    app.tick();

    // Visible should now be [1, 3, 5] (count 3)
    try std.testing.expectEqual(@as(usize, 3), app.getVisibleCount());
    const vis = app.getVisibleEvents();
    try std.testing.expectEqual(@as(u64, 1), vis[0].id);
    try std.testing.expectEqual(@as(u64, 3), vis[1].id);
    try std.testing.expectEqual(@as(u64, 5), vis[2].id);

    // ID 2 was filtered out -> next higher visible ID is 3 (at index 1)
    try std.testing.expectEqual(@as(?u64, 3), app.getSelectedExchangeId());
    try std.testing.expectEqual(@as(usize, 1), app.selected_index);

    // Filter clear
    app.handleKey(.{ .key = .char, .ch = ':' });
    const clear_cmd = ":filter clear";
    for (clear_cmd[1..]) |c| {
        app.handleKey(.{ .key = .char, .ch = c });
    }
    app.handleKey(.{ .key = .enter });
    app.tick();

    try std.testing.expectEqual(@as(usize, 5), app.getVisibleCount());
    try std.testing.expect(app.active_filter == null);
}

test "TUI App: scope commands add, remove, list, clear" {
    const allocator = std.testing.allocator;
    var app = try App.init(allocator, 8080);
    defer app.deinit();

    // 1. :scope add *.example.com
    app.handleKey(.{ .key = .char, .ch = ':' });
    const cmd1 = ":scope add *.example.com";
    for (cmd1[1..]) |c| {
        app.handleKey(.{ .key = .char, .ch = c });
    }
    app.handleKey(.{ .key = .enter });

    try std.testing.expect(app.scope.isInScope("api.example.com"));
    try std.testing.expect(!app.scope.isInScope("other.com"));

    // 2. :scope add exclude test.example.com
    app.handleKey(.{ .key = .char, .ch = ':' });
    const cmd2 = ":scope add exclude test.example.com";
    for (cmd2[1..]) |c| {
        app.handleKey(.{ .key = .char, .ch = c });
    }
    app.handleKey(.{ .key = .enter });

    try std.testing.expect(!app.scope.isInScope("test.example.com"));
    try std.testing.expect(app.scope.isInScope("api.example.com"));

    // 3. :scope remove exclude test.example.com
    app.handleKey(.{ .key = .char, .ch = ':' });
    const cmd3 = ":scope remove exclude test.example.com";
    for (cmd3[1..]) |c| {
        app.handleKey(.{ .key = .char, .ch = c });
    }
    app.handleKey(.{ .key = .enter });

    try std.testing.expect(app.scope.isInScope("test.example.com"));

    // 4. :scope clear all
    app.handleKey(.{ .key = .char, .ch = ':' });
    const cmd4 = ":scope clear all";
    for (cmd4[1..]) |c| {
        app.handleKey(.{ .key = .char, .ch = c });
    }
    app.handleKey(.{ .key = .enter });

    try std.testing.expectEqual(@as(usize, 0), app.scope.includes.len);
    try std.testing.expectEqual(@as(usize, 0), app.scope.excludes.len);
    // Empty scope includes all
    try std.testing.expect(app.scope.isInScope("anything.com"));
}

test "TUI App: help overlay opens, scrolls, searches, and Esc restores focus" {
    const allocator = std.testing.allocator;
    var app = try App.init(allocator, 8080);
    defer app.deinit();

    // Set initial focus to response pane
    app.focus_ring.set(.response);
    try std.testing.expectEqual(@import("pane.zig").PaneType.response, app.focus_ring.active());

    // 1. Open help index via :help
    app.handleKey(.{ .key = .char, .ch = ':' });
    const cmd1 = ":help";
    for (cmd1[1..]) |c| {
        app.handleKey(.{ .key = .char, .ch = c });
    }
    app.handleKey(.{ .key = .enter });

    try std.testing.expect(app.help_overlay != null);
    try std.testing.expectEqualStrings("index", app.help_overlay.?.topic.name);
    try std.testing.expectEqual(@import("pane.zig").PaneType.response, app.help_overlay.?.previous_pane);
    try std.testing.expectEqual(@as(usize, 0), app.help_overlay.?.scroll_offset);

    // 2. Scroll down and up
    app.handleKey(.{ .key = .char, .ch = 'j' });
    try std.testing.expectEqual(@as(usize, 1), app.help_overlay.?.scroll_offset);
    app.handleKey(.{ .key = .char, .ch = 'k' });
    try std.testing.expectEqual(@as(usize, 0), app.help_overlay.?.scroll_offset);

    // 3. Jump to bottom and top
    app.handleKey(.{ .key = .char, .ch = 'G' });
    try std.testing.expect(app.help_overlay.?.scroll_offset > 0);
    const bottom_offset = app.help_overlay.?.scroll_offset;
    _ = bottom_offset;
    app.handleKey(.{ .key = .char, .ch = 'g' });
    app.handleKey(.{ .key = .char, .ch = 'g' });
    try std.testing.expectEqual(@as(usize, 0), app.help_overlay.?.scroll_offset);

    // 4. Open specific topic :help fuzzer
    app.handleKey(.{ .key = .char, .ch = ':' });
    const cmd2 = ":help fuzzer";
    for (cmd2[1..]) |c| {
        app.handleKey(.{ .key = .char, .ch = c });
    }
    app.handleKey(.{ .key = .enter });
    try std.testing.expect(app.help_overlay != null);
    try std.testing.expectEqualStrings("fuzzer", app.help_overlay.?.topic.name);

    // 5. Unknown topic returns error and keeps prior view
    app.handleKey(.{ .key = .char, .ch = ':' });
    const cmd3 = ":help invalid_topic_xyz";
    for (cmd3[1..]) |c| {
        app.handleKey(.{ .key = .char, .ch = c });
    }
    app.handleKey(.{ .key = .enter });
    try std.testing.expect(app.status_message != null);
    try std.testing.expectEqualStrings("Unknown help topic: invalid_topic_xyz", app.status_message.?);
    try std.testing.expect(app.help_overlay != null);
    try std.testing.expectEqualStrings("fuzzer", app.help_overlay.?.topic.name);

    // 6. Escape closes help overlay and restores previous focus
    app.handleKey(.{ .key = .escape });
    try std.testing.expect(app.help_overlay == null);
    try std.testing.expectEqual(@import("pane.zig").PaneType.response, app.focus_ring.active());
}

// Spec 504 §8: the suggestion block must be composed inside the frame and the
// dock row must be drawn after the destructive clear. The pre-500 bug drew
// suggestions with absolute cursor writes after the dock and then emitted
// ESC[J, which erased the dock on every redraw.
test "Command dock: suggestions compose in-frame and the dock is never erased" {
    const action_bar_mod = @import("action_bar.zig");
    const frame_view_mod = @import("view.zig");

    var panes: [3]@import("pane.zig").Pane = .{
        .{ .pane_type = .history },
        .{ .pane_type = .request },
        .{ .pane_type = .response },
    };
    const focus_ring = @import("pane.zig").FocusRing{};

    const suggestions = [_]action_bar_mod.ActionItem{
        .{
            .command = ":scope list",
            .label = "scope",
            .shortcut = "[:scope list]",
            .description = "TESTDESC_SCOPE_LIST",
            .scope = .global,
        },
        .{
            .command = ":theme <name>",
            .label = "theme",
            .shortcut = "[:theme]",
            .description = "TESTDESC_THEME",
            .scope = .global,
        },
    };

    var buf: [65536]u8 = undefined;
    var fbs = std.io.fixedBufferStream(&buf);
    try frame_view_mod.renderFullFrame(
        fbs.writer(),
        120,
        40,
        8080,
        .proxy,
        &panes,
        &focus_ring,
        &.{},
        0,
        .command,
        ":",
        &suggestions,
        null,
        true,
        false,
        0,
        0,
        "",
        .passthrough,
        null,
        null,
        null,
        1,
        1,
        0,
        null,
        null,
        null,
        null,
        null,
        null,
        null,
        null,
        null,
        false,
        null,
        null,
        false,
        null,
        null,
    );

    const frame = fbs.getWritten();

    // 1. Suggestions are rendered in-frame (before the destructive clear).
    const clear_idx = std.mem.lastIndexOf(u8, frame, "\x1b[J") orelse return error.MissingClear;
    const sug_idx = std.mem.indexOf(u8, frame, "TESTDESC_SCOPE_LIST") orelse return error.MissingSuggestion;
    try std.testing.expect(sug_idx < clear_idx);

    // 2. The dock row is drawn after the clear, so nothing can erase it.
    const hint_idx = std.mem.indexOf(u8, frame, "Esc cancel") orelse return error.MissingDockHint;
    try std.testing.expect(clear_idx < hint_idx);

    // 3. No ESC[J after the dock row: the old bug cleared from the last
    //    suggestion row through the dock on every redraw.
    const after_hint = frame[hint_idx..];
    try std.testing.expectEqual(@as(usize, 0), std.mem.indexOf(u8, after_hint, "\x1b[J") orelse 0);

    // 4. Both suggestion descriptions survived (clipped, not dropped).
    try std.testing.expect(std.mem.indexOf(u8, frame, "TESTDESC_THEME") != null);
}

// Spec 504 §5.2: Tab highlights the first suggestion without rewriting the
// input; Enter with a highlight accepts it. No selection + Enter executes the
// typed text.
test "Command dock: Tab selects and Enter accepts the highlighted suggestion" {
    const allocator = std.testing.allocator;
    var app = try App.init(allocator, 8080);
    defer app.deinit();

    // Open the global command dock and type ':q' (completes to ':quit',
    // a zero-argument command that executes immediately on accept).
    app.handleKey(.{ .key = .char, .ch = ':' });
    try std.testing.expectEqual(@import("vim.zig").Mode.command, app.mode);
    app.handleKey(.{ .key = .char, .ch = 'q' });
    try std.testing.expectEqualStrings(":q", app.dock.getText());
    try std.testing.expect(app.dock.selected_suggestion == null);

    // Physical Tab (Key.tab) highlights the first suggestion and does not
    // rewrite the input.
    app.handleKey(.{ .key = .tab, .ch = '\t' });
    try std.testing.expect(app.dock.selected_suggestion != null);
    try std.testing.expectEqualStrings(":q", app.dock.getText());

    // Enter accepts the highlighted suggestion; the zero-argument command
    // executes and the dock closes back to Normal mode.
    app.handleKey(.{ .key = .enter });
    try std.testing.expectEqual(@import("vim.zig").Mode.normal, app.mode);
    try std.testing.expectEqualStrings("", app.dock.getText());
    try std.testing.expect(app.should_quit);
}

// Spec 504 §5.2: typing filters suggestions and clears the highlight.
test "Command dock: editing resets the suggestion highlight" {
    const allocator = std.testing.allocator;
    var app = try App.init(allocator, 8080);
    defer app.deinit();

    app.handleKey(.{ .key = .char, .ch = ':' });
    app.handleKey(.{ .key = .char, .ch = 's' });
    app.handleKey(.{ .key = .tab, .ch = '\t' });
    try std.testing.expect(app.dock.selected_suggestion != null);

    app.handleKey(.{ .key = .char, .ch = 'e' });
    try std.testing.expectEqualStrings(":se", app.dock.getText());
    try std.testing.expect(app.dock.selected_suggestion == null);
}

// =============================================================================
// 701 helpers: real intercept controller + listener + ring fixture
// =============================================================================

const held_test_controller = @import("../intercept/controller.zig");
const held_test_queue = @import("../intercept/queue.zig");
const held_test_owned = @import("../http/owned_request.zig");
const held_test_listener = @import("../net/listener.zig");
const held_test_ring = @import("../event/ring_buffer.zig");

const HeldQueueTestEnv = struct {
    const Self = @This();
    const Ring = held_test_ring.RingBuffer(1024);

    allocator: std.mem.Allocator,
    ctrl: held_test_controller.InterceptController,
    listener: held_test_listener.TcpListener,
    ring: *Ring,
    app: App,
    clients: std.ArrayList(std.net.Stream),

    fn init(allocator: std.mem.Allocator, options: held_test_controller.InterceptController.Options) !*Self {
        const self = try allocator.create(Self);
        errdefer allocator.destroy(self);
        self.allocator = allocator;
        self.ctrl = try held_test_controller.InterceptController.init(allocator, options);
        errdefer self.ctrl.deinit();
        self.listener = try held_test_listener.TcpListener.init(allocator, .{
            .bind_address = "127.0.0.1",
            .port = 0,
            .max_connections = 8,
        });
        errdefer self.listener.deinit();
        try self.listener.start();
        self.ring = try Ring.init(allocator);
        errdefer self.ring.deinit();
        self.app = try App.init(allocator, 8080);
        errdefer self.app.deinit();
        self.clients = std.ArrayList(std.net.Stream).init(allocator);
        errdefer self.clients.deinit();

        self.app.intercept_controller = &self.ctrl;
        self.app.listener = &self.listener;
        self.app.event_ring = self.ring;
        self.app.terminal.cols = 120;
        self.app.terminal.rows = 40;
        return self;
    }

    fn deinit(self: *Self) void {
        for (self.clients.items) |client| client.close();
        self.clients.deinit();
        self.app.deinit();
        self.ctrl.deinit();
        self.listener.deinit();
        self.ring.deinit();
        self.allocator.destroy(self);
    }

    fn connectClient(self: *Self) !u64 {
        const addr = try self.listener.getListenAddress();
        const client = try std.net.tcpConnectToAddress(addr);
        self.clients.append(client) catch |err| {
            client.close();
            return err;
        };
        const expected_id = self.listener.next_connection_id;
        var tries: usize = 0;
        while (tries < 100) : (tries += 1) {
            _ = try self.listener.tick(10);
            if (self.listener.findConnectionById(expected_id)) |conn| {
                conn.state = .intercepted_request;
                self.listener.park(conn) catch {};
                return expected_id;
            }
        }
        return error.AcceptTimeout;
    }

    fn closeLastClient(self: *Self) void {
        if (self.clients.items.len == 0) return;
        const client = self.clients.orderedRemove(self.clients.items.len - 1);
        client.close();
    }

    fn holdWithDeadline(
        self: *Self,
        exchange_id: u64,
        connection_id: u64,
        method: []const u8,
        host: []const u8,
        path: []const u8,
        deadline_ns: ?i128,
    ) !void {
        var raw_buf: [512]u8 = undefined;
        const raw = try std.fmt.bufPrint(&raw_buf, "{s} {s} HTTP/1.1\r\nHost: {s}\r\n\r\n", .{
            method,
            path,
            host,
        });
        var req = try held_test_owned.OwnedRequest.init(self.allocator, exchange_id, connection_id, .http, host, 80, raw);
        errdefer req.deinit();

        var ev = Event.init();
        ev.id = exchange_id;
        ev.setMethod(method);
        ev.setHost(host);
        ev.setPath(path);
        ev.state = .passthrough;
        try self.app.upsertEvent(ev);

        if (self.app.session_store) |store| {
            if (store.get(exchange_id) == null) {
                _ = try store.insertRequest(exchange_id, connection_id, .http, host, 80, raw);
            }
        }
        ev.state = .intercepted;

        const push_res = self.ctrl.queue.push(.{
            .request = req,
            .rule_index = null,
            .enqueued_ns = 0,
            .deadline_ns = deadline_ns,
            .original_event = ev,
        });
        switch (push_res) {
            .ok => {},
            .evicted => |evicted| {
                // Mirror the pipeline overflow path.
                self.ctrl.resolveEntry(evicted, .overflow, &self.listener, null, self.ring);
                self.ctrl.clampSelection();
            },
        }
        try self.app.upsertEvent(ev);
    }

    fn hold(
        self: *Self,
        exchange_id: u64,
        connection_id: u64,
        method: []const u8,
        host: []const u8,
        path: []const u8,
    ) !void {
        try self.holdWithDeadline(exchange_id, connection_id, method, host, path, null);
    }

    fn drainRing(self: *Self) !void {
        var buf: [32]Event = undefined;
        const n = self.ring.read(&buf);
        for (buf[0..n]) |ev| {
            try self.app.upsertEvent(ev);
        }
    }
};

fn renderAppPlainSize(
    app: *App,
    allocator: std.mem.Allocator,
    cols: u16,
    rows: u16,
) ![]u8 {
    app.terminal.cols = cols;
    app.terminal.rows = rows;
    const frame = try renderAppFrameAlloc(app, allocator);
    defer allocator.free(frame);
    return stripAnsiAlloc(allocator, frame);
}

fn renderEnvPlainSize(
    env: *HeldQueueTestEnv,
    allocator: std.mem.Allocator,
    cols: u16,
    rows: u16,
) ![]u8 {
    return renderAppPlainSize(&env.app, allocator, cols, rows);
}

fn addCompletedExchange(
    app: *App,
    store: *@import("../session/store.zig").SessionStore,
    id: u64,
    method: []const u8,
    host: []const u8,
    path: []const u8,
    status: u16,
    body_len: u64,
) !void {
    var req_buf: [512]u8 = undefined;
    const req_raw = try std.fmt.bufPrint(&req_buf, "{s} {s} HTTP/1.1\r\nHost: {s}\r\n\r\n", .{ method, path, host });
    _ = try store.insertRequest(id, 1, .http, host, 80, req_raw);
    var resp_buf: [256]u8 = undefined;
    const resp_raw = try std.fmt.bufPrint(&resp_buf, "HTTP/1.1 {d} OK\r\nContent-Length: {d}\r\n\r\n", .{ status, body_len });
    try store.complete(id, resp_raw, status, body_len, 1);

    var ev = Event.init();
    ev.id = id;
    ev.setMethod(method);
    ev.setHost(host);
    ev.setPath(path);
    ev.status = status;
    ev.res_body_len = body_len;
    ev.state = .forwarded;
    try app.upsertEvent(ev);
}

fn renderEnvPlain(env: *HeldQueueTestEnv, allocator: std.mem.Allocator) ![]u8 {
    // Wide enough for the 36% left pane to fit the longest empty-state line
    // verbatim (the exact strings are the contract).
    return renderEnvPlainSize(env, allocator, 200, 40);
}

// 701 §6.1 (1): completed traffic never appears in the intercept queue pane.
test "701: passthrough traffic never lists in the intercept queue" {
    const allocator = std.testing.allocator;
    const env = try HeldQueueTestEnv.init(allocator, .{
        .enabled = false,
        .queue_capacity = 8,
        .timeout_ns = null,
    });
    defer env.deinit();

    const hosts = [_][]const u8{ "one.test", "two.test", "three.test" };
    for (hosts, 0..) |host, i| {
        var ev = Event.init();
        ev.id = 700 + i;
        ev.setMethod("GET");
        ev.setHost(host);
        ev.setPath("/pass");
        ev.status = 200;
        ev.state = .passthrough;
        try env.app.upsertEvent(ev);
    }

    const plain = try renderEnvPlain(env, allocator);
    defer allocator.free(plain);
    try std.testing.expect(std.mem.indexOf(u8, plain, "1 INTERCEPT") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain, "0 held") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain, "Interception is off.") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain, "Requests pass through without stopping.") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain, "Press /intercept to hold matching requests here.") != null);
    for (hosts) |host| {
        try std.testing.expect(std.mem.indexOf(u8, plain, host) == null);
    }
}

// 701 §6.1 (2): queued requests render FIFO with held count and state.
test "701: held rows render from the queue in FIFO order" {
    const allocator = std.testing.allocator;
    const env = try HeldQueueTestEnv.init(allocator, .{
        .enabled = true,
        .queue_capacity = 8,
        .timeout_ns = null,
    });
    defer env.deinit();

    try env.hold(101, 9999, "GET", "alpha.test", "/one");
    try env.hold(102, 9999, "POST", "beta.test", "/two");

    const plain = try renderEnvPlain(env, allocator);
    defer allocator.free(plain);
    try std.testing.expect(std.mem.indexOf(u8, plain, "2 held") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain, "GET") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain, "POST") != null);
    const alpha_pos = std.mem.indexOf(u8, plain, "alpha.test") orelse return error.TestUnexpectedResult;
    const beta_pos = std.mem.indexOf(u8, plain, "beta.test") orelse return error.TestUnexpectedResult;
    try std.testing.expect(alpha_pos < beta_pos);
    try std.testing.expect(std.mem.indexOf(u8, plain, "HELD") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain, "HELD 9s") == null);
}

test "701: held state shows a seconds countdown near the deadline" {
    const allocator = std.testing.allocator;
    const env = try HeldQueueTestEnv.init(allocator, .{
        .enabled = true,
        .queue_capacity = 4,
        .timeout_ns = null,
    });
    defer env.deinit();

    const now = std.time.nanoTimestamp();
    try env.holdWithDeadline(111, 9999, "GET", "soon.test", "/soon", now + 9 * std.time.ns_per_s);

    const plain = try renderEnvPlain(env, allocator);
    defer allocator.free(plain);
    try std.testing.expect(std.mem.indexOf(u8, plain, "HELD 9s") != null);
}

// 701 §6.1 (3): forwarding removes the selected row, event history remains.
test "701: forward removes the row from the queue" {
    const allocator = std.testing.allocator;
    const env = try HeldQueueTestEnv.init(allocator, .{
        .enabled = true,
        .queue_capacity = 4,
        .timeout_ns = null,
    });
    defer env.deinit();

    const conn_id = try env.connectClient();
    try env.hold(201, conn_id, "GET", "forwarded.test", "/fwd");
    try env.hold(202, 9999, "GET", "remaining.test", "/stay");

    const before = try renderEnvPlain(env, allocator);
    defer allocator.free(before);
    try std.testing.expect(std.mem.indexOf(u8, before, "forwarded.test") != null);

    const res = env.app.executeAction(.{ .id = .intercept_forward });
    try std.testing.expect(res == .ok);
    try env.drainRing();

    try std.testing.expectEqual(@as(usize, 1), env.ctrl.queue.len);
    const after = try renderEnvPlain(env, allocator);
    defer allocator.free(after);
    try std.testing.expect(std.mem.indexOf(u8, after, "1 held") != null);
    try std.testing.expect(std.mem.indexOf(u8, after, "forwarded.test") == null);
    try std.testing.expect(std.mem.indexOf(u8, after, "remaining.test") != null);

    const EventState = @import("../event/event.zig").EventState;
    var found = false;
    for (env.app.events.items) |ev| {
        if (ev.id == 201) {
            found = true;
            try std.testing.expectEqual(EventState.forwarded, ev.state);
        }
    }
    try std.testing.expect(found);
}

// 701 §6.1 (4): forward-all empties the queue while interception stays on.
test "701: forward-all empties the held queue" {
    const allocator = std.testing.allocator;
    const env = try HeldQueueTestEnv.init(allocator, .{
        .enabled = true,
        .queue_capacity = 8,
        .timeout_ns = null,
    });
    defer env.deinit();

    try env.hold(301, 9999, "GET", "fa1.test", "/a");
    try env.hold(302, 9999, "GET", "fa2.test", "/b");
    try env.hold(303, 9999, "POST", "fa3.test", "/c");

    const res = env.app.executeAction(.{ .id = .intercept_forward_all });
    try std.testing.expect(res == .ok);
    try std.testing.expectEqual(@as(usize, 0), env.ctrl.queue.len);
    try std.testing.expect(env.ctrl.enabled);

    const plain = try renderEnvPlain(env, allocator);
    defer allocator.free(plain);
    try std.testing.expect(std.mem.indexOf(u8, plain, "0 held") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain, "Interception is on — waiting for the first matching request.") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain, "Interception is off.") == null);
    try std.testing.expect(std.mem.indexOf(u8, plain, "fa1.test") == null);
    try std.testing.expect(std.mem.indexOf(u8, plain, "fa2.test") == null);
    try std.testing.expect(std.mem.indexOf(u8, plain, "fa3.test") == null);
}

// 701 §6.1 (5): dropping a held request never re-lists it.
test "701: drop removes the row from the queue" {
    const allocator = std.testing.allocator;
    const env = try HeldQueueTestEnv.init(allocator, .{
        .enabled = true,
        .queue_capacity = 4,
        .timeout_ns = null,
    });
    defer env.deinit();

    try env.hold(401, 9999, "GET", "dropped.test", "/drop");
    try env.hold(402, 9999, "GET", "kept.test", "/keep");

    const res = env.app.executeAction(.{ .id = .intercept_drop });
    try std.testing.expect(res == .ok);
    try env.drainRing();
    try std.testing.expectEqual(@as(usize, 1), env.ctrl.queue.len);

    const EventState = @import("../event/event.zig").EventState;
    var dropped_state: ?EventState = null;
    for (env.app.events.items) |ev| {
        if (ev.id == 401) dropped_state = ev.state;
    }
    try std.testing.expectEqual(EventState.dropped, dropped_state.?);

    const plain = try renderEnvPlain(env, allocator);
    defer allocator.free(plain);
    try std.testing.expect(std.mem.indexOf(u8, plain, "dropped.test") == null);
    try std.testing.expect(std.mem.indexOf(u8, plain, "kept.test") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain, "1 held") != null);
}

// 701 §6.1 (6): toggling interception off drains the queue and shows off state.
test "701: toggle-off drains the queue into the off empty state" {
    const allocator = std.testing.allocator;
    const env = try HeldQueueTestEnv.init(allocator, .{
        .enabled = true,
        .queue_capacity = 4,
        .timeout_ns = null,
    });
    defer env.deinit();

    try env.hold(501, 9999, "GET", "toggle1.test", "/a");
    try env.hold(502, 9999, "GET", "toggle2.test", "/b");

    const res = env.app.executeAction(.{ .id = .intercept_toggle });
    try std.testing.expect(res == .ok);
    try std.testing.expect(!env.ctrl.enabled);
    try std.testing.expectEqual(@as(usize, 0), env.ctrl.queue.len);

    const plain = try renderEnvPlain(env, allocator);
    defer allocator.free(plain);
    try std.testing.expect(std.mem.indexOf(u8, plain, "0 held") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain, "Interception is off.") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain, "Requests pass through without stopping.") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain, "Press /intercept to hold matching requests here.") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain, "toggle1.test") == null);
    try std.testing.expect(std.mem.indexOf(u8, plain, "toggle2.test") == null);
}

// 701 §6.1 (7): timeout sweep removes the expired row.
test "701: timeout sweep removes the held row" {
    const allocator = std.testing.allocator;
    const env = try HeldQueueTestEnv.init(allocator, .{
        .enabled = true,
        .queue_capacity = 4,
        .timeout_ns = null,
    });
    defer env.deinit();

    const conn_id = try env.connectClient();
    try env.holdWithDeadline(601, conn_id, "GET", "expired.test", "/timeout", 1_000);
    const before = try renderEnvPlain(env, allocator);
    defer allocator.free(before);
    try std.testing.expect(std.mem.indexOf(u8, before, "expired.test") != null);

    const swept = env.ctrl.sweepExpired(2_000, &env.listener, null, env.ring);
    try std.testing.expectEqual(@as(usize, 1), swept);
    try std.testing.expectEqual(@as(usize, 0), env.ctrl.queue.len);
    try env.drainRing();

    const EventState = @import("../event/event.zig").EventState;
    var state: ?EventState = null;
    for (env.app.events.items) |ev| {
        if (ev.id == 601) state = ev.state;
    }
    try std.testing.expectEqual(EventState.timed_out, state.?);

    const after = try renderEnvPlain(env, allocator);
    defer allocator.free(after);
    try std.testing.expect(std.mem.indexOf(u8, after, "0 held") != null);
    try std.testing.expect(std.mem.indexOf(u8, after, "Interception is on — waiting for the first matching request.") != null);
    try std.testing.expect(std.mem.indexOf(u8, after, "expired.test") == null);
}

// 701 §6.1 (8): queue overflow auto-resolves the oldest row.
test "701: overflow eviction removes the oldest row" {
    const allocator = std.testing.allocator;
    const env = try HeldQueueTestEnv.init(allocator, .{
        .enabled = true,
        .queue_capacity = 2,
        .timeout_ns = null,
    });
    defer env.deinit();

    try env.hold(701, 9999, "GET", "oldest.test", "/1");
    try env.hold(702, 9999, "GET", "middle.test", "/2");
    try env.hold(703, 9999, "GET", "newest.test", "/3");

    try std.testing.expectEqual(@as(usize, 2), env.ctrl.queue.len);
    try std.testing.expectEqual(@as(u64, 702), env.ctrl.queue.peek(0).?.request.exchange_id);
    try std.testing.expectEqual(@as(u64, 703), env.ctrl.queue.peek(1).?.request.exchange_id);

    const plain = try renderEnvPlain(env, allocator);
    defer allocator.free(plain);
    try std.testing.expect(std.mem.indexOf(u8, plain, "2 held") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain, "oldest.test") == null);
    try std.testing.expect(std.mem.indexOf(u8, plain, "middle.test") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain, "newest.test") != null);
}

// 701 §6.1 (9): shrinking the queue clamps the selected index.
test "701: selection clamps when the queue shrinks" {
    const allocator = std.testing.allocator;
    const env = try HeldQueueTestEnv.init(allocator, .{
        .enabled = true,
        .queue_capacity = 8,
        .timeout_ns = null,
    });
    defer env.deinit();

    try env.hold(801, 9999, "GET", "clamp1.test", "/1");
    try env.hold(802, 9999, "GET", "clamp2.test", "/2");
    try env.hold(803, 9999, "GET", "clamp3.test", "/3");
    env.ctrl.selected_queue_index = 2;

    const res_all = env.app.executeAction(.{ .id = .intercept_forward_all });
    try std.testing.expect(res_all == .ok);
    try std.testing.expectEqual(@as(usize, 0), env.ctrl.queue.len);
    try std.testing.expectEqual(@as(usize, 0), env.ctrl.selected_queue_index);

    try env.hold(811, 9999, "GET", "clamp4.test", "/4");
    try env.hold(812, 9999, "GET", "clamp5.test", "/5");
    env.ctrl.selected_queue_index = 1; // newest of two

    const res_fwd = env.app.executeAction(.{ .id = .intercept_forward });
    try std.testing.expect(res_fwd == .ok);
    try std.testing.expectEqual(@as(usize, 1), env.ctrl.queue.len);
    try std.testing.expectEqual(@as(usize, 0), env.ctrl.selected_queue_index);
    try std.testing.expectEqual(@as(u64, 811), env.ctrl.queue.peek(0).?.request.exchange_id);

    const plain = try renderEnvPlain(env, allocator);
    defer allocator.free(plain);
    try std.testing.expect(std.mem.indexOf(u8, plain, "1 held") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain, "clamp4.test") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain, "clamp5.test") == null);
}

// 701 §6.1 (10): f/d/a on an empty queue report the error, never open Fuzzer.
test "701: empty queue f d a report no intercepted request" {
    const allocator = std.testing.allocator;
    const env = try HeldQueueTestEnv.init(allocator, .{
        .enabled = true,
        .queue_capacity = 4,
        .timeout_ns = null,
    });
    defer env.deinit();

    var store = try @import("../session/store.zig").SessionStore.init(allocator, .{});
    defer store.deinit();
    env.app.session_store = &store;
    const ex_id = try store.insertRequest(null, 1, .http, "history.test", 80, "GET / HTTP/1.1\r\nHost: history.test\r\n\r\n");
    var captured = Event.init();
    captured.id = ex_id;
    captured.setMethod("GET");
    captured.setHost("history.test");
    captured.setPath("/");
    captured.status = 200;
    try env.app.upsertEvent(captured);

    env.app.focus_ring.set(.history);
    env.app.handleKey(.{ .key = .char, .ch = 'f' });
    try std.testing.expectEqual(@import("tab_bar.zig").Tab.proxy, env.app.active_tab);
    try std.testing.expectEqualStrings("No intercepted request", env.app.status_message.?);

    env.app.handleKey(.{ .key = .char, .ch = 'd' });
    try std.testing.expectEqualStrings("No intercepted request", env.app.status_message.?);

    env.app.handleKey(.{ .key = .char, .ch = 'a' });
    try std.testing.expectEqualStrings("No intercepted request", env.app.status_message.?);
    try std.testing.expectEqual(@import("tab_bar.zig").Tab.proxy, env.app.active_tab);
}

// 701 §6.1 (11): the response pane shows the explicit held empty state.
test "701: response pane shows held empty state without synthetic bytes" {
    const allocator = std.testing.allocator;
    const env = try HeldQueueTestEnv.init(allocator, .{
        .enabled = true,
        .queue_capacity = 4,
        .timeout_ns = null,
    });
    defer env.deinit();
    try env.hold(901, 9999, "GET", "pending.test", "/wait");

    const full = try renderEnvPlain(env, allocator);
    defer allocator.free(full);
    try std.testing.expect(std.mem.indexOf(u8, full, "3 RESPONSE") != null);
    try std.testing.expect(std.mem.indexOf(u8, full, "Held — no response yet. /forward to send it upstream.") != null);
    try std.testing.expect(std.mem.indexOf(u8, full, "HTTP/1.1 200") == null);
    try std.testing.expect(std.mem.indexOf(u8, full, "HTTP/1.1 502") == null);

    env.app.focus_ring.set(.response);
    const compact = try renderEnvPlainSize(env, allocator, 80, 24);
    defer allocator.free(compact);
    try std.testing.expect(std.mem.indexOf(u8, compact, "3 RESPONSE") != null);
    try std.testing.expect(std.mem.indexOf(u8, compact, "Held — no response yet. /forward to send it upstream.") != null);
    try std.testing.expect(std.mem.indexOf(u8, compact, "HTTP/1.1") == null);
}

// 701 §3.5/§3.6: queue keys, wrap-around selection, Enter, compact rendering.
test "701: queue keys and compact layout follow the held queue" {
    const allocator = std.testing.allocator;
    const env = try HeldQueueTestEnv.init(allocator, .{
        .enabled = true,
        .queue_capacity = 8,
        .timeout_ns = null,
    });
    defer env.deinit();
    try env.hold(1001, 9999, "GET", "first.test", "/first");
    try env.hold(1002, 9999, "POST", "second.test", "/second");

    env.app.focus_ring.set(.history);
    env.app.handleKey(.{ .key = .char, .ch = 'j' });
    try std.testing.expectEqual(@as(usize, 1), env.ctrl.selected_queue_index);
    env.app.handleKey(.{ .key = .char, .ch = 'j' });
    try std.testing.expectEqual(@as(usize, 0), env.ctrl.selected_queue_index);
    env.app.handleKey(.{ .key = .char, .ch = 'k' });
    try std.testing.expectEqual(@as(usize, 1), env.ctrl.selected_queue_index);
    env.app.handleKey(.{ .key = .char, .ch = 'n' });
    try std.testing.expectEqual(@as(usize, 0), env.ctrl.selected_queue_index);
    env.app.handleKey(.{ .key = .char, .ch = 'p' });
    try std.testing.expectEqual(@as(usize, 1), env.ctrl.selected_queue_index);
    env.app.handleKey(.{ .key = .char, .ch = 'g' });
    env.app.handleKey(.{ .key = .char, .ch = 'g' });
    try std.testing.expectEqual(@as(usize, 0), env.ctrl.selected_queue_index);
    env.app.handleKey(.{ .key = .char, .ch = 'G' });
    try std.testing.expectEqual(@as(usize, 1), env.ctrl.selected_queue_index);

    // Compact queue list: same count/header/empty-state contract.
    const list = try renderEnvPlainSize(env, allocator, 80, 24);
    defer allocator.free(list);
    try std.testing.expect(std.mem.indexOf(u8, list, "1 INTERCEPT") != null);
    try std.testing.expect(std.mem.indexOf(u8, list, "2 held") != null);
    try std.testing.expect(std.mem.indexOf(u8, list, "first.test") != null);
    try std.testing.expect(std.mem.indexOf(u8, list, "second.test") != null);

    // Enter focuses the Request pane; compact request follows the selection.
    env.app.handleKey(.{ .key = .enter });
    try std.testing.expectEqual(@import("pane.zig").PaneType.request, env.app.focus_ring.active());
    const req_plain = try renderEnvPlainSize(env, allocator, 80, 24);
    defer allocator.free(req_plain);
    try std.testing.expect(std.mem.indexOf(u8, req_plain, "second.test") != null);
    try std.testing.expect(std.mem.indexOf(u8, req_plain, "/second") != null);
    try std.testing.expect(std.mem.indexOf(u8, req_plain, "first.test") == null);

    // Compact empty state matches the full layout strings.
    env.ctrl.selected_queue_index = 0;
    const sentinel = env.ctrl.queue.removeByExchangeId(1001).?;
    var removed_a = sentinel;
    removed_a.deinit();
    const removed_b = env.ctrl.queue.removeByExchangeId(1002).?;
    var mut_b = removed_b;
    mut_b.deinit();
    env.app.focus_ring.set(.history);
    const empty = try renderEnvPlainSize(env, allocator, 80, 24);
    defer allocator.free(empty);
    try std.testing.expect(std.mem.indexOf(u8, empty, "0 held") != null);
    try std.testing.expect(std.mem.indexOf(u8, empty, "Interception is on — waiting for the first matching request.") != null);
}

// 701 §3.3: a client disconnect releases the held entry from the queue.
test "701: client disconnect removes the held row" {
    const allocator = std.testing.allocator;
    const env = try HeldQueueTestEnv.init(allocator, .{
        .enabled = true,
        .queue_capacity = 4,
        .timeout_ns = null,
    });
    defer env.deinit();

    const Bridge = held_test_controller.DisconnectBridge(HeldQueueTestEnv.Ring);
    var bridge = Bridge{
        .controller = &env.ctrl,
        .listener = &env.listener,
        .session_store = null,
        .event_ring = env.ring,
    };
    env.listener.held_disconnect_cb = &Bridge.onDisconnect;
    env.listener.held_disconnect_ctx = &bridge;

    const conn_id = try env.connectClient();
    try env.hold(1101, conn_id, "GET", "disconnect.test", "/gone");
    const before = try renderEnvPlain(env, allocator);
    defer allocator.free(before);
    try std.testing.expect(std.mem.indexOf(u8, before, "disconnect.test") != null);

    env.closeLastClient();
    var tries: usize = 0;
    while (tries < 100 and env.ctrl.queue.len > 0) : (tries += 1) {
        _ = try env.listener.tick(10);
    }
    try std.testing.expectEqual(@as(usize, 0), env.ctrl.queue.len);
    try env.drainRing();

    const EventState = @import("../event/event.zig").EventState;
    var state: ?EventState = null;
    for (env.app.events.items) |ev| {
        if (ev.id == 1101) state = ev.state;
    }
    try std.testing.expectEqual(EventState.failed, state.?);

    const after = try renderEnvPlain(env, allocator);
    defer allocator.free(after);
    try std.testing.expect(std.mem.indexOf(u8, after, "0 held") != null);
    try std.testing.expect(std.mem.indexOf(u8, after, "disconnect.test") == null);
}

// =============================================================================
// 702: Proxy capture history behind /history
// =============================================================================

test "702: /history toggles Proxy list mode and survives tab switches" {
    const allocator = std.testing.allocator;
    var app = try App.init(allocator, 8080);
    defer app.deinit();
    var store = try @import("../session/store.zig").SessionStore.init(allocator, .{});
    defer store.deinit();
    app.session_store = &store;

    try std.testing.expectEqual(@import("app.zig").ProxyListMode.queue, app.proxy_list_mode);
    try addCompletedExchange(&app, &store, 301, "GET", "alpha.test", "/a", 200, 5);
    try addCompletedExchange(&app, &store, 302, "POST", "beta.test", "/b", 401, 7);

    // Default queue list does not list captured exchanges.
    const queue_plain = try renderAppPlainSize(&app, allocator, 160, 40);
    defer allocator.free(queue_plain);
    try std.testing.expect(std.mem.indexOf(u8, queue_plain, "1 INTERCEPT") != null);
    try std.testing.expect(std.mem.indexOf(u8, queue_plain, "alpha.test") == null);

    // /history through the dock flips to history with a status naming it.
    app.handleKey(.{ .key = .char, .ch = '/' });
    for ("history") |ch| app.handleKey(.{ .key = .char, .ch = ch });
    app.handleKey(.{ .key = .enter });
    try std.testing.expectEqual(@import("app.zig").ProxyListMode.history, app.proxy_list_mode);
    try std.testing.expectEqualStrings("Proxy history — 2 events", app.status_message.?);

    const hist_plain = try renderAppPlainSize(&app, allocator, 160, 40);
    defer allocator.free(hist_plain);
    try std.testing.expect(std.mem.indexOf(u8, hist_plain, "1 HISTORY") != null);
    try std.testing.expect(std.mem.indexOf(u8, hist_plain, "2 events") != null);
    try std.testing.expect(std.mem.indexOf(u8, hist_plain, "alpha.test") != null);
    try std.testing.expect(std.mem.indexOf(u8, hist_plain, "beta.test") != null);

    const compact_hist = try renderAppPlainSize(&app, allocator, 80, 24);
    defer allocator.free(compact_hist);
    try std.testing.expect(std.mem.indexOf(u8, compact_hist, "1 HISTORY") != null);
    try std.testing.expect(std.mem.indexOf(u8, compact_hist, "2 events") != null);
    try std.testing.expect(std.mem.indexOf(u8, compact_hist, "alpha.test") != null);

    // Mode persists across workspace switches.
    app.setActiveTab(.repeater);
    app.setActiveTab(.proxy);
    try std.testing.expectEqual(@import("app.zig").ProxyListMode.history, app.proxy_list_mode);

    // /history toggles back to the queue and reports the held count.
    app.handleKey(.{ .key = .char, .ch = '/' });
    for ("history") |ch| app.handleKey(.{ .key = .char, .ch = ch });
    app.handleKey(.{ .key = .enter });
    try std.testing.expectEqual(@import("app.zig").ProxyListMode.queue, app.proxy_list_mode);
    try std.testing.expectEqualStrings("Intercept queue — 0 held", app.status_message.?);
}

test "702: completed traffic appears only after /history" {
    const allocator = std.testing.allocator;
    const env = try HeldQueueTestEnv.init(allocator, .{
        .enabled = true,
        .queue_capacity = 8,
        .timeout_ns = null,
    });
    defer env.deinit();
    var store = try @import("../session/store.zig").SessionStore.init(allocator, .{});
    defer store.deinit();
    env.app.session_store = &store;

    const c1 = try env.connectClient();
    const c2 = try env.connectClient();
    try env.hold(701, c1, "GET", "done1.test", "/one");
    try env.hold(702, c2, "POST", "done2.test", "/two");

    const queued = try renderEnvPlain(env, allocator);
    defer allocator.free(queued);
    try std.testing.expect(std.mem.indexOf(u8, queued, "2 held") != null);
    try std.testing.expect(std.mem.indexOf(u8, queued, "done1.test") != null);

    try std.testing.expect(env.app.executeAction(.{ .id = .intercept_forward }) == .ok);
    try std.testing.expect(env.app.executeAction(.{ .id = .intercept_forward }) == .ok);
    try env.drainRing();
    try std.testing.expectEqual(@as(usize, 0), env.ctrl.queue.len);

    const empty = try renderEnvPlain(env, allocator);
    defer allocator.free(empty);
    try std.testing.expect(std.mem.indexOf(u8, empty, "0 held") != null);
    try std.testing.expect(std.mem.indexOf(u8, empty, "Interception is on — waiting for the first matching request.") != null);
    try std.testing.expect(std.mem.indexOf(u8, empty, "done1.test") == null);
    try std.testing.expect(std.mem.indexOf(u8, empty, "done2.test") == null);

    const res = env.app.executeAction(.{ .id = .proxy_history });
    try std.testing.expect(res == .ok);
    const hist = try renderEnvPlain(env, allocator);
    defer allocator.free(hist);
    try std.testing.expect(std.mem.indexOf(u8, hist, "1 HISTORY") != null);
    try std.testing.expect(std.mem.indexOf(u8, hist, "2 events") != null);
    try std.testing.expect(std.mem.indexOf(u8, hist, "done1.test") != null);
    try std.testing.expect(std.mem.indexOf(u8, hist, "done2.test") != null);
}

test "702: history selection drives the detail panes" {
    const allocator = std.testing.allocator;
    var app = try App.init(allocator, 8080);
    defer app.deinit();
    var store = try @import("../session/store.zig").SessionStore.init(allocator, .{});
    defer store.deinit();
    app.session_store = &store;

    try addCompletedExchange(&app, &store, 401, "GET", "alpha.test", "/alpha", 200, 5);
    try addCompletedExchange(&app, &store, 402, "POST", "beta.test", "/beta", 401, 9);
    app.proxy_list_mode = .history;
    app.selected_index = 0;
    app.reloadProxySelectedExchange();

    const plain = try renderAppPlainSize(&app, allocator, 160, 40);
    defer allocator.free(plain);
    try std.testing.expect(std.mem.indexOf(u8, plain, "/alpha") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain, "Host: alpha.test") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain, "HTTP/1.1 200") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain, "HTTP/1.1 401") == null);

    app.handleKey(.{ .key = .char, .ch = 'j' });
    try std.testing.expectEqual(@as(usize, 1), app.selected_index);
    const plain2 = try renderAppPlainSize(&app, allocator, 160, 40);
    defer allocator.free(plain2);
    try std.testing.expect(std.mem.indexOf(u8, plain2, "/beta") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain2, "Host: beta.test") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain2, "HTTP/1.1 401") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain2, "HTTP/1.1 200") == null);
}

test "702: f clones in history mode and reports empty queue in queue mode" {
    const allocator = std.testing.allocator;
    const env = try HeldQueueTestEnv.init(allocator, .{
        .enabled = false,
        .queue_capacity = 4,
        .timeout_ns = null,
    });
    defer env.deinit();
    var store = try @import("../session/store.zig").SessionStore.init(allocator, .{});
    defer store.deinit();
    env.app.session_store = &store;

    try addCompletedExchange(&env.app, &store, 501, "GET", "fuzz.test", "/fuzz", 200, 3);
    env.app.proxy_list_mode = .history;
    env.app.focus_ring.set(.history);
    // History clone-to-Fuzzer moved to Shift+F; plain f is forward-only.
    env.app.handleKey(.{ .key = .char, .ch = 'f' });
    try std.testing.expectEqual(@import("tab_bar.zig").Tab.proxy, env.app.active_tab);
    try std.testing.expectEqualStrings("No intercepted request", env.app.status_message.?);
    env.app.handleKey(.{ .key = .char, .ch = 'F' });
    try std.testing.expectEqual(@import("tab_bar.zig").Tab.fuzzer, env.app.active_tab);
    try std.testing.expectEqual(@as(?u64, 501), env.app.fuzzer_controller.?.model.source_exchange_id);
    try std.testing.expectEqualStrings("Cloned to Fuzzer", env.app.status_message.?);

    // Queue-mode f with an empty queue must never open the Fuzzer.
    env.app.setActiveTab(.proxy);
    env.app.proxy_list_mode = .queue;
    env.app.focus_ring.set(.history);
    env.app.status_message = null;
    env.app.handleKey(.{ .key = .char, .ch = 'f' });
    try std.testing.expectEqual(@import("tab_bar.zig").Tab.proxy, env.app.active_tab);
    try std.testing.expectEqualStrings("No intercepted request", env.app.status_message.?);
}

test "702: r clones the selected history exchange to Repeater" {
    const allocator = std.testing.allocator;
    const env = try HeldQueueTestEnv.init(allocator, .{
        .enabled = false,
        .queue_capacity = 4,
        .timeout_ns = null,
    });
    defer env.deinit();
    var store = try @import("../session/store.zig").SessionStore.init(allocator, .{});
    defer store.deinit();
    env.app.session_store = &store;

    try addCompletedExchange(&env.app, &store, 601, "GET", "replay.test", "/rep", 201, 4);
    env.app.proxy_list_mode = .history;
    env.app.focus_ring.set(.history);
    env.app.handleKey(.{ .key = .char, .ch = 'r' });

    try std.testing.expectEqual(@import("tab_bar.zig").Tab.repeater, env.app.active_tab);
    const mgr = env.app.repeater_manager.?;
    try std.testing.expectEqual(@as(usize, 2), mgr.tabs.items.len);
    const tab = mgr.getSelectedTab().?;
    try std.testing.expectEqual(@as(?u64, 601), tab.source_exchange_id);
    const bytes = try tab.editor.document.buffer.toOwnedSlice(allocator);
    defer allocator.free(bytes);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "/rep") != null);
}

test "702: new held request auto-returns history view to the queue" {
    const allocator = std.testing.allocator;
    const env = try HeldQueueTestEnv.init(allocator, .{
        .enabled = true,
        .queue_capacity = 8,
        .timeout_ns = null,
    });
    defer env.deinit();

    env.app.proxy_list_mode = .history;
    try env.hold(711, 9999, "GET", "first.pop.test", "/first");
    try std.testing.expectEqual(@import("app.zig").ProxyListMode.queue, env.app.proxy_list_mode);
    try std.testing.expectEqual(@as(usize, 0), env.ctrl.selected_queue_index);

    env.app.proxy_list_mode = .history;
    try env.hold(712, 9999, "GET", "second.pop.test", "/second");
    try std.testing.expectEqual(@import("app.zig").ProxyListMode.queue, env.app.proxy_list_mode);
    try std.testing.expectEqual(@as(usize, 1), env.ctrl.selected_queue_index);

    // Holding while another workspace is active sets the mode without stealing focus.
    env.app.proxy_list_mode = .history;
    env.app.setActiveTab(.repeater);
    try env.hold(713, 9999, "GET", "third.pop.test", "/third");
    try std.testing.expectEqual(@import("tab_bar.zig").Tab.repeater, env.app.active_tab);
    try std.testing.expectEqual(@import("app.zig").ProxyListMode.queue, env.app.proxy_list_mode);
    try std.testing.expectEqual(@as(usize, 2), env.ctrl.selected_queue_index);

    env.app.setActiveTab(.proxy);
    const plain = try renderEnvPlain(env, allocator);
    defer allocator.free(plain);
    try std.testing.expect(std.mem.indexOf(u8, plain, "3 held") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain, "first.pop.test") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain, "third.pop.test") != null);
}

test "702: :clear empties history only and leaves the held queue intact" {
    const allocator = std.testing.allocator;
    const env = try HeldQueueTestEnv.init(allocator, .{
        .enabled = true,
        .queue_capacity = 4,
        .timeout_ns = null,
    });
    defer env.deinit();
    var store = try @import("../session/store.zig").SessionStore.init(allocator, .{});
    defer store.deinit();
    env.app.session_store = &store;

    try addCompletedExchange(&env.app, &store, 801, "GET", "clear.test", "/clear", 200, 2);
    env.app.proxy_list_mode = .history;
    const before = try renderEnvPlain(env, allocator);
    defer allocator.free(before);
    try std.testing.expect(std.mem.indexOf(u8, before, "1 events") != null);
    try std.testing.expect(std.mem.indexOf(u8, before, "clear.test") != null);

    env.app.handleKey(.{ .key = .char, .ch = ':' });
    for ("clear") |ch| env.app.handleKey(.{ .key = .char, .ch = ch });
    env.app.handleKey(.{ .key = .enter });
    try std.testing.expect(env.app.confirmation_modal != null);
    env.app.handleKey(.{ .key = .char, .ch = 'y' });
    try std.testing.expectEqual(@as(usize, 0), env.app.events.items.len);
    try std.testing.expectEqual(@as(usize, 0), store.len);
    try std.testing.expectEqual(@import("app.zig").ProxyListMode.history, env.app.proxy_list_mode);

    const cleared = try renderEnvPlain(env, allocator);
    defer allocator.free(cleared);
    try std.testing.expect(std.mem.indexOf(u8, cleared, "1 HISTORY") != null);
    try std.testing.expect(std.mem.indexOf(u8, cleared, "0 events") != null);
    try std.testing.expect(std.mem.indexOf(u8, cleared, "No captured traffic yet.") != null);
    try std.testing.expect(std.mem.indexOf(u8, cleared, "clear.test") == null);

    // Queue mode keeps live held requests even when :clear empties history.
    env.app.proxy_list_mode = .queue;
    try env.hold(802, 9999, "GET", "live.queue.test", "/live");
    try std.testing.expectEqual(@as(usize, 1), env.ctrl.queue.len);
    env.app.handleKey(.{ .key = .char, .ch = ':' });
    for ("clear") |ch| env.app.handleKey(.{ .key = .char, .ch = ch });
    env.app.handleKey(.{ .key = .enter });
    env.app.handleKey(.{ .key = .char, .ch = 'y' });
    try std.testing.expectEqual(@as(usize, 0), env.app.events.items.len);
    try std.testing.expectEqual(@as(usize, 1), env.ctrl.queue.len);
    const live = try renderEnvPlain(env, allocator);
    defer allocator.free(live);
    try std.testing.expect(std.mem.indexOf(u8, live, "1 held") != null);
    try std.testing.expect(std.mem.indexOf(u8, live, "live.queue.test") != null);
}

test "702: /intercept toggle keeps history mode" {
    const allocator = std.testing.allocator;
    const env = try HeldQueueTestEnv.init(allocator, .{
        .enabled = true,
        .queue_capacity = 4,
        .timeout_ns = null,
    });
    defer env.deinit();

    try std.testing.expect(env.app.executeAction(.{ .id = .proxy_history }) == .ok);
    try std.testing.expectEqual(@import("app.zig").ProxyListMode.history, env.app.proxy_list_mode);
    try std.testing.expect(env.app.executeAction(.{ .id = .intercept_toggle }) == .ok);
    try std.testing.expect(!env.ctrl.enabled);
    try std.testing.expectEqual(@import("app.zig").ProxyListMode.history, env.app.proxy_list_mode);

    const plain = try renderEnvPlain(env, allocator);
    defer allocator.free(plain);
    try std.testing.expect(std.mem.indexOf(u8, plain, "1 HISTORY") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain, "0 events") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain, "No captured traffic yet.") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain, "1 INTERCEPT") == null);
}

// =============================================================================
// 703: /edit lifecycle bound to the selected held request
// =============================================================================

fn openHeldEditor(env: *HeldQueueTestEnv) !void {
    env.app.focus_ring.set(.history);
    env.app.handleKey(.{ .key = .char, .ch = 'e' });
    try std.testing.expectEqual(@import("vim.zig").Mode.insert, env.app.mode);
    try std.testing.expectEqual(@import("pane.zig").PaneType.request, env.app.focus_ring.active());
    try std.testing.expect(env.app.getActiveEditor() != null);
    try std.testing.expectEqual(@as(usize, 1), env.app.held_editors.count());
}

fn sendDockCommand(app: *App, text: []const u8) void {
    app.handleKey(.{ .key = .char, .ch = text[0] });
    for (text[1..]) |ch| app.handleKey(.{ .key = .char, .ch = ch });
    app.handleKey(.{ .key = .enter });
}

test "703: editor binding follows the held queue selection" {
    const allocator = std.testing.allocator;
    const env = try HeldQueueTestEnv.init(allocator, .{
        .enabled = true,
        .queue_capacity = 4,
        .timeout_ns = null,
    });
    defer env.deinit();

    try env.hold(1001, 9999, "GET", "first.binding.test", "/first");
    try env.hold(1002, 9999, "GET", "second.binding.test", "/second");
    try openHeldEditor(env);

    env.app.handleKey(.{ .key = .char, .ch = 'X' });
    env.app.handleKey(.{ .key = .escape });
    try std.testing.expectEqual(@import("vim.zig").Mode.intercept, env.app.mode);
    try std.testing.expectEqual(@import("pane.zig").PaneType.request, env.app.focus_ring.active());

    env.app.handleKey(.{ .key = .char, .ch = 'n' });
    try std.testing.expectEqual(@as(usize, 1), env.ctrl.selected_queue_index);
    try std.testing.expect(env.app.getActiveEditor() == null);
    try std.testing.expectEqual(@as(usize, 1), env.app.held_editors.count());

    const second_frame = try renderEnvPlain(env, allocator);
    defer allocator.free(second_frame);
    try std.testing.expect(std.mem.indexOf(u8, second_frame, "Editable ·") == null);
    try std.testing.expect(std.mem.indexOf(u8, second_frame, "/second") != null);
    try std.testing.expect(std.mem.indexOf(u8, second_frame, "XGET /first") == null);

    env.app.handleKey(.{ .key = .char, .ch = 'p' });
    try std.testing.expectEqual(@as(usize, 0), env.ctrl.selected_queue_index);
    const ed = env.app.getActiveEditor() orelse return error.TestUnexpectedResult;
    const bytes = try ed.document.buffer.toOwnedSlice(allocator);
    defer allocator.free(bytes);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "XGET /first") != null);
    try std.testing.expectEqual(@as(usize, 1), env.app.held_editors.count());

    const first_frame = try renderEnvPlain(env, allocator);
    defer allocator.free(first_frame);
    try std.testing.expect(std.mem.indexOf(u8, first_frame, "Editable · Modified") != null);
    try std.testing.expect(std.mem.indexOf(u8, first_frame, "XGET /first") != null);
}

test "703: forwarding the only held request leaves no pinned editor" {
    const allocator = std.testing.allocator;
    const env = try HeldQueueTestEnv.init(allocator, .{
        .enabled = true,
        .queue_capacity = 4,
        .timeout_ns = null,
    });
    defer env.deinit();

    try env.hold(1011, 9999, "GET", "pin.test", "/pin");
    try openHeldEditor(env);
    try std.testing.expect(env.app.executeAction(.{ .id = .intercept_forward }) == .ok);
    try std.testing.expectEqual(@as(usize, 0), env.ctrl.queue.len);
    try std.testing.expectEqual(@as(usize, 0), env.app.held_editors.count());
    try std.testing.expect(env.app.getActiveEditor() == null);
    try std.testing.expectEqual(@import("vim.zig").Mode.normal, env.app.mode);

    const plain = try renderEnvPlain(env, allocator);
    defer allocator.free(plain);
    try std.testing.expect(std.mem.indexOf(u8, plain, "0 held") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain, "Interception is on — waiting for the first matching request.") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain, "Editable ·") == null);
}

test "703: Esc ladder moves Insert to Review to List" {
    const allocator = std.testing.allocator;
    const env = try HeldQueueTestEnv.init(allocator, .{
        .enabled = true,
        .queue_capacity = 4,
        .timeout_ns = null,
    });
    defer env.deinit();

    try env.hold(1021, 9999, "GET", "ladder.test", "/ladder");
    try openHeldEditor(env);
    try std.testing.expectEqual(@import("vim.zig").Mode.insert, env.app.mode);
    try std.testing.expectEqual(@import("pane.zig").PaneType.request, env.app.focus_ring.active());

    env.app.handleKey(.{ .key = .escape });
    try std.testing.expectEqual(@import("vim.zig").Mode.intercept, env.app.mode);
    try std.testing.expectEqual(@import("pane.zig").PaneType.request, env.app.focus_ring.active());
    try std.testing.expectEqual(@as(usize, 1), env.app.held_editors.count());

    env.app.handleKey(.{ .key = .escape });
    try std.testing.expectEqual(@import("vim.zig").Mode.intercept, env.app.mode);
    try std.testing.expectEqual(@import("pane.zig").PaneType.history, env.app.focus_ring.active());
    try std.testing.expectEqualStrings("Back to the intercept queue", env.app.status_message.?);
    try std.testing.expectEqual(@as(usize, 1), env.app.held_editors.count());
    try std.testing.expect(env.app.getActiveEditor() != null);
}

test "703: edits survive Review, List, and re-entering Edit" {
    const allocator = std.testing.allocator;
    const env = try HeldQueueTestEnv.init(allocator, .{
        .enabled = true,
        .queue_capacity = 4,
        .timeout_ns = null,
    });
    defer env.deinit();

    try env.hold(1031, 9999, "GET", "preserve.test", "/preserve");
    try openHeldEditor(env);
    env.app.handleKey(.{ .key = .char, .ch = 'A' });
    env.app.handleKey(.{ .key = .char, .ch = 'B' });
    env.app.handleKey(.{ .key = .char, .ch = 'C' });

    env.app.handleKey(.{ .key = .escape });
    env.app.handleKey(.{ .key = .escape });
    try std.testing.expectEqual(@import("pane.zig").PaneType.history, env.app.focus_ring.active());

    const ed = env.app.getActiveEditor() orelse return error.TestUnexpectedResult;
    const before = try ed.document.buffer.toOwnedSlice(allocator);
    defer allocator.free(before);
    try std.testing.expect(std.mem.indexOf(u8, before, "ABCGET /preserve") != null);

    env.app.handleKey(.{ .key = .enter });
    try std.testing.expectEqual(@import("pane.zig").PaneType.request, env.app.focus_ring.active());
    const review = try renderEnvPlain(env, allocator);
    defer allocator.free(review);
    try std.testing.expect(std.mem.indexOf(u8, review, "Editable · Modified") != null);
    try std.testing.expect(std.mem.indexOf(u8, review, "ABCGET /preserve") != null);

    sendDockCommand(&env.app, "/edit");
    try std.testing.expectEqual(@import("vim.zig").Mode.insert, env.app.mode);
    try std.testing.expectEqual(@as(usize, 1), env.app.held_editors.count());
    const ed2 = env.app.getActiveEditor() orelse return error.TestUnexpectedResult;
    const after = try ed2.document.buffer.toOwnedSlice(allocator);
    defer allocator.free(after);
    try std.testing.expect(std.mem.indexOf(u8, after, "ABCGET /preserve") != null);
}

test "703: /edit reset restores original bytes and reports diagnostics" {
    const allocator = std.testing.allocator;
    const env = try HeldQueueTestEnv.init(allocator, .{
        .enabled = true,
        .queue_capacity = 4,
        .timeout_ns = null,
    });
    defer env.deinit();

    try env.hold(1041, 9999, "GET", "reset.test", "/reset");
    try openHeldEditor(env);
    env.app.handleKey(.{ .key = .char, .ch = 'Z' });
    env.app.handleKey(.{ .key = .escape });
    try std.testing.expectEqual(@import("vim.zig").Mode.intercept, env.app.mode);
    try std.testing.expectEqual(@import("pane.zig").PaneType.request, env.app.focus_ring.active());

    const modified = try renderEnvPlain(env, allocator);
    defer allocator.free(modified);
    try std.testing.expect(std.mem.indexOf(u8, modified, "Editable · Modified") != null);
    try std.testing.expect(std.mem.indexOf(u8, modified, "ZGET /reset") != null);

    const reset_res = env.app.executeAction(.{ .id = .intercept_edit_reset });
    try std.testing.expect(reset_res == .ok);
    try std.testing.expectEqualStrings("Edits reset", reset_res.ok);
    try std.testing.expectEqual(@as(usize, 0), env.app.held_editors.count());
    try std.testing.expect(env.app.getActiveEditor() == null);
    try std.testing.expectEqual(@import("vim.zig").Mode.intercept, env.app.mode);
    try std.testing.expectEqual(@import("pane.zig").PaneType.request, env.app.focus_ring.active());

    const after_reset = try renderEnvPlain(env, allocator);
    defer allocator.free(after_reset);
    try std.testing.expect(std.mem.indexOf(u8, after_reset, "Editable ·") == null);
    try std.testing.expect(std.mem.indexOf(u8, after_reset, "ZGET /reset") == null);

    sendDockCommand(&env.app, "/edit reset");
    try std.testing.expectEqualStrings("Nothing to reset", env.app.status_message.?);

    sendDockCommand(&env.app, "/edit");
    try std.testing.expectEqual(@import("vim.zig").Mode.insert, env.app.mode);
    try std.testing.expectEqual(@as(usize, 1), env.app.held_editors.count());
    const ed = env.app.getActiveEditor() orelse return error.TestUnexpectedResult;
    const bytes = try ed.document.buffer.toOwnedSlice(allocator);
    defer allocator.free(bytes);
    try std.testing.expectEqualStrings("GET /reset HTTP/1.1\r\nHost: reset.test\r\n\r\n", bytes);
    const raw_frame = try renderEnvPlain(env, allocator);
    defer allocator.free(raw_frame);
    try std.testing.expect(std.mem.indexOf(u8, raw_frame, "Editable · Raw") != null);

    // Unknown argument is a dock error, not a silent no-op.
    env.app.handleKey(.{ .key = .escape });
    sendDockCommand(&env.app, "/edit bogus");
    try std.testing.expectEqualStrings("/edit [reset]", env.app.status_message.?);
    env.app.handleKey(.{ .key = .escape });

    const empty = try HeldQueueTestEnv.init(allocator, .{
        .enabled = true,
        .queue_capacity = 4,
        .timeout_ns = null,
    });
    defer empty.deinit();
    const res = empty.app.executeAction(.{ .id = .intercept_edit_reset });
    try std.testing.expect(res == .err);
    try std.testing.expectEqualStrings("No intercepted request", res.err.message);
}

test "703: forward sends the editor buffer and removes editor and row" {
    const allocator = std.testing.allocator;
    const env = try HeldQueueTestEnv.init(allocator, .{
        .enabled = true,
        .queue_capacity = 4,
        .timeout_ns = null,
    });
    defer env.deinit();
    var store = try @import("../session/store.zig").SessionStore.init(allocator, .{});
    defer store.deinit();
    env.app.session_store = &store;

    const conn_id = try env.connectClient();
    try env.hold(1051, conn_id, "GET", "forward-edit.test", "/edit");
    try openHeldEditor(env);

    const ed = env.app.getActiveEditor() orelse return error.TestUnexpectedResult;
    const original_len = ed.document.buffer.len();
    try ed.document.buffer.setCursor(original_len - 2);
    try ed.document.buffer.insert("X-Edited: yes\r\n");
    ed.dirty = true;

    try std.testing.expect(env.app.executeAction(.{ .id = .intercept_forward }) == .ok);
    try std.testing.expectEqual(@as(usize, 0), env.ctrl.queue.len);
    try std.testing.expectEqual(@as(usize, 0), env.app.held_editors.count());
    try std.testing.expect(env.app.getActiveEditor() == null);
    try env.drainRing();
    const ex = store.get(1051) orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.indexOf(u8, ex.request_raw, "X-Edited: yes") != null);
}

test "703: forward, drop, forward-all, timeout, overflow, and toggle clear editors" {
    const allocator = std.testing.allocator;
    const env = try HeldQueueTestEnv.init(allocator, .{
        .enabled = true,
        .queue_capacity = 4,
        .timeout_ns = null,
    });
    defer env.deinit();

    // Forward.
    try env.hold(1101, 9999, "GET", "forward-clear.test", "/forward");
    try openHeldEditor(env);
    try std.testing.expect(env.app.executeAction(.{ .id = .intercept_forward }) == .ok);
    try std.testing.expectEqual(@as(usize, 0), env.ctrl.queue.len);
    try std.testing.expectEqual(@as(usize, 0), env.app.held_editors.count());
    try std.testing.expect(env.app.getActiveEditor() == null);

    // Drop.
    try env.hold(1102, 9999, "GET", "drop-clear.test", "/drop");
    try openHeldEditor(env);
    try std.testing.expect(env.app.executeAction(.{ .id = .intercept_drop }) == .ok);
    try std.testing.expectEqual(@as(usize, 0), env.ctrl.queue.len);
    try std.testing.expectEqual(@as(usize, 0), env.app.held_editors.count());
    try std.testing.expect(env.app.getActiveEditor() == null);

    // Forward-all.
    try env.hold(1103, 9999, "GET", "forward-all-a.test", "/a");
    try env.hold(1104, 9999, "GET", "forward-all-b.test", "/b");
    try openHeldEditor(env);
    try std.testing.expect(env.app.executeAction(.{ .id = .intercept_forward_all }) == .ok);
    try std.testing.expectEqual(@as(usize, 0), env.ctrl.queue.len);
    try std.testing.expectEqual(@as(usize, 0), env.app.held_editors.count());
    try std.testing.expect(env.app.getActiveEditor() == null);

    // Timeout sweep.
    try env.holdWithDeadline(1105, 9999, "GET", "timeout-edit.test", "/timeout", 1_000);
    try openHeldEditor(env);
    const swept = env.ctrl.sweepExpired(2_000, &env.listener, null, env.ring);
    try std.testing.expectEqual(@as(usize, 1), swept);
    try std.testing.expectEqual(@as(usize, 0), env.ctrl.queue.len);
    try std.testing.expectEqual(@as(usize, 0), env.app.held_editors.count());
    try std.testing.expect(env.app.getActiveEditor() == null);
    try env.drainRing();
    env.app.tick();

    // Toggle off clears the queue and its editor.
    try env.hold(1106, 9999, "GET", "toggle-edit.test", "/toggle");
    try openHeldEditor(env);
    try std.testing.expect(env.app.executeAction(.{ .id = .intercept_toggle }) == .ok);
    try std.testing.expect(!env.ctrl.enabled);
    try std.testing.expectEqual(@as(usize, 0), env.ctrl.queue.len);
    try std.testing.expectEqual(@as(usize, 0), env.app.held_editors.count());
    try std.testing.expect(env.app.getActiveEditor() == null);

    // Overflow eviction.
    const small = try HeldQueueTestEnv.init(allocator, .{
        .enabled = true,
        .queue_capacity = 2,
        .timeout_ns = null,
    });
    defer small.deinit();
    try small.hold(1201, 9999, "GET", "oldest-edit.test", "/oldest");
    try openHeldEditor(small);
    try small.hold(1202, 9999, "GET", "middle-edit.test", "/middle");
    try small.hold(1203, 9999, "GET", "newest-edit.test", "/newest");
    try std.testing.expectEqual(@as(usize, 2), small.ctrl.queue.len);
    try std.testing.expectEqual(@as(usize, 0), small.app.held_editors.count());
    try std.testing.expect(small.app.getActiveEditor() == null);
}

test "703: selection without an editor renders no editable badge" {
    const allocator = std.testing.allocator;
    const env = try HeldQueueTestEnv.init(allocator, .{
        .enabled = true,
        .queue_capacity = 4,
        .timeout_ns = null,
    });
    defer env.deinit();

    try env.hold(1301, 9999, "GET", "edit-one.test", "/one");
    try env.hold(1302, 9999, "GET", "edit-two.test", "/two");
    try openHeldEditor(env);
    env.app.handleKey(.{ .key = .escape });
    env.app.handleKey(.{ .key = .char, .ch = 'n' });
    try std.testing.expectEqual(@as(usize, 1), env.ctrl.selected_queue_index);
    try std.testing.expect(env.app.getActiveEditor() == null);

    const plain = try renderEnvPlain(env, allocator);
    defer allocator.free(plain);
    try std.testing.expect(std.mem.indexOf(u8, plain, "Editable ·") == null);
    try std.testing.expect(std.mem.indexOf(u8, plain, "/two") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain, "/one") == null);
}

test "703: intercept keys work while Review has focus" {
    const allocator = std.testing.allocator;
    {
        const env = try HeldQueueTestEnv.init(allocator, .{
            .enabled = true,
            .queue_capacity = 4,
            .timeout_ns = null,
        });
        defer env.deinit();
        try env.hold(1401, 9999, "GET", "review-x.test", "/x");
        try openHeldEditor(env);
        env.app.handleKey(.{ .key = .escape });
        try std.testing.expectEqual(@import("pane.zig").PaneType.request, env.app.focus_ring.active());
        env.app.handleKey(.{ .key = .char, .ch = 'x' });
        try std.testing.expect(!env.ctrl.enabled);
        try std.testing.expectEqual(@as(usize, 0), env.ctrl.queue.len);
        try std.testing.expectEqual(@as(usize, 0), env.app.held_editors.count());
    }
    {
        const env = try HeldQueueTestEnv.init(allocator, .{
            .enabled = true,
            .queue_capacity = 4,
            .timeout_ns = null,
        });
        defer env.deinit();
        const conn_id = try env.connectClient();
        try env.hold(1402, conn_id, "GET", "review-f.test", "/f");
        try openHeldEditor(env);
        env.app.handleKey(.{ .key = .escape });
        try std.testing.expectEqual(@import("pane.zig").PaneType.request, env.app.focus_ring.active());
        env.app.handleKey(.{ .key = .char, .ch = 'f' });
        try std.testing.expectEqual(@as(usize, 0), env.ctrl.queue.len);
        try std.testing.expectEqual(@as(usize, 0), env.app.held_editors.count());
        try std.testing.expectEqual(@import("tab_bar.zig").Tab.proxy, env.app.active_tab);
        try std.testing.expectEqualStrings("Forwarded request", env.app.status_message.?);
    }
}

// =============================================================================
// Proxy picker (/find, /filter), confirmation modal, Shift+F
// =============================================================================

test "Proxy filter: CONNECT and HTTP rows with the same numeric ID stay distinct" {
    const allocator = std.testing.allocator;
    var app = try App.init(allocator, 8080);
    defer app.deinit();
    var store = try @import("../session/store.zig").SessionStore.init(allocator, .{});
    defer store.deinit();
    app.session_store = &store;
    app.terminal.cols = 140;
    app.terminal.rows = 40;

    _ = try store.insertRequest(1, 1, .http, "lab.test", 80, "GET /filter HTTP/1.1\r\nHost: lab.test\r\n\r\n");
    try store.complete(1, "HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\n\r\n", 502, 0, 1);

    var tunnel = Event.init();
    tunnel.id = 1;
    tunnel.setMethod("CONNECT");
    tunnel.setHost("lab.test");
    tunnel.setPath("lab.test:443");
    tunnel.status = 200;
    try app.upsertEvent(tunnel);

    var http = Event.init();
    http.id = 1;
    http.setMethod("GET");
    http.setHost("lab.test");
    http.setPath("/filter");
    http.status = 502;
    try app.upsertEvent(http);

    try std.testing.expectEqual(@as(usize, 2), app.events.items.len);

    // status=502 must show only the HTTP exchange, never the CONNECT tunnel.
    try std.testing.expect(app.executeAction(.{ .id = .global_filter, .args = &.{"status=502"}, .located_args = &.{.{ .bytes = "status=502", .start_byte = 0 }} }) == .ok);
    app.tick();
    try std.testing.expectEqual(@as(usize, 1), app.getVisibleCount());
    try std.testing.expectEqualStrings("GET", app.getVisibleEvents()[0].getMethod());
    try std.testing.expectEqual(@as(?u16, 502), app.getVisibleEvents()[0].status);

    // status=200 must show only the CONNECT tunnel, not HTTP exchange 1.
    try std.testing.expect(app.executeAction(.{ .id = .global_filter, .args = &.{"status=200"}, .located_args = &.{.{ .bytes = "status=200", .start_byte = 0 }} }) == .ok);
    app.tick();
    try std.testing.expectEqual(@as(usize, 1), app.getVisibleCount());
    try std.testing.expectEqualStrings("CONNECT", app.getVisibleEvents()[0].getMethod());
}

test "Proxy /find opens fzf picker, shows occurrences, and opens selected request/response" {
    const allocator = std.testing.allocator;
    var app = try App.init(allocator, 8080);
    defer app.deinit();
    var store = try @import("../session/store.zig").SessionStore.init(allocator, .{});
    defer store.deinit();
    app.session_store = &store;
    app.proxy_list_mode = .history;
    app.terminal.cols = 140;
    app.terminal.rows = 40;

    const raw_req = "GET /filter?category=Gifts HTTP/1.1\r\nHost: lab.test\r\n\r\n";
    _ = try store.insertRequest(10, 1, .http, "lab.test", 80, raw_req);
    const raw_resp = "HTTP/1.1 200 OK\r\nContent-Length: 21\r\n\r\nGifts response body!!";
    try store.complete(10, raw_resp, 200, 21, 1);
    var ev = Event.init();
    ev.id = 10;
    ev.setMethod("GET");
    ev.setHost("lab.test");
    ev.setPath("/filter?category=Gifts");
    ev.status = 200;
    ev.state = .forwarded;
    try app.upsertEvent(ev);

    // Typing "/find " in the dock switches directly into the bottom picker.
    app.handleKey(.{ .key = .char, .ch = '/' });
    for ("find ") |ch| app.handleKey(.{ .key = .char, .ch = ch });
    try std.testing.expect(app.picker.active);
    try std.testing.expectEqual(@import("picker.zig").Kind.find, app.picker.kind);
    try std.testing.expectEqual(@import("vim.zig").Mode.search, app.mode);
    try std.testing.expect(app.picker.items_len > 0);

    for ("Gifts") |ch| app.handleKey(.{ .key = .char, .ch = ch });
    try std.testing.expect(app.picker.items_len >= 2);
    var saw_req = false;
    var saw_resp = false;
    for (app.picker.items[0..app.picker.items_len]) |item| {
        if (std.mem.indexOf(u8, item.label(), "REQ") != null and std.mem.indexOf(u8, item.detail(), "Gifts") != null) saw_req = true;
        if (std.mem.indexOf(u8, item.label(), "RES") != null and std.mem.indexOf(u8, item.detail(), "Gifts") != null) saw_resp = true;
    }
    try std.testing.expect(saw_req);
    try std.testing.expect(saw_resp);

    const picker_frame = try renderAppPlainSize(&app, allocator, 140, 40);
    defer allocator.free(picker_frame);
    try std.testing.expect(std.mem.indexOf(u8, picker_frame, "FIND") != null);
    try std.testing.expect(std.mem.indexOf(u8, picker_frame, "Gifts") != null);

    // Move to the response occurrence and open it.
    var resp_idx: usize = 0;
    for (app.picker.items[0..app.picker.items_len], 0..) |item, i| {
        if (std.mem.indexOf(u8, item.label(), "RES") != null) {
            resp_idx = i;
            break;
        }
    }
    app.picker.selected = resp_idx;
    app.handleKey(.{ .key = .enter });
    try std.testing.expect(!app.picker.active);
    try std.testing.expectEqual(@import("vim.zig").Mode.normal, app.mode);
    try std.testing.expectEqual(@import("pane.zig").PaneType.response, app.focus_ring.active());
    try std.testing.expectEqual(@as(usize, 0), app.selected_index);
    try std.testing.expect(app.proxy_list_mode == .history);
    try std.testing.expect(app.getSelectedExchangeId() == 10);
}

test "Proxy /filter opens options picker, previews matches, and selects a request" {
    const allocator = std.testing.allocator;
    var app = try App.init(allocator, 8080);
    defer app.deinit();
    app.terminal.cols = 140;
    app.terminal.rows = 40;

    const statuses = [_]u16{ 200, 404, 502 };
    for (statuses, 1..) |st, id| {
        var ev = Event.init();
        ev.id = id;
        ev.setMethod(if (id == 2) "POST" else "GET");
        ev.setHost("lab.test");
        ev.setPath("/item");
        ev.status = st;
        try app.upsertEvent(ev);
    }

    app.handleKey(.{ .key = .char, .ch = '/' });
    for ("filter ") |ch| app.handleKey(.{ .key = .char, .ch = ch });
    try std.testing.expect(app.picker.active);
    try std.testing.expectEqual(@import("picker.zig").Kind.filter, app.picker.kind);

    var saw_status_option = false;
    var saw_method_option = false;
    var saw_template = false;
    for (app.picker.items[0..app.picker.items_len]) |item| {
        if (std.mem.eql(u8, item.label(), "status=200")) saw_status_option = true;
        if (std.mem.eql(u8, item.label(), "method=POST")) saw_method_option = true;
        if (std.mem.eql(u8, item.label(), "content_type=")) saw_template = true;
    }
    try std.testing.expect(saw_status_option);
    try std.testing.expect(saw_method_option);
    try std.testing.expect(saw_template);

    const options_frame = try renderAppPlainSize(&app, allocator, 140, 40);
    defer allocator.free(options_frame);
    try std.testing.expect(std.mem.indexOf(u8, options_frame, "FILTER") != null);
    try std.testing.expect(std.mem.indexOf(u8, options_frame, "status=200") != null);

    // Type a valid filter: picker turns into Apply + matching request rows.
    for ("status=404") |ch| app.handleKey(.{ .key = .char, .ch = ch });
    try std.testing.expect(app.picker.items_len >= 2);
    try std.testing.expectEqual(@import("picker.zig").ItemKind.apply_filter, app.picker.items[0].kind);
    try std.testing.expectEqual(@import("picker.zig").ItemKind.filter_request, app.picker.items[1].kind);
    try std.testing.expectEqual(@as(?u64, 2), app.picker.items[1].exchange_id);

    // Select the request row and open it.
    app.picker.selected = 1;
    app.handleKey(.{ .key = .enter });
    try std.testing.expect(!app.picker.active);
    try std.testing.expect(app.active_filter != null);
    try std.testing.expectEqual(@as(usize, 1), app.getVisibleCount());
    try std.testing.expectEqual(@as(?u64, 2), app.getSelectedExchangeId());
    try std.testing.expectEqual(@import("pane.zig").PaneType.request, app.focus_ring.active());
    try std.testing.expectEqualStrings("Filter applied", app.status_message.?);
}

test "Proxy /filter picker: selecting an option applies it; invalid query reports diagnostic" {
    const allocator = std.testing.allocator;
    var app = try App.init(allocator, 8080);
    defer app.deinit();
    app.terminal.cols = 140;
    app.terminal.rows = 40;

    var e1 = Event.init();
    e1.id = 1;
    e1.setMethod("GET");
    e1.setHost("lab.test");
    e1.setPath("/a");
    e1.status = 200;
    try app.upsertEvent(e1);
    var e2 = Event.init();
    e2.id = 2;
    e2.setMethod("GET");
    e2.setHost("lab.test");
    e2.setPath("/b");
    e2.status = 404;
    try app.upsertEvent(e2);

    _ = app.executeAction(.{ .id = .proxy_filter });
    try std.testing.expect(app.picker.active);
    var idx: usize = 0;
    for (app.picker.items[0..app.picker.items_len], 0..) |item, i| {
        if (std.mem.eql(u8, item.label(), "status=404")) {
            idx = i;
            break;
        }
    }
    app.picker.selected = idx;
    app.handleKey(.{ .key = .enter });
    // Option selection fills the query and previews Apply + matching requests.
    try std.testing.expect(app.picker.active);
    try std.testing.expectEqual(@import("picker.zig").Kind.filter, app.picker.kind);
    try std.testing.expectEqualStrings("status=404", app.pickerQuery());
    try std.testing.expectEqual(@import("picker.zig").ItemKind.apply_filter, app.picker.items[0].kind);
    try std.testing.expectEqual(@import("picker.zig").ItemKind.filter_request, app.picker.items[1].kind);
    app.handleKey(.{ .key = .enter });
    try std.testing.expect(!app.picker.active);
    try std.testing.expect(app.active_filter != null);
    try std.testing.expectEqual(@as(usize, 1), app.getVisibleCount());
    try std.testing.expectEqualStrings("Filter applied", app.status_message.?);

    // Invalid query: Enter keeps picker open with a diagnostic.
    _ = app.executeAction(.{ .id = .proxy_filter });
    for ("status=abc") |ch| app.handleKey(.{ .key = .char, .ch = ch });
    app.handleKey(.{ .key = .enter });
    try std.testing.expect(app.picker.active);
    try std.testing.expect(std.mem.indexOf(u8, app.status_message.?, "Invalid HTTP status") != null);

    // Esc cancels picker and restores normal mode.
    app.handleKey(.{ .key = .escape });
    try std.testing.expect(!app.picker.active);
    try std.testing.expectEqual(@import("vim.zig").Mode.normal, app.mode);
    try std.testing.expect(app.active_filter != null);

    // Reopen and clear via the picker's clear option.
    _ = app.executeAction(.{ .id = .proxy_filter });
    for ("clear") |ch| app.handleKey(.{ .key = .char, .ch = ch });
    try std.testing.expectEqual(@import("picker.zig").ItemKind.clear_filter, app.picker.items[0].kind);
    app.handleKey(.{ .key = .enter });
    try std.testing.expect(!app.picker.active);
    try std.testing.expect(app.active_filter == null);
    try std.testing.expectEqual(@as(usize, 2), app.getVisibleCount());
    try std.testing.expectEqualStrings("Filter cleared", app.status_message.?);
}

test "Clear confirmation renders a prominent modal popup" {
    const allocator = std.testing.allocator;
    var app = try App.init(allocator, 8080);
    defer app.deinit();
    app.terminal.cols = 120;
    app.terminal.rows = 40;

    var ev = Event.init();
    ev.id = 1;
    ev.setMethod("GET");
    ev.setHost("lab.test");
    ev.setPath("/");
    ev.status = 200;
    try app.upsertEvent(ev);

    app.handleKey(.{ .key = .char, .ch = ':' });
    for ("clear") |ch| app.handleKey(.{ .key = .char, .ch = ch });
    app.handleKey(.{ .key = .enter });
    try std.testing.expect(app.confirmation_modal != null);

    const frame = try renderAppFrameAlloc(&app, allocator);
    defer allocator.free(frame);
    try expectExactFrameSize(frame, 120, 40);
    const plain = try stripAnsiAlloc(allocator, frame);
    defer allocator.free(plain);
    try std.testing.expect(std.mem.indexOf(u8, plain, "CONFIRM") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain, "Clear all captured sessions? [y/N]") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain, "Press y to confirm") != null);

    // n cancels, y confirms.
    app.handleKey(.{ .key = .char, .ch = 'n' });
    try std.testing.expect(app.confirmation_modal == null);
    try std.testing.expectEqual(@as(usize, 1), app.events.items.len);
}

// Spec 506 §3/§6 (BUG-13/28): toggling interception off must clear the held
// queue, its editors, the intercept mode, and the stale held-request view —
// while captured history stays intact. Before Stage 500 the toggle only
// flipped the controller flag and the Proxy tab kept showing a dead queue.
test "Intercept toggle clears held-session state without touching history" {
    const allocator = std.testing.allocator;
    const controller_mod = @import("../intercept/controller.zig");
    const queue_mod = @import("../intercept/queue.zig");
    const owned_mod = @import("../http/owned_request.zig");
    const listener_mod = @import("../net/listener.zig");
    const editor_mod = @import("editor/mod.zig");
    const ring_mod = @import("../event/ring_buffer.zig");

    var ctrl = try controller_mod.InterceptController.init(allocator, .{
        .enabled = true,
        .queue_capacity = 4,
    });
    defer ctrl.deinit();

    var listener = try listener_mod.TcpListener.init(allocator, .{
        .bind_address = "127.0.0.1",
        .port = 0, // ephemeral; nothing ever connects
        .max_connections = 4,
    });
    defer listener.deinit();
    try listener.start();

    const RB = ring_mod.RingBuffer(1024);
    const ring = try RB.init(allocator);
    defer ring.deinit();

    var app = try App.init(allocator, 8080);
    defer app.deinit();
    app.intercept_controller = &ctrl;
    app.listener = &listener;
    app.event_ring = ring;

    // One captured exchange in history: toggling must NOT remove it.
    var hist_ev = Event.init();
    hist_ev.id = 9001;
    hist_ev.status = 200;
    try app.upsertEvent(hist_ev);

    // One held request with a live editor, app sitting in intercept mode.
    var held_req = try owned_mod.OwnedRequest.init(
        allocator,
        9002,
        4242, // connection id that does not exist -> resolve marks it failed
        .http,
        "api.target.local",
        80,
        "GET /login HTTP/1.1\r\nHost: api.target.local\r\n\r\n",
    );
    _ = &held_req;
    var held = queue_mod.HeldRequest{
        .request = held_req,
        .rule_index = null,
        .enqueued_ns = std.time.nanoTimestamp(),
        .deadline_ns = null,
        .original_event = Event.init(),
    };
    held.original_event.id = 9002;
    held.original_event.state = .intercepted;
    var push_res = ctrl.queue.push(held);
    switch (push_res) {
        .evicted => |*e| e.deinit(),
        .ok => {},
    }
    try app.held_editors.put(9002, try editor_mod.Editor.init(
        allocator,
        "GET /login HTTP/1.1\r\nHost: api.target.local\r\n\r\n",
        1024,
    ));
    app.mode = .intercept;

    // Toggle off.
    const result = app.executeAction(.{ .id = .intercept_toggle });
    try std.testing.expect(result == .ok);

    try std.testing.expect(!ctrl.enabled);
    try std.testing.expectEqual(@as(usize, 0), ctrl.queue.len);
    try std.testing.expectEqual(@import("vim.zig").Mode.normal, app.mode);
    try std.testing.expectEqual(@as(usize, 0), app.held_editors.count());
    try std.testing.expectEqual(@import("pane.zig").PaneType.history, app.focus_ring.active());

    // Captured history survived the toggle.
    try std.testing.expectEqual(@as(usize, 1), app.events.items.len);

    // Toggling back on does not resurrect stale held state.
    const result_on = app.executeAction(.{ .id = .intercept_toggle });
    try std.testing.expect(result_on == .ok);
    try std.testing.expect(ctrl.enabled);
    try std.testing.expectEqual(@as(usize, 0), ctrl.queue.len);
    try std.testing.expectEqual(@import("vim.zig").Mode.normal, app.mode);
}

// Spec 510 §5/§6 (BUG-27): CONNECT tunnels and HTTP exchanges come from two
// different id domains; rows must merge only within their own kind, and the
// TUI list must stay bounded like the SessionStore.
test "Event upsert: CONNECT and HTTP rows with the same numeric id never merge" {
    const allocator = std.testing.allocator;
    var app = try App.init(allocator, 8080);
    defer app.deinit();

    // A CONNECT tunnel row keyed by connection id 7.
    var tunnel = Event.init();
    tunnel.id = 7;
    tunnel.setMethod("CONNECT");
    tunnel.state = .intercepted;
    try app.upsertEvent(tunnel);

    // An HTTP exchange whose store id is also 7.
    var http = Event.init();
    http.id = 7;
    http.setMethod("GET");
    http.state = .passthrough;
    try app.upsertEvent(http);

    try std.testing.expectEqual(@as(usize, 2), app.events.items.len);

    // A response update for the HTTP exchange merges into its own row only.
    var http_update = http;
    http_update.status = 200;
    try app.upsertEvent(http_update);
    try std.testing.expectEqual(@as(usize, 2), app.events.items.len);

    const rows = app.events.items;
    try std.testing.expect(rows[0].isConnectMethod());
    try std.testing.expect(rows[0].id == 7);
    try std.testing.expect(!rows[1].isConnectMethod());
    try std.testing.expectEqual(@as(?u16, 200), rows[1].status);
}

test "Event upsert: the TUI list is bounded like the session store" {
    const allocator = std.testing.allocator;
    var app = try App.init(allocator, 8080);
    defer app.deinit();
    // Shrink the cap for the test.
    app.config.history.max_exchanges = 4;

    var i: u64 = 1;
    while (i <= 6) : (i += 1) {
        var ev = Event.init();
        ev.id = i;
        ev.setMethod("GET");
        try app.upsertEvent(ev);
    }

    try std.testing.expectEqual(@as(usize, 4), app.events.items.len);
    // The oldest ids were evicted; the newest (6) survived.
    try std.testing.expectEqual(@as(u64, 6), app.events.items[app.events.items.len - 1].id);
    try std.testing.expectEqual(@as(u64, 3), app.events.items[0].id);
}

// Spec 507 (BUG-14): ':docs' opens a real workspace tab, ':docs <topic>'
// jumps to a topic, ':docs close' restores the previous workspace.
test "Docs workspace: open, jump to topic, close restores previous tab" {
    const allocator = std.testing.allocator;
    var app = try App.init(allocator, 8080);
    defer app.deinit();

    // Start on Proxy.
    try std.testing.expectEqual(@import("tab_bar.zig").Tab.proxy, app.active_tab);

    // ':docs' with no argument opens the index in the Docs workspace.
    const res = app.executeAction(.{ .id = .docs_open });
    try std.testing.expect(res == .ok);
    try std.testing.expect(app.docs_open);
    try std.testing.expectEqual(@import("tab_bar.zig").Tab.docs, app.active_tab);
    try std.testing.expect(app.docs_topic != null);
    try std.testing.expectEqualStrings("index", app.docs_topic.?.name);

    // ':docs repeater' jumps to the repeater topic.
    const res_topic = app.executeAction(.{ .id = .docs_open, .args = &.{"repeater"} });
    try std.testing.expect(res_topic == .ok);
    try std.testing.expectEqualStrings("repeater", app.docs_topic.?.name);

    // Unknown topic is an error and keeps the current page.
    const res_bad = app.executeAction(.{ .id = .docs_open, .args = &.{"no_such_topic"} });
    try std.testing.expect(res_bad == .err);
    try std.testing.expectEqualStrings("repeater", app.docs_topic.?.name);

    // ':docs close' closes the tab and restores the previous workspace.
    const res_close = app.executeAction(.{ .id = .docs_open, .args = &.{"close"} });
    try std.testing.expect(res_close == .ok);
    try std.testing.expect(!app.docs_open);
    try std.testing.expectEqual(@import("tab_bar.zig").Tab.proxy, app.active_tab);

    // '6' does nothing when Docs is closed (Spec 507 §2.1).
    app.handleKey(.{ .key = .char, .ch = '6' });
    try std.testing.expectEqual(@import("tab_bar.zig").Tab.proxy, app.active_tab);
    try std.testing.expect(app.status_message != null);

    // '6' selects Docs while it is open.
    _ = app.executeAction(.{ .id = .docs_open });
    app.status_message = null;
    app.handleKey(.{ .key = .char, .ch = '3' }); // switch away first
    app.handleKey(.{ .key = .char, .ch = '6' });
    try std.testing.expectEqual(@import("tab_bar.zig").Tab.docs, app.active_tab);
}

// ---------------------------------------------------------------------------
// Spec 403: Response Diffing in Repeater
// ---------------------------------------------------------------------------

fn stripAnsiAlloc(allocator: std.mem.Allocator, text: []const u8) ![]u8 {
    var out = std.ArrayList(u8).init(allocator);
    errdefer out.deinit();
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] == 0x1b and i + 1 < text.len and text[i + 1] == '[') {
            i += 2;
            while (i < text.len) : (i += 1) {
                if (text[i] >= 0x40 and text[i] <= 0x7e) {
                    i += 1;
                    break;
                }
            }
        } else {
            try out.append(text[i]);
            i += 1;
        }
    }
    return out.toOwnedSlice();
}

fn appendSpec403Send(
    allocator: std.mem.Allocator,
    tab: *@import("../repeater/model.zig").RepeaterTab,
    req: []const u8,
    resp: []const u8,
    dur_ms: u64,
) !void {
    const rec = @import("../repeater/model.zig").SendRecord{
        .request_raw = try allocator.dupe(u8, req),
        .response = @import("../repeater/model.zig").ResponseRecord{
            .raw = try allocator.dupe(u8, resp),
            .received_at_ns = 1,
            .duration_ns = dur_ms * std.time.ns_per_ms,
            .truncated = false,
            .status = blk: {
                if (resp.len >= 12 and std.mem.startsWith(u8, resp, "HTTP/")) {
                    if (std.mem.indexOfScalar(u8, resp, ' ')) |sp| {
                        break :blk std.fmt.parseInt(u16, resp[sp + 1 ..][0..3], 10) catch 0;
                    }
                }
                break :blk 0;
            },
        },
        .started_at_ns = 1,
        .error_message = null,
    };
    try tab.addHistory(rec);
}

fn renderAppFrameAlloc(app: *App, allocator: std.mem.Allocator) ![]u8 {
    var out = std.ArrayList(u8).init(allocator);
    errdefer out.deinit();
    try app.renderFrame(out.writer());
    return out.toOwnedSlice();
}

test "Spec 403: /diff opens, toggles, navigates, renders stale, and Esc restores response" {
    const allocator = std.testing.allocator;
    var app = try App.init(allocator, 8080);
    defer app.deinit();
    app.terminal.cols = 120;
    app.terminal.rows = 40;
    app.setActiveTab(.repeater);

    const mgr = app.repeater_manager.?;
    const tab = mgr.getSelectedTab().?;

    // Availability requires two successful sends.
    const resp1 = "HTTP/1.1 401 Unauthorized\r\nX-A: one\r\n\r\noldbody";
    const resp2 = "HTTP/1.1 401 Unauthorized\r\nX-A: two\r\n\r\noldbody";
    const resp3 = "HTTP/1.1 200 OK\r\nX-A: three\r\n\r\nnewbody";
    try appendSpec403Send(allocator, tab, "GET /1 HTTP/1.1\r\nHost: a\r\n\r\n", resp1, 83);
    try std.testing.expectEqual(@as(usize, 1), app.getActionContext().repeater_successful_sends);

    // Second response differs on one header line.
    try appendSpec403Send(allocator, tab, "GET /2 HTTP/1.1\r\nHost: a\r\n\r\n", resp2, 61);
    try std.testing.expectEqual(@as(usize, 2), app.getActionContext().repeater_successful_sends);

    // Third response for explicit /diff 1 3.
    try appendSpec403Send(allocator, tab, "GET /3 HTTP/1.1\r\nHost: a\r\n\r\n", resp3, 40);

    // /diff with no args compares the two most recent sends.
    const open_res = app.executeAction(.{ .id = .repeater_diff });
    try std.testing.expect(open_res == .ok);
    try std.testing.expect(tab.diff_pair != null);
    try std.testing.expect(!tab.history_open);
    try std.testing.expectEqual(@import("pane.zig").PaneType.response, app.focus_ring.active());

    // Full frame shows diff pane with textual gutters, status/size/duration header.
    const frame = try renderAppFrameAlloc(&app, allocator);
    defer allocator.free(frame);
    try expectExactFrameSize(frame, 120, 40);
    const plain = try stripAnsiAlloc(allocator, frame);
    defer allocator.free(plain);
    try std.testing.expect(std.mem.indexOf(u8, plain, " DIFF ") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain, "older (left) │ newer (right)") != null);
    var hdr_buf: [128]u8 = undefined;
    var sz_a: [16]u8 = undefined;
    var sz_b: [16]u8 = undefined;
    const expected_hdr = try std.fmt.bufPrint(&hdr_buf, "401 {s} 61ms ↔ 200 {s} 40ms", .{
        formatSize(&sz_a, resp2.len),
        formatSize(&sz_b, resp3.len),
    });
    try std.testing.expect(std.mem.indexOf(u8, plain, expected_hdr) != null);
    // The diff is now its own modal: neither workspace pane is rendered.
    try std.testing.expect(std.mem.indexOf(u8, plain, "1 REQUEST") == null);
    try std.testing.expect(std.mem.indexOf(u8, plain, "2 RESPONSE") == null);
    try std.testing.expect(std.mem.indexOf(u8, plain, "- HTTP/1.1 401 Unauthorized") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain, "+ HTTP/1.1 200 OK") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain, "- X-A: two") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain, "+ X-A: three") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain, "Esc close") != null);

    // A new send flags the open diff stale without replacing its pair.
    const before_raw = tab.diff_pair.?.raw_b.ptr;
    mgr.markDiffStale(tab);
    const stale_frame = try renderAppFrameAlloc(&app, allocator);
    defer allocator.free(stale_frame);
    try expectExactFrameSize(stale_frame, 120, 40);
    const stale_plain = try stripAnsiAlloc(allocator, stale_frame);
    defer allocator.free(stale_plain);
    try std.testing.expect(std.mem.indexOf(u8, stale_plain, "[STALE]") != null);
    try std.testing.expectEqual(before_raw, tab.diff_pair.?.raw_b.ptr);

    // j/k and gg/G drive the edit-block navigation.
    app.handleKey(.{ .key = .char, .ch = 'G' });
    try std.testing.expect(tab.diff_pair.?.block == tab.diff_pair.?.view.blockCount() - 1);
    app.handleKey(.{ .key = .char, .ch = 'g' });
    app.handleKey(.{ .key = .char, .ch = 'g' });
    try std.testing.expectEqual(@as(usize, 0), tab.diff_pair.?.block);

    // /diff again toggles closed and restores the response pane.
    const close_res = app.executeAction(.{ .id = .repeater_diff });
    try std.testing.expect(close_res == .ok);
    try std.testing.expect(tab.diff_pair == null);
    const restored = try renderAppFrameAlloc(&app, allocator);
    defer allocator.free(restored);
    try expectExactFrameSize(restored, 120, 40);
    const restored_plain = try stripAnsiAlloc(allocator, restored);
    defer allocator.free(restored_plain);
    try std.testing.expect(std.mem.indexOf(u8, restored_plain, "2 RESPONSE") != null);

    // Reopen, then Esc closes the diff and restores the response pane too.
    _ = app.executeAction(.{ .id = .repeater_diff });
    try std.testing.expect(tab.diff_pair != null);
    app.handleKey(.{ .key = .escape });
    try std.testing.expect(tab.diff_pair == null);
    const esc_restored = try renderAppFrameAlloc(&app, allocator);
    defer allocator.free(esc_restored);
    try expectExactFrameSize(esc_restored, 120, 40);
    const esc_plain = try stripAnsiAlloc(allocator, esc_restored);
    defer allocator.free(esc_plain);
    try std.testing.expect(std.mem.indexOf(u8, esc_plain, "2 RESPONSE") != null);

    // /diff 1 3 compares the chosen pair (oldest first left, newest right).
    const explicit = app.executeAction(.{ .id = .repeater_diff, .args = &.{ "1", "3" } });
    try std.testing.expect(explicit == .ok);
    try std.testing.expect(tab.diff_pair != null);
    try std.testing.expect(std.mem.indexOf(u8, tab.diff_pair.?.raw_a, "oldbody") != null);
    try std.testing.expect(std.mem.indexOf(u8, tab.diff_pair.?.raw_b, "newbody") != null);

    // /diff 1 99 is a usage/index error and keeps the open diff.
    const bad = app.executeAction(.{ .id = .repeater_diff, .args = &.{ "1", "99" } });
    switch (bad) {
        .err => |diag| try std.testing.expectEqualStrings("Diff index out of range", diag.message),
        else => return error.ExpectedUsageError,
    }
    try std.testing.expect(tab.diff_pair != null);
}

test "Spec 403: compact 80x24 diff frame keeps textual gutters and header" {
    const allocator = std.testing.allocator;
    var app = try App.init(allocator, 8080);
    defer app.deinit();
    app.terminal.cols = 80;
    app.terminal.rows = 24;
    app.setActiveTab(.repeater);

    const mgr = app.repeater_manager.?;
    const tab = mgr.getSelectedTab().?;
    const resp1 = "HTTP/1.1 401 Bad\r\nX-A: one\r\nX-B: same\r\n\r\nold";
    const resp2 = "HTTP/1.1 200 OK\r\nX-A: two\r\nX-B: same\r\n\r\nnew";
    try appendSpec403Send(allocator, tab, "GET /1 HTTP/1.1\r\nHost: a\r\n\r\n", resp1, 83);
    try appendSpec403Send(allocator, tab, "GET /2 HTTP/1.1\r\nHost: a\r\n\r\n", resp2, 61);
    const res = app.executeAction(.{ .id = .repeater_diff });
    try std.testing.expect(res == .ok);

    const frame = try renderAppFrameAlloc(&app, allocator);
    defer allocator.free(frame);
    try expectExactFrameSize(frame, 80, 24);
    const plain = try stripAnsiAlloc(allocator, frame);
    defer allocator.free(plain);

    // Compact mode renders the same full-width diff modal (no split request).
    try std.testing.expect(std.mem.indexOf(u8, plain, " DIFF ") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain, "1 REQUEST") == null);
    try std.testing.expect(std.mem.indexOf(u8, plain, "older (left) │ newer (right)") != null);
    var hdr_buf: [128]u8 = undefined;
    var sz_a: [16]u8 = undefined;
    var sz_b: [16]u8 = undefined;
    const expected_hdr = try std.fmt.bufPrint(&hdr_buf, "401 {s} 83ms ↔ 200 {s} 61ms", .{
        formatSize(&sz_a, resp1.len),
        formatSize(&sz_b, resp2.len),
    });
    try std.testing.expect(std.mem.indexOf(u8, plain, expected_hdr) != null);
    try std.testing.expect(std.mem.indexOf(u8, plain, "- X-A: one") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain, "+ X-A: two") != null);

    // Esc closes and compact restores the response pane.
    app.handleKey(.{ .key = .escape });
    try std.testing.expect(tab.diff_pair == null);
    const restored = try renderAppFrameAlloc(&app, allocator);
    defer allocator.free(restored);
    try expectExactFrameSize(restored, 80, 24);
    const restored_plain = try stripAnsiAlloc(allocator, restored);
    defer allocator.free(restored_plain);
    try std.testing.expect(std.mem.indexOf(u8, restored_plain, "2 RESPONSE") != null);
}

test "Spec 402: /extract validation, status, clear and /chain commands via App" {
    const allocator = std.testing.allocator;
    var app = try App.init(allocator, 8080);
    defer app.deinit();
    app.setActiveTab(.fuzzer);
    const ctrl = app.fuzzer_controller.?;

    const none_res = app.executeAction(.{ .id = .fuzzer_extract });
    try std.testing.expect(none_res == .ok);
    try std.testing.expectEqualStrings("Extract: none", none_res.ok);

    const set_res = app.executeAction(.{ .id = .fuzzer_extract, .args = &.{"value=\"([^\"]+)\""} });
    try std.testing.expect(set_res == .ok);
    try std.testing.expect(ctrl.model.extract_pattern != null);
    try std.testing.expectEqualStrings("value=\"([^\"]+)\"", ctrl.model.extract_pattern.?.patternSlice());

    const show_res = app.executeAction(.{ .id = .fuzzer_extract });
    try std.testing.expect(show_res == .ok);
    try std.testing.expect(std.mem.indexOf(u8, show_res.ok, "value=\"([^\"]+)\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, show_res.ok, "0 matches") != null);

    // Invalid/unsupported pattern fails with a stable message and leaves the
    // existing pattern untouched.
    const bad_res = app.executeAction(.{ .id = .fuzzer_extract, .args = &.{"(a)(b)"} });
    switch (bad_res) {
        .err => |diag| try std.testing.expect(std.mem.indexOf(u8, diag.message, "at most one capture group") != null),
        else => return error.ExpectedUsageError,
    }
    try std.testing.expectEqualStrings("value=\"([^\"]+)\"", ctrl.model.extract_pattern.?.patternSlice());

    const unsupported = app.executeAction(.{ .id = .fuzzer_extract, .args = &.{"(?=abc)"} });
    switch (unsupported) {
        .err => |diag| try std.testing.expect(std.mem.indexOf(u8, diag.message, "unsupported construct") != null),
        else => return error.ExpectedUsageError,
    }
    try std.testing.expectEqualStrings("value=\"([^\"]+)\"", ctrl.model.extract_pattern.?.patternSlice());

    const clear_res = app.executeAction(.{ .id = .fuzzer_extract, .args = &.{"clear"} });
    try std.testing.expect(clear_res == .ok);
    try std.testing.expect(ctrl.model.extract_pattern == null);

    const chain_status = app.executeAction(.{ .id = .fuzzer_chain_status });
    try std.testing.expect(chain_status == .ok);
    try std.testing.expectEqualStrings("Chain source: none", chain_status.ok);

    // Chain start without a completed attack is refused with a message.
    const chain_start = app.executeAction(.{ .id = .fuzzer_chain_start });
    switch (chain_start) {
        .err => |diag| try std.testing.expect(std.mem.indexOf(u8, diag.message, "completed attack") != null),
        else => return error.ExpectedUsageError,
    }

    // The dock parser takes the /extract pattern verbatim (regex quotes and
    // backslashes are not command syntax).
    var scratch: [512]u8 = undefined;
    const parsed = @import("command.zig").parseCommand("/extract value=\"([^\"]+)\"", app.getActionContext(), &scratch);
    switch (parsed) {
        .ok => |req| {
            try std.testing.expectEqual(@import("command.zig").ActionId.fuzzer_extract, req.id);
            try std.testing.expectEqual(@as(usize, 1), req.args.len);
            try std.testing.expectEqualStrings("value=\"([^\"]+)\"", req.args[0]);
        },
        else => return error.ExpectedUsageError,
    }
    const parsed_esc = @import("command.zig").parseCommand("/extract token=([\\w-]+)", app.getActionContext(), &scratch);
    switch (parsed_esc) {
        .ok => |req| try std.testing.expectEqualStrings("token=([\\w-]+)", req.args[0]),
        else => return error.ExpectedUsageError,
    }
}

test "Spec 404: /cookies toggles, redacted list, clear confirmation, reload, telemetry" {
    const allocator = std.testing.allocator;
    const cookies_mod = @import("../cookies/mod.zig");
    var app = try App.init(allocator, 8080);
    defer app.deinit();
    app.terminal.cols = 120;
    app.terminal.rows = 40;
    app.setActiveTab(.repeater);
    const tab = app.repeater_manager.?.getSelectedTab().?;

    const now = std.time.timestamp();
    var malformed: u64 = 0;
    const sc1 = cookies_mod.parse.parseSetCookie("session=secretvalue; Path=/", now, &malformed).?;
    try app.cookie_jar.storeSetCookie("example.com", "/", sc1, now);
    const sc2 = cookies_mod.parse.parseSetCookie("pref=darkmode; Path=/", now, &malformed).?;
    try app.cookie_jar.storeSetCookie("example.com", "/", sc2, now);

    // /cookies list shows scoped names with values redacted.
    const list_res = app.executeAction(.{ .id = .cookies, .args = &.{"list"} });
    try std.testing.expect(list_res == .ok);
    try std.testing.expect(std.mem.indexOf(u8, list_res.ok, "session=***") != null);
    try std.testing.expect(std.mem.indexOf(u8, list_res.ok, "pref=***") != null);
    try std.testing.expect(std.mem.indexOf(u8, list_res.ok, "secretvalue") == null);
    try std.testing.expect(std.mem.indexOf(u8, list_res.ok, "darkmode") == null);

    // Toggle applies per Repeater tab and per Fuzzer draft.
    try std.testing.expect(tab.cookies_enabled);
    const t1 = app.executeAction(.{ .id = .cookies });
    try std.testing.expect(t1 == .ok);
    try std.testing.expect(!tab.cookies_enabled);
    _ = app.executeAction(.{ .id = .cookies });
    try std.testing.expect(tab.cookies_enabled);

    app.setActiveTab(.fuzzer);
    const ctrl = app.fuzzer_controller.?;
    try std.testing.expect(ctrl.model.cookies_enabled);
    _ = app.executeAction(.{ .id = .cookies });
    try std.testing.expect(!ctrl.model.cookies_enabled);
    _ = app.executeAction(.{ .id = .cookies });
    try std.testing.expect(ctrl.model.cookies_enabled);

    // Clear requires confirmation; accepting clears the jar.
    const clear_res = app.executeAction(.{ .id = .cookies, .args = &.{"clear"} });
    switch (clear_res) {
        .needs_confirmation => |conf| {
            try std.testing.expectEqual(@import("command.zig").ActionId.cookies_clear, conf.action);
            try std.testing.expect(std.mem.indexOf(u8, conf.prompt, "Clear") != null);
            app.confirmation_modal = conf;
            app.handleKey(.{ .key = .char, .ch = 'y' });
        },
        else => return error.ExpectedConfirmation,
    }
    try std.testing.expectEqual(@as(usize, 0), app.cookie_jar.count());

    // Telemetry shows the cookie count when the jar is populated.
    app.setActiveTab(.repeater);
    try app.cookie_jar.storeSetCookie("example.com", "/", sc1, now);
    const frame = try renderAppFrameAlloc(&app, allocator);
    defer allocator.free(frame);
    const plain = try stripAnsiAlloc(allocator, frame);
    defer allocator.free(plain);
    try std.testing.expect(std.mem.indexOf(u8, plain, "Cookies 1") != null);

    // Reloading config applies limits immediately and can disable attachment.
    try app.cookie_jar.storeSetCookie("example.com", "/", sc2, now);
    try std.testing.expectEqual(@as(usize, 2), app.cookie_jar.count());
    app.applyCookieConfig(.{ .enabled = true, .max_cookies = 1, .max_value_bytes = 4096 });
    try std.testing.expectEqual(@as(usize, 1), app.cookie_jar.count());
    app.applyCookieConfig(.{ .enabled = false, .max_cookies = 1, .max_value_bytes = 4096 });
    var count: usize = 0;
    try std.testing.expect(try app.cookie_jar.snapshotHeader(allocator, "example.com", "/", false, now, &count) == null);

    // Dock parser accepts both /cookies and :cookies forms.
    var scratch: [512]u8 = undefined;
    const p1 = @import("command.zig").parseCommand("/cookies list", app.getActionContext(), &scratch);
    try std.testing.expect(p1 == .ok);
    try std.testing.expectEqual(@import("command.zig").ActionId.cookies, p1.ok.id);
    try std.testing.expectEqualStrings("list", p1.ok.args[0]);
    const p2 = @import("command.zig").parseCommand(":cookies clear", app.getActionContext(), &scratch);
    try std.testing.expect(p2 == .ok);
    try std.testing.expectEqualStrings("clear", p2.ok.args[0]);
}

fn writeImportTempFile(allocator: std.mem.Allocator, name: []const u8, content: []const u8) ![]u8 {
    const path = try std.fmt.allocPrint(allocator, "/tmp/opencode/{s}-{d}-{d}.har", .{ name, std.posix.system.getpid(), std.time.nanoTimestamp() });
    errdefer allocator.free(path);
    var f = try std.fs.cwd().createFile(path, .{ .truncate = true });
    defer f.close();
    try f.writeAll(content);
    return path;
}

test "Spec 405: :import curl matrix creates a tab with scheme/port and explicit errors" {
    const allocator = std.testing.allocator;
    var app = try App.init(allocator, 8080);
    defer app.deinit();
    app.setActiveTab(.repeater);
    const mgr = app.repeater_manager.?;
    const tabs_before = mgr.tabs.items.len;

    const cmd = "curl -X POST 'https://api.example.com:8443/submit?q=1' -H 'X-A: one' -H 'X-A: two' -H 'Content-Type: application/json' -b 'sid=1' -u 'u:p' --data-raw '{\"k\":\"v v\"}' -k -L --compressed";
    const res = app.executeAction(.{ .id = .import_curl, .args = &.{cmd} });
    try std.testing.expect(res == .ok);
    try std.testing.expect(std.mem.indexOf(u8, res.ok, "--compressed ignored") != null);
    try std.testing.expectEqual(tabs_before + 1, mgr.tabs.items.len);
    const tab = mgr.getSelectedTab().?;
    try std.testing.expectEqual(@import("../http/owned_request.zig").Scheme.https, tab.source_scheme);
    try std.testing.expectEqual(@as(u16, 8443), tab.source_port);
    try std.testing.expect(!tab.upstream_verify);
    try std.testing.expect(tab.follow_redirects);
    try std.testing.expect(app.repeater_follow_redirects);
    const raw = try tab.editor.document.buffer.toOwnedSlice(allocator);
    defer allocator.free(raw);
    try std.testing.expect(std.mem.startsWith(u8, raw, "POST /submit?q=1 HTTP/1.1\r\n"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, raw, "X-A:"));
    try std.testing.expect(std.mem.indexOf(u8, raw, "X-A: two\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, raw, "X-A: one") == null);
    try std.testing.expect(std.mem.indexOf(u8, raw, "Content-Type: application/json\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, raw, "Cookie: sid=1\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, raw, "Authorization: Basic dTpw\r\n") != null);
    try std.testing.expect(std.mem.endsWith(u8, raw, "\r\n\r\n{\"k\":\"v v\"}"));
    try std.testing.expectEqual(@import("tab_bar.zig").Tab.repeater, app.active_tab);

    // Unknown flag: named diagnostic, no tab created.
    const bad = app.executeAction(.{ .id = .import_curl, .args = &.{"curl --bogus https://api.example.com/"} });
    switch (bad) {
        .err => |diag| try std.testing.expect(std.mem.indexOf(u8, diag.message, "--bogus") != null),
        else => return error.ExpectedUsageError,
    }
    try std.testing.expectEqual(tabs_before + 1, mgr.tabs.items.len);

    // Unquoted multi-token command is a usage error with an example.
    const usage = app.executeAction(.{ .id = .import_curl, .args = &.{ "curl", "-X", "GET", "http://example.com/" } });
    switch (usage) {
        .err => |diag| {
            try std.testing.expect(std.mem.indexOf(u8, diag.message, ":import curl") != null);
            try std.testing.expect(std.mem.indexOf(u8, diag.message, "quote") != null);
        },
        else => return error.ExpectedUsageError,
    }
    try std.testing.expectEqual(tabs_before + 1, mgr.tabs.items.len);

    // Dock parser keeps the quoted curl command as one argument.
    var scratch: [512]u8 = undefined;
    const parsed = @import("command.zig").parseCommand(":import curl 'curl -H \"X: y\" http://example.com/'", app.getActionContext(), &scratch);
    switch (parsed) {
        .ok => |req| {
            try std.testing.expectEqual(@import("command.zig").ActionId.import_curl, req.id);
            try std.testing.expectEqual(@as(usize, 1), req.args.len);
            try std.testing.expectEqualStrings("curl -H \"X: y\" http://example.com/", req.args[0]);
        },
        else => return error.ExpectedUsageError,
    }
    const parsed_har = @import("command.zig").parseCommand(":import har /tmp/session.har", app.getActionContext(), &scratch);
    switch (parsed_har) {
        .ok => |req| {
            try std.testing.expectEqual(@import("command.zig").ActionId.import_har, req.id);
            try std.testing.expectEqualStrings("/tmp/session.har", req.args[0]);
        },
        else => return error.ExpectedUsageError,
    }
}

test "Spec 405: :import har flow, events, busy refusal, cap confirmation, malformed abort" {
    const allocator = std.testing.allocator;
    const har_json =
        \\{"log":{"version":"1.2","entries":[
        \\{"startedDateTime":"2024-01-02T00:00:00Z","time":5.5,
        \\ "request":{"method":"GET","url":"http://a.test/one","headers":[]},
        \\ "response":{"status":200,"statusText":"OK","headers":[],"content":{"text":"alpha"}}},
        \\{"startedDateTime":"2024-01-01T00:00:00Z","time":2.0,
        \\ "request":{"method":"GET","url":"http://b.test/two","headers":[]},
        \\ "response":{"status":404,"statusText":"Not Found","headers":[],"content":{"text":"beta"}}}
        \\]}}
    ;
    const one_json =
        \\{"log":{"version":"1.2","entries":[
        \\{"startedDateTime":"2024-01-03T00:00:00Z","time":1.0,
        \\ "request":{"method":"GET","url":"http://c.test/three","headers":[]},
        \\ "response":{"status":201,"statusText":"Created","headers":[],"content":{"text":"gamma"}}}
        \\]}}
    ;
    const bad_json = "{\"log\":{\"version\":\"1.2\",\"entries\":[{\"startedDateTime\"";
    const path = try writeImportTempFile(allocator, "app-har", har_json);
    defer allocator.free(path);
    defer std.fs.cwd().deleteFile(path) catch {};
    const one_path = try writeImportTempFile(allocator, "app-har-one", one_json);
    defer allocator.free(one_path);
    defer std.fs.cwd().deleteFile(one_path) catch {};
    const bad_path = try writeImportTempFile(allocator, "app-har-bad", bad_json);
    defer allocator.free(bad_path);
    defer std.fs.cwd().deleteFile(bad_path) catch {};

    var app = try App.init(allocator, 8080);
    defer app.deinit();
    app.config.history.max_exchanges = 2;
    var store = try @import("../session/store.zig").SessionStore.init(allocator, .{ .capacity = 2 });
    defer store.deinit();
    app.session_store = &store;

    // Busy filter rebuild refusal.
    app.filter_rebuild_in_progress = true;
    const busy = app.executeAction(.{ .id = .import_har, .args = &.{path} });
    switch (busy) {
        .err => |diag| try std.testing.expect(std.mem.indexOf(u8, diag.message, "busy") != null),
        else => return error.ExpectedImportError,
    }
    try std.testing.expectEqual(@as(usize, 0), store.len);
    app.filter_rebuild_in_progress = false;

    // Malformed JSON aborts with a stable message and no history changes.
    const malformed = app.executeAction(.{ .id = .import_har, .args = &.{bad_path} });
    switch (malformed) {
        .err => |diag| try std.testing.expectEqualStrings("Malformed HAR JSON", diag.message),
        else => return error.ExpectedImportError,
    }
    try std.testing.expectEqual(@as(usize, 0), store.len);
    try std.testing.expectEqual(@as(usize, 0), app.events.items.len);

    // Success: store + events ordered by HAR timestamps, imported origin.
    const ok = app.executeAction(.{ .id = .import_har, .args = &.{path} });
    try std.testing.expect(ok == .ok);
    try std.testing.expect(std.mem.indexOf(u8, ok.ok, "Imported 2 exchanges") != null);
    try std.testing.expectEqual(@as(usize, 2), store.len);
    try std.testing.expectEqual(@as(usize, 2), app.events.items.len);
    try std.testing.expectEqualStrings("b.test", app.events.items[0].getHost());
    try std.testing.expectEqualStrings("a.test", app.events.items[1].getHost());
    try std.testing.expectEqual(@import("tab_bar.zig").Tab.proxy, app.active_tab);
    const snap = try store.snapshot(allocator);
    defer {
        for (snap) |*e| e.deinit();
        allocator.free(snap);
    }
    try std.testing.expectEqual(@import("../session/exchange.zig").ExchangeOrigin.imported, snap[0].origin);
    try std.testing.expectEqualStrings("b.test", snap[0].host);
    try std.testing.expectEqualStrings("a.test", snap[1].host);

    // History cap confirmation: decline leaves store unchanged.
    app.setActiveTab(.repeater);
    const cap_res = app.executeAction(.{ .id = .import_har, .args = &.{one_path} });
    switch (cap_res) {
        .needs_confirmation => |conf| {
            try std.testing.expectEqual(@import("command.zig").ActionId.import_confirm, conf.action);
            try std.testing.expect(std.mem.indexOf(u8, conf.prompt, "exceed history cap") != null);
            app.confirmation_modal = conf;
            app.handleKey(.{ .key = .char, .ch = 'n' });
        },
        else => return error.ExpectedConfirmation,
    }
    try std.testing.expectEqual(@as(usize, 2), store.len);
    try std.testing.expect(app.pending_import_har_path == null);

    // Accept confirmation: import proceeds despite cap (store evicts oldest).
    const cap_res2 = app.executeAction(.{ .id = .import_har, .args = &.{one_path} });
    switch (cap_res2) {
        .needs_confirmation => |conf| {
            app.confirmation_modal = conf;
            app.handleKey(.{ .key = .char, .ch = 'y' });
        },
        else => return error.ExpectedConfirmation,
    }
    try std.testing.expectEqual(@as(usize, 2), store.len);
    try std.testing.expect(app.pending_import_har_path == null);
    var found_c = false;
    for (0..2) |i| {
        const slot_idx = (store.head + i) % store.slots.len;
        if (store.slots[slot_idx]) |*ex| {
            if (std.mem.eql(u8, ex.host, "c.test")) found_c = true;
        }
    }
    try std.testing.expect(found_c);
    try std.testing.expect(app.status_message != null);
    try std.testing.expect(std.mem.indexOf(u8, app.status_message.?, "Imported 1 exchanges") != null);
}

test "Spec 409: keybinding overlay remaps x per context, send gestures, yank, dock isolation" {
    const allocator = std.testing.allocator;
    var app = try App.init(allocator, 8080);
    defer app.deinit();

    const KB = @import("../config/model.zig").KeybindingConfig;
    const bindings = [_]KB{
        .{ .context = @constCast("history"), .key = @constCast("x"), .action = @constCast("delete_char"), .key_line = 2 },
        .{ .context = @constCast("editor"), .key = @constCast("x"), .action = @constCast("unbound"), .key_line = 6 },
        .{ .context = @constCast("global"), .key = @constCast("<C-s>"), .action = @constCast("unbound"), .key_line = 10 },
        .{ .context = @constCast("global"), .key = @constCast("<C-Enter>"), .action = @constCast("yank"), .key_line = 14 },
    };
    try std.testing.expect(app.applyKeybindingConfig(&bindings));

    app.setActiveTab(.repeater);
    const mgr = app.repeater_manager.?;
    const tab = mgr.getSelectedTab().?;

    // Editor context: x is unbound and falls through to the history default
    // (toggle_intercept). Proxy-only actions are inert in Repeater, so the
    // key is consumed without touching the buffer or reporting a Proxy error.
    app.focus_ring.set(.request);
    app.status_message = null;
    app.handleKey(.{ .key = .char, .ch = 'x' });
    const after_editor = try tab.editor.document.buffer.toOwnedSlice(allocator);
    defer allocator.free(after_editor);
    try std.testing.expectEqualStrings("GET / HTTP/1.1\r\nHost: example.com\r\n\r\n", after_editor);
    try std.testing.expect(app.status_message == null);

    // History context: x is remapped to delete_char (a no-op outside an
    // editor) instead of toggling interception.
    app.focus_ring.set(.history);
    app.status_message = null;
    app.handleKey(.{ .key = .char, .ch = 'x' });
    const after_history = try tab.editor.document.buffer.toOwnedSlice(allocator);
    defer allocator.free(after_history);
    try std.testing.expectEqualStrings(after_editor, after_history);
    try std.testing.expect(app.status_message == null);

    // Send gesture remaps: <C-s> unbound does nothing; <C-Enter> yanks.
    app.focus_ring.set(.request);
    app.handleKey(.{ .key = .char, .ch = 's', .modifiers = .{ .ctrl = true } });
    try std.testing.expectEqual(@as(usize, 0), tab.history.items.len);
    app.status_message = null;
    app.handleKey(.{ .key = .enter, .modifiers = .{ .ctrl = true } });
    try std.testing.expectEqual(@as(usize, 0), tab.history.items.len);
    try std.testing.expect(app.status_message != null);
    try std.testing.expect(std.mem.indexOf(u8, app.status_message.?, "Yank") != null or
        std.mem.indexOf(u8, app.status_message.?, "Clipboard") != null);

    // Dock is never affected by the keybinding overlay.
    app.handleKey(.{ .key = .char, .ch = ':' });
    try std.testing.expectEqual(@import("vim.zig").Mode.command, app.mode);
    app.handleKey(.{ .key = .char, .ch = 'x' });
    try std.testing.expectEqualStrings(":x", app.dock.getText());
    app.handleKey(.{ .key = .escape });
    try std.testing.expectEqual(@import("vim.zig").Mode.normal, app.mode);

    // Settings Keybindings section lists overlay entries with origin.
    app.setActiveTab(.settings);
    app.terminal.cols = 120;
    app.terminal.rows = 40;
    const frame = try renderAppFrameAlloc(&app, allocator);
    defer allocator.free(frame);
    const plain = try stripAnsiAlloc(allocator, frame);
    defer allocator.free(plain);
    try std.testing.expect(std.mem.indexOf(u8, plain, "KEYBINDINGS") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain, "history: x -> delete_char  [config]") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain, "[default]") != null);

    // Invalid reload keeps the previous working keymap.
    const bad = [_]KB{
        .{ .context = @constCast("history"), .key = @constCast("x"), .action = @constCast("bogus_action"), .key_line = 3 },
    };
    try std.testing.expect(!app.applyKeybindingConfig(&bad));
    try std.testing.expect(std.mem.indexOf(u8, app.status_message.?, "Unknown keybinding action") != null);
    // Previous map still works: history x is delete_char, not intercept.
    app.setActiveTab(.repeater);
    app.focus_ring.set(.history);
    app.status_message = null;
    app.handleKey(.{ .key = .char, .ch = 'x' });
    try std.testing.expect(app.status_message == null);
}

test "Spec 406: plugin command appears in dock with PLUGIN label, runs, help works, telemetry marks event" {
    const allocator = std.testing.allocator;
    const plugin_mod = @import("../plugin/mod.zig");

    var reg = plugin_mod.PluginRegistry.init(allocator);
    defer reg.deinit();
    const paths = try allocator.alloc([]u8, 1);
    paths[0] = try allocator.dupe(u8, "zig-out/lib/logger.so");
    var pcfg = @import("../config/model.zig").PluginsConfig{
        .enabled = true,
        .paths = paths,
        .hook_timeout_ms = 25,
    };
    defer pcfg.deinit(allocator);
    reg.loadFromConfig(pcfg, null);
    try std.testing.expectEqual(@as(usize, 1), reg.stats.loaded);

    var app = try App.init(allocator, 8080);
    defer app.deinit();
    app.plugins = &reg;
    app.terminal.cols = 140;
    app.terminal.rows = 40;

    // Dock suggestions include the namespaced command with PLUGIN scope.
    app.mode = .command;
    app.dock.setText(":log");
    const sug_frame = try renderAppFrameAlloc(&app, allocator);
    defer allocator.free(sug_frame);
    const sug_plain = try stripAnsiAlloc(allocator, sug_frame);
    defer allocator.free(sug_plain);
    try std.testing.expect(std.mem.indexOf(u8, sug_plain, ":logger:stats") != null);
    try std.testing.expect(std.mem.indexOf(u8, sug_plain, "PLUGIN") != null);

    // Typed command executes end-to-end through the dock.
    app.dock.setText(":logger:stats");
    app.handleKey(.{ .key = .enter });
    try std.testing.expectEqual(@import("vim.zig").Mode.normal, app.mode);
    try std.testing.expect(app.status_message != null);
    try std.testing.expect(std.mem.indexOf(u8, app.status_message.?, "logger: 0 requests, 0 responses") != null);
    try std.testing.expectEqual(@as(usize, 0), app.dock.input_len);

    // Plugin-registered help topic opens in the help overlay.
    app.mode = .command;
    app.dock.setText(":help logger");
    app.handleKey(.{ .key = .enter });
    try std.testing.expect(app.help_overlay != null);
    try std.testing.expectEqualStrings("logger", app.help_overlay.?.topic.name);
    try std.testing.expect(std.mem.indexOf(u8, app.help_overlay.?.topic.body, ":logger:stats") != null);
    app.onPluginsReloaded();
    try std.testing.expect(app.help_overlay == null);

    // Telemetry bar shows loaded plugin count and last plugin event name.
    reg.setEvent("{s}: dropped request", .{"logger"});
    app.status_message = null;
    app.mode = .normal;
    app.terminal.cols = 160;
    const frame = try renderAppFrameAlloc(&app, allocator);
    defer allocator.free(frame);
    const plain = try stripAnsiAlloc(allocator, frame);
    defer allocator.free(plain);
    try std.testing.expect(std.mem.indexOf(u8, plain, "Plugins 1") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain, "logger: dropped request") != null);
}

test "Spec 407: telemetry and history show negotiated TLS/ALPN truth and H2 badge" {
    const allocator = std.testing.allocator;
    var app = try App.init(allocator, 8080);
    defer app.deinit();
    app.terminal.cols = 140;
    app.terminal.rows = 40;

    var ev = Event.init();
    ev.id = 5;
    ev.timestamp_ns = 1;
    ev.setMethod("GET");
    ev.setHost("example.com");
    ev.setPath("/h2");
    ev.status = 200;
    ev.alpn = .h2;
    ev.tls_version = .tls12;
    ev.h2_badge = .h2;
    try app.upsertEvent(ev);

    const frame = try renderAppFrameAlloc(&app, allocator);
    defer allocator.free(frame);
    const plain = try stripAnsiAlloc(allocator, frame);
    defer allocator.free(plain);
    try std.testing.expect(std.mem.indexOf(u8, plain, "TLS 1.2 h2") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain, "TLS 1.3") == null);
    try std.testing.expect(std.mem.indexOf(u8, plain, "H2") != null);
    // The default Proxy list renders only the intercept queue, so captured
    // traffic stays out of the pane; TLS/ALPN/H2 truth remains in telemetry.
    try std.testing.expect(std.mem.indexOf(u8, plain, "example.com") == null);

    // Capture history is reachable through /history, with the H2 badge.
    app.proxy_list_mode = .history;
    const frame_hist = try renderAppFrameAlloc(&app, allocator);
    defer allocator.free(frame_hist);
    const plain_hist = try stripAnsiAlloc(allocator, frame_hist);
    defer allocator.free(plain_hist);
    try std.testing.expect(std.mem.indexOf(u8, plain_hist, "1 HISTORY") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain_hist, "H2 example.com") != null);

    // H2-only error badge is textual as well.
    app.events.clearRetainingCapacity();
    ev.id = 6;
    ev.status = 502;
    ev.h2_badge = .h2_only;
    try app.upsertEvent(ev);
    const frame2 = try renderAppFrameAlloc(&app, allocator);
    defer allocator.free(frame2);
    const plain2 = try stripAnsiAlloc(allocator, frame2);
    defer allocator.free(plain2);
    try std.testing.expect(std.mem.indexOf(u8, plain2, "H2-only") != null);
}

// ---------------------------------------------------------------------------
// Repeater feedback fixes: decoded display, sanitized wire bytes, instance keys
// ---------------------------------------------------------------------------

fn gzipCompressForTest(allocator: std.mem.Allocator, input: []const u8) ![]u8 {
    var out = std.ArrayList(u8).init(allocator);
    errdefer out.deinit();
    var fbs = std.io.fixedBufferStream(input);
    try std.compress.gzip.compress(fbs.reader(), out.writer(), .{});
    return out.toOwnedSlice();
}

test "Repeater response decode refresh triggers on revision and renders readable body" {
    const allocator = std.testing.allocator;
    var app = try App.init(allocator, 8080);
    defer app.deinit();
    app.terminal.cols = 120;
    app.terminal.rows = 40;
    app.setActiveTab(.repeater);
    const mgr = app.repeater_manager.?;
    const tab = mgr.getSelectedTab().?;

    // First frame registers the tab with no response yet.
    const empty_frame = try renderAppFrameAlloc(&app, allocator);
    defer allocator.free(empty_frame);

    const body = "<html><body>UNIQUE_DECODED_MARKER readable</body></html>";
    const gz = try gzipCompressForTest(allocator, body);
    defer allocator.free(gz);

    var raw = std.ArrayList(u8).init(allocator);
    defer raw.deinit();
    try raw.writer().print("HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Encoding: gzip\r\nContent-Length: {d}\r\n\r\n", .{gz.len});
    try raw.appendSlice(gz);

    tab.response = .{
        .raw = try allocator.dupe(u8, raw.items),
        .received_at_ns = 1,
        .duration_ns = 1_000_000,
        .truncated = false,
        .status = 200,
    };
    tab.response_revision +%= 1;

    // Rendering picks up the new response revision and submits decode.
    const first = try renderAppFrameAlloc(&app, allocator);
    defer allocator.free(first);
    var waited: usize = 0;
    while (!app.repeater_is_decoded and waited < 2000) : (waited += 1) {
        std.time.sleep(1 * std.time.ns_per_ms);
        app.tick();
    }
    try std.testing.expect(app.repeater_is_decoded);

    const frame = try renderAppFrameAlloc(&app, allocator);
    defer allocator.free(frame);
    try expectExactFrameSize(frame, 120, 40);
    const plain = try stripAnsiAlloc(allocator, frame);
    defer allocator.free(plain);
    try std.testing.expect(std.mem.indexOf(u8, plain, "UNIQUE_DECODED_MARKER") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain, "Decoded GZIP · DISPLAY ONLY") != null);
}

test "Repeater wire display sanitizes binary control bytes without terminal corruption" {
    const allocator = std.testing.allocator;
    var app = try App.init(allocator, 8080);
    defer app.deinit();
    app.terminal.cols = 120;
    app.terminal.rows = 40;
    app.setActiveTab(.repeater);
    const tab = app.repeater_manager.?.getSelectedTab().?;

    const raw = "HTTP/1.1 200 OK\r\nContent-Length: 12\r\n\r\nA\x1b[2J\x07B\xff\xfeC";
    tab.response = .{
        .raw = try allocator.dupe(u8, raw),
        .received_at_ns = 1,
        .duration_ns = 1_000_000,
        .truncated = false,
        .status = 200,
    };
    tab.response_revision +%= 1;

    const frame = try renderAppFrameAlloc(&app, allocator);
    defer allocator.free(frame);
    try expectExactFrameSize(frame, 120, 40);
    try std.testing.expect(std.mem.indexOf(u8, frame, "\x1b[2J") == null);
    try std.testing.expect(std.mem.indexOfScalar(u8, frame, 0x07) == null);
    const plain = try stripAnsiAlloc(allocator, frame);
    defer allocator.free(plain);
    try std.testing.expect(std.mem.indexOf(u8, plain, "·[2J·B··C") != null);
}

test "Repeater keys ignore Proxy-only actions and report clone errors accurately" {
    const allocator = std.testing.allocator;
    var app = try App.init(allocator, 8080);
    defer app.deinit();
    app.terminal.cols = 120;
    app.terminal.rows = 40;
    app.setActiveTab(.repeater);
    const mgr = app.repeater_manager.?;
    const tabs_before = mgr.tabs.items.len;

    // r/f/d/q in Repeater must not reach Proxy clone/forward/drop/queue code.
    for ([_]u8{ 'r', 'f', 'd', 'q' }) |ch| {
        app.status_message = null;
        app.handleKey(.{ .key = .char, .ch = ch });
        try std.testing.expectEqual(@import("tab_bar.zig").Tab.repeater, app.active_tab);
        try std.testing.expectEqual(tabs_before, mgr.tabs.items.len);
        try std.testing.expect(app.status_message == null);
    }
    try std.testing.expect(!app.should_quit);

    // Proxy clone with no selectable request reports a diagnostic and does not
    // switch workspaces or create an empty Repeater tab.
    app.setActiveTab(.proxy);
    app.proxy_list_mode = .history;
    app.focus_ring.set(.history);
    app.status_message = null;
    app.handleKey(.{ .key = .char, .ch = 'r' });
    try std.testing.expectEqual(@import("tab_bar.zig").Tab.proxy, app.active_tab);
    try std.testing.expectEqual(tabs_before, mgr.tabs.items.len);
    try std.testing.expectEqualStrings("No request selected", app.status_message.?);
}

test "Repeater instance strip, t# switching, and tq confirmation popup" {
    const allocator = std.testing.allocator;
    var app = try App.init(allocator, 8080);
    defer app.deinit();
    app.terminal.cols = 120;
    app.terminal.rows = 40;
    app.setActiveTab(.repeater);
    const mgr = app.repeater_manager.?;

    _ = app.executeAction(.{ .id = .repeater_new });
    _ = app.executeAction(.{ .id = .repeater_new });
    try std.testing.expectEqual(@as(usize, 3), mgr.tabs.items.len);
    try std.testing.expectEqual(@as(usize, 2), mgr.selected_index);

    // t1 selects instance 1.
    app.handleKey(.{ .key = .char, .ch = 't' });
    app.handleKey(.{ .key = .char, .ch = '1' });
    try std.testing.expectEqual(@as(usize, 0), mgr.selected_index);
    try std.testing.expectEqualStrings("Repeater 1/3", app.status_message.?);

    // Strip appears below the module bar aligned under the Repeater tab with
    // exactly six slots: three lit (existing) and three hollow (empty).
    const frame = try renderAppFrameAlloc(&app, allocator);
    defer allocator.free(frame);
    try expectExactFrameSize(frame, 120, 40);
    const plain = try stripAnsiAlloc(allocator, frame);
    defer allocator.free(plain);
    try std.testing.expect(std.mem.indexOf(u8, plain, "3 Repeater 1") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain, "▬ ▬ ▬ ▭ ▭ ▭") != null);

    // t2 selects instance 2; out-of-range t6 reports diagnostic and keeps selection.
    app.handleKey(.{ .key = .char, .ch = 't' });
    app.handleKey(.{ .key = .char, .ch = '2' });
    try std.testing.expectEqual(@as(usize, 1), mgr.selected_index);
    try std.testing.expectEqualStrings("Repeater 2/3", app.status_message.?);
    app.handleKey(.{ .key = .char, .ch = 't' });
    app.handleKey(.{ .key = .char, .ch = '6' });
    try std.testing.expectEqual(@as(usize, 1), mgr.selected_index);
    try std.testing.expectEqualStrings("No Repeater instance", app.status_message.?);

    // tq opens the Proxy-style bordered CONFIRM popup; n cancels safely.
    app.handleKey(.{ .key = .char, .ch = 't' });
    app.handleKey(.{ .key = .char, .ch = 'q' });
    try std.testing.expect(app.confirmation_modal != null);
    try std.testing.expectEqual(@as(?usize, 1), mgr.pending_close_index);
    try std.testing.expectEqual(@as(usize, 3), mgr.tabs.items.len);
    const confirm_frame = try renderAppFrameAlloc(&app, allocator);
    defer allocator.free(confirm_frame);
    try expectExactFrameSize(confirm_frame, 120, 40);
    const confirm_plain = try stripAnsiAlloc(allocator, confirm_frame);
    defer allocator.free(confirm_plain);
    try std.testing.expect(std.mem.indexOf(u8, confirm_plain, "CONFIRM") != null);
    try std.testing.expect(std.mem.indexOf(u8, confirm_plain, "Close Repeater instance 2? [y/N]") != null);
    try std.testing.expect(std.mem.indexOf(u8, confirm_plain, "Press y to confirm") != null);
    app.handleKey(.{ .key = .char, .ch = 'n' });
    try std.testing.expect(app.confirmation_modal == null);
    try std.testing.expect(mgr.pending_close_index == null);
    try std.testing.expectEqual(@as(usize, 3), mgr.tabs.items.len);

    // y actually closes the selected instance.
    app.handleKey(.{ .key = .char, .ch = 't' });
    app.handleKey(.{ .key = .char, .ch = 'q' });
    app.handleKey(.{ .key = .char, .ch = 'y' });
    try std.testing.expect(app.confirmation_modal == null);
    try std.testing.expectEqual(@as(usize, 2), mgr.tabs.items.len);
}

test "Repeater tq default is remappable via keybindings config" {
    const allocator = std.testing.allocator;
    var app = try App.init(allocator, 8080);
    defer app.deinit();
    app.terminal.cols = 120;
    app.terminal.rows = 40;
    app.setActiveTab(.repeater);
    app.focus_ring.set(.response);
    const mgr = app.repeater_manager.?;
    _ = app.executeAction(.{ .id = .repeater_new });

    const KB = @import("../config/model.zig").KeybindingConfig;
    const bindings = [_]KB{
        .{ .context = @constCast("history"), .key = @constCast("tq"), .action = @constCast("unbound"), .key_line = 1 },
        .{ .context = @constCast("history"), .key = @constCast("c"), .action = @constCast("close_repeater_tab"), .key_line = 2 },
    };
    try std.testing.expect(app.applyKeybindingConfig(&bindings));
    try std.testing.expectEqual(@as(usize, 1), mgr.selected_index);
    app.handleKey(.{ .key = .char, .ch = 't' });
    app.handleKey(.{ .key = .char, .ch = '1' });
    try std.testing.expectEqual(@as(usize, 0), mgr.selected_index);

    app.handleKey(.{ .key = .char, .ch = 't' });
    app.handleKey(.{ .key = .char, .ch = 'q' });
    try std.testing.expect(app.confirmation_modal == null);
    try std.testing.expectEqual(@as(usize, 2), mgr.tabs.items.len);

    app.handleKey(.{ .key = .char, .ch = 'c' });
    try std.testing.expect(app.confirmation_modal != null);
    try std.testing.expect(std.mem.indexOf(u8, app.confirmation_modal.?.prompt, "Close Repeater instance") != null);
}

test "Repeater invalid edited request reports diagnostic and keeps frame stable" {
    const allocator = std.testing.allocator;
    var app = try App.init(allocator, 8080);
    defer app.deinit();
    app.terminal.cols = 120;
    app.terminal.rows = 40;
    app.setActiveTab(.repeater);
    const tab = app.repeater_manager.?.getSelectedTab().?;

    _ = tab.editor.document.buffer.deleteBefore(tab.editor.document.buffer.len());
    try tab.editor.document.buffer.insert("GET`/ HTTP/1.1\r\nHost: example.com\r\n\r\n");
    const res = app.executeAction(.{ .id = .repeater_send });
    switch (res) {
        .err => |diag| try std.testing.expect(std.mem.indexOf(u8, diag.message, "Request not sent") != null),
        else => return error.ExpectedValidationError,
    }
    try std.testing.expectEqual(@import("../repeater/model.zig").SendState.failed, tab.state);

    const frame = try renderAppFrameAlloc(&app, allocator);
    defer allocator.free(frame);
    try expectExactFrameSize(frame, 120, 40);
}

// ---------------------------------------------------------------------------
// Repeater feedback round 2: /find, /replays, /render, diff modal
// ---------------------------------------------------------------------------

test "Repeater /find opens response picker, highlights selected match, and ignores Proxy history" {
    const allocator = std.testing.allocator;
    var app = try App.init(allocator, 8080);
    defer app.deinit();
    app.terminal.cols = 120;
    app.terminal.rows = 40;
    app.setActiveTab(.repeater);
    const tab = app.repeater_manager.?.getSelectedTab().?;

    const raw = "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: 70\r\n\r\n" ++
        "<html><body><p>MARKER_ONE</p><p>MARKER_ONE again</p><p>RESPONSE_ONLY</p></body></html>";
    tab.response = .{
        .raw = try allocator.dupe(u8, raw),
        .received_at_ns = 1,
        .duration_ns = 1_000_000,
        .truncated = false,
        .status = 200,
    };
    tab.response_revision +%= 1;

    // A Proxy event with a different marker must never appear in Repeater /find.
    var ev = Event.init();
    ev.id = 77;
    ev.setMethod("GET");
    ev.setHost("proxy.example");
    ev.setPath("/PROXY_ONLY");
    try app.upsertEvent(ev);

    // Repeater /find opens the same bottom picker, scoped to the response text.
    _ = app.executeAction(.{ .id = .proxy_find, .args = &.{"MARKER_ONE"} });
    try std.testing.expect(app.picker.active);
    try std.testing.expectEqual(@import("picker.zig").Kind.repeater_find, app.picker.kind);
    try std.testing.expectEqual(@as(usize, 2), app.picker.items_len);
    try std.testing.expectEqual(@as(usize, 5), app.picker.items[0].response_line);
    try std.testing.expect(app.picker.items[0].match_len == "MARKER_ONE".len);
    try std.testing.expectEqualStrings("L5 col 16", app.picker.items[0].label());
    try std.testing.expectEqual(@as(usize, 5), app.picker.items[1].response_line);
    try std.testing.expectEqualStrings("L5 col 33", app.picker.items[1].label());

    const open_frame = try renderAppFrameAlloc(&app, allocator);
    defer allocator.free(open_frame);
    try expectExactFrameSize(open_frame, 120, 40);
    const open_plain = try stripAnsiAlloc(allocator, open_frame);
    defer allocator.free(open_plain);
    try std.testing.expect(std.mem.indexOf(u8, open_plain, "FIND  2 matches") != null);
    try std.testing.expect(std.mem.indexOf(u8, open_plain, "MARKER_ONE") != null);
    try std.testing.expect(std.mem.indexOf(u8, open_plain, "PROXY_ONLY") == null);

    // A query matching only Proxy traffic yields no Repeater matches.
    app.handleKey(.{ .key = .escape });
    _ = app.executeAction(.{ .id = .proxy_find, .args = &.{"PROXY_ONLY"} });
    try std.testing.expectEqual(@as(usize, 0), app.picker.items_len);
    app.handleKey(.{ .key = .escape });

    // Reopen, pick the second occurrence, and Enter highlights it in the response.
    _ = app.executeAction(.{ .id = .proxy_find, .args = &.{"MARKER_ONE"} });
    app.handleKey(.{ .key = .down });
    try std.testing.expectEqual(@as(usize, 1), app.picker.selected);
    try std.testing.expectEqual(@as(usize, 5), app.picker.items[1].response_line);
    const expected_match_start = app.picker.items[1].match_start;
    app.handleKey(.{ .key = .enter });
    try std.testing.expect(!app.picker.active);
    try std.testing.expectEqual(@import("pane.zig").PaneType.response, app.focus_ring.active());
    try std.testing.expect(app.repeater_find_match != null);
    try std.testing.expectEqual(expected_match_start, app.repeater_find_match.?.start);
    try std.testing.expect(std.mem.indexOf(u8, app.status_message.?, "line 5") != null);

    const highlighted_frame = try renderAppFrameAlloc(&app, allocator);
    defer allocator.free(highlighted_frame);
    try expectExactFrameSize(highlighted_frame, 120, 40);
    const highlighted_plain = try stripAnsiAlloc(allocator, highlighted_frame);
    defer allocator.free(highlighted_plain);
    try std.testing.expect(std.mem.indexOf(u8, highlighted_plain, "MARKER_ONE") != null);
    try std.testing.expect(std.mem.indexOf(u8, highlighted_frame, @import("theme.zig").Theme.ACCENT_BG) != null);
}

fn appendReplayHistory(
    allocator: std.mem.Allocator,
    tab: *@import("../repeater/model.zig").RepeaterTab,
    request: []const u8,
    response: []const u8,
) !void {
    const rec = @import("../repeater/model.zig").SendRecord{
        .request_raw = try allocator.dupe(u8, request),
        .response = @import("../repeater/model.zig").ResponseRecord{
            .raw = try allocator.dupe(u8, response),
            .received_at_ns = 1,
            .duration_ns = 25 * std.time.ns_per_ms,
            .truncated = false,
            .status = 200,
        },
        .started_at_ns = 1,
        .error_message = null,
    };
    try tab.addHistory(rec);
}

test "Repeater /replays picker previews requests, uses modal warning, and loads permanently" {
    const allocator = std.testing.allocator;
    var app = try App.init(allocator, 8080);
    defer app.deinit();
    app.terminal.cols = 120;
    app.terminal.rows = 40;
    app.setActiveTab(.repeater);
    const mgr = app.repeater_manager.?;
    const tab = mgr.getSelectedTab().?;

    try appendReplayHistory(allocator, tab,
        "GET /first HTTP/1.1\r\nHost: replay.test\r\n\r\n",
        "HTTP/1.1 200 OK\r\nContent-Length: 9\r\n\r\nfirstbody");
    try appendReplayHistory(allocator, tab,
        "GET /second HTTP/1.1\r\nHost: replay.test\r\n\r\n",
        "HTTP/1.1 200 OK\r\nContent-Length: 10\r\n\r\nsecondbody");
    tab.editor.dirty = true;

    // /history no longer exists on Repeater; /replays opens the history picker.
    const hist_res = app.executeAction(.{ .id = .proxy_history });
    try std.testing.expect(hist_res == .err);
    try std.testing.expect(std.mem.indexOf(u8, hist_res.err.message, "/replays") != null);

    const open_res = app.executeAction(.{ .id = .repeater_history });
    try std.testing.expect(open_res == .ok);
    try std.testing.expect(app.picker.active);
    try std.testing.expectEqual(@import("picker.zig").Kind.replays, app.picker.kind);
    try std.testing.expectEqual(@as(usize, 2), app.picker.items_len);
    try std.testing.expectEqual(@as(?usize, 0), app.picker.items[0].history_index);

    // Highlighting entry #1 previews its request on the left immediately.
    const frame1 = try renderAppFrameAlloc(&app, allocator);
    defer allocator.free(frame1);
    try expectExactFrameSize(frame1, 120, 40);
    const plain1 = try stripAnsiAlloc(allocator, frame1);
    defer allocator.free(plain1);
    try std.testing.expect(std.mem.indexOf(u8, plain1, "REPLAYS  2 entries") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain1, "Preview #1") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain1, "    1 GET /second HTTP/1.1") != null);

    // Moving selection updates the request-side preview to the older entry.
    app.handleKey(.{ .key = .down });
    try std.testing.expectEqual(@as(usize, 1), app.picker.selected);
    const frame2 = try renderAppFrameAlloc(&app, allocator);
    defer allocator.free(frame2);
    const plain2 = try stripAnsiAlloc(allocator, frame2);
    defer allocator.free(plain2);
    try std.testing.expect(std.mem.indexOf(u8, plain2, "Preview #2") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain2, "    1 GET /first HTTP/1.1") != null);

    // Enter with unsent edits opens the bordered CONFIRM popup, not a status prompt.
    app.handleKey(.{ .key = .enter });
    try std.testing.expect(app.confirmation_modal != null);
    try std.testing.expect(app.picker.active);
    try std.testing.expect(std.mem.indexOf(u8, app.confirmation_modal.?.prompt, "Replace unsent edits") != null);
    const confirm_frame = try renderAppFrameAlloc(&app, allocator);
    defer allocator.free(confirm_frame);
    try expectExactFrameSize(confirm_frame, 120, 40);
    const confirm_plain = try stripAnsiAlloc(allocator, confirm_frame);
    defer allocator.free(confirm_plain);
    try std.testing.expect(std.mem.indexOf(u8, confirm_plain, "CONFIRM") != null);
    try std.testing.expect(std.mem.indexOf(u8, confirm_plain, "Press y to confirm") != null);

    // n cancels, keeps the picker open and leaves the editor alone.
    app.handleKey(.{ .key = .char, .ch = 'n' });
    try std.testing.expect(app.confirmation_modal == null);
    try std.testing.expect(app.picker.active);
    const before_bytes = try tab.editor.document.buffer.toOwnedSlice(allocator);
    defer allocator.free(before_bytes);
    try std.testing.expect(std.mem.indexOf(u8, before_bytes, "GET / HTTP/1.1") != null);

    // Enter again then y commits the selected replay permanently.
    app.handleKey(.{ .key = .enter });
    try std.testing.expect(app.confirmation_modal != null);
    app.handleKey(.{ .key = .char, .ch = 'y' });
    try std.testing.expect(!app.picker.active);
    try std.testing.expect(app.confirmation_modal == null);
    try std.testing.expectEqual(@import("pane.zig").PaneType.request, app.focus_ring.active());
    const loaded = try tab.editor.document.buffer.toOwnedSlice(allocator);
    defer allocator.free(loaded);
    try std.testing.expect(std.mem.startsWith(u8, loaded, "GET /first HTTP/1.1"));
    try std.testing.expect(tab.response != null);
    try std.testing.expect(std.mem.indexOf(u8, tab.response.?.raw, "firstbody") != null);

    // A clean editor commits the next replay without a confirmation popup.
    const open2 = app.executeAction(.{ .id = .repeater_history });
    try std.testing.expect(open2 == .ok);
    app.handleKey(.{ .key = .enter });
    try std.testing.expect(app.confirmation_modal == null);
    try std.testing.expect(!app.picker.active);
    const loaded2 = try tab.editor.document.buffer.toOwnedSlice(allocator);
    defer allocator.free(loaded2);
    try std.testing.expect(std.mem.startsWith(u8, loaded2, "GET /second HTTP/1.1"));
}

test "Repeater response highlights HTML/JSON, wraps long lines, and /render formats" {
    const allocator = std.testing.allocator;
    var app = try App.init(allocator, 8080);
    defer app.deinit();
    app.terminal.cols = 120;
    app.terminal.rows = 40;
    app.setActiveTab(.repeater);
    const tab = app.repeater_manager.?.getSelectedTab().?;

    const long_a = "A" ** 220;
    const html_body = "<html><body><div class=\"box\">" ++ long_a ++ "TAIL_TOKEN</div></body></html>";
    var html_raw = std.ArrayList(u8).init(allocator);
    defer html_raw.deinit();
    try html_raw.writer().print("HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: {d}\r\n\r\n{s}", .{ html_body.len, html_body });
    tab.response = .{
        .raw = try allocator.dupe(u8, html_raw.items),
        .received_at_ns = 1,
        .duration_ns = 1_000_000,
        .truncated = false,
        .status = 200,
    };
    tab.response_revision +%= 1;

    const frame = try renderAppFrameAlloc(&app, allocator);
    defer allocator.free(frame);
    try expectExactFrameSize(frame, 120, 40);
    const plain = try stripAnsiAlloc(allocator, frame);
    defer allocator.free(plain);
    try std.testing.expect(std.mem.indexOf(u8, plain, "<html>") != null);
    // Long single-line HTML wraps so the tail is reachable without clipping.
    try std.testing.expect(std.mem.indexOf(u8, plain, "TAIL_TOKEN") != null);
    // HTML tags/attributes are syntax-highlighted.
    try std.testing.expect(std.mem.indexOf(u8, frame, @import("theme.zig").Theme.FG_SYNTAX_KEY) != null);

    // Scrolling response keeps working across wrapped rows.
    app.focus_ring.set(.response);
    app.handleKey(.{ .key = .char, .ch = 'j' });
    try std.testing.expectEqual(@as(usize, 1), app.repeater_response_scroll_offset);

    // JSON response: highlighting plus /render formatting with human-readable lines.
    const json_body = "{\"alpha\":1,\"beta\":\"two\"}";
    var json_raw = std.ArrayList(u8).init(allocator);
    defer json_raw.deinit();
    try json_raw.writer().print("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n{s}", .{ json_body.len, json_body });
    if (tab.response) |*r| r.deinit(allocator);
    tab.response = .{
        .raw = try allocator.dupe(u8, json_raw.items),
        .received_at_ns = 1,
        .duration_ns = 1_000_000,
        .truncated = false,
        .status = 200,
    };
    tab.response_revision +%= 1;
    const json_frame = try renderAppFrameAlloc(&app, allocator);
    defer allocator.free(json_frame);
    try std.testing.expect(std.mem.indexOf(u8, json_frame, @import("theme.zig").Theme.FG_SYNTAX_KEY) != null);
    const json_plain = try stripAnsiAlloc(allocator, json_frame);
    defer allocator.free(json_plain);
    try std.testing.expect(std.mem.indexOf(u8, json_plain, "\"alpha\":1") != null);

    const render_on = app.executeAction(.{ .id = .repeater_pretty });
    try std.testing.expect(render_on == .ok);
    try std.testing.expectEqualStrings("Render mode on", render_on.ok);
    try std.testing.expect(tab.render_mode);
    const pretty_frame = try renderAppFrameAlloc(&app, allocator);
    defer allocator.free(pretty_frame);
    try expectExactFrameSize(pretty_frame, 120, 40);
    const pretty_plain = try stripAnsiAlloc(allocator, pretty_frame);
    defer allocator.free(pretty_plain);
    try std.testing.expect(std.mem.indexOf(u8, pretty_plain, "\"alpha\": 1") != null);
    try std.testing.expect(std.mem.indexOf(u8, pretty_plain, "\"beta\": \"two\"") != null);

    const render_off = app.executeAction(.{ .id = .repeater_pretty });
    try std.testing.expect(render_off == .ok);
    try std.testing.expectEqualStrings("Render mode off", render_off.ok);
    try std.testing.expect(!tab.render_mode);
}

test "Repeater /diff modal decodes compressed responses and stays side by side" {
    const allocator = std.testing.allocator;
    var app = try App.init(allocator, 8080);
    defer app.deinit();
    app.terminal.cols = 120;
    app.terminal.rows = 40;
    app.setActiveTab(.repeater);
    const tab = app.repeater_manager.?.getSelectedTab().?;

    const body_old = "<html><body>OLD_FLAG</body></html>";
    const body_new = "<html><body>NEW_FLAG</body></html>";
    const gz_old = try gzipCompressForTest(allocator, body_old);
    defer allocator.free(gz_old);
    const gz_new = try gzipCompressForTest(allocator, body_new);
    defer allocator.free(gz_new);

    var resp_old = std.ArrayList(u8).init(allocator);
    defer resp_old.deinit();
    try resp_old.writer().print("HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Encoding: gzip\r\nContent-Length: {d}\r\n\r\n", .{gz_old.len});
    try resp_old.appendSlice(gz_old);
    var resp_new = std.ArrayList(u8).init(allocator);
    defer resp_new.deinit();
    try resp_new.writer().print("HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Encoding: gzip\r\nContent-Length: {d}\r\n\r\n", .{gz_new.len});
    try resp_new.appendSlice(gz_new);

    try appendSpec403Send(allocator, tab, "GET /one HTTP/1.1\r\nHost: a\r\n\r\n", resp_old.items, 10);
    try appendSpec403Send(allocator, tab, "GET /two HTTP/1.1\r\nHost: a\r\n\r\n", resp_new.items, 12);

    const res = app.executeAction(.{ .id = .repeater_diff });
    try std.testing.expect(res == .ok);
    const frame = try renderAppFrameAlloc(&app, allocator);
    defer allocator.free(frame);
    try expectExactFrameSize(frame, 120, 40);
    const plain = try stripAnsiAlloc(allocator, frame);
    defer allocator.free(plain);
    try std.testing.expect(std.mem.indexOf(u8, plain, " DIFF ") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain, "older (left) │ newer (right)") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain, "OLD_FLAG") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain, "NEW_FLAG") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain, "1 REQUEST") == null);
    try std.testing.expect(std.mem.indexOf(u8, plain, "2 RESPONSE") == null);
    // Change row is side-by-side: both readable bodies appear on one row.
    var lines = std.mem.splitScalar(u8, plain, '\n');
    var side_by_side = false;
    while (lines.next()) |line| {
        if (std.mem.indexOf(u8, line, "OLD_FLAG") != null and std.mem.indexOf(u8, line, "NEW_FLAG") != null) {
            side_by_side = true;
            break;
        }
    }
    try std.testing.expect(side_by_side);
}

test "Repeater invalid send with an existing response shows the diagnostic" {
    const allocator = std.testing.allocator;
    var app = try App.init(allocator, 8080);
    defer app.deinit();
    app.terminal.cols = 120;
    app.terminal.rows = 40;
    app.setActiveTab(.repeater);
    const tab = app.repeater_manager.?.getSelectedTab().?;

    const old_raw = "HTTP/1.1 200 OK\r\nContent-Length: 12\r\n\r\nOLD_RESPONSE";
    tab.response = .{
        .raw = try allocator.dupe(u8, old_raw),
        .received_at_ns = 1,
        .duration_ns = 1_000_000,
        .truncated = false,
        .status = 200,
    };
    tab.response_revision +%= 1;
    tab.state = .complete;

    _ = tab.editor.document.buffer.deleteBefore(tab.editor.document.buffer.len());
    try tab.editor.document.buffer.insert("GET`/ HTTP/1.1\r\nHost: example.com\r\n\r\n");
    const res = app.executeAction(.{ .id = .repeater_send });
    try std.testing.expect(res == .err);
    try std.testing.expectEqual(@import("../repeater/model.zig").SendState.failed, tab.state);
    try std.testing.expect(tab.response != null);

    const frame = try renderAppFrameAlloc(&app, allocator);
    defer allocator.free(frame);
    try expectExactFrameSize(frame, 120, 40);
    const plain = try stripAnsiAlloc(allocator, frame);
    defer allocator.free(plain);
    try std.testing.expect(std.mem.indexOf(u8, plain, "FAILED") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain, "Request not sent") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain, "OLD_RESPONSE") == null);

    const status_frame = try renderAppFrameAlloc(&app, allocator);
    defer allocator.free(status_frame);
    const status_plain = try stripAnsiAlloc(allocator, status_frame);
    defer allocator.free(status_plain);
    try std.testing.expect(std.mem.indexOf(u8, status_plain, "Request not sent") != null);
}
