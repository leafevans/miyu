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

// IO byte offsets read here. BGxCNT and BGxHOFS/VOFS are two and four bytes
// apart per layer; BG2/BG3 affine parameters start at 0x20 and are 16 bytes
// apart. MOSAIC's low byte holds the BG horizontal and vertical factors.
const dispcnt = 0x00;
const dispcnt_hi = 0x01;
const bg_control = 0x08;
const bg_hscroll = 0x10;
const bg_vscroll = 0x12;
const affine_base = 0x20;
const bg2x = 0x28;
const mosaic = 0x4c;

fn half(data: []const u8, at: usize) u16 {
    return std.mem.readInt(u16, data[at..][0..2], .little);
}

fn signed(data: []const u8, at: usize) i32 {
    return @as(i16, @bitCast(half(data, at)));
}

fn reference(data: []const u8, at: usize) i28 {
    const bits = std.mem.readInt(u32, data[at..][0..4], .little);
    return @as(i28, @bitCast(@as(u28, @truncate(bits))));
}

/// Background layers each DISPCNT mode implements, as BG0-3 bits: mode 0 has
/// BG0-3, mode 1 has BG0-1 text plus affine BG2, mode 2 has affine BG2-3,
/// modes 3-5 only BG2, and modes 6-7 none.
pub const layers_by_mode = [8]u8{ 15, 7, 12, 4, 4, 4, 0, 0 };

/// Per-line video state: affine references for BG2 and BG3 in 20.8 fixed point
/// plus the enable pipeline for all four background layers.
///
/// `next` tracks the internal reference the next drawn line samples. It is
/// reloaded from BGxX/BGxY at line 0, then `stepLine` adds the per-line PB/PD
/// steps after the PPU draws a visible line. A BGxX/BGxY write replaces that
/// axis immediately, so a write during HBlank overrides the stepped value for
/// the next line (the PPU calls `stepLine` before HBlank register writes).
/// `origin` is the reference the current scanline samples: the renderer
/// refreshes it from `next` when composing, while mosaic keeps holding the
/// group's first origin.
pub const Affine = struct {
    const Point = [2]i28;
    /// Pipeline level at which a layer is on and drawn. Levels 1-3 are still
    /// enabling; -2 records a mid-frame disable so a quick re-enable is
    /// immediate.
    pub const drawn_level: i8 = 4;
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
        const mode = io[dispcnt] & 7;
        inline for (0..4) |bg| {
            const active = io[dispcnt_hi] & (@as(u8, 1) << bg) != 0;
            const level = &self.enabled[bg];
            if (!active) {
                if (self.next_line == 0 or (level.* > 0 and level.* < drawn_level)) {
                    level.* = 0;
                } else if (level.* == drawn_level) {
                    level.* = -2;
                }
            } else if (level.* == 0) {
                level.* = if (self.next_line == 0) drawn_level else if (mode > 2) 2 else 1;
            } else if (level.* < 0) {
                level.* = drawn_level;
            }
        }
    }

    /// Prepares enable pipelines for drawing visible line `y`: the first line
    /// of a frame completes any enable still in progress, and writes made from
    /// now on are recorded against the following line.
    pub fn prepareLine(self: *Affine, y: usize) void {
        if (y == 0) inline for (&self.enabled) |*level| {
            if (level.* > 0) level.* = drawn_level;
        };
        self.next_line = if (y == 159) 0 else @intCast(y + 1);
    }

    /// True while any layer is partway through its enable delay (levels 1-3).
    /// A scanline cached in an earlier frame cannot be reused during that
    /// window: its pixels assume a different layer visibility, and a hit would
    /// also skip the `finishLine` tick that advances the pipeline.
    pub fn pipelineBusy(self: *const Affine) bool {
        inline for (self.enabled) |level| {
            if (level > 0 and level < drawn_level) return true;
        }
        return false;
    }

    /// Advances enable pipelines at the end of a drawn line. Cache hits only
    /// return when `pipelineBusy()` is false, so they never skip a pending tick.
    pub fn finishLine(self: *Affine) void {
        inline for (&self.enabled) |*level| {
            if (level.* > 0 and level.* < drawn_level) level.* += 1;
        }
    }

    /// Returns the layers the compositor may draw on this line: those requested
    /// in `active` whose pipeline has reached `drawn_level`.
    pub fn visibleLayers(self: *const Affine, active: u8) u8 {
        var mask: u8 = 0;
        inline for (0..4) |bg| {
            const bit = @as(u8, 1) << bg;
            if (active & bit != 0 and self.enabled[bg] == drawn_level) mask |= bit;
        }
        return mask;
    }

    /// Reloads the addressed axis from BG2X/BG2Y or BG3X/BG3Y after a write.
    ///
    /// Even a same-value or partial write reloads the addressed axis only; the
    /// other axis keeps its internal reference. Writes during the visible part
    /// of a line only reach the next line: the current line already sampled
    /// `origin` at its start.
    pub fn write(self: *Affine, io: []const u8, offset: usize) void {
        const layer = (offset - bg2x) >> 4;
        const axis = (offset >> 2) & 1;
        self.next[layer][axis] = reference(io, offset & ~@as(usize, 3));
    }

    /// Latches the BG2 and BG3 references when visible line `y` begins (dot 0).
    ///
    /// `y == 0` reloads `next` from BGxX/BGxY; later lines use `next` as left
    /// by the previous line's `stepLine` and any HBlank BGxX/BGxY writes. The
    /// PPU refreshes `origin` again when composing the line; mosaic keeps the
    /// group's first origin.
    pub fn beginVisible(self: *Affine, io: []const u8, y: usize) void {
        const active = io[dispcnt_hi] & layers_by_mode[io[dispcnt] & 7];
        inline for (0..2) |n| {
            const r = affine_base + 16 * n;
            if (y == 0) self.next[n] = .{ reference(io, r + 8), reference(io, r + 12) };
            const affine_bg = io[dispcnt] & 7 != 0 and io[dispcnt] & 0x80 == 0 and active & (4 << n) != 0;
            if (affine_bg) {
                // Mosaic holds the group's first origin while `next` advances
                // every line.
                if (io[bg_control + 4 + n * 2] & 0x40 == 0 or y % ((io[mosaic] >> 4) + 1) == 0) {
                    self.origin[n] = self.next[n];
                }
            }
        }
        self.latched_line = @intCast(y);
    }

    /// Advances the internal affine references by one scanline's PB/PD step.
    /// The PPU calls this after drawing a visible line and before HBlank
    /// register writes, so a BGxX/BGxY write during HBlank replaces the stepped
    /// reference for the next line instead of being stepped a second time.
    pub fn stepLine(self: *Affine, io: []const u8) void {
        const active = io[dispcnt_hi] & layers_by_mode[io[dispcnt] & 7];
        inline for (0..2) |n| {
            const r = affine_base + 16 * n;
            const affine_bg = io[dispcnt] & 7 != 0 and io[dispcnt] & 0x80 == 0 and active & (4 << n) != 0;
            if (affine_bg) {
                self.next[n][0] +%= @intCast(signed(io, r + 2));
                self.next[n][1] +%= @intCast(signed(io, r + 6));
            }
        }
    }
};

fn indexedColor(bus: anytype, index: usize) ?u16 {
    return if (index == 0) null else cache.color(bus, index);
}

inline fn taggedColor(bus: anytype, comptime eight_bpp: bool, index: usize) u16 {
    if (@hasField(@TypeOf(bus.*), "video_cache")) {
        return if (eight_bpp) bus.video_cache.text8[index] else bus.video_cache.text4[index];
    }
    if (index == 0 or (!eight_bpp and index & 15 == 0)) return 0;
    return cache.opaque_tag | cache.color(bus, index);
}

/// Writes `count` pixels of one tile row into `out`, starting at screen column
/// `x`. A complete unflipped tile row takes an unrolled path that loads the
/// row's bytes once; partial spans decode from the same 32/64-bit word. In
/// overlay mode only pixels still transparent in `out` are written and
/// `priorities` records the layer priority of each written pixel.
inline fn emitSpan(
    comptime overlay: bool,
    comptime eight_bpp: bool,
    bus: anytype,
    out: *[240]u16,
    priorities: ?*[240]u8,
    priority: u2,
    x: usize,
    count: usize,
    first_px: usize,
    comptime flip: bool,
    start: usize,
    palette_base: usize,
) void {
    const pr: *[240]u8 = if (overlay) priorities.? else undefined;
    const vram = &bus.vram;
    if (eight_bpp) {
        // Tile rows are linear VRAM offsets; callers reject rows starting at
        // or past 0x10000 (the char-data limit), so a full 8-pixel row is in
        // range. Decode all eight pixels from one 64-bit load.
        const word = std.mem.readInt(u64, vram[start..][0..8], .little);
        if (word == 0) {
            if (!overlay) @memset(out[x..][0..count], 0);
            return;
        }
        if (first_px == 0 and count == 8) {
            inline for (0..8) |i| {
                const px = if (flip) 7 - i else i;
                const at = x + i;
                if (!overlay or out[at] & cache.opaque_tag == 0) {
                    const value = taggedColor(bus, true, @intCast((word >> (8 * px)) & 0xff));
                    if (!overlay or value & cache.opaque_tag != 0) {
                        out[at] = value;
                        if (overlay) pr[at] = priority;
                    }
                }
            }
            return;
        }
        for (0..count) |i| {
            const px = if (flip) 7 - (first_px + i) else first_px + i;
            const at = x + i;
            if (overlay and out[at] & cache.opaque_tag != 0) continue;
            const value = taggedColor(bus, true, @intCast((word >> @as(u6, @intCast(8 * px))) & 0xff));
            if (overlay) {
                if (value & cache.opaque_tag != 0) {
                    out[at] = value;
                    pr[at] = priority;
                }
            } else out[at] = value;
        }
        return;
    }
    const word = std.mem.readInt(u32, vram[start..][0..4], .little);
    if (word == 0) {
        if (!overlay) @memset(out[x..][0..count], 0);
        return;
    }
    if (first_px == 0 and count == 8) {
        inline for (0..8) |i| {
            const px = if (flip) 7 - i else i;
            const at = x + i;
            if (!overlay or out[at] & cache.opaque_tag == 0) {
                const value = taggedColor(bus, false, palette_base + @as(usize, @intCast((word >> (4 * px)) & 15)));
                if (!overlay or value & cache.opaque_tag != 0) {
                    out[at] = value;
                    if (overlay) pr[at] = priority;
                }
            }
        }
        return;
    }
    for (0..count) |i| {
        const px = if (flip) 7 - (first_px + i) else first_px + i;
        const nib: usize = @intCast((word >> @as(u5, @intCast(4 * px))) & 15);
        const at = x + i;
        if (overlay and out[at] & cache.opaque_tag != 0) continue;
        const value = taggedColor(bus, false, palette_base + nib);
        if (overlay) {
            if (value & cache.opaque_tag != 0) {
                out[at] = value;
                pr[at] = priority;
            }
        } else out[at] = value;
    }
}

/// Dispatches a tile-row segment to the compile-time flipped span writer.
inline fn emitSegment(
    comptime overlay: bool,
    comptime eight_bpp: bool,
    bus: anytype,
    out: *[240]u16,
    priorities: ?*[240]u8,
    priority: u2,
    x: usize,
    count: usize,
    first_px: usize,
    flip: bool,
    start: usize,
    palette_base: usize,
) void {
    if (flip) {
        emitSpan(overlay, eight_bpp, bus, out, priorities, priority, x, count, first_px, true, start, palette_base);
    } else {
        emitSpan(overlay, eight_bpp, bus, out, priorities, priority, x, count, first_px, false, start, palette_base);
    }
}

/// Writes a complete aligned tile row at screen column `x`, loading the tile's
/// 4 or 8 bytes once and decoding all eight pixels without per-pixel bounds or
/// flip checks.
inline fn emitFullTile(
    comptime overlay: bool,
    comptime eight_bpp: bool,
    comptime flip: bool,
    bus: anytype,
    out: anytype,
    priorities: ?*[240]u8,
    priority: u2,
    x: usize,
    start: usize,
    palette_base: usize,
) void {
    const pr: *[240]u8 = if (overlay) priorities.? else undefined;
    const vram = &bus.vram;
    if (eight_bpp) {
        const word = std.mem.readInt(u64, vram[start..][0..8], .little);
        if (word == 0) {
            if (!overlay) @memset(out[x..][0..8], 0);
            return;
        }
        inline for (0..8) |i| {
            const px = if (flip) 7 - i else i;
            const at = x + i;
            if (!overlay or out[at] & cache.opaque_tag == 0) {
                const value = taggedColor(bus, true, @intCast((word >> (8 * px)) & 0xff));
                if (!overlay or value & cache.opaque_tag != 0) {
                    out[at] = value;
                    if (overlay) pr[at] = priority;
                }
            }
        }
        return;
    }
    const word = std.mem.readInt(u32, vram[start..][0..4], .little);
    if (word == 0) {
        if (!overlay) @memset(out[x..][0..8], 0);
        return;
    }
    inline for (0..8) |i| {
        const px = if (flip) 7 - i else i;
        const at = x + i;
        if (!overlay or out[at] & cache.opaque_tag == 0) {
            const value = taggedColor(bus, false, palette_base + @as(usize, @intCast((word >> (4 * px)) & 15)));
            if (!overlay or value & cache.opaque_tag != 0) {
                out[at] = value;
                if (overlay) pr[at] = priority;
            }
        }
    }
}

fn rasterTextRow(comptime overlay: bool, bus: anytype, mode: u8, bg: usize, y: usize, out: *[240]u16, priorities: ?*[240]u8, priority: u2) bool {
    if (!(mode == 0 or (mode == 1 and bg < 2))) return false;
    const io = &bus.io;
    const vram = &bus.vram;
    const control: usize = half(io, bg_control + bg * 2);
    if (control & 0x40 != 0) return false;
    const v = y + half(io, bg_vscroll + bg * 4);
    const wide = (control >> 14) & 1;
    const tall = control >> 15;
    const row_base = ((v >> 3) & 31) * 32;
    const y_base = v & 7;
    const v_block = ((v >> 8) & tall) * (1 + wide);
    const char_base = ((control >> 2) & 3) * 0x4000;
    const screen_base = (control >> 8) & 31;
    const eight_bpp = control & 0x80 != 0;
    var x: usize = 0;
    var u: usize = half(io, bg_hscroll + bg * 4);
    // A 32x32 map (the common case) never changes screen block, so the entry
    // address reduces to one row base plus the tile column.
    const map_row = screen_base * 2048 + row_base * 2;
    // Scrolls aligned to eight pixels (zero in most text scenes) make every
    // span a complete tile, so the row never needs partial-span bookkeeping.
    if (u & 7 == 0) {
        while (x < 240) {
            const entry: usize = if (wide == 0 and tall == 0)
                half(vram, map_row + ((u >> 3) & 31) * 2)
            else blk: {
                const block = ((u >> 8) & wide) + v_block;
                break :blk half(vram, (screen_base + block) * 2048 + (row_base + ((u >> 3) & 31)) * 2);
            };
            const flip = entry & 0x400 != 0;
            const py = y_base ^ (if (entry & 0x800 != 0) @as(usize, 7) else 0);
            const tile = entry & 0x3ff;
            if (eight_bpp) {
                const start = char_base + tile * 64 + py * 8;
                if (start + 8 <= 0x10000) {
                    if (flip) {
                        emitFullTile(overlay, true, true, bus, out, priorities, priority, x, start, 0);
                    } else {
                        emitFullTile(overlay, true, false, bus, out, priorities, priority, x, start, 0);
                    }
                } else if (!overlay) {
                    @memset(out[x..][0..8], 0);
                }
            } else {
                const start = char_base + tile * 32 + py * 4;
                const palette_base = (entry >> 12) * 16;
                if (start + 4 <= 0x10000) {
                    if (flip) {
                        emitFullTile(overlay, false, true, bus, out, priorities, priority, x, start, palette_base);
                    } else {
                        emitFullTile(overlay, false, false, bus, out, priorities, priority, x, start, palette_base);
                    }
                } else if (!overlay) {
                    @memset(out[x..][0..8], 0);
                }
            }
            x += 8;
            u += 8;
        }
        return true;
    }
    while (x < 240) {
        const entry: usize = if (wide == 0 and tall == 0)
            half(vram, map_row + ((u >> 3) & 31) * 2)
        else blk: {
            const block = ((u >> 8) & wide) + v_block;
            // Screen blocks stay contiguous past the 32-block index: a 64x64 map
            // near the end of the 64 KiB map area reads into VRAM's upper 32 KiB
            // instead of wrapping back to block zero.
            break :blk half(vram, (screen_base + block) * 2048 + (row_base + ((u >> 3) & 31)) * 2);
        };
        const flip = entry & 0x400 != 0;
        const py = y_base ^ (if (entry & 0x800 != 0) @as(usize, 7) else 0);
        const tile = entry & 0x3ff;
        const first_px = u & 7;
        const count = @min(240 - x, 8 - first_px);
        if (eight_bpp) {
            const start = char_base + tile * 64 + py * 8;
            if (start + 8 <= 0x10000) {
                emitSegment(overlay, true, bus, out, priorities, priority, x, count, first_px, flip, start, 0);
            } else if (!overlay) {
                // Past the 64 KiB char area the tile is transparent; the
                // non-overlay pass must still clear its pixels.
                @memset(out[x..][0..count], 0);
            }
        } else {
            const start = char_base + tile * 32 + py * 4;
            const palette_base = (entry >> 12) * 16;
            if (start + 4 <= 0x10000) {
                emitSegment(overlay, false, bus, out, priorities, priority, x, count, first_px, flip, start, palette_base);
            } else if (!overlay) {
                @memset(out[x..][0..count], 0);
            }
        }
        x += count;
        u += count;
    }
    return true;
}

/// Renders one text-bg scanline into `out`, tagging opaque pixels with 0x8000.
/// Returns false for non-text/mosaic layers (leaving `out` untouched); the
/// caller falls back to per-pixel `sample`.
pub fn textRow(bus: anytype, mode: u8, bg: usize, y: usize, out: *[240]u16) bool {
    return rasterTextRow(false, bus, mode, bg, y, out, null, 0);
}

/// Renders the complete 256-pixel circular row of a 32x32 text map (all 32
/// tile columns at the current vertical scroll). Any 240-pixel scanline with
/// the same vertical scroll is a circular slice of this row.
pub fn textRowCircular(bus: anytype, mode: u8, bg: usize, y: usize, out: *[256]u16) bool {
    if (!(mode == 0 or (mode == 1 and bg < 2))) return false;
    const io = &bus.io;
    const vram = &bus.vram;
    const control: usize = half(io, bg_control + bg * 2);
    if (control & 0xc040 != 0) return false;
    const v = y + half(io, bg_vscroll + bg * 4);
    const row_base = ((v >> 3) & 31) * 32;
    const y_base = v & 7;
    const char_base = ((control >> 2) & 3) * 0x4000;
    const screen_base = (control >> 8) & 31;
    const eight_bpp = control & 0x80 != 0;
    const map_row = screen_base * 2048 + row_base * 2;
    var col: usize = 0;
    while (col < 32) : (col += 1) {
        const entry: usize = half(vram, map_row + col * 2);
        const flip = entry & 0x400 != 0;
        const py = y_base ^ (if (entry & 0x800 != 0) @as(usize, 7) else 0);
        const tile = entry & 0x3ff;
        const x = col * 8;
        if (eight_bpp) {
            const start = char_base + tile * 64 + py * 8;
            if (start + 8 <= 0x10000) {
                if (flip) {
                    emitFullTile(false, true, true, bus, out, null, 0, x, start, 0);
                } else {
                    emitFullTile(false, true, false, bus, out, null, 0, x, start, 0);
                }
            } else {
                @memset(out[x..][0..8], 0);
            }
        } else {
            const start = char_base + tile * 32 + py * 4;
            const palette_base = (entry >> 12) * 16;
            if (start + 4 <= 0x10000) {
                if (flip) {
                    emitFullTile(false, false, true, bus, out, null, 0, x, start, palette_base);
                } else {
                    emitFullTile(false, false, false, bus, out, null, 0, x, start, palette_base);
                }
            } else {
                @memset(out[x..][0..8], 0);
            }
        }
    }
    return true;
}

/// Renders a text layer over pixels still transparent in `out`. Opaque pixels
/// get their layer priority; covered pixels are skipped before the tile palette
/// lookup.
pub fn overlayTextRow(bus: anytype, mode: u8, bg: usize, y: usize, out: *[240]u16, priorities: *[240]u8, priority: u2) bool {
    return rasterTextRow(true, bus, mode, bg, y, out, priorities, priority);
}

fn textPixel(bus: anytype, bg: usize, control: usize, x: usize, y: usize) ?u16 {
    const u = x + half(&bus.io, bg_hscroll + bg * 4);
    const v = y + half(&bus.io, bg_vscroll + bg * 4);
    // Screen blocks hold 32x32 entries; a 512px-wide/-tall map adds one block per axis.
    const wide = (control >> 14) & 1;
    const tall = control >> 15;
    const block = ((u >> 8) & wide) + ((v >> 8) & tall) * (1 + wide);
    const screen = ((control >> 8) & 31) + block;
    const offset = ((v >> 3) & 31) * 32 + ((u >> 3) & 31);
    const entry: usize = half(&bus.vram, screen * 2048 + offset * 2);
    const px = (u & 7) ^ (if (entry & 0x400 != 0) @as(usize, 7) else 0);
    const py = (v & 7) ^ (if (entry & 0x800 != 0) @as(usize, 7) else 0);
    const base = ((control >> 2) & 3) * 0x4000;
    const pixel = (entry & 0x3ff) * 64 + py * 8 + px;
    if (control & 0x80 != 0) {
        if (base + pixel >= 0x10000) return null;
        return indexedColor(bus, bus.vram[base + pixel]);
    }
    if (base + pixel / 2 >= 0x10000) return null;
    const pair = bus.vram[base + pixel / 2];
    const nibble = cache.nibble(pair, px);
    if (nibble == 0) return null;
    return indexedColor(bus, (entry >> 12) * 16 + nibble);
}

fn affinePixel(bus: anytype, control: usize, x: usize, y: usize) ?u16 {
    const size = @as(usize, 128) << @as(u2, @truncate(control >> 14));
    if (control & 0x2000 == 0 and (x >= size or y >= size)) return null;
    const u = x & (size - 1);
    const v = y & (size - 1);
    const screen = ((control >> 8) & 31) * 2048;
    // Affine maps are linear too: a map near the top of the 64 KiB map area may
    // extend into remaining VRAM instead of wrapping.
    const tile: usize = bus.vram[screen + (v / 8) * (size / 8) + u / 8];
    const base = ((control >> 2) & 3) * 0x4000;
    return indexedColor(bus, bus.vram[base + tile * 64 + (v & 7) * 8 + (u & 7)]);
}

fn bitmapPixel(bus: anytype, mode: u8, x: usize, y: usize) ?u16 {
    const width: usize = if (mode == 5) 160 else 240;
    const height: usize = if (mode == 5) 128 else 160;
    if (x >= width or y >= height) return null;
    const page: usize = if (mode != 3 and bus.io[dispcnt] & 16 != 0) 0xa000 else 0;
    const p = y * width + x;
    if (mode == 4) return indexedColor(bus, bus.vram[page + p]);
    return half(&bus.vram, page + p * 2) & cache.color_mask;
}

/// Copies BGR555 pixels from byte-addressed VRAM into `dst`, clearing the
/// palette bit in the unused top bit. Spans may start at an odd byte; the
/// vector path loads 16 bytes at a time on little-endian hosts.
pub fn copyPixels(dst: []u16, bytes: []const u8) void {
    const Lanes = @Vector(8, u16);
    var i: usize = 0;
    if (builtin.cpu.arch.endian() == .little) {
        while (i + 8 <= dst.len) : (i += 8) {
            const pixels: Lanes = @bitCast(bytes[2 * i ..][0..16].*);
            dst[i..][0..8].* = pixels & @as(Lanes, @splat(cache.color_mask));
        }
    }
    while (i < dst.len) : (i += 1) dst[i] = half(bytes, 2 * i) & cache.color_mask;
}

test "unaligned bitmap spans preserve little endian colors and scalar tails" {
    var bytes: [35]u8 = undefined;
    for (&bytes, 0..) |*v, i| v.* = @truncate(i * 97);
    var out: [17]u16 = undefined;
    copyPixels(&out, bytes[1..]);
    for (out, 0..) |pixel, i| try std.testing.expectEqual(half(&bytes, 1 + i * 2) & 0x7fff, pixel);
}

/// Copies an unrotated bitmap line into `row`, recording the VRAM pages it
/// read in `bus.video_cache`.
///
/// Requires BG2 enabled by the caller, X origin 0, no BG2 mosaic, PA = 1.0 and
/// PC = 0, so each source pixel comes from one VRAM row. Mode 5 pixels past 160
/// and rows outside the bitmap use `backdrop`. Returns false for scaled,
/// rotated or horizontally scrolled transforms, leaving `row` untouched.
pub fn bitmapRow(bus: anytype, mode: u8, y: usize, row: *[240]u16, backdrop: u16) bool {
    const origin = bus.affine.origin[0];
    if (origin[0] != 0 or bus.io[bg_control + 4] & 0x40 != 0 or half(&bus.io, affine_base) != 256 or half(&bus.io, affine_base + 4) != 0) return false;
    const source_y: usize = @intCast(@as(u32, @bitCast(@as(i32, origin[1]))) >> 8);
    const width: usize = if (mode == 5) 160 else 240;
    if (source_y >= (if (mode == 5) @as(usize, 128) else 160)) {
        @memset(row, backdrop);
        return true;
    }
    const page: usize = if (mode != 3 and bus.io[dispcnt] & 16 != 0) 0xa000 else 0;
    const stride: usize = if (mode == 4) width else width * 2;
    const start = page + source_y * stride;
    if (mode == 4) {
        for (row[0..width], bus.vram[start..][0..width]) |*pixel, index| pixel.* = cache.color(bus, index);
    } else {
        copyPixels(row[0..width], bus.vram[start..]);
    }
    @memset(row[width..], backdrop);
    bus.video_cache.bitmap(y, start, stride);
    return true;
}

/// Samples background `bg` at screen pixel (`x`, `y`); returns its BGR555 color,
/// or null where the background is transparent.
///
/// `mode` is DISPCNT display mode; the caller must pass a background the mode
/// implements: BG0-3 in mode 0, BG0-1 text or BG2-3 affine in modes 1-2, BG2 in
/// modes 3-5. Horizontal mosaic affects every layer; vertical mosaic affects
/// text layers here and affine layers through the latched origin in
/// `Affine.origin`. For affine layers `y` is ignored: the line origin already
/// picked the row.
pub fn sample(bus: anytype, mode: u8, bg: usize, x: usize, y: usize) ?u16 {
    const control: usize = half(&bus.io, bg_control + bg * 2);
    var sx = x;
    var sy = y;
    if (control & 0x40 != 0) {
        const factors: usize = bus.io[mosaic];
        sx -= sx % ((factors & 15) + 1);
        if (mode == 0 or bg < 2) sy -= sy % ((factors >> 4) + 1);
    }
    if (mode == 0 or (mode == 1 and bg < 2)) return textPixel(bus, bg, control, sx, sy);

    const r = affine_base + (bg - 2) * 16;
    const col: i32 = @intCast(sx);
    const origin = bus.affine.origin[bg - 2];
    const fx = origin[0] + col * signed(&bus.io, r);
    const fy = origin[1] + col * signed(&bus.io, r + 4);
    // Bitcasting to unsigned turns negative refs into huge coordinates: bitmap
    // bounds checks reject them; affine wrapping masks them back.
    const u = @as(u32, @bitCast(fx)) >> 8;
    const v = @as(u32, @bitCast(fy)) >> 8;
    return if (mode < 3) affinePixel(bus, control, u, v) else bitmapPixel(bus, mode, u, v);
}

/// Renders one affine tile layer scanline into `out`, tagging opaque pixels
/// with 0x8000 like the text rows. This mirrors `sample`/`affinePixel` for a
/// whole line: the reference is the latched `bus.affine.origin`, the
/// horizontal mosaic group repeats the first sample of the group, and the
/// tile index wraps or hides exactly as the per-pixel path does. Returns
/// false for layers that are not affine tile backgrounds.
pub fn affineRow(bus: anytype, mode: u8, bg: usize, out: *[240]u16) bool {
    if (!((mode == 1 and bg == 2) or (mode == 2 and (bg == 2 or bg == 3)))) return false;
    const io = &bus.io;
    const vram = &bus.vram;
    const control: usize = half(io, bg_control + bg * 2);
    const r = affine_base + (bg - 2) * 16;
    const size: usize = @as(usize, 128) << @as(u2, @truncate(control >> 14));
    const wrap = control & 0x2000 != 0;
    const screen = ((control >> 8) & 31) * 2048;
    const base = ((control >> 2) & 3) * 0x4000;
    const stride = size / 8;
    const origin = bus.affine.origin[bg - 2];
    const pa = signed(io, r);
    const pb = signed(io, r + 4);
    const step: usize = if (control & 0x40 != 0) (io[mosaic] & 15) + 1 else 1;
    var x: usize = 0;
    while (x < 240) : (x += 1) {
        const sx = if (step == 1) x else x - x % step;
        const col: i32 = @intCast(sx);
        const fx = origin[0] + col * pa;
        const fy = origin[1] + col * pb;
        const u: usize = @as(u32, @bitCast(fx)) >> 8;
        const v: usize = @as(u32, @bitCast(fy)) >> 8;
        if (!wrap and (u >= size or v >= size)) {
            out[x] = 0;
            continue;
        }
        const uu = u & (size - 1);
        const vv = v & (size - 1);
        const tile: usize = vram[screen + (vv / 8) * stride + uu / 8];
        const index: usize = vram[base + tile * 64 + (vv & 7) * 8 + (uu & 7)];
        out[x] = if (index == 0) 0 else cache.opaque_tag | cache.color(bus, index);
    }
    return true;
}

const Bus = struct {
    affine: Affine = .{},
    io: [0x400]u8 = @splat(0),
    palette: [0x400]u8 = @splat(0),
    vram: [0x18000]u8 = @splat(0),
};

const expect = std.testing.expectEqual;

test "PB/PD changes affect future steps, writes replace the stepped reference" {
    var b: Bus = .{};
    b.io[0] = 2;
    b.io[1] = 12;
    b.io[0x23] = 1; // BG2PB = 256
    b.io[0x27] = 0xff; // BG2PD = -256
    b.io[0x33] = 2; // BG3PB = 512
    b.affine.beginVisible(&b.io, 0);
    try expect([2]i28{ 0, 0 }, b.affine.origin[0]);
    try expect([2]i28{ 0, 0 }, b.affine.origin[1]);
    // After line 0 is drawn the references step by PB/PD for line 1.
    b.affine.stepLine(&b.io);
    b.affine.beginVisible(&b.io, 1);
    try expect([2]i28{ 256, -256 }, b.affine.origin[0]);
    try expect([2]i28{ 512, 0 }, b.affine.origin[1]);
    // Line 1's step uses the updated PB (768) and keeps accumulating Y.
    b.io[0x23] = 3;
    b.affine.stepLine(&b.io);
    b.affine.beginVisible(&b.io, 2);
    try expect([2]i28{ 1024, -512 }, b.affine.origin[0]);
    try expect([2]i28{ 1024, 0 }, b.affine.origin[1]);
    // A partial BG2X write reloads only X; Y keeps the stepped value, and the
    // written value is used directly by line 3 without another PB/PD step.
    b.io[0x28..0x2c].* = .{ 0, 0, 0, 0 };
    b.affine.write(&b.io, 0x2b);
    b.affine.beginVisible(&b.io, 3);
    try expect([2]i28{ 0, -512 }, b.affine.origin[0]);
    // After line 3 is drawn, X steps from the written value with the new PB.
    b.affine.stepLine(&b.io);
    b.affine.beginVisible(&b.io, 4);
    try expect([2]i28{ 768, -768 }, b.affine.origin[0]);
    try expect([2]i28{ 1536, 0 }, b.affine.origin[1]);
    // A new frame reloads the written BGxX/BGxY registers at line 0.
    b.io[0x28..0x30].* = .{ 0x34, 0x12, 0, 0, 0, 0, 0, 0 };
    b.affine.beginVisible(&b.io, 0);
    try expect([2]i28{ 0x1234, 0 }, b.affine.origin[0]);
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
    b.affine.stepLine(&b.io);
    b.affine.beginVisible(&b.io, 1);
    try expect(0, b.affine.origin[0][1]);
    b.affine.stepLine(&b.io);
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
    // Wrapping the map back to block 3 would fetch tile 2 instead.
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
    b.vram[0x5780] = 0x11; // would be fetched if the byte offset wrapped at 16 bits
    b.palette[1 * 2] = 55;
    try expect(null, sample(&b, 0, 0, 0, 0));
    var row: [240]u16 = undefined;
    try std.testing.expect(textRow(&b, 0, 0, 0, &row));
    try expect(0, row[0] & 0x8000);

    // 8bpp: tile 300 starts at 0x10b00; an address wrap would hit 0xb00.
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
    try expect(91, affinePixel(&b, cnt, 0, 136));
    // Wrapping the offset would read byte 0x0080 instead.
    b.vram[0x80] = 2; // map entry tile 2, whose row 0 also starts at 0x80
    try expect(91, affinePixel(&b, cnt, 0, 136));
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

test "affineRow matches per-pixel affine sampling across configurations" {
    const Check = struct {
        fn run(b: *Bus, mode: u8, bg: usize) !void {
            var row: [240]u16 = undefined;
            try std.testing.expect(affineRow(b, mode, bg, &row));
            for (0..240) |x| {
                const expected = sample(b, mode, bg, x, 0);
                const actual: ?u16 = if (row[x] & 0x8000 != 0) row[x] & 0x7fff else null;
                try std.testing.expectEqual(expected, actual);
            }
        }
    };
    var b: Bus = .{};
    for (&b.vram, 0..) |*v, i| v.* = @truncate((i * 37 + 11) >> 1);
    for (0..512) |i| std.mem.writeInt(u16, b.palette[i * 2 ..][0..2], @truncate(i * 7919 +% 0x1234), .little);
    // Mode 1 BG2: 256x256 map, screen block 5, char block 1, no wrap.
    b.io[bg_control + 4] = 0x04;
    b.io[bg_control + 5] = 0x45;
    b.io[affine_base] = 0xc0;
    b.io[affine_base + 1] = 0x00;
    b.io[affine_base + 4] = 0x40;
    b.io[affine_base + 5] = 0x01;
    b.affine.origin[0] = .{ 0x0012345, 0x0008765 };
    try Check.run(&b, 1, 2);
    // Wrapping 128x128 map with horizontal mosaic and a negative step.
    b.io[bg_control + 4] = 0x44;
    b.io[bg_control + 5] = 0x2a;
    b.io[mosaic] = 0x02;
    b.io[affine_base] = 0x80;
    b.io[affine_base + 1] = 0xff;
    b.io[affine_base + 4] = 0x00;
    b.io[affine_base + 5] = 0x02;
    b.affine.origin[0] = .{ -0x0012000, 0x0003fff };
    try Check.run(&b, 1, 2);
    // Mode 2 BG3 uses its own affine registers and reference.
    b.io[bg_control + 6] = 0x0c;
    b.io[bg_control + 7] = 0x06;
    b.io[affine_base + 16] = 0x55;
    b.io[affine_base + 17] = 0x01;
    b.io[affine_base + 20] = 0x20;
    b.io[affine_base + 21] = 0x00;
    b.affine.origin[1] = .{ 0x0005a00, -0x0000100 };
    try Check.run(&b, 2, 3);
    try std.testing.expect(!affineRow(&b, 2, 0, undefined));
    try std.testing.expect(!affineRow(&b, 3, 2, undefined));
}
