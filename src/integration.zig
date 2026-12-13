// SPDX-License-Identifier: MPL-2.0

const std = @import("std");
const Core = @import("root.zig").Core;
const expect = std.testing.expect;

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

test "masked IRQ wakes HALT without taking the exception" {
    const core = try std.testing.allocator.create(Core);
    defer std.testing.allocator.destroy(core);
    for (0..2) |ime| {
        core.* = try .init(.gba, &.{ 1, 0, 0xa0, 0xe3 }); // mov r0, #1
        const bus = &core.gba.bus;
        if (ime == 1) core.gba.cpu.cpsr |= 0x80;
        bus.write8(0x04000208, @intCast(ime));
        bus.write32(0x04000100, 0x00c0ffff);
        bus.write8(0x04000301, 0);
        _ = try core.step();
        _ = try core.step();
        try expect(bus.halted);
        bus.write16(0x04000200, 8);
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
        bus.write8(0x04000301, 0);
        for (0..128) |_| _ = try core.step();
        try expect(bus.halted and cpu.r[15] == before.r[15]);
        _ = try core.step();
        try expect(!bus.halted and cpu.r[15] == 0x18 and cpu.cpsr & 0xff == 0x92);
        for (0..9) |_| _ = try core.step();
        try expect(bus.read16(0x04000202) == 0);
        try expect(cpu.cpsr == before.cpsr);
        try std.testing.expectEqualSlices(u32, &before.r, &cpu.r);
    }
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
        try expect(core.gba.cycles - n * 280896 < 3);
    }
}
