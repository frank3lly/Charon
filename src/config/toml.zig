const std = @import("std");
const model = @import("model.zig");
const Config = model.Config;
const InterceptRuleConfig = model.InterceptRuleConfig;

pub const TomlError = struct {
    line: usize,
    col: usize,
    message: []const u8,
};

pub const ParseResult = union(enum) {
    ok: Config,
    err: TomlError,
};

const TableType = enum {
    none,
    proxy,
    tls,
    intercept,
    intercept_rules,
    history,
    repeater,
    ui,
    ui_colors,
    export_table,
    scope,
    fuzzer,
    clipboard,
};

pub fn parseToml(allocator: std.mem.Allocator, source: []const u8) ParseResult {
    var p = Parser.init(allocator);
    p.parse(source) catch {
        if (p.err_opt) |e| {
            p.deinit();
            return .{ .err = e };
        }
        p.deinit();
        return .{ .err = .{ .line = 1, .col = 1, .message = "Out of memory" } };
    };

    return .{ .ok = p.config };
}

const Parser = struct {
    allocator: std.mem.Allocator,
    config: Config,
    err_opt: ?TomlError = null,
    current_table: TableType = .none,
    current_rule: ?InterceptRuleConfig = null,
    rules_list: std.ArrayList(InterceptRuleConfig),

    pub fn init(allocator: std.mem.Allocator) Parser {
        return .{
            .allocator = allocator,
            .config = Config.initDefault(allocator) catch unreachable,
            .err_opt = null,
            .current_table = .none,
            .current_rule = null,
            .rules_list = std.ArrayList(InterceptRuleConfig).init(allocator),
        };
    }

    pub fn deinit(self: *Parser) void {
        self.config.deinit();
        if (self.current_rule) |*cr| cr.deinit(self.allocator);
        for (self.rules_list.items) |*r| r.deinit(self.allocator);
        self.rules_list.deinit();
    }

    fn fail(self: *Parser, line: usize, col: usize, msg: []const u8) error{ ParseFailed, OutOfMemory } {
        self.err_opt = .{ .line = line, .col = col, .message = msg };
        return error.ParseFailed;
    }

    pub fn parse(self: *Parser, source: []const u8) !void {
        var seen_tables = std.StringHashMap(void).init(self.allocator);
        defer seen_tables.deinit();

        var seen_keys = std.StringHashMap(void).init(self.allocator);
        defer seen_keys.deinit();

        var line_no: usize = 1;
        var line_start: usize = 0;

        while (line_start < source.len) {
            var line_end = line_start;
            while (line_end < source.len and source[line_end] != '\n') : (line_end += 1) {}
            var raw_line = source[line_start..line_end];
            if (raw_line.len > 0 and raw_line[raw_line.len - 1] == '\r') {
                raw_line = raw_line[0 .. raw_line.len - 1];
            }

            const next_line_start = if (line_end < source.len) line_end + 1 else source.len;
            defer {
                line_start = next_line_start;
                line_no += 1;
            }

            // Strip leading whitespace
            var idx: usize = 0;
            while (idx < raw_line.len and (raw_line[idx] == ' ' or raw_line[idx] == '\t')) : (idx += 1) {}

            // Empty line or full comment
            if (idx == raw_line.len or raw_line[idx] == '#') {
                continue;
            }

            // Table header or Array-of-tables header
            if (raw_line[idx] == '[') {
                const is_array_of_tables = (idx + 1 < raw_line.len and raw_line[idx + 1] == '[');
                if (is_array_of_tables) {
                    // [[table]]
                    const end_bracket = std.mem.indexOf(u8, raw_line[idx + 2 ..], "]]");
                    if (end_bracket == null) {
                        return self.fail(line_no, idx + 1, "Unclosed array-of-tables header");
                    }
                    const header_name = std.mem.trim(u8, raw_line[idx + 2 .. idx + 2 + end_bracket.?], " \t");
                    const rest_idx = idx + 2 + end_bracket.? + 2;
                    try self.checkNoTrailing(raw_line, rest_idx, line_no);

                    if (!std.mem.eql(u8, header_name, "intercept.rules")) {
                        return self.fail(line_no, idx + 3, "Unsupported array-of-tables header (only [[intercept.rules]] allowed)");
                    }

                    if (self.current_rule) |cr| {
                        try self.rules_list.append(cr);
                        self.current_rule = null;
                    }

                    self.current_table = .intercept_rules;
                    seen_keys.clearRetainingCapacity();

                    self.current_rule = InterceptRuleConfig{
                        .enabled = true,
                        .host = try self.allocator.dupe(u8, "*"),
                        .path = try self.allocator.dupe(u8, ".*"),
                        .methods = try self.allocator.alloc([]u8, 0),
                        .content_types = try self.allocator.alloc([]u8, 0),
                    };
                    continue;
                } else {
                    // [table]
                    const end_bracket = std.mem.indexOfScalar(u8, raw_line[idx + 1 ..], ']');
                    if (end_bracket == null) {
                        return self.fail(line_no, idx + 1, "Unclosed table header");
                    }
                    const header_name = std.mem.trim(u8, raw_line[idx + 1 .. idx + 1 + end_bracket.?], " \t");
                    const rest_idx = idx + 1 + end_bracket.? + 1;
                    try self.checkNoTrailing(raw_line, rest_idx, line_no);

                    if (seen_tables.contains(header_name)) {
                        return self.fail(line_no, idx + 2, "Redefined table header");
                    }
                    try seen_tables.put(header_name, {});

                    if (self.current_rule) |cr| {
                        try self.rules_list.append(cr);
                        self.current_rule = null;
                    }

                    seen_keys.clearRetainingCapacity();

                    if (std.mem.eql(u8, header_name, "proxy")) {
                        self.current_table = .proxy;
                    } else if (std.mem.eql(u8, header_name, "tls")) {
                        self.current_table = .tls;
                    } else if (std.mem.eql(u8, header_name, "intercept")) {
                        self.current_table = .intercept;
                    } else if (std.mem.eql(u8, header_name, "history")) {
                        self.current_table = .history;
                    } else if (std.mem.eql(u8, header_name, "repeater")) {
                        self.current_table = .repeater;
                    } else if (std.mem.eql(u8, header_name, "ui")) {
                        self.current_table = .ui;
                    } else if (std.mem.eql(u8, header_name, "ui.colors")) {
                        self.current_table = .ui_colors;
                    } else if (std.mem.eql(u8, header_name, "export")) {
                        self.current_table = .export_table;
                    } else if (std.mem.eql(u8, header_name, "scope")) {
                        self.current_table = .scope;
                    } else if (std.mem.eql(u8, header_name, "fuzzer")) {
                        self.current_table = .fuzzer;
                    } else if (std.mem.eql(u8, header_name, "clipboard")) {
                        self.current_table = .clipboard;
                    } else {
                        return self.fail(line_no, idx + 2, "Unknown table header");
                    }
                    continue;
                }
            }

            // Key = Value assignment
            const eq_pos = std.mem.indexOfScalar(u8, raw_line[idx..], '=');
            if (eq_pos == null) {
                return self.fail(line_no, idx + 1, "Expected '=' in key-value assignment");
            }
            const key_raw = std.mem.trim(u8, raw_line[idx .. idx + eq_pos.?], " \t");
            const val_start = idx + eq_pos.? + 1;

            if (key_raw.len == 0) {
                return self.fail(line_no, idx + 1, "Empty key name");
            }
            for (key_raw, 0..) |c, k_idx| {
                if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '-') {
                    return self.fail(line_no, idx + k_idx + 1, "Invalid character in key (dotted keys not allowed)");
                }
            }

            if (seen_keys.contains(key_raw)) {
                return self.fail(line_no, idx + 1, "Duplicate key assignment");
            }
            try seen_keys.put(key_raw, {});

            var val_idx = val_start;
            while (val_idx < raw_line.len and (raw_line[val_idx] == ' ' or raw_line[val_idx] == '\t')) : (val_idx += 1) {}
            if (val_idx >= raw_line.len or raw_line[val_idx] == '#') {
                return self.fail(line_no, val_start + 1, "Missing value after '='");
            }

            try self.assign(key_raw, raw_line, val_idx, line_no);
        }

        if (self.current_rule) |cr| {
            try self.rules_list.append(cr);
            self.current_rule = null;
        }

        if (self.rules_list.items.len > 0) {
            self.allocator.free(self.config.intercept.rules);
            self.config.intercept.rules = try self.rules_list.toOwnedSlice();
        }
    }

    fn checkNoTrailing(self: *Parser, line: []const u8, start_idx: usize, line_no: usize) !void {
        var idx = start_idx;
        while (idx < line.len and (line[idx] == ' ' or line[idx] == '\t')) : (idx += 1) {}
        if (idx < line.len and line[idx] != '#') {
            return self.fail(line_no, idx + 1, "Unexpected characters after value");
        }
    }

    fn assign(self: *Parser, key: []const u8, line: []const u8, val_idx: usize, line_no: usize) !void {
        switch (self.current_table) {
            .none => return self.fail(line_no, 1, "Assignment outside of any table"),
            .proxy => {
                if (std.mem.eql(u8, key, "host")) {
                    const s = try self.parseString(line, val_idx, line_no);
                    self.allocator.free(self.config.proxy.host);
                    self.config.proxy.host = s;
                } else if (std.mem.eql(u8, key, "port")) {
                    self.config.proxy.port = try self.parseU16(line, val_idx, line_no);
                } else if (std.mem.eql(u8, key, "max_connections")) {
                    self.config.proxy.max_connections = try self.parseU16(line, val_idx, line_no);
                } else if (std.mem.eql(u8, key, "request_timeout_ms")) {
                    self.config.proxy.request_timeout_ms = try self.parseU64(line, val_idx, line_no);
                } else {
                    return self.fail(line_no, 1, "Unknown key in [proxy]");
                }
            },
            .tls => {
                if (std.mem.eql(u8, key, "ca_cert_path")) {
                    const s = try self.parseString(line, val_idx, line_no);
                    self.allocator.free(self.config.tls.ca_cert_path);
                    self.config.tls.ca_cert_path = s;
                } else if (std.mem.eql(u8, key, "ca_key_path")) {
                    const s = try self.parseString(line, val_idx, line_no);
                    self.allocator.free(self.config.tls.ca_key_path);
                    self.config.tls.ca_key_path = s;
                } else if (std.mem.eql(u8, key, "upstream_verify")) {
                    self.config.tls.upstream_verify = try self.parseBool(line, val_idx, line_no);
                } else {
                    return self.fail(line_no, 1, "Unknown key in [tls]");
                }
            },
            .intercept => {
                if (std.mem.eql(u8, key, "enabled")) {
                    self.config.intercept.enabled = try self.parseBool(line, val_idx, line_no);
                } else if (std.mem.eql(u8, key, "queue_depth")) {
                    self.config.intercept.queue_depth = try self.parseU16(line, val_idx, line_no);
                } else if (std.mem.eql(u8, key, "held_timeout_ms")) {
                    self.config.intercept.held_timeout_ms = try self.parseU64(line, val_idx, line_no);
                } else {
                    return self.fail(line_no, 1, "Unknown key in [intercept]");
                }
            },
            .intercept_rules => {
                const rule = if (self.current_rule) |*cr| cr else return self.fail(line_no, 1, "Missing rule context");
                if (std.mem.eql(u8, key, "enabled")) {
                    rule.enabled = try self.parseBool(line, val_idx, line_no);
                } else if (std.mem.eql(u8, key, "host")) {
                    const s = try self.parseString(line, val_idx, line_no);
                    self.allocator.free(rule.host);
                    rule.host = s;
                } else if (std.mem.eql(u8, key, "path")) {
                    const s = try self.parseString(line, val_idx, line_no);
                    self.allocator.free(rule.path);
                    rule.path = s;
                } else if (std.mem.eql(u8, key, "methods")) {
                    const arr = try self.parseStringArray(line, val_idx, line_no);
                    for (rule.methods) |m| self.allocator.free(m);
                    self.allocator.free(rule.methods);
                    rule.methods = arr;
                } else if (std.mem.eql(u8, key, "content_types")) {
                    const arr = try self.parseStringArray(line, val_idx, line_no);
                    for (rule.content_types) |ct| self.allocator.free(ct);
                    self.allocator.free(rule.content_types);
                    rule.content_types = arr;
                } else {
                    return self.fail(line_no, 1, "Unknown key in [[intercept.rules]]");
                }
            },
            .history => {
                if (std.mem.eql(u8, key, "max_exchanges")) {
                    self.config.history.max_exchanges = try self.parseU32(line, val_idx, line_no);
                } else if (std.mem.eql(u8, key, "max_request_bytes")) {
                    self.config.history.max_request_bytes = try self.parseU32(line, val_idx, line_no);
                } else if (std.mem.eql(u8, key, "max_response_bytes")) {
                    self.config.history.max_response_bytes = try self.parseU32(line, val_idx, line_no);
                } else {
                    return self.fail(line_no, 1, "Unknown key in [history]");
                }
            },
            .repeater => {
                if (std.mem.eql(u8, key, "max_tabs")) {
                    self.config.repeater.max_tabs = try self.parseU8(line, val_idx, line_no);
                } else if (std.mem.eql(u8, key, "history_per_tab")) {
                    self.config.repeater.history_per_tab = try self.parseU8(line, val_idx, line_no);
                } else if (std.mem.eql(u8, key, "send_timeout_ms")) {
                    self.config.repeater.send_timeout_ms = try self.parseU64(line, val_idx, line_no);
                } else if (std.mem.eql(u8, key, "follow_redirects")) {
                    self.config.repeater.follow_redirects = try self.parseBool(line, val_idx, line_no);
                } else {
                    return self.fail(line_no, 1, "Unknown key in [repeater]");
                }
            },
            .ui => {
                if (std.mem.eql(u8, key, "theme")) {
                    const s = try self.parseString(line, val_idx, line_no);
                    self.allocator.free(self.config.ui.theme);
                    self.config.ui.theme = s;
                } else if (std.mem.eql(u8, key, "compact_width")) {
                    self.config.ui.compact_width = try self.parseU16(line, val_idx, line_no);
                } else if (std.mem.eql(u8, key, "minimum_width")) {
                    self.config.ui.minimum_width = try self.parseU16(line, val_idx, line_no);
                } else if (std.mem.eql(u8, key, "minimum_height")) {
                    self.config.ui.minimum_height = try self.parseU16(line, val_idx, line_no);
                } else {
                    return self.fail(line_no, 1, "Unknown key in [ui]");
                }
            },
            .ui_colors => {
                const s = try self.parseString(line, val_idx, line_no);
                defer self.allocator.free(s);
                if (s.len != 7 or s[0] != '#') {
                    return self.fail(line_no, val_idx + 1, "Color must be #RRGGBB hex");
                }
                var hex_buf: [7]u8 = undefined;
                @memcpy(&hex_buf, s[0..7]);

                if (std.mem.eql(u8, key, "bg")) {
                    self.config.ui.colors.bg = hex_buf;
                } else if (std.mem.eql(u8, key, "panel")) {
                    self.config.ui.colors.panel = hex_buf;
                } else if (std.mem.eql(u8, key, "border")) {
                    self.config.ui.colors.border = hex_buf;
                } else if (std.mem.eql(u8, key, "border_focus")) {
                    self.config.ui.colors.border_focus = hex_buf;
                } else if (std.mem.eql(u8, key, "text")) {
                    self.config.ui.colors.text = hex_buf;
                } else if (std.mem.eql(u8, key, "text_muted")) {
                    self.config.ui.colors.text_muted = hex_buf;
                } else if (std.mem.eql(u8, key, "accent")) {
                    self.config.ui.colors.accent = hex_buf;
                } else if (std.mem.eql(u8, key, "success")) {
                    self.config.ui.colors.success = hex_buf;
                } else if (std.mem.eql(u8, key, "warning")) {
                    self.config.ui.colors.warning = hex_buf;
                } else if (std.mem.eql(u8, key, "error")) {
                    self.config.ui.colors.error_color = hex_buf;
                } else if (std.mem.eql(u8, key, "selection_bg")) {
                    self.config.ui.colors.selection_bg = hex_buf;
                } else if (std.mem.eql(u8, key, "selection_text")) {
                    self.config.ui.colors.selection_text = hex_buf;
                } else {
                    return self.fail(line_no, 1, "Unknown key in [ui.colors]");
                }
            },
            .export_table => {
                if (std.mem.eql(u8, key, "default_format")) {
                    const s = try self.parseString(line, val_idx, line_no);
                    defer self.allocator.free(s);
                    if (std.mem.eql(u8, s, "har")) {
                        self.config.export_config.default_format = .har;
                    } else if (std.mem.eql(u8, s, "jsonl")) {
                        self.config.export_config.default_format = .jsonl;
                    } else {
                        return self.fail(line_no, val_idx + 1, "export.default_format must be 'har' or 'jsonl'");
                    }
                } else {
                    return self.fail(line_no, 1, "Unknown key in [export]");
                }
            },
            .scope => {
                if (std.mem.eql(u8, key, "include")) {
                    const arr = try self.parseStringArray(line, val_idx, line_no);
                    for (self.config.scope.include) |item| self.allocator.free(item);
                    self.allocator.free(self.config.scope.include);
                    self.config.scope.include = arr;
                } else if (std.mem.eql(u8, key, "exclude")) {
                    const arr = try self.parseStringArray(line, val_idx, line_no);
                    for (self.config.scope.exclude) |item| self.allocator.free(item);
                    self.allocator.free(self.config.scope.exclude);
                    self.config.scope.exclude = arr;
                } else {
                    return self.fail(line_no, 1, "Unknown key in [scope]");
                }
            },
            .fuzzer => {
                if (std.mem.eql(u8, key, "payload_kind")) {
                    const s = try self.parseString(line, val_idx, line_no);
                    self.allocator.free(self.config.fuzzer.payload_kind);
                    self.config.fuzzer.payload_kind = s;
                } else if (std.mem.eql(u8, key, "wordlist_path")) {
                    const s = try self.parseString(line, val_idx, line_no);
                    self.allocator.free(self.config.fuzzer.wordlist_path);
                    self.config.fuzzer.wordlist_path = s;
                } else if (std.mem.eql(u8, key, "numeric_start")) {
                    self.config.fuzzer.numeric_start = try self.parseI64(line, val_idx, line_no);
                } else if (std.mem.eql(u8, key, "numeric_end")) {
                    self.config.fuzzer.numeric_end = try self.parseI64(line, val_idx, line_no);
                } else if (std.mem.eql(u8, key, "numeric_step")) {
                    self.config.fuzzer.numeric_step = try self.parseI64(line, val_idx, line_no);
                } else if (std.mem.eql(u8, key, "charset")) {
                    const s = try self.parseString(line, val_idx, line_no);
                    self.allocator.free(self.config.fuzzer.charset);
                    self.config.fuzzer.charset = s;
                } else if (std.mem.eql(u8, key, "min_length")) {
                    self.config.fuzzer.min_length = try self.parseU8(line, val_idx, line_no);
                } else if (std.mem.eql(u8, key, "max_length")) {
                    self.config.fuzzer.max_length = try self.parseU8(line, val_idx, line_no);
                } else {
                    return self.fail(line_no, 1, "Unknown key in [fuzzer]");
                }
            },
            .clipboard => {
                if (std.mem.eql(u8, key, "enabled")) {
                    self.config.clipboard.enabled = try self.parseBool(line, val_idx, line_no);
                } else if (std.mem.eql(u8, key, "method")) {
                    const s = try self.parseString(line, val_idx, line_no);
                    self.allocator.free(self.config.clipboard.method);
                    self.config.clipboard.method = s;
                } else if (std.mem.eql(u8, key, "max_bytes")) {
                    self.config.clipboard.max_bytes = @intCast(try self.parseU64(line, val_idx, line_no));
                } else {
                    return self.fail(line_no, 1, "Unknown key in [clipboard]");
                }
            },
        }
    }

    fn parseString(self: *Parser, line: []const u8, start_idx: usize, line_no: usize) ![]u8 {
        var idx = start_idx;
        while (idx < line.len and (line[idx] == ' ' or line[idx] == '\t')) : (idx += 1) {}
        if (idx >= line.len) return self.fail(line_no, idx + 1, "Expected string");

        if (line[idx] == '\'') {
            const closing = std.mem.indexOfScalar(u8, line[idx + 1 ..], '\'');
            if (closing == null) {
                return self.fail(line_no, idx + 1, "Unclosed single-quoted string");
            }
            const s = line[idx + 1 .. idx + 1 + closing.?];
            try self.checkNoTrailing(line, idx + 1 + closing.? + 1, line_no);
            return self.allocator.dupe(u8, s);
        } else if (line[idx] == '"') {
            var list = std.ArrayList(u8).init(self.allocator);
            errdefer list.deinit();

            var i = idx + 1;
            while (i < line.len and line[i] != '"') {
                if (line[i] == '\\') {
                    if (i + 1 >= line.len) {
                        return self.fail(line_no, i + 1, "Incomplete escape sequence");
                    }
                    const esc = line[i + 1];
                    switch (esc) {
                        '\\' => {
                            try list.append('\\');
                            i += 2;
                        },
                        '"' => {
                            try list.append('"');
                            i += 2;
                        },
                        'n' => {
                            try list.append('\n');
                            i += 2;
                        },
                        'r' => {
                            try list.append('\r');
                            i += 2;
                        },
                        't' => {
                            try list.append('\t');
                            i += 2;
                        },
                        'u' => {
                            if (i + 5 >= line.len) {
                                return self.fail(line_no, i + 1, "Incomplete \\uXXXX escape");
                            }
                            const hex_slice = line[i + 2 .. i + 6];
                            const codepoint = std.fmt.parseInt(u21, hex_slice, 16) catch {
                                return self.fail(line_no, i + 1, "Invalid hex in \\uXXXX escape");
                            };

                            if (codepoint >= 0xD800 and codepoint <= 0xDBFF) {
                                if (i + 11 >= line.len or line[i + 6] != '\\' or line[i + 7] != 'u') {
                                    return self.fail(line_no, i + 1, "Unmatched high surrogate escape");
                                }
                                const low_hex = line[i + 8 .. i + 12];
                                const low_cp = std.fmt.parseInt(u21, low_hex, 16) catch {
                                    return self.fail(line_no, i + 7, "Invalid low surrogate hex");
                                };
                                if (low_cp < 0xDC00 or low_cp > 0xDFFF) {
                                    return self.fail(line_no, i + 7, "Invalid low surrogate in pair");
                                }
                                const combined: u21 = 0x10000 + ((codepoint - 0xD800) << 10) + (low_cp - 0xDC00);
                                var cp_buf: [4]u8 = undefined;
                                const cp_len = std.unicode.utf8Encode(combined, &cp_buf) catch {
                                    return self.fail(line_no, i + 1, "Invalid Unicode scalar");
                                };
                                try list.appendSlice(cp_buf[0..cp_len]);
                                i += 12;
                            } else if (codepoint >= 0xDC00 and codepoint <= 0xDFFF) {
                                return self.fail(line_no, i + 1, "Unmatched low surrogate escape");
                            } else {
                                var cp_buf: [4]u8 = undefined;
                                const cp_len = std.unicode.utf8Encode(codepoint, &cp_buf) catch {
                                    return self.fail(line_no, i + 1, "Invalid Unicode scalar");
                                };
                                try list.appendSlice(cp_buf[0..cp_len]);
                                i += 6;
                            }
                        },
                        else => return self.fail(line_no, i + 1, "Unsupported escape character"),
                    }
                } else {
                    try list.append(line[i]);
                    i += 1;
                }
            }

            if (i >= line.len or line[i] != '"') {
                return self.fail(line_no, idx + 1, "Unclosed double-quoted string");
            }

            try self.checkNoTrailing(line, i + 1, line_no);
            return list.toOwnedSlice();
        } else {
            return self.fail(line_no, idx + 1, "Expected string literal");
        }
    }

    fn parseBool(self: *Parser, line: []const u8, start_idx: usize, line_no: usize) !bool {
        var idx = start_idx;
        while (idx < line.len and (line[idx] == ' ' or line[idx] == '\t')) : (idx += 1) {}
        if (std.mem.startsWith(u8, line[idx..], "true")) {
            try self.checkNoTrailing(line, idx + 4, line_no);
            return true;
        } else if (std.mem.startsWith(u8, line[idx..], "false")) {
            try self.checkNoTrailing(line, idx + 5, line_no);
            return false;
        }
        return self.fail(line_no, idx + 1, "Expected boolean (true/false)");
    }

    fn parseU8(self: *Parser, line: []const u8, start_idx: usize, line_no: usize) !u8 {
        const val = try self.parseU64(line, start_idx, line_no);
        if (val > std.math.maxInt(u8)) {
            return self.fail(line_no, start_idx + 1, "Integer exceeds u8 bounds");
        }
        return @intCast(val);
    }

    fn parseU16(self: *Parser, line: []const u8, start_idx: usize, line_no: usize) !u16 {
        const val = try self.parseU64(line, start_idx, line_no);
        if (val > std.math.maxInt(u16)) {
            return self.fail(line_no, start_idx + 1, "Integer exceeds u16 bounds");
        }
        return @intCast(val);
    }

    fn parseU32(self: *Parser, line: []const u8, start_idx: usize, line_no: usize) !u32 {
        const val = try self.parseU64(line, start_idx, line_no);
        if (val > std.math.maxInt(u32)) {
            return self.fail(line_no, start_idx + 1, "Integer exceeds u32 bounds");
        }
        return @intCast(val);
    }

    fn parseU64(self: *Parser, line: []const u8, start_idx: usize, line_no: usize) !u64 {
        var idx = start_idx;
        while (idx < line.len and (line[idx] == ' ' or line[idx] == '\t')) : (idx += 1) {}
        if (idx >= line.len) return self.fail(line_no, idx + 1, "Expected integer");

        var end = idx;
        while (end < line.len and std.ascii.isDigit(line[end])) : (end += 1) {}
        if (end == idx) {
            return self.fail(line_no, idx + 1, "Expected unsigned integer without sign");
        }

        try self.checkNoTrailing(line, end, line_no);
        return std.fmt.parseInt(u64, line[idx..end], 10) catch {
            return self.fail(line_no, idx + 1, "Integer overflow");
        };
    }

    fn parseI64(self: *Parser, line: []const u8, start_idx: usize, line_no: usize) !i64 {
        var idx = start_idx;
        while (idx < line.len and (line[idx] == ' ' or line[idx] == '\t')) : (idx += 1) {}
        if (idx >= line.len) return self.fail(line_no, idx + 1, "Expected integer");

        var end = idx;
        if (end < line.len and (line[end] == '+' or line[end] == '-')) {
            end += 1;
        }
        const digit_start = end;
        while (end < line.len and std.ascii.isDigit(line[end])) : (end += 1) {}
        if (end == digit_start) {
            return self.fail(line_no, idx + 1, "Expected integer");
        }

        try self.checkNoTrailing(line, end, line_no);
        return std.fmt.parseInt(i64, line[idx..end], 10) catch {
            return self.fail(line_no, idx + 1, "Integer overflow");
        };
    }

    fn parseStringArray(self: *Parser, line: []const u8, start_idx: usize, line_no: usize) ![][]u8 {
        var idx = start_idx;
        while (idx < line.len and (line[idx] == ' ' or line[idx] == '\t')) : (idx += 1) {}
        if (idx >= line.len or line[idx] != '[') {
            return self.fail(line_no, idx + 1, "Expected '['");
        }
        idx += 1;

        var list = std.ArrayList([]u8).init(self.allocator);
        errdefer {
            for (list.items) |item| self.allocator.free(item);
            list.deinit();
        }

        while (idx < line.len) {
            while (idx < line.len and (line[idx] == ' ' or line[idx] == '\t')) : (idx += 1) {}
            if (idx >= line.len) break;
            if (line[idx] == ']') {
                idx += 1;
                try self.checkNoTrailing(line, idx, line_no);
                return list.toOwnedSlice();
            }

            if (line[idx] == '\'' or line[idx] == '"') {
                const is_single = (line[idx] == '\'');
                const quote_char = line[idx];
                var item_end = idx + 1;
                var item_str: []u8 = undefined;

                if (is_single) {
                    const close_pos = std.mem.indexOfScalar(u8, line[item_end..], quote_char);
                    if (close_pos == null) {
                        return self.fail(line_no, idx + 1, "Unclosed single-quoted string in array");
                    }
                    const content = line[item_end .. item_end + close_pos.?];
                    item_str = try self.allocator.dupe(u8, content);
                    idx = item_end + close_pos.? + 1;
                } else {
                    var s_list = std.ArrayList(u8).init(self.allocator);
                    errdefer s_list.deinit();
                    while (item_end < line.len and line[item_end] != '"') {
                        if (line[item_end] == '\\') {
                            if (item_end + 1 >= line.len) {
                                return self.fail(line_no, item_end + 1, "Incomplete escape in string");
                            }
                            const esc = line[item_end + 1];
                            switch (esc) {
                                '\\', '"' => {
                                    try s_list.append(esc);
                                    item_end += 2;
                                },
                                'n' => {
                                    try s_list.append('\n');
                                    item_end += 2;
                                },
                                'r' => {
                                    try s_list.append('\r');
                                    item_end += 2;
                                },
                                't' => {
                                    try s_list.append('\t');
                                    item_end += 2;
                                },
                                else => return self.fail(line_no, item_end + 1, "Unsupported escape in array"),
                            }
                        } else {
                            try s_list.append(line[item_end]);
                            item_end += 1;
                        }
                    }
                    if (item_end >= line.len or line[item_end] != '"') {
                        return self.fail(line_no, idx + 1, "Unclosed double-quoted string in array");
                    }
                    item_str = try s_list.toOwnedSlice();
                    idx = item_end + 1;
                }

                try list.append(item_str);

                while (idx < line.len and (line[idx] == ' ' or line[idx] == '\t')) : (idx += 1) {}
                if (idx < line.len and line[idx] == ',') {
                    idx += 1;
                } else if (idx < line.len and line[idx] == ']') {
                    idx += 1;
                    try self.checkNoTrailing(line, idx, line_no);
                    return list.toOwnedSlice();
                } else {
                    return self.fail(line_no, idx + 1, "Expected ',' or ']' after array item");
                }
            } else {
                return self.fail(line_no, idx + 1, "Heterogeneous or non-string array item");
            }
        }

        return self.fail(line_no, idx + 1, "Unclosed array");
    }
};
