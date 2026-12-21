const std = @import("std");
pub const topics = @import("topics.zig");
pub const HelpTopic = topics.HelpTopic;
pub const TopicActions = topics.TopicActions;
pub const TOPICS = topics.TOPICS;
pub const TOPIC_ACTIONS = topics.TOPIC_ACTIONS;

pub const CANONICAL_ORDER = [_][]const u8{
    "index",
    "proxy",
    "intercept",
    "repeater",
    "fuzzer",
    "payloads",
    "results",
    "visual",
    "commands",
    "filter",
    "scope",
    "themes",
    "decompression",
    "config",
    "export",
    "import",
    "plugins",
    "clipboard",
    "cookies",
    "keys",
    "windows",
    "security",
};

/// Spec 406: true when the pointer refers to a built-in topic rather than a
/// dynamically registered plugin help topic.
pub fn isStaticTopic(topic: *const HelpTopic) bool {
    for (&TOPICS) |*t| {
        if (t == topic) return true;
    }
    return false;
}

/// Resolves exact canonical topic name first, then exact alias.
/// No prefix or fuzzy matching (Spec 311 Section 4).
pub fn findTopic(query: []const u8) ?*const HelpTopic {
    var lower_buf: [64]u8 = undefined;
    if (query.len == 0 or query.len > lower_buf.len) return null;
    const lower = std.ascii.lowerString(&lower_buf, query);

    // 1. Exact canonical name match
    for (&TOPICS) |*topic| {
        if (std.mem.eql(u8, topic.name, lower)) {
            return topic;
        }
    }

    // 2. Exact alias match
    for (&TOPICS) |*topic| {
        for (topic.aliases) |alias| {
            if (std.mem.eql(u8, alias, lower)) {
                return topic;
            }
        }
    }

    return null;
}

pub const ValidationError = error{
    InvalidTopicCount,
    OrderMismatch,
    DuplicateTopicName,
    DuplicateAlias,
    InvalidNameCasing,
    LineTooLong,
    TabCharacterForbidden,
    AnsiEscapeForbidden,
    MarkdownLinkForbidden,
    UndocumentedPublicCommand,
    UnknownDocumentedAction,
};

/// Validates all help topics against Spec 311 constraints and the unified command registry.
pub fn validateHelpTopics() ValidationError!void {
    // 1. Exact topic count and canonical order
    if (TOPICS.len != CANONICAL_ORDER.len) return error.InvalidTopicCount;

    for (TOPICS, 0..) |topic, i| {
        if (!std.mem.eql(u8, topic.name, CANONICAL_ORDER[i])) {
            return error.OrderMismatch;
        }
    }

    // 2. Unique ASCII lowercase names and aliases
    for (TOPICS, 0..) |topic, i| {
        for (topic.name) |c| {
            if (c >= 'A' and c <= 'Z') return error.InvalidNameCasing;
        }

        // Check duplicate name against others
        for (TOPICS[i + 1 ..]) |other| {
            if (std.mem.eql(u8, topic.name, other.name)) {
                return error.DuplicateTopicName;
            }
        }

        for (topic.aliases) |alias| {
            for (alias) |c| {
                if (c >= 'A' and c <= 'Z') return error.InvalidNameCasing;
            }
            if (std.mem.eql(u8, alias, topic.name)) return error.DuplicateAlias;
        }
    }

    // 3. Body text constraints: <= 100 bytes/line, no tabs, no ANSI, no markdown links
    for (TOPICS) |topic| {
        var it = std.mem.splitScalar(u8, topic.body, '\n');
        while (it.next()) |line| {
            const trimmed = std.mem.trimRight(u8, line, "\r");
            if (trimmed.len > 100) return error.LineTooLong;
            if (std.mem.indexOfScalar(u8, trimmed, '\t') != null) return error.TabCharacterForbidden;
            if (std.mem.indexOfScalar(u8, trimmed, 0x1b) != null) return error.AnsiEscapeForbidden;
            if (std.mem.indexOf(u8, trimmed, "](") != null) return error.MarkdownLinkForbidden;
        }
    }

    // 4. Cross-check against command registry
    const registry = @import("../tui/command_registry.zig").REGISTRY;
    for (registry) |entry| {
        if (entry.is_alias) continue;
        // Verify this public command action ID is documented in at least one topic
        var found = false;
        for (TOPIC_ACTIONS) |ta| {
            for (ta.actions) |aid| {
                if (aid == entry.id) {
                    found = true;
                    break;
                }
            }
            if (found) break;
        }
        if (!found) {
            return error.UndocumentedPublicCommand;
        }
    }

    // Verify all documented actions exist in registry
    for (TOPIC_ACTIONS) |ta| {
        for (ta.actions) |aid| {
            var exists = false;
            for (registry) |entry| {
                if (entry.id == aid) {
                    exists = true;
                    break;
                }
            }
            if (!exists) return error.UnknownDocumentedAction;
        }
    }
}

test "Help: validate canonical topics and command registry synchronization" {
    try validateHelpTopics();
}

test "Help: topic resolution by name and alias" {
    // Exact canonical name
    const t_index = findTopic("index");
    try std.testing.expect(t_index != null);
    try std.testing.expectEqualStrings("index", t_index.?.name);

    const t_fuzzer = findTopic("fuzzer");
    try std.testing.expect(t_fuzzer != null);
    try std.testing.expectEqualStrings("fuzzer", t_fuzzer.?.name);

    // Case insensitivity
    const t_upper = findTopic("FUZZER");
    try std.testing.expect(t_upper != null);
    try std.testing.expectEqualStrings("fuzzer", t_upper.?.name);

    // Alias resolution
    const t_alias = findTopic("spool");
    try std.testing.expect(t_alias != null);
    try std.testing.expectEqualStrings("results", t_alias.?.name);

    // Unknown topic
    const t_unknown = findTopic("nonexistent");
    try std.testing.expect(t_unknown == null);

    // No prefix matching
    const t_prefix = findTopic("fuzz");
    // "fuzz" is an alias for "fuzzer", so it resolves!
    try std.testing.expect(t_prefix != null);
    try std.testing.expectEqualStrings("fuzzer", t_prefix.?.name);

    // Partial non-alias prefix "fuz" should NOT resolve
    const t_partial = findTopic("fuz");
    try std.testing.expect(t_partial == null);
}
