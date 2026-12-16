const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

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

    // Charon Library Module
    const mod = b.addModule("Charon", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    mod.addIncludePath(b.path("vendor/brotli/include"));
    mod.linkLibrary(brotli_lib);
    mod.linkSystemLibrary("ssl", .{});
    mod.linkSystemLibrary("crypto", .{});

    // Charon Executable
    const exe = b.addExecutable(.{
        .name = "charon",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{
                .{ .name = "Charon", .module = mod },
            },
        }),
    });
    exe.linkLibC();
    exe.linkLibrary(brotli_lib);
    exe.linkSystemLibrary("ssl");
    exe.linkSystemLibrary("crypto");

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

    // Test Step
    const mod_tests = b.addTest(.{
        .root_module = mod,
    });
    const run_mod_tests = b.addRunArtifact(mod_tests);

    const exe_tests = b.addTest(.{
        .root_module = exe.root_module,
    });
    const run_exe_tests = b.addRunArtifact(exe_tests);

    const test_step = b.step("test", "Run all unit tests");
    test_step.dependOn(&run_mod_tests.step);
    test_step.dependOn(&run_exe_tests.step);

    // Shutdown Integration Tests (Spec 311 Section 7)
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
    shutdown_tests.linkSystemLibrary("ssl");
    shutdown_tests.linkSystemLibrary("crypto");
    const run_shutdown_tests = b.addRunArtifact(shutdown_tests);
    test_step.dependOn(&run_shutdown_tests.step);

    // Stage 300 Integration Tests (Spec 311 Section 11)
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
    stage300_tests.linkSystemLibrary("ssl");
    stage300_tests.linkSystemLibrary("crypto");
    const run_stage300_tests = b.addRunArtifact(stage300_tests);
    test_step.dependOn(&run_stage300_tests.step);

    // Benchmark Step (Spec 311 Section 10)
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
    bench_exe.linkSystemLibrary("ssl");
    bench_exe.linkSystemLibrary("crypto");
    const run_bench = b.addRunArtifact(bench_exe);
    const bench_step = b.step("bench", "Run Stage-300 benchmarks");
    bench_step.dependOn(&run_bench.step);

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
    scale_test_mod.linkSystemLibrary("ssl", .{});
    scale_test_mod.linkSystemLibrary("crypto", .{});

    const scale_tests = b.addTest(.{
        .root_module = scale_test_mod,
    });
    const run_scale_tests = b.addRunArtifact(scale_tests);

    const test_scale_step = b.step("test-scale", "Run 2,000,000-record scale test (Spec 305)");
    test_scale_step.dependOn(&run_scale_tests.step);
}
