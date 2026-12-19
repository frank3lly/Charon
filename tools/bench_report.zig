const std = @import("std");

// Spec 410 §3.2: compares a fresh `zig build bench-400` run (fresh.json)
// against the committed baseline (baseline.json) and exits non-zero when any
// shared metric regresses by more than 20%. Both inputs are the single-line
// JSON object printed as the last line of the bench suite.
//
// Usage: zig build bench-report -- fresh.json baseline.json
// (fresh path required; baseline defaults to
//  bench/baseline-linux-x86_64.json when omitted.)

const regression_threshold: f64 = 1.20;
// "Higher is worse" metrics: a 20% *increase* regresses.
const lower_is_better = [_][]const u8{
    "first_run_ca_gen_ms",
    "startup_to_accept_ms",
    "first_frame_ms",
    "bench_rss_idle_kb",
    "bench_rss_10k_kb",
    "proxy_p50_ms",
    "proxy_p95_ms",
    "proxy_p99_ms",
};
// "Higher is better" metrics: a 20% *decrease* regresses.
const higher_is_better = [_][]const u8{
    "proxy_req_per_s",
    "render_frames_per_s",
    "fuzzer_jobs_per_s",
};

/// The bench prints several lines; the metric object is the line starting
/// with '{'. Returns a slice into `text`.
fn findMetricLine(text: []const u8) ![]const u8 {
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line_raw| {
        const line = std.mem.trim(u8, line_raw, " \t\r");
        if (line.len > 0 and line[0] == '{') return line;
    }
    return error.MissingMetricObject;
}

fn isLowerBetter(metric: []const u8) bool {
    for (lower_is_better) |m| {
        if (std.mem.eql(u8, m, metric)) return true;
    }
    return false;
}

fn isHigherBetter(metric: []const u8) bool {
    for (higher_is_better) |m| {
        if (std.mem.eql(u8, m, metric)) return true;
    }
    return false;
}

pub fn main() !u8 {
    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();
    const stdout = std.io.getStdOut().writer();

    var args = try std.process.argsWithAllocator(allocator);
    defer args.deinit();
    _ = args.skip(); // executable

    const fresh_path = args.next() orelse {
        try stdout.print("usage: bench_report <fresh.json> [baseline.json]\n", .{});
        return 2;
    };
    const baseline_path = args.next() orelse "bench/baseline-linux-x86_64.json";

    var fresh_text_buf: [65536]u8 = undefined;
    var baseline_text_buf: [65536]u8 = undefined;

    const fresh_text = try readFileAllocFixed(fresh_path, &fresh_text_buf);
    const baseline_text = try readFileAllocFixed(baseline_path, &baseline_text_buf);

    // Managed parses: the object maps borrow memory owned by these values,
    // so both stay alive until the end of main.
    const fresh_parsed = try std.json.parseFromSlice(std.json.Value, allocator, try findMetricLine(fresh_text), .{});
    defer fresh_parsed.deinit();
    const baseline_parsed = try std.json.parseFromSlice(std.json.Value, allocator, try findMetricLine(baseline_text), .{});
    defer baseline_parsed.deinit();

    const fresh_json = switch (fresh_parsed.value) {
        .object => |o| o,
        else => return error.BadJson,
    };
    const baseline_json = switch (baseline_parsed.value) {
        .object => |o| o,
        else => return error.BadJson,
    };

    var regressions: usize = 0;
    var checked: usize = 0;
    var missing: usize = 0;

    try stdout.print("\n=== Charon bench report (threshold 20%) ===\n", .{});

    var it = baseline_json.iterator();
    while (it.next()) |entry| {
        const metric = entry.key_ptr.*;
        const baseline_val = switch (entry.value_ptr.*) {
            .float => |f| f,
            .integer => |i| @as(f64, @floatFromInt(i)),
            else => continue,
        };
        // A baseline metric missing from the fresh run means the bench
        // stopped measuring it — that must be visible, not silently green.
        const fresh_val_maybe = fresh_json.get(metric) orelse {
            try stdout.print("  {s:<28} baseline {d:>12.3}  fresh -- (MISSING from fresh run)\n", .{ metric, baseline_val });
            missing += 1;
            continue;
        };
        const fresh_val = switch (fresh_val_maybe) {
            .float => |f| f,
            .integer => |i| @as(f64, @floatFromInt(i)),
            else => continue,
        };
        checked += 1;

        if (baseline_val <= 0) continue;
        const ratio = fresh_val / baseline_val;
        var status: []const u8 = "ok";
        if (isLowerBetter(metric) and ratio > regression_threshold) {
            status = "REGRESSION";
            regressions += 1;
        } else if (isHigherBetter(metric) and ratio < (1.0 / regression_threshold)) {
            status = "REGRESSION";
            regressions += 1;
        } else if (!isLowerBetter(metric) and !isHigherBetter(metric)) {
            // Unknown metric: warn on big swings either way, never fail.
            if (ratio > regression_threshold or ratio < (1.0 / regression_threshold)) {
                status = "WARN (unknown metric)";
            }
        }

        try stdout.print("  {s:<28} baseline {d:>12.3}  fresh {d:>12.3}  x{d:.2}  {s}\n", .{
            metric,
            baseline_val,
            fresh_val,
            ratio,
            status,
        });
    }

    try stdout.print("\n{d} metric(s) checked; {d} regression(s); {d} missing.\n", .{ checked, regressions, missing });
    if (missing > 0) {
        try stdout.print("WARNING: baseline metric(s) absent from the fresh run; fix the bench or update the baseline.\n", .{});
    }
    if (regressions > 0) {
        try stdout.print("FAILED: fix the regression or update the baseline with justification in the same PR.\n", .{});
        return 1;
    }
    try stdout.print("PASS\n", .{});
    return 0;
}

fn readFileAllocFixed(path: []const u8, buf: []u8) ![]const u8 {
    const fd = try std.fs.cwd().openFile(path, .{});
    defer fd.close();
    const n = try fd.readAll(buf);
    if (n == buf.len) return error.FileTooLarge;
    return buf[0..n];
}
