// SPDX-License-Identifier: MPL-2.0
//! Per-scanline render cache for the GBA. A line is reusable while DISPCNT,
//! STEREOCNT, the BG and effect registers and the affine origins are unchanged.
//! Only direct bitmap lines track the 1 KiB VRAM pages they read; every other
//! line is invalidated by any VRAM write, and any palette write invalidates
//! every cached line. OAM writes invalidate only the lines whose entry spans
//! are covered (affine matrix words update every affine sprite sampling that
//! matrix), and palette/VRAM generations expire the rasterized row caches.
const std = @import("std");
const Self = @This();

/// Visible scanlines per frame and the number of lines sharing one dirty word.
const line_count = 160;
const group_lines = 32;
const group_count = line_count / group_lines;
/// Direct bitmap rows are tracked in 1 KiB VRAM pages.
const vram_page_size = 1024;
/// Palette entries mirrored from the 1 KiB palette RAM.
const palette_count = 512;

/// BGR555 pixel layout: 15 color bits and the tag set on opaque pixels of
/// pre-rasterized text rows.
pub const color_mask: u16 = 0x7fff;
pub const opaque_tag: u16 = 0x8000;

/// Identity of one cached text-layer row: the layer's display state plus the
/// palette/VRAM generations it was rendered from.
pub const TextKey = struct {
    control: u16 = 0,
    hscroll: u16 = 0,
    vscroll: u16 = 0,
    mode: u8 = 0xff,
    valid: bool = false,
    circular: bool = false,
    palette_gen: u32 = 0,
    vram_gen: u32 = 0,

    pub inline fn matches(self: TextKey, other: TextKey) bool {
        return self.valid and self.mode == other.mode and self.control == other.control and
            self.hscroll == other.hscroll and self.vscroll == other.vscroll and
            self.circular == other.circular and
            self.palette_gen == other.palette_gen and self.vram_gen == other.vram_gen;
    }
};

/// Identity of one cached sprite scanline: the OBJ display state, the OAM
/// change stamp of the entries covering the line, and the OBJ palette/VRAM
/// generations it was rendered from.
pub const SpriteKey = struct {
    control: u16 = 0,
    mosaic: u8 = 0,
    oam_stamp: u32 = 0,
    palette_gen: u32 = 0,
    vram_gen: u32 = 0,
    any: bool = false,
    valid: bool = false,

    pub inline fn matches(self: SpriteKey, other: SpriteKey) bool {
        return self.valid and self.control == other.control and self.mosaic == other.mosaic and
            self.oam_stamp == other.oam_stamp and self.palette_gen == other.palette_gen and
            self.vram_gen == other.vram_gen;
    }
};

/// Per-thread scratch holding the cached text rows, sprite lines and keys,
/// owned by the cache instance whose address and epoch are recorded. Keeping
/// the stores out of `Self` avoids inflating by-value Core frames in Debug builds.
pub const RowCache = struct {
    owner: usize = 0,
    epoch: u32 = 0,
    keys: [line_count][4]TextKey = @splat(@splat(.{})),
    pixels: [line_count][4][256]u16 = undefined,
    sprite_keys: [line_count]SpriteKey = @splat(.{}),
    sprites: [line_count][240]u32 = undefined,
};
threadlocal var row_cache: RowCache = .{};

const Line = struct {
    display: [4]u8,
    registers: [78]u8,
    origin: [2][2]i28,
};

const SwapEvent = struct { dot: u16, on: bool };

// Line validity.
/// One bit per visible scanline, in 32-line groups: a set bit forces a redraw.
dirty: [group_count]u32 = @splat(0xffffffff),
/// Scanlines whose result depends on general state such as OAM, palette or
/// affine sampling; a VRAM write invalidates them all.
general: [group_count]u32 = @splat(0xffffffff),
/// Per-1 KiB VRAM page and 32-line group: a set bit marks a group holding a
/// direct bitmap row that reads the page.
pages: [0x18000 / vram_page_size][group_count]u32 = @splat(@splat(0)),
/// Saved display, register and affine-origin state for each visible line.
lines: [line_count]Line = undefined,

// Palette mirrors read by background and object sampling.
/// BGR555 palette mirror.
colors: [palette_count]u16 = undefined,
/// Tagged colors for 4bpp text lookups; palette indices whose low nibble is
/// zero are transparent.
text4: [palette_count]u16 = undefined,
/// Tagged colors for 8bpp text lookups; only palette index zero is transparent.
text8: [palette_count]u16 = undefined,
/// Set when palette memory changed and `colors` must be reloaded.
palette_dirty: bool = true,
/// Incremented when a BG palette byte (0x000-0x1ff) changes.
palette_bg_gen: u32 = 1,
/// Incremented when an OBJ palette byte (0x200-0x3ff) changes.
palette_obj_gen: u32 = 1,
/// Incremented when any VRAM byte changes.
vram_gen: u32 = 1,
/// Incremented when an OBJ VRAM byte (0x10000-0x17fff) changes.
vram_obj_gen: u32 = 1,
/// Nonzero once the thread-local text-row scratch has been bound to this cache
/// instance; reset to zero with the rest of the cache on a state load.
row_epoch: u32 = 0,

// Transient OAM summary: bit masks of entries whose vertical range covers each
// visible line; invalidated by `oam_gen` after OAM writes and rebuilt lazily.
oam_gen: u32 = 1,
oam_built_gen: u32 = 0,
oam_lines: [160][2]u64 = @splat(.{ 0, 0 }),
// Base of the bus OAM array, refreshed on every draw. OAM writes use it to
// map the written byte back to its OAM entry so only lines that entry could
// cover are invalidated; a null or stale base falls back to invalidating all.
oam_base: ?[*]u8 = null,
// Per-line OAM change stamps: a line's stamp advances only when an entry whose
// vertical span covers that line changes, so cached sprite pixels for other
// lines stay reusable.
oam_change_seq: u32 = 0,
oam_line_gen: [line_count]u32 = @splat(0),

// STEREOCNT green-swap timeline for the current line.
/// Green-swap state at dot 0 and the dots of its changes during the line. The
/// bit is sampled per output pixel, so a mid-line write only swaps the pixels
/// fetched after it changed.
swap_start: bool = false,
swap_events: [8]SwapEvent = undefined,
swap_count: u8 = 0,

/// Per-pixel capture cursor for simple bitmap/affine lines.
/// Hardware fetches pixel x at dot 32 + 2*x in mode 2 and 35 + 4*x in modes
/// 3-4; capturing at that cycle samples VRAM and the layer enables as they
/// stand then, which a whole-line HBlank render cannot recover. `capture_line`
/// is the visible line being sampled (0xff when none), `captured_line` the last
/// line whose 240 pixels were all sampled.
capture_line: u8 = 0xff,
captured_line: u8 = 0xff,
capture_next: u16 = 0,
capture_dot: u16 = 32,
capture_step: u8 = 4,

inline fn lineGroup(y: usize) usize {
    return y / group_lines;
}

inline fn lineBit(y: usize) u32 {
    return @as(u32, 1) << @intCast(y % group_lines);
}

/// Starts a line's green-swap timeline from the bit visible at dot 0.
pub fn resetSwap(self: *Self, on: bool) void {
    self.swap_start = on;
    self.swap_count = 0;
}

/// Arms per-pixel capture for visible line `y`, whose pixels are fetched
/// every `step` cycles starting at `dot`.
pub fn beginCapture(self: *Self, y: u8, step: u8, dot: u16) void {
    self.capture_line = y;
    self.capture_next = 0;
    self.capture_dot = dot;
    self.capture_step = step;
    self.captured_line = 0xff;
}

/// Drops any in-progress capture and the completed-capture marker; used at
/// each scanline boundary.
pub fn resetCapture(self: *Self) void {
    self.capture_line = 0xff;
    self.captured_line = 0xff;
}

/// Records a STEREOCNT green-swap transition at `dot` within the current line.
pub fn swapEvent(self: *Self, dot: u16, on: bool) void {
    if (self.swap_count == self.swap_events.len) return;
    self.swap_events[self.swap_count] = .{ .dot = dot, .on = on };
    self.swap_count += 1;
}

/// Green-swap bit sampled at `dot` (the output sampling dot; video.zig samples
/// it at 47 + 4*x for visible pixel x).
pub fn swapAt(self: *const Self, dot: u16) bool {
    var on = self.swap_start;
    for (self.swap_events[0..self.swap_count]) |event| {
        if (event.dot > dot) break;
        on = event.on;
    }
    return on;
}

/// Reports whether any pixel of this line can be green-swapped. Lines with a
/// live timeline bypass the scanline cache because their output depends on the
/// cycle each change arrived, not only on the register value at HBlank.
pub fn swapActive(self: *const Self) bool {
    if (self.swap_start) return true;
    for (self.swap_events[0..self.swap_count]) |event| if (event.on) return true;
    return false;
}

/// Records that line `y` is a direct bitmap row reading [start, start + len).
///
/// The row stops depending on general state and instead depends on every 1 KiB
/// VRAM page its span touches, so unrelated page writes keep it reusable.
pub fn bitmap(self: *Self, y: usize, start: usize, len: usize) void {
    const bit = lineBit(y);
    const group = lineGroup(y);
    self.general[group] &= ~bit;
    for (start / vram_page_size..(start + len - 1) / vram_page_size + 1) |page| self.pages[page][group] |= bit;
}

/// Marks line `y` as needing a redraw and depending on general state.
///
/// Captured and green-swapped lines depend on the cycle a write arrived rather
/// than on the final register state, so the cache can neither serve nor keep
/// them. Page-tracked bitmap rows lose that tracking when they become general.
pub fn invalidateLine(self: *Self, y: usize) void {
    const bit = lineBit(y);
    const group = lineGroup(y);
    self.dirty[group] |= bit;
    self.general[group] |= bit;
}

/// Writes one VRAM byte at `offset` and invalidates every line that could read
/// its 1 KiB page. A same-value write leaves the cache untouched.
pub fn vramWrite(self: *Self, vram: *[0x18000]u8, offset: usize, value: u8) void {
    if (vram[offset] == value) return;
    self.vram_gen +%= 1;
    if (offset >= 0x10000) self.vram_obj_gen +%= 1;
    vram[offset] = value;
    self.invalidatePage(offset / vram_page_size);
}

/// Writes an aligned VRAM halfword in one pass. Both bytes usually share a
/// 1 KiB page; a halfword straddling a page boundary invalidates both.
pub fn vramWriteHalf(self: *Self, vram: *[0x18000]u8, offset: usize, value: u16) void {
    const lo: u8 = @truncate(value);
    const hi: u8 = @truncate(value >> 8);
    if (vram[offset] == lo and vram[offset + 1] == hi) return;
    self.vram_gen +%= 1;
    if (offset >= 0x10000) self.vram_obj_gen +%= 1;
    vram[offset] = lo;
    vram[offset + 1] = hi;
    const first = offset / vram_page_size;
    self.invalidatePage(first);
    const second = (offset + 1) / vram_page_size;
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
/// Used for palette bytes, whose per-line read sets are not tracked.
/// A same-value write leaves the cache untouched.
pub fn store(self: *Self, dest: *u8, value: u8) void {
    if (dest.* == value) return;
    dest.* = value;
    self.dirty = @splat(0xffffffff);
}

/// Writes one OAM byte and invalidates the lines its entry can cover, before
/// or after the write. Non-matrix bytes also expire the lazy per-line OAM
/// summary; affine matrix parameter bytes leave the entry spans unchanged and
/// only invalidate the lines of the affine sprites sampling that matrix.
pub fn oamWrite(self: *Self, dest: *u8, value: u8) void {
    if (dest.* == value) return;
    const base = self.oam_base orelse {
        dest.* = value;
        self.dirty = @splat(0xffffffff);
        self.oam_gen +%= 1;
        self.oam_change_seq +%= 1;
        self.oam_line_gen = @splat(self.oam_change_seq);
        return;
    };
    const at = @intFromPtr(dest);
    const start = @intFromPtr(base);
    if (at < start or at - start >= 0x400) {
        dest.* = value;
        self.dirty = @splat(0xffffffff);
        self.oam_gen +%= 1;
        self.oam_change_seq +%= 1;
        self.oam_line_gen = @splat(self.oam_change_seq);
        return;
    }
    // Affine matrix words sit in the padding halfword (bytes 6..7) of entries
    // 4n..4n+3, so they belong to matrix n rather than to the entry holding
    // them. Invalidate the lines covered by every affine sprite sampling n.
    if ((at - start) & 7 >= 6) {
        const matrix = ((at - start) >> 5) & 31;
        dest.* = value;
        self.oam_change_seq +%= 1;
        const stamp = self.oam_change_seq;
        for (0..128) |i| {
            const attr0 = std.mem.readInt(u16, base[i * 8 ..][0..2], .little);
            if (attr0 & 0x100 == 0) continue;
            const attr1 = std.mem.readInt(u16, base[i * 8 + 2 ..][0..2], .little);
            if ((attr1 >> 9) & 31 != matrix) continue;
            self.invalidateOamSpan(attr0, attr1, stamp);
        }
        return;
    }
    // An OAM entry only affects a scanline its vertical extent covers, so
    // invalidate the lines covered by the entry before and after the write.
    const entry = (at - start) & ~@as(usize, 7);
    const old0 = std.mem.readInt(u16, base[entry..][0..2], .little);
    const old1 = std.mem.readInt(u16, base[entry + 2 ..][0..2], .little);
    dest.* = value;
    const new0 = std.mem.readInt(u16, base[entry..][0..2], .little);
    const new1 = std.mem.readInt(u16, base[entry + 2 ..][0..2], .little);
    self.oam_change_seq +%= 1;
    self.invalidateOamSpan(old0, old1, self.oam_change_seq);
    self.invalidateOamSpan(new0, new1, self.oam_change_seq);
    self.oam_gen +%= 1;
}

// Object heights indexed by shape (square, horizontal, vertical) and size;
// mirrors the sprite size table used by the object renderer.
const oam_heights = [3][4]u32{
    .{ 8, 16, 32, 64 },
    .{ 8, 8, 16, 32 },
    .{ 16, 32, 32, 64 },
};

/// Marks every visible line covered by an OAM entry with the given attribute
/// words as needing a redraw. Entries the object search rejects cover none.
fn invalidateOamSpan(self: *Self, attr0: u16, attr1: u16, stamp: u32) void {
    const shape: usize = attr0 >> 14;
    if (shape == 3) return;
    const affine = attr0 & 0x100 != 0;
    const double_size = attr0 & 0x200 != 0;
    if (!affine and double_size) return;
    const span = oam_heights[shape][attr1 >> 14] * (if (double_size) @as(u32, 2) else 1);
    const y0: u32 = attr0 & 255;
    var k: u32 = 0;
    while (k < span) : (k += 1) {
        const y = (y0 + k) & 255;
        if (y < 160) {
            self.dirty[lineGroup(y)] |= lineBit(y);
            self.oam_line_gen[y] = stamp;
        }
    }
}

/// Writes one palette byte at `offset` and refreshes the cached BGR555 color.
///
/// The color at the touched index is rebuilt from the two palette bytes; a
/// same-value write leaves both the cache and the color untouched.
pub fn paletteWrite(self: *Self, palette: *[1024]u8, offset: usize, value: u8) void {
    if (palette[offset] == value) return;
    if (offset < 512) self.palette_bg_gen +%= 1 else self.palette_obj_gen +%= 1;
    self.store(&palette[offset], value);
    const index = offset / 2;
    self.setColor(index, decodeColor(palette, index));
}

/// Returns this thread's rasterized text-row scratch bound to this cache,
/// clearing stale keys when another cache instance or a state reset took it.
pub fn textRows(self: *Self) *RowCache {
    const id = @intFromPtr(self);
    if (self.row_epoch == 0) {
        self.row_epoch = 1;
        row_cache.keys = @splat(@splat(.{}));
        row_cache.sprite_keys = @splat(.{});
        row_cache.owner = id;
        row_cache.epoch = self.row_epoch;
    } else if (row_cache.owner != id or row_cache.epoch != self.row_epoch) {
        row_cache.keys = @splat(@splat(.{}));
        row_cache.sprite_keys = @splat(.{});
        row_cache.owner = id;
        row_cache.epoch = self.row_epoch;
    }
    return &row_cache;
}

/// Reloads the BGR555 palette mirror after palette memory or a state load.
pub fn refreshPalette(self: *Self, palette: []const u8) void {
    if (!self.palette_dirty) return;
    for (0..palette_count) |index| self.setColor(index, decodeColor(palette, index));
    self.palette_dirty = false;
}

/// Stores one BGR555 color and its tagged text-lookup forms.
fn setColor(self: *Self, index: usize, value: u16) void {
    self.colors[index] = value;
    // 8bpp only treats palette index zero as transparent; in 4bpp the first
    // entry of every 16-color bank is transparent.
    self.text8[index] = if (index == 0) 0 else opaque_tag | value;
    self.text4[index] = if (index & 15 == 0) 0 else opaque_tag | value;
}

fn decodeColor(palette: []const u8, index: usize) u16 {
    return std.mem.readInt(u16, palette[2 * index ..][0..2], .little) & color_mask;
}

/// BGR555 color for palette `index`. Buses with a video cache read the mirror;
/// minimal test buses without one fall back to palette memory.
pub fn color(bus: anytype, index: usize) u16 {
    if (@hasField(@TypeOf(bus.*), "video_cache")) return bus.video_cache.colors[index];
    return decodeColor(&bus.palette, index);
}

/// BGR555 color of the backdrop (palette index 0).
pub fn backdrop(bus: anytype) u16 {
    return color(bus, 0);
}

/// Reports whether line `y` can reuse its cached pixels.
///
/// Reloads `colors` first when palette memory changed. A hit also requires the
/// stored DISPCNT, STEREOCNT, BG/effect registers and affine origins to match;
/// DISPSTAT and VCOUNT are excluded because they change even when the output
/// does not. The layer enable pipeline is *not* derived from DISPCNT alone: a
/// mid-frame enable advances only as composed lines call `finishLine`, so the
/// renderer bypasses reuse while `Affine.pipelineBusy()` is true.
/// On a miss the current state is stored and the line is marked as depending on
/// general state.
pub fn reuse(self: *Self, bus: anytype, y: usize) bool {
    self.refreshPalette(&bus.palette);
    const group = lineGroup(y);
    const bits = &self.dirty[group];
    const flag = lineBit(y);
    const line = &self.lines[y];
    // DISPSTAT and VCOUNT change even when the line does not, so including
    // them would defeat reuse.
    if (bits.* & flag == 0 and std.mem.eql(u8, &line.display, bus.io[0..4]) and
        std.mem.eql(u8, &line.registers, bus.io[8..0x56]) and std.meta.eql(line.origin, bus.affine.origin)) return true;
    bits.* &= ~flag;
    self.general[group] |= flag;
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

test "invalidated lines become dirty and general while bitmap rows regain page tracking" {
    var cache: Self = .{};
    cache.dirty = @splat(0);
    cache.general = @splat(0);
    cache.invalidateLine(35);
    try std.testing.expect(cache.dirty[1] & 8 != 0 and cache.general[1] & 8 != 0);
    cache.bitmap(35, 0, 240);
    try std.testing.expect(cache.general[1] & 8 == 0);
    try std.testing.expect(cache.pages[0][1] & 8 != 0);
}

test "affine matrix writes invalidate only sprites sampling that matrix" {
    var cache: Self = .{};
    var oam: [0x400]u8 = @splat(0);
    cache.oam_base = &oam;
    cache.dirty = @splat(0);
    // Entry 0 is affine on lines 10..17 (8x8) sampling matrix 1.
    std.mem.writeInt(u16, oam[0..2], 10 | 0x100, .little);
    std.mem.writeInt(u16, oam[2..4], 1 << 9, .little);
    // Entry 1 is a non-affine sprite on lines 60..67.
    std.mem.writeInt(u16, oam[8..10], 60, .little);
    // Entry 2 is affine on lines 100..107 sampling matrix 2.
    std.mem.writeInt(u16, oam[16..18], 100 | 0x100, .little);
    std.mem.writeInt(u16, oam[18..20], 2 << 9, .little);
    // Matrix 1's PA is the padding halfword of entry 4.
    cache.oamWrite(&oam[4 * 8 + 6], 0x12);
    try std.testing.expect(cache.dirty[0] & (1 << 10) != 0);
    try std.testing.expect(cache.dirty[0] & (1 << 18) == 0);
    try std.testing.expect(cache.dirty[1] & (1 << (60 - 32)) == 0);
    try std.testing.expect(cache.dirty[3] & (1 << (100 - 96)) == 0);
    try std.testing.expect(cache.oam_line_gen[10] != 0);
    try std.testing.expectEqual(@as(u32, 0), cache.oam_line_gen[60]);
    try std.testing.expectEqual(@as(u32, 0), cache.oam_line_gen[100]);
}
