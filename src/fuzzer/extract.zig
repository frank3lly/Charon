const std = @import("std");

// Spec 402: bounded one-group regex engine for response extraction.
// All matching state is inline: init compiles the pattern into fixed-size
// AST and bytecode pools, and matchFirst performs zero heap allocations.
// Every match runs under a deterministic step budget; oversized subjects
// are truncated at max_subject_bytes and counted.

pub const max_pattern_len: usize = 128;
pub const max_subject_bytes: usize = 256 * 1024;
pub const max_extract_bytes: usize = 128;
pub const max_steps: usize = 500_000;
pub const max_code: usize = 1024;
pub const max_nodes: usize = 256;
pub const max_classes: usize = 16;
pub const max_repeat: usize = 128;
pub const max_alt_branches: usize = 64;
pub const max_stack_frames: usize = 512;

pub const ExtractError = error{
    EmptyPattern,
    PatternTooLong,
    TooManyCaptureGroups,
    UnsupportedConstruct,
    InvalidPattern,
    PatternTooComplex,
};

pub fn describeError(err: ExtractError) []const u8 {
    return switch (err) {
        error.EmptyPattern => "extract pattern is empty",
        error.PatternTooLong => "extract pattern exceeds 128 bytes",
        error.TooManyCaptureGroups => "extract pattern allows at most one capture group",
        error.UnsupportedConstruct => "extract pattern uses an unsupported construct",
        error.InvalidPattern => "extract pattern is invalid",
        error.PatternTooComplex => "extract pattern is too complex",
    };
}

const none: u16 = 0xFFFF;
const sentinel_pos: u32 = std.math.maxInt(u32);
const unbounded_repeat: u16 = 0xFFFF;

const Tag = enum(u8) {
    empty,
    literal,
    any,
    class,
    bol,
    eol,
    seq,
    alt,
    repeat,
    capture,
};

const Node = struct {
    tag: Tag = .empty,
    /// literal byte, class index, child node, or first child of seq/alt.
    a: u16 = 0,
    /// repeat min.
    b: u16 = 0,
    /// repeat max (unbounded_repeat = no upper bound).
    c: u16 = 0,
    /// Sibling link for seq children and alt branches.
    next: u16 = none,
};

const Op = enum(u8) {
    literal,
    any,
    class,
    bol,
    eol,
    split,
    jmp,
    save,
    match,
};

const Inst = struct {
    op: Op = .match,
    x: u16 = 0,
    y: u16 = 0,
};

pub const ExtractPattern = struct {
    pattern: [max_pattern_len]u8 = [_]u8{0} ** max_pattern_len,
    pattern_len: u16 = 0,
    nodes: [max_nodes]Node = [_]Node{.{}} ** max_nodes,
    node_count: u16 = 0,
    classes: [max_classes][32]u8 = [_][32]u8{[_]u8{0} ** 32} ** max_classes,
    class_count: u8 = 0,
    code: [max_code]Inst = [_]Inst{.{}} ** max_code,
    code_len: u16 = 0,
    has_group: bool = false,
    first_literal: ?u8 = null,
    anchored_start: bool = false,
    oversized_subject_count: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    step_limit_hits: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),

    pub fn init(allocator: std.mem.Allocator, pattern_str: []const u8) ExtractError!ExtractPattern {
        _ = allocator;
        if (pattern_str.len == 0) return error.EmptyPattern;
        if (pattern_str.len > max_pattern_len) return error.PatternTooLong;

        var self = ExtractPattern{};
        @memcpy(self.pattern[0..pattern_str.len], pattern_str);
        self.pattern_len = @intCast(pattern_str.len);

        var parser = Parser{ .out = &self };
        const root = try parser.parseAlt();
        if (parser.pos != pattern_str.len) return error.InvalidPattern;
        self.has_group = parser.capture_count == 1;

        var compiler = Compiler{ .out = &self };
        _ = try compiler.emit(.{ .op = .save, .x = 0 });
        try compiler.compileNode(root);
        _ = try compiler.emit(.{ .op = .save, .x = 1 });
        _ = try compiler.emit(.{ .op = .match });

        self.first_literal = self.leadingLiteral(root);
        self.anchored_start = self.leadingBol(root);
        return self;
    }

    pub fn patternSlice(self: *const ExtractPattern) []const u8 {
        return self.pattern[0..self.pattern_len];
    }

    /// Searches the subject for the first match; returns the capture group
    /// (or the whole match when the pattern has no group) as a slice into
    /// `subject`. Zero allocation; bounded by max_subject_bytes and
    /// max_steps.
    pub fn matchFirst(self: *const ExtractPattern, subject: []const u8) ?[]const u8 {
        var effective = subject;
        if (subject.len > max_subject_bytes) {
            _ = @constCast(&self.oversized_subject_count).fetchAdd(1, .monotonic);
            effective = subject[0..max_subject_bytes];
        }
        if (self.code_len == 0) return null;

        var steps: usize = 0;
        var hit_limit = false;
        var start: usize = 0;
        while (start <= effective.len) {
            if (self.first_literal) |lit| {
                const found = std.mem.indexOfScalarPos(u8, effective, start, lit) orelse return null;
                start = found;
            }
            if (self.matchAt(effective, start, &steps, &hit_limit)) |span| {
                return effective[span.start..span.end];
            }
            if (hit_limit) {
                _ = @constCast(&self.step_limit_hits).fetchAdd(1, .monotonic);
                return null;
            }
            if (self.anchored_start) break;
            if (start == effective.len) break;
            start += 1;
        }
        return null;
    }

    fn leadingLiteral(self: *const ExtractPattern, idx: u16) ?u8 {
        const node = self.nodes[idx];
        return switch (node.tag) {
            .literal => @intCast(node.a),
            .capture => self.leadingLiteral(node.a),
            .repeat => if (node.b >= 1) self.leadingLiteral(node.a) else null,
            .seq => blk: {
                var c = node.a;
                while (c != none) {
                    const child = self.nodes[c];
                    if (child.tag != .empty) break :blk self.leadingLiteral(c);
                    c = child.next;
                }
                break :blk null;
            },
            else => null,
        };
    }

    fn leadingBol(self: *const ExtractPattern, idx: u16) bool {
        const node = self.nodes[idx];
        return switch (node.tag) {
            .bol => true,
            .capture => self.leadingBol(node.a),
            .seq => blk: {
                var c = node.a;
                while (c != none) {
                    const child = self.nodes[c];
                    if (child.tag != .empty) break :blk self.leadingBol(c);
                    c = child.next;
                }
                break :blk false;
            },
            else => false,
        };
    }

    const Span = struct { start: usize, end: usize };
    const Frame = struct {
        pc: u16,
        pos: u32,
        saves: [4]u32,
    };

    fn matchAt(
        self: *const ExtractPattern,
        subject: []const u8,
        start: usize,
        steps: *usize,
        hit_limit: *bool,
    ) ?Span {
        var stack: [max_stack_frames]Frame = undefined;
        var sp: usize = 0;
        var saves = [4]u32{ sentinel_pos, sentinel_pos, sentinel_pos, sentinel_pos };
        var pc: usize = 0;
        var pos: usize = start;

        while (true) {
            if (steps.* >= max_steps) {
                hit_limit.* = true;
                return null;
            }
            steps.* += 1;

            const inst = self.code[pc];
            var failed = false;
            switch (inst.op) {
                .literal => {
                    if (pos < subject.len and subject[pos] == @as(u8, @intCast(inst.x))) {
                        pos += 1;
                        pc += 1;
                    } else failed = true;
                },
                .any => {
                    if (pos < subject.len and subject[pos] != '\n') {
                        pos += 1;
                        pc += 1;
                    } else failed = true;
                },
                .class => {
                    if (pos < subject.len) {
                        const byte = subject[pos];
                        const bm = &self.classes[@intCast(inst.x)];
                        if ((bm[byte >> 3] & (@as(u8, 1) << @intCast(byte & 7))) != 0) {
                            pos += 1;
                            pc += 1;
                        } else failed = true;
                    } else failed = true;
                },
                .bol => {
                    if (pos == 0) pc += 1 else failed = true;
                },
                .eol => {
                    if (pos == subject.len) pc += 1 else failed = true;
                },
                .split => {
                    if (sp >= stack.len) {
                        hit_limit.* = true;
                        return null;
                    }
                    stack[sp] = .{ .pc = inst.y, .pos = @intCast(pos), .saves = saves };
                    sp += 1;
                    pc = inst.x;
                },
                .jmp => pc = inst.x,
                .save => {
                    saves[@intCast(inst.x)] = @intCast(pos);
                    pc += 1;
                },
                .match => {
                    const s_pos = if (self.has_group) saves[2] else saves[0];
                    const e_pos = if (self.has_group) saves[3] else saves[1];
                    if (s_pos == sentinel_pos or e_pos == sentinel_pos or e_pos < s_pos) return null;
                    return .{ .start = @intCast(s_pos), .end = @intCast(e_pos) };
                },
            }

            if (failed) {
                if (sp == 0) return null;
                sp -= 1;
                const frame = stack[sp];
                pc = frame.pc;
                pos = frame.pos;
                saves = frame.saves;
            }
        }
    }
};

const Parser = struct {
    out: *ExtractPattern,
    pos: usize = 0,
    capture_count: u8 = 0,

    fn peek(self: *const Parser) ?u8 {
        if (self.pos >= self.out.pattern_len) return null;
        return self.out.pattern[self.pos];
    }

    fn addNode(self: *Parser, node: Node) ExtractError!u16 {
        if (self.out.node_count >= max_nodes) return error.PatternTooComplex;
        const idx = self.out.node_count;
        self.out.nodes[idx] = node;
        self.out.node_count += 1;
        return idx;
    }

    fn addClass(self: *Parser, bitmap: [32]u8) ExtractError!u16 {
        if (self.out.class_count >= max_classes) return error.PatternTooComplex;
        const idx = self.out.class_count;
        self.out.classes[idx] = bitmap;
        self.out.class_count += 1;
        return idx;
    }

    fn parseAlt(self: *Parser) ExtractError!u16 {
        const first_branch = try self.parseSeq();
        if (self.peek() != '|') return first_branch;

        var last_branch = first_branch;
        while (self.peek() == '|') {
            self.pos += 1;
            const branch = try self.parseSeq();
            self.out.nodes[last_branch].next = branch;
            last_branch = branch;
        }
        return self.addNode(.{ .tag = .alt, .a = first_branch });
    }

    fn parseSeq(self: *Parser) ExtractError!u16 {
        var head: u16 = none;
        var tail: u16 = none;
        var count: usize = 0;
        while (self.peek()) |ch| {
            if (ch == ')' or ch == '|') break;
            const child = try self.parseRepeat();
            if (head == none) {
                head = child;
            } else {
                self.out.nodes[tail].next = child;
            }
            tail = child;
            count += 1;
        }
        if (count == 0) return self.addNode(.{ .tag = .empty });
        if (count == 1) return head;
        return self.addNode(.{ .tag = .seq, .a = head });
    }

    fn parseRepeat(self: *Parser) ExtractError!u16 {
        var child = try self.parseAtom();
        const ch = self.peek() orelse return child;

        if (ch == '*' or ch == '+' or ch == '?') {
            self.pos += 1;
            const min: u16 = if (ch == '+') 1 else 0;
            const max: u16 = if (ch == '?') 1 else unbounded_repeat;
            child = try self.addNode(.{ .tag = .repeat, .a = child, .b = min, .c = max });
            if (self.peek()) |after| {
                if (after == '*' or after == '+' or after == '?' or after == '{') return error.InvalidPattern;
            }
            return child;
        }

        if (ch == '{') {
            self.pos += 1;
            const min = try self.parseBraceNumber();
            var max: u16 = min;
            if (self.peek() == ',') {
                self.pos += 1;
                if (self.peek() == '}') {
                    max = unbounded_repeat;
                } else {
                    max = try self.parseBraceNumber();
                }
            }
            if (self.peek() != '}') return error.InvalidPattern;
            self.pos += 1;
            if (max != unbounded_repeat and max < min) return error.InvalidPattern;
            if (min > max_repeat or (max != unbounded_repeat and max > max_repeat)) return error.PatternTooComplex;
            if (min == 0 and max == 0) return child;
            child = try self.addNode(.{ .tag = .repeat, .a = child, .b = min, .c = max });
            if (self.peek()) |after| {
                if (after == '*' or after == '+' or after == '?' or after == '{') return error.InvalidPattern;
            }
            return child;
        }

        return child;
    }

    fn parseBraceNumber(self: *Parser) ExtractError!u16 {
        const ch = self.peek() orelse return error.InvalidPattern;
        if (ch < '0' or ch > '9') return error.InvalidPattern;
        var value: u32 = 0;
        while (self.peek()) |d| {
            if (d < '0' or d > '9') break;
            self.pos += 1;
            value = value * 10 + (d - '0');
            if (value > 65535) return error.PatternTooComplex;
        }
        return @intCast(value);
    }

    fn parseAtom(self: *Parser) ExtractError!u16 {
        const ch = self.peek() orelse return error.InvalidPattern;
        switch (ch) {
            '(' => {
                if (self.pos + 1 < self.out.pattern_len and self.out.pattern[self.pos + 1] == '?') {
                    return error.UnsupportedConstruct;
                }
                if (self.capture_count >= 1) return error.TooManyCaptureGroups;
                self.capture_count += 1;
                self.pos += 1;
                const inner = try self.parseAlt();
                if (self.peek() != ')') return error.InvalidPattern;
                self.pos += 1;
                return self.addNode(.{ .tag = .capture, .a = inner });
            },
            '[' => return self.parseClass(),
            '.' => {
                self.pos += 1;
                return self.addNode(.{ .tag = .any });
            },
            '^' => {
                self.pos += 1;
                return self.addNode(.{ .tag = .bol });
            },
            '$' => {
                self.pos += 1;
                return self.addNode(.{ .tag = .eol });
            },
            '\\' => {
                self.pos += 1;
                return self.parseEscapeOutside();
            },
            '*', '+', '?', '{' => return error.InvalidPattern,
            ')', '|' => return error.InvalidPattern,
            else => {
                self.pos += 1;
                return self.addNode(.{ .tag = .literal, .a = ch });
            },
        }
    }

    fn parseEscapeOutside(self: *Parser) ExtractError!u16 {
        const ch = self.peek() orelse return error.InvalidPattern;
        self.pos += 1;
        switch (ch) {
            'd', 'w', 's' => {
                const bm = makeShorthandBitmap(ch);
                return self.addNode(.{ .tag = .class, .a = try self.addClass(bm) });
            },
            'D', 'W', 'S' => {
                var bm = makeShorthandBitmap(std.ascii.toLower(ch));
                invertBitmap(&bm);
                return self.addNode(.{ .tag = .class, .a = try self.addClass(bm) });
            },
            '1'...'9' => return error.UnsupportedConstruct,
            'n' => return self.addNode(.{ .tag = .literal, .a = '\n' }),
            'r' => return self.addNode(.{ .tag = .literal, .a = '\r' }),
            't' => return self.addNode(.{ .tag = .literal, .a = '\t' }),
            else => {
                if (std.ascii.isAlphabetic(ch)) return error.UnsupportedConstruct;
                return self.addNode(.{ .tag = .literal, .a = ch });
            },
        }
    }

    const ClassAtom = union(enum) {
        byte: u8,
        bitmap: [32]u8,
    };

    fn parseClassAtom(self: *Parser) ExtractError!ClassAtom {
        const ch = self.peek() orelse return error.InvalidPattern;
        self.pos += 1;
        if (ch != '\\') return .{ .byte = ch };
        const esc = self.peek() orelse return error.InvalidPattern;
        self.pos += 1;
        switch (esc) {
            'd', 'w', 's' => return .{ .bitmap = makeShorthandBitmap(esc) },
            'D', 'W', 'S' => {
                var bm = makeShorthandBitmap(std.ascii.toLower(esc));
                invertBitmap(&bm);
                return .{ .bitmap = bm };
            },
            '1'...'9' => return error.UnsupportedConstruct,
            'n' => return .{ .byte = '\n' },
            'r' => return .{ .byte = '\r' },
            't' => return .{ .byte = '\t' },
            else => return .{ .byte = esc },
        }
    }

    fn parseClass(self: *Parser) ExtractError!u16 {
        // consume '['
        self.pos += 1;
        var negate = false;
        if (self.peek() == '^') {
            negate = true;
            self.pos += 1;
        }

        var bm = [_]u8{0} ** 32;
        var items: usize = 0;
        while (true) {
            const ch = self.peek() orelse return error.InvalidPattern;
            if (ch == ']') {
                self.pos += 1;
                break;
            }
            const atom = try self.parseClassAtom();
            switch (atom) {
                .byte => |start_byte| {
                    if (self.peek() == '-' and self.pos + 1 < self.out.pattern_len and self.out.pattern[self.pos + 1] != ']') {
                        self.pos += 1;
                        const end_atom = try self.parseClassAtom();
                        const end_byte: u8 = switch (end_atom) {
                            .byte => |b| b,
                            .bitmap => return error.InvalidPattern,
                        };
                        if (start_byte > end_byte) return error.InvalidPattern;
                        var v: usize = start_byte;
                        while (v <= end_byte) : (v += 1) setBitmapBit(&bm, @intCast(v));
                    } else {
                        setBitmapBit(&bm, start_byte);
                    }
                    items += 1;
                },
                .bitmap => |sub| {
                    for (0..32) |i| bm[i] |= sub[i];
                    items += 1;
                },
            }
        }
        if (items == 0) return error.InvalidPattern;
        if (negate) invertBitmap(&bm);
        return self.addNode(.{ .tag = .class, .a = try self.addClass(bm) });
    }
};

fn setBitmapBit(bm: *[32]u8, byte: u8) void {
    bm[byte >> 3] |= @as(u8, 1) << @intCast(byte & 7);
}

fn invertBitmap(bm: *[32]u8) void {
    for (bm) |*b| b.* = ~b.*;
}

fn makeShorthandBitmap(kind: u8) [32]u8 {
    var bm = [_]u8{0} ** 32;
    switch (kind) {
        'd' => for ('0'..'9' + 1) |c| setBitmapBit(&bm, @intCast(c)),
        'w' => for ('a'..'z' + 1) |c| setBitmapBit(&bm, @intCast(c)),
        's' => for (" \t\r\n\x0b\x0c") |c| setBitmapBit(&bm, c),
        else => unreachable,
    }
    if (kind == 'w') {
        for ('A'..'Z' + 1) |c| setBitmapBit(&bm, @intCast(c));
        for ('0'..'9' + 1) |c| setBitmapBit(&bm, @intCast(c));
        setBitmapBit(&bm, '_');
    }
    return bm;
}

const Compiler = struct {
    out: *ExtractPattern,

    fn emit(self: *Compiler, inst: Inst) ExtractError!u16 {
        if (self.out.code_len >= max_code) return error.PatternTooComplex;
        const idx = self.out.code_len;
        self.out.code[idx] = inst;
        self.out.code_len += 1;
        return idx;
    }

    fn compileNode(self: *Compiler, idx: u16) ExtractError!void {
        const node = self.out.nodes[idx];
        switch (node.tag) {
            .empty => {},
            .literal => _ = try self.emit(.{ .op = .literal, .x = node.a }),
            .any => _ = try self.emit(.{ .op = .any }),
            .class => _ = try self.emit(.{ .op = .class, .x = node.a }),
            .bol => _ = try self.emit(.{ .op = .bol }),
            .eol => _ = try self.emit(.{ .op = .eol }),
            .seq => {
                var c = node.a;
                while (c != none) {
                    try self.compileNode(c);
                    c = self.out.nodes[c].next;
                }
            },
            .capture => {
                _ = try self.emit(.{ .op = .save, .x = 2 });
                try self.compileNode(node.a);
                _ = try self.emit(.{ .op = .save, .x = 3 });
            },
            .alt => try self.compileAlt(node.a),
            .repeat => {
                const child = node.a;
                const min = node.b;
                const max = node.c;
                if (min > max_repeat or (max != unbounded_repeat and max > max_repeat)) {
                    return error.PatternTooComplex;
                }
                var i: u16 = 0;
                while (i < min) : (i += 1) {
                    try self.compileNode(child);
                }
                if (max == unbounded_repeat) {
                    try self.compileStar(child);
                } else {
                    while (i < max) : (i += 1) {
                        try self.compileOptional(child);
                    }
                }
            },
        }
    }

    fn compileStar(self: *Compiler, child: u16) ExtractError!void {
        const split_idx = try self.emit(.{ .op = .split });
        const body_start = self.out.code_len;
        self.out.code[split_idx].x = body_start;
        try self.compileNode(child);
        _ = try self.emit(.{ .op = .jmp, .x = split_idx });
        self.out.code[split_idx].y = self.out.code_len;
    }

    fn compileOptional(self: *Compiler, child: u16) ExtractError!void {
        const split_idx = try self.emit(.{ .op = .split });
        self.out.code[split_idx].x = self.out.code_len;
        try self.compileNode(child);
        self.out.code[split_idx].y = self.out.code_len;
    }

    fn compileAlt(self: *Compiler, first_branch: u16) ExtractError!void {
        var cur = first_branch;
        var jmps: [max_alt_branches]u16 = undefined;
        var jmp_count: usize = 0;

        while (self.out.nodes[cur].next != none) {
            const next_branch = self.out.nodes[cur].next;
            const split_idx = try self.emit(.{ .op = .split });
            self.out.code[split_idx].x = self.out.code_len;
            try self.compileNode(cur);
            if (jmp_count >= max_alt_branches) return error.PatternTooComplex;
            const jmp_idx = try self.emit(.{ .op = .jmp });
            jmps[jmp_count] = jmp_idx;
            jmp_count += 1;
            self.out.code[split_idx].y = self.out.code_len;
            cur = next_branch;
        }
        try self.compileNode(cur);

        const end = self.out.code_len;
        for (jmps[0..jmp_count]) |j| self.out.code[j].x = end;
    }
};

// ---------------------------------------------------------------------------
// Unit tests (Spec 402)
// ---------------------------------------------------------------------------

test "extract: captures the single group from fixture responses" {
    const pattern = try ExtractPattern.init(std.testing.allocator, "value=\"([^\"]+)\"");
    const subject = "<input name=\"csrf\" value=\"ABC123\" type=\"hidden\">";
    try std.testing.expectEqualStrings("ABC123", pattern.matchFirst(subject).?);
    try std.testing.expect(pattern.matchFirst("<input name=\"nothing\">") == null);
    try std.testing.expectEqual(@as(u64, 0), pattern.step_limit_hits.load(.monotonic));
}

test "extract: patterns without a group return the whole match" {
    const pattern = try ExtractPattern.init(std.testing.allocator, "csrf[0-9]+");
    try std.testing.expectEqualStrings("csrf42", pattern.matchFirst("token=csrf42&x=1").?);
    try std.testing.expect(pattern.matchFirst("no match") == null);
}

test "extract: alternation, anchors, quantifiers, shorthand classes" {
    const alt = try ExtractPattern.init(std.testing.allocator, "(cat|dog)");
    try std.testing.expectEqualStrings("dog", alt.matchFirst("a dog here").?);
    try std.testing.expect(alt.matchFirst("bird") == null);

    const anchored = try ExtractPattern.init(std.testing.allocator, "^HTTP/[0-9]+\\.[0-9]+ ([0-9]{3})");
    try std.testing.expectEqualStrings("404", anchored.matchFirst("HTTP/1.1 404 Not Found").?);
    try std.testing.expect(anchored.matchFirst("x HTTP/1.1 200 OK") == null);

    const words = try ExtractPattern.init(std.testing.allocator, "token=([\\w-]+)");
    try std.testing.expectEqualStrings("abc-DEF_123", words.matchFirst("?token=abc-DEF_123&x=y").?);

    const option = try ExtractPattern.init(std.testing.allocator, "(ab?c)");
    try std.testing.expectEqualStrings("ac", option.matchFirst("ac").?);
    try std.testing.expectEqualStrings("abc", option.matchFirst("abc").?);
}

test "extract: init validates pattern and gives stable errors" {
    const allocator = std.testing.allocator;
    try std.testing.expectError(error.EmptyPattern, ExtractPattern.init(allocator, ""));
    try std.testing.expectError(error.PatternTooLong, ExtractPattern.init(allocator, "a" ** 129));
    try std.testing.expectError(error.TooManyCaptureGroups, ExtractPattern.init(allocator, "(a)(b)"));
    try std.testing.expectError(error.UnsupportedConstruct, ExtractPattern.init(allocator, "(?=abc)"));
    try std.testing.expectError(error.UnsupportedConstruct, ExtractPattern.init(allocator, "(a)\\1"));
    try std.testing.expectError(error.InvalidPattern, ExtractPattern.init(allocator, "(abc"));
    try std.testing.expectError(error.InvalidPattern, ExtractPattern.init(allocator, "[abc"));
    try std.testing.expectError(error.InvalidPattern, ExtractPattern.init(allocator, "a{5,2}"));
    try std.testing.expectError(error.PatternTooComplex, ExtractPattern.init(allocator, "a{500}"));

    // Stable messages are non-empty and distinct for user-facing errors.
    try std.testing.expectEqualStrings("extract pattern allows at most one capture group", describeError(error.TooManyCaptureGroups));
    try std.testing.expectEqualStrings("extract pattern uses an unsupported construct", describeError(error.UnsupportedConstruct));
}

test "extract: oversized subjects truncate and count" {
    const allocator = std.testing.allocator;
    const pattern = try ExtractPattern.init(allocator, "ZZZ");
    const big = try allocator.alloc(u8, max_subject_bytes + 64);
    defer allocator.free(big);
    @memset(big, 'a');
    @memcpy(big[big.len - 3 ..], "ZZZ"); // beyond the cap: must not match
    try std.testing.expect(pattern.matchFirst(big) == null);
    try std.testing.expectEqual(@as(u64, 1), pattern.oversized_subject_count.load(.monotonic));

    // Match within the cap is still found after truncation.
    @memcpy(big[10..13], "ZZZ");
    try std.testing.expectEqualStrings("ZZZ", pattern.matchFirst(big).?);
    try std.testing.expectEqual(@as(u64, 2), pattern.oversized_subject_count.load(.monotonic));
}

test "extract: pathological pattern hits the bounded step cap" {
    const allocator = std.testing.allocator;
    const pattern = try ExtractPattern.init(allocator, "(a+)+b");
    const subject = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaac";
    try std.testing.expect(pattern.matchFirst(subject) == null);
    try std.testing.expect(pattern.step_limit_hits.load(.monotonic) >= 1);
}

test "extract: nested repetition without extra groups is bounded" {
    const allocator = std.testing.allocator;
    const pattern = try ExtractPattern.init(allocator, "a+b");
    try std.testing.expect(pattern.matchFirst("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaac") == null);
    try std.testing.expect(pattern.step_limit_hits.load(.monotonic) <= 1);
}
