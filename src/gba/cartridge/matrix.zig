// SPDX-License-Identifier: MPL-2.0
//! Matrix Memory flashcart remapping: 16 x 512-byte pages in the first 8 KiB of
//! ROM, selected by four command registers at visible offset 0x100. The borrowed
//! ROM is never patched; reads translate each visible page via the mapping table.
const std = @import("std");
const Self = @This();

pub const mappings_max = 16;

cmd: u32 = 0,
paddr: u32 = 0,
vaddr: u32 = 0,
size: u32 = 0,
mappings: [mappings_max]u32 = @splat(0),

/// True for a >32 MiB cartridge whose game-code byte at 0xAC is 'M'.
pub fn detect(rom: []const u8) bool {
    return rom.len > 0x2000000 and rom.len > 0xac and rom[0xac] == 'M';
}

/// Reset the mapping to the reference power-on layout: linear first 8 KiB,
/// then 0x1000-0x1FFF remapped to ROM 0x200-0xFFF.
pub fn reset(self: *Self) void {
    self.mappings = @splat(0);
    self.size = 0x1000;
    self.paddr = 0;
    self.vaddr = 0;
    self.remap();
    self.paddr = 0x200;
    self.vaddr = 0x1000;
    self.remap();
}

fn remap(self: *Self) void {
    // A zero-sized request (reachable when the 32-bit size register shifted
    // left by 9 wraps to zero) matches no visible page and must be ignored
    // before the range check computes `vaddr + size - 1`.
    if (self.size == 0) return;
    if (self.vaddr & 0xffffe1ff != 0) return;
    if (self.size & 0xffffe1ff != 0) return;
    if (@as(u64, self.vaddr) + self.size > 0x2000) return;
    const start: u32 = self.vaddr >> 9;
    const count: u32 = (self.size >> 9) & (mappings_max - 1);
    for (0..count) |i| {
        const idx = (start + @as(u32, @intCast(i))) & (mappings_max - 1);
        self.mappings[idx] = self.paddr + (@as(u32, @intCast(i)) << 9);
    }
}

pub fn write32(self: *Self, address: u32, value: u32) void {
    switch (address) {
        0x0 => {
            self.cmd = value;
            if (value == 0x01 or value == 0x11) self.remap();
        },
        0x4 => self.paddr = value & 0x03ffffff,
        0x8 => self.vaddr = value & 0x007fffff,
        0xc => if (value != 0) {
            self.size = value << 9;
        },
        else => {},
    }
}

/// Halfword writes keep the upper half of the 32-bit cmd/paddr/vaddr/size regs,
/// like the reference.
pub fn write16(self: *Self, address: u32, value: u16) void {
    switch (address) {
        0x0 => self.write32(0, value | (self.cmd & 0xffff0000)),
        0x4 => self.write32(4, value | (self.paddr & 0xffff0000)),
        0x8 => self.write32(8, value | (self.vaddr & 0xffff0000)),
        0xc => self.write32(12, value | (self.size & 0xffff0000)),
        else => {},
    }
}

/// Physical ROM byte for visible offset `offset` (only meaningful below 8 KiB).
pub fn translated(self: *const Self, offset: u32) u32 {
    const page: usize = @intCast((offset >> 9) & (mappings_max - 1));
    return self.mappings[page] + (offset & 0x1ff);
}

test "Matrix reset and remap layouts" {
    var m: Self = .{};
    m.reset();
    try std.testing.expectEqual(@as(u32, 0), m.translated(0));
    try std.testing.expectEqual(@as(u32, 0x200), m.translated(0x1000));
    try std.testing.expectEqual(@as(u32, 0x200), m.mappings[8]);
    m.write32(4, 0x4000);
    m.write32(8, 0x1200);
    m.write32(12, 2); // 2 pages = 0x400 bytes
    m.write32(0, 0x01);
    try std.testing.expectEqual(@as(u32, 0x4000), m.translated(0x1200));
    try std.testing.expectEqual(@as(u32, 0x41fe), m.translated(0x13fe));
    try std.testing.expectEqual(@as(u32, 0x800), m.translated(0x1600)); // untouched page 11
    // Registers preserve upper halves on halfword writes.
    m.write32(4, 0x12345678);
    m.write16(4, 0xabcd);
    try std.testing.expectEqual(@as(u32, 0x0234abcd), m.paddr); // paddr is masked to 26 bits
    // Invalid mappings are rejected without changing the table.
    const before = m.mappings;
    m.write32(8, 0x1e00);
    m.write32(12, 2); // end 0x2200 exceeds 8 KiB
    m.write32(0, 0x01);
    try std.testing.expectEqualSlices(u32, &before, &m.mappings);
}

test "zero-sized mapping request does not underflow the range check" {
    var m: Self = .{};
    m.reset();
    // 0x00800000 << 9 wraps to zero in the 32-bit size register; committing
    // that request while the visible window starts at zero used to compute
    // `vaddr + size - 1` and panic on unsigned underflow.
    m.write32(0xc, 0x00800000);
    try std.testing.expectEqual(@as(u32, 0), m.size);
    m.write32(0x8, 0);
    m.write32(0, 0x01);
    try std.testing.expectEqual(@as(u32, 0), m.translated(0));
    try std.testing.expectEqual(@as(u32, 0x200), m.translated(0x1000));
}
