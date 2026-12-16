const std = @import("std");

pub const Rect = struct {
    x: u16 = 0,
    y: u16 = 0,
    width: u16 = 0,
    height: u16 = 0,

    pub fn right(self: Rect) u16 {
        return self.x + self.width;
    }

    pub fn bottom(self: Rect) u16 {
        return self.y + self.height;
    }

    pub fn isEmpty(self: Rect) bool {
        return self.width == 0 or self.height == 0;
    }
};

pub const Direction = enum {
    vertical, // children laid out left-to-right
    horizontal, // children laid out top-to-bottom
};

pub const Constraint = union(enum) {
    fixed: u16,
    ratio: struct { num: u16, den: u16 },
    min: u16,
};

pub const Layout = struct {
    direction: Direction,
    constraints: []const Constraint,
};

/// Computes integer box rectangles for child elements given parent Rect and constraints.
pub fn computeLayout(parent: Rect, layout: Layout, out: []Rect) void {
    std.debug.assert(out.len >= layout.constraints.len);

    if (parent.width == 0 or parent.height == 0) {
        for (0..layout.constraints.len) |i| {
            out[i] = Rect{ .x = parent.x, .y = parent.y, .width = 0, .height = 0 };
        }
        return;
    }

    const total_space: u16 = switch (layout.direction) {
        .vertical => parent.width,
        .horizontal => parent.height,
    };

    var allocated_fixed: u16 = 0;
    var ratio_count: usize = 0;

    for (layout.constraints) |c| {
        switch (c) {
            .fixed => |f| allocated_fixed +|= f,
            .min => |m| allocated_fixed +|= m,
            .ratio => ratio_count += 1,
        }
    }

    const remaining_for_ratios: u16 = if (total_space > allocated_fixed)
        total_space - allocated_fixed
    else
        0;

    // Calculate sizes for each constraint
    var sizes: [16]u16 = .{0} ** 16;
    var total_ratio_allocated: u16 = 0;

    for (layout.constraints, 0..) |c, i| {
        if (i >= sizes.len) break;
        switch (c) {
            .fixed => |f| sizes[i] = f,
            .min => |m| sizes[i] = m,
            .ratio => |r| {
                if (r.den > 0 and remaining_for_ratios > 0) {
                    const calc = (@as(u32, remaining_for_ratios) * @as(u32, r.num)) / @as(u32, r.den);
                    sizes[i] = @as(u16, @intCast(calc));
                    total_ratio_allocated +|= sizes[i];
                }
            },
        }
    }

    // Distribute any integer rounding remainder to ratio children
    if (remaining_for_ratios > total_ratio_allocated and ratio_count > 0) {
        var remainder = remaining_for_ratios - total_ratio_allocated;
        for (layout.constraints, 0..) |c, i| {
            if (remainder == 0) break;
            if (c == .ratio) {
                sizes[i] += 1;
                remainder -= 1;
            }
        }
    }

    // Position children sequentially
    var current_offset: u16 = 0;
    for (layout.constraints, 0..) |_, i| {
        const available = total_space -| current_offset;
        const size = @min(sizes[i], available);

        switch (layout.direction) {
            .vertical => {
                out[i] = Rect{
                    .x = parent.x + current_offset,
                    .y = parent.y,
                    .width = size,
                    .height = parent.height,
                };
            },
            .horizontal => {
                out[i] = Rect{
                    .x = parent.x,
                    .y = parent.y + current_offset,
                    .width = parent.width,
                    .height = size,
                };
            },
        }

        current_offset +|= size;
    }
}
