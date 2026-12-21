const std = @import("std");
const builtin = @import("builtin");
const windows = std.os.windows;

pub const is_windows = builtin.os.tag == .windows;

pub const PathState = enum {
    missing,
    file,
    symlink,
    other,
    access_denied,
};

/// Returns environment variable contents into a caller-provided buffer.
pub fn getenvBuf(key: []const u8, buf: []u8) ?[]const u8 {
    if (!is_windows) {
        if (std.posix.getenv(key)) |v| {
            if (v.len > buf.len) return null;
            @memcpy(buf[0..v.len], v);
            return buf[0..v.len];
        }
        return null;
    }
    const owned = std.process.getEnvVarOwned(std.heap.page_allocator, key) catch return null;
    defer std.heap.page_allocator.free(owned);
    if (owned.len > buf.len) return null;
    @memcpy(buf[0..owned.len], owned);
    return buf[0..owned.len];
}

threadlocal var env_tls_buf: [4096]u8 = undefined;
pub fn getenv(key: []const u8) ?[]const u8 {
    return getenvBuf(key, &env_tls_buf);
}

pub fn getEnvOwned(allocator: std.mem.Allocator, key: []const u8) ![]u8 {
    return std.process.getEnvVarOwned(allocator, key);
}

pub fn pid() u32 {
    if (is_windows) return windows.GetCurrentProcessId();
    return @intCast(std.posix.system.getpid());
}

pub fn stdoutIsTty() bool {
    if (is_windows) {
        const h = kernel32GetStdHandle(windows.STD_OUTPUT_HANDLE) orelse return false;
        var mode: windows.DWORD = undefined;
        return windows.kernel32.GetConsoleMode(h, &mode) != 0;
    }
    return std.posix.isatty(std.posix.STDOUT_FILENO);
}

fn kernel32GetStdHandle(id: windows.DWORD) ?windows.HANDLE {
    return windows.kernel32.GetStdHandle(id);
}

pub const WriteError = error{
    WouldBlock,
    BrokenPipe,
    AccessDenied,
    NotOpenForWriting,
    InputOutput,
    NoSpaceLeft,
    DiskQuota,
    FileTooBig,
    DeviceBusy,
    SystemResources,
};

pub fn writeStdout(bytes: []const u8) WriteError!usize {
    if (is_windows) {
        const h = kernel32GetStdHandle(windows.STD_OUTPUT_HANDLE) orelse return error.NotOpenForWriting;
        return windows.WriteFile(h, bytes, null) catch |err| switch (err) {
            error.BrokenPipe => error.BrokenPipe,
            error.NotOpenForWriting => error.NotOpenForWriting,
            error.SystemResources => error.SystemResources,
            else => error.InputOutput,
        };
    }
    return std.posix.write(std.posix.STDOUT_FILENO, bytes) catch |err| switch (err) {
        error.WouldBlock => error.WouldBlock,
        error.BrokenPipe => error.BrokenPipe,
        error.AccessDenied => error.AccessDenied,
        error.NotOpenForWriting => error.NotOpenForWriting,
        error.InputOutput => error.InputOutput,
        error.NoSpaceLeft => error.NoSpaceLeft,
        error.DiskQuota => error.DiskQuota,
        error.FileTooBig => error.FileTooBig,
        error.DeviceBusy => error.DeviceBusy,
        error.SystemResources => error.SystemResources,
        else => error.InputOutput,
    };
}

pub fn readStdin(buf: []u8) !usize {
    if (is_windows) {
        const h = kernel32GetStdHandle(windows.STD_INPUT_HANDLE) orelse return error.NotOpenForReading;
        return windows.ReadFile(h, buf, null);
    }
    return std.posix.read(std.posix.STDIN_FILENO, buf);
}

pub fn writeFdOrStdout(fd: anytype, bytes: []const u8) !usize {
    if (is_windows) return writeStdout(bytes);
    return std.posix.write(fd, bytes);
}

/// Cross-platform path classification used for config/CA/export safety checks.
pub fn classifyPath(path: []const u8) PathState {
    if (!is_windows) {
        const stat = std.posix.fstatat(std.posix.AT.FDCWD, path, std.posix.AT.SYMLINK_NOFOLLOW) catch |err| switch (err) {
            error.FileNotFound => return .missing,
            error.AccessDenied => return .access_denied,
            else => return .other,
        };
        if (std.posix.S.ISLNK(stat.mode)) return .symlink;
        if (std.posix.S.ISREG(stat.mode)) return .file;
        return .other;
    }
    const st = std.fs.cwd().statFile(path) catch |err| switch (err) {
        error.FileNotFound => return .missing,
        error.AccessDenied => return .access_denied,
        else => return .other,
    };
    return switch (st.kind) {
        .file => .file,
        .sym_link => .symlink,
        else => .other,
    };
}

pub fn tmpDirFallback() []const u8 {
    if (is_windows) return ".";
    return "/tmp";
}

pub const WakeFd = if (is_windows) usize else std.posix.fd_t;

extern "kernel32" fn SetEvent(hEvent: windows.HANDLE) callconv(.winapi) windows.BOOL;
extern "kernel32" fn ResetEvent(hEvent: windows.HANDLE) callconv(.winapi) windows.BOOL;

/// Cross-platform wake primitive: nonblocking pipe on POSIX, manual-reset
/// event handle on Windows. notify() is async-safe enough to wake a blocked
/// consumer; drain() clears the signaled state.
pub const WakePipe = struct {
    read_fd: WakeFd = if (is_windows) 0 else -1,
    write_fd: WakeFd = if (is_windows) 0 else -1,

    pub fn init() !WakePipe {
        if (comptime is_windows) {
            const ev = windows.kernel32.CreateEventExW(null, null, windows.CREATE_EVENT_MANUAL_RESET, windows.EVENT_ALL_ACCESS) orelse return error.OutOfMemory;
            const raw: usize = @intFromPtr(ev);
            return .{ .read_fd = raw, .write_fd = raw };
        }
        const fds = try std.posix.pipe2(.{ .NONBLOCK = true, .CLOEXEC = true });
        return .{ .read_fd = fds[0], .write_fd = fds[1] };
    }

    pub fn notify(self: *const WakePipe) void {
        if (comptime is_windows) {
            if (self.write_fd == 0) return;
            _ = SetEvent(@ptrFromInt(self.write_fd));
            return;
        }
        if (self.write_fd < 0) return;
        const b = [1]u8{1};
        _ = std.posix.write(self.write_fd, &b) catch {};
    }

    pub fn drain(self: *const WakePipe) void {
        if (comptime is_windows) {
            if (self.read_fd == 0) return;
            _ = ResetEvent(@ptrFromInt(self.read_fd));
            return;
        }
        if (self.read_fd < 0) return;
        var buf: [64]u8 = undefined;
        while (true) {
            const n = std.posix.read(self.read_fd, &buf) catch break;
            if (n == 0) break;
        }
    }

    pub fn deinit(self: *WakePipe) void {
        if (comptime is_windows) {
            if (self.read_fd != 0) {
                windows.CloseHandle(@ptrFromInt(self.read_fd));
            }
            self.read_fd = 0;
            self.write_fd = 0;
            return;
        }
        if (self.read_fd >= 0) {
            std.posix.close(self.read_fd);
            self.read_fd = -1;
        }
        if (self.write_fd >= 0) {
            std.posix.close(self.write_fd);
            self.write_fd = -1;
        }
    }
};
