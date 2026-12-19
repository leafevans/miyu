// SPDX-License-Identifier: MPL-2.0
//! GBA save types: 32/64 KiB SRAM, 64/128 KiB flash (unlock/erase state machine),
//! and bit-serial 512 B/8 KiB EEPROM. Type is detected from ROM marker strings;
//! unmarked carts stay in `.auto` and promote lazily from bus behaviour: an
//! SRAM-window access selects SRAM, an `0xAA` unlock write to 0x5555 selects
//! 64 KiB flash (upgraded to 128 KiB when bank 1 is selected), an EEPROM-window access selects
//! EEPROM. Program/erase and EEPROM write-settle windows are modelled: settling
//! flash reads report DQ7 data# polling, EEPROM reads return zero while settling.
const std = @import("std");
const Self = @This();

/// Detected save type. `.auto` = unmarked cart pending (backed by 32 KiB SRAM until first save-bus access).
/// `eeprom512` is provisional until a 14-bit command or wide DMA selects the 8 KiB part.
pub const Kind = enum { none, sram, sram64, flash64, flash128, eeprom512, eeprom8k, auto };

/// Flash program busy window (CPU cycles).
pub const flash_program_cycles: u32 = 650;
/// Flash sector-erase busy window (CPU cycles).
pub const flash_erase_cycles: u32 = 30000;
/// EEPROM write settling window (CPU cycles); also the longest dust window.
pub const eeprom_settle_cycles: u32 = 115000;

kind: Kind = .none,
/// Host hint: CLI picked this kind from a battery image's length (no ROM marker). Runtime probes may
/// refine width; for an inferred kind the exit image follows the detected chip instead of rejecting
/// the size change. Host-local, not snapshotted.
inferred: bool = false,
/// Host hint: an inferred 64 KiB image is ambiguous between SRAM64 and Flash64. Starts as Flash64
/// (historical default); first save-window write resolves it: 0xAA to offset 0x5555 confirms Flash64,
/// any other first store selects SRAM64. Host-local.
ambiguous: bool = false,
/// Backing store sized for the largest part (128 KiB flash); `bytes` exposes only the active region.
data: [0x20000]u8 = @splat(0xff),
/// ROMs over 16 MiB decode only the last 256 bytes of the EEPROM window.
large_rom: bool = false,

/// Flash 128 KiB bank offset, switched via command 0xB0.
bank: usize = 0,
/// Flash command state machine.
flash: enum { idle, unlock, command, program, select } = .idle,
/// 0x80 seen; next command selects chip or sector erase.
erase: bool = false,
/// ID mode: reads return the two manufacturer bytes.
identify: bool = false,

/// EEPROM command = 2-bit opcode + block number + optional data + stop bit; counts bits received so far.
input_bits: u8 = 0,
/// Command direction: 1 reads, 0 writes.
reading: bool = false,
/// Block address, masked to 6 or 14 bits.
block: usize = 0,
/// Address width of current DMA EEPROM command: 6 (512-byte part) or 14 (8 KiB part). Chosen from
/// transfer length, not provisional size, so a wide read can discover the larger part.
address_bits: u8 = 6,
/// 64-bit data word being shifted in or out.
payload: u64 = 0,
/// Bits left in the reply: four dummy bits then the 64 data bits.
output_bits: u8 = 0,
/// Cycles left in the flash/EEPROM settling window (dust); zero when idle.
settle_cycles: u32 = 0,
/// Flash sector (`offset >> 12`) whose reads invert bit 7 while settling;
/// `0xff` marks a chip-wide erase where every sector reports busy.
settling_sector: u8 = 0,
/// Flash DQ6 toggle bit: reads of the settling sector alternate bit 6.
poll_toggle: bool = false,

/// Detects the save type from the ROM's library markers and records whether the
/// ROM is larger than 16 MiB, which narrows EEPROM address decoding. The ROM is
/// borrowed and not retained.
pub fn init(rom: []const u8) Self {
    return .{ .kind = detect(rom), .large_rom = rom.len > 0x1000000 };
}

/// Advances the flash/EEPROM settling window by `cycles` CPU cycles.
pub fn tick(self: *Self, cycles: u32) void {
    self.settle_cycles -|= cycles;
}

fn detect(rom: []const u8) Kind {
    if (std.mem.find(u8, rom, "FLASH1M_V") != null) return .flash128;
    if (std.mem.find(u8, rom, "FLASH512_V") != null or std.mem.find(u8, rom, "FLASH_V") != null) return .flash64;
    if (std.mem.find(u8, rom, "EEPROM_V") != null) return .eeprom512;
    if (std.mem.find(u8, rom, "SRAM_V") != null or std.mem.find(u8, rom, "SRAM_F_V") != null) return .sram;
    // No library marker: wait for a bus access to reveal the save device.
    return .auto;
}

/// Returns this object's save region as a mutable slice: 32/64 KiB SRAM, 64 or
/// 128 KiB flash, or 512 B/8 KiB EEPROM, and an empty slice for `none`. The
/// slice is borrowed and lives as long as the save object.
pub fn bytes(self: *Self) []u8 {
    const len: usize = switch (self.kind) {
        .none => 0,
        // Pending carts keep the historic 32 KiB SRAM backing so saveSize and
        // writeSave stay valid before any save-bus access.
        .auto => 0x8000,
        .sram => 0x8000,
        .sram64 => 0x10000,
        .flash64 => 0x10000,
        .flash128 => 0x20000,
        .eeprom512 => 512,
        .eeprom8k => 8192,
    };
    return self.data[0..len];
}

/// Reads one byte from the save port at `addr` (0x0E000000 or a mirror), using
/// the low 16 address bits. 32 KiB SRAM mirrors through its 64 KiB window,
/// 64 KiB SRAM uses the full window, flash adds the selected bank and
/// unsupported types read as 0xFF.
pub fn read(self: *Self, addr: u32) u8 {
    const offset = addr & 0xffff;
    switch (self.kind) {
        .auto => {
            // The first SRAM-window read selects SRAM.
            self.kind = .sram;
            return self.data[offset & 0x7fff];
        },
        .sram => return self.data[offset & 0x7fff],
        .sram64 => return self.data[offset],
        .flash64, .flash128 => {
            if (self.identify) {
                // Panasonic MN63F805MNP / Sanyo LE26FV10N1TS.
                if (offset == 0) return if (self.kind == .flash64) 0x32 else 0x62;
                if (offset == 1) return if (self.kind == .flash64) 0x1b else 0x13;
            }
            // While a sector is settling, bit 7 reads as its complement (DQ7
            // data# polling) and bit 6 toggles on every read (DQ6 toggle bit)
            // until the erase/program window expires.
            if (self.settle_cycles != 0 and
                (self.settling_sector == 0xff or (offset >> 12) == self.settling_sector))
            {
                const dq7: u8 = (self.data[self.bank + offset] ^ 0x80) & 0x80;
                const dq6: u8 = if (self.poll_toggle) 0x40 else 0;
                self.poll_toggle = !self.poll_toggle;
                return dq7 | dq6;
            }
            return self.data[self.bank + offset];
        },
        else => return 0xff,
    }
}

/// Writes one byte via the save port at `addr`. SRAM stores directly, flash runs its command
/// state machine; EEPROM is bit-serial and uses `writeBit` instead.
pub fn write(self: *Self, addr: u32, v: u8) void {
    const offset = addr & 0xffff;
    switch (self.kind) {
        .auto => {
            // Flash only when the first store is the 0xAA unlock byte at 0x5555
            // (including the 0x0F save-window mirror); any other first store,
            // including other bytes at 0x5555, selects 32 KiB SRAM.
            if ((addr & 0xffff) == 0x5555 and v == 0xaa) {
                self.kind = .flash64;
                self.writeFlash(0x5555, v);
            } else {
                self.kind = .sram;
                self.data[offset & 0x7fff] = v;
            }
        },
        .sram => self.data[offset & 0x7fff] = v,
        .sram64 => self.data[offset] = v,
        .flash64 => {
            if (self.ambiguous) {
                self.ambiguous = false;
                if (offset != 0x5555 or v != 0xaa) {
                    // Unmarked 64 KiB image behaved as SRAM; keep bytes, switch semantics.
                    self.kind = .sram64;
                    self.data[offset] = v;
                    return;
                }
            }
            self.writeFlash(offset, v);
        },
        .flash128 => self.writeFlash(offset, v),
        else => {},
    }
}

// Flash commands arrive as two unlock writes followed by the command byte; any
// other write consumes the state and returns to idle.
fn writeFlash(self: *Self, offset: usize, v: u8) void {
    const state = self.flash;
    self.flash = .idle;
    if (state == .program) {
        // Programming can only clear bits; only an erase restores 0xFF.
        self.data[self.bank + offset] &= v;
        self.settle_cycles = flash_program_cycles;
        // Polling status must appear in the sector actually being programmed,
        // not whichever sector the previous erase/program happened to use.
        self.settling_sector = @intCast((offset >> 12) & 15);
        self.poll_toggle = false;
        return;
    }
    if (v == 0xf0) {
        // 0xF0 resets the part out of ID or erase-pending mode.
        self.identify = false;
        self.erase = false;
        return;
    }
    switch (state) {
        .idle => {
            if (offset == 0x5555 and v == 0xaa) {
                self.flash = .unlock;
            } else self.erase = false;
        },
        .unlock => {
            if (offset == 0x2aaa and v == 0x55) {
                self.flash = .command;
            } else self.erase = false;
        },
        .command => {
            if (self.identify) return;
            if (self.erase) {
                self.erase = false;
                // 0x10 erases the whole part, 0x30 one 4 KiB sector.
                if (v == 0x10 and offset == 0x5555) {
                    @memset(self.bytes(), 0xff);
                    // Chip erase is the longest flash operation; every sector
                    // reports DQ7/DQ6 busy until its settle window expires.
                    self.settling_sector = 0xff;
                    self.settle_cycles = flash_erase_cycles;
                    self.poll_toggle = false;
                } else if (v == 0x30) {
                    const sector = self.bank + (offset & 0xf000);
                    @memset(self.data[sector..][0..4096], 0xff);
                    self.settling_sector = @intCast((offset >> 12) & 15);
                    self.settle_cycles = flash_erase_cycles;
                    self.poll_toggle = false;
                }
                return;
            }
            if (offset != 0x5555) return;
            switch (v) {
                0x90 => self.identify = true,
                0x80 => self.erase = true,
                0xa0 => self.flash = .program,
                0xb0 => self.flash = .select,
                else => {},
            }
        },
        .select => {
            // 0xB0 selects a 64 KiB bank; only cell 0 with value 0 or 1 is decoded.
            // Selecting bank 1 on a 64 KiB part reveals the 128 KiB chip.
            if (offset == 0 and v <= 1) {
                if (v == 1 and self.kind == .flash64) self.kind = .flash128;
                if (self.kind == .flash128) self.bank = @as(usize, v) << 16;
            }
        },
        .program => unreachable,
    }
}

fn serial(self: *const Self) bool {
    return self.kind == .eeprom512 or self.kind == .eeprom8k;
}

/// True once EEPROM has been selected. `.auto` is not serial yet, even though
/// its window is used to detect EEPROM DMA and 16-bit stores.
pub fn isSerial(self: *const Self) bool {
    return self.serial();
}

/// Returns whether `addr` hits the serial EEPROM window at 0x0D000000. ROMs
/// above 16 MiB decode only the last 256 bytes of that window.
pub fn isEeprom(self: *const Self, addr: u32) bool {
    return (self.serial() or self.kind == .auto) and addr >> 24 == 0x0d and (!self.large_rom or addr >= 0x0dffff00);
}

/// Called once per EEPROM DMA transfer (not per halfword): `count` selects
/// the 6- or 14-bit address field and starts a new command. 6-bit identifies
/// the 512-byte part (correcting an earlier wide probe pre-serialization);
/// 14-bit reads may still upgrade on high-block data. Other lengths are
/// ignored, leaving a pending 68-bit reply intact.
pub fn dmaCount(self: *Self, count: u32) void {
    // Any DMA3 transfer into the EEPROM window selects EEPROM.
    if (self.kind == .auto) {
        self.kind = .eeprom512;
        self.address_bits = 6;
        self.input_bits = 0;
        self.output_bits = 0;
    }
    if (!self.serial()) return;
    switch (count) {
        9, 73 => {
            self.address_bits = 6;
            self.kind = .eeprom512;
        },
        17 => self.address_bits = 14,
        81 => {
            self.address_bits = 14;
            self.kind = .eeprom8k;
        },
        else => return, // Leave the 68-bit response intact.
    }
    self.input_bits = 0;
    self.output_bits = 0;
}

/// Shifts one bit into the EEPROM command: a two-bit opcode, a 6- or 14-bit
/// block address, then 64 data bits on a write, terminated by a 0 stop bit.
/// A read reply is latched when the stop bit arrives.
pub fn writeBit(self: *Self, v: u16) void {
    // A 16-bit store into the EEPROM window promotes a pending cartridge.
    if (self.kind == .auto) self.kind = .eeprom512;
    if (!self.serial()) return;
    const bit = v & 1;
    const header: u8 = 2 + self.address_bits;
    const pos = self.input_bits;
    if (pos == 0) {
        if (bit == 0) return;
        self.output_bits = 0;
        self.block = 0;
        self.payload = 0;
    } else if (pos == 1) {
        self.reading = bit != 0;
    } else if (pos < header) {
        // Top four bits of a 14-bit block address are unused.
        self.block = ((self.block << 1) | bit) & 0x3ff;
    } else if (!self.reading and pos < header + 64) {
        self.payload = (self.payload << 1) | bit;
        // Each written data bit restarts the EEPROM settle window.
        self.settle_cycles = eeprom_settle_cycles;
    } else {
        self.input_bits = 0;
        if (bit != 0) return;
        // A 512-byte part has only 64 blocks; a higher 14-bit address reveals
        // the 8 KiB part. Keep the low 512 bytes; the rest stays erased (0xff).
        if (self.kind == .eeprom512 and self.block >= 64) self.kind = .eeprom8k;
        const page = self.data[self.block * 8 ..][0..8];
        if (self.reading) {
            self.payload = std.mem.readInt(u64, page, .big);
            self.output_bits = 68;
        } else {
            std.mem.writeInt(u64, page, self.payload, .big);
        }
        return;
    }
    self.input_bits += 1;
}

/// Shifts one bit out of the EEPROM read reply. Returns 1 while no reply is
/// queued; a queued reply is four dummy zero bits followed by the 64 data bits,
/// most significant first.
pub fn readBit(self: *Self) u16 {
    // While a write settles an idle EEPROM port reads 0; it returns 1 when ready.
    if (self.output_bits == 0) return if (self.settle_cycles != 0) 0 else 1;
    self.output_bits -= 1;
    if (self.output_bits >= 64) return 0;
    return @intCast((self.payload >> @intCast(self.output_bits)) & 1);
}

const expect = std.testing.expect;

test "SRAM markers stay explicit and mirror 32 KiB" {
    for ([_][]const u8{ "SRAM_F_V103", "SRAM_V110" }) |rom| {
        var save = init(rom);
        try expect(save.kind == .sram and save.bytes().len == 32768);
        save.write(0x0e008001, 0x42);
        try expect(save.read(1) == 0x42);
        try expect(!save.isEeprom(0x0dffffff));
    }
}

test "unmarked cartridges stay pending until the first save-bus access" {
    var save = init("unknown");
    try expect(save.kind == .auto and save.bytes().len == 32768);
    try expect(!save.isSerial());
    // A read in the SRAM window selects 32 KiB SRAM.
    try expect(save.read(0x0e001234) == 0xff);
    try expect(save.kind == .sram);
    save.write(0x0e008001, 0x42);
    try expect(save.read(1) == 0x42);
    // An ordinary first write selects SRAM even through the 0x0F mirror.
    save = init("unknown");
    save.write(0x0f000001, 0x34);
    try expect(save.kind == .sram and save.read(1) == 0x34);
    // SRAM markers remain explicit and never enter the pending state.
    for ([_][]const u8{ "SRAM_F_V103", "SRAM_V110" }) |rom| {
        var marked = init(rom);
        try expect(marked.kind == .sram);
        marked.write(0x0e005555, 0xaa);
        try expect(marked.kind == .sram);
    }
}

test "inferred 64 KiB image disambiguates Flash64 and SRAM64 on first write" {
    // Non-unlock first store selects 64 KiB SRAM, keeping loaded bytes.
    var sram: Self = .{ .kind = .flash64, .inferred = true, .ambiguous = true };
    sram.data[0x1234] = 0x5a;
    sram.data[0x5555] = 0xcc;
    sram.write(0x0e001234, 0x77);
    try expect(sram.kind == .sram64 and !sram.ambiguous and sram.inferred);
    try expect(sram.read(0x1234) == 0x77);
    try expect(sram.read(0x5555) == 0xcc);
    sram.write(0x0e00ffff, 0x99);
    try expect(sram.read(0xffff) == 0x99);
    // First flash unlock store confirms Flash64 and is a command, not save data.
    var flash: Self = .{ .kind = .flash64, .inferred = true, .ambiguous = true };
    flash.data[0x5555] = 0x11;
    flash.write(0x0e005555, 0xaa);
    try expect(flash.kind == .flash64 and !flash.ambiguous and flash.inferred);
    try expect(flash.flash == .unlock);
    try expect(flash.data[0x5555] == 0x11);
    // Once confirmed, later ordinary writes aren't misread as SRAM.
    flash.write(0x0e001000, 0x33);
    try expect(flash.kind == .flash64 and flash.flash == .idle);
}

test "unmarked cartridges detect EEPROM from a window write or DMA" {
    // CPU 16-bit stores: only the first serial bit is needed to promote.
    var save = init("unmarked homebrew");
    try expect(save.kind == .auto and save.bytes().len == 32768);
    try expect(save.isEeprom(0x0d000000) and !save.isEeprom(0x0cfffffe));
    save.writeBit(1);
    try expect(save.kind == .eeprom512 and save.bytes().len == 512);
    try expect(save.isSerial());
    save.writeBit(0); // write opcode
    save.sendBits(3, 6); // block 3
    const value: u64 = 0x0123456789abcdef;
    save.sendBits(value, 64);
    save.writeBit(0); // stop bit commits the block
    try expect(std.mem.readInt(u64, save.data[24..][0..8], .big) == value);
    // DMA: the transfer count selects the part width and promotes on the first beat.
    save = init("unmarked homebrew");
    save.dmaCount(9);
    try expect(save.kind == .eeprom512 and save.address_bits == 6);
    save.dmaCount(81);
    try expect(save.kind == .eeprom8k and save.address_bits == 14);
    // Large ROMs still narrow the window to its last 256 bytes.
    save = init("unmarked homebrew");
    save.large_rom = true;
    try expect(!save.isEeprom(0x0dfffefe) and save.isEeprom(0x0dffff00));
}

test "unmarked cartridges detect Flash at 0x0E005555 and upgrade on bank 1" {
    var save = init("unmarked homebrew");
    try expect(save.kind == .auto);
    save.write(0x0e005555, 0xaa);
    try expect(save.kind == .flash64 and save.bytes().len == 0x10000);
    save.write(0x0e002aaa, 0x55);
    save.write(0x0e005555, 0xa0);
    save.write(0x0e000123, 0x5a);
    save.write(0x0e005555, 0xaa);
    save.write(0x0e002aaa, 0x55);
    save.write(0x0e005555, 0xa0);
    save.write(0x0e000123, 0xa5);
    // Programming only clears bits; DQ7 reads inverted while the 650-cycle
    // program window is active (sector 0 is the default settling sector).
    try expect(save.settle_cycles == flash_program_cycles);
    try expect(save.read(0x0123) == 0x80);
    settle(&save);
    try expect(save.read(0x0123) == 0x00);
    // Selecting bank 0 does not widen a 64 KiB part.
    save.write(0x0e005555, 0xaa);
    save.write(0x0e002aaa, 0x55);
    save.write(0x0e005555, 0xb0);
    save.write(0x0e000000, 0);
    try expect(save.kind == .flash64 and save.bank == 0);
    // Bank 1 reveals the 128 KiB chip and maps the upper 64 KiB.
    save.write(0x0e005555, 0xaa);
    save.write(0x0e002aaa, 0x55);
    save.write(0x0e005555, 0xb0);
    save.write(0x0e000000, 1);
    try expect(save.kind == .flash128 and save.bytes().len == 0x20000 and save.bank == 0x10000);
    try expect(save.read(0x0123) == 0xff);
    save.write(0x0e005555, 0xaa);
    save.write(0x0e002aaa, 0x55);
    save.write(0x0e005555, 0xa0);
    save.write(0x0e000123, 0x34);
    try expect(save.read(0x0123) == 0x80 and save.data[0x10123] == 0x34);
    settle(&save);
    try expect(save.read(0x0123) == 0x34);
    // Back to bank 0: the original lower-bank byte stays.
    save.write(0x0e005555, 0xaa);
    save.write(0x0e002aaa, 0x55);
    save.write(0x0e005555, 0xb0);
    save.write(0x0e000000, 0);
    try expect(save.kind == .flash128 and save.bank == 0 and save.read(0x0123) == 0x00);
}

test "64 KiB SRAM uses the whole save window without mirroring" {
    var save = init("unknown");
    save.kind = .sram64;
    try expect(save.bytes().len == 0x10000);
    save.write(0x0e000001, 0x12);
    save.write(0x0e008001, 0x34);
    try expect(save.read(1) == 0x12 and save.read(0x8001) == 0x34);
    save.write(0x0e00ffff, 0x56);
    try expect(save.read(0xffff) == 0x56 and save.bytes()[0xffff] == 0x56);
}

fn settle(save: *Self) void {
    while (save.settle_cycles != 0) save.tick(255);
}

fn unlock(save: *Self, addr: u32, value: u8) void {
    save.write(0x5555, 0xaa);
    save.write(0x2aaa, 0x55);
    save.write(addr, value);
}

test "flash ID mode and byte programming require unlock" {
    for ([_][]const u8{ "FLASH_V123", "FLASH512_V131" }) |rom| {
        var save = init(rom);
        try expect(save.bytes().len == 65536);
        save.write(0x5555, 0xa0);
        save.write(0, 0);
        try expect(save.read(0) == 0xff);
        save.unlock(0x5555, 0x90);
        try expect(save.read(0) == 0x32 and save.read(1) == 0x1b);
        save.unlock(0x5555, 0xf0);
        save.unlock(0x5555, 0xa0);
        save.write(0, 0xf0);
        // DQ7 is inverted for the 650-cycle program window, then shows the byte.
        try expect(save.read(0) == 0x00);
        settle(&save);
        try expect(save.read(0) == 0xf0);
    }
}

test "flash sector erase is bank local, chip erase covers both banks" {
    var save = init("cart FLASH1M_V103");
    try expect(save.bytes().len == 131072);
    save.unlock(0x5555, 0xa0);
    save.write(0x1fff, 0x12);
    settle(&save); // let the sector-1 program finish before switching banks
    save.unlock(0x5555, 0xb0);
    save.write(0, 1);
    try expect(save.read(0x1fff) == 0xff);
    save.unlock(0x5555, 0xa0);
    save.write(0x1fff, 0x34);
    save.unlock(0x5555, 0xa0);
    save.write(0x2000, 0x56);
    save.unlock(0x5555, 0x80);
    save.unlock(0x1000, 0x30);
    // The erased sector 1 reports DQ7 = 0 while its 30,000-cycle erase settles.
    try expect(save.settle_cycles == flash_erase_cycles and save.settling_sector == 1);
    try expect(save.read(0x1fff) == 0x00 and save.read(0x2000) == 0x56);
    settle(&save);
    try expect(save.read(0x1fff) == 0xff and save.read(0x2000) == 0x56);
    save.unlock(0x5555, 0xb0);
    save.write(0, 0);
    try expect(save.read(0x1fff) == 0x12);
    save.unlock(0x5555, 0x80);
    save.unlock(0x5555, 0x10);
    // Chip erase is busy (all sectors report DQ polling) until it settles.
    try expect(save.settling_sector == 0xff and save.settle_cycles == flash_erase_cycles);
    try expect(save.bytes()[0x12000] == 0xff);
    settle(&save);
    try expect(save.read(0x1fff) == 0xff and save.read(0x12000) == 0xff);
}

fn sendBits(save: *Self, value: u64, count: u8) void {
    for (0..count) |i| save.writeBit(@truncate(value >> @intCast(count - i - 1)));
}

test "flash program and sector-erase windows gate DQ7 polling" {
    var save = init("cart FLASH_V123");
    // Program one byte in sector 0: busy reads report DQ7 inverted for 650 cycles.
    save.unlock(0x5555, 0xa0);
    save.write(0x0200, 0x12);
    try expect(save.settle_cycles == flash_program_cycles);
    try expect(save.read(0x0200) == 0x80 and save.read(0x1200) == 0xff);
    save.tick(649);
    // DQ6 toggles on consecutive busy reads: bit 7 stays inverted, bit 6 flips.
    try expect(save.read(0x0200) == 0xc0);
    save.tick(1);
    try expect(save.read(0x0200) == 0x12 and save.settle_cycles == 0);

    // A sector erase clears immediately and holds DQ7 low in that sector only.
    save.unlock(0x5555, 0xa0);
    save.write(0x1ff0, 0x34);
    settle(&save);
    save.unlock(0x5555, 0x80);
    save.unlock(0x1000, 0x30);
    try expect(save.settling_sector == 1 and save.settle_cycles == flash_erase_cycles);
    try expect(save.read(0x1000) == 0x00);
    try expect(save.read(0x1ff0) == 0x40); // DQ6 toggled by the previous read
    try expect(save.read(0x2000) == 0xff and save.read(0x0ff0) == 0xff);
    save.tick(659);
    try expect(save.read(0x1ff0) == 0x00);
    save.tick(29341);
    try expect(save.read(0x1ff0) == 0xff and save.settle_cycles == 0);

    // A program after an erase polls the settling sector; other sectors stay live.
    save.unlock(0x5555, 0xa0);
    save.write(0x1000, 0x7f);
    try expect(save.read(0x1000) == 0x80 and save.read(0x2000) == 0xff);
    settle(&save);
    try expect(save.read(0x1000) == 0x7f);
}

test "flash program polling follows its own sector and chip erase marks all sectors busy" {
    var save = init("cart FLASH1M_V103");
    save.data[0] = 0x55; // unrelated sector 0 byte
    save.unlock(0x5555, 0xa0);
    save.write(0x1000, 0x7f); // program sector 1
    try expect(save.settling_sector == 1 and save.settle_cycles == flash_program_cycles);
    try expect(save.read(0x1000) == 0x80); // sector 1: DQ7 inverted, DQ6 low
    try expect(save.read(0x0000) == 0x55); // sector 0 is not busy
    try expect(save.read(0x1000) == 0xc0); // DQ6 toggled on the next busy read
    settle(&save);
    try expect(save.read(0x1000) == 0x7f);
    // A new program in sector 0 must not inherit settling_sector = 1.
    save.unlock(0x5555, 0xa0);
    save.write(0x0200, 0x0f);
    try expect(save.settling_sector == 0);
    try expect(save.read(0x0200) == 0x80 and save.read(0x1000) == 0x7f);
    settle(&save);
    try expect(save.read(0x0200) == 0x0f);
    // Chip erase reports DQ7/DQ6 busy from every sector until it settles.
    save.unlock(0x5555, 0x80);
    save.unlock(0x5555, 0x10);
    try expect(save.settling_sector == 0xff and save.settle_cycles == flash_erase_cycles);
    try expect(save.read(0x0000) == 0x00);
    try expect(save.read(0x1000) == 0x40);
    settle(&save);
    try expect(save.read(0x0000) == 0xff and save.read(0x1000) == 0xff);
}

test "unmarked flash detection accepts the 0x0F mirror only on the 0xAA unlock byte" {
    var save = init("unmarked flash homebrew");
    try expect(save.kind == .auto);
    save.write(0x0f005555, 0xaa);
    try expect(save.kind == .flash64 and save.flash == .unlock);
    // A first SRAM store that happens to land at 0x5555 with another value must
    // select SRAM and keep its byte, not be consumed as a failed flash unlock.
    var sram = init("unmarked sram homebrew");
    sram.write(0x0e005555, 0x00);
    try expect(sram.kind == .sram);
    sram.write(0x0e000123, 0x5a);
    try expect(sram.read(0x0e000123) == 0x5a);
}

test "EEPROM DMA command widths, block order and four dummy bits" {
    for ([_]u8{ 6, 14 }) |width| {
        var save = init("EEPROM_V124");
        try expect(save.isEeprom(0x0d000000) and !save.isEeprom(0x0cfffffe));
        save.large_rom = true;
        try expect(!save.isEeprom(0x0dfffefe) and save.isEeprom(0x0dffff00));
        const size: usize = if (width == 6) 512 else 8192;
        const value = 0x8123456789abcdef;
        save.dmaCount(width + 67);
        try expect(save.bytes().len == size);
        save.sendBits(2, 2);
        save.sendBits(0x3fff, width);
        save.sendBits(value, 64);
        try expect(save.bytes()[size - 8] == 0xff);
        save.writeBit(0);
        // The EEPROM port reads 0 while the write settles and 1 when ready.
        try expect(save.settle_cycles == eeprom_settle_cycles);
        try expect(save.readBit() == 0);
        settle(&save);
        try expect(save.readBit() == 1);
        try expect(save.bytes()[size - 8] == 0x81 and save.bytes()[size - 1] == 0xef);
        save.dmaCount(width + 3);
        save.sendBits(3, 2);
        save.sendBits(size / 8 - 1, width);
        save.writeBit(0);
        save.dmaCount(68);
        for (0..4) |_| try expect(save.readBit() == 0);
        var result: u64 = 0;
        for (0..64) |_| result = (result << 1) | save.readBit();
        try expect(result == value and save.readBit() == 1);
    }
}

test "EEPROM read and write above 512 bytes upgrade to the 8 KiB part" {
    const value: u64 = 0x0123456789abcdef;
    for ([_]bool{ true, false }) |reading| {
        var save = init("EEPROM_V124");
        try expect(save.kind == .eeprom512);
        save.data[0] = 0x5a;
        save.data[511] = 0xa5;
        save.dmaCount(17); // 14-bit read/write command on the provisional part
        try expect(save.kind == .eeprom512 and save.address_bits == 14);
        save.writeBit(1);
        save.writeBit(if (reading) 1 else 0);
        save.sendBits(0x40, 14); // block 64 = byte offset 512
        if (reading) {
            save.writeBit(0);
            try expect(save.kind == .eeprom8k and save.bytes().len == 8192);
            try expect(save.data[0] == 0x5a and save.data[511] == 0xa5);
            for (0..4) |_| try expect(save.readBit() == 0);
            var result: u64 = 0;
            for (0..64) |_| result = (result << 1) | save.readBit();
            try expect(result == 0xffffffffffffffff);
        } else {
            save.sendBits(value, 64);
            save.writeBit(0);
            try expect(save.kind == .eeprom8k and save.bytes().len == 8192);
            try expect(save.data[0] == 0x5a and save.data[511] == 0xa5);
            try expect(std.mem.readInt(u64, save.data[512..][0..8], .big) == value);
        }
    }
}

test "narrow EEPROM DMA commands correct a provisional 8 KiB part" {
    var save = init("EEPROM_V124");
    save.dmaCount(17); // 14-bit read command keeps the part provisional
    try std.testing.expect(save.kind == .eeprom512 and save.address_bits == 14);
    save.kind = .eeprom8k; // as if a wide battery image had been loaded
    save.dmaCount(9); // a 6-bit read command identifies the 512-byte chip
    try std.testing.expect(save.kind == .eeprom512 and save.address_bits == 6);
    save.kind = .eeprom8k;
    save.dmaCount(73); // likewise for a 6-bit write command
    try std.testing.expect(save.kind == .eeprom512 and save.address_bits == 6);
    save.dmaCount(81);
    try std.testing.expect(save.kind == .eeprom8k and save.address_bits == 14);
}

test "EEPROM writes settle for 115000 cycles before readBit reports ready" {
    var save = init("EEPROM_V124");
    try expect(save.readBit() == 1); // idle part reports ready
    save.dmaCount(73); // 6-bit block write
    save.sendBits(2, 2);
    save.sendBits(3, 6);
    const value: u64 = 0x0123456789abcdef;
    save.sendBits(value, 64);
    try expect(save.settle_cycles == eeprom_settle_cycles);
    try expect(save.readBit() == 0);
    save.writeBit(0); // stop bit commits the block
    try expect(save.readBit() == 0);
    try expect(std.mem.readInt(u64, save.data[24..][0..8], .big) == value);
    save.tick(255);
    try expect(save.readBit() == 0);
    settle(&save);
    try expect(save.readBit() == 1);
    // Starting a read command while idle returns the four dummy bits and data.
    save.dmaCount(9 + 64); // 6-bit read command length (73)
    save.sendBits(3, 2);
    save.sendBits(3, 6);
    save.writeBit(0);
    for (0..4) |_| try expect(save.readBit() == 0);
    var result: u64 = 0;
    for (0..64) |_| result = (result << 1) | save.readBit();
    try expect(result == value);
}
