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

// Same tiny loop with TAC enabled at 262144 Hz. TIMA is never read and IE stays
// clear, so this isolates the timer-on tick path that games commonly keep on.
fn timerOnRom() [32768]u8 {
    var rom: [32768]u8 = @splat(0);
    const code = [_]u8{
        0x3e, 0x05, // LD A,0x05 (TAC: enable, 262144 Hz)
        0xe0, 0x07, // LDH (TAC),A
        0x18, 0xfe, // JR -2
    };
    rom[0x100..][0..4].* = .{ 0x00, 0xc3, 0x50, 0x01 }; // NOP; JP 0x0150
    @memcpy(rom[0x150..][0..code.len], &code);
    return rom;
}

// Small ARM encoders keep the workload ROMs readable. Offsets are byte
// offsets into the 0x04000000 IO page, or an ARM data-processing immediate
// expressible in the rotated 8-bit encoding.
fn armMov8(rd: u4, imm: u8) u32 {
    return 0xe3a00000 | (@as(u32, rd) << 12) | imm;
}

fn armStrb(rn: u4, rd: u4, off: u12) u32 {
    return 0xe5c00000 | (@as(u32, rn) << 16) | (@as(u32, rd) << 12) | off;
}

fn armStrh(rn: u4, rd: u4, off: u8) u32 {
    return 0xe1c000b0 | (@as(u32, rn) << 16) | (@as(u32, rd) << 12) |
        (@as(u32, off & 0xf0) << 4) | (off & 0x0f);
}

fn armStr(rn: u4, rd: u4, off: u12) u32 {
    return 0xe5800000 | (@as(u32, rn) << 16) | (@as(u32, rd) << 12) | off;
}

fn emitArm(rom: *[32768]u8, at: *usize, op: u32) void {
    std.mem.writeInt(u32, rom[at.*..][0..4], op, .little);
    at.* += 4;
}

// Game Boy ROM: power on NR52, route all four channels to both outputs, then
// trigger square 1/2, wave (with a non-constant waveform) and noise with
// envelopes pinned at volume 15 and length disabled, then spin in place.
// The APU keeps all four voices active for every timed frame.
fn gbApuRom() [32768]u8 {
    var rom: [32768]u8 = @splat(0);
    const code = [_]u8{
        0x3e, 0x80, 0xe0, 0x26, // LD A,0x80; LDH (NR52),A  (power on, reset regs)
        0x3e, 0x77, 0xe0, 0x24, // NR50: max volume both sides
        0x3e, 0xff, 0xe0, 0x25, // NR51: all channels both sides
        // Channel 1: no sweep, 50% duty, vol 15 pinned, 0x7ff frequency, trigger.
        0xaf, 0xe0, 0x10, 0x3e,
        0x80, 0xe0, 0x11, 0x3e,
        0xf0, 0xe0, 0x12, 0x3e,
        0xff, 0xe0, 0x13, 0x3e,
        0x87, 0xe0, 0x14,
        // Channel 2: same shape without sweep.
        0x3e,
        0x80, 0xe0, 0x16, 0x3e,
        0xf0, 0xe0, 0x17, 0x3e,
        0xff, 0xe0, 0x18, 0x3e,
        0x87, 0xe0, 0x19,
        // Channel 3: DAC on, 100% volume, 0x7ff frequency; write a varied
        // 16-byte waveform before triggering.
        0x3e,
        0x80, 0xe0, 0x1a, 0xaf,
        0xe0, 0x1b, 0x3e, 0x20,
        0xe0, 0x1c, 0x3e, 0xff,
        0xe0, 0x1d,
        0x21, 0x30, 0xff, // LD HL,0xff30
        0x3e, 0xf0, 0x22,
        0x3e, 0x0f, 0x22,
        0x3e, 0xaa, 0x22,
        0x3e, 0x55, 0x22,
        0x3e, 0xf0, 0x22,
        0x3e, 0x0f, 0x22,
        0x3e, 0xaa, 0x22,
        0x3e, 0x55, 0x22,
        0x3e, 0xf0, 0x22,
        0x3e, 0x0f, 0x22,
        0x3e, 0xaa, 0x22,
        0x3e, 0x55, 0x22,
        0x3e, 0xf0, 0x22,
        0x3e, 0x0f, 0x22,
        0x3e, 0xaa, 0x22,
        0x3e, 0x55, 0x22,
        0x3e, 0x87, 0xe0,
        0x1e,
        // Channel 4: vol 15 pinned, noise register non-zero, trigger.
        0xaf, 0xe0,
        0x20, 0x3e, 0xf0,
        0xe0, 0x21, 0x3e,
        0x3f, 0xe0, 0x22,
        0x3e, 0x80, 0xe0,
        0x23,
        0x18, 0xfe, // JR -2
    };
    // Entry stub at reset vector; the program sits after the cartridge header.
    rom[0x100..][0..4].* = .{ 0x00, 0xc3, 0x50, 0x01 }; // NOP; JP 0x0150
    @memcpy(rom[0x150..][0..code.len], &code);
    return rom;
}

// GBA ROM: enable master sound, route all PSG channels and both Direct Sound
// FIFOs (A via timer 0, B via timer 1, ~48 kHz each), trigger square 1/2,
// wave and noise, then repeatedly push fresh words into FIFO A/B. All four
// PSG voices, both FIFOs and both timers stay busy while frames run.
fn gbaAudioRom() [32768]u8 {
    var rom: [32768]u8 = @splat(0);
    var at: usize = 0;
    emitArm(&rom, &at, 0xe3a00301); // mov r0,#0x04000000
    emitArm(&rom, &at, armMov8(1, 0x80));
    emitArm(&rom, &at, armStrb(0, 1, 0x84)); // SOUNDCNT_X master enable
    emitArm(&rom, &at, armMov8(1, 0x77));
    emitArm(&rom, &at, armStrb(0, 1, 0x80)); // SOUNDCNT_L: NR50 max
    emitArm(&rom, &at, armMov8(1, 0xff));
    emitArm(&rom, &at, armStrb(0, 1, 0x81)); // NR51: all channels both sides
    emitArm(&rom, &at, armMov8(1, 0x0f));
    emitArm(&rom, &at, armStrb(0, 1, 0x82)); // SOUNDCNT_H: PSG max, FIFO 100%
    emitArm(&rom, &at, armMov8(1, 0x73));
    emitArm(&rom, &at, armStrb(0, 1, 0x83)); // FIFO A=both/timer0, B=both/timer1
    // Square 1/2 and wave/noise registers (NRx1/2/3/4), offset/value pairs.
    const init = [_]u8{
        0x60, 0x00, 0x62, 0x80, 0x63, 0xf0, 0x64, 0xff, 0x65, 0x87,
        0x68, 0x80, 0x69, 0xf0, 0x6c, 0xff, 0x6d, 0x87, 0x70, 0x80,
        0x72, 0x00, 0x73, 0x20, 0x74, 0xff, 0x78, 0x00, 0x79, 0xf0,
        0x7c, 0x3f, 0x7d, 0x80,
    };
    var k: usize = 0;
    while (k < init.len) : (k += 2) {
        emitArm(&rom, &at, armMov8(1, init[k + 1]));
        emitArm(&rom, &at, armStrb(0, 1, init[k]));
    }
    const pattern = [_]u8{ 0xf0, 0x0f, 0xaa, 0x55 };
    for (0..16) |j| {
        emitArm(&rom, &at, armMov8(1, pattern[j & 3]));
        emitArm(&rom, &at, armStrb(0, 1, @intCast(0x90 + j)));
    }
    emitArm(&rom, &at, armMov8(1, 0x87));
    emitArm(&rom, &at, armStrb(0, 1, 0x75)); // trigger wave after RAM writes
    emitArm(&rom, &at, 0xe2804c01); // add r4,r0,#0x100 (timer IO base)
    emitArm(&rom, &at, 0xe3a01cfe); // mov r1,#0xfe00
    emitArm(&rom, &at, 0xe38110a2); // orr r1,r1,#0xa2 -> 0xfea2 (~48 kHz)
    emitArm(&rom, &at, armStrh(4, 1, 0x00)); // TM0CNT_L
    emitArm(&rom, &at, armStrh(4, 1, 0x04)); // TM1CNT_L
    emitArm(&rom, &at, armMov8(1, 0x80));
    emitArm(&rom, &at, armStrh(4, 1, 0x02)); // TM0CNT_H: enable, prescaler 1
    emitArm(&rom, &at, armStrh(4, 1, 0x06)); // TM1CNT_H: enable, prescaler 1
    emitArm(&rom, &at, armMov8(2, 0x55));
    emitArm(&rom, &at, 0xe1822402); // orr r2,r2,r2,lsl #8
    emitArm(&rom, &at, 0xe1822802); // orr r2,r2,r2,lsl #16 -> 0x55555555
    emitArm(&rom, &at, armMov8(3, 0xaa));
    emitArm(&rom, &at, 0xe1833403); // orr r3,r3,r3,lsl #8
    emitArm(&rom, &at, 0xe1833803); // orr r3,r3,r3,lsl #16 -> 0xaaaaaaaa
    emitArm(&rom, &at, armStr(0, 2, 0xa0)); // FIFO_A word
    emitArm(&rom, &at, armStr(0, 3, 0xa4)); // FIFO_B word
    emitArm(&rom, &at, 0xeafffffc); // b loop (-16 from PC+8)
    return rom;
}

// GBA ROM: DMA3 VBlank-triggered, repeating 32-bit copy of 256 words from ROM
// to VRAM, i.e. 1 KiB transferred on every VBlank without CPU intervention.
fn gbaDmaRom() [32768]u8 {
    var rom: [32768]u8 = @splat(0);
    var at: usize = 0;
    emitArm(&rom, &at, 0xe3a00301); // mov r0,#0x04000000
    emitArm(&rom, &at, 0xe3a01408); // mov r1,#0x08000000 (ROM source)
    emitArm(&rom, &at, armStr(0, 1, 0xd4)); // DMA3SAD
    emitArm(&rom, &at, 0xe3a01406); // mov r1,#0x06000000 (VRAM destination)
    emitArm(&rom, &at, armStr(0, 1, 0xd8)); // DMA3DAD
    emitArm(&rom, &at, 0xe3a01c01); // mov r1,#0x100 (256 words)
    emitArm(&rom, &at, armStrh(0, 1, 0xdc)); // DMA3CNT_L
    emitArm(&rom, &at, 0xe3a01c96); // mov r1,#0x9600
    emitArm(&rom, &at, armStrh(0, 1, 0xde)); // DMA3CNT_H: enable|vblank|repeat|32-bit
    emitArm(&rom, &at, 0xeafffffe); // b .
    return rom;
}

pub fn main(init: std.process.Init) !void {
    const core = try init.arena.allocator().create(miyu.Core);
    std.debug.print("{s}-{s} {s}, bytes: GB/C={d} GBA={d} Core={d}\n", .{ @tagName(builtin.cpu.arch), @tagName(builtin.os.tag), @tagName(builtin.mode), @sizeOf(miyu.GameBoy), @sizeOf(miyu.GameBoyAdvance), @sizeOf(miyu.Core) });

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

    // GB APU with all four channels active, including drain cost.
    {
        const rom = gbApuRom();
        core.* = try .init(.gb, &rom);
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
        std.debug.print("gb APU 4ch + audio drain: median {d} ns/frame\n", .{median(&times)});
    }

    // GBA PSG (four voices) + both Direct Sound FIFOs + timers, including drain.
    {
        const rom = gbaAudioRom();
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
        std.debug.print("gba PSG+FIFO + audio drain: median {d} ns/frame\n", .{median(&times)});
    }

    // GBA DMA3 VBlank repeat: 1 KiB ROM -> VRAM on every VBlank.
    {
        const rom = gbaDmaRom();
        core.* = try .init(.gba, &rom);
        for (0..warmup) |_| _ = try core.runFrame();
        var times: [rounds]u64 = undefined;
        for (&times) |*sample| {
            const start = std.Io.Timestamp.now(init.io, .awake);
            for (0..frames) |_| _ = try core.runFrame();
            sample.* = @intCast(@divTrunc(start.durationTo(.now(init.io, .awake)).toNanoseconds(), frames));
            std.mem.doNotOptimizeAway(core);
        }
        std.debug.print("gba DMA3 VBlank repeat: median {d} ns/frame\n", .{median(&times)});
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

    // Timer-on loop: the timer runs while the CPU spins, exercising the
    // TAC-enabled bus tick path that games keep active for timing and RNG.
    for ([_]miyu.Model{ .gb, .gbc }) |model| {
        const rom = timerOnRom();
        core.* = try .init(model, &rom);
        for (0..warmup) |_| _ = try core.runFrame();
        var times: [rounds]u64 = undefined;
        for (&times) |*sample| {
            const start = std.Io.Timestamp.now(init.io, .awake);
            for (0..frames) |_| _ = try core.runFrame();
            sample.* = @intCast(@divTrunc(start.durationTo(.now(init.io, .awake)).toNanoseconds(), frames));
            std.mem.doNotOptimizeAway(core);
        }
        std.debug.print("{s} timer-on loop: median {d} ns/frame\n", .{ @tagName(model), median(&times) });
    }

    // Snapshot save/load latency and serialized size, for GB and GBA. Values
    // include caller-owned allocation with the standard SMP allocator.
    {
        const allocator = std.heap.smp_allocator;
        const iterations = 8;
        for ([_]miyu.Model{ .gb, .gba }) |model| {
            const rom = if (model == .gba) mode3Rom() else loopRom();
            core.* = try .init(model, &rom);
            for (0..30) |_| _ = try core.runFrame();
            const saved = try core.saveState(allocator);
            defer allocator.free(saved);
            var save_times: [rounds]u64 = undefined;
            for (&save_times) |*sample| {
                const start = std.Io.Timestamp.now(init.io, .awake);
                var bytes: usize = 0;
                for (0..iterations) |_| {
                    const data = try core.saveState(allocator);
                    bytes = data.len;
                    allocator.free(data);
                }
                sample.* = @intCast(@divTrunc(start.durationTo(.now(init.io, .awake)).toNanoseconds(), iterations));
                std.mem.doNotOptimizeAway(bytes);
            }
            var load_times: [rounds]u64 = undefined;
            for (&load_times) |*sample| {
                const start = std.Io.Timestamp.now(init.io, .awake);
                for (0..iterations) |_| try core.loadState(allocator, saved);
                sample.* = @intCast(@divTrunc(start.durationTo(.now(init.io, .awake)).toNanoseconds(), iterations));
            }
            std.debug.print("{s} snapshot save: median {d} ns, bytes={d}\n", .{ @tagName(model), median(&save_times), saved.len });
            std.debug.print("{s} snapshot load: median {d} ns\n", .{ @tagName(model), median(&load_times) });
        }
    }
}
