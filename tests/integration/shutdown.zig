const std = @import("std");
const testing = std.testing;
const posix = std.posix;
const Charon = @import("Charon");
const shutdown = Charon.shutdown;

test "Shutdown state machine: initial state is running and no signal" {
    shutdown.resetStateForTesting();
    defer shutdown.resetStateForTesting();

    try testing.expectEqual(shutdown.ShutdownPhase.running, shutdown.getPhase());
    try testing.expect(!shutdown.isShutdownRequested());
    try testing.expect(!shutdown.isForceShutdown());
    try testing.expectEqual(@as(?shutdown.ShutdownReason, null), shutdown.getReason());
}

test "Shutdown signal handling: SIGINT/SIGTERM delivery and non-blocking wake pipe" {
    shutdown.resetStateForTesting();
    defer shutdown.resetStateForTesting();

    try shutdown.installSignalHandlers();
    const wake_fd = shutdown.getSignalWakeFd();
    try testing.expect(wake_fd >= 0);

    // Simulate SIGINT
    shutdown.handleSignal(posix.SIG.INT);

    try testing.expect(shutdown.isShutdownRequested());
    try testing.expectEqual(shutdown.ShutdownPhase.requested, shutdown.getPhase());
    try testing.expectEqual(shutdown.ShutdownReason.sigint, shutdown.getReason().?);
    try testing.expect(!shutdown.isForceShutdown());

    // Verify 1 byte written to wake pipe
    var buf: [8]u8 = undefined;
    const rc = try posix.read(wake_fd, &buf);
    try testing.expectEqual(@as(usize, 1), rc);
    try testing.expectEqual(@as(u8, 1), buf[0]);

    // Second signal sets force flag
    shutdown.handleSignal(posix.SIG.INT);
    try testing.expect(shutdown.isForceShutdown());
}

test "Shutdown signal handling: SIGTERM sets sigterm reason" {
    shutdown.resetStateForTesting();
    defer shutdown.resetStateForTesting();

    try shutdown.installSignalHandlers();

    shutdown.handleSignal(posix.SIG.TERM);
    try testing.expect(shutdown.isShutdownRequested());
    try testing.expectEqual(shutdown.ShutdownReason.sigterm, shutdown.getReason().?);

    shutdown.drainSignalPipe();
}

test "Shutdown coordinator: ordered phase transitions and exit code" {
    shutdown.resetStateForTesting();
    defer shutdown.resetStateForTesting();

    try shutdown.installSignalHandlers();

    var coord = shutdown.Coordinator{
        .allocator = testing.allocator,
    };

    // Teardown with sigint reason
    const code = coord.teardown(.sigint);
    try testing.expectEqual(@as(u8, 0), code);
    try testing.expectEqual(shutdown.ShutdownPhase.complete, shutdown.getPhase());

    // Fatal error teardown returns exit code 1
    shutdown.resetStateForTesting();
    var coord_fatal = shutdown.Coordinator{
        .allocator = testing.allocator,
    };
    const fatal_code = coord_fatal.teardown(.fatal_error);
    try testing.expectEqual(@as(u8, 1), fatal_code);
    try testing.expectEqual(shutdown.ShutdownPhase.complete, shutdown.getPhase());
}

test "Shutdown coordinator: partial initialization safety and zero leaks" {
    shutdown.resetStateForTesting();
    defer shutdown.resetStateForTesting();

    try shutdown.installSignalHandlers();

    // Partial init: only listener bound and raw_mode set, no app or other subsystems
    var listener = try Charon.net.TcpListener.init(testing.allocator, .{
        .bind_address = "127.0.0.1",
        .port = 0,
        .max_connections = 16,
    });

    var coord = shutdown.Coordinator{
        .allocator = testing.allocator,
        .listener = &listener,
        .listener_bound = true,
        .raw_mode_active = false,
        .app_initialized = false,
    };

    const exit_code = coord.teardown(.user_quit);
    try testing.expectEqual(@as(u8, 0), exit_code);
    try testing.expectEqual(shutdown.ShutdownPhase.complete, shutdown.getPhase());
    try testing.expect(!coord.listener_bound);
    try testing.expect(coord.listener == null);
}

test "Shutdown coordinator: full subsystem ordered teardown with leak check" {
    shutdown.resetStateForTesting();
    defer shutdown.resetStateForTesting();

    try shutdown.installSignalHandlers();

    // Initialize RootCA and CertForge
    var root_ca = try Charon.crypto.RootCa.init(testing.allocator);
    var cert_forge = Charon.crypto.CertificateForge.init(testing.allocator, &root_ca);
    try Charon.tls.TlsEngine.initGlobal();

    // SessionStore and InterceptController
    var session_store = try Charon.session.SessionStore.init(testing.allocator, .{
        .capacity = 10,
        .max_request_bytes = 1024,
        .max_response_bytes = 1024,
    });
    var intercept_controller = try Charon.intercept.InterceptController.init(testing.allocator, .{
        .enabled = false,
        .queue_capacity = 10,
    });

    // EventRing
    const RB = Charon.event.RingBuffer(1024);
    const event_ring = try RB.init(testing.allocator);

    // TcpListener
    var listener = try Charon.net.TcpListener.init(testing.allocator, .{
        .bind_address = "127.0.0.1",
        .port = 0,
        .max_connections = 16,
    });

    // TUI App
    var app = try Charon.tui.App.init(testing.allocator, 8080);

    var coord = shutdown.Coordinator{
        .allocator = testing.allocator,
        .app = &app,
        .listener = &listener,
        .session_store = &session_store,
        .intercept_controller = &intercept_controller,
        .event_ring = event_ring,
        .root_ca = &root_ca,
        .cert_forge = &cert_forge,
        .raw_mode_active = false,
        .listener_bound = true,
        .ca_initialized = true,
        .tls_global_initialized = true,
        .app_initialized = true,
        .session_store_initialized = true,
        .intercept_controller_initialized = true,
        .event_ring_initialized = true,
    };

    const exit_code = coord.teardown(.sigterm);
    try testing.expectEqual(@as(u8, 0), exit_code);
    try testing.expectEqual(shutdown.ShutdownPhase.complete, shutdown.getPhase());
}
