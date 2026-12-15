// SPDX-License-Identifier: MPL-2.0
//! Cartridge device tests: MBC7 motion registers, GB Printer transfers and the
//! solar sensor input lanes.
const std = @import("std");
const Core = @import("../core.zig").Core;

test "MBC7 register enables and tilt latch" {
    const a = std.testing.allocator;
    const core = try a.create(Core);
    defer a.destroy(core);
    var rom: [32768]u8 = @splat(0);
    rom[0x147] = 0x22;
    core.* = try .init(.gbc, &rom);
    const b = &core.gb.bus;
    try std.testing.expectEqual(256, core.saveSize());
    b.write(0, 10);
    try std.testing.expectEqual(0xff, b.read(0xa020));
    b.write(0x4000, 0x40);
    b.mbc7.tilt_x = 0x8271;
    b.write(0xa000, 0x55);
    b.write(0xa010, 0xaa);
    try std.testing.expectEqual(0x71, b.read(0xa020));
    try std.testing.expectEqual(0x82, b.read(0xa030));
}

test "printer receives serial bytes only after transfer completion" {
    const a = std.testing.allocator;
    const core = try a.create(Core);
    defer a.destroy(core);
    const rom: [32768]u8 = @splat(0);
    core.* = try .init(.gb, &rom);
    const b = &core.gb.bus;
    b.printer.enabled = true;
    b.write(0xff01, 0x88);
    b.write(0xff02, 0x81);
    try std.testing.expect(b.printer.phase == .sync);
    for (0..32) |_| b.tick(128);
    try std.testing.expect(b.printer.phase == .magic and b.read(0xff0f) & 8 != 0);
}

test "solar sensor drives only input pins" {
    const a = std.testing.allocator;
    const core = try a.create(Core);
    defer a.destroy(core);
    core.* = try .init(.gba, &.{ 0, 0, 0, 0 });
    const b = &core.gba.bus;
    b.gpio.solar = true;
    b.gpio.setSolarLevel(1);
    b.write16(0x080000c8, 1);
    b.write16(0x080000c6, 7);
    b.write16(0x080000c4, 2);
    try std.testing.expectEqual(2, b.read16(0x080000c4));
    b.write16(0x080000c4, 1);
    try std.testing.expectEqual(9, b.read16(0x080000c4));
}

test "reset keeps host-provided GB camera image, printer and MBC7 readings" {
    const a = std.testing.allocator;
    const core = try a.create(Core);
    defer a.destroy(core);
    var rom: [32768]u8 = @splat(0);
    rom[0x147] = 0x22;
    core.* = try .init(.gbc, &rom);
    const image: @import("../cartridge/camera.zig").Image = @splat(@splat(0));
    core.gb.bus.camera.image = image;
    core.gb.bus.printer.enabled = true;
    core.gb.bus.mbc7.tilt_x = 0x8271;
    core.gb.bus.mbc7.tilt_y = 0x8123;
    try core.reset(a, 1_700_000_000);
    try std.testing.expect(core.gb.bus.camera.image != null);
    try std.testing.expect(core.gb.bus.printer.enabled);
    try std.testing.expectEqual(0x8271, core.gb.bus.mbc7.tilt_x);
    try std.testing.expectEqual(0x8123, core.gb.bus.mbc7.tilt_y);
}
