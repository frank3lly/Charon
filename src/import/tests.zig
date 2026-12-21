const std = @import("std");
const curl_mod = @import("curl.zig");
const url_mod = @import("url.zig");

test "import url: http/https hosts, ports, IPv6 and default paths" {
    const allocator = std.testing.allocator;
    var a1 = try url_mod.parse(allocator, "https://Example.com/path?q=1#frag");
    defer a1.deinit(allocator);
    try std.testing.expectEqual(@import("../http/owned_request.zig").Scheme.https, a1.scheme);
    try std.testing.expectEqualStrings("Example.com", a1.host);
    try std.testing.expectEqual(@as(u16, 443), a1.port);
    try std.testing.expectEqualStrings("/path?q=1", a1.path);

    var a2 = try url_mod.parse(allocator, "http://127.0.0.1:8080");
    defer a2.deinit(allocator);
    try std.testing.expectEqual(@as(u16, 8080), a2.port);
    try std.testing.expectEqualStrings("/", a2.path);

    var a3 = try url_mod.parse(allocator, "http://[::1]:8080/x");
    defer a3.deinit(allocator);
    try std.testing.expectEqualStrings("::1", a3.host);
    try std.testing.expectEqual(@as(u16, 8080), a3.port);

    try std.testing.expectError(error.UnsupportedScheme, url_mod.parse(allocator, "ftp://example.com/"));
    try std.testing.expectError(error.InvalidUrl, url_mod.parse(allocator, "http://"));
}

test "import curl: GET, headers, URL scheme/port and defaults" {
    const allocator = std.testing.allocator;
    var diag: [256]u8 = undefined;
    var req = try curl_mod.parse(allocator, "curl https://example.com/api?x=1", &diag);
    defer req.deinit(allocator);
    try std.testing.expectEqual(@import("../http/owned_request.zig").Scheme.https, req.scheme);
    try std.testing.expectEqual(@as(u16, 443), req.port);
    try std.testing.expectEqualStrings("GET /api?x=1 HTTP/1.1\r\nHost: example.com\r\n\r\n", req.raw);
    try std.testing.expect(req.upstream_verify);
    try std.testing.expect(!req.follow_redirects);
}

test "import curl: POST data, headers, cookies, auth, duplicate -H last wins" {
    const allocator = std.testing.allocator;
    var diag: [256]u8 = undefined;
    const cmd = "curl -X POST 'http://example.com:8080/submit?q=1' -H 'X-Test: one' -H 'X-Test: two' -H 'Content-Type: application/json' -b 'sid=abc; theme=dark' -u 'user:pass' --data-raw '{\"a\":\"b c\"}' -k -L --compressed";
    var req = try curl_mod.parse(allocator, cmd, &diag);
    defer req.deinit(allocator);
    try std.testing.expectEqual(@import("../http/owned_request.zig").Scheme.http, req.scheme);
    try std.testing.expectEqual(@as(u16, 8080), req.port);
    try std.testing.expect(!req.upstream_verify);
    try std.testing.expect(req.follow_redirects);
    try std.testing.expect(req.compressed_ignored);
    // Duplicate X-Test header: last wins, only one occurrence.
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, req.raw, "X-Test:"));
    try std.testing.expect(std.mem.indexOf(u8, req.raw, "X-Test: two\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, req.raw, "X-Test: one") == null);
    try std.testing.expect(std.mem.indexOf(u8, req.raw, "Content-Type: application/json\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, req.raw, "Cookie: sid=abc; theme=dark\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, req.raw, "Authorization: Basic dXNlcjpwYXNz\r\n") != null);
    try std.testing.expect(std.mem.endsWith(u8, req.raw, "\r\n\r\n{\"a\":\"b c\"}"));

    // Default POST + form Content-Type for -d; multiple -d joined with '&'.
    var req2 = try curl_mod.parse(allocator, "curl http://example.com/x -d a=1 -d b=2", &diag);
    defer req2.deinit(allocator);
    try std.testing.expect(std.mem.startsWith(u8, req2.raw, "POST /x HTTP/1.1\r\n"));
    try std.testing.expect(std.mem.indexOf(u8, req2.raw, "Content-Type: application/x-www-form-urlencoded\r\n") != null);
    try std.testing.expect(std.mem.endsWith(u8, req2.raw, "\r\n\r\na=1&b=2"));
}

test "import curl: unsupported flags and malformed commands name the flag" {
    const allocator = std.testing.allocator;
    var diag: [256]u8 = undefined;
    try std.testing.expectError(error.InvalidCurl, curl_mod.parse(allocator, "curl --bogus http://example.com/", &diag));
    try std.testing.expect(std.mem.indexOf(u8, std.mem.sliceTo(&diag, 0), "--bogus") != null);
    try std.testing.expectError(error.InvalidCurl, curl_mod.parse(allocator, "curl -sS http://example.com/", &diag));
    try std.testing.expect(std.mem.indexOf(u8, std.mem.sliceTo(&diag, 0), "-sS") != null);
    try std.testing.expectError(error.InvalidCurl, curl_mod.parse(allocator, "curl", &diag));
    try std.testing.expect(std.mem.indexOf(u8, std.mem.sliceTo(&diag, 0), "URL") != null);
    try std.testing.expectError(error.InvalidCurl, curl_mod.parse(allocator, "curl -H 'badheader' http://example.com/", &diag));
}

const har_mod = @import("har.zig");
const exchange_mod = @import("../session/exchange.zig");
const SessionStore = @import("../session/store.zig").SessionStore;

fn writeTempFile(allocator: std.mem.Allocator, name: []const u8, content: []const u8) ![]u8 {
    const path = try std.fmt.allocPrint(allocator, "/tmp/opencode/{s}-{d}-{d}.har", .{ name, std.posix.system.getpid(), std.time.nanoTimestamp() });
    errdefer allocator.free(path);
    var f = try std.fs.cwd().createFile(path, .{ .truncate = true });
    defer f.close();
    try f.writeAll(content);
    return path;
}

test "import har: parsing, timestamp ordering, malformed entry skip, origin and commit" {
    const allocator = std.testing.allocator;
    const json =
        \\{"log":{"version":"1.2","entries":[
        \\{"startedDateTime":"2024-01-02T03:04:05.000Z","time":12.5,
        \\ "request":{"method":"GET","url":"http://example.com/a?x=1","httpVersion":"HTTP/1.1",
        \\  "headers":[{"name":"Host","value":"example.com"},{"name":"Accept","value":"*/*"}]},
        \\ "response":{"status":200,"statusText":"OK","httpVersion":"HTTP/1.1",
        \\  "headers":[{"name":"Content-Type","value":"text/plain"},{"name":"Content-Length","value":"999"}],
        \\  "content":{"mimeType":"text/plain","text":"hello"}}},
        \\{"startedDateTime":"2024-01-01T00:00:00Z","time":1.0,
        \\ "request":{"method":"POST","url":"https://secure.test:8443/p","httpVersion":"HTTP/1.1",
        \\  "headers":[{"name":"X-Test","value":"v"}],
        \\  "postData":{"mimeType":"application/x-www-form-urlencoded","text":"a=1&b=2"}},
        \\ "response":{"status":201,"statusText":"Created","httpVersion":"HTTP/1.1",
        \\  "headers":[],
        \\  "content":{"mimeType":"application/octet-stream","text":"aGVsbG8=","encoding":"base64"}}},
        \\{"startedDateTime":"not-a-date","request":{"method":"GET"},"response":null},
        \\{"startedDateTime":"2024-01-03T00:00:00Z","time":1,
        \\ "request":{"method":"GET","url":"ftp://bad.test/"},
        \\ "response":{"status":200,"statusText":"OK","headers":[],"content":{"text":"x"}}}
        \\]}}
    ;
    const path = try writeTempFile(allocator, "har-basic", json);
    defer allocator.free(path);
    defer std.fs.cwd().deleteFile(path) catch {};

    const limits = har_mod.HarLimits{ .max_request_bytes = 64 * 1024, .max_response_bytes = 64 * 1024 };
    var parsed = try har_mod.parseFile(allocator, path, limits);
    defer parsed.deinit();
    try std.testing.expectEqual(@as(usize, 2), parsed.entries.len);
    try std.testing.expectEqual(@as(usize, 2), parsed.skipped);
    try std.testing.expectEqual(@as(usize, 2), parsed.diagnostics.len);
    try std.testing.expect(!parsed.version_warning);

    // Sorted by HAR timestamp: secure.test (Jan 1) before example.com (Jan 2).
    const e0 = parsed.entries[0];
    try std.testing.expectEqual(@import("../http/owned_request.zig").Scheme.https, e0.scheme);
    try std.testing.expectEqualStrings("secure.test", e0.host);
    try std.testing.expectEqual(@as(u16, 8443), e0.port);
    try std.testing.expectEqual(@as(?u16, 201), e0.status);
    try std.testing.expectEqual(@as(u64, 5), e0.response_body_size);
    try std.testing.expect(std.mem.startsWith(u8, e0.request_raw, "POST /p HTTP/1.1\r\n"));
    try std.testing.expect(std.mem.indexOf(u8, e0.request_raw, "X-Test: v\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, e0.request_raw, "Content-Length: 7\r\n") != null);
    try std.testing.expect(std.mem.endsWith(u8, e0.request_raw, "\r\na=1&b=2"));
    try std.testing.expect(std.mem.indexOf(u8, e0.response_raw.?, "HTTP/1.1 201 Created\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, e0.response_raw.?, "Content-Length: 5\r\n") != null);
    try std.testing.expect(std.mem.endsWith(u8, e0.response_raw.?, "\r\n\r\nhello"));

    const e1 = parsed.entries[1];
    try std.testing.expectEqualStrings("example.com", e1.host);
    try std.testing.expectEqualStrings("/a?x=1", std.mem.sliceTo(e1.request_raw[std.mem.indexOfScalar(u8, e1.request_raw, ' ').? + 1 ..], ' '));
    try std.testing.expect(std.mem.indexOf(u8, e1.response_raw.?, "Content-Length: 5\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, e1.response_raw.?, "Content-Length: 999") == null);
    try std.testing.expect(std.mem.endsWith(u8, e1.response_raw.?, "\r\n\r\nhello"));

    // Commit into a fresh store through the normal exchange allocator.
    var store = try SessionStore.init(allocator, .{});
    defer store.deinit();
    var summary = try har_mod.commit(allocator, &store, &parsed);
    defer summary.deinit();
    try std.testing.expectEqual(@as(usize, 2), summary.imported);
    try std.testing.expectEqual(@as(usize, 2), summary.skipped);
    try std.testing.expectEqual(@as(usize, 2), summary.ids.len);
    try std.testing.expectEqual(@as(usize, 2), store.len);

    const rec0 = store.get(summary.ids[0]).?;
    try std.testing.expectEqual(exchange_mod.ExchangeOrigin.imported, rec0.origin);
    try std.testing.expectEqualStrings("secure.test", rec0.host);
    try std.testing.expectEqual(@as(?u16, 201), rec0.status);
    try std.testing.expect(std.mem.endsWith(u8, rec0.response_raw.?, "\r\n\r\nhello"));
    const rec1 = store.get(summary.ids[1]).?;
    try std.testing.expectEqual(exchange_mod.ExchangeOrigin.imported, rec1.origin);
    try std.testing.expectEqualStrings("example.com", rec1.host);
    try std.testing.expect(rec0.started_ns < rec1.started_ns);
}

test "import har: version 1.1 warns, invalid/unsupported/malformed abort cleanly" {
    const allocator = std.testing.allocator;
    const limits = har_mod.HarLimits{ .max_request_bytes = 4096, .max_response_bytes = 4096 };

    const p11 = try writeTempFile(allocator, "har-11", "{\"log\":{\"version\":\"1.1\",\"entries\":[]}}");
    defer allocator.free(p11);
    defer std.fs.cwd().deleteFile(p11) catch {};
    var parsed11 = try har_mod.parseFile(allocator, p11, limits);
    defer parsed11.deinit();
    try std.testing.expect(parsed11.version_warning);
    try std.testing.expectEqual(@as(usize, 0), parsed11.entries.len);

    const p20 = try writeTempFile(allocator, "har-20", "{\"log\":{\"version\":\"2.0\",\"entries\":[]}}");
    defer allocator.free(p20);
    defer std.fs.cwd().deleteFile(p20) catch {};
    try std.testing.expectError(error.UnsupportedHarVersion, har_mod.parseFile(allocator, p20, limits));

    const pbad = try writeTempFile(allocator, "har-bad", "{\"log\":{\"version\":\"1.2\",\"entries\":[");
    defer allocator.free(pbad);
    defer std.fs.cwd().deleteFile(pbad) catch {};
    try std.testing.expectError(error.InvalidJson, har_mod.parseFile(allocator, pbad, limits));

    const pnoentry = try writeTempFile(allocator, "har-noentry", "{\"log\":{\"version\":\"1.2\"}}");
    defer allocator.free(pnoentry);
    defer std.fs.cwd().deleteFile(pnoentry) catch {};
    try std.testing.expectError(error.InvalidHar, har_mod.parseFile(allocator, pnoentry, limits));

    try std.testing.expectEqualStrings("Malformed HAR JSON", har_mod.describeError(error.InvalidJson));
}

test "import har: oversized bodies truncate with a counter" {
    const allocator = std.testing.allocator;
    const json =
        \\{"log":{"version":"1.2","entries":[{"startedDateTime":"2024-01-01T00:00:00Z","time":1,
        \\"request":{"method":"POST","url":"http://example.com/up","headers":[],"postData":{"text":"0123456789abcdef"}},
        \\"response":{"status":200,"statusText":"OK","headers":[],"content":{"text":"ABCDEFGHIJ"}}}]}}
    ;
    const path = try writeTempFile(allocator, "har-trunc", json);
    defer allocator.free(path);
    defer std.fs.cwd().deleteFile(path) catch {};

    const limits = har_mod.HarLimits{ .max_request_bytes = 4, .max_response_bytes = 4 };
    var parsed = try har_mod.parseFile(allocator, path, limits);
    defer parsed.deinit();
    try std.testing.expectEqual(@as(usize, 1), parsed.entries.len);
    try std.testing.expect(parsed.entries[0].request_truncated);
    try std.testing.expect(parsed.entries[0].response_truncated);
    try std.testing.expectEqual(@as(u64, 4), parsed.entries[0].response_body_size);
    try std.testing.expect(std.mem.endsWith(u8, parsed.entries[0].request_raw, "\r\n\r\n0123"));
    try std.testing.expect(std.mem.endsWith(u8, parsed.entries[0].response_raw.?, "\r\n\r\nABCD"));

    var store = try SessionStore.init(allocator, .{});
    defer store.deinit();
    var summary = try har_mod.commit(allocator, &store, &parsed);
    defer summary.deinit();
    try std.testing.expect(summary.truncated >= 2);
}

test "import har: export -> import round-trip reproduces exchanges" {
    const allocator = std.testing.allocator;
    const export_mod = @import("../export/mod.zig");

    var store = try SessionStore.init(allocator, .{});
    defer store.deinit();
    const req_raw = "GET /round?q=1 HTTP/1.1\r\nHost: round.test\r\nX-A: 1\r\n\r\n";
    const resp_raw = "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: 7\r\n\r\npayload";
    const id = try store.reserveId();
    _ = try store.insertRequest(id, 1, .http, "round.test", 80, req_raw);
    try store.complete(id, resp_raw, 200, 7, std.time.nanoTimestamp());

    var snap = try export_mod.takeSnapshot(allocator, &store);
    defer snap.deinit();
    var buf = std.ArrayList(u8).init(allocator);
    defer buf.deinit();
    try @import("../export/har.zig").writeHar(&snap, buf.writer());

    const path = try writeTempFile(allocator, "har-roundtrip", buf.items);
    defer allocator.free(path);
    defer std.fs.cwd().deleteFile(path) catch {};

    const limits = har_mod.HarLimits{ .max_request_bytes = 64 * 1024, .max_response_bytes = 64 * 1024 };
    var parsed = try har_mod.parseFile(allocator, path, limits);
    defer parsed.deinit();
    try std.testing.expectEqual(@as(usize, 1), parsed.entries.len);
    try std.testing.expectEqual(@as(usize, 0), parsed.skipped);

    var store2 = try SessionStore.init(allocator, .{});
    defer store2.deinit();
    var summary = try har_mod.commit(allocator, &store2, &parsed);
    defer summary.deinit();
    try std.testing.expectEqual(@as(usize, 1), summary.imported);
    const rec = store2.get(summary.ids[0]).?;
    try std.testing.expectEqualStrings("round.test", rec.host);
    try std.testing.expectEqual(@as(?u16, 200), rec.status);
    try std.testing.expect(std.mem.indexOf(u8, rec.request_raw, "GET /round?q=1 HTTP/1.1\r\n") != null);
    try std.testing.expect(std.mem.endsWith(u8, rec.response_raw.?, "\r\n\r\npayload"));
    try std.testing.expectEqual(@as(u64, 7), rec.response_body_size);
}

const engine = @import("../tls/engine.zig");
const stream_mod = @import("../tls/stream.zig");
const ca_mod = @import("../crypto/ca.zig");
const forge_mod = @import("../crypto/forge.zig");
const RepeaterManager = @import("../repeater/manager.zig").RepeaterManager;

const TlsFixtureServer = struct {
    server_ctx: *anyopaque,
    listen_sock: std.posix.fd_t,
    stop: *std.atomic.Value(bool),
    done: *std.atomic.Value(bool),
    captured: []u8,
    captured_len: *std.atomic.Value(usize),

    fn run(self: *TlsFixtureServer) void {
        defer self.done.store(true, .release);
        var fd: std.posix.fd_t = -1;
        var waits: usize = 0;
        while (!self.stop.load(.acquire) and waits < 3000) : (waits += 1) {
            fd = std.posix.accept(self.listen_sock, null, null, 0) catch |err| switch (err) {
                error.WouldBlock => {
                    std.time.sleep(1 * std.time.ns_per_ms);
                    continue;
                },
                else => return,
            };
            break;
        }
        if (fd < 0) return;
        defer std.posix.close(fd);

        var hs_tries: usize = 0;
        while (hs_tries < 5000) : (hs_tries += 1) {
            const ok = engine.TlsEngine.doHandshake(self.server_ctx, fd) catch return;
            if (ok) break;
            std.time.sleep(1 * std.time.ns_per_ms);
        }

        const tls = stream_mod.TlsStream{ .ctx = self.server_ctx, .fd = fd };
        var total: usize = 0;
        var buf: [1024]u8 = undefined;
        var read_tries: usize = 0;
        while (read_tries < 2000 and total < self.captured.len) : (read_tries += 1) {
            const n = tls.read(&buf) catch |err| switch (err) {
                error.ReadWouldBlock, error.WriteWouldBlock => {
                    std.time.sleep(1 * std.time.ns_per_ms);
                    continue;
                },
                else => break,
            };
            if (n == 0) break;
            const copy_n = @min(n, self.captured.len - total);
            @memcpy(self.captured[total .. total + copy_n], buf[0..copy_n]);
            total += copy_n;
            if (std.mem.indexOf(u8, self.captured[0..total], "\r\n\r\n") != null) break;
        }
        self.captured_len.store(total, .release);

        const response = "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: 6\r\n\r\ntls-ok";
        var sent: usize = 0;
        var write_tries: usize = 0;
        while (sent < response.len and write_tries < 2000) : (write_tries += 1) {
            const n = tls.write(response[sent..]) catch |err| switch (err) {
                error.ReadWouldBlock, error.WriteWouldBlock => {
                    std.time.sleep(1 * std.time.ns_per_ms);
                    continue;
                },
                else => break,
            };
            if (n == 0) break;
            sent += n;
        }
        std.time.sleep(5 * std.time.ns_per_ms);
    }
};

test "import curl: https tab replays over TLS with imported request" {
    const allocator = std.testing.allocator;
    try engine.TlsEngine.initGlobal();
    defer engine.TlsEngine.deinitGlobal();

    var random_val: u32 = undefined;
    std.crypto.random.bytes(std.mem.asBytes(&random_val));
    var dir_buf: [96]u8 = undefined;
    const test_dir = try std.fmt.bufPrint(&dir_buf, "/tmp/opencode/charon_tls_import_{x}", .{random_val});
    defer std.fs.cwd().deleteTree(test_dir) catch {};
    var root_ca = try ca_mod.RootCa.initWithConfig(allocator, .{
        .dir_path = test_dir,
        .print_instructions = false,
    });
    defer root_ca.deinit(allocator);
    var cert_forge = forge_mod.CertificateForge.init(allocator, &root_ca);
    defer cert_forge.deinit();
    const leaf = try cert_forge.getOrCreate("localhost");
    const cert_pem = try leaf.toPem(allocator);
    defer allocator.free(cert_pem);
    const key_pem = try ca_mod.encodeEcPrivateKeyPem(allocator, leaf.key_pair);
    defer allocator.free(key_pem);
    const server_ctx = try engine.TlsEngine.createServerContext(cert_pem, key_pem);
    defer engine.TlsEngine.freeContext(server_ctx);

    const listen_sock = try std.posix.socket(std.posix.AF.INET, std.posix.SOCK.STREAM | std.posix.SOCK.NONBLOCK, std.posix.IPPROTO.TCP);
    defer std.posix.close(listen_sock);
    var bind_addr = try std.net.Address.parseIp4("127.0.0.1", 0);
    try std.posix.bind(listen_sock, &bind_addr.any, bind_addr.getOsSockLen());
    try std.posix.listen(listen_sock, 8);
    var storage: std.posix.sockaddr.storage = undefined;
    var slen: std.posix.socklen_t = @sizeOf(std.posix.sockaddr.storage);
    try std.posix.getsockname(listen_sock, @ptrCast(&storage), &slen);
    const bound = std.net.Address.initPosix(@ptrCast(&storage));
    const port = bound.getPort();

    var stop = std.atomic.Value(bool).init(false);
    var done = std.atomic.Value(bool).init(false);
    var captured_len = std.atomic.Value(usize).init(0);
    var captured: [2048]u8 = undefined;
    var server = TlsFixtureServer{
        .server_ctx = server_ctx,
        .listen_sock = listen_sock,
        .stop = &stop,
        .done = &done,
        .captured = &captured,
        .captured_len = &captured_len,
    };
    const thread = try std.Thread.spawn(.{}, TlsFixtureServer.run, .{&server});
    defer {
        stop.store(true, .release);
        thread.join();
    }

    const cmd = try std.fmt.allocPrint(allocator, "curl -k 'https://localhost:{d}/secure?x=1' -H 'X-Test: yes' -b 'sid=abc'", .{port});
    defer allocator.free(cmd);
    var diag: [256]u8 = undefined;
    var req = try curl_mod.parse(allocator, cmd, &diag);
    defer req.deinit(allocator);
    try std.testing.expectEqual(@import("../http/owned_request.zig").Scheme.https, req.scheme);
    try std.testing.expectEqual(port, req.port);
    try std.testing.expect(!req.upstream_verify);

    var mgr = try RepeaterManager.init(allocator);
    defer mgr.deinit();
    const tab = try mgr.createWithContent(req.raw, req.scheme, req.port, req.upstream_verify, req.follow_redirects);
    try mgr.sendSelected();

    var waited: usize = 0;
    while (waited < 5000 and tab.state != .complete and tab.state != .failed) : (waited += 1) {
        mgr.tick();
        std.time.sleep(1 * std.time.ns_per_ms);
    }
    try std.testing.expectEqual(@import("../repeater/model.zig").SendState.complete, tab.state);
    try std.testing.expect(tab.response != null);
    try std.testing.expect(std.mem.indexOf(u8, tab.response.?.raw, "tls-ok") != null);

    const got = captured[0..captured_len.load(.acquire)];
    try std.testing.expect(std.mem.indexOf(u8, got, "GET /secure?x=1 HTTP/1.1\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, got, "X-Test: yes\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, got, "Cookie: sid=abc\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, got, "Host: localhost") != null);
}
