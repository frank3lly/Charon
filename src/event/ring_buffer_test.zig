const std = @import("std");
const event_mod = @import("event.zig");
const ring_buffer_mod = @import("ring_buffer.zig");

const Event = event_mod.Event;
const RingBuffer = ring_buffer_mod.RingBuffer;

test "Single-threaded publish and read" {
    const allocator = std.testing.allocator;
    const RB = RingBuffer(8);
    const ring = try RB.init(allocator);
    defer ring.deinit();

    var ev = Event.init();
    ev.setMethod("GET");
    ev.setHost("example.com");
    ev.setPath("/test");
    ev.status = 200;

    ring.publish(ev);

    var read_buf: [4]Event = undefined;
    const read_count = ring.read(&read_buf);

    try std.testing.expectEqual(@as(usize, 1), read_count);
    try std.testing.expectEqualStrings("GET", read_buf[0].getMethod());
    try std.testing.expectEqualStrings("example.com", read_buf[0].getHost());
    try std.testing.expectEqualStrings("/test", read_buf[0].getPath());
    try std.testing.expectEqual(@as(?u16, 200), read_buf[0].status);

    // Reading again from empty ring buffer should return 0
    const empty_read = ring.read(&read_buf);
    try std.testing.expectEqual(@as(usize, 0), empty_read);
}

test "Ring buffer overwrite and dropped count" {
    const allocator = std.testing.allocator;
    const RB = RingBuffer(4);
    const ring = try RB.init(allocator);
    defer ring.deinit();

    // Publish 8 events into capacity-4 buffer
    var i: usize = 0;
    while (i < 8) : (i += 1) {
        var ev = Event.init();
        var buf: [16]u8 = undefined;
        const method = std.fmt.bufPrint(&buf, "REQ_{d}", .{i}) catch "ERR";
        ev.setMethod(method);
        ring.publish(ev);
    }

    try std.testing.expect(ring.getDroppedCount() > 0);

    var read_buf: [8]Event = undefined;
    const read_count = ring.read(&read_buf);
    try std.testing.expect(read_count <= 4);
}

test "Multi-threaded concurrent producers test" {
    const allocator = std.testing.allocator;
    const RB = RingBuffer(1024);
    const ring = try RB.init(allocator);
    defer ring.deinit();

    const ThreadContext = struct {
        rb: *RB,
        thread_id: u8,
        count: usize,

        fn run(ctx: @This()) void {
            var i: usize = 0;
            while (i < ctx.count) : (i += 1) {
                var ev = Event.init();
                var method_buf: [16]u8 = undefined;
                const method = std.fmt.bufPrint(&method_buf, "T{d}_{d}", .{ ctx.thread_id, i }) catch "ERR";
                ev.setMethod(method);
                ctx.rb.publish(ev);
            }
        }
    };

    const NUM_THREADS = 4;
    const EVENTS_PER_THREAD = 250;
    var threads: [NUM_THREADS]std.Thread = undefined;

    for (0..NUM_THREADS) |i| {
        threads[i] = try std.Thread.spawn(.{}, ThreadContext.run, .{
            ThreadContext{
                .rb = ring,
                .thread_id = @intCast(i),
                .count = EVENTS_PER_THREAD,
            },
        });
    }

    for (threads) |t| {
        t.join();
    }

    var consumed_total: usize = 0;
    var drain_buf: [128]Event = undefined;
    while (true) {
        const read_count = ring.read(&drain_buf);
        if (read_count == 0) break;
        consumed_total += read_count;
    }

    try std.testing.expectEqual(@as(usize, NUM_THREADS * EVENTS_PER_THREAD), consumed_total);
}

test "Ring buffer preserves caller Event ID" {
    const allocator = std.testing.allocator;
    const RB = RingBuffer(8);
    const ring = try RB.init(allocator);
    defer ring.deinit();

    var ev1 = Event.init();
    ev1.id = 41;
    ev1.setMethod("GET");
    ring.publish(ev1);

    var ev2 = Event.init();
    ev2.id = 99;
    ev2.setMethod("POST");
    ring.publish(ev2);

    var read_buf: [4]Event = undefined;
    const count = ring.read(&read_buf);

    try std.testing.expectEqual(@as(usize, 2), count);
    try std.testing.expectEqual(@as(u64, 41), read_buf[0].id);
    try std.testing.expectEqual(@as(u64, 99), read_buf[1].id);
}
