// SPDX-License-Identifier: MPL-2.0

const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const core = b.addModule("miyu", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    const exe = b.addExecutable(.{
        .name = "miyu",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "miyu", .module = core }},
        }),
    });
    b.installArtifact(exe);
    const run = b.addRunArtifact(exe);
    run.addPassthruArgs();
    b.step("run", "Run a ROM headlessly").dependOn(&run.step);
    inline for (.{ "bench", "regress", "suite", "stability" }, .{ "Measure synthetic frame workloads", "Verify Acid2 frames", "Run hardware ROM tests", "Check long-run determinism" }) |name, description| {
        const tool = b.addExecutable(.{
            .name = name,
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/" ++ name ++ ".zig"),
                .target = target,
                .optimize = optimize,
                .imports = &.{.{ .name = "miyu", .module = core }},
            }),
        });
        const check = b.addRunArtifact(tool);
        check.addPassthruArgs();
        b.step(name, description).dependOn(&check.step);
    }
    const tests = b.addTest(.{ .root_module = core });
    b.step("test", "Test the core").dependOn(&b.addRunArtifact(tests).step);
}
