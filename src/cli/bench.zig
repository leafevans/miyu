// SPDX-License-Identifier: MPL-2.0
//! Synthetic frame workloads: report per-frame latency, core sizes and the
//! cost of batch execution against scalar stepping.
//!
//! The ROMs are built in memory, so this bench needs no external images and
//! measures scheduler overhead rather than game performance.
const std = @import("std");
const miyu = @import("miyu");

const builtin = @import("builtin");
const frames = 60;

pub fn main(init: std.process.Init) !void {
    const core = try init.arena.allocator().create(miyu.Core);
    std.debug.print("{s}-{s} {s}, bytes: GB/C={d} GBA={d} Core={d}\n", .{ @tagName(builtin.cpu.arch), @tagName(builtin.os.tag), @tagName(builtin.mode), @sizeOf(miyu.GameBoy), @sizeOf(miyu.Advance), @sizeOf(miyu.Core) });
    for (std.enums.values(miyu.Model)) |model| {
        var rom: [32768]u8 = @splat(0);
        if (model == .gba) {
            // Enable mode 3, increment r1 and write the first pixel.
            const ops = [_]u32{ 0xe3a00301, 0xe3a01b01, 0xe2811003, 0xe1c010b0, 0xe3a00406, 0xe2811001, 0xe1c010b0, 0xeafffffc };
            for (ops, 0..) |op, i| std.mem.writeInt(u32, rom[i * 4 ..][0..4], op, .little);
        } else {
            // INC A; LDH (SCX), A; JR -5
            rom[0x100..][0..5].* = .{ 0x3c, 0xe0, 0x43, 0x18, 0xfb };
        }
        core.* = try .init(model, &rom);
        for (0..10) |_| _ = try core.runFrame();
        var samples: [5]u64 = undefined;
        for (&samples) |*sample| {
            const start = std.Io.Timestamp.now(init.io, .awake);
            for (0..frames) |_| _ = try core.runFrame();
            const elapsed = start.durationTo(.now(init.io, .awake));
            sample.* = @intCast(@divTrunc(elapsed.toNanoseconds(), frames));
            std.mem.doNotOptimizeAway(core);
        }
        std.mem.sort(u64, &samples, {}, std.sort.asc(u64));
        std.debug.print("{s}: median {d} ns/frame, pixel0={x}\n", .{ @tagName(model), samples[2], core.frame().pixels[0] });
    }
    // Isolate scheduler overhead from instruction execution.
    var idle: [32768]u8 = @splat(0);
    idle[0x100] = 0x76;
    for ([_]bool{ false, true }) |batch| {
        core.* = try .init(.gb, &idle);
        _ = try core.runFrame();
        var times: [5]u64 = undefined;
        for (&times) |*sample| {
            const start = std.Io.Timestamp.now(init.io, .awake);
            for (0..frames) |_| {
                if (batch) {
                    _ = try core.runFrame();
                } else {
                    const end = core.gb.cycles + 70224;
                    while (core.gb.cycles < end) _ = try core.step();
                }
            }
            const elapsed = start.durationTo(.now(init.io, .awake));
            sample.* = @intCast(@divTrunc(elapsed.toNanoseconds(), frames));
            std.mem.doNotOptimizeAway(core);
        }
        std.mem.sort(u64, &times, {}, std.sort.asc(u64));
        std.debug.print("gb HALT {s}: median {d} ns/frame\n", .{ if (batch) "batched" else "scalar", times[2] });
    }
}
