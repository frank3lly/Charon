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

    // 2. Initialize Root CA and Certificate Forge
    var root_ca = try Charon.crypto.RootCa.init(allocator);
    defer root_ca.deinit(allocator);

    var cert_forge = Charon.crypto.CertificateForge.init(allocator, &root_ca);
    defer cert_forge.deinit();

    try Charon.tls.TlsEngine.initGlobal();
    defer Charon.tls.TlsEngine.deinitGlobal();

    Charon.proxy.ConnectHandler.init(&cert_forge);

    // 3. Initialize Event Bus Ring Buffer
    const RB = Charon.event.RingBuffer(1024);
    const event_ring = try RB.init(allocator);
    defer event_ring.deinit();

    // 4. Initialize TCP Listener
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
            Charon.proxy.processConnection(&listener, conn, event_ring);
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
