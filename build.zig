// SPDX-License-Identifier: MPL-2.0
const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const llvm = b.option(bool, "llvm", "Override the default Zig code generation backend");
    const lua_enabled = b.option(bool, "lua", "Build the optional Lua scripting host (default: true)") orelse true;
    // C ABI hosts (Python ctypes, libretro frontends) do not reserve megabyte stacks
    // for our lazy machine union. Zig Debug lowers union(enum) checks on the ~728 KiB
    // Core by value, producing multi-megabyte frames (setSaveKind alone needs ~3.6 MiB).
    // Ship C ABI libraries and their C-side tests at ReleaseSafe in Debug builds; an
    // explicit Release mode always wins.
    const c_api_optimize: std.builtin.OptimizeMode = if (optimize == .debug) .safe else optimize;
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

    // Versioned C ABI: build both libraries and install the public header.
    const c_api_module = b.createModule(.{
        .root_source_file = b.path("src/c_api.zig"),
        .target = target,
        .optimize = c_api_optimize,
    });
    const c_api_static = b.addLibrary(.{
        .name = "miyu_static",
        .root_module = c_api_module,
        .linkage = .static,
        .use_llvm = llvm,
    });
    const c_api_shared = b.addLibrary(.{
        .name = "miyu",
        .root_module = c_api_module,
        .linkage = .dynamic,
        .use_llvm = llvm,
    });
    b.installArtifact(c_api_static);
    b.installArtifact(c_api_shared);
    const header_install = b.addInstallHeaderFile(b.path("include/miyu.h"), "miyu.h");
    b.getInstallStep().dependOn(&header_install.step);

    // libretro frontend adapter over the C ABI (core shared library).
    const libretro_c_api = b.createModule(.{
        .root_source_file = b.path("src/c_api.zig"),
        .target = target,
        .optimize = c_api_optimize,
    });
    const libretro_module = b.createModule(.{
        .root_source_file = b.path("src/frontend/libretro.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "miyu_c_api", .module = libretro_c_api }},
    });
    libretro_module.link_libc = true;
    const libretro_shared = b.addLibrary(.{
        .name = "miyu_libretro",
        .root_module = libretro_module,
        .linkage = .dynamic,
        .use_llvm = llvm,
    });
    b.installArtifact(libretro_shared);
    const libretro_info_install = b.addInstallFile(
        b.path("src/frontend/miyu_libretro.info"),
        "share/retroarch/info/miyu_libretro.info",
    );
    b.getInstallStep().dependOn(&libretro_info_install.step);
    const libretro_util_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/frontend/libretro_util.zig"),
            .target = target,
            .optimize = optimize,
        }),
        .use_llvm = llvm,
    });
    b.step("test-libretro", "Test libretro pad mapping and pixel conversion helpers").dependOn(&b.addRunArtifact(libretro_util_tests).step);

    const all_tests = b.addTest(.{ .root_module = miyu, .use_llvm = llvm });
    const test_step = b.step("test", "Test the core, CLI helpers and C ABI");
    test_step.dependOn(&b.addRunArtifact(all_tests).step);
    const c_api_tests = b.addTest(.{ .root_module = c_api_module, .use_llvm = llvm });
    test_step.dependOn(&b.addRunArtifact(c_api_tests).step);
    const c_smoke_module = b.createModule(.{ .target = target, .optimize = optimize });
    c_smoke_module.link_libc = true;
    c_smoke_module.addCSourceFile(.{ .file = b.path("tests/c_abi_smoke.c"), .flags = &.{ "-std=c99", "-Wall", "-Wextra" } });
    c_smoke_module.addIncludePath(b.path("include"));
    c_smoke_module.linkLibrary(c_api_static);
    const c_smoke = b.addExecutable(.{ .name = "c-abi-smoke", .root_module = c_smoke_module, .use_llvm = llvm });
    const c_smoke_run = b.addRunArtifact(c_smoke);
    b.step("c-abi-smoke", "Build and run the C ABI smoke consumer").dependOn(&c_smoke_run.step);
    test_step.dependOn(&c_smoke_run.step);
    // CLI modules are tested with the same package import the executables use.
    for ([_][]const u8{ "src/cli/suite.zig", "src/cli/options.zig", "src/cli/cheats.zig", "src/cli/sidecar.zig" }) |source| {
        const tests = b.addTest(.{
            .root_module = b.createModule(.{
                .root_source_file = b.path(source),
                .target = target,
                .optimize = optimize,
                .imports = &.{.{ .name = "miyu", .module = miyu }},
            }),
            .use_llvm = llvm,
        });
        test_step.dependOn(&b.addRunArtifact(tests).step);
    }
}
