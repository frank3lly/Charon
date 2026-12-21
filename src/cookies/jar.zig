const std = @import("std");
const parse_mod = @import("parse.zig");
const SetCookie = parse_mod.SetCookie;

pub const max_cookies_limit: usize = 1024;
pub const max_value_bytes_limit: usize = 4096;
pub const max_name_bytes: usize = 256;
pub const max_path_bytes: usize = 2048;

pub const Config = struct {
    enabled: bool = true,
    max_cookies: usize = max_cookies_limit,
    max_value_bytes: usize = max_value_bytes_limit,
};

pub const Stats = struct {
    malformed: u64 = 0,
    out_of_scope_ignored: u64 = 0,
    evicted: u64 = 0,
    oversized: u64 = 0,
    expired: u64 = 0,
    rejected: u64 = 0,
};

const Entry = struct {
    name: []u8,
    value: []u8,
    host: []u8,
    path: []u8,
    host_only: bool,
    secure: bool,
    http_only: bool,
    same_site: ?parse_mod.SameSite,
    expires_at: ?i64,
    created_seq: u64,
    last_used_seq: u64,
};

fn normalizeConfig(cfg: Config) Config {
    var out = cfg;
    if (out.max_cookies < 1) out.max_cookies = 1;
    if (out.max_cookies > max_cookies_limit) out.max_cookies = max_cookies_limit;
    if (out.max_value_bytes < 1) out.max_value_bytes = 1;
    if (out.max_value_bytes > max_value_bytes_limit) out.max_value_bytes = max_value_bytes_limit;
    return out;
}

/// Normalizes a host for cookie storage/matching: trims, strips port and
/// IPv6 brackets, lowercases ASCII. Returns a slice into `buf`.
fn normalizeHostBuf(buf: []u8, raw_host: []const u8) []const u8 {
    var trimmed = std.mem.trim(u8, raw_host, " \t\r\n");
    if (trimmed.len == 0) return "";
    if (trimmed[0] == '[') {
        if (std.mem.indexOfScalar(u8, trimmed, ']')) |end| trimmed = trimmed[1..end];
    } else if (std.mem.indexOfScalar(u8, trimmed, ':')) |colon| {
        if (std.mem.lastIndexOfScalar(u8, trimmed, ':') == colon) trimmed = trimmed[0..colon];
    }
    const n = @min(trimmed.len, buf.len);
    for (trimmed[0..n], 0..) |c, i| buf[i] = std.ascii.toLower(c);
    return buf[0..n];
}

fn domainMatches(host: []const u8, domain: []const u8) bool {
    if (std.ascii.eqlIgnoreCase(host, domain)) return true;
    if (host.len > domain.len and host[host.len - domain.len - 1] == '.') {
        return std.ascii.eqlIgnoreCase(host[host.len - domain.len ..], domain);
    }
    return false;
}

fn defaultPath(request_path: []const u8) []const u8 {
    var p = request_path;
    if (std.mem.indexOfAny(u8, p, "?#")) |q| p = p[0..q];
    if (p.len == 0 or p[0] != '/') return "/";
    const last_slash = std.mem.lastIndexOfScalar(u8, p, '/') orelse return "/";
    if (last_slash == 0) return "/";
    return p[0..last_slash];
}

fn pathMatches(request_path: []const u8, cookie_path: []const u8) bool {
    var p = request_path;
    if (std.mem.indexOfAny(u8, p, "?#")) |q| p = p[0..q];
    if (cookie_path.len == 0) return true;
    if (p.len < cookie_path.len) return false;
    if (!std.mem.startsWith(u8, p, cookie_path)) return false;
    if (p.len == cookie_path.len) return true;
    if (cookie_path[cookie_path.len - 1] == '/') return true;
    return p[cookie_path.len] == '/';
}

pub const Jar = struct {
    allocator: std.mem.Allocator,
    mutex: std.Thread.Mutex = .{},
    cfg: Config = .{},
    entries: std.ArrayListUnmanaged(Entry) = .{},
    seq: u64 = 0,
    counters: Stats = .{},

    pub fn init(allocator: std.mem.Allocator, cfg: Config) Jar {
        return .{
            .allocator = allocator,
            .cfg = normalizeConfig(cfg),
        };
    }

    pub fn deinit(self: *Jar) void {
        for (self.entries.items) |*e| self.freeEntry(e);
        self.entries.deinit(self.allocator);
        self.entries = .{};
    }

    /// Applies a reloaded configuration atomically under the jar lock:
    /// limits are clamped to the Stage 400 caps and excess entries are
    /// evicted LRU immediately.
    pub fn configure(self: *Jar, cfg: Config) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.cfg = normalizeConfig(cfg);
        self.evictToLimitLocked();
    }

    pub fn config(self: *Jar) Config {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.cfg;
    }

    pub fn isEnabled(self: *Jar) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.cfg.enabled;
    }

    pub fn stats(self: *Jar) Stats {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.counters;
    }

    pub fn clear(self: *Jar) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.clearLocked();
    }

    fn clearLocked(self: *Jar) void {
        for (self.entries.items) |*e| self.freeEntry(e);
        self.entries.deinit(self.allocator);
        self.entries = .{};
    }

    pub fn sweep(self: *Jar, now_secs: i64) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.purgeExpiredLocked(now_secs);
    }

    pub fn count(self: *Jar) usize {
        return self.countAt(std.time.timestamp());
    }

    pub fn countAt(self: *Jar, now_secs: i64) usize {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.purgeExpiredLocked(now_secs);
        return self.entries.items.len;
    }

    fn freeEntry(self: *Jar, e: *Entry) void {
        self.allocator.free(e.name);
        self.allocator.free(e.value);
        self.allocator.free(e.host);
        self.allocator.free(e.path);
    }

    fn nextSeqLocked(self: *Jar) u64 {
        self.seq += 1;
        return self.seq;
    }

    fn purgeExpiredLocked(self: *Jar, now_secs: i64) void {
        var i: usize = 0;
        while (i < self.entries.items.len) {
            const exp = self.entries.items[i].expires_at;
            if (exp != null and exp.? <= now_secs) {
                var removed = self.entries.swapRemove(i);
                self.freeEntry(&removed);
                self.counters.expired += 1;
            } else {
                i += 1;
            }
        }
    }

    fn lruIndexLocked(self: *Jar) usize {
        var best: usize = 0;
        var best_seq: u64 = self.entries.items[0].last_used_seq;
        for (self.entries.items[1..], 1..) |e, idx| {
            if (e.last_used_seq < best_seq or (e.last_used_seq == best_seq and e.created_seq < self.entries.items[best].created_seq)) {
                best = idx;
                best_seq = e.last_used_seq;
            }
        }
        return best;
    }

    fn evictToLimitLocked(self: *Jar) void {
        while (self.entries.items.len > self.cfg.max_cookies) {
            const idx = self.lruIndexLocked();
            var removed = self.entries.swapRemove(idx);
            self.freeEntry(&removed);
            self.counters.evicted += 1;
        }
        if (self.entries.capacity > self.cfg.max_cookies * 2 and self.entries.items.len < self.entries.capacity) {
            // Keep memory bounded when a reload lowers the cap sharply.
            self.entries.shrinkAndFree(self.allocator, @max(self.entries.items.len, 1));
        }
    }

    fn removeExistingLocked(self: *Jar, host: []const u8, path: []const u8, name: []const u8) void {
        var i: usize = 0;
        while (i < self.entries.items.len) {
            const e = self.entries.items[i];
            if (std.mem.eql(u8, e.host, host) and std.mem.eql(u8, e.path, path) and std.mem.eql(u8, e.name, name)) {
                var removed = self.entries.swapRemove(i);
                self.freeEntry(&removed);
            } else {
                i += 1;
            }
        }
    }

    /// Parses and stores every Set-Cookie header in a raw response. Callers
    /// only pass in-scope responses; malformed cookies are counted, never fatal.
    pub fn storeFromResponse(
        self: *Jar,
        request_host: []const u8,
        request_path: []const u8,
        is_tls: bool,
        raw_response: []const u8,
        now_secs: i64,
    ) !void {
        _ = is_tls;
        self.mutex.lock();
        const enabled = self.cfg.enabled;
        self.mutex.unlock();
        if (!enabled) return;

        var local_malformed: u64 = 0;
        const list = try parse_mod.parseResponseSetCookies(self.allocator, raw_response, now_secs, &local_malformed);
        defer self.allocator.free(list);

        self.mutex.lock();
        defer self.mutex.unlock();
        self.counters.malformed += local_malformed;
        if (!self.cfg.enabled) return;
        for (list) |sc| {
            try self.storeSetCookieLocked(request_host, request_path, sc, now_secs);
        }
    }

    pub fn storeSetCookie(
        self: *Jar,
        request_host: []const u8,
        request_path: []const u8,
        sc: SetCookie,
        now_secs: i64,
    ) !void {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (!self.cfg.enabled) return;
        try self.storeSetCookieLocked(request_host, request_path, sc, now_secs);
    }

    fn storeSetCookieLocked(
        self: *Jar,
        request_host_raw: []const u8,
        request_path: []const u8,
        sc: SetCookie,
        now_secs: i64,
    ) !void {
        self.purgeExpiredLocked(now_secs);

        var host_buf: [256]u8 = undefined;
        const req_host = normalizeHostBuf(&host_buf, request_host_raw);
        if (req_host.len == 0) {
            self.counters.rejected += 1;
            return;
        }
        if (sc.name.len == 0 or sc.name.len > max_name_bytes) {
            self.counters.oversized += 1;
            return;
        }
        if (sc.value.len > self.cfg.max_value_bytes) {
            self.counters.oversized += 1;
            return;
        }

        var host_only = true;
        var cookie_host_storage: [256]u8 = undefined;
        var cookie_host: []const u8 = req_host;
        if (sc.domain) |domain_raw| {
            var d = domain_raw;
            if (d.len > 0 and d[0] == '.') d = d[1..];
            const n = @min(d.len, cookie_host_storage.len);
            for (d[0..n], 0..) |c, i| cookie_host_storage[i] = std.ascii.toLower(c);
            const d_norm = cookie_host_storage[0..n];
            if (d_norm.len == 0 or !domainMatches(req_host, d_norm)) {
                self.counters.rejected += 1;
                return;
            }
            cookie_host = d_norm;
            host_only = false;
        }

        var path_slice = sc.path orelse defaultPath(request_path);
        if (path_slice.len == 0 or path_slice[0] != '/') path_slice = defaultPath(request_path);
        if (path_slice.len > max_path_bytes) {
            self.counters.rejected += 1;
            return;
        }

        if (sc.expires_at) |exp| {
            if (exp <= now_secs) {
                // An already-expired Set-Cookie removes matching entries.
                self.removeExistingLocked(cookie_host, path_slice, sc.name);
                return;
            }
        }

        const name_copy = try self.allocator.dupe(u8, sc.name);
        errdefer self.allocator.free(name_copy);
        const value_copy = try self.allocator.dupe(u8, sc.value);
        errdefer self.allocator.free(value_copy);
        const host_copy = try self.allocator.dupe(u8, cookie_host);
        errdefer self.allocator.free(host_copy);
        const path_copy = try self.allocator.dupe(u8, path_slice);
        errdefer self.allocator.free(path_copy);

        const seq = self.nextSeqLocked();
        var replacement_idx: ?usize = null;
        for (self.entries.items, 0..) |e, idx| {
            if (std.mem.eql(u8, e.host, host_copy) and std.mem.eql(u8, e.path, path_copy) and std.mem.eql(u8, e.name, name_copy)) {
                replacement_idx = idx;
                break;
            }
        }

        if (replacement_idx) |idx| {
            var old = self.entries.items[idx];
            const created = old.created_seq;
            self.freeEntry(&old);
            self.entries.items[idx] = .{
                .name = name_copy,
                .value = value_copy,
                .host = host_copy,
                .path = path_copy,
                .host_only = host_only,
                .secure = sc.secure,
                .http_only = sc.http_only,
                .same_site = sc.same_site,
                .expires_at = sc.expires_at,
                .created_seq = created,
                .last_used_seq = seq,
            };
            return;
        }

        if (self.entries.items.len >= self.cfg.max_cookies) {
            const idx = self.lruIndexLocked();
            var old = self.entries.items[idx];
            self.freeEntry(&old);
            self.entries.items[idx] = .{
                .name = name_copy,
                .value = value_copy,
                .host = host_copy,
                .path = path_copy,
                .host_only = host_only,
                .secure = sc.secure,
                .http_only = sc.http_only,
                .same_site = sc.same_site,
                .expires_at = sc.expires_at,
                .created_seq = seq,
                .last_used_seq = seq,
            };
            self.counters.evicted += 1;
            return;
        }

        try self.entries.append(self.allocator, .{
            .name = name_copy,
            .value = value_copy,
            .host = host_copy,
            .path = path_copy,
            .host_only = host_only,
            .secure = sc.secure,
            .http_only = sc.http_only,
            .same_site = sc.same_site,
            .expires_at = sc.expires_at,
            .created_seq = seq,
            .last_used_seq = seq,
        });
    }

    fn entryApplies(e: *const Entry, req_host: []const u8, req_path: []const u8, is_tls: bool, now_secs: i64) bool {
        if (e.secure and !is_tls) return false;
        if (e.expires_at) |exp| {
            if (exp <= now_secs) return false;
        }
        const host_ok = if (e.host_only) std.ascii.eqlIgnoreCase(req_host, e.host) else domainMatches(req_host, e.host);
        if (!host_ok) return false;
        if (!pathMatches(req_path, e.path)) return false;
        return true;
    }

    fn entryHostApplies(e: *const Entry, req_host: []const u8) bool {
        return if (e.host_only) std.ascii.eqlIgnoreCase(req_host, e.host) else domainMatches(req_host, e.host);
    }

    /// Locks the jar, purges expired entries, selects the cookies applicable
    /// to (host, path, TLS), updates LRU timestamps, and builds a Cookie
    /// header value ("a=1; b=2") ordered longest path first. Returns null
    /// when no cookie applies. The caller owns the returned slice.
    pub fn snapshotHeader(
        self: *Jar,
        allocator: std.mem.Allocator,
        request_host: []const u8,
        request_path: []const u8,
        is_tls: bool,
        now_secs: i64,
        count_out: ?*usize,
    ) !?[]u8 {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (count_out) |c| c.* = 0;
        if (!self.cfg.enabled) return null;
        self.purgeExpiredLocked(now_secs);

        var host_buf: [256]u8 = undefined;
        const req_host = normalizeHostBuf(&host_buf, request_host);
        if (req_host.len == 0) return null;

        var matched: [max_cookies_limit]usize = undefined;
        var matched_len: usize = 0;
        for (self.entries.items, 0..) |e, idx| {
            if (matched_len >= max_cookies_limit) break;
            if (entryApplies(&e, req_host, request_path, is_tls, now_secs)) {
                matched[matched_len] = idx;
                matched_len += 1;
            }
        }
        if (matched_len == 0) return null;

        // Insertion sort: longest path first, then oldest creation order.
        var i: usize = 1;
        while (i < matched_len) : (i += 1) {
            const idx = matched[i];
            const entry_i = self.entries.items[idx];
            var j: usize = i;
            while (j > 0) : (j -= 1) {
                const prev = self.entries.items[matched[j - 1]];
                const prev_before = (prev.path.len > entry_i.path.len) or
                    (prev.path.len == entry_i.path.len and prev.created_seq <= entry_i.created_seq);
                if (prev_before) break;
                matched[j] = matched[j - 1];
            }
            matched[j] = idx;
        }

        var out = std.ArrayList(u8).init(allocator);
        errdefer out.deinit();
        for (matched[0..matched_len], 0..) |idx, k| {
            if (k > 0) try out.appendSlice("; ");
            const e = &self.entries.items[idx];
            e.last_used_seq = self.nextSeqLocked();
            try out.appendSlice(e.name);
            try out.append('=');
            try out.appendSlice(e.value);
        }
        if (count_out) |c| c.* = matched_len;
        return try out.toOwnedSlice();
    }

    /// Counts Set-Cookie headers in an out-of-scope response without storing
    /// anything, for the ignored telemetry counter.
    pub fn noteOutOfScopeResponse(self: *Jar, raw_response: []const u8) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (!self.cfg.enabled) return;
        const line_end = std.mem.indexOfScalar(u8, raw_response, '\n') orelse return;
        var header_end = raw_response.len;
        if (std.mem.indexOfPos(u8, raw_response, line_end + 1, "\r\n\r\n")) |idx| {
            header_end = idx;
        } else if (std.mem.indexOfPos(u8, raw_response, line_end + 1, "\n\n")) |idx| {
            header_end = idx;
        }
        var i = line_end + 1;
        while (i < header_end) {
            const next_nl = std.mem.indexOfScalarPos(u8, raw_response[0..header_end], i, '\n') orelse header_end;
            var line = raw_response[i..next_nl];
            if (line.len > 0 and line[line.len - 1] == '\r') line = line[0 .. line.len - 1];
            i = if (next_nl < header_end) next_nl + 1 else header_end;
            if (line.len == 0) continue;
            const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
            const name = std.mem.trim(u8, line[0..colon], " \t");
            if (std.ascii.eqlIgnoreCase(name, "Set-Cookie")) self.counters.out_of_scope_ignored += 1;
        }
    }

    /// Renders a redacted, host-scoped list of cookie names for `/cookies list`.
    /// Values are never printed.
    pub fn formatList(self: *Jar, buf: []u8, host_filter: ?[]const u8, now_secs: i64) []const u8 {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.purgeExpiredLocked(now_secs);
        if (self.entries.items.len == 0) return std.fmt.bufPrint(buf, "No cookies", .{}) catch "No cookies";

        var filter_buf: [256]u8 = undefined;
        const filter_norm: ?[]const u8 = if (host_filter) |hf| normalizeHostBuf(&filter_buf, hf) else null;

        var out = std.ArrayList(u8).init(self.allocator);
        defer out.deinit();
        for (self.entries.items) |*e| {
            if (filter_norm) |fh| {
                if (fh.len > 0 and !entryHostApplies(e, fh)) continue;
            }
            if (out.items.len > 0) out.appendSlice("; ") catch break;
            out.writer().print("{s}{s} {s}=***", .{ e.host, e.path, e.name }) catch break;
        }
        if (out.items.len == 0) return std.fmt.bufPrint(buf, "No cookies for host", .{}) catch "No cookies";
        const n = @min(out.items.len, buf.len);
        @memcpy(buf[0..n], out.items[0..n]);
        return buf[0..n];
    }
};
