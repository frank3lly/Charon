const std = @import("std");
const action_mod = @import("action.zig");
pub const ActionId = action_mod.ActionId;
pub const ActionRequest = action_mod.ActionRequest;
pub const ActionContext = action_mod.ActionContext;
pub const parser_mod = @import("command_parser.zig");
pub const max_suggestions = parser_mod.max_suggestions;
pub const ParseDiagnostic = parser_mod.ParseDiagnostic;
pub const ParseResult = parser_mod.ParseResult;

pub const Arity = union(enum) {
    exact: usize,
    range: struct { min: usize, max: usize },
};

pub const RegistryEntry = struct {
    id: ActionId,
    sigil: u8,
    name: []const u8,
    usage: []const u8,
    summary: []const u8,
    arity: Arity,
    is_available: *const fn (ctx: ActionContext) bool,
    shortcut: ?[]const u8 = null,
    is_alias: bool = false,
};

fn availAlways(_: ActionContext) bool {
    return true;
}

fn availProxy(ctx: ActionContext) bool {
    return ctx.workspace == .proxy;
}

fn availHeldSelected(ctx: ActionContext) bool {
    return ctx.workspace == .proxy and ctx.has_held_request;
}

fn availHeldQueueNonEmpty(ctx: ActionContext) bool {
    return ctx.workspace == .proxy and ctx.held_queue_len > 0;
}

fn availHeldEditable(ctx: ActionContext) bool {
    return ctx.workspace == .proxy and ctx.has_held_request and ctx.held_request_editable;
}

fn availCapturedSelected(ctx: ActionContext) bool {
    return ctx.has_captured_request;
}

fn availProxyRepeaterSource(ctx: ActionContext) bool {
    return ctx.workspace == .proxy and (ctx.has_captured_request or ctx.has_held_request);
}

fn availProxyOrRepeater(ctx: ActionContext) bool {
    return ctx.workspace == .proxy or ctx.workspace == .repeater;
}

fn availRepeater(ctx: ActionContext) bool {
    return ctx.workspace == .repeater;
}

fn availRepeaterResponse(ctx: ActionContext) bool {
    return ctx.workspace == .repeater and ctx.is_response_pane;
}

fn availRepeaterDiff(ctx: ActionContext) bool {
    return ctx.workspace == .repeater and ctx.repeater_successful_sends >= 2;
}

fn availFuzzer(ctx: ActionContext) bool {
    return ctx.workspace == .fuzzer;
}

fn availFuzzerChainStart(ctx: ActionContext) bool {
    return ctx.workspace == .fuzzer and ctx.fuzzer_state == .completed;
}

fn availFuzzerIdle(ctx: ActionContext) bool {
    return ctx.workspace == .fuzzer and (ctx.fuzzer_state == .draft or ctx.fuzzer_state == .completed or ctx.fuzzer_state == .cancelled or ctx.fuzzer_state == .failed);
}

fn availFuzzerStart(ctx: ActionContext) bool {
    return ctx.workspace == .fuzzer and (ctx.fuzzer_state == .draft or ctx.fuzzer_state == .completed or ctx.fuzzer_state == .cancelled or ctx.fuzzer_state == .failed);
}

fn availFuzzerPause(ctx: ActionContext) bool {
    return ctx.workspace == .fuzzer and ctx.fuzzer_state == .running;
}

fn availFuzzerResume(ctx: ActionContext) bool {
    return ctx.workspace == .fuzzer and ctx.fuzzer_state == .paused;
}

fn availFuzzerCancel(ctx: ActionContext) bool {
    return ctx.workspace == .fuzzer and (ctx.fuzzer_state == .preparing_baseline or ctx.fuzzer_state == .running or ctx.fuzzer_state == .paused or ctx.fuzzer_state == .cancelling);
}

pub const REGISTRY = [_]RegistryEntry{
    // Contextual Proxy commands (sigil '/')
    .{
        .id = .intercept_toggle,
        .sigil = '/',
        .name = "intercept",
        .usage = "/intercept",
        .summary = "toggle interception",
        .arity = .{ .exact = 0 },
        .is_available = availProxy,
        .shortcut = "[x]",
    },
    .{
        .id = .intercept_forward,
        .sigil = '/',
        .name = "forward",
        .usage = "/forward",
        .summary = "forward selected",
        .arity = .{ .exact = 0 },
        .is_available = availHeldSelected,
        .shortcut = "[f]",
    },
    .{
        .id = .intercept_drop,
        .sigil = '/',
        .name = "drop",
        .usage = "/drop",
        .summary = "drop selected",
        .arity = .{ .exact = 0 },
        .is_available = availHeldSelected,
        .shortcut = "[d]",
    },
    .{
        .id = .intercept_forward_all,
        .sigil = '/',
        .name = "forward-all",
        .usage = "/forward-all",
        .summary = "forward FIFO queue",
        .arity = .{ .exact = 0 },
        .is_available = availHeldQueueNonEmpty,
        .shortcut = "[a]",
    },
    .{
        .id = .intercept_edit,
        .sigil = '/',
        .name = "edit",
        .usage = "/edit [reset]",
        .summary = "edit held request or reset edits on the held request",
        .arity = .{ .range = .{ .min = 0, .max = 1 } },
        .is_available = availHeldEditable,
        .shortcut = "[e]",
    },
    .{
        .id = .intercept_previous,
        .sigil = '/',
        .name = "previous",
        .usage = "/previous",
        .summary = "select previous held request, wrapping",
        .arity = .{ .exact = 0 },
        .is_available = availHeldQueueNonEmpty,
        .shortcut = "[p]",
    },
    .{
        .id = .intercept_next,
        .sigil = '/',
        .name = "next",
        .usage = "/next",
        .summary = "select next held request, wrapping",
        .arity = .{ .exact = 0 },
        .is_available = availHeldQueueNonEmpty,
        .shortcut = "[n]",
    },
    .{
        .id = .proxy_open_repeater,
        .sigil = '/',
        .name = "repeater",
        .usage = "/repeater",
        .summary = "clone selected Proxy request to Repeater",
        .arity = .{ .exact = 0 },
        .is_available = availProxyRepeaterSource,
        .shortcut = "[r]",
    },
    .{
        .id = .proxy_history,
        .sigil = '/',
        .name = "history",
        .usage = "/history",
        .summary = "toggle capture history list",
        .arity = .{ .exact = 0 },
        .is_available = availProxy,
        .shortcut = "[/history]",
    },
    .{
        .id = .fuzzer_open_from_proxy,
        .sigil = '/',
        .name = "fuzzer",
        .usage = "/fuzzer",
        .summary = "clone to Fuzzer",
        .arity = .{ .exact = 0 },
        .is_available = availCapturedSelected,
        .shortcut = "[f]",
    },
    .{
        .id = .proxy_find,
        .sigil = '/',
        .name = "find",
        .usage = "/find [query]",
        .summary = "fuzzy-find in Proxy traffic or the Repeater response",
        .arity = .{ .range = .{ .min = 0, .max = 1 } },
        .is_available = availProxyOrRepeater,
        .shortcut = null,
    },
    .{
        .id = .proxy_filter,
        .sigil = '/',
        .name = "filter",
        .usage = "/filter [clear|<expr...>]",
        .summary = "filter Proxy history",
        .arity = .{ .range = .{ .min = 0, .max = 16 } },
        .is_available = availProxy,
        .shortcut = "[/filter]",
    },
    .{
        .id = .proxy_scope,
        .sigil = '/',
        .name = "scope",
        .usage = "/scope",
        .summary = "view scope rules",
        .arity = .{ .exact = 0 },
        .is_available = availProxy,
        .shortcut = "[/scope]",
    },

    // Contextual Repeater commands (sigil '/')
    .{
        .id = .repeater_send,
        .sigil = '/',
        .name = "send",
        .usage = "/send",
        .summary = "send selected instance",
        .arity = .{ .exact = 0 },
        .is_available = availRepeater,
        .shortcut = "[Ctrl+Enter]",
    },
    .{
        .id = .repeater_new,
        .sigil = '/',
        .name = "new",
        .usage = "/new",
        .summary = "create empty instance",
        .arity = .{ .exact = 0 },
        .is_available = availRepeater,
        .shortcut = "[/new]",
    },
    .{
        .id = .repeater_history,
        .sigil = '/',
        .name = "replays",
        .usage = "/replays",
        .summary = "browse and load this instance's replay history",
        .arity = .{ .exact = 0 },
        .is_available = availRepeater,
        .shortcut = "[/replays]",
    },
    .{
        .id = .toggle_raw,
        .sigil = '/',
        .name = "raw",
        .usage = "/raw",
        .summary = "toggle wire/decoded response display",
        .arity = .{ .exact = 0 },
        .is_available = availAlways,
        .shortcut = null,
    },
    .{
        .id = .repeater_pretty,
        .sigil = '/',
        .name = "render",
        .usage = "/render",
        .summary = "toggle highlighted pretty response rendering",
        .arity = .{ .exact = 0 },
        .is_available = availRepeater,
        .shortcut = null,
    },
    .{
        .id = .repeater_pretty,
        .sigil = '/',
        .name = "pretty",
        .usage = "/pretty",
        .summary = "alias for /render",
        .arity = .{ .exact = 0 },
        .is_available = availRepeater,
        .shortcut = null,
        .is_alias = true,
    },
    .{
        .id = .repeater_diff,
        .sigil = '/',
        .name = "diff",
        .usage = "/diff [i j]",
        .summary = "compare two responses side by side",
        .arity = .{ .range = .{ .min = 0, .max = 2 } },
        .is_available = availRepeaterDiff,
        .shortcut = null,
    },
    .{
        .id = .repeater_redirects,
        .sigil = '/',
        .name = "redirects",
        .usage = "/redirects",
        .summary = "toggle future redirect preference only",
        .arity = .{ .exact = 0 },
        .is_available = availRepeater,
        .shortcut = null,
    },

    // Contextual Fuzzer commands (sigil '/')
    .{
        .id = .fuzzer_start,
        .sigil = '/',
        .name = "start",
        .usage = "/start",
        .summary = "start attack",
        .arity = .{ .exact = 0 },
        .is_available = availFuzzerStart,
        .shortcut = "[/start]",
    },
    .{
        .id = .fuzzer_pause,
        .sigil = '/',
        .name = "pause",
        .usage = "/pause",
        .summary = "pause active attack",
        .arity = .{ .exact = 0 },
        .is_available = availFuzzerPause,
        .shortcut = "[/pause]",
    },
    .{
        .id = .fuzzer_resume,
        .sigil = '/',
        .name = "resume",
        .usage = "/resume",
        .summary = "resume paused attack",
        .arity = .{ .exact = 0 },
        .is_available = availFuzzerResume,
        .shortcut = "[/resume]",
    },
    .{
        .id = .fuzzer_cancel,
        .sigil = '/',
        .name = "cancel",
        .usage = "/cancel",
        .summary = "cancel attack",
        .arity = .{ .exact = 0 },
        .is_available = availFuzzerCancel,
        .shortcut = "[/cancel]",
    },
    .{
        .id = .fuzzer_mark_position,
        .sigil = '/',
        .name = "position",
        .usage = "/position",
        .summary = "mark payload position",
        .arity = .{ .range = .{ .min = 0, .max = 1 } },
        .is_available = availFuzzerIdle,
        .shortcut = "[/position]",
    },
    .{
        .id = .fuzzer_clear_positions,
        .sigil = '/',
        .name = "positions clear",
        .usage = "/positions clear",
        .summary = "clear all payload positions",
        .arity = .{ .exact = 0 },
        .is_available = availFuzzerIdle,
        .shortcut = null,
    },
    .{
        .id = .fuzzer_validate_positions,
        .sigil = '/',
        .name = "positions validate",
        .usage = "/positions validate",
        .summary = "validate payload positions",
        .arity = .{ .exact = 0 },
        .is_available = availFuzzerIdle,
        .shortcut = null,
    },
    .{
        .id = .fuzzer_load_wordlist,
        .sigil = '/',
        .name = "payloads",
        .usage = "/payloads [wordlist <path> | range <start> <end> <step> | charset <symbols> <min> <max>]",
        .summary = "configure payload source",
        .arity = .{ .range = .{ .min = 0, .max = 4 } },
        .is_available = availFuzzerIdle,
        .shortcut = "[/payloads]",
    },
    .{
        .id = .fuzzer_sort,
        .sigil = '/',
        .name = "sort",
        .usage = "/sort <column> [asc|desc]",
        .summary = "sort results table",
        .arity = .{ .range = .{ .min = 1, .max = 2 } },
        .is_available = availFuzzer,
        .shortcut = null,
    },
    .{
        .id = .fuzzer_extract,
        .sigil = '/',
        .name = "extract",
        .usage = "/extract [<pattern> | clear]",
        .summary = "configure response extraction regex",
        .arity = .{ .range = .{ .min = 0, .max = 16 } },
        .is_available = availFuzzer,
        .shortcut = null,
    },
    .{
        .id = .fuzzer_chain_start,
        .sigil = '/',
        .name = "chain start",
        .usage = "/chain start",
        .summary = "chain extracted values into a new draft",
        .arity = .{ .exact = 0 },
        .is_available = availFuzzerChainStart,
        .shortcut = null,
    },
    .{
        .id = .fuzzer_chain_status,
        .sigil = '/',
        .name = "chain status",
        .usage = "/chain status",
        .summary = "show chained extract source",
        .arity = .{ .exact = 0 },
        .is_available = availFuzzer,
        .shortcut = null,
    },
    .{
        .id = .cookies,
        .sigil = '/',
        .name = "cookies",
        .usage = "/cookies [list|clear]",
        .summary = "toggle cookie auto-attach or manage jar",
        .arity = .{ .range = .{ .min = 0, .max = 1 } },
        .is_available = availAlways,
        .shortcut = null,
    },
    .{
        .id = .cookies,
        .sigil = ':',
        .name = "cookies",
        .usage = ":cookies [list|clear]",
        .summary = "toggle cookie auto-attach or manage jar",
        .arity = .{ .range = .{ .min = 0, .max = 1 } },
        .is_available = availAlways,
        .shortcut = null,
    },
    .{
        .id = .yank,
        .sigil = '/',
        .name = "yank",
        .usage = "/yank",
        .summary = "yank selection or document to clipboard",
        .arity = .{ .exact = 0 },
        .is_available = availAlways,
        .shortcut = "[y]",
    },

    // Global commands (sigil ':')
    .{
        .id = .app_quit,
        .sigil = ':',
        .name = "quit",
        .usage = ":quit",
        .summary = "request application exit",
        .arity = .{ .exact = 0 },
        .is_available = availAlways,
        .shortcut = null,
    },
    .{
        .id = .app_quit,
        .sigil = ':',
        .name = "q",
        .usage = ":q",
        .summary = "request application exit",
        .arity = .{ .exact = 0 },
        .is_available = availAlways,
        .shortcut = null,
        .is_alias = true,
    },
    .{
        .id = .export_write,
        .sigil = ':',
        .name = "write",
        .usage = ":write [path]",
        .summary = "write using configured format",
        .arity = .{ .range = .{ .min = 0, .max = 1 } },
        .is_available = availAlways,
        .shortcut = null,
    },
    .{
        .id = .export_write,
        .sigil = ':',
        .name = "w",
        .usage = ":w [path]",
        .summary = "write using configured format",
        .arity = .{ .range = .{ .min = 0, .max = 1 } },
        .is_available = availAlways,
        .shortcut = null,
        .is_alias = true,
    },
    .{
        .id = .config_set,
        .sigil = ':',
        .name = "set",
        .usage = ":set <key> <value>",
        .summary = "validate and set runtime config",
        .arity = .{ .exact = 2 },
        .is_available = availAlways,
        .shortcut = null,
    },
    .{
        .id = .global_filter,
        .sigil = ':',
        .name = "filter",
        .usage = ":filter [clear|<expr...>]",
        .summary = "filter Proxy history",
        .arity = .{ .range = .{ .min = 0, .max = 16 } },
        .is_available = availAlways,
        .shortcut = null,
    },
    .{
        .id = .scope_add,
        .sigil = ':',
        .name = "scope add",
        .usage = ":scope add [include|exclude] <pattern>",
        .summary = "add scope pattern",
        .arity = .{ .range = .{ .min = 1, .max = 2 } },
        .is_available = availAlways,
        .shortcut = null,
    },
    .{
        .id = .scope_remove,
        .sigil = ':',
        .name = "scope remove",
        .usage = ":scope remove [include|exclude] <pattern>",
        .summary = "remove exact scope pattern",
        .arity = .{ .range = .{ .min = 1, .max = 2 } },
        .is_available = availAlways,
        .shortcut = null,
    },
    .{
        .id = .scope_clear,
        .sigil = ':',
        .name = "scope clear",
        .usage = ":scope clear <include|exclude|all>",
        .summary = "clear scope rules",
        .arity = .{ .exact = 1 },
        .is_available = availAlways,
        .shortcut = null,
    },
    .{
        .id = .scope_list,
        .sigil = ':',
        .name = "scope list",
        .usage = ":scope list",
        .summary = "display ordered scope list",
        .arity = .{ .exact = 0 },
        .is_available = availAlways,
        .shortcut = null,
    },
    .{
        .id = .scope_list,
        .sigil = ':',
        .name = "scope",
        .usage = ":scope",
        .summary = "display ordered scope list",
        .arity = .{ .exact = 0 },
        .is_available = availAlways,
        .shortcut = null,
        .is_alias = true,
    },
    .{
        .id = .sessions_clear,
        .sigil = ':',
        .name = "clear",
        .usage = ":clear",
        .summary = "clear stored sessions after confirmation",
        .arity = .{ .exact = 0 },
        .is_available = availAlways,
        .shortcut = null,
    },
    .{
        .id = .proxy_port,
        .sigil = ':',
        .name = "port",
        .usage = ":port <1..65535>",
        .summary = "rebind proxy listener transactionally",
        .arity = .{ .exact = 1 },
        .is_available = availAlways,
        .shortcut = null,
    },
    .{
        .id = .theme_select,
        .sigil = ':',
        .name = "theme",
        .usage = ":theme <name>",
        .summary = "select loaded theme",
        .arity = .{ .exact = 1 },
        .is_available = availAlways,
        .shortcut = null,
    },
    .{
        .id = .export_har,
        .sigil = ':',
        .name = "export har",
        .usage = ":export har <path>",
        .summary = "HAR export",
        .arity = .{ .exact = 1 },
        .is_available = availAlways,
        .shortcut = null,
    },
    .{
        .id = .export_jsonl,
        .sigil = ':',
        .name = "export jsonl",
        .usage = ":export jsonl <path>",
        .summary = "JSONL export",
        .arity = .{ .exact = 1 },
        .is_available = availAlways,
        .shortcut = null,
    },
    .{
        .id = .import_har,
        .sigil = ':',
        .name = "import har",
        .usage = ":import har <path>",
        .summary = "import a HAR session file into Proxy history",
        .arity = .{ .exact = 1 },
        .is_available = availAlways,
        .shortcut = null,
    },
    .{
        .id = .import_curl,
        .sigil = ':',
        .name = "import curl",
        .usage = ":import curl '<command>'",
        .summary = "import a curl command into a Repeater tab",
        .arity = .{ .range = .{ .min = 1, .max = 16 } },
        .is_available = availAlways,
        .shortcut = null,
    },
    .{
        .id = .help,
        .sigil = ':',
        .name = "help",
        .usage = ":help [topic]",
        .summary = "show help",
        .arity = .{ .range = .{ .min = 0, .max = 1 } },
        .is_available = availAlways,
        .shortcut = null,
    },
    .{
        .id = .docs_open,
        .sigil = ':',
        .name = "docs",
        .usage = ":docs [topic|close]",
        .summary = "open the documentation workspace",
        .arity = .{ .range = .{ .min = 0, .max = 1 } },
        .is_available = availAlways,
        .shortcut = null,
    },
    .{
        .id = .ca_install,
        .sigil = ':',
        .name = "ca install",
        .usage = ":ca install",
        .summary = "display platform install procedure",
        .arity = .{ .exact = 0 },
        .is_available = availAlways,
        .shortcut = null,
    },
    .{
        .id = .ca_regen,
        .sigil = ':',
        .name = "ca regen",
        .usage = ":ca regen",
        .summary = "regenerate CA after confirmation",
        .arity = .{ .exact = 0 },
        .is_available = availAlways,
        .shortcut = null,
    },
    .{
        .id = .fuzzer_start,
        .sigil = ':',
        .name = "attack start",
        .usage = ":attack start",
        .summary = "start fuzzer attack",
        .arity = .{ .exact = 0 },
        .is_available = availFuzzerStart,
        .shortcut = null,
        .is_alias = true,
    },
    .{
        .id = .fuzzer_pause,
        .sigil = ':',
        .name = "attack pause",
        .usage = ":attack pause",
        .summary = "pause fuzzer attack",
        .arity = .{ .exact = 0 },
        .is_available = availFuzzerPause,
        .shortcut = null,
        .is_alias = true,
    },
    .{
        .id = .fuzzer_resume,
        .sigil = ':',
        .name = "attack resume",
        .usage = ":attack resume",
        .summary = "resume fuzzer attack",
        .arity = .{ .exact = 0 },
        .is_available = availFuzzerResume,
        .shortcut = null,
        .is_alias = true,
    },
    .{
        .id = .fuzzer_cancel,
        .sigil = ':',
        .name = "attack cancel",
        .usage = ":attack cancel",
        .summary = "cancel fuzzer attack",
        .arity = .{ .exact = 0 },
        .is_available = availFuzzerCancel,
        .shortcut = null,
        .is_alias = true,
    },
};

pub fn getSuggestions(
    sigil: u8,
    query: []const u8,
    ctx: ActionContext,
    out: []RegistryEntry,
) usize {
    var count: usize = 0;

    // Phase 1: Canonical entries in registry order
    for (REGISTRY) |entry| {
        if (entry.sigil != sigil or entry.is_alias) continue;
        if (!entry.is_available(ctx)) continue;

        if (query.len == 0 or std.ascii.startsWithIgnoreCase(entry.name, query)) {
            out[count] = entry;
            count += 1;
            if (count >= max_suggestions or count >= out.len) return count;
        }
    }

    // Phase 2: Aliases in registry order
    for (REGISTRY) |entry| {
        if (entry.sigil != sigil or !entry.is_alias) continue;
        if (!entry.is_available(ctx)) continue;

        if (query.len == 0 or std.ascii.startsWithIgnoreCase(entry.name, query)) {
            out[count] = entry;
            count += 1;
            if (count >= max_suggestions or count >= out.len) return count;
        }
    }

    return count;
}

pub fn longestCommonPrefix(candidates: []const RegistryEntry) []const u8 {
    if (candidates.len == 0) return "";
    var prefix = candidates[0].name;
    for (candidates[1..]) |cand| {
        var i: usize = 0;
        while (i < prefix.len and i < cand.name.len and std.ascii.toLower(prefix[i]) == std.ascii.toLower(cand.name[i])) : (i += 1) {}
        prefix = prefix[0..i];
    }
    return prefix;
}

pub fn parseCommand(
    input: []const u8,
    ctx: ActionContext,
    scratch: []u8,
) ParseResult {
    const parsed = parser_mod.tokenize(input, scratch) catch |err| {
        const msg = switch (err) {
            error.EmptyCommand => "Command cannot be empty",
            error.InvalidSigil => "Command must begin with '/' or ':'",
            error.InvalidUtf8 => "Invalid UTF-8 encoding",
            error.UnmatchedQuote => "Unmatched quote in command",
            error.InvalidEscape => "Invalid escape sequence in quoted string",
            error.UnterminatedEscape => "Unterminated escape sequence",
            error.TrailingBackslash => "Trailing backslash escape",
            error.TooManyTokens => "Too many tokens (maximum 16)",
            error.ScratchOverflow => "Command exceeds maximum length",
        };
        return .{ .err = .{ .offset = 0, .message = msg } };
    };

    if (parsed.token_count == 0) {
        return .{ .err = .{ .offset = 0, .message = "Missing command name" } };
    }

    var matched_entry: ?RegistryEntry = null;
    var args_start: usize = 1;

    // Check for two-word command name first (e.g. "scope add", "export har")
    if (parsed.token_count >= 2) {
        var two_word_buf: [128]u8 = undefined;
        const two_word = std.fmt.bufPrint(&two_word_buf, "{s} {s}", .{ parsed.tokens[0], parsed.tokens[1] }) catch null;
        if (two_word) |tw| {
            var fallback: ?RegistryEntry = null;
            for (REGISTRY) |entry| {
                if (entry.sigil == parsed.sigil and std.ascii.eqlIgnoreCase(entry.name, tw)) {
                    if (entry.is_available(ctx)) {
                        matched_entry = entry;
                        args_start = 2;
                        break;
                    }
                    if (fallback == null) fallback = entry;
                }
            }
            if (matched_entry == null) {
                if (fallback) |fb| {
                    matched_entry = fb;
                    args_start = 2;
                }
            }
        }
    }

    // Check single-word command name
    if (matched_entry == null) {
        var fallback: ?RegistryEntry = null;
        for (REGISTRY) |entry| {
            if (entry.sigil == parsed.sigil and std.ascii.eqlIgnoreCase(entry.name, parsed.tokens[0])) {
                if (entry.is_available(ctx)) {
                    matched_entry = entry;
                    args_start = 1;
                    break;
                }
                if (fallback == null) fallback = entry;
            }
        }
        if (matched_entry == null) {
            if (fallback) |fb| {
                matched_entry = fb;
                args_start = 1;
            }
        }
    }

    const entry = matched_entry orelse {
        return .{ .err = .{ .offset = 0, .message = "Unknown command" } };
    };

    const args = parsed.tokens[args_start..parsed.token_count];
    const located_args = parsed.located_tokens[args_start..parsed.token_count];

    // Arity validation
    switch (entry.arity) {
        .exact => |exp| {
            if (args.len != exp) {
                return .{ .err = .{ .offset = 0, .message = entry.usage } };
            }
        },
        .range => |range| {
            if (args.len < range.min or args.len > range.max) {
                return .{ .err = .{ .offset = 0, .message = entry.usage } };
            }
        },
    }

    if (entry.id == .intercept_edit and args.len == 1) {
        if (std.ascii.eqlIgnoreCase(args[0], "reset")) {
            return .{
                .ok = .{
                    .id = .intercept_edit_reset,
                    .args = args,
                    .located_args = located_args,
                },
            };
        }
        return .{ .err = .{ .offset = 0, .message = entry.usage } };
    }

    // Numeric checks for :port
    if (entry.id == .proxy_port) {
        const port_str = args[0];
        if (port_str.len == 0) return .{ .err = .{ .offset = 0, .message = entry.usage } };
        for (port_str) |c| {
            if (!std.ascii.isDigit(c)) {
                return .{ .err = .{ .offset = 0, .message = "Invalid port number: must be 1..65535" } };
            }
        }
        const port_val = std.fmt.parseInt(u16, port_str, 10) catch {
            return .{ .err = .{ .offset = 0, .message = "Invalid port number: must be 1..65535" } };
        };
        if (port_val == 0) {
            return .{ .err = .{ .offset = 0, .message = "Invalid port number: must be 1..65535" } };
        }
    }

    return .{
        .ok = .{
            .id = entry.id,
            .args = args,
            .located_args = located_args,
        },
    };
}
