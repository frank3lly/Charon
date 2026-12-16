const std = @import("std");
const types = @import("types.zig");

pub const Method = types.Method;
pub const HttpVersion = types.HttpVersion;
pub const Header = types.Header;
pub const RequestLine = types.RequestLine;
pub const Request = types.Request;
pub const HttpError = types.HttpError;

pub const RequestParser = struct {
    pub const MAX_HEADERS = 64;
    pub const MAX_HEADER_BYTES = 65536;

    pub const State = enum {
        parsing_request_line,
        parsing_headers,
        parsing_body_fixed,
        parsing_body_chunked,
        complete,
    };

    pub const ChunkState = enum {
        reading_size,
        reading_data,
        reading_crlf,
        reading_trailers,
    };

    pub const HeaderOffset = struct {
        name_start: u32,
        name_end: u32,
        value_start: u32,
        value_end: u32,
    };

    state: State = .parsing_request_line,
    parsed_offset: usize = 0,
    header_count: usize = 0,
    headers_storage: [MAX_HEADERS]Header = undefined,
    header_offsets: [MAX_HEADERS]HeaderOffset = undefined,
    request_line: RequestLine = undefined,

    // Request line offsets and parsed fields
    method_start: usize = 0,
    method_end: usize = 0,
    target_start: usize = 0,
    target_end: usize = 0,
    method: Method = .GET,
    version: HttpVersion = .http_1_1,

    // Body handling state
    content_length: ?u64 = null,
    is_chunked: bool = false,
    body_start_offset: usize = 0,

    // Chunked parser substates
    chunk_state: ChunkState = .reading_size,
    current_chunk_remaining: usize = 0,

    pub fn init() RequestParser {
        return .{};
    }

    pub fn reset(self: *RequestParser) void {
        self.state = .parsing_request_line;
        self.parsed_offset = 0;
        self.header_count = 0;
        self.method_start = 0;
        self.method_end = 0;
        self.target_start = 0;
        self.target_end = 0;
        self.method = .GET;
        self.version = .http_1_1;
        self.content_length = null;
        self.is_chunked = false;
        self.body_start_offset = 0;
        self.chunk_state = .reading_size;
        self.current_chunk_remaining = 0;
    }

    pub fn parse(self: *RequestParser, buffer: []const u8) HttpError!?Request {
        if (self.state == .parsing_request_line) {
            const line_res = (try findLine(buffer, self.parsed_offset, MAX_HEADER_BYTES)) orelse return null;
            const line = line_res.line;

            // Request line format: METHOD SP URI SP HTTP/VERSION
            const space1 = std.mem.indexOfScalar(u8, line, ' ') orelse return error.InvalidRequestLine;
            const raw_method = line[0..space1];
            if (raw_method.len == 0) return error.InvalidRequestLine;

            const rest = std.mem.trimLeft(u8, line[space1 + 1 ..], " ");
            const space2 = std.mem.indexOfScalar(u8, rest, ' ') orelse return error.InvalidRequestLine;
            const target = rest[0..space2];
            if (target.len == 0) return error.InvalidRequestLine;

            const raw_version = std.mem.trimLeft(u8, rest[space2 + 1 ..], " ");
            if (raw_version.len == 0) return error.InvalidRequestLine;

            const version = HttpVersion.fromSlice(raw_version);
            if (version == .unsupported) return error.UnsupportedVersion;

            if (raw_method.len > 16) return error.InvalidRequestLine;
            for (raw_method) |c| {
                if (c <= 32 or c >= 127) return error.InvalidRequestLine;
            }

            self.method = Method.fromSlice(raw_method);
            self.version = version;
            self.method_start = @intFromPtr(raw_method.ptr) - @intFromPtr(buffer.ptr);
            self.method_end = self.method_start + raw_method.len;
            self.target_start = @intFromPtr(target.ptr) - @intFromPtr(buffer.ptr);
            self.target_end = self.target_start + target.len;

            self.parsed_offset = line_res.next_offset;
            self.state = .parsing_headers;
        }

        if (self.state == .parsing_headers) {
            while (true) {
                const line_res = (try findLine(buffer, self.parsed_offset, MAX_HEADER_BYTES)) orelse return null;
                const line = line_res.line;

                if (line.len == 0) {
                    // Empty line marks end of headers
                    self.parsed_offset = line_res.next_offset;
                    self.body_start_offset = self.parsed_offset;

                    // Determine body mode
                    var is_chunked = false;
                    var content_len: ?u64 = null;

                    for (0..self.header_count) |i| {
                        const off = self.header_offsets[i];
                        const name = buffer[off.name_start..off.name_end];
                        const val = buffer[off.value_start..off.value_end];
                        if (std.ascii.eqlIgnoreCase(name, "Transfer-Encoding")) {
                            if (std.ascii.indexOfIgnoreCase(val, "chunked") != null) {
                                is_chunked = true;
                            }
                        } else if (std.ascii.eqlIgnoreCase(name, "Content-Length")) {
                            const parsed_len = std.fmt.parseInt(u64, val, 10) catch return error.InvalidContentLength;
                            content_len = parsed_len;
                        }
                    }

                    if (is_chunked) {
                        self.is_chunked = true;
                        self.state = .parsing_body_chunked;
                        self.chunk_state = .reading_size;
                        self.current_chunk_remaining = 0;
                    } else if (content_len) |len| {
                        self.content_length = len;
                        if (len == 0) {
                            self.state = .complete;
                        } else {
                            self.state = .parsing_body_fixed;
                        }
                    } else {
                        // Default for request with no Content-Length or Transfer-Encoding
                        self.state = .complete;
                    }
                    break;
                } else {
                    // Parse header line "Name: Value"
                    const colon_idx = std.mem.indexOfScalar(u8, line, ':') orelse return error.InvalidHeader;
                    const raw_name = line[0..colon_idx];
                    const value = std.mem.trim(u8, line[colon_idx + 1 ..], " \t");

                    // Reject OWS before colon: raw name must not have trailing whitespace
                    if (raw_name.len == 0) return error.InvalidHeader;
                    if (raw_name[raw_name.len - 1] == ' ' or raw_name[raw_name.len - 1] == '\t') return error.InvalidHeader;

                    const name = raw_name;
                    if (self.header_count >= MAX_HEADERS) return error.TooManyHeaders;

                    const name_start = @intFromPtr(name.ptr) - @intFromPtr(buffer.ptr);
                    const value_start = @intFromPtr(value.ptr) - @intFromPtr(buffer.ptr);

                    self.header_offsets[self.header_count] = .{
                        .name_start = @intCast(name_start),
                        .name_end = @intCast(name_start + name.len),
                        .value_start = @intCast(value_start),
                        .value_end = @intCast(value_start + value.len),
                    };
                    self.header_count += 1;
                    self.parsed_offset = line_res.next_offset;
                }
            }
        }

        if (self.state == .parsing_body_fixed) {
            const expected_len = self.content_length.?;
            const available_len = buffer.len - self.body_start_offset;
            if (available_len < expected_len) {
                return null;
            }
            self.parsed_offset = self.body_start_offset + @as(usize, @intCast(expected_len));
            self.state = .complete;
        }

        if (self.state == .parsing_body_chunked) {
            while (self.state == .parsing_body_chunked) {
                switch (self.chunk_state) {
                    .reading_size => {
                        const line_res = (try findLine(buffer, self.parsed_offset, 128)) orelse return null;
                        const line = line_res.line;

                        var size_part = line;
                        if (std.mem.indexOfScalar(u8, line, ';')) |semi| {
                            size_part = line[0..semi];
                        }
                        size_part = std.mem.trim(u8, size_part, " \t");
                        if (size_part.len == 0) return error.InvalidChunkSize;

                        const size = std.fmt.parseInt(usize, size_part, 16) catch return error.InvalidChunkSize;
                        if (size > 10 * 1024 * 1024) return error.BodyTooLarge;
                        self.parsed_offset = line_res.next_offset;

                        if (size == 0) {
                            self.chunk_state = .reading_trailers;
                        } else {
                            self.current_chunk_remaining = size;
                            self.chunk_state = .reading_data;
                        }
                    },
                    .reading_data => {
                        const available = buffer.len - self.parsed_offset;
                        if (available < self.current_chunk_remaining) {
                            return null;
                        }
                        self.parsed_offset += self.current_chunk_remaining;
                        self.current_chunk_remaining = 0;
                        self.chunk_state = .reading_crlf;
                    },
                    .reading_crlf => {
                        if (self.parsed_offset >= buffer.len) return null;
                        if (buffer[self.parsed_offset] == '\r') {
                            if (self.parsed_offset + 1 >= buffer.len) return null;
                            if (buffer[self.parsed_offset + 1] != '\n') return error.InvalidChunkFormat;
                            self.parsed_offset += 2;
                        } else if (buffer[self.parsed_offset] == '\n') {
                            self.parsed_offset += 1;
                        } else {
                            return error.InvalidChunkFormat;
                        }
                        self.chunk_state = .reading_size;
                    },
                    .reading_trailers => {
                        const line_res = (try findLine(buffer, self.parsed_offset, 1024)) orelse return null;
                        self.parsed_offset = line_res.next_offset;
                        if (line_res.line.len == 0) {
                            self.state = .complete;
                        }
                    },
                }
            }
        }

        if (self.state == .complete) {
            self.request_line = .{
                .method = self.method,
                .raw_method = buffer[self.method_start..self.method_end],
                .target = buffer[self.target_start..self.target_end],
                .version = self.version,
            };
            for (0..self.header_count) |i| {
                const off = self.header_offsets[i];
                self.headers_storage[i] = .{
                    .name = buffer[off.name_start..off.name_end],
                    .value = buffer[off.value_start..off.value_end],
                };
            }
            return Request{
                .request_line = self.request_line,
                .headers = self.headers_storage[0..self.header_count],
                .body = buffer[self.body_start_offset..self.parsed_offset],
                .raw = buffer[0..self.parsed_offset],
            };
        }

        return null;
    }
};

const LineResult = struct {
    line: []const u8,
    next_offset: usize,
};

fn findLine(buffer: []const u8, from: usize, max_header_bytes: usize) HttpError!?LineResult {
    if (from >= buffer.len) return null;
    const slice = buffer[from..];
    const lf_idx = std.mem.indexOfScalar(u8, slice, '\n') orelse {
        if (buffer.len - from > max_header_bytes) return error.HeadersTooLarge;
        return null;
    };

    if (lf_idx > max_header_bytes) return error.HeadersTooLarge;

    var line_end = from + lf_idx;
    if (line_end > from and buffer[line_end - 1] == '\r') {
        line_end -= 1;
    }

    return LineResult{
        .line = buffer[from..line_end],
        .next_offset = from + lf_idx + 1,
    };
}
