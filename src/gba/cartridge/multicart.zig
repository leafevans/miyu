// SPDX-License-Identifier: MPL-2.0
//! Bootleg GBA multicart bank switching. The 64 MiB image splits into 32 MiB
//! banks and 512 KiB blocks; SRAM config writes remap the visible 32 MiB ROM
//! window after a 300-cycle settle delay.
const std = @import("std");

pub const settle_cycles = 300;
pub const bank_size = 0x2000000;
pub const block_size = 0x80000;
const initial_window = 0x2000000;

pub const Multicart = struct {
    full_size: u32,
    bank: u8 = 0,
    offset: u8 = 0,
    size: u8 = 0,
    sram_active: bool = false,
    unknown: u8 = 0,
    locked: bool = false,
    /// Cycles remaining until the pending bank/offset/size takes effect.
    settle: u16 = 0,
    active_offset: u32 = 0,
    active_size: u32 = initial_window,

    pub fn detect(rom: []const u8) ?Multicart {
        if (rom.len < 0x4000000 or rom.len > 0x4000000) return null;
        if (!std.mem.eql(u8, rom[0xac..0xb2], "AXVJ01") and
            !std.mem.eql(u8, rom[0xac..0xb2], "BI3P52")) return null;
        return .{ .full_size = @intCast(rom.len) };
    }

    /// The currently mapped ROM window. The borrowed slice stays valid until
    /// the next committed settle event.
    pub fn activeRom(self: *const Multicart, rom: []const u8) []const u8 {
        const end = @min(@as(usize, self.active_offset) + self.active_size, rom.len);
        return rom[self.active_offset..end];
    }

    fn schedule(self: *Multicart) void {
        if (!self.locked) self.settle = settle_cycles;
    }

    /// Handles byte writes in the cartridge SRAM window. Configuration offsets
    /// 2..6 are still mirrored into ordinary SRAM by the caller.
    pub fn writeSram(self: *Multicart, address: u16, value: u8) void {
        switch (address) {
            2 => {
                if (!self.locked) {
                    self.bank = value >> 4;
                    self.schedule();
                }
            },
            3 => {
                if (!self.locked) {
                    self.offset = value;
                    self.schedule();
                    if (self.offset & 0x80 != 0) self.locked = true;
                }
            },
            4 => {
                self.size = 0x40 - (value & 0x3f);
                self.schedule();
            },
            5 => {
                if (value == 0) self.sram_active = false else if (value == 1) self.sram_active = true;
            },
            6 => self.unknown = value,
            else => {},
        }
    }

    /// Advances the pending settle event by emulated CPU cycles. Takes the full
    /// u16 tick span (the 300-cycle settle can arrive in one >255-cycle span).
    pub fn tick(self: *Multicart, cycles: u16) void {
        if (self.settle == 0) return;
        self.settle -|= cycles;
        if (self.settle != 0) return;
        const offset: u32 = @as(u32, self.bank) * bank_size + @as(u32, self.offset & 0x3f) * block_size;
        const size: u32 = @as(u32, self.size) * block_size;
        if (offset + size > self.full_size or size == 0) return;
        self.active_offset = offset;
        self.active_size = size;
    }
};

const testing = std.testing;

test "multicart detection needs the 64 MiB size and known game codes" {
    const big = try testing.allocator.alloc(u8, 0x4000000);
    defer testing.allocator.free(big);
    @memset(big, 0);
    @memcpy(big[0xac..0xb2], "BI3P52");
    try testing.expect(Multicart.detect(big) != null);
    try testing.expect(Multicart.detect(big[0..0x2000000]) == null);
}

test "multicart SRAM writes schedule a 300-cycle window switch" {
    var cart: Multicart = .{ .full_size = 0x4000000 };
    cart.writeSram(2, 0x10); // bank 1
    cart.writeSram(3, 2); // block 2
    cart.writeSram(4, 0x3e); // 2 blocks visible
    try testing.expect(cart.settle == 300);
    cart.tick(255);
    cart.tick(44);
    try testing.expect(cart.active_offset == 0 and cart.active_size == 0x2000000);
    cart.tick(1);
    try testing.expect(cart.active_offset == 0x2000000 + 2 * 0x80000);
    try testing.expect(cart.active_size == 2 * 0x80000);
    // Locking prevents later bank/offset changes but size updates still apply.
    cart.writeSram(2, 0x10);
    cart.writeSram(3, 0x80); // lock bit with offset 0
    cart.writeSram(2, 0x20);
    cart.writeSram(3, 0x44);
    cart.tick(255);
    cart.tick(45);
    try testing.expect(cart.active_offset == 0x2000000 and cart.locked);
}
