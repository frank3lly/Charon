const std = @import("std");
const version_mod = @import("../version.zig");
const ExportSnapshot = @import("snapshot.zig").ExportSnapshot;
const SnapshotEntry = @import("snapshot.zig").SnapshotEntry;
const jsonl_mod = @import("jsonl.zig");
const formatRfc3339 = jsonl_mod.formatRfc3339;
const writeJsonString = jsonl_mod.writeJsonString;
const writeBase64Json = jsonl_mod.writeBase64Json;

pub const ParsedHeader = struct {
    name: []const u8,
    value: []const u8,
};

pub const ParsedRequest = struct {
    method: []const u8 = "",
    url: []const u8 = "",
    http_version: []const u8 = "",
    query_string: []const u8 = "",
    headers_size: i64 = -1,
    body_size: i64 = -1,
    body: []const u8 = "",
    content_type: []const u8 = "",
    parse_error: ?[]const u8 = null,
};

pub const ParsedResponse = struct {
    status: u16 = 0,
    status_text: []const u8 = "",
    http_version: []const u8 = "",
    redirect_url: []const u8 = "",
    headers_size: i64 = -1,
    body_size: i64 = -1,
    body: []const u8 = "",
    content_type: []const u8 = "",
    parse_error: ?[]const u8 = null,
};

fn findHeaderTerminator(raw: []const u8) ?usize {
    if (std.mem.indexOf(u8, raw, "\r\n\r\n")) |idx| {
        return idx + 4;
    }
    if (std.mem.indexOf(u8, raw, "\n\n")) |idx| {
        return idx + 2;
    }
    return null;
}

fn extractMimeType(ct: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, ct, " \t");
    if (std.mem.indexOf(u8, trimmed, ";")) |idx| {
        const mime = std.mem.trim(u8, trimmed[0..idx], " \t");
        return if (mime.len > 0) mime else "application/octet-stream";
    }
    return if (trimmed.len > 0) trimmed else "application/octet-stream";
}

pub fn writeHar(snapshot: *const ExportSnapshot, writer: anytype) !void {
    try writer.print("{{\"log\":{{\"version\":\"1.2\",\"creator\":{{\"name\":\"Charon\",\"version\":\"{s}\"}},\"entries\":[", .{version_mod.version});

    var date_buf: [32]u8 = undefined;

    for (snapshot.entries, 0..) |*entry, entry_idx| {
        if (entry_idx > 0) {
            try writer.writeByte(',');
        }
        try writer.writeByte('{');

        // 1. startedDateTime
        const started_str = formatRfc3339(entry.started_at_wall_ms, &date_buf);
        try writer.writeAll("\"startedDateTime\":");
        try writeJsonString(writer, started_str);

        // 2. time
        try writer.writeAll(",\"time\":");
        const dur_ms: f64 = if (entry.duration_ns) |dur|
            @as(f64, @floatFromInt(dur)) / 1_000_000.0
        else
            0.0;
        try std.fmt.format(writer, "{d:.3}", .{dur_ms});

        var entry_parse_error: ?[]const u8 = null;

        // 3. request
        try writer.writeAll(",\"request\":{");
        const term_req = findHeaderTerminator(entry.request_raw);
        var req_method: []const u8 = "";
        var req_url: []const u8 = "";
        var req_version: []const u8 = "";
        var req_query: []const u8 = "";
        var req_body: []const u8 = "";
        var req_ct: []const u8 = "";
        var req_headers_size: i64 = -1;
        var req_body_size: i64 = -1;

        var url_buf: [2048]u8 = undefined;

        if (term_req) |hdr_end| {
            req_headers_size = @intCast(hdr_end);
            req_body = entry.request_raw[hdr_end..];
            req_body_size = @intCast(req_body.len);

            const hdr_bytes = entry.request_raw[0..hdr_end];
            var line_it = std.mem.splitSequence(u8, hdr_bytes, "\r\n");
            if (line_it.next()) |req_line| {
                var tok_it = std.mem.tokenizeScalar(u8, req_line, ' ');
                req_method = tok_it.next() orelse "";
                const raw_target = tok_it.next() orelse "";
                req_version = tok_it.next() orelse "";

                if (raw_target.len > 0) {
                    if (std.mem.indexOfScalar(u8, raw_target, '?')) |q_idx| {
                        req_query = raw_target[q_idx + 1 ..];
                    }

                    if (std.mem.startsWith(u8, raw_target, "http://") or std.mem.startsWith(u8, raw_target, "https://")) {
                        req_url = raw_target;
                    } else if (entry.server_address) |sa| {
                        const scheme = if (entry.tls) "https" else "http";
                        req_url = std.fmt.bufPrint(&url_buf, "{s}://{s}{s}", .{ scheme, sa, raw_target }) catch raw_target;
                    } else {
                        req_url = raw_target;
                    }
                }
            }
        } else {
            entry_parse_error = "Missing request header terminator";
        }

        try writer.writeAll("\"method\":");
        try writeJsonString(writer, req_method);

        try writer.writeAll(",\"url\":");
        try writeJsonString(writer, req_url);

        try writer.writeAll(",\"httpVersion\":");
        try writeJsonString(writer, req_version);

        try writer.writeAll(",\"cookies\":[],\"headers\":[");

        if (term_req) |hdr_end| {
            const hdr_bytes = entry.request_raw[0..hdr_end];
            var line_it = std.mem.splitSequence(u8, hdr_bytes, "\r\n");
            _ = line_it.next(); // Skip request line
            var first_hdr = true;
            while (line_it.next()) |line| {
                if (line.len == 0) continue;
                if (std.mem.indexOfScalar(u8, line, ':')) |colon_idx| {
                    const h_name = line[0..colon_idx];
                    const h_val = std.mem.trim(u8, line[colon_idx + 1 ..], " \t");
                    if (std.ascii.eqlIgnoreCase(h_name, "content-type")) {
                        req_ct = h_val;
                    }
                    if (!first_hdr) try writer.writeByte(',');
                    first_hdr = false;
                    try writer.writeAll("{\"name\":");
                    try writeJsonString(writer, h_name);
                    try writer.writeAll(",\"value\":");
                    try writeJsonString(writer, h_val);
                    try writer.writeByte('}');
                }
            }
        }

        try writer.writeAll("],\"queryString\":[");
        if (req_query.len > 0) {
            var q_it = std.mem.splitScalar(u8, req_query, '&');
            var first_q = true;
            while (q_it.next()) |param| {
                if (param.len == 0) continue;
                var q_name = param;
                var q_val: []const u8 = "";
                if (std.mem.indexOfScalar(u8, param, '=')) |eq_idx| {
                    q_name = param[0..eq_idx];
                    q_val = param[eq_idx + 1 ..];
                }
                if (!first_q) try writer.writeByte(',');
                first_q = false;
                try writer.writeAll("{\"name\":");
                try writeJsonString(writer, q_name);
                try writer.writeAll(",\"value\":");
                try writeJsonString(writer, q_val);
                try writer.writeByte('}');
            }
        }

        try writer.writeByte(']');

        if (req_body.len > 0) {
            try writer.writeAll(",\"postData\":{");
            const mime = extractMimeType(req_ct);
            try writer.writeAll("\"mimeType\":");
            try writeJsonString(writer, mime);

            const is_utf8 = std.unicode.utf8ValidateSlice(req_body);
            try writer.writeAll(",\"text\":");
            if (is_utf8) {
                try writeJsonString(writer, req_body);
            } else {
                try writeBase64Json(writer, req_body);
                try writer.writeAll(",\"encoding\":\"base64\"");
            }
            try writer.writeByte('}');
        }

        try writer.writeAll(",\"headersSize\":");
        try std.fmt.format(writer, "{d}", .{req_headers_size});
        try writer.writeAll(",\"bodySize\":");
        try std.fmt.format(writer, "{d}", .{req_body_size});
        try writer.writeByte('}'); // end request

        // 4. response
        try writer.writeAll(",\"response\":{");
        if (entry.response_raw) |resp_raw| {
            const term_resp = findHeaderTerminator(resp_raw);
            var resp_status: u16 = 0;
            var resp_status_text: []const u8 = "";
            var resp_version: []const u8 = "";
            var resp_redirect: []const u8 = "";
            var resp_body: []const u8 = "";
            var resp_ct: []const u8 = "";
            var resp_headers_size: i64 = -1;
            var resp_body_size: i64 = -1;

            if (term_resp) |hdr_end| {
                resp_headers_size = @intCast(hdr_end);
                resp_body = resp_raw[hdr_end..];
                resp_body_size = @intCast(resp_body.len);

                const hdr_bytes = resp_raw[0..hdr_end];
                var line_it = std.mem.splitSequence(u8, hdr_bytes, "\r\n");
                if (line_it.next()) |status_line| {
                    var tok_it = std.mem.tokenizeScalar(u8, status_line, ' ');
                    resp_version = tok_it.next() orelse "";
                    if (tok_it.next()) |sc_str| {
                        resp_status = std.fmt.parseInt(u16, sc_str, 10) catch 0;
                    }
                    if (tok_it.rest().len > 0) {
                        resp_status_text = tok_it.rest();
                    }
                }
            } else if (entry_parse_error == null) {
                entry_parse_error = "Missing response header terminator";
            }

            try writer.writeAll("\"status\":");
            try std.fmt.format(writer, "{d}", .{resp_status});

            try writer.writeAll(",\"statusText\":");
            try writeJsonString(writer, resp_status_text);

            try writer.writeAll(",\"httpVersion\":");
            try writeJsonString(writer, resp_version);

            try writer.writeAll(",\"cookies\":[],\"headers\":[");

            if (term_resp) |hdr_end| {
                const hdr_bytes = resp_raw[0..hdr_end];
                var line_it = std.mem.splitSequence(u8, hdr_bytes, "\r\n");
                _ = line_it.next(); // Skip status line
                var first_hdr = true;
                while (line_it.next()) |line| {
                    if (line.len == 0) continue;
                    if (std.mem.indexOfScalar(u8, line, ':')) |colon_idx| {
                        const h_name = line[0..colon_idx];
                        const h_val = std.mem.trim(u8, line[colon_idx + 1 ..], " \t");
                        if (std.ascii.eqlIgnoreCase(h_name, "content-type")) {
                            resp_ct = h_val;
                        } else if (std.ascii.eqlIgnoreCase(h_name, "location")) {
                            resp_redirect = h_val;
                        }
                        if (!first_hdr) try writer.writeByte(',');
                        first_hdr = false;
                        try writer.writeAll("{\"name\":");
                        try writeJsonString(writer, h_name);
                        try writer.writeAll(",\"value\":");
                        try writeJsonString(writer, h_val);
                        try writer.writeByte('}');
                    }
                }
            }

            try writer.writeAll("],\"content\":{\"size\":");
            try std.fmt.format(writer, "{d}", .{resp_body.len});

            const mime = extractMimeType(resp_ct);
            try writer.writeAll(",\"mimeType\":");
            try writeJsonString(writer, mime);

            const is_utf8 = std.unicode.utf8ValidateSlice(resp_body);
            try writer.writeAll(",\"text\":");
            if (is_utf8) {
                try writeJsonString(writer, resp_body);
            } else {
                try writeBase64Json(writer, resp_body);
                try writer.writeAll(",\"encoding\":\"base64\"");
            }
            try writer.writeByte('}'); // end content

            try writer.writeAll(",\"redirectURL\":");
            try writeJsonString(writer, resp_redirect);

            try writer.writeAll(",\"headersSize\":");
            try std.fmt.format(writer, "{d}", .{resp_headers_size});

            try writer.writeAll(",\"bodySize\":");
            try std.fmt.format(writer, "{d}", .{resp_body_size});
        } else {
            try writer.writeAll("\"status\":0,\"statusText\":\"\",\"httpVersion\":\"\",\"cookies\":[],\"headers\":[],\"content\":{\"size\":0,\"mimeType\":\"application/octet-stream\",\"text\":\"\"},\"redirectURL\":\"\",\"headersSize\":-1,\"bodySize\":-1");
        }
        try writer.writeByte('}'); // end response

        // 5. cache
        try writer.writeAll(",\"cache\":{}");

        // 6. timings
        try writer.writeAll(",\"timings\":{\"send\":0.000,\"wait\":");
        try std.fmt.format(writer, "{d:.3}", .{dur_ms});
        try writer.writeAll(",\"receive\":0.000}");

        // 7. optional serverIPAddress
        if (entry.server_address) |sa| {
            try writer.writeAll(",\"serverIPAddress\":");
            try writeJsonString(writer, sa);
        }

        // 9. _charon
        try writer.writeAll(",\"_charon\":{\"exchangeId\":");
        try std.fmt.format(writer, "{d}", .{entry.exchange_id});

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
            try writer.writeAll("\"\"");
        }

        try writer.writeAll(",\"parseError\":");
        if (entry_parse_error) |pe| {
            try writeJsonString(writer, pe);
        } else {
            try writer.writeAll("null");
        }

        try writer.writeAll(",\"terminalError\":");
        if (entry.terminal_error) |te| {
            try writeJsonString(writer, te);
        } else {
            try writer.writeAll("null");
        }

        try writer.writeAll("}}"); // end _charon and entry
    }

    try writer.writeAll("]}}"); // end entries, log, root
}
