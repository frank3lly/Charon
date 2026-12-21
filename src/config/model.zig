const std = @import("std");

pub const ProxyConfig = struct {
    host: []u8,
    port: u16 = 8080,
    max_connections: u16 = 1024,
    request_timeout_ms: u64 = 30000,

    pub fn clone(self: *const ProxyConfig, allocator: std.mem.Allocator) !ProxyConfig {
        return .{
            .host = try allocator.dupe(u8, self.host),
            .port = self.port,
            .max_connections = self.max_connections,
            .request_timeout_ms = self.request_timeout_ms,
        };
    }

    pub fn deinit(self: *ProxyConfig, allocator: std.mem.Allocator) void {
        allocator.free(self.host);
    }
};

pub const TlsConfig = struct {
    ca_cert_path: []u8,
    ca_key_path: []u8,
    upstream_verify: bool = true,

    pub fn clone(self: *const TlsConfig, allocator: std.mem.Allocator) !TlsConfig {
        return .{
            .ca_cert_path = try allocator.dupe(u8, self.ca_cert_path),
            .ca_key_path = try allocator.dupe(u8, self.ca_key_path),
            .upstream_verify = self.upstream_verify,
        };
    }

    pub fn deinit(self: *TlsConfig, allocator: std.mem.Allocator) void {
        allocator.free(self.ca_cert_path);
        allocator.free(self.ca_key_path);
    }
};

pub const InterceptRuleConfig = struct {
    enabled: bool = true,
    host: []u8,
    path: []u8,
    methods: [][]u8,
    content_types: [][]u8,

    pub fn clone(self: *const InterceptRuleConfig, allocator: std.mem.Allocator) !InterceptRuleConfig {
        var m_list = std.ArrayList([]u8).init(allocator);
        errdefer {
            for (m_list.items) |m| allocator.free(m);
            m_list.deinit();
        }
        for (self.methods) |m| {
            try m_list.append(try allocator.dupe(u8, m));
        }

        var ct_list = std.ArrayList([]u8).init(allocator);
        errdefer {
            for (ct_list.items) |ct| allocator.free(ct);
            ct_list.deinit();
        }
        for (self.content_types) |ct| {
            try ct_list.append(try allocator.dupe(u8, ct));
        }

        return .{
            .enabled = self.enabled,
            .host = try allocator.dupe(u8, self.host),
            .path = try allocator.dupe(u8, self.path),
            .methods = try m_list.toOwnedSlice(),
            .content_types = try ct_list.toOwnedSlice(),
        };
    }

    pub fn deinit(self: *InterceptRuleConfig, allocator: std.mem.Allocator) void {
        allocator.free(self.host);
        allocator.free(self.path);
        for (self.methods) |m| allocator.free(m);
        allocator.free(self.methods);
        for (self.content_types) |ct| allocator.free(ct);
        allocator.free(self.content_types);
    }
};

pub const InterceptConfig = struct {
    enabled: bool = false,
    queue_depth: u16 = 100,
    held_timeout_ms: u64 = 120000,
    rules: []InterceptRuleConfig,

    pub fn clone(self: *const InterceptConfig, allocator: std.mem.Allocator) !InterceptConfig {
        var r_list = std.ArrayList(InterceptRuleConfig).init(allocator);
        errdefer {
            for (r_list.items) |*r| r.deinit(allocator);
            r_list.deinit();
        }
        for (self.rules) |*r| {
            try r_list.append(try r.clone(allocator));
        }

        return .{
            .enabled = self.enabled,
            .queue_depth = self.queue_depth,
            .held_timeout_ms = self.held_timeout_ms,
            .rules = try r_list.toOwnedSlice(),
        };
    }

    pub fn deinit(self: *InterceptConfig, allocator: std.mem.Allocator) void {
        for (self.rules) |*r| r.deinit(allocator);
        allocator.free(self.rules);
    }
};

pub const HistoryConfig = struct {
    max_exchanges: u32 = 10000,
    max_request_bytes: u32 = 1048576,
    max_response_bytes: u32 = 10485760,
};

pub const RepeaterConfig = struct {
    max_tabs: u8 = 8,
    history_per_tab: u8 = 50,
    send_timeout_ms: u64 = 30000,
    follow_redirects: bool = false,
};

pub const UiColorsConfig = struct {
    bg: [7]u8 = "#101218".*,
    surface: [7]u8 = "#171a22".*,
    panel: [7]u8 = "#171a22".*,
    border: [7]u8 = "#3a4050".*,
    accent_strong: [7]u8 = "#d19a66".*,
    border_focus: [7]u8 = "#d19a66".*,
    text: [7]u8 = "#d8dee9".*,
    muted: [7]u8 = "#7f8799".*,
    text_muted: [7]u8 = "#7f8799".*,
    accent: [7]u8 = "#d19a66".*,
    success: [7]u8 = "#98c379".*,
    warning: [7]u8 = "#e5c07b".*,
    danger: [7]u8 = "#e06c75".*,
    error_color: [7]u8 = "#e06c75".*,
    selection: [7]u8 = "#2b303b".*,
    selection_bg: [7]u8 = "#2b303b".*,
    selection_text: [7]u8 = "#ffffff".*,
};

pub const CustomThemeConfig = struct {
    name: []u8,
    extends: []u8,
    colors: [22]?[7]u8 = [_]?[7]u8{null} ** 22,

    pub fn clone(self: *const CustomThemeConfig, allocator: std.mem.Allocator) !CustomThemeConfig {
        return .{
            .name = try allocator.dupe(u8, self.name),
            .extends = try allocator.dupe(u8, self.extends),
            .colors = self.colors,
        };
    }

    pub fn deinit(self: *CustomThemeConfig, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        allocator.free(self.extends);
    }
};

pub const UiConfig = struct {
    theme: []u8,
    color_mode: []u8 = @constCast("auto"),
    compact_width: u16 = 100,
    minimum_width: u16 = 60,
    minimum_height: u16 = 18,
    /// Spec 503 §2: the contextual action/option bar is optional and off by
    /// default. The slash registry stays available through '/'.
    action_bar: bool = false,
    colors: UiColorsConfig = .{},
    custom_themes: []CustomThemeConfig = &.{},

    pub fn clone(self: *const UiConfig, allocator: std.mem.Allocator) !UiConfig {
        var ct_list = std.ArrayList(CustomThemeConfig).init(allocator);
        errdefer {
            for (ct_list.items) |*ct| ct.deinit(allocator);
            ct_list.deinit();
        }
        for (self.custom_themes) |*ct| {
            try ct_list.append(try ct.clone(allocator));
        }

        return .{
            .theme = try allocator.dupe(u8, self.theme),
            .color_mode = try allocator.dupe(u8, self.color_mode),
            .compact_width = self.compact_width,
            .minimum_width = self.minimum_width,
            .minimum_height = self.minimum_height,
            .action_bar = self.action_bar,
            .colors = self.colors,
            .custom_themes = try ct_list.toOwnedSlice(),
        };
    }

    pub fn deinit(self: *UiConfig, allocator: std.mem.Allocator) void {
        allocator.free(self.theme);
        allocator.free(self.color_mode);
        for (self.custom_themes) |*ct| ct.deinit(allocator);
        allocator.free(self.custom_themes);
    }
};

pub const ExportFormat = enum { har, jsonl };

pub const ExportConfig = struct {
    default_format: ExportFormat = .har,
};

pub const ScopeConfig = struct {
    include: [][]u8,
    exclude: [][]u8,

    pub fn clone(self: *const ScopeConfig, allocator: std.mem.Allocator) !ScopeConfig {
        var inc_list = std.ArrayList([]u8).init(allocator);
        errdefer {
            for (inc_list.items) |item| allocator.free(item);
            inc_list.deinit();
        }
        for (self.include) |item| {
            try inc_list.append(try allocator.dupe(u8, item));
        }

        var exc_list = std.ArrayList([]u8).init(allocator);
        errdefer {
            for (exc_list.items) |item| allocator.free(item);
            exc_list.deinit();
        }
        for (self.exclude) |item| {
            try exc_list.append(try allocator.dupe(u8, item));
        }

        return .{
            .include = try inc_list.toOwnedSlice(),
            .exclude = try exc_list.toOwnedSlice(),
        };
    }

    pub fn deinit(self: *ScopeConfig, allocator: std.mem.Allocator) void {
        for (self.include) |item| allocator.free(item);
        allocator.free(self.include);
        for (self.exclude) |item| allocator.free(item);
        allocator.free(self.exclude);
    }
};

pub const FuzzerConfig = struct {
    payload_kind: []u8,
    wordlist_path: []u8,
    numeric_start: i64 = 0,
    numeric_end: i64 = 100,
    numeric_step: i64 = 1,
    charset: []u8,
    min_length: u8 = 1,
    max_length: u8 = 4,

    pub fn clone(self: *const FuzzerConfig, allocator: std.mem.Allocator) !FuzzerConfig {
        return .{
            .payload_kind = try allocator.dupe(u8, self.payload_kind),
            .wordlist_path = try allocator.dupe(u8, self.wordlist_path),
            .numeric_start = self.numeric_start,
            .numeric_end = self.numeric_end,
            .numeric_step = self.numeric_step,
            .charset = try allocator.dupe(u8, self.charset),
            .min_length = self.min_length,
            .max_length = self.max_length,
        };
    }

    pub fn deinit(self: *FuzzerConfig, allocator: std.mem.Allocator) void {
        allocator.free(self.payload_kind);
        allocator.free(self.wordlist_path);
        allocator.free(self.charset);
    }
};

pub const ClipboardConfig = struct {
    enabled: bool = true,
    method: []u8,
    max_bytes: usize = 102400,

    pub fn clone(self: *const ClipboardConfig, allocator: std.mem.Allocator) !ClipboardConfig {
        return .{
            .enabled = self.enabled,
            .method = try allocator.dupe(u8, self.method),
            .max_bytes = self.max_bytes,
        };
    }

    pub fn deinit(self: *ClipboardConfig, allocator: std.mem.Allocator) void {
        allocator.free(self.method);
    }
};

pub const DecompressionConfig = struct {
    enabled: bool = true,
    max_input_bytes: usize = 10485760,
    max_output_bytes: usize = 20971520,
    max_expansion_ratio: usize = 100,
    cache_bytes: usize = 67108864,

    pub fn clone(self: *const DecompressionConfig) DecompressionConfig {
        return self.*;
    }

    pub fn deinit(self: *DecompressionConfig, allocator: std.mem.Allocator) void {
        _ = self;
        _ = allocator;
    }
};

pub const PluginsConfig = struct {
    enabled: bool = false,
    paths: [][]u8 = &.{},
    hook_timeout_ms: u32 = 25,

    pub fn clone(self: *const PluginsConfig, allocator: std.mem.Allocator) !PluginsConfig {
        const out = try allocator.alloc([]u8, self.paths.len);
        var inited: usize = 0;
        errdefer {
            for (out[0..inited]) |item| allocator.free(item);
            allocator.free(out);
        }
        for (self.paths, 0..) |p, i| {
            out[i] = try allocator.dupe(u8, p);
            inited += 1;
        }
        return .{ .enabled = self.enabled, .paths = out, .hook_timeout_ms = self.hook_timeout_ms };
    }

    pub fn deinit(self: *PluginsConfig, allocator: std.mem.Allocator) void {
        for (self.paths) |p| allocator.free(p);
        if (self.paths.len > 0) allocator.free(self.paths);
        self.paths = &.{};
    }
};

pub const KeybindingConfig = struct {
    context: []u8,
    key: []u8,
    action: []u8,
    /// Source line of the entry header / key assignment for diagnostics.
    line: usize = 0,
    key_line: usize = 0,

    pub fn clone(self: *const KeybindingConfig, allocator: std.mem.Allocator) !KeybindingConfig {
        const c = try allocator.dupe(u8, self.context);
        errdefer allocator.free(c);
        const k = try allocator.dupe(u8, self.key);
        errdefer allocator.free(k);
        const a = try allocator.dupe(u8, self.action);
        return .{ .context = c, .key = k, .action = a, .line = self.line, .key_line = self.key_line };
    }

    pub fn deinit(self: *KeybindingConfig, allocator: std.mem.Allocator) void {
        allocator.free(self.context);
        allocator.free(self.key);
        allocator.free(self.action);
        self.context = &.{};
        self.key = &.{};
        self.action = &.{};
    }
};

pub const CookiesConfig = struct {
    enabled: bool = true,
    max_cookies: u16 = 1024,
    max_value_bytes: u32 = 4096,

    pub fn clone(self: *const CookiesConfig) CookiesConfig {
        return self.*;
    }

    pub fn deinit(self: *CookiesConfig, allocator: std.mem.Allocator) void {
        _ = self;
        _ = allocator;
    }
};

fn cloneKeybindings(allocator: std.mem.Allocator, entries: []const KeybindingConfig) ![]KeybindingConfig {
    const out = try allocator.alloc(KeybindingConfig, entries.len);
    var inited: usize = 0;
    errdefer {
        for (out[0..inited]) |*k| k.deinit(allocator);
        allocator.free(out);
    }
    for (entries, 0..) |*e, i| {
        out[i] = try e.clone(allocator);
        inited += 1;
    }
    return out;
}

pub const Config = struct {
    allocator: std.mem.Allocator,
    proxy: ProxyConfig,
    tls: TlsConfig,
    intercept: InterceptConfig,
    history: HistoryConfig,
    repeater: RepeaterConfig,
    ui: UiConfig,
    export_config: ExportConfig,
    scope: ScopeConfig,
    fuzzer: FuzzerConfig,
    clipboard: ClipboardConfig,
    decompression: DecompressionConfig = .{},
    cookies: CookiesConfig = .{},
    keybindings: []KeybindingConfig = &.{},
    plugins: PluginsConfig = .{},

    pub fn initDefault(allocator: std.mem.Allocator) !Config {
        const host = try allocator.dupe(u8, "127.0.0.1");
        errdefer allocator.free(host);

        const ca_cert = try allocator.dupe(u8, "");
        errdefer allocator.free(ca_cert);

        const ca_key = try allocator.dupe(u8, "");
        errdefer allocator.free(ca_key);

        const theme = try allocator.dupe(u8, "default");
        errdefer allocator.free(theme);

        const color_mode = try allocator.dupe(u8, "auto");
        errdefer allocator.free(color_mode);

        const custom_themes = try allocator.alloc(CustomThemeConfig, 0);
        errdefer allocator.free(custom_themes);

        const payload_kind = try allocator.dupe(u8, "wordlist");
        errdefer allocator.free(payload_kind);

        const wordlist_path = try allocator.dupe(u8, "");
        errdefer allocator.free(wordlist_path);

        const charset = try allocator.dupe(u8, "abcdefghijklmnopqrstuvwxyz0123456789");
        errdefer allocator.free(charset);

        const clipboard_method = try allocator.dupe(u8, "osc52");
        errdefer allocator.free(clipboard_method);

        return Config{
            .allocator = allocator,
            .proxy = .{
                .host = host,
                .port = 8080,
                .max_connections = 1024,
                .request_timeout_ms = 30000,
            },
            .tls = .{
                .ca_cert_path = ca_cert,
                .ca_key_path = ca_key,
                .upstream_verify = true,
            },
            .intercept = .{
                .enabled = false,
                .queue_depth = 100,
                .held_timeout_ms = 120000,
                .rules = try allocator.alloc(InterceptRuleConfig, 0),
            },
            .history = .{},
            .repeater = .{},
            .ui = .{
                .theme = theme,
                .color_mode = color_mode,
                .compact_width = 100,
                .minimum_width = 60,
                .minimum_height = 18,
                .colors = .{},
                .custom_themes = custom_themes,
            },
            .export_config = .{},
            .scope = .{
                .include = try allocator.alloc([]u8, 0),
                .exclude = try allocator.alloc([]u8, 0),
            },
            .fuzzer = .{
                .payload_kind = payload_kind,
                .wordlist_path = wordlist_path,
                .numeric_start = 0,
                .numeric_end = 100,
                .numeric_step = 1,
                .charset = charset,
                .min_length = 1,
                .max_length = 4,
            },
            .clipboard = .{
                .enabled = true,
                .method = clipboard_method,
                .max_bytes = 102400,
            },
            .decompression = .{},
            .cookies = .{},
            .keybindings = try allocator.alloc(KeybindingConfig, 0),
            .plugins = .{ .enabled = false, .paths = try allocator.alloc([]u8, 0), .hook_timeout_ms = 25 },
        };
    }

    pub fn clone(self: *const Config, allocator: std.mem.Allocator) !Config {
        return Config{
            .allocator = allocator,
            .proxy = try self.proxy.clone(allocator),
            .tls = try self.tls.clone(allocator),
            .intercept = try self.intercept.clone(allocator),
            .history = self.history,
            .repeater = self.repeater,
            .ui = try self.ui.clone(allocator),
            .export_config = self.export_config,
            .scope = try self.scope.clone(allocator),
            .fuzzer = try self.fuzzer.clone(allocator),
            .clipboard = try self.clipboard.clone(allocator),
            .decompression = self.decompression.clone(),
            .cookies = self.cookies.clone(),
            .keybindings = try cloneKeybindings(allocator, self.keybindings),
            .plugins = try self.plugins.clone(allocator),
        };
    }

    pub fn deinit(self: *Config) void {
        self.proxy.deinit(self.allocator);
        self.tls.deinit(self.allocator);
        self.intercept.deinit(self.allocator);
        self.ui.deinit(self.allocator);
        self.scope.deinit(self.allocator);
        self.fuzzer.deinit(self.allocator);
        self.clipboard.deinit(self.allocator);
        self.decompression.deinit(self.allocator);
        self.cookies.deinit(self.allocator);
        for (self.keybindings) |*k| k.deinit(self.allocator);
        self.allocator.free(self.keybindings);
        self.keybindings = &.{};
        self.plugins.deinit(self.allocator);
    }
};
