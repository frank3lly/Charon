const std = @import("std");
const builtin = @import("builtin");

// Charon requires Zig 0.14.x (see .zigversion). A 0.17 migration is a separate
// project; fail with a readable message instead of API errors deep in the build.
comptime {
    if (builtin.zig_version.major != 0 or builtin.zig_version.minor != 14) {
        @compileError("Charon requires Zig 0.14.x; found an incompatible compiler. See .zigversion");
    }
}

/// Required files that a clean clone must contain before install can succeed.
/// Spec 502 Section 3.2: fail early with an actionable message instead of a
/// late "unable to update file" install error.
const required_files = [_][]const u8{
    "docs/charon.1",
    "docs/install.md",
    "docs/minisign.pub",
    "LICENSE",
    "CHANGELOG.md",
    "README.md",
    "tools/package.zig",
    ".github/workflows/release.yml",
    "packaging/homebrew/charon.rb",
    "packaging/aur/PKGBUILD",
    "packaging/scoop/charon.json",
    "desing-reference/charon-tui-proposal.html",
    "vendor/brotli/include/brotli/decode.h",
    "src/root.zig",
    "src/main.zig",
    "tools/check_docs.zig",
    "src/net/iocp_loop.zig",
    "src/tui/terminal_posix.zig",
    "src/tui/terminal_windows.zig",
    "src/windows_root.zig",
    "src/windows_tests.zig",
    "tests/integration/shutdown.zig",
    "tests/integration/stage300.zig",
};

const CheckFilesStep = struct {
    step: std.Build.Step,

    fn make(step: *std.Build.Step, options: std.Build.Step.MakeOptions) anyerror!void {
        _ = options;
        var missing: usize = 0;
        for (required_files) |path| {
            std.fs.cwd().access(path, .{}) catch {
                std.debug.print("charon: required file is missing: {s}\n", .{path});
                missing += 1;
            };
        }
        if (missing > 0) {
            return step.fail(
                "charon: {d} required file(s) missing; run 'git checkout main -- docs desing-reference vendor' or restore them from tag stage-300",
                .{missing},
            );
        }
    }
};

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const strip = b.option(bool, "strip", "Strip debug info from the installed binary") orelse false;
    const openssl_prefix = b.option([]const u8, "openssl-prefix", "OpenSSL installation prefix for native builds");

    // Brotli Static Library (Spec 309 Section 2)
    const brotli_lib = b.addStaticLibrary(.{
        .name = "brotli",
        .target = target,
        .optimize = optimize,
    });
    brotli_lib.linkLibC();
    brotli_lib.addIncludePath(b.path("vendor/brotli/include"));
    brotli_lib.addCSourceFiles(.{
        .files = &.{
            "vendor/brotli/common/constants.c",
            "vendor/brotli/common/context.c",
            "vendor/brotli/common/dictionary.c",
            "vendor/brotli/common/platform.c",
            "vendor/brotli/common/shared_dictionary.c",
            "vendor/brotli/common/transform.c",
            "vendor/brotli/dec/bit_reader.c",
            "vendor/brotli/dec/decode.c",
            "vendor/brotli/dec/huffman.c",
            "vendor/brotli/dec/prefix.c",
            "vendor/brotli/dec/state.c",
            "vendor/brotli/dec/static_init.c",
        },
        .flags = &.{"-O3"},
    });

    // Check-files step: runs before install so a missing man page or reference
    // fails with the message above, not a FileNotFound during install.
    const check_files_step = b.allocator.create(CheckFilesStep) catch @panic("OOM");
    check_files_step.* = .{
        .step = std.Build.Step.init(.{
            .id = .custom,
            .name = "check-files",
            .owner = b,
            .makeFn = CheckFilesStep.make,
        }),
    };
    const check_files = b.step("check-files", "Verify required files exist before install");
    check_files.dependOn(&check_files_step.step);
    b.getInstallStep().dependOn(&check_files_step.step);

    // Charon Library Module (Windows builds use a focused native root with
    // the IOCP/net/config/terminal subset; POSIX-only subsystems are excluded).
    const windows_target = target.result.os.tag == .windows;
    const native_target = target.result.os.tag == builtin.os.tag and
        target.result.cpu.arch == builtin.cpu.arch and
        target.result.abi == builtin.abi;
    const use_openssl = !windows_target and native_target;
    const build_options = b.addOptions();
    build_options.addOption(bool, "tls_stub", !use_openssl);
    const build_options_mod = build_options.createModule();

    const mod = b.addModule("Charon", .{
        .root_source_file = b.path(if (windows_target) "src/windows_root.zig" else "src/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .strip = strip,
    });
    mod.addImport("build_options", build_options_mod);
    mod.addIncludePath(b.path("vendor/brotli/include"));
    mod.linkLibrary(brotli_lib);
    if (use_openssl) {
        if (openssl_prefix) |prefix| {
            mod.addIncludePath(.{ .cwd_relative = b.pathJoin(&.{ prefix, "include" }) });
            mod.addLibraryPath(.{ .cwd_relative = b.pathJoin(&.{ prefix, "lib" }) });
        }
        mod.linkSystemLibrary("ssl", .{});
        mod.linkSystemLibrary("crypto", .{});
    }

    // Charon Executable
    const exe = b.addExecutable(.{
        .name = "charon",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .strip = strip,
            .imports = &.{
                .{ .name = "Charon", .module = mod },
            },
        }),
    });
    exe.linkLibC();
    exe.linkLibrary(brotli_lib);
    if (use_openssl) {
        if (openssl_prefix) |prefix| {
            exe.addLibraryPath(.{ .cwd_relative = b.pathJoin(&.{ prefix, "lib" }) });
        }
        exe.linkSystemLibrary("ssl");
        exe.linkSystemLibrary("crypto");
    }

    b.installArtifact(exe);

    // Install man page on non-Windows (Spec 311 Section 6)
    if (target.result.os.tag != .windows) {
        b.installFile("docs/charon.1", "share/man/man1/charon.1");
    }

    // Check Docs Step (Spec 311 Section 6)
    const check_docs_exe = b.addExecutable(.{
        .name = "check_docs",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/check_docs.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    const run_check_docs = b.addRunArtifact(check_docs_exe);
    const check_docs_step = b.step("check-docs", "Verify documentation coverage against CLI, commands, and topics");
    check_docs_step.dependOn(&run_check_docs.step);

    // Run Step
    const run_step = b.step("run", "Run the Charon proxy");
    const run_cmd = b.addRunArtifact(exe);
    run_step.dependOn(&run_cmd.step);
    run_cmd.step.dependOn(b.getInstallStep());

    if (b.args) |args| {
        run_cmd.addArgs(args);
    }

    // Unit tests only (Spec 502 Section 3.4: `test` must be bounded)
    const mod_tests = b.addTest(.{
        .root_module = mod,
    });
    const run_mod_tests = b.addRunArtifact(mod_tests);

    const exe_tests = b.addTest(.{
        .root_module = exe.root_module,
    });
    const run_exe_tests = b.addRunArtifact(exe_tests);

    const test_step = b.step("test", "Run unit tests (bounded; see also test-integration)");
    test_step.dependOn(&run_mod_tests.step);
    test_step.dependOn(&run_exe_tests.step);

    // Spec 406: shared-library plugins built for unit tests and as the
    // first-party example. Tests load these from zig-out/lib.
    const plugin_api_mod = b.createModule(.{
        .root_source_file = b.path("src/plugin/api.zig"),
        .target = target,
        .optimize = optimize,
    });
    const logger_plugin = b.addSharedLibrary(.{
        .name = "logger",
        .root_source_file = b.path("examples/plugins/logger.zig"),
        .target = target,
        .optimize = optimize,
    });
    const install_logger = b.addInstallFileWithDir(logger_plugin.getEmittedBin(), .lib, "logger.so");
    const plugins_step = b.step("plugins", "Build the example Charon plugin shared library");
    plugins_step.dependOn(&install_logger.step);
    if (!windows_target) test_step.dependOn(&install_logger.step);

    const fixture_names = [_][]const u8{
        "fixture_modify",
        "fixture_invalid",
        "fixture_drop_request",
        "fixture_drop_response",
        "fixture_slow",
        "fixture_abi0",
    };
    inline for (fixture_names) |fixture_name| {
        const source_path = "tests/plugins/" ++ fixture_name ++ ".zig";
        const fixture_mod = b.createModule(.{
            .root_source_file = b.path(source_path),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "plugin_api", .module = plugin_api_mod },
            },
        });
        const fixture_lib = b.addSharedLibrary(.{
            .name = fixture_name,
            .root_module = fixture_mod,
        });
        const install_fixture = b.addInstallFileWithDir(fixture_lib.getEmittedBin(), .lib, fixture_name ++ ".so");
        if (!windows_target) test_step.dependOn(&install_fixture.step);
    }

    // Integration tests (Spec 311 Section 7 and 11)
    const shutdown_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/integration/shutdown.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{
                .{ .name = "Charon", .module = mod },
            },
        }),
    });
    shutdown_tests.linkLibC();
    shutdown_tests.linkLibrary(brotli_lib);
    if (use_openssl) {
        shutdown_tests.linkSystemLibrary("ssl");
        shutdown_tests.linkSystemLibrary("crypto");
    }
    const run_shutdown_tests = b.addRunArtifact(shutdown_tests);

    const stage300_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/integration/stage300.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{
                .{ .name = "Charon", .module = mod },
            },
        }),
    });
    stage300_tests.linkLibC();
    stage300_tests.linkLibrary(brotli_lib);
    if (use_openssl) {
        stage300_tests.linkSystemLibrary("ssl");
        stage300_tests.linkSystemLibrary("crypto");
    }
    const run_stage300_tests = b.addRunArtifact(stage300_tests);

    const test_integration_step = b.step("test-integration", "Run integration tests (fixtures, shutdown, acceptance)");
    test_integration_step.dependOn(&run_shutdown_tests.step);
    test_integration_step.dependOn(&run_stage300_tests.step);

    // Benchmark Steps (Spec 311 Section 10, Spec 410)
    const bench_exe = b.addExecutable(.{
        .name = "stage300_bench",
        .root_module = b.createModule(.{
            .root_source_file = b.path("bench/stage300.zig"),
            .target = target,
            .optimize = .ReleaseSafe,
            .link_libc = true,
            .imports = &.{
                .{ .name = "Charon", .module = mod },
            },
        }),
    });
    bench_exe.linkLibC();
    bench_exe.linkLibrary(brotli_lib);
    if (use_openssl) {
        bench_exe.linkSystemLibrary("ssl");
        bench_exe.linkSystemLibrary("crypto");
    }
    const run_bench = b.addRunArtifact(bench_exe);
    const bench_step = b.step("bench", "Run Stage-300 benchmarks");
    bench_step.dependOn(&run_bench.step);

    // Stage 400 benchmark suite (Spec 410): one command, JSON + table output.
    const bench400_exe = b.addExecutable(.{
        .name = "stage400_bench",
        .root_module = b.createModule(.{
            .root_source_file = b.path("bench/stage400.zig"),
            .target = target,
            .optimize = .Debug,
            .link_libc = true,
            .imports = &.{
                .{ .name = "Charon", .module = mod },
            },
        }),
    });
    bench400_exe.linkLibC();
    bench400_exe.linkLibrary(brotli_lib);
    if (use_openssl) {
        bench400_exe.linkSystemLibrary("ssl");
        bench400_exe.linkSystemLibrary("crypto");
    }
    const run_bench400 = b.addRunArtifact(bench400_exe);
    const bench400_step = b.step("bench-400", "Run Stage-400 performance baseline suite (Spec 410)");
    bench400_step.dependOn(&run_bench400.step);

    // Baseline regression report (Spec 410 §3.2):
    //   zig build bench-report -- fresh.json baseline.json
    const report_exe = b.addExecutable(.{
        .name = "bench_report",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/bench_report.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    const run_report = b.addRunArtifact(report_exe);
    if (b.args) |args| {
        run_report.addArgs(args);
    }
    const report_step = b.step("bench-report", "Compare a fresh bench-400 run against the committed baseline; fails on >20% regression");
    report_step.dependOn(&run_report.step);

    // Scale Test Step (Spec 305 Section 12: 2,000,000 synthetic records)
    const scale_test_mod = b.createModule(.{
        .root_source_file = b.path("src/fuzzer/scale_test.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "Charon", .module = mod },
        },
    });
    scale_test_mod.addIncludePath(b.path("vendor/brotli/include"));
    scale_test_mod.linkLibrary(brotli_lib);
    if (use_openssl) {
        scale_test_mod.linkSystemLibrary("ssl", .{});
        scale_test_mod.linkSystemLibrary("crypto", .{});
    }

    const scale_tests = b.addTest(.{
        .root_module = scale_test_mod,
    });
    const run_scale_tests = b.addRunArtifact(scale_tests);

    const test_scale_step = b.step("test-scale", "Run 2,000,000-record scale test (Spec 305)");
    test_scale_step.dependOn(&run_scale_tests.step);
    // Release packaging step (Spec 411): builds all release targets, strips
    // debug info, writes deterministic tar.gz archives and checksums.txt.
    const package_exe = b.addExecutable(.{
        .name = "package",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/package.zig"),
            .target = b.graph.host,
            .optimize = .ReleaseSafe,
        }),
    });
    const run_package = b.addRunArtifact(package_exe);
    run_package.addArg("--zig");
    run_package.addArg(b.graph.zig_exe);
    if (b.args) |args| run_package.addArgs(args);
    const package_step = b.step("package", "Build release artifacts, deterministic archives, and checksums.txt (Spec 411)");
    package_step.dependOn(&run_package.step);

}
