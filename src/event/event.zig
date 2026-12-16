const std = @import("std");

pub const Direction = enum(u8) {
    request,
    response,
};

pub const EventState = enum(u8) {
    passthrough,
    intercepted,
    dropped,
    modified,
    forwarded,
    timed_out,
    failed,
};

pub const Event = struct {
    pub const MAX_METHOD_LEN = 16;
    pub const MAX_HOST_LEN = 128;
    pub const MAX_PATH_LEN = 256;
    pub const MAX_CONTENT_TYPE_LEN = 64;

    id: u64,
    timestamp_ns: i128,
    duration_ns: u64,
    direction: Direction,
    state: EventState,

    // Inline summary strings
    method: [MAX_METHOD_LEN]u8,
    method_len: u8,

    host: [MAX_HOST_LEN]u8,
    host_len: u16,

    path: [MAX_PATH_LEN]u8,
    path_len: u16,

    status: ?u16, // null for standalone request events

    content_type: [MAX_CONTENT_TYPE_LEN]u8,
    content_type_len: u8,

    req_body_len: u64,
    res_body_len: u64,

    pub fn init() Event {
        return .{
            .id = 0,
            .timestamp_ns = 0,
            .duration_ns = 0,
            .direction = .request,
            .state = .passthrough,
            .method = undefined,
            .method_len = 0,
            .host = undefined,
            .host_len = 0,
            .path = undefined,
            .path_len = 0,
            .status = null,
            .content_type = undefined,
            .content_type_len = 0,
            .req_body_len = 0,
            .res_body_len = 0,
        };
    }

    pub fn setMethod(self: *Event, slice: []const u8) void {
        const copy_len = @min(slice.len, MAX_METHOD_LEN);
        @memcpy(self.method[0..copy_len], slice[0..copy_len]);
        self.method_len = @intCast(copy_len);
    }

    pub fn getMethod(self: *const Event) []const u8 {
        return self.method[0..self.method_len];
    }

    /// Spec 510 §5 (BUG-27): CONNECT tunnel rows and HTTP exchange rows draw
    /// their ids from different monotonic domains; the TUI keys rows by
    /// (id, kind) so the two can never overwrite each other.
    pub fn isConnectMethod(self: *const Event) bool {
        return self.method_len == 7 and std.mem.eql(u8, self.method[0..7], "CONNECT");
    }

    pub fn setHost(self: *Event, slice: []const u8) void {
        const copy_len = @min(slice.len, MAX_HOST_LEN);
        @memcpy(self.host[0..copy_len], slice[0..copy_len]);
        self.host_len = @intCast(copy_len);
    }

    pub fn getHost(self: *const Event) []const u8 {
        return self.host[0..self.host_len];
    }

    pub fn setPath(self: *Event, slice: []const u8) void {
        const copy_len = @min(slice.len, MAX_PATH_LEN);
        @memcpy(self.path[0..copy_len], slice[0..copy_len]);
        self.path_len = @intCast(copy_len);
    }

    pub fn getPath(self: *const Event) []const u8 {
        return self.path[0..self.path_len];
    }

    pub fn setContentType(self: *Event, slice: []const u8) void {
        const copy_len = @min(slice.len, MAX_CONTENT_TYPE_LEN);
        @memcpy(self.content_type[0..copy_len], slice[0..copy_len]);
        self.content_type_len = @intCast(copy_len);
    }

    pub fn getContentType(self: *const Event) []const u8 {
        return self.content_type[0..self.content_type_len];
    }
};

test "Event struct getter and setter methods" {
    var ev = Event.init();
    ev.setMethod("POST");
    ev.setHost("api.test.com");
    ev.setPath("/v1/items?id=99");
    ev.setContentType("application/json");
    ev.status = 201;

    try std.testing.expectEqualStrings("POST", ev.getMethod());
    try std.testing.expectEqualStrings("api.test.com", ev.getHost());
    try std.testing.expectEqualStrings("/v1/items?id=99", ev.getPath());
    try std.testing.expectEqualStrings("application/json", ev.getContentType());
    try std.testing.expectEqual(@as(?u16, 201), ev.status);
}
