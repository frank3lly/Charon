const std = @import("std");
const editable_request = @import("editable_request.zig");
const ParsedRequest = editable_request.ParsedRequest;
const PreparedRequest = editable_request.PreparedRequest;
pub const SourceTarget = editable_request.SourceTarget;
pub const PrepareResult = editable_request.PrepareResult;
pub const Scheme = editable_request.Scheme;
pub const Method = editable_request.Method;

pub fn serializeRequest(
    allocator: std.mem.Allocator,
    parsed: ParsedRequest,
) !PreparedRequest {
    var out = std.ArrayList(u8).init(allocator);
    errdefer out.deinit();

    const writer = out.writer();

    // 1. Request line: <METHOD> <origin-target-or-*> <VERSION>\r\n
    try writer.print("{s} {s} {s}\r\n", .{
        parsed.method_str,
        parsed.target.origin_path,
        parsed.version_str,
    });

    // Determine Content-Length requirement
    const should_emit_cl = if (parsed.body.len > 0)
        true
    else if (parsed.method == .POST or parsed.method == .PUT or parsed.method == .PATCH)
        true
    else
        false;

    const cl_value = parsed.body.len;

    var cl_emitted = false;

    // 2. Headers
    for (parsed.headers[0..parsed.header_count], 0..) |h, idx| {
        if (h.is_proxy) {
            continue;
        }

        if (h.is_content_length) {
            if (idx == parsed.first_content_length_idx) {
                if (should_emit_cl) {
                    try writer.print("Content-Length: {d}\r\n", .{cl_value});
                    cl_emitted = true;
                }
            }
            continue;
        }

        if (std.ascii.eqlIgnoreCase(h.name, "Transfer-Encoding")) {
            continue;
        }

        if (h.is_host) {
            const default_port: u16 = if (parsed.resolved_scheme == .https) 443 else 80;
            if (parsed.resolved_port != default_port) {
                try writer.print("Host: {s}:{d}\r\n", .{ parsed.resolved_host, parsed.resolved_port });
            } else {
                try writer.print("Host: {s}\r\n", .{parsed.resolved_host});
            }
            continue;
        }

        // Standard header: retain original name casing and trimmed value
        try writer.print("{s}: {s}\r\n", .{ h.name, h.value });
    }

    // If Content-Length is required and was not already emitted, insert before final CRLF
    if (should_emit_cl and !cl_emitted) {
        try writer.print("Content-Length: {d}\r\n", .{cl_value});
    }

    // Blank line terminating header section
    try writer.writeAll("\r\n");

    const body_offset = out.items.len;

    // 3. Append Body verbatim
    if (parsed.body.len > 0) {
        try writer.writeAll(parsed.body);
    }

    const wire = try out.toOwnedSlice();
    errdefer {
        @memset(wire, 0);
        allocator.free(wire);
    }

    const host_copy = try allocator.dupe(u8, parsed.resolved_host);
    errdefer {
        @memset(host_copy, 0);
        allocator.free(host_copy);
    }

    const target_copy = try allocator.dupe(u8, parsed.target.origin_path);
    errdefer {
        @memset(target_copy, 0);
        allocator.free(target_copy);
    }

    return PreparedRequest{
        .allocator = allocator,
        .wire = wire,
        .scheme = parsed.resolved_scheme,
        .host = host_copy,
        .port = parsed.resolved_port,
        .method = parsed.method,
        .origin_target = target_copy,
        .body_offset = body_offset,
    };
}

pub fn prepareRequest(
    allocator: std.mem.Allocator,
    editor_bytes: []const u8,
    source: SourceTarget,
) PrepareResult {
    const parsed_res = editable_request.parseEditable(editor_bytes, source);
    switch (parsed_res) {
        .err => |diag| return .{ .err = diag },
        .ok => |parsed| {
            const prep = serializeRequest(allocator, parsed) catch {
                return .{ .err = .{ .code = .out_of_memory, .line = 1, .column = 1 } };
            };
            return .{ .ok = prep };
        },
    }
}
