const std = @import("std");
const terminal = @import("terminal.zig");
const KeyEvent = terminal.KeyEvent;

// Spec 409: configurable keybindings. This module is the single definition
// site for action ids, key syntax, per-context defaults, overlay resolution,
// and conflict validation. Defaults describe the Stage 505 context table.

pub const Context = enum {
    editor,
    history,
    results,
    settings,
    dock,
    global,

    pub fn fromString(s: []const u8) ?Context {
        inline for (std.meta.fields(Context)) |f| {
            if (std.ascii.eqlIgnoreCase(s, f.name)) return @enumFromInt(f.value);
        }
        return null;
    }

    pub fn label(self: Context) []const u8 {
        return @tagName(self);
    }
};

pub const ActionId = enum {
    // Navigation / lists
    move_up,
    move_down,
    jump_top,
    jump_bottom,
    page_up,
    page_down,
    scroll_half_up,
    scroll_half_down,
    scroll_page_up,
    scroll_page_down,
    // Focus / workspaces
    cycle_focus,
    cycle_focus_previous,
    focus_left,
    focus_right,
    focus_up,
    focus_down,
    next_workspace,
    previous_workspace,
    select_workspace_1,
    select_workspace_2,
    select_workspace_3,
    select_workspace_4,
    select_workspace_5,
    select_workspace_6,
    close_context,
    quit,
    // Docks / search
    open_action_dock,
    open_command_dock,
    search_next,
    search_prev,
    // Motion / editing
    move_left,
    move_right,
    move_word_forward,
    move_word_backward,
    move_word_end,
    move_line_start,
    move_first_non_whitespace,
    move_line_end,
    delete_char,
    enter_insert,
    append_insert,
    insert_line_start,
    append_line_end,
    open_line_below,
    open_line_above,
    enter_visual_char,
    enter_visual_line,
    // Intercept / repeater / yank
    toggle_intercept,
    forward_held,
    drop_held,
    forward_all,
    edit_held,
    clone_fuzzer,
    next_held,
    previous_held,
    open_repeater,
    repeater_send,
    new_repeater_tab,
    close_repeater_tab,
    toggle_history,
    next_repeater_instance,
    previous_repeater_instance,
    select_repeater_instance_1,
    select_repeater_instance_2,
    select_repeater_instance_3,
    select_repeater_instance_4,
    select_repeater_instance_5,
    select_repeater_instance_6,
    yank,
    // Fuzzer
    cycle_sort,

    pub fn fromString(s: []const u8) ?ActionId {
        inline for (std.meta.fields(ActionId)) |f| {
            if (std.mem.eql(u8, s, f.name)) return @enumFromInt(f.value);
        }
        return null;
    }

    pub fn label(self: ActionId) []const u8 {
        return @tagName(self);
    }
};

pub fn isUnboundToken(s: []const u8) bool {
    return std.mem.eql(u8, s, "unbound");
}

pub const ActionSpec = union(enum) {
    action: ActionId,
    unbound,

    pub fn label(self: ActionSpec) []const u8 {
        return switch (self) {
            .action => |a| a.label(),
            .unbound => "unbound",
        };
    }
};

pub fn parseActionSpec(s: []const u8) ?ActionSpec {
    if (isUnboundToken(s)) return .{ .unbound = {} };
    if (ActionId.fromString(s)) |a| return .{ .action = a };
    return null;
}

pub const Special = enum {
    enter,
    tab,
    escape,
    up,
    down,
    left,
    right,
    home,
    end,
    page_up,
    page_down,
    delete,
    backspace,
};

pub const KeyToken = struct {
    special: ?Special = null,
    ch: u21 = 0,
    ctrl: bool = false,
    alt: bool = false,
    shift: bool = false,

    pub fn eql(a: KeyToken, b: KeyToken) bool {
        if (a.special != b.special or a.ctrl != b.ctrl or a.alt != b.alt or a.shift != b.shift) return false;
        if (a.special != null) return true;
        const ac = if (a.ctrl or a.alt) std.ascii.toLower(@intCast(a.ch & 0x7f)) else a.ch;
        const bc = if (b.ctrl or b.alt) std.ascii.toLower(@intCast(b.ch & 0x7f)) else b.ch;
        return ac == bc;
    }
};

pub const KeySpec = struct {
    tokens: [2]KeyToken = .{ .{}, .{} },
    len: u8 = 0,

    pub fn eql(a: KeySpec, b: KeySpec) bool {
        if (a.len != b.len) return false;
        for (0..a.len) |i| {
            if (!KeyToken.eql(a.tokens[i], b.tokens[i])) return false;
        }
        return true;
    }

    pub fn isPrefixOf(a: KeySpec, b: KeySpec) bool {
        if (a.len == 0 or a.len > b.len) return false;
        for (0..a.len) |i| {
            if (!KeyToken.eql(a.tokens[i], b.tokens[i])) return false;
        }
        return true;
    }
};

pub const KeyParseError = error{InvalidKey};

fn parseSpecialName(name: []const u8) ?Special {
    if (std.ascii.eqlIgnoreCase(name, "enter") or std.ascii.eqlIgnoreCase(name, "return")) return .enter;
    if (std.ascii.eqlIgnoreCase(name, "tab")) return .tab;
    if (std.ascii.eqlIgnoreCase(name, "esc") or std.ascii.eqlIgnoreCase(name, "escape")) return .escape;
    if (std.ascii.eqlIgnoreCase(name, "up")) return .up;
    if (std.ascii.eqlIgnoreCase(name, "down")) return .down;
    if (std.ascii.eqlIgnoreCase(name, "left")) return .left;
    if (std.ascii.eqlIgnoreCase(name, "right")) return .right;
    if (std.ascii.eqlIgnoreCase(name, "home")) return .home;
    if (std.ascii.eqlIgnoreCase(name, "end")) return .end;
    if (std.ascii.eqlIgnoreCase(name, "pageup") or std.ascii.eqlIgnoreCase(name, "page_up")) return .page_up;
    if (std.ascii.eqlIgnoreCase(name, "pagedown") or std.ascii.eqlIgnoreCase(name, "page_down")) return .page_down;
    if (std.ascii.eqlIgnoreCase(name, "delete") or std.ascii.eqlIgnoreCase(name, "del")) return .delete;
    if (std.ascii.eqlIgnoreCase(name, "backspace")) return .backspace;
    return null;
}

fn parseBracketToken(content: []const u8) KeyParseError!KeyToken {
    if (content.len == 0) return error.InvalidKey;
    var tok = KeyToken{};
    var rest = content;
    while (true) {
        if (rest.len >= 2 and rest[1] == '-') {
            const mod = std.ascii.toLower(rest[0]);
            if (rest.len < 3) return error.InvalidKey;
            if (mod == 'c') {
                tok.ctrl = true;
                rest = rest[2..];
                continue;
            } else if (mod == 'a') {
                tok.alt = true;
                rest = rest[2..];
                continue;
            } else if (mod == 's') {
                tok.shift = true;
                rest = rest[2..];
                continue;
            }
        }
        break;
    }
    if (rest.len == 0) return error.InvalidKey;
    if (parseSpecialName(rest)) |sp| {
        tok.special = sp;
        if (tok.shift and sp != .tab) return error.InvalidKey;
        return tok;
    }
    if (tok.shift) return error.InvalidKey;
    // single printable character
    var view = std.unicode.Utf8View.init(rest) catch return error.InvalidKey;
    var it = view.iterator();
    const cp = it.nextCodepoint() orelse return error.InvalidKey;
    if (it.nextCodepoint() != null) return error.InvalidKey;
    if (cp < 0x21 or cp > 0x7e) return error.InvalidKey;
    tok.ch = cp;
    return tok;
}

fn parseBareToken(token: []const u8) KeyParseError!struct { tokens: [2]KeyToken, len: u8 } {
    if (token.len == 0) return error.InvalidKey;
    if (token[0] == '<' or token[token.len - 1] == '>') {
        if (token.len < 3 or token[0] != '<' or token[token.len - 1] != '>') return error.InvalidKey;
        return .{ .tokens = .{ try parseBracketToken(token[1 .. token.len - 1]), .{} }, .len = 1 };
    }
    // Bare modifier form used by chord syntax such as "C-w h".
    if (token.len >= 3 and token[1] == '-' and
        (token[0] == 'C' or token[0] == 'c' or token[0] == 'A' or token[0] == 'a' or token[0] == 'S' or token[0] == 's'))
    {
        return .{ .tokens = .{ try parseBracketToken(token), .{} }, .len = 1 };
    }
    if (std.mem.indexOfScalar(u8, token, '-') != null) return error.InvalidKey;
    // Multi-character chunks like "gg"/"gt" are two single-character tokens.
    if (token.len == 2 and token[0] >= 0x21 and token[0] <= 0x7e and token[1] >= 0x21 and token[1] <= 0x7e) {
        return .{ .tokens = .{ .{ .ch = token[0] }, .{ .ch = token[1] } }, .len = 2 };
    }
    var view = std.unicode.Utf8View.init(token) catch return error.InvalidKey;
    var it = view.iterator();
    const cp = it.nextCodepoint() orelse return error.InvalidKey;
    if (it.nextCodepoint() != null) return error.InvalidKey;
    if (cp < 0x21 or cp > 0x7e) return error.InvalidKey;
    return .{ .tokens = .{ .{ .ch = cp }, .{} }, .len = 1 };
}

pub fn parseKeySpec(text_input: []const u8) KeyParseError!KeySpec {
    const text = std.mem.trim(u8, text_input, " \t");
    if (text.len == 0) return error.InvalidKey;
    var spec = KeySpec{};
    var it = std.mem.tokenizeAny(u8, text, " \t");
    while (it.next()) |word| {
        const parsed = try parseBareToken(word);
        if (spec.len + parsed.len > 2) return error.InvalidKey;
        for (0..parsed.len) |i| {
            spec.tokens[spec.len + i] = parsed.tokens[i];
        }
        spec.len += parsed.len;
    }
    if (spec.len == 0) return error.InvalidKey;
    return spec;
}

pub fn tokenFromEvent(key: KeyEvent) ?KeyToken {
    switch (key.key) {
        .char => {
            if (key.modifiers.ctrl) {
                const ch = key.ch;
                if (ch > 0x7e) return null;
                return .{ .ch = std.ascii.toLower(@intCast(ch)), .ctrl = true, .alt = key.modifiers.alt, .shift = key.modifiers.shift };
            }
            if (key.modifiers.alt) {
                if (key.ch > 0x7e) return null;
                return .{ .ch = key.ch, .alt = true, .shift = key.modifiers.shift };
            }
            if (key.ch == '\t') {
                return .{ .special = .tab, .shift = key.modifiers.shift };
            }
            if (key.ch == '\r' or key.ch == '\n') return .{ .special = .enter };
            if (key.ch == 0x1b) return .{ .special = .escape };
            if (key.ch == 0x7f) return .{ .special = .backspace };
            if (key.ch < 0x20) return null;
            return .{ .ch = key.ch, .shift = key.modifiers.shift };
        },
        .enter => return .{ .special = .enter, .ctrl = key.modifiers.ctrl, .alt = key.modifiers.alt, .shift = key.modifiers.shift },
        .tab => return .{ .special = .tab, .ctrl = key.modifiers.ctrl, .alt = key.modifiers.alt, .shift = key.modifiers.shift },
        .escape => return .{ .special = .escape },
        .up => return .{ .special = .up, .ctrl = key.modifiers.ctrl, .alt = key.modifiers.alt, .shift = key.modifiers.shift },
        .down => return .{ .special = .down, .ctrl = key.modifiers.ctrl, .alt = key.modifiers.alt, .shift = key.modifiers.shift },
        .left => return .{ .special = .left, .ctrl = key.modifiers.ctrl, .alt = key.modifiers.alt, .shift = key.modifiers.shift },
        .right => return .{ .special = .right, .ctrl = key.modifiers.ctrl, .alt = key.modifiers.alt, .shift = key.modifiers.shift },
        .home => return .{ .special = .home },
        .end => return .{ .special = .end },
        .page_up => return .{ .special = .page_up },
        .page_down => return .{ .special = .page_down },
        .delete => return .{ .special = .delete },
        .backspace => return .{ .special = .backspace },
        .ctrl_c => return .{ .ch = 'c', .ctrl = true },
        .none => return null,
    }
}

pub fn formatKeyToken(tok: KeyToken, buf: []u8) []const u8 {
    if (tok.special) |sp| {
        if (tok.ctrl or tok.alt or tok.shift) {
            var mods: [4]u8 = undefined;
            var n: usize = 0;
            if (tok.ctrl) {
                mods[n] = 'C';
                n += 1;
            }
            if (tok.alt) {
                mods[n] = 'A';
                n += 1;
            }
            if (tok.shift) {
                mods[n] = 'S';
                n += 1;
            }
            var name_buf: [16]u8 = undefined;
            const name = switch (sp) {
                .enter => "Enter",
                .tab => "Tab",
                .escape => "Esc",
                .up => "Up",
                .down => "Down",
                .left => "Left",
                .right => "Right",
                .home => "Home",
                .end => "End",
                .page_up => "PageUp",
                .page_down => "PageDown",
                .delete => "Delete",
                .backspace => "Backspace",
            };
            _ = &name_buf;
            return std.fmt.bufPrint(buf, "<{s}-{s}>", .{ mods[0..n], name }) catch "<key>";
        }
        return switch (sp) {
            .enter => "<Enter>",
            .tab => "<Tab>",
            .escape => "<Esc>",
            .up => "<Up>",
            .down => "<Down>",
            .left => "<Left>",
            .right => "<Right>",
            .home => "<Home>",
            .end => "<End>",
            .page_up => "<PageUp>",
            .page_down => "<PageDown>",
            .delete => "<Delete>",
            .backspace => "<Backspace>",
        };
    }
    if (tok.ctrl or tok.alt or tok.shift) {
        var mods: [4]u8 = undefined;
        var n: usize = 0;
        if (tok.ctrl) {
            mods[n] = 'C';
            n += 1;
        }
        if (tok.alt) {
            mods[n] = 'A';
            n += 1;
        }
        if (tok.shift) {
            mods[n] = 'S';
            n += 1;
        }
        return std.fmt.bufPrint(buf, "<{s}-{c}>", .{ mods[0..n], @as(u8, @intCast(tok.ch)) }) catch "<key>";
    }
    return std.fmt.bufPrint(buf, "{c}", .{@as(u8, @intCast(tok.ch))}) catch "?";
}

pub fn formatKeySpec(spec: KeySpec, buf: []u8) []const u8 {
    var out: [64]u8 = undefined;
    var len: usize = 0;
    var i: usize = 0;
    while (i < spec.len) : (i += 1) {
        var tok_buf: [32]u8 = undefined;
        const ts = formatKeyToken(spec.tokens[i], &tok_buf);
        if (i > 0) {
            // Plain character pairs are shown concatenated ("gg"); chords
            // with special/modifier tokens use a space ("<C-w> h").
            const both_plain_chars = spec.tokens[0].special == null and spec.tokens[1].special == null and
                !spec.tokens[0].ctrl and !spec.tokens[0].alt and !spec.tokens[0].shift and
                !spec.tokens[1].ctrl and !spec.tokens[1].alt and !spec.tokens[1].shift;
            if (!both_plain_chars) {
                out[len] = ' ';
                len += 1;
            }
        }
        @memcpy(out[len .. len + ts.len], ts);
        len += ts.len;
    }
    const n = @min(len, buf.len);
    @memcpy(buf[0..n], out[0..n]);
    return buf[0..n];
}

pub const DefaultBinding = struct {
    context: Context,
    key: []const u8,
    action: ActionId,
};

/// Stage 505 default context table (the single source of truth for defaults).
pub const editor_defaults = [_]DefaultBinding{
    .{ .context = .editor, .key = "h", .action = .move_left },
    .{ .context = .editor, .key = "l", .action = .move_right },
    .{ .context = .editor, .key = "j", .action = .move_down },
    .{ .context = .editor, .key = "k", .action = .move_up },
    .{ .context = .editor, .key = "w", .action = .move_word_forward },
    .{ .context = .editor, .key = "b", .action = .move_word_backward },
    .{ .context = .editor, .key = "e", .action = .move_word_end },
    .{ .context = .editor, .key = "0", .action = .move_line_start },
    .{ .context = .editor, .key = "^", .action = .move_first_non_whitespace },
    .{ .context = .editor, .key = "$", .action = .move_line_end },
    .{ .context = .editor, .key = "G", .action = .jump_bottom },
    .{ .context = .editor, .key = "gg", .action = .jump_top },
    .{ .context = .editor, .key = "x", .action = .delete_char },
    .{ .context = .editor, .key = "i", .action = .enter_insert },
    .{ .context = .editor, .key = "a", .action = .append_insert },
    .{ .context = .editor, .key = "I", .action = .insert_line_start },
    .{ .context = .editor, .key = "A", .action = .append_line_end },
    .{ .context = .editor, .key = "o", .action = .open_line_below },
    .{ .context = .editor, .key = "O", .action = .open_line_above },
};

pub const list_defaults = [_]DefaultBinding{
    .{ .context = .history, .key = "h", .action = .focus_left },
    .{ .context = .history, .key = "l", .action = .focus_right },
    .{ .context = .history, .key = "j", .action = .move_down },
    .{ .context = .history, .key = "k", .action = .move_up },
    .{ .context = .history, .key = "G", .action = .jump_bottom },
    .{ .context = .history, .key = "gg", .action = .jump_top },
    .{ .context = .history, .key = "w", .action = .move_word_forward },
    .{ .context = .history, .key = "b", .action = .move_word_backward },
    .{ .context = .history, .key = "0", .action = .move_line_start },
    .{ .context = .history, .key = "^", .action = .move_first_non_whitespace },
    .{ .context = .history, .key = "$", .action = .move_line_end },
    .{ .context = .history, .key = "v", .action = .enter_visual_char },
    .{ .context = .history, .key = "V", .action = .enter_visual_line },
    .{ .context = .history, .key = "n", .action = .next_held },
    .{ .context = .history, .key = "N", .action = .search_prev },
    .{ .context = .history, .key = "p", .action = .previous_held },
    .{ .context = .history, .key = "x", .action = .toggle_intercept },
    .{ .context = .history, .key = "f", .action = .forward_held },
    .{ .context = .history, .key = "F", .action = .clone_fuzzer },
    .{ .context = .history, .key = "d", .action = .drop_held },
    .{ .context = .history, .key = "a", .action = .forward_all },
    .{ .context = .history, .key = "e", .action = .edit_held },
    .{ .context = .history, .key = "i", .action = .edit_held },
    .{ .context = .history, .key = "r", .action = .open_repeater },
    .{ .context = .history, .key = "yy", .action = .yank },
    .{ .context = .history, .key = "<C-d>", .action = .scroll_half_down },
    .{ .context = .history, .key = "<C-u>", .action = .scroll_half_up },
    .{ .context = .history, .key = "<C-f>", .action = .scroll_page_down },
    .{ .context = .history, .key = "<C-b>", .action = .scroll_page_up },
    .{ .context = .history, .key = "t1", .action = .select_repeater_instance_1 },
    .{ .context = .history, .key = "t2", .action = .select_repeater_instance_2 },
    .{ .context = .history, .key = "t3", .action = .select_repeater_instance_3 },
    .{ .context = .history, .key = "t4", .action = .select_repeater_instance_4 },
    .{ .context = .history, .key = "t5", .action = .select_repeater_instance_5 },
    .{ .context = .history, .key = "t6", .action = .select_repeater_instance_6 },
    .{ .context = .history, .key = "tq", .action = .close_repeater_tab },
};

pub const results_defaults = [_]DefaultBinding{
    .{ .context = .results, .key = "s", .action = .cycle_sort },
};

pub const global_defaults = [_]DefaultBinding{
    .{ .context = .global, .key = "<C-s>", .action = .repeater_send },
    .{ .context = .global, .key = "<C-Enter>", .action = .repeater_send },
    .{ .context = .global, .key = "<A-Enter>", .action = .repeater_send },
    .{ .context = .global, .key = "<Tab>", .action = .cycle_focus },
    .{ .context = .global, .key = "<S-Tab>", .action = .cycle_focus_previous },
    .{ .context = .global, .key = "C-w h", .action = .focus_left },
    .{ .context = .global, .key = "C-w l", .action = .focus_right },
    .{ .context = .global, .key = "C-w k", .action = .focus_up },
    .{ .context = .global, .key = "C-w j", .action = .focus_down },
    .{ .context = .global, .key = "C-w w", .action = .cycle_focus },
    .{ .context = .global, .key = "gt", .action = .next_workspace },
    .{ .context = .global, .key = "gT", .action = .previous_workspace },
    .{ .context = .global, .key = "1", .action = .select_workspace_1 },
    .{ .context = .global, .key = "2", .action = .select_workspace_2 },
    .{ .context = .global, .key = "3", .action = .select_workspace_3 },
    .{ .context = .global, .key = "4", .action = .select_workspace_4 },
    .{ .context = .global, .key = "5", .action = .select_workspace_5 },
    .{ .context = .global, .key = "6", .action = .select_workspace_6 },
    .{ .context = .global, .key = "/", .action = .open_action_dock },
    .{ .context = .global, .key = ":", .action = .open_command_dock },
    .{ .context = .global, .key = "<C-c>", .action = .quit },
    .{ .context = .global, .key = "q", .action = .close_context },
    .{ .context = .global, .key = "v", .action = .enter_visual_char },
    .{ .context = .global, .key = "V", .action = .enter_visual_line },
};

const results_all = list_defaults ++ results_defaults;

pub const DEFAULTS = editor_defaults ++ list_defaults ++ results_defaults ++ global_defaults;

pub fn defaultsForContext(ctx: Context) []const DefaultBinding {
    return switch (ctx) {
        .editor => &editor_defaults,
        .history, .settings => &list_defaults,
        .results => &results_all,
        .global => &global_defaults,
        .dock => &[_]DefaultBinding{},
    };
}

pub const max_bindings: usize = 128;

pub const OverrideEntry = struct {
    context: Context,
    spec: KeySpec,
    action: ActionSpec,
    line: u32 = 0,
    key_text: [32]u8 = undefined,
    key_len: u8 = 0,

    pub fn keySlice(self: *const OverrideEntry) []const u8 {
        return self.key_text[0..self.key_len];
    }
};

pub const Keymap = struct {
    entries: [max_bindings]OverrideEntry = undefined,
    len: usize = 0,

    pub fn clear(self: *Keymap) void {
        self.len = 0;
    }

    pub fn addParse(self: *Keymap, context_name: []const u8, key_text: []const u8, action_text: []const u8, line: u32) ?[]const u8 {
        if (self.len >= max_bindings) return "Too many keybinding entries (maximum 128)";
        const ctx = Context.fromString(context_name) orelse return "Unknown keybinding context";
        const spec = parseKeySpec(key_text) catch return "Unknown keybinding key token";
        const action = parseActionSpec(action_text) orelse return "Unknown keybinding action";
        var e = OverrideEntry{
            .context = ctx,
            .spec = spec,
            .action = action,
            .line = line,
        };
        const kn = @min(key_text.len, e.key_text.len);
        @memcpy(e.key_text[0..kn], key_text[0..kn]);
        e.key_len = @intCast(kn);
        self.entries[self.len] = e;
        self.len += 1;
        return null;
    }

    fn findInUser(self: *const Keymap, ctx: Context, seq: KeySpec) union(enum) { none, pending, exact: OverrideEntry, defer_ctx } {
        var pending = false;
        for (self.entries[0..self.len]) |e| {
            if (e.context != ctx) continue;
            if (seq.eql(e.spec)) return .{ .exact = e };
            if (seq.isPrefixOf(e.spec)) pending = true;
        }
        if (pending) return .pending;
        return .none;
    }

    fn findInDefaults(ctx: Context, seq: KeySpec) union(enum) { none, pending, exact: ActionId } {
        var pending = false;
        for (defaultsForContext(ctx)) |d| {
            const spec = parseKeySpec(d.key) catch continue;
            if (seq.eql(spec)) return .{ .exact = d.action };
            if (seq.isPrefixOf(spec)) pending = true;
        }
        if (pending) return .pending;
        return .none;
    }

    fn keyIsOverridden(self: *const Keymap, ctx: Context, spec: KeySpec) bool {
        for (self.entries[0..self.len]) |e| {
            if (e.context == ctx and e.spec.eql(spec)) return true;
        }
        return false;
    }

    fn keyIsUnbound(self: *const Keymap, ctx: Context, spec: KeySpec) bool {
        for (self.entries[0..self.len]) |e| {
            if (e.context == ctx and e.spec.eql(spec)) {
                return e.action == .unbound;
            }
        }
        return false;
    }

    fn lookupLayer(self: *const Keymap, ctx: Context, seq: KeySpec) union(enum) { none, pending, action: ActionId, unbound } {
        switch (self.findInUser(ctx, seq)) {
            .exact => |e| {
                return switch (e.action) {
                    .action => |a| .{ .action = a },
                    .unbound => .unbound,
                };
            },
            .pending => return .pending,
            .none => {},
            .defer_ctx => {},
        }
        switch (findInDefaults(ctx, seq)) {
            .exact => |a| {
                // A user unbound/override for the exact key suppresses the default.
                // (Exact user entries were already handled above; this branch is
                // reached only when the key is not overridden in this layer.)
                return .{ .action = a };
            },
            .pending => {
                // If the pending default prefix is overridden/unbound, ignore it.
                for (defaultsForContext(ctx)) |d| {
                    const spec = parseKeySpec(d.key) catch continue;
                    if (seq.isPrefixOf(spec) and self.keyIsOverridden(ctx, spec)) {
                        if (self.keyIsUnbound(ctx, spec)) continue;
                    }
                    return .pending;
                }
                return .none;
            },
            .none => return .none,
        }
    }

    pub const Resolution = union(enum) {
        none,
        pending,
        action: ActionId,
        unbound,
    };

    /// Resolves a key sequence with Stage 505 context fall-through:
    /// user active-context binding > user global binding > context defaults >
    /// fallback list defaults > global defaults. A user "unbound" entry
    /// suppresses that layer and falls through to the next context; a global
    /// unbound entry suppresses the global default.
    pub fn resolve(self: *const Keymap, ctx_in: Context, seq: KeySpec) Resolution {
        var skip_ctx_defaults = false;
        if (ctx_in != .global) {
            switch (self.findInUser(ctx_in, seq)) {
                .exact => |e| switch (e.action) {
                    .action => |a| return .{ .action = a },
                    .unbound => {
                        skip_ctx_defaults = true;
                    },
                },
                .pending => return .pending,
                .none, .defer_ctx => {},
            }
        }
        if (ctx_in != .global) {
            switch (self.findInUser(.global, seq)) {
                .exact => |e| return switch (e.action) {
                    .action => |a| .{ .action = a },
                    .unbound => .unbound,
                },
                .pending => return .pending,
                .none, .defer_ctx => {},
            }
        } else {
            switch (self.findInUser(.global, seq)) {
                .exact => |e| return switch (e.action) {
                    .action => |a| .{ .action = a },
                    .unbound => .unbound,
                },
                .pending => return .pending,
                .none, .defer_ctx => {},
            }
        }

        if (!skip_ctx_defaults and ctx_in != .global) {
            switch (findInDefaults(ctx_in, seq)) {
                .exact => |a| return .{ .action = a },
                .pending => return .pending,
                .none => {},
            }
        }
        if (ctx_in == .editor or ctx_in == .results or ctx_in == .settings) {
            switch (findInDefaults(.history, seq)) {
                .exact => |a| return .{ .action = a },
                .pending => return .pending,
                .none => {},
            }
        }
        switch (findInDefaults(.global, seq)) {
            .exact => |a| return .{ .action = a },
            .pending => return .pending,
            .none => {},
        }
        if (skip_ctx_defaults) return .unbound;
        return .none;
    }
};

pub const Accumulator = struct {
    tokens: [2]KeyToken = .{ .{}, .{} },
    len: u8 = 0,
    last_press_ms: i64 = 0,
    timeout_ms: i64 = 500,

    pub fn reset(self: *Accumulator) void {
        self.len = 0;
    }

    pub fn push(self: *Accumulator, tok: KeyToken, now_ms: i64) void {
        if (self.len > 0 and now_ms - self.last_press_ms > self.timeout_ms) self.len = 0;
        if (self.len < 2) {
            self.tokens[self.len] = tok;
            self.len += 1;
        } else {
            self.tokens[0] = tok;
            self.len = 1;
        }
        self.last_press_ms = now_ms;
    }

    pub fn spec(self: *const Accumulator) KeySpec {
        return .{ .tokens = self.tokens, .len = self.len };
    }
};

pub const ValidationIssue = struct {
    line: u32,
    message: []const u8,
};

/// Validates an override list: syntax, unknown tokens, and ambiguous chord
/// prefixes against the defaults. Returns the first issue with its source
/// line (0 when constructed programmatically).
pub fn validateOverrides(allocator: std.mem.Allocator, entries: []const struct { context: []const u8, key: []const u8, action: []const u8, line: u32 }) ?ValidationIssue {
    _ = allocator;
    var map = Keymap{};
    for (entries) |entry| {
        if (map.addParse(entry.context, entry.key, entry.action, entry.line)) |msg| {
            return .{ .line = entry.line, .message = msg };
        }
    }
    return validateMapConflicts(&map);
}

pub fn validateMapConflicts(map: *const Keymap) ?ValidationIssue {
    // Effective chord bindings: defaults (unless overridden/unbound by a user
    // entry for the same context or global) plus user chords.
    var chords: [256]KeySpec = undefined;
    var chord_lines: [256]u32 = undefined;
    var chord_ctx: [256]Context = undefined;
    var cn: usize = 0;
    for (DEFAULTS) |d| {
        const spec = parseKeySpec(d.key) catch continue;
        if (spec.len != 2) continue;
        var overridden = false;
        for (map.entries[0..map.len]) |e| {
            if ((e.context == d.context or e.context == .global) and e.spec.eql(spec)) {
                overridden = true;
                break;
            }
        }
        if (overridden) continue;
        if (cn < chords.len) {
            chords[cn] = spec;
            chord_lines[cn] = 0;
            chord_ctx[cn] = d.context;
            cn += 1;
        }
    }
    for (map.entries[0..map.len]) |e| {
        if (e.action == .unbound) continue;
        if (e.spec.len == 2 and cn < chords.len) {
            chords[cn] = e.spec;
            chord_lines[cn] = e.line;
            chord_ctx[cn] = e.context;
            cn += 1;
        }
    }

    // Any non-unbound user single-token binding that shares its first token
    // with an effective chord is an ambiguous prefix.
    for (map.entries[0..map.len]) |e| {
        if (e.action == .unbound or e.spec.len != 1) continue;
        for (chords[0..cn]) |ch| {
            if (KeyToken.eql(e.spec.tokens[0], ch.tokens[0])) {
                return .{ .line = e.line, .message = "Ambiguous keybinding prefix conflict" };
            }
        }
    }

    // Any user chord whose first token is an effective single-token default
    // would block that default with a timing-dependent wait.
    for (map.entries[0..map.len]) |e| {
        if (e.action == .unbound or e.spec.len != 2) continue;
        for (DEFAULTS) |d| {
            const spec = parseKeySpec(d.key) catch continue;
            if (spec.len != 1) continue;
            if (!KeyToken.eql(e.spec.tokens[0], spec.tokens[0])) continue;
            var overridden = false;
            for (map.entries[0..map.len]) |u| {
                if (u.context == d.context and u.spec.eql(spec)) {
                    overridden = true;
                    break;
                }
            }
            if (!overridden) {
                return .{ .line = e.line, .message = "Ambiguous keybinding prefix conflict" };
            }
        }
    }
    return null;
}

pub fn defaultBindingCount() usize {
    return DEFAULTS.len;
}

/// Returns the default binding list as display lines for Settings/help.
pub fn defaultBindings() []const DefaultBinding {
    return &DEFAULTS;
}

/// Builds the runtime Keymap from config strings. Returns an error message
/// when validation fails (the caller keeps the previous map).
pub fn buildKeymapFromConfig(map: *Keymap, entries: anytype) ?[]const u8 {
    var candidate = Keymap{};
    for (entries) |e| {
        if (candidate.addParse(e.context, e.key, e.action, @intCast(e.key_line))) |msg| return msg;
    }
    if (validateMapConflicts(&candidate)) |issue| return issue.message;
    map.* = candidate;
    return null;
}
