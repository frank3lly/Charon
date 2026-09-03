const std = @import("std");

pub const PublishWarning = enum {
    none,
    temp_unlink_failed,
    parent_sync_failed,
};

pub const PublishResult = struct {
    final_path: []const u8,
    warning: PublishWarning = .none,
};

pub const AtomicFile = struct {
    allocator: std.mem.Allocator,
    final_path: []u8,
    temp_path: []u8,
    temp_fd: std.posix.fd_t,
    published: bool = false,

    pub const Writer = std.io.Writer(*AtomicFile, error{ DiskFull, WriteError, SystemResources }, writeFn);

    pub fn validatePath(path: []const u8) !void {
        if (path.len == 0) return error.EmptyPath;
        if (path[path.len - 1] == '/' or path[path.len - 1] == '\\') return error.PathIsDirectory;
        for (path) |b| {
            if (b == 0) return error.EmbeddedNul;
        }

        // Parent directory must exist
        const parent = std.fs.path.dirname(path) orelse ".";
        var parent_dir = std.fs.cwd().openDir(parent, .{}) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => return error.ParentDirectoryDoesNotExist,
            else => return err,
        };
        parent_dir.close();

        // Check if final path exists or is a symlink
        const stat = std.posix.fstatat(std.posix.AT.FDCWD, path, std.posix.AT.SYMLINK_NOFOLLOW) catch |err| switch (err) {
            error.FileNotFound => null,
            error.AccessDenied => return error.AccessDenied,
            else => return err,
        };
        if (stat) |s| {
            if (std.posix.S.ISLNK(s.mode)) {
                return error.SymlinkNotAllowed;
            }
            return error.PathAlreadyExists;
        }
    }

    pub fn create(allocator: std.mem.Allocator, target_path: []const u8) !AtomicFile {
        try validatePath(target_path);

        const basename = std.fs.path.basename(target_path);
        const parent = std.fs.path.dirname(target_path) orelse ".";
        const pid = std.posix.system.getpid();

        var counter: usize = 1;
        var opened_fd: ?std.posix.fd_t = null;
        var chosen_temp_path: ?[]u8 = null;
        errdefer {
            if (opened_fd) |fd| std.posix.close(fd);
            if (chosen_temp_path) |tp| allocator.free(tp);
        }

        while (counter <= 100) : (counter += 1) {
            var temp_buf: [std.fs.max_path_bytes]u8 = undefined;
            const temp_name = std.fmt.bufPrint(
                &temp_buf,
                "{s}/.{s}.charon-tmp-{d}-{d}",
                .{ parent, basename, pid, counter },
            ) catch return error.NameTooLong;

            const flags: std.posix.O = .{
                .ACCMODE = .WRONLY,
                .CREAT = true,
                .EXCL = true,
                .CLOEXEC = true,
            };

            const fd = std.posix.open(temp_name, flags, 0o600) catch |err| switch (err) {
                error.PathAlreadyExists => continue,
                error.AccessDenied => return error.AccessDenied,
                error.NoSpaceLeft => return error.DiskFull,
                else => return error.FileSystem,
            };
            opened_fd = fd;
            chosen_temp_path = try allocator.dupe(u8, temp_name);
            break;
        }

        if (opened_fd == null) {
            return error.TempNameExhausted;
        }

        const final_copy = try allocator.dupe(u8, target_path);
        errdefer allocator.free(final_copy);

        return AtomicFile{
            .allocator = allocator,
            .final_path = final_copy,
            .temp_path = chosen_temp_path.?,
            .temp_fd = opened_fd.?,
            .published = false,
        };
    }

    pub fn deinit(self: *AtomicFile) void {
        if (self.temp_fd >= 0) {
            std.posix.close(self.temp_fd);
            self.temp_fd = -1;
        }
        if (!self.published and self.temp_path.len > 0) {
            std.posix.unlink(self.temp_path) catch {};
        }
        self.allocator.free(self.final_path);
        self.allocator.free(self.temp_path);
    }

    pub fn writer(self: *AtomicFile) Writer {
        return .{ .context = self };
    }

    fn writeFn(self: *AtomicFile, bytes: []const u8) error{ DiskFull, WriteError, SystemResources }!usize {
        var written: usize = 0;
        while (written < bytes.len) {
            const n = std.posix.write(self.temp_fd, bytes[written..]) catch |err| switch (err) {
                error.NoSpaceLeft => return error.DiskFull,
                else => return error.WriteError,
            };
            if (n == 0) return error.WriteError;
            written += n;
        }
        return written;
    }

    pub fn finishAndPublish(self: *AtomicFile) !PublishResult {
        if (self.published) return PublishResult{ .final_path = self.final_path };

        // 1. Sync temporary file
        try std.posix.fsync(self.temp_fd);

        // 2. Close temporary file
        std.posix.close(self.temp_fd);
        self.temp_fd = -1;

        // 3. Publish without replacement via hard link
        std.posix.link(self.temp_path, self.final_path) catch |err| switch (err) {
            error.PathAlreadyExists => return error.PathAlreadyExists,
            error.AccessDenied, error.NotSameFileSystem => return error.AtomicPublishUnsupported,
            else => return err,
        };
        self.published = true;

        var warning: PublishWarning = .none;

        // 4. Unlink temporary sibling
        std.posix.unlink(self.temp_path) catch {
            warning = .temp_unlink_failed;
        };

        // 5. Sync parent directory
        const parent_path = std.fs.path.dirname(self.final_path) orelse ".";
        const dir_flags: std.posix.O = .{
            .ACCMODE = .RDONLY,
            .DIRECTORY = true,
            .CLOEXEC = true,
        };
        const parent_fd = std.posix.open(parent_path, dir_flags, 0) catch {
            if (warning == .none) warning = .parent_sync_failed;
            return PublishResult{ .final_path = self.final_path, .warning = warning };
        };
        defer std.posix.close(parent_fd);
        std.posix.fsync(parent_fd) catch {
            if (warning == .none) warning = .parent_sync_failed;
        };

        return PublishResult{
            .final_path = self.final_path,
            .warning = warning,
        };
    }
};
