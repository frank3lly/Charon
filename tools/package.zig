//! Release packager (Spec 411).
//!
//! Builds each release target with ReleaseSafe + stripped debug info, stages
//! the binary with README/LICENSE/man/install docs, writes deterministic
//! `.tar.gz` archives (fixed tar mtimes/uid/gid and gzip mtime=0), and emits
//! `checksums.txt` with SHA-256 digests.
const std = @import("std");
const builtin = @import("builtin");

const OsClass = enum { linux, macos, windows };
const ArchClass = enum { x86_64, aarch64 };

const Target = struct {
    label: []const u8,
    zig_target: []const u8,
    exe_name: []const u8,
    os_class: OsClass,
    arch_class: ArchClass,
};

const targets = [_]Target{
    .{ .label = "x86_64-linux", .zig_target = "x86_64-linux-gnu", .exe_name = "charon", .os_class = .linux, .arch_class = .x86_64 },
    .{ .label = "aarch64-linux", .zig_target = "aarch64-linux-gnu", .exe_name = "charon", .os_class = .linux, .arch_class = .aarch64 },
    .{ .label = "x86_64-macos", .zig_target = "x86_64-macos", .exe_name = "charon", .os_class = .macos, .arch_class = .x86_64 },
    .{ .label = "aarch64-macos", .zig_target = "aarch64-macos", .exe_name = "charon", .os_class = .macos, .arch_class = .aarch64 },
    .{ .label = "x86_64-windows-gnu", .zig_target = "x86_64-windows-gnu", .exe_name = "charon.exe", .os_class = .windows, .arch_class = .x86_64 },
};

fn hostMatches(t: Target) bool {
    const host_os: OsClass = switch (builtin.os.tag) {
        .linux => .linux,
        .macos => .macos,
        .windows => .windows,
        else => return false,
    };
    const host_arch: ArchClass = switch (builtin.cpu.arch) {
        .x86_64 => .x86_64,
        .aarch64 => .aarch64,
        else => return false,
    };
    return host_os == t.os_class and host_arch == t.arch_class;
}

const Options = struct {
    out_dir: []const u8 = "dist",
    zig: []const u8 = "zig",
    version: []const u8 = "",
    selected: std.ArrayList([]const u8),
    extra_args: std.ArrayList([]const u8),
    keep_stage: bool = false,
};

fn readVersion(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    const src = try std.fs.cwd().readFileAlloc(allocator, path, 1024 * 1024);
    defer allocator.free(src);
    const marker = "pub const version = \"";
    const start_idx = std.mem.indexOf(u8, src, marker) orelse return error.InvalidVersionFile;
    const start = start_idx + marker.len;
    const end = std.mem.indexOfScalarPos(u8, src, start, '"') orelse return error.InvalidVersionFile;
    return allocator.dupe(u8, src[start..end]);
}

fn writeOct(field: []u8, value: u64, digits: usize) void {
    var v = value;
    var i = digits;
    while (i > 0) {
        i -= 1;
        field[i] = '0' + @as(u8, @intCast(v & 7));
        v >>= 3;
    }
    if (digits < field.len) field[digits] = 0;
}

fn appendTarHeader(out: *std.ArrayList(u8), name: []const u8, size: u64, mode: u64, typeflag: u8) !void {
    if (name.len > 100) return error.NameTooLong;
    var header = [_]u8{0} ** 512;
    @memcpy(header[0..name.len], name);
    writeOct(header[100..108], mode, 7);
    writeOct(header[108..116], 0, 7);
    writeOct(header[116..124], 0, 7);
    writeOct(header[124..136], size, 11);
    writeOct(header[136..148], 0, 11); // deterministic mtime: epoch 0
    @memset(header[148..156], ' ');
    header[156] = typeflag;
    @memcpy(header[257..263], "ustar\x00");
    @memcpy(header[263..265], "00");
    writeOct(header[329..337], 0, 7);
    writeOct(header[337..345], 0, 7);

    var sum: u64 = 0;
    for (header) |b| sum += b;
    writeOct(header[148..156], sum, 6);
    header[154] = 0;
    header[155] = ' ';
    try out.appendSlice(&header);
}

fn appendTarFile(out: *std.ArrayList(u8), name: []const u8, data: []const u8, mode: u64) !void {
    try appendTarHeader(out, name, data.len, mode, '0');
    try out.appendSlice(data);
    const rem = data.len % 512;
    if (rem != 0) {
        try out.appendNTimes(0, 512 - rem);
    }
}

fn validIdentifier(label: []const u8) bool {
    if (label.len == 0) return false;
    for (label) |c| {
        if (!(c >= 'a' and c <= 'z') and !(c >= '0' and c <= '9') and c != '_' and c != '-' and c != '.') return false;
    }
    return true;
}

fn addTargetArg(list: *std.ArrayList([]const u8), allocator: std.mem.Allocator, label: []const u8) !void {
    if (!validIdentifier(label)) return error.InvalidTarget;
    var found = false;
    for (targets) |t| {
        if (std.mem.eql(u8, t.label, label)) found = true;
    }
    if (!found) return error.UnknownTarget;
    try list.append(try allocator.dupe(u8, label));
}

pub fn main() !void {
    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    var opts = Options{
        .selected = std.ArrayList([]const u8).init(allocator),
        .extra_args = std.ArrayList([]const u8).init(allocator),
    };
    var version_override: ?[]const u8 = null;
    defer {
        for (opts.selected.items) |s| allocator.free(s);
        opts.selected.deinit();
        for (opts.extra_args.items) |s| allocator.free(s);
        opts.extra_args.deinit();
    }

    const args = try std.process.argsAlloc(allocator);
    defer std.process.argsFree(allocator, args);
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--out-dir")) {
            i += 1;
            if (i >= args.len) return error.MissingArgument;
            opts.out_dir = args[i];
        } else if (std.mem.eql(u8, arg, "--zig")) {
            i += 1;
            if (i >= args.len) return error.MissingArgument;
            opts.zig = args[i];
        } else if (std.mem.eql(u8, arg, "--version")) {
            i += 1;
            if (i >= args.len) return error.MissingArgument;
            version_override = args[i];
        } else if (std.mem.eql(u8, arg, "--zig-arg")) {
            i += 1;
            if (i >= args.len) return error.MissingArgument;
            try opts.extra_args.append(try allocator.dupe(u8, args[i]));
        } else if (std.mem.eql(u8, arg, "--target")) {
            i += 1;
            if (i >= args.len) return error.MissingArgument;
            try addTargetArg(&opts.selected, allocator, args[i]);
        } else if (std.mem.eql(u8, arg, "--targets")) {
            i += 1;
            if (i >= args.len) return error.MissingArgument;
            var it = std.mem.splitScalar(u8, args[i], ',');
            while (it.next()) |label| {
                if (label.len == 0) continue;
                try addTargetArg(&opts.selected, allocator, label);
            }
        } else if (std.mem.eql(u8, arg, "--keep-stage")) {
            opts.keep_stage = true;
        } else if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            const stdout = std.io.getStdOut().writer();
            try stdout.writeAll(
                "Usage: package [--out-dir DIR] [--zig PATH] [--zig-arg ARG]... [--target LABEL]...\n" ++
                    "Targets: x86_64-linux aarch64-linux x86_64-macos aarch64-macos x86_64-windows-gnu\n",
            );
            return;
        } else {
            std.debug.print("package: unknown argument '{s}'\n", .{arg});
            std.process.exit(2);
        }
    }

    // Read the single version source (unless explicitly overridden).
    const version_from_source = try readVersion(allocator, "src/version.zig");
    defer allocator.free(version_from_source);
    opts.version = version_override orelse version_from_source;

    try std.fs.cwd().makePath(opts.out_dir);
    const stage_root = try std.fs.path.join(allocator, &.{ opts.out_dir, ".stage" });
    defer allocator.free(stage_root);
    try std.fs.cwd().makePath(stage_root);

    const readme = try std.fs.cwd().readFileAlloc(allocator, "README.md", 4 * 1024 * 1024);
    defer allocator.free(readme);
    const license = try std.fs.cwd().readFileAlloc(allocator, "LICENSE", 1024 * 1024);
    defer allocator.free(license);
    const changelog = try std.fs.cwd().readFileAlloc(allocator, "CHANGELOG.md", 4 * 1024 * 1024);
    defer allocator.free(changelog);
    const manpage = try std.fs.cwd().readFileAlloc(allocator, "docs/charon.1", 4 * 1024 * 1024);
    defer allocator.free(manpage);
    const install = try std.fs.cwd().readFileAlloc(allocator, "docs/install.md", 4 * 1024 * 1024);
    defer allocator.free(install);
    const pubkey = try std.fs.cwd().readFileAlloc(allocator, "docs/minisign.pub", 1024 * 1024);
    defer allocator.free(pubkey);

    var checksums = std.ArrayList(u8).init(allocator);
    defer checksums.deinit();

    for (targets) |target| {
        if (opts.selected.items.len > 0) {
            var wanted = false;
            for (opts.selected.items) |sel| {
                if (std.mem.eql(u8, sel, target.label)) wanted = true;
            }
            if (!wanted) continue;
        }

        const prefix = try std.fs.path.join(allocator, &.{ stage_root, target.label });
        defer allocator.free(prefix);
        std.fs.cwd().deleteTree(prefix) catch {};
        try std.fs.cwd().makePath(prefix);
        defer if (!opts.keep_stage) std.fs.cwd().deleteTree(prefix) catch {};

        std.debug.print("package: building {s} ({s})\n", .{ target.label, target.zig_target });
        const target_arg = try std.fmt.allocPrint(allocator, "-Dtarget={s}", .{target.zig_target});
        defer allocator.free(target_arg);
        var argv = std.ArrayList([]const u8).init(allocator);
        defer argv.deinit();
        try argv.append(opts.zig);
        try argv.append("build");
        // Native builds omit -Dtarget so the host toolchain and system
        // libraries (OpenSSL on Linux/macOS) resolve normally; cross targets
        // use the selected target (and the built-in TLS fallback when needed).
        if (!hostMatches(target)) {
            try argv.append(target_arg);
        }
        try argv.append("-Doptimize=ReleaseSafe");
        try argv.append("-Dstrip=true");
        for (opts.extra_args.items) |extra| try argv.append(extra);
        try argv.append("-p");
        try argv.append(prefix);
        var child = std.process.Child.init(argv.items, allocator);
        child.stdin_behavior = .Ignore;
        child.stdout_behavior = .Inherit;
        child.stderr_behavior = .Inherit;
        try child.spawn();
        const term = try child.wait();
        switch (term) {
            .Exited => |code| if (code != 0) {
                std.debug.print("package: build failed for {s} (exit {d})\n", .{ target.label, code });
                std.process.exit(1);
            },
            else => {
                std.debug.print("package: build terminated abnormally for {s}\n", .{target.label});
                std.process.exit(1);
            },
        }

        const bin_path = try std.fs.path.join(allocator, &.{ prefix, "bin", target.exe_name });
        defer allocator.free(bin_path);
        const binary = try std.fs.cwd().readFileAlloc(allocator, bin_path, 256 * 1024 * 1024);
        defer allocator.free(binary);

        const dirname = try std.fmt.allocPrint(allocator, "charon-{s}-{s}", .{ opts.version, target.label });
        defer allocator.free(dirname);
        const archive_name = try std.fmt.allocPrint(allocator, "{s}.tar.gz", .{dirname});
        defer allocator.free(archive_name);
        const archive_path = try std.fs.path.join(allocator, &.{ opts.out_dir, archive_name });
        defer allocator.free(archive_path);

        var tar_bytes = std.ArrayList(u8).init(allocator);
        defer tar_bytes.deinit();

        const dir_entry = try std.fmt.allocPrint(allocator, "{s}/", .{dirname});
        defer allocator.free(dir_entry);
        try appendTarHeader(&tar_bytes, dir_entry, 0, 0o755, '5');

        const bin_entry = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ dirname, target.exe_name });
        defer allocator.free(bin_entry);
        try appendTarFile(&tar_bytes, bin_entry, binary, 0o755);

        inline for (.{
            .{ "README.md", readme },
            .{ "LICENSE", license },
            .{ "CHANGELOG.md", changelog },
            .{ "charon.1", manpage },
            .{ "INSTALL.md", install },
            .{ "minisign.pub", pubkey },
        }) |entry| {
            const entry_name = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ dirname, entry[0] });
            defer allocator.free(entry_name);
            try appendTarFile(&tar_bytes, entry_name, entry[1], 0o644);
        }
        try tar_bytes.appendNTimes(0, 1024);

        var out_file = try std.fs.cwd().createFile(archive_path, .{ .truncate = true });
        defer out_file.close();
        var fbs = std.io.fixedBufferStream(tar_bytes.items);
        try std.compress.gzip.compress(fbs.reader(), out_file.writer(), .{});

        const archive_data = try std.fs.cwd().readFileAlloc(allocator, archive_path, 512 * 1024 * 1024);
        defer allocator.free(archive_data);
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(archive_data, &digest, .{});
        try checksums.writer().print("{s}  {s}\n", .{ std.fmt.fmtSliceHexLower(&digest), archive_name });
        std.debug.print("package: wrote {s} ({d} bytes, sha256={s})\n", .{ archive_path, archive_data.len, std.fmt.fmtSliceHexLower(&digest) });
    }

    // Sort checksum lines by artifact name for deterministic output.
    var lines = std.ArrayList([]const u8).init(allocator);
    defer lines.deinit();
    var split = std.mem.splitScalar(u8, checksums.items, '\n');
    while (split.next()) |line| {
        if (line.len > 0) try lines.append(line);
    }
    std.mem.sort([]const u8, lines.items, {}, struct {
        fn artifactName(line: []const u8) []const u8 {
            if (std.mem.indexOf(u8, line, "  ")) |idx| return line[idx + 2 ..];
            return line;
        }
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, artifactName(a), artifactName(b)) == .lt;
        }
    }.lessThan);

    const checksums_path = try std.fs.path.join(allocator, &.{ opts.out_dir, "checksums.txt" });
    defer allocator.free(checksums_path);
    var cs_file = try std.fs.cwd().createFile(checksums_path, .{ .truncate = true });
    defer cs_file.close();
    for (lines.items) |line| {
        try cs_file.writer().print("{s}\n", .{line});
    }

    std.fs.cwd().deleteTree(stage_root) catch {};
    std.debug.print("package: wrote {s} ({d} artifacts)\n", .{ checksums_path, lines.items.len });
}
