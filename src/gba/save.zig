// SPDX-License-Identifier: MPL-2.0

const std = @import("std");
const Self = @This();

pub const Kind = enum { none, sram, flash64, flash128, eeprom512, eeprom8k };

kind: Kind = .none,
data: [0x20000]u8 = @splat(0xff),
large_rom: bool = false,

bank: usize = 0,
flash: enum { idle, unlock, command, program, select } = .idle,
erase: bool = false,
identify: bool = false,

// EEPROM transmits a two-bit opcode, a block number, optional data and a stop bit.
input_bits: u8 = 0,
reading: bool = false,
block: usize = 0,
payload: u64 = 0,
output_bits: u8 = 0,

pub fn init(rom: []const u8) Self {
    return .{ .kind = detect(rom), .large_rom = rom.len > 0x1000000 };
}

fn detect(rom: []const u8) Kind {
    if (std.mem.find(u8, rom, "FLASH1M_V") != null) return .flash128;
    if (std.mem.find(u8, rom, "FLASH512_V") != null or std.mem.find(u8, rom, "FLASH_V") != null) return .flash64;
    if (std.mem.find(u8, rom, "EEPROM_V") != null) return .eeprom512;
    // SRAM_V, SRAM_F_V and unmarked cartridges.
    return .sram;
}

pub fn bytes(self: *Self) []u8 {
    const len: usize = switch (self.kind) {
        .none => 0,
        .sram => 0x8000,
        .flash64 => 0x10000,
        .flash128 => 0x20000,
        .eeprom512 => 512,
        .eeprom8k => 8192,
    };
    return self.data[0..len];
}

pub fn read(self: *Self, addr: u32) u8 {
    const offset = addr & 0xffff;
    switch (self.kind) {
        .sram => return self.data[offset & 0x7fff],
        .flash64, .flash128 => {
            if (self.identify) {
                // Panasonic MN63F805MNP / Sanyo LE26FV10N1TS.
                if (offset == 0) return if (self.kind == .flash64) 0x32 else 0x62;
                if (offset == 1) return if (self.kind == .flash64) 0x1b else 0x13;
            }
            return self.data[self.bank + offset];
        },
        else => return 0xff,
    }
}

pub fn write(self: *Self, addr: u32, v: u8) void {
    const offset = addr & 0xffff;
    switch (self.kind) {
        .sram => self.data[offset & 0x7fff] = v,
        .flash64, .flash128 => self.writeFlash(offset, v),
        else => {},
    }
}

fn writeFlash(self: *Self, offset: usize, v: u8) void {
    const state = self.flash;
    self.flash = .idle;
    if (state == .program) {
        self.data[self.bank + offset] &= v;
        return;
    }
    if (v == 0xf0) {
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
                if (v == 0x10 and offset == 0x5555) {
                    @memset(self.bytes(), 0xff);
                } else if (v == 0x30) {
                    const sector = self.bank + (offset & 0xf000);
                    @memset(self.data[sector..][0..4096], 0xff);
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
            if (self.kind == .flash128 and offset == 0 and v <= 1) self.bank = @as(usize, v) << 16;
        },
        .program => unreachable,
    }
}

fn serial(self: *const Self) bool {
    return self.kind == .eeprom512 or self.kind == .eeprom8k;
}

pub fn isEeprom(self: *const Self, addr: u32) bool {
    return self.serial() and addr >> 24 == 0x0d and (!self.large_rom or addr >= 0x0dffff00);
}

/// Called once before a DMA transfer to EEPROM, not once per halfword.
pub fn dmaCount(self: *Self, count: u32) void {
    if (!self.serial()) return;
    switch (count) {
        9, 73 => self.kind = .eeprom512,
        17, 81 => self.kind = .eeprom8k,
        else => return, // In particular, leave the 68-bit response intact.
    }
    self.input_bits = 0;
    self.output_bits = 0;
}

pub fn writeBit(self: *Self, v: u16) void {
    if (!self.serial()) return;
    const bit = v & 1;
    const header: u8 = if (self.kind == .eeprom512) 8 else 16;
    const pos = self.input_bits;
    if (pos == 0) {
        if (bit == 0) return;
        self.output_bits = 0;
        self.block = 0;
        self.payload = 0;
    } else if (pos == 1) {
        self.reading = bit != 0;
    } else if (pos < header) {
        // The top four bits of a 14-bit block address are unused.
        self.block = ((self.block << 1) | bit) & 0x3ff;
    } else if (!self.reading and pos < header + 64) {
        self.payload = (self.payload << 1) | bit;
    } else {
        self.input_bits = 0;
        if (bit != 0) return;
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

pub fn readBit(self: *Self) u16 {
    if (self.output_bits == 0) return 1;
    self.output_bits -= 1;
    if (self.output_bits >= 64) return 0;
    return @intCast((self.payload >> @intCast(self.output_bits)) & 1);
}

const expect = std.testing.expect;

test "SRAM markers and fallback mirror 32 KiB" {
    for ([_][]const u8{ "SRAM_F_V103", "SRAM_V110", "unknown" }) |rom| {
        var save = init(rom);
        try expect(save.kind == .sram and save.bytes().len == 32768);
        save.write(0x0e008001, 0x42);
        try expect(save.read(1) == 0x42);
        try expect(!save.isEeprom(0x0dffffff));
    }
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
        try expect(save.read(0) == 0xf0);
    }
}

test "flash sector erase is bank local, chip erase covers both banks" {
    var save = init("cart FLASH1M_V103");
    try expect(save.bytes().len == 131072);
    save.unlock(0x5555, 0xa0);
    save.write(0x1fff, 0x12);
    save.unlock(0x5555, 0xb0);
    save.write(0, 1);
    try expect(save.read(0x1fff) == 0xff);
    save.unlock(0x5555, 0xa0);
    save.write(0x1fff, 0x34);
    save.unlock(0x5555, 0xa0);
    save.write(0x2000, 0x56);
    save.unlock(0x5555, 0x80);
    save.unlock(0x1000, 0x30);
    try expect(save.read(0x1fff) == 0xff and save.read(0x2000) == 0x56);
    save.unlock(0x5555, 0xb0);
    save.write(0, 0);
    try expect(save.read(0x1fff) == 0x12);
    save.unlock(0x5555, 0x80);
    save.unlock(0x5555, 0x10);
    try expect(save.read(0x1fff) == 0xff and save.bytes()[0x12000] == 0xff);
}

fn sendBits(save: *Self, value: u64, count: u8) void {
    for (0..count) |i| save.writeBit(@truncate(value >> @intCast(count - i - 1)));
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
