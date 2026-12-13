// SPDX-License-Identifier: MPL-2.0
// Based on mGBA src/gba/bios.c, Copyright (c) 2013-2015 Jeffrey Pfau.

const std = @import("std");
const decompress = @import("decompress.zig");

pub fn service(bus: anytype, id: u8, regs: *[4]u32) !u8 {
    switch (id) {
        0x09 => regs[0] = @bitCast(arcTan(@bitCast(regs[0]), regs)),
        0x0a => {
            regs[0] = arcTan2(@bitCast(regs[0]), @bitCast(regs[1]), regs);
            regs[3] = 0x170;
        },
        0x0e, 0x0f => affine(bus, regs, id == 0x0f),
        0x10 => decompress.unpack(bus, regs),
        0x11...0x15 => decompress.decode(bus, id, regs),
        else => return error.UnsupportedInstruction,
    }
    return 3;
}

// Fixed-point polynomial and scratch registers follow mGBA src/gba/bios.c.
fn arcTan(x: i32, regs: *[4]u32) i32 {
    const a = -((x *% x) >> 14);
    var b: i32 = 0xa9;
    for ([_]i32{ 0x390, 0x91c, 0xfb6, 0x16aa, 0x2081, 0x3651, 0xa2f9 }) |k| {
        b = ((b *% a) >> 14) + k;
    }
    regs[1] = @bitCast(a);
    regs[3] = @bitCast(b);
    return (x *% b) >> 16;
}

fn arcTan2(x: i32, y: i32, regs: *[4]u32) u32 {
    if (y == 0) return if (x < 0) 0x8000 else 0;
    if (x == 0) return if (y < 0) 0xc000 else 0x4000;
    const horizontal = @abs(x) >= @abs(y);
    const num: i64 = if (horizontal) y else x;
    const angle = arcTan(@intCast(@divTrunc(num << 14, if (horizontal) x else y)), regs);
    const base: i32 = if (horizontal) (if (x < 0) 0x8000 else 0x10000) else (if (y < 0) 0xc000 else 0x4000);
    return @as(u32, @intCast(if (horizontal) base + angle else base - angle)) & 0xffff;
}

fn signed(v: u16) i32 {
    return @as(i16, @bitCast(v));
}

fn affine(bus: anytype, regs: *const [4]u32, obj: bool) void {
    if (regs[2] > 0x10000) return;
    var src = regs[0];
    var dst = regs[1];
    const stride = if (obj) regs[3] else 2;
    for (0..regs[2]) |_| {
        const scale = if (obj) src else src +% 12;
        const sx = signed(bus.read16(scale));
        const sy = signed(bus.read16(scale +% 2));
        const phase: f64 = @floatFromInt(bus.read16(scale +% 4) >> 8);
        const angle = phase * (std.math.pi / 128.0);
        const sin: i32 = @intFromFloat(@sin(angle) * 16384);
        const cos: i32 = @intFromFloat(@cos(angle) * 16384);
        const a = (sx * cos) >> 14;
        const b = -((sx * sin) >> 14);
        const c = (sy * sin) >> 14;
        const d = (sy * cos) >> 14;
        if (!obj) {
            const cx = signed(bus.read16(src +% 8));
            const cy = signed(bus.read16(src +% 10));
            const rx = bus.read32(src) -% @as(u32, @bitCast(a * cx +% b * cy));
            const ry = bus.read32(src +% 4) -% @as(u32, @bitCast(c * cx +% d * cy));
            bus.write32(dst +% 8, rx);
            bus.write32(dst +% 12, ry);
        }
        for ([_]i32{ a, b, c, d }) |v| {
            bus.write16(dst, @truncate(@as(u32, @bitCast(v))));
            dst +%= stride;
        }
        if (!obj) dst +%= 8;
        src +%= if (obj) @as(u32, 8) else 20;
    }
}

pub fn divide(regs: *[4]u32, reverse: bool) void {
    const n: i32 = @bitCast(regs[@intFromBool(reverse)]);
    const d: i32 = @bitCast(regs[@intFromBool(!reverse)]);
    // Match the non-blocking HLE result on division by zero. Widen before dividing.
    const q: i64 = if (d == 0) (if (n < 0) @as(i64, -1) else 1) else @divTrunc(@as(i64, n), d);
    regs[0] = @truncate(@as(u64, @bitCast(q)));
    regs[1] = @bitCast(@as(i32, @intCast(n - q * d)));
    regs[3] = @intCast(@abs(q));
}

pub fn sqrt(value: u32) u32 {
    return std.math.sqrt(value);
}

pub const Transfer = struct {
    src: u32,
    dst: u32,
    remaining: u32,
    width: u32,
    fast: bool,
    fill: ?u32,

    pub fn init(bus: anytype, regs: *const [4]u32, fast: bool) ?Transfer {
        const control = regs[2];
        const count = control & 0x1fffff;
        if (count == 0) return null;
        const width: u32 = if (fast or control & (1 << 26) != 0) 4 else 2;
        const mask = ~(width - 1);
        const src = regs[0] & mask;
        const fixed = control & (1 << 24) != 0;
        return .{
            .src = src,
            .dst = regs[1] & mask,
            .width = width,
            .fast = fast,
            .remaining = if (fast) (count + 7) & ~@as(u32, 7) else count,
            .fill = if (!fixed) null else if (width == 4) bus.read32(src) else bus.read16(src),
        };
    }

    // Fast copies load an entire register group before the first store.
    pub fn advance(self: *Transfer, bus: anytype) u8 {
        const count: u8 = @min(self.remaining, 8);
        if (self.fast) {
            var words: [8]u32 = undefined;
            for (&words) |*word| {
                word.* = self.fill orelse bus.read32(self.src);
                self.src +%= 4;
            }
            for (words) |word| {
                bus.write32(self.dst, word);
                self.dst +%= 4;
            }
        } else for (0..count) |_| {
            if (self.width == 4) {
                bus.write32(self.dst, self.fill orelse bus.read32(self.src));
            } else {
                bus.write16(self.dst, @truncate(self.fill orelse bus.read16(self.src)));
            }
            self.src +%= self.width;
            self.dst +%= self.width;
        }
        self.remaining -= count;
        return count * 2;
    }
};

test "signed division and HLE edge cases" {
    const cases = [_][5]i64{
        .{ 7, 3, 2, 1, 2 },                               .{ -7, 3, -2, -1, 2 },
        .{ 7, -3, -2, 1, 2 },                             .{ -7, -3, 2, -1, 2 },
        .{ -9, 0, -1, -9, 1 },                            .{ 0, 0, 1, 0, 1 },
        .{ -2147483648, -1, -2147483648, 0, 2147483648 },
    };
    for (cases) |v| {
        var regs = [4]u32{ @bitCast(@as(i32, @intCast(v[0]))), @bitCast(@as(i32, @intCast(v[1]))), 42, 0 };
        divide(&regs, false);
        try std.testing.expectEqual(v[2], @as(i32, @bitCast(regs[0])));
        try std.testing.expectEqual(v[3], @as(i32, @bitCast(regs[1])));
        try std.testing.expectEqual(42, regs[2]);
        try std.testing.expectEqual(v[4], regs[3]);
    }
    for ([_]u32{ 0, 1, 15, 16, 17, 0xffffffff }, [_]u32{ 0, 1, 3, 4, 4, 65535 }) |x, y| try std.testing.expectEqual(y, sqrt(x));
}

const TestBus = struct {
    mem: [128]u8 = @splat(0),
    bytes: usize = 0,
    pub fn read8(self: *TestBus, addr: u32) u8 {
        return self.mem[addr];
    }
    pub fn write8(self: *TestBus, addr: u32, v: u8) void {
        self.bytes += 1;
        self.mem[addr] = v;
    }
    pub fn read16(self: *TestBus, addr: u32) u16 {
        return std.mem.readInt(u16, self.mem[addr..][0..2], .little);
    }
    pub fn write16(self: *TestBus, addr: u32, v: u16) void {
        std.mem.writeInt(u16, self.mem[addr..][0..2], v, .little);
    }
    pub fn read32(self: *TestBus, addr: u32) u32 {
        return std.mem.readInt(u32, self.mem[addr..][0..4], .little);
    }
    pub fn write32(self: *TestBus, addr: u32, v: u32) void {
        std.mem.writeInt(u32, self.mem[addr..][0..4], v, .little);
    }
};

test "ArcTan signed result and ArcTan2 quadrants" {
    var bus: TestBus = .{};
    var r = [4]u32{ 0xffffc000, 0, 0, 0 };
    _ = try service(&bus, 9, &r);
    try std.testing.expectEqual(0xffffe000, r[0]);
    for ([_]u32{ 1, 0xffffffff, 0xffffffff, 1 }, [_]u32{ 1, 1, 0xffffffff, 0xffffffff }, [_]u32{ 0x2000, 0x6000, 0xa000, 0xe000 }) |x, y, angle| {
        r = .{ x, y, 0, 0 };
        _ = try service(&bus, 10, &r);
        try std.testing.expectEqual(angle, r[0]);
        try std.testing.expectEqual(0x170, r[3]);
    }
    try std.testing.expectError(error.UnsupportedInstruction, service(&bus, 0xff, &r));
}

test "background origin and strided sprite affine coefficients" {
    var bus: TestBus = .{};
    bus.write32(0, 0x300);
    bus.write32(8, 0xffff0002);
    bus.write32(12, 0x02000100);
    var r = [4]u32{ 0, 32, 1, 8 };
    _ = try service(&bus, 14, &r);
    try std.testing.expectEqual(0x100, bus.read32(40));
    try std.testing.expectEqual(0x200, bus.read32(44));
    bus.write16(16, 0x40ff);
    r = .{ 12, 64, 1, 8 };
    _ = try service(&bus, 15, &r);
    try std.testing.expectEqual(0xff00, bus.read16(72));
    try std.testing.expectEqual(0x200, bus.read16(80));
}

test "LZ overlap and RLE literal, repeat, padding on both output widths" {
    for ([_]u8{ 0, 1 }) |wide| {
        var bus: TestBus = .{};
        @memcpy(bus.mem[0..9], &[_]u8{ 0x10, 8, 0, 0, 0x20, 65, 66, 0x30, 1 });
        var r = [4]u32{ 0, 64, 0, 1 };
        _ = try service(&bus, 0x11 + wide, &r);
        try std.testing.expectEqualSlices(u8, "ABABABAB", bus.mem[64..72]);
        try std.testing.expectEqualSlices(u32, &.{ 9, 72, 0, 0 }, &r);
        @memcpy(bus.mem[0..9], &[_]u8{ 0x30, 5, 0, 0, 1, 65, 66, 0x80, 67 });
        r = .{ 0, 64, 0, 0 };
        _ = try service(&bus, 0x14 + wide, &r);
        try std.testing.expectEqualSlices(u8, "ABCCC\x00\x00\x00", bus.mem[64..72]);
        try std.testing.expectEqual(@as(usize, if (wide == 1) 0 else 16), bus.bytes);
    }
}

test "Huffman MSB stream with LSB-first symbols and BitUnPack bias" {
    var bus: TestBus = .{};
    bus.write32(0, 0x424);
    bus.write32(4, 0x0201c001);
    bus.write32(8, 0x55000000);
    var r = [4]u32{ 0, 64, 0, 0 };
    _ = try service(&bus, 0x13, &r);
    try std.testing.expectEqual(0x21212121, bus.read32(64));
    bus.write32(0, 0x428);
    r = .{ 0, 64, 0, 0 };
    _ = try service(&bus, 0x13, &r);
    try std.testing.expectEqual(0x02010201, bus.read32(64));
    bus.write32(0, 0xe4);
    bus.write32(16, 0x08020001);
    bus.write32(20, 3);
    r = .{ 0, 64, 16, 0 };
    _ = try service(&bus, 0x10, &r);
    try std.testing.expectEqual(0x06050400, bus.read32(64));
}

test "malformed streams and excessive lengths stop before writes" {
    var bus: TestBus = .{};
    for ([_]u8{ 0x11, 0x13, 0x14, 0x10, 0x0e }, [_]u32{ 0x410, 0x428, 0xffffff30, 0, 0 }) |id, header| {
        bus.write32(0, header);
        bus.write32(4, 0x80);
        if (id == 0x13) bus.write32(4, 0xff01);
        var r = [4]u32{ 0, 64, if (id == 14) 0xffffffff else 0, 0 };
        _ = try service(&bus, id, &r);
        try std.testing.expectEqual(0, bus.read32(64));
    }
}
