const std = @import("std");
const posix = std.posix;
const Charon = @import("Charon");

// Spec 410: measured performance gates, emitted as one-line JSON plus a
// human table. Machine-readable first: the last line of stdout is a single
// JSON object consumed by tools/bench_report.zig.
//
// Review fixes applied (vs the first draft):
//   - the proxy is pumped inside the client's wait loop, so end-to-end
//     latency can actually be measured (the old structure deadlocked);
//   - the fixture thread is poll-based and stoppable, so join() always
//     returns instead of hanging forever on error paths;
//   - the client request targets the fixture's real port (it used to ask
//     the proxy for upstream port 80, where nothing listens);
//   - CA generation and CA-load startup are measured separately, matching
//     the "excluding first-run CA generation" contract;
//   - EOF before a complete response is an error, not a fast "success";
//   - one shared fixture_response constant instead of hand-typed copies;
//   - portable temp-dir naming (no std.os.linux.getpid);
//   - RSS metrics are named as what they are: bench-process RSS trend lines.

const fixture_request_fmt = "GET http://127.0.0.1:{d}/ HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n";
// The body must be exactly Content-Length bytes: the proxy's parser
// completes at the declared length and drops trailing bytes, so an
// inconsistent fixture would always fail the EOF completeness check.
const fixture_response = "HTTP/1.1 200 OK\r\n" ++
    "Content-Type: text/plain\r\n" ++
    "Content-Length: 13\r\n" ++
    "Connection: close\r\n" ++
    "\r\n" ++
    "Hello, Charon";

const Metrics = struct {
    first_run_ca_gen_ms: f64 = 0,
    startup_to_accept_ms: f64 = 0,
    first_frame_ms: f64 = 0,
    bench_rss_idle_kb: f64 = 0,
    bench_rss_10k_kb: f64 = 0,
    proxy_p50_ms: f64 = 0,
    proxy_p95_ms: f64 = 0,
    proxy_p99_ms: f64 = 0,
    proxy_req_per_s: f64 = 0,
    render_frames_per_s: f64 = 0,
    fuzzer_jobs_per_s: f64 = 0,
};

fn readRssKb() f64 {
    var buf: [4096]u8 = undefined;
    const fd = posix.open("/proc/self/status", .{ .ACCMODE = .RDONLY }, 0) catch return -1;
    defer posix.close(fd);
    const n = posix.read(fd, &buf) catch return -1;
    const text = buf[0..n];
    const line = std.mem.indexOf(u8, text, "VmRSS:") orelse return -1;
    const rest = text[line + "VmRSS:".len ..];
    const end = std.mem.indexOfScalar(u8, rest, '\n') orelse rest.len;
    const trimmed = std.mem.trim(u8, rest[0..end], " \t");
    // Format: "123456 kB"
    const space = std.mem.indexOfScalar(u8, trimmed, ' ') orelse return -1;
    const kb_int = std.fmt.parseInt(u64, trimmed[0..space], 10) catch return -1;
    return @floatFromInt(kb_int);
}

/// Loopback HTTP upstream in its own thread. The accept loop is poll-based
/// and checks `stop` every 100 ms, so the thread is always joinable; a
/// blocking accept here would hang the bench forever on any early exit.
/// Per-connection serving is blocking, which is safe because the proxy
/// either writes the request or closes the socket on every path.
const FixtureServer = struct {
    port: u16,
    expected_conns: u32,
    served: std.atomic.Value(u32),
    stop: std.atomic.Value(bool),

    fn run(self: *FixtureServer) void {
        const addr = std.net.Address.parseIp4("127.0.0.1", self.port) catch return;
        const fd = posix.socket(posix.AF.INET, posix.SOCK.STREAM | posix.SOCK.NONBLOCK, 0) catch return;
        defer posix.close(fd);
        posix.setsockopt(fd, posix.SOL.SOCKET, posix.SO.REUSEADDR, &std.mem.toBytes(@as(c_int, 1))) catch {};
        posix.bind(fd, &addr.any, addr.getOsSockLen()) catch return;
        posix.listen(fd, 64) catch return;

        var served: u32 = 0;
        while (served < self.expected_conns and !self.stop.load(.acquire)) {
            var fds = [_]posix.pollfd{.{ .fd = fd, .events = posix.POLL.IN, .revents = 0 }};
            const ready = posix.poll(&fds, 100) catch break;
            if (ready == 0) continue;

            const conn_fd = posix.accept(fd, null, null, 0) catch |err| switch (err) {
                error.WouldBlock => continue,
                else => return,
            };

            var req_buf: [4096]u8 = undefined;
            var got: usize = 0;
            while (got < req_buf.len) {
                const n = posix.read(conn_fd, req_buf[got..]) catch break;
                if (n == 0) break;
                got += n;
                if (std.mem.indexOf(u8, req_buf[0..got], "\r\n\r\n") != null) break;
            }
            _ = posix.write(conn_fd, fixture_response) catch {};
            posix.close(conn_fd);
            served += 1;
            _ = self.served.fetchAdd(1, .monotonic);
        }
    }
};

/// Everything the proxy pump needs; processConnection mirrors main.zig's loop.
const ProxyContext = struct {
    listener: *Charon.net.TcpListener,
    ring: *Charon.event.RingBuffer(1024),
    store: *Charon.session.SessionStore,
    intercept: *Charon.intercept.InterceptController,
    scope: *Charon.scope.Scope,
};

fn pumpProxy(ctx: *const ProxyContext) !void {
    _ = try ctx.listener.tick(1);
    for (ctx.listener.connections) |*conn| {
        Charon.proxy.processConnection(ctx.listener, conn, ctx.ring, ctx.store, ctx.intercept, ctx.scope, null, null);
    }
}

/// One end-to-end exchange: connect (nonblocking, EINPROGRESS tolerated),
/// send, pump the proxy until the response arrives. The proxy is driven
/// inside the wait loop — that is the whole point of the measurement.
fn proxyRoundTrip(
    ctx: *const ProxyContext,
    proxy_addr: std.net.Address,
    upstream_port: u16,
    latencies: []f64,
    idx: usize,
) !void {
    const start = std.time.nanoTimestamp();
    const deadline = start + 2 * std.time.ns_per_s;

    const client_fd = try posix.socket(posix.AF.INET, posix.SOCK.STREAM | posix.SOCK.NONBLOCK, 0);
    defer posix.close(client_fd);
    posix.connect(client_fd, &proxy_addr.any, proxy_addr.getOsSockLen()) catch |err| switch (err) {
        // EINPROGRESS on a nonblocking socket: the pump loop retries the
        // write until the connection completes.
        error.WouldBlock => {},
        else => return err,
    };

    var req_buf: [256]u8 = undefined;
    const request = try std.fmt.bufPrint(&req_buf, fixture_request_fmt, .{upstream_port});


    var resp_buf: [512]u8 = undefined;
    var sent: usize = 0;
    var received: usize = 0;
    while (true) {
        if (std.time.nanoTimestamp() > deadline) return error.BenchTimeout;
        try pumpProxy(ctx);

        if (sent < request.len) {
            sent += posix.write(client_fd, request[sent..]) catch |err| switch (err) {
                error.WouldBlock => 0,
                else => return err,
            };
        }
        if (received < fixture_response.len) {
            // WouldBlock means "no data yet — pump and retry"; only a true
            // read(2) return of 0 is EOF. Conflating the two (the first
            // draft mapped WouldBlock to 0) made every round trip fail
            // immediately on a perfectly healthy connection.
            const n_opt: ?usize = posix.read(client_fd, resp_buf[received..]) catch |err| switch (err) {
                error.WouldBlock => null,
                else => return err,
            };
            if (n_opt) |n| {
                if (n == 0) {
                    // The proxy closes after forwarding. EOF before the full
                    // response means the exchange failed — never a fast win.
                    if (received < fixture_response.len) return error.BenchIncompleteResponse;
                    break;
                }
                received += n;
            }
        }
        if (received >= fixture_response.len) break;
    }

    const elapsed_ns = std.time.nanoTimestamp() - start;
    latencies[idx] = @as(f64, @floatFromInt(elapsed_ns)) / 1_000_000.0;
}

pub fn main() !void {
    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    const stdout = std.io.getStdOut().writer();
    var m = Metrics{};

    try stdout.print("\n=== Charon Stage-400 Performance Baseline ===\n\n", .{});

    // [1] First-run CA generation, measured explicitly and separately from
    // startup (Spec 311: interactive targets exclude it, so it needs its own
    // number instead of being silently folded in).
    {
        var tmp_dir_buf: [64]u8 = undefined;
        const ts: u64 = @truncate(@as(u128, @bitCast(std.time.nanoTimestamp())));
        const tmp_dir = try std.fmt.bufPrint(&tmp_dir_buf, "/tmp/charon-bench-ca-{d}", .{ts});
        std.fs.cwd().deleteTree(tmp_dir) catch {};
        try std.fs.cwd().makePath(tmp_dir);

        const gen_start = std.time.nanoTimestamp();
        {
            var gen_ca = try Charon.crypto.RootCa.initWithConfig(allocator, .{
                .dir_path = tmp_dir,
                .print_instructions = false,
            });
            gen_ca.deinit(allocator);
        }
        m.first_run_ca_gen_ms = @as(f64, @floatFromInt(std.time.nanoTimestamp() - gen_start)) / 1_000_000.0;
        try stdout.print("  [1] First-run CA generation:        {d:.2} ms (one-time cost, excluded from startup)\n", .{m.first_run_ca_gen_ms});

        // [2] Startup to accepting with an existing CA: the repeat-visitor
        // path the PRD's < 100 ms target is actually about.
        const start = std.time.nanoTimestamp();
        var root_ca = try Charon.crypto.RootCa.initWithConfig(allocator, .{
            .dir_path = tmp_dir,
            .print_instructions = false,
        });
        defer root_ca.deinit(allocator);

        var listener = try Charon.net.TcpListener.init(allocator, .{
            .bind_address = "127.0.0.1",
            .port = 0,
            .max_connections = 64,
        });
        defer listener.deinit();
        try listener.start();
        defer listener.stop();
        _ = try listener.tick(1);
        const elapsed_ns = std.time.nanoTimestamp() - start;
        m.startup_to_accept_ms = @as(f64, @floatFromInt(elapsed_ns)) / 1_000_000.0;

        std.fs.cwd().deleteTree(tmp_dir) catch {};
        try stdout.print("  [2] Startup to accepting (CA load):{d:.2} ms (PRD target < 100 ms)\n", .{m.startup_to_accept_ms});
    }

    // [3] First rendered frame.
    {
        const start = std.time.nanoTimestamp();
        var app = try Charon.tui.App.init(allocator, 0);
        defer app.deinit();
        var frame_buf: [131072]u8 = undefined;
        var fbs = std.io.fixedBufferStream(&frame_buf);
        try app.renderFrame(fbs.writer());
        const elapsed_ns = std.time.nanoTimestamp() - start;
        m.first_frame_ms = @as(f64, @floatFromInt(elapsed_ns)) / 1_000_000.0;
        try stdout.print("  [3] First frame compose:            {d:.2} ms\n", .{m.first_frame_ms});
    }

    // [4/5] Bench-process RSS trend lines. These are NOT the PRD app-RSS
    // numbers; they exist to catch allocation regressions between runs.
    {
        var store = try Charon.session.SessionStore.init(allocator, .{
            .capacity = 10_000,
            .max_request_bytes = 1024,
            .max_response_bytes = 1024,
        });
        defer store.deinit();

        const idle_kb = readRssKb();
        m.bench_rss_idle_kb = idle_kb;

        var i: u64 = 0;
        const body = "GET / HTTP/1.1\r\nHost: bench.local\r\n\r\n";
        while (i < 10_000) : (i += 1) {
            _ = store.insertRequest(i, i, .http, "bench.local", 80, body) catch break;
            store.complete(i, "HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n", 200, 0, std.time.nanoTimestamp()) catch break;
        }
        m.bench_rss_10k_kb = readRssKb();
        try stdout.print("  [4] Bench RSS idle / 10k exchanges:{d:.0} kB / {d:.0} kB (process RSS trend)\n", .{ idle_kb, m.bench_rss_10k_kb });
    }

    // [6/7] End-to-end proxy latency and throughput against a loopback
    // fixture, one connection per request (the browser-cold path).
    {
        const N: usize = 200;
        var fixture = FixtureServer{
            .port = 0,
            .expected_conns = N,
            .served = std.atomic.Value(u32).init(0),
            .stop = std.atomic.Value(bool).init(false),
        };

        // Reserve the fixture port with a probe socket.
        {
            const probe = try posix.socket(posix.AF.INET, posix.SOCK.STREAM, 0);
            defer posix.close(probe);
            var addr = try std.net.Address.parseIp4("127.0.0.1", 0);
            try posix.bind(probe, &addr.any, addr.getOsSockLen());
            var len: posix.socklen_t = @sizeOf(std.net.Address);
            try posix.getsockname(probe, &addr.any, &len);
            fixture.port = addr.getPort();
        }

        var fixture_thread = try std.Thread.spawn(.{}, FixtureServer.run, .{&fixture});

        var ring = try Charon.event.RingBuffer(1024).init(allocator);
        defer ring.deinit();

        var listener = try Charon.net.TcpListener.init(allocator, .{
            .bind_address = "127.0.0.1",
            .port = 0,
            .max_connections = 128,
        });
        defer listener.deinit();
        try listener.start();
        defer listener.stop();
        const proxy_addr = try listener.getListenAddress();

        var store = try Charon.session.SessionStore.init(allocator, .{
            .capacity = 4096,
            .max_request_bytes = 4096,
            .max_response_bytes = 4096,
        });
        defer store.deinit();
        var intercept = try Charon.intercept.InterceptController.init(allocator, .{ .enabled = false });
        defer intercept.deinit();
        var app_scope = Charon.scope.Scope.init(allocator);
        defer app_scope.deinit();

        const ctx = ProxyContext{
            .listener = &listener,
            .ring = ring,
            .store = &store,
            .intercept = &intercept,
            .scope = &app_scope,
        };

        var latencies: [N]f64 = undefined;
        const throughput_start = std.time.nanoTimestamp();

        var i: usize = 0;
        while (i < N) : (i += 1) {
            try proxyRoundTrip(&ctx, proxy_addr, fixture.port, &latencies, i);
        }
        const elapsed_ns = std.time.nanoTimestamp() - throughput_start;
        const elapsed_s = @as(f64, @floatFromInt(elapsed_ns)) / 1_000_000_000.0;
        m.proxy_req_per_s = @as(f64, @floatFromInt(N)) / @max(elapsed_s, 0.0001);

        // The fixture thread is always stoppable: flip the flag, then join.
        fixture.stop.store(true, .release);
        fixture_thread.join();

        std.mem.sort(f64, &latencies, {}, std.sort.asc(f64));
        m.proxy_p50_ms = latencies[N / 2];
        m.proxy_p95_ms = latencies[(N * 95) / 100];
        m.proxy_p99_ms = latencies[(N * 99) / 100];

        try stdout.print("  [5] Proxy latency p50/p95/p99:      {d:.2} / {d:.2} / {d:.2} ms (PRD target < 1 ms p50)\n", .{ m.proxy_p50_ms, m.proxy_p95_ms, m.proxy_p99_ms });
        try stdout.print("  [6] Proxy throughput:              {d:.0} req/s (PRD aspirational >= 10k req/s)\n", .{m.proxy_req_per_s});
    }

    // [8] Frame compose throughput (populated history).
    {
        var app = try Charon.tui.App.init(allocator, 0);
        defer app.deinit();
        var ev = Charon.event.Event.init();
        ev.id = 1;
        ev.setMethod("GET");
        ev.setHost("bench.local");
        ev.setPath("/index.html");
        ev.status = 200;
        try app.upsertEvent(ev);

        var frame_buf: [131072]u8 = undefined;
        var fbs = std.io.fixedBufferStream(&frame_buf);
        try app.renderFrame(fbs.writer());

        const frames: usize = 300;
        const start = std.time.nanoTimestamp();
        var f: usize = 0;
        while (f < frames) : (f += 1) {
            fbs.reset();
            try app.renderFrame(fbs.writer());
        }
        const elapsed_s = @as(f64, @floatFromInt(std.time.nanoTimestamp() - start)) / 1_000_000_000.0;
        m.render_frames_per_s = @as(f64, @floatFromInt(frames)) / @max(elapsed_s, 0.0001);
        try stdout.print("  [7] Frame compose rate:             {d:.0} frames/s\n", .{m.render_frames_per_s});
    }

    // [9] Fuzzer scheduler synthetic jobs/s (parity with the Stage 300 gate).
    {
        const total_jobs: u64 = 20_000;
        const start = std.time.nanoTimestamp();
        var queue = try Charon.fuzzer.JobQueue.init(allocator, 1);
        defer queue.deinit();
        const cancel = std.atomic.Value(bool).init(false);
        var count: u64 = 0;
        while (count < total_jobs) : (count += 1) {
            try queue.push(.{ .fuzz = count }, &cancel);
            const job = queue.pop(&cancel) orelse return error.SchedulerDroppedJob;
            std.mem.doNotOptimizeAway(job);
        }
        const elapsed_s = @as(f64, @floatFromInt(std.time.nanoTimestamp() - start)) / 1_000_000_000.0;
        m.fuzzer_jobs_per_s = @as(f64, @floatFromInt(total_jobs)) / @max(elapsed_s, 0.0001);
        try stdout.print("  [8] Fuzzer scheduler:               {d:.0} jobs/s (gate >= 5,000)\n", .{m.fuzzer_jobs_per_s});
    }

    // Machine-readable single-line object (last line).
    try stdout.print("{{\"first_run_ca_gen_ms\":{d:.3},\"startup_to_accept_ms\":{d:.3},\"first_frame_ms\":{d:.3},\"bench_rss_idle_kb\":{d:.1},\"bench_rss_10k_kb\":{d:.1},\"proxy_p50_ms\":{d:.3},\"proxy_p95_ms\":{d:.3},\"proxy_p99_ms\":{d:.3},\"proxy_req_per_s\":{d:.1},\"render_frames_per_s\":{d:.1},\"fuzzer_jobs_per_s\":{d:.1}}}\n", .{
        m.first_run_ca_gen_ms,
        m.startup_to_accept_ms,
        m.first_frame_ms,
        m.bench_rss_idle_kb,
        m.bench_rss_10k_kb,
        m.proxy_p50_ms,
        m.proxy_p95_ms,
        m.proxy_p99_ms,
        m.proxy_req_per_s,
        m.render_frames_per_s,
        m.fuzzer_jobs_per_s,
    });
}
