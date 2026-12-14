// SPDX-License-Identifier: MPL-2.0

const std = @import("std");
const Self = @This();

const Line = struct {
    display: [2]u8,
    registers: [78]u8,
    origin: [2][2]i28,
};

dirty: [5]u32 = @splat(0xffffffff),
general: [5]u32 = @splat(0xffffffff),
pages: [96][5]u32 = @splat(@splat(0)),
lines: [160]Line = undefined,
colors: [512]u16 = undefined,
palette_dirty: bool = true,

// Direct bitmap rows depend only on the pages they read. Other rows keep
// conservative dependencies, including OBJ and affine sampling.
pub fn bitmap(self: *Self, y: usize, start: usize, len: usize) void {
    const bit = @as(u32, 1) << @intCast(y % 32);
    self.general[y / 32] &= ~bit;
    for (start / 1024..(start + len - 1) / 1024 + 1) |page| self.pages[page][y / 32] |= bit;
}

pub fn vramWrite(self: *Self, vram: *[0x18000]u8, offset: usize, value: u8) void {
    if (vram[offset] == value) return;
    vram[offset] = value;
    const page = &self.pages[offset / 1024];
    for (&self.dirty, self.general, page) |*dirty, all, rows| dirty.* |= all | rows;
    page.* = @splat(0);
}

pub fn store(self: *Self, dest: *u8, value: u8) void {
    if (dest.* == value) return;
    dest.* = value;
    self.dirty = @splat(0xffffffff);
}

pub fn paletteWrite(self: *Self, palette: *[1024]u8, offset: usize, value: u8) void {
    if (palette[offset] == value) return;
    self.store(&palette[offset], value);
    self.colors[offset / 2] = std.mem.readInt(u16, palette[offset & ~@as(usize, 1) ..][0..2], .little) & 0x7fff;
}

pub fn reuse(self: *Self, bus: anytype, y: usize) bool {
    if (self.palette_dirty) {
        for (&self.colors, 0..) |*color, i| color.* = std.mem.readInt(u16, bus.palette[2 * i ..][0..2], .little) & 0x7fff;
        self.palette_dirty = false;
    }
    const bits = &self.dirty[y / 32];
    const flag = @as(u32, 1) << @intCast(y % 32);
    const line = &self.lines[y];
    // Exclude DISPSTAT and VCOUNT: they change even on identical frames.
    if (bits.* & flag == 0 and line.display[0] == bus.io[0] and line.display[1] == bus.io[1] and
        std.mem.eql(u8, &line.registers, bus.io[8..0x56]) and std.meta.eql(line.origin, bus.affine.origin)) return true;
    bits.* &= ~flag;
    self.general[y / 32] |= flag;
    line.* = .{ .display = bus.io[0..2].*, .registers = bus.io[8..0x56].*, .origin = bus.affine.origin };
    return false;
}

// Each byte of a 4bpp tile encodes two adjacent palette indices.
const pairs = init: {
    var table: [256][2]u8 = undefined;
    for (&table, 0..) |*pair, i| pair.* = .{ @intCast(i & 15), @intCast(i >> 4) };
    break :init table;
};

pub fn nibble(byte: u8, x: usize) u8 {
    return pairs[byte][x & 1];
}

test "bitmap changes invalidate only dependent pages and general rows" {
    var cache: Self = .{};
    var memory: [0x18000]u8 = @splat(0);
    cache.dirty = @splat(0);
    cache.bitmap(0, 0, 480);
    cache.bitmap(2, 960, 480);
    cache.vramWrite(&memory, 1024, 1);
    try std.testing.expect(cache.dirty[0] & 1 == 0);
    try std.testing.expect(cache.dirty[0] & 6 == 6);
    cache.vramWrite(&memory, 4, 1);
    try std.testing.expect(cache.dirty[0] & 1 != 0);
}
