const std = @import("std");
const RepeaterTabId = @import("model.zig").RepeaterTabId;

pub const ResolveRequest = struct {
    tab_id: RepeaterTabId,
    generation: u32,
    host: []u8,
    port: u16,

    pub fn deinit(self: *ResolveRequest, allocator: std.mem.Allocator) void {
        allocator.free(self.host);
        self.host = &.{};
    }
};

pub const ResolveResult = struct {
    tab_id: RepeaterTabId,
    generation: u32,
    addresses: ?[]std.net.Address,
    error_msg: ?[]u8,

    pub fn deinit(self: *ResolveResult, allocator: std.mem.Allocator) void {
        if (self.addresses) |addrs| {
            allocator.free(addrs);
            self.addresses = null;
        }
        if (self.error_msg) |msg| {
            allocator.free(msg);
            self.error_msg = null;
        }
    }
};

pub const AsyncResolver = struct {
    allocator: std.mem.Allocator,
    mutex: std.Thread.Mutex = .{},
    cond: std.Thread.Condition = .{},
    requests: std.ArrayListUnmanaged(ResolveRequest) = .{},
    results: std.ArrayListUnmanaged(ResolveResult) = .{},
    running: bool = true,
    thread: ?std.Thread = null,

    pub fn init(allocator: std.mem.Allocator) !*AsyncResolver {
        const self = try allocator.create(AsyncResolver);
        self.* = .{
            .allocator = allocator,
            .mutex = .{},
            .cond = .{},
            .requests = .{},
            .results = .{},
            .running = true,
            .thread = null,
        };

        self.thread = try std.Thread.spawn(.{}, workerRun, .{self});
        return self;
    }

    pub fn deinit(self: *AsyncResolver) void {
        self.mutex.lock();
        self.running = false;
        self.cond.signal();
        self.mutex.unlock();

        if (self.thread) |t| {
            t.join();
            self.thread = null;
        }

        self.mutex.lock();
        for (self.requests.items) |*req| {
            req.deinit(self.allocator);
        }
        self.requests.deinit(self.allocator);

        for (self.results.items) |*res| {
            res.deinit(self.allocator);
        }
        self.results.deinit(self.allocator);
        self.mutex.unlock();

        self.allocator.destroy(self);
    }

    pub fn enqueue(self: *AsyncResolver, tab_id: RepeaterTabId, generation: u32, host: []const u8, port: u16) !void {
        const host_copy = try self.allocator.dupe(u8, host);
        errdefer self.allocator.free(host_copy);

        self.mutex.lock();
        defer self.mutex.unlock();
        try self.requests.append(self.allocator, .{
            .tab_id = tab_id,
            .generation = generation,
            .host = host_copy,
            .port = port,
        });
        self.cond.signal();
    }

    pub fn popResult(self: *AsyncResolver) ?ResolveResult {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.results.items.len == 0) return null;
        return self.results.orderedRemove(0);
    }

    fn workerRun(self: *AsyncResolver) void {
        while (true) {
            self.mutex.lock();
            while (self.running and self.requests.items.len == 0) {
                self.cond.wait(&self.mutex);
            }
            if (!self.running and self.requests.items.len == 0) {
                self.mutex.unlock();
                break;
            }

            var req = self.requests.orderedRemove(0);
            self.mutex.unlock();

            var res = resolveHost(self.allocator, req.tab_id, req.generation, req.host, req.port);
            req.deinit(self.allocator);

            self.mutex.lock();
            self.results.append(self.allocator, res) catch {
                res.deinit(self.allocator);
            };
            self.mutex.unlock();
        }
    }

    fn resolveHost(allocator: std.mem.Allocator, tab_id: RepeaterTabId, generation: u32, host: []const u8, port: u16) ResolveResult {
        // 1. IPv4 literal
        if (std.net.Address.parseIp4(host, port)) |addr| {
            const addrs = allocator.alloc(std.net.Address, 1) catch {
                const err_msg = allocator.dupe(u8, "Out of memory") catch null;
                return .{
                    .tab_id = tab_id,
                    .generation = generation,
                    .addresses = null,
                    .error_msg = err_msg,
                };
            };
            addrs[0] = addr;
            return .{
                .tab_id = tab_id,
                .generation = generation,
                .addresses = addrs,
                .error_msg = null,
            };
        } else |_| {}

        // 2. IPv6 literal (with or without brackets)
        var clean_host = host;
        if (clean_host.len >= 2 and clean_host[0] == '[' and clean_host[clean_host.len - 1] == ']') {
            clean_host = clean_host[1 .. clean_host.len - 1];
        }
        if (std.net.Address.parseIp6(clean_host, port)) |addr| {
            const addrs = allocator.alloc(std.net.Address, 1) catch {
                const err_msg = allocator.dupe(u8, "Out of memory") catch null;
                return .{
                    .tab_id = tab_id,
                    .generation = generation,
                    .addresses = null,
                    .error_msg = err_msg,
                };
            };
            addrs[0] = addr;
            return .{
                .tab_id = tab_id,
                .generation = generation,
                .addresses = addrs,
                .error_msg = null,
            };
        } else |_| {}

        // 3. DNS resolution via getAddressList
        const list_res = std.net.getAddressList(allocator, clean_host, port);
        if (list_res) |list| {
            defer list.deinit();
            if (list.addrs.len == 0) {
                const err_msg = allocator.dupe(u8, "Host not found") catch null;
                return .{
                    .tab_id = tab_id,
                    .generation = generation,
                    .addresses = null,
                    .error_msg = err_msg,
                };
            }
            const addrs = allocator.dupe(std.net.Address, list.addrs) catch {
                const err_msg = allocator.dupe(u8, "Out of memory") catch null;
                return .{
                    .tab_id = tab_id,
                    .generation = generation,
                    .addresses = null,
                    .error_msg = err_msg,
                };
            };
            return .{
                .tab_id = tab_id,
                .generation = generation,
                .addresses = addrs,
                .error_msg = null,
            };
        } else |err| {
            const msg = std.fmt.allocPrint(allocator, "DNS resolution failed: {s}", .{@errorName(err)}) catch null;
            return .{
                .tab_id = tab_id,
                .generation = generation,
                .addresses = null,
                .error_msg = msg,
            };
        }
    }
};
