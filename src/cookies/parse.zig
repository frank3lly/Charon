const std = @import("std");

pub const SameSite = enum {
    none,
    lax,
    strict,
};

pub const SetCookie = struct {
    name: []const u8,
    value: []const u8,
    domain: ?[]const u8 = null,
    path: ?[]const u8 = null,
    /// Absolute expiry (unix seconds) from Max-Age (preferred) or Expires.
    expires_at: ?i64 = null,
    secure: bool = false,
    http_only: bool = false,
    same_site: ?SameSite = null,
};

fn isControl(c: u8) bool {
    return c < 0x20 or c == 0x7F;
}

fn isValidCookieName(name: []const u8) bool {
    if (name.len == 0) return false;
    for (name) |c| {
        if (isControl(c) or c == ' ' or c == '\t') return false;
        switch (c) {
            '(', ')', '<', '>', '@', ',', ';', ':', '\\', '"', '/', '[', ']', '?', '=', '{', '}' => return false,
            else => {},
        }
    }
    return true;
}

fn isValidDomain(domain: []const u8) bool {
    if (domain.len == 0) return false;
    for (domain) |c| {
        if (isControl(c) or c == ' ' or c == '\t' or c == '/' or c == '\\' or c == ';' or c == ',' or c == '"' or c == '\'') return false;
    }
    return true;
}

/// Splits a header segment on ';' while keeping quoted strings intact.
fn nextSegment(input: []const u8, pos: *usize) ?[]const u8 {
    if (pos.* >= input.len) return null;
    const start = pos.*;
    var in_quotes = false;
    var escaped = false;
    var i = start;
    while (i < input.len) : (i += 1) {
        const c = input[i];
        if (escaped) {
            escaped = false;
            continue;
        }
        if (in_quotes and c == '\\') {
            escaped = true;
            continue;
        }
        if (c == '"') {
            in_quotes = !in_quotes;
            continue;
        }
        if (c == ';' and !in_quotes) {
            pos.* = i + 1;
            return std.mem.trim(u8, input[start..i], " \t");
        }
    }
    pos.* = input.len;
    return std.mem.trim(u8, input[start..], " \t");
}

fn trimQuotes(raw: []const u8) ?[]const u8 {
    if (raw.len == 0) return raw;
    if (raw[0] != '"') {
        if (std.mem.indexOfScalar(u8, raw, '"') != null) return null;
        return raw;
    }
    if (raw.len < 2 or raw[raw.len - 1] != '"') return null;
    return raw[1 .. raw.len - 1];
}

/// Parses one Set-Cookie header value (the text after "Set-Cookie:").
/// Malformed pairs return null and increment `malformed`.
pub fn parseSetCookie(header: []const u8, now_secs: i64, malformed: *u64) ?SetCookie {
    var pos: usize = 0;
    const first = nextSegment(header, &pos) orelse {
        malformed.* += 1;
        return null;
    };
    if (first.len == 0) {
        malformed.* += 1;
        return null;
    }
    const eq = std.mem.indexOfScalar(u8, first, '=') orelse {
        malformed.* += 1;
        return null;
    };
    const name = std.mem.trim(u8, first[0..eq], " \t");
    const raw_val = std.mem.trim(u8, first[eq + 1 ..], " \t");
    if (!isValidCookieName(name)) {
        malformed.* += 1;
        return null;
    }
    const value = trimQuotes(raw_val) orelse {
        malformed.* += 1;
        return null;
    };
    for (value) |c| {
        if (isControl(c)) {
            malformed.* += 1;
            return null;
        }
    }

    var cookie = SetCookie{ .name = name, .value = value };
    var expires_from_date: ?i64 = null;
    var expires_from_max_age: ?i64 = null;

    while (nextSegment(header, &pos)) |segment| {
        if (segment.len == 0) continue;
        const aeq = std.mem.indexOfScalar(u8, segment, '=');
        const attr_name = std.mem.trim(u8, if (aeq) |k| segment[0..k] else segment, " \t");
        const attr_val = if (aeq) |k| std.mem.trim(u8, segment[k + 1 ..], " \t") else "";

        if (std.ascii.eqlIgnoreCase(attr_name, "Domain")) {
            var d = attr_val;
            if (d.len > 0 and d[0] == '.') d = d[1..];
            if (!isValidDomain(d)) {
                malformed.* += 1;
                return null;
            }
            cookie.domain = d;
        } else if (std.ascii.eqlIgnoreCase(attr_name, "Path")) {
            if (attr_val.len > 0 and attr_val[0] == '/') cookie.path = attr_val;
        } else if (std.ascii.eqlIgnoreCase(attr_name, "Expires")) {
            if (parseHttpDate(attr_val)) |ts| expires_from_date = ts;
        } else if (std.ascii.eqlIgnoreCase(attr_name, "Max-Age")) {
            const ma = std.fmt.parseInt(i64, attr_val, 10) catch continue;
            if (ma <= 0) {
                expires_from_max_age = now_secs - 1;
            } else if (std.math.add(i64, now_secs, ma)) |ts| {
                expires_from_max_age = ts;
            } else |_| {
                expires_from_max_age = std.math.maxInt(i64);
            }
        } else if (std.ascii.eqlIgnoreCase(attr_name, "Secure")) {
            cookie.secure = true;
        } else if (std.ascii.eqlIgnoreCase(attr_name, "HttpOnly")) {
            cookie.http_only = true;
        } else if (std.ascii.eqlIgnoreCase(attr_name, "SameSite")) {
            if (std.ascii.eqlIgnoreCase(attr_val, "none")) {
                cookie.same_site = .none;
            } else if (std.ascii.eqlIgnoreCase(attr_val, "lax")) {
                cookie.same_site = .lax;
            } else if (std.ascii.eqlIgnoreCase(attr_val, "strict")) {
                cookie.same_site = .strict;
            }
        }
    }

    cookie.expires_at = expires_from_max_age orelse expires_from_date;
    return cookie;
}

/// Extracts and parses every Set-Cookie header from a raw HTTP response.
/// Malformed cookies are skipped and counted in `malformed`.
pub fn parseResponseSetCookies(
    allocator: std.mem.Allocator,
    raw_response: []const u8,
    now_secs: i64,
    malformed: *u64,
) ![]SetCookie {
    var list = std.ArrayList(SetCookie).init(allocator);
    errdefer list.deinit();

    const line_end = std.mem.indexOfScalar(u8, raw_response, '\n') orelse return list.toOwnedSlice();
    var header_end = raw_response.len;
    if (std.mem.indexOfPos(u8, raw_response, line_end + 1, "\r\n\r\n")) |idx| {
        header_end = idx;
    } else if (std.mem.indexOfPos(u8, raw_response, line_end + 1, "\n\n")) |idx| {
        header_end = idx;
    }

    var i = line_end + 1;
    while (i < header_end) {
        const next_nl = std.mem.indexOfScalarPos(u8, raw_response[0..header_end], i, '\n') orelse header_end;
        var line = raw_response[i..next_nl];
        if (line.len > 0 and line[line.len - 1] == '\r') line = line[0 .. line.len - 1];
        i = if (next_nl < header_end) next_nl + 1 else header_end;
        if (line.len == 0) continue;
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const name = std.mem.trim(u8, line[0..colon], " \t");
        if (!std.ascii.eqlIgnoreCase(name, "Set-Cookie")) continue;
        const value = std.mem.trim(u8, line[colon + 1 ..], " \t");
        if (parseSetCookie(value, now_secs, malformed)) |sc| {
            try list.append(sc);
        }
    }
    return list.toOwnedSlice();
}

const month_names = [_][]const u8{
    "Jan", "Feb", "Mar", "Apr", "May", "Jun",
    "Jul", "Aug", "Sep", "Oct", "Nov", "Dec",
};

fn parseMonth(token: []const u8) ?u32 {
    for (month_names, 1..) |m, idx| {
        if (std.ascii.eqlIgnoreCase(token, m)) return @intCast(idx);
    }
    return null;
}

fn daysFromCivil(year_in: i64, month: u32, day: u32) i64 {
    var y = year_in;
    if (month <= 2) y -= 1;
    const era = @divFloor(y, 400);
    const yoe = y - era * 400;
    const mp: i64 = @as(i64, month) + (if (month > 2) @as(i64, -3) else @as(i64, 9));
    const doy = @divTrunc(153 * mp + 2, 5) + @as(i64, day) - 1;
    const doe = yoe * 365 + @divTrunc(yoe, 4) - @divTrunc(yoe, 100) + doy;
    return era * 146097 + doe - 719468;
}

fn parseTimeToken(token: []const u8) ?struct { h: u32, m: u32, s: u32 } {
    const c1 = std.mem.indexOfScalar(u8, token, ':') orelse return null;
    const c2 = std.mem.indexOfScalarPos(u8, token, c1 + 1, ':') orelse return null;
    const h = std.fmt.parseInt(u32, token[0..c1], 10) catch return null;
    const m = std.fmt.parseInt(u32, token[c1 + 1 .. c2], 10) catch return null;
    const s = std.fmt.parseInt(u32, token[c2 + 1 ..], 10) catch return null;
    if (h > 23 or m > 59 or s > 60) return null;
    return .{ .h = h, .m = m, .s = @min(s, 59) };
}

/// Parses HTTP cookie date formats (RFC 1123 with optional weekday, RFC 850,
/// and asctime) into unix seconds. Invalid dates return null.
pub fn parseHttpDate(input: []const u8) ?i64 {
    const text = std.mem.trim(u8, input, " \t");
    if (text.len == 0) return null;

    var tokens: [8][]const u8 = undefined;
    var count: usize = 0;
    var it = std.mem.tokenizeAny(u8, text, " \t");
    while (it.next()) |tok| {
        if (count >= tokens.len) return null;
        tokens[count] = tok;
        count += 1;
    }

    var day: u32 = 0;
    var month: u32 = 0;
    var year: i64 = 0;
    var time_tok: []const u8 = "";

    if (count >= 2 and std.mem.indexOfScalar(u8, tokens[0], ',') != null) {
        if (std.mem.indexOfScalar(u8, tokens[1], '-') != null) {
            // RFC 850: Sunday, 06-Nov-94 08:49:37 GMT
            if (count < 4) return null;
            var parts = std.mem.splitScalar(u8, tokens[1], '-');
            const d_s = parts.next() orelse return null;
            const m_s = parts.next() orelse return null;
            const y_s = parts.next() orelse return null;
            if (parts.next() != null) return null;
            day = std.fmt.parseInt(u32, d_s, 10) catch return null;
            month = parseMonth(m_s) orelse return null;
            const yy = std.fmt.parseInt(i64, y_s, 10) catch return null;
            year = if (yy >= 70) 1900 + yy else 2000 + yy;
            time_tok = tokens[2];
        } else {
            // RFC 1123: Wed, 21 Oct 2015 07:28:00 GMT
            if (count < 6) return null;
            day = std.fmt.parseInt(u32, tokens[1], 10) catch return null;
            month = parseMonth(tokens[2]) orelse return null;
            year = std.fmt.parseInt(i64, tokens[3], 10) catch return null;
            time_tok = tokens[4];
        }
    } else if (count >= 5 and parseMonth(tokens[1]) != null) {
        // asctime: Wed Oct 21 07:28:00 2015
        month = parseMonth(tokens[1]).?;
        day = std.fmt.parseInt(u32, tokens[2], 10) catch return null;
        time_tok = tokens[3];
        year = std.fmt.parseInt(i64, tokens[4], 10) catch return null;
    } else {
        // No weekday: 21 Oct 2015 07:28:00 GMT
        if (count < 5) return null;
        day = std.fmt.parseInt(u32, tokens[0], 10) catch return null;
        month = parseMonth(tokens[1]) orelse return null;
        year = std.fmt.parseInt(i64, tokens[2], 10) catch return null;
        time_tok = tokens[3];
    }

    if (day < 1 or day > 31 or month < 1 or month > 12 or year < 1601 or year > 9999) return null;
    const t = parseTimeToken(time_tok) orelse return null;
    const days = daysFromCivil(year, month, day);
    return days * 86400 + @as(i64, t.h) * 3600 + @as(i64, t.m) * 60 + @as(i64, t.s);
}
