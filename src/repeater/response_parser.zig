const std = @import("std");

pub const FramingMode = enum {
    none,
    no_body,
    fixed_length,
    chunked,
    close_delimited,
};

pub const ParseStatus = enum {
    incomplete,
    informational_1xx,
    complete,
};

pub const ResponseParserError = error{
    InvalidStatusLine,
    UnsupportedVersion,
    InvalidHeader,
    TooManyHeaders,
    HeaderTooLarge,
    ConflictingFraming,
    ConflictingContentLength,
    InvalidContentLength,
    InvalidChunkSize,
    InvalidChunkFormat,
    ChunkSizeTooLarge,
    PrematureClose,
    MalformedFraming,
    OutOfMemory,
};

pub const HeaderField = struct {
    name: []const u8,
    value: []const u8,
};

pub const IncrementalResponseParser = struct {
    pub const MAX_HEADERS: usize = 64;
    pub const MAX_HEADER_BYTES: usize = 65536;

    pub const State = enum {
        parsing_status_line,
        parsing_headers,
        body_fixed,
        body_chunked,
        body_close_delimited,
        complete,
    };

    pub const ChunkState = enum {
        reading_size,
        reading_data,
        reading_crlf,
        reading_trailers,
    };

    allocator: std.mem.Allocator,
    is_head: bool,
    state: State = .parsing_status_line,
    framing_mode: FramingMode = .none,

    status_code: u16 = 0,
    http_version: []const u8 = "",
    reason_phrase: []const u8 = "",

    content_length: ?u64 = null,
    fixed_body_remaining: u64 = 0,

    chunk_state: ChunkState = .reading_size,
    current_chunk_remaining: usize = 0,

    // Buffer for line assembly across chunks
    line_buf: std.ArrayListUnmanaged(u8) = .{},

    // Offsets within parsed data
    header_count: usize = 0,
    headers: [MAX_HEADERS]HeaderField = undefined,
    header_names_buf: [MAX_HEADERS][]u8 = undefined,
    header_values_buf: [MAX_HEADERS][]u8 = undefined,

    pub fn init(allocator: std.mem.Allocator, is_head: bool) IncrementalResponseParser {
        return .{
            .allocator = allocator,
            .is_head = is_head,
        };
    }

    pub fn deinit(self: *IncrementalResponseParser) void {
        self.line_buf.deinit(self.allocator);
        for (0..self.header_count) |i| {
            self.allocator.free(self.header_names_buf[i]);
            self.allocator.free(self.header_values_buf[i]);
        }
        self.header_count = 0;
    }

    pub fn resetForFinalResponse(self: *IncrementalResponseParser) void {
        for (0..self.header_count) |i| {
            self.allocator.free(self.header_names_buf[i]);
            self.allocator.free(self.header_values_buf[i]);
        }
        self.header_count = 0;
        self.state = .parsing_status_line;
        self.framing_mode = .none;
        self.status_code = 0;
        self.http_version = "";
        self.reason_phrase = "";
        self.content_length = null;
        self.fixed_body_remaining = 0;
        self.chunk_state = .reading_size;
        self.current_chunk_remaining = 0;
        self.line_buf.clearRetainingCapacity();
    }

    pub fn feed(self: *IncrementalResponseParser, chunk: []const u8) ResponseParserError!ParseStatus {
        var idx: usize = 0;
        while (idx < chunk.len) {
            switch (self.state) {
                .parsing_status_line => {
                    const byte = chunk[idx];
                    idx += 1;
                    if (byte == '\n') {
                        var line: []const u8 = self.line_buf.items;
                        if (line.len > 0 and line[line.len - 1] == '\r') {
                            line = line[0 .. line.len - 1];
                        }
                        if (line.len == 0) continue; // skip leading blank lines if any

                        // Parse status line: HTTP/VERSION SP STATUS_CODE [SP REASON]
                        const space1 = std.mem.indexOfScalar(u8, line, ' ') orelse return error.InvalidStatusLine;
                        const ver = line[0..space1];
                        if (!std.mem.startsWith(u8, ver, "HTTP/")) return error.UnsupportedVersion;

                        const rest = std.mem.trimLeft(u8, line[space1 + 1 ..], " ");
                        if (rest.len == 0) return error.InvalidStatusLine;

                        var status_str = rest;
                        if (std.mem.indexOfScalar(u8, rest, ' ')) |space2| {
                            status_str = rest[0..space2];
                        }

                        const code = std.fmt.parseInt(u16, status_str, 10) catch return error.InvalidStatusLine;
                        self.status_code = code;

                        self.line_buf.clearRetainingCapacity();
                        self.state = .parsing_headers;
                    } else {
                        if (self.line_buf.items.len >= 8192) return error.HeaderTooLarge;
                        try self.line_buf.append(self.allocator, byte);
                    }
                },
                .parsing_headers => {
                    const byte = chunk[idx];
                    idx += 1;
                    if (byte == '\n') {
                        var line: []const u8 = self.line_buf.items;
                        if (line.len > 0 and line[line.len - 1] == '\r') {
                            line = line[0 .. line.len - 1];
                        }

                        if (line.len == 0) {
                            // Blank line: headers finished!
                            self.line_buf.clearRetainingCapacity();
                            const hdr_res = try self.finishHeaders();
                            if (hdr_res == .complete or hdr_res == .informational_1xx) {
                                return hdr_res;
                            }
                            continue;
                        }

                        // Parse Header: "Name: Value"
                        const colon_idx = std.mem.indexOfScalar(u8, line, ':') orelse return error.InvalidHeader;
                        const name = std.mem.trim(u8, line[0..colon_idx], " \t");
                        const val = std.mem.trim(u8, line[colon_idx + 1 ..], " \t");
                        if (name.len == 0) return error.InvalidHeader;

                        if (self.header_count >= MAX_HEADERS) return error.TooManyHeaders;

                        const name_owned = try self.allocator.dupe(u8, name);
                        errdefer self.allocator.free(name_owned);
                        const val_owned = try self.allocator.dupe(u8, val);
                        errdefer self.allocator.free(val_owned);

                        self.header_names_buf[self.header_count] = name_owned;
                        self.header_values_buf[self.header_count] = val_owned;
                        self.headers[self.header_count] = .{
                            .name = name_owned,
                            .value = val_owned,
                        };
                        self.header_count += 1;

                        self.line_buf.clearRetainingCapacity();
                    } else {
                        if (self.line_buf.items.len >= MAX_HEADER_BYTES) return error.HeaderTooLarge;
                        try self.line_buf.append(self.allocator, byte);
                    }
                },
                .body_fixed => {
                    const remaining_in_chunk = chunk.len - idx;
                    if (@as(u64, remaining_in_chunk) >= self.fixed_body_remaining) {
                        idx += @as(usize, @intCast(self.fixed_body_remaining));
                        self.fixed_body_remaining = 0;
                        self.state = .complete;
                        return .complete;
                    } else {
                        self.fixed_body_remaining -= remaining_in_chunk;
                        idx = chunk.len;
                    }
                },
                .body_chunked => {
                    switch (self.chunk_state) {
                        .reading_size => {
                            const byte = chunk[idx];
                            idx += 1;
                            if (byte == '\n') {
                                var line: []const u8 = self.line_buf.items;
                                if (line.len > 0 and line[line.len - 1] == '\r') {
                                    line = line[0 .. line.len - 1];
                                }
                                if (std.mem.indexOfScalar(u8, line, ';')) |semi| {
                                    line = line[0..semi];
                                }
                                line = std.mem.trim(u8, line, " \t");
                                if (line.len == 0) return error.InvalidChunkSize;

                                const size = std.fmt.parseInt(usize, line, 16) catch return error.InvalidChunkSize;
                                self.line_buf.clearRetainingCapacity();

                                if (size == 0) {
                                    self.chunk_state = .reading_trailers;
                                } else {
                                    self.current_chunk_remaining = size;
                                    self.chunk_state = .reading_data;
                                }
                            } else {
                                if (self.line_buf.items.len >= 256) return error.InvalidChunkSize;
                                try self.line_buf.append(self.allocator, byte);
                            }
                        },
                        .reading_data => {
                            const remaining_in_chunk = chunk.len - idx;
                            if (remaining_in_chunk >= self.current_chunk_remaining) {
                                idx += self.current_chunk_remaining;
                                self.current_chunk_remaining = 0;
                                self.chunk_state = .reading_crlf;
                            } else {
                                self.current_chunk_remaining -= remaining_in_chunk;
                                idx = chunk.len;
                            }
                        },
                        .reading_crlf => {
                            const byte = chunk[idx];
                            idx += 1;
                            if (byte == '\n') {
                                self.chunk_state = .reading_size;
                            } else if (byte != '\r') {
                                return error.InvalidChunkFormat;
                            }
                        },
                        .reading_trailers => {
                            const byte = chunk[idx];
                            idx += 1;
                            if (byte == '\n') {
                                var line: []const u8 = self.line_buf.items;
                                if (line.len > 0 and line[line.len - 1] == '\r') {
                                    line = line[0 .. line.len - 1];
                                }
                                if (line.len == 0) {
                                    self.state = .complete;
                                    return .complete;
                                }
                                self.line_buf.clearRetainingCapacity();
                            } else {
                                if (self.line_buf.items.len >= MAX_HEADER_BYTES) return error.HeaderTooLarge;
                                try self.line_buf.append(self.allocator, byte);
                            }
                        },
                    }
                },
                .body_close_delimited => {
                    // Consumes all bytes; completion only happens on EOF!
                    idx = chunk.len;
                },
                .complete => {
                    return .complete;
                },
            }
        }

        if (self.state == .complete) return .complete;
        return .incomplete;
    }

    fn finishHeaders(self: *IncrementalResponseParser) ResponseParserError!ParseStatus {
        // Check for 1xx Informational
        if (self.status_code >= 100 and self.status_code < 200) {
            self.resetForFinalResponse();
            return .informational_1xx;
        }

        // Check HEAD or status codes with NO body (RFC 9112 Section 6.3)
        if (self.is_head or self.status_code == 204 or self.status_code == 304) {
            self.framing_mode = .no_body;
            self.state = .complete;
            return .complete;
        }

        // Analyze Transfer-Encoding and Content-Length
        var is_chunked = false;
        var has_transfer_encoding = false;
        var cl_value: ?u64 = null;

        for (0..self.header_count) |i| {
            const h = self.headers[i];
            if (std.ascii.eqlIgnoreCase(h.name, "Transfer-Encoding")) {
                has_transfer_encoding = true;
                if (std.ascii.indexOfIgnoreCase(h.value, "chunked") != null) {
                    is_chunked = true;
                }
            } else if (std.ascii.eqlIgnoreCase(h.name, "Content-Length")) {
                const parsed = std.fmt.parseInt(u64, h.value, 10) catch return error.InvalidContentLength;
                if (cl_value) |existing| {
                    if (existing != parsed) {
                        return error.ConflictingContentLength;
                    }
                } else {
                    cl_value = parsed;
                }
            }
        }

        // Conflicting framing: Transfer-Encoding + Content-Length
        if (has_transfer_encoding and cl_value != null) {
            return error.ConflictingFraming;
        }

        if (is_chunked) {
            self.framing_mode = .chunked;
            self.state = .body_chunked;
            self.chunk_state = .reading_size;
            return .incomplete;
        } else if (cl_value) |len| {
            self.content_length = len;
            self.framing_mode = .fixed_length;
            if (len == 0) {
                self.state = .complete;
                return .complete;
            }
            self.fixed_body_remaining = len;
            self.state = .body_fixed;
            return .incomplete;
        } else {
            self.framing_mode = .close_delimited;
            self.state = .body_close_delimited;
            return .incomplete;
        }
    }

    pub fn signalEof(self: *IncrementalResponseParser) ResponseParserError!ParseStatus {
        switch (self.state) {
            .complete => return .complete,
            .body_close_delimited => {
                self.state = .complete;
                return .complete;
            },
            .parsing_status_line, .parsing_headers => return error.PrematureClose,
            .body_fixed => {
                if (self.fixed_body_remaining == 0) {
                    self.state = .complete;
                    return .complete;
                }
                return error.PrematureClose;
            },
            .body_chunked => return error.PrematureClose,
        }
    }
};
