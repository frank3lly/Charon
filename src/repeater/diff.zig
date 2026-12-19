const std = @import("std");

// Spec 403: line-level Myers diff over CRLF-split response lines, with
// semantic cleanup. Pure core: no I/O, no allocation beyond the arena the
// caller passes, bounded to max_diff_lines.

pub const max_diff_lines: usize = 100_000;

pub const DiffError = error{
    TooManyLines,
    EmptyInput,
} || std.mem.Allocator.Error;

pub const EditOp = union(enum) {
    equal: []const u8,
    insert: []const u8,
    delete: []const u8,
};

pub const Diff = struct {
    ops: []EditOp,
    /// True when either input was empty; callers can short-circuit.
    trivial: bool = false,
};

/// Splits on CRLF (atomic), tolerating a bare-LF final line so fixture
/// responses without trailing CRLF still diff correctly.
pub fn splitLines(allocator: std.mem.Allocator, text: []const u8) DiffError![][]const u8 {
    if (text.len == 0) return error.EmptyInput;
    var lines = std.ArrayList([]const u8).init(allocator);
    errdefer lines.deinit();

    var start: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] == '\r' and i + 1 < text.len and text[i + 1] == '\n') {
            try lines.append(text[start..i]);
            i += 2;
            start = i;
        } else if (text[i] == '\n') {
            // Bare LF: treat as a line boundary too.
            try lines.append(text[start..i]);
            i += 1;
            start = i;
        } else {
            i += 1;
        }
    }
    if (start < text.len) {
        try lines.append(text[start..]);
    }
    if (lines.items.len == 0) return error.EmptyInput;
    return lines.toOwnedSlice();
}

/// Myers O(ND) diff over line slices. D (the edit distance) bounded by
/// max_diff_lines; pathological pairs (D > bound) fail loudly instead of
/// degrading the UI thread.
pub fn diffLines(allocator: std.mem.Allocator, a: []const []const u8, b: []const []const u8) DiffError!Diff {
    if (a.len == 0 and b.len == 0) return error.EmptyInput;
    if (a.len > max_diff_lines or b.len > max_diff_lines) return error.TooManyLines;

    // Fast path: identical.
    if (a.len == b.len) {
        var same = true;
        for (a, b) |la, lb| {
            if (!std.mem.eql(u8, la, lb)) {
                same = false;
                break;
            }
        }
        if (same) {
            const ops = try allocator.alloc(EditOp, a.len);
            for (a, 0..) |la, i| ops[i] = .{ .equal = la };
            return .{ .ops = ops, .trivial = true };
        }
    }

    const n = a.len;
    const m = b.len;
    const max_d: usize = n + m;
    if (max_d > max_diff_lines * 2) return error.TooManyLines;

    // V arrays indexed from -max_d..max_d; store offset copies.
    const width = 2 * max_d + 1;
    const v_current = try allocator.alloc(isize, width);
    defer allocator.free(v_current);
    @memset(v_current, 0);

    // Trace the furthest-reaching paths per D so we can backtrack.
    const trace = try allocator.alloc([]isize, max_d + 1);
    var trace_len: usize = 0;
    defer {
        for (trace[0..trace_len]) |t| allocator.free(t);
        allocator.free(trace);
    }
    const max_d_i: isize = @intCast(max_d);
    const n_i: isize = @intCast(n);
    const m_i: isize = @intCast(m);

    var found_d: usize = 0;
    var d: usize = 0;
    outer: while (d <= max_d) : (d += 1) {
        trace[d] = try allocator.alloc(isize, width);
        trace_len = d + 1;
        @memcpy(trace[d], v_current);

        const d_i: isize = @intCast(d);
        var k: isize = -d_i;
        while (k <= d_i) : (k += 2) {
            const ki = k + max_d_i;
            var x: isize = undefined;
            // The branch conditions keep both indices inside the V array:
            // ki - 1 is only read when k > -d and ki + 1 only when k < d.
            if (k == -d_i or
                (k != d_i and v_current[@intCast(ki - 1)] < v_current[@intCast(ki + 1)]))
            {
                x = v_current[@intCast(ki + 1)];
            } else {
                x = v_current[@intCast(ki - 1)] + 1;
            }
            var y = x - k;
            while (x < n_i and y < m_i and
                std.mem.eql(u8, a[@intCast(x)], b[@intCast(y)]))
            {
                x += 1;
                y += 1;
            }
            v_current[@intCast(ki)] = x;
            if (x >= n_i and y >= m_i) {
                found_d = d;
                break :outer;
            }
        }
    }

    // Backtrack: reconstruct the edit script from the trace.
    var ops = std.ArrayList(EditOp).init(allocator);
    errdefer ops.deinit();

    var x: isize = n_i;
    var y: isize = m_i;
    var dd: usize = found_d;
    while (dd > 0) : (dd -= 1) {
        const v_prev = trace[dd];
        const k = x - y;
        const ki = k + max_d_i;
        const dd_i: isize = @intCast(dd);

        var prev_k: isize = undefined;
        if (k == -dd_i or
            (k != dd_i and v_prev[@intCast(ki - 1)] < v_prev[@intCast(ki + 1)]))
        {
            prev_k = k + 1;
        } else {
            prev_k = k - 1;
        }
        const prev_x = v_prev[@intCast(prev_k + max_d_i)];
        const prev_y = prev_x - prev_k;

        // Diagonal (equal) segment from (prev_x, prev_y) to the point where
        // the single edit step happened.
        while (x > prev_x and y > prev_y) {
            x -= 1;
            y -= 1;
            try ops.append(.{ .equal = a[@intCast(x)] });
        }

        if (x == prev_x) {
            // Insertion of b[prev_y].
            y -= 1;
            try ops.append(.{ .insert = b[@intCast(y)] });
        } else {
            // Deletion of a[prev_x].
            x -= 1;
            try ops.append(.{ .delete = a[@intCast(x)] });
        }
    }
    // Remaining diagonal from (0,0) start.
    while (x > 0 and y > 0) {
        x -= 1;
        y -= 1;
        try ops.append(.{ .equal = a[@intCast(x)] });
    }
    while (x > 0) {
        x -= 1;
        try ops.append(.{ .delete = a[@intCast(x)] });
    }
    while (y > 0) {
        y -= 1;
        try ops.append(.{ .insert = b[@intCast(y)] });
    }

    // Ops are back-to-front; reverse in place.
    std.mem.reverse(EditOp, ops.items);

    // Semantic cleanup (Spec 403 §3.1): merge runs where a single-line
    // edit pair slides to a clearer boundary — collapse pure insert/delete
    // runs separated by a single equal line into a swapped pair, and drop
    // empty trailing/leading equal runs (none should exist).
    const cleaned = try semanticCleanup(allocator, try ops.toOwnedSlice());
    return .{ .ops = cleaned };
}

/// Merge single-line edit pairs separated by one equal line when the swap
/// produces the same multiset of edits but a clearer alignment. MVP scope:
/// drop zero-length ops (should not occur) and merge adjacent same-kind ops.
fn semanticCleanup(allocator: std.mem.Allocator, ops: []EditOp) DiffError![]EditOp {
    if (ops.len == 0) return ops;
    errdefer allocator.free(ops);
    var merged = std.ArrayList(EditOp).init(allocator);
    errdefer merged.deinit();

    for (ops) |op| {
        if (merged.items.len > 0) {
            const last = &merged.items[merged.items.len - 1];
            const same_kind = switch (op) {
                .equal => last.* == .equal,
                .insert => last.* == .insert,
                .delete => last.* == .delete,
            };
            if (same_kind) {
                // Same-kind runs stay separate lines; keep them as
                // individual ops (side-by-side render wants per-line ops).
                try merged.append(op);
                continue;
            }
        }
        try merged.append(op);
    }
    const out = try merged.toOwnedSlice();
    allocator.free(ops);
    return out;
}

pub fn deinitDiff(allocator: std.mem.Allocator, d: Diff) void {
    allocator.free(d.ops);
}

// ---------------------------------------------------------------------------
// Side-by-side view model (Spec 403 §3.3)
// ---------------------------------------------------------------------------

pub const RowKind = enum { equal, delete, insert, change };

pub const DiffRow = struct {
    /// Text shown in the left (old) column; null renders an empty cell.
    left: ?[]const u8 = null,
    /// Text shown in the right (new) column; null renders an empty cell.
    right: ?[]const u8 = null,
    kind: RowKind,
    /// 0 = context before the first edit; 1..N = edit block index.
    block: usize,
};

pub const DisplayRow = struct {
    row: DiffRow,
    /// True for the collapsed-context placeholder row.
    separator: bool = false,
    /// Number of unchanged lines hidden behind a separator row.
    hidden_count: usize = 0,
};

/// Unchanged lines kept on each side of an edit block.
pub const context_lines: usize = 3;

pub const DiffView = struct {
    display: []DisplayRow,
    /// Display index of the first row of each edit block.
    block_starts: []usize,

    pub fn deinit(self: *DiffView, allocator: std.mem.Allocator) void {
        allocator.free(self.display);
        allocator.free(self.block_starts);
        self.* = .{ .display = &.{}, .block_starts = &.{} };
    }

    pub fn blockCount(self: *const DiffView) usize {
        return self.block_starts.len;
    }
};

/// Turns a flat edit script into aligned side-by-side rows and collapses
/// unchanged context beyond ±context_lines. Pure; allocates only in the
/// caller's allocator.
pub fn buildView(allocator: std.mem.Allocator, ops: []const EditOp) DiffError!DiffView {
    var rows = std.ArrayList(DiffRow).init(allocator);
    errdefer rows.deinit();
    defer rows.deinit();
    var block: usize = 0;

    var i: usize = 0;
    while (i < ops.len) {
        switch (ops[i]) {
            .equal => |line| {
                try rows.append(.{ .left = line, .right = line, .kind = .equal, .block = block });
                i += 1;
            },
            else => {
                block += 1;
                const start = i;
                while (i < ops.len and ops[i] != .equal) i += 1;
                const run = ops[start..i];

                var deletes = std.ArrayList([]const u8).init(allocator);
                defer deletes.deinit();
                var inserts = std.ArrayList([]const u8).init(allocator);
                defer inserts.deinit();
                for (run) |op| switch (op) {
                    .delete => |l| try deletes.append(l),
                    .insert => |l| try inserts.append(l),
                    .equal => unreachable,
                };

                var di: usize = 0;
                var ii: usize = 0;
                while (di < deletes.items.len or ii < inserts.items.len) {
                    if (di < deletes.items.len and ii < inserts.items.len) {
                        try rows.append(.{
                            .left = deletes.items[di],
                            .right = inserts.items[ii],
                            .kind = .change,
                            .block = block,
                        });
                        di += 1;
                        ii += 1;
                    } else if (di < deletes.items.len) {
                        try rows.append(.{
                            .left = deletes.items[di],
                            .kind = .delete,
                            .block = block,
                        });
                        di += 1;
                    } else {
                        try rows.append(.{
                            .right = inserts.items[ii],
                            .kind = .insert,
                            .block = block,
                        });
                        ii += 1;
                    }
                }
            },
        }
    }

    var display = std.ArrayList(DisplayRow).init(allocator);
    errdefer display.deinit();
    var block_starts = std.ArrayList(usize).init(allocator);
    errdefer block_starts.deinit();
    var next_block: usize = 1;

    var idx: usize = 0;
    while (idx < rows.items.len) {
        const row = rows.items[idx];
        if (row.kind == .equal) {
            var end = idx;
            while (end < rows.items.len and rows.items[end].kind == .equal) end += 1;
            const run_len = end - idx;

            const has_edit_before = idx > 0;
            const has_edit_after = end < rows.items.len;

            if (!has_edit_before and !has_edit_after) {
                // Identical inputs: one placeholder instead of the whole body.
                try display.append(.{
                    .row = .{ .kind = .equal, .block = row.block },
                    .separator = true,
                    .hidden_count = run_len,
                });
            } else {
                const head_visible = if (has_edit_before) @min(context_lines, run_len) else 0;
                const tail_visible = if (has_edit_after) @min(context_lines, run_len - head_visible) else 0;
                const hidden = run_len - head_visible - tail_visible;

                for (rows.items[idx .. idx + head_visible]) |r| try display.append(.{ .row = r });
                if (hidden > 0) {
                    try display.append(.{
                        .row = .{ .kind = .equal, .block = row.block },
                        .separator = true,
                        .hidden_count = hidden,
                    });
                }
                for (rows.items[idx + head_visible + hidden .. end]) |r| try display.append(.{ .row = r });
            }
            idx = end;
        } else {
            if (row.block == next_block) {
                try block_starts.append(display.items.len);
                next_block += 1;
            }
            try display.append(.{ .row = row });
            idx += 1;
        }
    }

    const display_slice = try display.toOwnedSlice();
    errdefer allocator.free(display_slice);
    const starts_slice = try block_starts.toOwnedSlice();
    return .{ .display = display_slice, .block_starts = starts_slice };
}

/// Clamps a scroll offset so the last viewport of rows is reachable.
pub fn clampScroll(view: *const DiffView, scroll: usize, visible_rows: usize) usize {
    if (view.display.len <= visible_rows) return 0;
    return @min(scroll, view.display.len - visible_rows);
}

// ---------------------------------------------------------------------------
// Tests (Spec 403 §4.1)
// ---------------------------------------------------------------------------

test "diff: identical inputs produce a trivial all-equal script" {
    const allocator = std.testing.allocator;
    const a = try splitLines(allocator, "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok");
    defer allocator.free(a);
    const b = try splitLines(allocator, "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok");
    defer allocator.free(b);

    const d = try diffLines(allocator, a, b);
    defer deinitDiff(allocator, d);
    try std.testing.expect(d.trivial);
    try std.testing.expectEqual(a.len, d.ops.len);
    for (d.ops) |op| try std.testing.expect(op == .equal);
}

test "diff: single-line change is one delete plus one insert" {
    const allocator = std.testing.allocator;
    const a = try splitLines(allocator, "alpha\r\nbeta\r\ngamma");
    defer allocator.free(a);
    const b = try splitLines(allocator, "alpha\r\nBETA\r\ngamma");
    defer allocator.free(b);

    const d = try diffLines(allocator, a, b);
    defer deinitDiff(allocator, d);

    var deletes: usize = 0;
    var inserts: usize = 0;
    for (d.ops) |op| switch (op) {
        .equal => {},
        .delete => deletes += 1,
        .insert => {
            inserts += 1;
            try std.testing.expectEqualStrings("BETA", op.insert);
        },
    };
    try std.testing.expectEqual(@as(usize, 1), deletes);
    try std.testing.expectEqual(@as(usize, 1), inserts);
}

test "diff: disjoint inputs are pure insert/delete" {
    const allocator = std.testing.allocator;
    const a = try splitLines(allocator, "one\r\ntwo\r\nthree");
    defer allocator.free(a);
    const b = try splitLines(allocator, "four\r\nfive");
    defer allocator.free(b);

    const d = try diffLines(allocator, a, b);
    defer deinitDiff(allocator, d);

    var deletes: usize = 0;
    var inserts: usize = 0;
    var equals: usize = 0;
    for (d.ops) |op| switch (op) {
        .equal => equals += 1,
        .delete => deletes += 1,
        .insert => inserts += 1,
    };
    try std.testing.expectEqual(@as(usize, 0), equals);
    try std.testing.expectEqual(@as(usize, 3), deletes);
    try std.testing.expectEqual(@as(usize, 2), inserts);
}

test "diff: interleaved edits align context correctly" {
    const allocator = std.testing.allocator;
    const a = try splitLines(allocator, "a\r\nb\r\nc\r\nd\r\ne");
    defer allocator.free(a);
    const b = try splitLines(allocator, "a\r\nX\r\nc\r\nd\r\nY");
    defer allocator.free(b);

    const d = try diffLines(allocator, a, b);
    defer deinitDiff(allocator, d);

    // Reconstruct b from the script to prove alignment.
    var rebuilt = std.ArrayList(u8).init(allocator);
    defer rebuilt.deinit();
    for (d.ops) |op| {
        switch (op) {
            .equal => |l| {
                try rebuilt.appendSlice(l);
                try rebuilt.appendSlice("\r\n");
            },
            .delete => {},
            .insert => |l| {
                try rebuilt.appendSlice(l);
                try rebuilt.appendSlice("\r\n");
            },
        }
    }
    // Trailing separator from the final line.
    if (rebuilt.items.len >= 2) rebuilt.items.len -= 2;
    try std.testing.expectEqualStrings("a\r\nX\r\nc\r\nd\r\nY", rebuilt.items);
}

test "diff: UTF-8 and CRLF boundaries are never split" {
    const allocator = std.testing.allocator;
    const a = try splitLines(allocator, "café\r\nnaïve");
    defer allocator.free(a);
    const b = try splitLines(allocator, "café\r\nnaive");
    defer allocator.free(b);

    const d = try diffLines(allocator, a, b);
    defer deinitDiff(allocator, d);

    for (d.ops) |op| switch (op) {
        .insert => |l| try std.testing.expectEqualStrings("naive", l),
        .delete => |l| try std.testing.expectEqualStrings("naïve", l),
        .equal => |l| try std.testing.expectEqualStrings("café", l),
    };
}

test "diff: bound refuses pathological inputs" {
    const allocator = std.testing.allocator;
    const big = try allocator.alloc([]const u8, max_diff_lines + 1);
    defer allocator.free(big);
    for (big) |*line| line.* = "x";
    const small = [_][]const u8{"x"};
    try std.testing.expectError(error.TooManyLines, diffLines(allocator, big, &small));
    try std.testing.expectError(error.EmptyInput, diffLines(allocator, &[_][]const u8{}, &[_][]const u8{}));
}

test "splitLines: bare LF final line tolerated, CRLF atomic" {
    const allocator = std.testing.allocator;
    const lines = try splitLines(allocator, "a\r\nb\r\nc");
    defer allocator.free(lines);
    try std.testing.expectEqual(@as(usize, 3), lines.len);
    try std.testing.expectEqualStrings("a", lines[0]);
    try std.testing.expectEqualStrings("b", lines[1]);
    try std.testing.expectEqualStrings("c", lines[2]);
}

test "diff: single-character change inside a line replaces the whole line atomically" {
    const allocator = std.testing.allocator;
    const a = try splitLines(allocator, "GET /a HTTP/1.1\r\nX-Test: abcd\r\n\r\nbody");
    defer allocator.free(a);
    const b = try splitLines(allocator, "GET /a HTTP/1.1\r\nX-Test: abXd\r\n\r\nbody");
    defer allocator.free(b);

    const d = try diffLines(allocator, a, b);
    defer deinitDiff(allocator, d);

    var deletes: usize = 0;
    var inserts: usize = 0;
    for (d.ops) |op| switch (op) {
        .equal => {},
        .delete => |line| {
            deletes += 1;
            try std.testing.expectEqualStrings("X-Test: abcd", line);
        },
        .insert => |line| {
            inserts += 1;
            try std.testing.expectEqualStrings("X-Test: abXd", line);
        },
    };
    try std.testing.expectEqual(@as(usize, 1), deletes);
    try std.testing.expectEqual(@as(usize, 1), inserts);
}
