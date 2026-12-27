//! Native Windows entry point (Spec 408).
//!
//! Uses the IOCP readiness loop, Windows console terminal backend
//! (VT processing + ReadConsoleInputW), SetConsoleCtrlHandler shutdown
//! handling, and %APPDATA%\charon paths. The proxy/TUI loop is intentionally
//! compact: a live console dashboard with plaintext HTTP proxy capture and
//! graceful shutdown, sharing the same pipeline/session/event components as
//! the POSIX build.
const std = @import("std");
const builtin = @import("builtin");
const Charon = @import("Charon");
const platform = Charon.platform;

pub fn main() !void {
    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    Charon.net.sys.init();

    var args_list = std.ArrayList([]const u8).init(allocator);
    defer args_list.deinit();
    var arg_it = try std.process.argsWithAllocator(allocator);
    defer arg_it.deinit();
    _ = arg_it.skip();
    while (arg_it.next()) |arg| try args_list.append(arg);

    const cli_flags = Charon.config.load.parseCliArgs(args_list.items) catch |err| {
        const stderr = std.io.getStdErr().writer();
        stderr.print("charon: error: {s}\nTry 'charon --help'.\n", .{@errorName(err)}) catch {};
        std.process.exit(2);
    };
    if (cli_flags.show_help) {
        try std.io.getStdOut().writer().writeAll(Charon.config.load.USAGE_STRING);
        return;
    }
    if (cli_flags.show_version) {
        try std.io.getStdOut().writer().print("charon {s}\n", .{Charon.version.version});
        return;
    }

    var loaded = Charon.config.load.loadConfiguration(allocator, cli_flags) catch |err| {
        const stderr = std.io.getStdErr().writer();
        stderr.print("charon: configuration error: {s}\nTry 'charon --help'.\n", .{@errorName(err)}) catch {};
        std.process.exit(2);
    };

    try Charon.shutdown.installSignalHandlers();

    var coord = Charon.shutdown.Coordinator{
        .allocator = allocator,
        .loaded_config = &loaded,
    };
    var clean_shutdown = false;

    var root_ca = try Charon.crypto.RootCa.init(allocator);
    coord.root_ca = &root_ca;
    coord.ca_initialized = true;

    var cert_forge = Charon.crypto.CertificateForge.init(allocator, &root_ca);
    coord.cert_forge = &cert_forge;
    Charon.proxy.ConnectHandler.init(&cert_forge);
    Charon.proxy.ConnectHandler.setUpstreamVerify(loaded.config.tls.upstream_verify);

    try Charon.tls.TlsEngine.initGlobal();
    coord.tls_global_initialized = true;

    var session_store = try Charon.session.SessionStore.init(allocator, .{
        .capacity = loaded.config.history.max_exchanges,
        .max_request_bytes = loaded.config.history.max_request_bytes,
        .max_response_bytes = loaded.config.history.max_response_bytes,
    });
    coord.session_store = &session_store;
    coord.session_store_initialized = true;

    var intercept_controller = try Charon.intercept.InterceptController.init(allocator, .{
        .enabled = loaded.config.intercept.enabled,
        .queue_capacity = loaded.config.intercept.queue_depth,
        .timeout_ns = if (loaded.config.intercept.held_timeout_ms == 0) null else loaded.config.intercept.held_timeout_ms * std.time.ns_per_ms,
    });
    coord.intercept_controller = &intercept_controller;
    coord.intercept_controller_initialized = true;

    const RB = Charon.event.RingBuffer(1024);
    const event_ring = try RB.init(allocator);
    coord.event_ring = event_ring;
    coord.event_ring_initialized = true;

    var listener = try Charon.net.TcpListener.init(allocator, .{
        .bind_address = loaded.config.proxy.host,
        .port = loaded.config.proxy.port,
        .max_connections = loaded.config.proxy.max_connections,
    });
    coord.listener = &listener;
    coord.listener_bound = true;
    try listener.start();

    const HeldDisconnect = Charon.intercept.DisconnectBridge(RB);
    var held_disconnect = HeldDisconnect{
        .controller = &intercept_controller,
        .listener = &listener,
        .session_store = &session_store,
        .event_ring = event_ring,
    };
    listener.held_disconnect_cb = &HeldDisconnect.onDisconnect;
    listener.held_disconnect_ctx = &held_disconnect;

    var terminal = try Charon.tui.terminal.Terminal.init();
    terminal.enableRawMode() catch |err| {
        std.log.err("Console setup failed: {s}", .{@errorName(err)});
        _ = coord.teardown(.fatal_error);
        clean_shutdown = true;
        std.process.exit(2);
    };
    coord.raw_mode_active = true;

    var event_buf: [32]Charon.event.Event = undefined;
    var last_event: ?Charon.event.Event = null;
    var event_count: usize = 0;
    var last_draw_ms: i64 = 0;

    while (true) {
        if (Charon.shutdown.isShutdownRequested()) break;

        _ = listener.tick(10) catch |err| {
            std.log.err("listener tick failed: {s}", .{@errorName(err)});
            break;
        };
        for (listener.connections) |*conn| {
            Charon.proxy.processConnection(
                &listener,
                conn,
                event_ring,
                &session_store,
                &intercept_controller,
                null,
                null,
                null,
            );
        }
        _ = intercept_controller.sweepExpired(std.time.nanoTimestamp(), &listener, &session_store, event_ring);

        const n = event_ring.read(&event_buf);
        for (event_buf[0..n]) |ev| {
            last_event = ev;
            event_count += 1;
        }

        const key = terminal.readKey();
        if (key.key != .none) {
            if (key.key == .char and (key.ch == 'q' or key.ch == 'Q')) break;
            if (key.key == .ctrl_c) break;
        }

        const now_ms = std.time.milliTimestamp();
        if (now_ms - last_draw_ms >= 50) {
            last_draw_ms = now_ms;
            terminal.updateSize();
            var buf: [2048]u8 = undefined;
            var fbs = std.io.fixedBufferStream(&buf);
            const w = fbs.writer();
            w.writeAll("\x1b[?25l\x1b[H\x1b[2J") catch {};
            w.print(" CHARON (Windows)  |  Proxy 127.0.0.1:{d}  |  Events {d}\r\n", .{ listener.config.port, event_count }) catch {};
            w.writeAll(" --------------------------------------------------------------------------------\r\n") catch {};
            if (last_event) |ev| {
                var proto_buf: [32]u8 = undefined;
                const proto = std.fmt.bufPrint(&proto_buf, "TLS {s} {s}", .{ ev.tlsVersionLabel(), ev.alpnLabel() }) catch "TLS -";
                w.print(" Last: {s} {s}{s} [{s}]  status={?d}\r\n", .{
                    ev.getMethod(),
                    ev.getHost(),
                    ev.getPath(),
                    proto,
                    ev.status,
                }) catch {};
                if (ev.h2BadgeLabel().len > 0) {
                    w.print(" Badge: {s}\r\n", .{ev.h2BadgeLabel()}) catch {};
                }
            } else {
                w.writeAll(" Waiting for traffic...\r\n") catch {};
            }
            w.writeAll(" Controls: q or Ctrl+C to quit  |  Console: Windows Terminal / VT required\r\n\x1b[?25l") catch {};
            if (platform.stdoutIsTty()) {
                _ = platform.writeStdout(fbs.getWritten()) catch {};
            }
        }
    }

    terminal.disableRawMode();
    _ = coord.teardown(.user_quit);
    clean_shutdown = true;
    std.process.exit(0);
}
