// SPDX-License-Identifier: MPL-2.0
//! Special GB cartridge boards: MBC1M multicarts, MMM01, MBC6 and the M161
//! mapper. M161 has no cartridge type of its own, so it is recognised by its
//! header checksum; every ROM image here is borrowed, never copied.
const std = @import("std");
const crc = std.hash.Crc32.hash;

/// Returns the cartridge header to read: `rom` itself, or the final 32 KiB block
/// of a multicart when that block carries cartridge type 0x0b-0x0d and the
/// Nintendo logo. The result is always a subslice of `rom` and is never allocated.
pub fn header(rom: []const u8) []const u8 {
    if (rom.len >= 0x8000) {
        const menu = rom[rom.len - 0x8000 ..];
        const kind = menu[0x147];
        if (kind >= 0x0b and kind <= 0x0d and crc(menu[0x104..0x134]) == 0x46195417) return menu;
    }
    return rom;
}

/// Returns true when the CRC of the 0x0100-0x014F block matches Mani 4 in 1.
pub fn isM161(rom: []const u8) bool {
    // Mani 4 in 1 has no dedicated cartridge type.
    return crc(rom[0x100..0x150]) == 0xa61f3ee1;
}

/// Returns true when `rom` is at least 0xC4000 bytes and repeats the Nintendo logo
/// at 0x40104 and at either 0x80104 or 0xC0104, the layout of MBC1M multicarts.
pub fn isMulticart(rom: []const u8) bool {
    const logo = "\xce\xed\x66\x66";
    return rom.len >= 0xc4000 and std.mem.startsWith(u8, rom[0x40104..], logo) and
        (std.mem.startsWith(u8, rom[0x80104..], logo) or std.mem.startsWith(u8, rom[0xc0104..], logo));
}

/// Size of the external MBC6 flash chip in bytes. The machine never allocates
/// it; hosts attach a buffer of this size at `bus.flash`.
pub const flash_size = 0x100000;

/// Bank latches for the special boards: one ROM bank per half of 0x4000-0x7FFF,
/// one RAM bank per half of 0xA000-0xBFFF and a flash select per half. The struct
/// owns no memory and borrows ROM and RAM only for the duration of a read.
pub const Banks = struct {
    /// First bank of the latched 32 KiB pair (M161) or the MMM01 base.
    base: u16 = 0,
    /// True once the M161 pair or the MMM01 base has been latched.
    locked: bool = false,
    /// Current 8 KiB ROM bank for each half of 0x4000-0x7FFF.
    rom: [2]u8 = .{ 2, 3 },
    /// Current 4 KiB RAM bank for each half of 0xA000-0xBFFF.
    ram: [2]u8 = .{ 0, 1 },
    /// True when that half reads the external flash chip instead of ROM.
    flash: [2]bool = .{ false, false },

    /// Latches the 32 KiB pair selected by the low three bits of `value`. The
    /// M161 board accepts only the first write, so later calls do nothing.
    pub fn selectM161(self: *Banks, value: u8) void {
        if (self.locked) return;
        self.base = (value & 7) * 2;
        self.locked = true;
    }

    /// Decodes one MMM01 write. Before the board locks, writes to 0x2000-0x5FFF
    /// build both halves of `base` and the first write to 0x0000-0x1FFF locks it;
    /// afterwards writes enable RAM, set `upper` to `base + value` and select the
    /// RAM bank. `upper`, `ram` and `enabled` are caller-owned out-parameters.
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

    /// Decodes one MBC6 register write: 0x0000-0x03FF holds the RAM enable,
    /// 0x0400-0x0BFF the two 4 KiB RAM banks, 0x2000/0x3000 each half's ROM bank
    /// and 0x2800/0x3800 each half's flash select.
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

    /// Returns the byte at `addr` of the 0x4000-0x7FFF window from the bank
    /// selected for that half, reading the flash chip when its select bit is set.
    /// `image` (ROM) and `flash_data` are borrowed; an empty slice reads as 0xFF.
    pub fn readMbc6(self: *const Banks, image: []const u8, flash_data: []const u8, addr: u16) u8 {
        const half = (addr >> 13) & 1;
        // Flash reads replace the ROM half; the host keeps that chip after the
        // SRAM bytes in saves. Programming is not modeled.
        const chip = if (self.flash[half]) flash_data else image;
        if (chip.len == 0) return 0xff;
        const index = @as(usize, self.rom[half]) * 0x2000 + (addr & 0x1fff);
        return chip[index % chip.len];
    }

    /// Returns the byte offset within the RAM image for `addr`: the 4 KiB bank
    /// selected for the half containing `addr`, then the low 12 bits of `addr`.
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
