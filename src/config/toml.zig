const std = @import("std");
const model = @import("model.zig");
const Config = model.Config;
const InterceptRuleConfig = model.InterceptRuleConfig;
const CustomThemeConfig = model.CustomThemeConfig;
const theme_mod = @import("../tui/theme.zig");
const keybind = @import("../tui/keybind.zig");
const Role = theme_mod.Role;

pub const TomlError = struct {
    line: usize,
    col: usize,
    message: []const u8,
};

pub const ParseResult = union(enum) {
    ok: Config,
    err: TomlError,
};

const CustomThemeBuilder = struct {
    name: []u8,
    extends: ?[]u8 = null,
    colors: [22]?[7]u8 = [_]?[7]u8{null} ** 22,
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
    ui_theme,
    ui_theme_colors,
    export_table,
    scope,
    fuzzer,
    clipboard,
    display_decompression,
    cookies,
    keybindings,
    plugins,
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

fn mapLegacyColorKey(key: []const u8) ?Role {
    if (std.mem.eql(u8, key, "panel") or std.mem.eql(u8, key, "surface")) return .surface;
    if (std.mem.eql(u8, key, "border_focus") or std.mem.eql(u8, key, "accent_strong")) return .accent_strong;
    if (std.mem.eql(u8, key, "text_muted") or std.mem.eql(u8, key, "muted")) return .muted;
    if (std.mem.eql(u8, key, "error") or std.mem.eql(u8, key, "error_color") or std.mem.eql(u8, key, "danger")) return .danger;
    if (std.mem.eql(u8, key, "selection_bg") or std.mem.eql(u8, key, "selection")) return .selection;
    if (std.mem.eql(u8, key, "bg")) return .bg;
    if (std.mem.eql(u8, key, "border")) return .border;
    if (std.mem.eql(u8, key, "text")) return .text;
    if (std.mem.eql(u8, key, "accent")) return .accent;
    if (std.mem.eql(u8, key, "success")) return .success;
    if (std.mem.eql(u8, key, "warning")) return .warning;
    if (std.mem.eql(u8, key, "selection_text")) return .selection_text;
    return Role.fromString(key);
}

const Parser = struct {
    allocator: std.mem.Allocator,
    config: Config,
    err_opt: ?TomlError = null,
    current_table: TableType = .none,
    current_rule: ?InterceptRuleConfig = null,
    rules_list: std.ArrayList(InterceptRuleConfig),
    current_keybinding: ?model.KeybindingConfig = null,
    keybinding_list: std.ArrayList(model.KeybindingConfig),
    custom_theme_builders: std.ArrayList(CustomThemeBuilder),
    current_custom_theme_idx: usize = 0,
    seen_ui_colors_mask: u32 = 0,

    pub fn init(allocator: std.mem.Allocator) Parser {
        return .{
            .allocator = allocator,
            .config = Config.initDefault(allocator) catch unreachable,
            .err_opt = null,
            .current_table = .none,
            .current_rule = null,
            .rules_list = std.ArrayList(InterceptRuleConfig).init(allocator),
            .current_keybinding = null,
            .keybinding_list = std.ArrayList(model.KeybindingConfig).init(allocator),
            .custom_theme_builders = std.ArrayList(CustomThemeBuilder).init(allocator),
            .current_custom_theme_idx = 0,
            .seen_ui_colors_mask = 0,
        };
    }

    pub fn deinit(self: *Parser) void {
        self.config.deinit();
        if (self.current_rule) |*cr| cr.deinit(self.allocator);
        for (self.rules_list.items) |*r| r.deinit(self.allocator);
        self.rules_list.deinit();
        if (self.current_keybinding) |*kb| kb.deinit(self.allocator);
        for (self.keybinding_list.items) |*kb| kb.deinit(self.allocator);
        self.keybinding_list.deinit();
        for (self.custom_theme_builders.items) |*b| {
            self.allocator.free(b.name);
            if (b.extends) |ext| self.allocator.free(ext);
        }
        self.custom_theme_builders.deinit();
    }

    fn getOrCreateThemeBuilder(self: *Parser, name: []const u8) !usize {
        for (self.custom_theme_builders.items, 0..) |*b, i| {
            if (std.mem.eql(u8, b.name, name)) return i;
        }
        const owned_name = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(owned_name);
        try self.custom_theme_builders.append(.{
            .name = owned_name,
            .extends = null,
            .colors = [_]?[7]u8{null} ** 22,
        });
        return self.custom_theme_builders.items.len - 1;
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

                    if (self.current_rule) |cr| {
                        try self.rules_list.append(cr);
                        self.current_rule = null;
                    }
                    if (self.current_keybinding) |ck| {
                        try self.keybinding_list.append(ck);
                        self.current_keybinding = null;
                    }

                    if (std.mem.eql(u8, header_name, "intercept.rules")) {
                        self.current_table = .intercept_rules;
                        seen_keys.clearRetainingCapacity();
                        self.current_rule = InterceptRuleConfig{
                            .enabled = true,
                            .host = try self.allocator.dupe(u8, "*"),
                            .path = try self.allocator.dupe(u8, ".*"),
                            .methods = try self.allocator.alloc([]u8, 0),
                            .content_types = try self.allocator.alloc([]u8, 0),
                        };
                    } else if (std.mem.eql(u8, header_name, "keybindings")) {
                        self.current_table = .keybindings;
                        seen_keys.clearRetainingCapacity();
                        self.current_keybinding = model.KeybindingConfig{
                            .context = try self.allocator.dupe(u8, ""),
                            .key = try self.allocator.dupe(u8, ""),
                            .action = try self.allocator.dupe(u8, ""),
                            .line = line_no,
                            .key_line = line_no,
                        };
                    } else {
                        return self.fail(line_no, idx + 3, "Unsupported array-of-tables header (only [[intercept.rules]] and [[keybindings]] allowed)");
                    }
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
                    if (self.current_keybinding) |ck| {
                        try self.keybinding_list.append(ck);
                        self.current_keybinding = null;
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
                        self.seen_ui_colors_mask = 0;
                    } else if (std.mem.startsWith(u8, header_name, "ui.themes.")) {
                        const sub = header_name["ui.themes.".len..];
                        if (std.mem.endsWith(u8, sub, ".colors")) {
                            const th_name = sub[0 .. sub.len - ".colors".len];
                            if (th_name.len == 0 or std.mem.indexOfScalar(u8, th_name, '.') != null) {
                                return self.fail(line_no, idx + 2, "Unknown table header");
                            }
                            const builder_idx = try self.getOrCreateThemeBuilder(th_name);
                            self.current_table = .ui_theme_colors;
                            self.current_custom_theme_idx = builder_idx;
                        } else {
                            if (sub.len == 0 or std.mem.indexOfScalar(u8, sub, '.') != null) {
                                return self.fail(line_no, idx + 2, "Unknown table header");
                            }
                            const builder_idx = try self.getOrCreateThemeBuilder(sub);
                            self.current_table = .ui_theme;
                            self.current_custom_theme_idx = builder_idx;
                        }
                    } else if (std.mem.eql(u8, header_name, "export")) {
                        self.current_table = .export_table;
                    } else if (std.mem.eql(u8, header_name, "scope")) {
                        self.current_table = .scope;
                    } else if (std.mem.eql(u8, header_name, "fuzzer")) {
                        self.current_table = .fuzzer;
                    } else if (std.mem.eql(u8, header_name, "clipboard")) {
                        self.current_table = .clipboard;
                    } else if (std.mem.eql(u8, header_name, "display.decompression")) {
                        self.current_table = .display_decompression;
                    } else if (std.mem.eql(u8, header_name, "cookies")) {
                        self.current_table = .cookies;
                    } else if (std.mem.eql(u8, header_name, "plugins")) {
                        self.current_table = .plugins;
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
        if (self.current_keybinding) |ck| {
            try self.keybinding_list.append(ck);
            self.current_keybinding = null;
        }

        for (self.keybinding_list.items) |kb| {
            if (kb.context.len == 0 or kb.key.len == 0 or kb.action.len == 0) {
                return self.fail(if (kb.line > 0) kb.line else 1, 1, "Incomplete [[keybindings]] entry");
            }
        }
        if (self.keybinding_list.items.len > 0) {
            var kmap = keybind.Keymap{};
            for (self.keybinding_list.items) |kb| {
                if (kmap.addParse(kb.context, kb.key, kb.action, @intCast(kb.key_line))) |msg| {
                    return self.fail(if (kb.key_line > 0) kb.key_line else 1, 1, msg);
                }
            }
            if (keybind.validateMapConflicts(&kmap)) |issue| {
                return self.fail(if (issue.line > 0) issue.line else 1, 1, issue.message);
            }
            self.allocator.free(self.config.keybindings);
            self.config.keybindings = try self.keybinding_list.toOwnedSlice();
        }

        if (self.rules_list.items.len > 0) {
            self.allocator.free(self.config.intercept.rules);
            self.config.intercept.rules = try self.rules_list.toOwnedSlice();
        }

        if (self.custom_theme_builders.items.len > 0) {
            var ct_list = std.ArrayList(CustomThemeConfig).init(self.allocator);
            errdefer {
                for (ct_list.items) |*ct| ct.deinit(self.allocator);
                ct_list.deinit();
            }
            for (self.custom_theme_builders.items) |*b| {
                const ext = if (b.extends) |e| e else try self.allocator.dupe(u8, "");
                try ct_list.append(.{
                    .name = b.name,
                    .extends = ext,
                    .colors = b.colors,
                });
            }
            self.custom_theme_builders.clearRetainingCapacity();
            self.allocator.free(self.config.ui.custom_themes);
            self.config.ui.custom_themes = try ct_list.toOwnedSlice();
        }
        self.custom_theme_builders.deinit();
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
                } else if (std.mem.eql(u8, key, "color_mode")) {
                    const s = try self.parseString(line, val_idx, line_no);
                    self.allocator.free(self.config.ui.color_mode);
                    self.config.ui.color_mode = s;
                } else if (std.mem.eql(u8, key, "compact_width")) {
                    self.config.ui.compact_width = try self.parseU16(line, val_idx, line_no);
                } else if (std.mem.eql(u8, key, "minimum_width")) {
                    self.config.ui.minimum_width = try self.parseU16(line, val_idx, line_no);
                } else if (std.mem.eql(u8, key, "minimum_height")) {
                    self.config.ui.minimum_height = try self.parseU16(line, val_idx, line_no);
                } else if (std.mem.eql(u8, key, "action_bar")) {
                    // Spec 503 §2: optional contextual action bar, off by default.
                    self.config.ui.action_bar = try self.parseBool(line, val_idx, line_no);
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
                for (s[1..7]) |c| {
                    if (!std.ascii.isHex(c)) {
                        return self.fail(line_no, val_idx + 1, "Color must contain valid hexadecimal characters");
                    }
                }
                var hex_buf: [7]u8 = undefined;
                @memcpy(&hex_buf, s[0..7]);

                const mapped = mapLegacyColorKey(key) orelse {
                    return self.fail(line_no, 1, "Unknown key in [ui.colors]");
                };

                const role_bit = @as(u32, 1) << @intCast(@intFromEnum(mapped));
                if ((self.seen_ui_colors_mask & role_bit) != 0) {
                    return self.fail(line_no, 1, "Duplicate color key (alias conflict)");
                }
                self.seen_ui_colors_mask |= role_bit;

                switch (mapped) {
                    .surface => {
                        self.config.ui.colors.surface = hex_buf;
                        self.config.ui.colors.panel = hex_buf;
                    },
                    .accent_strong => {
                        self.config.ui.colors.accent_strong = hex_buf;
                        self.config.ui.colors.border_focus = hex_buf;
                    },
                    .muted => {
                        self.config.ui.colors.muted = hex_buf;
                        self.config.ui.colors.text_muted = hex_buf;
                    },
                    .danger => {
                        self.config.ui.colors.danger = hex_buf;
                        self.config.ui.colors.error_color = hex_buf;
                    },
                    .selection => {
                        self.config.ui.colors.selection = hex_buf;
                        self.config.ui.colors.selection_bg = hex_buf;
                    },
                    .bg => self.config.ui.colors.bg = hex_buf,
                    .border => self.config.ui.colors.border = hex_buf,
                    .text => self.config.ui.colors.text = hex_buf,
                    .accent => self.config.ui.colors.accent = hex_buf,
                    .success => self.config.ui.colors.success = hex_buf,
                    .warning => self.config.ui.colors.warning = hex_buf,
                    .selection_text => self.config.ui.colors.selection_text = hex_buf,
                    else => {},
                }
            },
            .ui_theme => {
                const builder = &self.custom_theme_builders.items[self.current_custom_theme_idx];
                if (std.mem.eql(u8, key, "extends")) {
                    const s = try self.parseString(line, val_idx, line_no);
                    if (builder.extends) |prev| self.allocator.free(prev);
                    builder.extends = s;
                } else {
                    return self.fail(line_no, 1, "Unknown key in [ui.themes.<name>]");
                }
            },
            .ui_theme_colors => {
                const builder = &self.custom_theme_builders.items[self.current_custom_theme_idx];
                const s = try self.parseString(line, val_idx, line_no);
                defer self.allocator.free(s);
                if (s.len != 7 or s[0] != '#') {
                    return self.fail(line_no, val_idx + 1, "Color must be #RRGGBB hex");
                }
                for (s[1..7]) |c| {
                    if (!std.ascii.isHex(c)) {
                        return self.fail(line_no, val_idx + 1, "Color must contain valid hexadecimal characters");
                    }
                }
                var hex_buf: [7]u8 = undefined;
                @memcpy(&hex_buf, s[0..7]);

                const role = Role.fromString(key) orelse {
                    return self.fail(line_no, 1, "Unknown color token in theme colors");
                };

                const role_idx = @intFromEnum(role);
                if (builder.colors[role_idx] != null) {
                    return self.fail(line_no, 1, "Duplicate color token in theme colors");
                }
                builder.colors[role_idx] = hex_buf;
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
            .cookies => {
                if (std.mem.eql(u8, key, "enabled")) {
                    self.config.cookies.enabled = try self.parseBool(line, val_idx, line_no);
                } else if (std.mem.eql(u8, key, "max_cookies")) {
                    self.config.cookies.max_cookies = try self.parseU16(line, val_idx, line_no);
                } else if (std.mem.eql(u8, key, "max_value_bytes")) {
                    self.config.cookies.max_value_bytes = try self.parseU32(line, val_idx, line_no);
                } else {
                    return self.fail(line_no, 1, "Unknown key in [cookies]");
                }
            },
            .plugins => {
                if (std.mem.eql(u8, key, "enabled")) {
                    self.config.plugins.enabled = try self.parseBool(line, val_idx, line_no);
                } else if (std.mem.eql(u8, key, "paths")) {
                    const arr = try self.parseStringArray(line, val_idx, line_no);
                    for (self.config.plugins.paths) |p| self.allocator.free(p);
                    self.allocator.free(self.config.plugins.paths);
                    self.config.plugins.paths = arr;
                } else if (std.mem.eql(u8, key, "hook_timeout_ms")) {
                    self.config.plugins.hook_timeout_ms = try self.parseU32(line, val_idx, line_no);
                } else {
                    return self.fail(line_no, 1, "Unknown key in [plugins]");
                }
            },
            .keybindings => {
                const kb = if (self.current_keybinding) |*k| k else return self.fail(line_no, 1, "Missing keybinding context");
                if (std.mem.eql(u8, key, "context")) {
                    const s = try self.parseString(line, val_idx, line_no);
                    if (keybind.Context.fromString(s) == null) {
                        self.allocator.free(s);
                        return self.fail(line_no, 1, "Unknown keybinding context");
                    }
                    self.allocator.free(kb.context);
                    kb.context = s;
                } else if (std.mem.eql(u8, key, "key")) {
                    const s = try self.parseString(line, val_idx, line_no);
                    _ = keybind.parseKeySpec(s) catch {
                        self.allocator.free(s);
                        return self.fail(line_no, 1, "Unknown keybinding key token");
                    };
                    self.allocator.free(kb.key);
                    kb.key = s;
                    kb.key_line = line_no;
                } else if (std.mem.eql(u8, key, "action")) {
                    const s = try self.parseString(line, val_idx, line_no);
                    if (keybind.parseActionSpec(s) == null) {
                        self.allocator.free(s);
                        return self.fail(line_no, 1, "Unknown keybinding action");
                    }
                    self.allocator.free(kb.action);
                    kb.action = s;
                } else {
                    return self.fail(line_no, 1, "Unknown key in [[keybindings]]");
                }
            },
            .display_decompression => {
                if (std.mem.eql(u8, key, "enabled")) {
                    self.config.decompression.enabled = try self.parseBool(line, val_idx, line_no);
                } else if (std.mem.eql(u8, key, "max_input_bytes")) {
                    self.config.decompression.max_input_bytes = @intCast(try self.parseU64(line, val_idx, line_no));
                } else if (std.mem.eql(u8, key, "max_output_bytes")) {
                    self.config.decompression.max_output_bytes = @intCast(try self.parseU64(line, val_idx, line_no));
                } else if (std.mem.eql(u8, key, "max_expansion_ratio")) {
                    self.config.decompression.max_expansion_ratio = @intCast(try self.parseU64(line, val_idx, line_no));
                } else if (std.mem.eql(u8, key, "cache_bytes")) {
                    self.config.decompression.cache_bytes = @intCast(try self.parseU64(line, val_idx, line_no));
                } else {
                    return self.fail(line_no, 1, "Unknown key in [display.decompression]");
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
