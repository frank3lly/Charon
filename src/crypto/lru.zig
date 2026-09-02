const std = @import("std");

/// Thread-safe generic LRU (Least Recently Used) cache with O(1) lookup and eviction.
/// Uses std.StringHashMap for fast key lookup and std.DoublyLinkedList for ordering.
pub fn LruCache(comptime K: type, comptime V: type) type {
    return struct {
        pub const Node = std.DoublyLinkedList(Entry).Node;
        pub const Entry = struct {
            key: K,
            value: V,
        };
        pub const OnEvictFn = *const fn (allocator: std.mem.Allocator, entry: Entry) void;

        allocator: std.mem.Allocator,
        capacity: usize,
        map: std.StringHashMap(*Node),
        list: std.DoublyLinkedList(Entry),
        lock: std.Thread.RwLock,
        on_evict: ?OnEvictFn,

        const Self = @This();

        pub fn init(allocator: std.mem.Allocator, capacity: usize) Self {
            return .{
                .allocator = allocator,
                .capacity = capacity,
                .map = std.StringHashMap(*Node).init(allocator),
                .list = .{},
                .lock = .{},
                .on_evict = null,
            };
        }

        pub fn deinit(self: *Self) void {
            self.lock.lock();
            defer self.lock.unlock();

            var it = self.list.first;
            while (it) |node| {
                const next = node.next;
                if (self.on_evict) |evict| {
                    evict(self.allocator, node.data);
                }
                self.allocator.destroy(node);
                it = next;
            }
            self.list.first = null;
            self.list.last = null;
            self.list.len = 0;
            self.map.deinit();
        }

        /// Retrieves a value by key, moving the accessed entry to the front (MRU).
        /// Acquires an exclusive lock to safely mutate linked list ordering.
        pub fn get(self: *Self, key: K) ?V {
            self.lock.lock();
            defer self.lock.unlock();

            if (self.map.get(key)) |node| {
                self.list.remove(node);
                self.list.prepend(node);
                return node.data.value;
            }
            return null;
        }

        /// Inspects a value without updating its LRU position (shared read lock).
        pub fn peek(self: *Self, key: K) ?V {
            self.lock.lockShared();
            defer self.lock.unlockShared();

            if (self.map.get(key)) |node| {
                return node.data.value;
            }
            return null;
        }

        /// Inserts or updates a key-value pair.
        /// If the key already exists, updates value and moves entry to front.
        /// If adding a new key exceeds capacity, evicts the tail entry (LRU).
        pub fn put(self: *Self, key: K, value: V) !void {
            self.lock.lock();
            defer self.lock.unlock();

            if (self.map.get(key)) |node| {
                if (self.on_evict) |evict| {
                    evict(self.allocator, node.data);
                }
                node.data = .{ .key = key, .value = value };
                self.list.remove(node);
                self.list.prepend(node);
                return;
            }

            // Evict LRU tail if at capacity
            if (self.capacity > 0 and self.map.count() >= self.capacity) {
                if (self.list.pop()) |tail_node| {
                    _ = self.map.remove(tail_node.data.key);
                    if (self.on_evict) |evict| {
                        evict(self.allocator, tail_node.data);
                    }
                    self.allocator.destroy(tail_node);
                }
            }

            const new_node = try self.allocator.create(Node);
            errdefer self.allocator.destroy(new_node);

            new_node.* = .{
                .data = .{ .key = key, .value = value },
            };

            try self.map.put(key, new_node);
            self.list.prepend(new_node);
        }

        /// Removes an entry by key if it exists.
        pub fn remove(self: *Self, key: K) ?V {
            self.lock.lock();
            defer self.lock.unlock();

            if (self.map.fetchRemove(key)) |kv| {
                const node = kv.value;
                self.list.remove(node);
                const val = node.data.value;
                if (self.on_evict) |evict| {
                    evict(self.allocator, node.data);
                }
                self.allocator.destroy(node);
                return val;
            }
            return null;
        }

        /// Returns the current number of entries stored in the cache.
        pub fn count(self: *Self) usize {
            self.lock.lockShared();
            defer self.lock.unlockShared();
            return self.map.count();
        }
    };
}
