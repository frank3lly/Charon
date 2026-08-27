const std = @import("std");

pub const UpstreamTarget = struct {
    host: []const u8, // e.g. "example.com" or "192.168.1.1"
    port: u16, // e.g. 80
    path: []const u8, // e.g. "/index.html?v=1" or "/"

    pub fn parse(allocator: std.mem.Allocator, target_uri: []const u8, host_header: ?[]const u8) !UpstreamTarget {
        _ = allocator;
        // Case 1: Absolute URI (e.g. "http://example.com:8080/path")
        if (std.mem.startsWith(u8, target_uri, "http://")) {
            const after_scheme = target_uri["http://".len..];
            const slash_idx = std.mem.indexOfScalar(u8, after_scheme, '/') orelse after_scheme.len;
            const host_port_part = after_scheme[0..slash_idx];
            const path_part = if (slash_idx < after_scheme.len) after_scheme[slash_idx..] else "/";

            var host_slice: []const u8 = host_port_part;
            var port: u16 = 80;

            if (std.mem.indexOfScalar(u8, host_port_part, ':')) |colon_idx| {
                host_slice = host_port_part[0..colon_idx];
                const port_str = host_port_part[colon_idx + 1 ..];
                port = try std.fmt.parseInt(u16, port_str, 10);
            }

            return UpstreamTarget{
                .host = host_slice,
                .port = port,
                .path = path_part,
            };
        } else if (std.mem.startsWith(u8, target_uri, "https://")) {
            const after_scheme = target_uri["https://".len..];
            const slash_idx = std.mem.indexOfScalar(u8, after_scheme, '/') orelse after_scheme.len;
            const host_port_part = after_scheme[0..slash_idx];
            const path_part = if (slash_idx < after_scheme.len) after_scheme[slash_idx..] else "/";

            var host_slice: []const u8 = host_port_part;
            var port: u16 = 443;

            if (std.mem.indexOfScalar(u8, host_port_part, ':')) |colon_idx| {
                host_slice = host_port_part[0..colon_idx];
                const port_str = host_port_part[colon_idx + 1 ..];
                port = try std.fmt.parseInt(u16, port_str, 10);
            }

            return UpstreamTarget{
                .host = host_slice,
                .port = port,
                .path = path_part,
            };
        }

        // Case 2: Origin Form (e.g. "/path") + Host header
        if (host_header) |host_hdr| {
            var host_slice: []const u8 = host_hdr;
            var port: u16 = 80;

            if (std.mem.indexOfScalar(u8, host_hdr, ':')) |colon_idx| {
                host_slice = host_hdr[0..colon_idx];
                const port_str = host_hdr[colon_idx + 1 ..];
                port = try std.fmt.parseInt(u16, port_str, 10);
            }

            return UpstreamTarget{
                .host = host_slice,
                .port = port,
                .path = target_uri,
            };
        }

        return error.MissingHost;
    }
};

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

pub fn startConnectUpstream(target_addr: std.net.Address) !i32 {
    const sock = try std.posix.socket(
        std.posix.AF.INET,
        std.posix.SOCK.STREAM | std.posix.SOCK.NONBLOCK | std.posix.SOCK.CLOEXEC,
        std.posix.IPPROTO.TCP,
    );
    errdefer std.posix.close(sock);

    const connect_res = std.posix.connect(sock, &target_addr.any, target_addr.getOsSockLen());
    if (connect_res) |_| {
        return sock;
    } else |err| switch (err) {
        error.WouldBlock => {
            return sock;
        },
        else => return err,
    }
}

pub fn checkConnectResult(sock: i32) !void {
    try std.posix.getsockoptError(sock);
}
