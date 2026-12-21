const std = @import("std");

pub const ApplyError = error{
    MalformedRequest,
    OutOfMemory,
};

fn headerTerminator(wire: []const u8) ?struct { idx: usize, len: usize } {
    if (std.mem.indexOf(u8, wire, "\r\n\r\n")) |idx| return .{ .idx = idx, .len = 4 };
    if (std.mem.indexOf(u8, wire, "\n\n")) |idx| return .{ .idx = idx, .len = 2 };
    return null;
}

fn lineEnding(wire: []const u8, header_end: usize) []const u8 {
    if (std.mem.indexOf(u8, wire[0..header_end], "\r\n") != null) return "\r\n";
    return "\n";
}

/// Extracts the origin-form path from a serialized request's request line.
pub fn extractRequestPath(wire: []const u8) []const u8 {
    const line_end = std.mem.indexOfAny(u8, wire, "\r\n") orelse wire.len;
    const line = wire[0..line_end];
    const first_space = std.mem.indexOfScalar(u8, line, ' ') orelse return "/";
    const rest = line[first_space + 1 ..];
    const second_space = std.mem.indexOfScalar(u8, rest, ' ') orelse rest.len;
    var target = rest[0..second_space];
    if (std.mem.indexOf(u8, target, "://")) |scheme_end| {
        const after = target[scheme_end + 3 ..];
        if (std.mem.indexOfScalar(u8, after, '/')) |slash| {
            target = after[slash..];
        } else {
            target = "/";
        }
    }
    if (target.len == 0) return "/";
    return target;
}

/// Extracts the Host header value from a raw/serialized request, if present.
pub fn extractHost(wire: []const u8) ?[]const u8 {
    const end = (headerTerminator(wire) orelse return null).idx;
    const first_nl = std.mem.indexOfScalar(u8, wire[0..end], '\n') orelse return null;
    var i = first_nl + 1;
    while (i < end) {
        const next_nl = std.mem.indexOfScalarPos(u8, wire[0..end], i, '\n') orelse end;
        var line = wire[i..next_nl];
        if (line.len > 0 and line[line.len - 1] == '\r') line = line[0 .. line.len - 1];
        i = if (next_nl < end) next_nl + 1 else end;
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const name = std.mem.trim(u8, line[0..colon], " \t");
        if (std.ascii.eqlIgnoreCase(name, "Host")) {
            return std.mem.trim(u8, line[colon + 1 ..], " \t");
        }
    }
    return null;
}

fn cookieNamesContain(value: []const u8, name: []const u8) bool {
    var it = std.mem.splitScalar(u8, value, ';');
    while (it.next()) |pair_raw| {
        const pair = std.mem.trim(u8, pair_raw, " \t");
        const eq = std.mem.indexOfScalar(u8, pair, '=') orelse continue;
        const n = std.mem.trim(u8, pair[0..eq], " \t");
        if (std.mem.eql(u8, n, name)) return true;
    }
    return false;
}

/// Merges `jar_header` pairs into the request's Cookie header(s), keeping any
/// manual Cookie header values authoritative: manually present names are
/// never duplicated or overwritten, and remaining jar cookies are appended.
/// If the request has no Cookie header, a new `Cookie:` header is inserted.
pub fn applyCookieHeader(
    allocator: std.mem.Allocator,
    wire: []const u8,
    jar_header: []const u8,
) ApplyError![]u8 {
    if (jar_header.len == 0) return allocator.dupe(u8, wire);

    const term = headerTerminator(wire) orelse return error.MalformedRequest;
    const nl = lineEnding(wire, term.idx);

    const first_nl = std.mem.indexOfScalar(u8, wire[0..term.idx], '\n') orelse return error.MalformedRequest;
    var i = first_nl + 1;
    var cookie_line_start: ?usize = null;
    var cookie_value_start: ?usize = null;
    var cookie_line_end: ?usize = null;
    while (i < term.idx) {
        const next_nl = std.mem.indexOfScalarPos(u8, wire[0..term.idx], i, '\n') orelse term.idx;
        var line_end = next_nl;
        if (line_end > i and wire[line_end - 1] == '\r') line_end -= 1;
        const line = wire[i..line_end];
        if (line.len > 0) {
            const colon = std.mem.indexOfScalar(u8, line, ':') orelse {
                i = if (next_nl < term.idx) next_nl + 1 else term.idx;
                continue;
            };
            const name = std.mem.trim(u8, line[0..colon], " \t");
            if (std.ascii.eqlIgnoreCase(name, "Cookie")) {
                cookie_line_start = i;
                cookie_value_start = i + colon + 1;
                cookie_line_end = line_end;
                break;
            }
        }
        i = if (next_nl < term.idx) next_nl + 1 else term.idx;
    }

    // Determine manual cookie header value (if present) and build extra jar pairs.
    var extra = std.ArrayList(u8).init(allocator);
    defer extra.deinit();
    if (cookie_value_start) |vs| {
        const manual = wire[vs..cookie_line_end.?];
        var it = std.mem.splitScalar(u8, jar_header, ';');
        while (it.next()) |pair_raw| {
            const pair = std.mem.trim(u8, pair_raw, " \t");
            if (pair.len == 0) continue;
            const eq = std.mem.indexOfScalar(u8, pair, '=') orelse continue;
            const n = std.mem.trim(u8, pair[0..eq], " \t");
            if (cookieNamesContain(manual, n)) continue;
            if (extra.items.len > 0) try extra.appendSlice("; ");
            try extra.appendSlice(pair);
        }
    } else {
        try extra.appendSlice(jar_header);
    }
    if (extra.items.len == 0) return allocator.dupe(u8, wire);

    var out = std.ArrayList(u8).init(allocator);
    errdefer out.deinit();
    if (cookie_value_start) |vs| {
        // Preserve the manual header prefix (name, colon, leading spaces).
        try out.appendSlice(wire[0..vs]);
        const manual_trimmed_right = std.mem.trimRight(u8, wire[vs..cookie_line_end.?], " \t");
        try out.appendSlice(manual_trimmed_right);
        if (manual_trimmed_right.len > 0) {
            try out.appendSlice("; ");
        } else {
            try out.append(' ');
        }
        try out.appendSlice(extra.items);
        try out.appendSlice(wire[cookie_line_end.?..]);
    } else {
        const insert_at = term.idx;
        try out.appendSlice(wire[0..insert_at]);
        try out.appendSlice(nl);
        try out.appendSlice("Cookie: ");
        try out.appendSlice(extra.items);
        try out.appendSlice(wire[insert_at..]);
    }
    return try out.toOwnedSlice();
}

/// Counts cookie pairs in a jar header (used for the fuzzer baseline badge).
pub fn countPairs(jar_header: []const u8) usize {
    if (jar_header.len == 0) return 0;
    var count: usize = 1;
    for (jar_header) |c| {
        if (c == ';') count += 1;
    }
    return count;
}
