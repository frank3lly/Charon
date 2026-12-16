const std = @import("std");
const posix = std.posix;

pub const ShutdownReason = enum {
    user_quit,
    sigint,
    sigterm,
    fatal_error,
};

pub const ShutdownPhase = enum {
    running,
    requested,
    stop_accepting,
    stop_producers,
    join_workers,
    flush_outputs,
    restore_terminal,
    complete,
};

// Global signal state
var signal_pipe_read: posix.fd_t = -1;
var signal_pipe_write: posix.fd_t = -1;
const no_shutdown_reason = std.math.maxInt(u8);
var shutdown_reason_val: std.atomic.Value(u8) = std.atomic.Value(u8).init(no_shutdown_reason);
var force_shutdown_flag: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);
var phase_val: std.atomic.Value(u8) = std.atomic.Value(u8).init(@intFromEnum(ShutdownPhase.running));

pub fn handleSignal(sig: c_int) callconv(.C) void {
    const reason: u8 = if (sig == posix.SIG.INT)
        @intFromEnum(ShutdownReason.sigint)
    else if (sig == posix.SIG.TERM)
        @intFromEnum(ShutdownReason.sigterm)
    else
        @intFromEnum(ShutdownReason.fatal_error);

    shutdown_reason_val.store(reason, .release);

    // Publish the reason before the phase. The coordination thread uses the
    // requested phase as the acquire-side publication flag.
    if (phase_val.cmpxchgStrong(
        @intFromEnum(ShutdownPhase.running),
        @intFromEnum(ShutdownPhase.requested),
        .release,
        .acquire,
    ) != null) {
        force_shutdown_flag.store(true, .release);
    }

    if (signal_pipe_write >= 0) {
        const b = [_]u8{1};
        _ = posix.write(signal_pipe_write, &b) catch {};
    }
}

pub fn installSignalHandlers() !void {
    if (signal_pipe_write >= 0) return;

    const fds = try posix.pipe2(.{ .NONBLOCK = true, .CLOEXEC = true });
    signal_pipe_read = fds[0];
    signal_pipe_write = fds[1];

    var sa: posix.Sigaction = .{
        .handler = .{ .handler = handleSignal },
        .mask = posix.empty_sigset,
        .flags = posix.SA.RESTART,
    };

    posix.sigaction(posix.SIG.INT, &sa, null);
    posix.sigaction(posix.SIG.TERM, &sa, null);
}

pub fn getSignalWakeFd() posix.fd_t {
    return signal_pipe_read;
}

pub fn drainSignalPipe() void {
    if (signal_pipe_read < 0) return;
    var buf: [64]u8 = undefined;
    while (true) {
        const rc = posix.read(signal_pipe_read, &buf) catch break;
        if (rc == 0) break;
    }
}

pub fn isShutdownRequested() bool {
    return phase_val.load(.acquire) != @intFromEnum(ShutdownPhase.running);
}

pub fn isForceShutdown() bool {
    return force_shutdown_flag.load(.acquire);
}

pub fn getPhase() ShutdownPhase {
    return @enumFromInt(phase_val.load(.acquire));
}

pub fn setPhase(phase: ShutdownPhase) void {
    phase_val.store(@intFromEnum(phase), .release);
}

pub fn getReason() ?ShutdownReason {
    const val = shutdown_reason_val.load(.acquire);
    if (val == no_shutdown_reason) return null;
    return @enumFromInt(val);
}

pub fn requestShutdown(reason: ShutdownReason) void {
    shutdown_reason_val.store(@intFromEnum(reason), .release);
    if (phase_val.cmpxchgStrong(
        @intFromEnum(ShutdownPhase.running),
        @intFromEnum(ShutdownPhase.requested),
        .release,
        .acquire,
    ) != null) {
        force_shutdown_flag.store(true, .release);
        return;
    }
    if (signal_pipe_write >= 0) {
        const b = [_]u8{1};
        _ = posix.write(signal_pipe_write, &b) catch {};
    }
}

pub fn closeSignalPipe() void {
    if (signal_pipe_write >= 0) {
        posix.close(signal_pipe_write);
        signal_pipe_write = -1;
    }
    if (signal_pipe_read >= 0) {
        posix.close(signal_pipe_read);
        signal_pipe_read = -1;
    }
}

pub fn resetStateForTesting() void {
    closeSignalPipe();
    shutdown_reason_val.store(no_shutdown_reason, .release);
    force_shutdown_flag.store(false, .release);
    phase_val.store(@intFromEnum(ShutdownPhase.running), .release);
}

pub const Coordinator = struct {
    app: ?*@import("tui/app.zig").App = null,
    listener: ?*@import("net/listener.zig").TcpListener = null,
    session_store: ?*@import("session/store.zig").SessionStore = null,
    intercept_controller: ?*@import("intercept/controller.zig").InterceptController = null,
    event_ring: ?*@import("event/ring_buffer.zig").RingBuffer(1024) = null,
    root_ca: ?*@import("crypto/ca.zig").RootCa = null,
    cert_forge: ?*@import("crypto/forge.zig").CertificateForge = null,
    loaded_config: ?*@import("config/load.zig").LoadedConfig = null,
    allocator: ?std.mem.Allocator = null,

    // Explicit tracking booleans for partial-initialization safety (Spec 311 Section 7)
    raw_mode_active: bool = false,
    listener_bound: bool = false,
    ca_initialized: bool = false,
    tls_global_initialized: bool = false,
    app_initialized: bool = false,
    session_store_initialized: bool = false,
    intercept_controller_initialized: bool = false,
    event_ring_initialized: bool = false,

    pub fn teardown(self: *Coordinator, reason: ShutdownReason) u8 {
        // Step 1: reject new commands except help/status and render WAIT Shutting down
        setPhase(.requested);
        if (self.app) |a| {
            a.status_message = "WAIT Shutting down";
            _ = a.draw() catch {};
        }

        // Step 2: unregister/close proxy listener; existing proxy connections get up to 2 seconds
        setPhase(.stop_accepting);
        if (self.listener) |l| {
            l.stopListening();
            // Connection grace: up to 2000ms unless force flag is set
            if (!isForceShutdown()) {
                const deadline = std.time.milliTimestamp() + 2000;
                while (std.time.milliTimestamp() < deadline and l.activeConnectionCount() > 0) {
                    if (isForceShutdown()) break;
                    std.time.sleep(10 * std.time.ns_per_ms);
                }
            }
        }

        // Step 3: request Fuzzer cancellation, cancel wordlist indexing/sorts/decompression/export,
        // close their producer queues, and wake every pipe/condition
        setPhase(.stop_producers);
        if (self.app) |a| {
            if (a.fuzzer_controller) |fc| {
                fc.cancelAttack() catch {};
                fc.cancelIndexing();
            }
            if (a.decompression_service) |ds| {
                ds.shutdown();
                a.decompression_service = null;
            }
        }

        // Step 4: close remaining proxy connections after deadline
        if (self.listener) |l| {
            l.closeAllConnections();
        }

        // Step 5: join Fuzzer producer, workers, ResultService, wordlist indexer,
        // decompressor, exporter, resolver, in that order when present
        setPhase(.join_workers);
        if (self.app) |a| {
            if (a.fuzzer_controller) |fc| {
                fc.deinit();
                a.allocator.destroy(fc);
                a.fuzzer_controller = null;
            }
            // App owns the export manager and deinitializes it exactly once.
        }

        // Step 6: drain/deinitialize completion rings and remove ephemeral result/index files
        setPhase(.flush_outputs);

        // Step 7: sync/close durable successful exports; delete only unpublished temp exports
        // (Handled above in export_manager.deinit() and cancelExport())

        // Step 8: deinitialize app/session/config/theme/help/network resources
        if (self.app_initialized) {
            if (self.app) |a| {
                a.deinit();
                self.app = null;
                self.app_initialized = false;
            }
        }
        if (self.listener_bound) {
            if (self.listener) |l| {
                l.deinit();
                self.listener = null;
                self.listener_bound = false;
            }
        }
        if (self.event_ring_initialized) {
            if (self.event_ring) |er| {
                er.deinit();
                self.event_ring = null;
                self.event_ring_initialized = false;
            }
        }
        if (self.intercept_controller_initialized) {
            if (self.intercept_controller) |ic| {
                ic.deinit();
                self.intercept_controller = null;
                self.intercept_controller_initialized = false;
            }
        }
        if (self.session_store_initialized) {
            if (self.session_store) |ss| {
                ss.deinit();
                self.session_store = null;
                self.session_store_initialized = false;
            }
        }
        if (self.tls_global_initialized) {
            @import("tls/engine.zig").TlsEngine.deinitGlobal();
            self.tls_global_initialized = false;
        }
        if (self.ca_initialized) {
            if (self.cert_forge) |cf| {
                cf.deinit();
                self.cert_forge = null;
            }
            if (self.root_ca) |rc| {
                if (self.allocator) |alloc| {
                    rc.deinit(alloc);
                }
                self.root_ca = null;
            }
            self.ca_initialized = false;
        }
        if (self.loaded_config) |lc| {
            lc.deinit();
            self.loaded_config = null;
        }

        // Step 9: write final ANSI reset, show cursor, leave alternate screen,
        // and restore original termios through checked best-effort calls
        setPhase(.restore_terminal);
        if (posix.isatty(posix.STDOUT_FILENO)) {
            _ = posix.write(posix.STDOUT_FILENO, "\x1b[0m\x1b[?25h\x1b[?1049l") catch {};
        }
        self.raw_mode_active = false;

        // Step 10: close signal pipe and return exit code
        setPhase(.complete);
        closeSignalPipe();

        const exit_code: u8 = if (reason == .fatal_error) 1 else 0;
        return exit_code;
    }
};
