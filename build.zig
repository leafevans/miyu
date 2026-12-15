// SPDX-License-Identifier: MPL-2.0

const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const llvm = b.option(bool, "llvm", "Override the default Zig code generation backend");
    const machine = b.addModule("miyu-core", .{
        .root_source_file = b.path("src/core.zig"),
        .target = target,
        .optimize = optimize,
    });
    const machine_tests = b.addTest(.{ .root_module = machine, .use_llvm = llvm });
    b.step("test-core", "Test hardware without session features").dependOn(&b.addRunArtifact(machine_tests).step);

    const core = b.addModule("miyu", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    const commands = .{
        .{ "run", "main", "Run a ROM headlessly" },
        .{ "bench", "bench", "Measure synthetic frame workloads" },
        .{ "regress", "regress", "Verify Acid2 frames" },
        .{ "suite", "suite", "Run hardware ROM tests" },
        .{ "stability", "stability", "Check long-run determinism" },
        .{ "measure", "measure", "Measure one ROM workload" },
    };
    inline for (commands) |command| {
        const name, const source, const description = command;
        const install = comptime std.mem.eql(u8, name, "run");
        const exe = b.addExecutable(.{
            .use_llvm = llvm,
            .name = if (install) "miyu" else name,
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/cli/" ++ source ++ ".zig"),
                .target = target,
                .optimize = optimize,
                .imports = &.{.{ .name = "miyu", .module = core }},
            }),
        });
        if (install) b.installArtifact(exe);
        const run = b.addRunArtifact(exe);
        run.addPassthruArgs();
        b.step(name, description).dependOn(&run.step);
    }

    const tests = b.addTest(.{ .root_module = core, .use_llvm = llvm });
    const suite_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/cli/suite.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "miyu", .module = core }},
        }),
        .use_llvm = llvm,
    });
    const option_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/cli/options.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "miyu", .module = core }},
        }),
        .use_llvm = llvm,
    });
    const test_step = b.step("test", "Test the core and CLI helpers");
    test_step.dependOn(&b.addRunArtifact(tests).step);
    test_step.dependOn(&b.addRunArtifact(suite_tests).step);
    test_step.dependOn(&b.addRunArtifact(option_tests).step);
}
