// SPDX-License-Identifier: MPL-2.0
//! GBA bus regression tests: pipeline/prefetch, HALT/IRQ delivery, DMA timing
//! and repeat, video capture, timers, LCD/keypad, PPU scanlines and cartridge
//! overrides/GPIO.
//!
//! Lives beside the gba package modules (referenced from gba.zig's test block)
//! so both test-core and the full test run include it.
const std = @import("std");
const expect = std.testing.expectEqual;
const init = @import("../gba.zig").init;
const Cpu = @import("../cpu/arm7tdmi.zig");
const Timing = @import("timing.zig");
const save = @import("save.zig");
const VFame = @import("cartridge/vfame.zig").VFame;
const Video = @import("video.zig");

test "pipeline refill charges target N+S, then fetches sequentially" {
    var b = try init(&.{ 0xfe, 0xff, 0xff, 0xea }); // b .
    var cpu: Cpu = .{};
    cpu.r[15] = 0x08000000;
    try expect(22, try b.stepCpu(&cpu));
    try expect(20, try b.stepCpu(&cpu));
    b.write16(0x04000204, 0x4018);
    try expect(14, try b.stepCpu(&cpu));
    try expect(13, try b.stepCpu(&cpu));
    cpu.r[15] = 0x03000000;
    cpu.r[0] = 0x08000001;
    b.write32(0x03000000, 0xe12fff10); // bx r0
    try expect(6, try b.stepCpu(&cpu));
    try expect(0x08000004, b.timing.next_fetch.?);
}

test "HALT follows prescaler phase, LCD boundaries and IRQ propagation" {
    var b = try init(&.{ 0, 0, 0, 0 });
    var cpu: Cpu = .{};
    cpu.cpsr = 0x1f;
    b.halted = true;
    try expect(255, (try b.servicePending(&cpu)).?);
    b.tick(63);
    b.dot = 1000;
    b.write16(0x04000200, 8);
    b.write16(0x04000208, 1);
    b.write32(0x04000100, 0x00c1fffe);
    try expect(8, (try b.servicePending(&cpu)).?);
    b.tick(8);
    try expect(58, (try b.servicePending(&cpu)).?);
    b.tick(60); // two cycles past overflow
    try expect(5, (try b.servicePending(&cpu)).?);
    b.tick(5);
    try expect(3, (try b.servicePending(&cpu)).?);
    try expect(0x18, cpu.r[15]);
}

test "IntrWait re-halt waits for a System-mode IRQ handler to finish" {
    var b = try init(&.{ 0, 0, 0, 0 });
    var cpu: Cpu = .{};
    cpu.cpsr = 0x1f; // System mode, as the TonC dispatcher uses while calling a handler
    b.wait_mask = 1; // VBlankIntrWait suspended
    // A handler running with IME clear but CPU IRQs unmasked must continue,
    // not halt mid-handler.
    b.io[0x208] = 0;
    try expect(@as(?u8, null), try b.servicePending(&cpu));
    try expect(false, b.halted);
    try expect(0, b.io[0x208]);
    // A handler that stays in IRQ mode (CPSR.I set) is likewise left alone.
    cpu.cpsr = 0x92;
    b.io[0x208] = 1;
    try expect(@as(?u8, null), try b.servicePending(&cpu));
    try expect(false, b.halted);
    // Once the handler returns with interrupts unmasked, the wait re-halts.
    cpu.cpsr = 0x1f;
    try expect(@as(?u8, 255), try b.servicePending(&cpu));
    try expect(true, b.halted);
    try expect(1, b.io[0x208]);
}

test "DMA startup counts from HBlank and completion tail delays IRQ" {
    var b = try init(&.{ 0, 0, 0, 0 });
    var cpu: Cpu = .{};
    b.write16(0x04000200, 0x100);
    b.write32(0x040000b0, 0x02000000);
    b.write32(0x040000b4, 0x03000000);
    b.write32(0x040000b8, 0xe4000001);
    b.dot = 1000;
    b.tick(10);
    try expect(1, (try b.servicePending(&cpu)).?);
    b.tick(1);
    try expect(9, (try b.servicePending(&cpu)).?);
    try expect(0, b.io[0x202]);
    b.tick(9);
    try expect(0x100, b.read16(0x04000202));
    try expect(7, b.irq_delay);
}

test "DMA final-beat completion tail depends on memory regions" {
    const Dma = @import("../gba/dma.zig");
    try expect(@as(u8, 2), Dma.completionTail(0x02000000, 0x06000000)); // EWRAM -> VRAM
    try expect(@as(u8, 2), Dma.completionTail(0x08000000, 0x03000000)); // ROM -> IWRAM
    try expect(@as(u8, 2), Dma.completionTail(0x0e000000, 0x06000000)); // SRAM -> VRAM
    try expect(@as(u8, 0), Dma.completionTail(0x08000000, 0x0e000000)); // ROM -> SRAM
    try expect(@as(u8, 0), Dma.completionTail(0x0e000000, 0x08000000)); // SRAM -> ROM
}

test "DMA final beat on VCOUNT 161 clears repeat video capture" {
    var b = try init(&.{ 1, 2, 3, 4 });
    b.write32(0x02000000, 0x11223344);
    b.write32(0x040000d4, 0x02000000);
    b.write32(0x040000d8, 0x03000000);
    b.write32(0x040000dc, 0xb6000001); // repeat, video timing, 32-bit, count 1
    // VCOUNT 162 latches the enabled capture for the following frame.
    b.io[6] = 161;
    b.dot = 1231;
    b.tick(1);
    try std.testing.expectEqual(@as(u8, 162), b.io[6]);
    try std.testing.expect(b.dma.video_active);
    b.io[6] = 160;
    b.dot = 1231;
    b.tick(1);
    try std.testing.expectEqual(@as(u8, 161), b.io[6]);
    try std.testing.expect(b.dma.ready & 8 != 0);
    b.dma.tick(3);
    while (b.dma.ready != 0) _ = b.dma.step(&b);
    try std.testing.expectEqual(@as(u8, 0), b.io[0xdf] & 0x80);
    try std.testing.expectEqual(@as(u32, 0x11223344), b.read32(0x03000000));
}

test "DMA video capture tail survives VCOUNT 162 and repeats while enabled" {
    var b = try init(&.{ 1, 2, 3, 4 });
    for (0..8) |i| b.write32(0x02000000 + @as(u32, @intCast(i * 4)), @intCast(i + 1));
    b.write32(0x040000d4, 0x02000000);
    b.write32(0x040000d8, 0x03000000);
    b.write32(0x040000dc, 0xb6000008); // repeat, video timing, 32-bit, count 8
    b.io[6] = 161;
    b.dot = 1231;
    b.tick(1);
    try std.testing.expectEqual(@as(u8, 162), b.io[6]);
    try std.testing.expect(b.dma.video_active);
    b.io[6] = 160;
    b.dot = 1231;
    b.tick(1);
    try std.testing.expectEqual(@as(u8, 161), b.io[6]);
    try std.testing.expect(b.dma.ready & 8 != 0);
    b.dma.tick(3);
    // One beat only, so the line-161 transfer is still draining at VCOUNT 162.
    _ = b.dma.step(&b);
    try std.testing.expectEqual(@as(u32, 1), b.read32(0x03000000));
    b.io[6] = 161;
    b.dot = 1231;
    b.tick(1);
    try std.testing.expectEqual(@as(u8, 162), b.io[6]);
    try std.testing.expect(b.dma.ready & 8 != 0);
    try std.testing.expect(b.io[0xdf] & 0x80 != 0);
    try std.testing.expect(b.dma.video_active);
    // Finish the remaining beats after VCOUNT 162: repeat reloads the count
    // and keeps the channel enabled for the next frame instead of cancelling.
    while (b.dma.ready != 0) _ = b.dma.step(&b);
    try std.testing.expectEqual(@as(u32, 8), b.read32(0x03000000 + 7 * 4));
    try std.testing.expect(b.io[0xdf] & 0x80 != 0);
    try std.testing.expect(b.dma.video_active);
}

test "KEYCNT recognizes held keys and does not retrigger a held chord" {
    var b = try init(&.{ 0, 0, 0, 0 });
    b.setKeys(3);
    b.write16(0x04000132, 0xc003);
    try expect(0x1000, b.read16(0x04000202));
    b.write16(0x04000202, 0x1000);
    b.setKeys(3);
    try expect(0, b.read16(0x04000202));
    b.setKeys(1);
    b.setKeys(3);
    try expect(0x1000, b.read16(0x04000202));
}

test "forced blank scanlines still advance the affine enable pipeline" {
    var b = try init(&.{ 0, 0, 0, 0 });
    b.io[0] = 0x80; // forced blank
    b.affine.enabled[1] = 1; // BG1 mid enable delay (line 5 avoids prepareLine(0) reset)
    Video.draw(&b, 5);
    try std.testing.expect(b.affine.enabled[1] == 2);
}

test "KEYCNT byte and halfword writes re-evaluate keypad IRQs" {
    var b = try init(&.{ 0, 0, 0, 0 });
    b.setKeys(3); // A + B held
    // AND mode selecting A: fires once, then acknowledge IF bit 12 (0x1000).
    b.write16(0x04000132, 0xc001);
    try std.testing.expect(b.read16(0x04000202) & 0x1000 != 0);
    b.write16(0x04000202, 0x1000);
    // Expanding the mask with a low-byte store must re-arm and fire.
    b.write8(0x04000132, 0x03);
    try std.testing.expect(b.read16(0x04000202) & 0x1000 != 0);
    // A halfword store that expands the mask while disabling IRQs (high byte
    // zero) is evaluated atomically after both bytes: no spurious IRQ.
    b.write16(0x04000202, 0x1000);
    b.write16(0x04000132, 0x0003);
    try std.testing.expect(b.read16(0x04000202) & 0x1000 == 0);
    // Re-enabling with the old mask then expanding via the low byte fires.
    b.write16(0x04000132, 0xc001);
    b.write16(0x04000202, 0x1000);
    b.write8(0x04000132, 0x03);
    try std.testing.expect(b.read16(0x04000202) & 0x1000 != 0);
}

test "display masks retain affine wrap only on BG2 and BG3" {
    var b = try init(&.{ 0, 0, 0, 0 });
    b.write32(0x04000008, 0xffffffff);
    b.write32(0x0400000c, 0xffffffff);
    b.write32(0x04000048, 0xffffffff);
    b.write32(0x04000050, 0xffffffff);
    try expect(0xdfffdfff, b.read32(0x04000008));
    try expect(0xffffffff, b.read32(0x0400000c));
    try expect(0x3f3f3f3f, b.read32(0x04000048));
    try expect(0x1f1f3fff, b.read32(0x04000050));
}

test "DMA retains a private latch across transfers and selects the destination lane" {
    var b = try init(&.{ 0, 0, 0, 0 });
    b.write32(0x02000000, 0x12345678);
    for ([_]u32{ 0x040000b0, 0x040000bc, 0x040000b0 }, 0..) |base, i| {
        b.write32(base, if (i == 0) 0x02000000 else 0);
        b.write32(base + 4, if (i == 0) 0x03000000 else 0x03000006);
        b.write32(base + 8, if (i == 0) 0x84000001 else 0x80000001);
        b.tick(3);
        _ = b.dma.step(&b);
        if (i == 1) try expect(0, b.read16(0x03000006));
    }
    try expect(0x1234, b.read16(0x03000006));
}

test "immediate DMA from or to the SRAM window keeps the prefetch wait index in range" {
    // 0x0e000000 is SRAM, not a Game Pak ROM region: the prefetch-stop wait
    // lookup used to index seq_wait[3] out of bounds when the pipeline was hot.
    var b = try init(&.{ 0, 0, 0, 0 });
    b.write16(0x04000204, 0x4018); // WAITCNT: prefetch on, fast waits
    b.timing.pipeline_active = true;
    b.timing.prefetch_credit = 4;
    b.timing.next_fetch = 0x08000000;
    b.write32(0x040000bc, 0x0e000000); // DMA1 SAD: SRAM window
    b.write32(0x040000c0, 0x03000000); // DMA1 DAD: IWRAM
    b.write16(0x040000c4, 1);
    b.write16(0x040000c6, 0x8400); // enable, immediate, 32-bit
    b.dma.tick(3);
    _ = b.dma.step(&b);
    try expect(0, b.dma.ready);
    // DMA3 EWRAM -> SRAM window, same hot prefetch pipeline.
    var c = try init(&.{ 0, 0, 0, 0 });
    c.write16(0x04000204, 0x4018);
    c.timing.pipeline_active = true;
    c.timing.prefetch_credit = 4;
    c.timing.next_fetch = 0x08000000;
    c.write32(0x040000d4, 0x02000000);
    c.write32(0x040000d8, 0x0e000000);
    c.write16(0x040000dc, 1);
    c.write16(0x040000de, 0x8400);
    c.dma.tick(3);
    _ = c.dma.step(&c);
    try expect(0, c.dma.ready);
}

test "write-only IO exposes ARM fetch lanes without changing DMA registers" {
    var b = try init(&.{ 0, 0, 0x91, 0xe5, 0, 0, 0, 0, 0x78, 0x56, 0x34, 0x12 });
    var cpu: Cpu = .{};
    cpu.r[1] = 0x040000b0;
    b.write32(cpu.r[1], 0x03000020);
    _ = try b.stepCpu(&cpu);
    try expect(0x12345678, cpu.r[0]);
    try expect(0x03000020, b.read32(cpu.r[1]));
}

test "Thumb ROM prefetch is replicated on the open bus" {
    var b = try init(&.{ 8, 0x68, 0, 0, 0xef, 0xbe });
    var cpu: Cpu = .{};
    cpu.cpsr |= 0x20;
    cpu.r[1] = 0x04000010;
    _ = try b.stepCpu(&cpu);
    try expect(0xbeefbeef, cpu.r[0]);
}

test "Thumb IWRAM open bus retains the two instruction lanes" {
    var b = try init(&.{ 0, 0, 0, 0 });
    for ([_]u32{ 0x03000000, 0x03000002 }) |pc| {
        var cpu: Cpu = .{};
        cpu.r[15] = pc;
        cpu.cpsr |= 0x20;
        cpu.r[1] = 0x04000010;
        b.write16(pc, 0x6808); // ldr r0, [r1]
        b.write16(pc + 2, 0x1234);
        b.write16(pc + 4, 0x5678);
        _ = try b.stepCpu(&cpu);
        try expect(@as(u32, if (pc & 2 == 0) 0x12345678 else 0x56781234), cpu.r[0]);
    }
}

test "timer IO synchronizes the data beat exactly once" {
    var b = try init(&.{ 0, 0, 0, 0 });
    var cpu: Cpu = .{};
    cpu.r[15] = 0x03000000;
    cpu.r[1] = 0x04000100;
    cpu.r[0] = 0x00800010;
    b.write32(0x03000000, 0xe5810000); // str r0, [r1]
    b.write32(0x03000004, 0xe5912000); // ldr r2, [r1]
    try expect(2, try b.step(&cpu));
    try expect(0x10, b.read16(0x04000100));
    try expect(3, try b.step(&cpu));
    try expect(0x00800010, cpu.r[2]);
    // The CPU sampled 0x10, but the live counter advanced through the load.
    try expect(0x13, b.read16(0x04000100));
    try expect(5, b.dot);
}

test "timer read latency does not delay overflow or cascade" {
    var b = try init(&.{ 0, 0, 0, 0 });
    var cpu: Cpu = .{};
    cpu.r[15] = 0x03000000;
    cpu.r[1] = 0x04000100;
    cpu.r[0] = 0x00c0ffff;
    b.write32(0x03000000, 0xe5810000); // str r0, [r1]
    b.write32(0x03000004, 0xe5912000); // ldr r2, [r1]
    b.write32(0x04000104, 0x00840000);
    _ = try b.step(&cpu);
    try expect(0, b.read16(0x04000104));
    _ = try b.step(&cpu);
    try expect(3, b.read16(0x04000104));
    try expect(8, b.read16(0x04000202));
}

test "scheduled IRQ stays in flight after IF acknowledge and wakes HALT" {
    var b = try init(&.{ 0, 0, 0, 0 });
    var cpu: Cpu = .{};
    b.write16(0x04000200, 8);
    b.write16(0x04000208, 1);
    b.io[0x202] = 8;
    b.halted = true;
    b.tick(3);
    b.write16(0x04000202, 8);
    try expect(4, (try b.servicePending(&cpu)).?);
    b.tick(4);
    try std.testing.expect((try b.servicePending(&cpu)) != null);
    try expect(false, b.halted);
    try expect(0x18, cpu.r[15]);
}

test "ROM data access keeps the fetch stage two instructions ahead" {
    var b = try init(&.{ 0, 0, 0x91, 0xe5, 0, 0, 0xa0, 0xe1 });
    var cpu: Cpu = .{};
    cpu.r[1] = 0x08000000;
    _ = b.timing.refill(cpu.r[15], 4, false);
    _ = try b.stepCpu(&cpu);
    try expect(true, b.timing.pipeline_active);
    try expect(null, b.timing.next_fetch);
    try expect(8, try b.stepCpu(&cpu));
    try expect(0x08000010, b.timing.next_fetch.?);
}

test "VRAM code keeps two prefetched opcodes across stores to their addresses" {
    var b = try init(&.{ 0, 0, 0, 0 });
    const base: u32 = 0x06000000;
    // r0 starts at 0; r1 points at the two instructions that get overwritten.
    // Each add is patched to zero after the CPU already latched it.
    b.write32(base + 0x00, 0xe3a00011); // mov r0, #0x11
    b.write32(base + 0x04, 0xe5812000); // str r2, [r1]
    b.write32(base + 0x08, 0xe5812004); // str r2, [r1, #4]
    b.write32(base + 0x0c, 0xe2800022); // add r0, r0, #0x22 (later overwritten)
    b.write32(base + 0x10, 0xe2800033); // add r0, r0, #0x33 (later overwritten)
    b.write32(base + 0x14, 0xe2800044); // add r0, r0, #0x44
    var cpu: Cpu = .{};
    cpu.r[15] = base;
    cpu.r[1] = base + 0x0c;
    cpu.r[2] = 0;
    for (0..6) |_| _ = try b.stepCpu(&cpu);
    try expect(0xaa, cpu.r[0]);
    // The patched words really are zero; execution used the prefetched copies.
    try expect(0, b.read32(base + 0x0c));
    try expect(0, b.read32(base + 0x10));
}

test "host code writes invalidate stale prefetched opcodes" {
    var b = try init(&.{ 0, 0, 0, 0 });
    const base: u32 = 0x03000000;
    b.write32(base + 0, 0xe3a00011); // mov r0, #0x11
    b.write32(base + 4, 0xe3a00022); // mov r0, #0x22
    var cpu: Cpu = .{};
    cpu.r[15] = base;
    _ = try b.stepCpu(&cpu);
    try expect(0x11, cpu.r[0]);
    // Host/debugger patching the already-prefetched next word must be seen.
    b.write32(base + 4, 0xe3a00033); // mov r0, #0x33
    _ = try b.stepCpu(&cpu);
    try expect(0x33, cpu.r[0]);
}

test "linear reads preserve mirrored lanes and incomplete ROM tails" {
    var b = try init(&.{ 1, 2, 3, 4, 5 });
    try expect(0x04030201, b.read32(0x0a000003));
    try expect(0x00030005, b.read32(0x08000004));
    b.write32(0x03007ffc, 0x89abcdef);
    try expect(0x89abcdef, b.read32(0x0300ffff));
    try expect(0x89ab, b.read16(0x0300ffff));
}

test "memory, keys and immediate DMA3" {
    var b = try init(&.{ 1, 2, 3, 4 });
    try expect(@as(u32, 0x04030201), b.read32(0x0c000000));
    b.setKeys(0x201);
    try expect(@as(u16, 0x1fe), b.read16(0x04000130));
    b.write8(0x05000001, 0x42);
    try expect(@as(u16, 0x4242), b.read16(0x05000400));
    b.write32(0x02040000, 0x12345678);
    b.write32(0x040000d4, 0x02000000);
    b.write32(0x040000d8, 0x06010000);
    b.write32(0x040000dc, 0x84000001);
    try expect(@as(u8, 3), b.dma.step(&b));
    b.tick(3);
    // 32-bit EWRAM read (6) + VRAM write (2); an immediate incrementing
    // transfer resumes the CPU without the completion tail.
    try expect(@as(u8, 8), b.dma.step(&b));
    try expect(@as(u32, 0x12345678), b.read32(0x06018000));
    try expect(@as(u8, 4), b.read8(0x040000df));
}

test "timer prescaler phase, deferred reload and restart" {
    var b = try init(&.{ 0, 0, 0, 0 });
    const base = 0x04000100;
    b.tick(63);
    b.write32(base, 0x0085fffe);
    b.tick(2);
    try std.testing.expectEqual(0xffff, b.read16(base));
    b.write16(base, 42);
    b.tick(63);
    try std.testing.expectEqual(0xffff, b.read16(base));
    b.tick(1);
    try std.testing.expectEqual(42, b.read16(base));
    b.write8(base + 2, 0);
    b.write16(base, 7);
    b.tick(100);
    try std.testing.expectEqual(42, b.read16(base));
    b.write8(base + 2, 0x80);
    try std.testing.expectEqual(7, b.read16(base));
}

test "timer reload on a cascade edge is visible only on that beat" {
    var b = try init(&.{ 0, 0, 0, 0 });
    const base = 0x04000100;
    b.write32(base + 4, 0x00c4ffff);
    b.write32(base, 0x00c0fffe);
    b.tick(2);
    b.write16(base, 0x1234);
    b.write16(base + 4, 0x5678);
    try expect(0, b.read16(0x04000202));
    b.commitIrqGather();
    try expect(0x18, b.read16(0x04000202));
    try expect(0x1234, b.read16(base));
    try expect(0x5678, b.read16(base + 4));
    b.tick(1);
    b.write16(base, 0);
    b.write16(base + 4, 0);
    try expect(0x1235, b.read16(base));
    try expect(0x5678, b.read16(base + 4));
}

test "running ARM samples timer IRQ before the vector refill" {
    var b = try init(&.{ 0, 0, 0, 0 });
    var cpu: Cpu = .{};
    cpu.cpsr = 0x1f;
    b.write16(0x04000200, 8);
    b.write16(0x04000208, 1);
    b.write32(0x04000100, 0x00c0fffd);
    b.tick(7);
    try expect(null, try b.servicePending(&cpu));
    b.tick(1);
    try expect(5, (try b.servicePending(&cpu)).?);
    try expect(0x18, cpu.r[15]);
    try expect(0x08000004, cpu.r[14]);
}

test "IME enable over a pending timer IRQ lets one instruction retire and prices its abandoned fetch" {
    var b = try init(&.{ 0, 0, 0, 0 });
    var cpu: Cpu = .{};
    cpu.cpsr = 0x1f;
    b.write16(0x04000200, 8); // IE: timer 0
    b.io[0x202] = 8; // IF already pending before IME is enabled
    b.write16(0x04000208, 1);
    // The IME store arms the hold/entry bits in the packed irq delay.
    try std.testing.expect(b.irq_delay & 0x18 != 0);
    try std.testing.expectEqual(@as(?u8, null), try b.servicePending(&cpu));
    // One IWRAM instruction (three cycles) retires before the vector.
    b.tick(3);
    cpu.r[15] = 0x03000000;
    try std.testing.expectEqual(@as(?u8, null), try b.servicePending(&cpu));
    b.tick(2);
    // Entry = 2 + one abandoned IWRAM fetch (1 cycle); no BIOS refill extra.
    try expect(3, (try b.servicePending(&cpu)).?);
    try expect(0x18, cpu.r[15]);
    try expect(0x03000004, cpu.r[14]);
}

test "timer cascade preserves multiple overflows and latches IF" {
    var b = try init(&.{ 0, 0, 0, 0 });
    const base = 0x04000100;
    b.write32(base, 0x00c0ffff);
    b.write32(base + 4, 0x00c4fffe);
    b.write32(base + 8, 0x00c4fffd);
    b.write32(base + 12, 0x00c4ffff);
    b.tick(11);
    try std.testing.expectEqual(0xffff, b.read16(base + 4));
    try std.testing.expectEqual(0xffff, b.read16(base + 8));
    try expect(0, b.read16(0x04000202));
    b.commitIrqGather();
    try std.testing.expectEqual(0x78, b.read16(0x04000202));
    b.write16(0x04000202, 0x78);
    b.write8(base + 6, 0);
    b.tick(6);
    try expect(0, b.read16(0x04000202));
    b.commitIrqGather();
    try std.testing.expectEqual(8, b.read16(0x04000202));
}

test "timer IRQ suppression compares the reduced prescaler phase" {
    var b = try init(&.{ 0, 0, 0, 0 });
    const base = 0x04000100;
    b.write32(base, 0x00c3ffff); // timer 0, prescaler 1024, IRQ on
    b.tick(1024);
    try std.testing.expect(b.irq_gather & 8 != 0);
    // The overflow lands at phase 0; disabling TM0CNT_H on that phase
    // suppresses the gathered IRQ just like any other matching phase.
    b.write8(base + 2, 0);
    try std.testing.expect(b.irq_gather & 8 == 0);
    b.commitIrqGather();
    try expect(0, b.read16(0x04000202));
}

test "bitmap scanlines, page selection and mode 5 clipping" {
    var b = try init(&.{ 0, 0, 0, 0 });
    b.write16(0x04000000, 0x403);
    b.write16(0x06000000, 0xfc00);
    for (0..4) |_| b.tick(252);
    try expect(@as(u16, 0x7c00), b.pixels[0]);
    b.write16(0x04000000, 0x414);
    b.write16(0x050001fe, 0x3e0);
    b.write16(0x0600a0f0, 0xff00);
    b.tick(224);
    for (0..4) |_| b.tick(252);
    try expect(@as(u16, 0x3e0), b.pixels[241]);
    b.write16(0x04000000, 0x415);
    b.write32(0x0600a280, 0x1f);
    b.write16(0x05000000, 0x1234);
    b.tick(224);
    for (0..4) |_| b.tick(252);
    try expect(@as(u16, 31), b.pixels[480]);
    try expect(@as(u16, 0x1234), b.pixels[640]);
}

test "LCD interrupts and frame wrap" {
    var b = try init(&.{ 0, 0, 0, 0 });
    b.write16(0x04000004, 0xa038);
    for (0..160 * 8) |_| b.tick(154);
    try expect(@as(u8, 160), b.io[6]);
    try expect(@as(u8, 7), b.io[0x202]);
    b.write16(0x04000202, 7);
    try expect(@as(u8, 0), b.io[0x202]);
    for (0..68 * 8) |_| b.tick(154);
    try expect(@as(u8, 0), b.io[6]);
    try expect(@as(u8, 0), b.io[4] & 7);
}

test "DMA count latches at enable and reloads on repeat" {
    var b = try init(&.{ 0, 0, 0, 0 });
    var cpu: Cpu = .{};
    for (0..8) |i| b.write16(0x03000100 + @as(u32, @intCast(i * 2)), @intCast(i + 1));
    b.write32(0x040000d4, 0x03000100);
    b.write32(0x040000d8, 0x03000200);
    b.write32(0x040000dc, 0x92600002); // VBlank, repeat, 16-bit, increment/reload destination, count 2
    b.write16(0x040000dc, 4); // reload latch only; the running first transfer keeps count 2
    for (0..2) |phase| {
        b.io[6] = 159;
        b.dot = 1231;
        b.tick(1);
        _ = try b.step(&cpu); // three-cycle startup
        while (b.dma.ready != 0) _ = try b.step(&cpu);
        if (phase == 0) {
            try expect(1, b.read16(0x03000200));
            try expect(2, b.read16(0x03000202));
            try expect(0, b.read16(0x03000204));
        } else {
            try expect(3, b.read16(0x03000200));
            try expect(6, b.read16(0x03000206));
        }
    }
}

test "per-title overrides select save and cartridge hardware" {
    var rom: [0x200]u8 = @splat(0);
    const cases = [_]struct { code: *const [4]u8, kind: save.Kind, rtc: bool, solar: bool, gyro: bool, tilt: bool, rumble: bool }{
        .{ .code = "AXVE", .kind = .flash128, .rtc = true, .solar = false, .gyro = false, .tilt = false, .rumble = false },
        .{ .code = "BPRE", .kind = .flash128, .rtc = false, .solar = false, .gyro = false, .tilt = false, .rumble = false },
        .{ .code = "U3IE", .kind = .eeprom8k, .rtc = true, .solar = true, .gyro = false, .tilt = false, .rumble = false },
        .{ .code = "KYGE", .kind = .eeprom8k, .rtc = false, .solar = false, .gyro = false, .tilt = true, .rumble = false },
        .{ .code = "RZWE", .kind = .sram, .rtc = false, .solar = false, .gyro = true, .tilt = false, .rumble = true },
        .{ .code = "AI2E", .kind = .none, .rtc = false, .solar = false, .gyro = false, .tilt = false, .rumble = false },
    };
    for (cases) |c| {
        @memcpy(rom[0xac..0xb0], c.code);
        var b = try init(&rom);
        try expect(c.kind, b.save.kind);
        if (c.kind == .eeprom8k) try expect(8192, b.save.bytes().len);
        try expect(c.rtc, b.rtc.enabled);
        try expect(c.solar, b.gpio.solar);
        try expect(c.gyro, b.gpio.gyro);
        try expect(c.tilt, b.gpio.tilt);
        try expect(c.rumble, b.gpio.rumble);
    }
}

test "fallback overrides select Classic NES EEPROM and Pokémon hack Flash with RTC" {
    var rom: [0x200]u8 = @splat(0);
    @memcpy(rom[0xac..0xb0], "FABC");
    var b = try init(&rom);
    try expect(.eeprom8k, b.save.kind);
    try expect(8192, b.save.bytes().len);
    try expect(false, b.rtc.enabled);

    @memset(rom[0xac..0xb0], 0);
    @memcpy(rom[0x108..0x11c], "pokemon red version\x00");
    b = try init(&rom);
    try expect(.flash128, b.save.kind);
    try expect(0x20000, b.save.bytes().len);
    try expect(true, b.rtc.enabled);
}

test "tilt register window and rumble motor use cartridge GPIO" {
    var rom: [0x200]u8 = @splat(0);
    @memcpy(rom[0xac..0xb0], "KYGE");
    var b = try init(&rom);
    b.gpio.setTiltInput(0x321, 0x654);
    b.write8(0x0e008000, 0x55);
    b.write8(0x0e008100, 0xaa);
    try expect(0x21, b.read8(0x0e008200));
    try expect(0x83, b.read8(0x0e008300));
    try expect(0x54, b.read8(0x0e008400));
    try expect(0x06, b.read8(0x0e008500));
    try expect(0xff, b.read8(0x0e008600));

    @memcpy(rom[0xac..0xb0], "V49E");
    b = try init(&rom);
    b.write16(0x080000c6, 8);
    b.write16(0x080000c4, 8);
    try expect(true, b.gpio.rumble_motor);
    b.write16(0x080000c4, 0);
    try expect(false, b.gpio.rumble_motor);
}

test "HLE SoftReset restores BIOS stacks, clears top IWRAM and restarts at ROM" {
    var rom: [0x200]u8 = @splat(0);
    // ARM `swi #0` at 0x08000100.
    std.mem.writeInt(u32, rom[0x100..0x104], 0xef000000, .little);
    var b = try init(&rom);
    var cpu: Cpu = .{};
    cpu.cpsr = 0x1f;
    cpu.r[15] = 0x08000100;
    cpu.r[0..13].* = .{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13 };
    cpu.r[13] = 0x03007e00;
    cpu.r[14] = 0xdeadbeef;
    cpu.banks[2] = .{ 0x11111111, 0x22222222 };
    cpu.saved[2] = 0x60000010;
    cpu.banks[3] = .{ 0x33333333, 0x44444444 };
    cpu.saved[3] = 0x800000d3;
    cpu.irq_unmasked = true;
    b.iwram[0x7df0] = 0x5a;
    @memset(b.iwram[0x7e00..0x8000], 0xaa);
    b.iwram[0x7ffa] = 0;
    _ = try b.step(&cpu);
    try expect(0x08000000, cpu.r[15]);
    try expect(0x1f, cpu.cpsr);
    for (cpu.r[0..13]) |value| try expect(0, value);
    try expect(0x03007f00, cpu.r[13]);
    try expect(0x08000000, cpu.r[14]);
    try expect(0x03007f00, cpu.banks[0][0]);
    try expect(0x08000000, cpu.banks[0][1]);
    try expect(0x03007fa0, cpu.banks[2][0]);
    try expect(0, cpu.banks[2][1]);
    try expect(0, cpu.saved[2]);
    try expect(0x03007fe0, cpu.banks[3][0]);
    try expect(0, cpu.banks[3][1]);
    try expect(0, cpu.saved[3]);
    try expect(false, cpu.irq_unmasked);
    try expect(0x5a, b.iwram[0x7df0]);
    for (b.iwram[0x7e00..0x8000]) |value| try expect(0, value);
}

test "HLE SoftReset uses the EWRAM entry point when the BIOS flag is set" {
    var rom: [0x200]u8 = @splat(0);
    std.mem.writeInt(u32, rom[0x100..0x104], 0xef000000, .little);
    var b = try init(&rom);
    var cpu: Cpu = .{};
    cpu.r[15] = 0x08000100;
    b.iwram[0x7ffa] = 1;
    _ = try b.step(&cpu);
    try expect(0x02000000, cpu.r[15]);
    try expect(0x02000000, cpu.r[14]);
    try expect(0x1f, cpu.cpsr);
    try expect(0, b.iwram[0x7ffa]);
}

test "VFame cart returns pattern data beyond ROM and remaps SRAM writes" {
    var rom: [0x1000]u8 = @splat(0);
    const init_sequence = [16]u8{ 0xb4, 0x00, 0x9f, 0xe5, 0x99, 0x10, 0xa0, 0xe3, 0x00, 0x10, 0xc0, 0xe5, 0xac, 0x00, 0x9f, 0xe5 };
    @memcpy(rom[0x57..0x67], &init_sequence);
    var bus = try init(&rom);
    try std.testing.expect(bus.vfame != null);
    const out16 = 0x08001234;
    try expect(@as(u16, @truncate(VFame.patternValue(out16, 16))), bus.read16(out16));
    try expect(VFame.patternValue(out16, 32), bus.read32(out16));
    // Install SRAM mode 0 through the documented 0xFFF8..0xFFFC handshake.
    for ([_]u8{ 0x99, 0x02, 0x05, 0x02, 0x03 }, 0..) |byte, i|
        bus.write8(0x0e00fff8 + @as(u32, @intCast(i)), byte);
    bus.write8(0x0e00fffe, 0);
    bus.write8(0x0e001234, 0x5a);
    try expect(0x5a, bus.save.bytes()[0x1234]);
    try std.testing.expect(bus.save.kind == .sram);
}

test "64 MiB bootleg multicart maps the selected bank after the settle delay" {
    const rom = try std.testing.allocator.alloc(u8, 0x4000000);
    defer std.testing.allocator.free(rom);
    @memset(rom, 0);
    @memcpy(rom[0xac..0xb2], "AXVJ01");
    rom[0x1000] = 0x22;
    rom[0x2001000] = 0x11;
    var bus = try init(rom);
    try std.testing.expect(bus.multicart != null and bus.vfame == null and bus.save.kind == .sram);
    try expect(@as(u8, 0x22), bus.read8(0x08001000));
    bus.write8(0x0e000002, 0x10); // bank 1; schedules 300-cycle settle
    bus.write8(0x0e000004, 0); // size 0x40 blocks = full 32 MiB window
    try expect(@as(u16, 300), bus.multicart.?.settle);
    try expect(@as(u8, 1), bus.multicart.?.bank);
    bus.tick(255);
    try expect(@as(u16, 45), bus.multicart.?.settle);
    bus.tick(44);
    try expect(@as(u16, 1), bus.multicart.?.settle);
    try expect(@as(u8, 0x22), bus.read8(0x08001000));
    bus.tick(1);
    try expect(@as(u32, 0x2000000), bus.multicart.?.active_offset);
    try expect(@as(u32, 0x2000000), bus.multicart.?.active_size);
    try expect(@as(u8, 0x11), bus.read8(0x08001000));
    try expect(@as(usize, 0x2000000), bus.activeRom().len);
}

test "unmarked carts lazily detect SRAM and never promote on ROM reads" {
    var rom: [0x200]u8 = @splat(0);
    rom[0x10] = 0x5a;
    var b = try init(&rom);
    try expect(save.Kind.auto, b.save.kind);
    try expect(@as(usize, 0x8000), b.save.bytes().len);
    // Normal ROM reads, including through the 0x0D mirror, select nothing.
    try expect(@as(u16, 0x5a), b.read16(0x08000010));
    try expect(@as(u16, 0), b.read16(0x0d000000)); // open bus, not an EEPROM bit
    try expect(save.Kind.auto, b.save.kind);
    // First SRAM-window access selects 32 KiB SRAM.
    try expect(@as(u8, 0xff), b.read8(0x0e001234));
    try expect(save.Kind.sram, b.save.kind);
    b.write8(0x0e008001, 0x42);
    try expect(@as(u8, 0x42), b.read8(0x0e000001));
    // A first ordinary write (even through the 0x0F mirror) also selects SRAM.
    b = try init(&rom);
    b.write8(0x0f000100, 0x77);
    try expect(save.Kind.sram, b.save.kind);
    try expect(@as(u8, 0x77), b.read8(0x0e000100));
    // Library markers remain explicit.
    @memcpy(rom[0..9], "SRAM_V110");
    b = try init(&rom);
    try expect(save.Kind.sram, b.save.kind);
}

test "unmarked carts lazily detect EEPROM from a 16-bit store and from DMA3" {
    var rom: [0x200]u8 = @splat(0);
    var b = try init(&rom);
    try expect(save.Kind.auto, b.save.kind);
    try std.testing.expect(b.save.isEeprom(0x0d000000) and !b.save.isSerial());
    // CPU halfword store into the EEPROM window promotes, then clocks bits.
    b.write16(0x0d000000, 1);
    try expect(save.Kind.eeprom512, b.save.kind);
    try expect(@as(usize, 512), b.save.bytes().len);
    b.write16(0x0d000000, 0); // write opcode
    const block: u32 = 3;
    for (0..6) |i| b.write16(0x0d000000, @intCast((block >> @intCast(5 - i)) & 1));
    const value: u64 = 0x0123456789abcdef;
    for (0..64) |i| b.write16(0x0d000000, @intCast((value >> @intCast(63 - i)) & 1));
    b.write16(0x0d000000, 0); // stop bit
    try expect(value, std.mem.readInt(u64, b.save.data[24..][0..8], .big));
    // A DMA3 transfer into the window promotes and keeps the 14-bit width.
    b = try init(&rom);
    b.write32(0x040000d4, 0x02000000);
    b.write32(0x040000d8, 0x0d000000);
    b.write32(0x040000dc, 0x80510051); // enable, 16-bit, fixed dest, count 81
    try expect(save.Kind.eeprom8k, b.save.kind);
    try expect(@as(u8, 14), b.save.address_bits);
    b.tick(3);
    while (b.dma.ready != 0) _ = b.dma.step(&b);
    try expect(save.Kind.eeprom8k, b.save.kind);
    try expect(@as(usize, 8192), b.save.bytes().len);
}

test "unmarked carts lazily detect Flash unlock and widen on bank 1" {
    var rom: [0x200]u8 = @splat(0);
    var b = try init(&rom);
    try expect(save.Kind.auto, b.save.kind);
    b.write8(0x0e005555, 0xaa);
    try expect(save.Kind.flash64, b.save.kind);
    try expect(@as(usize, 0x10000), b.save.bytes().len);
    b.write8(0x0e002aaa, 0x55);
    b.write8(0x0e005555, 0xa0);
    b.write8(0x0e000100, 0x5a);
    b.write8(0x0e005555, 0xaa);
    b.write8(0x0e002aaa, 0x55);
    b.write8(0x0e005555, 0xa0);
    b.write8(0x0e000100, 0xa5);
    // Programming only clears bits; DQ7 reads inverted while the 650-cycle
    // program window is active in the default settling sector 0.
    try expect(@as(u8, 0x80), b.read8(0x0e000100));
    while (b.save.settle_cycles != 0) b.save.tick(255);
    try expect(@as(u8, 0x00), b.read8(0x0e000100));
    // Selecting bank 1 on the 64 KiB part upgrades to 128 KiB flash.
    b.write8(0x0e005555, 0xaa);
    b.write8(0x0e002aaa, 0x55);
    b.write8(0x0e005555, 0xb0);
    b.write8(0x0e000000, 1);
    try expect(save.Kind.flash128, b.save.kind);
    try expect(@as(usize, 0x20000), b.save.bytes().len);
    b.write8(0x0e005555, 0xaa);
    b.write8(0x0e002aaa, 0x55);
    b.write8(0x0e005555, 0xa0);
    b.write8(0x0e000180, 0x11);
    try expect(@as(u8, 0x80), b.read8(0x0e000180));
    while (b.save.settle_cycles != 0) b.save.tick(255);
    try expect(@as(u8, 0x11), b.read8(0x0e000180));
    b.write8(0x0e005555, 0xaa);
    b.write8(0x0e002aaa, 0x55);
    b.write8(0x0e005555, 0xb0);
    b.write8(0x0e000000, 0);
    try expect(@as(u8, 0xff), b.read8(0x0e000180));
}

test "flash sector erase reports DQ7 busy through the bus until its window ends" {
    var rom: [0x200]u8 = @splat(0);
    @memcpy(rom[0xac..0xb0], "AXVE");
    var b = try init(&rom);
    try expect(save.Kind.flash128, b.save.kind);
    // Unlock, enter erase mode and erase sector 0 at 0x0E000000.
    b.write8(0x0e005555, 0xaa);
    b.write8(0x0e002aaa, 0x55);
    b.write8(0x0e005555, 0x80);
    b.write8(0x0e005555, 0xaa);
    b.write8(0x0e002aaa, 0x55);
    b.write8(0x0e000000, 0x30);
    try expect(@as(u32, save.flash_erase_cycles), b.save.settle_cycles);
    // First busy read: DQ7 low, DQ6 low. The next read toggles DQ6 to high.
    try expect(@as(u8, 0x00), b.read8(0x0e000000));
    b.tick(200);
    b.tick(100); // 300 cycles elapsed, still far below 30000
    try expect(@as(u8, 0x40), b.read8(0x0e000000));
    b.tick(255);
    b.tick(255);
    b.tick(255); // 1065 cycles elapsed; DQ6 toggles back to low
    try expect(@as(u8, 0x00), b.read8(0x0e000000));
    while (b.save.settle_cycles != 0) b.save.tick(255);
    try expect(@as(u8, 0xff), b.read8(0x0e000000));
}
test "Pokemon hacks enable vbaBugCompat; ordinary titles do not" {
    var rom: [0x200]u8 = @splat(0);
    var b = try init(&rom);
    try std.testing.expect(!b.vba_bug_compat);
    try expect(save.Kind.auto, b.save.kind);
    // An AXVE hack w/ unknown CRC gets FLASH1M+RTC+VBA quirks, even though
    // the static table also lists retail AXVE.
    @memcpy(rom[0xac..0xb0], "AXVE");
    b = try init(&rom);
    try std.testing.expect(b.vba_bug_compat and b.rtc.enabled);
    try expect(save.Kind.flash128, b.save.kind);
    // Stock FireRed title w/ unknown CRC is a hack too.
    @memset(rom[0xac..0xb0], 0);
    @memcpy(rom[0x108..0x11c], "pokemon red version\x00");
    b = try init(&rom);
    try std.testing.expect(b.vba_bug_compat and b.rtc.enabled);
    try expect(save.Kind.flash128, b.save.kind);
    // Other titles + known non-Pokemon genres keep hardware behavior.
    @memset(rom[0x108..0x11c], 0);
    @memcpy(rom[0xac..0xb0], "BPRE");
    b = try init(&rom);
    try std.testing.expect(!b.vba_bug_compat);
    try expect(save.Kind.flash128, b.save.kind);
}

test "vbaBugCompat LZ77 stops at the declared length; stock carts overrun" {
    const src = 0x02000000;
    const dst = 0x02001000;
    var hacked_rom: [0x200]u8 = @splat(0);
    @memcpy(hacked_rom[0x108..0x11c], "pokemon red version\x00");
    var stock_rom: [0x200]u8 = @splat(0);
    var hack = try init(&hacked_rom);
    var stock = try init(&stock_rom);
    try std.testing.expect(hack.vba_bug_compat and !stock.vba_bug_compat);
    // Header: sig 0x10, length 4. One literal 'A', then an 8-byte block at
    // distance 1 -> overruns declared output by 5 bytes.
    hack.write32(src, 0x00000410);
    hack.write32(src + 4, 0x00504140);
    stock.write32(src, 0x00000410);
    stock.write32(src + 4, 0x00504140);
    for (0..3) |i| {
        hack.write32(dst + @as(u32, @intCast(i * 4)), 0xeeeeeeee);
        stock.write32(dst + @as(u32, @intCast(i * 4)), 0xeeeeeeee);
    }
    var r = [4]u32{ src, dst, 0, 0 };
    _ = try hack.swi(0x11, &r);
    try expect(@as(u32, dst + 4), r[1]);
    try expect(@as(u32, src + 8), r[0]);
    try expect(@as(u32, 0), r[3]);
    for (0..4) |i| try expect(@as(u8, 'A'), hack.read8(dst + @as(u32, @intCast(i))));
    for (4..12) |i| try expect(@as(u8, 0xee), hack.read8(dst + @as(u32, @intCast(i))));
    r = .{ src, dst, 0, 0 };
    _ = try stock.swi(0x11, &r);
    try expect(@as(u32, dst + 9), r[1]);
    try expect(@as(u32, src + 8), r[0]);
    for (0..9) |i| try expect(@as(u8, 'A'), stock.read8(dst + @as(u32, @intCast(i))));
    for (9..12) |i| try expect(@as(u8, 0xee), stock.read8(dst + @as(u32, @intCast(i))));
}

test "vbaBugCompat GPIO latch: raw data bits and RTC SIO bypass direction" {
    var hacked_rom: [0x200]u8 = @splat(0);
    @memcpy(hacked_rom[0x108..0x11c], "pokemon red version\x00");
    var hack = try init(&hacked_rom);
    try std.testing.expect(hack.vba_bug_compat and hack.rtc.enabled);
    // Drive only SCK+CS (bits 0,2); SIO (bit 1) stays input. VBA bug compat
    // still feeds written bit 1 to the RTC.
    hack.write16(0x080000c8, 1);
    hack.write16(0x080000c6, 5);
    hack.write16(0x080000c4, 5);
    const cmd: u8 = 0x63; // read status
    for (0..8) |i| {
        const bit: u16 = @intCast((cmd >> @intCast(i)) & 1);
        const pins: u16 = 4 | (bit << 1);
        hack.write16(0x080000c4, pins);
        hack.write16(0x080000c4, pins | 1);
    }
    var status: u8 = 0;
    for (0..8) |i| {
        hack.write16(0x080000c4, 4);
        hack.write16(0x080000c4, 5);
        if (hack.read16(0x080000c4) & 2 != 0) status |= @as(u8, 1) << @intCast(i);
    }
    try expect(@as(u8, 0x40), status);
    // Without vbaBugCompat the same SIO writes are masked: command is 0x00,
    // no status reply clocked.
    var retail_rom: [0x200]u8 = @splat(0);
    @memcpy(retail_rom[0xac..0xb0], "AXPJ");
    var retail = try init(&retail_rom);
    try std.testing.expect(!retail.vba_bug_compat and retail.rtc.enabled);
    retail.write16(0x080000c8, 1);
    retail.write16(0x080000c6, 5);
    retail.write16(0x080000c4, 5);
    for (0..8) |i| {
        const bit: u16 = @intCast((cmd >> @intCast(i)) & 1);
        const pins: u16 = 4 | (bit << 1);
        retail.write16(0x080000c4, pins);
        retail.write16(0x080000c4, pins | 1);
    }
    status = 0;
    for (0..8) |i| {
        retail.write16(0x080000c4, 4);
        retail.write16(0x080000c4, 5);
        if (retail.read16(0x080000c4) & 2 != 0) status |= @as(u8, 1) << @intCast(i);
    }
    try expect(@as(u8, 0xff), status);
    // Other GPIO devices see the raw latch too: a data write reaches rumble
    // even at direction 0, where a normal cart masks it out.
    var raw_cart = try init(&hacked_rom);
    raw_cart.rtc.enabled = false;
    raw_cart.gpio.rumble = true;
    raw_cart.write16(0x080000c6, 0);
    raw_cart.write16(0x080000c4, 8);
    try std.testing.expect(raw_cart.gpio.rumble_motor);
    var normal_rom: [0x200]u8 = @splat(0);
    @memcpy(normal_rom[0xac..0xb0], "RZWE");
    var normal = try init(&normal_rom);
    try std.testing.expect(!normal.vba_bug_compat and normal.gpio.rumble);
    normal.write16(0x080000c6, 0);
    normal.write16(0x080000c4, 8);
    try std.testing.expect(!normal.gpio.rumble_motor);
}

test "GPIO readback: ROM before writes, zero while off, latch on direction writes" {
    var rom: [0x200]u8 = @splat(0);
    @memcpy(rom[0xac..0xb0], "RZWE"); // gyro + rumble cartridge
    rom[0xc4..0xca].* = .{ 0x12, 0x34, 0x56, 0x78, 0x9a, 0xbc };
    var b = try init(&rom);
    try std.testing.expect(b.hasGpio());
    // Before any GPIO write the cartridge ROM words are visible.
    try std.testing.expectEqual(@as(u16, 0x3412), b.read16(0x080000c4));
    try std.testing.expectEqual(@as(u16, 0x7856), b.read16(0x080000c6));
    try std.testing.expectEqual(@as(u16, 0xbc9a), b.read16(0x080000c8));
    try std.testing.expectEqual(@as(u8, 0x12), b.read8(0x080000c4));
    // A data write while readback is off zeroes all three register words.
    b.write16(0x080000c4, 1);
    try std.testing.expectEqual(@as(u16, 0), b.read16(0x080000c4));
    try std.testing.expectEqual(@as(u16, 0), b.read16(0x080000c6));
    try std.testing.expectEqual(@as(u16, 0), b.read16(0x080000c8));
    try std.testing.expectEqual(@as(u8, 0), b.read8(0x080000c4));
    try std.testing.expectEqual(@as(u8, 0), b.read8(0x080000c8));
    // Turning readback on exposes the latched state.
    b.write16(0x080000c8, 1);
    try std.testing.expectEqual(@as(u16, 1), b.read16(0x080000c8));
    try std.testing.expectEqual(@as(u8, 1), b.read8(0x080000c8));
    try std.testing.expectEqual(@as(u8, 0), b.read8(0x080000c9));
    try std.testing.expectEqual(@as(u16, 0), b.read16(0x080000c4));
    b.write16(0x080000c6, 0x0f);
    try std.testing.expectEqual(@as(u16, 0x0f), b.read16(0x080000c6));
    try std.testing.expectEqual(@as(u8, 0x0f), b.read8(0x080000c6));
}

test "GPIO latch and direction writes follow shared pin state" {
    // RTC cartridge (AXVJ, normal latch): DATA=1 is latched before direction
    // makes pin 1 an output; DIR writes recompute the pin state from that latch.
    var plain: [0x200]u8 = @splat(0);
    @memcpy(plain[0xac..0xb0], "AXVJ");
    var b = try init(&plain);
    try std.testing.expect(b.rtc.enabled);
    b.write16(0x080000c4, 1);
    b.write16(0x080000c8, 1);
    try std.testing.expectEqual(@as(u16, 2), b.read16(0x080000c4)); // RTC holds SIO high
    b.write16(0x080000c6, 0);
    try std.testing.expectEqual(@as(u16, 2), b.read16(0x080000c4));
    b.write16(0x080000c6, 2);
    try std.testing.expectEqual(@as(u16, 0), b.read16(0x080000c4));
    b.write16(0x080000c6, 3);
    try std.testing.expectEqual(@as(u16, 1), b.read16(0x080000c4));
    try std.testing.expectEqual(@as(u16, 3), b.read16(0x080000c6));
    b.write16(0x080000c8, 0);
    try std.testing.expectEqual(@as(u16, 0), b.read16(0x080000c4));
    try std.testing.expectEqual(@as(u16, 0), b.read16(0x080000c6));
    try std.testing.expectEqual(@as(u16, 0), b.read16(0x080000c8));

    // Hacked Pokemon cart (AXVE, vbaBugCompat): the raw data write latch is kept
    // and direction writes do not recompute the pins or rerun device edges.
    var hack_rom: [0x200]u8 = @splat(0);
    @memcpy(hack_rom[0xac..0xb0], "AXVE");
    var h = try init(&hack_rom);
    try std.testing.expect(h.vba_bug_compat and h.rtc.enabled);
    h.write16(0x080000c4, 1);
    h.write16(0x080000c8, 1);
    try std.testing.expectEqual(@as(u16, 2), h.read16(0x080000c4));
    h.write16(0x080000c6, 2);
    try std.testing.expectEqual(@as(u16, 2), h.read16(0x080000c4));
    h.write16(0x080000c6, 3);
    try std.testing.expectEqual(@as(u16, 2), h.read16(0x080000c4));
    try std.testing.expectEqual(@as(u16, 3), h.read16(0x080000c6));

    // RTC SIO output on pin 1 is visible to companion devices on the same pins.
    var shared_rom: [0x200]u8 = @splat(0);
    @memcpy(shared_rom[0xac..0xb0], "AXVJ");
    var s = try init(&shared_rom);
    s.gpio.solar = true;
    s.gpio.solar_level = 0;
    s.write16(0x080000c8, 1);
    s.write16(0x080000c6, 5);
    s.write16(0x080000c4, 5); // CS high, RTC SIO input held high while idle
    try std.testing.expectEqual(@as(u16, 2), s.read16(0x080000c4) & 2);
    // CS low resets the solar pulse counter and the RTC drives SIO high.
    s.write16(0x080000c4, 1);
    try std.testing.expectEqual(@as(u16, 2), s.read16(0x080000c4) & 2);
}
test "debug console latches, buffers text and calls the host sink" {
    const Capture = struct {
        count: usize = 0,
        level: u8 = 0xff,
        len: usize = 0,
        text: [0x100]u8 = @splat(0),
        fn sink(ctx: ?*anyopaque, level: u8, text: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.count += 1;
            self.level = level;
            self.len = text.len;
            @memcpy(self.text[0..text.len], text);
        }
    };
    var capture: Capture = .{};
    var b = try init(&.{ 0, 0, 0, 0 });
    try std.testing.expect(!b.debug_enabled and b.read16(0x04fff780) == 0);
    b.write16(0x04fff780, 0xc0de);
    try std.testing.expect(b.debug_enabled);
    try std.testing.expectEqual(@as(u16, 0x1dea), b.read16(0x04fff780));
    var view: Timing.View(@TypeOf(b)) = .{ .bus = &b };
    try expect(0x1dea, view.ioHalf(0x04fff780));
    try std.testing.expectEqual(@as(u8, 0xea), b.read8(0x04fff780));
    try std.testing.expectEqual(@as(u8, 0x1d), b.read8(0x04fff781));
    b.debug_sink = Capture.sink;
    b.debug_sink_ctx = &capture;
    // Text built via 16/32-bit stores, then sent by flags.
    b.write32(0x04fff600, 0x6c6c6548); // "Hell"
    b.write16(0x04fff604, 'o');
    b.write16(0x04fff700, 0x100 | 3);
    try std.testing.expectEqual(@as(usize, 1), capture.count);
    try std.testing.expectEqual(@as(u8, 3), capture.level);
    try std.testing.expectEqualStrings("Hello", capture.text[0..capture.len]);
    try std.testing.expectEqual(@as(u8, 0), b.debug_string[0]);
    // No send bit -> no emit; a fresh string sends again.
    b.write8(0x04fff600, 'O');
    b.write8(0x04fff601, 'K');
    b.write16(0x04fff700, 1);
    try std.testing.expectEqual(@as(usize, 1), capture.count);
    b.write16(0x04fff700, 0x100 | 4);
    try std.testing.expectEqual(@as(usize, 2), capture.count);
    try std.testing.expectEqualStrings("OK", capture.text[0..capture.len]);
    // Clearing the enable latch relocks reads + ignores flags writes.
    b.write16(0x04fff780, 0);
    try std.testing.expect(!b.debug_enabled and b.read16(0x04fff780) == 0);
    b.write16(0x04fff700, 0x100 | 1);
    try std.testing.expectEqual(@as(usize, 2), capture.count);
}

test "SWI 0x2A fills a callable bx-lr jump list" {
    const bios = @import("bios.zig");
    var b = try init(&.{ 0, 0, 0, 0 });
    var regs = [4]u32{ 0x03001000, 0x1234, 0x5678, 0x9abc };
    try expect(3, try b.swi(0x2a, &regs));
    try expect(0x03001090, regs[0]);
    try expect(0, regs[1]);
    try expect(0x5678, regs[2]);
    try expect(bios.nop_call, regs[3]);
    for (0..36) |i| try expect(bios.nop_call, b.read32(0x03001000 + @as(u32, @intCast(i * 4))));
    try expect(0xe12fff1e, b.read32(bios.nop_call));
    var cpu: Cpu = .{};
    cpu.r[15] = bios.nop_call;
    cpu.r[14] = 0x08000100;
    const cost = try b.stepCpu(&cpu);
    try std.testing.expect(cost > 0);
    try expect(0x08000100, cpu.r[15]);
}

test "Game Boy Player key pattern overrides host keys until restored" {
    var b = try init(&.{ 0, 0, 0, 0 });
    b.setKeys(0x123);
    try expect(0x2dc, b.read16(0x04000130));
    b.sio.gbp = .{ .keys_active = true };
    b.setKeys(0x123); // host keys ignored; inputs_posted 0 -> nothing pressed
    try expect(0x3ff, b.read16(0x04000130));
    b.sio.gbp.?.inputs_posted = 2;
    b.setKeys(0x123); // 0xf0 synthetic presses on the third phase
    try expect(0x30f, b.read16(0x04000130));
    b.sio.gbp.?.keys_active = false;
    b.setKeys(0x123); // host callback restored
    try expect(0x2dc, b.read16(0x04000130));
}

var print_text: [256]u8 = undefined;
var print_len: usize = 0;
fn capturePrint(_: ?*anyopaque, level: u8, text: []const u8) void {
    _ = level;
    print_len = @min(text.len, print_text.len);
    @memcpy(print_text[0..print_len], text[0..print_len]);
}

test "Matrix Memory remaps visible ROM pages for >32 MiB M carts" {
    const a = std.testing.allocator;
    const rom = try a.alloc(u8, 0x4000000);
    defer a.free(rom);
    @memset(rom, 0);
    rom[0xac] = 'M';
    rom[0x0] = 0x33;
    rom[0x200] = 0x11;
    rom[0x201] = 0x55;
    rom[0x1000] = 0x22;
    rom[0x1001] = 0x44;
    var bus = try init(rom);
    try std.testing.expect(bus.matrix != null and bus.multicart == null and bus.vfame == null);
    try expect(0x33, bus.read8(0x08000000));
    try expect(0x11, bus.read8(0x08001000)); // reset maps 0x1000 -> 0x200
    try expect(0x55, bus.read8(0x08001001));
    bus.write32(0x08800104, 0x1000); // paddr
    bus.write32(0x08800108, 0x1000); // vaddr
    bus.write32(0x0880010c, 2); // 2 pages = 1 KiB
    bus.write32(0x08800100, 0x01);
    try expect(0x22, bus.read8(0x08001000));
    try expect(0x44, bus.read8(0x08001001));
    try expect(0x4422, bus.read16(0x08001000));
    try expect(0x22, bus.read8(0x0a001000)); // 32 MiB ROM mirror shares the mapping
    // Halfword register writes preserve the untouched upper halves.
    bus.write16(0x08800108, 0x1200);
    bus.write16(0x08800100, 0x11);
    try expect(0x22, bus.read8(0x08001200));
    bus.write16(0x08800104, 0x0000);
    bus.write16(0x08800100, 0x01);
    try expect(0x33, bus.read8(0x08001200));
    // Smaller carts and non-'M' 64 MiB images stay ordinary ROM carts.
    var small: [0x200]u8 = @splat(0);
    small[0xac] = 'M';
    const sb = try init(&small);
    try std.testing.expect(sb.matrix == null);
    rom[0xac] = 'A';
    const other = try init(rom);
    try std.testing.expect(other.matrix == null and other.multicart == null);
}

test "AGB Print protects the ROM tail, mirrors context and flushes via SWI 0xFA" {
    var b = try init(&.{ 0, 0, 0, 0 });
    b.debug_sink = capturePrint;
    b.debug_sink_ctx = null;
    print_len = 0;
    try expect(0, b.read16(0x08fe2ffe)); // protect starts clear
    b.write16(0x08fe2ffe, 0x20);
    try expect(0x20, b.read16(0x08fe2ffe));
    b.write16(0x08fd0010, 0x6948); // 'H' 'i'
    try expect(0x6948, b.read16(0x08fd0010));
    try expect(0x69, b.read8(0x08fd0011));
    b.write16(0x08fe20fc, 0x10); // get
    b.write16(0x08fe20fe, 0x12); // put
    try expect(0x10, b.read16(0x08fe20fc));
    var regs = [4]u32{ 0, 0, 0, 0 };
    try expect(3, try b.swi(0xfa, &regs));
    try std.testing.expectEqualStrings("Hi", print_text[0..print_len]);
    try expect(0x12, b.read16(0x08fe20fc));
    // A protect value other than 0x20 blocks further buffer stores.
    b.write16(0x08fe2ffe, 0x21);
    b.write16(0x08fd0010, 0x4142);
    try expect(0x6948, b.read16(0x08fd0010));
    try expect(0x21, b.read16(0x08fe2ffe));
    // Context words are read/write while protected; request at +0.
    b.write16(0x08fe2ffe, 0x20);
    b.write16(0x08fe20f8, 0x1234);
    try expect(0x1234, b.read16(0x08fe20f8));
}

test "POSTFLG and HALTCNT ignore ROM stores" {
    for ([_]u32{ 0x04000300, 0x04000301 }) |target| {
        var image: [8]u8 = @splat(0);
        std.mem.writeInt(u32, image[0..4], 0xe5c10000, .little); // strb r0, [r1]
        std.mem.writeInt(u32, image[4..8], 0xe3a00001, .little); // mov r0, #1
        var b = try init(&image);
        var cpu: Cpu = .{};
        cpu.r[0] = 0x80;
        cpu.r[1] = target;
        _ = try b.stepCpu(&cpu);
        try expect(false, b.halted);
        try expect(false, b.stopped);
        try expect(1, b.read8(0x04000300));
        try expect(0, b.read8(0x04000301));
    }
}

test "POSTFLG and HALTCNT ignore EWRAM and IWRAM stores" {
    for ([_]u32{ 0x02000000, 0x03000000 }) |base| {
        for ([_]u32{ 0x04000300, 0x04000301 }) |target| {
            var b = try init(&.{ 0, 0, 0, 0 });
            b.write32(base, 0xe5c10000); // strb r0, [r1]
            b.write32(base + 4, 0xe3a00001); // mov r0, #1
            var cpu: Cpu = .{};
            cpu.r[15] = base;
            cpu.r[0] = 0x80;
            cpu.r[1] = target;
            _ = try b.stepCpu(&cpu);
            try expect(false, b.halted);
            try expect(false, b.stopped);
            try expect(1, b.read8(0x04000300));
            try expect(0, b.read8(0x04000301));
        }
    }
}

test "BIOS code triggers Halt and Stop through HALTCNT only when POSTFLG is set" {
    var bios_image: [16]u8 = @splat(0);
    std.mem.writeInt(u32, bios_image[0..4], 0xe5c10000, .little); // strb r0, [r1]
    const Case = struct { value: u8, postflg: u8, halted: bool, stopped: bool };
    for ([_]Case{
        .{ .value = 0, .postflg = 1, .halted = true, .stopped = false },
        .{ .value = 0x80, .postflg = 1, .halted = true, .stopped = true },
        .{ .value = 0x85, .postflg = 0, .halted = false, .stopped = false },
    }) |c| {
        var b = try init(&.{ 0, 0, 0, 0 });
        b.firmware = &bios_image;
        b.io[0x300] = c.postflg;
        var cpu: Cpu = .{};
        cpu.r[15] = 0;
        cpu.r[0] = c.value;
        cpu.r[1] = 0x04000301;
        _ = try b.stepCpu(&cpu);
        try expect(c.halted, b.halted);
        try expect(c.stopped, b.stopped);
        // HALTCNT is write-only: readback stays zero and POSTFLG is untouched.
        try expect(0, b.read8(0x04000301));
        try expect(c.postflg, b.read8(0x04000300));
    }
}

test "BIOS code sets POSTFLG once; later zero does not clear it" {
    var bios_image: [16]u8 = @splat(0);
    std.mem.writeInt(u32, bios_image[0..4], 0xe5c10000, .little); // strb r0, [r1]
    var b = try init(&.{ 0, 0, 0, 0 });
    b.firmware = &bios_image;
    var cpu: Cpu = .{};
    cpu.r[15] = 0;
    cpu.r[0] = 0;
    cpu.r[1] = 0x04000300;
    _ = try b.stepCpu(&cpu);
    try expect(1, b.read8(0x04000300));
    try expect(false, b.halted);
}

test "HLE SWI Halt and Stop stay available and respect POSTFLG" {
    var b = try init(&.{ 0, 0, 0, 0 });
    var regs: [4]u32 = @splat(0);
    try expect(3, try b.swi(0x02, &regs));
    try std.testing.expect(b.halted and !b.stopped);
    b.halted = false;
    b.stopped = false;
    b.io[0x300] = 0;
    try expect(3, try b.swi(0x02, &regs));
    try std.testing.expect(!b.halted and !b.stopped);
    b.io[0x300] = 1;
    try expect(3, try b.swi(0x03, &regs));
    try std.testing.expect(b.halted and b.stopped);
    try expect(1, b.read8(0x04000300));
    try expect(0, b.read8(0x04000301));
}

test "host and DMA stores to POSTFLG and HALTCNT are ignored" {
    var b = try init(&.{ 0, 0, 0, 0 });
    b.write16(0x04000300, 0);
    b.write8(0x04000301, 0x80);
    try expect(false, b.halted);
    try expect(false, b.stopped);
    try expect(1, b.read8(0x04000300));
    try expect(0, b.read8(0x04000301));
}

test "BLDCNT reserved bits read back zero" {
    var b = try init(&.{ 0, 0, 0, 0 });
    b.write16(0x04000050, 0xffff);
    try expect(0x3fff, b.read16(0x04000050));
    // Bits 14-15 live in the high byte and are the only reserved bits.
    b.write8(0x04000050, 0xc0);
    try expect(0x3fc0, b.read16(0x04000050));
    b.write8(0x04000050, 0x3f);
    try expect(0x3f3f, b.read16(0x04000050));
}

test "DMA writes to POSTFLG and HALTCNT honor the starter's BIOS origin" {
    for ([_]bool{ true, false }) |cpu_started| {
        var b = try init(&.{ 0, 0, 0, 0 });
        b.io[0x300] = 0; // leave POSTFLG clear so an accepted write is visible
        b.write32(0x03000000, 1); // halfword source: POSTFLG = 1, HALTCNT = 0
        b.write32(0x040000d4, 0x03000000); // DMA3 source
        b.write32(0x040000d8, 0x04000300); // DMA3 destination: POSTFLG/HALTCNT
        b.dma.cpu_write = cpu_started;
        b.write32(0x040000dc, 0x84000001); // enable, 16-bit, count 1
        b.dma.cpu_write = false;
        var cpu: Cpu = .{};
        cpu.r[15] = 0x03000000;
        var i: usize = 0;
        while (b.dma.ready != 0 and i < 32) : (i += 1) _ = try b.step(&cpu);
        try std.testing.expect(b.dma.ready == 0);
        try expect(cpu_started, b.halted);
        try expect(@intFromBool(cpu_started), b.read8(0x04000300));
    }
}

test "EXWAITCNT exposes defaults and scales EWRAM waits" {
    var b = try init(&.{ 0, 0, 0, 0 });
    try expect(0x20, b.read16(0x04000800));
    try expect(0x0d00, b.read16(0x04000802));
    try expect(0x20, b.read8(0x04000800));
    try expect(0, b.read8(0x04000801));
    try expect(0, b.read8(0x04000802));
    try expect(0x0d, b.read8(0x04000803));
    try expect(0x0d000020, b.read32(0x04000800));
    // CPU reads use the timed IO path and see the same words.
    b.write32(0x03000000, 0xe1d100b0); // ldrh r0, [r1]
    var cpu: Cpu = .{};
    cpu.r[15] = 0x03000000;
    cpu.r[1] = 0x04000802;
    _ = try b.stepCpu(&cpu);
    try expect(0x0d00, cpu.r[0]);
    // The low word is writable and saved. High-word stores mask the low byte
    // and select EWRAM waits as 15-n.
    b.write16(0x04000800, 0x1234);
    try expect(0x1234, b.read16(0x04000800));
    b.write16(0x04000802, 0x0c55);
    try expect(0x0c00, b.read16(0x04000802));
    try expect(3, b.timing.ewram_wait);
    try expect(4, b.timing.cost(0x02000000, 2, false));
    try expect(8, b.timing.cost(0x02000000, 4, false));
    // A CPU store through IWRAM takes the same path and EWRAM loads gain the
    // selected wait clocks (base 3 + wide - 1, or base 3 + narrow - 1).
    b.write32(0x03000000, 0xe1c100b0); // strh r0, [r1]
    b.write32(0x03000004, 0xe5910000); // ldr r0, [r1]
    b.write32(0x03000008, 0xe1d100b0); // ldrh r0, [r1]
    cpu = .{};
    cpu.r[15] = 0x03000000;
    cpu.r[0] = 0x0e00;
    cpu.r[1] = 0x04000802;
    _ = try b.stepCpu(&cpu);
    try expect(0x0e00, b.read16(0x04000802));
    try expect(1, b.timing.ewram_wait);
    try expect(2, b.timing.cost(0x02000000, 2, false));
    try expect(4, b.timing.cost(0x02000000, 4, false));
    cpu.r[15] = 0x03000004;
    cpu.r[1] = 0x02000000;
    try expect(6, try b.stepCpu(&cpu));
    cpu.r[15] = 0x03000008;
    try expect(4, try b.stepCpu(&cpu));
    // n=15 selects zero waits, which is ignored for timing but still latches.
    b.write16(0x04000802, 0x0f00);
    try expect(0x0f00, b.read16(0x04000802));
    try expect(1, b.timing.ewram_wait);
    try expect(2, b.timing.cost(0x02000000, 2, false));
    // A byte store to 0x04000803 updates only the high byte and applies its wait.
    b.write8(0x04000803, 0x0c);
    try expect(0x0c00, b.read16(0x04000802));
    try expect(3, b.timing.ewram_wait);
    // Default 2 waits mean 3 clocks for 16-bit and 6 for 32-bit EWRAM accesses.
    var fresh = try init(&.{ 0, 0, 0, 0 });
    fresh.write32(0x03000000, 0xe5910000); // ldr r0, [r1]
    fresh.write32(0x03000004, 0xe1d100b0); // ldrh r0, [r1]
    var fc: Cpu = .{};
    fc.r[15] = 0x03000000;
    fc.r[1] = 0x02000000;
    try expect(8, try fresh.stepCpu(&fc));
    fc.r[15] = 0x03000004;
    try expect(5, try fresh.stepCpu(&fc));
}

test "Gba.deinit releases the Thumb block cache and AGB Print ring" {
    var bus = try init(&.{ 0xfe, 0xe7, 0xfe, 0xe7 }); // Thumb: b $
    var cpu: Cpu = .{};
    cpu.cpsr = 0x20; // Thumb state
    cpu.r[15] = 0x08000000;
    var cycles: u64 = 0;
    try bus.runUntil(&cpu, &cycles, 120);
    try std.testing.expect(bus.block_cache != null);
    try std.testing.expect(bus.agb_print.ensureAllocated());
    bus.deinit();
    try std.testing.expect(bus.block_cache == null);
    try std.testing.expect(bus.agb_print.buffer == null);
    try std.testing.expect(!bus.agb_print.allocated);
    bus.deinit(); // idempotent
}

// ---- Video window/cache regressions (audit pass) ----
fn auditNextLine(bus: anytype) void {
    for (0..4) |_| {
        bus.tick(252);
    }
    bus.tick(224);
}

fn auditWindowSetup(b: *@import("../gba.zig")) void {
    b.* = init(&.{ 0, 0, 0, 0 }) catch unreachable;
    b.write16(0x04000008, 0x1000);
    b.write16(0x06008000, 0x0001);
    b.write32(0x06000020, 0x11111111); // tile 1 row 0: all eight pixels index 1
    b.write16(0x05000002, 0x001f); // BG palette index 1 = red
    b.vram[0x10020] = 0x11;
    b.write16(0x05000202, 0x03e0); // OBJ palette 257 = green
    for (1..128) |i| {
        b.oam[i * 8 + 1] = 0x02;
    }
    b.oam[0] = 0;
    b.oam[1] = 0;
    b.oam[2] = 0;
    b.oam[3] = 0;
    b.oam[4] = 1;
    b.oam[5] = 0;
    b.write16(0x04000040, 0x00f0);
    b.write16(0x04000044, 0x00a0);
    b.write16(0x04000048, 0x000f); // WININ0: BG0-3 allowed, OBJ/effects not
    b.write16(0x0400004a, 0x003f);
    b.write16(0x04000000, 0x3100); // mode 0, BG0, OBJ, WIN0
}

test "uniform window fast paths hide OBJ when WININ masks it off" {
    const a = std.testing.allocator;
    const b = try a.create(@import("../gba.zig"));
    defer a.destroy(b);
    auditWindowSetup(b);
    Video.draw(b, 0);
    try expect(@as(u16, 0x001f), b.pixels[0]);
    try expect(@as(u16, 0x001f), b.pixels[7]);
    // BG0 mosaic declines composeText and reaches the generic uniform-mask path.
    auditWindowSetup(b);
    b.write16(0x04000008, 0x1040);
    b.write16(0x0400004c, 0x0000);
    Video.draw(b, 0);
    try expect(@as(u16, 0x001f), b.pixels[0]);
    try expect(@as(u16, 0x001f), b.pixels[7]);
}

test "scanline cache does not serve layers before a mid-frame enable delay elapses" {
    const a = std.testing.allocator;
    const b = try a.create(@import("../gba.zig"));
    defer a.destroy(b);
    b.* = try init(&.{ 0, 0, 0, 0 });
    b.write16(0x05000002, 0x7c00); // palette 1 = blue (BG0)
    b.write16(0x05000022, 0x001f); // palette bank 1 index 1 = red (BG1)
    for (0..8) |row| {
        b.write32(0x06000020 + @as(u32, @intCast(4 * row)), 0x11111111);
    }
    for (0..640) |i| {
        b.write16(0x06008000 + @as(u32, @intCast(2 * i)), 0x0001);
        b.write16(0x06008800 + @as(u32, @intCast(2 * i)), 0x1001);
    }
    b.write16(0x04000008, 0x1001); // BG0: screen base 16, priority 1
    b.write16(0x0400000a, 0x1100); // BG1: screen base 17, priority 0
    b.write16(0x04000000, 0x0300); // frame A: both enabled, all lines cached red
    for (0..160) |_| {
        auditNextLine(b);
    }
    try expect(@as(u16, 0x001f), b.pixels[0]);
    b.write16(0x04000000, 0x0100); // VBlank: BG1 off for frame B
    for (0..68) |_| {
        auditNextLine(b);
    }
    for (0..80) |_| {
        auditNextLine(b);
    }
    b.write16(0x04000000, 0x0300); // line 80: enable BG1 mid-frame
    auditNextLine(b);
    // The enable pipeline delays BG1 for three scanlines: line 80 shows BG0 blue.
    try expect(@as(u16, 0x7c00), b.pixels[80 * 240]);
}

test "Matrix Memory guest-written vaddr/size survive a snapshot round trip" {
    // The 0x088001xx mirror latches whatever the guest writes: vaddr keeps
    // misaligned low bits and size is a left-shifted value, both ignored by
    // remap() until a later aligned command. Such reachable state used to be
    // rejected as InvalidState on snapshot decode.
    const Core = @import("../core.zig").Core;
    const a = std.testing.allocator;
    const rom = try a.alloc(u8, 0x4000000);
    defer a.free(rom);
    @memset(rom, 0);
    rom[0xac] = 'M';
    const core = try a.create(Core);
    defer a.destroy(core);
    const restored = try a.create(Core);
    defer a.destroy(restored);
    try core.initInto(.gba, rom, null);
    try restored.initInto(.gba, rom, null);
    const b = &core.gba.bus;
    try std.testing.expect(b.matrix != null);
    b.write32(0x08800108, 0x1001); // vaddr
    b.write32(0x0880010c, 0x10); // size = 0x10 << 9 = 0x2000
    try expect(@as(u32, 0x1001), b.matrix.?.vaddr);
    try expect(@as(u32, 0x2000), b.matrix.?.size);
    b.write32(0x08800100, 0x01); // misaligned commit is ignored
    try expect(@as(u32, 0x200), b.matrix.?.mappings[8]);
    const state = try core.saveState(a);
    defer a.free(state);
    try restored.loadState(a, state);
    try expect(@as(u32, 0x1001), restored.gba.bus.matrix.?.vaddr);
    try expect(@as(u32, 0x2000), restored.gba.bus.matrix.?.size);
    try expect(@as(u32, 0x200), restored.gba.bus.matrix.?.mappings[8]);
}

fn cacheHasRomBlock(bus: *@import("../gba.zig"), pc: u32) bool {
    const cache = bus.block_cache orelse return false;
    for (cache.entries) |b| {
        if (b.pc == pc and !b.ram and b.len != 0) return true;
    }
    return false;
}

/// Clears idle-loop parking left behind by the spinning Thumb test programs so
/// the next runUntil executes again from the reset PC.
fn resumeFromIdle(bus: *@import("../gba.zig")) void {
    bus.halted = false;
    bus.idle.afterReset();
}

test "AGB Print allocation invalidates cached ROM blocks in the print tail" {
    // >16 MiB: the ROM tail (0xFD0000..0xFEFFFF) is backed by ROM before the
    // first protect write allocates the print ring; a Thumb block cached there
    // must not survive the switch to buffer reads.
    const a = std.testing.allocator;
    const rom = try a.alloc(u8, 0x1001000);
    defer a.free(rom);
    @memset(rom, 0);
    std.mem.writeInt(u16, rom[0x00fd0000..][0..2], 0x2007, .little); // movs r0,#7
    std.mem.writeInt(u16, rom[0x00fd0002..][0..2], 0xe7fe, .little); // b .
    var bus = try init(rom);
    try expect(save.Kind.auto, bus.save.kind);
    var cpu: Cpu = .{};
    cpu.cpsr = 0x20; // Thumb
    cpu.r[15] = 0x08fd0000;
    var cycles: u64 = 0;
    try bus.runUntil(&cpu, &cycles, 300);
    try expect(7, cpu.r[0]);
    try std.testing.expect(cacheHasRomBlock(&bus, 0x08fd0000));
    bus.write16(0x08fe2ffe, 0x20); // first protect write allocates the ring
    try std.testing.expect(bus.agb_print.allocated);
    try std.testing.expect(!cacheHasRomBlock(&bus, 0x08fd0000));
    try std.testing.expect(!cacheHasRomBlock(&bus, 0x08fd0002));
    bus.write16(0x08fd0000, 0x2009); // movs r0,#9 into the print buffer
    bus.write16(0x08fd0002, 0xe7fe);
    cpu.r[0] = 0;
    cpu.r[15] = 0x08fd0000;
    resumeFromIdle(&bus);
    try bus.runUntil(&cpu, &cycles, 300);
    try expect(9, cpu.r[0]);
}

test "EEPROM promotion invalidates cached ROM blocks in the 0x0D window" {
    // >16 MiB .auto cart: 0x0Dffff00 mirrors the last 256 ROM bytes until the
    // first serial transfer promotes the save device. CPU stores, immediate
    // DMA3 configuration and a hardware-triggered DMA3 request must each drop
    // a block cached from that window.
    const a = std.testing.allocator;
    const rom = try a.alloc(u8, 0x2000000);
    defer a.free(rom);
    @memset(rom, 0);
    // The 0x0D mirror maps 0x0D000000 to ROM offset 0x01000000.
    std.mem.writeInt(u16, rom[0x01ffff00..][0..2], 0x2007, .little); // movs r0,#7
    std.mem.writeInt(u16, rom[0x01ffff02..][0..2], 0xe7fe, .little); // b .
    const Pc: u32 = 0x0dffff00;
    var cpu: Cpu = .{ .cpsr = 0x20 };

    // 16-bit CPU store into the EEPROM window.
    var b = try init(rom);
    try expect(save.Kind.auto, b.save.kind);
    try std.testing.expect(b.save.isEeprom(Pc) and !b.save.isSerial());
    cpu.r[15] = Pc;
    var cycles: u64 = 0;
    try b.runUntil(&cpu, &cycles, 300);
    try expect(7, cpu.r[0]);
    try std.testing.expect(cacheHasRomBlock(&b, Pc));
    b.write16(Pc, 1);
    try expect(save.Kind.eeprom512, b.save.kind);
    try std.testing.expect(!cacheHasRomBlock(&b, Pc));
    cpu.r[0] = 0;
    cpu.r[15] = Pc;
    resumeFromIdle(&b);
    try b.runUntil(&cpu, &cycles, 200); // EEPROM bits now, never the cached movs
    try expect(0, cpu.r[0]);

    // Immediate DMA3 request configured through DMA3CNT_H.
    var dma = try init(rom);
    cpu = .{ .cpsr = 0x20, .r = @splat(0) };
    cpu.r[15] = Pc;
    cycles = 0;
    try dma.runUntil(&cpu, &cycles, 300);
    try expect(7, cpu.r[0]);
    try std.testing.expect(cacheHasRomBlock(&dma, Pc));
    dma.write32(0x040000d4, 0x02000000);
    dma.write32(0x040000d8, Pc);
    dma.write32(0x040000dc, 0x80510051); // enable, 16-bit, fixed dest, count 81
    try expect(save.Kind.eeprom8k, dma.save.kind);
    try std.testing.expect(!cacheHasRomBlock(&dma, Pc));
    cpu.r[0] = 0;
    cpu.r[15] = Pc;
    resumeFromIdle(&dma);
    try dma.runUntil(&cpu, &cycles, 200);
    try expect(0, cpu.r[0]);

    // VBlank-triggered DMA3 request: promotion happens inside tick's advance.
    var vb = try init(rom);
    cpu = .{ .cpsr = 0x20, .r = @splat(0) };
    cpu.r[15] = Pc;
    cycles = 0;
    try vb.runUntil(&cpu, &cycles, 300);
    try expect(7, cpu.r[0]);
    try std.testing.expect(cacheHasRomBlock(&vb, Pc));
    vb.write32(0x040000d4, 0x02000000);
    vb.write32(0x040000d8, Pc);
    vb.write16(0x040000dc, 81);
    vb.write16(0x040000de, 0x9000); // enable, VBlank timing, 16-bit
    try expect(save.Kind.auto, vb.save.kind);
    var guard: u32 = 0;
    while (!vb.save.isSerial() and guard < 5000) : (guard += 1) vb.tick(100);
    try expect(save.Kind.eeprom8k, vb.save.kind);
    try std.testing.expect(!cacheHasRomBlock(&vb, Pc));
    cpu.r[0] = 0;
    cpu.r[15] = Pc;
    resumeFromIdle(&vb);
    try vb.runUntil(&cpu, &cycles, 200);
    try expect(0, cpu.r[0]);
}

test "long tick spans advance SIO and multicart countdowns" {
    // SIO: a normal32 internal transfer starts at 2052 cycles. A >255-cycle
    // tick span used to trip a u8 @intCast in tick -> advance; the whole span
    // must be charged and the completion START bit cleared on the last cycle.
    var sb = try init(&.{ 0, 0, 0, 0 });
    sb.write8(0x04000135, 0); // RCNT: normal serial mode
    sb.write8(0x04000129, 0x50); // 32-bit, IRQ enabled
    sb.write8(0x04000128, 0x81); // internal clock, start
    try expect(@as(u16, 2052), sb.sio.remaining);
    sb.tick(300);
    try expect(@as(u16, 1752), sb.sio.remaining);
    try std.testing.expect(sb.read8(0x04000128) & 0x80 != 0);
    sb.tick(1751);
    try expect(@as(u16, 1), sb.sio.remaining);
    sb.tick(1);
    try expect(@as(u16, 0), sb.sio.remaining);
    try std.testing.expect(sb.read8(0x04000128) & 0x80 == 0);

    // Multicart: the 300-cycle settle must complete in one >255-cycle span,
    // both while running (advance) and while stopped (the early-return path).
    const rom = try std.testing.allocator.alloc(u8, 0x4000000);
    defer std.testing.allocator.free(rom);
    @memset(rom, 0);
    @memcpy(rom[0xac..0xb2], "AXVJ01");
    rom[0x1000] = 0x22;
    rom[0x2001000] = 0x11;
    var mc = try init(rom);
    mc.write8(0x0e000002, 0x10); // bank 1
    mc.write8(0x0e000004, 0); // full 32 MiB window
    try expect(@as(u16, 300), mc.multicart.?.settle);
    mc.tick(300);
    try expect(@as(u16, 0), mc.multicart.?.settle);
    try expect(@as(u8, 0x11), mc.read8(0x08001000));
    mc.write8(0x0e000002, 0x00); // bank 0 again
    try expect(@as(u16, 300), mc.multicart.?.settle);
    mc.stopped = true;
    mc.tick(300);
    try expect(@as(u16, 0), mc.multicart.?.settle);
    try expect(@as(u8, 0x22), mc.read8(0x08001000));
}

test "immediate incrementing DMA resumes the CPU without the completion tail" {
    var b = try init(&.{ 0, 0, 0, 0 });
    var cpu: Cpu = .{};
    b.write32(0x040000d4, 0x03000000);
    b.write32(0x040000d8, 0x02000000);
    b.write32(0x040000dc, 0x80000001); // count 1, 16-bit, immediate, incrementing
    try std.testing.expect(b.dma.ready != 0);
    try expect(@as(u8, 3), (try b.servicePending(&cpu)).?);
    b.tick(3);
    // 16-bit IWRAM read (1) + EWRAM write (ewram_wait + 1 = 3), no tail.
    try expect(@as(u8, 4), (try b.servicePending(&cpu)).?);
    try expect(@as(u8, 0), b.dma.ready);
}

test "fixed-endpoint DMA keeps the two-clock completion tail" {
    var b = try init(&.{ 0, 0, 0, 0 });
    var cpu: Cpu = .{};
    b.write32(0x040000d4, 0x03000000);
    b.write32(0x040000d8, 0x03000100);
    b.write32(0x040000dc, 0x85400001); // count 1, 32-bit, fixed source and destination
    try std.testing.expect(b.dma.ready != 0);
    try expect(@as(u8, 3), (try b.servicePending(&cpu)).?);
    b.tick(3);
    // IWRAM read (1) + IWRAM write (1) + completion tail (2).
    try expect(@as(u8, 4), (try b.servicePending(&cpu)).?);
    try expect(@as(u8, 0), b.dma.ready);
}

test "CPU-started DMA overlaps IWRAM instructions but yields to block transfers" {
    var b = try init(&.{ 0, 0, 0, 0 });
    var cpu: Cpu = .{ .cpsr = 0x1f };
    cpu.r[15] = 0x03000000;
    b.write32(0x03000000, 0xe1a00000); // mov r0, r0
    b.write32(0x040000d4, 0x02000000);
    b.write32(0x040000d8, 0x03000100);
    b.write16(0x040000dc, 4);
    b.dma.cpu_write = true;
    b.write16(0x040000de, 0x8400); // enable | 32-bit | immediate
    b.dma.cpu_write = false;
    try std.testing.expect(b.dma.ready != 0 and b.dma.cpu_started);
    try std.testing.expect((try b.servicePending(&cpu)) == null);
    try std.testing.expect(b.dma.overlap);
    // An LDM at the same PC yields the bus to the pending DMA first.
    b.write32(0x03000000, 0xe8930003);
    b.dma.overlap = false;
    try std.testing.expect((try b.servicePending(&cpu)) != null);
    try std.testing.expect(!b.dma.overlap);
}

test "Thumb cached executor refills branches that land on the fallthrough" {
    // The baseline decoder marks BL, high-register ADD/MOV PC and POP {pc} as
    // branches, so even a target equal to the fallthrough pays a refill. The
    // cached executor must match its cycles, registers and fetch state.
    const Case = struct {
        name: []const u8,
        code: []const u16,
        lr_next: bool = false,
        r0: u32 = 0,
    };
    const cases = [_]Case{
        .{ .name = "BL suffix", .code = &.{ 0xf000, 0xf800 } },
        .{ .name = "MOV PC,LR", .code = &.{0x46f7}, .lr_next = true },
        .{ .name = "ADD PC,R0", .code = &.{0x4487}, .r0 = 0xfffffffe },
        .{ .name = "POP PC", .code = &.{0xbd00} },
    };
    for ([_]u32{ 0x08000000, 0x02000000 }) |base| {
        for ([_]u16{ 0, 0x4014 }) |waitcnt| {
            for (cases) |c| {
                const next: u32 = base + 2 * @as(u32, @intCast(c.code.len));
                var rom: [0x40]u8 = @splat(0);
                if (base == 0x08000000) {
                    for (c.code, 0..) |h, i| std.mem.writeInt(u16, rom[i * 2 ..][0..2], h, .little);
                }
                var plain = try init(&rom);
                var cached = try init(&rom);
                plain.write16(0x04000204, waitcnt);
                cached.write16(0x04000204, waitcnt);
                if (base != 0x08000000) {
                    for (c.code, 0..) |h, i| plain.write16(base + @as(u32, @intCast(i * 2)), h);
                    for (c.code, 0..) |h, i| cached.write16(base + @as(u32, @intCast(i * 2)), h);
                }
                plain.write32(0x03000000, next);
                cached.write32(0x03000000, next);
                var ref: Cpu = .{ .cpsr = 0x20 };
                ref.r[15] = base;
                ref.r[13] = 0x03000000;
                ref.r[0] = c.r0;
                if (c.lr_next) ref.r[14] = next;
                var ref_cycles: u64 = 0;
                var ref_steps: usize = 0;
                while (ref.r[15] != next and ref_steps < 16) : (ref_steps += 1) ref_cycles += @as(u64, try plain.step(&ref));
                try expect(next, ref.r[15]);
                var cpu: Cpu = .{ .cpsr = 0x20 };
                cpu.r[15] = base;
                cpu.r[13] = 0x03000000;
                cpu.r[0] = c.r0;
                if (c.lr_next) cpu.r[14] = next;
                var cycles: u64 = 0;
                var guard: usize = 0;
                while (cpu.r[15] != next and guard < 16) : (guard += 1) try cached.runUntil(&cpu, &cycles, 1);
                try expect(next, cpu.r[15]);
                for (0..16) |i| try expect(ref.r[i], cpu.r[i]);
                try expect(ref_cycles, cycles);
                try expect(plain.timing.prefetch_credit, cached.timing.prefetch_credit);
                try expect(plain.timing.next_fetch, cached.timing.next_fetch);
                try expect(plain.timing.pipeline_active, cached.timing.pipeline_active);
                try expect(plain.dot, cached.dot);
            }
        }
    }
}

test "DISPSTAT low-byte writes raise the VCount IRQ when the line already matches" {
    var b = try init(&.{ 0, 0, 0, 0 });
    b.io[0x006] = 0x22; // VCOUNT
    b.write8(0x04000005, 0x22); // LYC matches VCOUNT, IRQ still disabled
    try expect(@as(u8, 0x04), b.io[0x004]);
    try expect(@as(u8, 0x00), b.io[0x202]);
    // Enabling the VCount IRQ while VCOUNT already equals LYC raises IRQ 4.
    b.write8(0x04000004, 0x20);
    try expect(@as(u8, 0x24), b.io[0x004]);
    try expect(@as(u8, 0x04), b.io[0x202]);
    // Disabling keeps the read-only match flag and raises nothing new.
    b.io[0x202] = 0;
    b.write8(0x04000004, 0x00);
    try expect(@as(u8, 0x04), b.io[0x004]);
    try expect(@as(u8, 0x00), b.io[0x202]);
    // A halfword DISPSTAT/LYC write compares once against the new LYC: moving
    // LYC off the current line must not raise for the old equality.
    b.io[0x004] = 0x24;
    b.write16(0x04000004, (@as(u16, 0x30) << 8) | 0x20);
    try expect(@as(u8, 0x20), b.io[0x004]);
    try expect(@as(u8, 0x00), b.io[0x202]);
    b.write16(0x04000004, (@as(u16, 0x22) << 8) | 0x20);
    try expect(@as(u8, 0x24), b.io[0x004]);
    try expect(@as(u8, 0x04), b.io[0x202]);
}
