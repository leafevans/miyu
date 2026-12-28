// SPDX-License-Identifier: MPL-2.0
//! GB/GBC PPU with a pixel FIFO and per-dot LCD timing: owns VRAM, OAM, CGB palette
//! RAM and the 160x144 BGR555 framebuffer. `tick` advances base-clock dots and returns
//! pending VBlank/STAT IRQ bits.
const Self = @This();
const std = @import("std");
const Sgb = @import("sgb.zig").Sgb;
const expect = std.testing.expect;

/// Four DMG shade colors (BGR555), lightest to darkest.
pub const DmgPalette = [4]u16;
/// Full DMG palette set: BG, OBJ palette 0 and OBJ palette 1 shades. Per-title
/// colorization overrides supply all three.
pub const DmgColors = [12]u16;
/// Repeats a four-color tint across BG and both object palettes.
pub fn expandDmgPalette(colors: DmgPalette) DmgColors {
    return colors ++ colors ++ colors;
}

/// Grayscale output unless the host selects another tint.
pub const default_dmg_palette: DmgPalette = .{ 0x7fff, 0x56b5, 0x294a, 0 };
pub const default_dmg_colors: DmgColors = expandDmgPalette(default_dmg_palette);
/// A named DMG color preset and its BGR555 shades.
pub const PalettePreset = struct { name: []const u8, colors: DmgPalette };
/// DMG presets tint DMG output only; CGB palette RAM and SGB packets stay authoritative.
pub const dmg_presets = [_]PalettePreset{
    .{ .name = "Grayscale", .colors = .{ 0x7fff, 0x56b5, 0x294a, 0x0000 } },
    .{ .name = "DMG Green", .colors = .{ 0x2691, 0x19a9, 0x1105, 0x04a3 } },
    .{ .name = "GB Pocket", .colors = .{ 0x52d4, 0x4270, 0x2989, 0x10a3 } },
    .{ .name = "GB Light", .colors = .{ 0x7fcf, 0x738b, 0x56c3, 0x39e0 } },
};

/// Looks up a named DMG palette, ignoring ASCII case.
pub fn dmgPaletteByName(name: []const u8) ?DmgPalette {
    for (dmg_presets) |preset| {
        if (std.ascii.eqlIgnoreCase(preset.name, name)) return preset.colors;
    }
    return null;
}

cgb: bool = false,
/// True on CGB hardware even when `cgb` (CGB mode) is off. A DMG-only cart in compat
/// mode keeps CGB-only register behavior: VBK reads back bank 0, BGPI/OBPI stay
/// accessible with bit 6 reading as one.
cgb_hw: bool = false,
/// DMG color set: host tint or per-title override. Presentation option, not guest
/// state, but snapshots preserve the live value.
dmg_palette: DmgColors = default_dmg_colors,
/// Host toggle for SGB border output. When false an SGB machine reports the 160x144
/// Game Boy window instead of the 256x224 bordered frame; the border framebuffer
/// still updates. Host-local (not snapshotted).
sgb_border: bool = true,
/// BGR555 framebuffer, 160x144, red in bits 0-4.
pixels: [160 * 144]u16 = @splat(0x7fff),
/// Two 8 KiB VRAM banks; DMG uses bank 0 only.
vram: [2][8192]u8 = @splat(@splat(0)),
/// VBK (FF4F) bit 0: the VRAM bank mapped to the CPU.
bank: u8 = 0,
oam: [160]u8 = @splat(0),
/// CGB palette RAM: 64 bytes BG + 64 bytes OBJ, as BGR555 byte pairs.
pal: [2][64]u8 = @splat(@splat(0xff)),
/// Transient: expanded CGB BG palette colours (8 palettes x 4). Kept in sync
/// with `pal[0]` on palette writes and rebuilt after snapshot restore; excluded
/// from the snapshot wire so the format is unchanged.
cgb_bg_lut: [8][4]u16 = @splat(@splat(0x7fff)),
/// BCPS/OCPS write index, including the auto-increment bit.
index: [2]u8 = @splat(0),
lcdc: u8 = 0x91,
/// STAT bits 3-6 plus coincidence flag; mode bits come from `busMode`.
stat: u8 = 4,
scy: u8 = 0,
scx: u8 = 0,
/// Internal LY; `ly` reports 153 for the first four dots of line 153, then 0.
line: u8 = 0,
lyc: u8 = 0,
bgp: u8 = 0xfc,
obp: [2]u8 = @splat(0xff),
wy: u8 = 0,
wx: u8 = 0,
/// Internal window line counter, incremented after each drawn window row.
window_y: u8 = 0,
/// Set once LY reaches WY, keeping the window eligible for the rest of the frame.
wy_match: bool = false,
/// Dots elapsed in the current scanline, 0..455.
dot: u16 = 0,
/// Internal PPU mode 0-3; DMG bus reads use `busMode` instead.
mode: u8 = 2,
/// DMG startup quirk: the first line starts four dots in and reports mode 0.
startup: bool = false,
/// Dot where mode 3 ended; delays the DMG mode-0 report by one dot.
hblank: u16 = 0,
/// Pixels emitted so far on the current line.
x: u8 = 0,
/// True once the window became active on the current line.
window: bool = false,
/// Horizontal position inside the active window.
window_x: u8 = 0,
/// Dots the fetcher still stalls before producing the next pixel.
fetch_wait: u8 = 0,
/// Background FIFO: eight pixels, each byte holding both bit-plane bits.
fifo: [8]u8 = @splat(0),
/// Valid pixels left in the FIFO before a new tile fetch.
fifo_left: u8 = 0,
/// CGB attribute byte of the tile currently in the FIFO.
fifo_attr: u8 = 0,
/// Super Game Boy state and 256x224 border/window framebuffer. Inert unless
/// `sgb.enabled` (Model.sgb).
sgb: Sgb = .{},
/// Index into `sprites` of the next OBJ whose fetch interrupts the BG fetcher.
next_sprite: u8 = 0,
/// Map position of the previous OBJ fetch, for the same-tile fetch penalty.
last_tile: ?u8 = null,
/// Previous level of the shared STAT interrupt line, for edge detection.
stat_high: bool = false,
/// Pending IRQ bits: VBlank in bit 0, STAT in bit 1.
pending: u8 = 0,
/// OAM indices of up to ten sprites selected for this line, sorted by X.
sprites: [10]u8 = @splat(0),
/// Number of entries used in `sprites`.
count: u8 = 0,

fn ly(s: *const Self) u8 {
    return if (s.line == 153 and s.dot >= 4) 0 else s.line;
}

// DMG mode bits lag the internal IRQ sources: read locks can assert earlier
// than the matching write locks at the start of a mode.
fn busMode(s: *const Self) u8 {
    if (s.cgb) return s.mode;
    return switch (s.mode) {
        2 => if (s.startup or s.dot < 4) 0 else 2,
        3 => if (s.dot > 80) 3 else if (s.startup) 0 else 2,
        0 => if (s.dot == s.hblank and s.dot != 0) 3 else 0,
        else => 1,
    };
}

/// Returns the byte at `addr` from VRAM, OAM or an LCD register, or 0xff where the
/// PPU locks the CPU out. Reads use the bus-visible mode, which lags on DMG.
pub fn read(s: *Self, addr: u16) u8 {
    const p = (addr >> 1) & 1;
    return switch (addr) {
        0x8000...0x9fff => if (s.busMode() == 3 or (s.mode == 3 and !s.startup)) 0xff else s.vram[s.bank][addr - 0x8000],
        0xfe00...0xfe9f => if (s.busMode() == 3 or (s.mode >= 2 and !s.startup)) 0xff else s.oam[addr - 0xfe00],
        0xff40 => s.lcdc,
        0xff41 => 0x80 | s.stat | s.busMode(),
        0xff42 => s.scy,
        0xff43 => s.scx,
        0xff44 => s.ly(),
        0xff45 => s.lyc,
        0xff47 => s.bgp,
        0xff48, 0xff49 => s.obp[addr & 1],
        0xff4a => s.wy,
        0xff4b => s.wx,
        0xff4f => if (s.cgb_hw) 0xfe | s.bank else 0xff,
        0xff68, 0xff6a => if (s.cgb_hw) 0x40 | s.index[p] else 0xff,
        0xff69, 0xff6b => if (s.cgb and s.mode != 3) s.pal[p][s.index[p] & 63] else 0xff,
        else => 0xff,
    };
}

/// Writes VRAM, OAM, palettes or an LCD register and updates the STAT edge state.
/// Writes during locked modes are ignored.
pub fn write(s: *Self, addr: u16, value: u8) void {
    const p = (addr >> 1) & 1;
    switch (addr) {
        0x8000...0x9fff => if (s.busMode() != 3) {
            s.vram[s.bank][addr - 0x8000] = value;
        },
        0xfe00...0xfe9f => if (s.busMode() < 2 or (!s.cgb and s.dot == 80)) {
            s.oam[addr - 0xfe00] = value;
        },
        0xff40 => {
            if ((s.lcdc ^ value) & 0x80 != 0) {
                s.line = 0;
                s.window_y = 0;
                s.mode = if (value & 0x80 != 0) 2 else 0;
                // DMG starts with a short first line and no visible OAM mode.
                s.startup = !s.cgb and s.mode == 2;
                s.dot = if (s.startup) 4 else 0;
                s.wy_match = false;
                if (s.mode == 0) @memset(&s.pixels, 0x7fff);
            }
            s.lcdc = value;
        },
        0xff41 => {
            const was_high = s.stat_high;
            s.stat = (value & 0x78) | (s.stat & 4);
            // Writing STAT on DMG selects every STAT source for one cycle: with
            // the line low, LCDSTAT fires when the PPU is in mode 0/1/2 or the
            // LYC coincidence flag is set, regardless of the written enable bits.
            if (s.lcdc & 0x80 != 0 and !s.cgb_hw and !was_high and (s.mode <= 2 or s.stat & 4 != 0)) s.pending |= 2;
        },
        0xff42 => s.scy = value,
        0xff43 => s.scx = value,
        0xff45 => s.lyc = value,
        0xff47 => s.bgp = value,
        0xff48, 0xff49 => s.obp[addr & 1] = value,
        0xff4a => s.wy = value,
        0xff4b => s.wx = value,
        0xff4f => if (s.cgb) {
            s.bank = value & 1;
        },
        0xff68, 0xff6a => if (s.cgb_hw) {
            s.index[p] = value & 0xbf;
        },
        0xff69, 0xff6b => if (s.cgb) {
            const i = s.index[p];
            if (s.mode != 3) {
                s.pal[p][i & 63] = value;
                if (p == 0) s.refreshCgbBgLut();
            }
            if (i & 0x80 != 0) s.index[p] = 0x80 | ((i + 1) & 63);
        },
        else => return,
    }
    if (addr == 0xff40 or addr == 0xff41 or addr == 0xff45) s.updateStat();
}

// The enabled sources share one edge-triggered STAT line.
fn updateStat(s: *Self) void {
    if (s.lcdc & 0x80 == 0) return; // The comparison latch stops with the LCD.
    const match = s.ly() == s.lyc and (s.cgb or s.line == 0 or s.dot >= 4);
    s.stat = (s.stat & ~@as(u8, 4)) | @as(u8, @intFromBool(match)) << 2;
    // Sources assert the shared STAT line while their own mode/LYC condition holds.
    // The extra OAM trigger at VBlank entry is a one-shot interrupt in tick(), not
    // part of the level: it fires only if the line was low when entering VBlank.
    const mask: u8 = switch (s.mode) {
        0 => 8,
        1 => 16,
        2 => if (s.startup) 0 else 32,
        else => 0,
    };
    const high = s.stat & mask != 0 or (s.stat & 0x40 != 0 and match);
    if (high and !s.stat_high) s.pending |= 2;
    s.stat_high = high;
}

/// Advances the PPU by `cycles` base-clock dots and returns raised IRQ bits
/// (VBlank bit 0, STAT bit 1). The caller adds them to IF.
pub fn tick(s: *Self, cycles: u8) u8 {
    // LCD off: no dot or STAT state advances; just hand back queued IRQs.
    if (s.lcdc & 0x80 == 0) {
        const irq = s.pending;
        s.pending = 0;
        return irq;
    }
    // Fast lane for spans wholly inside the current line in mode 0/1: only the
    // dot counter moves, so skip the fetch/FIFO/STAT state machine. CGB hardware
    // still raises the OAM STAT source at dot 452 of line 143.
    const end_dot: u16 = s.dot + @as(u16, cycles);
    if (s.mode <= 1 and s.dot >= 4 and end_dot < 456 and
        !(s.cgb_hw and s.line == 143 and end_dot >= 452))
    {
        s.dot = end_dot;
        const irq = s.pending;
        s.pending = 0;
        return irq;
    }
    var left: u16 = cycles;
    while (left != 0 and s.lcdc & 0x80 != 0) {
        if (s.mode == 3) {
            const budget: u8 = @intCast(left);
            const step = s.transferFast(budget) orelse s.transfer(budget);
            s.dot += step;
            left -= step;
            if (s.x == 160) {
                if (s.sgb.enabled) s.sgb.noteScanline(s.line);
                if (s.window) s.window_y += 1;
                s.mode = 0;
                s.hblank = s.dot;
                s.updateStat();
            }
            continue;
        }
        if (s.mode == 2) {
            const first = s.dot == 0 or (s.startup and s.dot == 4);
            if (first) {
                s.count = 0;
                if (s.line == s.wy) s.wy_match = true;
            }
            const until = @min(if (s.dot < 4) @as(u16, 4) else 80, s.dot + left);
            var index = if (first) 0 else s.dot / 2;
            const h = s.height();
            while (index < until / 2 and s.count < 10) : (index += 1)
                s.scan(@intCast(index * 4), h);
            left -= until - s.dot;
            s.dot = until;
            if (until == 4) s.updateStat();
            if (until == 80) {
                s.mode = 3;
                s.x = 0;
                s.window = false;
                s.fetch_wait = 12 + (s.scx & 7);
                s.fifo_left = 0;
                s.next_sprite = 0;
                s.last_tile = null;
                s.updateStat();
            }
            continue;
        }
        const end: u16 = if (s.dot < 4) 4 else 456;
        // CGB hardware raises the OAM STAT source four dots before VBlank entry
        // even in DMG compat; skipped while the shared STAT line is already high.
        if (s.cgb_hw and s.line == 143 and s.dot < 452) {
            const step = @min(left, @min(end, 452) - s.dot);
            s.dot += step;
            left -= step;
            if (s.dot == 452 and !s.stat_high and s.stat & 0x20 != 0) s.pending |= 2;
            continue;
        }
        const step = @min(left, end - s.dot);
        s.dot += step;
        left -= step;
        if (s.dot != end) break;
        if (s.dot == 456) {
            s.dot = 0;
            s.startup = false;
            s.line += 1;
            if (s.line == 144) {
                s.pending |= 1;
                // Entering VBlank fires OAM STAT once if the line wasn't already
                // asserted; on CGB hardware that happened above.
                if (!s.stat_high and s.stat & 0x20 != 0) s.pending |= 2;
            }
            if (s.line == 154) {
                s.line = 0;
                s.window_y = 0;
                s.wy_match = false;
                if (s.sgb.enabled) s.sgb.finishFrame();
            }
            s.mode = if (s.line < 144) 2 else 1;
        }
        s.updateStat();
    }
    const irq = s.pending;
    s.pending = 0;
    return irq;
}

/// Fast entry for spans that start in mode 3 with the LCD on (the caller in
/// `gb.tickVideo` has already checked both). Advances pixel output and the
/// line-end transition; a span that reaches a line or window boundary or a
/// fetch wait falls back to the general `tick` state machine for the rest.
pub fn tickMode3(s: *Self, cycles: u8) u8 {
    if (cycles == 0) {
        // A carried half-dot can make a 1 T-cycle tick advance zero dots;
        // zero budget must not let transfer() trigger a window/sprite/dot change.
        const irq = s.pending;
        s.pending = 0;
        return irq;
    }
    const step = s.transferFast(cycles) orelse s.transfer(cycles);
    s.dot += step;
    if (s.x == 160) {
        if (s.sgb.enabled) s.sgb.noteScanline(s.line);
        if (s.window) s.window_y += 1;
        s.mode = 0;
        s.hblank = s.dot;
        s.updateStat();
    }
    if (step < cycles) return s.tick(cycles - step);
    const irq = s.pending;
    s.pending = 0;
    return irq;
}

/// Fast entry for OAM-scan spans that stay strictly inside mode 2 after the
/// four-dot startup boundary and before dot 80. Such a span only scans OAM and
/// advances the dot counter (no STAT edge fires), so it can skip the general
/// `tick` loop. Returns null for spans that touch a boundary or startup.
pub inline fn tickMode2(s: *Self, cycles: u8) ?u8 {
    if (s.startup or s.dot < 4) return null;
    const until: u16 = s.dot + @as(u16, cycles);
    if (until >= 80) return null;
    var index = s.dot / 2;
    const h = s.height();
    while (index < until / 2 and s.count < 10) : (index += 1)
        s.scan(@intCast(index * 4), h);
    s.dot = until;
    const irq = s.pending;
    s.pending = 0;
    return irq;
}

fn windowVisible(s: *const Self) bool {
    return s.wy_match and s.wx < 167 and s.lcdc & 0x20 != 0 and (s.cgb or s.lcdc & 1 != 0);
}

fn height(s: *const Self) u8 {
    return if (s.lcdc & 4 == 0) 8 else 16;
}

inline fn scan(s: *Self, i: u8, h: u8) void {
    if ((s.line + 16) -% s.oam[i] >= h) return;
    // Fetch order is left to right, even on CGB — where overlapping
    // nontransparent pixels tie-break on OAM index, not X.
    var j = s.count;
    while (j > 0 and s.oam[s.sprites[j - 1] + 1] > s.oam[i + 1]) : (j -= 1)
        s.sprites[j] = s.sprites[j - 1];
    s.sprites[j] = i;
    s.count += 1;
}

inline fn sample(s: *const Self, tile: usize, attr: u8, x: u8, y: u8) u8 {
    const data = &s.vram[if (s.cgb) (attr >> 3) & 1 else 0];
    const bit: u3 = @truncate(if (attr & 0x20 == 0) ~x else x);
    const off = tile * 16 + (y & 7) * 2;
    return ((data[off] >> bit) & 1) | (((data[off + 1] >> bit) & 1) << 1);
}

fn color(s: *const Self, obj: bool, attr: u8, id: u8) u16 {
    if (s.cgb) {
        if (!obj) return s.cgb_bg_lut[attr & 7][id & 3];
        const pal = &s.pal[@intFromBool(obj)];
        const i = (attr & 7) * 8 + id * 2;
        return std.mem.readInt(u16, pal[i..][0..2], .little) & 0x7fff;
    }
    const palette_index: usize = if (obj) 4 + 4 * ((attr >> 4) & 1) else 0;
    const reg = if (obj) s.obp[(attr >> 4) & 1] else s.bgp;
    return s.dmg_palette[palette_index + ((reg >> @intCast(id * 2)) & 3)];
}

inline fn cgbBgColor(pal: *const [64]u8, base: usize, bg: u8) u16 {
    return std.mem.readInt(u16, pal[base + @as(usize, bg & 3) * 2 ..][0..2], .little) & 0x7fff;
}

inline fn dmgBgColor(s: *const Self, bgp: u8, bg: u8) u16 {
    return s.dmg_palette[(bgp >> @intCast((bg & 3) * 2)) & 3];
}

inline fn objColor(s: *const Self, flags: u8, id: u8) u16 {
    if (s.cgb) {
        const idx = @as(usize, flags & 7) * 8 + @as(usize, id) * 2;
        return std.mem.readInt(u16, s.pal[1][idx..][0..2], .little) & 0x7fff;
    }
    const palette_index: usize = 4 + 4 * ((flags >> 4) & 1);
    const reg = s.obp[(flags >> 4) & 1];
    return s.dmg_palette[palette_index + ((reg >> @intCast(id * 2)) & 3)];
}

fn cgbPaletteColor(pal: *const [64]u8, index: usize) u16 {
    return pal[index * 2] | (@as(u16, pal[index * 2 + 1] & 0x7f) << 8);
}

/// Rebuilds the transient CGB BG palette table from `pal[0]`; called on BG
/// palette writes and after snapshot restore.
pub fn refreshCgbBgLut(s: *Self) void {
    for (0..8) |p| {
        for (0..4) |k| s.cgb_bg_lut[p][k] = cgbPaletteColor(&s.pal[0], p * 4 + k);
    }
}

/// Switches a CGB-capable PPU to DMG mode when the boot ROM unmaps without a
/// CGB request: BG palette 0 and OBJ palettes 0/1 become the 12 DMG shades,
/// and the CGB mode/hardware flags clear.
pub fn disableCgb(s: *Self) void {
    for (0..4) |i| {
        s.dmg_palette[i] = cgbPaletteColor(&s.pal[0], i);
        s.dmg_palette[4 + i] = cgbPaletteColor(&s.pal[1], i);
        s.dmg_palette[8 + i] = cgbPaletteColor(&s.pal[1], 4 + i);
    }
    s.cgb = false;
    s.cgb_hw = false;
}

/// SGB window colour for a palette-mapped DMG colour index (0..3): the 8x8
/// tile's 2-bit attribute picks one of the four SGB BG palettes.
fn sgbColor(s: *const Self, x: u8, idx: u8) u16 {
    const tile_col: usize = x >> 3;
    const row: usize = @as(usize, s.line) >> 3;
    const attr = s.sgb.attributes[(tile_col >> 2) + 5 * row];
    const shift: u3 = @intCast(6 - 2 * (tile_col & 3));
    const pal: usize = (attr >> shift) & 3;
    return s.sgb.paletteColor(pal, idx);
}

// Expands one plane's bits into the low bit of each FIFO byte.
const plane = blk: {
    @setEvalBranchQuota(5000);
    var table: [256]u64 = undefined;
    for (&table, 0..) |*entry, value| {
        entry.* = 0;
        for (0..8) |bit| entry.* |= @as(u64, (value >> bit) & 1) << (bit * 8);
    }
    break :blk table;
};

inline fn fill(s: *Self) void {
    const in_window = s.window;
    const u: u8 = if (in_window) s.window_x else s.x +% s.scx;
    const v: u8 = if (in_window) s.window_y else s.line +% s.scy;
    const lcdc = s.lcdc;
    const flag: u8 = if (in_window) 0x40 else 8;
    const map_base: usize = if (lcdc & flag == 0) 0x1800 else 0x1c00;
    const map = map_base + (@as(usize, v >> 3) << 5) + @as(usize, u >> 3);
    var tile: usize = s.vram[0][map];
    if (lcdc & 0x10 == 0 and tile < 128) tile += 256;
    const attr: u8 = if (s.cgb) s.vram[1][map] else 0;
    s.fifo_attr = attr;
    s.fifo_left = 8 - (u & 7);
    const tile_off = tile * 16;
    // Zero attribute is the default for every DMG tile and for untouched CGB
    // map entries: bank 0, no flips, palette 0. Skip the attribute decode and
    // endian branch in that common case.
    if (attr == 0) {
        @branchHint(.likely);
        const off = tile_off + (@as(usize, v & 7) << 1);
        const bytes = &s.vram[0];
        const row = plane[bytes[off]] | (plane[bytes[off + 1]] << 1);
        std.mem.writeInt(u64, &s.fifo, row, .little);
        return;
    }
    const data = &s.vram[(attr >> 3) & 1];
    const y = if (attr & 0x40 != 0) ~v else v;
    const off = tile_off + (@as(usize, y & 7) << 1);
    const row = plane[data[off]] | (plane[data[off + 1]] << 1);
    std.mem.writeInt(u64, &s.fifo, row, if (attr & 0x20 != 0) .big else .little);
}

fn transfer(s: *Self, budget: u8) u8 {
    // Zero budget advances nothing; without this a window trigger or pending
    // sprite returns 1 and a caller would advance dot/state for free.
    if (budget == 0) return 0;
    if (s.fetch_wait != 0) {
        const wait = @min(budget, s.fetch_wait);
        s.fetch_wait -= wait;
        return wait;
    }
    // Never batch across a fetch trigger, a CPU access or the end of a line.
    var span = @min(budget, 160 - s.x);
    const wx = s.wx -| 7;
    if (!s.window and wx >= s.x and s.windowVisible()) {
        if (wx > s.x) {
            span = @min(span, wx - s.x);
        } else {
            s.window = true;
            s.window_x = 7 -| s.wx;
            s.fifo_left = 0;
            s.fetch_wait = 5; // The window takes this dot plus five more to restart the fetcher.
            s.last_tile = null;
            return 1;
        }
    }
    while (s.next_sprite < s.count) {
        const sx = s.oam[s.sprites[s.next_sprite] + 1];
        if (sx > s.x + 8) {
            span = @min(span, sx - (s.x + 8));
            break;
        }
        s.next_sprite += 1;
        if (!s.cgb and s.lcdc & 2 == 0) continue;
        const pos = if (s.window) s.window_x else sx +% s.scx;
        // The first OBJ on a tile must wait for the BG fetch in progress.
        const extra = if (s.last_tile == pos / 8) 0 else 5 -| (pos & 7);
        s.last_tile = pos / 8;
        s.fetch_wait = 5 + extra;
        return 1;
    }
    if (s.fifo_left == 0) s.fill();
    span = @min(span, s.fifo_left);
    const enabled = s.cgb or s.lcdc & 1 != 0;
    const start = @as(usize, s.line) * 160 + s.x;
    // Fetched sprites have sx <= x+8 and are sorted by X; only the last one's
    // X > x can still cover pixels at or after x. Sprites not fetched yet were
    // excluded above by the fetch loop's span clamp.
    const obj_active = s.lcdc & 2 != 0 and s.next_sprite != 0 and
        s.oam[s.sprites[s.next_sprite - 1] + 1] > s.x;
    // Fast lane for the common case: SGB side buffers are inert and no fetched
    // sprite can win a pixel on this span. Resolve each active palette entry
    // directly for the short FIFO run instead of building a four-entry table.
    if (!s.sgb.enabled and !obj_active) {
        if (enabled) {
            const top: usize = s.fifo_left - 1;
            if (s.cgb) {
                const lut = &s.cgb_bg_lut[s.fifo_attr & 7];
                for (0..span) |i| {
                    const bg: usize = s.fifo[top - i] & 3;
                    s.pixels[start + i] = lut[bg];
                }
            } else {
                const bgp = s.bgp;
                for (0..span) |i| {
                    const bg: u8 = s.fifo[top - i] & 3;
                    s.pixels[start + i] = s.dmg_palette[(bgp >> @intCast(bg * 2)) & 3];
                }
            }
        } else {
            // DMG with BG disabled and no visible sprites: backdrop colour only.
            @memset(s.pixels[start..][0..span], 0x7fff);
        }
    } else if (s.sgb.enabled and enabled and s.sgb.render_mode == 0 and !obj_active) {
        // SGB fast lane for the same no-sprite/no-window case: resolve the SGB
        // palette and border directly instead of searching sprites in compose().
        // Work in runs that share one BG/border tile column: the attribute, the
        // border map entry and the char row are loaded once per run, and a blank
        // char row is transparent for the whole run without per-pixel selectors.
        const sg = &s.sgb;
        const row: usize = @as(usize, s.line) >> 3;
        const gy: usize = 40 + @as(usize, s.line);
        const top = s.fifo_left - 1;
        const bgp = s.bgp;
        const frame_row = gy * 256;
        const pal0 = sg.palette[0];
        const map_row = (gy >> 3) * 32;
        var i: usize = 0;
        while (i < span) {
            const win_x = s.x + @as(u8, @intCast(i));
            const gx: usize = 48 + @as(usize, win_x);
            const run = @min(@as(usize, span) - i, 8 - (gx & 7));
            const tile_col: usize = @as(usize, win_x) >> 3;
            const attr = sg.attributes[(tile_col >> 2) + 5 * row];
            const shift: u3 = @intCast(6 - 2 * (tile_col & 3));
            const bg_pal: usize = (attr >> shift) & 3;
            const bg_base = bg_pal * 4;

            const map_idx = (gx >> 3) + map_row;
            const entry = std.mem.readInt(u16, sg.map_ram[map_idx * 2 ..][0..2], .little);
            const tile: usize = entry & 0x3ff;
            const flip_x = entry & 0x4000 != 0;
            const flip_y = entry & 0x8000 != 0;
            var tile_row: usize = gy & 7;
            if (flip_y) tile_row = 7 - tile_row;
            const base = tile * 32 + tile_row * 2;
            var c0: u8 = 0;
            var c1: u8 = 0;
            var c2: u8 = 0;
            var c3: u8 = 0;
            var transparent = tile >= 0x100;
            if (!transparent) {
                c0 = sg.char_ram[base];
                c1 = sg.char_ram[base + 1];
                c2 = sg.char_ram[base + 16];
                c3 = sg.char_ram[base + 17];
                // A blank char row has no opaque pixel whatever the flips do.
                if (c0 | c1 | c2 | c3 == 0) transparent = true;
            }
            // Resolve the border palette per opaque pixel instead of building a
            // 16-entry table per run: a 4-dot CPU span covers half a border tile,
            // so most runs never touch more than a few selectors.
            const palette: usize = (entry >> 10) & 7;
            const pal_off: usize = if (palette >= 4) 0x800 + (palette - 4) * 32 else 0;
            var j: usize = 0;
            while (j < run) : (j += 1) {
                const pos = i + j;
                const bg = s.fifo[top - pos] & 3;
                const idx: u8 = (bgp >> @intCast(bg * 2)) & 3;
                var out: u16 = if (idx == 0) pal0 else sg.palette[bg_base + idx];
                if (!transparent) {
                    const col = (gx & 7) + j;
                    const lx = if (flip_x) 7 - col else col;
                    const sh: u3 = @intCast(7 - lx);
                    const sel: u8 = @as(u8, (c0 >> sh) & 1) |
                        (@as(u8, (c1 >> sh) & 1) << 1) |
                        (@as(u8, (c2 >> sh) & 1) << 2) |
                        (@as(u8, (c3 >> sh) & 1) << 3);
                    if (sel != 0) {
                        if (palette >= 4) {
                            out = std.mem.readInt(u16, sg.map_ram[pal_off + @as(usize, sel) * 2 ..][0..2], .little);
                        } else {
                            const s4 = sel & 3;
                            out = if (s4 == 0) pal0 else sg.palette[(palette & 3) * 4 + s4];
                        }
                    }
                }
                const px = start + pos;
                sg.frame[frame_row + gx + j] = out;
                sg.screen_indices[px] = idx;
                s.pixels[px] = out;
            }
            i += run;
        }
    } else if (!s.sgb.enabled) {
        // Sprite-active span outside SGB: walk only fetched sprites that can
        // still cover the current pixel instead of rescanning every selected
        // sprite through compose(). `sprites` is X-sorted, so the expired ones
        // form a moving prefix as x advances through the run.
        const h = s.height();
        const cgb = s.cgb;
        const top: usize = s.fifo_left - 1;
        const bgp = s.bgp;
        const bg_lut = &s.cgb_bg_lut[s.fifo_attr & 7];
        const x0: u8 = s.x;
        var first: u8 = 0;
        while (first < s.next_sprite and s.oam[s.sprites[first] + 1] <= x0) first += 1;
        for (0..span) |i| {
            const px_x: u8 = x0 + @as(u8, @intCast(i));
            const bg: u8 = if (enabled) s.fifo[top - i] & 3 else 0;
            const bg_color: u16 = if (!enabled) 0x7fff else if (cgb)
                bg_lut[bg]
            else
                s.dmg_palette[(bgp >> @intCast(bg * 2)) & 3];
            var out = bg_color;
            while (first < s.next_sprite and s.oam[s.sprites[first] + 1] <= px_x) first += 1;
            var best: u8 = 255;
            var k: u8 = first;
            while (k < s.next_sprite) : (k += 1) {
                const oi = s.sprites[k];
                if (oi >= best) continue;
                const dx = (px_x + 8) -% s.oam[oi + 1];
                if (dx >= 8) continue;
                const flags = s.oam[oi + 3];
                var dy = (s.line + 16) -% s.oam[oi];
                if (dy >= h) continue;
                if (flags & 0x40 != 0) dy = h - 1 - dy;
                var tile: u8 = s.oam[oi + 2];
                if (h == 16) tile = (tile & 0xfe) | (dy >> 3);
                const id = sample(s, tile, flags, dx, dy);
                if (id == 0) continue;
                best = oi;
                if (bg == 0 or s.lcdc & 1 == 0 or (flags | s.fifo_attr) & 0x80 == 0) {
                    out = objColor(s, flags, id);
                } else out = bg_color;
                if (!cgb) break;
            }
            s.pixels[start + i] = out;
        }
    } else for (0..span) |i| {
        const bg = if (enabled) s.fifo[s.fifo_left - 1 - i] else 0;
        const win_x = s.x + @as(u8, @intCast(i));
        const px = s.compose(win_x, bg, enabled);
        if (s.sgb.enabled) {
            // The 2-bit DMG colour index feeds both the SGB palette lookup
            // and the 4 KiB VRAM transfers captured at frame end.
            s.sgb.screen_indices[start + i] = px.index & 3;
            const gx: usize = 48 + @as(usize, win_x);
            const gy: usize = 40 + @as(usize, s.line);
            var out = px.color;
            switch (s.sgb.render_mode) {
                0 => if (s.sgb.borderPixelAt(gx, gy)) |border| {
                    out = border;
                },
                1 => continue, // frozen: keep the previous picture
                2 => out = 0, // blank black
                3 => out = s.sgb.palette[0], // blank colour 0
                else => {},
            }
            s.sgb.frame[gy * 256 + gx] = out;
            s.pixels[start + i] = out;
        } else s.pixels[start + i] = px.color;
    }
    s.fifo_left -= span;
    s.x += span;
    if (s.window) s.window_x += span;
    return span;
}

/// Batched mode-3 pixel output for spans nothing can interrupt: no SGB side
/// buffers, no pending sprite fetch, no sprite that can win a pixel, and no
/// window trigger inside the span. Consumes up to `budget` dots (never past the
/// end of the line), rendering whole FIFO tiles per iteration with one palette
/// table per tile instead of one `transfer` call per tile. Returns null when
/// the general path (fetch waits, window trigger, sprites, SGB) must run.
fn transferFast(s: *Self, budget: u8) ?u8 {
    if (s.sgb.enabled or s.fetch_wait != 0) return null;
    var limit: u16 = budget;
    const wx = s.wx -| 7;
    if (!s.window and s.windowVisible() and wx >= s.x) {
        if (wx == s.x) return null;
        limit = @min(limit, @as(u16, wx - s.x));
    }
    if (limit == 0) return null;
    if (s.next_sprite < s.count) {
        // A not-yet-fetched OBJ stalls the fetcher once x reaches sx-8; only
        // spans that end before that point can stay on the BG-only lane. DMG
        // with OBJ disabled skips every sprite wait.
        if (s.cgb or s.lcdc & 2 != 0) {
            const sx = s.oam[s.sprites[s.next_sprite] + 1];
            if (sx <= s.x + 8) return null;
            if (@as(u16, sx - (s.x + 8)) < limit) return null;
        } else return null;
    }
    // Fetched sprites have sx <= x+8 and are sorted by X; only the last one's
    // X > x can still cover pixels at or after x. All others are already past.
    if (s.lcdc & 2 != 0 and s.next_sprite != 0 and
        s.oam[s.sprites[s.next_sprite - 1] + 1] > s.x) return null;
    const enabled = s.cgb or s.lcdc & 1 != 0;
    const cgb = s.cgb;
    const line_base = @as(usize, s.line) * 160;
    // Common per-M-cycle tick: one run fits the FIFO and the line, so no fill,
    // loop or palette LUT is needed.
    if (limit <= @as(u16, s.fifo_left) and @as(u16, s.x) + limit <= 160) {
        const n: usize = @intCast(limit);
        const start = line_base + s.x;
        const top: usize = s.fifo_left - 1;
        if (enabled) {
            if (cgb) {
                const lut = &s.cgb_bg_lut[s.fifo_attr & 7];
                for (0..n) |i| {
                    const bg: usize = s.fifo[top - i] & 3;
                    s.pixels[start + i] = lut[bg];
                }
            } else {
                const bgp = s.bgp;
                for (0..n) |i| {
                    const bg: u8 = s.fifo[top - i] & 3;
                    s.pixels[start + i] = s.dmg_palette[(bgp >> @intCast(bg * 2)) & 3];
                }
            }
        } else {
            @memset(s.pixels[start..][0..n], 0x7fff);
        }
        s.fifo_left -= @intCast(limit);
        s.x += @intCast(limit);
        if (s.window) s.window_x += @intCast(limit);
        return @intCast(limit);
    }
    var remaining: u16 = limit;
    if (enabled and !cgb) {
        if (limit <= 8) {
            // Short spans (the per-M-cycle CPU ticks) do fewer total ops by
            // resolving each pixel's shade directly than by building a LUT.
            const bgp = s.bgp;
            while (remaining != 0 and s.x < 160) {
                if (s.fifo_left == 0) s.fill();
                const n: u16 = @min(remaining, @min(@as(u16, s.fifo_left), @as(u16, 160 - s.x)));
                const start = line_base + s.x;
                const top = s.fifo_left - 1;
                for (0..n) |i| {
                    const bg = s.fifo[top - i] & 3;
                    s.pixels[start + i] = s.dmg_palette[(bgp >> @intCast(bg * 2)) & 3];
                }
                s.fifo_left -= @intCast(n);
                s.x += @intCast(n);
                if (s.window) s.window_x += @intCast(n);
                remaining -= n;
            }
        } else {
            var lut: [4]u16 = undefined;
            for (&lut, 0..) |*c, k| c.* = s.dmg_palette[(s.bgp >> @intCast(k * 2)) & 3];
            while (remaining != 0 and s.x < 160) {
                if (s.fifo_left == 0) s.fill();
                const n: u16 = @min(remaining, @min(@as(u16, s.fifo_left), @as(u16, 160 - s.x)));
                const start = line_base + s.x;
                const top = s.fifo_left - 1;
                for (0..n) |i| s.pixels[start + i] = lut[s.fifo[top - i] & 3];
                s.fifo_left -= @intCast(n);
                s.x += @intCast(n);
                if (s.window) s.window_x += @intCast(n);
                remaining -= n;
            }
        }
    } else if (enabled) {
        while (remaining != 0 and s.x < 160) {
            if (s.fifo_left == 0) s.fill();
            const n: u16 = @min(remaining, @min(@as(u16, s.fifo_left), @as(u16, 160 - s.x)));
            const start = line_base + s.x;
            const top: usize = s.fifo_left - 1;
            const lut = &s.cgb_bg_lut[s.fifo_attr & 7];
            for (0..n) |i| {
                const bg: usize = s.fifo[top - i] & 3;
                s.pixels[start + i] = lut[bg];
            }
            s.fifo_left -= @intCast(n);
            s.x += @intCast(n);
            if (s.window) s.window_x += @intCast(n);
            remaining -= n;
        }
    } else {
        while (remaining != 0 and s.x < 160) {
            if (s.fifo_left == 0) s.fill();
            const n: u16 = @min(remaining, @min(@as(u16, s.fifo_left), @as(u16, 160 - s.x)));
            const start = line_base + s.x;
            @memset(s.pixels[start..][0..n], 0x7fff);
            s.fifo_left -= @intCast(n);
            s.x += @intCast(n);
            if (s.window) s.window_x += @intCast(n);
            remaining -= n;
        }
    }
    const consumed: u8 = @intCast(limit - remaining);
    if (consumed == 0) return null;
    return consumed;
}

const Pixel = struct { color: u16, index: u8 };

fn compose(s: *const Self, x: u8, bg: u8, enabled: bool) Pixel {
    var background: u16 = 0x7fff;
    var index: u8 = 0;
    if (enabled) {
        if (s.sgb.enabled) {
            index = (s.bgp >> @intCast(bg * 2)) & 3;
            background = s.sgbColor(x, index);
        } else background = s.color(false, s.fifo_attr, bg);
    }
    var pixel = background;
    var best: u8 = 255;
    if (s.lcdc & 2 != 0) {
        const h = s.height();
        for (s.sprites[0..s.next_sprite]) |i| {
            const dx = (x + 8) -% s.oam[i + 1];
            if (dx >= 8 or i >= best) continue;
            const flags = s.oam[i + 3];
            var dy = (s.line + 16) -% s.oam[i];
            if (dy >= h) continue;
            if (flags & 0x40 != 0) dy = h - 1 - dy;
            var tile = s.oam[i + 2];
            if (h == 16) tile = (tile & 0xfe) | (dy >> 3);
            const id = s.sample(tile, flags, dx, dy);
            if (id == 0) continue;
            best = i;
            if (bg == 0 or s.lcdc & 1 == 0 or (flags | s.fifo_attr) & 0x80 == 0) {
                if (s.sgb.enabled) {
                    index = (s.obp[(flags >> 4) & 1] >> @intCast(id * 2)) & 3;
                    pixel = s.sgbColor(x, index);
                } else pixel = s.color(true, flags, id);
            } else pixel = background;
            if (!s.cgb) break;
        }
    }
    return .{ .color = pixel, .index = index };
}

test "FIFO plane expansion agrees with scalar sampling at each fine scroll" {
    var s: Self = .{ .cgb = true, .scy = 3 };
    s.vram[1][6..8].* = .{ 0x52, 0x97 };
    s.vram[1][8..10].* = .{ 0x8e, 0xb1 };
    for ([_]u8{ 8, 0x28, 0x48, 0x68 }) |attr| {
        s.vram[1][0x1800] = attr;
        for (0..8) |scroll| {
            s.scx = @intCast(scroll);
            s.fill();
            try expect(s.fifo_left == 8 - scroll);
            for (scroll..8) |x| {
                const y = if (attr & 0x40 == 0) s.scy else ~s.scy;
                try expect(s.fifo[7 - x] == s.sample(0, attr, @intCast(x), y));
            }
        }
    }
}

test "batched transfer matches individual dots across window and OBJ fetches" {
    for ([_]bool{ false, true }) |cgb| {
        var s: Self = .{ .cgb = cgb, .lcdc = 0xf3, .scx = 5, .wx = 20, .bgp = 0xe4 };
        s.write(0xff41, 0x28);
        s.oam[0..12].* = .{ 16, 11, 1, 0, 16, 21, 1, 0x20, 16, 23, 1, 0 };
        s.vram[0][0] = 0x57;
        s.vram[0][16] = 0xc3;
        s.pal[0][2] = 0x41;
        s.pal[1][2] = 0x18;
        var single = s;
        for ([_]u8{ 98, 25, 13, 151, 169 }) |cycles| {
            var irq: u8 = 0;
            for (0..cycles) |_| irq |= single.tick(1);
            try expect(s.tick(cycles) == irq);
            try expect(s.dot == single.dot and s.mode == single.mode and s.x == single.x);
            try expect(s.fetch_wait == single.fetch_wait and s.hblank == single.hblank);
            try expect(std.mem.eql(u16, s.pixels[0..160], single.pixels[0..160]));
        }
    }
}

test "FIFO palette change affects only pixels yet to leave the FIFO" {
    var s: Self = .{};
    s.vram[0][0] = 0xff;
    _ = s.tick(96);
    s.write(0xff47, 0);
    _ = s.tick(156);
    try expect(s.pixels[3] == 0 and s.pixels[4] == 0x7fff);
}

test "fine scroll and same-tile sprites extend mode 3 without stretching the line" {
    var s: Self = .{ .lcdc = 0x93, .scx = 3 };
    s.oam[0..8].* = .{ 16, 8, 0, 0, 16, 8, 0, 0 };
    _ = s.tick(255);
    _ = s.tick(13);
    try expect(s.mode == 3);
    _ = s.tick(1);
    try expect(s.mode == 0);
    _ = s.tick(187);
    try expect(s.mode == 2 and s.line == 1 and s.dot == 0);
}

test "STAT edges, transfer locks and VBlank" {
    var s: Self = .{};
    s.write(0xff41, 0x60);
    try expect(s.tick(80) == 2 and s.read(0xff41) & 3 == 2);
    s.write(0x8000, 1);
    try expect(s.tick(4) == 0 and s.read(0xff41) & 3 == 3);
    s.write(0x8000, 2);
    try expect(s.tick(168) == 0 and s.read(0x8000) == 0xff);
    try expect(s.tick(1) == 0 and s.read(0x8000) == 1);
    try expect(s.tick(203) == 0);
    s.write(0xff41, 0x10);
    for (1..144) |i| {
        _ = s.tick(228);
        try expect(s.tick(228) == @as(u8, if (i == 143) 3 else 0));
    }
    try expect(s.read(0xff44) == 144);
}

test "LCD off freezes coincidence until the next startup" {
    var s: Self = .{};
    s.write(0xff41, 0x40);
    try expect(s.tick(4) == 2);
    s.write(0xff40, 0);
    s.write(0xff45, 1);
    try expect(s.read(0xff41) == 0xc4);
    s.write(0xff40, 0x80);
    try expect(s.tick(76) == 0 and s.read(0xff41) == 0xc0);
    try expect(s.tick(4) == 0 and s.read(0xff41) == 0xc3);
    _ = s.tick(200);
    try expect(s.tick(172) == 0 and s.read(0xff44) == 1);
    try expect(s.tick(4) == 2 and s.read(0xff41) == 0xc6);
}

test "DMG window and sprite transparency" {
    var s: Self = .{};
    s.write(0xff40, 0);
    s.write(0xff47, 0xe4);
    s.write(0xff4b, 8);
    s.write(0x9c00, 1);
    s.write(0x8010, 0xff);
    s.write(0xfe00, 16);
    s.write(0xfe01, 8);
    s.write(0xfe02, 2);
    s.write(0x8020, 0x40);
    s.write(0xff40, 0xf3);
    _ = s.tick(200);
    _ = s.tick(80);
    try expect(s.pixels[0] == 0x7fff and s.pixels[1] == 0 and s.pixels[2] == 0x56b5);
}

test "CGB bank, flipped signed tile and palette auto increment" {
    var s: Self = .{ .cgb = true, .cgb_hw = true };
    s.write(0xff40, 0);
    s.write(0xff4f, 1);
    s.write(0x9800, 0x69);
    s.write(0x900e, 1);
    s.write(0xff68, 0x8a);
    s.write(0xff69, 0x34);
    s.write(0xff69, 0x92);
    try expect(s.read(0xff68) == 0xcc);
    s.write(0xff40, 0x80);
    _ = s.tick(252);
    try expect(s.pixels[0] == 0x1234 and s.pixels[1] == 0x7fff);
}

test "CGB hardware raises the OAM STAT source four dots before VBlank" {
    for ([_]bool{ false, true }) |cgb_hw| {
        var s: Self = .{ .cgb_hw = cgb_hw };
        s.write(0xff41, 0x20);
        while (s.line != 143 or s.dot != 448) _ = s.tick(1);
        try expect(s.mode == 0);
        if (cgb_hw) {
            try expect(s.tick(4) == 2 and s.line == 143 and s.dot == 452);
            try expect(s.tick(4) == 3 and s.line == 144 and s.dot == 0);
        } else {
            try expect(s.tick(4) == 0 and s.line == 143 and s.dot == 452);
            try expect(s.tick(4) == 3 and s.line == 144 and s.dot == 0);
        }
    }
}

test "DMG STAT writes pulse LCDSTAT for one cycle" {
    // Mode 2 + LYC flag set: a STAT write with no sources enabled still raises
    // LCDSTAT on DMG hardware.
    var dmg: Self = .{};
    try expect(dmg.mode == 2 and dmg.stat & 4 != 0 and dmg.pending == 0);
    dmg.write(0xff41, 0x00);
    try expect(dmg.pending == 2 and dmg.stat_high == false);
    var cgb: Self = .{ .cgb_hw = true };
    cgb.write(0xff41, 0x00);
    try expect(cgb.pending == 0);

    // Mode 0 (< 2) fires even without a coincidence match.
    var mode0: Self = .{};
    mode0.write(0xff45, 1);
    while (mode0.mode != 0) _ = mode0.tick(1);
    mode0.pending = 0;
    mode0.write(0xff41, 0x00);
    try expect(mode0.pending == 2);

    // A line already held high by an enabled source does not pulse again.
    mode0.write(0xff41, 0x08);
    mode0.pending = 0;
    try expect(mode0.stat_high);
    mode0.write(0xff41, 0x00);
    try expect(mode0.pending == 0 and !mode0.stat_high);

    // Mode 2 (OAM scan) with no LYC match also fires the DMG spurious pulse.
    var mode2: Self = .{};
    mode2.write(0xff45, 1);
    try expect(mode2.mode == 2 and mode2.stat & 4 == 0 and mode2.pending == 0);
    mode2.write(0xff41, 0x00);
    try expect(mode2.pending == 2 and mode2.stat_high == false);

    // Mode 3 with no LYC match does not fire.
    var mode3: Self = .{};
    mode3.write(0xff45, 1);
    _ = mode3.tick(80);
    try expect(mode3.mode == 3 and mode3.pending == 0);
    mode3.write(0xff41, 0x00);
    try expect(mode3.pending == 0);
}

test "DMG tint palette maps all four shades and accepts named presets" {
    var s: Self = .{};
    s.bgp = 0xe4; // id 0..3 selects palette entry 0..3
    s.dmg_palette = expandDmgPalette(.{ 0x1234, 0x2345, 0x3456, 0x0456 });
    for (0..4) |id| try expect(s.color(false, 0, @intCast(id)) == s.dmg_palette[id]);
    s.obp = .{ 0xe4, 0x1b }; // OBP1 id1 selects shade 2
    try expect(s.color(true, 0x10, 1) == s.dmg_palette[8 + 2]);
    try expect(dmgPaletteByName("dmg green").?[0] == 0x2691);
    try expect(dmgPaletteByName("GB Pocket").?[3] == 0x10a3);
    try expect(dmgPaletteByName("missing") == null);
}

test "DMG tint does not override CGB palette RAM" {
    var s: Self = .{ .cgb = true, .cgb_hw = true, .dmg_palette = expandDmgPalette(.{ 1, 2, 3, 4 }) };
    s.pal[0][2] = 0x20;
    s.pal[0][3] = 0;
    s.refreshCgbBgLut();
    try expect(s.color(false, 0, 1) == 0x0020);
}

test "zero budget transfer and tickMode3 advance no state" {
    // Window trigger at x: wx - 7 == x; zero budget must not activate it.
    var s: Self = .{ .lcdc = 0xf3, .wy_match = true, .x = 10, .wx = 17, .mode = 3, .dot = 120, .pending = 2 };
    try expect(s.transfer(0) == 0);
    try expect(!s.window and s.window_x == 0 and s.fetch_wait == 0 and s.fifo_left == 0 and s.x == 10 and s.last_tile == null);
    try expect(s.pending == 2);
    // tickMode3(0) folds pending IRQs without moving the dot or pixel state.
    try expect(s.tickMode3(0) == 2);
    try expect(s.pending == 0 and s.dot == 120 and s.x == 10 and s.mode == 3 and !s.window);

    // Pending sprite at the current x: zero budget must not consume or fetch it.
    var p: Self = .{ .lcdc = 0x93, .mode = 3, .x = 8, .dot = 120, .count = 1, .next_sprite = 0 };
    p.sprites[0] = 0;
    p.oam[0] = 16;
    p.oam[1] = 16; // sx == x + 8, the same-tile sprite boundary
    p.oam[2] = 0;
    p.oam[3] = 0;
    try expect(p.transfer(0) == 0);
    try expect(p.next_sprite == 0 and p.fetch_wait == 0 and p.last_tile == null);
    try expect(p.x == 8 and p.dot == 120 and p.fifo_left == 0);
}

test "sprite-active lane keeps DMG leftmost and CGB OAM-index priority" {
    for ([_]bool{ false, true }) |cgb| {
        var s: Self = .{ .cgb = cgb, .cgb_hw = cgb, .lcdc = 0x93 }; // BG on, OBJ on, 8x8
        // OAM0: X=12 -> screen x=4..11, tile 2 colour 1.
        // OAM1: X=8  -> screen x=0..7,  tile 3 colour 2.
        s.oam[0..8].* = .{ 16, 12, 2, 0, 16, 8, 3, 0 };
        for (0..8) |row| {
            s.vram[0][2 * 16 + row * 2] = 0xff;
            s.vram[0][2 * 16 + row * 2 + 1] = 0;
            s.vram[0][3 * 16 + row * 2] = 0;
            s.vram[0][3 * 16 + row * 2 + 1] = 0xff;
        }
        if (cgb) {
            s.pal[1][2] = 0x1f;
            s.pal[1][3] = 0x00; // OBJ colour 1 = 0x001f
            s.pal[1][4] = 0x00;
            s.pal[1][5] = 0x7c; // OBJ colour 2 = 0x7c00
        } else {
            s.obp = .{ 0xe4, 0xe4 }; // identity
            s.dmg_palette = expandDmgPalette(.{ 0x1111, 0x2222, 0x3333, 0x4444 });
        }
        _ = s.tick(80); // mode 2 -> mode 3 at x=0
        try expect(s.mode == 3 and s.x == 0);
        while (s.x <= 7) _ = s.tick(1);
        // x=4..7 is covered by both sprites. DMG picks leftmost X (OAM1,
        // colour 2); CGB picks the lower OAM index (OAM0, colour 1).
        const expected: u16 = if (cgb) 0x001f else 0x3333;
        for (4..8) |x| try expect(s.pixels[x] == expected);
    }
}

test "CGB palette writes are ignored in mode 3 and apply on later lines" {
    var s: Self = .{ .cgb = true, .cgb_hw = true };
    s.write(0xff40, 0); // LCD off
    for (0..8) |row| {
        s.vram[0][row * 2] = 0xff;
        s.vram[0][row * 2 + 1] = 0;
    }
    s.write(0xff68, 0x82); // BCPS: auto increment, palette 0 colour 1
    s.write(0xff69, 0x1f);
    s.write(0xff69, 0x00); // 0x001f
    s.write(0xff40, 0x91); // LCD on, BG on
    while (s.mode != 3) _ = s.tick(1);
    while (s.x == 0) _ = s.tick(1);
    try expect(s.x > 0);
    const before = s.pal[0][2];
    s.write(0xff68, 0x82);
    s.write(0xff69, 0x00); // locked out during mode 3
    try expect(s.pal[0][2] == before);
    // Once the line reaches HBlank, the palette write takes effect so the next
    // line's pixels resolve against the new value.
    while (s.mode == 3) _ = s.tick(1);
    s.write(0xff68, 0x82);
    s.write(0xff69, 0x00);
    s.write(0xff69, 0x7c); // colour 1 = 0x7c00
    while (s.line != 1 or s.mode != 3 or s.x == 0) _ = s.tick(1);
    try expect(s.pixels[160] == 0x7c00);
}
