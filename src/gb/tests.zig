// SPDX-License-Identifier: MPL-2.0
//! GB bus regression tests: timer, serial, DMA/HDMA, RTC, post-boot I/O,
//! KEY1/STOP, cartridge mappers and cartridge RAM behaviour.
//!
//! The facade keeps only mapping, I/O dispatch, stepping and ticking, so these
//! behaviour tests live beside the gb package modules. gb.zig references this
//! file from its test block so both test-core and the full test run include it.
const std = @import("std");
const expect = std.testing.expect;
const GB = @import("../gb.zig");
const init = GB.init;
const initWithMapper = GB.initWithMapper;
const Timed = GB.Timed;
const typeHasRam = GB.typeHasRam;
const Cpu = @import("../cpu/sm83.zig");
const maps = @import("../cartridge/mappers.zig");

test "MBC1M decodes four bank lines after checking all five for zero" {
    const rom = try std.testing.allocator.alloc(u8, 0x100000);
    defer std.testing.allocator.free(rom);
    @memset(rom, 0);
    rom[0x147] = 1;
    for (0..64) |i| rom[i * 0x4000] = @intCast(i);
    for ([_]usize{ 0x40104, 0xc0104 }) |off| @memcpy(rom[off..][0..4], "\xce\xed\x66\x66");
    var bus = try init(rom, false);
    try expect(bus.mapper == .mbc1m);
    bus.write(0x4000, 2);
    bus.write(0x2000, 0x10);
    try expect(bus.read(0) == 0 and bus.read(0x4000) == 32);
    bus.write(0x6000, 1);
    bus.write(0x2000, 0);
    try expect(bus.read(0) == 32 and bus.read(0x4000) == 33);
}

test "MMM01 boots the last pair and locks the game base" {
    var rom: [0x20000]u8 = @splat(0);
    rom[0x147] = 0x0d;
    rom[0x149] = 3;
    for (0..8) |i| rom[i * 0x4000] = @intCast(i);
    var bus = try init(&rom, false);
    try expect(bus.read(0) == 6 and bus.read(0x4000) == 7);
    bus.write(0x2000, 2);
    bus.write(0, 0x40);
    bus.write(0x2000, 3);
    try expect(bus.read(0) == 2 and bus.read(0x4000) == 5);
    bus.write(0, 10);
    bus.write(0x4000, 2);
    bus.write(0xa000, 7);
    try expect(bus.sram[0x4000] == 7);
}

test "MBC6 switches independent ROM, flash and SRAM windows" {
    var rom: [0x10000]u8 = @splat(0);
    rom[0x147] = 0x20;
    rom[0x149] = 3;
    for (0..8) |i| rom[i * 0x2000] = @intCast(i);
    var bus = try init(&rom, false);
    try expect(bus.read(0x4000) == 2 and bus.read(0x6000) == 3);
    bus.write(0x2000, 6);
    bus.write(0x3000, 5);
    bus.write(0x3800, 8);
    try expect(bus.read(0x4000) == 6 and bus.read(0x6000) == 255);
    try expect(bus.ram_size + bus.flashSize() == 0x108000);
    const flash = try std.testing.allocator.create([maps.flash_size]u8);
    defer std.testing.allocator.destroy(flash);
    bus.flash = flash;
    flash[5 * 0x2000] = 77;
    try expect(bus.read(0x6000) == 77);
    bus.write(0x3800, 0);
    try expect(bus.read(0x6000) == 5);
    bus.write(0x400, 7);
    bus.write(0x800, 4);
    bus.write(0, 10);
    bus.write(0xafff, 9);
    bus.write(0xbfff, 3);
    bus.write(0x400, 4);
    bus.write(0x800, 7);
    try expect(bus.read(0xafff) == 3 and bus.read(0xbfff) == 9);
    bus.write(0, 0);
    try expect(bus.read(0xafff) == 255);
}

test "unlicensed override takes precedence over a plain header" {
    var rom: [0x10000]u8 = @splat(0);
    rom[0x8000] = 3;
    rom[0xc000] = 5;
    var bus = try initWithMapper(&rom, false, .wisdom_tree);
    bus.write(1, 0);
    try expect(bus.read(0) == 3 and bus.read(0x4000) == 5);
}

test "clock mapper battery suffixes round trip through the bus" {
    var rom: [0x8000]u8 = @splat(0);
    for ([_]u8{ 0xfd, 0xfe, 0x10 }, [_]usize{ 40, 136, 20 }) |kind, size| {
        rom[0x147] = kind;
        var bus = try init(&rom, false);
        try expect(bus.hasClock() and bus.clockSize() == size);
        var buffer: [136]u8 = undefined;
        bus.tick(4);
        bus.writeClock(buffer[0..size], 1);
        try bus.loadClock(buffer[0..size], 2);
        try std.testing.expectError(error.InvalidClock, bus.loadClock(buffer[0 .. size - 1], 2));
    }
}

test "KEY1 switches only through STOP and splits timer and LCD clocks" {
    var rom: [0x8000]u8 = @splat(0);
    rom[0x100] = 0x10;
    rom[0x103] = 0x10;
    var bus = try init(&rom, true);
    var cpu = Cpu.init(true);
    bus.write(0xff4d, 0x81);
    try expect(bus.read(0xff4d) == 0x7f);
    try expect(try bus.step(&cpu) == 4 and cpu.pc == 0x102);
    try expect(bus.read(0xff4d) == 0xfe and bus.timer.divider == 0);
    for (0..2050) |_| _ = try bus.step(&cpu);
    const dot = bus.video.dot;
    try expect(try bus.step(&cpu) == 2 and bus.timer.divider == 4 and bus.video.dot == dot + 2);
    bus.write(0xff4d, 1);
    try expect(try bus.step(&cpu) == 2 and bus.read(0xff4d) == 0x7e);
}

test "STOP freezes the divider and wakes on selected joypad edge without IE" {
    var rom: [0x8000]u8 = @splat(0);
    rom[0x100] = 0x10;
    var bus = try init(&rom, false);
    var cpu = Cpu.init(false);
    _ = try bus.step(&cpu);
    _ = try bus.step(&cpu);
    try expect(bus.stopped and cpu.pc == 0x102 and bus.timer.divider == 0);
    bus.setKeys(1);
    _ = try bus.step(&cpu);
    try expect(cpu.pc == 0x103);
}

test "GDMA holds CPU for 32 dots at either speed and wraps VRAM" {
    const rom: [0x8000]u8 = @splat(0);
    for (0..2) |shift| {
        var bus = try init(&rom, true);
        var cpu = Cpu.init(true);
        bus.io[0x4d] = @intCast(128 * shift);
        bus.write(0xc010, 42);
        bus.write(0xff51, 0xc0);
        bus.write(0xff52, 0x00);
        bus.write(0xff53, 0xff);
        bus.write(0xff54, 0xff);
        bus.write(0xff55, 1);
        var dots: u16 = 0;
        while (bus.read(0xff55) != 255) dots += try bus.step(&cpu);
        try expect(dots == 64 and bus.video.vram[0][0] == 42 and cpu.pc == 0x100);
    }
}

test "HBlank DMA waits for transfer completion and cancels between blocks" {
    const rom: [0x8000]u8 = @splat(0);
    var bus = try init(&rom, true);
    bus.write(0xc000, 42);
    bus.write(0xff51, 0xc0);
    bus.write(0xff52, 0x00);
    bus.write(0xff53, 0x00);
    bus.write(0xff54, 0x00);
    bus.write(0xff55, 0x81);
    bus.tick(253);
    try expect(bus.dma.left == 16 and bus.video.vram[0][0] == 0);
    bus.tick(31);
    try expect(bus.dma.left == 0 and bus.video.vram[0][0] == 42);
    bus.write(0xff55, 0);
    try expect(bus.read(0xff55) == 0x80);
}

test "OAM DMA starts on the LDH write cycle and leaves CGB cartridge bus free" {
    var rom: [0x8000]u8 = @splat(0);
    rom[0x100] = 0xe0;
    rom[0x101] = 0x46;
    var bus = try init(&rom, true);
    var cpu = Cpu.init(true);
    cpu.a = 0xc0;
    bus.write(0xc000, 42);
    try expect(try bus.step(&cpu) == 12);
    bus.tick(4);
    try expect(bus.read(0xc000) == 42);
    bus.tick(4);
    try expect(bus.read(0xc000) == 255 and bus.read(0x100) == 0xe0);
    try expect(bus.video.oam[0] == 42);
    for (0..3) |_| bus.tick(212);
    try expect(bus.read(0xc000) == 255);
    bus.tick(4);
    try expect(bus.read(0xc000) == 42);
}

test "DMA restart keeps the old page on the bus until takeover" {
    const rom: [0x8000]u8 = @splat(0);
    var bus = try init(&rom, false);
    bus.write(0xff40, 0);
    bus.write(0xc001, 23);
    bus.write(0x8000, 42);
    bus.write(0xff46, 0xc0);
    bus.tick(8);
    bus.write(0xff46, 0x80);
    bus.tick(4);
    try expect(bus.video.oam[1] == 23 and bus.read(0xfe01) == 255);
    try expect(bus.read(0xc001) == 255 and bus.read(0x8000) == 42);
    bus.tick(4);
    try expect(bus.video.oam[0] == 42 and bus.read(0xfe00) == 255);
    try expect(bus.read(0xc001) == 23 and bus.read(0x8000) == 255);
}

test "DMG post-boot divider and sound registers" {
    const rom: [0x8000]u8 = @splat(0);
    var bus = try init(&rom, false);
    try expect(bus.read(0xff11) == 0xbf and bus.read(0xff12) == 0xf3 and bus.read(0xff26) == 0xf1);
    bus.tick(55);
    try expect(bus.read(0xff04) == 0xab);
    bus.tick(1);
    try expect(bus.read(0xff04) == 0xac);
}

test "serial completion follows the internal clock phase" {
    const rom: [0x8000]u8 = @splat(0);
    var bus = try init(&rom, true);
    bus.timer.divider = 7;
    bus.write(0xff02, 0x83);
    bus.tick(116);
    try expect(bus.io[15] & 8 == 0 and bus.io[2] & 0x80 != 0);
    bus.tick(1);
    try expect(bus.io[15] & 8 != 0 and bus.io[2] & 0x80 == 0 and bus.io[1] == 0xff);
}

test "TAC enable samples the falling edge in the write cycle" {
    const rom: [0x8000]u8 = @splat(0);
    var bus = try init(&rom, false);
    var timed: Timed = .{ .irq_bus = &bus };
    bus.timer.divider = 12;
    timed.write(0xff07, 5);
    try expect(bus.timer.divider == 16 and bus.io[5] == 1 and timed.elapsed == 4);
}

test "TIMA writes cancel pending reload but only TMA drives the reload cycle" {
    const rom: [0x8000]u8 = @splat(0);
    var bus = try init(&rom, false);
    bus.write(0xff04, 0);
    bus.write(0xff07, 5);
    bus.write(0xff05, 255);
    bus.tick(16);
    bus.write(0xff05, 255);
    bus.tick(4);
    try expect(bus.io[5] == 255 and bus.io[15] & 4 == 0);
    bus.tick(16);
    bus.write(0xff05, 12);
    try expect(bus.io[5] == 0 and bus.io[15] & 4 != 0);
    bus.write(0xff06, 23);
    try expect(bus.io[5] == 23);
    bus.tick(4);
    bus.write(0xff05, 12);
    try expect(bus.io[5] == 12);
}

test "MBC30 selects eight RAM banks and the upper half of ROM" {
    const rom = try std.testing.allocator.alloc(u8, 0x400000);
    defer std.testing.allocator.free(rom);
    @memset(rom, 0);
    rom[0x147] = 0x10;
    rom[0x149] = 5;
    rom[0x200000] = 42;
    var b = try init(rom, true);
    b.write(0x2000, 128);
    try expect(b.read(0x4000) == 42);
    b.write(0, 10);
    b.write(0x4000, 7);
    b.write(0xa000, 0x77);
    b.write(0x4000, 3);
    try expect(b.read(0xa000) == 0xff);
    b.write(0x4000, 7);
    try expect(b.read(0xa000) == 0x77);
}

test "HuC1 IR port and MBC5 motor do not alias cartridge RAM" {
    var rom: [32768]u8 = @splat(0);
    rom[0x147] = 0xff;
    rom[0x149] = 3;
    var b = try init(&rom, false);
    b.write(0, 10);
    b.write(0xa000, 42);
    b.write(0, 14);
    b.write(0xa000, 1);
    try expect(b.ir_output and b.read(0xa000) == 0xc0);
    b.ir_input = true;
    try expect(b.read(0xa000) == 0xc1);
    b.write(0, 0);
    try expect(b.read(0xa000) == 42);
    rom[0x147] = 0x1e;
    b = try init(&rom, true);
    b.write(0x4000, 11);
    try expect(b.rumble and b.ram_bank == 3);
    b.write(0x4000, 3);
    try expect(!b.rumble and b.ram_bank == 3);
}

test "camera capture converts luminance to tile planes without overwriting the album" {
    var rom: [32768]u8 = @splat(0);
    rom[0x147] = 0xfc;
    var b = try init(&rom, false);
    b.camera.image = @splat(@splat(255));
    b.camera.image.?[0][0] = 0;
    b.camera.image.?[0][1] = 80;
    b.camera.image.?[0][2] = 160;
    b.write(0x4000, 0x10);
    b.write(0xa002, 1);
    for (0..48) |i| b.write(0xa006 + @as(u16, @intCast(i)), ([_]u8{ 64, 128, 192 })[i % 3]);
    b.write(0xa000, 3);
    try expect(b.read(0xa000) == 2);
    b.write(0x4000, 0);
    b.write(0, 10);
    try expect(b.read(0xa100) == 0xa0 and b.read(0xa101) == 0xc0);
    try expect(b.read(0xa0ff) == 255 and b.read(0xaf00) == 255);
}

test "timer reload and keypad falling edge" {
    const rom: [0x8000]u8 = @splat(0);
    var bus = try init(&rom, false);
    bus.write(0xff04, 0);
    bus.write(0xff05, 255);
    bus.write(0xff06, 42);
    bus.write(0xff07, 5);
    bus.tick(16);
    try expect(bus.read(0xff05) == 0 and bus.read(0xff0f) & 4 == 0);
    bus.tick(4);
    try expect(bus.read(0xff05) == 42 and bus.read(0xff0f) & 4 != 0);
    bus.write(0xff00, 0x20);
    bus.setKeys(1);
    try expect(bus.read(0xff0f) & 16 == 0);
    bus.write(0xff00, 0x10);
    try expect(bus.read(0xff00) == 0xde and bus.read(0xff0f) & 16 != 0);
}

test "MBC1 bank mapping, RAM gating and CGB echo" {
    var rom: [0x10000]u8 = @splat(0);
    rom[0x147] = 3;
    rom[0x149] = 3;
    rom[0x8000] = 42;
    var bus = try init(&rom, true);
    bus.write(0x2000, 2);
    try expect(bus.read(0x4000) == 42);
    bus.write(0, 10);
    bus.write(0xa000, 7);
    bus.write(0x4000, 1);
    bus.write(0x6000, 1);
    bus.write(0xa000, 8);
    bus.write(0x6000, 0);
    try expect(bus.read(0xa000) == 7);
    bus.write(0, 0);
    try expect(bus.read(0xa000) == 0xff);
    bus.write(0xff70, 3);
    bus.write(0xd000, 12);
    try expect(bus.read(0xf000) == 12);
    bus.write(0xff70, 0);
    try expect(bus.read(0xf000) == 0);
}

test "DMA bypasses CPU video locks" {
    const rom: [0x8000]u8 = @splat(0);
    var bus = try init(&rom, true);
    bus.write(0xc000, 42);
    bus.write(0xff46, 0xc0);
    bus.tick(8);
    try expect(bus.video.oam[0] == 42);
    bus.tick(88);
    bus.write(0xff4f, 1);
    bus.write(0xff51, 0xc0);
    bus.write(0xff52, 0x00);
    bus.write(0xff53, 0x00);
    bus.write(0xff54, 0x00);
    bus.write(0xff55, 0);
    bus.tick(32);
    try expect(bus.video.vram[1][0] == 42 and bus.read(0xff55) == 255);
}

test "CGB post-boot IO, DIV, HRAM and sound state" {
    const rom: [0x8000]u8 = @splat(0);
    var bus = try init(&rom, true);
    try expect(bus.read(0xff04) == 0x2f);
    try expect(bus.read(0xff00) == 0xff and bus.read(0xff02) == 0x7e);
    try expect(bus.read(0xff0f) == 0xe1);
    try expect(bus.read(0xff11) == 0xbf and bus.read(0xff12) == 0xf3 and bus.read(0xff26) == 0xf1);
    try expect(bus.read(0xff51) == 0xff and bus.read(0xff54) == 0xff and bus.read(0xff55) == 0xff);
    try expect(bus.read(0xff68) == 0xc0 and bus.read(0xff6a) == 0x40 and bus.read(0xff70) == 0xf9);
    try expect(bus.read(0xff56) == 0x3e and bus.read(0xff6c) == 0xfe);
    try expect(bus.read(0xff72) == 0 and bus.read(0xff73) == 0 and bus.read(0xff75) == 0x8f);
    try expect(bus.io[0x80] == 0xce and bus.io[0x86] == 0x00 and bus.io[0xfe] == 0x00);
}

test "HDMA address masks, readback, VRAM source rejection and LCD-off block" {
    const rom: [0x8000]u8 = @splat(0);
    var bus = try init(&rom, true);
    for (0..16) |i| bus.write(0xc000 + @as(u16, @intCast(i)), @intCast(i + 1));
    bus.write(0xff51, 0xc0);
    bus.write(0xff52, 0x0f);
    bus.write(0xff53, 0x68);
    bus.write(0xff54, 0x0f);
    try expect(bus.read(0xff51) == 0xc0 and bus.read(0xff52) == 0x0f);
    try expect(bus.read(0xff53) == 0x68 and bus.read(0xff54) == 0x0f);
    // A source inside VRAM is rejected and HDMA5 reads back with bit 7 set.
    bus.write(0xff51, 0x80);
    bus.write(0xff55, 0x00);
    try expect(bus.read(0xff55) == 0x80 and bus.dma.left == 0 and !bus.dma.on);
    // Restore the WRAM source and turn the LCD off. HBlank mode started while
    // mode reads 0 transfers exactly one block, then waits for HBlank.
    bus.write(0xff51, 0xc0);
    bus.write(0xff40, 0x11);
    bus.write(0xff55, 0x83);
    try expect(bus.dma.on and bus.dma.left == 16);
    bus.tick(32);
    try expect(bus.dma.left == 0 and !bus.dma.on and bus.dma.hblank);
    try expect(bus.read(0xff55) == 0x02);
    try expect(bus.read(0xff51) == 0xc0 and bus.read(0xff52) == 0x10);
    try expect(bus.read(0xff53) == 0x88 and bus.read(0xff54) == 0x10);
    for (0..16) |i| try expect(bus.video.vram[0][0x800 + i] == i + 1);
    try expect(bus.video.vram[0][0x810] == 0);
    // Cancelling reloads the block count from the written low bits.
    bus.write(0xff55, 0x00);
    try expect(bus.read(0xff55) == 0x80 and !bus.dma.hblank);
    for (0..3) |_| bus.tick(200);
    try expect(bus.video.vram[0][0x810] == 0);
}

test "MBC3 RTC latch releases on a zero write" {
    var rom: [0x8000]u8 = @splat(0);
    rom[0x147] = 0x10;
    var bus = try init(&rom, false);
    bus.write(0x0000, 0x0a);
    bus.write(0x4000, 8);
    bus.write(0xa000, 5);
    bus.write(0x6000, 0);
    bus.write(0x6000, 1);
    try expect(bus.rtc.latched and bus.read(0xa000) == 5);
    bus.rtc.cycles = 4194300;
    bus.tick(4);
    try expect(bus.rtc.regs[0] == 6 and bus.read(0xa000) == 5);
    bus.write(0x6000, 0);
    try expect(!bus.rtc.latched and bus.read(0xa000) == 6);
}

test "RAM-capable cartridge type with zero RAM size keeps an 8 KiB bank" {
    var rom: [0x8000]u8 = @splat(0);
    rom[0x147] = 0x02;
    var bus = try init(&rom, false);
    try expect(bus.ram_size == 0x2000);
    bus.write(0x0000, 0x0a);
    bus.write(0xa000, 0x5a);
    try expect(bus.read(0xa000) == 0x5a);
    try expect(typeHasRam(0x0a) and typeHasRam(0x0b) and typeHasRam(0x12) and typeHasRam(0x1e));
    try expect(!typeHasRam(0x00) and !typeHasRam(0x01) and !typeHasRam(0x19));
    rom[0x147] = 0x00;
    bus = try init(&rom, false);
    try expect(bus.ram_size == 0);
}
