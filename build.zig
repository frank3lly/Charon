const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // Charon Library Module
    const mod = b.addModule("Charon", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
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
    exe.linkSystemLibrary("ssl");
    exe.linkSystemLibrary("crypto");

    b.installArtifact(exe);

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
    scale_test_mod.linkSystemLibrary("ssl", .{});
    scale_test_mod.linkSystemLibrary("crypto", .{});

    const scale_tests = b.addTest(.{
        .root_module = scale_test_mod,
    });
    const run_scale_tests = b.addRunArtifact(scale_tests);

    const test_scale_step = b.step("test-scale", "Run 2,000,000-record scale test (Spec 305)");
    test_scale_step.dependOn(&run_scale_tests.step);
}
