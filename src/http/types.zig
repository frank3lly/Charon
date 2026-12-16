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

    pub fn isKeepAlive(self: Response) bool {
        if (self.getHeader("Connection")) |val| {
            if (std.ascii.eqlIgnoreCase(val, "close")) return false;
            if (std.ascii.eqlIgnoreCase(val, "keep-alive")) return true;
        }
        return self.status_line.version == .http_1_1;
    }
};

pub const ParserStatus = enum {
    need_more_data,
    complete,
};

pub const HttpError = error{
    InvalidMethod,
    InvalidRequestLine,
    InvalidStatusLine,
    InvalidHeader,
    HeadersTooLarge,
    TooManyHeaders,
    InvalidContentLength,
    InvalidChunkSize,
    InvalidChunkFormat,
    UnsupportedVersion,
    UnsupportedTransferEncoding,
    BodyTooLarge,
};
