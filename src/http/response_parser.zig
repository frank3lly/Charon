const std = @import("std");
const types = @import("types.zig");

pub const HttpVersion = types.HttpVersion;
pub const Header = types.Header;
pub const StatusLine = types.StatusLine;
pub const Response = types.Response;
pub const HttpError = types.HttpError;

pub const ResponseParser = struct {
    pub const MAX_HEADERS = 64;
    pub const MAX_HEADER_BYTES = 65536;

    pub const State = enum {
        parsing_status_line,
        parsing_headers,
        parsing_body_fixed,
        parsing_body_chunked,
        reading_until_close,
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

    state: State = .parsing_status_line,
    parsed_offset: usize = 0,
    header_count: usize = 0,
    headers_storage: [MAX_HEADERS]Header = undefined,
    header_offsets: [MAX_HEADERS]HeaderOffset = undefined,
    status_line: StatusLine = undefined,

    // Status line offsets and parsed fields
    version: HttpVersion = .http_1_1,
    status_code: u16 = 200,
    reason_start: usize = 0,
    reason_end: usize = 0,

    // Body handling state
    content_length: ?u64 = null,
    is_chunked: bool = false,
    body_start_offset: usize = 0,
    /// Spec 510 §4 (BUG-26): responses to HEAD never have a body, regardless
    /// of Content-Length or Transfer-Encoding.
    no_body: bool = false,

    // Chunked parser substates
    chunk_state: ChunkState = .reading_size,
    current_chunk_remaining: usize = 0,

    pub fn init() ResponseParser {
        return .{};
    }

    pub fn reset(self: *ResponseParser) void {
        self.state = .parsing_status_line;
        self.parsed_offset = 0;
        self.header_count = 0;
        self.version = .http_1_1;
        self.status_code = 200;
        self.reason_start = 0;
        self.reason_end = 0;
        self.content_length = null;
        self.is_chunked = false;
        self.body_start_offset = 0;
        self.no_body = false;
        self.chunk_state = .reading_size;
        self.current_chunk_remaining = 0;
    }

    pub fn parse(self: *ResponseParser, buffer: []const u8) HttpError!?Response {
        if (self.state == .parsing_status_line) {
            const line_res = (try findLine(buffer, self.parsed_offset, MAX_HEADER_BYTES)) orelse return null;
            const line = line_res.line;

            // Status line format: HTTP/VERSION SP STATUS_CODE [SP REASON_PHRASE]
            const space1 = std.mem.indexOfScalar(u8, line, ' ') orelse return error.InvalidStatusLine;
            const raw_version = line[0..space1];
            if (raw_version.len == 0) return error.InvalidStatusLine;

            const version = HttpVersion.fromSlice(raw_version);
            if (version == .unsupported) return error.UnsupportedVersion;

            const rest = std.mem.trimLeft(u8, line[space1 + 1 ..], " ");
            if (rest.len == 0) return error.InvalidStatusLine;

            var status_code_str = rest;
            var reason_phrase: []const u8 = "";

            if (std.mem.indexOfScalar(u8, rest, ' ')) |space2| {
                status_code_str = rest[0..space2];
                reason_phrase = std.mem.trimLeft(u8, rest[space2 + 1 ..], " ");
            }

            const status_code = std.fmt.parseInt(u16, status_code_str, 10) catch return error.InvalidStatusLine;

            self.version = version;
            self.status_code = status_code;
            if (reason_phrase.len > 0) {
                self.reason_start = @intFromPtr(reason_phrase.ptr) - @intFromPtr(buffer.ptr);
                self.reason_end = self.reason_start + reason_phrase.len;
            } else {
                self.reason_start = 0;
                self.reason_end = 0;
            }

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

                    // Check status codes that must not have a body
                    if (self.no_body or
                        (self.status_code >= 100 and self.status_code < 200) or
                        self.status_code == 204 or
                        self.status_code == 304)
                    {
                        self.state = .complete;
                        break;
                    }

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
                        self.state = .reading_until_close;
                    }
                    break;
                } else {
                    // Parse header line "Name: Value"
                    const colon_idx = std.mem.indexOfScalar(u8, line, ':') orelse return error.InvalidHeader;
                    const name = std.mem.trim(u8, line[0..colon_idx], " \t");
                    const value = std.mem.trim(u8, line[colon_idx + 1 ..], " \t");

                    if (name.len == 0) return error.InvalidHeader;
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
            self.status_line = .{
                .version = self.version,
                .status_code = self.status_code,
                .reason_phrase = if (self.reason_end > self.reason_start) buffer[self.reason_start..self.reason_end] else "",
            };
            for (0..self.header_count) |i| {
                const off = self.header_offsets[i];
                self.headers_storage[i] = .{
                    .name = buffer[off.name_start..off.name_end],
                    .value = buffer[off.value_start..off.value_end],
                };
            }
            return Response{
                .status_line = self.status_line,
                .headers = self.headers_storage[0..self.header_count],
                .body = buffer[self.body_start_offset..self.parsed_offset],
                .raw = buffer[0..self.parsed_offset],
            };
        }

        return null;
    }

    pub fn parseEof(self: *ResponseParser, buffer: []const u8) HttpError!?Response {
        if (try self.parse(buffer)) |res| {
            return res;
        }
        if (self.state == .reading_until_close) {
            self.parsed_offset = buffer.len;
            self.state = .complete;
            self.status_line = .{
                .version = self.version,
                .status_code = self.status_code,
                .reason_phrase = if (self.reason_end > self.reason_start) buffer[self.reason_start..self.reason_end] else "",
            };
            for (0..self.header_count) |i| {
                const off = self.header_offsets[i];
                self.headers_storage[i] = .{
                    .name = buffer[off.name_start..off.name_end],
                    .value = buffer[off.value_start..off.value_end],
                };
            }
            return Response{
                .status_line = self.status_line,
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
