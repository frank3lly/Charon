const std = @import("std");
const Charon = @import("Charon");

pub const CliConfig = struct {
    bind_address: []const u8 = "127.0.0.1",
    port: u16 = 8080,
    no_tui: bool = false,
    verbose: bool = false,

    pub fn printHelp() void {
        const help_text =
            \\USAGE:
            \\    charon [OPTIONS]
            \\
            \\OPTIONS:
            \\    -p, --port <PORT>        Proxy listen port [default: 8080]
            \\    -b, --bind <ADDR>        Bind address [default: 127.0.0.1]
            \\        --no-tui             Run in headless mode (stdout logging)
            \\    -v, --verbose            Enable verbose debug logs
            \\    -V, --version            Print version information and exit
            \\    -h, --help               Print this help menu and exit
            \\
            \\EXAMPLES:
            \\    charon
            \\    charon -p 9090
            \\    charon --bind 0.0.0.0 --port 8080 --no-tui
            \\
        ;
        std.debug.print("{s}", .{help_text});
    }
};

pub fn main() !void {
    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    // 1. Parse CLI Arguments
    var cli_config = CliConfig{};
    var args = try std.process.argsWithAllocator(allocator);
    defer args.deinit();

    _ = args.skip(); // skip binary name

    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            CliConfig.printHelp();
            return;
        } else if (std.mem.eql(u8, arg, "-V") or std.mem.eql(u8, arg, "--version")) {
            std.debug.print("Charon v0.1.0\n", .{});
            return;
        } else if (std.mem.eql(u8, arg, "-p") or std.mem.eql(u8, arg, "--port")) {
            const port_str = args.next() orelse {
                std.log.err("Missing argument for {s}", .{arg});
                std.process.exit(1);
            };
            cli_config.port = std.fmt.parseInt(u16, port_str, 10) catch {
                std.log.err("Invalid port number: '{s}'", .{port_str});
                std.process.exit(1);
            };
        } else if (std.mem.eql(u8, arg, "-b") or std.mem.eql(u8, arg, "--bind")) {
            cli_config.bind_address = args.next() orelse {
                std.log.err("Missing argument for {s}", .{arg});
                std.process.exit(1);
            };
        } else if (std.mem.eql(u8, arg, "--no-tui")) {
            cli_config.no_tui = true;
        } else if (std.mem.eql(u8, arg, "-v") or std.mem.eql(u8, arg, "--verbose")) {
            cli_config.verbose = true;
        } else {
            std.log.err("Unknown option: '{s}'\n", .{arg});
            CliConfig.printHelp();
            std.process.exit(1);
        }
    }

    // 2. Initialize Event Bus Ring Buffer
    const RB = Charon.event.RingBuffer(1024);
    const event_ring = try RB.init(allocator);
    defer event_ring.deinit();

    // 3. Initialize TCP Listener
    var listener = try Charon.net.TcpListener.init(allocator, .{
        .bind_address = cli_config.bind_address,
        .port = cli_config.port,
    });
    defer listener.deinit();
    try listener.start();

    // 4. Initialize TUI (if not --no-tui)
    var app: ?Charon.tui.App = null;
    if (!cli_config.no_tui) {
        var tui_app = try Charon.tui.App.init(allocator, cli_config.port);
        tui_app.terminal.enableRawMode() catch {};
        app = tui_app;
    }
    defer {
        if (app) |*a| a.deinit();
    }

    // 5. Main Coordination Loop
    var event_drain_buf: [32]Charon.event.Event = undefined;

    while (true) {
        // A. Step network listener (10ms timeout)
        _ = try listener.tick(10);

        // Process any received client requests and forward
        for (listener.connections) |*conn| {
            if (conn.state == .reading_request and conn.buf_len > 0) {
                var req_parser = Charon.http.RequestParser.init();
                const maybe_req = req_parser.parse(conn.buf[0..conn.buf_len]) catch |err| {
                    std.log.warn("Invalid HTTP request on conn #{d}: {}", .{ conn.id, err });
                    Charon.proxy.sendBadGateway(conn.client_fd, "Invalid HTTP Request");
                    listener.closeConnection(conn);
                    continue;
                };

                if (maybe_req) |req| {
                    var ev = Charon.event.Event.init();
                    ev.timestamp_ns = std.time.nanoTimestamp();
                    ev.setMethod(req.request_line.raw_method);
                    ev.setHost(req.getHeader("Host") orelse "");
                    ev.setPath(req.request_line.target);
                    ev.direction = .request;
                    ev.state = .passthrough;
                    ev.req_body_len = req.body.len;

                    // Resolve upstream target
                    const target = Charon.net.UpstreamTarget.parse(conn.arena.allocator(), req.request_line.target, req.getHeader("Host")) catch |err| {
                        std.log.warn("Cannot parse upstream target: {}", .{err});
                        Charon.proxy.sendBadGateway(conn.client_fd, "Missing or invalid Host header");
                        ev.status = 502;
                        event_ring.publish(ev);
                        listener.closeConnection(conn);
                        continue;
                    };

                    // Resolve DNS and forward
                    const upstream_addr = Charon.net.resolveHost(conn.arena.allocator(), target.host, target.port) catch |err| {
                        std.log.warn("DNS resolution failed for {s}: {}", .{ target.host, err });
                        Charon.proxy.sendBadGateway(conn.client_fd, "DNS resolution failed");
                        ev.status = 502;
                        event_ring.publish(ev);
                        listener.closeConnection(conn);
                        continue;
                    };

                    const upstream_sock = Charon.net.startConnectUpstream(upstream_addr) catch |err| {
                        std.log.warn("Upstream connect failed to {s}:{d}: {}", .{ target.host, target.port, err });
                        Charon.proxy.sendBadGateway(conn.client_fd, "Upstream connection failed");
                        ev.status = 502;
                        event_ring.publish(ev);
                        listener.closeConnection(conn);
                        continue;
                    };

                    conn.upstream_fd = upstream_sock;
                    conn.upstream_addr = upstream_addr;

                    // Serialize origin-form request
                    const serialized = Charon.proxy.serializeUpstreamRequest(conn.arena.allocator(), req, target) catch {
                        Charon.proxy.sendBadGateway(conn.client_fd, "Failed to serialize request");
                        listener.closeConnection(conn);
                        continue;
                    };

                    // Send serialized request to upstream
                    _ = std.posix.write(upstream_sock, serialized) catch {};

                    // Read response from upstream
                    var res_buf: [65536]u8 = undefined;
                    const res_bytes = std.posix.read(upstream_sock, &res_buf) catch 0;
                    if (res_bytes > 0) {
                        var res_parser = Charon.http.ResponseParser.init();
                        if (res_parser.parse(res_buf[0..res_bytes]) catch null) |res| {
                            ev.status = res.status_line.status_code;
                            ev.res_body_len = res.body.len;
                        } else {
                            ev.status = 200;
                            ev.res_body_len = res_bytes;
                        }
                        // Forward response back to client
                        _ = std.posix.write(conn.client_fd, res_buf[0..res_bytes]) catch {};
                    }

                    event_ring.publish(ev);
                    listener.closeConnection(conn);
                }
            }
        }

        // B. Drain new events from ring buffer into TUI app
        const read_count = event_ring.read(&event_drain_buf);
        if (read_count > 0 and app != null) {
            for (event_drain_buf[0..read_count]) |ev| {
                try app.?.events.append(ev);
            }
        }

        // C. Process TUI user input & redraw frame
        if (app) |*a| {
            const key = a.terminal.readKey();
            if (key.key != .none) {
                a.handleKey(key);
            }
            if (a.should_quit) break;
            try a.draw();
        }
    }
}
