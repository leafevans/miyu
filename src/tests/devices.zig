// SPDX-License-Identifier: MPL-2.0
//! Cartridge device tests: MBC7 motion registers, GB Printer transfers and the
//! solar sensor input lanes.
const std = @import("std");
const Core = @import("../core.zig").Core;
const CameraImage = @import("../cartridge/camera.zig").Image;

test "MBC7 register enables and tilt latch" {
    const a = std.testing.allocator;
    const core = try a.create(Core);
    defer a.destroy(core);
    var rom: [32768]u8 = @splat(0);
    rom[0x147] = 0x22;
    core.* = try .init(.gbc, &rom);
    const b = &core.gb.bus;
    try std.testing.expectEqual(256, core.saveSize());
    b.write(0, 0x1a); // low nibble only: not the exact 0x0a latch
    b.write(0x4000, 0x40);
    try std.testing.expectEqual(0xff, b.read(0xa020));
    b.write(0, 10);
    b.write(0x4000, 0xc0); // bit 6 alone: not the exact 0x40 latch
    try std.testing.expectEqual(0xff, b.read(0xa020));
    b.write(0x4000, 0x40);
    // No host reading attached: fallback low 0xff, high 0x07.
    try std.testing.expectEqual(0xff, b.read(0xa020));
    try std.testing.expectEqual(0x07, b.read(0xa030));
    // Tilt reads are live (no latch required), then follow later host changes.
    core.setTilt(0x8271, 0x8123);
    try std.testing.expectEqual(0x71, b.read(0xa020));
    try std.testing.expectEqual(0x82, b.read(0xa030));
    b.write(0xa000, 0x57); // masked arm accepted
    b.write(0xa010, 0xab); // masked latch reaches 0xab and clears
    try std.testing.expectEqual(0, b.mbc7.latch);
    core.setTilt(0x8000, 0x81d0);
    try std.testing.expectEqual(0x00, b.read(0xa020));
    try std.testing.expectEqual(0x80, b.read(0xa030));
    try std.testing.expectEqual(0x00, b.read(0xb020)); // B000 mirrors A000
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
    const image: CameraImage = @splat(@splat(0));
    core.gb.bus.camera.image = image;
    core.gb.bus.printer.enabled = true;
    core.setTilt(0x8271, 0x8123);
    try core.reset(a, 1_700_000_000);
    try std.testing.expect(core.gb.bus.camera.image != null);
    try std.testing.expect(core.gb.bus.printer.enabled);
    try std.testing.expect(core.gb.bus.mbc7.has_tilt);
    try std.testing.expectEqual(0x8271, core.gb.bus.mbc7.tilt_x);
    try std.testing.expectEqual(0x8123, core.gb.bus.mbc7.tilt_y);
}

fn printerSend(p: anytype, cmd: u8, compressed: u8, data: []const u8, corrupt: bool) !u8 {
    var sum: u16 = @intFromBool(corrupt);
    _ = p.transfer(0x88);
    _ = p.transfer(0x33);
    for ([_]u8{ cmd, compressed, @truncate(data.len), @truncate(data.len >> 8) }) |v| {
        sum +%= v;
        _ = p.transfer(v);
    }
    for (data) |v| {
        sum +%= v;
        _ = p.transfer(v);
    }
    _ = p.transfer(@truncate(sum));
    _ = p.transfer(@truncate(sum >> 8));
    try std.testing.expectEqual(0x81, p.transfer(0));
    return p.transfer(0);
}

test "Core camera image API captures luminance and rejects GBA" {
    const a = std.testing.allocator;
    const core = try a.create(Core);
    defer a.destroy(core);
    var rom: [32768]u8 = @splat(0);
    rom[0x147] = 0xfc;
    try core.initInto(.gb, &rom, null);
    var image: CameraImage = @splat(@splat(255));
    image[0][0] = 0;
    image[0][1] = 80;
    image[0][2] = 160;
    try core.setCameraImage(image);
    try std.testing.expect(core.gb.bus.camera.image != null);
    const b = &core.gb.bus;
    b.write(0x4000, 0x10);
    b.write(0xa002, 1);
    for (0..48) |i| b.write(0xa006 + @as(u16, @intCast(i)), ([_]u8{ 64, 128, 192 })[i % 3]);
    b.write(0xa000, 3);
    try std.testing.expectEqual(@as(u8, 2), b.read(0xa000));
    b.write(0x4000, 0);
    b.write(0, 10);
    try std.testing.expectEqual(@as(u8, 0xa0), b.read(0xa100));
    try std.testing.expectEqual(@as(u8, 0xc0), b.read(0xa101));
    try core.setCameraImage(null);
    try std.testing.expect(core.gb.bus.camera.image == null);
    try core.initInto(.gba, &.{ 0, 0, 0, 0 }, null);
    try std.testing.expectError(error.InvalidModel, core.setCameraImage(null));
}

test "Core MBC7 tilt API feeds raw accelerometer values into latch" {
    const a = std.testing.allocator;
    const core = try a.create(Core);
    defer a.destroy(core);
    var rom: [32768]u8 = @splat(0);
    rom[0x147] = 0x22;
    try core.initInto(.gbc, &rom, null);
    core.setTilt(0x8271, 0x8123);
    const b = &core.gb.bus;
    try std.testing.expectEqual(@as(u16, 0x8271), b.mbc7.tilt_x);
    try std.testing.expectEqual(@as(u16, 0x8123), b.mbc7.tilt_y);
    b.write(0, 10);
    b.write(0x4000, 0x40);
    b.write(0xa000, 0x55);
    b.write(0xa010, 0xaa);
    try std.testing.expectEqual(@as(u8, 0x71), b.read(0xa020));
    try std.testing.expectEqual(@as(u8, 0x82), b.read(0xa030));
    try std.testing.expectEqual(@as(u8, 0x23), b.read(0xa040));
    try std.testing.expectEqual(@as(u8, 0x81), b.read(0xa050));
}

test "Core printer API enables, counts pages and exposes printed pixels" {
    const a = std.testing.allocator;
    const core = try a.create(Core);
    defer a.destroy(core);
    const rom: [32768]u8 = @splat(0);
    try core.initInto(.gb, &rom, null);
    try std.testing.expect(!core.printerEnabled());
    try std.testing.expectEqual(@as(u32, 0), core.printerPages());
    try std.testing.expectEqual(@as(?u2, 0), core.printerPixel(0, 0));
    try core.setPrinterEnabled(true);
    try std.testing.expect(core.printerEnabled());
    const p = &core.gb.bus.printer;
    try std.testing.expectEqual(0, try printerSend(p, 1, 0, &.{}, false));
    try std.testing.expectEqual(1, try printerSend(p, 4, 0, &.{ 1, 2 }, true));
    try std.testing.expectEqual(0x10, try printerSend(p, 4, 1, &.{ 0x80, 3, 1 }, false));
    const strip = [_]u8{ 1, 0x80, 0x40, 0xff, 0, 0xff, 0, 0xff, 0, 0xff, 0, 0xf8, 0 };
    try std.testing.expectEqual(8, try printerSend(p, 4, 1, &strip, false));
    try std.testing.expectEqual(6, try printerSend(p, 2, 0, &.{ 1, 0, 0xe4, 0x40 }, false));
    try std.testing.expectEqual(@as(u32, 1), core.printerPages());
    try std.testing.expectEqual(@as(?u2, 1), core.printerPixel(0, 0));
    try std.testing.expectEqual(@as(?u2, 2), core.printerPixel(1, 0));
    try std.testing.expectEqual(@as(?u2, 0), core.printerPixel(200, 0));
    try core.initInto(.gba, &.{ 0, 0, 0, 0 }, null);
    try std.testing.expectError(error.InvalidModel, core.setPrinterEnabled(true));
    try std.testing.expect(!core.printerEnabled());
    try std.testing.expectEqual(@as(u32, 0), core.printerPages());
    try std.testing.expectEqual(@as(?u2, null), core.printerPixel(0, 0));
}
