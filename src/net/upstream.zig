const std = @import("std");
const sys = @import("sys.zig");

pub const UpstreamTarget = struct {
    host: []const u8, // e.g. "example.com" or "192.168.1.1"
    port: u16, // e.g. 80
    path: []const u8, // e.g. "/index.html?v=1" or "/"

    pub fn parse(allocator: std.mem.Allocator, target_uri: []const u8, host_header: ?[]const u8) !UpstreamTarget {
        var default_port: u16 = 80;
        var remainder = target_uri;
        var absolute = false;

        if (std.mem.startsWith(u8, target_uri, "http://")) {
            remainder = target_uri["http://".len..];
            absolute = true;
        } else if (std.mem.startsWith(u8, target_uri, "https://")) {
            remainder = target_uri["https://".len..];
            default_port = 443;
            absolute = true;
        }

        if (absolute) {
            const authority_end = std.mem.indexOfAny(u8, remainder, "/?#") orelse remainder.len;
            const authority = try parseAuthority(remainder[0..authority_end], default_port);
            const suffix = remainder[authority_end..];
            const path = if (suffix.len == 0 or suffix[0] == '#')
                "/"
            else if (suffix[0] == '/')
                suffix
            else
                try std.mem.concat(allocator, u8, &.{ "/", suffix });
            return .{ .host = authority.host, .port = authority.port, .path = path };
        }

        const raw_authority = host_header orelse return error.MissingHost;
        const authority = try parseAuthority(raw_authority, 80);
        return .{ .host = authority.host, .port = authority.port, .path = target_uri };
    }
};

pub const Authority = struct {
    host: []const u8,
    port: u16,
};

pub fn parseAuthority(input: []const u8, default_port: u16) !Authority {
    if (input.len == 0 or std.mem.indexOfScalar(u8, input, '@') != null) return error.InvalidHost;

    var host = input;
    var port = default_port;
    if (input[0] == '[') {
        const close = std.mem.indexOfScalar(u8, input, ']') orelse return error.InvalidHost;
        if (close == 1) return error.InvalidHost;
        host = input[1..close];
        const rest = input[close + 1 ..];
        if (rest.len > 0) {
            if (rest[0] != ':' or rest.len == 1) return error.InvalidPort;
            port = try parsePort(rest[1..]);
        }
    } else if (std.mem.lastIndexOfScalar(u8, input, ':')) |colon| {
        if (std.mem.indexOfScalar(u8, input, ':').? != colon) return error.InvalidHost;
        if (colon == 0 or colon + 1 == input.len) return error.InvalidPort;
        host = input[0..colon];
        port = try parsePort(input[colon + 1 ..]);
    }

    if (host.len == 0) return error.InvalidHost;
    return .{ .host = host, .port = port };
}

fn parsePort(text: []const u8) !u16 {
    const port = std.fmt.parseInt(u16, text, 10) catch return error.InvalidPort;
    if (port == 0) return error.InvalidPort;
    return port;
}

pub const UpstreamConnectState = enum {
    resolving_dns,
    connecting,
    connected,
    failed,
};

pub fn resolveHost(allocator: std.mem.Allocator, hostname: []const u8, port: u16) !std.net.Address {
    // First try direct IPv4 literal
    if (std.net.Address.parseIp4(hostname, port)) |addr| {
        return addr;
    } else |_| {}

    var address_list = try std.net.getAddressList(allocator, hostname, port);
    defer address_list.deinit();

    if (address_list.addrs.len == 0) {
        return error.UnknownHostName;
    }

    // Prefer IPv4
    for (address_list.addrs) |addr| {
        if (addr.any.family == std.posix.AF.INET) {
            return addr;
        }
    }

    return address_list.addrs[0];
}

pub fn startConnectUpstream(target_addr: std.net.Address) !sys.Sock {
    const sock = try sys.socket(
        @intCast(target_addr.any.family),
        @intCast(std.posix.SOCK.STREAM | std.posix.SOCK.NONBLOCK | std.posix.SOCK.CLOEXEC),
        @intCast(std.posix.IPPROTO.TCP),
    );
    errdefer sys.close(sock);

    const connect_res = sys.connect(sock, &target_addr.any, target_addr.getOsSockLen());
    if (connect_res) |_| {
        return sock;
    } else |err| switch (err) {
        error.WouldBlock => {
            return sock;
        },
        else => return err,
    }
}

pub fn checkConnectResult(sock: sys.Sock) !void {
    try sys.getsockoptError(sock);
}
