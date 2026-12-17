// SPDX-License-Identifier: MPL-2.0
//! Samples GBA background layers: text tiles in 4bpp and 8bpp, affine tiles
//! and the mode 3-5 bitmaps, and advances the BG2/BG3 affine references once
//! per scanline. References are 20.8 fixed point and advance only between
//! lines, so scale, rotation and vertical mosaic are constant within a line.
//! `Affine` also carries the per-layer enable pipeline that delays a mid-frame
//! DISPCNT layer enable by the same one to three scanlines as the hardware.
const std = @import("std");
const builtin = @import("builtin");
const cache = @import("cache.zig");

fn half(data: []const u8, i: usize) u16 {
    return std.mem.readInt(u16, data[i..][0..2], .little);
}

fn signed(data: []const u8, i: usize) i32 {
    return @as(i16, @bitCast(half(data, i)));
}

fn reference(data: []const u8, i: usize) i28 {
    const bits = std.mem.readInt(u32, data[i..][0..4], .little);
    return @as(i28, @bitCast(@as(u28, @truncate(bits))));
}

/// Background layers enabled per DISPCNT display mode.
pub const layer_mask = [8]u8{ 15, 7, 12, 4, 4, 4, 0, 0 };

/// Per-line video state: affine references for BG2 and BG3 in 20.8 fixed point
/// plus the enable pipeline for all four background layers.
///
/// The internal references (`next`) are the CPU-visible BGxX/BGxY values plus
/// the per-line PB/PD steps. Hardware latches both the per-line step and the
/// reference for sampling at the start of the visible line: HBlank DMA writes
/// to BGxX/BGxY and BGxPB/BGxPD that have arrived by dot 0 count for that
/// line, while later writes only reach the next one. `origin` is the snapshot
/// taken at line start and stays fixed for the whole line.
pub const Affine = struct {
    const Point = [2]i28;
    /// Pipeline level that draws a layer. Levels 1-3 are still enabling;
    /// -2 records a mid-frame disable so a quick re-enable is immediate.
    pub const enable_max: i8 = 4;
    /// Internal reference, updated by writes and the per-line PB/PD step.
    next: [2]Point = @splat(@splat(0)),
    /// Reference the current scanline samples, indexed BG2 then BG3.
    origin: [2]Point = @splat(@splat(0)),
    /// Enable pipeline level per background layer, BG0 to BG3.
    enabled: [4]i8 = @splat(0),
    /// Next visible scanline the renderer will draw; zero before line 0 and
    /// during VBlank.
    next_line: u8 = 0,
    /// Visible line whose `origin` is currently latched, or 0xff before the
    /// first latch of a freshly initialized bus.
    latched_line: u8 = 0xff,

    /// Reacts to a DISPCNT write like the PPU: a layer switched on while the
    /// display is already running waits one scanline before it is drawn (two in
    /// the bitmap modes), while a layer switched off disappears at once.
    pub fn writeDispcnt(self: *Affine, io: []const u8) void {
        const mode = io[0] & 7;
        inline for (0..4) |bg| {
            const active = io[1] & (@as(u8, 1) << bg) != 0;
            const level = &self.enabled[bg];
            if (!active) {
                if (self.next_line == 0 or (level.* > 0 and level.* < enable_max)) {
                    level.* = 0;
                } else if (level.* == enable_max) {
                    level.* = -2;
                }
            } else if (level.* == 0) {
                level.* = if (self.next_line == 0) enable_max else if (mode > 2) 2 else 1;
            } else if (level.* < 0) {
                level.* = enable_max;
            }
        }
    }

    /// Starts visible scanline `y`: resets finished pipelines at the frame
    /// boundary and records which line the next write will affect.
    pub fn beginLine(self: *Affine, y: usize) void {
        if (y == 0) inline for (&self.enabled) |*level| {
            if (level.* > 0) level.* = enable_max;
        };
        self.next_line = if (y == 159) 0 else @intCast(y + 1);
    }

    /// Advances enable pipelines at the end of a drawn line. Cached lines do
    /// not call this, matching the reference renderer's scanline cache.
    pub fn endLine(self: *Affine) void {
        inline for (&self.enabled) |*level| {
            if (level.* > 0 and level.* < enable_max) level.* += 1;
        }
    }

    /// Returns the layers the compositor may draw on this line: those requested
    /// in `active` whose pipeline has reached `enable_max`.
    pub fn drawn(self: *const Affine, active: u8) u8 {
        var mask: u8 = 0;
        inline for (0..4) |bg| {
            if (active & (@as(u8, 1) << bg) != 0 and self.enabled[bg] == enable_max) mask |= @as(u8, 1) << bg;
        }
        return mask;
    }

    /// Reloads the addressed axis from BG2X/BG2Y or BG3X/BG3Y after a write.
    ///
    /// Even a same-value or partial write reloads the addressed axis only; the
    /// other axis keeps its internal reference. Writes during the visible part
    /// of a line only reach the next line: the current line already sampled
    /// `origin` at its start.
    pub fn write(self: *Affine, io: []const u8, i: usize) void {
        const n = (i - 0x28) >> 4;
        const axis = (i >> 2) & 1;
        self.next[n][axis] = reference(io, i & ~@as(usize, 3));
    }

    /// Latches the BG2 and BG3 references when visible line `y` begins (dot 0).
    ///
    /// `y == 0` reloads `next` from BGxX/BGxY; later lines first apply the
    /// PB/PD step as read at dot 0, so HBlank DMA writes that have arrived by
    /// then determine both the step and the reference this line samples.
    pub fn beginVisible(self: *Affine, io: []const u8, y: usize) void {
        const active = io[1] & layer_mask[io[0] & 7];
        inline for (0..2) |n| {
            const r = 0x20 + 16 * n;
            if (y == 0) self.next[n] = .{ reference(io, r + 8), reference(io, r + 12) };
            if (io[0] & 7 != 0 and io[0] & 0x80 == 0 and active & (4 << n) != 0) {
                if (y != 0) {
                    self.next[n][0] +%= @intCast(signed(io, r + 2));
                    self.next[n][1] +%= @intCast(signed(io, r + 6));
                }
                // Mosaic holds the group's first origin while `next` advances
                // every line.
                if (io[12 + n * 2] & 0x40 == 0 or y % ((io[0x4c] >> 4) + 1) == 0) {
                    self.origin[n] = self.next[n];
                }
            }
        }
        self.latched_line = @intCast(y);
    }
};

fn color(bus: anytype, index: usize) u16 {
    if (@hasField(@TypeOf(bus.*), "video_cache")) return bus.video_cache.colors[index];
    return half(&bus.palette, index * 2) & 0x7fff;
}

fn indexed(bus: anytype, index: usize) ?u16 {
    if (index == 0) return null;
    return color(bus, index);
}

inline fn tagged(bus: anytype, comptime eight: bool, index: usize) u16 {
    if (@hasField(@TypeOf(bus.*), "video_cache")) {
        return if (eight) bus.video_cache.text8[index] else bus.video_cache.text4[index];
    }
    if (index == 0 or (!eight and index & 15 == 0)) return 0;
    return 0x8000 | color(bus, index);
}

inline fn emitTile(
    comptime over: bool,
    comptime eight: bool,
    bus: anytype,
    out: *[240]u16,
    prio: ?*[240]u8,
    priority: u2,
    x: usize,
    n: usize,
    px0: usize,
    comptime flip: bool,
    start: usize,
    palette: usize,
) void {
    for (0..n) |i| {
        const at = x + i;
        if (over and out[at] & 0x8000 != 0) continue;
        const px = if (flip) 7 - (px0 + i) else px0 + i;
        // Tile rows are linear VRAM offsets; callers reject rows starting at
        // or past 0x10000 (char-data limit), matching the renderer.
        const index = if (eight)
            bus.vram[start + px]
        else
            palette + cache.nibble(bus.vram[start + (px >> 1)], px);
        const value = tagged(bus, eight, index);
        if (over) {
            if (value & 0x8000 != 0) {
                out[at] = value;
                prio.?[at] = priority;
            }
        } else out[at] = value;
    }
}

inline fn emitRow(
    comptime over: bool,
    comptime eight: bool,
    bus: anytype,
    out: *[240]u16,
    prio: ?*[240]u8,
    priority: u2,
    x: usize,
    n: usize,
    px0: usize,
    flip: bool,
    start: usize,
    palette: usize,
) void {
    if (flip) {
        emitTile(over, eight, bus, out, prio, priority, x, n, px0, true, start, palette);
    } else {
        emitTile(over, eight, bus, out, prio, priority, x, n, px0, false, start, palette);
    }
}

fn rasterTextRow(comptime over: bool, bus: anytype, mode: u8, bg: usize, y: usize, out: *[240]u16, prio: ?*[240]u8, priority: u2) bool {
    if (!(mode == 0 or (mode == 1 and bg < 2))) return false;
    const cnt: usize = half(&bus.io, 8 + bg * 2);
    if (cnt & 0x40 != 0) return false;
    const v = y + half(&bus.io, 0x12 + bg * 4);
    const wide = (cnt >> 14) & 1;
    const tall = cnt >> 15;
    const row_base = ((v >> 3) & 31) * 32;
    const y_base = v & 7;
    const v_block = ((v >> 8) & tall) * (1 + wide);
    const char_base = ((cnt >> 2) & 3) * 0x4000;
    const screen_base = (cnt >> 8) & 31;
    const eight = cnt & 0x80 != 0;
    var x: usize = 0;
    var u: usize = half(&bus.io, 0x10 + bg * 4);
    while (x < 240) {
        const block = ((u >> 8) & wide) + v_block;
        // Screen blocks stay contiguous past the 32-block index: a 64x64 map
        // near the end of the 64 KiB map area reads into VRAM's upper 32 KiB
        // instead of wrapping back to block zero.
        const screen = screen_base + block;
        const entry: usize = half(&bus.vram, screen * 2048 + (row_base + ((u >> 3) & 31)) * 2);
        const flip = entry & 0x400 != 0;
        const py = y_base ^ (if (entry & 0x800 != 0) @as(usize, 7) else 0);
        const tile = entry & 0x3ff;
        const px0 = u & 7;
        const n = @min(240 - x, 8 - px0);
        if (eight) {
            const start = char_base + tile * 64 + py * 8;
            if (start + 8 <= 0x10000) {
                emitRow(over, true, bus, out, prio, priority, x, n, px0, flip, start, 0);
            } else if (!over) {
                // Past the 64 KiB char area the tile is transparent; the
                // non-overlay pass must still clear its pixels.
                @memset(out[x..][0..n], 0);
            }
        } else {
            const start = char_base + tile * 32 + py * 4;
            const palette = (entry >> 12) * 16;
            if (start + 4 <= 0x10000) {
                emitRow(over, false, bus, out, prio, priority, x, n, px0, flip, start, palette);
            } else if (!over) {
                @memset(out[x..][0..n], 0);
            }
        }
        x += n;
        u += n;
    }
    return true;
}

/// Renders one text-bg scanline into `out`, tagging opaque pixels with 0x8000.
/// Returns false for non-text/mosaic layers (leaving `out` untouched); caller
/// falls back to `sample`.
pub fn textRow(bus: anytype, mode: u8, bg: usize, y: usize, out: *[240]u16) bool {
    return rasterTextRow(false, bus, mode, bg, y, out, null, 0);
}

/// Renders a text layer over pixels still transparent in `out`. Opaque pixels
/// get their layer priority; covered pixels are skipped before the tile palette
/// lookup.
pub fn textRowOver(bus: anytype, mode: u8, bg: usize, y: usize, out: *[240]u16, prio: *[240]u8, priority: u2) bool {
    return rasterTextRow(true, bus, mode, bg, y, out, prio, priority);
}

fn text(bus: anytype, bg: usize, cnt: usize, x: usize, y: usize) ?u16 {
    const u = x + half(&bus.io, 0x10 + bg * 4);
    const v = y + half(&bus.io, 0x12 + bg * 4);
    // Screen blocks hold 32x32 entries; a 512px-wide/-tall map adds one block per axis.
    const wide = (cnt >> 14) & 1;
    const tall = cnt >> 15;
    const block = ((u >> 8) & wide) + ((v >> 8) & tall) * (1 + wide);
    const screen = ((cnt >> 8) & 31) + block;
    const offset = ((v >> 3) & 31) * 32 + ((u >> 3) & 31);
    const entry: usize = half(&bus.vram, screen * 2048 + offset * 2);
    const px = (u & 7) ^ (if (entry & 0x400 != 0) @as(usize, 7) else 0);
    const py = (v & 7) ^ (if (entry & 0x800 != 0) @as(usize, 7) else 0);
    const base = ((cnt >> 2) & 3) * 0x4000;
    const pixel = (entry & 0x3ff) * 64 + py * 8 + px;
    if (cnt & 0x80 != 0) {
        if (base + pixel >= 0x10000) return null;
        return indexed(bus, bus.vram[base + pixel]);
    }
    if (base + pixel / 2 >= 0x10000) return null;
    const pair = bus.vram[base + pixel / 2];
    const nibble = cache.nibble(pair, px);
    if (nibble == 0) return null;
    return indexed(bus, (entry >> 12) * 16 + nibble);
}

fn affine(bus: anytype, cnt: usize, x: usize, y: usize) ?u16 {
    const size = @as(usize, 128) << @as(u2, @truncate(cnt >> 14));
    if (cnt & 0x2000 == 0 and (x >= size or y >= size)) return null;
    const u = x & (size - 1);
    const v = y & (size - 1);
    const screen = ((cnt >> 8) & 31) * 2048;
    // Affine maps are linear too: a map near the top of the 64 KiB map area may
    // extend into remaining VRAM instead of wrapping.
    const tile: usize = bus.vram[screen + (v / 8) * (size / 8) + u / 8];
    const base = ((cnt >> 2) & 3) * 0x4000;
    return indexed(bus, bus.vram[base + tile * 64 + (v & 7) * 8 + (u & 7)]);
}

fn bitmap(bus: anytype, mode: u8, x: usize, y: usize) ?u16 {
    const w: usize = if (mode == 5) 160 else 240;
    const h: usize = if (mode == 5) 128 else 160;
    if (x >= w or y >= h) return null;
    const page: usize = if (mode != 3 and bus.io[0] & 16 != 0) 0xa000 else 0;
    const p = y * w + x;
    if (mode == 4) return indexed(bus, bus.vram[page + p]);
    return half(&bus.vram, page + p * 2) & 0x7fff;
}

// VRAM is byte-addressed, so bitmap rows may start at an odd byte; the vector
// path loads 16 bytes at a time and masks off the BGR555 palette bit.
fn copyPixels(dst: []u16, bytes: []const u8) void {
    const Lanes = @Vector(8, u16);
    var i: usize = 0;
    if (builtin.cpu.arch.endian() == .little) {
        while (i + 8 <= dst.len) : (i += 8) {
            const pixels: Lanes = @bitCast(bytes[2 * i ..][0..16].*);
            dst[i..][0..8].* = pixels & @as(Lanes, @splat(0x7fff));
        }
    }
    while (i < dst.len) : (i += 1) dst[i] = half(bytes, 2 * i) & 0x7fff;
}

test "unaligned bitmap spans preserve little endian colors and scalar tails" {
    var bytes: [35]u8 = undefined;
    for (&bytes, 0..) |*v, i| v.* = @truncate(i * 97);
    var out: [17]u16 = undefined;
    copyPixels(&out, bytes[1..]);
    for (out, 0..) |pixel, i| try std.testing.expectEqual(half(&bytes, 1 + i * 2) & 0x7fff, pixel);
}

/// Copies an unrotated bitmap line into `row`, reporting whether the fast path
/// applied.
///
/// Requires: BG2 enabled by caller, X origin 0, no BG2 mosaic, PA = 1.0, PC = 0,
/// so each source pixel comes from one VRAM row. Mode 5 pixels past 160 and
/// rows outside the bitmap use `backdrop`. Returns false for scaled, rotated,
/// or horizontally scrolled transforms, leaving `row` untouched.
pub fn bitmapRow(bus: anytype, mode: u8, row: *[240]u16, backdrop: u16) bool {
    const origin = bus.affine.origin[0];
    if (origin[0] != 0 or bus.io[12] & 0x40 != 0 or half(&bus.io, 0x20) != 256 or half(&bus.io, 0x24) != 0) return false;
    const y = @as(u32, @bitCast(@as(i32, origin[1]))) >> 8;
    const width: usize = if (mode == 5) 160 else 240;
    if (y >= @as(usize, if (mode == 5) 128 else 160)) {
        @memset(row, backdrop);
        return true;
    }
    const page: usize = if (mode != 3 and bus.io[0] & 16 != 0) 0xa000 else 0;
    if (mode == 4) {
        for (row, bus.vram[page + y * width ..][0..240]) |*out, index| out.* = color(bus, index);
    } else {
        const start = page + y * width * 2;
        copyPixels(row[0..width], bus.vram[start..]);
        @memset(row[width..], backdrop);
    }
    return true;
}

/// Samples background `bg` at screen pixel (`x`, `y`); returns its BGR555 color,
/// or null where the background is transparent.
///
/// `mode` is DISPCNT display mode; caller must pass a background the mode
/// implements: BG0-3 in mode 0, BG0-1 text or BG2-3 affine in modes 1-2, BG2
/// in modes 3-5. Horizontal mosaic hits every layer; vertical mosaic hits text
/// layers here and affine layers via the latched origin in `Affine.scanline`.
/// For affine layers `y` is ignored: the line origin already picked the row.
pub fn sample(bus: anytype, mode: u8, bg: usize, x: usize, y: usize) ?u16 {
    const cnt: usize = half(&bus.io, 8 + bg * 2);
    var sx = x;
    var sy = y;
    if (cnt & 0x40 != 0) {
        const mosaic: usize = bus.io[0x4c];
        sx -= sx % ((mosaic & 15) + 1);
        if (mode == 0 or bg < 2) sy -= sy % ((mosaic >> 4) + 1);
    }
    if (mode == 0 or (mode == 1 and bg < 2)) return text(bus, bg, cnt, sx, sy);

    const r = 0x20 + (bg - 2) * 16;
    const col: i32 = @intCast(sx);
    const origin = bus.affine.origin[bg - 2];
    const fx = origin[0] + col * signed(&bus.io, r);
    const fy = origin[1] + col * signed(&bus.io, r + 4);
    // Bitcasting to unsigned turns negative refs into huge coordinates: bitmap
    // bounds checks reject them; affine wrapping masks them back.
    const u = @as(u32, @bitCast(fx)) >> 8;
    const v = @as(u32, @bitCast(fy)) >> 8;
    return if (mode < 3) affine(bus, cnt, u, v) else bitmap(bus, mode, u, v);
}

const Bus = struct {
    affine: Affine = .{},
    io: [0x400]u8 = @splat(0),
    palette: [0x400]u8 = @splat(0),
    vram: [0x18000]u8 = @splat(0),
};

const expect = std.testing.expectEqual;

test "PB/PD changes affect future steps, partial writes reload only one axis" {
    var b: Bus = .{};
    b.io[0] = 2;
    b.io[1] = 12;
    b.io[0x23] = 1;
    b.io[0x27] = 0xff;
    b.io[0x37] = 2;
    b.affine.beginVisible(&b.io, 0);
    try expect([2]i28{ 0, 0 }, b.affine.origin[0]);
    // Line 1 latches the PB/PD values present at dot 0 and steps by them.
    b.affine.beginVisible(&b.io, 1);
    try expect([2]i28{ 256, -256 }, b.affine.origin[0]);
    try expect([2]i28{ 0, 512 }, b.affine.origin[1]);
    b.io[0x23] = 3;
    // A partial BG2X write reloads only X; Y keeps accumulating its step.
    b.affine.write(&b.io, 0x2b);
    b.affine.beginVisible(&b.io, 2);
    try expect([2]i28{ 768, -512 }, b.affine.origin[0]);
    try expect([2]i28{ 0, 1024 }, b.affine.origin[1]);
    b.affine.beginVisible(&b.io, 0);
    try expect([2]i28{ 0, 0 }, b.affine.origin[0]);
    try expect([2]i28{ 0, 0 }, b.affine.origin[1]);
}

test "mosaic repeats the latched row while internal references keep advancing" {
    var b: Bus = .{};
    b.io[0] = 3;
    b.io[1] = 4;
    b.io[12] = 0x40;
    b.io[0x4c] = 0x10;
    b.io[0x27] = 1;
    b.affine.beginVisible(&b.io, 0);
    b.io[0x27] = 2;
    b.affine.beginVisible(&b.io, 1);
    try expect(0, b.affine.origin[0][1]);
    b.affine.beginVisible(&b.io, 2);
    try expect(1024, b.affine.origin[0][1]);
}

test "text scroll selects fourth screen block, flips and uses a 4bpp bank" {
    var b: Bus = .{};
    b.io[0x0f] = 0xc1;
    b.io[0x1c] = 255;
    b.io[0x1e] = 255;
    b.vram[0x2000] = 1;
    b.vram[0x2001] = 0x3c;
    b.vram[63] = 0x50;
    b.palette[0x35 * 2] = 42;
    try expect(42, sample(&b, 0, 3, 1, 1));
    try expect(null, sample(&b, 0, 3, 2, 1));
}

test "text maps past screen block 31 read linear VRAM instead of wrapping" {
    var b: Bus = .{};
    // BG0: 64x64 text map at screen base 31, 4bpp, char base 0.
    const cnt: u16 = (3 << 14) | (31 << 8);
    b.io[8] = @truncate(cnt);
    b.io[9] = @truncate(cnt >> 8);
    // HScroll 256 maps x=0 to u=256, y=256 to v=256.
    b.io[0x10] = 0;
    b.io[0x11] = 1;
    // 4th block of the 64x64 map: u=256, v=256 -> screen block 34,
    // offset 34 * 2048 = 0x11000 in VRAM upper 32 KiB.
    b.vram[0x11000] = 1; // tile 1, palette bank 0
    b.vram[1 * 32] = 0x11; // tile 1, row 0: palette index 1
    b.palette[1 * 2] = 42;
    // Old wrap at block 3 would fetch tile 2 (different color).
    b.vram[3 * 2048] = 2;
    b.vram[2 * 32] = 0x22;
    b.palette[2 * 2] = 77;
    try expect(42, sample(&b, 0, 0, 0, 256));
    var row: [240]u16 = undefined;
    try std.testing.expect(textRow(&b, 0, 0, 256, &row));
    try expect(42, row[0] & 0x7fff);
}

test "text tiles beyond the 64 KiB character area are transparent" {
    var b: Bus = .{};
    // 4bpp, char base 3, screen base 0. Tile 700 starts at 0x15780.
    b.io[8] = 3 << 2;
    b.vram[0] = 0xbc;
    b.vram[1] = 0x02;
    b.vram[0x5780] = 0x11; // would be fetched by removed 16-bit wrap
    b.palette[1 * 2] = 55;
    try expect(null, sample(&b, 0, 0, 0, 0));
    var row: [240]u16 = undefined;
    try std.testing.expect(textRow(&b, 0, 0, 0, &row));
    try expect(0, row[0] & 0x8000);

    // 8bpp: tile 300 starts at 0x10b00; wrapped low addr would hit 0xb00.
    var e: Bus = .{};
    const cnt: u16 = (1 << 7) | (3 << 2);
    e.io[8] = @truncate(cnt);
    e.io[9] = @truncate(cnt >> 8);
    e.vram[0] = 0x2c;
    e.vram[1] = 0x01;
    e.vram[0xb00] = 1;
    e.palette[1 * 2] = 66;
    try expect(null, sample(&e, 0, 0, 0, 0));
    // Tile 255 ends at 0x10000, stays visible; row 0 at 0xffc0.
    e.vram[0] = 0xff;
    e.vram[1] = 0x00;
    e.vram[0xffc0] = 1;
    try expect(66, sample(&e, 0, 0, 0, 0));

    // 4bpp boundary: tile 511 row 7 ends exactly at 0x10000, visible.
    var f: Bus = .{};
    f.io[8] = 3 << 2;
    f.vram[0] = 0xff;
    f.vram[1] = 0x01;
    f.vram[0xfffc] = 0x01;
    f.palette[1 * 2] = 88;
    try expect(88, sample(&f, 0, 0, 0, 7));
}

test "affine maps extending past 64 KiB stay linear" {
    var b: Bus = .{};
    // BG2 affine: 1024x1024 (size 3), screen base 31, char base 0.
    const cnt: u16 = (3 << 14) | (31 << 8);
    // v = 136, u = 0 -> map byte offset 0x10080.
    b.vram[0x10080] = 1;
    b.vram[1 * 64 + 0] = 1; // tile 1, row 0, pixel 0 -> index 1
    b.palette[1 * 2] = 91;
    try expect(91, affine(&b, cnt, 0, 136));
    // The old wrap would have read byte 0x0080 instead.
    b.vram[0x80] = 2; // map entry tile 2, whose row 0 also starts at 0x80
    try expect(91, affine(&b, cnt, 0, 136));
}

test "8bpp text snaps to mosaic before scroll and ignores palette bank" {
    var b: Bus = .{};
    b.io[10] = 0xc4;
    b.io[0x14] = 1;
    b.io[0x4c] = 0x21;
    b.vram[1] = 0xf0;
    b.vram[0x4001] = 200;
    b.palette[400] = 17;
    try expect(17, sample(&b, 1, 1, 1, 2));
    try expect(null, sample(&b, 1, 1, 2, 2));
}

test "BG3 affine negative fractional reference clips or wraps" {
    var b: Bus = .{};
    b.io[15] = 1;
    b.io[0x38] = 0x80;
    @memset(b.io[0x39..0x3c], 0xff);
    b.io[0x35] = 1;
    b.vram[2048 + 16 + 15] = 1;
    b.vram[64 + 7] = 2;
    b.palette[4] = 9;
    b.io[0] = 2;
    b.io[1] = 12;
    b.affine.beginVisible(&b.io, 0);
    try expect(null, sample(&b, 2, 3, 8, 0));
    b.io[15] |= 0x20;
    try expect(9, sample(&b, 2, 3, 8, 0));
}

test "BG2 affine and bitmap share matrix, mosaic and clipping" {
    var b: Bus = .{};
    b.io[0x23] = 1;
    b.io[0x25] = 1;
    b.io[12] = 0x40;
    b.io[0x4c] = 0x11;
    b.io[0] = 16;
    b.vram[16] = 3;
    b.palette[6] = 11;
    try expect(11, sample(&b, 1, 2, 3, 1));
    b.vram[960] = 7;
    b.vram[961] = 0x80;
    try expect(7, sample(&b, 3, 2, 3, 1));
    try expect(null, sample(&b, 4, 2, 3, 1));
    b.vram[0xa000 + 480] = 3;
    try expect(11, sample(&b, 4, 2, 3, 1));
    b.vram[0xa000 + 640] = 23;
    try expect(23, sample(&b, 5, 2, 3, 1));
    try expect(null, sample(&b, 5, 2, 128, 0));
}

test "textRow matches per-pixel text sampling" {
    var b: Bus = .{};
    for (&b.vram, 0..) |*v, i| v.* = @truncate(i *% 73 +% (i >> 7) *% 19 +% 1);
    for (&b.palette, 0..) |*v, i| v.* = @truncate(i *% 31 +% 7);
    const scrolls_x = [_]u16{ 0, 13, 255, 513 };
    const scrolls_y = [_]u16{ 0, 7, 255, 300 };
    const ys = [_]usize{ 0, 7, 143, 159 };
    for (0..4) |bg| {
        for (0..4) |size| {
            for (0..2) |eight| {
                for (0..2) |char| {
                    for (0..2) |screen_sel| {
                        const screen_base: u16 = if (screen_sel == 0) 0 else 31;
                        const cnt: u16 = (@as(u16, @intCast(size)) << 14) |
                            (screen_base << 8) |
                            (@as(u16, @intCast(eight)) << 7) |
                            (@as(u16, @intCast(char * 3)) << 2);
                        b.io[8 + bg * 2] = @truncate(cnt);
                        b.io[9 + bg * 2] = @truncate(cnt >> 8);
                        const sx = scrolls_x[(bg + size + eight) % scrolls_x.len];
                        const sy = scrolls_y[(bg + char + size) % scrolls_y.len];
                        b.io[0x10 + bg * 4] = @truncate(sx);
                        b.io[0x11 + bg * 4] = @truncate(sx >> 8);
                        b.io[0x12 + bg * 4] = @truncate(sy);
                        b.io[0x13 + bg * 4] = @truncate(sy >> 8);
                        const y = ys[(bg + eight) % ys.len];
                        var row: [240]u16 = undefined;
                        try std.testing.expect(textRow(&b, 0, bg, y, &row));
                        for (0..240) |x| {
                            const expected = sample(&b, 0, bg, x, y);
                            const actual: ?u16 = if (row[x] & 0x8000 != 0) row[x] & 0x7fff else null;
                            try std.testing.expectEqual(expected, actual);
                        }
                        if (bg < 2) {
                            try std.testing.expect(textRow(&b, 1, bg, y, &row));
                            for (0..240) |x| {
                                const expected = sample(&b, 1, bg, x, y);
                                const actual: ?u16 = if (row[x] & 0x8000 != 0) row[x] & 0x7fff else null;
                                try std.testing.expectEqual(expected, actual);
                            }
                        }
                    }
                }
            }
        }
    }
    var row: [240]u16 = undefined;
    try std.testing.expect(!textRow(&b, 1, 2, 0, &row));
    try std.testing.expect(!textRow(&b, 2, 0, 0, &row));
    try std.testing.expect(!textRow(&b, 4, 2, 0, &row));
    b.io[10] = 0x40;
    try std.testing.expect(!textRow(&b, 0, 1, 0, &row));
}
