// SPDX-License-Identifier: MPL-2.0
// Mapper behavior based on mGBA gb/mbc.c, gb/mbc/{licensed,mbc}.c and overrides.c.
// Copyright (c) 2013-2016 Jeffrey Pfau
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at http://mozilla.org/MPL/2.0/.

const std = @import("std");
const crc = std.hash.Crc32.hash;

pub fn header(rom: []const u8) []const u8 {
    if (rom.len >= 0x8000) {
        const menu = rom[rom.len - 0x8000 ..];
        if (menu[0x147] >= 0x0b and menu[0x147] <= 0x0d and crc(menu[0x104..0x134]) == 0x46195417) return menu;
    }
    return rom;
}

pub fn isM161(rom: []const u8) bool {
    // Mani 4 in 1 has no dedicated cartridge type.
    return crc(rom[0x100..0x150]) == 0xa61f3ee1;
}

pub fn isMulticart(rom: []const u8) bool {
    const logo = "\xce\xed\x66\x66";
    return rom.len >= 0xc4000 and std.mem.startsWith(u8, rom[0x40104..], logo) and
        (std.mem.startsWith(u8, rom[0x80104..], logo) or std.mem.startsWith(u8, rom[0xc0104..], logo));
}

pub const flash_size = 0x100000;

pub const Banks = struct {
    base: u16 = 0,
    locked: bool = false,
    rom: [2]u8 = .{ 2, 3 },
    ram: [2]u8 = .{ 0, 1 },
    flash: [2]bool = .{ false, false },

    pub fn selectM161(self: *Banks, value: u8) void {
        if (self.locked) return;
        self.base = (value & 7) * 2;
        self.locked = true;
    }

    pub fn selectMmm01(self: *Banks, addr: u16, value: u8, upper: *u16, ram: *u8, enabled: *bool) void {
        if (!self.locked) {
            switch (addr >> 13) {
                0 => self.locked = true,
                1 => self.base = (self.base & 0x180) | (value & 0x7f),
                2 => self.base = (self.base & 0x7f) | (@as(u16, value & 0x30) << 3),
                else => {},
            }
            return;
        }
        switch (addr >> 13) {
            0 => enabled.* = value == 10,
            1 => upper.* = self.base +% value,
            2 => ram.* = value,
            else => {},
        }
    }

    pub fn selectMbc6(self: *Banks, addr: u16, value: u8, enabled: *bool) void {
        const half = (addr >> 12) & 1;
        switch (addr) {
            0...0x3ff => if (value == 0 or value == 10) {
                enabled.* = value == 10;
            },
            0x400...0x7ff => self.ram[0] = value & 7,
            0x800...0xbff => self.ram[1] = value & 7,
            0x2000...0x27ff, 0x3000...0x37ff => self.rom[half] = value & 127,
            0x2800...0x2fff, 0x3800...0x3fff => self.flash[half] = value & 8 != 0,
            else => {},
        }
    }

    pub fn readMbc6(self: *const Banks, image: []const u8, flash_data: []const u8, addr: u16) u8 {
        const half = (addr >> 13) & 1;
        // Flash follows SRAM in the battery image. Programming is not modeled.
        const chip = if (self.flash[half]) flash_data else image;
        if (chip.len == 0) return 0xff;
        const index = @as(usize, self.rom[half]) * 0x2000 + (addr & 0x1fff);
        return chip[index % chip.len];
    }

    pub fn ramIndex(self: *const Banks, addr: u16) usize {
        return @as(usize, self.ram[(addr >> 12) & 1]) * 0x1000 + (addr & 0xfff);
    }
};

test "M161 selects a single 32 KiB pair until reset" {
    var banks: Banks = .{};
    banks.selectM161(0xfe);
    banks.selectM161(1);
    try std.testing.expect(banks.base == 12 and banks.locked);
}

test "MMM01 preserves both halves of the base before lock" {
    var banks: Banks = .{};
    var upper: u16 = 511;
    var ram: u8 = 0;
    var enabled = false;
    banks.selectMmm01(0x4000, 0x30, &upper, &ram, &enabled);
    banks.selectMmm01(0x2000, 0x8c, &upper, &ram, &enabled);
    banks.selectMmm01(0, 0x40, &upper, &ram, &enabled);
    banks.selectMmm01(0x2000, 3, &upper, &ram, &enabled);
    try std.testing.expect(banks.base == 0x18c and upper == 0x18f);
}
