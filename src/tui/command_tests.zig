const std = @import("std");
const command = @import("command.zig");
const ActionId = command.ActionId;
const ActionContext = command.ActionContext;
const RegistryEntry = command.RegistryEntry;
const Tab = @import("tab_bar.zig").Tab;

test "spec 205: lexer basic tokenization and whitespace rules" {
    var scratch: [512]u8 = undefined;

    // Leading and trailing whitespace ignored
    const p1 = try command.tokenize("   /intercept   \t\n", &scratch);
    try std.testing.expectEqual(@as(u8, '/'), p1.sigil);
    try std.testing.expectEqual(@as(usize, 1), p1.token_count);
    try std.testing.expectEqualStrings("intercept", p1.tokens[0]);

    // Invalid sigil
    const p2_err = command.tokenize("intercept", &scratch);
    try std.testing.expectError(error.InvalidSigil, p2_err);

    // Empty command
    const p3_err = command.tokenize("   \t\r\n  ", &scratch);
    try std.testing.expectError(error.EmptyCommand, p3_err);
}

test "spec 205: lexer quoting rules and escapes" {
    var scratch: [512]u8 = undefined;

    // Single quoted: literals preserved, no escapes
    const p1 = try command.tokenize("/find 'hello \\n world'", &scratch);
    try std.testing.expectEqual(@as(usize, 2), p1.token_count);
    try std.testing.expectEqualStrings("hello \\n world", p1.tokens[1]);

    // Unmatched single quote
    try std.testing.expectError(error.UnmatchedQuote, command.tokenize("/find 'unterminated", &scratch));

    // Double quoted: escapes \\, \", \n, \r, \t
    const p2 = try command.tokenize(":set header \"a\\nb\\tc\\\\\\\"\"", &scratch);
    try std.testing.expectEqual(@as(usize, 3), p2.token_count);
    try std.testing.expectEqualStrings("a\nb\tc\\\"", p2.tokens[2]);

    // Invalid escape sequence in double quote
    try std.testing.expectError(error.InvalidEscape, command.tokenize(":set key \"\\x\"", &scratch));

    // Unmatched double quote
    try std.testing.expectError(error.UnmatchedQuote, command.tokenize(":set key \"unclosed", &scratch));

    // Unquoted backslash escape
    const p3 = try command.tokenize("/find a\\ b", &scratch);
    try std.testing.expectEqual(@as(usize, 2), p3.token_count);
    try std.testing.expectEqualStrings("a b", p3.tokens[1]);

    // Trailing backslash error
    try std.testing.expectError(error.TrailingBackslash, command.tokenize("/find abc\\", &scratch));

    // Adjacent quoted and unquoted fragments
    const p4 = try command.tokenize("/find ab\" cd\"ef' gh'", &scratch);
    try std.testing.expectEqual(@as(usize, 2), p4.token_count);
    try std.testing.expectEqualStrings("ab cdef gh", p4.tokens[1]);

    // Empty quoted string produces empty token
    const p5 = try command.tokenize(":set empty \"\"", &scratch);
    try std.testing.expectEqual(@as(usize, 3), p5.token_count);
    try std.testing.expectEqualStrings("", p5.tokens[2]);
}

test "spec 205: token count limit and utf-8 validation" {
    var scratch: [512]u8 = undefined;

    // 16 tokens allowed
    const max_tokens_cmd = ":cmd 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15";
    const p1 = try command.tokenize(max_tokens_cmd, &scratch);
    try std.testing.expectEqual(@as(usize, 16), p1.token_count);

    // 17 tokens rejected
    const too_many_tokens_cmd = ":cmd 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16";
    try std.testing.expectError(error.TooManyTokens, command.tokenize(too_many_tokens_cmd, &scratch));

    // Invalid UTF-8 rejected
    const invalid_utf8 = [_]u8{ ':', 'c', 'm', 'd', ' ', 0xFF, 0xFE };
    try std.testing.expectError(error.InvalidUtf8, command.tokenize(&invalid_utf8, &scratch));
}

test "spec 205: case insensitivity and aliases" {
    var scratch: [512]u8 = undefined;
    const ctx = ActionContext{ .workspace = .proxy };

    // Canonical :quit and alias :q both parse to .app_quit
    const res_quit = command.parseCommand(":quit", ctx, &scratch);
    try std.testing.expectEqual(ActionId.app_quit, res_quit.ok.id);

    const res_q = command.parseCommand(":q", ctx, &scratch);
    try std.testing.expectEqual(ActionId.app_quit, res_q.ok.id);

    // Case insensitivity
    const res_quit_upper = command.parseCommand(":QUIT", ctx, &scratch);
    try std.testing.expectEqual(ActionId.app_quit, res_quit_upper.ok.id);

    // Canonical :write and alias :w
    const res_write = command.parseCommand(":write file.txt", ctx, &scratch);
    try std.testing.expectEqual(ActionId.export_write, res_write.ok.id);
    try std.testing.expectEqualStrings("file.txt", res_write.ok.args[0]);

    const res_w = command.parseCommand(":w file.txt", ctx, &scratch);
    try std.testing.expectEqual(ActionId.export_write, res_w.ok.id);
}

test "spec 205: multi-word commands" {
    var scratch: [512]u8 = undefined;
    const ctx = ActionContext{ .workspace = .proxy };

    // :scope add <pattern>
    const res_scope_add = command.parseCommand(":scope add example.com", ctx, &scratch);
    try std.testing.expectEqual(ActionId.scope_add, res_scope_add.ok.id);
    try std.testing.expectEqual(@as(usize, 1), res_scope_add.ok.args.len);
    try std.testing.expectEqualStrings("example.com", res_scope_add.ok.args[0]);

    // :scope remove <pattern>
    const res_scope_rm = command.parseCommand(":scope remove example.com", ctx, &scratch);
    try std.testing.expectEqual(ActionId.scope_remove, res_scope_rm.ok.id);

    // :scope list
    const res_scope_ls = command.parseCommand(":scope list", ctx, &scratch);
    try std.testing.expectEqual(ActionId.scope_list, res_scope_ls.ok.id);
    try std.testing.expectEqual(@as(usize, 0), res_scope_ls.ok.args.len);

    // :export har <path>
    const res_har = command.parseCommand(":export har out.har", ctx, &scratch);
    try std.testing.expectEqual(ActionId.export_har, res_har.ok.id);
    try std.testing.expectEqualStrings("out.har", res_har.ok.args[0]);

    // :ca install and :ca regen
    const res_ca_inst = command.parseCommand(":ca install", ctx, &scratch);
    try std.testing.expectEqual(ActionId.ca_install, res_ca_inst.ok.id);

    const res_ca_regen = command.parseCommand(":ca regen", ctx, &scratch);
    try std.testing.expectEqual(ActionId.ca_regen, res_ca_regen.ok.id);
}

test "spec 205: arity and numeric boundaries" {
    var scratch: [512]u8 = undefined;
    const ctx = ActionContext{ .workspace = .proxy };

    // /find accepts an optional query; multiple query tokens still error
    const res_find_no_args = command.parseCommand("/find", ctx, &scratch);
    try std.testing.expect(res_find_no_args == .ok);
    try std.testing.expectEqual(ActionId.proxy_find, res_find_no_args.ok.id);

    const res_find_extra_args = command.parseCommand("/find a b", ctx, &scratch);
    try std.testing.expectEqualStrings("/find [query]", res_find_extra_args.err.message);

    // :port valid
    const res_port = command.parseCommand(":port 8080", ctx, &scratch);
    try std.testing.expectEqual(ActionId.proxy_port, res_port.ok.id);
    try std.testing.expectEqualStrings("8080", res_port.ok.args[0]);

    // :port rejecting signs, letters, and overflow
    const res_port_zero = command.parseCommand(":port 0", ctx, &scratch);
    try std.testing.expect(res_port_zero == .err);

    const res_port_overflow = command.parseCommand(":port 65536", ctx, &scratch);
    try std.testing.expect(res_port_overflow == .err);

    const res_port_sign_minus = command.parseCommand(":port -8080", ctx, &scratch);
    try std.testing.expect(res_port_sign_minus == .err);

    const res_port_sign_plus = command.parseCommand(":port +8080", ctx, &scratch);
    try std.testing.expect(res_port_sign_plus == .err);

    const res_port_alpha = command.parseCommand(":port 8080a", ctx, &scratch);
    try std.testing.expect(res_port_alpha == .err);
}

test "spec 205: suggestions and longest common prefix" {
    var suggestions_buf: [command.max_suggestions]RegistryEntry = undefined;

    // Context with Proxy tab
    const ctx_proxy = ActionContext{
        .workspace = .proxy,
        .has_held_request = true,
        .held_queue_len = 1,
        .held_request_editable = true,
        .has_captured_request = true,
    };

    // Query '/f' should match /forward and /filter and /forward-all
    const count = command.getSuggestions('/', "f", ctx_proxy, &suggestions_buf);
    try std.testing.expect(count >= 3);

    // Context with Repeater tab: /intercept must NOT appear
    const ctx_repeater = ActionContext{
        .workspace = .repeater,
    };
    const count_rep = command.getSuggestions('/', "i", ctx_repeater, &suggestions_buf);
    try std.testing.expectEqual(@as(usize, 0), count_rep);

    // Suggestions ordering: canonical before alias
    const count_q = command.getSuggestions(':', "q", ctx_proxy, &suggestions_buf);
    try std.testing.expectEqual(@as(usize, 2), count_q);
    try std.testing.expectEqualStrings("quit", suggestions_buf[0].name);
    try std.testing.expectEqualStrings("q", suggestions_buf[1].name);

    // Longest common prefix
    var cands: [2]RegistryEntry = undefined;
    cands[0] = .{
        .id = .intercept_forward,
        .sigil = '/',
        .name = "forward",
        .usage = "/forward",
        .summary = "",
        .arity = .{ .exact = 0 },
        .is_available = undefined,
    };
    cands[1] = .{
        .id = .intercept_forward_all,
        .sigil = '/',
        .name = "forward-all",
        .usage = "/forward-all",
        .summary = "",
        .arity = .{ .exact = 0 },
        .is_available = undefined,
    };
    const lcp = command.longestCommonPrefix(&cands);
    try std.testing.expectEqualStrings("forward", lcp);
}

test "spec 205: command history and navigation" {
    var hist = command.CommandHistory.init();

    // Push entries
    hist.push("/find alpha");
    hist.push(":port 8080");
    hist.push("/find beta");
    hist.push(":quit");

    // Navigate Up matching '/'
    const nav1 = hist.navigateUp("/f", '/');
    try std.testing.expect(nav1 != null);
    try std.testing.expectEqualStrings("/find beta", nav1.?);

    const nav2 = hist.navigateUp("/f", '/');
    try std.testing.expect(nav2 != null);
    try std.testing.expectEqualStrings("/find alpha", nav2.?);

    // Oldest reached: stay at oldest
    const nav3 = hist.navigateUp("/f", '/');
    try std.testing.expectEqualStrings("/find alpha", nav3.?);

    // Navigate Down
    const nav_down1 = hist.navigateDown('/');
    try std.testing.expect(nav_down1 != null);
    try std.testing.expectEqualStrings("/find beta", nav_down1.?);

    // Past newest restores draft
    const nav_draft = hist.navigateDown('/');
    try std.testing.expect(nav_draft != null);
    try std.testing.expectEqualStrings("/f", nav_draft.?);

    // Navigation state ended
    try std.testing.expect(!hist.in_navigation);
}

test "spec 205: command history eviction at 100 limit" {
    var hist = command.CommandHistory.init();

    // Fill 100 entries
    for (0..100) |i| {
        var buf: [32]u8 = undefined;
        const cmd = std.fmt.bufPrint(&buf, ":cmd {d}", .{i}) catch unreachable;
        hist.push(cmd);
    }
    try std.testing.expectEqual(@as(usize, 100), hist.count);
    try std.testing.expectEqualStrings(":cmd 0", hist.entries[0].text());
    try std.testing.expectEqualStrings(":cmd 99", hist.entries[99].text());

    // Push 101st entry -> evicts :cmd 0
    hist.push(":cmd 100");
    try std.testing.expectEqual(@as(usize, 100), hist.count);
    try std.testing.expectEqualStrings(":cmd 1", hist.entries[0].text());
    try std.testing.expectEqualStrings(":cmd 100", hist.entries[99].text());
}

test "702: /history is Proxy-only and Repeater uses /replays" {
    var scratch: [512]u8 = undefined;
    var suggestions: [command.max_suggestions]RegistryEntry = undefined;
    const proxy_ctx = ActionContext{ .workspace = .proxy };
    const proxy_count = command.getSuggestions('/', "hist", proxy_ctx, &suggestions);
    try std.testing.expectEqual(@as(usize, 1), proxy_count);
    try std.testing.expectEqual(ActionId.proxy_history, suggestions[0].id);
    const proxy_parse = command.parseCommand("/history", proxy_ctx, &scratch);
    try std.testing.expect(proxy_parse == .ok);
    try std.testing.expectEqual(ActionId.proxy_history, proxy_parse.ok.id);

    const repeater_ctx = ActionContext{ .workspace = .repeater };
    const hist_count = command.getSuggestions('/', "hist", repeater_ctx, &suggestions);
    try std.testing.expectEqual(@as(usize, 0), hist_count);
    const replay_count = command.getSuggestions('/', "repl", repeater_ctx, &suggestions);
    try std.testing.expectEqual(@as(usize, 1), replay_count);
    try std.testing.expectEqual(ActionId.repeater_history, suggestions[0].id);
    try std.testing.expectEqualStrings("/replays", suggestions[0].usage);
    const repeater_parse = command.parseCommand("/replays", repeater_ctx, &scratch);
    try std.testing.expect(repeater_parse == .ok);
    try std.testing.expectEqual(ActionId.repeater_history, repeater_parse.ok.id);

    // Proxy clone-to-Repeater action is not suggested on the Repeater pane.
    const proxy_clone_count = command.getSuggestions('/', "repeater", repeater_ctx, &suggestions);
    try std.testing.expectEqual(@as(usize, 0), proxy_clone_count);
    const proxy_clone = command.getSuggestions('/', "repeater", ActionContext{
        .workspace = .proxy,
        .has_captured_request = true,
    }, &suggestions);
    try std.testing.expectEqual(@as(usize, 1), proxy_clone);
    try std.testing.expectEqual(ActionId.proxy_open_repeater, suggestions[0].id);

    // /render and /pretty share the response-render toggle action.
    const render_count = command.getSuggestions('/', "render", repeater_ctx, &suggestions);
    try std.testing.expectEqual(@as(usize, 1), render_count);
    try std.testing.expectEqual(ActionId.repeater_pretty, suggestions[0].id);
    const render_parse = command.parseCommand("/render", repeater_ctx, &scratch);
    try std.testing.expect(render_parse == .ok);
    try std.testing.expectEqual(ActionId.repeater_pretty, render_parse.ok.id);
    const pretty_parse = command.parseCommand("/pretty", repeater_ctx, &scratch);
    try std.testing.expect(pretty_parse == .ok);
    try std.testing.expectEqual(ActionId.repeater_pretty, pretty_parse.ok.id);
}
test "703: /edit argument parsing accepts reset and rejects unknown args" {
    var scratch: [512]u8 = undefined;
    const ctx = ActionContext{
        .workspace = .proxy,
        .has_held_request = true,
        .held_queue_len = 1,
        .held_request_editable = true,
    };

    const plain = command.parseCommand("/edit", ctx, &scratch);
    try std.testing.expect(plain == .ok);
    try std.testing.expectEqual(ActionId.intercept_edit, plain.ok.id);
    try std.testing.expectEqual(@as(usize, 0), plain.ok.args.len);

    const reset = command.parseCommand("/edit reset", ctx, &scratch);
    try std.testing.expect(reset == .ok);
    try std.testing.expectEqual(ActionId.intercept_edit_reset, reset.ok.id);
    try std.testing.expectEqual(@as(usize, 1), reset.ok.args.len);
    try std.testing.expectEqualStrings("reset", reset.ok.args[0]);

    const bogus = command.parseCommand("/edit bogus", ctx, &scratch);
    try std.testing.expect(bogus == .err);
    try std.testing.expectEqualStrings("/edit [reset]", bogus.err.message);
}

test "spec 304: /payloads command arity and subcommands" {
    var scratch: [512]u8 = undefined;
    const ctx = ActionContext{
        .workspace = .fuzzer,
        .fuzzer_state = .draft,
    };

    // 0 args
    const res_zero = command.parseCommand("/payloads", ctx, &scratch);
    try std.testing.expect(res_zero == .ok);
    try std.testing.expectEqual(ActionId.fuzzer_load_wordlist, res_zero.ok.id);
    try std.testing.expectEqual(@as(usize, 0), res_zero.ok.args.len);

    // wordlist
    const res_wl = command.parseCommand("/payloads wordlist /tmp/test.txt", ctx, &scratch);
    try std.testing.expect(res_wl == .ok);
    try std.testing.expectEqual(ActionId.fuzzer_load_wordlist, res_wl.ok.id);
    try std.testing.expectEqual(@as(usize, 2), res_wl.ok.args.len);
    try std.testing.expectEqualStrings("wordlist", res_wl.ok.args[0]);
    try std.testing.expectEqualStrings("/tmp/test.txt", res_wl.ok.args[1]);

    // range
    const res_rng = command.parseCommand("/payloads range 1 100 2", ctx, &scratch);
    try std.testing.expect(res_rng == .ok);
    try std.testing.expectEqual(ActionId.fuzzer_load_wordlist, res_rng.ok.id);
    try std.testing.expectEqual(@as(usize, 4), res_rng.ok.args.len);
    try std.testing.expectEqualStrings("range", res_rng.ok.args[0]);
    try std.testing.expectEqualStrings("1", res_rng.ok.args[1]);
    try std.testing.expectEqualStrings("100", res_rng.ok.args[2]);
    try std.testing.expectEqualStrings("2", res_rng.ok.args[3]);

    // charset
    const res_cs = command.parseCommand("/payloads charset abc 1 3", ctx, &scratch);
    try std.testing.expect(res_cs == .ok);
    try std.testing.expectEqual(ActionId.fuzzer_load_wordlist, res_cs.ok.id);
    try std.testing.expectEqual(@as(usize, 4), res_cs.ok.args.len);
    try std.testing.expectEqualStrings("charset", res_cs.ok.args[0]);
    try std.testing.expectEqualStrings("abc", res_cs.ok.args[1]);
    try std.testing.expectEqualStrings("1", res_cs.ok.args[2]);
    try std.testing.expectEqualStrings("3", res_cs.ok.args[3]);
}
