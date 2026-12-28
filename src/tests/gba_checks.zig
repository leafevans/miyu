// SPDX-License-Identifier: MPL-2.0
//! Focused GBA hardware probes: protected BIOS reads, unmapped loads, keypad IRQ
//! latency, DMA priority, WAITCNT, BIOS math, prefetch, STOP and IRQ deadlines.
const std = @import("std");
const Core = @import("../root.zig").Core;
const testing = std.testing;
const eq = testing.expectEqual;
const ram = 0x03000000;
const trace_mod = @import("../trace.zig");

test "GBA probe: BIOS execution latches the fetch stage for protected data reads" {
    const c = try testing.allocator.create(Core);
    defer testing.allocator.destroy(c);
    c.* = try .init(.gba, &.{ 0, 0, 0, 0 });
    const b = &c.gba.bus;
    var image: [0x4000]u8 = @splat(0);
    std.mem.writeInt(u32, image[0..4], 0xe5910000, .little); // ldr r0,[r1]
    std.mem.writeInt(u32, image[4..8], 0xe12fff12, .little); // bx r2
    std.mem.writeInt(u32, image[12..16], 0x12345678, .little);
    b.firmware = &image;
    c.gba.cpu.r[15] = 0;
    c.gba.cpu.r[1] = 0;
    c.gba.cpu.r[2] = ram;
    b.write32(ram, 0xe5910000); // ldr r0,[r1]
    b.write32(ram + 4, 0xe5d10003); // ldrb r0,[r1,#3]
    b.write32(ram + 8, 0xe1d100b2); // ldrh r0,[r1,#2]
    _ = try c.step();
    try eq(0xe5910000, c.gba.cpu.r[0]);
    _ = try c.step();
    for ([_]u32{ 0x12345678, 0x12, 0x1234 }) |expected| {
        _ = try c.step();
        try eq(expected, c.gba.cpu.r[0]);
    }
    try eq(0xe5910000, b.read32(0));
}

test "GBA probe: unmapped ARM data reads sample PC+8 before load rotation" {
    const c = try testing.allocator.create(Core);
    defer testing.allocator.destroy(c);
    c.* = try .init(.gba, &.{ 0, 0, 0, 0 });
    const b = &c.gba.bus;
    b.write32(ram, 0xe5910000); // ldr r0,[r1]
    b.write32(ram + 8, 0x11223344);
    for ([_]u32{ 0x4001, 0x01000001, 0x10000001 }) |addr| {
        c.gba.cpu.r[15] = ram;
        c.gba.cpu.r[1] = addr;
        _ = try c.step();
        try eq(0x44112233, c.gba.cpu.r[0]);
    }
}

test "GBA probe: keypad IRQ waits seven IWRAM instructions; latched ack does not cancel" {
    const c = try testing.allocator.create(Core);
    defer testing.allocator.destroy(c);
    for ([_]bool{ false, true }) |ack| {
        c.* = try .init(.gba, &.{ 0, 0, 0, 0 });
        const b = &c.gba.bus;
        c.gba.cpu.r[15] = ram;
        for (0..8) |i| b.write32(ram + @as(u32, @intCast(i * 4)), 0xe2800001); // add r0,r0,#1
        b.write16(0x04000132, 0x4001); // KEYCNT: A
        b.write16(0x04000200, 0x1000);
        b.write16(0x04000208, 1);
        c.setKeys(1);
        try eq(0x1000, b.read16(0x04000202));
        // IRQ delivery is scheduled seven clocks after IE & IF becomes nonzero.
        for (0..7) |i| {
            if (ack and i == 6) b.write16(0x04000202, 0x1000);
            _ = try c.step();
        }
        try eq(7, c.gba.cycles);
        try eq(7, c.gba.cpu.r[0]);
        _ = try c.step();
        try eq(0x18, c.pc());
        try eq(ram + 32, c.gba.cpu.r[14]);
        try eq(@as(u16, if (ack) 0 else 0x1000), b.read16(0x04000202));
    }
}

test "GBA probe: repeated HBlank DMA0 and DMA1 sample a running DMA3 in priority order" {
    const c = try testing.allocator.create(Core);
    defer testing.allocator.destroy(c);
    c.* = try .init(.gba, &.{ 0, 0, 0, 0 });
    const b = &c.gba.bus;
    c.gba.cpu.r[15] = ram;
    b.write32(ram, 0xe5910000); // ldr r0,[r1] after bus release
    c.gba.cpu.r[1] = ram + 32;
    // DMA3 publishes a counter for 350 * (6 + 1) clocks, spanning two HBlanks.
    for (0..350) |i| b.write32(0x02000000 + @as(u32, @intCast(i * 4)), @intCast(i + 1));
    // DMA0 copies the counter to a mailbox, then DMA1 appends it to a log.
    b.write32(0x040000b0, ram + 32);
    b.write32(0x040000b4, ram + 36);
    b.write32(0x040000b8, 0xa7400001); // repeat, fixed source and destination
    b.write32(0x040000bc, ram + 36);
    b.write32(0x040000c0, ram + 40);
    b.write32(0x040000c4, 0xa7000001); // repeat, fixed source
    b.write32(0x040000d4, 0x02000000);
    b.write32(0x040000d8, ram + 32);
    b.write32(0x040000dc, 0xc4400000 | 350);
    while (b.read16(0x04000202) & 0x800 == 0) {
        try testing.expect(c.gba.cycles < 3000);
        _ = try c.step();
        try eq(ram, c.pc());
    }
    const first = b.read32(ram + 40);
    const second = b.read32(ram + 44);
    try testing.expect(first > 0 and first < second and second < 350);
    try eq(second, b.read32(ram + 36));
    try eq(0, b.read32(ram + 48));
    _ = try c.step();
    try eq(350, c.gba.cpu.r[0]);
}

test "GBA probe: WAITCNT selects independent N and S timings for mirrored ROM windows" {
    const c = try testing.allocator.create(Core);
    defer testing.allocator.destroy(c);
    c.* = try .init(.gba, &.{ 1, 0x20, 2, 0x30 }); // movs r0,#1; adds r0,#2
    c.gba.cpu.cpsr |= 0x20;
    // Each transfer takes one access clock plus the selected wait states.
    const Case = struct { cnt: u16, first: [3]u8, next: [3]u8 };
    for ([_]Case{
        .{ .cnt = 0, .first = .{ 5, 5, 5 }, .next = .{ 3, 5, 9 } },
        .{ .cnt = 0x7b8, .first = .{ 3, 4, 9 }, .next = .{ 2, 2, 2 } },
    }) |v| {
        c.gba.bus.write16(0x04000204, v.cnt);
        for (0..3) |i| {
            c.gba.cpu.r[15] = 0x08000000 + @as(u32, @intCast(i)) * 0x02000000;
            try eq(v.first[i], try c.step());
            try eq(v.next[i], try c.step());
            try eq(3, c.gba.cpu.r[0]);
        }
    }
}

test "GBA probe: Div and DivArm preserve signed remainder and handle quotient overflow" {
    const c = try testing.allocator.create(Core);
    defer testing.allocator.destroy(c);
    c.* = try .init(.gba, &.{ 0, 0, 6, 0xef, 0, 0, 7, 0xef });
    const r = &c.gba.cpu.r;
    r[0..4].* = .{ 0xffffffef, 5, 123, 0 }; // -17 / 5
    c.gba.bus.write32(0x04000100, 0x00800000);
    try eq(255, try c.step());
    const dispatch = 43 + 4 + 12; // SWI entry, service byte and ARM refill waits
    const first = 14 + 29 * 13 + 7 + dispatch;
    try eq(first - 255, try c.step());
    try eq(first, c.gba.bus.read16(0x04000100));
    try eq(0x08000004, c.pc());
    try testing.expectEqualSlices(u32, &.{ 0xfffffffd, 0xfffffffe, 123, 3 }, r[0..4]);
    r[0] = 0xffffffff; // DivArm reverses operands: INT_MIN / -1
    r[1] = 0x80000000;
    try eq(32 + dispatch, try c.step());
    try testing.expectEqualSlices(u32, &.{ 0x80000000, 0, 123, 0x80000000 }, r[0..4]);
}

test "GBA probe: ARM word and halfword select the addressed SRAM lane" {
    const c = try testing.allocator.create(Core);
    defer testing.allocator.destroy(c);
    c.* = try .init(.gba, &.{ 0, 0, 0, 0 });
    const b = &c.gba.bus;
    const r = &c.gba.cpu.r;
    r[15] = ram;
    r[0] = 0x12345678;
    r[1] = 0x0e000003;
    b.write32(ram, 0xe5810000); // str r0,[r1]
    b.write32(ram + 4, 0xe5912000); // ldr r2,[r1]
    b.write32(ram + 8, 0xe1c100b0); // strh r0,[r1]
    b.write32(ram + 12, 0xe1d130b0); // ldrh r3,[r1]
    try eq(6, try c.step());
    try eq(0x12, b.read8(r[1]));
    try eq(7, try c.step());
    try eq(0x12121212, r[2]);
    try eq(6, try c.step());
    try eq(0x56, b.read8(r[1]));
    try eq(7, try c.step());
    try eq(0x56000056, r[3]);
}

test "GBA probe: prefetched Thumb instructions leave the cartridge bus free" {
    const c = try testing.allocator.create(Core);
    defer testing.allocator.destroy(c);
    c.* = try .init(.gba, &.{ 8, 0x68, 0, 0x22, 0, 0x22, 0, 0x22, 0, 0x22 });
    c.gba.cpu.cpsr |= 0x20;
    c.gba.cpu.r[1] = 0x02000000;
    c.gba.bus.write16(0x04000204, 0x4000);
    try eq(12, try c.step()); // ldr r0,[r1]: seven free Game Pak clocks
    try eq(1, try c.step());
    try eq(1, try c.step());
    try eq(1, try c.step());
    try eq(2, try c.step());
}

test "GBA probe: Thumb prefetch overlap stops when DMA holds the cartridge bus" {
    const c = try testing.allocator.create(Core);
    defer testing.allocator.destroy(c);
    c.* = try .init(.gba, &.{ 0, 0, 0, 0 });
    const b = &c.gba.bus;
    const cpu = &c.gba.cpu;
    cpu.cpsr |= 0x20; // Thumb
    cpu.r[15] = 0x08000000;
    b.write16(0x04000204, 0x4010); // prefetch + WS0 sequential 2
    b.write32(0x040000d4, 0x08000000); // DMA3 source: ROM
    b.write32(0x040000d8, ram); // destination: IWRAM
    b.write32(0x040000dc, 0x80000004);
    try testing.expect(b.dma.ready != 0);
    // No prefetched instruction remains: the CPU must stall while DMA owns ROM.
    b.timing.prefetch_credit = 0;
    try testing.expect((try b.servicePending(cpu)) != null);
    try testing.expect(!b.dma.overlap);
    // With prefetch credit left, the CPU may execute one buffered instruction.
    b.timing.prefetch_credit = 2;
    try testing.expect((try b.servicePending(cpu)) == null);
    try testing.expect(b.dma.overlap);
}

test "GBA probe: overlapping DMA reserves the final completion tail" {
    const c = try testing.allocator.create(Core);
    defer testing.allocator.destroy(c);
    c.* = try .init(.gba, &.{ 0, 0, 0, 0 });
    const b = &c.gba.bus;
    b.write32(0x02000000, 0x12345678);
    b.dma.channels[3] = .{ .src = 0x02000000, .dst = ram, .left = 1, .control = 0x4400 };
    b.dma.ready = 1 << 3;
    // Seven clocks cover the 32-bit EWRAM read (6) and IWRAM write (1), but
    // not the two-clock completion tail: keep the budget for the next tick.
    b.dma.background(b, 7);
    try eq(7, b.dma.carry);
    try eq(1, b.dma.channels[3].left);
    try eq(0, b.dma.completion_irq);
    b.dma.background(b, 2);
    try eq(0, b.dma.carry);
    try eq(0, b.dma.channels[3].left);
    try eq(0x800, b.dma.completion_irq);
    try eq(0x12345678, b.read32(ram));
}

test "GBA probe: instruction trace covers ARM and cached Thumb and is inert" {
    const Trace = trace_mod.Digest;
    if (!trace_mod.supported) return error.SkipZigTest;
    for ([_]bool{ false, true }) |thumb| {
        const a = try testing.allocator.create(Core);
        defer testing.allocator.destroy(a);
        const b = try testing.allocator.create(Core);
        defer testing.allocator.destroy(b);
        a.* = try .init(.gba, &.{ 0, 0, 0, 0 });
        b.* = try .init(.gba, &.{ 0, 0, 0, 0 });
        for ([_]*Core{ a, b }) |c| {
            c.gba.cpu.cpsr |= if (thumb) 0x20 else 0;
            c.gba.cpu.r[15] = ram;
            if (thumb) {
                c.gba.bus.write16(ram, 0xe7fe); // b .
            } else {
                c.gba.bus.write32(ram, 0xeafffffe); // b .
            }
        }
        var ta: Trace = .{};
        var tb: Trace = .{};
        a.gba.bus.trace = &ta;
        b.gba.bus.trace = &tb;
        const fa = try a.runFrame();
        const fb = try b.runFrame();
        try testing.expect(ta.count > 0);
        try eq(ta.count, tb.count);
        try eq(ta.hash, tb.hash);
        try eq(a.gba.cycles, b.gba.cycles);
        try testing.expectEqualSlices(u16, fa.pixels, fb.pixels);
    }
}

test "GBA probe: reset preserves the host trace sink" {
    var rom: [4]u8 = @splat(0);
    const core = try testing.allocator.create(Core);
    defer testing.allocator.destroy(core);
    core.* = try .init(.gba, &rom);
    defer core.deinit();
    var digest: trace_mod.Digest = .{};
    core.gba.bus.trace = &digest;
    try core.reset(testing.allocator, 0);
    try testing.expect(core.gba.bus.trace == &digest);
}

test "GBA probe: STOP freezes timers and LCD until a keypad interrupt" {
    const c = try testing.allocator.create(Core);
    defer testing.allocator.destroy(c);
    c.* = try .init(.gba, &.{ 0, 0, 3, 0xef, 1, 0, 0xa0, 0xe3 });
    const b = &c.gba.bus;
    b.write32(0x04000100, 0x00800000);
    b.write16(0x04000132, 0x4001);
    b.write16(0x04000200, 0x1008);
    _ = try c.step();
    b.io[0x202] = 8; // Timer IRQ cannot wake STOP.
    const dot = b.dot;
    try eq(255, try c.step());
    try eq(dot, b.dot);
    try eq(dot, b.read16(0x04000100));
    c.setKeys(1);
    try eq(7, try c.step());
    _ = try c.step();
    try eq(1, c.gba.cpu.r[0]); // IME is clear: resume without vectoring.
}

test "GBA probe: re-enabling IE preserves the pending IRQ deadline" {
    const c = try testing.allocator.create(Core);
    defer testing.allocator.destroy(c);
    c.* = try .init(.gba, &.{ 0, 0, 0, 0 });
    const b = &c.gba.bus;
    b.write16(0x04000200, 8);
    b.write16(0x04000208, 1);
    b.io[0x202] = 8;
    b.tick(6);
    b.write16(0x04000200, 0);
    b.write16(0x04000200, 8);
    b.halted = true;
    try eq(1, try c.step());
    try eq(3, try c.step());
    try eq(0x18, c.pc());
}

test "GBA probe: DMA3 video capture copies scanlines 2..161 and auto-clears" {
    const c = try testing.allocator.create(Core);
    defer testing.allocator.destroy(c);
    c.* = try .init(.gba, &.{ 0, 0, 0, 0 });
    const b = &c.gba.bus;
    const src = 0x02000000;
    const dst = 0x03000000;
    for (0..160) |j| {
        b.write32(src + @as(u32, @intCast(j * 8)), 0x1000 + @as(u32, @intCast(j)));
        b.write32(src + @as(u32, @intCast(j * 8 + 4)), 0x2000 + @as(u32, @intCast(j)));
    }
    b.write32(0x040000d4, src);
    b.write32(0x040000d8, dst);
    // Enable + timing 3 (video capture) + repeat + 32-bit units, count 2.
    b.write32(0x040000dc, 0xb6000002);
    try testing.expect(b.dma.ready == 0);
    try testing.expect(!b.dma.video_active);
    try testing.expectEqual(@as(u32, 0), b.read32(dst));

    // VCOUNT 162 latches the enabled capture for the following frame.
    b.io[6] = 161;
    b.dot = 1231;
    b.tick(1);
    try testing.expectEqual(@as(u8, 162), b.io[6]);
    try testing.expect(b.dma.video_active);
    try testing.expect(b.io[0xdf] & 0x80 != 0);
    try testing.expect(b.dma.ready == 0);

    // Lines 2..161 each request one transfer; the three-cycle startup leaves
    // the first beat until after the line start.
    for (2..162) |line| {
        b.io[6] = @intCast(if (line == 2) 1 else line - 1);
        b.dot = 1231;
        b.tick(1);
        if (line == 2) {
            try testing.expectEqual(@as(u8, 3), b.dma.channels[3].delay);
            try testing.expectEqual(@as(u32, 0), b.read32(dst));
            b.dma.tick(2);
            try testing.expectEqual(@as(u8, 1), b.dma.channels[3].delay);
            try testing.expectEqual(@as(u32, 0), b.read32(dst));
        }
        b.dma.tick(3);
        while (b.dma.ready != 0) _ = b.dma.step(b);
        const j = line - 2;
        try testing.expectEqual(@as(u32, 0x1000 + @as(u32, @intCast(j))), b.read32(dst + @as(u32, @intCast(j * 8))));
        try testing.expectEqual(@as(u32, 0x2000 + @as(u32, @intCast(j))), b.read32(dst + @as(u32, @intCast(j * 8 + 4))));
        try testing.expect(b.dma.ready == 0);
    }
    // 161 -> 162 stops the capture: enable bit cleared, active false, pending cancelled.
    b.io[6] = 161;
    b.dot = 1231;
    b.tick(1);
    try testing.expectEqual(@as(u8, 162), b.io[6]);
    try testing.expect(!b.dma.video_active);
    try testing.expectEqual(@as(u16, 0), b.read16(0x040000de) & 0x8000);
    try testing.expect(b.dma.ready == 0);
    try testing.expectEqual(@as(u32, 0x109f), b.read32(dst + 159 * 8));

    // Next frame: no capture without software re-enabling the channel.
    b.io[6] = 227;
    b.dot = 1231;
    b.tick(1);
    try testing.expectEqual(@as(u8, 0), b.io[6]);
    b.io[6] = 0;
    b.dot = 1231;
    b.tick(1);
    try testing.expectEqual(@as(u8, 1), b.io[6]);
    b.io[6] = 1;
    b.dot = 1231;
    b.tick(1);
    try testing.expectEqual(@as(u8, 2), b.io[6]);
    try testing.expect(!b.dma.video_active);
    try testing.expect(b.dma.ready == 0);
    try testing.expectEqual(@as(u32, 0x1000), b.read32(dst));

    // Re-enabling DMA3 after VCOUNT 162 captures the next frame from SAD/DAD.
    b.write16(0x040000de, 0xb600);
    try testing.expect(b.dma.ready == 0);
    b.io[6] = 161;
    b.dot = 1231;
    b.tick(1);
    try testing.expect(b.dma.video_active);
    b.io[6] = 1;
    b.dot = 1231;
    b.tick(1);
    try testing.expect(b.dma.ready & 8 != 0);
    b.dma.tick(3);
    while (b.dma.ready != 0) _ = b.dma.step(b);
    try testing.expectEqual(@as(u32, 0x1000), b.read32(dst));
    try testing.expectEqual(@as(u32, 0x2000), b.read32(dst + 4));
}

test "GBA probe: DMA3 video capture without repeat clears enable after one line" {
    const c = try testing.allocator.create(Core);
    defer testing.allocator.destroy(c);
    c.* = try .init(.gba, &.{ 0, 0, 0, 0 });
    const b = &c.gba.bus;
    const src = 0x02000000;
    const dst = 0x03000000;
    b.write32(src, 0xaaaa0001);
    b.write32(src + 4, 0xaaaa0002);
    b.write32(src + 8, 0xbbbb0003);
    b.write32(src + 12, 0xbbbb0004);
    b.write32(0x040000d4, src);
    b.write32(0x040000d8, dst);
    b.write32(0x040000dc, 0xb4000002); // video timing 3, 32-bit, repeat clear
    try testing.expect(b.dma.ready == 0);
    try testing.expect(!b.dma.video_active);
    b.io[6] = 161;
    b.dot = 1231;
    b.tick(1);
    try testing.expect(b.dma.video_active);
    // Wrap through VCOUNT 0 and 1 without requests, then trigger on line 2.
    b.io[6] = 227;
    b.dot = 1231;
    b.tick(1);
    try testing.expectEqual(@as(u8, 0), b.io[6]);
    try testing.expect(b.dma.ready == 0);
    b.io[6] = 0;
    b.dot = 1231;
    b.tick(1);
    try testing.expectEqual(@as(u8, 1), b.io[6]);
    try testing.expect(b.dma.ready == 0);
    b.io[6] = 1;
    b.dot = 1231;
    b.tick(1);
    try testing.expectEqual(@as(u8, 2), b.io[6]);
    try testing.expect(b.dma.ready & 8 != 0);
    b.dma.tick(3);
    while (b.dma.ready != 0) _ = b.dma.step(b);
    try testing.expectEqual(@as(u32, 0xaaaa0001), b.read32(dst));
    try testing.expectEqual(@as(u32, 0xaaaa0002), b.read32(dst + 4));
    try testing.expect(b.dma.video_active);
    try testing.expectEqual(@as(u8, 0), b.io[0xdf] & 0x80);
    // Line 3: active is still latched, but the enable bit is clear now.
    b.io[6] = 2;
    b.dot = 1231;
    b.tick(1);
    try testing.expectEqual(@as(u8, 3), b.io[6]);
    try testing.expect(b.dma.ready == 0);
    try testing.expectEqual(@as(u32, 0), b.read32(dst + 8));
    // VCOUNT 162 drops the stale latch since DMA3 is no longer enabled.
    b.io[6] = 161;
    b.dot = 1231;
    b.tick(1);
    try testing.expectEqual(@as(u8, 162), b.io[6]);
    try testing.expect(!b.dma.video_active);
}

test "GBA probe: RegisterRamReset clears both wave banks and disables sound" {
    const c = try testing.allocator.create(Core);
    defer testing.allocator.destroy(c);
    c.* = try .init(.gba, &.{ 0, 0, 0, 0 });
    const b = &c.gba.bus;
    b.audio.dac.cpu_wave = @splat(0xaa);
    b.audio.psg.wave = @splat(0xbb);
    var regs = [4]u32{ 0x40, 0, 0, 0 };
    _ = try b.swi(1, &regs);
    try testing.expectEqualSlices(u8, &@as([16]u8, @splat(0)), &b.audio.dac.cpu_wave);
    try testing.expectEqualSlices(u8, &@as([16]u8, @splat(0)), &b.audio.psg.wave);
    try testing.expect(!b.audio.enabled);
}

test "GBA probe: sound registers read zero while SOUNDCNT_X is clear" {
    const c = try testing.allocator.create(Core);
    defer testing.allocator.destroy(c);
    const rom = [_]u8{
        0x08, 0x00, 0x9f, 0xe5, // ldr r0, [pc, #8] -> 0x04000060
        0xb0, 0x10, 0xd0, 0xe1, // ldrh r1, [r0]
        0xb2, 0x20, 0xd0, 0xe1, // ldrh r2, [r0, #2]
        0xb4, 0x30, 0xd0, 0xe1, // ldrh r3, [r0, #4]
        0x60, 0x00, 0x00, 0x04,
    };
    c.* = try .init(.gba, &rom);
    const b = &c.gba.bus;
    b.write16(0x04000060, 0xffff);
    b.write16(0x04000062, 0xffff);
    b.write16(0x04000064, 0xffff);
    for (0..4) |_| _ = try c.step();
    try eq(0, c.gba.cpu.r[1]);
    try eq(0, c.gba.cpu.r[2]);
    try eq(0, c.gba.cpu.r[3]);
    b.write16(0x04000084, 0x80);
    b.write16(0x04000060, 0xffff);
    b.write16(0x04000062, 0xffff);
    b.write16(0x04000064, 0xffff);
    c.gba.cpu.r[15] = 0x08000000;
    c.gba.cpu.r[1] = 0;
    c.gba.cpu.r[2] = 0;
    c.gba.cpu.r[3] = 0;
    for (0..4) |_| _ = try c.step();
    try eq(0x007f, c.gba.cpu.r[1]);
    try eq(0xffc0, c.gba.cpu.r[2]);
    try eq(0x4000, c.gba.cpu.r[3]);
}

test "GBA probe: CpuSet SWI clobbers r3 with 0x170" {
    const c = try testing.allocator.create(Core);
    defer testing.allocator.destroy(c);
    c.* = try .init(.gba, &.{ 0, 0, 0x0b, 0xef }); // swi 0x0b
    c.gba.cpu.r[0] = 0x02000000;
    c.gba.cpu.r[1] = 0x03000000;
    c.gba.cpu.r[2] = 8;
    c.gba.cpu.r[3] = 0x1234;
    _ = try c.step();
    try eq(0x170, c.gba.cpu.r[3]);
    try eq(0x08000004, c.pc());
}

test "GBA probe: a DMA takeover supplies open bus for one following instruction" {
    const c = try testing.allocator.create(Core);
    defer testing.allocator.destroy(c);
    c.* = try .init(.gba, &.{ 0, 0, 0, 0 });
    const b = &c.gba.bus;
    b.write32(ram, 0xe5910000); // ldr r0,[r1]
    b.write32(ram + 4, 0xe5910000); // ldr r0,[r1]
    b.write32(ram + 12, 0x11223344);
    c.gba.cpu.r[15] = ram;
    c.gba.cpu.r[1] = 0x10000000;
    // A transfer scheduled during the instruction before `ram` leaves its
    // data-bus value for this instruction only; the following read reverts
    // to the reconstructed prefetch value.
    b.dma.takeover_pc = ram;
    b.dma.takeover_valid = true;
    b.dma.bus_value = 0xdead0000;
    b.cpu_fallthrough = ram;
    _ = try c.step();
    try eq(0xdead0000, c.gba.cpu.r[0]);
    _ = try c.step();
    try eq(0x11223344, c.gba.cpu.r[0]);
}
