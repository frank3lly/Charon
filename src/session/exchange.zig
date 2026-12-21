const std = @import("std");
const owned_request = @import("../http/owned_request.zig");
const event_mod = @import("../event/event.zig");
pub const Scheme = owned_request.Scheme;
pub const OwnedRequest = owned_request.OwnedRequest;
pub const Alpn = event_mod.Alpn;
pub const TlsVersion = event_mod.TlsVersion;
pub const H2Badge = event_mod.H2Badge;

pub const ExchangeId = u64;

pub const ExchangeOrigin = enum {
    proxy,
    imported,
};

pub const Outcome = enum {
    pending,
    held,
    forwarded,
    dropped,
    timed_out,
    failed,
};

pub const CapturedExchange = struct {
    allocator: std.mem.Allocator,
    id: u64,
    connection_id: u64,
    started_ns: i128,
    completed_ns: ?i128,
    scheme: Scheme,
    host: []u8,
    port: u16,
    request_raw: []u8,
    request_truncated: bool,
    response_raw: ?[]u8,
    response_truncated: bool,
    response_body_size: u64,
    status: ?u16,
    outcome: Outcome,
    error_text: ?[]u8,
    modified: bool = false,
    /// Spec 405: origin marker distinguishing imported HAR exchanges from
    /// proxy-captured traffic.
    origin: ExchangeOrigin = .proxy,
    /// Spec 407: negotiated protocol truth and H2 badge state.
    alpn: Alpn = .none,
    tls_version: TlsVersion = .unknown,
    h2_badge: H2Badge = .none,

    pub fn clone(self: *const CapturedExchange, allocator: std.mem.Allocator) !CapturedExchange {
        const host_copy = try allocator.dupe(u8, self.host);
        errdefer allocator.free(host_copy);

        const req_copy = try allocator.dupe(u8, self.request_raw);
        errdefer allocator.free(req_copy);

        const res_copy = if (self.response_raw) |r| try allocator.dupe(u8, r) else null;
        errdefer if (res_copy) |r| allocator.free(r);

        const err_copy = if (self.error_text) |e| try allocator.dupe(u8, e) else null;
        errdefer if (err_copy) |e| allocator.free(e);

        return CapturedExchange{
            .allocator = allocator,
            .id = self.id,
            .connection_id = self.connection_id,
            .started_ns = self.started_ns,
            .completed_ns = self.completed_ns,
            .scheme = self.scheme,
            .host = host_copy,
            .port = self.port,
            .request_raw = req_copy,
            .request_truncated = self.request_truncated,
            .response_raw = res_copy,
            .response_truncated = self.response_truncated,
            .response_body_size = self.response_body_size,
            .status = self.status,
            .outcome = self.outcome,
            .error_text = err_copy,
            .modified = self.modified,
            .origin = self.origin,
            .alpn = self.alpn,
            .tls_version = self.tls_version,
            .h2_badge = self.h2_badge,
        };
    }

    pub fn deinit(self: *CapturedExchange) void {
        if (self.host.len > 0) {
            self.allocator.free(self.host);
            self.host = &.{};
        }
        if (self.request_raw.len > 0) {
            self.allocator.free(self.request_raw);
            self.request_raw = &.{};
        }
        if (self.response_raw) |res| {
            if (res.len > 0) self.allocator.free(res);
            self.response_raw = null;
        }
        if (self.error_text) |err_txt| {
            if (err_txt.len > 0) self.allocator.free(err_txt);
            self.error_text = null;
        }
    }
};
