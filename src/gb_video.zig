// SPDX-License-Identifier: MPL-2.0

const Self = @This();
const expect = @import("std").testing.expect;

cgb: bool = false,
pixels: [160 * 144]u16 = @splat(0x7fff),
vram: [2][8192]u8 = @splat(@splat(0)),
bank: u8 = 0,
oam: [160]u8 = @splat(0),
pal: [2][64]u8 = @splat(@splat(0xff)),
index: [2]u8 = @splat(0),
lcdc: u8 = 0x91,
stat: u8 = 0,
scy: u8 = 0,
scx: u8 = 0,
line: u8 = 0,
lyc: u8 = 0,
bgp: u8 = 0xfc,
obp: [2]u8 = @splat(0xff),
wy: u8 = 0,
wx: u8 = 0,
window_y: u8 = 0,
wy_match: bool = false,
dot: u16 = 0,
mode: u8 = 2,
x: u8 = 0,
window: bool = false,
window_x: u8 = 0,
fetch_wait: u8 = 0,
fifo: [8]u8 = @splat(0),
fifo_left: u8 = 0,
fifo_attr: u8 = 0,
next_sprite: u8 = 0,
last_tile: ?u8 = null,
stat_high: bool = false,
pending: u8 = 0,
sprites: [10]u8 = @splat(0),
count: u8 = 0,

fn ly(s: *const Self) u8 {
    return if (s.line == 153 and s.dot >= 4) 0 else s.line;
}

pub fn read(s: *Self, addr: u16) u8 {
    const p = (addr >> 1) & 1;
    return switch (addr) {
        0x8000...0x9fff => if (s.mode == 3) 0xff else s.vram[s.bank][addr - 0x8000],
        0xfe00...0xfe9f => if (s.mode >= 2) 0xff else s.oam[addr - 0xfe00],
        0xff40 => s.lcdc,
        0xff41 => 0x80 | s.stat | s.mode | @as(u8, @intFromBool(s.ly() == s.lyc)) << 2,
        0xff42 => s.scy,
        0xff43 => s.scx,
        0xff44 => s.ly(),
        0xff45 => s.lyc,
        0xff47 => s.bgp,
        0xff48, 0xff49 => s.obp[addr & 1],
        0xff4a => s.wy,
        0xff4b => s.wx,
        0xff4f => if (s.cgb) 0xfe | s.bank else 0xff,
        0xff68, 0xff6a => if (s.cgb) 0x40 | s.index[p] else 0xff,
        0xff69, 0xff6b => if (s.cgb and s.mode != 3) s.pal[p][s.index[p] & 63] else 0xff,
        else => 0xff,
    };
}

pub fn write(s: *Self, addr: u16, value: u8) void {
    const p = (addr >> 1) & 1;
    switch (addr) {
        0x8000...0x9fff => if (s.mode != 3) {
            s.vram[s.bank][addr - 0x8000] = value;
        },
        0xfe00...0xfe9f => if (s.mode < 2) {
            s.oam[addr - 0xfe00] = value;
        },
        0xff40 => {
            if ((s.lcdc ^ value) & 0x80 != 0) {
                s.line = 0;
                s.dot = 0;
                s.window_y = 0;
                s.wy_match = false;
                s.mode = if (value & 0x80 != 0) 2 else 0;
                if (s.mode == 0) @memset(&s.pixels, 0x7fff);
            }
            s.lcdc = value;
        },
        0xff41 => s.stat = value & 0x78,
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
        0xff68, 0xff6a => if (s.cgb) {
            s.index[p] = value & 0xbf;
        },
        0xff69, 0xff6b => if (s.cgb) {
            const i = s.index[p];
            if (s.mode != 3) s.pal[p][i & 63] = value;
            if (i & 0x80 != 0) s.index[p] = 0x80 | ((i + 1) & 63);
        },
        else => return,
    }
    if (addr == 0xff40 or addr == 0xff41 or addr == 0xff45) s.updateStat();
}

// The enabled sources share one edge-triggered STAT line.
fn updateStat(s: *Self) void {
    const mask = [_]u8{ 8, 16, 32, 0 };
    const high = s.lcdc & 0x80 != 0 and (s.stat & mask[s.mode] != 0 or
        (s.stat & 0x40 != 0 and s.ly() == s.lyc));
    if (high and !s.stat_high) s.pending |= 2;
    s.stat_high = high;
}

pub fn tick(s: *Self, cycles: u8) u8 {
    var left: u16 = cycles;
    while (left != 0 and s.lcdc & 0x80 != 0) {
        if (s.mode == 3) {
            s.dot += 1;
            left -= 1;
            s.transfer();
            if (s.x == 160) {
                if (s.window) s.window_y += 1;
                s.mode = 0;
                s.updateStat();
            }
            continue;
        }
        if (s.mode == 2) {
            if (s.dot == 0) {
                s.count = 0;
                if (s.line == s.wy) s.wy_match = true;
            }
            const until = @min(80, s.dot + left);
            var index = s.dot / 2;
            while (index < until / 2 and s.count < 10) : (index += 1)
                s.scan(@intCast(index * 4));
            left -= until - s.dot;
            s.dot = until;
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
        const end: u16 = if (s.line == 153 and s.dot < 4) 4 else 456;
        const step = @min(left, end - s.dot);
        s.dot += step;
        left -= step;
        if (s.dot != end) break;
        if (s.dot == 456) {
            s.dot = 0;
            s.line += 1;
            if (s.line == 144) s.pending |= 1;
            if (s.line == 154) {
                s.line = 0;
                s.window_y = 0;
                s.wy_match = false;
            }
            s.mode = if (s.line < 144) 2 else 1;
        }
        s.updateStat();
    }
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

fn scan(s: *Self, i: u8) void {
    if ((s.line + 16) -% s.oam[i] >= s.height()) return;
    // Fetch order is left to right even on CGB, where OAM index wins ties
    // between overlapping nontransparent pixels regardless of X.
    var j = s.count;
    while (j > 0 and s.oam[s.sprites[j - 1] + 1] > s.oam[i + 1]) : (j -= 1)
        s.sprites[j] = s.sprites[j - 1];
    s.sprites[j] = i;
    s.count += 1;
}

fn sample(s: *const Self, tile: usize, attr: u8, x: u8, y: u8) u8 {
    const data = &s.vram[if (s.cgb) (attr >> 3) & 1 else 0];
    const bit: u3 = @truncate(if (attr & 0x20 == 0) ~x else x);
    const off = tile * 16 + (y & 7) * 2;
    return ((data[off] >> bit) & 1) | (((data[off + 1] >> bit) & 1) << 1);
}

fn color(s: *const Self, obj: bool, attr: u8, id: u8) u16 {
    if (s.cgb) {
        const pal = &s.pal[@intFromBool(obj)];
        const i = (attr & 7) * 8 + id * 2;
        return pal[i] | (@as(u16, pal[i + 1] & 0x7f) << 8);
    }
    const gray = [_]u16{ 0x7fff, 0x56b5, 0x294a, 0 };
    const reg = if (obj) s.obp[(attr >> 4) & 1] else s.bgp;
    return gray[(reg >> @intCast(id * 2)) & 3];
}

fn fill(s: *Self) void {
    const u = if (s.window) s.window_x else s.x +% s.scx;
    const v = if (s.window) s.window_y else s.line +% s.scy;
    const flag: u8 = if (s.window) 0x40 else 8;
    const base: usize = if (s.lcdc & flag == 0) 0x1800 else 0x1c00;
    const map = base + @as(usize, v / 8) * 32 + u / 8;
    var tile: usize = s.vram[0][map];
    if (s.lcdc & 0x10 == 0 and tile < 128) tile += 256;
    const attr = if (s.cgb) s.vram[1][map] else 0;
    s.fifo_attr = attr;
    s.fifo_left = 8 - (u & 7);
    for (0..s.fifo_left) |i|
        s.fifo[s.fifo_left - i - 1] = s.sample(tile, attr, u + @as(u8, @intCast(i)), if (attr & 0x40 != 0) ~v else v);
}

fn transfer(s: *Self) void {
    if (s.fetch_wait != 0) {
        s.fetch_wait -= 1;
        return;
    }
    if (!s.window and s.windowVisible() and s.x == s.wx -| 7) {
        s.window = true;
        s.window_x = 7 -| s.wx;
        s.fifo_left = 0;
        s.fetch_wait = 5; // This dot plus five more to restart the fetcher.
        s.last_tile = null;
        return;
    }
    while (s.next_sprite < s.count) {
        const sx = s.oam[s.sprites[s.next_sprite] + 1];
        if (sx > s.x + 8) break;
        s.next_sprite += 1;
        if (!s.cgb and s.lcdc & 2 == 0) continue;
        const pos = if (s.window) s.window_x else sx +% s.scx;
        // The first OBJ on a tile must wait for the BG fetch in progress.
        const extra = if (s.last_tile == pos / 8) 0 else 5 -| (pos & 7);
        s.last_tile = pos / 8;
        s.fetch_wait = 5 + extra;
        return;
    }
    if (s.fifo_left == 0) s.fill();
    s.fifo_left -= 1;
    const enabled = s.cgb or s.lcdc & 1 != 0;
    const bg = if (enabled) s.fifo[s.fifo_left] else 0;
    var pixel: u16 = if (enabled) s.color(false, s.fifo_attr, bg) else 0x7fff;
    var best: u8 = 255;
    if (s.lcdc & 2 != 0) {
        for (s.sprites[0..s.next_sprite]) |i| {
            const dx = (s.x + 8) -% s.oam[i + 1];
            if (dx >= 8 or i >= best) continue;
            const flags = s.oam[i + 3];
            const h = s.height();
            var dy = (s.line + 16) -% s.oam[i];
            if (dy >= h) continue;
            if (flags & 0x40 != 0) dy = h - 1 - dy;
            var tile = s.oam[i + 2];
            if (h == 16) tile = (tile & 0xfe) | (dy >> 3);
            const id = s.sample(tile, flags, dx, dy);
            if (id == 0) continue;
            best = i;
            if (bg == 0 or s.lcdc & 1 == 0 or (flags | s.fifo_attr) & 0x80 == 0)
                pixel = s.color(true, flags, id)
            else
                pixel = s.color(false, s.fifo_attr, bg);
            if (!s.cgb) break;
        }
    }
    s.pixels[@as(usize, s.line) * 160 + s.x] = pixel;
    s.x += 1;
    if (s.window) s.window_x += 1;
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
    try expect(s.tick(80) == 2 and s.read(0xff41) & 3 == 3);
    s.write(0x8000, 1);
    try expect(s.read(0x8000) == 0xff);
    try expect(s.tick(172) == 0 and s.read(0x8000) == 0);
    try expect(s.tick(204) == 0);
    s.write(0xff41, 0x10);
    for (1..144) |i| {
        _ = s.tick(228);
        try expect(s.tick(228) == @as(u8, if (i == 143) 3 else 0));
    }
    try expect(s.read(0xff44) == 144);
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
    var s: Self = .{ .cgb = true };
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
