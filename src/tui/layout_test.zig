const std = @import("std");
const layout = @import("layout.zig");
const Rect = layout.Rect;
const Layout = layout.Layout;
const computeLayout = layout.computeLayout;

test "Layout computes constraints correctly" {
    const parent = Rect{ .x = 0, .y = 0, .width = 100, .height = 100 };
    var out: [2]Rect = undefined;

    computeLayout(parent, .{
        .direction = .vertical,
        .constraints = &.{
            .{ .ratio = .{ .num = 40, .den = 100 } },
            .{ .ratio = .{ .num = 60, .den = 100 } },
        },
    }, &out);

    try std.testing.expectEqual(@as(u16, 40), out[0].width);
    try std.testing.expectEqual(@as(u16, 0), out[0].x);
    try std.testing.expectEqual(@as(u16, 60), out[1].width);
    try std.testing.expectEqual(@as(u16, 40), out[1].x);
    try std.testing.expectEqual(@as(u16, 100), out[0].height);
    try std.testing.expectEqual(@as(u16, 100), out[1].height);
}

test "Layout computes 5-row shell rectangles at 80x24, 100x30, and 120x40" {
    const sizes = [_][2]u16{
        .{ 80, 24 },
        .{ 100, 30 },
        .{ 120, 40 },
    };

    for (sizes) |sz| {
        const parent = Rect{ .x = 0, .y = 0, .width = sz[0], .height = sz[1] };
        var rows: [5]Rect = undefined;

        // Row 1: Module Bar (1)
        // Row 2: Action Bar (1)
        // Row 3: Workspace (remaining)
        // Row 4: Telemetry Bar (1)
        // Row 5: Command Dock (1)
        computeLayout(parent, .{
            .direction = .horizontal,
            .constraints = &.{
                .{ .fixed = 1 },
                .{ .fixed = 1 },
                .{ .ratio = .{ .num = 1, .den = 1 } },
                .{ .fixed = 1 },
                .{ .fixed = 1 },
            },
        }, &rows);

        try std.testing.expectEqual(@as(u16, 1), rows[0].height);
        try std.testing.expectEqual(@as(u16, 0), rows[0].y);

        try std.testing.expectEqual(@as(u16, 1), rows[1].height);
        try std.testing.expectEqual(@as(u16, 1), rows[1].y);

        try std.testing.expectEqual(sz[1] - 4, rows[2].height);
        try std.testing.expectEqual(@as(u16, 2), rows[2].y);

        try std.testing.expectEqual(@as(u16, 1), rows[3].height);
        try std.testing.expectEqual(sz[1] - 2, rows[3].y);

        try std.testing.expectEqual(@as(u16, 1), rows[4].height);
        try std.testing.expectEqual(sz[1] - 1, rows[4].y);

        // All rows must have parent width
        for (rows) |r| {
            try std.testing.expectEqual(sz[0], r.width);
        }
    }
}

test "Proxy 36/64 split distributes odd-width remainder without overlap" {
    const workspace = Rect{ .x = 0, .y = 2, .width = 125, .height = 20 };
    var cols: [2]Rect = undefined;

    computeLayout(workspace, .{
        .direction = .vertical,
        .constraints = &.{
            .{ .ratio = .{ .num = 36, .den = 100 } },
            .{ .ratio = .{ .num = 64, .den = 100 } },
        },
    }, &cols);

    // 125 * 36 / 100 = 45; 125 * 64 / 100 = 80; sum = 125
    try std.testing.expectEqual(@as(u16, 45), cols[0].width);
    try std.testing.expectEqual(@as(u16, 80), cols[1].width);
    try std.testing.expectEqual(cols[0].right(), cols[1].x);
    try std.testing.expectEqual(@as(u16, 125), cols[1].right());
}

test "Layout clamps when parent space is small" {
    const parent = Rect{ .x = 0, .y = 0, .width = 10, .height = 5 };
    var out: [3]Rect = undefined;

    computeLayout(parent, .{
        .direction = .horizontal,
        .constraints = &.{
            .{ .fixed = 3 },
            .{ .fixed = 3 },
            .{ .fixed = 3 },
        },
    }, &out);

    try std.testing.expectEqual(@as(u16, 3), out[0].height);
    try std.testing.expectEqual(@as(u16, 2), out[1].height);
    try std.testing.expectEqual(@as(u16, 0), out[2].height);
}
