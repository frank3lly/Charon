const std = @import("std");

pub fn main() !void {
    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    const max_bytes = 1024 * 1024;
    const file_content = try std.fs.cwd().readFileAlloc(allocator, "docs/charon.1", max_bytes);
    defer allocator.free(file_content);

    // Create normalized version for option matching (roff escapes hyphens as \-)
    const normalized = try std.mem.replaceOwned(u8, allocator, file_content, "\\-", "-");
    defer allocator.free(normalized);

    // 1. Verify all 15 required sections in exact order
    const required_sections = [_][]const u8{
        ".SH NAME",
        ".SH SYNOPSIS",
        ".SH DESCRIPTION",
        ".SH OPTIONS",
        ".SH WORKSPACES",
        ".SH COMMANDS",
        ".SH FUZZER",
        ".SH CONFIGURATION",
        ".SH FILES",
        ".SH ENVIRONMENT",
        ".SH SECURITY",
        ".SH EXIT STATUS",
        ".SH EXAMPLES",
        ".SH SEE ALSO",
        ".SH AUTHORS",
    };

    var last_pos: usize = 0;
    for (required_sections) |sec| {
        const found = std.mem.indexOfPos(u8, file_content, last_pos, sec);
        if (found == null) {
            std.debug.print("check-docs error: missing or out-of-order section '{s}'\n", .{sec});
            std.process.exit(1);
        }
        last_pos = found.? + sec.len;
    }

    // 2. Verify explicit statements of unavailable features
    const unavailable_features = [_][]const u8{
        "Pitchfork",
        "Cluster Bomb",
        "automatic redirects",
        "import",
        "plugins",
    };
    for (unavailable_features) |feat| {
        if (std.mem.indexOf(u8, file_content, feat) == null) {
            std.debug.print("check-docs error: man page does not explicitly document that '{s}' is not available\n", .{feat});
            std.process.exit(1);
        }
    }

    // 3. Verify all CLI options appear in man page
    const cli_options = [_][]const u8{
        "--config",
        "--host",
        "--port",
        "--max-connections",
        "--ca-cert",
        "--ca-key",
        "--insecure-upstream",
        "--intercept",
        "--no-intercept",
        "-h",
        "--help",
        "-V",
        "--version",
    };
    for (cli_options) |opt| {
        if (std.mem.indexOf(u8, normalized, opt) == null) {
            std.debug.print("check-docs error: man page missing CLI option '{s}'\n", .{opt});
            std.process.exit(1);
        }
    }

    // 4. Verify all 20 canonical help topics appear in man page
    const topics = [_][]const u8{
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
        "clipboard",
        "cookies",
        "keys",
        "security",
    };
    for (topics) |t| {
        if (std.mem.indexOf(u8, normalized, t) == null) {
            std.debug.print("check-docs error: man page missing help topic '{s}'\n", .{t});
            std.process.exit(1);
        }
    }

    // 5. Verify core registry commands appear
    const commands = [_][]const u8{
        ":help",
        ":quit",
        ":clear",
        ":ca",
        "/proxy",
        "/repeater",
        "/fuzzer",
        "/find",
        "/filter",
        "/scope",
        "/theme",
        "/export",
        "/cookies",
        ":import",
    };
    for (commands) |cmd| {
        if (std.mem.indexOf(u8, normalized, cmd) == null) {
            std.debug.print("check-docs error: man page missing command '{s}'\n", .{cmd});
            std.process.exit(1);
        }
    }

    std.debug.print("check-docs: docs/charon.1 passed all validation checks.\n", .{});
}
