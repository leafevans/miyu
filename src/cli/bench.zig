// SPDX-License-Identifier: MPL-2.0
//! Performance anchors for the emulation core: synthetic frame workloads,
//! audio-drain cost, scheduler overhead and state sizes. ROMs are built in
//! memory, so the benchmark needs no external images and is reproducible.
//!
//! Report the host, build mode (`-Doptimize=ReleaseFast`) and median ns/frame;
//! the numbers are scheduling/throughput anchors, not game-level frame rates.
const std = @import("std");
const miyu = @import("miyu");
const builtin = @import("builtin");

const frames = 60;
const rounds = 5;
const warmup = 10;

fn median(times: *[rounds]u64) u64 {
    std.mem.sort(u64, times, {}, std.sort.asc(u64));
    return times[rounds / 2];
}

fn mode3Rom() [32768]u8 {
    var rom: [32768]u8 = @splat(0);
    // Enable mode 3, increment r1 and write the first pixel.
    const ops = [_]u32{ 0xe3a00301, 0xe3a01b01, 0xe2811003, 0xe1c010b0, 0xe3a00406, 0xe2811001, 0xe1c010b0, 0xeafffffc };
    for (ops, 0..) |op, i| std.mem.writeInt(u32, rom[i * 4 ..][0..4], op, .little);
    return rom;
}

fn loopRom() [32768]u8 {
    var rom: [32768]u8 = @splat(0);
    rom[0x100..][0..5].* = .{ 0x3c, 0xe0, 0x43, 0x18, 0xfb }; // INC A; LDH (SCX),A; JR -5
    return rom;
}

pub fn main(init: std.process.Init) !void {
    const core = try init.arena.allocator().create(miyu.Core);
    std.debug.print("{s}-{s} {s}, bytes: GB/C={d} GBA={d} Core={d}\n", .{ @tagName(builtin.cpu.arch), @tagName(builtin.os.tag), @tagName(builtin.mode), @sizeOf(miyu.GameBoy), @sizeOf(miyu.Advance), @sizeOf(miyu.Core) });

    for (std.enums.values(miyu.Model)) |model| {
        const rom = if (model == .gba) mode3Rom() else loopRom();
        core.* = try .init(model, &rom);
        for (0..warmup) |_| _ = try core.runFrame();
        var times: [rounds]u64 = undefined;
        for (&times) |*sample| {
            const start = std.Io.Timestamp.now(init.io, .awake);
            for (0..frames) |_| _ = try core.runFrame();
            sample.* = @intCast(@divTrunc(start.durationTo(.now(init.io, .awake)).toNanoseconds(), frames));
            std.mem.doNotOptimizeAway(core);
        }
        std.debug.print("{s} synthetic frame: median {d} ns/frame, pixel0={x}\n", .{ @tagName(model), median(&times), core.frame().pixels[0] });
    }

    // Drain cost on top of GBA frame execution (48 kHz stereo, ~803 frames/frame).
    {
        const rom = mode3Rom();
        core.* = try .init(.gba, &rom);
        var pcm: [4096][2]i16 = undefined;
        for (0..warmup) |_| {
            _ = try core.runFrame();
            std.mem.doNotOptimizeAway(core.drainAudio(&pcm));
        }
        var times: [rounds]u64 = undefined;
        for (&times) |*sample| {
            const start = std.Io.Timestamp.now(init.io, .awake);
            var drained: usize = 0;
            for (0..frames) |_| {
                _ = try core.runFrame();
                drained += core.drainAudio(&pcm);
            }
            sample.* = @intCast(@divTrunc(start.durationTo(.now(init.io, .awake)).toNanoseconds(), frames));
            std.mem.doNotOptimizeAway(drained);
        }
        std.debug.print("gba frame + audio drain: median {d} ns/frame\n", .{median(&times)});
    }

    // Isolate scheduler overhead from instruction execution with a HALT loop.
    const idle = blk: {
        var rom: [32768]u8 = @splat(0);
        rom[0x100] = 0x76;
        break :blk rom;
    };
    for ([_]bool{ false, true }) |batched| {
        core.* = try .init(.gb, &idle);
        _ = try core.runFrame();
        var times: [rounds]u64 = undefined;
        for (&times) |*sample| {
            const start = std.Io.Timestamp.now(init.io, .awake);
            for (0..frames) |_| {
                if (batched) {
                    _ = try core.runFrame();
                } else {
                    const end = core.gb.cycles + 70224;
                    while (core.gb.cycles < end) _ = try core.step();
                }
            }
            sample.* = @intCast(@divTrunc(start.durationTo(.now(init.io, .awake)).toNanoseconds(), frames));
            std.mem.doNotOptimizeAway(core);
        }
        std.debug.print("gb HALT {s}: median {d} ns/frame\n", .{ if (batched) "batched" else "scalar", median(&times) });
    }
}
