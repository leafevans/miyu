// SPDX-License-Identifier: MPL-2.0
//! Renders GBA objects for one scanline: OAM search, affine transforms, 2D and
//! 1D tile maps, flips, mosaic, semi-transparency and the OBJ window. OAM
//! entries are charged against the per-line OBJ budget, so a crowded line stops
//! before later entries are examined.
const std = @import("std");
const cache = @import("cache.zig");

/// Winning object pixel for one screen column.
///
/// `color` is BGR555 from palette banks 16-31, `priority` is 0 (highest) to 3
/// (lowest), and `semi` marks a mode-1 semi-transparent object.
pub const Pixel = struct { color: u16, priority: u2, semi: bool };

/// One scanline's winning object pixels, packed four bytes per column: bit 15
/// marks a present pixel, bits 0-14 hold its BGR555 color, bits 16-17 its
/// priority and bit 18 the semi-transparency flag. Packing keeps the hot
/// merge loops free of optionals and tags presence in the color's unused top bit.
pub const present_bit: u32 = 0x8000;
pub const color_mask: u32 = 0x7fff;
const priority_shift = 16;
const semi_shift = 18;

/// Packs a winning object pixel into the per-column word: present bit,
/// BGR555 color, 2-bit priority and the semi-transparency flag.
pub inline fn pack(pixel: Pixel) u32 {
    return present_bit | @as(u32, pixel.color & 0x7fff) |
        (@as(u32, pixel.priority) << priority_shift) |
        (@as(u32, @intFromBool(pixel.semi)) << semi_shift);
}

/// Priority (0 highest to 3 lowest) of a packed object pixel word.
pub inline fn priorityOf(word: u32) u2 {
    return @truncate(word >> priority_shift);
}

/// BGR555 color of a packed object pixel word (callers check presence).
pub inline fn colorOf(word: u32) u16 {
    return @truncate(word & color_mask);
}

/// True when a packed object pixel is a mode-1 semi-transparent object.
pub inline fn semiOf(word: u32) bool {
    return word & (@as(u32, 1) << semi_shift) != 0;
}

/// Unpacks a present object pixel word, or null for a transparent column.
pub inline fn unpack(word: u32) ?Pixel {
    if (word & present_bit == 0) return null;
    return .{ .color = colorOf(word), .priority = priorityOf(word), .semi = semiOf(word) };
}

// Sprite dimensions in pixels by shape (square, horizontal, vertical) and size.
const sprite_sizes = [3][4][2]i32{
    .{ .{ 8, 8 }, .{ 16, 16 }, .{ 32, 32 }, .{ 64, 64 } },
    .{ .{ 16, 8 }, .{ 32, 8 }, .{ 32, 16 }, .{ 64, 32 } },
    .{ .{ 8, 16 }, .{ 8, 32 }, .{ 16, 32 }, .{ 32, 64 } },
};

// Per-line OBJ cycle budget: 1210 cycles, or 954 when DISPCNT bit 5 frees the
// HBlank interval for object rendering.
const normal_budget: i32 = 1210;
const hblank_free_budget: i32 = 954;

fn half(bytes: []const u8, at: usize) u16 {
    return std.mem.readInt(u16, bytes[at..][0..2], .little);
}

fn coeff(oam: []const u8, at: usize) i32 {
    return @as(i16, @bitCast(half(oam, at)));
}

/// Rebuilds per-line candidate masks from OAM. An entry is a candidate on
/// every line its vertical extent covers; the normal scan still applies all
/// other checks and the per-entry cycle accounting.
fn rebuildOamLines(lines: *[160][2]u64, oam: []const u8) void {
    for (lines) |*mask| mask.* = .{ 0, 0 };
    for (0..128) |i| {
        const attr0 = half(oam, i * 8);
        const shape: usize = attr0 >> 14;
        if (shape == 3) continue;
        const affine = attr0 & 0x100 != 0;
        const double_size = attr0 & 0x200 != 0;
        if (!affine and double_size) continue;
        const attr1 = half(oam, i * 8 + 2);
        const height = sprite_sizes[shape][attr1 >> 14][1];
        const span: u32 = @intCast(height * (if (double_size) @as(i32, 2) else 1));
        const y0: u32 = attr0 & 255;
        const bit: u64 = @as(u64, 1) << @intCast(i & 63);
        const word: usize = i >> 6;
        var k: u32 = 0;
        while (k < span) : (k += 1) {
            const sy = (y0 + k) & 255;
            if (sy < 160) lines[sy][word] |= bit;
        }
    }
}

/// Tile lookup state for one object: naming base, map stride and color depth.
const ObjectTiles = struct {
    base: usize,
    stride: usize,
    bank: usize,
    eight_bpp: bool,

    inline fn sampleIndex(self: ObjectTiles, vram: []const u8, x: usize, y: usize) usize {
        // A 2D map wraps within a 32-tile row: a sprite based near the row end
        // continues at its start, while a 1D map keeps the full 1024-tile
        // index.
        const mask: usize = if (self.stride == 32) 31 else 1023;
        const col = (x / 8) * @as(usize, if (self.eight_bpp) 2 else 1);
        const tile = ((self.base & ~mask) + ((self.base + col) & mask) + y / 8 * self.stride) & 1023;
        const pos = y % 8 * 8 + x % 8;
        const offset = (tile * 32 + (if (self.eight_bpp) pos else pos / 2)) & 0x7fff;
        const byte = vram[0x10000 + offset];
        if (self.eight_bpp) return byte;
        const index = cache.nibble(byte, pos);
        return if (index == 0) 0 else self.bank + index;
    }
};

/// Renders the objects visible on scanline `y` into `sprites` and `window`.
///
/// Only the highest-priority object per column is kept: the lower priority
/// number wins and equal priorities keep the earlier OAM entry. `sprites` and
/// `window` are caller-owned arrays of 240 entries that this function writes
/// but does not clear; initialize them to zero/false before the call. The
/// caller also enables the OBJ layer in DISPCNT. OBJ-window entries are skipped
/// unless DISPCNT bit 15 is set, and entries are dropped once the per-line
/// cycle budget is spent. Returns true when at least one visible sprite pixel
/// was written, so callers can skip the sprite merge on empty lines.
pub fn draw(bus: anytype, y: usize, sprites: *[240]u32, window: *[240]bool) bool {
    const control = half(&bus.io, 0);
    const linear = control & 0x40 != 0;
    const obj_mosaic = bus.io[0x4d];
    // OAM search charges two cycles per entry, including skipped ones; the
    // budget is checked before each entry, but a started OBJ always finishes.
    var cycles: i32 = if (control & 0x20 != 0) hblank_free_budget else normal_budget;
    const has_cache = comptime @hasField(@TypeOf(bus.*), "video_cache");
    var line_mask: [2]u64 = .{ 0, 0 };
    if (has_cache) {
        const vc = &bus.video_cache;
        if (vc.oam_built_gen != vc.oam_gen) {
            rebuildOamLines(&vc.oam_lines, &bus.oam);
            vc.oam_built_gen = vc.oam_gen;
        }
        if (y < 160) line_mask = vc.oam_lines[y];
    }
    var any = false;
    var scan = line_mask;
    var seq: usize = 0;
    var prev: usize = 0;
    while (true) {
        var i: usize = undefined;
        if (comptime has_cache) {
            if (y < 160) {
                // Walk only the entries this line's candidate mask covers.
                // Skipped entries still spend their two-cycle search slot, so
                // the budget is charged for the whole index gap to each hit.
                if (scan[0] != 0) {
                    i = @as(usize, @ctz(scan[0]));
                    scan[0] &= scan[0] - 1;
                } else if (scan[1] != 0) {
                    i = 64 + @as(usize, @ctz(scan[1]));
                    scan[1] &= scan[1] - 1;
                } else break;
                cycles -= 2 * @as(i32, @intCast(i - prev));
                prev = i;
                if (cycles <= 0) break;
            } else {
                if (seq >= 128) break;
                i = seq;
                seq += 1;
                if (i != 0) cycles -= 2;
                if (cycles <= 0) break;
            }
        } else {
            if (seq >= 128) break;
            i = seq;
            seq += 1;
            if (i != 0) cycles -= 2;
            if (cycles <= 0) break;
        }
        const attr0 = half(&bus.oam, i * 8);
        const affine = attr0 & 0x100 != 0;
        const double_size = attr0 & 0x200 != 0;
        if (!affine and double_size) continue;
        const mode = (attr0 >> 10) & 3;
        if (attr0 >> 14 == 3) continue;
        const attr1 = half(&bus.oam, i * 8 + 2);
        const width, const height = sprite_sizes[attr0 >> 14][attr1 >> 14];
        const scale: i32 = if (double_size) 2 else 1;
        const line: i32 = @intCast((y -% (attr0 & 255)) & 255);
        if (line >= height * scale) continue;
        const left: i32 = @as(i9, @bitCast(@as(u9, @truncate(attr1))));
        const right = @min(240, left + width * scale);
        if (left >= 240 or right < 0) continue;
        const clip = @min(left, 0);
        cycles -= if (affine) 8 + 2 * width * scale + clip else width - 2 + (clip >> 1);
        if (right == 0 or mode == 3 or (mode == 2 and control & 0x8000 == 0)) continue;

        const attr2 = half(&bus.oam, i * 8 + 4);
        // In modes 3-5, tile numbers below 512 do not exist in OBJ VRAM.
        if (control & 7 >= 3 and attr2 & 1023 < 512) continue;
        const eight_bpp = attr0 & 0x2000 != 0;
        // A 2D 8bpp object ignores the tile number's low bit; 1D keeps it.
        const tiles: ObjectTiles = .{
            .base = attr2 & @as(u16, if (eight_bpp and !linear) 1022 else 1023),
            .stride = if (linear) @intCast(@divExact(width, @as(i32, if (eight_bpp) 4 else 8))) else 32,
            .eight_bpp = eight_bpp,
            .bank = (attr2 >> 8) & 0xf0,
        };
        const priority: u2 = @truncate(attr2 >> 10);
        const mosaic_x: i32 = if (attr0 & 0x1000 != 0) (obj_mosaic & 15) + 1 else 1;
        const mosaic_y: usize = if (attr0 & 0x1000 != 0) (obj_mosaic >> 4) + 1 else 1;
        const row = @max(0, line - @as(i32, @intCast(y % mosaic_y)));
        const matrix: usize = (attr1 >> 9 & 31) * 32 + 6;
        const pa = if (affine) coeff(&bus.oam, matrix) else 0;
        const pb = if (affine) coeff(&bus.oam, matrix + 8) else 0;
        const pc = if (affine) coeff(&bus.oam, matrix + 16) else 0;
        const pd = if (affine) coeff(&bus.oam, matrix + 24) else 0;

        var x: i32 = @max(left, 0);
        if (!affine and mosaic_x == 1) {
            // Common path: no affine matrix, no horizontal mosaic. The source
            // row is fixed for the whole sprite and column flips are hoisted.
            const flip_x = attr1 & 0x1000 != 0;
            const v: usize = @intCast(if (attr1 & 0x2000 != 0) height - 1 - row else row);
            const w: usize = @intCast(width);
            while (x < right) : (x += 1) {
                const out: usize = @intCast(x);
                if (mode != 2) {
                    const old = sprites[out];
                    if (old & present_bit != 0 and priorityOf(old) <= priority) continue;
                }
                const raw_u: usize = @intCast(x - left);
                const u: usize = if (flip_x) w - 1 - raw_u else raw_u;
                const index = tiles.sampleIndex(&bus.vram, u, v);
                if (index == 0) continue;
                if (mode == 2) {
                    window[out] = true;
                } else {
                    sprites[out] = pack(.{
                        .color = cache.color(bus, 256 + index),
                        .priority = priority,
                        .semi = mode == 1,
                    });
                    any = true;
                }
            }
        } else while (x < right) : (x += 1) {
            const out: usize = @intCast(x);
            // Earlier OAM entries win equal-priority ties, and OBJ-window
            // entries are tracked separately from visible pixels.
            if (mode != 2) {
                const old = sprites[out];
                if (old & present_bit != 0 and priorityOf(old) <= priority) continue;
            }
            var u: i32 = if (mosaic_x == 1) x - left else @max(0, x - left - @mod(x, mosaic_x));
            var v: i32 = row;
            if (affine) {
                const dx = u - (width * scale >> 1);
                const dy = v - (height * scale >> 1);
                u = (width >> 1) + ((pa * dx + pb * dy) >> 8);
                v = (height >> 1) + ((pc * dx + pd * dy) >> 8);
                if (u < 0 or v < 0 or u >= width or v >= height) continue;
            } else {
                if (attr1 & 0x1000 != 0) u = width - 1 - u;
                if (attr1 & 0x2000 != 0) v = height - 1 - v;
            }
            const index = tiles.sampleIndex(&bus.vram, @intCast(u), @intCast(v));
            if (index == 0) continue;
            if (mode == 2) {
                window[out] = true;
            } else {
                sprites[out] = pack(.{
                    .color = cache.color(bus, 256 + index),
                    .priority = priority,
                    .semi = mode == 1,
                });
                any = true;
            }
        }
    }
    return any;
}

const Fixture = struct {
    oam: [1024]u8 = @splat(0),
    palette: [1024]u8 = @splat(0),
    io: [1024]u8 = @splat(0),
    vram: [0x18000]u8 = @splat(0),
    pixels: [240]u32 = @splat(0),
    window: [240]bool = @splat(false),

    fn init() Fixture {
        var f: Fixture = .{};
        f.io[1] = 0x10; // OBJ layer enabled
        // A non-affine double-size entry is invalid and skipped, so each test
        // only sees the OAM entries it writes over these 128 placeholders.
        for (0..128) |i| f.oam[i * 8 + 1] = 2;
        return f;
    }

    fn render(f: *Fixture, y: usize) void {
        f.pixels = @splat(0);
        f.window = @splat(false);
        _ = draw(f, y, &f.pixels, &f.window);
    }
};

test "transparent OBJ consume time and HBlank interval free reduces the budget" {
    var f = Fixture.init();
    for (0..15) |i| f.oam[i * 8 ..][0..4].* = .{ 0, 0, 0, 0xc0 };
    f.oam[120..126].* = .{ 0, 0, 128, 0, 16, 0 };
    f.vram[0x10200] = 1;
    f.render(0);
    try std.testing.expect(unpack(f.pixels[128]) != null);
    f.io[0] = 0x20;
    f.render(0);
    try std.testing.expect(unpack(f.pixels[128]) == null);
    f.oam[0] = 1; // One large sprite leaves this scanline.
    f.render(0);
    try std.testing.expect(unpack(f.pixels[128]) != null);
}

test "affine double-size OBJ charge expanded width and OAM search includes skipped entries" {
    var f = Fixture.init();
    for (0..4) |i| f.oam[i * 8 ..][0..4].* = .{ 0, 3, 0, 0xc0 };
    f.oam[77 * 8 ..][0..6].* = .{ 0, 0, 128, 0, 16, 0 };
    f.vram[0x10200] = 1;
    f.render(0); // 4 * 264 + 77 * 2 = 1210
    try std.testing.expect(unpack(f.pixels[128]) == null);
    f.oam[76 * 8 ..][0..6].* = f.oam[77 * 8 ..][0..6].*;
    f.render(0);
    try std.testing.expect(unpack(f.pixels[128]) != null);
}

test "4bpp flips, wrapped coordinates, palette bank and semi-transparent priority" {
    var f = Fixture.init();
    f.oam[0..6].* = .{ 255, 4, 255, 0x31, 0, 0x28 };
    f.vram[0x10000 + 27] = 3;
    f.palette[0x246] = 42;
    f.render(0);
    try std.testing.expectEqual(Pixel{ .color = 42, .priority = 2, .semi = true }, unpack(f.pixels[0]).?);
    try std.testing.expect(unpack(f.pixels[1]) == null);
}

test "8bpp 2D aligns odd base, 1D retains it and uses sprite stride" {
    var f = Fixture.init();
    f.oam[0..6].* = .{ 0, 0x20, 0, 0x40, 1, 0 };
    f.vram[0x10400] = 1;
    f.vram[0x100a0] = 2;
    f.palette[0x202] = 17;
    f.palette[0x204] = 18;
    f.render(8);
    try std.testing.expectEqual(17, unpack(f.pixels[0]).?.color);
    f.io[0] = 0x40;
    f.render(8);
    try std.testing.expectEqual(18, unpack(f.pixels[0]).?.color);
    f.io[0] |= 3;
    f.render(8);
    try std.testing.expect(unpack(f.pixels[0]) == null);
}

test "1D 8bpp last odd tile wraps within OBJ VRAM" {
    var f = Fixture.init();
    f.io[0] = 0x40;
    f.oam[0..6].* = .{ 0, 0x20, 0, 0, 255, 3 };
    f.vram[0x10000] = 1;
    f.render(4);
    try std.testing.expect(unpack(f.pixels[0]) != null);
}

test "affine double size rotates around expanded center using signed coefficients" {
    var f = Fixture.init();
    f.oam[1] = 3;
    f.oam[15] = 1;
    f.oam[23] = 0xff;
    f.vram[0x10000] = 1;
    f.render(4);
    try std.testing.expect(unpack(f.pixels[12]) != null and unpack(f.pixels[11]) == null);
}

test "OBJ window respects display enable, transparent texels and both mosaic axes" {
    var f = Fixture.init();
    f.oam[1] = 0x18;
    f.io[0x4d] = 0x11;
    f.vram[0x10000] = 1;
    f.render(1);
    try std.testing.expect(!f.window[0]);
    f.io[1] |= 0x80;
    f.render(1);
    try std.testing.expect(f.window[0] and f.window[1] and !f.window[2]);
    try std.testing.expect(unpack(f.pixels[0]) == null);
}
