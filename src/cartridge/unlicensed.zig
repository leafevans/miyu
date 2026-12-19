// SPDX-License-Identifier: MPL-2.0
//! Unlicensed and bootleg GB cartridge mappers. Detection is heuristic (header
//! checksums and logo bytes), so a damaged or missing header needs an explicit
//! override. ROM and RAM stay owned by the caller.
const std = @import("std");

/// Board families emulated by `Mapper`.
pub const Kind = enum {
    /// Wisdom Tree: 0x0000-0x3FFF writes select the bank pair via 6 address bits.
    wisdom_tree,
    /// Sachen MMC1: 0x0100-0x01FF overlay, dropped after 49 accesses.
    sachen_mmc1,
    /// Sachen MMC2: as MMC1, but the overlay applies only in the CGB lock state.
    sachen_mmc2,
    /// Sintax: bank permutation latched at 0x5x10; XOR keys at 0x7020-0x705F.
    sintax,
    /// BBD: data bit permutation, plus bank permutation in some modes.
    bbd,
    /// Hitek: data/bank permutations chosen by writes to 0x2001 and 0x2080.
    hitek,
    /// GGB81: data bit permutation only; banks pass through.
    ggb81,
    /// Li Cheng: writes from 0x2101-0x2FFF are ignored.
    li_cheng,
    /// PKJD: RAM banks 8+ address a two-register arithmetic coprocessor.
    pkjd,
    /// NT old1: 5-bit bank numbers, optional bank bit swapping.
    nt_old1,
    /// NT old2: 8-bit bank numbers, optional bank bit swapping and rumble.
    nt_old2,
    /// NT new: a 0x1400 write splits 0x4000-0x7FFF into independent halves.
    nt_new,
};

/// Cartridge RAM size in bytes for `kind`: 0 for boards with no save RAM,
/// never below 0x2000 for NT old multicarts.
pub fn ramSize(kind: Kind, header_size: usize) usize {
    return switch (kind) {
        .wisdom_tree, .sachen_mmc1, .sachen_mmc2 => 0,
        // Reserve optional multicart RAM before the game selects it.
        .nt_old1, .nt_old2 => @max(header_size, 0x2000),
        else => header_size,
    };
}

/// Board family of `rom`, or null if none matches. Images under 32 KiB aren't
/// examined. Heuristics: Wisdom Tree string, known header CRCs, Sachen logo.
pub fn detect(rom: []const u8) ?Kind {
    if (rom.len < 0x8000) return null;
    if (rom[0x14d] == 0xe7 and std.mem.allEqual(u8, rom[0xf0..0x100], 0) and
        std.mem.allEqual(u8, rom[0x134..0x14c], 0))
    {
        for (0x300..rom.len - 10) |i| {
            if (std.mem.eql(u8, rom[i..][0..6], "WISDOM") and
                std.mem.eql(u8, rom[i + 7 ..][0..4], "TREE")) return .wisdom_tree;
        }
    }
    switch (std.hash.Crc32.hash(rom[0x184..0x1b4])) {
        0x4fdab691 => return .hitek,
        0xc7d8c1df, 0x6d1ea662 => if (rom[0x7fff] != 1) return .bbd,
        0x79f34594, 0x7e8c539b => return .ggb81,
        0x20d092e2, 0xd2b57657 => {
            if (rom[0x147] == 1 or rom[0x148] > 8 or rom.len != @as(usize, 0x8000) << @intCast(rom[0x148])) return .li_cheng;
        },
        0x6c1dcf2d, 0x99e3449d => if (rom[0x7fff] != 1) return .sintax,
        else => {},
    }
    if (rom[0x104] == 0xce and rom[0x144] == 0xed and rom[0x114] == 0x66) return .sachen_mmc1;
    if (rom[0x184] == 0xce and rom[0x1c4] == 0xed and rom[0x194] == 0x66) return .sachen_mmc2;
    return null;
}

// Output bit i comes from input bit order[i]; unused modes map to identity.
const Order = [8]u3;
// Pass-through permutation for modes without bit scrambling.
const identity: Order = .{ 0, 1, 2, 3, 4, 5, 6, 7 };

fn reorder(value: u8, order: Order) u8 {
    var result: u8 = 0;
    inline for (0..8) |bit| result |= ((value >> order[bit]) & 1) << bit;
    return result;
}

/// Latch state for one unlicensed board. Reads/writes borrow ROM and RAM per
/// call; owns no memory.
pub const Mapper = struct {
    kind: Kind,
    /// Bank mapped at 0x0000-0x3FFF; 0 if the board has no low-half register.
    fixed: u8 = 0,
    /// 16 KiB bank at 0x4000-0x7FFF; bit 8 extends Sintax bank numbers.
    bank: u16 = 1,
    /// Cart RAM bank at 0xA000-0xBFFF, or a PKJD coprocessor bank.
    ram_bank: u8 = 0,
    /// RAM enable latch, normally set by writing 0x0A to 0x0000-0x1FFF.
    ram_enabled: bool = false,
    /// Index into the board's bank permutation table.
    bank_mode: u4 = 0,
    /// Index into the board's data permutation table.
    data_mode: u3 = 0,
    /// Last value written to the bank register, before permutation.
    raw_bank: u8 = 0,
    /// Sintax XOR keys, latched from 0x7020-0x705F.
    keys: [4]u8 = @splat(0),
    /// First bank of the current window, set by Sachen/NT bank registers.
    base: u8 = 0,
    /// Bank mask applied to the low bits of `fixed` and `bank`.
    mask: u8 = 0,
    /// Sachen overlay state: MMC1 overlays in `dmg` and `cgb`, MMC2 only in `cgb`.
    lock: enum { dmg, cgb, unlocked } = .dmg,
    /// Accesses to 0x0100-0x01FF since the lock last changed.
    transitions: u8 = 0,
    /// PKJD coprocessor registers, selected by RAM banks 13 and 14.
    regs: [2]u8 = .{ 0, 0 },
    /// True once NT new has split 0x4000-0x7FFF into two halves.
    split: bool = false,
    /// 8 KiB banks in the lower and upper half after the split.
    halves: [2]u16 = .{ 2, 3 },
    /// True when the NT board permutes bank-number bits.
    swapped: bool = false,
    /// True once a 0x5001 write sets bit 7, enabling the rumble motor.
    rumble_enabled: bool = false,
    /// Current rumble state, mirrored to the bus after each write.
    rumble: bool = false,

    /// Fresh latch state for `kind`. Hitek starts with data/bank mode 7, Sintax
    /// with bank mode 15 (its pass-through row); others start at 0.
    pub fn init(kind: Kind) Mapper {
        return .{
            .kind = kind,
            .bank_mode = switch (kind) {
                .hitek => 7,
                .sintax => 15,
                else => 0,
            },
            .data_mode = if (kind == .hitek) 7 else 0,
        };
    }

    fn sachenAddress(self: *Mapper, addr: u16) u16 {
        const mmc2 = self.kind == .sachen_mmc2;
        if (mmc2 and addr >= 0xc000 and self.lock == .dmg) {
            self.lock = .cgb;
            self.transitions = 0;
        }
        const mask: u16 = if (mmc2) 0x8700 else 0xff00;
        if (self.lock != .unlocked and addr & mask == 0x100) {
            // The lock advances after 49 accesses through the 0x0100-0x01FF window.
            self.transitions += 1;
            if (self.transitions == 49) {
                self.lock = if (mmc2 and self.lock == .dmg) .cgb else .unlocked;
                self.transitions = 0;
            }
        }
        if (addr & 0xff00 != 0x100) return addr;
        const overlay: u16 = if (self.lock == .cgb or (!mmc2 and self.lock == .dmg)) 0x80 else 0;
        return overlay | (addr & 0xffac) | ((addr & 0x40) >> 6) | ((addr & 0x10) >> 3) |
            ((addr & 2) << 3) | ((addr & 1) << 6);
    }

    fn ramIndex(self: *const Mapper, len: usize, addr: u16) usize {
        return (@as(usize, self.ram_bank) * 0x2000 + (addr & 0x1fff)) % len;
    }

    /// Byte visible at `address` after any address scrambling and data permutation.
    /// Reads can advance the Sachen overlay lock, so they aren't side-effect free.
    /// `rom`/`ram` borrowed; `ram` may be empty; unmapped reads give 0xFF.
    pub fn read(self: *Mapper, rom: []const u8, ram: []const u8, address: u16) u8 {
        const addr = switch (self.kind) {
            .sachen_mmc1, .sachen_mmc2 => self.sachenAddress(address),
            else => address,
        };
        if (addr >= 0xa000 and addr < 0xc000 and self.ram_enabled) {
            if (self.kind == .pkjd and self.ram_bank >= 8) {
                return switch (self.ram_bank) {
                    13, 14 => self.regs[self.ram_bank - 13],
                    else => 0,
                };
            }
            return if (ram.len == 0) 0xff else ram[self.ramIndex(ram.len, addr)];
        }
        if (addr >= 0x8000 or rom.len == 0) return 0xff;
        const bank: usize = if (addr < 0x4000) self.fixed else if (self.kind == .pkjd and rom.len < 0x200000)
            @max(1, self.bank & 0x7f)
        else
            self.bank;
        const offset = if (self.split and addr >= 0x4000)
            @as(usize, self.halves[(addr >> 13) & 1]) * 0x2000 + (addr & 0x1fff)
        else
            bank * 0x4000 + (addr & 0x3fff);
        const value = rom[offset % rom.len];
        if (addr < 0x4000) return value;
        return switch (self.kind) {
            .bbd => reorder(value, bbdData[self.data_mode]),
            .hitek => reorder(value, hitekData[self.data_mode]),
            .ggb81 => reorder(value, ggb81Data[self.data_mode]),
            .sintax => value ^ self.keys[self.raw_bank & 3],
            else => value,
        };
    }

    fn writeSachen(self: *Mapper, addr: u16, value: u8) void {
        const config = self.raw_bank & 0x30 == 0x30;
        switch (addr >> 13) {
            0 => if (config) {
                self.base = value;
                self.fixed = self.base & self.mask;
            },
            1 => {
                self.raw_bank = @max(1, value);
                self.bank = self.fixed | (self.raw_bank & ~self.mask);
            },
            2 => if (config) {
                self.mask = value;
                self.fixed = self.base & self.mask;
                self.bank = self.fixed | (self.raw_bank & ~self.mask);
            },
            6 => _ = self.sachenAddress(addr),
            else => {},
        }
    }

    fn writeOld(self: *Mapper, addr: u16, value: u8) void {
        const old1 = self.kind == .nt_old1;
        // Each NT board applies a fixed bank-number permutation, active only
        // while `swapped` is set.
        const order: Order = if (old1) .{ 0, 2, 1, 4, 3, 5, 6, 7 } else .{ 1, 2, 0, 3, 4, 5, 6, 7 };
        switch (addr >> 12) {
            0, 1 => self.ram_enabled = value & 15 == 10,
            2, 3 => {
                var bank: u8 = @max(1, if (old1) value & 31 else value);
                if (self.swapped) bank = reorder(bank, order);
                if (self.mask != 0) bank &= self.mask;
                self.bank = @as(u16, self.base) + bank;
            },
            5 => switch (addr & 3) {
                1 => {
                    self.base = (value & 63) * 2;
                    if (self.base != 0) {
                        self.fixed = self.base;
                        self.bank = self.base + 1;
                    }
                },
                2 => self.mask = switch (value & 15) {
                    8 => 15,
                    12 => 7,
                    14 => 3,
                    15 => 1,
                    else => 31,
                },
                3 => {
                    self.swapped = value & 16 != 0;
                    if (self.swapped) self.bank = reorder(@truncate(self.bank), order);
                },
                else => {},
            },
            else => {},
        }
        if (!old1 and addr >= 0x4000 and addr < 0x6000) {
            if (addr == 0x5001) self.rumble_enabled = value & 0x80 != 0;
            self.rumble = self.rumble_enabled and value & @as(u8, if (self.swapped) 8 else 2) != 0;
        }
    }

    fn writePkjd(self: *Mapper, value: u8) void {
        // Banks 13/14 are data registers; bank 15 commands adjust or combine them.
        switch (self.ram_bank) {
            13, 14 => self.regs[self.ram_bank - 13] = value,
            15 => switch (value) {
                0x11 => self.regs[0] -%= 1,
                0x12, 0x52 => self.regs[1] -%= 1,
                0x41 => self.regs[0] +%= self.regs[1],
                0x42 => self.regs[1] +%= self.regs[0],
                0x51 => self.regs[0] +%= 1,
                else => {},
            },
            else => {},
        }
    }

    /// Applies a write to the control window (0x0000-0x7FFF) or the RAM window
    /// (0xA000-0xBFFF), updating latches. `ram` is borrowed and may be empty.
    /// Board-specific registers decode before the shared MBC5 decoder.
    pub fn write(self: *Mapper, ram: []u8, address: u16, value: u8) void {
        if (address >= 0xa000 and address < 0xc000) {
            if (!self.ram_enabled) return;
            if (self.kind == .pkjd and self.ram_bank >= 8) return self.writePkjd(value);
            if (ram.len != 0) ram[self.ramIndex(ram.len, address)] = value;
            return;
        }
        var data = value;
        switch (self.kind) {
            .wisdom_tree => {
                if (address < 0x4000) {
                    self.fixed = @intCast((address & 63) * 2);
                    self.bank = self.fixed + 1;
                }
                return;
            },
            .sachen_mmc1, .sachen_mmc2 => return self.writeSachen(address, value),
            .nt_old1, .nt_old2 => return self.writeOld(address, value),
            .nt_new => {
                if (address >> 8 == 0x14) {
                    if (self.split) return;
                    self.split = true;
                    self.halves = .{ self.bank * 2, self.bank * 2 + 1 };
                    return;
                }
                if (self.split and address >= 0x2000 and address < 0x2800) {
                    self.halves[(address >> 10) & 1] = @max(2, value);
                    return;
                }
            },
            .pkjd => {
                switch (address >> 13) {
                    0 => self.ram_enabled = value & 15 == 10,
                    1 => self.bank = @max(1, value),
                    2 => if (value < 16) {
                        self.ram_bank = value;
                    },
                    else => {},
                }
                return;
            },
            .sintax => {
                if (address & 0xf0f0 == 0x5010) {
                    self.bank_mode = @truncate(value);
                    self.bank = (self.bank & 0x100) | reorder(self.raw_bank, sintax[self.bank_mode]);
                    return;
                }
                if (address >> 12 == 2) {
                    self.raw_bank = value;
                    data = reorder(value, sintax[self.bank_mode]);
                }
                if (address >> 12 == 7) {
                    const slot = (address >> 4) & 15;
                    if (slot >= 2 and slot <= 5) self.keys[slot - 2] = value;
                }
            },
            .li_cheng => if (address > 0x2100 and address < 0x3000) return,
            .bbd, .hitek, .ggb81 => switch (address & 0xf0ff) {
                0x2000 => data = switch (self.kind) {
                    .bbd => reorder(value, bbdBank[self.bank_mode]),
                    .hitek => reorder(value, hitekBank[self.bank_mode]),
                    else => value,
                },
                0x2001 => self.data_mode = @truncate(value),
                0x2080 => self.bank_mode = @intCast(value & 7),
                else => {},
            },
        }
        // Special-mode writes also reach the MBC5 register decoder; like MBC5,
        // RAM enable is a pure low-nibble decode (0xA enables, others disable).
        switch (address >> 12) {
            0, 1 => self.ram_enabled = data & 0x0f == 0x0a,
            2 => self.bank = (self.bank & 0x100) | data,
            3 => self.bank = (self.bank & 0xff) | (@as(u16, data & 1) << 8),
            4, 5 => self.ram_bank = data & 15,
            else => {},
        }
    }
};

const bbdData = [_]Order{
    identity,
    identity,
    identity,
    identity,
    .{ 0, 5, 1, 3, 4, 2, 6, 7 },
    .{ 0, 4, 2, 3, 1, 5, 6, 7 },
    identity,
    .{ 0, 1, 5, 3, 4, 2, 6, 7 },
};

const bbdBank = [_]Order{
    identity,
    identity,
    identity,
    .{ 3, 4, 2, 0, 1, 5, 6, 7 },
    identity,
    .{ 1, 2, 3, 4, 0, 5, 6, 7 },
    identity,
    identity,
};

const hitekData = [_]Order{
    identity,
    .{ 0, 6, 5, 3, 4, 1, 2, 7 },
    .{ 0, 5, 6, 3, 4, 2, 1, 7 },
    .{ 0, 6, 2, 3, 4, 5, 1, 7 },
    .{ 0, 6, 1, 3, 4, 5, 2, 7 },
    .{ 0, 1, 6, 3, 4, 5, 2, 7 },
    .{ 0, 2, 6, 3, 4, 1, 5, 7 },
    .{ 0, 6, 2, 3, 4, 1, 5, 7 },
};

const hitekBank = [_]Order{
    identity,
    .{ 3, 2, 1, 0, 4, 5, 6, 7 },
    .{ 2, 1, 0, 3, 4, 5, 6, 7 },
    .{ 1, 0, 3, 2, 4, 5, 6, 7 },
    .{ 0, 3, 2, 1, 4, 5, 6, 7 },
    .{ 2, 3, 0, 1, 4, 5, 6, 7 },
    .{ 3, 0, 1, 2, 4, 5, 6, 7 },
    .{ 2, 0, 3, 1, 4, 5, 6, 7 },
};

const ggb81Data = [_]Order{
    identity,
    .{ 0, 2, 1, 3, 4, 6, 5, 7 },
    .{ 0, 6, 5, 3, 4, 2, 1, 7 },
    .{ 0, 5, 1, 3, 4, 2, 6, 7 },
    .{ 0, 5, 2, 3, 4, 1, 6, 7 },
    .{ 0, 2, 6, 3, 4, 5, 1, 7 },
    .{ 0, 1, 6, 3, 4, 2, 5, 7 },
    .{ 0, 2, 5, 3, 4, 6, 1, 7 },
};

const sintax = [_]Order{
    .{ 2, 1, 4, 3, 6, 5, 0, 7 },
    .{ 3, 2, 5, 4, 7, 6, 1, 0 },
    identity,
    identity,
    identity,
    .{ 4, 5, 2, 3, 0, 1, 6, 7 },
    identity,
    .{ 6, 7, 4, 5, 1, 3, 0, 2 },
    identity,
    .{ 7, 6, 1, 0, 3, 2, 5, 4 },
    identity,
    .{ 5, 4, 7, 6, 1, 0, 3, 2 },
    identity,
    .{ 2, 3, 4, 5, 6, 7, 0, 1 },
    identity,
    identity,
};

const eq = std.testing.expectEqual;

test "Wisdom Tree detection and address-selected pairs" {
    var rom: [0x10000]u8 = @splat(0);
    try eq(null, detect(rom[0..512]));
    rom[0x14d] = 0xe7;
    @memcpy(rom[0x300..0x30b], "WISDOM TREE");
    try eq(Kind.wisdom_tree, detect(&rom).?);
    rom[0x8000] = 2;
    rom[0xc000] = 3;
    var m = Mapper.init(.wisdom_tree);
    m.write(&.{}, 0x3041, 9);
    try eq(2, m.read(&rom, &.{}, 0));
    try eq(3, m.read(&rom, &.{}, 0x4000));
}

test "Sachen overlays, high bus transition and gated bank mask" {
    var rom: [0x8000]u8 = @splat(0);
    rom[0x140] = 1;
    rom[0x1c0] = 2;
    var m = Mapper.init(.sachen_mmc1);
    for (0..48) |_| try eq(2, m.read(&rom, &.{}, 0x101));
    try eq(1, m.read(&rom, &.{}, 0x101));
    m = Mapper.init(.sachen_mmc2);
    try eq(1, m.read(&rom, &.{}, 0x101));
    m.write(&.{}, 0xc000, 0);
    for (0..48) |_| try eq(2, m.read(&rom, &.{}, 0x101));
    try eq(1, m.read(&rom, &.{}, 0x101));
    m.write(&.{}, 0x2000, 0x30);
    m.write(&.{}, 0, 0x80);
    m.write(&.{}, 0x4000, 0xf0);
    m.write(&.{}, 0x2000, 0);
    try eq(0x81, m.bank);
}

test "Sintax mode relatches raw bank; XOR follows raw bank" {
    var rom: [0x10000]u8 = @splat(0);
    rom[0x4000] = 0x42;
    var m = Mapper.init(.sintax);
    m.write(&.{}, 0x2000, 4);
    m.write(&.{}, 0x5120, 0);
    try eq(4, m.bank);
    m.write(&.{}, 0x5110, 0);
    m.write(&.{}, 0x7020, 0xff);
    try eq(0xbd, m.read(&rom, &.{}, 0x4000));
    try eq(0, m.read(&rom, &.{}, 0));
}

test "BBD, Hitek and GGB81 bit wiring" {
    const rom: [0x8000]u8 = @splat(0x20);
    var m = Mapper.init(.bbd);
    m.write(&.{}, 0x2180, 3);
    m.write(&.{}, 0x2001, 4);
    m.write(&.{}, 0x2000, 8);
    try eq(1, m.bank);
    try eq(2, m.read(&rom, &.{}, 0x4000));
    m = Mapper.init(.hitek);
    try eq(0x40, m.read(&rom, &.{}, 0x4000));
    m = Mapper.init(.ggb81);
    m.write(&.{}, 0x2001, 2);
    try eq(4, m.read(&rom, &.{}, 0x4000));
}

test "PKJD arithmetic and Li Cheng bank filter and RAM" {
    var m = Mapper.init(.pkjd);
    m.write(&.{}, 0, 10);
    m.write(&.{}, 0x4000, 15);
    m.write(&.{}, 0xa000, 0x11);
    m.write(&.{}, 0x4000, 13);
    try eq(255, m.read(&.{}, &.{}, 0xa000));
    m = Mapper.init(.li_cheng);
    var ram: [0x4000]u8 = @splat(0);
    m.write(&ram, 0x2101, 9);
    try eq(1, m.bank);
    m.write(&ram, 0, 10);
    m.write(&ram, 0x4000, 1);
    m.write(&ram, 0xa001, 7);
    try eq(7, ram[0x2001]);
}

test "NT multicart switches and independent half banks" {
    var m = Mapper.init(.nt_old1);
    m.write(&.{}, 0x5001, 2);
    m.write(&.{}, 0x5002, 14);
    m.write(&.{}, 0x2000, 7);
    try eq(7, m.bank);
    m = Mapper.init(.nt_old2);
    m.write(&.{}, 0x5003, 16);
    m.write(&.{}, 0x2000, 1);
    try eq(4, m.bank);
    m = Mapper.init(.nt_new);
    var rom: [0x10000]u8 = @splat(0);
    rom[0xa000] = 5;
    rom[0x4000] = 2;
    m.write(&.{}, 0x1400, 0);
    m.write(&.{}, 0x2000, 5);
    m.write(&.{}, 0x2400, 1);
    try eq(5, m.read(&rom, &.{}, 0x4000));
    try eq(2, m.read(&rom, &.{}, 0x6000));
}

test "unlicensed MBC5 fallback decodes RAM enable from the low nibble on every write" {
    var m = Mapper.init(.sintax);
    var ram: [0x2000]u8 = @splat(0);
    m.write(&ram, 0x0000, 0x1a);
    try std.testing.expect(m.ram_enabled);
    m.write(&ram, 0xa000, 0x42);
    try std.testing.expectEqual(@as(u8, 0x42), ram[0]);
    m.write(&ram, 0x0000, 0x0b);
    try std.testing.expect(!m.ram_enabled);
    m.write(&ram, 0xa000, 0x99);
    try std.testing.expectEqual(@as(u8, 0x42), ram[0]);
    m.write(&ram, 0x0000, 0x0a);
    try std.testing.expect(m.ram_enabled);
}
