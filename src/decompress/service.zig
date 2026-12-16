const std = @import("std");
const posix = std.posix;
const encoding_mod = @import("encoding.zig");
pub const ContentCoding = encoding_mod.ContentCoding;
const decoder_mod = @import("decoder.zig");
pub const DecodedBody = decoder_mod.DecodedBody;
pub const DecodeLimits = decoder_mod.DecodeLimits;
pub const DecodeError = decoder_mod.DecodeError;
const cache_mod = @import("cache.zig");
pub const DecodeKey = cache_mod.DecodeKey;
pub const ExchangeId = cache_mod.ExchangeId;

pub const WakePipe = struct {
    read_fd: posix.fd_t = -1,
    write_fd: posix.fd_t = -1,

    pub fn init() !WakePipe {
        const fds = try posix.pipe2(.{ .NONBLOCK = true, .CLOEXEC = true });
        return .{
            .read_fd = fds[0],
            .write_fd = fds[1],
        };
    }

    pub fn notify(self: *const WakePipe) void {
        if (self.write_fd < 0) return;
        const b = [1]u8{1};
        _ = posix.write(self.write_fd, &b) catch {};
    }

    pub fn drain(self: *const WakePipe) void {
        if (self.read_fd < 0) return;
        var buf: [64]u8 = undefined;
        while (true) {
            const n = posix.read(self.read_fd, &buf) catch |err| switch (err) {
                error.WouldBlock => break,
                else => break,
            };
            if (n == 0) break;
        }
    }

    pub fn deinit(self: *WakePipe) void {
        if (self.read_fd >= 0) {
            posix.close(self.read_fd);
            self.read_fd = -1;
        }
        if (self.write_fd >= 0) {
            posix.close(self.write_fd);
            self.write_fd = -1;
        }
    }
};

pub const DecodeRequest = struct {
    key: DecodeKey,
    generation: u64,
    body: []u8,
    codings: []ContentCoding,
    limits: DecodeLimits,

    pub fn deinit(self: *DecodeRequest, allocator: std.mem.Allocator) void {
        allocator.free(self.body);
        allocator.free(self.codings);
        self.* = undefined;
    }
};

pub const DecodeResult = struct {
    key: DecodeKey,
    generation: u64,
    result: DecodeError!DecodedBody,

    pub fn deinit(self: *DecodeResult) void {
        if (self.result) |*body| {
            body.deinit();
        } else |_| {}
        self.* = undefined;
    }
};

pub const RequestQueue = struct {
    slots: [8]DecodeRequest = undefined,
    head: usize = 0,
    count: usize = 0,

    pub fn push(self: *RequestQueue, req: DecodeRequest) bool {
        if (self.count >= 8) return false;
        const tail = (self.head + self.count) % 8;
        self.slots[tail] = req;
        self.count += 1;
        return true;
    }

    pub fn pop(self: *RequestQueue) ?DecodeRequest {
        if (self.count == 0) return null;
        const req = self.slots[self.head];
        self.head = (self.head + 1) % 8;
        self.count -= 1;
        return req;
    }
};

pub const CompletionRing = struct {
    slots: [8]DecodeResult = undefined,
    write_index: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    read_index: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),

    pub fn push(self: *CompletionRing, res: DecodeResult, wake_pipe: ?*const WakePipe) void {
        const write = self.write_index.load(.monotonic);
        var read = self.read_index.load(.acquire);

        while (write - read >= 8) {
            for (0..64) |_| {
                std.atomic.spinLoopHint();
            }
            std.time.sleep(100 * 1000); // 100 µs backpressure sleep
            read = self.read_index.load(.acquire);
        }

        self.slots[write & 7] = res;
        self.write_index.store(write + 1, .release);

        if (wake_pipe) |wp| {
            wp.notify();
        }
    }

    pub fn pop(self: *CompletionRing) ?DecodeResult {
        const write = self.write_index.load(.acquire);
        const read = self.read_index.load(.monotonic);

        if (read == write) return null;

        const res = self.slots[read & 7];
        self.read_index.store(read + 1, .release);
        return res;
    }

    pub fn isEmpty(self: *const CompletionRing) bool {
        const write = self.write_index.load(.acquire);
        const read = self.read_index.load(.acquire);
        return read == write;
    }
};

pub const DecompressionService = struct {
    allocator: std.mem.Allocator,
    thread: std.Thread,
    mutex: std.Thread.Mutex = .{},
    cond: std.Thread.Condition = .{},
    request_queue: RequestQueue = .{},
    completion_ring: CompletionRing = .{},
    wake_pipe: WakePipe,
    stop: bool = false,
    cancelled_up_to_generation: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    current_worker_gen: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    next_generation_counter: u64 = 1,

    pub fn init(allocator: std.mem.Allocator) !*DecompressionService {
        const self = try allocator.create(DecompressionService);
        errdefer allocator.destroy(self);

        const wp = try WakePipe.init();

        self.* = .{
            .allocator = allocator,
            .thread = undefined,
            .wake_pipe = wp,
            .stop = false,
        };

        self.thread = try std.Thread.spawn(.{}, workerLoop, .{self});
        return self;
    }

    pub fn shutdown(self: *DecompressionService) void {
        self.mutex.lock();
        self.stop = true;
        self.cond.broadcast();
        self.mutex.unlock();

        self.thread.join();

        // Drain request queue
        while (self.request_queue.pop()) |req| {
            var r = req;
            r.deinit(self.allocator);
        }

        // Drain completion ring
        while (self.completion_ring.pop()) |res| {
            var r = res;
            r.deinit();
        }

        self.wake_pipe.deinit();
        self.allocator.destroy(self);
    }

    pub fn nextGeneration(self: *DecompressionService) u64 {
        const gen = self.next_generation_counter;
        self.next_generation_counter += 1;
        return gen;
    }

    pub fn cancel(self: *DecompressionService, generation: u64) void {
        var cur = self.cancelled_up_to_generation.load(.monotonic);
        while (generation > cur) {
            cur = self.cancelled_up_to_generation.cmpxchgWeak(cur, generation, .release, .monotonic) orelse break;
        }
    }

    pub fn isGenerationStale(self: *const DecompressionService, generation: u64) bool {
        const cancelled_floor = self.cancelled_up_to_generation.load(.acquire);
        return generation <= cancelled_floor;
    }

    pub fn submit(
        self: *DecompressionService,
        key: DecodeKey,
        generation: u64,
        body: []const u8,
        codings: []const ContentCoding,
        limits: DecodeLimits,
    ) DecodeError!void {
        self.mutex.lock();
        defer self.mutex.unlock();

        if (self.request_queue.count >= 8) {
            return error.QueueFull;
        }

        const body_copy = try self.allocator.dupe(u8, body);
        errdefer self.allocator.free(body_copy);

        const codings_copy = try self.allocator.dupe(ContentCoding, codings);
        errdefer self.allocator.free(codings_copy);

        const req = DecodeRequest{
            .key = key,
            .generation = generation,
            .body = body_copy,
            .codings = codings_copy,
            .limits = limits,
        };

        _ = self.request_queue.push(req);
        self.cond.signal();
    }

    pub fn pollCompletion(self: *DecompressionService) ?DecodeResult {
        while (self.completion_ring.pop()) |res| {
            if (self.isGenerationStale(res.generation)) {
                var stale_res = res;
                stale_res.deinit();
                continue;
            }
            return res;
        }
        return null;
    }

    fn checkCancelled(ctx_ptr: ?*const anyopaque) bool {
        if (ctx_ptr) |ptr| {
            const svc: *const DecompressionService = @ptrCast(@alignCast(ptr));
            const gen = svc.current_worker_gen.load(.acquire);
            return svc.isGenerationStale(gen);
        }
        return false;
    }

    fn workerLoop(self: *DecompressionService) void {
        while (true) {
            var req: DecodeRequest = undefined;
            {
                self.mutex.lock();
                defer self.mutex.unlock();

                while (self.request_queue.count == 0 and !self.stop) {
                    self.cond.wait(&self.mutex);
                }

                if (self.stop and self.request_queue.count == 0) {
                    return;
                }

                req = self.request_queue.pop().?;
            }

            self.current_worker_gen.store(req.generation, .release);

            if (self.isGenerationStale(req.generation)) {
                req.deinit(self.allocator);
                continue;
            }

            // Perform decompression pipeline outside of lock
            var decoded = decoder_mod.decodePipeline(
                self.allocator,
                req.body,
                req.codings,
                req.limits,
                checkCancelled,
                self,
            );

            const key = req.key;
            const generation = req.generation;

            // Free the input request body and codings
            req.deinit(self.allocator);

            if (self.isGenerationStale(generation)) {
                if (decoded) |*b| {
                    b.deinit();
                } else |_| {}
                continue;
            }

            const result = DecodeResult{
                .key = key,
                .generation = generation,
                .result = decoded,
            };

            self.completion_ring.push(result, &self.wake_pipe);
        }
    }
};
