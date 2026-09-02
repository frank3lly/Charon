const std = @import("std");
const app_mod = @import("app.zig");
const view_mod = @import("view.zig");
const terminal_mod = @import("terminal.zig");
const Event = @import("../event/event.zig").Event;

const App = app_mod.App;
const ANSI = view_mod.ANSI;
const formatSize = view_mod.formatSize;
const renderFrame = view_mod.renderFrame;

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

test "Quit handling on 'q' and Ctrl-C" {
    const allocator = std.testing.allocator;
    var app = try App.init(allocator, 8080);
    defer app.deinit();

    try std.testing.expect(!app.should_quit);
    app.handleKey(.{ .key = .char, .ch = 'q' });
    try std.testing.expect(app.should_quit);

    app.should_quit = false;
    app.handleKey(.{ .key = .ctrl_c });
    try std.testing.expect(app.should_quit);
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

    try renderFrame(writer, 80, 24, 8080, &sample_events, 0, 0);
    const written = fbs.getWritten();
    try std.testing.expect(written.len > 0);
    try std.testing.expect(std.mem.indexOf(u8, written, "Charon v0.1.0") != null);
    try std.testing.expect(std.mem.indexOf(u8, written, "8080") != null);
    try std.testing.expect(std.mem.indexOf(u8, written, "example.com") != null);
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
