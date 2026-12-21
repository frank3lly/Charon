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
        ".SH WINDOWS",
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

    // 4. Verify all 22 canonical help topics appear in man page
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
        "plugins",
        "clipboard",
        "cookies",
        "keys",
        "windows",
        "security",
    };
    for (topics) |t| {
        if (std.mem.indexOf(u8, normalized, t) == null) {
            std.debug.print("check-docs error: man page missing help topic '{s}'\n", .{t});
            std.process.exit(1);
        }
    }

    // 4.5. Verify the keys help topic covers every action id in the
    // keybinding registry (Spec 409): add an action id without a keys-topic
    // mention and check-docs fails.
    {
        const keybind_src = try std.fs.cwd().readFileAlloc(allocator, "src/tui/keybind.zig", max_bytes);
        defer allocator.free(keybind_src);
        const topics_src = try std.fs.cwd().readFileAlloc(allocator, "src/help/topics.zig", max_bytes);
        defer allocator.free(topics_src);
        const enum_start = std.mem.indexOf(u8, keybind_src, "pub const ActionId = enum {") orelse {
            std.debug.print("check-docs error: keybind.zig missing ActionId enum\n", .{});
            std.process.exit(1);
        };
        const enum_end = std.mem.indexOfPos(u8, keybind_src, enum_start, "\n};") orelse {
            std.debug.print("check-docs error: unterminated ActionId enum\n", .{});
            std.process.exit(1);
        };
        var lines = std.mem.splitScalar(u8, keybind_src[enum_start..enum_end], '\n');
        while (lines.next()) |raw_line| {
            const line = std.mem.trim(u8, raw_line, " \t\r");
            if (line.len == 0 or std.mem.startsWith(u8, line, "//") or
                std.mem.startsWith(u8, line, "pub const") or std.mem.startsWith(u8, line, "};")) continue;
            const comma = std.mem.indexOfScalar(u8, line, ',') orelse continue;
            var name = std.mem.trim(u8, line[0..comma], " \t");
            const comment = std.mem.indexOf(u8, name, "//");
            if (comment) |c| name = std.mem.trim(u8, name[0..c], " \t");
            if (name.len == 0) continue;
            for (name) |ch| {
                if (!(ch >= 'a' and ch <= 'z') and !(ch >= '0' and ch <= '9') and ch != '_') {
                    name = "";
                    break;
                }
            }
            if (name.len == 0) continue;
            if (std.mem.indexOf(u8, topics_src, name) == null) {
                std.debug.print("check-docs error: keys help topic missing action id '{s}'\n", .{name});
                std.process.exit(1);
            }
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

    // 6. Verify plugin documentation exists and states the trust model and
    // review checklist plainly (Spec 406). Plugin help topics registered at
    // runtime are validated by the plugin tests; this is the static gate.
    const plugins_md = std.fs.cwd().readFileAlloc(allocator, "docs/plugins.md", max_bytes) catch {
        std.debug.print("check-docs error: missing docs/plugins.md\n", .{});
        std.process.exit(1);
    };
    defer allocator.free(plugins_md);
    const required_plugin_doc = [_][]const u8{
        "charon_plugin_abi",
        "charon_plugin_init",
        "charon_plugin_deinit",
        "charon_on_request",
        "charon_on_response",
        "[plugins]",
        "hook_timeout_ms",
        ":logger:stats",
        "PLUGIN",
        "run in-process",
        "Only install plugins you audit",
        "review checklist",
    };
    for (required_plugin_doc) |needle| {
        if (std.mem.indexOf(u8, plugins_md, needle) == null) {
            std.debug.print("check-docs error: docs/plugins.md missing '{s}'\n", .{needle});
            std.process.exit(1);
        }
    }
    std.fs.cwd().access("examples/plugins/logger.zig", .{}) catch {
        std.debug.print("check-docs error: missing examples/plugins/logger.zig\n", .{});
        std.process.exit(1);
    };
    if (std.mem.indexOf(u8, normalized, ".SH PLUGINS") == null) {
        std.debug.print("check-docs error: man page missing .SH PLUGINS section\n", .{});
        std.process.exit(1);
    }

    // 7. Verify single-source version consistency (Spec 411).
    {
        const version_src = try std.fs.cwd().readFileAlloc(allocator, "src/version.zig", max_bytes);
        defer allocator.free(version_src);
        const marker = "pub const version = \"";
        const vs = std.mem.indexOf(u8, version_src, marker) orelse {
            std.debug.print("check-docs error: version.zig missing version constant\n", .{});
            std.process.exit(1);
        };
        const vstart = vs + marker.len;
        const vend = std.mem.indexOfScalarPos(u8, version_src, vstart, '"') orelse {
            std.debug.print("check-docs error: unterminated version constant\n", .{});
            std.process.exit(1);
        };
        const version = version_src[vstart..vend];
        const date_marker = "pub const man_date = \"";
        const ds = std.mem.indexOf(u8, version_src, date_marker) orelse {
            std.debug.print("check-docs error: version.zig missing man_date constant\n", .{});
            std.process.exit(1);
        };
        const dstart = ds + date_marker.len;
        const dend = std.mem.indexOfScalarPos(u8, version_src, dstart, '"') orelse {
            std.debug.print("check-docs error: unterminated man_date constant\n", .{});
            std.process.exit(1);
        };
        const man_date = version_src[dstart..dend];

        const zon_src = try std.fs.cwd().readFileAlloc(allocator, "build.zig.zon", max_bytes);
        defer allocator.free(zon_src);
        var zon_needle_buf: [64]u8 = undefined;
        const zon_needle = try std.fmt.bufPrint(&zon_needle_buf, ".version = \"{s}\"", .{version});
        if (std.mem.indexOf(u8, zon_src, zon_needle) == null) {
            std.debug.print("check-docs error: build.zig.zon version does not match src/version.zig ({s})\n", .{version});
            std.process.exit(1);
        }
        var th_buf: [128]u8 = undefined;
        const th_needle = try std.fmt.bufPrint(&th_buf, ".TH CHARON 1 \"{s}\" \"Charon {s}\"", .{ man_date, version });
        if (std.mem.indexOf(u8, file_content, th_needle) == null) {
            std.debug.print("check-docs error: man page .TH header does not match src/version.zig ({s} {s})\n", .{ man_date, version });
            std.process.exit(1);
        }
        var opt_buf: [96]u8 = undefined;
        const opt_needle = try std.fmt.bufPrint(&opt_buf, "charon {s}", .{version});
        if (std.mem.indexOf(u8, normalized, opt_needle) == null) {
            std.debug.print("check-docs error: man page missing version string '{s}'\n", .{opt_needle});
            std.process.exit(1);
        }
    }

    // 8. Verify release engineering docs/manifests/version source (Spec 411).
    {
        const release_files = [_][]const u8{
            "LICENSE",
            "CHANGELOG.md",
            "docs/install.md",
            "docs/minisign.pub",
            "tools/package.zig",
            ".github/workflows/release.yml",
            "packaging/homebrew/charon.rb",
            "packaging/aur/PKGBUILD",
            "packaging/scoop/charon.json",
        };
        for (release_files) |path| {
            std.fs.cwd().access(path, .{}) catch {
                std.debug.print("check-docs error: missing release file '{s}'\n", .{path});
                std.process.exit(1);
            };
        }
        const license_txt = try std.fs.cwd().readFileAlloc(allocator, "LICENSE", max_bytes);
        defer allocator.free(license_txt);
        if (std.mem.indexOf(u8, license_txt, "MIT License") == null) {
            std.debug.print("check-docs error: LICENSE is not MIT\n", .{});
            std.process.exit(1);
        }
        const changelog_txt = try std.fs.cwd().readFileAlloc(allocator, "CHANGELOG.md", max_bytes);
        defer allocator.free(changelog_txt);
        if (std.mem.indexOf(u8, changelog_txt, "## [1.0.0]") == null) {
            std.debug.print("check-docs error: CHANGELOG.md missing 1.0.0 entry\n", .{});
            std.process.exit(1);
        }
        const install_txt = try std.fs.cwd().readFileAlloc(allocator, "docs/install.md", max_bytes);
        defer allocator.free(install_txt);
        if (std.mem.indexOf(u8, install_txt, "MITM") == null or std.mem.indexOf(u8, install_txt, "minisign") == null) {
            std.debug.print("check-docs error: docs/install.md missing trust/verification guidance\n", .{});
            std.process.exit(1);
        }
        const release_yml = try std.fs.cwd().readFileAlloc(allocator, ".github/workflows/release.yml", max_bytes);
        defer allocator.free(release_yml);
        if (std.mem.indexOf(u8, release_yml, "minisign") == null or std.mem.indexOf(u8, release_yml, "Reproducibility check") == null) {
            std.debug.print("check-docs error: release workflow missing signing/reproducibility gates\n", .{});
            std.process.exit(1);
        }
    }

    std.debug.print("check-docs: docs/charon.1 passed all validation checks.\n", .{});
}
