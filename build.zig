// SPDX-License-Identifier: MPL-2.0
const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const llvm = b.option(bool, "llvm", "Override the default Zig code generation backend");
    const lua_enabled = b.option(bool, "lua", "Build the optional Lua scripting host (default: true)") orelse true;
    const core_module = b.addModule("miyu-core", .{
        .root_source_file = b.path("src/core.zig"),
        .target = target,
        .optimize = optimize,
    });
    const core_tests = b.addTest(.{ .root_module = core_module, .use_llvm = llvm });
    b.step("test-core", "Test hardware without session features").dependOn(&b.addRunArtifact(core_tests).step);

    const miyu = b.addModule("miyu", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    const build_options = b.addOptions();
    build_options.addOption(bool, "lua", lua_enabled);
    miyu.addImport("build_options", build_options.createModule());

    // Optional scripting host: vendored Lua 5.4.8 core/library for `Script`.
    if (lua_enabled) {
        const lua_bindings = b.addTranslateC(.{
            .root_source_file = b.path("src/script/lua_c.h"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        });
        lua_bindings.addIncludePath(b.path("vendor/lua"));
        miyu.addImport("lua_c", lua_bindings.createModule());

        const lua_sources = [_][]const u8{
            "vendor/lua/lapi.c",     "vendor/lua/lauxlib.c",  "vendor/lua/lbaselib.c",
            "vendor/lua/lcode.c",    "vendor/lua/lcorolib.c", "vendor/lua/lctype.c",
            "vendor/lua/ldblib.c",   "vendor/lua/ldebug.c",   "vendor/lua/ldo.c",
            "vendor/lua/ldump.c",    "vendor/lua/lfunc.c",    "vendor/lua/lgc.c",
            "vendor/lua/linit.c",    "vendor/lua/liolib.c",   "vendor/lua/llex.c",
            "vendor/lua/lmathlib.c", "vendor/lua/lmem.c",     "vendor/lua/loadlib.c",
            "vendor/lua/lobject.c",  "vendor/lua/lopcodes.c", "vendor/lua/loslib.c",
            "vendor/lua/lparser.c",  "vendor/lua/lstate.c",   "vendor/lua/lstring.c",
            "vendor/lua/lstrlib.c",  "vendor/lua/ltable.c",   "vendor/lua/ltablib.c",
            "vendor/lua/ltm.c",      "vendor/lua/lundump.c",  "vendor/lua/lutf8lib.c",
            "vendor/lua/lvm.c",      "vendor/lua/lzio.c",
        };
        miyu.addCSourceFiles(.{ .files = &lua_sources, .flags = &.{"-std=c99"} });
        miyu.addIncludePath(b.path("vendor/lua"));
        miyu.link_libc = true;
    }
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
                .imports = &.{.{ .name = "miyu", .module = miyu }},
            }),
        });
        if (install) b.installArtifact(exe);
        const run = b.addRunArtifact(exe);
        run.addPassthruArgs();
        b.step(name, description).dependOn(&run.step);
    }

    const all_tests = b.addTest(.{ .root_module = miyu, .use_llvm = llvm });
    const suite_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/cli/suite.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "miyu", .module = miyu }},
        }),
        .use_llvm = llvm,
    });
    const option_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/cli/options.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "miyu", .module = miyu }},
        }),
        .use_llvm = llvm,
    });
    const test_step = b.step("test", "Test the core and CLI helpers");
    test_step.dependOn(&b.addRunArtifact(all_tests).step);
    test_step.dependOn(&b.addRunArtifact(suite_tests).step);
    test_step.dependOn(&b.addRunArtifact(option_tests).step);
}
