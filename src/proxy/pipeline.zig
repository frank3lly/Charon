const std = @import("std");
const types = @import("../http/types.zig");
const upstream = @import("../net/upstream.zig");

pub const UpstreamTarget = upstream.UpstreamTarget;
pub const Request = types.Request;

pub fn serializeUpstreamRequest(
    allocator: std.mem.Allocator,
    req: Request,
    target: UpstreamTarget,
) ![]const u8 {
    var out = std.ArrayList(u8).init(allocator);
    errdefer out.deinit();

    const writer = out.writer();

    // 1. Write Request Line in origin form: e.g. "GET /path HTTP/1.1\r\n"
    try writer.print("{s} {s} HTTP/1.1\r\n", .{
        req.request_line.raw_method,
        target.path,
    });

    // 2. Write Headers (filtering out proxy headers)
    var host_written = false;
    for (req.headers) |h| {
        // Strip proxy headers
        if (h.is("Proxy-Connection") or h.is("Proxy-Authorization")) {
            continue;
        }

        if (h.is("Host")) {
            try writer.print("Host: {s}\r\n", .{target.host});
            host_written = true;
        } else {
            try writer.print("{s}: {s}\r\n", .{ h.name, h.value });
        }
    }

    if (!host_written) {
        try writer.print("Host: {s}\r\n", .{target.host});
    }

    // End of headers
    try writer.writeAll("\r\n");

    // 3. Append Body
    if (req.body.len > 0) {
        try writer.writeAll(req.body);
    }

    return out.toOwnedSlice();
}

pub fn sendBadGateway(client_fd: i32, message: []const u8) void {
    var buf: [512]u8 = undefined;
    const body = message;
    const response = std.fmt.bufPrint(&buf,
        "HTTP/1.1 502 Bad Gateway\r\n" ++
            "Server: Charon/0.1.0\r\n" ++
            "Content-Type: text/plain; charset=utf-8\r\n" ++
            "Content-Length: {d}\r\n" ++
            "Connection: close\r\n" ++
            "\r\n" ++
            "{s}",
        .{ body.len, body },
    ) catch return;

    _ = std.posix.write(client_fd, response) catch {};
}

pub fn sendGatewayTimeout(client_fd: i32) void {
    const response =
        "HTTP/1.1 504 Gateway Timeout\r\n" ++
        "Server: Charon/0.1.0\r\n" ++
        "Content-Type: text/plain; charset=utf-8\r\n" ++
        "Content-Length: 24\r\n" ++
        "Connection: close\r\n" ++
        "\r\n" ++
        "Gateway Timeout (Charon)\n";

    _ = std.posix.write(client_fd, response) catch {};
}
