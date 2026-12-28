// SPDX-License-Identifier: MPL-2.0
//! Cross-module integration tests spanning boot images, BIOS calls, DMA, IRQs,
//! timers, audio, battery clocks and rendering.
const std = @import("std");
const root = @import("../root.zig");
const unlicensed = @import("../cartridge/unlicensed.zig");
const Core = root.Core;
const expect = std.testing.expect;

test "boot image sizes and irreversible CGB overlay with cartridge header gap" {
    const core = try std.testing.allocator.create(Core);
    defer std.testing.allocator.destroy(core);
    var rom: [32768]u8 = @splat(0);
    rom[0x100] = 42;
    const image: [2304]u8 = @splat(7);
    try std.testing.expectError(error.InvalidBiosSize, Core.initWithBios(.gb, &rom, &image));
    try std.testing.expectError(error.InvalidBiosSize, Core.initWithBios(.gba, &rom, &image));
    core.* = try .initWithBios(.gbc, &rom, &image);
    const bus = &core.gb.bus;
    try expect(core.pc() == 0 and bus.read(0) == 7 and bus.read(0x100) == 42);
    try expect(bus.read(0x200) == 7 and bus.read(0x8ff) == 7 and bus.read(0x900) == 0);
    // First FF50 write unmaps the boot ROM regardless of value; with no CGB
    // request latched in KEY0 the machine drops to DMG mode, later writes ignored.
    try expect(bus.key0 == 0 and bus.cgb_hw and bus.video.cgb);
    bus.write(0xff50, 0);
    try expect(bus.read(0) == 0 and bus.read(0x200) == 0);
    try expect(!bus.cgb_hw and !bus.video.cgb and !bus.video.cgb_hw and !bus.audio.cgb);
    try expect(bus.io[0x50] == 0);
    _ = try core.step();
    try expect(!core.gb.cpu.cgb_mode);
    bus.write(0xff50, 0x11);
    bus.write(0xff50, 0xff);
    try expect(bus.io[0x50] == 0);
}

test "native ARM and Thumb SWI and IRQ return through firmware vectors" {
    const core = try std.testing.allocator.create(Core);
    defer std.testing.allocator.destroy(core);
    var image: [16384]u8 = @splat(0);
    std.mem.writeInt(u32, image[8..12], 0xe1b0f00e, .little); // movs pc,lr
    std.mem.writeInt(u32, image[24..28], 0xe25ef004, .little); // subs pc,lr,#4
    for ([_]bool{ false, true }) |thumb| {
        const rom = if (thumb) [4]u8{ 2, 0xdf, 0, 0 } else [4]u8{ 0, 0, 2, 0xef };
        core.* = try .initWithBios(.gba, &rom, &image);
        const cpu = &core.gba.cpu;
        const bus = &core.gba.bus;
        try expect(core.pc() == 0 and cpu.cpsr == 0xd3);
        const mode: u32 = if (thumb) 0x3f else 0x1f;
        cpu.cpsr = mode;
        cpu.r[15] = 0x08000000;
        const return_pc: u32 = if (thumb) 0x08000002 else 0x08000004;
        _ = try core.step();
        try expect(core.pc() == 8 and cpu.cpsr == 0x93 and !bus.halted);
        _ = try core.step();
        try expect(core.pc() == return_pc and cpu.cpsr == mode);
        bus.write16(0x04000200, 1);
        bus.write16(0x04000208, 1);
        bus.io[0x202] = 1;
        bus.halted = true;
        try std.testing.expectEqual(7, try core.step());
        _ = try core.step();
        try expect(core.pc() == 0x18 and cpu.cpsr == 0x92);
        _ = try core.step();
        try expect(core.pc() == return_pc and cpu.cpsr == mode);
    }
}

test "reject truncated ROMs before the first fetch" {
    inline for (.{ .gb, .gbc, .gba }) |model| {
        try std.testing.expectError(error.InvalidRom, Core.init(model, &.{}));
    }
}

test "GB and CGB: turn LCD off, set tile and palette, restart and halt" {
    var rom: [32768]u8 = @splat(0);
    const program = [_]u8{
        0xaf, 0xe0, 0x40, // LCD off
        0x3e, 0x80, 0xea, 0, 0x80, // leftmost pixel uses color 1
        0x3e, 0x82, 0xe0, 0x68, // CGB palette index 2, autoincrement
        0x3e, 0x1f, 0xe0, 0x69,
        0xaf, 0xe0, 0x69, 0x3e,
        0x91, 0xe0, 0x40, 0x76,
    };
    @memcpy(rom[0x100..][0..program.len], &program);
    const core = try std.testing.allocator.create(Core);
    defer std.testing.allocator.destroy(core);
    inline for (.{ .gb, .gbc }) |model| {
        core.* = try .init(model, &rom);
        core.setKeys(1);
        core.gb.bus.write(0xff00, 0x10);
        try expect(core.gb.bus.read(0xff00) & 1 == 0);
        _ = try core.step();
        const frame = try core.runFrame();
        try expect(core.gb.cycles == 70224);
        try expect(frame.pixels[0] == (if (model == .gb) @as(u16, 0) else 31));
        try expect(frame.pixels[1] == 0x7fff);
    }
}

test "ARM and Thumb VBlankIntrWait update mode 3 once per frame" {
    const core = try std.testing.allocator.create(Core);
    defer std.testing.allocator.destroy(core);
    for ([_]bool{ false, true }) |thumb| {
        var rom: [16]u8 = @splat(0);
        // Wait, increment r4, store a pixel, repeat.
        if (thumb) {
            for ([_]u16{ 0xdf05, 0x3401, 0x802c, 0xe7fb }, 0..) |op, i|
                std.mem.writeInt(u16, rom[2 * i ..][0..2], op, .little);
        } else {
            for ([_]u32{ 0xef050000, 0xe2844001, 0xe1c540b0, 0xeafffffb }, 0..) |op, i|
                std.mem.writeInt(u32, rom[4 * i ..][0..4], op, .little);
        }
        core.* = try .init(.gba, &rom);
        const cpu = &core.gba.cpu;
        const bus = &core.gba.bus;
        if (thumb) cpu.cpsr |= 0x20;
        cpu.r[5] = 0x06000000;
        bus.write16(0x04000000, 0x403);
        bus.write16(0x04000004, 8);
        bus.write16(0x04000200, 1);
        bus.write16(0x03007ff8, 9);
        bus.write32(0x03007ffc, 0x03000000);
        // Acknowledge VBlank in IF and OR it into the BIOS flags.
        const handler = [_]u32{ 0xe3a01001, 0xe5c01202, 0xe5102008, 0xe3822001, 0xe5002008, 0xe12fff1e };
        for (handler, 0..) |op, i| bus.write32(0x03000000 + @as(u32, @intCast(i * 4)), op);
        for (1..4) |n| {
            const frame = try core.runFrame();
            try std.testing.expectEqual(n, cpu.r[4]);
            try std.testing.expectEqual(n, bus.read16(0x06000000));
            try std.testing.expectEqual(n - 1, frame.pixels[0]); // drawn before VBlank
            try expect(bus.halted and bus.read16(0x03007ff8) == 8);
            try expect(cpu.r[15] == (if (thumb) @as(u32, 0x08000002) else 0x08000004));
            try expect((cpu.cpsr & 0x20 != 0) == thumb);
        }
    }
}

test "IntrWait consumes selected flags only and ignores unacknowledged timer IRQs" {
    const core = try std.testing.allocator.create(Core);
    defer std.testing.allocator.destroy(core);
    core.* = try .init(.gba, &.{ 0, 0, 4, 0xef });
    const bus = &core.gba.bus;
    bus.write16(0x03007ff8, 9);
    core.gba.cpu.r[1] = 1;
    _ = try core.step();
    try expect(!bus.halted and bus.read16(0x03007ff8) == 8);
    try expect(bus.read16(0x04000208) == 1);
    bus.write32(0x03007ffc, 0x03000000);
    bus.write32(0x03000000, 0xe3a01008);
    bus.write32(0x03000004, 0xe5c01202);
    bus.write32(0x03000008, 0xe12fff1e);
    bus.write16(0x04000200, 8);
    bus.write32(0x04000100, 0x00c0ff80);
    for ([_]u16{ 1, 8, 0 }) |mask| {
        var regs = [4]u32{ 1, mask, 0, 0 };
        _ = try bus.swi(4, &regs);
        // Run past at least one timer overflow, then stop once the unacknowledged
        // IRQ has returned to the suspended IntrWait instruction.
        const start = core.gba.cycles;
        while (core.gba.cycles < start + 1000) {
            _ = try core.step();
            if (core.gba.cycles >= start + 260 and bus.halted and core.gba.cpu.r[15] == 0x08000004) break;
        }
        try expect(bus.wait_mask == mask and core.gba.cpu.r[15] == 0x08000004);
    }
    try expect(bus.read16(0x03007ff8) == 0);
}

test "conditional SWI, Halt and stubbed BIOS calls" {
    const core = try std.testing.allocator.create(Core);
    defer std.testing.allocator.destroy(core);
    core.* = try .init(.gba, &.{ 0, 0, 2, 0x0f, 0, 0, 2, 0xef, 0, 0, 0xff, 0xef });
    _ = try core.step();
    try expect(!core.gba.bus.halted);
    _ = try core.step();
    try expect(core.gba.bus.halted and core.gba.bus.wait_mask == null);
    core.gba.bus.halted = false;
    // An unknown SWI is a safe stub, not a fatal error: it returns with
    // unchanged registers and continues after the instruction.
    _ = try core.step();
    try expect(core.gba.cpu.r[15] == 0x0800000c);
    try std.testing.expectEqualSlices(u32, &.{ 0, 0, 0, 0 }, core.gba.cpu.r[0..4]);
    try expect(core.gba.cpu.cpsr == 0x1f);
}

test "ARM and Thumb BIOS math calls write back registers and advance PC" {
    const core = try std.testing.allocator.create(Core);
    defer std.testing.allocator.destroy(core);
    for ([_]bool{ false, true }) |thumb| {
        const arm = [_]u8{ 0, 0, 6, 0xef, 0, 0, 7, 0xef, 0, 0, 8, 0xef };
        const small = [_]u8{ 6, 0xdf, 7, 0xdf, 8, 0xdf };
        core.* = try .init(.gba, if (thumb) &small else &arm);
        const cpu = &core.gba.cpu;
        if (thumb) cpu.cpsr |= 0x20;
        cpu.r[0..4].* = .{ 81, 4, 12, 0 };
        _ = try core.step();
        try std.testing.expectEqualSlices(u32, &.{ 20, 1, 12, 20 }, cpu.r[0..4]);
        cpu.r[0] = 2;
        cpu.r[1] = 163;
        _ = try core.step();
        try std.testing.expectEqualSlices(u32, &.{ 81, 1, 12, 81 }, cpu.r[0..4]);
        _ = try core.step();
        try expect(cpu.r[0] == 9 and cpu.r[15] == (if (thumb) @as(u32, 0x08000006) else 0x0800000c));
    }
}

test "ARM CpuSet and Thumb CpuFastSet suspend fetch between batches" {
    const core = try std.testing.allocator.create(Core);
    defer std.testing.allocator.destroy(core);
    const src = 0x02000000;
    const dst = 0x03000000;
    for ([_]bool{ false, true }) |thumb| {
        for ([_]bool{ false, true }) |fast| {
            const id: u8 = if (fast) 12 else 11;
            const rom = if (thumb) [4]u8{ id, 0xdf, 0, 0 } else [4]u8{ 0, 0, id, 0xef };
            core.* = try .init(.gba, &rom);
            const cpu = &core.gba.cpu;
            const bus = &core.gba.bus;
            if (thumb) cpu.cpsr |= 0x20;
            cpu.r[0..3].* = .{ src + 1, dst + 1, 0x04000009 };
            for (0..16) |i| bus.write32(src + @as(u32, @intCast(i * 4)), @intCast(i + 1));
            const units: u32 = if (fast) 16 else 9;
            bus.write32(dst + units * 4, 0xdeadbeef);
            _ = try core.step();
            _ = try core.step();
            try expect(bus.read32(dst + 28) == 8 and bus.read32(dst + 32) == 0);
            _ = try core.step();
            const rom_wait: u32 = if (thumb) 4 + 4 + 6 else 7 + 4 + 12;
            const transfer = if (fast) (units / 8) * (7 + 8 * 7) else units * (7 + 7);
            try expect(bus.pending == null);
            try std.testing.expectEqual(46 + 48 + rom_wait + transfer, bus.dot);
            try expect(cpu.r[15] == (if (thumb) @as(u32, 0x08000002) else 0x08000004));
            try expect(bus.read32(dst + units * 4 - 4) == units);
            try expect(bus.read32(dst + units * 4) == 0xdeadbeef);
        }
    }
}

test "CpuSet odd halfword copy rotates loads but fixed fill aligns the source" {
    const core = try std.testing.allocator.create(Core);
    defer std.testing.allocator.destroy(core);
    core.* = try .init(.gba, &.{ 0, 0, 0, 0 });
    const bus = &core.gba.bus;
    bus.write32(0x02000000, 0x12345678);
    bus.write16(0x03000004, 0xabcd);
    var regs = [4]u32{ 0x02000001, 0x03000000, 2, 0 };
    _ = try bus.swi(0x0b, &regs);
    _ = try core.step();
    try std.testing.expectEqual(0x00120056, bus.read32(0x03000000));
    regs[2] |= 1 << 24;
    _ = try bus.swi(0x0b, &regs);
    _ = try core.step();
    try std.testing.expectEqual(0x56785678, bus.read32(0x03000000));
    try std.testing.expectEqual(0xabcd, bus.read16(0x03000004));
}

test "BIOS fill latches a halfword, zero length is inert, fast overlap uses a snapshot" {
    const core = try std.testing.allocator.create(Core);
    defer std.testing.allocator.destroy(core);
    core.* = try .init(.gba, &.{ 0, 0, 0, 0 });
    const bus = &core.gba.bus;
    const base = 0x02000000;
    var regs = [4]u32{ base + 1, 0x06000001, 0x01000003, 0 };
    bus.write16(base, 0xabcd);
    _ = try bus.swi(11, &regs);
    bus.write16(base, 0);
    _ = try core.step();
    try expect(bus.read32(0x06000000) == 0xabcdabcd and bus.read32(0x06000004) == 0xabcd);
    regs = .{ base, base + 4, 0, 0 };
    _ = try bus.swi(12, &regs);
    try expect(bus.pending == null);
    bus.write32(base, 123);
    bus.write32(base + 4, 456);
    regs[2] = 1;
    _ = try bus.swi(12, &regs);
    _ = try core.step();
    try expect(bus.read32(base + 4) == 123 and bus.read32(base + 8) == 456);
    regs[2] = 0x01000008;
    _ = try bus.swi(12, &regs);
    _ = try core.step();
    try expect(bus.read32(base + 32) == 123);
}

test "HBlank DMA0 preempts DMA3 while CPU stalls and timers advance" {
    const core = try std.testing.allocator.create(Core);
    defer std.testing.allocator.destroy(core);
    core.* = try .init(.gba, &.{ 1, 2, 3, 4, 5, 6, 7, 8 });
    const b = &core.gba.bus;
    b.write16(0x04000204, 0x4018);
    b.timing.next_fetch = 0x08000000;
    b.timing.prefetch_credit = 8;
    b.write32(0x04000100, 0x00800000);
    b.write16(0x03000000, 0xabcd);
    b.write32(0x040000b0, 0x03000000);
    b.write32(0x040000b4, 0x03000010);
    b.write32(0x040000b8, 0xe0000001);
    b.write32(0x040000d4, 0x08000000);
    b.write32(0x040000d8, 0x03000020);
    b.write32(0x040000dc, 0xc0000003);
    b.dot = 1001;
    try std.testing.expectEqual(3, try core.step());
    try expect(b.timing.next_fetch == null and b.timing.prefetch_credit == 0);
    try std.testing.expectEqual(4, try core.step());
    try expect(b.dot == 1008 and b.read16(0x03000020) == 0x0201);
    try std.testing.expectEqual(3, try core.step());
    try expect(b.read16(0x04000202) == 0 and b.read16(0x03000022) == 0x0403);
    try std.testing.expectEqual(4, try core.step());
    try expect(b.read16(0x03000010) == 0xabcd and b.read16(0x04000202) == 0x100);
    try std.testing.expectEqual(6, try core.step()); // restart non-sequentially + completion tail
    try expect(b.read16(0x04000202) == 0x900 and b.read16(0x03000024) == 0x0605);
    try expect(core.pc() == 0x08000000 and b.read16(0x04000100) == 20);
    b.write16(0x04000200, 0x900);
    b.write16(0x04000208, 1);
    b.halted = true;
    try std.testing.expectEqual(7, try core.step());
    _ = try core.step();
    try expect(core.pc() == 0x18);
}

test "VBlank repeat reloads destination and stops after disable" {
    const core = try std.testing.allocator.create(Core);
    defer std.testing.allocator.destroy(core);
    core.* = try .init(.gba, &.{ 0, 0, 0, 0 });
    const b = &core.gba.bus;
    b.write32(0x02000000, 0x44332211);
    b.write32(0x040000bc, 0x02000000);
    b.write32(0x040000c0, 0x03000000);
    b.write32(0x040000c4, 0x92600001);
    for ([_]u16{ 0x2211, 0x4433 }) |value| {
        b.io[6] = 159;
        b.dot = 1231;
        b.tick(1);
        try std.testing.expectEqual(3, try core.step());
        try std.testing.expectEqual(6, try core.step());
        try expect(b.read32(0x03000000) == value and b.read8(0x040000c7) == 0x92);
    }
    b.write8(0x040000c7, 0);
    b.dma.trigger(b, .vblank);
    try expect(b.dma.ready == 0);
}

test "FIFO requests target only the matching sound channel and transfer four words" {
    const core = try std.testing.allocator.create(Core);
    defer std.testing.allocator.destroy(core);
    core.* = try .init(.gba, &.{ 0, 0, 0, 0 });
    const b = &core.gba.bus;
    b.write32(0x0300000c, 42);
    b.write32(0x040000c8, 0x03000000);
    b.write32(0x040000cc, 0x040000a0);
    b.write32(0x040000d0, 0xb2000001);
    b.dma.requestFifo(b, 0x040000a4);
    try expect(b.dma.ready == 0);
    b.dma.requestFifo(b, 0x040000a0);
    for (0..5) |_| _ = try core.step();
    try expect(b.audio.fifo[0].write == 4 and b.audio.fifo[0].read == 0 and b.dma.ready == 0);
    b.write8(0x04000084, 0x80);
    b.write8(0x04000083, 3);
    b.write32(0x04000100, 0x0080ffff);
    b.tick(13);
    try expect(b.audio.fifo[0].sample == 42 and b.dma.ready != 0);
    try expect(core.pc() == 0x08000000);
}

test "MBC3 battery clock advances offline and rejects truncated saves" {
    const core = try std.testing.allocator.create(Core);
    defer std.testing.allocator.destroy(core);
    var rom: [32768]u8 = @splat(0);
    rom[0x147] = 0x10;
    rom[0x149] = 2;
    core.* = try .init(.gbc, &rom);
    core.gb.bus.rtc.regs = .{ 59, 59, 23, 255, 1 };
    core.gb.bus.sram[1] = 42;
    var data: [8192 + 48]u8 = undefined;
    try core.writeSave(&data, 100);
    core.* = try .init(.gbc, &rom);
    try std.testing.expectError(error.InvalidSaveSize, core.loadSave(data[0..8000], 101));
    try core.loadSave(&data, 101);
    try expect(core.gb.bus.sram[1] == 42);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0, 128 }, &core.gb.bus.rtc.regs);
}

test "audio clock stays synchronized across three video frames" {
    const core = try std.testing.allocator.create(Core);
    defer std.testing.allocator.destroy(core);
    var samples: [3000][2]i16 = undefined;
    var rom: [32768]u8 = @splat(0);
    rom[0x100] = 0x76;
    rom[0..4].* = .{ 0xfe, 0xff, 0xff, 0xea };
    for ([_]root.Model{ .gb, .gbc, .gba }) |model| {
        core.* = try .init(model, &rom);
        for (0..3) |_| _ = try core.runFrame();
        const frames = core.drainAudio(&samples);
        try expect(frames == 2410 or frames == 2411);
        try expect(core.drainAudio(&samples) == 0);
    }
}

test "ARM and Thumb dispatch VRAM RLE through the GBA bus" {
    const core = try std.testing.allocator.create(Core);
    defer std.testing.allocator.destroy(core);
    for ([_]bool{ false, true }) |thumb| {
        const rom = if (thumb) [4]u8{ 0x15, 0xdf, 0, 0 } else [4]u8{ 0, 0, 0x15, 0xef };
        core.* = try .init(.gba, &rom);
        const m = &core.gba;
        if (thumb) m.cpu.cpsr |= 0x20;
        m.cpu.r[0] = 0x02000000;
        m.cpu.r[1] = 0x06000000;
        m.bus.write32(0x02000000, 0x00000430);
        m.bus.write16(0x02000004, 0x5a81);
        _ = try core.step();
        try std.testing.expectEqual(0x5a5a5a5a, m.bus.read32(0x06000000));
        try expect(m.bus.read16(0x06000004) == 0);
    }
}

test "masked IRQ wakes HALT without taking the exception" {
    const core = try std.testing.allocator.create(Core);
    defer std.testing.allocator.destroy(core);
    for (0..2) |ime| {
        core.* = try .init(.gba, &.{ 1, 0, 0xa0, 0xe3 }); // mov r0, #1
        const bus = &core.gba.bus;
        if (ime == 1) core.gba.cpu.cpsr |= 0x80;
        bus.write8(0x04000208, @intCast(ime));
        bus.write32(0x04000100, 0x00c0ffff);
        var regs: [4]u32 = @splat(0);
        _ = try bus.swi(0x02, &regs);
        _ = try core.step();
        _ = try core.step();
        try expect(bus.halted);
        bus.write16(0x04000200, 8);
        const start = core.gba.cycles;
        while (core.gba.cycles - start < 7) {
            _ = try core.step();
            try expect(bus.halted);
        }
        try std.testing.expectEqual(7, core.gba.cycles - start);
        _ = try core.step();
        try expect(!bus.halted and core.gba.cpu.r[0] == 1);
        try expect(bus.read16(0x04000202) == 8);
    }
}

test "timer wakes HALT, dispatches IRQ and restores ARM and Thumb contexts" {
    const core = try std.testing.allocator.create(Core);
    defer std.testing.allocator.destroy(core);
    for ([_]u32{ 0x1f, 0x3f }) |mode| {
        core.* = try .init(.gba, &.{ 0, 0, 0, 0 });
        const cpu = &core.gba.cpu;
        const bus = &core.gba.bus;
        cpu.cpsr = 0xa0000000 | mode;
        if (mode == 0x3f) cpu.r[15] += 2;
        const before = cpu.*;
        bus.write32(0x03007ffc, 0x03000000);
        bus.write32(0x03000000, 0xe3a01008); // mov r1, #8
        bus.write32(0x03000004, 0xe5c01202); // strb r1, [r0, #0x202]
        bus.write32(0x03000008, 0xe12fff1e); // bx lr
        bus.write16(0x04000200, 8);
        bus.write16(0x04000208, 1);
        bus.write32(0x04000100, 0x00c0ff80);
        var regs: [4]u32 = @splat(0);
        _ = try bus.swi(0x02, &regs);
        try std.testing.expectEqual(128, try core.step());
        try std.testing.expectEqual(7, try core.step());
        try expect(bus.halted and cpu.r[15] == before.r[15]);
        _ = try core.step();
        try expect(!bus.halted and cpu.r[15] == 0x18 and cpu.cpsr & 0xff == 0x92);
        // Bound the handler without depending on the synthetic BIOS instruction count.
        for (0..16) |_| {
            if (cpu.cpsr & 31 != 0x12) break;
            _ = try core.step();
        }
        try expect(bus.read16(0x04000202) == 0);
        try expect(cpu.cpsr == before.cpsr);
        try std.testing.expectEqualSlices(u32, &before.r, &cpu.r);
    }
}

test "internal serial clock completes during HALT and raises IF bit seven" {
    const core = try std.testing.allocator.create(Core);
    defer std.testing.allocator.destroy(core);
    core.* = try .init(.gba, &.{ 0, 0, 0, 0 });
    const b = &core.gba.bus;
    b.write16(0x04000134, 0);
    b.write16(0x04000200, 0x80);
    b.write16(0x04000128, 0x4083);
    b.halted = true;
    try std.testing.expectEqual(68, try core.step());
    try expect(b.read16(0x04000202) == 0x80 and b.read8(0x0400012a) == 0xff);
    // SIO IRQ wake pays 7 propagation clocks plus the 22-clock HLE frame
    // (19 serial-frame clocks and the 3-clock pipeline tail).
    try std.testing.expectEqual(29, try core.step());
    _ = try core.step();
    try expect(!b.halted);
}

test "WAITCNT feeds CPU cycles into video and distinguishes data from fetch" {
    const core = try std.testing.allocator.create(Core);
    defer std.testing.allocator.destroy(core);
    const rom = [_]u8{ 0, 0, 0x91, 0xe5, 0, 0, 0xa0, 0xe1 }; // ldr r0,[r1]; nop
    for ([_]bool{ false, true }) |enabled| {
        core.* = try .init(.gba, &rom);
        const bus = &core.gba.bus;
        if (enabled) bus.write16(0x04000204, 0x4000);
        core.gba.cpu.r[1] = 0x02000000;
        try std.testing.expectEqual(15, try core.step());
        try std.testing.expectEqual(if (enabled) @as(u8, 1) else 8, try core.step());
        try expect(bus.dot == core.gba.cycles);
    }
    core.* = try .init(.gba, &.{ 0, 0x20, 0, 0x20 });
    core.gba.cpu.cpsr |= 0x20;
    core.gba.bus.write16(0x04000204, 0x8018);
    try expect(core.gba.bus.read16(0x04000204) == 0x18);
    try std.testing.expectEqual(3, try core.step());
    try std.testing.expectEqual(2, try core.step());
}

test "slow ROM block transfer drains excess cycles before fetching again" {
    const core = try std.testing.allocator.create(Core);
    defer std.testing.allocator.destroy(core);
    core.* = try .init(.gba, &.{ 0xff, 0x7f, 0x90, 0xe8 }); // ldmia r0, {r0-r14}
    core.gba.cpu.r[0] = 0x0c000000;
    core.gba.bus.write16(0x04000204, 0x0300);
    try std.testing.expectEqual(255, try core.step());
    try std.testing.expectEqual(24, try core.step());
    try expect(core.gba.cpu.r[15] == 0x08000004 and core.gba.bus.dot == 279);
}

test "GBA: ARM stores to DISPCNT and mode 3 VRAM" {
    var rom: [256]u8 = @splat(0);
    const program = [_]u32{
        0xe3a00301, // mov r0, #0x04000000
        0xe3a01b01, // mov r1, #0x400
        0xe2811003, // add r1, r1, #3
        0xe1c010b0, // strh r1, [r0]
        0xe3a00406, // mov r0, #0x06000000
        0xe3a0101f, // mov r1, #31
        0xe1c010b0,
        0xeafffffe,
    };
    for (program, 0..) |op, i| std.mem.writeInt(u32, rom[i * 4 ..][0..4], op, .little);
    const core = try std.testing.allocator.create(Core);
    defer std.testing.allocator.destroy(core);
    core.* = try .init(.gba, &rom);
    core.setKeys(0x201);
    try expect(core.gba.bus.read16(0x04000130) & 0x3ff == 0x1fe);
    for (1..4) |n| {
        const frame = try core.runFrame();
        try expect(frame.pixels[0] == 31 and frame.pixels[1] == 0);
        try expect(core.gba.cycles - n * 280896 < 20); // non-sequential ARM branch
    }
}

test "GBA RTC EEPROM 512 images upgrade to 8 KiB with the standard trailer" {
    const a = std.heap.page_allocator;
    const core = try a.create(Core);
    defer a.destroy(core);
    // Heap ROM + in-place init: Core.init's by-value return does not fit the
    // 1 MiB test-runner stack in Debug builds.
    const rom = try a.alloc(u8, 0x100);
    defer a.free(rom);
    @memset(rom, 0);
    rom[0x20..0x28].* = "SIIRTC_V".*;
    try core.initInto(.gba, rom, null);
    core.gba.bus.rtc.enabled = true;
    const image = try a.alloc(u8, 8192 + 16);
    defer a.free(image);
    const bad = try a.alloc(u8, 8192 + 16);
    defer a.free(bad);
    core.gba.bus.save.kind = .eeprom8k;
    @memset(core.gba.bus.save.bytes(), 0);
    core.gba.bus.save.bytes()[0] = 0x33;
    core.gba.bus.save.bytes()[8191] = 0x44;
    try core.setRtcTime(1_700_000_000);
    try core.writeSave(image, 1_700_000_000);
    core.gba.bus.save.kind = .eeprom512;
    core.gba.bus.rtc.clock = .{ 0, 1, 1, 6, 0, 0, 0 };
    core.gba.bus.rtc.status = 0;
    try core.loadSave(image, 1_700_003_600);
    try std.testing.expectEqual(Core.SaveKind.eeprom8k, core.gba.bus.save.kind);
    try expect(core.gba.bus.save.bytes().len == 8192);
    try expect(core.gba.bus.save.bytes()[0] == 0x33 and core.gba.bus.save.bytes()[8191] == 0x44);
    try std.testing.expectEqual([7]u8{ 23, 11, 14, 2, 23, 13, 20 }, core.gba.bus.rtc.clock);
    core.gba.bus.save.kind = .eeprom512;
    @memcpy(bad[0..image.len], image);
    bad[8192 + 2] = 0x32;
    try std.testing.expectError(error.InvalidRtc, core.loadSave(bad[0..image.len], 1_700_003_600));
    try expect(core.gba.bus.save.kind == .eeprom512 and core.gba.bus.save.bytes().len == 512);
}

fn putThumb(rom: []u8, offset: usize, opcode: u16) void {
    std.mem.writeInt(u16, rom[offset..][0..2], opcode, .little);
}

fn putArm(rom: []u8, offset: usize, opcode: u32) void {
    std.mem.writeInt(u32, rom[offset..][0..4], opcode, .little);
}

// Entry stub: ARM add r0, pc, #1; bx r0 -> Thumb code at 0x08000008.
fn putThumbEntry(rom: []u8) void {
    putArm(rom, 0x00, 0xE28F0001);
    putArm(rom, 0x04, 0xE12FFF10);
}

test "GBA idle-loop auto-detects a stable RAM polling loop and halts" {
    const a = std.testing.allocator;
    const core = try a.create(Core);
    defer a.destroy(core);
    var rom: [0x200]u8 = @splat(0);
    putThumbEntry(&rom);
    // Thumb: ldr r0, [pc, #8] -> r0 = 0x03000000 at 0x14
    // ldr r1, [r0]; cmp r1, #0; beq 0x0A; b 0x0A
    putThumb(&rom, 0x08, 0x4802);
    putThumb(&rom, 0x0A, 0x6801);
    putThumb(&rom, 0x0C, 0x2900);
    putThumb(&rom, 0x0E, 0xD0FC);
    putThumb(&rom, 0x10, 0xE7FB);
    std.mem.writeInt(u32, rom[0x14..][0..4], 0x03000000, .little);
    try core.initInto(.gba, &rom, null);
    _ = try core.runFrame();
    try std.testing.expectEqual(@as(u32, 0x0800000A), core.gba.bus.idle.loop_addr);
    try std.testing.expect(core.gba.bus.idle.halts > 0);
    try std.testing.expect(core.gba.bus.halted);
}

test "GBA explicit idleLoop override halts and survives reset" {
    const a = std.testing.allocator;
    const core = try a.create(Core);
    defer a.destroy(core);
    var rom: [0x200]u8 = @splat(0);
    putThumbEntry(&rom);
    putThumb(&rom, 0x08, 0xE7FE); // b .
    try core.initInto(.gba, &rom, null);
    core.setIdleLoop(0x08000008);
    _ = try core.runFrame();
    try std.testing.expectEqual(@as(u32, 0x08000008), core.gba.bus.idle.override_addr);
    try std.testing.expect(core.gba.bus.idle.halts > 0);
    try std.testing.expect(core.gba.bus.halted);
    try core.reset(a, 0);
    try std.testing.expectEqual(@as(u32, 0x08000008), core.gba.bus.idle.override_addr);
    try std.testing.expectEqual(@as(u32, 0x08000008), core.gba.bus.idle.loop_addr);
    try std.testing.expectEqual(@as(u64, 0), core.gba.bus.idle.halts);
    _ = try core.runFrame();
    try std.testing.expect(core.gba.bus.idle.halts > 0);
}

test "GBA idle parking wakes when DMA updates a polled IWRAM flag" {
    const a = std.testing.allocator;
    const core = try a.create(Core);
    defer a.destroy(core);
    var rom: [0x200]u8 = @splat(0);
    putThumbEntry(&rom);
    // Thumb: r0 = 0x03000000; loop while [r0] == 0; then store 0x5A at [r0+4].
    putThumb(&rom, 0x08, 0x4803); // ldr r0,[pc,#12] -> literal at 0x18
    putThumb(&rom, 0x0A, 0x6801); // ldr r1,[r0]
    putThumb(&rom, 0x0C, 0x2900); // cmp r1,#0
    putThumb(&rom, 0x0E, 0xD0FC); // beq 0x0A
    putThumb(&rom, 0x10, 0x225A); // movs r2,#0x5A
    putThumb(&rom, 0x12, 0x6042); // str r2,[r0,#4]
    putThumb(&rom, 0x14, 0xE7FE); // b .
    std.mem.writeInt(u32, rom[0x18..][0..4], 0x03000000, .little);
    // Source word for the VBlank-triggered DMA3 copy (DMA3 can read ROM).
    std.mem.writeInt(u32, rom[0x100..][0..4], 1, .little);
    try core.initInto(.gba, &rom, null);
    const b = &core.gba.bus;
    b.write32(0x040000d4, 0x08000100); // DMA3 source: ROM word 1
    b.write32(0x040000d8, 0x03000000); // destination: polled IWRAM flag
    b.write16(0x040000dc, 1);
    b.write16(0x040000de, 0x9400); // enable | VBlank trigger | 32-bit
    _ = try core.runFrame();
    try std.testing.expect(b.idle.halts > 0);
    try std.testing.expectEqual(@as(u32, 1), std.mem.readInt(u32, b.iwram[0..4], .little));
    try std.testing.expectEqual(@as(u8, 0x5A), b.iwram[4]);
}

test "GBA idle detection rejects unsafe IO polling and changing-register loops" {
    const a = std.testing.allocator;
    // Thumb IO read loop outside the polling whitelist: timer 0 counter.
    {
        const core = try a.create(Core);
        defer a.destroy(core);
        var rom: [0x200]u8 = @splat(0);
        putThumbEntry(&rom);
        putThumb(&rom, 0x08, 0x4802);
        putThumb(&rom, 0x0A, 0x8801);
        putThumb(&rom, 0x0C, 0xE7FD);
        std.mem.writeInt(u32, rom[0x14..][0..4], 0x04000100, .little);
        try core.initInto(.gba, &rom, null);
        _ = try core.runFrame();
        try std.testing.expectEqual(@as(u32, 0xffffffff), core.gba.bus.idle.loop_addr);
        try std.testing.expectEqual(@as(u64, 0), core.gba.bus.idle.halts);
        try std.testing.expect(!core.gba.bus.halted);
    }
    // Thumb register-changing loop: subs r0,#1; bne 0x08.
    {
        const core = try a.create(Core);
        defer a.destroy(core);
        var rom: [0x200]u8 = @splat(0);
        putThumbEntry(&rom);
        putThumb(&rom, 0x08, 0x3801);
        putThumb(&rom, 0x0A, 0xD1FD);
        try core.initInto(.gba, &rom, null);
        _ = try core.runFrame();
        try std.testing.expectEqual(@as(u32, 0xffffffff), core.gba.bus.idle.loop_addr);
        try std.testing.expectEqual(@as(u64, 0), core.gba.bus.idle.halts);
        try std.testing.expect(!core.gba.bus.halted);
    }
}

test "GBA idle-loop skips VCOUNT polling until VBlank and resumes" {
    const a = std.testing.allocator;
    const core = try a.create(Core);
    defer a.destroy(core);
    var rom: [0x200]u8 = @splat(0);
    putThumbEntry(&rom);
    // r0 = 0x04000006, r1 = 0x03000000; poll VCOUNT until > 0x9F, then store 0x5A.
    putThumb(&rom, 0x08, 0x4804); // ldr r0,[pc,#16] -> 0x1C
    putThumb(&rom, 0x0A, 0x4905); // ldr r1,[pc,#20] -> 0x20
    putThumb(&rom, 0x0C, 0x8802); // loop: ldrh r2,[r0]
    putThumb(&rom, 0x0E, 0x2A9F); // cmp r2,#0x9F
    putThumb(&rom, 0x10, 0xD801); // bhi 0x16
    putThumb(&rom, 0x12, 0xE7FB); // b 0x0C
    putThumb(&rom, 0x14, 0x46C0); // nop
    putThumb(&rom, 0x16, 0x235A); // movs r3,#0x5A
    putThumb(&rom, 0x18, 0x600B); // str r3,[r1]
    putThumb(&rom, 0x1A, 0xE7FE); // b .
    std.mem.writeInt(u32, rom[0x1C..][0..4], 0x04000006, .little);
    std.mem.writeInt(u32, rom[0x20..][0..4], 0x03000000, .little);
    try core.initInto(.gba, &rom, null);
    _ = try core.runFrame();
    try std.testing.expectEqual(@as(u32, 0x0800000C), core.gba.bus.idle.loop_addr);
    try std.testing.expect(core.gba.bus.idle.poll_vcount);
    try std.testing.expect(core.gba.bus.idle.halts > 0);
    try std.testing.expectEqual(@as(u8, 0x5A), core.gba.bus.iwram[0]);
}

test "GBA idle-loop skips KEYINPUT polling and wakes on setKeys" {
    const a = std.testing.allocator;
    const core = try a.create(Core);
    defer a.destroy(core);
    var rom: [0x200]u8 = @splat(0);
    putThumbEntry(&rom);
    // Wait until KEYINPUT low byte != 0xFF (A pressed), then store 0x5A.
    putThumb(&rom, 0x08, 0x4804); // ldr r0,[pc,#16] -> 0x1C
    putThumb(&rom, 0x0A, 0x4905); // ldr r1,[pc,#20] -> 0x20
    putThumb(&rom, 0x0C, 0x7802); // loop: ldrb r2,[r0]
    putThumb(&rom, 0x0E, 0x2AFF); // cmp r2,#0xFF
    putThumb(&rom, 0x10, 0xD0FC); // beq 0x0C
    putThumb(&rom, 0x12, 0x235A); // movs r3,#0x5A
    putThumb(&rom, 0x14, 0x600B); // str r3,[r1]
    putThumb(&rom, 0x16, 0xE7FE); // b .
    putThumb(&rom, 0x18, 0x46C0); // nop
    std.mem.writeInt(u32, rom[0x1C..][0..4], 0x04000130, .little);
    std.mem.writeInt(u32, rom[0x20..][0..4], 0x03000000, .little);
    try core.initInto(.gba, &rom, null);
    _ = try core.runFrame();
    try std.testing.expectEqual(@as(u32, 0x0800000C), core.gba.bus.idle.loop_addr);
    try std.testing.expect(core.gba.bus.idle.poll_keypad);
    try std.testing.expect(core.gba.bus.idle.halts > 0);
    try std.testing.expectEqual(@as(u8, 0), core.gba.bus.iwram[0]);
    core.setKeys(1);
    try std.testing.expect(!core.gba.bus.halted);
    _ = try core.runFrame();
    try std.testing.expectEqual(@as(u8, 0x5A), core.gba.bus.iwram[0]);
}

test "GBA snapshot restores VCOUNT idle-park wake state" {
    const a = std.testing.allocator;
    const core = try a.create(Core);
    defer a.destroy(core);
    var rom: [0x200]u8 = @splat(0);
    putThumbEntry(&rom);
    // r0 = 0x04000006, r1 = 0x03000000; poll VCOUNT until > 0x9F, then store 0x5A.
    putThumb(&rom, 0x08, 0x4804); // ldr r0,[pc,#16] -> 0x1C
    putThumb(&rom, 0x0A, 0x4905); // ldr r1,[pc,#20] -> 0x20
    putThumb(&rom, 0x0C, 0x8802); // loop: ldrh r2,[r0]
    putThumb(&rom, 0x0E, 0x2A9F); // cmp r2,#0x9F
    putThumb(&rom, 0x10, 0xD801); // bhi 0x16
    putThumb(&rom, 0x12, 0xE7FB); // b 0x0C
    putThumb(&rom, 0x14, 0x46C0); // nop
    putThumb(&rom, 0x16, 0x235A); // movs r3,#0x5A
    putThumb(&rom, 0x18, 0x600B); // str r3,[r1]
    putThumb(&rom, 0x1A, 0xE7FE); // b .
    std.mem.writeInt(u32, rom[0x1C..][0..4], 0x04000006, .little);
    std.mem.writeInt(u32, rom[0x20..][0..4], 0x03000000, .little);
    try core.initInto(.gba, &rom, null);
    // Tiny runUntil slices enter the idle loop but stop before a scanline
    // boundary can wake the park, leaving the CPU halted in place.
    const g = &core.gba;
    var guard: usize = 0;
    while (!g.bus.idle.waiting and guard < 5000) : (guard += 1) {
        try g.bus.runUntil(&g.cpu, &g.cycles, 1);
    }
    const parked = &core.gba.bus;
    try std.testing.expect(parked.idle.waiting and parked.halted);
    try std.testing.expect(parked.idle.poll_vcount and !parked.idle.poll_keypad);
    try std.testing.expectEqual(@as(u32, 0x0800000C), parked.idle.loop_addr);
    try std.testing.expectEqual(@as(u8, 0), parked.iwram[0]);
    const snapshot = try core.saveState(a);
    defer a.free(snapshot);

    const restored = try a.create(Core);
    defer a.destroy(restored);
    restored.* = try .init(.gba, &rom);
    try restored.loadState(a, snapshot);
    const rb = &restored.gba.bus;
    try std.testing.expect(rb.idle.waiting and rb.halted);
    try std.testing.expect(rb.idle.poll_vcount and !rb.idle.poll_keypad);
    try std.testing.expectEqual(@as(u32, 0x0800000C), rb.idle.loop_addr);
    try std.testing.expectEqual(@as(u8, 0), rb.iwram[0]);
    // The restored park resumes on the same scanline wake and ends the frame.
    _ = try core.runFrame();
    _ = try restored.runFrame();
    try std.testing.expectEqual(@as(u8, 0x5A), parked.iwram[0]);
    try std.testing.expectEqual(@as(u8, 0x5A), rb.iwram[0]);
}

test "GBA snapshot restores KEYINPUT idle-park wake state and wakes on setKeys" {
    const a = std.testing.allocator;
    const core = try a.create(Core);
    defer a.destroy(core);
    var rom: [0x200]u8 = @splat(0);
    putThumbEntry(&rom);
    // Wait until KEYINPUT low byte != 0xFF (A pressed), then store 0x5A.
    putThumb(&rom, 0x08, 0x4804); // ldr r0,[pc,#16] -> 0x1C
    putThumb(&rom, 0x0A, 0x4905); // ldr r1,[pc,#20] -> 0x20
    putThumb(&rom, 0x0C, 0x7802); // loop: ldrb r2,[r0]
    putThumb(&rom, 0x0E, 0x2AFF); // cmp r2,#0xFF
    putThumb(&rom, 0x10, 0xD0FC); // beq 0x0C
    putThumb(&rom, 0x12, 0x235A); // movs r3,#0x5A
    putThumb(&rom, 0x14, 0x600B); // str r3,[r1]
    putThumb(&rom, 0x16, 0xE7FE); // b .
    putThumb(&rom, 0x18, 0x46C0); // nop
    std.mem.writeInt(u32, rom[0x1C..][0..4], 0x04000130, .little);
    std.mem.writeInt(u32, rom[0x20..][0..4], 0x03000000, .little);
    try core.initInto(.gba, &rom, null);
    // Scanline wakes never release a KEYINPUT poll, so the frame ends parked.
    _ = try core.runFrame();
    const parked = &core.gba.bus;
    try std.testing.expect(parked.idle.waiting and parked.halted);
    try std.testing.expect(parked.idle.poll_keypad and !parked.idle.poll_vcount);
    try std.testing.expectEqual(@as(u32, 0x0800000C), parked.idle.loop_addr);
    try std.testing.expectEqual(@as(u8, 0), parked.iwram[0]);
    const snapshot = try core.saveState(a);
    defer a.free(snapshot);

    const restored = try a.create(Core);
    defer a.destroy(restored);
    restored.* = try .init(.gba, &rom);
    try restored.loadState(a, snapshot);
    const rb = &restored.gba.bus;
    try std.testing.expect(rb.idle.waiting and rb.halted);
    try std.testing.expect(rb.idle.poll_keypad and !rb.idle.poll_vcount);
    try std.testing.expectEqual(@as(u32, 0x0800000C), rb.idle.loop_addr);
    core.setKeys(1);
    restored.setKeys(1);
    try std.testing.expect(!parked.halted and !parked.idle.waiting);
    try std.testing.expect(!rb.halted and !rb.idle.waiting);
    _ = try core.runFrame();
    _ = try restored.runFrame();
    try std.testing.expectEqual(@as(u8, 0x5A), parked.iwram[0]);
    try std.testing.expectEqual(@as(u8, 0x5A), rb.iwram[0]);
}

test "GBA idle-loop HALT wakes on a timer IRQ and resumes the loop" {
    const a = std.testing.allocator;
    const core = try a.create(Core);
    defer a.destroy(core);
    var rom: [0x10]u8 = @splat(0);
    std.mem.writeInt(u32, rom[0..4], 0xEAFFFFFE, .little); // b .
    try core.initInto(.gba, &rom, null);
    const bus = &core.gba.bus;
    bus.write32(0x03007ffc, 0x03000000); // HLE IRQ handler pointer
    bus.write32(0x03000000, 0xE3A00404); // mov r0,#0x04000000
    bus.write32(0x03000004, 0xE3A01008); // mov r1,#8
    bus.write32(0x03000008, 0xE5C01202); // strb r1,[r0,#0x202] (ack timer IRQ)
    bus.write32(0x0300000c, 0xE3A02402); // mov r2,#0x02000000
    bus.write32(0x03000010, 0xE3A0305A); // mov r3,#0x5a
    bus.write32(0x03000014, 0xE5823000); // str r3,[r2]
    bus.write32(0x03000018, 0xE12FFF1E); // bx lr
    bus.write16(0x04000200, 8); // IE: timer 0
    bus.write16(0x04000208, 1); // IME
    bus.write32(0x04000100, 0x00c0fc00); // timer 0 reload, enable, IRQ
    core.setIdleLoop(0x08000000);
    try std.testing.expectEqual(@as(u8, 0), bus.ewram[0]);
    _ = try core.runFrame();
    try std.testing.expectEqual(@as(u8, 0x5a), bus.ewram[0]);
    try std.testing.expect(bus.idle.halts >= 2);
}

noinline fn gbHeaderCrc32(rom: []const u8) u32 {
    return std.hash.Crc32.hash(rom[0x100..0x150]);
}

test "GB auto model and per-title override INI select the model and apply the palette" {
    const a = std.testing.allocator;
    // Synthetic 32 KiB SGB cart: SGB title bytes plus a plain ROM header.
    var rom: [0x8000]u8 = @splat(0);
    @memcpy(rom[0x134..][0..7], "MIYUSGB");
    rom[0x146] = 0x03; // SGB functions flag
    rom[0x14b] = 0x33; // old licensee: SGB title
    rom[0x147] = 0x00; // plain ROM
    // Header auto-detect sees SGB; `model = auto` falls through to it.
    try std.testing.expectEqual(root.Model.sgb, root.autoModelForRom(&rom));
    var auto_buf: [256]u8 = undefined;
    const auto_text = try std.fmt.bufPrint(&auto_buf, "[gb.override.{x:0>8}]\nmodel = auto\n", .{gbHeaderCrc32(&rom)});
    var auto_config = try root.Config.parse(a, auto_text);
    defer auto_config.deinit();
    const auto_choice = auto_config.gbModelOverride(&rom);
    try std.testing.expectEqual(@as(?root.Model, root.Model.auto), auto_choice);
    const auto_effective: root.Model = if (auto_choice) |m| (if (m == .auto) root.autoModelForRom(&rom) else m) else root.autoModelForRom(&rom);
    try std.testing.expectEqual(root.Model.sgb, auto_effective);
    const auto_core = try a.create(root.Core);
    defer a.destroy(auto_core);
    auto_core.* = undefined;
    try auto_core.initInto(auto_effective, &rom, null);
    try std.testing.expect(auto_core.* == .gb);
    try std.testing.expect(auto_core.gb.bus.video.sgb.enabled and !auto_core.gb.bus.sgb2);

    // Per-title section: DMG model, custom palette, and an informational MBC request.
    var config_buf: [512]u8 = undefined;
    const config_text = try std.fmt.bufPrint(&config_buf, "[gb.override.{x:0>8}]\nmodel = DMG\npal[0] = 0x1F1F1F\npal[4] = 0xFF0000\nmbc = 5\n", .{gbHeaderCrc32(&rom)});
    var config = try root.Config.parse(a, config_text);
    defer config.deinit();
    const configured = config.gbModelOverride(&rom);
    try std.testing.expectEqual(@as(?root.Model, root.Model.gb), configured);
    const effective: root.Model = configured orelse root.autoModelForRom(&rom);
    try std.testing.expectEqual(root.Model.gb, effective);
    const core = try a.create(root.Core);
    defer a.destroy(core);
    core.* = undefined;
    try core.initInto(effective, &rom, null);
    try std.testing.expect(core.* == .gb);
    try std.testing.expect(!core.gb.bus.cgb_hw and !core.gb.bus.video.cgb and !core.gb.bus.video.sgb.enabled);
    try std.testing.expect(core.gb.bus.mapper == .plain);
    const applied = try config.applyGb(core);
    try std.testing.expect(applied.matched);
    try std.testing.expectEqual(@as(?root.Model, root.Model.gb), applied.model);
    try std.testing.expect(applied.palette_applied);
    try std.testing.expectEqual(@as(?Core.GbMbc, .mbc5), applied.mbc);
    try std.testing.expectEqual(@as(?Core.GbMbc, .mbc5), config.gbMbcOverride(&rom));
    // pal[0] = 0x1F1F1F -> 0x0C63 fills BG + OBJ0 + OBJ1; pal[4] = 0xFF0000
    // -> 0x001F fills OBJ0/1 only; unset slots keep the default DMG grays.
    const expected = [12]u16{ 0x0C63, 0x56B5, 0x294A, 0x0000, 0x001F, 0x56B5, 0x294A, 0x0000, 0x001F, 0x56B5, 0x294A, 0x0000 };
    try std.testing.expectEqualSlices(u16, &expected, &core.gb.bus.video.dmg_palette);
    // `applyGb` never applies `mbc`: the caller resolves it before construction,
    // so a core built without it keeps the plain header mapper.
    try std.testing.expect(core.gb.bus.mapper == .plain);
    // A later host palette (CLI --palette) wins over the config palette.
    const grayscale = root.dmgPaletteByName("Grayscale").?;
    try core.setDmgPalette(grayscale);
    const grey: [12]u16 = grayscale ++ grayscale ++ grayscale;
    try std.testing.expectEqualSlices(u16, &grey, &core.gb.bus.video.dmg_palette);

    // An explicit model wins over the override: forced GBC stays CGB even
    // though the section says DMG; applyGb reports the mismatch without error.
    const forced = try a.create(root.Core);
    defer a.destroy(forced);
    forced.* = undefined;
    try forced.initInto(.gbc, &rom, null);
    try std.testing.expect(forced.gb.bus.cgb_hw and forced.gb.bus.video.cgb and forced.gb.cpu.cgb_mode);
    const mismatch = try config.applyGb(forced);
    try std.testing.expect(mismatch.matched and mismatch.palette_applied);
    try std.testing.expectEqual(@as(?root.Model, root.Model.gb), mismatch.model);
    try std.testing.expect(forced.gb.bus.cgb_hw and forced.gb.bus.video.cgb and forced.gb.cpu.cgb_mode);
}

test "GB forced MBC1 override uses standard MBC1, RAM enable and survives reset" {
    const a = std.testing.allocator;
    // 1 MiB image repeating the multicart logo: header detection picks MBC1M,
    // but the forced override must build standard MBC1 (5-bit ROM bank reg,
    // not MBC1M's 4-bit multicart mask).
    const rom = try a.alloc(u8, 0x100000);
    defer a.free(rom);
    @memset(rom, 0);
    @memcpy(rom[0x134..][0..8], "MIYUMBC1");
    rom[0x147] = 0x01; // MBC1 header
    rom[0x149] = 0x03; // 32 KiB cart RAM
    const logo = "\xce\xedff\xcc\x0d\x00\x0b\x03s\x00\x83\x00\x0c\x00\x0d\x00\x08\x11\x1f\x88\x89\x00\x0e\xdc\xccn\xe6\xdd\xdd\xd9\x99\xbb\xbbgcn\x0e\xec\xcc\xdd\xdc\x99\x9f\xbb\xb93>";
    @memcpy(rom[0x40000 + 0x104 ..][0..48], logo);
    @memcpy(rom[0x80000 + 0x104 ..][0..48], logo);
    for (0..64) |bank| rom[bank * 0x4000] = @intCast(bank);
    const core = try a.create(Core);
    defer a.destroy(core);
    core.* = undefined;
    // Baseline: no override -> multicart heuristic wins; reset re-detects from header.
    try core.initInto(.gb, rom, null);
    try expect(core.gb.bus.mapper == .mbc1m);
    try core.reset(a, 1_700_000_000);
    try expect(core.gb.bus.mapper == .mbc1m);
    // Forced standard MBC1, applied at construction.
    try core.initIntoWithMbc(.gb, rom, null, .mbc1);
    const b = &core.gb.bus;
    try expect(b.mapper == .mbc1);
    try expect(!b.ram_enabled);
    try std.testing.expectEqual(@as(usize, 0x8000), b.ram_size);
    try std.testing.expectEqual(@as(u8, 1), b.read(0x4000)); // default bank 1
    b.write(0x2000, 0x10); // bank 16: 5-bit MBC1, masked to 0 by MBC1M
    try std.testing.expectEqual(@as(u8, 16), b.read(0x4000));
    // Cart RAM stays off until the 0x0A enable write.
    try std.testing.expectEqual(@as(u8, 0xff), b.read(0xa000));
    b.write(0xa000, 0x42);
    try std.testing.expectEqual(@as(u8, 0xff), b.read(0xa000));
    b.write(0x0000, 0x0a);
    try expect(b.ram_enabled);
    b.write(0xa000, 0x42);
    try std.testing.expectEqual(@as(u8, 0x42), b.read(0xa000));
    // Reset rebuilds forced MBC1 (no header re-detect), keeping RAM.
    try core.reset(a, 1_700_000_000);
    try expect(core.gb.bus.mapper == .mbc1);
    try expect(!core.gb.bus.ram_enabled);
    core.gb.bus.write(0x0000, 0x0a);
    try std.testing.expectEqual(@as(u8, 0x42), core.gb.bus.read(0xa000));
}

test "GB mbc entry points honor explicit mapper priority and reject GBA overrides" {
    const a = std.testing.allocator;
    var rom: [0x8000]u8 = @splat(0);
    rom[0x149] = 0x03;
    rom[0x4000] = 0x22;
    const core = try a.create(Core);
    defer a.destroy(core);
    core.* = undefined;
    // Explicit unlicensed mapper (CLI `--mapper`) beats config `mbc`.
    try core.initIntoWithMbc(.gb, &rom, .wisdom_tree, .mbc1);
    try expect(core.gb.bus.mapper == .unlicensed);
    try expect(core.gb.bus.unlicensed.kind == .wisdom_tree);
    // Reset preserves it too.
    try core.reset(a, 1_700_000_000);
    try expect(core.gb.bus.mapper == .unlicensed);
    try expect(core.gb.bus.unlicensed.kind == .wisdom_tree);
    // No config `mbc` → behaves as before.
    try core.initIntoWithMbc(.gb, &rom, .sintax, null);
    try expect(core.gb.bus.mapper == .unlicensed);
    try expect(core.gb.bus.unlicensed.kind == .sintax);
    // `initWithMbc` returns a Core with the forced mapper.
    core.* = try Core.initWithMbc(.gb, &rom, null, .mbc2);
    try expect(core.gb.bus.mapper == .mbc2);
    try std.testing.expectEqual(@as(usize, 256), core.gb.bus.ram_size);
    // `bootIntoWithMbc` resolves firmware as before, keeps forced mapper; unlicensed still wins.
    var fw: [256]u8 = @splat(0);
    try Core.bootIntoWithMbc(core, .gb, &rom, &fw, null, .mbc5);
    try expect(core.gb.bus.mapper == .mbc5);
    try expect(core.gb.bus.boot != null);
    try Core.bootIntoWithMbc(core, .gb, &rom, &fw, .wisdom_tree, .mbc1);
    try expect(core.gb.bus.mapper == .unlicensed);
    try expect(core.gb.bus.unlicensed.kind == .wisdom_tree);
    // GBA keeps old path: overrides rejected.
    var gba_rom: [0x200]u8 = @splat(0);
    try core.initIntoWithMbc(.gba, &gba_rom, null, null);
    try expect(core.* == .gba);
    try std.testing.expectError(error.InvalidMapper, core.initIntoWithMbc(.gba, &gba_rom, null, .mbc1));
    try std.testing.expectError(error.InvalidMapper, Core.initWithMbc(.gba, &gba_rom, null, .mbc1));
    var gba_fw: [0x4000]u8 = @splat(0);
    try std.testing.expectError(error.InvalidMapper, Core.bootIntoWithMbc(core, .gba, &gba_rom, &gba_fw, null, .mbc1));
}

test "GB forced MBC5 rumble override latches motor and selects 9-bit ROM banks" {
    const a = std.testing.allocator;
    var rom: [0x8000]u8 = @splat(0);
    rom[0x149] = 0x03;
    rom[0x0000] = 0x11;
    rom[0x4000] = 0x22;
    const core = try a.create(Core);
    defer a.destroy(core);
    core.* = undefined;
    // 0x105: MBC5 with a rumble motor even though the plain header advertises
    // neither a mapper nor rumble.
    try core.initIntoWithMbc(.gb, &rom, null, .mbc5_rumble);
    const rb = &core.gb.bus;
    try expect(rb.mapper == .mbc5_rumble);
    try std.testing.expectEqual(@as(u8, 0x22), rb.read(0x4000));
    rb.write(0x2000, 0x00);
    try std.testing.expectEqual(@as(u8, 0x11), rb.read(0x4000));
    rb.write(0x2000, 0x01);
    try std.testing.expectEqual(@as(u8, 0x22), rb.read(0x4000));
    try expect(!core.rumble());
    rb.write(0x4000, 0x08);
    try expect(core.rumble());
    try std.testing.expectEqual(@as(u8, 0), rb.ram_bank); // rumble boards mask RAM bank to 3 bits
    rb.write(0x4000, 0x00);
    try expect(!core.rumble());
    // Forced plain MBC5 does not add a motor to a non-rumble header.
    try core.initIntoWithMbc(.gb, &rom, null, .mbc5);
    try expect(core.gb.bus.mapper == .mbc5);
    core.gb.bus.write(0x4000, 0x08);
    try expect(!core.rumble());
    // 9-bit ROM bank selection on a 4 MiB + 16 KiB image.
    const big = try a.alloc(u8, 0x404000);
    defer a.free(big);
    @memset(big, 0);
    big[0x149] = 0x03;
    big[0x100 * 0x4000] = 0xab;
    big[0x100 * 0x4000 + 1] = 0xcd;
    try core.initIntoWithMbc(.gb, big, null, .mbc5);
    const b = &core.gb.bus;
    try expect(b.mapper == .mbc5);
    try std.testing.expectEqual(@as(u8, 0), b.read(0x4000)); // default bank 1 has zeroes
    b.write(0x2000, 0x00);
    b.write(0x3000, 0x01); // bit 8 set -> bank 0x100
    try std.testing.expectEqual(@as(u8, 0xab), b.read(0x4000));
    try std.testing.expectEqual(@as(u8, 0xcd), b.read(0x4001));
    b.write(0x3000, 0x00);
    b.write(0x2000, 0x00);
    try std.testing.expectEqual(@as(u8, 0), b.read(0x4000)); // bank 0, not 0x100
}

test "GB forced mbc override applies per-mapper RAM sizes, clocks and devices" {
    const a = std.testing.allocator;
    var rom: [0x8000]u8 = @splat(0);
    @memcpy(rom[0x134..][0..12], "MIYUMBCSIZES");
    rom[0x149] = 0x03; // 32 KiB RAM in the header
    const core = try a.create(Core);
    defer a.destroy(core);
    core.* = undefined;
    const Mapper = @TypeOf(core.gb.bus.mapper);
    const cases = [_]struct { mbc: Core.GbMbc, mapper: Mapper, ram: usize, clock: usize, flash: usize = 0 }{
        .{ .mbc = .none, .mapper = .plain, .ram = 0x8000, .clock = 0 },
        .{ .mbc = .mbc1, .mapper = .mbc1, .ram = 0x8000, .clock = 0 },
        .{ .mbc = .mbc2, .mapper = .mbc2, .ram = 256, .clock = 0 },
        .{ .mbc = .mbc3, .mapper = .mbc3, .ram = 0x8000, .clock = 0 },
        .{ .mbc = .mbc5, .mapper = .mbc5, .ram = 0x8000, .clock = 0 },
        .{ .mbc = .mbc6, .mapper = .mbc6, .ram = 0x8000, .clock = 0, .flash = 0x100000 },
        .{ .mbc = .mbc7, .mapper = .mbc7, .ram = 256, .clock = 0 },
        .{ .mbc = .mbc3_rtc, .mapper = .mbc3_rtc, .ram = 0x8000, .clock = 48 },
        .{ .mbc = .mbc5_rumble, .mapper = .mbc5_rumble, .ram = 0x8000, .clock = 0 },
        .{ .mbc = .camera, .mapper = .camera, .ram = 0x8000, .clock = 0 },
        .{ .mbc = .tama5, .mapper = .tama5, .ram = 32, .clock = 40 },
        .{ .mbc = .huc3, .mapper = .huc3, .ram = 0x8000, .clock = 136 },
        .{ .mbc = .m161, .mapper = .m161, .ram = 0, .clock = 0 },
        .{ .mbc = .mmm01, .mapper = .mmm01, .ram = 0x8000, .clock = 0 },
    };
    for (cases) |case| {
        try core.initIntoWithMbc(.gb, &rom, null, case.mbc);
        const b = &core.gb.bus;
        try expect(b.mapper == case.mapper);
        try std.testing.expectEqual(case.ram, b.ram_size);
        try std.testing.expectEqual(case.clock, b.clockSize());
        try std.testing.expectEqual(case.flash, b.flashSize());
        try std.testing.expectEqual(case.ram + case.clock + case.flash, core.saveSize());
        try std.testing.expectEqual(case.mapper == .plain, b.ram_enabled);
    }
    // MBC3 without RTC on a plain header has no clock; forced MBC3_RTC adds the
    // 48-byte trailer and exposes the RTC registers.
    try core.initIntoWithMbc(.gb, &rom, null, .mbc3);
    try expect(!core.gb.bus.hasClock());
    try core.initIntoWithMbc(.gb, &rom, null, .mbc3_rtc);
    const rtc_bus = &core.gb.bus;
    try expect(rtc_bus.hasClock());
    try std.testing.expectEqual(@as(usize, 48), rtc_bus.clockSize());
    rtc_bus.write(0x0000, 0x0a);
    rtc_bus.write(0x4000, 0x08);
    rtc_bus.write(0xa000, 0x1b);
    try std.testing.expectEqual(@as(u8, 0x1b), rtc_bus.read(0xa000));
    rtc_bus.write(0x6000, 0x00);
    rtc_bus.write(0x6000, 0x01);
    try std.testing.expectEqual(@as(u8, 0x1b), rtc_bus.read(0xa000));
    const save = try a.alloc(u8, core.saveSize());
    defer a.free(save);
    try core.writeSave(save, 1_700_000_000);
    try std.testing.expectEqual(@as(u32, 0x1b), std.mem.readInt(u32, save[0x8000..0x8004], .little));
    try std.testing.expectEqual(@as(u64, 1_700_000_000), std.mem.readInt(u64, save[0x8028..0x8030], .little));
    // MBC2: 256-byte packed nibble RAM (512 cells), disabled until 0x0A;
    // the addressed nibble is returned in the low bits with 0xF0 set.
    try core.initIntoWithMbc(.gb, &rom, null, .mbc2);
    const m2 = &core.gb.bus;
    try std.testing.expectEqual(@as(usize, 0x100), m2.ram_size);
    try std.testing.expectEqual(@as(u8, 0xff), m2.read(0xa000));
    m2.write(0x0000, 0x0a);
    m2.write(0xa000, 0x12);
    try std.testing.expectEqual(@as(u8, 0xf2), m2.read(0xa000));
    m2.write(0xa001, 0x34);
    try std.testing.expectEqual(@as(u8, 0x42), m2.sram[0]);
    try std.testing.expectEqual(@as(u8, 0xf4), m2.read(0xa001));
    try std.testing.expectEqual(@as(u8, 0xf2), m2.read(0xa200)); // 512-cell mirror
    try std.testing.expectEqual(@as(u8, 0xf4), m2.read(0xa201));
    // 256 packed bytes; legacy 512-byte Miyu images are repacked on load.
    const m2save = try a.alloc(u8, core.saveSize());
    defer a.free(m2save);
    try std.testing.expectEqual(@as(usize, 256), m2save.len);
    try core.writeSave(m2save, 1_700_000_000);
    try std.testing.expectEqual(@as(u8, 0x42), m2save[0]);
    var legacy: [512]u8 = @splat(0xf0);
    legacy[0] = 0xf2;
    legacy[1] = 0xf4;
    try core.loadSave(&legacy, 1_700_000_000);
    try std.testing.expectEqual(@as(u8, 0x42), m2.sram[0]);
    try std.testing.expectEqual(@as(u8, 0xf2), m2.read(0xa000));
    try std.testing.expectEqual(@as(u8, 0xf4), m2.read(0xa001));
    // MBC7: 256-byte EEPROM with tilt latch and the committed Core.setTilt API.
    try core.initIntoWithMbc(.gb, &rom, null, .mbc7);
    core.setTilt(0x8271, 0x8123);
    const m7 = &core.gb.bus;
    try std.testing.expect(m7.mbc7.has_tilt and m7.mbc7.tilt_x == 0x8271 and m7.mbc7.tilt_y == 0x8123);
    try std.testing.expectEqual(@as(u8, 0xff), m7.read(0xa020));
    m7.write(0x0000, 0x1a); // low nibble 0xa alone does not enable access
    m7.write(0x4000, 0x40);
    try std.testing.expectEqual(@as(u8, 0xff), m7.read(0xa020));
    m7.write(0x0000, 0x0a);
    m7.write(0x4000, 0xc0); // bit 6 alone is not the 0x40 latch
    try std.testing.expectEqual(@as(u8, 0xff), m7.read(0xa020));
    m7.write(0x4000, 0x40);
    m7.write(0xa000, 0x55);
    m7.write(0xa010, 0xaa);
    // Live tilt values, refreshed after the latch, and B000-BFFF mirroring.
    try std.testing.expectEqual(@as(u8, 0x71), m7.read(0xa020));
    try std.testing.expectEqual(@as(u8, 0x82), m7.read(0xa030));
    try std.testing.expectEqual(@as(u8, 0x23), m7.read(0xa040));
    try std.testing.expectEqual(@as(u8, 0x81), m7.read(0xa050));
    try std.testing.expectEqual(@as(u8, 0x71), m7.read(0xb020));
    try std.testing.expectEqual(@as(u8, 0x82), m7.read(0xb030));
    core.setTilt(0x8000, 0x81d0);
    try std.testing.expectEqual(@as(u8, 0x00), m7.read(0xa020));
    try std.testing.expectEqual(@as(u8, 0x80), m7.read(0xa030));
    try std.testing.expectEqual(@as(u8, 0xd0), m7.read(0xa040));
    try std.testing.expectEqual(@as(u8, 0x81), m7.read(0xa050));
    // Host tilt input survives a reset.
    try core.reset(a, 1_700_000_000);
    try std.testing.expect(core.gb.bus.mbc7.has_tilt and core.gb.bus.mbc7.tilt_x == 0x8000);
    // Camera: header-sized RAM (rom header code 3 -> 8 KiB) and register/capture path through the committed
    // Core.setCameraImage API.
    try core.initIntoWithMbc(.gb, &rom, null, .camera);
    const cam = &core.gb.bus;
    try std.testing.expectEqual(@as(usize, 0x8000), cam.ram_size);
    var image: root.CameraImage = @splat(@splat(255));
    image[0][0] = 0;
    image[0][1] = 80;
    image[0][2] = 160;
    try core.setCameraImage(image);
    cam.write(0x4000, 0x10);
    cam.write(0xa002, 1);
    for (0..48) |i| cam.write(0xa006 + @as(u16, @intCast(i)), ([_]u8{ 64, 128, 192 })[i % 3]);
    cam.write(0xa000, 3);
    try std.testing.expectEqual(@as(u8, 2), cam.read(0xa000));
    cam.write(0x4000, 0);
    cam.write(0, 10);
    try std.testing.expectEqual(@as(u8, 0xa0), cam.read(0xa100));
    try std.testing.expectEqual(@as(u8, 0xc0), cam.read(0xa101));
}

test "GB forced unlicensed mbc values select matching board families" {
    const a = std.testing.allocator;
    var rom: [0x8000]u8 = @splat(0);
    rom[0x149] = 0x03;
    const core = try a.create(Core);
    defer a.destroy(core);
    core.* = undefined;
    const cases = [_]struct { mbc: Core.GbMbc, kind: unlicensed.Kind, ram: usize }{
        .{ .mbc = .wisdom_tree, .kind = .wisdom_tree, .ram = 0 },
        .{ .mbc = .pkjd, .kind = .pkjd, .ram = 0x8000 },
        .{ .mbc = .nt_old1, .kind = .nt_old1, .ram = 0x8000 },
        .{ .mbc = .nt_old2, .kind = .nt_old2, .ram = 0x8000 },
        .{ .mbc = .nt_new, .kind = .nt_new, .ram = 0x8000 },
        .{ .mbc = .bbd, .kind = .bbd, .ram = 0x8000 },
        .{ .mbc = .hitek, .kind = .hitek, .ram = 0x8000 },
        .{ .mbc = .li_cheng, .kind = .li_cheng, .ram = 0x8000 },
        .{ .mbc = .ggb81, .kind = .ggb81, .ram = 0x8000 },
        .{ .mbc = .sachen_mmc1, .kind = .sachen_mmc1, .ram = 0 },
        .{ .mbc = .sachen_mmc2, .kind = .sachen_mmc2, .ram = 0 },
        .{ .mbc = .sintax, .kind = .sintax, .ram = 0x8000 },
    };
    for (cases) |case| {
        try core.initIntoWithMbc(.gb, &rom, null, case.mbc);
        const b = &core.gb.bus;
        try expect(b.mapper == .unlicensed);
        try expect(b.unlicensed.kind == case.kind);
        try std.testing.expectEqual(case.ram, b.ram_size);
        try expect(!b.ram_enabled);
    }
}

test "GBA reset frees transients allocated during execution" {
    var rom: [0x200]u8 = @splat(0);
    rom[0] = 0xfe;
    rom[1] = 0xe7; // Thumb: b $
    var core = try Core.init(.gba, &rom);
    defer core.deinit();
    core.gba.cpu.cpsr = 0x20;
    core.gba.cpu.r[15] = 0x08000000;
    var cycles: u64 = 0;
    try core.gba.bus.runUntil(&core.gba.cpu, &cycles, 120);
    try expect(core.gba.bus.block_cache != null);
    try expect(core.gba.bus.agb_print.ensureAllocated());
    try core.reset(std.testing.allocator, 0);
    try expect(core.gba.bus.block_cache == null);
    try expect(core.gba.bus.agb_print.buffer == null);
}

test "GB reset preserves the host HuC3 IR input line" {
    const a = std.testing.allocator;
    var rom: [0x8000]u8 = @splat(0);
    const core = try a.create(Core);
    defer a.destroy(core);
    core.* = undefined;
    try core.initIntoWithMbc(.gb, &rom, null, .huc3);
    core.setHuc3IrInput(true);
    try core.reset(a, 0);
    try expect(core.gb.bus.clock_mapper.ir_input);
}
