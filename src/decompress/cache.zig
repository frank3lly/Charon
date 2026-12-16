const std = @import("std");
const encoding_mod = @import("encoding.zig");
pub const ContentCoding = encoding_mod.ContentCoding;
const decoder_mod = @import("decoder.zig");
pub const DecodedBody = decoder_mod.DecodedBody;

pub const ExchangeId = u64;

pub const DecodeKey = struct {
    exchange_id: ExchangeId,
    body_digest: [32]u8,
    coding_digest: [32]u8,

    pub fn eql(self: DecodeKey, other: DecodeKey) bool {
        return self.exchange_id == other.exchange_id and
            std.mem.eql(u8, &self.body_digest, &other.body_digest) and
            std.mem.eql(u8, &self.coding_digest, &other.coding_digest);
    }
};

pub const KeyContext = struct {
    pub fn hash(self: @This(), key: DecodeKey) u64 {
        _ = self;
        var hasher = std.hash.Wyhash.init(0);
        hasher.update(std.mem.asBytes(&key.exchange_id));
        hasher.update(&key.body_digest);
        hasher.update(&key.coding_digest);
        return hasher.final();
    }
    pub fn eql(self: @This(), a: DecodeKey, b: DecodeKey) bool {
        _ = self;
        return a.eql(b);
    }
};

pub const Node = struct {
    key: DecodeKey,
    body: DecodedBody,
    cost: usize,
    prev: ?*Node = null,
    next: ?*Node = null,
};

pub const DecompressionCache = struct {
    allocator: std.mem.Allocator,
    capacity: usize,
    current_bytes: usize = 0,
    head: ?*Node = null, // MRU
    tail: ?*Node = null, // LRU
    map: std.HashMap(DecodeKey, *Node, KeyContext, std.hash_map.default_max_load_percentage),

    pub fn init(allocator: std.mem.Allocator, capacity_bytes: usize) DecompressionCache {
        return .{
            .allocator = allocator,
            .capacity = capacity_bytes,
            .current_bytes = 0,
            .head = null,
            .tail = null,
            .map = std.HashMap(DecodeKey, *Node, KeyContext, std.hash_map.default_max_load_percentage).init(allocator),
        };
    }

    pub fn deinit(self: *DecompressionCache) void {
        var cur = self.head;
        while (cur) |node| {
            const next = node.next;
            node.body.deinit();
            self.allocator.destroy(node);
            cur = next;
        }
        self.head = null;
        self.tail = null;
        self.map.deinit();
        self.current_bytes = 0;
    }

    pub fn calculateCost(key: DecodeKey, body: *const DecodedBody) usize {
        _ = key;
        return body.bytes.len + (body.codings_removed.len * @sizeOf(ContentCoding)) + @sizeOf(DecodeKey) + @sizeOf(Node);
    }

    pub fn get(self: *DecompressionCache, key: DecodeKey) ?*const DecodedBody {
        const node = self.map.get(key) orelse return null;
        self.moveToHead(node);
        return &node.body;
    }

    /// Stores body in cache if within capacity and capacity > 0.
    /// Returns true if cached (cache takes ownership of `body`).
    /// Returns false if not cached (caller retains ownership of `body`).
    pub fn put(self: *DecompressionCache, key: DecodeKey, body: DecodedBody) !bool {
        const cost = calculateCost(key, &body);

        if (self.capacity == 0 or cost > self.capacity) {
            // zero disables. An entry larger than capacity is delivered once but not cached.
            return false;
        }

        if (self.map.get(key)) |existing| {
            // Replace existing entry
            self.current_bytes -= existing.cost;
            existing.body.deinit();
            existing.body = body;
            existing.cost = cost;
            self.current_bytes += cost;
            self.moveToHead(existing);
            return true;
        }

        // Evict LRU from tail until space is available
        while (self.current_bytes + cost > self.capacity and self.tail != null) {
            self.evictTail();
        }

        const node = try self.allocator.create(Node);
        node.* = .{
            .key = key,
            .body = body,
            .cost = cost,
            .prev = null,
            .next = null,
        };

        try self.map.put(key, node);
        self.pushToHead(node);
        self.current_bytes += cost;
        return true;
    }

    pub fn evictExchange(self: *DecompressionCache, exchange_id: ExchangeId) void {
        var cur = self.head;
        while (cur) |node| {
            const next = node.next;
            if (node.key.exchange_id == exchange_id) {
                self.removeNode(node);
                _ = self.map.remove(node.key);
                self.current_bytes -= node.cost;
                node.body.deinit();
                self.allocator.destroy(node);
            }
            cur = next;
        }
    }

    pub fn setCapacity(self: *DecompressionCache, new_capacity: usize) void {
        self.capacity = new_capacity;
        while (self.current_bytes > self.capacity and self.tail != null) {
            self.evictTail();
        }
    }

    pub fn count(self: *const DecompressionCache) usize {
        return self.map.count();
    }

    fn pushToHead(self: *DecompressionCache, node: *Node) void {
        node.prev = null;
        node.next = self.head;
        if (self.head) |h| {
            h.prev = node;
        } else {
            self.tail = node;
        }
        self.head = node;
    }

    fn removeNode(self: *DecompressionCache, node: *Node) void {
        if (node.prev) |p| {
            p.next = node.next;
        } else {
            self.head = node.next;
        }
        if (node.next) |n| {
            n.prev = node.prev;
        } else {
            self.tail = node.prev;
        }
        node.prev = null;
        node.next = null;
    }

    fn moveToHead(self: *DecompressionCache, node: *Node) void {
        if (self.head == node) return;
        self.removeNode(node);
        self.pushToHead(node);
    }

    fn evictTail(self: *DecompressionCache) void {
        const last = self.tail orelse return;
        self.removeNode(last);
        _ = self.map.remove(last.key);
        self.current_bytes -= last.cost;
        last.body.deinit();
        self.allocator.destroy(last);
    }
};
