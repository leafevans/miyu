// SPDX-License-Identifier: MPL-2.0
//! GB bus regression tests: timer, serial, DMA/HDMA, RTC, post-boot I/O,
//! KEY1/STOP, cart mappers and cart RAM behaviour.
//!
//! Sits beside the gb package modules (referenced from gb.zig's test block) so
//! both test-core and the full test run pick it up.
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
    // A bare four-byte logo prefix is not a valid header: stay standard MBC1.
    try expect((try init(rom, false)).mapper == .mbc1);
    const logo = "\xce\xedff\xcc\x0d\x00\x0b\x03s\x00\x83\x00\x0c\x00\x0d\x00\x08\x11\x1f\x88\x89\x00\x0e\xdc\xccn\xe6\xdd\xdd\xd9\x99\xbb\xbbgcn\x0e\xec\xcc\xdd\xdc\x99\x9f\xbb\xb93>";
    for ([_]usize{ 0x40000, 0xc0000 }) |base| @memcpy(rom[base + 0x104 ..][0..48], logo);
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
    for ([_]u8{ 0xfd, 0xfe, 0x10 }, [_]usize{ 40, 136, 48 }) |kind, size| {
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

test "serial shifts SB one bit at a time before completing" {
    const rom: [0x8000]u8 = @splat(0);
    var bus = try init(&rom, true);
    bus.timer.divider = 12; // CGB fast phase 0: first edge in 16 T-cycles.
    bus.write(0xff01, 0xa5);
    bus.write(0xff02, 0x83);
    try expect(bus.serial.remaining == 128 and bus.serial.nextEvent() == 16);
    bus.tick(15);
    try expect(bus.read(0xff01) == 0xa5);
    try expect(bus.read(0xff0f) & 8 == 0 and bus.read(0xff02) & 0x80 != 0);
    bus.tick(1);
    try expect(bus.read(0xff01) == 0x4b);
    try expect(bus.serial.bits_left == 7 and bus.serial.remaining == 112);
    bus.tick(16);
    try expect(bus.read(0xff01) == 0x97);
    try expect(bus.serial.bits_left == 6 and bus.read(0xff0f) & 8 == 0);
    bus.tick(6 * 16 - 1);
    try expect(bus.read(0xff0f) & 8 == 0 and bus.read(0xff02) & 0x80 != 0);
    bus.tick(1);
    try expect(bus.read(0xff01) == 0xff);
    try expect(bus.read(0xff02) & 0x80 == 0 and bus.read(0xff0f) & 8 != 0);
}

test "serial rewrite restarts, disable aborts and external clock waits" {
    const rom: [0x8000]u8 = @splat(0);
    var bus = try init(&rom, true);
    bus.timer.divider = 12;
    bus.write(0xff01, 0xf0);
    bus.write(0xff02, 0x83);
    bus.tick(32);
    try expect(bus.read(0xff01) == 0xc3 and bus.serial.bits_left == 6);
    // Rewriting SC with internal clock restarts all eight shifts (SB is kept).
    bus.write(0xff02, 0x83);
    try expect(bus.serial.bits_left == 8 and bus.read(0xff0f) & 8 == 0);
    bus.tick(127);
    try expect(bus.read(0xff0f) & 8 == 0 and bus.read(0xff02) & 0x80 != 0);
    bus.tick(1);
    try expect(bus.read(0xff01) == 0xff and bus.read(0xff02) & 0x80 == 0 and bus.read(0xff0f) & 8 != 0);
    // Disabling SC aborts; the transfer never raises IF.
    bus.write(0xff0f, 0);
    bus.write(0xff01, 0x12);
    bus.write(0xff02, 0x83);
    bus.tick(32);
    try expect(bus.read(0xff01) == 0x4b);
    bus.write(0xff02, 0x00);
    try expect(bus.serial.role == .idle and bus.serial.remaining == 0);
    bus.tick(200);
    try expect(bus.read(0xff01) == 0x4b and bus.read(0xff0f) & 8 == 0);
    // External-clock enable waits without shifting; switching to external mid-transfer stops the clock.
    bus.write(0xff02, 0x80);
    for (0..4) |_| bus.tick(255);
    bus.tick(4);
    try expect(bus.read(0xff01) == 0x4b and bus.read(0xff02) & 0x80 != 0 and bus.read(0xff0f) & 8 == 0);
    bus.write(0xff01, 0x55);
    bus.write(0xff02, 0x83);
    bus.tick(16);
    try expect(bus.read(0xff01) == 0xab);
    bus.write(0xff02, 0x80);
    for (0..4) |_| bus.tick(255);
    bus.tick(4);
    try expect(bus.read(0xff01) == 0xab and bus.read(0xff02) & 0x80 != 0 and bus.read(0xff0f) & 8 == 0);
}

test "serial mid-transfer SB write changes the remaining outgoing bits" {
    const rom: [0x8000]u8 = @splat(0);
    var bus = try init(&rom, true);
    bus.timer.divider = 12;
    bus.write(0xff01, 0xff);
    bus.write(0xff02, 0x83);
    bus.tick(32);
    try expect(bus.read(0xff01) == 0xff and bus.serial.bits_left == 6);
    bus.write(0xff01, 0x00); // SB is the live shift register; next bits now send zeros.
    bus.tick(16);
    try expect(bus.read(0xff01) == 0x01);
    bus.tick(5 * 16);
    try expect(bus.read(0xff01) == 0x3f);
    try expect(bus.read(0xff02) & 0x80 == 0 and bus.read(0xff0f) & 8 != 0);
}

test "serial period follows speed mode and CGB double speed" {
    const rom: [0x8000]u8 = @splat(0);
    var dmg = try init(&rom, false);
    dmg.timer.divider = 508; // normal phase 0: first edge in 512 T-cycles.
    dmg.write(0xff02, 0x81);
    try expect(dmg.serial.remaining == 4096 and dmg.serial.nextEvent() == 512);
    dmg.tick(255);
    dmg.tick(255);
    dmg.tick(1);
    try expect(dmg.read(0xff0f) & 8 == 0 and dmg.serial.bits_left == 8 and dmg.read(0xff01) == 0);
    dmg.tick(1);
    try expect(dmg.read(0xff01) == 1 and dmg.serial.bits_left == 7 and dmg.read(0xff0f) & 8 == 0);
    for (0..14) |_| dmg.tick(255);
    dmg.tick(13);
    try expect(dmg.read(0xff0f) & 8 == 0 and dmg.serial.bits_left == 1);
    dmg.tick(1);
    try expect(dmg.read(0xff01) == 0xff and dmg.read(0xff0f) & 8 != 0);
    var cgb = try init(&rom, true);
    cgb.io[0x4d] = 0x80; // CGB double speed halves peripheral wall rate.
    cgb.timer.divider = 28; // fast double-speed period 32, phase 0.
    cgb.write(0xff02, 0x83);
    try expect(cgb.serial.remaining == 256 and cgb.serial.nextEvent() == 32);
    cgb.tick(31);
    try expect(cgb.read(0xff0f) & 8 == 0 and cgb.read(0xff01) == 0);
    cgb.tick(1);
    try expect(cgb.read(0xff01) == 1 and cgb.read(0xff0f) & 8 == 0);
    cgb.tick(224);
    try expect(cgb.read(0xff01) == 0xff and cgb.read(0xff0f) & 8 != 0);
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

test "MBC1, MBC2 and MBC5 decode RAM enable from the low nibble on every write" {
    // Hardware is a pure decode, not a sticky latch: low nibble 0xA enables and
    // any other value disables for MBC1, MBC1M, MBC2 and MBC5 alike.
    var rom: [0x8000]u8 = @splat(0);
    rom[0x147] = 1;
    rom[0x149] = 3;
    var bus = try init(&rom, false);
    try expect(bus.mapper == .mbc1 and !bus.ram_enabled);
    bus.write(0x1fff, 0x0b);
    try expect(!bus.ram_enabled);
    bus.write(0x0000, 0x0a);
    try expect(bus.ram_enabled);
    bus.write(0xa000, 0x42);
    bus.write(0x1000, 0x0b); // any low nibble other than A disables
    try expect(!bus.ram_enabled and bus.read(0xa000) == 0xff);
    bus.write(0x1fff, 0x5a); // low nibble A enables and data persists
    try expect(bus.ram_enabled and bus.read(0xa000) == 0x42);
    bus.write(0x0000, 0x1a);
    try expect(bus.ram_enabled);
    bus.write(0x0000, 0x0f);
    try expect(!bus.ram_enabled and bus.read(0xa000) == 0xff);
    bus.write(0x0000, 0x0a);
    try expect(bus.ram_enabled and bus.read(0xa000) == 0x42);
    bus.write(0x0000, 0x10); // low nibble 0 disables
    try expect(!bus.ram_enabled);

    // MBC2 uses the same nibble decoder at even addresses with bit 8 clear;
    // writes with bit 8 set still hit the ROM bank register.
    @memset(&rom, 0);
    rom[0x147] = 0x05;
    var mbc2 = try init(&rom, false);
    try expect(mbc2.mapper == .mbc2 and !mbc2.ram_enabled);
    mbc2.write(0x0000, 0x0b);
    try expect(!mbc2.ram_enabled);
    mbc2.write(0x0000, 0x0a);
    try expect(mbc2.ram_enabled);
    mbc2.write(0x0100, 0x0b); // ROM bank register, not the enable latch
    try expect(mbc2.ram_enabled);
    mbc2.write(0x1000, 0x1a); // low nibble A keeps RAM enabled
    try expect(mbc2.ram_enabled);
    mbc2.write(0x0e00, 0x1b); // bit 8 clear: RAM enable latch; low nibble B disables
    try expect(!mbc2.ram_enabled);
    mbc2.write(0x1000, 0x0a);
    try expect(mbc2.ram_enabled);

    // MBC5 also decodes only the low nibble: 0x1A/0xFA enable, 0x0B/0x10 disable.
    @memset(&rom, 0);
    rom[0x147] = 0x19;
    rom[0x149] = 2;
    var mbc5 = try init(&rom, false);
    try expect(mbc5.mapper == .mbc5 and !mbc5.ram_enabled);
    mbc5.write(0x0000, 0x0b);
    mbc5.write(0x0000, 0x1a);
    try expect(mbc5.ram_enabled);
    mbc5.write(0xa000, 0x99);
    mbc5.write(0x0000, 0x10);
    try expect(!mbc5.ram_enabled and mbc5.read(0xa000) == 0xff);
    mbc5.write(0x1000, 0xfa);
    try expect(mbc5.ram_enabled and mbc5.read(0xa000) == 0x99);
    mbc5.write(0x0000, 0x00);
    try expect(!mbc5.ram_enabled and mbc5.read(0xa000) == 0xff);
    mbc5.write(0x0000, 0x0a);
    try expect(mbc5.ram_enabled and mbc5.read(0xa000) == 0x99);

    // MBC1M shares the MBC1 decoder; MBC3 is also a pure low-nibble decode.
    var mbc1m = try GB.initWithModesMbc(&rom, false, false, false, false, null, .mbc1m);
    try expect(mbc1m.mapper == .mbc1m and !mbc1m.ram_enabled);
    mbc1m.write(0x0000, 0x0a);
    try expect(mbc1m.ram_enabled);
    mbc1m.write(0x0000, 0x1b);
    try expect(!mbc1m.ram_enabled);
    mbc1m.write(0x0000, 0x1a);
    try expect(mbc1m.ram_enabled);

    @memset(&rom, 0);
    rom[0x147] = 0x13;
    rom[0x149] = 2;
    var mbc3 = try init(&rom, false);
    mbc3.write(0x0000, 0x0a);
    try expect(mbc3.ram_enabled);
    mbc3.write(0x0000, 0x1b);
    try expect(!mbc3.ram_enabled);
    mbc3.write(0x0000, 0x1a);
    try expect(mbc3.ram_enabled);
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
    // Cancelling ignores the written low bits and reports blocks remaining
    // (3 left after the first block, encoded as remaining-1 = 2, plus bit 7).
    bus.write(0xff55, 0x00);
    try expect(bus.read(0xff55) == 0x82 and !bus.dma.hblank);
    for (0..3) |_| bus.tick(200);
    try expect(bus.video.vram[0][0x810] == 0);
}

test "HBlank HDMA blocks do not copy while the CPU is halted" {
    const rom: [0x8000]u8 = @splat(0);
    var bus = try init(&rom, true);
    for (0..32) |i| bus.write(0xc000 + @as(u16, @intCast(i)), @intCast(i + 1));
    bus.write(0xff51, 0xc0);
    bus.write(0xff52, 0x00);
    bus.write(0xff53, 0x88);
    bus.write(0xff54, 0x00);
    bus.write(0xff40, 0x91); // LCD/BG on
    while (bus.video.mode != 3) bus.tick(1);
    bus.write(0xff55, 0x81); // two blocks, HBlank mode; mode 3 so none starts yet
    try expect(bus.dma.hblank and !bus.dma.on and bus.dma.steps == 2 and bus.dma.left == 0);
    var cpu: Cpu = .{ .pc = 0x100 };
    cpu.halted = true;
    // Advance across at least one HBlank with the CPU halted: PPU/timer keep
    // running, but HDMA must stay frozen while the CPU is halted.
    for (0..600) |_| _ = try bus.step(&cpu);
    try expect(bus.dma.steps == 2 and bus.dma.left == 0 and !bus.dma.on);
    try expect(bus.video.vram[0][0x800] == 0 and bus.video.vram[0][0x810] == 0);
    // Resuming the CPU lets later HBlanks copy both blocks normally.
    cpu.halted = false;
    var guard: usize = 0;
    while ((bus.dma.steps != 0 or bus.dma.left != 0 or bus.dma.on) and guard < 20000) : (guard += 1) {
        _ = try bus.step(&cpu);
    }
    try expect(guard < 20000);
    try expect(bus.dma.steps == 0 and bus.dma.left == 0 and !bus.dma.hblank);
    try expect(bus.video.vram[0][0x800] == 1 and bus.video.vram[0][0x810] == 17);
}

test "MBC3 RTC reads visible registers and relatches only on a fresh 0-to-1" {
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
    // Writing 0 re-arms the latch but the visible registers stay latched.
    bus.write(0x6000, 0);
    try expect(!bus.rtc.latched and bus.read(0xa000) == 5);
    bus.write(0x6000, 1);
    try expect(bus.read(0xa000) == 6);
    // Register writes update both the live counter and the visible registers.
    bus.write(0xa000, 42);
    try expect(bus.rtc.regs[0] == 42 and bus.read(0xa000) == 42);
}

test "MBC3 RTC writes require RAM enable and day carry sets overflow sticky" {
    var rom: [0x8000]u8 = @splat(0);
    rom[0x147] = 0x10;
    var bus = try init(&rom, false);
    bus.write(0x4000, 8);
    bus.write(0xa000, 9); // RAM disabled: ignored, reads are not RTC data.
    try expect(bus.rtc.regs[0] == 0 and bus.rtc.snapshot[0] == 0 and bus.read(0xa000) != 9);
    bus.write(0x0000, 0x0a);
    bus.write(0xa000, 9);
    try expect(bus.read(0xa000) == 9);
    // 23:59:59 on day 511 rolls to day 0 and sets the day overflow flag; the
    // flag stays set until software clears it.
    bus.rtc.regs = .{ 59, 59, 23, 255, 0x01 };
    bus.rtc.snapshot = .{ 59, 59, 23, 255, 0x01 };
    bus.rtc.cycles = 4194303;
    bus.tick(1);
    try expect(std.mem.eql(u8, &bus.rtc.regs, &.{ 0, 0, 0, 0, 0x80 }));
    bus.rtc.cycles = 4194304;
    bus.tick(4);
    try expect(bus.rtc.regs[4] & 0x80 != 0);
    bus.write(0x4000, 12);
    bus.write(0xa000, 0x00);
    try expect(bus.rtc.regs[4] == 0 and bus.rtc.snapshot[4] == 0);
    // Halt freezes the accumulator; clearing halt resumes from the frozen count.
    bus.rtc.regs = .{ 10, 0, 0, 0, 0x40 };
    bus.rtc.snapshot = .{ 10, 0, 0, 0, 0x40 };
    bus.rtc.cycles = 4194300;
    bus.tick(4);
    try expect(bus.rtc.regs[0] == 10 and bus.rtc.cycles == 4194300);
    bus.write(0x4000, 12);
    bus.write(0xa000, 0x00);
    bus.tick(4);
    bus.write(0x4000, 8);
    try expect(bus.rtc.regs[0] == 11 and bus.read(0xa000) == 10);
    bus.write(0x4000, 8);
    bus.write(0x6000, 0);
    bus.write(0x6000, 1);
    try expect(bus.read(0xa000) == 11);
}

test "MBC3 host clock syncs at latch and halt boundaries" {
    const Host = struct {
        var now: i64 = 1000;
        fn read(_: ?*anyopaque) i64 {
            return now;
        }
    };
    var rom: [0x8000]u8 = @splat(0);
    rom[0x147] = 0x10;
    var bus = try init(&rom, false);
    Host.now = 1000;
    bus.rtc.setHostClock(.{ .now = &Host.read });
    bus.write(0x0000, 0x0a);
    bus.write(0x4000, 8);
    Host.now = 1010;
    bus.write(0x6000, 0);
    bus.write(0x6000, 1);
    try expect(bus.read(0xa000) == 10);
    // Host mode ignores emulated cycles entirely.
    bus.rtc.cycles = 4194300;
    bus.tick(4);
    try expect(bus.rtc.cycles == 4194300 and bus.rtc.regs[0] == 10);
    // Setting halt first folds elapsed host time into both register files.
    Host.now = 1020;
    bus.write(0x4000, 12);
    bus.write(0xa000, 0x40);
    try expect(bus.rtc.regs[0] == 20 and bus.rtc.regs[4] & 0x40 != 0);
    Host.now = 5000;
    bus.write(0x6000, 0);
    bus.write(0x6000, 1);
    bus.write(0x4000, 8);
    try expect(bus.read(0xa000) == 20);
    // Clearing halt discards the halted interval; later host time accrues again.
    bus.write(0x4000, 12);
    bus.write(0xa000, 0x00);
    Host.now = 5030;
    bus.write(0x6000, 0);
    bus.write(0x6000, 1);
    bus.write(0x4000, 8);
    try expect(bus.read(0xa000) == 50);
    // Disabling host mode resumes deterministic ticking from the current counter.
    bus.rtc.setHostClock(null);
    bus.tick(4);
    try expect(bus.rtc.regs[0] == 51 and bus.read(0xa000) == 50);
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

fn sgbSend(bus: *GB, packet: *const [16]u8) void {
    bus.write(0xff00, 0x00); // both P14/P15 low: reset the receiver
    bus.write(0xff00, 0x30);
    for (0..128) |i| {
        const bit = (packet[i >> 3] >> @intCast(i & 7)) & 1;
        bus.write(0xff00, if (bit != 0) 0x10 else 0x20);
        bus.write(0xff00, 0x30);
    }
    bus.write(0xff00, 0x20); // stop bit: P14 low, P15 high, completes the packet
    bus.write(0xff00, 0x30); // return both lines high (idle)
}

fn sgbRunFrames(bus: *GB, count: usize) void {
    for (0..count) |_| {
        var left: usize = 70224;
        while (left >= 4) : (left -= 4) bus.tick(4);
    }
}

fn sgbPutColor(p: *[16]u8, off: usize, color: u16) void {
    p[off] = @truncate(color);
    p[off + 1] = @truncate(color >> 8);
}

// Fills the whole 160x144 background with a single DMG colour (0..3).
fn sgbFillScreen(bus: *GB, color: u8) void {
    const v = &bus.video.vram[0];
    for (0..8) |row| {
        v[row * 2] = if (color & 1 != 0) 0xff else 0;
        v[row * 2 + 1] = if (color & 2 != 0) 0xff else 0;
    }
    for (0x1800..0x1c00) |i| v[i] = 0; // map 0x9800 -> tile 0 everywhere
}

test "SGB JOYP protocol and MLT_REQ controller selection" {
    var rom: [0x8000]u8 = @splat(0);
    const bus = try std.testing.allocator.create(GB);
    defer std.testing.allocator.destroy(bus);
    bus.* = try GB.initWithModes(&rom, false, false, true, false, null);
    try expect(bus.video.sgb.enabled);
    try expect(bus.read(0xff00) == 0xff); // both lines high: controller 1 reads $xF
    var p: [16]u8 = @splat(0);
    p[0] = (17 << 3) | 1; // MLT_REQ
    p[1] = 3; // four players
    sgbSend(bus, &p);
    try expect(bus.video.sgb.controllers == 3 and bus.video.sgb.current_controller == 0);
    try expect(bus.read(0xff00) == 0xff);
    // A P15 low->high transition advances the selected controller.
    bus.write(0xff00, 0x10);
    bus.write(0xff00, 0x30);
    try expect(bus.video.sgb.current_controller == 1);
    try expect(bus.read(0xff00) == 0xfe); // player 2
    bus.write(0xff00, 0x10);
    bus.write(0xff00, 0x30);
    try expect(bus.read(0xff00) == 0xfd); // player 3
    bus.write(0xff00, 0x10);
    bus.write(0xff00, 0x30);
    try expect(bus.read(0xff00) == 0xfc); // player 4
    bus.write(0xff00, 0x10);
    bus.write(0xff00, 0x30);
    try expect(bus.read(0xff00) == 0xff); // wrapped back to player 1
    // Host buttons are only visible for controller 1.
    bus.setKeys(0x10); // Right
    bus.write(0xff00, 0x20); // P14 low selects the directional keys
    try expect(bus.read(0xff00) & 1 == 0);
    // Two-player mode selects between players 1 and 2 only.
    p[1] = 1;
    sgbSend(bus, &p);
    try expect(bus.video.sgb.controllers == 1);
    const before = bus.video.sgb.current_controller;
    bus.write(0xff00, 0x10);
    bus.write(0xff00, 0x30);
    const after = (before + 1) & 1;
    try expect(bus.video.sgb.current_controller == after);
    try expect(bus.read(0xff00) == 0xff ^ after);
}

test "SGB palette, attribute and MASK_EN pixels" {
    var rom: [0x8000]u8 = @splat(0);
    const bus = try std.testing.allocator.create(GB);
    defer std.testing.allocator.destroy(bus);
    bus.* = try GB.initWithModes(&rom, false, false, true, false, null);
    sgbFillScreen(bus, 3);
    bus.video.write(0xff47, 0xe4); // BGP identity: DMG colour == tile index
    var p: [16]u8 = @splat(0);
    p[0] = 0x01; // PAL01
    sgbPutColor(&p, 1, 0x001f);
    sgbPutColor(&p, 3, 0x03e0);
    sgbPutColor(&p, 5, 0x7c00);
    sgbPutColor(&p, 7, 0x7fff);
    sgbPutColor(&p, 9, 0x1111);
    sgbPutColor(&p, 11, 0x2222);
    sgbPutColor(&p, 13, 0x3333);
    sgbSend(bus, &p);
    sgbRunFrames(bus, 1);
    const sgb = &bus.video.sgb;
    try expect(sgb.frame[40 * 256 + 48] == 0x7fff); // palette 0 colour 3
    try expect(sgb.frame[0] == 0x514a); // default border top-left pixel
    // ATTR_CHR: tile (0,0) -> palette 1.
    p = @splat(0);
    p[0] = (7 << 3) | 1;
    p[1] = 0;
    p[2] = 0;
    p[3] = 1;
    p[4] = 0;
    p[5] = 0;
    p[6] = 0x40;
    sgbSend(bus, &p);
    sgbRunFrames(bus, 1);
    try expect(sgb.frame[40 * 256 + 48] == 0x3333); // palette 1 colour 3
    // MASK_EN 2: Game Boy window blank black, border stays.
    p = @splat(0);
    p[0] = (23 << 3) | 1;
    p[1] = 2;
    sgbSend(bus, &p);
    sgbRunFrames(bus, 1);
    try expect(sgb.frame[40 * 256 + 48] == 0 and sgb.frame[41 * 256 + 49] == 0);
    try expect(sgb.frame[0] == 0x514a);
    // MASK_EN 3: blank with SGB palette 0 colour 0.
    p[1] = 3;
    sgbSend(bus, &p);
    sgbRunFrames(bus, 1);
    try expect(sgb.frame[40 * 256 + 48] == 0x001f);
    // MASK_EN 0: display resumes with the current attributes.
    p[1] = 0;
    sgbSend(bus, &p);
    sgbRunFrames(bus, 1);
    try expect(sgb.frame[40 * 256 + 48] == 0x3333);
    // MASK_EN 1 freezes the picture while VRAM keeps changing.
    p[1] = 1;
    sgbSend(bus, &p);
    sgbRunFrames(bus, 1);
    sgbFillScreen(bus, 0);
    sgbRunFrames(bus, 1);
    try expect(sgb.frame[40 * 256 + 48] == 0x3333);
    try expect(sgb.screen_indices[0] == 0); // indices still track the screen
    p[1] = 0;
    sgbSend(bus, &p);
    sgbRunFrames(bus, 1);
    try expect(sgb.frame[40 * 256 + 48] == 0x001f); // palette 1 colour 0 = palette 0 colour 0
    // A non-transparent border tile over the window covers the GB pixels.
    const map_off = (6 + 5 * 32) * 2; // center tile (6,5) above window (0,0)
    sgb.map_ram[map_off] = 0x01;
    sgb.map_ram[map_off + 1] = 0x10; // tile 1, palette 4 (non-zero pixels)
    sgbRunFrames(bus, 1);
    try expect(sgb.frame[40 * 256 + 48] == 0x514a);
}

test "SGB CHR_TRN and PCT_TRN capture the displayed screen" {
    var rom: [0x8000]u8 = @splat(0);
    const bus = try std.testing.allocator.create(GB);
    defer std.testing.allocator.destroy(bus);
    bus.* = try GB.initWithModes(&rom, false, false, true, false, null);
    const v = &bus.video.vram[0];
    for (0..0x1000) |i| v[i] = @truncate((i * 37 + 11) & 0xff);
    for (0..18) |row| {
        for (0..20) |col| v[0x1800 + row * 32 + col] = @truncate((row * 20 + col) & 0xff);
    }
    bus.video.write(0xff47, 0xe4);
    sgbRunFrames(bus, 1);
    var p: [16]u8 = @splat(0);
    p[0] = (19 << 3) | 1; // CHR_TRN, single packet
    p[1] = 1; // tiles $80-$FF -> second half of char RAM
    sgbSend(bus, &p);
    try expect(bus.video.sgb.transfer_active);
    sgbRunFrames(bus, 5);
    try expect(!bus.video.sgb.transfer_active);
    try expect(std.mem.eql(u8, bus.video.sgb.char_ram[0x1000..0x2000], v[0..0x1000]));
    // Second pattern displayed on the screen, then PCT_TRN copies it to map RAM.
    for (0..0x1000) |i| v[i] = @truncate((i * 7 + 3) & 0xff);
    sgbRunFrames(bus, 1);
    p = @splat(0);
    p[0] = (20 << 3) | 1; // PCT_TRN
    sgbSend(bus, &p);
    sgbRunFrames(bus, 5);
    try expect(std.mem.eql(u8, bus.video.sgb.map_ram[0..0x1000], v[0..0x1000]));
}

test "SGB DATA_SND, DATA_TRN, SOU_TRN, JUMP and control commands" {
    var rom: [0x8000]u8 = @splat(0);
    const bus = try std.testing.allocator.create(GB);
    defer std.testing.allocator.destroy(bus);
    bus.* = try GB.initWithModes(&rom, false, false, true, false, null);
    const sgb = &bus.video.sgb;
    var p: [16]u8 = @splat(0);
    // DATA_SND into bank 0 0x1800-0x1FFF.
    p[0] = (15 << 3) | 1;
    p[1] = 0x10;
    p[2] = 0x18;
    p[3] = 0x00;
    p[4] = 3;
    p[5] = 0x12;
    p[6] = 0x34;
    p[7] = 0x56;
    sgbSend(bus, &p);
    try expect(sgb.data_snd_count == 1 and sgb.data_snd_addr == 0x1810 and sgb.data_snd_len == 3);
    try expect(sgb.snes_wram[0x10] == 0x12 and sgb.snes_wram[0x11] == 0x34 and sgb.snes_wram[0x12] == 0x56);
    // JUMP records the SNES PC and NMI handler.
    p = @splat(0);
    p[0] = (18 << 3) | 1;
    p[1] = 0x34;
    p[2] = 0x12;
    p[3] = 0x00;
    p[4] = 0x78;
    p[5] = 0x56;
    p[6] = 0x7f;
    sgbSend(bus, &p);
    try expect(sgb.jump_valid and sgb.jump_pc == 0x001234 and sgb.jump_nmi == 0x7f5678);
    // Control/feature commands are accepted and recorded.
    p = @splat(0);
    p[0] = (12 << 3) | 1;
    p[1] = 1;
    sgbSend(bus, &p); // ATRC_EN
    p[0] = (13 << 3) | 1;
    p[1] = 1;
    sgbSend(bus, &p); // TEST_EN
    p[0] = (14 << 3) | 1;
    p[1] = 5;
    sgbSend(bus, &p); // ICON_EN
    p[0] = (25 << 3) | 1;
    p[1] = 1;
    sgbSend(bus, &p); // PAL_PRI
    try expect(sgb.attraction_disabled and sgb.test_speed == 1 and sgb.icon_disabled == 5 and sgb.pal_priority);
    // DATA_TRN and SOU_TRN capture a screen filled with colour index 2.
    sgbFillScreen(bus, 2);
    bus.video.write(0xff47, 0xe4);
    sgbRunFrames(bus, 1);
    p = @splat(0);
    p[0] = (16 << 3) | 1; // DATA_TRN
    p[1] = 0x00;
    p[2] = 0x20;
    p[3] = 0x7f;
    sgbSend(bus, &p);
    sgbRunFrames(bus, 5);
    try expect(sgb.data_trn_valid and sgb.data_trn_count == 1 and sgb.data_trn_addr == 0x7f2000);
    try expect(sgb.data_trn[0] == 0x00 and sgb.data_trn[1] == 0xff);
    p = @splat(0);
    p[0] = (9 << 3) | 1; // SOU_TRN
    sgbSend(bus, &p);
    sgbRunFrames(bus, 5);
    try expect(sgb.sound.transfers == 1);
    try expect(sgb.sound.apu_data[0] == 0x00 and sgb.sound.apu_data[1] == 0xff);
}

test "SGB control commands do not start a VRAM transfer" {
    var rom: [0x8000]u8 = @splat(0);
    const bus = try std.testing.allocator.create(GB);
    defer std.testing.allocator.destroy(bus);
    bus.* = try GB.initWithModes(&rom, false, false, true, false, null);
    const sgb = &bus.video.sgb;
    var p: [16]u8 = @splat(0);
    p[0] = (12 << 3) | 1; // ATRC_EN
    p[1] = 1;
    sgbSend(bus, &p);
    try expect(sgb.attraction_disabled);
    try expect(!sgb.transfer_active and sgb.transfer_frames == 0);
    p = @splat(0);
    p[0] = (23 << 3) | 1; // MASK_EN freeze
    p[1] = 1;
    sgbSend(bus, &p);
    try expect(sgb.render_mode == 1);
    try expect(!sgb.transfer_active and sgb.transfer_frames == 0);
    p = @splat(0);
    p[0] = (23 << 3) | 1; // MASK_EN cancel
    p[1] = 0;
    sgbSend(bus, &p);
    try expect(sgb.render_mode == 0);
    try expect(!sgb.transfer_active and sgb.transfer_frames == 0);
    p = @splat(0);
    p[0] = (19 << 3) | 1; // CHR_TRN still captures
    p[1] = 0;
    sgbSend(bus, &p);
    try expect(sgb.transfer_active and sgb.transfer_frames == 0);
    sgbRunFrames(bus, 5);
    try expect(!sgb.transfer_active and sgb.transfer_frames == 0);
}

test "SGB DATA_SND writes the full 0x1800-0x1FFF SNES WRAM window" {
    var rom: [0x8000]u8 = @splat(0);
    const bus = try std.testing.allocator.create(GB);
    defer std.testing.allocator.destroy(bus);
    bus.* = try GB.initWithModes(&rom, false, false, true, false, null);
    const sgb = &bus.video.sgb;
    var p: [16]u8 = @splat(0);
    p[0] = (15 << 3) | 1; // DATA_SND
    p[1] = 0xff;
    p[2] = 0x1f;
    p[3] = 0x00;
    p[4] = 1;
    p[5] = 0xab;
    sgbSend(bus, &p);
    try expect(sgb.snes_wram[0x7ff] == 0xab);
    // A write crossing 0x18FF into 0x1900 uses the full address offset.
    p = @splat(0);
    p[0] = (15 << 3) | 1;
    p[1] = 0xfe;
    p[2] = 0x18;
    p[3] = 0x00;
    p[4] = 4;
    p[5] = 1;
    p[6] = 2;
    p[7] = 3;
    p[8] = 4;
    sgbSend(bus, &p);
    try expect(sgb.snes_wram[0x0fe] == 1 and sgb.snes_wram[0x0ff] == 2);
    try expect(sgb.snes_wram[0x100] == 3 and sgb.snes_wram[0x101] == 4);
    // Crossing past 0x1FFF is rejected rather than leaving the window.
    p = @splat(0);
    p[0] = (15 << 3) | 1;
    p[1] = 0xfe;
    p[2] = 0x1f;
    p[3] = 0x00;
    p[4] = 4;
    p[5] = 9;
    sgbSend(bus, &p);
    try expect(sgb.snes_wram[0x7fe] == 0 and sgb.snes_wram[0x7ff] == 0xab);
}

test "header-CRC overrides repair MBC3 RTC and unlicensed board detection" {
    // Header-CRC overrides: Pokemon Gold/Silver Spaceworld demo and PKJD.
    // The four header bytes were solved so each 80-byte header hashes exactly.
    var rom: [0x8000]u8 = @splat(0);
    rom[0x147] = 0x13;
    rom[0x104..0x108].* = .{ 0x2e, 0x05, 0x44, 0xa9 };
    var rtc_bus = try init(&rom, false);
    try expect(rtc_bus.hasClock());
    try expect(rtc_bus.clockSize() != 0);

    var pkjd_rom: [0x8000]u8 = @splat(0);
    pkjd_rom[0x104..0x108].* = .{ 0x0e, 0xf5, 0xbe, 0xc8 };
    const pkjd_bus = try init(&pkjd_rom, false);
    try expect(pkjd_bus.unlicensed.kind == .pkjd);

    var m161_rom: [0x8000]u8 = @splat(0);
    m161_rom[0x104..0x108].* = .{ 0x5b, 0x8f, 0xfa, 0x44 };
    const m161_bus = try init(&m161_rom, false);
    try expect(m161_bus.mapper == .m161);
}

test "non-power-of-two ROM high window wraps by the full bank span" {
    const rom = try std.testing.allocator.alloc(u8, 0x6000);
    defer std.testing.allocator.free(rom);
    @memset(rom, 0);
    rom[0x147] = 0x01; // MBC1
    rom[0x0000] = 0x11;
    rom[0x2000] = 0x22;
    rom[0x4000] = 0x33;
    rom[0x5fff] = 0x44;
    var b = try init(rom, false);
    try expect(b.mapper == .mbc1);
    try expect(b.read(0) == 0x11); // low fixed window unchanged
    b.write(0x2000, 1);
    try expect(b.read(0x4000) == 0x33 and b.read(0x6000) == 0xff);
    b.write(0x2000, 2); // 2*0x4000 wraps to 0 in the 0x8000 span
    try expect(b.read(0x4000) == 0x11 and b.read(0x6000) == 0x22);
    b.write(0x2000, 3); // 0xC000 & 0x7FFF = 0x4000; 0x6000 -> index 0x6000
    try expect(b.read(0x4000) == 0x33 and b.read(0x6000) == 0xff);
}

test "forced MBC5 without a rumble header keeps four RAM bank bits" {
    var rom: [0x8000]u8 = @splat(0);
    rom[0x147] = 0xff; // non-MBC5 header, forced to MBC5 by override
    var bus = try GB.initWithModesMbc(&rom, false, false, false, false, null, .mbc5);
    bus.write(0x4000, 11);
    try expect(!bus.rumble and bus.ram_bank == 11);
    rom[0x147] = 0x1e; // MBC5 + rumble + RAM + battery
    var rumble = try GB.initWithModesMbc(&rom, false, false, false, false, null, .mbc5);
    rumble.write(0x4000, 11);
    try expect(rumble.rumble and rumble.ram_bank == 3);
}

test "per-title GB color overrides apply to DMG/CGB-compat and SGB modes" {
    const colors = @import("color_overrides.zig");
    var rom: [0x8000]u8 = @splat(0);
    // Solved header bytes matching gbcOverrides[0] (header CRC 0x00E9474B).
    rom[0x104..0x108].* = .{ 0x41, 0x8b, 0x56, 0xcc };
    const dmg_bus = try init(&rom, false);
    try std.testing.expectEqualSlices(u16, &colors.gbc[0].colors, &dmg_bus.video.dmg_palette);
    // Solved header bytes matching sgbOverrides[0] (CRC 0x03E3ED72).
    rom[0x104..0x108].* = .{ 0x00, 0x41, 0xfe, 0xf3 };
    const sgb_bus = try GB.initWithModes(&rom, false, false, true, false, null);
    try std.testing.expectEqualSlices(u16, &colors.sgb[0].colors, &sgb_bus.video.dmg_palette);
    // A header with no table entry keeps the grayscale default.
    rom[0x104..0x108].* = .{ 0, 0, 0, 0 };
    const plain = try init(&rom, false);
    try std.testing.expectEqualSlices(u16, &@import("video.zig").default_dmg_colors, &plain.video.dmg_palette);
}

test "SGB preference colors seed palette 0 until a game palette command arrives" {
    const colors = @import("color_overrides.zig");
    var rom: [0x8000]u8 = @splat(0);
    // Solved header bytes matching sgbOverrides[0] (CRC 0x03E3ED72).
    rom[0x104..0x108].* = .{ 0x00, 0x41, 0xfe, 0xf3 };
    const bus = try std.testing.allocator.create(GB);
    defer std.testing.allocator.destroy(bus);
    bus.* = try GB.initWithModes(&rom, false, false, true, false, null);
    try std.testing.expectEqualSlices(u16, colors.sgb[0].colors[0..4], bus.video.sgb.palette[0..4]);
    sgbFillScreen(bus, 3);
    bus.video.write(0xff47, 0xe4); // BGP identity: DMG colour == tile index
    sgbRunFrames(bus, 1);
    try expect(bus.video.sgb.frame[40 * 256 + 48] == colors.sgb[0].colors[3]);
    // A later PAL01 replaces palette 0 and is not reset by the init-time seed.
    var p: [16]u8 = @splat(0);
    p[0] = 0x01;
    sgbPutColor(&p, 1, 0x001f);
    sgbPutColor(&p, 3, 0x0000);
    sgbPutColor(&p, 5, 0x0000);
    sgbPutColor(&p, 7, 0x7fff);
    sgbSend(bus, &p);
    sgbRunFrames(bus, 1);
    try expect(bus.video.sgb.frame[40 * 256 + 48] == 0x7fff);
}

test "HALT batching stops at the next PPU event edge" {
    const rom: [0x8000]u8 = @splat(0);
    // No enabled STAT source: a line-span batch is still bounded by the line
    // transition, where a LYC/OAM/VBlank source can wake the CPU.
    var bus = try init(&rom, false);
    bus.io[15] = 0;
    bus.io[7] = 0;
    bus.video.stat = 0;
    bus.io[0xff] = 2;
    bus.io[0x55] = 0xff;
    bus.video.pending = 0;
    bus.video.mode = 0;
    bus.video.dot = 100;
    try expect(bus.idleFrame(100) == 100);
    try expect(bus.video.dot == 200);
    // Enabling HBlank STAT keeps the batch exact up to the line end and no
    // further: the next call sees the line transition and stops/or continues
    // from the new state instead of skipping past the potential wake. STAT
    // lives in the video block; the io[0x41] mirror is stale and must not
    // hide that source (dmg-acid2 regressed when it did).
    var bus2 = try init(&rom, false);
    bus2.io[15] = 0;
    bus2.io[7] = 0;
    bus2.video.stat = 0x08;
    bus2.io[0x41] = 0;
    bus2.io[0xff] = 2;
    bus2.io[0x55] = 0xff;
    bus2.video.pending = 0;
    bus2.video.mode = 0;
    bus2.video.dot = 400;
    try expect(bus2.idleFrame(100) == 56);
    try expect(bus2.video.dot == 0 and bus2.video.line == 1);
    // Mode 3 cannot finish sooner than its remaining pixels, so a halted
    // batch during pixel output stops at that lower bound.
    var bus3 = try init(&rom, false);
    bus3.io[15] = 0;
    bus3.io[7] = 0;
    bus3.video.stat = 0;
    bus3.io[0x55] = 0xff;
    bus3.video.pending = 0;
    bus3.video.mode = 3;
    bus3.video.x = 150;
    bus3.video.dot = 100;
    try expect(bus3.idleFrame(100) == 8);
}

test "cartridge bus open-bus latch decays with PC distance" {
    var rom: [0x8000]u8 = @splat(0);
    rom[0x0100] = 0x7e;
    var b = try init(&rom, false);
    // Direct reads have no PC context: no latch, unmapped RAM stays 0xFF.
    try expect(b.read(0x0100) == 0x7e);
    try expect(b.cart_bus == 0xff and b.cart_bus_pc == 0);
    try expect(b.read(0xa000) == 0xff);
    // A CPU read latches the value and the PC.
    try expect(b.readAt(0x0100, 0x0100) == 0x7e);
    try expect(b.cart_bus == 0x7e and b.cart_bus_pc == 0x0100);
    // Disabled/unmapped cart space returns the latch while within decay.
    try expect(b.readAt(0xa000, 0x0102) == 0x7e);
    try expect(b.cart_bus_pc == 0x0102);
    // Returns 0xFF once the PC is four bytes past the last cart access.
    try expect(b.readAt(0xa000, 0x0106) == 0xff);
    try expect(b.cart_bus == 0xff);
    // A ROM read refreshes the latch; a read outside cart space clears it.
    try expect(b.readAt(0x0200, 0x0108) == 0);
    try expect(b.cart_bus == 0 and b.cart_bus_pc == 0x0108);
    _ = b.readAt(0x8000, 0x0109);
    try expect(b.cart_bus == 0xff);
    try expect(b.readAt(0xbfff, 0x0200) == 0xff);
}

test "cartridge ROM reads past the image return 0xFF while banks wrap by span" {
    var small: [0x4000]u8 = @splat(0);
    small[0] = 0x11;
    var b = try init(&small, false);
    try expect(b.read(0) == 0x11);
    try expect(b.read(0x4000) == 0xff);
    try expect(b.readAt(0x4000, 0x0040) == 0xff);
    try expect(b.cart_bus == 0xff);
    // MBC1 on a 32 KiB image wraps an invalid bank to the next power-of-two span.
    var rom: [0x8000]u8 = @splat(0);
    rom[0x147] = 1;
    rom[0x0000] = 0xa0;
    rom[0x4000] = 0xb1;
    var m = try init(&rom, false);
    m.write(0x2000, 2);
    try expect(m.read(0x4000) == 0xa0);
    m.write(0x2000, 3);
    try expect(m.read(0x4000) == 0xb1);
}

test "OAM DMA bus-class blocking matches DMG and CGB tables" {
    var rom: [0x8000]u8 = @splat(0);
    for ([_]bool{ false, true }) |cgb| {
        var bus = try init(&rom, cgb);
        bus.dma.remaining = 640;
        for ([_]u16{ 0x4000, 0x8000, 0xa000, 0xc000 }) |src| {
            bus.dma.source = src;
            for ([_]u16{ 0x0100, 0x8000, 0xa000, 0xc000, 0xe000 }) |addr| {
                const expected = switch (addr) {
                    0x8000 => src == 0x8000,
                    0xc000 => if (cgb) src == 0xc000 else src != 0x8000,
                    0xe000 => false,
                    else => src != 0x8000 and !(cgb and src == 0xc000),
                };
                try expect(bus.dma.blocked(&bus, addr, false) == expected);
                try expect(bus.dma.blocked(&bus, addr, true) == expected);
            }
        }
        // OAM reads block FE00-FEFF; writes block only FE00-FE9F.
        try expect(bus.dma.blocked(&bus, 0xfe00, false) and bus.dma.blocked(&bus, 0xfe9f, false));
        try expect(bus.dma.blocked(&bus, 0xfea0, false) and bus.dma.blocked(&bus, 0xfeff, false));
        try expect(bus.dma.blocked(&bus, 0xfe00, true) and bus.dma.blocked(&bus, 0xfe9f, true));
        try expect(!bus.dma.blocked(&bus, 0xfea0, true) and !bus.dma.blocked(&bus, 0xfeff, true));
        try expect(!bus.dma.blocked(&bus, 0xff00, false) and !bus.dma.blocked(&bus, 0xff80, true));
        bus.dma.remaining = 0;
        try expect(!bus.dma.blocked(&bus, 0x4000, false));
    }
}

test "OAM DMA keeps VRAM and CGB WRAM accessible during a ROM-sourced transfer" {
    var rom: [0x8000]u8 = @splat(0);
    rom[0x147] = 0x03;
    rom[0x149] = 0x03;
    rom[0x0200] = 0x11;
    var bus = try init(&rom, true);
    bus.write(0xff40, 0); // LCD off keeps VRAM readable while ticks advance
    bus.write(0x0000, 0x0a);
    bus.write(0xa000, 0x33);
    bus.write(0x8000, 0x22);
    bus.write(0xc000, 0x44);
    bus.write(0xff46, 0x40); // source 0x4000: MAIN class
    bus.tick(8);
    try expect(bus.dma.remaining != 0);
    // MAIN is blocked: ROM and cart SRAM; CGB WRAM is the separate RAM class.
    try expect(bus.read(0x0200) == 0xff);
    try expect(bus.read(0xa000) == 0xff);
    bus.write(0xa000, 0x55); // dropped while blocked
    try expect(bus.read(0xc000) == 0x44);
    // VRAM and WRAM stay accessible, and echo RAM is CPU class.
    try expect(bus.read(0x8000) == 0x22);
    bus.write(0x8000, 0x77);
    try expect(bus.read(0x8000) == 0x77);
    bus.write(0xc000, 0x66);
    try expect(bus.read(0xc000) == 0x66);
    try expect(bus.read(0xe000) == 0x66);
    try expect(bus.read(0xfe00) == 0xff);
    for (0..3) |_| bus.tick(212);
    bus.tick(4);
    try expect(bus.dma.remaining == 0);
    try expect(bus.read(0xa000) == 0x33); // blocked write was dropped

    // Source WRAM: only the CGB RAM class is blocked.
    bus.write(0xff46, 0xc0);
    bus.tick(8);
    try expect(bus.dma.remaining != 0);
    try expect(bus.read(0xc000) == 0xff);
    bus.write(0xc000, 0x88);
    try expect(bus.read(0x0200) == 0x11);
    try expect(bus.read(0xa000) == 0x33);
    try expect(bus.read(0x8000) == 0x77);
    try expect(bus.read(0xe000) == 0x66);
    for (0..3) |_| bus.tick(212);
    bus.tick(4);
    try expect(bus.read(0xc000) == 0x66); // blocked WRAM write was dropped
}

test "GB header RAM code 1, camera sizing and MBC2 packed layout" {
    var rom: [0x8000]u8 = @splat(0);
    // Header RAM code 1 now selects the standard 8 KiB RAM size.
    rom[0x147] = 0x03;
    rom[0x149] = 1;
    var b = try init(&rom, false);
    try expect(b.mapper == .mbc1);
    try expect(b.ram_size == 0x2000);

    // Camera uses the header RAM size, 8 KiB min only when zero.
    rom[0x147] = 0xfc;
    rom[0x149] = 0;
    b = try init(&rom, false);
    try expect(b.mapper == .camera);
    try expect(b.ram_size == 0x2000);
    rom[0x149] = 4;
    b = try init(&rom, false);
    try expect(b.ram_size == 0x20000);
    rom[0x149] = 3;
    b = try init(&rom, false);
    try expect(b.ram_size == 0x8000);

    // Camera album RAM reads are always enabled; the 0x0A latch gates writes.
    rom[0x149] = 2;
    b = try init(&rom, false);
    try expect(b.mapper == .camera and !b.ram_enabled);
    b.write(0x0000, 0x0a);
    b.write(0xa000, 0x42);
    b.write(0x0000, 0x00);
    try expect(!b.ram_enabled and b.read(0xa000) == 0x42);
    b.write(0xa000, 0x99); // disabled write is ignored
    try expect(b.read(0xa000) == 0x42);

    // MBC2 packs two 4-bit cells per byte; header RAM size is ignored and the
    // 512-cell window mirrors every 512 bytes.
    @memset(&rom, 0);
    rom[0x147] = 0x05;
    rom[0x149] = 3;
    b = try init(&rom, false);
    try expect(b.mapper == .mbc2);
    try expect(b.ram_size == 0x100);
    try expect(!b.ram_enabled);
    try expect(b.read(0xa000) == 0xff);
    b.write(0xa000, 0x12); // disabled: ignored
    try expect(b.read(0xa000) == 0xff);
    b.write(0x0000, 0x0a);
    b.write(0xa000, 0x12);
    b.write(0xa001, 0x34);
    try expect(b.sram[0] == 0x42);
    try expect(b.read(0xa000) == 0xf2 and b.read(0xa001) == 0xf4);
    b.write(0xa200, 0x0b); // 0xA200 mirrors cell 0; low nibble replaced
    try expect(b.sram[0] == 0x4b);
    try expect(b.read(0xa000) == 0xfb and b.read(0xa001) == 0xf4);
    try expect(b.read(0xbfff) == 0xff); // cell 0x1FF untouched: reads 0xF0|0x0F
}

test "CGB KEY0 at or above 0x80 keeps CGB mode and FF50 latches the first write" {
    var rom: [0x8000]u8 = @splat(0);
    var bus = try init(&rom, true);
    try expect(bus.cgb_hw and bus.video.cgb and bus.video.cgb_hw and bus.audio.cgb);
    try expect(bus.key0 == 0);
    try expect(bus.read(0xff4c) == 0xff); // KEY0 is write-only
    bus.write(0xff4c, 0x80);
    try expect(bus.key0 == 0x80 and bus.read(0xff4c) == 0xff);
    bus.write(0xff50, 0x01);
    try expect(bus.cgb_hw and bus.video.cgb and bus.video.cgb_hw and bus.audio.cgb);
    // FF50 is write-only; the bus stores a fixed written marker so a first
    // write of 0xFF cannot look unwritten.
    try expect(bus.io[0x50] == 0);
    // Later FF50 writes are ignored even if KEY0 changes back below 0x80.
    bus.write(0xff4c, 0x04);
    bus.write(0xff50, 0x00);
    try expect(bus.io[0x50] == 0 and bus.cgb_hw and bus.video.cgb);
}

test "FF50 first write of 0xFF still latches and later writes stay ignored" {
    var rom: [0x8000]u8 = @splat(0);
    var bus = try init(&rom, true);
    bus.write(0xff4c, 0x80);
    bus.write(0xff50, 0xff);
    try expect(bus.cgb_hw and bus.video.cgb and bus.io[0x50] == 0);
    // With KEY0 now below 0x80, a second FF50 write must not re-run the CGB
    // demotion that the latch has already consumed.
    bus.write(0xff4c, 0x04);
    bus.write(0xff50, 0x00);
    bus.write(0xff50, 0xff);
    try expect(bus.cgb_hw and bus.video.cgb and bus.key0 == 0x04 and bus.io[0x50] == 0);
}

test "CGB KEY0 below 0x80 drops to DMG on the first FF50 write and converts palettes" {
    var rom: [0x8000]u8 = @splat(0);
    var bus = try init(&rom, true);
    const bg = [_]u8{ 0x11, 0x01, 0x22, 0x02, 0x33, 0x03, 0x44, 0x04 };
    const obj = [_]u8{ 0x55, 0x05, 0x66, 0x06, 0x77, 0x07, 0x88, 0x08, 0x99, 0x09, 0xaa, 0x0a, 0xbb, 0x0b, 0xcc, 0x0c };
    @memcpy(bus.video.pal[0][0..8], &bg);
    @memcpy(bus.video.pal[1][0..16], &obj);
    bus.write(0xff4c, 0x04);
    try expect(bus.key0 == 0x04);
    bus.io[0x4d] = 0x80; // pretend double speed was active
    bus.write(0xff50, 1);
    try expect(!bus.cgb_hw and !bus.video.cgb and !bus.video.cgb_hw and !bus.audio.cgb);
    try std.testing.expectEqualSlices(u16, &.{ 0x0111, 0x0222, 0x0333, 0x0444, 0x0555, 0x0666, 0x0777, 0x0888, 0x0999, 0x0aaa, 0x0bbb, 0x0ccc }, &bus.video.dmg_palette);
    try expect(bus.io[0x4d] & 0xc1 == 0 and bus.speed() == 0);
    try expect(bus.read(0xff4f) == 0xff); // CGB-only VRAM bank register gone
    bus.write(0xff4c, 0x80); // ignored once DMG
    try expect(bus.key0 == 0x04);
}

test "MBC7 access latches, live tilt reads, A/B mirror and masked sample latch" {
    var rom: [0x8000]u8 = @splat(0);
    rom[0x147] = 0x22;
    var bus = try init(&rom, false);
    try expect(bus.mapper == .mbc7);
    // Access needs both exact latches: 0x0a at 0x0000-0x1fff and 0x40 at 0x4000.
    try expect(bus.read(0xa020) == 0xff);
    bus.write(0x0000, 0x1a); // low nibble 0xa is not enough
    bus.write(0x4000, 0x40);
    try expect(bus.read(0xa020) == 0xff);
    bus.write(0x0000, 0x0a);
    bus.write(0x4000, 0xc0); // bit 6 alone is not the 0x40 latch
    try expect(bus.read(0xa020) == 0xff);
    bus.write(0x4000, 0x40);
    // No host reading attached: no-sensor fallback low 0xff, high 0x07.
    try expect(!bus.mbc7.has_tilt);
    try expect(bus.read(0xa020) == 0xff and bus.read(0xa030) == 0x07);
    try expect(bus.read(0xa040) == 0xff and bus.read(0xa050) == 0x07);
    try expect(bus.read(0xa060) == 0 and bus.read(0xa070) == 0xff);
    // Tilt registers are live: no latch is required before reading them.
    bus.mbc7.tilt_x = 0x8271;
    bus.mbc7.tilt_y = 0x8123;
    bus.mbc7.has_tilt = true;
    try expect(bus.read(0xa020) == 0x71 and bus.read(0xa030) == 0x82);
    try expect(bus.read(0xa040) == 0x23 and bus.read(0xa050) == 0x81);
    // B000-BFFF mirrors A000-AFFF through address & 0xF0.
    try expect(bus.read(0xb020) == 0x71 and bus.read(0xb030) == 0x82);
    try expect(bus.read(0xb040) == 0x23 and bus.read(0xb050) == 0x81);
    // Masked latch: (0x57 & 0x55) == 0x55 arms; (0xab & 0xaa) reaches 0xab.
    bus.write(0xa000, 0x57);
    try expect(bus.mbc7.latch == 1);
    bus.write(0xa010, 0xab);
    try expect(bus.mbc7.latch == 0);
    bus.write(0xa000, 0x54);
    try expect(bus.mbc7.latch == 0);
    bus.write(0xa000, 0x55);
    bus.write(0xa010, 0x0a); // 0x0b never reaches 0xab
    try expect(bus.mbc7.latch == 0);
    // B010 mirrors A010 for the latch as well.
    bus.write(0xb000, 0xff);
    try expect(bus.mbc7.latch == 1);
    bus.write(0xb010, 0xaa);
    try expect(bus.mbc7.latch == 0);
    // Reads stay live, not the value sampled at the latch.
    bus.write(0xa000, 0x55);
    bus.write(0xa010, 0xaa);
    bus.mbc7.tilt_x = 0x0001;
    try expect(bus.read(0xa020) == 0x01 and bus.read(0xa030) == 0x00);
    // Non-0x40 write to 0x4000 clears only bit 1; 0x0000 non-0x0a clears both.
    bus.write(0x4000, 0x00);
    try expect(bus.ram_enabled and bus.ram_bank == 0 and bus.read(0xa020) == 0xff);
    bus.write(0x4000, 0x40);
    try expect(bus.read(0xa020) == 0x01);
    bus.write(0x0000, 0x00);
    try expect(!bus.ram_enabled and bus.ram_bank == 0);
    try expect(bus.read(0xa020) == 0xff and bus.read(0xb020) == 0xff);
}

test "double-speed TAC write rising audio edge does not underflow" {
    const rom: [0x8000]u8 = @splat(0);
    var bus = try init(&rom, true);
    var timed: Timed = .{ .irq_bus = &bus };
    bus.io[0x4d] |= 0x80; // double speed
    // The timed TAC write advances three T-cycles before the register write;
    // the APU rising edge sits three units ahead but only two whole units are
    // emitted (the third is carried in half_dot). It must be clamped to the
    // emitted span, not subtracted (which underflowed u32 in safe builds).
    bus.timer.divider = 0x1ffd;
    timed.write(0xff07, 5);
    try expect(timed.elapsed == 4);
    try expect(bus.half_dot == 0);
    try expect(!bus.audio_edge_pending);
    try expect(bus.timer.divider == 0x2001);
    // The rising-edge envelope clock still reaches channel 1 (period 3).
    try expect(bus.audio.voices[0].phase == 11);
}

test "OAM DMA clamps an out-of-range restored countdown before indexing OAM" {
    const rom: [0x8000]u8 = @splat(0);
    var bus = try init(&rom, false);
    bus.write(0xff40, 0); // LCD off keeps VRAM/OAM unlocked for the check
    bus.write(0xc000, 42);
    bus.write(0xff46, 0xc0); // arm page C0
    bus.tick(8); // delay expires, transfer starts
    bus.dma.remaining = 65532; // malformed snapshot countdown (valid range 0..640)
    bus.tick(4);
    try expect(bus.dma.remaining == 637);
    try expect(bus.video.oam[0] == 42);
}
