# Sub-Spec 002: Zero-Copy Incremental HTTP/1.1 Parser

**Spec ID:** `002_http_parser`  
**Parent Phase:** [000_foundation](000_foundation.md)  
**Deliverable ID:** `000-02`, `000-03`  
**Target Zig Version:** `0.14.0`  
**Target Files:**
- `src/http/types.zig`
- `src/http/request_parser.zig`
- `src/http/response_parser.zig`
- `src/http/mod.zig`

---

## 1. Overview & Goal

The HTTP parser is responsible for decoding raw incoming byte streams from clients and upstream servers into structured representations of HTTP/1.1 requests and responses. It **must be zero-copy**: header names, values, URIs, and bodies are returned as slices (`[]const u8`) pointing directly into the connection's receive buffer without heap allocation.

It must be **incremental (streaming)**: if a TCP read returns only a fragment of a request or response, the parser indicates that more data is required (`NeedMoreData`) without losing previous parsing progress.

```
Raw Bytes in Recv Buffer:
"GET /index.html HTTP/1.1\r\nHost: example.com\r\nContent-Length: 5\r\n\r\nHELLO"
 └──┬──┘ └────┬─────┘ └──┬───┘  └──────┬───────┘ └──────────┬────────┘  └──┬──┘
  Method     URI      Version       Header 1           Header 2          Body
 (Slice)   (Slice)    (Enum)     (Name/Val Slice)   (Name/Val Slice)    (Slice)
```

---

## 2. Technical Constraints & Rules

1. **Zero-Copy Invariant:** Slices in `Request` and `Response` structs MUST reference memory in the caller's buffer. The parser itself MUST NOT call any memory allocator during parsing.
2. **Buffer Lifetime:** Slices remain valid only until the underlying connection buffer is overwritten or reset.
3. **Maximum Limits:**
   - Maximum Header Block Size: `65,536` bytes (64 KB). Exceeding this returns `error.HeadersTooLarge` (triggering HTTP 431).
   - Maximum Headers Count: `64` headers per message.
   - Maximum Chunk Header Line: `128` bytes.
4. **RFC 9112 Compliance:**
   - Both `\r\n` (CRLF) and bare `\n` (LF) should be accepted as line terminators for resilience.
   - Header names are case-insensitive when queried.
   - Chunked Transfer-Encoding hex lengths may contain optional chunk extensions (e.g. `1a;ext=val`).

---

## 3. Data Structures & Types (`src/http/types.zig`)

```zig
const std = @import("std");

pub const Method = enum {
    GET,
    POST,
    PUT,
    DELETE,
    PATCH,
    HEAD,
    OPTIONS,
    CONNECT,
    TRACE,
    CUSTOM,

    pub fn fromSlice(slice: []const u8) Method {
        if (std.mem.eql(u8, slice, "GET")) return .GET;
        if (std.mem.eql(u8, slice, "POST")) return .POST;
        if (std.mem.eql(u8, slice, "PUT")) return .PUT;
        if (std.mem.eql(u8, slice, "DELETE")) return .DELETE;
        if (std.mem.eql(u8, slice, "PATCH")) return .PATCH;
        if (std.mem.eql(u8, slice, "HEAD")) return .HEAD;
        if (std.mem.eql(u8, slice, "OPTIONS")) return .OPTIONS;
        if (std.mem.eql(u8, slice, "CONNECT")) return .CONNECT;
        if (std.mem.eql(u8, slice, "TRACE")) return .TRACE;
        return .CUSTOM;
    }

    pub fn asString(self: Method, custom_str: []const u8) []const u8 {
        return switch (self) {
            .GET => "GET",
            .POST => "POST",
            .PUT => "PUT",
            .DELETE => "DELETE",
            .PATCH => "PATCH",
            .HEAD => "HEAD",
            .OPTIONS => "OPTIONS",
            .CONNECT => "CONNECT",
            .TRACE => "TRACE",
            .CUSTOM => custom_str,
        };
    }
};

pub const HttpVersion = enum {
    http_1_0,
    http_1_1,
    unsupported,

    pub fn fromSlice(slice: []const u8) HttpVersion {
        if (std.mem.eql(u8, slice, "HTTP/1.1")) return .http_1_1;
        if (std.mem.eql(u8, slice, "HTTP/1.0")) return .http_1_0;
        return .unsupported;
    }

    pub fn asString(self: HttpVersion) []const u8 {
        return switch (self) {
            .http_1_1 => "HTTP/1.1",
            .http_1_0 => "HTTP/1.0",
            .unsupported => "HTTP/UNKNOWN",
        };
    }
};

pub const Header = struct {
    name: []const u8,
    value: []const u8,

    pub fn is(self: Header, expected_name: []const u8) bool {
        return std.ascii.eqlIgnoreCase(self.name, expected_name);
    }
};

pub const RequestLine = struct {
    method: Method,
    raw_method: []const u8,
    target: []const u8, // e.g. "/index.html" or "http://example.com/index.html"
    version: HttpVersion,
};

pub const StatusLine = struct {
    version: HttpVersion,
    status_code: u16, // e.g. 200, 404, 500
    reason_phrase: []const u8, // e.g. "OK", "Not Found"
};

pub const Request = struct {
    request_line: RequestLine,
    headers: []const Header,
    body: []const u8,
    raw: []const u8, // full raw request buffer slice

    pub fn getHeader(self: Request, name: []const u8) ?[]const u8 {
        for (self.headers) |h| {
            if (h.is(name)) return h.value;
        }
        return null;
    }

    pub fn isKeepAlive(self: Request) bool {
        if (self.getHeader("Connection")) |val| {
            if (std.ascii.eqlIgnoreCase(val, "close")) return false;
            if (std.ascii.eqlIgnoreCase(val, "keep-alive")) return true;
        }
        return self.request_line.version == .http_1_1;
    }
};

pub const Response = struct {
    status_line: StatusLine,
    headers: []const Header,
    body: []const u8,
    raw: []const u8, // full raw response buffer slice

    pub fn getHeader(self: Response, name: []const u8) ?[]const u8 {
        for (self.headers) |h| {
            if (h.is(name)) return h.value;
        }
        return null;
    }
};

pub const ParserStatus = enum {
    need_more_data,
    complete,
};

pub const HttpError = error{
    InvalidRequestLine,
    InvalidStatusLine,
    InvalidHeader,
    HeadersTooLarge,
    TooManyHeaders,
    InvalidContentLength,
    InvalidChunkSize,
    InvalidChunkFormat,
    UnsupportedVersion,
};
```

---

## 4. HTTP Request Parser (`src/http/request_parser.zig`)

### 4.1 Parser Internal State

```zig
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

    state: State = .parsing_request_line,
    parsed_offset: usize = 0,
    header_count: usize = 0,
    headers_storage: [MAX_HEADERS]Header = undefined,
    request_line: RequestLine = undefined,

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
        self.content_length = null;
        self.is_chunked = false;
        self.body_start_offset = 0;
        self.chunk_state = .reading_size;
        self.current_chunk_remaining = 0;
    }

    pub fn parse(self: *RequestParser, buffer: []const u8) HttpError!?Request;
};
```

### 4.2 Step-by-Step Request Parsing Algorithm

#### Step 1: Parse Request Line (`state == .parsing_request_line`)
1. Scan `buffer[self.parsed_offset..]` for the first line terminator (`\r\n` or `\n`).
2. If not found:
   - If `buffer.len > MAX_HEADER_BYTES`, return `error.HeadersTooLarge`.
   - Return `null` (Need more data).
3. Extract line slice (excluding CRLF / LF).
4. Split line by whitespace `' '`:
   - First token: `raw_method`. Map using `Method.fromSlice(raw_method)`.
   - Second token: `target` (URI). Must not be empty.
   - Third token: `raw_version`. Map using `HttpVersion.fromSlice(raw_version)`. If `.unsupported`, return `error.UnsupportedVersion`.
5. Store in `self.request_line`. Advance `self.parsed_offset` past the line terminator.
6. Set `self.state = .parsing_headers`.

#### Step 2: Parse Headers (`state == .parsing_headers`)
1. While `self.state == .parsing_headers`:
   - Scan `buffer[self.parsed_offset..]` for the next line terminator (`\r\n` or `\n`).
   - If not found:
     - If `buffer.len > MAX_HEADER_BYTES`, return `error.HeadersTooLarge`.
     - Return `null` (Need more data).
   - Extract line slice.
   - **Check for Empty Line (End of Headers):**
     - If line slice is empty (`len == 0`), headers are complete!
     - Advance `self.parsed_offset` past the terminator.
     - Record `self.body_start_offset = self.parsed_offset`.
     - **Determine Body Mode:**
       - Check `Transfer-Encoding` header: if present and contains `"chunked"`, set `self.is_chunked = true`, `self.state = .parsing_body_chunked`, `self.chunk_state = .reading_size`.
       - Else check `Content-Length` header: if present, parse `u64` via `std.fmt.parseInt(u64, value, 10)`. If valid:
         - If `content_length == 0`: `self.state = .complete`.
         - Else: set `self.content_length = len`, `self.state = .parsing_body_fixed`.
       - Else (no body declared, e.g. GET/HEAD): `self.state = .complete`.
       - Break loop to continue to body processing.
   - **Parse Header Line:**
     - Find index of `:` in line slice. If not found, return `error.InvalidHeader`.
     - `name = std.mem.trim(u8, line[0..colon_idx], " \t")`.
     - `value = std.mem.trim(u8, line[colon_idx + 1 ..], " \t")`.
     - If `self.header_count >= MAX_HEADERS`, return `error.TooManyHeaders`.
     - `self.headers_storage[self.header_count] = .{ .name = name, .value = value }`.
     - `self.header_count += 1`.
     - Advance `self.parsed_offset` past the line terminator.

#### Step 3: Parse Body - Fixed Length (`state == .parsing_body_fixed`)
1. Let `expected_len = self.content_length.?`.
2. Let `available_body_len = buffer.len - self.body_start_offset`.
3. If `available_body_len < expected_len`:
   - Return `null` (Need more data).
4. `self.parsed_offset = self.body_start_offset + expected_len`.
5. `self.state = .complete`.

#### Step 4: Parse Body - Chunked (`state == .parsing_body_chunked`)
1. Loop while `self.state == .parsing_body_chunked`:
   - If `self.chunk_state == .reading_size`:
     - Scan `buffer[self.parsed_offset..]` for line terminator (`\r\n` or `\n`).
     - If not found, return `null`.
     - Extract line. Split by `;` to strip chunk extensions.
     - Parse hex size: `const size = std.fmt.parseInt(usize, std.mem.trim(u8, line, " \t"), 16) catch return error.InvalidChunkSize;`
     - Advance `self.parsed_offset` past the terminator.
     - If `size == 0`:
       - `self.chunk_state = .reading_trailers`.
     - Else:
       - `self.current_chunk_remaining = size`.
       - `self.chunk_state = .reading_data`.
   - If `self.chunk_state == .reading_data`:
     - Let `available = buffer.len - self.parsed_offset`.
     - If `available < self.current_chunk_remaining`:
       - Return `null`.
     - Advance `self.parsed_offset += self.current_chunk_remaining`.
     - `self.current_chunk_remaining = 0`.
     - `self.chunk_state = .reading_crlf`.
   - If `self.chunk_state == .reading_crlf`:
     - Must consume trailing CRLF after chunk data.
     - If `buffer.len - self.parsed_offset < 2` (or 1 if `\n`), return `null`.
     - Check CRLF / LF, advance `self.parsed_offset` past it.
     - `self.chunk_state = .reading_size`.
   - If `self.chunk_state == .reading_trailers`:
     - Scan for empty line (terminating trailers).
     - Once empty line is consumed, advance `self.parsed_offset`.
     - `self.state = .complete`.

#### Step 5: Construct and Return `Request` (`state == .complete`)
```zig
return Request{
    .request_line = self.request_line,
    .headers = self.headers_storage[0..self.header_count],
    .body = buffer[self.body_start_offset..self.parsed_offset],
    .raw = buffer[0..self.parsed_offset],
};
```

---

## 5. HTTP Response Parser (`src/http/response_parser.zig`)

The response parser operates with identical header and body logic, with the status line substituting for the request line.

### 5.1 Status Line Parsing (`HTTP/1.1 200 OK\r\n`)
1. Scan `buffer[self.parsed_offset..]` for line terminator.
2. Split line by whitespace `' '`:
   - Token 1: `version` (e.g. `HTTP/1.1`).
   - Token 2: `status_code_str` (e.g. `200`). Parse `u16` via `std.fmt.parseInt(u16, status_code_str, 10)`.
   - Token 3 (and remainder): `reason_phrase` (e.g. `OK`, `Not Found`, or empty).
3. Body determination for responses:
   - If `status_code` is `1xx` (Informational), `204` (No Content), or `304` (Not Modified), body length is `0`.
   - If `Transfer-Encoding: chunked`, parse as chunked.
   - If `Content-Length: N`, parse `N` bytes.
   - If `Connection: close` and no `Content-Length`, read until EOF (connection closed by server).

---

## 6. Edge Cases & Error Matrix

| Input Condition | Expected Behavior |
|---|---|
| Split packets across `\r` and `\n` | `NeedMoreData` (`return null`), resume correctly when next bytes arrive. |
| Mixed `\r\n` and bare `\n` line endings | Accepted gracefully without error. |
| Chunk extension e.g. `10;foo=bar\r\n` | Hex `10` (16 bytes) parsed correctly; `;foo=bar` ignored. |
| Header without colon `InvalidLine\r\n` | Return `error.InvalidHeader`. |
| Header block exceeds 64 KB | Return `error.HeadersTooLarge`. |
| Content-Length not an integer e.g. `abc` | Return `error.InvalidContentLength`. |
| Request with `CONNECT host:443 HTTP/1.1` | Method is `.CONNECT`, target is `"host:443"`. Body length is `0`. |

---

## 7. Verification & Test Plan

Implement in `src/http/parser_test.zig`:

```zig
test "Parse simple GET request" {
    var parser = RequestParser.init();
    const raw = "GET /api/v1/users HTTP/1.1\r\nHost: example.com\r\nUser-Agent: curl/7.88.1\r\nAccept: */*\r\n\r\n";
    const req = (try parser.parse(raw)).?;
    
    try std.testing.expectEqual(Method.GET, req.request_line.method);
    try std.testing.expectEqualStrings("/api/v1/users", req.request_line.target);
    try std.testing.expectEqual(HttpVersion.http_1_1, req.request_line.version);
    try std.testing.expectEqual(@as(usize, 3), req.headers.len);
    try std.testing.expectEqualStrings("example.com", req.getHeader("Host").?);
    try std.testing.expectEqual(@as(usize, 0), req.body.len);
}

test "Parse POST request with Content-Length body" {
    var parser = RequestParser.init();
    const raw = "POST /submit HTTP/1.1\r\nHost: example.com\r\nContent-Type: application/json\r\nContent-Length: 18\r\n\r\n{\"status\":\"active\"}";
    const req = (try parser.parse(raw)).?;
    
    try std.testing.expectEqual(Method.POST, req.request_line.method);
    try std.testing.expectEqualStrings("{\"status\":\"active\"}", req.body);
    try std.testing.expectEqualStrings(raw, req.raw);
}

test "Parse Chunked Transfer-Encoding" {
    var parser = RequestParser.init();
    const raw = "POST /chunked HTTP/1.1\r\nHost: example.com\r\nTransfer-Encoding: chunked\r\n\r\n4\r\nWiki\r\n6\r\npedia \r\n0\r\n\r\n";
    const req = (try parser.parse(raw)).?;
    
    try std.testing.expect(req.isKeepAlive());
    try std.testing.expectEqualStrings("4\r\nWiki\r\n6\r\npedia \r\n0\r\n\r\n", req.body);
}

test "Incremental parsing handles partial chunks" {
    var parser = RequestParser.init();
    const part1 = "POST /data HTTP/1.1\r\nHost: x.com\r\nContent-Length: 10\r\n\r\n12345";
    const part2 = "POST /data HTTP/1.1\r\nHost: x.com\r\nContent-Length: 10\r\n\r\n1234567890";
    
    try std.testing.expectEqual(@as(?Request, null), try parser.parse(part1));
    const req = (try parser.parse(part2)).?;
    try std.testing.expectEqualStrings("1234567890", req.body);
}

test "Response parser parses 200 OK status line and headers" {
    var parser = ResponseParser.init();
    const raw = "HTTP/1.1 200 OK\r\nServer: nginx\r\nContent-Length: 5\r\n\r\nhello";
    const res = (try parser.parse(raw)).?;
    
    try std.testing.expectEqual(@as(u16, 200), res.status_line.status_code);
    try std.testing.expectEqualStrings("OK", res.status_line.reason_phrase);
    try std.testing.expectEqualStrings("hello", res.body);
}
```

---

## 8. Acceptance Criteria Checklist

- [ ] `src/http/types.zig` defines `Method`, `HttpVersion`, `Header`, `RequestLine`, `StatusLine`, `Request`, `Response`.
- [ ] `src/http/request_parser.zig` parses standard requests, headers, fixed bodies, and chunked encoding zero-copy.
- [ ] `src/http/response_parser.zig` parses status lines, response headers, and response bodies.
- [ ] Header lookup `getHeader(name)` is case-insensitive.
- [ ] All tests in `parser_test.zig` pass with 100% assertion success via `zig build test`.
