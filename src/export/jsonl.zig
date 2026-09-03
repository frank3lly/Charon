const std = @import("std");
const ExportSnapshot = @import("snapshot.zig").ExportSnapshot;
const SnapshotEntry = @import("snapshot.zig").SnapshotEntry;

pub fn formatRfc3339(timestamp_ms: i64, buf: *[32]u8) []const u8 {
    const ts_sec: u64 = if (timestamp_ms > 0) @intCast(@divFloor(timestamp_ms, 1000)) else 0;
    const rem_ms: u16 = if (timestamp_ms > 0) @intCast(@mod(timestamp_ms, 1000)) else 0;

    const epoch_secs = std.time.epoch.EpochSeconds{ .secs = ts_sec };
    const epoch_day = epoch_secs.getEpochDay();
    const year_day = epoch_day.calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    const day_secs = epoch_secs.getDaySeconds();

    const year: u16 = @intCast(year_day.year);
    const month: u8 = month_day.month.numeric();
    const day: u8 = month_day.day_index + 1;
    const hours = day_secs.getHoursIntoDay();
    const minutes = day_secs.getMinutesIntoHour();
    const seconds = day_secs.getSecondsIntoMinute();

    return std.fmt.bufPrint(buf, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}.{d:0>3}Z", .{
        year, month, day, hours, minutes, seconds, rem_ms,
    }) catch "";
}

pub fn writeJsonString(writer: anytype, str: []const u8) !void {
    try writer.writeByte('"');
    for (str) |byte| {
        switch (byte) {
            '"' => try writer.writeAll("\\\""),
            '\\' => try writer.writeAll("\\\\"),
            '\n' => try writer.writeAll("\\n"),
            '\r' => try writer.writeAll("\\r"),
            '\t' => try writer.writeAll("\\t"),
            else => {
                if (byte < 0x20) {
                    try std.fmt.format(writer, "\\u{x:0>4}", .{byte});
                } else {
                    try writer.writeByte(byte);
                }
            },
        }
    }
    try writer.writeByte('"');
}

pub fn writeBase64Json(writer: anytype, bytes: []const u8) !void {
    try writer.writeByte('"');
    var buf: [1024]u8 = undefined;
    var i: usize = 0;
    while (i + 768 <= bytes.len) : (i += 768) {
        _ = std.base64.standard.Encoder.encode(&buf, bytes[i .. i + 768]);
        try writer.writeAll(&buf);
    }
    if (i < bytes.len) {
        const rem_in = bytes[i..];
        const out_len = std.base64.standard.Encoder.calcSize(rem_in.len);
        _ = std.base64.standard.Encoder.encode(buf[0..out_len], rem_in);
        try writer.writeAll(buf[0..out_len]);
    }
    try writer.writeByte('"');
}

pub fn writeJsonl(snapshot: *const ExportSnapshot, writer: anytype) !void {
    var date_buf: [32]u8 = undefined;

    for (snapshot.entries) |*entry| {
        try writer.writeAll("{\"schemaVersion\":1,\"exchangeId\":");
        try std.fmt.format(writer, "{d}", .{entry.exchange_id});

        const started_str = formatRfc3339(entry.started_at_wall_ms, &date_buf);
        try writer.writeAll(",\"startedAt\":");
        try writeJsonString(writer, started_str);

        try writer.writeAll(",\"durationNs\":");
        if (entry.duration_ns) |dur| {
            try std.fmt.format(writer, "{d}", .{dur});
        } else {
            try writer.writeAll("null");
        }

        try writer.writeAll(",\"clientAddress\":");
        if (entry.client_address) |ca| {
            try writeJsonString(writer, ca);
        } else {
            try writer.writeAll("null");
        }

        try writer.writeAll(",\"serverAddress\":");
        if (entry.server_address) |sa| {
            try writeJsonString(writer, sa);
        } else {
            try writer.writeAll("null");
        }

        try writer.writeAll(",\"tls\":");
        try writer.writeAll(if (entry.tls) "true" else "false");

        try writer.writeAll(",\"requestComplete\":");
        try writer.writeAll(if (entry.request_complete) "true" else "false");

        try writer.writeAll(",\"requestTruncated\":");
        try writer.writeAll(if (entry.request_truncated) "true" else "false");

        try writer.writeAll(",\"responseComplete\":");
        try writer.writeAll(if (entry.response_complete) "true" else "false");

        try writer.writeAll(",\"responseTruncated\":");
        try writer.writeAll(if (entry.response_truncated) "true" else "false");

        try writer.writeAll(",\"requestRawBase64\":");
        try writeBase64Json(writer, entry.request_raw);

        try writer.writeAll(",\"responseRawBase64\":");
        if (entry.response_raw) |rr| {
            try writeBase64Json(writer, rr);
        } else {
            try writer.writeAll("null");
        }

        try writer.writeAll(",\"terminalError\":");
        if (entry.terminal_error) |te| {
            try writeJsonString(writer, te);
        } else {
            try writer.writeAll("null");
        }

        try writer.writeAll("}\n");
    }
}
