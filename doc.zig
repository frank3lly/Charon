//! showip.zig — Print IP addresses for a host (Beej's Guide in idiomatic Zig 0.14.0)
//! Run with: zig run doc.zig -- example.com

const std = @import("std");

pub fn main() !void {
    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    var args = try std.process.argsWithAllocator(allocator);
    defer args.deinit();

    _ = args.skip(); // Skip executable name
    const hostname = args.next() orelse {
        std.debug.print("usage: showip hostname\n", .{});
        std.process.exit(1);
    };

    std.debug.print("IP addresses for {s}:\n\n", .{hostname});

    // In Zig 0.14.0, std.net provides safe, built-in address resolution
    const addr_list = try std.net.getAddressList(allocator, hostname, 80);
    defer addr_list.deinit();

    for (addr_list.addrs) |addr| {
        switch (addr.any.family) {
            std.posix.AF.INET => {
                std.debug.print("  IPv4: {}\n", .{addr});
            },
            std.posix.AF.INET6 => {
                std.debug.print("  IPv6: {}\n", .{addr});
            },
            else => {},
        }
    }
}
