const std = @import("std");
const source = @import("source.zig");
pub const PayloadError = source.PayloadError;
pub const PayloadScratch = source.PayloadScratch;
pub const PayloadLease = source.PayloadLease;
pub const max_payload_bytes = source.max_payload_bytes;
pub const max_payload_count = source.max_payload_count;
pub const max_wordlist_file_bytes = source.max_wordlist_file_bytes;
pub const wordlist_scan_buffer_bytes = source.wordlist_scan_buffer_bytes;

pub const FileIdentity = struct {
    device: u64,
    inode: u64,
    size: u64,
    mtime_ns: i128,
};

pub const WordlistIndexEntry = extern struct {
    start: u64,
    length: u32,
    flags: u32,
};

pub const WordlistIndexHeader = extern struct {
    magic: [8]u8 = "CHARONWI".*,
    version: u32 = 1,
    reserved: u32 = 0,
    device: u64,
    inode: u64,
    size: u64,
    mtime_ns: i128,
    count: u64,
    content_digest: [32]u8,
};

pub const SharedIndex = struct {
    rc: std.atomic.Value(usize),
    index_path: []u8,
    allocator: std.mem.Allocator,

    read_counter: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),

    pub fn acquire(self: *SharedIndex) void {
        _ = self.rc.fetchAdd(1, .monotonic);
    }

    pub fn release(self: *SharedIndex) void {
        if (self.rc.fetchSub(1, .release) == 1) {
            _ = self.rc.load(.acquire);
            std.fs.deleteFileAbsolute(self.index_path) catch {};
            self.allocator.free(self.index_path);
            self.allocator.destroy(self);
        }
    }
};

pub const IndexProgress = struct {
    scanned_bytes: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    line_count: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
};

pub const WordlistSource = struct {
    file_fd: std.posix.fd_t,
    index_fd: std.posix.fd_t,
    identity: FileIdentity,
    count_value: u64,
    shared_index: *SharedIndex,

    pub fn init(
        allocator: std.mem.Allocator,
        wordlist_path: []const u8,
        temp_dir: ?[]const u8,
        cancel: ?*const std.atomic.Value(bool),
        progress: ?*IndexProgress,
    ) PayloadError!WordlistSource {
        // Open wordlist file with O.NOFOLLOW to reject symlinks
        const file_fd = std.posix.open(
            wordlist_path,
            .{ .ACCMODE = .RDONLY, .CLOEXEC = true, .NOFOLLOW = true },
            0,
        ) catch |err| switch (err) {
            error.SymLinkLoop => return error.UnsupportedFileType,
            error.FileNotFound => return error.FileNotFound,
            else => return error.UnsupportedFileType,
        };
        errdefer std.posix.close(file_fd);

        const stat = std.posix.fstat(file_fd) catch return error.UnsupportedFileType;
        if (!std.posix.S.ISREG(stat.mode)) return error.UnsupportedFileType;
        if (stat.size < 0) return error.FileTooLarge;

        const size_u64: u64 = @intCast(stat.size);
        if (size_u64 > max_wordlist_file_bytes) return error.FileTooLarge;
        if (size_u64 == 0) return error.EmptySource;

        const identity = FileIdentity{
            .device = @intCast(stat.dev),
            .inode = @intCast(stat.ino),
            .size = size_u64,
            .mtime_ns = timespecToNs(stat.mtime()),
        };

        // Create temporary index file
        var rand_val: u64 = 0;
        std.posix.getrandom(std.mem.asBytes(&rand_val)) catch {
            rand_val = @intCast(std.time.nanoTimestamp());
        };

        const pid = std.posix.system.getpid();
        const base_dir = temp_dir orelse "/tmp";
        const index_path = std.fmt.allocPrint(
            allocator,
            "{s}/charon-wordlist-{d}-{x}.idx",
            .{ base_dir, pid, rand_val },
        ) catch return error.OutOfMemory;
        errdefer allocator.free(index_path);

        const index_fd = std.posix.open(
            index_path,
            .{ .ACCMODE = .RDWR, .CREAT = true, .EXCL = true, .CLOEXEC = true },
            0o600,
        ) catch return error.FileOpenError;
        errdefer {
            std.posix.close(index_fd);
            std.fs.deleteFileAbsolute(index_path) catch {};
        }

        // Build index streaming
        const total_count = try buildIndex(file_fd, index_fd, identity, cancel, progress);

        const shared_index = allocator.create(SharedIndex) catch return error.OutOfMemory;
        shared_index.* = .{
            .rc = std.atomic.Value(usize).init(1),
            .index_path = index_path,
            .allocator = allocator,
            .read_counter = std.atomic.Value(u64).init(0),
        };

        return WordlistSource{
            .file_fd = file_fd,
            .index_fd = index_fd,
            .identity = identity,
            .count_value = total_count,
            .shared_index = shared_index,
        };
    }

    pub fn count(self: *const WordlistSource) u64 {
        return self.count_value;
    }

    pub fn readAt(self: *const WordlistSource, index: u64, scratch: *PayloadScratch) PayloadError!PayloadLease {
        if (index >= self.count_value) return error.IndexCorrupt;

        // Periodic fstat identity verification
        const r = self.shared_index.read_counter.fetchAdd(1, .monotonic);
        if (r % 4096 == 0) {
            const stat = std.posix.fstat(self.file_fd) catch return error.FileChanged;
            if (@as(u64, @intCast(stat.dev)) != self.identity.device or
                @as(u64, @intCast(stat.ino)) != self.identity.inode or
                @as(u64, @intCast(stat.size)) != self.identity.size or
                timespecToNs(stat.mtime()) != self.identity.mtime_ns)
            {
                return error.FileChanged;
            }
        }

        const entry_offset = @sizeOf(WordlistIndexHeader) + index * @sizeOf(WordlistIndexEntry);
        var entry: WordlistIndexEntry = undefined;
        const n_entry = std.posix.pread(self.index_fd, std.mem.asBytes(&entry), entry_offset) catch return error.FileChanged;
        if (n_entry < @sizeOf(WordlistIndexEntry)) return error.IndexCorrupt;

        if (entry.length > max_payload_bytes) return error.PayloadTooLong;
        if (entry.start + entry.length > self.identity.size) return error.FileChanged;

        if (entry.length == 0) {
            return PayloadLease{ .bytes = "" };
        }

        const n_bytes = std.posix.pread(self.file_fd, scratch.buffer[0..entry.length], entry.start) catch return error.FileChanged;
        if (n_bytes < entry.length) return error.FileChanged;

        return PayloadLease{ .bytes = scratch.buffer[0..entry.length] };
    }

    pub fn cloneFrozen(self: *const WordlistSource, allocator: std.mem.Allocator) PayloadError!WordlistSource {
        _ = allocator;
        const new_file_fd = std.posix.dup(self.file_fd) catch return error.FileChanged;
        errdefer std.posix.close(new_file_fd);

        const new_index_fd = std.posix.dup(self.index_fd) catch return error.FileChanged;

        self.shared_index.acquire();

        return WordlistSource{
            .file_fd = new_file_fd,
            .index_fd = new_index_fd,
            .identity = self.identity,
            .count_value = self.count_value,
            .shared_index = self.shared_index,
        };
    }

    pub fn deinit(self: *WordlistSource, allocator: std.mem.Allocator) void {
        _ = allocator;
        if (self.file_fd >= 0) {
            std.posix.close(self.file_fd);
            self.file_fd = -1;
        }
        if (self.index_fd >= 0) {
            std.posix.close(self.index_fd);
            self.index_fd = -1;
        }
        self.shared_index.release();
    }
};

fn buildIndex(
    file_fd: std.posix.fd_t,
    index_fd: std.posix.fd_t,
    identity: FileIdentity,
    cancel: ?*const std.atomic.Value(bool),
    progress: ?*IndexProgress,
) PayloadError!u64 {
    var scan_buf: [wordlist_scan_buffer_bytes]u8 = undefined;
    var hasher = std.crypto.hash.Blake3.init(.{});

    var entry_batch: [256]WordlistIndexEntry = undefined;
    var batch_len: usize = 0;
    var index_file_pos: u64 = @sizeOf(WordlistIndexHeader);

    var line_start: u64 = 0;
    var has_prev_cr: bool = false;
    var line_data_len: usize = 0;
    var total_entries: u64 = 0;
    var file_offset: u64 = 0;

    while (file_offset < identity.size) {
        if (cancel) |c| {
            if (c.load(.acquire)) return error.Cancelled;
        }

        const to_read = @min(scan_buf.len, identity.size - file_offset);
        const bytes_read = std.posix.pread(file_fd, scan_buf[0..to_read], file_offset) catch return error.FileChanged;
        if (bytes_read == 0) break;

        const chunk = scan_buf[0..bytes_read];
        hasher.update(chunk);

        for (chunk, 0..) |b, i| {
            const abs_off = file_offset + i;

            if (b == 0) return error.ContainsNul;

            if (b == '\n') {
                var len = line_data_len;
                var flags: u32 = 0;
                if (has_prev_cr) {
                    flags |= 1;
                    len -= 1;
                }

                if (len > max_payload_bytes) return error.PayloadTooLong;
                total_entries += 1;
                if (total_entries > max_payload_count) return error.TooManyPayloads;

                entry_batch[batch_len] = WordlistIndexEntry{
                    .start = line_start,
                    .length = @intCast(len),
                    .flags = flags,
                };
                batch_len += 1;

                if (batch_len == entry_batch.len) {
                    const write_bytes = std.mem.sliceAsBytes(entry_batch[0..batch_len]);
                    _ = std.posix.pwrite(index_fd, write_bytes, index_file_pos) catch return error.FileChanged;
                    index_file_pos += write_bytes.len;
                    batch_len = 0;
                }

                line_start = abs_off + 1;
                line_data_len = 0;
                has_prev_cr = false;
            } else {
                if (b == '\r') {
                    has_prev_cr = true;
                } else {
                    has_prev_cr = false;
                }
                line_data_len += 1;
                if (line_data_len > max_payload_bytes + 1) return error.PayloadTooLong;
            }
        }

        file_offset += bytes_read;
        if (progress) |p| {
            p.scanned_bytes.store(file_offset, .release);
            p.line_count.store(total_entries, .release);
        }
    }

    // Handle unterminated final line if present
    if (line_start < identity.size) {
        var len = line_data_len;
        var flags: u32 = 0;
        if (has_prev_cr) {
            flags |= 1;
            len -= 1;
        }

        if (len > max_payload_bytes) return error.PayloadTooLong;
        total_entries += 1;
        if (total_entries > max_payload_count) return error.TooManyPayloads;

        entry_batch[batch_len] = WordlistIndexEntry{
            .start = line_start,
            .length = @intCast(len),
            .flags = flags,
        };
        batch_len += 1;

        if (progress) |p| {
            p.scanned_bytes.store(identity.size, .release);
            p.line_count.store(total_entries, .release);
        }
    }

    if (total_entries == 0) return error.EmptySource;

    // Flush any remaining entries
    if (batch_len > 0) {
        const write_bytes = std.mem.sliceAsBytes(entry_batch[0..batch_len]);
        _ = std.posix.pwrite(index_fd, write_bytes, index_file_pos) catch return error.FileChanged;
        index_file_pos += write_bytes.len;
        batch_len = 0;
    }

    // Write index header
    var digest: [32]u8 = undefined;
    hasher.final(&digest);

    const header = WordlistIndexHeader{
        .magic = "CHARONWI".*,
        .version = 1,
        .reserved = 0,
        .device = identity.device,
        .inode = identity.inode,
        .size = identity.size,
        .mtime_ns = identity.mtime_ns,
        .count = total_entries,
        .content_digest = digest,
    };

    _ = std.posix.pwrite(index_fd, std.mem.asBytes(&header), 0) catch return error.FileChanged;
    std.posix.fsync(index_fd) catch return error.FileChanged;

    return total_entries;
}

fn timespecToNs(ts: std.posix.timespec) i128 {
    return @as(i128, ts.sec) * std.time.ns_per_s + ts.nsec;
}
