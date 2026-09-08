const std = @import("std");
const Charon = @import("Charon");

pub fn main() !void {
    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    // 1. Collect and parse CLI arguments
    var args_list = std.ArrayList([]const u8).init(allocator);
    defer args_list.deinit();

    var arg_it = try std.process.argsWithAllocator(allocator);
    defer arg_it.deinit();

    _ = arg_it.skip(); // skip binary name
    while (arg_it.next()) |arg| {
        try args_list.append(arg);
    }

    const cli_flags = Charon.config.load.parseCliArgs(args_list.items) catch |err| {
        std.debug.print("Error parsing command-line arguments: {s}\n", .{@errorName(err)});
        std.process.exit(1);
    };

    if (cli_flags.show_help) {
        std.debug.print(
            \\Usage: charon [options]
            \\
            \\Options:
            \\  --config PATH         Path to configuration file
            \\  --host HOST           Proxy listen host [default: 127.0.0.1]
            \\  --port N              Proxy listen port [default: 8080]
            \\  --max-connections N   Maximum concurrent proxy connections [default: 1024]
            \\  --ca-cert PATH        Path to CA certificate
            \\  --ca-key PATH         Path to CA private key
            \\  --insecure-upstream   Disable upstream TLS certificate verification
            \\  --intercept           Start with intercept mode enabled
            \\  --no-intercept        Start with intercept mode disabled
            \\  --help, -h            Show this help text
            \\  --version, -v         Show version information
            \\
        , .{});
        return;
    }

    if (cli_flags.show_version) {
        std.debug.print("Charon v0.1.0\n", .{});
        return;
    }

    var loaded = Charon.config.load.loadConfiguration(allocator, cli_flags) catch |err| {
        std.debug.print("Configuration error: {s}\n", .{@errorName(err)});
        std.process.exit(1);
    };
    defer loaded.deinit();

    Charon.config.reload.installSignalHandler();

    // 2. Initialize Root CA and Certificate Forge
    var root_ca = try Charon.crypto.RootCa.init(allocator);
    defer root_ca.deinit(allocator);

    var cert_forge = Charon.crypto.CertificateForge.init(allocator, &root_ca);
    defer cert_forge.deinit();

    try Charon.tls.TlsEngine.initGlobal();
    defer Charon.tls.TlsEngine.deinitGlobal();

    Charon.proxy.ConnectHandler.init(&cert_forge);

    // 3. Initialize Session Store & Intercept Controller
    var session_store = try Charon.session.SessionStore.init(allocator, .{
        .capacity = loaded.config.history.max_exchanges,
        .max_request_bytes = loaded.config.history.max_request_bytes,
        .max_response_bytes = loaded.config.history.max_response_bytes,
    });
    defer session_store.deinit();

    var intercept_controller = try Charon.intercept.InterceptController.init(allocator, .{
        .enabled = loaded.config.intercept.enabled,
        .queue_capacity = loaded.config.intercept.queue_depth,
        .timeout_ns = if (loaded.config.intercept.held_timeout_ms == 0) null else loaded.config.intercept.held_timeout_ms * std.time.ns_per_ms,
    });
    defer intercept_controller.deinit();

    // 4. Initialize Event Bus Ring Buffer
    const RB = Charon.event.RingBuffer(1024);
    const event_ring = try RB.init(allocator);
    defer event_ring.deinit();

    // 5. Initialize TCP Listener
    var listener = try Charon.net.TcpListener.init(allocator, .{
        .bind_address = loaded.config.proxy.host,
        .port = loaded.config.proxy.port,
        .max_connections = loaded.config.proxy.max_connections,
    });
    defer listener.deinit();
    try listener.start();

    // 6. Initialize TUI
    var app: ?Charon.tui.App = null;
    var tui_app = try Charon.tui.App.init(allocator, loaded.config.proxy.port);
    tui_app.terminal.enableRawMode() catch {};
    tui_app.intercept_controller = &intercept_controller;
    tui_app.listener = &listener;
    tui_app.session_store = &session_store;
    tui_app.event_ring = event_ring;
    tui_app.config.deinit();
    tui_app.config = try loaded.config.clone(allocator);
    app = tui_app;

    defer {
        if (app) |*a| a.deinit();
    }

    // 7. Main Coordination Loop
    var event_drain_buf: [32]Charon.event.Event = undefined;

    while (true) {
        // A. Step network listener (10ms timeout)
        _ = try listener.tick(10);

        // Process any received client requests and forward
        for (listener.connections) |*conn| {
            Charon.proxy.processConnection(&listener, conn, event_ring, &session_store, &intercept_controller, if (app) |*a| &a.scope else null);
        }

        // Sweep expired held requests
        const now_ns = std.time.nanoTimestamp();
        _ = intercept_controller.sweepExpired(now_ns, &listener, &session_store, event_ring);

        // B. Drain new events from ring buffer into TUI app
        const read_count = event_ring.read(&event_drain_buf);
        if (read_count > 0 and app != null) {
            for (event_drain_buf[0..read_count]) |ev| {
                try app.?.upsertEvent(ev);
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

        // D. Transactional SIGHUP reload
        if (Charon.config.getAndClearReloadFlag()) {
            const ctx = Charon.config.reload.ReloadContext{
                .current_session_count = session_store.len,
                .current_held_intercept_count = intercept_controller.queue.len,
                .current_repeater_tabs_count = if (app) |*a| if (a.repeater_manager) |r| r.tabs.items.len else 0 else 0,
                .max_history_in_any_tab = 0,
                .current_connections = listener.activeConnectionCount(),
                .current_ca_cert_path = loaded.config.tls.ca_cert_path,
                .current_ca_key_path = loaded.config.tls.ca_key_path,
                .current_host = loaded.config.proxy.host,
                .current_port = loaded.config.proxy.port,
            };

            const rel_res = Charon.config.reload.prepareReload(allocator, loaded.resolved_path, loaded.cli_flags, ctx);
            switch (rel_res) {
                .ok => |*cand| {
                    var c = cand.*;
                    if (c.needs_listener_rebind) {
                        var new_listener = Charon.net.TcpListener.init(allocator, .{
                            .bind_address = c.config.proxy.host,
                            .port = c.config.proxy.port,
                            .max_connections = c.config.proxy.max_connections,
                        }) catch |err| {
                            std.log.err("Failed to bind replacement listener: {s}", .{@errorName(err)});
                            c.deinit();
                            if (app) |*a| a.status_message = "Reload failed: listener rebind error";
                            continue;
                        };
                        new_listener.start() catch |err| {
                            std.log.err("Failed to start replacement listener: {s}", .{@errorName(err)});
                            new_listener.deinit();
                            c.deinit();
                            if (app) |*a| a.status_message = "Reload failed: listener start error";
                            continue;
                        };

                        // Atomic listener swap
                        listener.stop();
                        listener.deinit();
                        listener = new_listener;
                        if (app) |*a| {
                            a.listener = &listener;
                            a.port = c.config.proxy.port;
                        }
                    }

                    loaded.config.deinit();
                    loaded.config = c.config;
                    if (app) |*a| {
                        a.config.deinit();
                        a.config = loaded.config.clone(allocator) catch loaded.config;
                        a.scope.deinit();
                        a.scope = Charon.scope.Scope.initFromConfig(allocator, loaded.config.scope) catch Charon.scope.Scope.init(allocator);
                        a.status_message = "Configuration reloaded";
                    }
                },
                .err => |msg| {
                    std.log.err("Reload rejected: {s}", .{msg});
                    if (app) |*a| a.status_message = msg;
                },
            }
        }
    }
}
