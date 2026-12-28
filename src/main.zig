const std = @import("std");
const builtin = @import("builtin");
const Charon = @import("Charon");

pub fn main() !void {
    if (comptime builtin.os.tag == .windows) {
        return @import("main_windows.zig").main();
    }
    return mainPosix();
}

fn mainPosix() !void {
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
        const stderr = std.io.getStdErr().writer();
        stderr.print("charon: error: {s}\nTry 'charon --help'.\n", .{@errorName(err)}) catch {};
        std.process.exit(2);
    };

    if (cli_flags.show_help) {
        const stdout = std.io.getStdOut().writer();
        stdout.writeAll(Charon.config.load.USAGE_STRING) catch {};
        return;
    }

    if (cli_flags.show_version) {
        const stdout = std.io.getStdOut().writer();
        stdout.print("charon {s}\n", .{Charon.version.version}) catch {};
        return;
    }

    var loaded = Charon.config.load.loadConfiguration(allocator, cli_flags) catch |err| {
        const stderr = std.io.getStdErr().writer();
        stderr.print("charon: configuration error: {s}\nTry 'charon --help'.\n", .{@errorName(err)}) catch {};
        std.process.exit(2);
    };

    try Charon.shutdown.installSignalHandlers();
    Charon.config.reload.installSignalHandler();

    var coord = Charon.shutdown.Coordinator{
        .allocator = allocator,
        .loaded_config = &loaded,
    };

    // Spec 406: opt-in plugin registry loaded from config (failures warn only).
    const config_dir: ?[]const u8 = if (loaded.resolved_path) |p| (std.fs.path.dirname(p) orelse ".") else null;
    var plugin_registry = Charon.plugin.PluginRegistry.init(allocator);
    defer plugin_registry.deinit();
    plugin_registry.loadFromConfig(loaded.config.plugins, config_dir);
    var clean_shutdown = false;
    defer {
        if (!clean_shutdown) {
            _ = coord.teardown(.fatal_error);
        }
    }

    // 2. Initialize Root CA and Certificate Forge
    var root_ca = try Charon.crypto.RootCa.init(allocator);
    coord.root_ca = &root_ca;
    coord.ca_initialized = true;

    var cert_forge = Charon.crypto.CertificateForge.init(allocator, &root_ca);
    coord.cert_forge = &cert_forge;

    try Charon.tls.TlsEngine.initGlobal();
    coord.tls_global_initialized = true;

    Charon.proxy.ConnectHandler.init(&cert_forge);
    Charon.proxy.ConnectHandler.setUpstreamVerify(loaded.config.tls.upstream_verify);

    // 3. Initialize Session Store & Intercept Controller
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

    // Spec 506/510 (BUG-28): install [[intercept.rules]] from the loaded
    // config. They were parsed and validated but never applied, so enabling
    // interception held every non-CONNECT request.
    if (loaded.config.intercept.rules.len > 0) {
        const owned_rules = try Charon.intercept.InterceptController.rulesFromConfig(allocator, loaded.config.intercept.rules);
        defer {
            for (owned_rules) |*r| r.deinit();
            allocator.free(owned_rules);
        }
        try intercept_controller.setRules(owned_rules);
    }

    // 4. Initialize Event Bus Ring Buffer
    const RB = Charon.event.RingBuffer(1024);
    const event_ring = try RB.init(allocator);
    coord.event_ring = event_ring;
    coord.event_ring_initialized = true;

    // 5. Initialize TCP Listener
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

    // 6. Initialize TUI
    var tui_app = try Charon.tui.App.init(allocator, loaded.config.proxy.port);
    try tui_app.terminal.enableRawMode();
    coord.raw_mode_active = true;
    tui_app.intercept_controller = &intercept_controller;
    tui_app.listener = &listener;
    tui_app.session_store = &session_store;
    tui_app.event_ring = event_ring;
    tui_app.config.deinit();
    tui_app.config = try loaded.config.clone(allocator);
    tui_app.applyCookieConfig(tui_app.config.cookies);
    _ = tui_app.applyKeybindingConfig(tui_app.config.keybindings);
    tui_app.plugins = &plugin_registry;
    coord.app = &tui_app;
    coord.app_initialized = true;

    // 7. Main Coordination Loop
    var event_drain_buf: [32]Charon.event.Event = undefined;

    while (true) {
        // A. Check for shutdown signal or user quit request
        if (Charon.shutdown.isShutdownRequested() or tui_app.should_quit) {
            const reason = Charon.shutdown.getReason() orelse .user_quit;
            const exit_code = coord.teardown(reason);
            plugin_registry.deinit();
            clean_shutdown = true;
            std.process.exit(exit_code);
        }

        // B. Step network listener (10ms timeout)
        _ = try listener.tick(10);

        // Process any received client requests and forward
        for (listener.connections) |*conn| {
            Charon.proxy.processConnection(&listener, conn, event_ring, &session_store, &intercept_controller, &tui_app.scope, tui_app.cookie_jar, &plugin_registry);
        }

        // Sweep expired held requests
        const now_ns = std.time.nanoTimestamp();
        _ = intercept_controller.sweepExpired(now_ns, &listener, &session_store, event_ring);

        // C. Drain new events from ring buffer into TUI app
        const read_count = event_ring.read(&event_drain_buf);
        if (read_count > 0) {
            for (event_drain_buf[0..read_count]) |ev| {
                try tui_app.upsertEvent(ev);
            }
        }

        // D. Process TUI user input & redraw frame. Drain all currently
        // buffered input (for example a bracketed/text paste) before drawing
        // once, so paste does not redraw character-by-character and flicker.
        var drained: usize = 0;
        while (drained < 4096) : (drained += 1) {
            const key = tui_app.terminal.readKey();
            if (key.key == .none) break;
            tui_app.handleKey(key);
            if (tui_app.should_quit or Charon.shutdown.isShutdownRequested()) break;
        }
        if (tui_app.should_quit or Charon.shutdown.isShutdownRequested()) {
            const reason = Charon.shutdown.getReason() orelse .user_quit;
            const exit_code = coord.teardown(reason);
            plugin_registry.deinit();
            clean_shutdown = true;
            std.process.exit(exit_code);
        }
        // Spec 503/508 (BUG-23): a frame that exceeds the render buffer keeps
        // the previous frame and reports a UI error; it must never terminate
        // the proxy.
        tui_app.draw() catch |err| {
            std.log.err("frame render failed: {s}", .{@errorName(err)});
        };

        // E. Transactional SIGHUP reload
        if (Charon.config.getAndClearReloadFlag()) {
            const ctx = Charon.config.reload.ReloadContext{
                .current_session_count = session_store.len,
                .current_held_intercept_count = intercept_controller.queue.len,
                .current_repeater_tabs_count = if (tui_app.repeater_manager) |r| r.tabs.items.len else 0,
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

                    // Prepare every fallible app-owned candidate before mutating live state.
                    var app_config = c.config.clone(allocator) catch {
                        c.deinit();
                        tui_app.status_message = "Reload failed: out of memory";
                        continue;
                    };
                    var app_scope = Charon.scope.Scope.initFromConfig(allocator, c.config.scope) catch {
                        app_config.deinit();
                        c.deinit();
                        tui_app.status_message = "Reload failed: invalid scope";
                        continue;
                    };

                    if (c.needs_listener_rebind) {
                        var new_listener = Charon.net.TcpListener.init(allocator, .{
                            .bind_address = c.config.proxy.host,
                            .port = c.config.proxy.port,
                            .max_connections = c.config.proxy.max_connections,
                        }) catch |err| {
                            std.log.err("Failed to bind replacement listener: {s}", .{@errorName(err)});
                            app_scope.deinit();
                            app_config.deinit();
                            c.deinit();
                            tui_app.status_message = "Reload failed: listener rebind error";
                            continue;
                        };
                        new_listener.start() catch |err| {
                            std.log.err("Failed to start replacement listener: {s}", .{@errorName(err)});
                            new_listener.deinit();
                            app_scope.deinit();
                            app_config.deinit();
                            c.deinit();
                            tui_app.status_message = "Reload failed: listener start error";
                            continue;
                        };

                        listener.stop();
                        listener.deinit();
                        listener = new_listener;
                        coord.listener = &listener;
                        tui_app.listener = &listener;
                        held_disconnect.listener = &listener;
                        listener.held_disconnect_cb = &HeldDisconnect.onDisconnect;
                        listener.held_disconnect_ctx = &held_disconnect;
                        tui_app.port = c.config.proxy.port;
                    }

                    loaded.config.deinit();
                    loaded.config = c.config;
                    tui_app.config.deinit();
                    tui_app.config = app_config;
                    tui_app.applyCookieConfig(tui_app.config.cookies);
                    _ = tui_app.applyKeybindingConfig(tui_app.config.keybindings);
                    // Spec 406: clear plugin-owned topic pointers before the
                    // transactional candidate swap unloads old plugins.
                    tui_app.onPluginsReloaded();
                    const reload_config_dir: ?[]const u8 = if (loaded.resolved_path) |p| (std.fs.path.dirname(p) orelse ".") else null;
                    plugin_registry.reload(tui_app.config.plugins, reload_config_dir);
                    tui_app.scope.deinit();
                    tui_app.scope = app_scope;
                    Charon.proxy.ConnectHandler.setUpstreamVerify(tui_app.config.tls.upstream_verify);
                    tui_app.status_message = "Configuration reloaded";
                },
                .err => |msg| {
                    std.log.err("Reload rejected: {s}", .{msg});
                    tui_app.status_message = msg;
                },
            }
        }
    }
}
