const std = @import("std");
const url_mod = @import("url.zig");
const Scheme = @import("../http/owned_request.zig").Scheme;
const request_serializer = @import("../http/request_serializer.zig");
const SessionStore = @import("../session/store.zig").SessionStore;
const exchange_mod = @import("../session/exchange.zig");

pub const HarLimits = struct {
    max_request_bytes: usize,
    max_response_bytes: usize,
};

pub const HarError = error{
    InvalidJson,
    InvalidHar,
    UnsupportedHarVersion,
    OutOfMemory,
} || std.fs.File.OpenError;

pub fn describeError(err: anyerror) []const u8 {
    return switch (err) {
        error.InvalidJson => "Malformed HAR JSON",
        error.InvalidHar => "Invalid HAR document",
        error.UnsupportedHarVersion => "Unsupported HAR version (expected 1.2 or 1.1)",
        error.FileNotFound => "HAR file not found",
        error.AccessDenied => "Cannot read HAR file",
        error.OutOfMemory => "Out of memory",
        else => "Failed to import HAR",
    };
}

pub const ParsedEntry = struct {
    allocator: std.mem.Allocator,
    started_ns: i128,
    completed_ns: i128,
    scheme: Scheme,
    host: []u8,
    port: u16,
    request_raw: []u8,
    request_truncated: bool,
    response_raw: ?[]u8,
    response_truncated: bool,
    status: ?u16,
    response_body_size: u64,
    order: usize,

    pub fn deinit(self: *ParsedEntry) void {
        self.allocator.free(self.host);
        self.allocator.free(self.request_raw);
        if (self.response_raw) |r| self.allocator.free(r);
        self.host = &.{};
        self.request_raw = &.{};
        self.response_raw = null;
    }
};

pub const ParsedHar = struct {
    allocator: std.mem.Allocator,
    entries: []ParsedEntry,
    skipped: usize,
    version_warning: bool,
    diagnostics: [][]u8,

    pub fn deinit(self: *ParsedHar) void {
        for (self.entries) |*e| e.deinit();
        self.allocator.free(self.entries);
        for (self.diagnostics) |d| self.allocator.free(d);
        self.allocator.free(self.diagnostics);
        self.entries = &.{};
        self.diagnostics = &.{};
    }
};

pub const ImportSummary = struct {
    allocator: std.mem.Allocator,
    ids: []u64,
    imported: usize,
    skipped: usize,
    truncated: usize,
    version_warning: bool,

    pub fn deinit(self: *ImportSummary) void {
        self.allocator.free(self.ids);
        self.ids = &.{};
    }
};

const ReaderType = std.json.Reader(8192, std.fs.File.Reader);
const Token = std.json.Token;

const OwnedString = struct {
    bytes: []u8,
    truncated: bool,
};

const Header = struct {
    name: []u8,
    value: []u8,
};

const RequestData = struct {
    allocator: std.mem.Allocator,
    method: ?[]u8 = null,
    url: ?[]u8 = null,
    headers: std.ArrayList(Header),
    body: ?[]u8 = null,
    body_truncated: bool = false,

    fn init(allocator: std.mem.Allocator) RequestData {
        return .{ .allocator = allocator, .headers = std.ArrayList(Header).init(allocator) };
    }

    fn deinit(self: *RequestData) void {
        if (self.method) |m| self.allocator.free(m);
        if (self.url) |u| self.allocator.free(u);
        for (self.headers.items) |h| {
            self.allocator.free(h.name);
            self.allocator.free(h.value);
        }
        self.headers.deinit();
        if (self.body) |b| self.allocator.free(b);
    }
};

const ResponseData = struct {
    allocator: std.mem.Allocator,
    status: ?u16 = null,
    status_text: ?[]u8 = null,
    headers: std.ArrayList(Header),
    body: ?[]u8 = null,
    body_truncated: bool = false,
    mime_type: ?[]u8 = null,

    fn init(allocator: std.mem.Allocator) ResponseData {
        return .{ .allocator = allocator, .headers = std.ArrayList(Header).init(allocator) };
    }

    fn deinit(self: *ResponseData) void {
        if (self.status_text) |s| self.allocator.free(s);
        for (self.headers.items) |h| {
            self.allocator.free(h.name);
            self.allocator.free(h.value);
        }
        self.headers.deinit();
        if (self.body) |b| self.allocator.free(b);
        if (self.mime_type) |m| self.allocator.free(m);
    }
};

const Parser = struct {
    allocator: std.mem.Allocator,
    reader: ReaderType,
    limits: HarLimits,
    entries: std.ArrayList(ParsedEntry),
    diagnostics: std.ArrayList([]u8),
    version_buf: [32]u8 = undefined,
    version_len: usize = 0,
    version_seen: bool = false,
    version_warning: bool = false,
    entry_error: ?[]const u8 = null,
    entry_has_error: bool = false,
    entry_index: usize = 0,

    fn init(allocator: std.mem.Allocator, file: *std.fs.File, limits: HarLimits) Parser {
        return .{
            .allocator = allocator,
            .reader = ReaderType.init(allocator, file.reader()),
            .limits = limits,
            .entries = std.ArrayList(ParsedEntry).init(allocator),
            .diagnostics = std.ArrayList([]u8).init(allocator),
        };
    }

    fn deinit(self: *Parser) void {
        self.reader.deinit();
    }

    fn nextTok(self: *Parser) HarError!Token {
        return self.reader.next() catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidJson,
        };
    }

    fn skipValue(self: *Parser) HarError!void {
        self.reader.skipValue() catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidJson,
        };
    }

    fn appendChunk(list: *std.ArrayList(u8), chunk: []const u8, max: usize, truncated: *bool) !void {
        if (chunk.len == 0) return;
        if (list.items.len < max) {
            const room = max - list.items.len;
            const n = @min(room, chunk.len);
            try list.appendSlice(chunk[0..n]);
            if (n < chunk.len) truncated.* = true;
        } else {
            truncated.* = true;
        }
    }

    fn readStringTok(self: *Parser, first: Token, max: usize) HarError!OwnedString {
        var list = std.ArrayList(u8).init(self.allocator);
        errdefer list.deinit();
        var truncated = false;
        var current: ?Token = first;
        while (true) {
            const tok = if (current) |t| blk: {
                current = null;
                break :blk t;
            } else try self.nextTok();
            switch (tok) {
                .string => |s| {
                    try appendChunk(&list, s, max, &truncated);
                    break;
                },
                .allocated_string => |s| {
                    defer self.allocator.free(s);
                    try appendChunk(&list, s, max, &truncated);
                    break;
                },
                .partial_string => |s| try appendChunk(&list, s, max, &truncated),
                .partial_string_escaped_1 => |a| try appendChunk(&list, a[0..], max, &truncated),
                .partial_string_escaped_2 => |a| try appendChunk(&list, a[0..], max, &truncated),
                .partial_string_escaped_3 => |a| try appendChunk(&list, a[0..], max, &truncated),
                .partial_string_escaped_4 => |a| try appendChunk(&list, a[0..], max, &truncated),
                else => return error.InvalidJson,
            }
        }
        return .{ .bytes = try list.toOwnedSlice(), .truncated = truncated };
    }

    fn nextString(self: *Parser, max: usize) HarError!OwnedString {
        const tok = try self.nextTok();
        return self.readStringTok(tok, max);
    }

    fn readNumberTok(self: *Parser, tok: Token) HarError!?i64 {
        var buf: [64]u8 = undefined;
        var len: usize = 0;
        var current: ?Token = tok;
        while (true) {
            const t = if (current) |t| blk: {
                current = null;
                break :blk t;
            } else try self.nextTok();
            const chunk: []const u8 = switch (t) {
                .number => |s| s,
                .partial_number => |s| s,
                .allocated_number => |s| blk: {
                    defer self.allocator.free(s);
                    break :blk s;
                },
                else => return error.InvalidJson,
            };
            const n = @min(buf.len - len, chunk.len);
            @memcpy(buf[len .. len + n], chunk[0..n]);
            len += n;
            const complete = switch (t) {
                .number, .allocated_number => true,
                else => false,
            };
            if (complete) break;
        }
        if (len == 0 or len > buf.len) return null;
        return std.fmt.parseInt(i64, buf[0..len], 10) catch null;
    }

    fn nextNumber(self: *Parser) HarError!?i64 {
        const tok = try self.nextTok();
        return self.readNumberTok(tok);
    }

    fn readNumberTokFloat(self: *Parser, tok: Token) HarError!?f64 {
        var buf: [64]u8 = undefined;
        var len: usize = 0;
        var current: ?Token = tok;
        while (true) {
            const t = if (current) |tok_in| blk: {
                current = null;
                break :blk tok_in;
            } else try self.nextTok();
            const chunk: []const u8 = switch (t) {
                .number => |s| s,
                .partial_number => |s| s,
                .allocated_number => |s| blk: {
                    defer self.allocator.free(s);
                    break :blk s;
                },
                else => return error.InvalidJson,
            };
            const n = @min(buf.len - len, chunk.len);
            @memcpy(buf[len .. len + n], chunk[0..n]);
            len += n;
            const complete = switch (t) {
                .number, .allocated_number => true,
                else => false,
            };
            if (complete) break;
        }
        if (len == 0 or len > buf.len) return null;
        return std.fmt.parseFloat(f64, buf[0..len]) catch null;
    }

    fn readKeyOrEnd(self: *Parser) HarError!?OwnedString {
        const tok = try self.nextTok();
        if (tok == .object_end) return null;
        return try self.readStringTok(tok, 256);
    }

    fn skipConsumedToken(self: *Parser, tok: Token) HarError!void {
        switch (tok) {
            .object_begin, .array_begin => {
                const height = self.reader.stackHeight();
                if (height == 0) return;
                self.reader.skipUntilStackHeight(height - 1) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => return error.InvalidJson,
                };
            },
            else => {},
        }
    }

    fn setEntryError(self: *Parser, msg: []const u8) void {
        if (!self.entry_has_error) {
            self.entry_error = msg;
            self.entry_has_error = true;
        }
    }

    fn recordDiagnostic(self: *Parser, index: usize, msg: []const u8) !void {
        const text = try std.fmt.allocPrint(self.allocator, "entry {d}: {s}", .{ index, msg });
        errdefer self.allocator.free(text);
        try self.diagnostics.append(text);
    }

    fn parseTopLevel(self: *Parser) HarError!void {
        const root = try self.nextTok();
        if (root != .object_begin) return error.InvalidHar;
        var saw_log = false;
        while (try self.readKeyOrEnd()) |key| {
            defer self.allocator.free(key.bytes);
            if (std.mem.eql(u8, key.bytes, "log")) {
                if (saw_log) return error.InvalidJson;
                saw_log = true;
                try self.parseLog();
            } else {
                try self.skipValue();
            }
        }
        if (!saw_log) return error.InvalidHar;
        const trailing = try self.nextTok();
        if (trailing != .end_of_document) return error.InvalidJson;
        if (!self.version_seen) return error.UnsupportedHarVersion;
    }

    fn parseLog(self: *Parser) HarError!void {
        const begin = try self.nextTok();
        if (begin != .object_begin) return error.InvalidHar;
        var saw_entries = false;
        while (try self.readKeyOrEnd()) |key| {
            defer self.allocator.free(key.bytes);
            if (std.mem.eql(u8, key.bytes, "version")) {
                const ver = try self.nextString(32);
                defer self.allocator.free(ver.bytes);
                const n = @min(ver.bytes.len, self.version_buf.len);
                @memcpy(self.version_buf[0..n], ver.bytes[0..n]);
                self.version_len = n;
                self.version_seen = true;
            } else if (std.mem.eql(u8, key.bytes, "entries")) {
                saw_entries = true;
                try self.parseEntries();
            } else {
                try self.skipValue();
            }
        }
        if (!saw_entries) return error.InvalidHar;
        if (!self.version_seen) return error.UnsupportedHarVersion;
        const version = self.version_buf[0..self.version_len];
        if (std.mem.eql(u8, version, "1.1")) {
            self.version_warning = true;
        } else if (!std.mem.eql(u8, version, "1.2")) {
            return error.UnsupportedHarVersion;
        }
    }

    fn parseEntries(self: *Parser) HarError!void {
        const begin = try self.nextTok();
        if (begin != .array_begin) return error.InvalidHar;
        var entry_index: usize = 0;
        while (true) {
            const tok = try self.nextTok();
            if (tok == .array_end) break;
            self.entry_index = entry_index;
            self.entry_has_error = false;
            self.entry_error = null;
            if (tok == .object_begin) {
                const maybe_entry = try self.parseEntryObject();
                if (maybe_entry) |entry| {
                    try self.entries.append(entry);
                } else {
                    const msg = self.entry_error orelse "malformed entry";
                    try self.recordDiagnostic(entry_index, msg);
                }
            } else {
                try self.skipConsumedToken(tok);
                try self.recordDiagnostic(entry_index, "entry is not an object");
            }
            entry_index += 1;
        }
    }

    fn parseEntryObject(self: *Parser) HarError!?ParsedEntry {
        var req = RequestData.init(self.allocator);
        defer req.deinit();
        var resp: ?ResponseData = null;
        defer if (resp) |*r| r.deinit();
        var started_ns: i128 = 0;
        var duration_ns: i128 = 0;
        var got_request = false;

        while (try self.readKeyOrEnd()) |key| {
            defer self.allocator.free(key.bytes);
            if (std.mem.eql(u8, key.bytes, "startedDateTime")) {
                const s = try self.nextString(64);
                defer self.allocator.free(s.bytes);
                if (!s.truncated) {
                    if (parseRfc3339(s.bytes)) |ns| {
                        started_ns = ns;
                    } else {
                        self.setEntryError("invalid startedDateTime");
                    }
                } else {
                    self.setEntryError("invalid startedDateTime");
                }
            } else if (std.mem.eql(u8, key.bytes, "time")) {
                const tok = try self.nextTok();
                switch (tok) {
                    .number, .partial_number, .allocated_number => {
                        const ms = try self.readNumberTokFloat(tok);
                        if (ms) |v| {
                            if (std.math.isNan(v) or std.math.isInf(v) or v < 0 or v > 86_400_000.0 * 365.0) {
                                self.setEntryError("invalid entry time");
                            } else {
                                duration_ns = @intFromFloat(v * 1_000_000.0);
                            }
                        } else {
                            self.setEntryError("invalid entry time");
                        }
                    },
                    else => {
                        try self.skipConsumedToken(tok);
                        self.setEntryError("invalid entry time");
                    },
                }
            } else if (std.mem.eql(u8, key.bytes, "request")) {
                got_request = true;
                try self.parseRequestObject(&req);
            } else if (std.mem.eql(u8, key.bytes, "response")) {
                const tok = try self.nextTok();
                if (tok == .null) {
                    // request-only entry
                } else if (tok == .object_begin) {
                    var r = ResponseData.init(self.allocator);
                    errdefer r.deinit();
                    try self.parseResponseObject(&r);
                    resp = r;
                } else {
                    try self.skipConsumedToken(tok);
                    self.setEntryError("invalid response object");
                }
            } else {
                try self.skipValue();
            }
        }

        if (!got_request) {
            self.setEntryError("missing request object");
        }
        if (self.entry_has_error) return null;

        const method = req.method orelse {
            self.setEntryError("request missing method");
            return null;
        };
        const url_str = req.url orelse {
            self.setEntryError("request missing url");
            return null;
        };
        if (method.len == 0 or method.len > 16) {
            self.setEntryError("invalid request method");
            return null;
        }
        for (method) |c| {
            if (c <= 0x20 or c >= 0x7f) {
                self.setEntryError("invalid request method");
                return null;
            }
        }

        var parsed_url = url_mod.parse(self.allocator, url_str) catch {
            self.setEntryError("invalid request url");
            return null;
        };
        defer parsed_url.deinit(self.allocator);

        var request_truncated = req.body_truncated;
        const raw_req = self.buildRawRequest(method, &parsed_url, &req, &request_truncated) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidField => {
                self.setEntryError("invalid request headers");
                return null;
            },
            error.SerializerRejected => {
                self.setEntryError("request could not be serialized");
                return null;
            },
        };

        var response_truncated = false;
        var response_raw: ?[]u8 = null;
        var status_out: ?u16 = null;
        var body_size: u64 = 0;
        if (resp) |*r| {
            var mutable_r = r.*;
            // Response data was copied into the optional; detach before defer deinit.
            resp = null;
            defer mutable_r.deinit();
            if (mutable_r.status) |st| {
                if (st < 100 or st > 999) {
                    self.allocator.free(raw_req);
                    self.setEntryError("invalid response status");
                    return null;
                }
                status_out = st;
                response_truncated = mutable_r.body_truncated;
                body_size = if (mutable_r.body) |b| b.len else 0;
                const raw_resp = self.buildRawResponse(status_out.?, mutable_r.status_text, &mutable_r, body_size) catch |err| switch (err) {
                    error.OutOfMemory => {
                        self.allocator.free(raw_req);
                        return error.OutOfMemory;
                    },
                    else => {
                        self.allocator.free(raw_req);
                        self.setEntryError("invalid response headers");
                        return null;
                    },
                };
                response_raw = raw_resp;
            } else {
                self.allocator.free(raw_req);
                self.setEntryError("response missing status");
                return null;
            }
        }

        const host_copy = try self.allocator.dupe(u8, parsed_url.host);
        errdefer self.allocator.free(host_copy);

        const completed_ns = started_ns + duration_ns;
        return ParsedEntry{
            .allocator = self.allocator,
            .started_ns = started_ns,
            .completed_ns = completed_ns,
            .scheme = parsed_url.scheme,
            .host = host_copy,
            .port = parsed_url.port,
            .request_raw = raw_req,
            .request_truncated = request_truncated,
            .response_raw = response_raw,
            .response_truncated = response_truncated,
            .status = status_out,
            .response_body_size = body_size,
            .order = self.entry_index,
        };
    }

    fn parseHeadersArray(self: *Parser, headers: *std.ArrayList(Header)) HarError!void {
        const begin = try self.nextTok();
        if (begin != .array_begin) {
            try self.skipConsumedToken(begin);
            self.setEntryError("headers is not an array");
            return;
        }
        while (true) {
            const tok = try self.nextTok();
            if (tok == .array_end) break;
            if (tok != .object_begin) {
                try self.skipConsumedToken(tok);
                self.setEntryError("invalid header entry");
                return;
            }
            var name: ?[]u8 = null;
            var value: ?[]u8 = null;
            defer if (name) |n| self.allocator.free(n);
            defer if (value) |v| self.allocator.free(v);
            while (try self.readKeyOrEnd()) |key| {
                defer self.allocator.free(key.bytes);
                if (std.mem.eql(u8, key.bytes, "name")) {
                    const s = try self.nextString(256);
                    if (name) |old| self.allocator.free(old);
                    name = s.bytes;
                } else if (std.mem.eql(u8, key.bytes, "value")) {
                    const s = try self.nextString(8192);
                    if (value) |old| self.allocator.free(old);
                    value = s.bytes;
                } else {
                    try self.skipValue();
                }
            }
            if (name == null or value == null) {
                self.setEntryError("header missing name/value");
                return;
            }
            if (headers.items.len >= 512) {
                self.setEntryError("too many headers");
                return;
            }
            const n_copy = name.?;
            const v_copy = value.?;
            name = null;
            value = null;
            errdefer self.allocator.free(n_copy);
            errdefer self.allocator.free(v_copy);
            try headers.append(.{ .name = n_copy, .value = v_copy });
        }
    }

    fn parseRequestObject(self: *Parser, req: *RequestData) HarError!void {
        const begin = try self.nextTok();
        if (begin != .object_begin) {
            try self.skipConsumedToken(begin);
            self.setEntryError("request is not an object");
            return;
        }
        while (try self.readKeyOrEnd()) |key| {
            defer self.allocator.free(key.bytes);
            if (std.mem.eql(u8, key.bytes, "method")) {
                const s = try self.nextString(32);
                if (req.method) |old| self.allocator.free(old);
                req.method = s.bytes;
            } else if (std.mem.eql(u8, key.bytes, "url")) {
                const s = try self.nextString(8192);
                if (s.truncated) self.setEntryError("request url too long");
                if (req.url) |old| self.allocator.free(old);
                req.url = s.bytes;
            } else if (std.mem.eql(u8, key.bytes, "headers")) {
                try self.parseHeadersArray(&req.headers);
            } else if (std.mem.eql(u8, key.bytes, "postData")) {
                try self.parsePostData(req);
            } else {
                try self.skipValue();
            }
        }
    }

    fn parsePostData(self: *Parser, req: *RequestData) HarError!void {
        const tok = try self.nextTok();
        if (tok == .null) return;
        if (tok != .object_begin) {
            try self.skipConsumedToken(tok);
            self.setEntryError("postData is not an object");
            return;
        }
        while (try self.readKeyOrEnd()) |key| {
            defer self.allocator.free(key.bytes);
            if (std.mem.eql(u8, key.bytes, "text")) {
                const s = try self.nextString(self.limits.max_request_bytes);
                if (req.body) |old| self.allocator.free(old);
                req.body = s.bytes;
                req.body_truncated = s.truncated;
            } else {
                try self.skipValue();
            }
        }
    }

    fn parseResponseObject(self: *Parser, resp: *ResponseData) HarError!void {
        while (try self.readKeyOrEnd()) |key| {
            defer self.allocator.free(key.bytes);
            if (std.mem.eql(u8, key.bytes, "status")) {
                const tok = try self.nextTok();
                const num = try self.readNumberTok(tok);
                if (num) |v| {
                    if (v >= 100 and v <= 999) {
                        resp.status = @intCast(v);
                    } else {
                        self.setEntryError("invalid response status");
                    }
                } else {
                    self.setEntryError("invalid response status");
                }
            } else if (std.mem.eql(u8, key.bytes, "statusText")) {
                const s = try self.nextString(128);
                if (resp.status_text) |old| self.allocator.free(old);
                resp.status_text = s.bytes;
            } else if (std.mem.eql(u8, key.bytes, "headers")) {
                try self.parseHeadersArray(&resp.headers);
            } else if (std.mem.eql(u8, key.bytes, "content")) {
                try self.parseContent(resp);
            } else {
                try self.skipValue();
            }
        }
    }

    fn parseContent(self: *Parser, resp: *ResponseData) HarError!void {
        const tok = try self.nextTok();
        if (tok == .null) return;
        if (tok != .object_begin) {
            try self.skipConsumedToken(tok);
            self.setEntryError("content is not an object");
            return;
        }
        var text_owned: ?OwnedString = null;
        defer if (text_owned) |t| self.allocator.free(t.bytes);
        var encoding: [16]u8 = undefined;
        var encoding_len: usize = 0;
        const text_limit = base64EncodedLimit(self.limits.max_response_bytes);

        while (try self.readKeyOrEnd()) |key| {
            defer self.allocator.free(key.bytes);
            if (std.mem.eql(u8, key.bytes, "text")) {
                const s = try self.nextString(text_limit);
                if (text_owned) |old| self.allocator.free(old.bytes);
                text_owned = s;
            } else if (std.mem.eql(u8, key.bytes, "encoding")) {
                const s = try self.nextString(16);
                defer self.allocator.free(s.bytes);
                const n = @min(s.bytes.len, encoding.len);
                @memcpy(encoding[0..n], s.bytes[0..n]);
                encoding_len = n;
            } else if (std.mem.eql(u8, key.bytes, "mimeType")) {
                const s = try self.nextString(128);
                if (resp.mime_type) |old| self.allocator.free(old);
                resp.mime_type = s.bytes;
            } else {
                try self.skipValue();
            }
        }

        if (text_owned) |t| {
            const is_base64 = std.ascii.eqlIgnoreCase(encoding[0..encoding_len], "base64");
            if (is_base64) {
                const decoded = try self.decodeBase64Prefix(t.bytes, self.limits.max_response_bytes, &resp.body_truncated);
                if (t.truncated) resp.body_truncated = true;
                resp.body = decoded;
            } else {
                const body_buf = try self.allocator.alloc(u8, @min(t.bytes.len, self.limits.max_response_bytes));
                @memcpy(body_buf, t.bytes[0..body_buf.len]);
                if (t.truncated or t.bytes.len > body_buf.len) resp.body_truncated = true;
                resp.body = body_buf;
            }
        }
    }

    fn decodeBase64Prefix(self: *Parser, encoded: []const u8, max_bytes: usize, truncated: *bool) HarError![]u8 {
        var out = std.ArrayList(u8).init(self.allocator);
        errdefer out.deinit();
        var i: usize = 0;
        while (i + 4 <= encoded.len and out.items.len < max_bytes) {
            var vals: [4]u8 = undefined;
            var pad: usize = 0;
            for (0..4) |k| {
                const c = encoded[i + k];
                if (c == '=') {
                    vals[k] = 0;
                    pad += 1;
                } else {
                    vals[k] = base64Val(c) orelse return error.InvalidJson;
                }
            }
            if (pad > 2) return error.InvalidJson;
            const triple = (@as(u32, vals[0]) << 18) | (@as(u32, vals[1]) << 12) | (@as(u32, vals[2]) << 6) | @as(u32, vals[3]);
            const bytes = [3]u8{
                @intCast((triple >> 16) & 0xFF),
                @intCast((triple >> 8) & 0xFF),
                @intCast(triple & 0xFF),
            };
            const take: usize = 3 - pad;
            for (0..take) |k| {
                if (out.items.len >= max_bytes) {
                    truncated.* = true;
                    break;
                }
                try out.append(bytes[k]);
            }
            i += 4;
        }
        if (i < encoded.len) {
            // Trailing partial group or data beyond cap means truncation.
            truncated.* = true;
        }
        return out.toOwnedSlice();
    }

    fn buildRawRequest(self: *Parser, method: []const u8, url: *const url_mod.ParsedUrl, req: *RequestData, request_truncated: *bool) ![]u8 {
        _ = request_truncated;
        var candidate = std.ArrayList(u8).init(self.allocator);
        defer candidate.deinit();
        const w = candidate.writer();
        try w.print("{s} {s} HTTP/1.1\r\n", .{ method, url.path });

        var has_host = false;
        for (req.headers.items) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, "Host")) has_host = true;
        }
        if (!has_host) {
            var host_buf: [300]u8 = undefined;
            try w.print("Host: {s}\r\n", .{url_mod.hostHeader(&host_buf, url)});
        }
        for (req.headers.items) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, "Transfer-Encoding")) continue;
            if (std.ascii.eqlIgnoreCase(h.name, "Content-Length")) continue;
            if (!validHeader(h.name, h.value)) return error.InvalidField;
            try w.print("{s}: {s}\r\n", .{ h.name, h.value });
        }
        try w.writeAll("\r\n");
        if (req.body) |b| try w.writeAll(b);

        const source = request_serializer.SourceTarget{
            .scheme = url.scheme,
            .host = url.host,
            .port = url.port,
        };
        const prep_res = request_serializer.prepareRequest(self.allocator, candidate.items, source);
        switch (prep_res) {
            .ok => |prep_val| {
                var prep = prep_val;
                defer prep.deinit();
                return try self.allocator.dupe(u8, prep.wire);
            },
            .err => return error.SerializerRejected,
        }
    }

    fn buildRawResponse(self: *Parser, status: u16, status_text: ?[]const u8, resp: *ResponseData, body_size: usize) ![]u8 {
        var out = std.ArrayList(u8).init(self.allocator);
        errdefer out.deinit();
        const w = out.writer();
        var reason: []const u8 = status_text orelse "";
        if (reason.len == 0) reason = defaultReason(status);
        for (reason) |c| {
            if (c == '\r' or c == '\n' or c == 0) return error.InvalidField;
        }
        try w.print("HTTP/1.1 {d} {s}\r\n", .{ status, reason });
        var has_ct = false;
        for (resp.headers.items) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, "Content-Type")) has_ct = true;
        }
        for (resp.headers.items) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, "Transfer-Encoding")) continue;
            if (std.ascii.eqlIgnoreCase(h.name, "Content-Length")) continue;
            if (!validHeader(h.name, h.value)) return error.InvalidField;
            try w.print("{s}: {s}\r\n", .{ h.name, h.value });
        }
        if (!has_ct) {
            if (resp.mime_type) |mt| {
                if (mt.len > 0 and validHeader("Content-Type", mt)) {
                    try w.print("Content-Type: {s}\r\n", .{mt});
                }
            }
        }
        try w.print("Content-Length: {d}\r\n\r\n", .{body_size});
        if (resp.body) |b| try w.writeAll(b);
        return out.toOwnedSlice();
    }
};

fn validHeader(name: []const u8, value: []const u8) bool {
    if (name.len == 0) return false;
    for (name) |c| {
        if (c <= 0x20 or c >= 0x7f) return false;
        switch (c) {
            ':', '(', ')', '<', '>', '@', ',', ';', '\\', '"', '/', '[', ']', '?', '=', '{', '}' => return false,
            else => {},
        }
    }
    for (value) |c| {
        if (c == '\r' or c == '\n' or c == 0) return false;
    }
    return true;
}

fn base64EncodedLimit(max_decoded: usize) usize {
    return ((max_decoded + 2) / 3) * 4;
}

fn base64Val(c: u8) ?u8 {
    if (c >= 'A' and c <= 'Z') return c - 'A';
    if (c >= 'a' and c <= 'z') return c - 'a' + 26;
    if (c >= '0' and c <= '9') return c - '0' + 52;
    if (c == '+') return 62;
    if (c == '/') return 63;
    return null;
}

fn defaultReason(status: u16) []const u8 {
    return switch (status) {
        200 => "OK",
        201 => "Created",
        204 => "No Content",
        301 => "Moved Permanently",
        302 => "Found",
        304 => "Not Modified",
        400 => "Bad Request",
        401 => "Unauthorized",
        403 => "Forbidden",
        404 => "Not Found",
        405 => "Method Not Allowed",
        500 => "Internal Server Error",
        502 => "Bad Gateway",
        503 => "Service Unavailable",
        else => "Status",
    };
}

fn parseTwo(s: []const u8) ?u32 {
    if (s.len < 2) return null;
    return std.fmt.parseInt(u32, s[0..2], 10) catch null;
}

fn parseFour(s: []const u8) ?i64 {
    if (s.len < 4) return null;
    return std.fmt.parseInt(i64, s[0..4], 10) catch null;
}

fn dayOfMonth(y: i64, m: u32) u32 {
    const leap = (@mod(y, 4) == 0 and @mod(y, 100) != 0) or @mod(y, 400) == 0;
    return switch (m) {
        1, 3, 5, 7, 8, 10, 12 => 31,
        4, 6, 9, 11 => 30,
        2 => if (leap) @as(u32, 29) else 28,
        else => 0,
    };
}

fn daysFromCivil(year_in: i64, month: u32, day: u32) i64 {
    var y = year_in;
    if (month <= 2) y -= 1;
    const era = @divFloor(y, 400);
    const yoe = y - era * 400;
    const mp: i64 = @as(i64, month) + (if (month > 2) @as(i64, -3) else @as(i64, 9));
    const doy = @divTrunc(153 * mp + 2, 5) + @as(i64, day) - 1;
    const doe = yoe * 365 + @divTrunc(yoe, 4) - @divTrunc(yoe, 100) + doy;
    return era * 146097 + doe - 719468;
}

/// Parses an ISO-8601 / RFC3339 timestamp into nanoseconds since epoch.
pub fn parseRfc3339(input: []const u8) ?i128 {
    const s = std.mem.trim(u8, input, " \t");
    if (s.len < 20) return null;
    const year = parseFour(s[0..]) orelse return null;
    if (s[4] != '-' or s[7] != '-' or (s[10] != 'T' and s[10] != 't' and s[10] != ' ')) return null;
    const month = parseTwo(s[5..]) orelse return null;
    const day = parseTwo(s[8..]) orelse return null;
    if (month < 1 or month > 12) return null;
    if (day < 1 or day > dayOfMonth(year, month)) return null;
    const hour = parseTwo(s[11..]) orelse return null;
    if (s[13] != ':') return null;
    const minute = parseTwo(s[14..]) orelse return null;
    if (s[16] != ':') return null;
    const second = parseTwo(s[17..]) orelse return null;
    if (hour > 23 or minute > 59 or second > 60) return null;

    var pos: usize = 19;
    var frac_ns: i128 = 0;
    if (pos < s.len and s[pos] == '.') {
        pos += 1;
        var digits: usize = 0;
        var scale: i128 = 100_000_000;
        while (pos < s.len and std.ascii.isDigit(s[pos])) : (pos += 1) {
            if (digits < 9) {
                frac_ns += @as(i128, s[pos] - '0') * scale;
                scale = @divTrunc(scale, 10);
                digits += 1;
            }
        }
    }
    var offset_sec: i64 = 0;
    if (pos < s.len) {
        const tz = s[pos];
        if (tz == 'Z' or tz == 'z') {
            pos += 1;
        } else if (tz == '+' or tz == '-') {
            if (pos + 5 > s.len) return null;
            const oh = parseTwo(s[pos + 1 ..]) orelse return null;
            if (s[pos + 3] != ':') return null;
            const om = parseTwo(s[pos + 4 ..]) orelse return null;
            if (oh > 23 or om > 59) return null;
            offset_sec = @as(i64, @intCast(oh)) * 3600 + @as(i64, @intCast(om)) * 60;
            if (tz == '-') offset_sec = -offset_sec;
            pos += 6;
        } else return null;
    }
    if (pos != s.len) return null;

    const days = daysFromCivil(year, month, day);
    const secs: i128 = @as(i128, days) * 86400 + @as(i128, hour) * 3600 + @as(i128, minute) * 60 + @as(i128, second) - @as(i128, offset_sec);
    return secs * std.time.ns_per_s + frac_ns;
}

fn lessParsedEntry(_: void, a: ParsedEntry, b: ParsedEntry) bool {
    if (a.started_ns != b.started_ns) return a.started_ns < b.started_ns;
    return a.order < b.order;
}

/// Streams and validates a HAR file from disk (fixed 8 KiB JSON read buffer,
/// no readToEndAlloc). Semantic malformed entries are skipped with
/// diagnostics; syntax errors / invalid root structures abort without
/// touching any store.
pub fn parseFile(allocator: std.mem.Allocator, path: []const u8, limits: HarLimits) HarError!ParsedHar {
    var file = try std.fs.cwd().openFile(path, .{});
    defer file.close();

    var parser = Parser.init(allocator, &file, limits);
    defer parser.deinit();
    errdefer {
        for (parser.entries.items) |*e| e.deinit();
        parser.entries.deinit();
        for (parser.diagnostics.items) |d| allocator.free(d);
        parser.diagnostics.deinit();
    }

    parser.parseTopLevel() catch |err| return err;

    const entry_slice = try parser.entries.toOwnedSlice();
    std.mem.sort(ParsedEntry, entry_slice, {}, lessParsedEntry);
    const diag_slice = try parser.diagnostics.toOwnedSlice();
    return ParsedHar{
        .allocator = allocator,
        .entries = entry_slice,
        .skipped = diag_slice.len,
        .version_warning = parser.version_warning,
        .diagnostics = diag_slice,
    };
}

/// Commits parsed entries into the session store in timestamp order through
/// the normal exchange allocator, marking each exchange as imported.
pub fn commit(allocator: std.mem.Allocator, store: *SessionStore, parsed: *const ParsedHar) !ImportSummary {
    var ids = std.ArrayList(u64).init(allocator);
    errdefer ids.deinit();
    var truncated: usize = 0;

    for (parsed.entries) |entry| {
        const id = try store.reserveId();
        _ = try store.insertRequest(id, 0, entry.scheme, entry.host, entry.port, entry.request_raw);
        if (store.getMut(id)) |rec| {
            rec.started_ns = entry.started_ns;
            rec.origin = .imported;
            if (entry.request_truncated or rec.request_truncated) {
                rec.request_truncated = true;
                truncated += 1;
            }
            rec.completed_ns = entry.completed_ns;
        }
        if (entry.response_raw) |resp_raw| {
            try store.complete(id, resp_raw, entry.status.?, entry.response_body_size, entry.completed_ns);
            if (store.getMut(id)) |rec| {
                rec.origin = .imported;
                rec.started_ns = entry.started_ns;
                rec.completed_ns = entry.completed_ns;
                if (entry.response_truncated or rec.response_truncated) {
                    rec.response_truncated = true;
                    truncated += 1;
                }
            }
        } else {
            try store.setOutcome(id, .forwarded);
        }
        try ids.append(id);
    }

    return .{
        .allocator = allocator,
        .ids = try ids.toOwnedSlice(),
        .imported = parsed.entries.len,
        .skipped = parsed.skipped,
        .truncated = truncated,
        .version_warning = parsed.version_warning,
    };
}
