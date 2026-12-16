const std = @import("std");
const search = @import("search.zig");
const SearchState = search.SearchState;
const Event = @import("../event/event.zig").Event;

test "Case-insensitive event matching on all fields" {
    var ev = Event.init();
    ev.id = 101;
    ev.setMethod("POST");
    ev.setHost("api.target.local");
    ev.setPath("/v1/auth/login");
    ev.status = 401;

    // Method match
    try std.testing.expect(search.eventMatches(&ev, "post"));
    try std.testing.expect(search.eventMatches(&ev, "POST"));

    // Host match
    try std.testing.expect(search.eventMatches(&ev, "target"));
    try std.testing.expect(search.eventMatches(&ev, "API.TARGET"));

    // Path match
    try std.testing.expect(search.eventMatches(&ev, "auth"));
    try std.testing.expect(search.eventMatches(&ev, "LOGIN"));

    // Status match
    try std.testing.expect(search.eventMatches(&ev, "401"));

    // Negative match
    try std.testing.expect(!search.eventMatches(&ev, "nonexistent"));
}

test "SearchState text matching returns correct exclusive byte ranges" {
    const allocator = std.testing.allocator;
    var state = SearchState.init(allocator);
    defer state.deinit();

    state.target = .{ .proxy_request = 1 };
    _ = state.appendSlice("token");

    const sample_text = "Authorization: Bearer token123; Refresh: token456";
    try state.updateTextMatches(sample_text);

    try std.testing.expectEqual(@as(usize, 2), state.matchCount());
    try std.testing.expectEqual(@as(usize, 22), state.text_matches.items[0].start);
    try std.testing.expectEqual(@as(usize, 27), state.text_matches.items[0].end);
    try std.testing.expectEqualStrings("token", sample_text[state.text_matches.items[0].start..state.text_matches.items[0].end]);

    try std.testing.expectEqual(@as(usize, 41), state.text_matches.items[1].start);
    try std.testing.expectEqual(@as(usize, 46), state.text_matches.items[1].end);
    try std.testing.expectEqualStrings("token", sample_text[state.text_matches.items[1].start..state.text_matches.items[1].end]);
}

test "SearchState editing reuses capacity without heap reallocation" {
    const allocator = std.testing.allocator;
    var state = SearchState.init(allocator);
    defer state.deinit();

    var events: [3]Event = undefined;
    events[0] = Event.init();
    events[0].id = 1;
    events[0].setHost("alpha.com");
    events[1] = Event.init();
    events[1].id = 2;
    events[1].setHost("beta.com");
    events[2] = Event.init();
    events[2].id = 3;
    events[2].setHost("gamma.com");

    state.target = .proxy_history;

    // Search 'a' -> matches 1, 2, 3
    _ = state.appendSlice("a");
    try state.updateEventMatches(&events);
    try std.testing.expectEqual(@as(usize, 3), state.matchCount());
    const initial_capacity = state.event_matches.capacity;

    // Search 'alpha' -> matches 1
    _ = state.appendSlice("lpha");
    try state.updateEventMatches(&events);
    try std.testing.expectEqual(@as(usize, 1), state.matchCount());
    try std.testing.expectEqual(initial_capacity, state.event_matches.capacity);
}

test "Backspace removes entire multi-byte UTF-8 codepoint" {
    const allocator = std.testing.allocator;
    var state = SearchState.init(allocator);
    defer state.deinit();

    // Append ASCII 'a'
    try std.testing.expect(state.appendCodepoint('a'));
    try std.testing.expectEqual(@as(usize, 1), state.query_len);

    // Append multi-byte '€' (U+20AC, 3 bytes)
    try std.testing.expect(state.appendCodepoint(0x20AC));
    try std.testing.expectEqual(@as(usize, 4), state.query_len);

    // Backspace should remove all 3 bytes of '€'
    try std.testing.expect(state.removeLastCodepoint());
    try std.testing.expectEqual(@as(usize, 1), state.query_len);
    try std.testing.expectEqualStrings("a", state.querySlice());

    // Backspace removes 'a'
    try std.testing.expect(state.removeLastCodepoint());
    try std.testing.expectEqual(@as(usize, 0), state.query_len);

    // Backspace on empty is no-op
    try std.testing.expect(!state.removeLastCodepoint());
}

test "Codepoint exceeding 128 bytes is rejected atomically" {
    const allocator = std.testing.allocator;
    var state = SearchState.init(allocator);
    defer state.deinit();

    // Fill with 127 'x'
    for (0..127) |_| {
        try std.testing.expect(state.appendCodepoint('x'));
    }
    try std.testing.expectEqual(@as(usize, 127), state.query_len);

    // Try to append 3-byte '€' -> should reject and keep 127 bytes
    try std.testing.expect(!state.appendCodepoint(0x20AC));
    try std.testing.expectEqual(@as(usize, 127), state.query_len);

    // Append 1-byte 'y' -> succeeds
    try std.testing.expect(state.appendCodepoint('y'));
    try std.testing.expectEqual(@as(usize, 128), state.query_len);

    // Any further append fails
    try std.testing.expect(!state.appendCodepoint('z'));
}

test "Commit and wrap-around navigation (n / N)" {
    const allocator = std.testing.allocator;
    var state = SearchState.init(allocator);
    defer state.deinit();

    var events: [3]Event = undefined;
    events[0] = Event.init();
    events[0].id = 10;
    events[0].setMethod("GET");
    events[1] = Event.init();
    events[1].id = 20;
    events[1].setMethod("GET");
    events[2] = Event.init();
    events[2].id = 30;
    events[2].setMethod("GET");

    state.target = .proxy_history;
    _ = state.appendSlice("GET");
    try state.updateEventMatches(&events);
    state.commit();

    try std.testing.expectEqual(search.Phase.committed, state.phase);
    try std.testing.expectEqual(@as(usize, 3), state.matchCount());
    try std.testing.expectEqual(@as(u64, 10), state.getActiveEventId().?);

    // Move next -> match 1 (id 20)
    _ = state.moveMatch(.next);
    try std.testing.expectEqual(@as(u64, 20), state.getActiveEventId().?);

    // Move next -> match 2 (id 30)
    _ = state.moveMatch(.next);
    try std.testing.expectEqual(@as(u64, 30), state.getActiveEventId().?);

    // Move next -> wraps around to match 0 (id 10)
    _ = state.moveMatch(.next);
    try std.testing.expectEqual(@as(u64, 10), state.getActiveEventId().?);

    // Move previous -> wraps around to match 2 (id 30)
    _ = state.moveMatch(.previous);
    try std.testing.expectEqual(@as(u64, 30), state.getActiveEventId().?);
}

test "Empty and zero-match handling does not crash or underflow" {
    const allocator = std.testing.allocator;
    var state = SearchState.init(allocator);
    defer state.deinit();

    state.target = .proxy_history;
    var events: [1]Event = undefined;
    events[0] = Event.init();
    events[0].id = 1;
    events[0].setHost("example.com");

    _ = state.appendSlice("nomatch");
    try state.updateEventMatches(&events);

    try std.testing.expectEqual(@as(usize, 0), state.matchCount());
    const disp = state.currentMatchDisplay();
    try std.testing.expectEqual(@as(usize, 0), disp.current);
    try std.testing.expectEqual(@as(usize, 0), disp.total);
    try std.testing.expect(state.moveMatch(.next) == null);
    try std.testing.expect(state.moveMatch(.previous) == null);
}
