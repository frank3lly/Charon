const std = @import("std");
pub const snapshot = @import("snapshot.zig");
pub const ExportFormat = snapshot.ExportFormat;
pub const ExportRequest = snapshot.ExportRequest;
pub const ExportSnapshot = snapshot.ExportSnapshot;
pub const SnapshotEntry = snapshot.SnapshotEntry;
pub const takeSnapshot = snapshot.takeSnapshot;

pub const atomic_file = @import("atomic_file.zig");
pub const AtomicFile = atomic_file.AtomicFile;
pub const PublishResult = atomic_file.PublishResult;
pub const PublishWarning = atomic_file.PublishWarning;

pub const har = @import("har.zig");
pub const writeHar = har.writeHar;

pub const jsonl = @import("jsonl.zig");
pub const writeJsonl = jsonl.writeJsonl;

pub const ExportOutcome = struct {
    success: bool,
    count: usize,
    final_path: []const u8,
    message: []const u8,

    pub fn deinit(self: ExportOutcome, allocator: std.mem.Allocator) void {
        allocator.free(self.final_path);
        allocator.free(self.message);
    }
};

pub const ExportManager = struct {
    allocator: std.mem.Allocator,
    worker_thread: ?std.Thread = null,
    is_busy: bool = false,
    exchange_count: usize = 0,
    outcome: ?ExportOutcome = null,
    mutex: std.Thread.Mutex = .{},
    last_successful_path: ?[]u8 = null,

    pub fn init(allocator: std.mem.Allocator) ExportManager {
        return .{
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *ExportManager) void {
        if (self.worker_thread) |th| {
            th.join();
            self.worker_thread = null;
        }
        if (self.outcome) |*oc| {
            oc.deinit(self.allocator);
        }
        if (self.last_successful_path) |p| {
            self.allocator.free(p);
        }
    }

    const WorkerArgs = struct {
        allocator: std.mem.Allocator,
        mgr: *ExportManager,
        request: ExportRequest,
        snap: ExportSnapshot,
    };

    pub fn startExport(
        self: *ExportManager,
        request: ExportRequest,
        snap: ExportSnapshot,
    ) !void {
        self.mutex.lock();
        defer self.mutex.unlock();

        if (self.is_busy) {
            return error.ExportAlreadyInProgress;
        }

        // Clean up previous thread if finished
        if (self.worker_thread) |th| {
            th.join();
            self.worker_thread = null;
        }

        // Path validation upfront
        try AtomicFile.validatePath(request.path);

        const path_copy = try self.allocator.dupe(u8, request.path);
        errdefer self.allocator.free(path_copy);

        self.is_busy = true;
        self.exchange_count = snap.entries.len;

        const args = WorkerArgs{
            .allocator = self.allocator,
            .mgr = self,
            .request = .{ .format = request.format, .path = path_copy },
            .snap = snap,
        };

        const th = std.Thread.spawn(.{}, workerRun, .{args}) catch |err| {
            self.is_busy = false;
            self.allocator.free(path_copy);
            return err;
        };
        self.worker_thread = th;
    }

    fn workerRun(args: WorkerArgs) void {
        var snap = args.snap;
        defer snap.deinit();
        defer args.allocator.free(args.request.path);

        var out_success = false;
        var out_msg: []const u8 = "";
        var out_final_path: []const u8 = "";

        var atomic = AtomicFile.create(args.allocator, args.request.path) catch |err| {
            const err_name = @errorName(err);
            const msg = std.fmt.allocPrint(args.allocator, "Export failed: {s}", .{err_name}) catch "";
            const final_p = args.allocator.dupe(u8, args.request.path) catch "";

            args.mgr.mutex.lock();
            args.mgr.outcome = .{
                .success = false,
                .count = snap.entries.len,
                .final_path = final_p,
                .message = msg,
            };
            args.mgr.is_busy = false;
            args.mgr.mutex.unlock();
            return;
        };
        defer atomic.deinit();

        const write_res = blk: {
            switch (args.request.format) {
                .har => writeHar(&snap, atomic.writer()) catch |err| break :blk err,
                .jsonl => writeJsonl(&snap, atomic.writer()) catch |err| break :blk err,
            }
            break :blk {};
        };

        if (write_res) |_| {
            const pub_res = atomic.finishAndPublish() catch |err| {
                const err_name = @errorName(err);
                const msg = std.fmt.allocPrint(args.allocator, "Export failed during publish: {s}", .{err_name}) catch "";
                const final_p = args.allocator.dupe(u8, args.request.path) catch "";

                args.mgr.mutex.lock();
                args.mgr.outcome = .{
                    .success = false,
                    .count = snap.entries.len,
                    .final_path = final_p,
                    .message = msg,
                };
                args.mgr.is_busy = false;
                args.mgr.mutex.unlock();
                return;
            };

            out_success = true;
            out_final_path = args.allocator.dupe(u8, pub_res.final_path) catch "";
            out_msg = switch (pub_res.warning) {
                .temp_unlink_failed => std.fmt.allocPrint(
                    args.allocator,
                    "Export created; temporary link cleanup failed: {d} exchanges to {s}. Export may contain credentials and private data.",
                    .{ snap.entries.len, pub_res.final_path },
                ) catch "",
                .parent_sync_failed => std.fmt.allocPrint(
                    args.allocator,
                    "Export created but directory sync failed: {d} exchanges to {s}. Export may contain credentials and private data.",
                    .{ snap.entries.len, pub_res.final_path },
                ) catch "",
                .none => std.fmt.allocPrint(
                    args.allocator,
                    "Exported {d} exchanges to {s}. Export may contain credentials and private data.",
                    .{ snap.entries.len, pub_res.final_path },
                ) catch "",
            };
        } else |write_err| {
            out_success = false;
            out_final_path = args.allocator.dupe(u8, args.request.path) catch "";
            out_msg = std.fmt.allocPrint(
                args.allocator,
                "Export encoding failed: {s}",
                .{@errorName(write_err)},
            ) catch "";
        }

        args.mgr.mutex.lock();
        if (out_success) {
            if (args.mgr.last_successful_path) |old| {
                args.allocator.free(old);
            }
            args.mgr.last_successful_path = args.allocator.dupe(u8, out_final_path) catch null;
        }
        args.mgr.outcome = .{
            .success = out_success,
            .count = snap.entries.len,
            .final_path = out_final_path,
            .message = out_msg,
        };
        args.mgr.is_busy = false;
        args.mgr.mutex.unlock();
    }

    pub fn pollOutcome(self: *ExportManager) ?ExportOutcome {
        self.mutex.lock();
        defer self.mutex.unlock();

        if (self.outcome) |oc| {
            self.outcome = null;
            if (self.worker_thread) |th| {
                th.join();
                self.worker_thread = null;
            }
            return oc;
        }
        return null;
    }
};
