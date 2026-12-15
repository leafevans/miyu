// SPDX-License-Identifier: MPL-2.0
//! Vast Fame (VFame) unlicensed GBA cartridge support. These bootleg boards
//! hide their save RAM behind a write-triggered mode change at 0xFFF8-0xFFFE
//! and return algorithmic data for reads beyond ROM.
const std = @import("std");

/// Board behavior variants.
pub const CartType = enum(u2) { standard, george, alternate };

const address_reordering = [3][3][16]u8{
    .{ .{ 15, 14, 9, 1, 8, 10, 7, 3, 5, 11, 4, 0, 13, 12, 2, 6 }, .{ 15, 7, 13, 5, 11, 6, 0, 9, 12, 2, 10, 14, 3, 1, 8, 4 }, .{ 15, 0, 3, 12, 2, 4, 14, 13, 1, 8, 6, 7, 9, 5, 11, 10 } },
    .{ .{ 15, 7, 13, 1, 11, 10, 14, 9, 12, 2, 4, 0, 3, 5, 8, 6 }, .{ 15, 14, 3, 12, 8, 4, 0, 13, 5, 11, 6, 7, 9, 1, 2, 10 }, .{ 15, 0, 9, 5, 2, 6, 7, 3, 1, 8, 10, 14, 13, 12, 11, 4 } },
    .{ .{ 15, 0, 13, 5, 8, 4, 7, 3, 1, 2, 10, 14, 9, 12, 11, 6 }, .{ 15, 7, 9, 1, 2, 6, 14, 13, 12, 11, 4, 0, 3, 5, 8, 10 }, .{ 15, 14, 3, 12, 11, 10, 0, 9, 5, 8, 6, 7, 13, 1, 2, 4 } },
};
const value_reordering = [3][3][8]u8{
    .{ .{ 5, 4, 3, 2, 1, 0, 7, 6 }, .{ 3, 2, 1, 0, 7, 6, 5, 4 }, .{ 1, 0, 7, 6, 5, 4, 3, 2 } },
    .{ .{ 3, 0, 7, 2, 1, 4, 5, 6 }, .{ 1, 4, 3, 0, 5, 6, 7, 2 }, .{ 5, 2, 1, 6, 7, 0, 3, 4 } },
    .{ .{ 5, 4, 7, 2, 1, 0, 3, 6 }, .{ 1, 2, 3, 0, 5, 6, 7, 4 }, .{ 3, 0, 1, 6, 7, 4, 5, 2 } },
};
const mode_change_start = [5]u8{ 0x99, 0x02, 0x05, 0x02, 0x03 };
const mode_change_end = [5]u8{ 0x99, 0x03, 0x62, 0x02, 0x56 };
const init_sequence = [16]u8{ 0xb4, 0x00, 0x9f, 0xe5, 0x99, 0x10, 0xa0, 0xe3, 0x00, 0x10, 0xc0, 0xe5, 0xac, 0x00, 0x9f, 0xe5 };
const digimon_sapphire_chinese_crc32: u32 = 0x793a328f;

/// Mutable VFame cartridge protocol state. It is serialized with the GBA bus.
pub const VFame = struct {
    cart_type: CartType = .standard,
    /// -1 until the game starts a mode-change handshake.
    sram_mode: i16 = -1,
    rom_mode: i16 = -1,
    accepting: bool = false,
    write_sequence: [5]u8 = @splat(0),

    /// Detects VFame boards from the common initialization code, Moon/LOTR
    /// title bytes, George Sango title, or the Chinese Digimon Sapphire CRC.
    pub fn detect(rom: []const u8) ?VFame {
        if (rom.len == 0x2000000 or rom.len < 0xb0) return null;
        var cart: VFame = .{};
        var detected = false;
        if (std.mem.eql(u8, rom[0x57..0x67], &init_sequence) or
            std.mem.eql(u8, rom[0xa0..0xb0], "\x00LORD\x00WORD\x00\x00AKIJ"))
        {
            detected = true;
            cart.cart_type = .standard;
        }
        if (std.mem.eql(u8, rom[0xa0..0xac], "George Sango")) {
            detected = true;
            cart.cart_type = .george;
        } else if (std.hash.Crc32.hash(rom) == digimon_sapphire_chinese_crc32) {
            detected = true;
            cart.cart_type = .alternate;
        }
        return if (detected) cart else null;
    }

    /// Handles a byte written through the cartridge SRAM window.
    pub fn writeSram(self: *VFame, address: u16, value: u8, sram: []u8) void {
        const addr: u32 = address;
        if (addr >= 0xfff8 and addr <= 0xfffc) {
            self.write_sequence[addr - 0xfff8] = value;
            if (addr == 0xfffc) {
                if (std.mem.eql(u8, &self.write_sequence, &mode_change_start)) self.accepting = true;
                if (std.mem.eql(u8, &self.write_sequence, &mode_change_end)) self.accepting = false;
            }
        }
        if (self.accepting) {
            if (addr == 0xfffe) {
                self.sram_mode = value;
            } else if (addr == 0xfffd) {
                self.rom_mode = value;
            }
        }
        if (self.sram_mode == -1) return;
        const mapped = self.modifySramAddress(addr) & 0x7fff;
        if (mapped < sram.len) sram[mapped] = self.modifySramValue(value);
    }

    fn modifySramAddress(self: *const VFame, address: u32) u32 {
        const bits: u16 = @bitCast(self.sram_mode);
        const mode = bits & 3;
        if (mode == 0) return address;
        return reorderBits(address, &address_reordering[@backingInt(self.cart_type)][mode - 1]);
    }

    fn modifySramValue(self: *const VFame, value: u8) u8 {
        const bits: u16 = @bitCast(self.sram_mode);
        const reorder_type = (bits & 0xf) >> 2;
        var result = value;
        if (reorder_type != 0) result = @truncate(reorderBits(value, &value_reordering[@backingInt(self.cart_type)][reorder_type - 1]));
        if (bits & 0x80 != 0) result ^= 0xaa;
        return result;
    }

    /// Value returned for an out-of-ROM read of `bits` (8, 16 or 32).
    pub fn patternValue(address: u32, bits: u8) u32 {
        return switch (bits) {
            8 => if (address & 1 != 0) getPatternValue(address) & 0xff else (getPatternValue(address) & 0xff00) >> 8,
            16 => getPatternValue(address),
            32 => (getPatternValue(address) << 2) +% getPatternValue(address +% 2),
            else => 0,
        };
    }
};

fn getPatternValue(address: u32) u32 {
    const addr = address & 0x1fffff;
    const low = addr & 0xffff;
    const value: u32 = switch (addr & 0x1f0000) {
        0x000000, 0x010000 => (addr >> 1) & 0xffff,
        0x020000 => low,
        0x030000 => low +% 1,
        0x040000 => 0xffff -% low,
        0x050000 => 0xffff -% low -% 1,
        0x060000 => low ^ 0xaaaa,
        0x070000 => (low ^ 0xaaaa) +% 1,
        0x080000 => low ^ 0x5555,
        0x090000 => (low ^ 0x5555) -% 1,
        0x0a0000, 0x0b0000 => patternRightShift2(addr),
        0x0c0000, 0x0d0000 => 0xffff -% patternRightShift2(addr),
        0x0e0000, 0x0f0000 => patternRightShift2(addr) ^ 0xaaaa,
        0x100000, 0x110000 => patternRightShift2(addr) ^ 0x5555,
        0x120000 => 0xffff -% (low >> 1),
        0x130000 => 0xffff -% (low >> 1) -% 0x8000,
        0x140000, 0x150000 => ((addr >> 1) & 0xffff) ^ 0xaaaa,
        0x160000, 0x170000 => ((addr >> 1) & 0xffff) ^ 0x5555,
        0x180000, 0x190000 => ((addr >> 1) & 0xffff) ^ 0xf0f0,
        0x1a0000, 0x1b0000 => ((addr >> 1) & 0xffff) ^ 0x0f0f,
        0x1c0000, 0x1d0000 => ((addr >> 1) & 0xffff) ^ 0xff00,
        0x1e0000, 0x1f0000 => ((addr >> 1) & 0xffff) ^ 0x00ff,
        else => 0,
    };
    return value & 0xffff;
}

fn patternRightShift2(addr: u32) u32 {
    var value = (addr & 0xffff) >> 2;
    if (addr & 3 == 2) value +%= 0x8000;
    if (addr & 0x10000 != 0) value +%= 0x4000;
    return value;
}

fn reorderBits(value: u32, reordering: []const u8) u32 {
    var result = value;
    const len = reordering.len;
    for (reordering, 0..) |source_bit, index| {
        const destination: u5 = @intCast(len - 1 - index);
        const bit = (value >> @intCast(source_bit)) & 1;
        const mask = @as(u32, 1) << destination;
        if (bit == 1) result |= mask else result &= ~mask;
    }
    return result;
}

const testing = std.testing;

test "VFame detects init sequence and rejects 32 MiB deprotected dumps" {
    var rom: [0x1000]u8 = @splat(0);
    @memcpy(rom[0x57..0x67], &init_sequence);
    try testing.expect(VFame.detect(&rom) != null);
    try testing.expect(VFame.detect(&rom).?.cart_type == .standard);
    const big = try testing.allocator.alloc(u8, 0x2000000);
    defer testing.allocator.free(big);
    @memset(big, 0);
    @memcpy(big[0x57..0x67], &init_sequence);
    try testing.expect(VFame.detect(big) == null);
}

test "VFame SRAM mode-change handshake enables reordered writes" {
    var vf: VFame = .{ .cart_type = .standard };
    var sram: [0x8000]u8 = @splat(0);
    vf.writeSram(0x10, 0x5a, &sram);
    try testing.expect(sram[0x10] == 0); // mode uninitialised: writes blocked
    for (mode_change_start, 0..) |byte, i| vf.writeSram(@intCast(0xfff8 + i), byte, &sram);
    try testing.expect(vf.accepting);
    vf.writeSram(0xfffe, 3, &sram); // sramMode=3: reorder address bits
    vf.writeSram(0x1234, 0xa5, &sram);
    const mapped = reorderBits(0x1234, &address_reordering[0][2]) & 0x7fff;
    try testing.expect(sram[mapped] == 0xa5);
    for (mode_change_end, 0..) |byte, i| vf.writeSram(@intCast(0xfff8 + i), byte, &sram);
    try testing.expect(!vf.accepting);
}

test "VFame pattern reads cover 8, 16 and 32 bits" {
    try testing.expect(VFame.patternValue(0x020000, 16) == 0);
    try testing.expect(VFame.patternValue(0x020123, 16) == 0x0123);
    try testing.expect(VFame.patternValue(0x0a0004, 16) == (0x0004 >> 2));
    const word = VFame.patternValue(0x030001, 32);
    try testing.expect(word == ((VFame.patternValue(0x030001, 16) << 2) +% VFame.patternValue(0x030003, 16)));
}
