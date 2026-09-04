const std = @import("std");

pub const max_payload_bytes: usize = 64 * 1024;
pub const max_payload_count: u64 = 10_000_000;
pub const max_wordlist_file_bytes: u64 = 16 * 1024 * 1024 * 1024;
pub const wordlist_scan_buffer_bytes: usize = 64 * 1024;

pub const PayloadError = error{
    EmptySource,
    InvalidUtf8,
    ContainsNul,
    PayloadTooLong,
    TooManyPayloads,
    FileTooLarge,
    FileChanged,
    InvalidRange,
    RangeOverflow,
    EmptyCharset,
    DuplicateCharacter,
    InvalidLength,
    UnsupportedFileType,
    IndexCorrupt,
    FileOpenError,
    Cancelled,
} || std.fs.File.OpenError || std.fs.File.ReadError || std.mem.Allocator.Error;

pub const PayloadScratch = struct {
    buffer: [max_payload_bytes]u8 = undefined,
};

pub const PayloadLease = struct {
    bytes: []const u8,
};

pub const numeric = @import("numeric.zig");
pub const charset = @import("charset.zig");
pub const wordlist = @import("wordlist.zig");

pub const NumericSource = numeric.NumericSource;
pub const CharsetSource = charset.CharsetSource;
pub const WordlistSource = wordlist.WordlistSource;
pub const IndexProgress = wordlist.IndexProgress;
pub const FileIdentity = wordlist.FileIdentity;
pub const WordlistIndexEntry = wordlist.WordlistIndexEntry;
pub const WordlistIndexHeader = wordlist.WordlistIndexHeader;
pub const SharedIndex = wordlist.SharedIndex;

pub const MemorySource = struct {
    allocator: std.mem.Allocator,
    items: [][]const u8,

    pub fn init(allocator: std.mem.Allocator, items: []const []const u8) !MemorySource {
        if (items.len == 0) return error.EmptySource;
        if (items.len > max_payload_count) return error.TooManyPayloads;

        const duped = try allocator.alloc([]const u8, items.len);
        errdefer allocator.free(duped);

        for (items, 0..) |item, idx| {
            if (item.len > max_payload_bytes) return error.PayloadTooLong;
            if (std.mem.indexOfScalar(u8, item, 0) != null) return error.ContainsNul;
            duped[idx] = try allocator.dupe(u8, item);
        }

        return .{
            .allocator = allocator,
            .items = duped,
        };
    }

    pub fn count(self: *const MemorySource) u64 {
        return self.items.len;
    }

    pub fn readAt(self: *const MemorySource, index: u64, scratch: *PayloadScratch) PayloadError!PayloadLease {
        if (index >= self.items.len) return error.IndexCorrupt;
        const src = self.items[@intCast(index)];
        @memcpy(scratch.buffer[0..src.len], src);
        return .{ .bytes = scratch.buffer[0..src.len] };
    }

    pub fn cloneFrozen(self: *const MemorySource, allocator: std.mem.Allocator) PayloadError!MemorySource {
        return MemorySource.init(allocator, self.items);
    }

    pub fn deinit(self: *MemorySource, allocator: std.mem.Allocator) void {
        for (self.items) |item| {
            allocator.free(item);
        }
        allocator.free(self.items);
        self.items = &.{};
    }
};

pub const PayloadKind = enum {
    wordlist,
    numeric_range,
    charset,

    pub fn label(self: PayloadKind) []const u8 {
        return switch (self) {
            .wordlist => "Wordlist",
            .numeric_range => "Numeric Range",
            .charset => "Character Set",
        };
    }
};

pub const WordlistConfig = struct {
    path: ?[]u8 = null,
    indexed: ?WordlistSource = null,

    pub fn deinit(self: *WordlistConfig, allocator: std.mem.Allocator) void {
        if (self.path) |p| {
            allocator.free(p);
            self.path = null;
        }
        if (self.indexed) |*idx| {
            idx.deinit(allocator);
            self.indexed = null;
        }
    }
};

pub const PayloadConfig = union(PayloadKind) {
    wordlist: WordlistConfig,
    numeric_range: NumericSource,
    charset: CharsetSource,

    pub fn deinit(self: *PayloadConfig, allocator: std.mem.Allocator) void {
        switch (self.*) {
            .wordlist => |*wl| wl.deinit(allocator),
            .numeric_range => |*n| n.deinit(allocator),
            .charset => |*c| c.deinit(allocator),
        }
    }
};

pub const PayloadSource = union(enum) {
    wordlist: WordlistSource,
    numeric: NumericSource,
    charset: CharsetSource,
    memory: MemorySource,

    pub fn count(self: *const PayloadSource) u64 {
        return switch (self.*) {
            .wordlist => |*w| w.count(),
            .numeric => |*n| n.count(),
            .charset => |*c| c.count(),
            .memory => |*m| m.count(),
        };
    }

    pub fn readAt(self: *const PayloadSource, index: u64, scratch: *PayloadScratch) PayloadError!PayloadLease {
        return switch (self.*) {
            .wordlist => |*w| w.readAt(index, scratch),
            .numeric => |*n| n.readAt(index, scratch),
            .charset => |*c| c.readAt(index, scratch),
            .memory => |*m| m.readAt(index, scratch),
        };
    }

    pub fn cloneFrozen(self: *const PayloadSource, allocator: std.mem.Allocator) PayloadError!PayloadSource {
        return switch (self.*) {
            .wordlist => |*w| .{ .wordlist = try w.cloneFrozen(allocator) },
            .numeric => |*n| .{ .numeric = try n.cloneFrozen(allocator) },
            .charset => |*c| .{ .charset = try c.cloneFrozen(allocator) },
            .memory => |*m| .{ .memory = try m.cloneFrozen(allocator) },
        };
    }

    pub fn deinit(self: *PayloadSource, allocator: std.mem.Allocator) void {
        switch (self.*) {
            .wordlist => |*w| w.deinit(allocator),
            .numeric => |*n| n.deinit(allocator),
            .charset => |*c| c.deinit(allocator),
            .memory => |*m| m.deinit(allocator),
        }
    }
};
