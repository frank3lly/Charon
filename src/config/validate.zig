const std = @import("std");
const model = @import("model.zig");
const Config = model.Config;
const theme_mod = @import("../tui/theme.zig");
const builtin = theme_mod.builtin;
const Role = theme_mod.Role;
const Rgb = theme_mod.Rgb;
const ColorMode = theme_mod.ColorMode;

pub const ValidationError = struct {
    key: []const u8,
    message: []const u8,
};

pub fn isValidThemeName(name: []const u8) bool {
    if (name.len == 0 or name.len > 32) return false;
    if (name[0] < 'a' or name[0] > 'z') return false;
    for (name[1..]) |c| {
        const is_lower = (c >= 'a' and c <= 'z');
        const is_digit = (c >= '0' and c <= '9');
        const is_punct = (c == '_' or c == '-');
        if (!is_lower and !is_digit and !is_punct) return false;
    }
    return true;
}

pub fn validateColor(key_name: []const u8, hex_str: []const u8) ?ValidationError {
    if (hex_str.len != 7 or hex_str[0] != '#') {
        return ValidationError{ .key = key_name, .message = "Color must be formatted as #RRGGBB" };
    }
    for (hex_str[1..7]) |c| {
        if (!std.ascii.isHex(c)) {
            return ValidationError{ .key = key_name, .message = "Color must contain valid hexadecimal characters" };
        }
    }
    return null;
}

pub fn validateConfig(config: *const Config, check_fs_files: bool) ?ValidationError {
    // 1. proxy.host
    if (config.proxy.host.len == 0 or config.proxy.host.len > 253) {
        return .{ .key = "proxy.host", .message = "Host must be nonempty and at most 253 bytes" };
    }
    for (config.proxy.host) |c| {
        if (c == 0) return .{ .key = "proxy.host", .message = "Host contains embedded NUL" };
    }

    // 2. proxy.port: 1..65535
    if (config.proxy.port == 0) {
        return .{ .key = "proxy.port", .message = "Port must be in range 1..65535" };
    }

    // 3. proxy.max_connections: 1..65535
    if (config.proxy.max_connections == 0) {
        return .{ .key = "proxy.max_connections", .message = "Max connections must be in range 1..65535" };
    }

    // 4. proxy.request_timeout_ms: 100..600000
    if (config.proxy.request_timeout_ms < 100 or config.proxy.request_timeout_ms > 600000) {
        return .{ .key = "proxy.request_timeout_ms", .message = "Timeout must be in range 100..600000 ms" };
    }

    // 5. repeater.send_timeout_ms: 100..600000
    if (config.repeater.send_timeout_ms < 100 or config.repeater.send_timeout_ms > 600000) {
        return .{ .key = "repeater.send_timeout_ms", .message = "Send timeout must be in range 100..600000 ms" };
    }

    // 6. intercept.held_timeout_ms: 0 or 1000..3600000
    if (config.intercept.held_timeout_ms != 0 and (config.intercept.held_timeout_ms < 1000 or config.intercept.held_timeout_ms > 3600000)) {
        return .{ .key = "intercept.held_timeout_ms", .message = "Held timeout must be 0 or in range 1000..3600000 ms" };
    }

    // 7. intercept.queue_depth: 1..1024
    if (config.intercept.queue_depth < 1 or config.intercept.queue_depth > 1024) {
        return .{ .key = "intercept.queue_depth", .message = "Queue depth must be in range 1..1024" };
    }

    // 8. history.max_exchanges: 1..65536
    if (config.history.max_exchanges < 1 or config.history.max_exchanges > 65536) {
        return .{ .key = "history.max_exchanges", .message = "Max exchanges must be in range 1..65536" };
    }

    // 9. history limits: request 4096..16777216, response 4096..67108864 and >= request
    if (config.history.max_request_bytes < 4096 or config.history.max_request_bytes > 16777216) {
        return .{ .key = "history.max_request_bytes", .message = "Max request bytes must be in range 4096..16777216" };
    }
    if (config.history.max_response_bytes < 4096 or config.history.max_response_bytes > 67108864) {
        return .{ .key = "history.max_response_bytes", .message = "Max response bytes must be in range 4096..67108864" };
    }
    if (config.history.max_response_bytes < config.history.max_request_bytes) {
        return .{ .key = "history.max_response_bytes", .message = "Max response bytes must not be smaller than max request bytes" };
    }

    // 10. repeater.max_tabs: 1..32
    if (config.repeater.max_tabs < 1 or config.repeater.max_tabs > 32) {
        return .{ .key = "repeater.max_tabs", .message = "Max tabs must be in range 1..32" };
    }

    // 11. repeater.history_per_tab: 1..50
    if (config.repeater.history_per_tab < 1 or config.repeater.history_per_tab > 50) {
        return .{ .key = "repeater.history_per_tab", .message = "History per tab must be in range 1..50" };
    }

    // 12. ui layout: compact_width: 80..400, minimum_width: 40..compact_width, minimum_height: 12..100
    if (config.ui.compact_width < 80 or config.ui.compact_width > 400) {
        return .{ .key = "ui.compact_width", .message = "Compact width must be in range 80..400" };
    }
    if (config.ui.minimum_width < 40 or config.ui.minimum_width > config.ui.compact_width) {
        return .{ .key = "ui.minimum_width", .message = "Minimum width must be in range 40..compact_width" };
    }
    if (config.ui.minimum_height < 12 or config.ui.minimum_height > 100) {
        return .{ .key = "ui.minimum_height", .message = "Minimum height must be in range 12..100" };
    }

    // 13. ui.custom_themes: max 16, valid grammar, reserved names, valid extends, valid hex colors, buildable candidate
    if (config.ui.custom_themes.len > 16) {
        return .{ .key = "ui.themes", .message = "Maximum 16 custom themes exceeded" };
    }
    for (config.ui.custom_themes, 0..) |ct, i| {
        if (!isValidThemeName(ct.name)) {
            return .{ .key = "ui.themes", .message = "Theme name must match [a-z][a-z0-9_-]{0,31}" };
        }
        if (builtin.isReservedName(ct.name)) {
            return .{ .key = "ui.themes", .message = "Theme name is reserved" };
        }
        for (config.ui.custom_themes[0..i]) |prev| {
            if (std.mem.eql(u8, prev.name, ct.name)) {
                return .{ .key = "ui.themes", .message = "Duplicate custom theme name" };
            }
        }
        if (ct.extends.len == 0) {
            return .{ .key = "ui.themes", .message = "Custom theme must specify 'extends'" };
        }
        const base_theme = builtin.getBuiltin(ct.extends) orelse {
            return .{ .key = "ui.themes", .message = "Custom theme extends must be a built-in theme or default" };
        };
        var candidate = base_theme;
        candidate.name = ct.name;
        for (ct.colors, 0..) |c_opt, r_idx| {
            if (c_opt) |c| {
                if (validateColor("ui.themes", &c)) |err| return err;
                const rgb = Rgb.fromHex(&c) catch return .{ .key = "ui.themes", .message = "Invalid hex color" };
                const role: Role = @enumFromInt(r_idx);
                candidate.setRgb(role, rgb);
            }
        }
    }

    // 14. ui.theme: built-in or matches custom theme
    var theme_found = (builtin.getBuiltin(config.ui.theme) != null);
    if (!theme_found) {
        for (config.ui.custom_themes) |ct| {
            if (std.mem.eql(u8, ct.name, config.ui.theme)) {
                theme_found = true;
                break;
            }
        }
    }
    if (!theme_found) {
        return .{ .key = "ui.theme", .message = "Unknown theme" };
    }

    // 15. ui.color_mode: auto, truecolor, ansi256, ansi16, mono
    if (ColorMode.fromString(config.ui.color_mode) == null) {
        return .{ .key = "ui.color_mode", .message = "Invalid color_mode (expected auto, truecolor, ansi256, ansi16, mono)" };
    }

    // 16. ui.colors
    const colors = config.ui.colors;
    if (validateColor("ui.colors.bg", &colors.bg)) |err| return err;
    if (validateColor("ui.colors.panel", &colors.panel)) |err| return err;
    if (validateColor("ui.colors.border", &colors.border)) |err| return err;
    if (validateColor("ui.colors.border_focus", &colors.border_focus)) |err| return err;
    if (validateColor("ui.colors.text", &colors.text)) |err| return err;
    if (validateColor("ui.colors.text_muted", &colors.text_muted)) |err| return err;
    if (validateColor("ui.colors.accent", &colors.accent)) |err| return err;
    if (validateColor("ui.colors.success", &colors.success)) |err| return err;
    if (validateColor("ui.colors.warning", &colors.warning)) |err| return err;
    if (validateColor("ui.colors.error", &colors.error_color)) |err| return err;
    if (validateColor("ui.colors.selection_bg", &colors.selection_bg)) |err| return err;
    if (validateColor("ui.colors.selection_text", &colors.selection_text)) |err| return err;

    // 15. Scope lists: max 256 entries, valid host glob patterns, no duplicates
    if (config.scope.include.len > 256) {
        return .{ .key = "scope.include", .message = "Scope include list exceeds maximum of 256 entries" };
    }
    for (config.scope.include, 0..) |pat, i| {
        if (pat.len == 0) return .{ .key = "scope.include", .message = "Scope include pattern cannot be empty" };
        if (pat.len > 512) return .{ .key = "scope.include", .message = "Scope include pattern exceeds 512 bytes" };
        var g = @import("../intercept/pattern.zig").HostGlob.init(std.heap.page_allocator, pat) catch {
            return .{ .key = "scope.include", .message = "Invalid host glob pattern in scope include" };
        };
        g.deinit();
        for (config.scope.include[0..i]) |prev| {
            if (std.ascii.eqlIgnoreCase(prev, pat)) {
                return .{ .key = "scope.include", .message = "Duplicate pattern in scope include list" };
            }
        }
    }

    if (config.scope.exclude.len > 256) {
        return .{ .key = "scope.exclude", .message = "Scope exclude list exceeds maximum of 256 entries" };
    }
    for (config.scope.exclude, 0..) |pat, i| {
        if (pat.len == 0) return .{ .key = "scope.exclude", .message = "Scope exclude pattern cannot be empty" };
        if (pat.len > 512) return .{ .key = "scope.exclude", .message = "Scope exclude pattern exceeds 512 bytes" };
        var g = @import("../intercept/pattern.zig").HostGlob.init(std.heap.page_allocator, pat) catch {
            return .{ .key = "scope.exclude", .message = "Invalid host glob pattern in scope exclude" };
        };
        g.deinit();
        for (config.scope.exclude[0..i]) |prev| {
            if (std.ascii.eqlIgnoreCase(prev, pat)) {
                return .{ .key = "scope.exclude", .message = "Duplicate pattern in scope exclude list" };
            }
        }
    }

    // 16. Intercept rules: max 256
    if (config.intercept.rules.len > 256) {
        return .{ .key = "intercept.rules", .message = "Intercept rules list exceeds maximum of 256 rules" };
    }

    // 17. TLS CA paths
    const cert_len = config.tls.ca_cert_path.len;
    const key_len = config.tls.ca_key_path.len;
    if (cert_len > 0 and key_len == 0) {
        return .{ .key = "tls.ca_cert_path", .message = "CA certificate path specified without key path" };
    }
    if (key_len > 0 and cert_len == 0) {
        return .{ .key = "tls.ca_key_path", .message = "CA key path specified without certificate path" };
    }

    if (cert_len > 4096) return .{ .key = "tls.ca_cert_path", .message = "Path exceeds 4096 bytes" };
    if (key_len > 4096) return .{ .key = "tls.ca_key_path", .message = "Path exceeds 4096 bytes" };

    for (config.tls.ca_cert_path) |c| {
        if (c == 0) return .{ .key = "tls.ca_cert_path", .message = "Path contains embedded NUL" };
    }
    for (config.tls.ca_key_path) |c| {
        if (c == 0) return .{ .key = "tls.ca_key_path", .message = "Path contains embedded NUL" };
    }

    if (check_fs_files and cert_len > 0 and key_len > 0) {
        // Validate readable regular files without following symlink for final path
        const cert_state = @import("../platform.zig").classifyPath(config.tls.ca_cert_path);
        if (cert_state == .missing or cert_state == .access_denied) {
            return .{ .key = "tls.ca_cert_path", .message = "Cannot access certificate file" };
        }
        if (cert_state == .symlink or cert_state == .other) {
            return .{ .key = "tls.ca_cert_path", .message = "Certificate file must be a regular file (symlinks not allowed)" };
        }

        const key_state = @import("../platform.zig").classifyPath(config.tls.ca_key_path);
        if (key_state == .missing or key_state == .access_denied) {
            return .{ .key = "tls.ca_key_path", .message = "Cannot access key file" };
        }
        if (key_state == .symlink or key_state == .other) {
            return .{ .key = "tls.ca_key_path", .message = "Key file must be a regular file (symlinks not allowed)" };
        }
    }

    // 18. Fuzzer config
    if (!std.mem.eql(u8, config.fuzzer.payload_kind, "wordlist") and
        !std.mem.eql(u8, config.fuzzer.payload_kind, "numeric") and
        !std.mem.eql(u8, config.fuzzer.payload_kind, "charset"))
    {
        return .{ .key = "fuzzer.payload_kind", .message = "Payload kind must be 'wordlist', 'numeric', or 'charset'" };
    }

    if (config.fuzzer.wordlist_path.len > 4096) {
        return .{ .key = "fuzzer.wordlist_path", .message = "Path exceeds 4096 bytes" };
    }
    for (config.fuzzer.wordlist_path) |c| {
        if (c == 0) return .{ .key = "fuzzer.wordlist_path", .message = "Path contains embedded NUL" };
    }

    if (config.fuzzer.numeric_step == 0) {
        return .{ .key = "fuzzer.numeric_step", .message = "Numeric step must be non-zero" };
    }
    if (config.fuzzer.numeric_step > 0 and config.fuzzer.numeric_start > config.fuzzer.numeric_end) {
        return .{ .key = "fuzzer.numeric_start", .message = "Numeric start cannot exceed end with positive step" };
    }
    if (config.fuzzer.numeric_step < 0 and config.fuzzer.numeric_start < config.fuzzer.numeric_end) {
        return .{ .key = "fuzzer.numeric_start", .message = "Numeric start cannot be less than end with negative step" };
    }

    if (config.fuzzer.min_length < 1 or config.fuzzer.min_length > 12) {
        return .{ .key = "fuzzer.min_length", .message = "Min length must be between 1 and 12" };
    }
    if (config.fuzzer.max_length < config.fuzzer.min_length or config.fuzzer.max_length > 12) {
        return .{ .key = "fuzzer.max_length", .message = "Max length must be between min_length and 12" };
    }
    if (config.fuzzer.charset.len == 0) {
        return .{ .key = "fuzzer.charset", .message = "Charset cannot be empty" };
    }

    // 19. Clipboard config
    if (!std.mem.eql(u8, config.clipboard.method, "osc52")) {
        return .{ .key = "clipboard.method", .message = "Only 'osc52' method is supported in Stage 300" };
    }
    if (config.clipboard.max_bytes < 1 or config.clipboard.max_bytes > 102400) {
        return .{ .key = "clipboard.max_bytes", .message = "Max bytes must be in range 1..102400" };
    }

    // 20. Display Decompression config (Spec 309 Section 5)
    if (config.decompression.max_input_bytes < 4096 or config.decompression.max_input_bytes > 16777216) {
        return .{ .key = "display.decompression.max_input_bytes", .message = "max_input_bytes must be in range 4096..16777216" };
    }
    if (config.decompression.max_output_bytes < 4096 or config.decompression.max_output_bytes > 67108864) {
        return .{ .key = "display.decompression.max_output_bytes", .message = "max_output_bytes must be in range 4096..67108864" };
    }
    if (config.decompression.max_output_bytes < config.decompression.max_input_bytes) {
        return .{ .key = "display.decompression.max_output_bytes", .message = "max_output_bytes cannot be less than max_input_bytes" };
    }
    if (config.decompression.max_expansion_ratio < 1 or config.decompression.max_expansion_ratio > 1000) {
        return .{ .key = "display.decompression.max_expansion_ratio", .message = "max_expansion_ratio must be in range 1..1000" };
    }
    if (config.decompression.cache_bytes > 268435456) {
        return .{ .key = "display.decompression.cache_bytes", .message = "cache_bytes must be in range 0..268435456" };
    }

    // 21. Keybindings (Spec 409)
    if (config.keybindings.len > 128) {
        return .{ .key = "keybindings", .message = "Too many keybinding entries (maximum 128)" };
    }
    {
        const keybind = @import("../tui/keybind.zig");
        var map = keybind.Keymap{};
        for (config.keybindings) |kb| {
            if (keybind.Context.fromString(kb.context) == null) {
                return .{ .key = "keybindings", .message = "Unknown keybinding context" };
            }
            _ = keybind.parseKeySpec(kb.key) catch {
                return .{ .key = "keybindings", .message = "Unknown keybinding key token" };
            };
            if (keybind.parseActionSpec(kb.action) == null) {
                return .{ .key = "keybindings", .message = "Unknown keybinding action" };
            }
            if (map.addParse(kb.context, kb.key, kb.action, @intCast(kb.key_line))) |msg| {
                return .{ .key = "keybindings", .message = msg };
            }
        }
        if (keybind.validateMapConflicts(&map)) |issue| {
            return .{ .key = "keybindings", .message = issue.message };
        }
    }

    // 21.5 Plugins config (Spec 406)
    if (config.plugins.paths.len > 64) {
        return .{ .key = "plugins.paths", .message = "Maximum 64 plugin paths exceeded" };
    }
    for (config.plugins.paths) |p| {
        if (p.len == 0 or p.len > 4096) {
            return .{ .key = "plugins.paths", .message = "Plugin path must be 1..4096 bytes" };
        }
        for (p) |c| {
            if (c == 0) return .{ .key = "plugins.paths", .message = "Plugin path contains embedded NUL" };
        }
    }
    if (config.plugins.hook_timeout_ms < 1 or config.plugins.hook_timeout_ms > 5000) {
        return .{ .key = "plugins.hook_timeout_ms", .message = "hook_timeout_ms must be in range 1..5000" };
    }

    // 22. Cookies config (Spec 404)
    if (config.cookies.max_cookies < 1 or config.cookies.max_cookies > 1024) {
        return .{ .key = "cookies.max_cookies", .message = "max_cookies must be in range 1..1024" };
    }
    if (config.cookies.max_value_bytes < 1 or config.cookies.max_value_bytes > 4096) {
        return .{ .key = "cookies.max_value_bytes", .message = "max_value_bytes must be in range 1..4096" };
    }

    return null;
}
