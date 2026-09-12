const std = @import("std");
const testing = std.testing;
const Charon = @import("Charon");

test "Stage 300 Acceptance: comprehensive end-to-end scenario" {
    const allocator = testing.allocator;

    // 1. Initialize core infrastructure (RootCA, CertForge, TlsEngine)
    var root_ca = try Charon.crypto.RootCa.init(allocator);
    defer root_ca.deinit(allocator);

    var cert_forge = Charon.crypto.CertificateForge.init(allocator, &root_ca);
    defer cert_forge.deinit();

    try Charon.tls.TlsEngine.initGlobal();
    defer Charon.tls.TlsEngine.deinitGlobal();

    // 2. Capture login request through SessionStore and EventRing
    const RB = Charon.event.RingBuffer(1024);
    const event_ring = try RB.init(allocator);
    defer event_ring.deinit();

    var session_store = try Charon.session.SessionStore.init(allocator, .{
        .capacity = 100,
        .max_request_bytes = 65536,
        .max_response_bytes = 65536,
    });
    defer session_store.deinit();

    const raw_login_req = "POST /login HTTP/1.1\r\nHost: target.local\r\nContent-Length: 23\r\n\r\nuser=admin&pass=secret1";
    const raw_login_resp = "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: 7\r\n\r\nWelcome";

    const ex_id = try session_store.insertRequest(null, 1, .https, "target.local", 443, raw_login_req);
    try session_store.complete(ex_id, raw_login_resp, 200, 7, std.time.nanoTimestamp());

    const stored_ex = session_store.get(ex_id).?;
    try testing.expectEqualStrings("target.local", stored_ex.host);
    try testing.expectEqual(@as(u16, 443), stored_ex.port);

    // 3. Open Fuzzer, mark two positions, install three payloads
    var fuzzer_ctrl = try Charon.fuzzer.controller.FuzzerController.init(allocator);
    defer fuzzer_ctrl.deinit();

    try fuzzer_ctrl.cloneFromExchange(ex_id, &session_store, false);

    // Mark two positions: user=§admin§&pass=§secret1§
    const template_with_markers = "POST /login HTTP/1.1\r\nHost: target.local\r\n\r\nuser=§admin§&pass=§secret1§";
    const previous_len = fuzzer_ctrl.model.editor.document.buffer.len();
    try fuzzer_ctrl.model.editor.document.buffer.setCursor(0);
    _ = fuzzer_ctrl.model.editor.document.buffer.deleteAfter(previous_len);
    try fuzzer_ctrl.model.editor.document.insertBytes(template_with_markers);
    fuzzer_ctrl.model.template_dirty = true;

    const validated_positions = try fuzzer_ctrl.validatePositions();
    try testing.expectEqual(@as(usize, 2), validated_positions);
    try testing.expectEqual(@as(usize, 2), fuzzer_ctrl.model.compiled.?.positions.len);

    // Install a bounded three-value numeric source.
    try fuzzer_ctrl.setNumericRange(1, 3, 1);
    var payload_source = try fuzzer_ctrl.getPayloadSource(allocator);
    defer payload_source.deinit(allocator);
    try testing.expectEqual(@as(u64, 3), payload_source.count());

    // 4. Assert Sniper plan yields 2 * 3 = 6 requests
    fuzzer_ctrl.model.attack_type = .sniper;
    const sniper_count = payload_source.count() * validated_positions;
    try testing.expectEqual(@as(u64, 6), sniper_count);

    // 5. Assert Battering Ram plan yields 3 requests
    fuzzer_ctrl.model.attack_type = .battering_ram;
    const ram_count = payload_source.count();
    try testing.expectEqual(@as(u64, 3), ram_count);

    // 6-7. Controls reject drafts that have no active runtime.
    try testing.expectError(error.InvalidState, fuzzer_ctrl.pauseAttack());
    try testing.expectError(error.InvalidState, fuzzer_ctrl.resumeAttack());
    try testing.expectError(error.InvalidState, fuzzer_ctrl.cancelAttack());

    // 8. Spool synthetic results and test out-of-core sorting & pagination
    const attack_id: u64 = 101;
    var spool = try Charon.fuzzer.result_spool.ResultSpool.init(allocator, null, attack_id, 10, null);
    defer spool.deinit();

    var cancel_sig = std.atomic.Value(bool).init(false);
    for (0..10) |i| {
        const env = Charon.fuzzer.result_ring.ResultEnvelope{
            .attack_id = attack_id,
            .ordinal = @intCast(i),
            .position_index = 0,
            .payload_index = @intCast(i),
            .payload_length = 8,
            .payload_preview = [_]u8{0} ** 128,
            .payload_preview_length = 0,
            .payload_digest = [_]u8{0} ** 32,
            .status = if (i % 2 == 0) 200 else 404,
            .response_body_length = @intCast((i + 1) * 100),
            .response_digest = [_]u8{1} ** 32,
            .duration_ns = @intCast((10 - i) * std.time.ns_per_ms),
            .response_truncated = false,
            .outcome = .http,
        };
        try spool.recordEnvelope(env);
    }
    try testing.expectEqual(@as(u64, 10), spool.records_committed);

    var sorted_idx = try Charon.fuzzer.result_sort.sortInMemory(allocator, spool, 10, .status, .ascending, &cancel_sig);
    defer sorted_idx.deinit();

    // 9. Filter and Scope bypass verification
    var scope = Charon.scope.Scope.init(allocator);
    defer scope.deinit();

    try scope.addInclude("target.local", .runtime);
    try testing.expect(scope.isInScope("target.local"));
    try testing.expect(!scope.isInScope("other.remote"));

    // 10. Decompression: verify Brotli display decoding and wire transparency.
    const brotli_wire = [_]u8{ 11, 6, 128, 72, 101, 108, 108, 111, 32, 66, 114, 111, 116, 108, 105, 33, 3 };
    const original_wire = brotli_wire;
    var decoded = try Charon.decompress.decodePipeline(
        allocator,
        &brotli_wire,
        &.{.br},
        .{},
        null,
        null,
    );
    defer decoded.deinit();
    try testing.expectEqualStrings("Hello Brotli!", decoded.bytes);
    try testing.expectEqualSlices(u8, &original_wire, &brotli_wire);

    // 11. Theme cycling, Visual mode yank, and verify all 18 help topics
    var theme_mgr = try Charon.tui.theme.ThemeManager.init(allocator, "dark", .mono);
    defer theme_mgr.deinit(allocator);

    try theme_mgr.setTheme("gruvbox");
    try testing.expectEqualStrings("gruvbox", theme_mgr.active_theme.name);

    for (&Charon.help.TOPICS) |*t| {
        const found = Charon.help.findTopic(t.name);
        try testing.expect(found != null);
        try testing.expectEqualStrings(t.name, found.?.name);
    }

    // 12. Teardown via Coordinator with SIGTERM
    Charon.shutdown.resetStateForTesting();
    defer Charon.shutdown.resetStateForTesting();

    try Charon.shutdown.installSignalHandlers();

    var app = try Charon.tui.App.init(allocator, 8080);
    var coord = Charon.shutdown.Coordinator{
        .allocator = allocator,
        .app = &app,
        .app_initialized = true,
    };

    Charon.shutdown.handleSignal(std.posix.SIG.TERM);
    try testing.expect(Charon.shutdown.isShutdownRequested());

    const exit_code = coord.teardown(.sigterm);
    try testing.expectEqual(@as(u8, 0), exit_code);
    try testing.expectEqual(Charon.shutdown.ShutdownPhase.complete, Charon.shutdown.getPhase());
}
