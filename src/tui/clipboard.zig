const std = @import("std");
const builtin = @import("builtin");
const posix = std.posix;
const platform = @import("../platform.zig");
const CliFd = if (builtin.os.tag == .windows) i32 else posix.fd_t;
const selection_mod = @import("selection.zig");
pub const SelectionError = selection_mod.SelectionError;
pub const ClipboardConfig = @import("../config/model.zig").ClipboardConfig;

pub const YankStatus = enum {
    immediate,
    queued,
};

pub const QueuedItem = struct {
    data: []u8,
    written: usize,
};

pub const OutputQueue = struct {
    items: [8]?QueuedItem = .{null} ** 8,
    head: usize = 0,
    count: usize = 0,
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator) OutputQueue {
        return .{
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *OutputQueue) void {
        var i: usize = 0;
        while (i < self.count) : (i += 1) {
            const idx = (self.head + i) % self.items.len;
            if (self.items[idx]) |item| {
                self.allocator.free(item.data);
                self.items[idx] = null;
            }
        }
        self.count = 0;
    }

    pub fn push(self: *OutputQueue, item: QueuedItem) SelectionError!void {
        if (self.count >= self.items.len) {
            return error.OutputWouldBlock;
        }
        const idx = (self.head + self.count) % self.items.len;
        self.items[idx] = item;
        self.count += 1;
    }

    fn clearDropped(self: *OutputQueue) void {
        while (self.count > 0) {
            const idx = self.head;
            if (self.items[idx]) |item| {
                self.allocator.free(item.data);
                self.items[idx] = null;
            }
            self.head = (self.head + 1) % self.items.len;
            self.count -= 1;
        }
    }

    /// Flushes queued items to fd/stdout nonblockingly.
    /// Returns true if all queued items were completely written, false if WouldBlock remains.
    pub fn flush(self: *OutputQueue, fd: CliFd) bool {
        if (comptime builtin.os.tag == .windows) {
            if (!platform.stdoutIsTty()) {
                self.clearDropped();
                return true;
            }
        } else {
            // Spec 502 (BUG-04): under `zig build test`, fd 1 is the build runner's
            // IPC pipe, not a terminal. Writing OSC-52/ANSI bytes there corrupts the
            // protocol and deadlocks the suite. Drop them when piped.
            if (fd == posix.STDOUT_FILENO and !platform.stdoutIsTty()) {
                self.clearDropped();
                return true;
            }
        }
        while (self.count > 0) {
            const idx = self.head;
            var item = self.items[idx] orelse {
                self.head = (self.head + 1) % self.items.len;
                self.count -= 1;
                continue;
            };

            while (item.written < item.data.len) {
                const write_res = if (comptime builtin.os.tag == .windows)
                    platform.writeStdout(item.data[item.written..])
                else
                    posix.write(fd, item.data[item.written..]);
                const n = write_res catch |err| switch (err) {
                    error.WouldBlock => {
                        self.items[idx] = item;
                        return false;
                    },
                    else => {
                        self.allocator.free(item.data);
                        self.items[idx] = null;
                        self.head = (self.head + 1) % self.items.len;
                        self.count -= 1;
                        return false;
                    },
                };
                if (n == 0) {
                    self.items[idx] = item;
                    return false;
                }
                item.written += n;
            }

            self.allocator.free(item.data);
            self.items[idx] = null;
            self.head = (self.head + 1) % self.items.len;
            self.count -= 1;
        }
        return true;
    }

    pub fn pendingBytes(self: *const OutputQueue) usize {
        var total: usize = 0;
        var i: usize = 0;
        while (i < self.count) : (i += 1) {
            const idx = (self.head + i) % self.items.len;
            if (self.items[idx]) |item| {
                total += item.data.len - item.written;
            }
        }
        return total;
    }
};

pub fn isTermSupported(term_opt: ?[]const u8) bool {
    const term = term_opt orelse "";
    if (term.len == 0 or std.mem.eql(u8, term, "dumb")) {
        return false;
    }
    return true;
}

pub fn encodeOsc52(allocator: std.mem.Allocator, bytes: []const u8) ![]u8 {
    const prefix = "\x1b]52;c;";
    const suffix = "\x07";
    const b64_len = std.base64.standard.Encoder.calcSize(bytes.len);
    const total_len = std.math.add(usize, prefix.len + suffix.len, b64_len) catch return error.SelectionTooLarge;

    const out = try allocator.alloc(u8, total_len);
    errdefer allocator.free(out);

    @memcpy(out[0..prefix.len], prefix);
    _ = std.base64.standard.Encoder.encode(out[prefix.len .. prefix.len + b64_len], bytes);
    out[total_len - 1] = 0x07;

    return out;
}

pub fn yank(
    allocator: std.mem.Allocator,
    bytes: []const u8,
    config: *const ClipboardConfig,
    term_override: ?[]const u8,
    queue: ?*OutputQueue,
    target_fd: ?CliFd,
) SelectionError!YankStatus {
    if (!config.enabled) {
        return error.ClipboardDisabled;
    }

    const term = term_override orelse (@import("../platform.zig").getenv("TERM") orelse "");
    if (!isTermSupported(term)) {
        return error.ClipboardUnsupported;
    }

    if (bytes.len > config.max_bytes) {
        return error.SelectionTooLarge;
    }

    const seq = try encodeOsc52(allocator, bytes);
    errdefer allocator.free(seq);

    const fd_opt = target_fd orelse {
        allocator.free(seq);
        return .immediate;
    };
    // Spec 502 (BUG-04): never write OSC-52 bytes into a non-terminal stdout.
    // Report success without writing; a piped Charon has no clipboard path.
    if (comptime builtin.os.tag == .windows) {
        if (!platform.stdoutIsTty()) {
            allocator.free(seq);
            return .immediate;
        }
    } else {
        if (fd_opt == posix.STDOUT_FILENO and !platform.stdoutIsTty()) {
            allocator.free(seq);
            return .immediate;
        }
    }

    var written: usize = 0;
    while (written < seq.len) {
        const n = (if (comptime builtin.os.tag == .windows)
            platform.writeStdout(seq[written..])
        else
            posix.write(fd_opt, seq[written..])) catch |err| switch (err) {
            error.WouldBlock => {
                if (queue) |q| {
                    try q.push(.{ .data = seq, .written = written });
                    return .queued;
                } else {
                    allocator.free(seq);
                    return error.OutputWouldBlock;
                }
            },
            else => {
                allocator.free(seq);
                return error.OutputWouldBlock;
            },
        };
        if (n == 0) {
            if (queue) |q| {
                try q.push(.{ .data = seq, .written = written });
                return .queued;
            } else {
                allocator.free(seq);
                return error.OutputWouldBlock;
            }
        }
        written += n;
    }

    allocator.free(seq);
    return .immediate;
}
