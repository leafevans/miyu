// SPDX-License-Identifier: MPL-2.0
//! Per-scanline render cache for the GBA. A line is reusable while DISPCNT,
//! STEREOCNT, the BG and effect registers and the affine origins are unchanged,
//! and while no VRAM page it read and no palette byte it used was written.
const std = @import("std");
const Self = @This();

const Line = struct {
    display: [4]u8,
    registers: [78]u8,
    origin: [2][2]i28,
};

/// One bit per visible scanline, in 32-line groups: a set bit forces a redraw.
dirty: [5]u32 = @splat(0xffffffff),
/// Scanlines whose result depends on general state such as OAM, palette or
/// affine sampling; a VRAM write invalidates them all.
general: [5]u32 = @splat(0xffffffff),
/// Per-1 KiB VRAM page and 32-line group: a set bit marks a group holding a
/// direct bitmap row that reads the page.
pages: [96][5]u32 = @splat(@splat(0)),
/// Saved display, register and affine-origin state for each visible line.
lines: [160]Line = undefined,
/// BGR555 palette mirror read by background and object sampling.
colors: [512]u16 = undefined,
/// Tagged colors for 4bpp text lookups; palette indices whose low nibble is
/// zero are transparent.
text4: [512]u16 = undefined,
/// Tagged colors for 8bpp text lookups; only palette index zero is transparent.
text8: [512]u16 = undefined,
/// Set when palette memory changed and `colors` must be reloaded.
palette_dirty: bool = true,

/// Records that line `y` is a direct bitmap row reading [start, start + len).
///
/// The row stops depending on general state and instead depends on every 1 KiB
/// VRAM page its span touches, so unrelated page writes keep it reusable.
pub fn bitmap(self: *Self, y: usize, start: usize, len: usize) void {
    const bit = @as(u32, 1) << @intCast(y % 32);
    self.general[y / 32] &= ~bit;
    for (start / 1024..(start + len - 1) / 1024 + 1) |page| self.pages[page][y / 32] |= bit;
}

/// Writes one VRAM byte at `offset` and invalidates every line that could read
/// its 1 KiB page. A same-value write leaves the cache untouched.
pub fn vramWrite(self: *Self, vram: *[0x18000]u8, offset: usize, value: u8) void {
    if (vram[offset] == value) return;
    vram[offset] = value;
    self.invalidatePage(offset / 1024);
}

/// Writes an aligned VRAM halfword in one pass. Both bytes usually share a
/// 1 KiB page; a halfword straddling a page boundary invalidates both.
pub fn vramWriteHalf(self: *Self, vram: *[0x18000]u8, offset: usize, value: u16) void {
    const lo: u8 = @truncate(value);
    const hi: u8 = @truncate(value >> 8);
    if (vram[offset] == lo and vram[offset + 1] == hi) return;
    vram[offset] = lo;
    vram[offset + 1] = hi;
    const first = offset / 1024;
    self.invalidatePage(first);
    const second = (offset + 1) / 1024;
    if (second != first) self.invalidatePage(second);
}

/// Drops every cached line that may read the given 1 KiB VRAM page.
fn invalidatePage(self: *Self, index: usize) void {
    const page = &self.pages[index];
    for (&self.dirty, self.general, page) |*dirty, all, rows| dirty.* |= all | rows;
    page.* = @splat(0);
}

/// Writes one byte through `dest` and invalidates all cached lines.
///
/// Used for OAM and palette bytes, whose per-line read sets are not tracked.
/// A same-value write leaves the cache untouched.
pub fn store(self: *Self, dest: *u8, value: u8) void {
    if (dest.* == value) return;
    dest.* = value;
    self.dirty = @splat(0xffffffff);
}

/// Writes one palette byte at `offset` and refreshes the cached BGR555 color.
///
/// The color at the touched index is rebuilt from the two palette bytes; a
/// same-value write leaves both the cache and the color untouched.
pub fn paletteWrite(self: *Self, palette: *[1024]u8, offset: usize, value: u8) void {
    if (palette[offset] == value) return;
    self.store(&palette[offset], value);
    const index = offset / 2;
    const color = std.mem.readInt(u16, palette[offset & ~@as(usize, 1) ..][0..2], .little) & 0x7fff;
    self.colors[index] = color;
    self.text8[index] = if (index == 0) 0 else 0x8000 | color;
    self.text4[index] = if (index & 15 == 0) 0 else 0x8000 | color;
}

/// Reports whether line `y` can reuse its cached pixels.
///
/// Reloads `colors` first when palette memory changed. A hit also requires the
/// stored DISPCNT, STEREOCNT, BG/effect registers and affine origins to match;
/// DISPSTAT and VCOUNT are excluded because they change even when the output
/// does not. The layer enable pipeline is driven by DISPCNT and the line
/// counter, so it does not need a separate cache key.
/// On a miss the current state is stored and the line is marked as depending on
/// general state.
pub fn reuse(self: *Self, bus: anytype, y: usize) bool {
    if (self.palette_dirty) {
        for (&self.colors, 0..) |*color, i| {
            const value = std.mem.readInt(u16, bus.palette[2 * i ..][0..2], .little) & 0x7fff;
            color.* = value;
            self.text8[i] = if (i == 0) 0 else 0x8000 | value;
            self.text4[i] = if (i & 15 == 0) 0 else 0x8000 | value;
        }
        self.palette_dirty = false;
    }
    const bits = &self.dirty[y / 32];
    const flag = @as(u32, 1) << @intCast(y % 32);
    const line = &self.lines[y];
    // DISPSTAT and VCOUNT change even when the line does not, so including
    // them would defeat reuse.
    if (bits.* & flag == 0 and std.mem.eql(u8, &line.display, bus.io[0..4]) and
        std.mem.eql(u8, &line.registers, bus.io[8..0x56]) and std.meta.eql(line.origin, bus.affine.origin)) return true;
    bits.* &= ~flag;
    self.general[y / 32] |= flag;
    line.* = .{ .display = bus.io[0..4].*, .registers = bus.io[8..0x56].*, .origin = bus.affine.origin };
    return false;
}

/// Returns the palette index of pixel column `x` in a 4bpp tile byte.
///
/// The low nibble holds the left pixel, so an even `x` selects it.
pub inline fn nibble(byte: u8, x: usize) u8 {
    return (byte >> @as(u3, @intCast((x & 1) * 4))) & 15;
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
