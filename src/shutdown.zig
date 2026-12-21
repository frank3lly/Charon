const std = @import("std");
const builtin = @import("builtin");
const posix = std.posix;
const windows = std.os.windows;
const platform = @import("platform.zig");
const app_mod = if (builtin.os.tag == .windows) @import("tui/app_windows_stub.zig") else @import("tui/app.zig");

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

extern "kernel32" fn SetEvent(hEvent: windows.HANDLE) callconv(.winapi) windows.BOOL;
extern "kernel32" fn ResetEvent(hEvent: windows.HANDLE) callconv(.winapi) windows.BOOL;

const WakeHandle = if (builtin.os.tag == .windows) windows.HANDLE else posix.fd_t;
const no_wake_handle: WakeHandle = if (builtin.os.tag == .windows) undefined else -1;

// Global signal state
var signal_pipe_read: WakeHandle = no_wake_handle;
var signal_pipe_write: WakeHandle = no_wake_handle;
var signal_wake_valid: bool = false;
const no_shutdown_reason = std.math.maxInt(u8);
var shutdown_reason_val: std.atomic.Value(u8) = std.atomic.Value(u8).init(no_shutdown_reason);
var force_shutdown_flag: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);
var phase_val: std.atomic.Value(u8) = std.atomic.Value(u8).init(@intFromEnum(ShutdownPhase.running));

fn markRequested(reason: ShutdownReason) void {
    shutdown_reason_val.store(@intFromEnum(reason), .release);
    if (phase_val.cmpxchgStrong(
        @intFromEnum(ShutdownPhase.running),
        @intFromEnum(ShutdownPhase.requested),
        .release,
        .acquire,
    ) != null) {
        force_shutdown_flag.store(true, .release);
    }
}

fn signalWake() void {
    if (!signal_wake_valid) return;
    if (comptime builtin.os.tag == .windows) {
        _ = SetEvent(signal_pipe_write);
    } else {
        const b = [_]u8{1};
        _ = posix.write(signal_pipe_write, &b) catch {};
    }
}

pub fn handleSignal(sig: c_int) callconv(.C) void {
    if (comptime builtin.os.tag == .windows) {
        const reason: ShutdownReason = if (sig == 0 or sig == 2) .sigint else .sigterm;
        markRequested(reason);
        signalWake();
        return;
    }
    const reason: u8 = if (sig == posix.SIG.INT)
        @intFromEnum(ShutdownReason.sigint)
    else if (sig == posix.SIG.TERM)
        @intFromEnum(ShutdownReason.sigterm)
    else
        @intFromEnum(ShutdownReason.fatal_error);
    shutdown_reason_val.store(reason, .release);
    if (phase_val.cmpxchgStrong(
        @intFromEnum(ShutdownPhase.running),
        @intFromEnum(ShutdownPhase.requested),
        .release,
        .acquire,
    ) != null) {
        force_shutdown_flag.store(true, .release);
    }
    if (signal_wake_valid) {
        const b = [_]u8{1};
        _ = posix.write(signal_pipe_write, &b) catch {};
    }
}

fn consoleCtrlHandler(ctrl_type: windows.DWORD) callconv(.winapi) windows.BOOL {
    switch (ctrl_type) {
        windows.CTRL_C_EVENT => {
            markRequested(.sigint);
            signalWake();
            return 1;
        },
        windows.CTRL_BREAK_EVENT => {
            markRequested(.sigint);
            signalWake();
            return 1;
        },
        windows.CTRL_CLOSE_EVENT => {
            markRequested(.sigterm);
            signalWake();
            return 1;
        },
        else => return 0,
    }
}

pub fn installSignalHandlers() !void {
    if (signal_wake_valid) return;

    if (comptime builtin.os.tag == .windows) {
        const event = windows.kernel32.CreateEventExW(null, null, windows.CREATE_EVENT_MANUAL_RESET, windows.EVENT_ALL_ACCESS) orelse return error.OutOfMemory;
        signal_pipe_read = event;
        signal_pipe_write = event;
        signal_wake_valid = true;
        _ = windows.kernel32.SetConsoleCtrlHandler(consoleCtrlHandler, 1);
        return;
    }

    const fds = try posix.pipe2(.{ .NONBLOCK = true, .CLOEXEC = true });
    signal_pipe_read = fds[0];
    signal_pipe_write = fds[1];
    signal_wake_valid = true;

    var sa: posix.Sigaction = .{
        .handler = .{ .handler = handleSignal },
        .mask = posix.empty_sigset,
        .flags = posix.SA.RESTART,
    };

    posix.sigaction(posix.SIG.INT, &sa, null);
    posix.sigaction(posix.SIG.TERM, &sa, null);
}

pub fn getSignalWakeFd() WakeHandle {
    return signal_pipe_read;
}

pub fn drainSignalPipe() void {
    if (!signal_wake_valid) return;
    if (comptime builtin.os.tag == .windows) {
        _ = ResetEvent(signal_pipe_read);
        return;
    }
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
    markRequested(reason);
    if (!signal_wake_valid) return;
    if (getPhase() == .requested and isForceShutdown()) return;
    signalWake();
}

pub fn closeSignalPipe() void {
    if (!signal_wake_valid) return;
    if (comptime builtin.os.tag == .windows) {
        if (signal_wake_valid) {
            windows.CloseHandle(signal_pipe_read);
        }
    } else {
        if (signal_pipe_write >= 0) {
            posix.close(signal_pipe_write);
            signal_pipe_write = no_wake_handle;
        }
        if (signal_pipe_read >= 0) {
            posix.close(signal_pipe_read);
            signal_pipe_read = no_wake_handle;
        }
    }
    signal_wake_valid = false;
}

pub fn resetStateForTesting() void {
    closeSignalPipe();
    shutdown_reason_val.store(no_shutdown_reason, .release);
    force_shutdown_flag.store(false, .release);
    phase_val.store(@intFromEnum(ShutdownPhase.running), .release);
}

pub const Coordinator = struct {
    app: ?*app_mod.App = null,
    listener: ?*@import("net/listener.zig").TcpListener = null,
    session_store: ?*@import("session/store.zig").SessionStore = null,
    intercept_controller: ?*@import("intercept/controller.zig").InterceptController = null,
    event_ring: ?*@import("event/ring_buffer.zig").RingBuffer(1024) = null,
    root_ca: ?*@import("crypto/ca.zig").RootCa = null,
    cert_forge: ?*@import("crypto/forge.zig").CertificateForge = null,
    loaded_config: ?*@import("config/load.zig").LoadedConfig = null,
    allocator: ?std.mem.Allocator = null,

    raw_mode_active: bool = false,
    listener_bound: bool = false,
    ca_initialized: bool = false,
    tls_global_initialized: bool = false,
    app_initialized: bool = false,
    session_store_initialized: bool = false,
    intercept_controller_initialized: bool = false,
    event_ring_initialized: bool = false,

    pub fn teardown(self: *Coordinator, reason: ShutdownReason) u8 {
        setPhase(.requested);
        if (self.app) |a| {
            a.status_message = "WAIT Shutting down";
            _ = a.draw() catch {};
        }

        setPhase(.stop_accepting);
        if (self.listener) |l| {
            l.stopListening();
            if (!isForceShutdown()) {
                const deadline = std.time.milliTimestamp() + 2000;
                while (std.time.milliTimestamp() < deadline and l.activeConnectionCount() > 0) {
                    if (isForceShutdown()) break;
                    std.time.sleep(10 * std.time.ns_per_ms);
                }
            }
        }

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

        if (self.listener) |l| {
            l.closeAllConnections();
        }
        setPhase(.join_workers);
        if (self.app) |a| {
            if (a.fuzzer_controller) |fc| {
                fc.deinit();
                a.allocator.destroy(fc);
                a.fuzzer_controller = null;
            }
        }

        setPhase(.flush_outputs);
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

        setPhase(.restore_terminal);
        if (platform.stdoutIsTty()) {
            _ = platform.writeStdout("\x1b[0m\x1b[?25h\x1b[?1049l") catch {};
        }
        self.raw_mode_active = false;

        setPhase(.complete);
        closeSignalPipe();

        const exit_code: u8 = if (reason == .fatal_error) 1 else 0;
        return exit_code;
    }
};
