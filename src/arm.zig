// SPDX-License-Identifier: MPL-2.0
//! ARM7TDMI interpreter. r15 holds the next fetch address between steps.
const std = @import("std");
const Cpu = @This();
r: [16]u32 = .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x03007f00, 0, 0x08000000 },
cpsr: u32 = 0x1f,
saved: [6]u32 = @splat(0),
banks: [6][2]u32 = .{ .{ 0, 0 }, .{ 0, 0 }, .{ 0x03007fa0, 0 }, .{ 0x03007fe0, 0 }, .{ 0, 0 }, .{ 0, 0 } },
inactive_high: [5]u32 = @splat(0),

const N: u32 = 1 << 31;
const Z: u32 = 1 << 30;
const C: u32 = 1 << 29;
const V: u32 = 1 << 28;
const T: u32 = 1 << 5;
const unsupported = error.UnsupportedInstruction;

fn bit(x: u32, n: u5) bool {
    return x & (@as(u32, 1) << n) != 0;
}

fn sx(comptime width: comptime_int, x: u32) u32 {
    const s: i32 = @bitCast(x << (32 - width));
    return @bitCast(s >> (32 - width));
}

fn ror(x: u32, n: u5) u32 {
    return (x >> n) | (x << (0 -% n));
}

fn flag(s: *Cpu, mask: u32, on: bool) void {
    s.cpsr = if (on) s.cpsr | mask else s.cpsr & ~mask;
}

fn nz(s: *Cpu, x: u32) u32 {
    s.flag(N, x & N != 0);
    s.flag(Z, x == 0);
    return x;
}

fn cond(s: *const Cpu, k: u4) bool {
    const n = s.cpsr & N != 0;
    const z = s.cpsr & Z != 0;
    const c = s.cpsr & C != 0;
    const v = s.cpsr & V != 0;
    const yes = switch (k >> 1) {
        0 => z,
        1 => c,
        2 => n,
        3 => v,
        4 => c and !z,
        5 => n == v,
        6 => n == v and !z,
        else => true,
    };
    return yes != (k & 1 != 0);
}

// Addition with complemented operands also implements subtraction without borrow.
fn add(s: *Cpu, a: u32, b: u32, carry: bool, set: bool) u32 {
    const sum = @as(u64, a) + b + @as(u64, @intFromBool(carry));
    const x: u32 = @truncate(sum);
    if (set) {
        s.flag(C, sum >> 32 != 0);
        s.flag(V, (a ^ x) & (b ^ x) & N != 0);
        _ = s.nz(x);
    }
    return x;
}

fn shift(s: *Cpu, x: u32, kind: u2, amount: u32, reg: bool, set: bool) u32 {
    if (amount == 0) {
        if (reg or kind == 0) return x;
        if (kind == 3) {
            const v = (x >> 1) | ((s.cpsr & C) << 2);
            if (set) s.flag(C, x & 1 != 0);
            return v;
        }
    }
    const n = if (amount == 0) @as(u32, 32) else amount;
    if (set) s.flag(C, switch (kind) {
        0 => n <= 32 and bit(x, @truncate(32 - n)),
        1 => n <= 32 and bit(x, @truncate(n - 1)),
        2 => bit(x, @truncate(@min(n - 1, 31))),
        3 => bit(x, @truncate(n - 1)),
    });
    return switch (kind) {
        0 => if (n >= 32) 0 else x << @truncate(n),
        1 => if (n >= 32) 0 else x >> @truncate(n),
        2 => @bitCast(@as(i32, @bitCast(x)) >> @truncate(@min(n, 31))),
        3 => ror(x, @truncate(n)),
    };
}

fn bx(s: *Cpu, target: u32) u8 {
    s.flag(T, target & 1 != 0);
    s.r[15] = target & (if (target & 1 != 0) @as(u32, 0xfffffffe) else @as(u32, 0xfffffffc));
    return 3;
}

fn word(bus: anytype, a: u32) u32 {
    return ror(bus.read32(a & 0xfffffffc), @truncate(a << 3));
}

// Transfer codes follow Thumb register-offset encodings.
fn transfer(s: *Cpu, bus: anytype, kind: u3, d: u32, a: u32) u8 {
    const x = if (d == 15) s.r[15] +% 8 else s.r[d];
    switch (kind) {
        0 => bus.write32(a & 0xfffffffc, x),
        1 => bus.write16(a & 0xfffffffe, @truncate(x)),
        2 => bus.write8(a, @truncate(x)),
        3 => s.r[d] = sx(8, bus.read8(a)),
        4 => s.r[d] = word(bus, a),
        5 => s.r[d] = ror(bus.read16(a & 0xfffffffe), @truncate((a & 1) << 3)),
        6 => s.r[d] = bus.read8(a),
        7 => s.r[d] = if (a & 1 != 0) sx(8, bus.read8(a)) else sx(16, bus.read16(a)),
    }
    if (kind >= 3 and d == 15) s.r[d] &= 0xfffffffc;
    return if (kind >= 3) 3 else 2;
}

fn userRegister(s: *Cpu, d: usize) *u32 {
    const mode = s.cpsr & 31;
    if (mode == 0x11 and d >= 8 and d <= 12) return &s.inactive_high[d - 8];
    if (mode != 0x10 and mode != 0x1f and (d == 13 or d == 14)) return &s.banks[0][d - 13];
    return &s.r[d];
}

fn block(s: *Cpu, bus: anytype, n: u32, list: u16, load: bool, up: bool, pre: bool, wb: bool, special: bool) !u8 {
    if (list == 0 or n == 15) return unsupported;
    const restore = special and load and bit(list, 15);
    const saved = if (restore) (try s.spsr()).* else 0;
    if (restore) _ = try bank(saved);
    const user = special and !restore;
    const count: u8 = @popCount(list);
    const size = @as(u32, count) * 4;
    const base = s.r[n];
    const end = if (up) base +% size else base -% size;
    var a = if (up) base else end;
    if (pre == up) a +%= 4;
    var left = list;
    while (left != 0) : (left &= left - 1) {
        const d = @ctz(left);
        const reg = if (user) s.userRegister(d) else &s.r[d];
        if (load) {
            reg.* = bus.read32(a & 0xfffffffc);
        } else {
            const value = if (d == 15) s.r[15] +% 8 else if (wb and reg == &s.r[n] and left != list) end else reg.*;
            bus.write32(a & 0xfffffffc, value);
        }
        a +%= 4;
    }
    const loads_base = load and bit(list, @truncate(n)) and (!user or s.userRegister(n) == &s.r[n]);
    if (wb and !loads_base) s.r[n] = end;
    if (restore) try s.switchStatus(saved);
    if (load and bit(list, 15)) s.r[15] &= if (s.cpsr & T != 0) @as(u32, 0xfffffffe) else @as(u32, 0xfffffffc);
    return count + @as(u8, if (load) 2 else 1);
}

fn bank(mode: u32) !usize {
    return switch (mode & 31) {
        0x10, 0x1f => 0,
        0x11...0x13 => (mode & 31) - 0x10,
        0x17 => 4,
        0x1b => 5,
        else => unsupported,
    };
}

fn switchStatus(s: *Cpu, value: u32) !void {
    const old = try bank(s.cpsr);
    const next = try bank(value);
    if (old != next) {
        if (old == 1 or next == 1) std.mem.swap([5]u32, s.r[8..13], &s.inactive_high);
        s.banks[old] = s.r[13..15].*;
        s.r[13..15].* = s.banks[next];
    }
    s.cpsr = value;
}

fn spsr(s: *Cpu) !*u32 {
    const index = try bank(s.cpsr);
    if (index == 0) return unsupported;
    return &s.saved[index];
}

pub fn irq(s: *Cpu) !void {
    const old = s.cpsr;
    const link = s.r[15] +% 4;
    try s.switchStatus((old & ~@as(u32, 0x3f)) | 0x92);
    (try s.spsr()).* = old;
    s.r[14] = link;
    s.r[15] = 0x18;
}

fn status(s: *Cpu, op: u32, value: u32) !void {
    const saved = bit(op, 22);
    var mask: u32 = if (bit(op, 19)) 0xf0000000 else 0;
    if (bit(op, 16) and s.cpsr & 31 != 0x10) mask |= if (saved) @as(u32, 0xff) else 0xdf;
    if (saved) {
        const psr = try s.spsr();
        psr.* = (psr.* & ~mask) | (value & mask);
    } else try s.switchStatus((s.cpsr & ~mask) | (value & mask));
}

fn swi(s: *Cpu, bus: anytype, id: u8) !u8 {
    if (@hasDecl(@TypeOf(bus.*), "nativeBios") and bus.nativeBios()) {
        const old = s.cpsr;
        try s.switchStatus((old & ~@as(u32, 0x3f)) | 0x93);
        (try s.spsr()).* = old;
        s.r[14] = s.r[15];
        s.r[15] = 8;
        return 3;
    }
    if (@hasDecl(@TypeOf(bus.*), "swi")) return bus.swi(id, s.r[0..4]);
    return unsupported;
}

fn arm(s: *Cpu, bus: anytype, o: u32) !u8 {
    if (o >> 28 == 15) return unsupported;
    if (!s.cond(@truncate(o >> 28))) return 1;
    const pc = s.r[15] +% 4;
    const n = o >> 16 & 15;
    const d = o >> 12 & 15;
    const m = o & 15;
    const rs = o >> 8 & 15;
    const a = if (n == 15) pc else s.r[n];
    const b = if (m == 15) pc else s.r[m];
    const pre = bit(o, 24);
    const up = bit(o, 23);
    const wb = bit(o, 21);
    const set = bit(o, 20);
    const group = o >> 25 & 7;
    if (group == 5) {
        if (pre) s.r[14] = s.r[15];
        s.r[15] = pc +% (sx(24, o) << 2);
        return 3;
    }
    if (group == 4) {
        return s.block(bus, n, @truncate(o), set, up, pre, wb, bit(o, 22));
    }
    if (group == 7 and pre) return s.swi(bus, @truncate(o >> 16));
    if (group >= 6) return unsupported;
    if (o & 0x0ffffff0 == 0x012fff10) return s.bx(b);
    if (o & 0x0fc000f0 == 0x90) {
        if (n == 15 or m == 15 or rs == 15) return unsupported;
        const x = b *% s.r[rs] +% (if (wb) s.r[d] else 0);
        s.r[n] = if (set) s.nz(x) else x;
        return 3;
    }
    if (o & 0x0f8000f0 == 0x00800090) {
        if (n == 15 or d == 15 or rs == 15 or m == 15 or d == n) return unsupported;
        var x: u64 = if (bit(o, 22)) @bitCast(@as(i64, @as(i32, @bitCast(b))) * @as(i32, @bitCast(s.r[rs]))) else @as(u64, b) * s.r[rs];
        if (wb) x +%= (@as(u64, a) << 32) | s.r[d];
        s.r[n] = @truncate(x >> 32);
        s.r[d] = @truncate(x);
        if (set) {
            s.flag(N, x >> 63 != 0);
            s.flag(Z, x == 0);
        }
        return 4;
    }
    if (o & 0x0fb00ff0 == 0x01000090) {
        if (n == 15 or d == 15 or m == 15) return unsupported;
        const byte = bit(o, 22);
        const old = if (byte) @as(u32, bus.read8(a)) else word(bus, a);
        if (byte) bus.write8(a, @truncate(b)) else bus.write32(a & 0xfffffffc, b);
        s.r[d] = old;
        return 4;
    }
    const kind: u2 = @truncate(o >> 5);
    const imm = o >> 7 & 31;
    const half = group == 0 and o & 0x90 == 0x90;
    if (half or group == 2 or group == 3) {
        if (group == 3 and bit(o, 4)) return unsupported;
        const offset = if (half) (if (bit(o, 22)) ((o >> 4 & 0xf0) | m) else b) else if (group == 2) o & 4095 else s.shift(b, kind, imm, false, false);
        const dest = if (up) a +% offset else a -% offset;
        const code: u3 = if (half) switch (kind) {
            0 => return unsupported,
            1 => if (set) 5 else 1,
            2 => if (set) 3 else return unsupported,
            3 => if (set) 7 else return unsupported,
        } else if (bit(o, 22)) (if (set) 6 else 2) else if (set) 4 else 0;
        if (n == 15 and (!pre or wb)) return unsupported;
        const cycles = s.transfer(bus, code, d, if (pre) dest else a);
        if ((!pre or wb) and !(set and n == d)) s.r[n] = dest;
        return cycles;
    }
    const rot: u5 = @truncate(rs * 2);
    const literal = ror(o & 255, rot);
    if (o & 0x0fbf0fff == 0x010f0000 and d != 15) {
        s.r[d] = if (bit(o, 22)) (try s.spsr()).* else s.cpsr;
        return 1;
    }
    if (o & 0x0fb0fff0 == 0x0120f000 or o & 0x0fb0f000 == 0x0320f000) {
        try s.status(o, if (group == 1) literal else b);
        return 1;
    }
    const k: u4 = @truncate(o >> 21);
    const test_only = k >= 8 and k <= 11;
    if (test_only and !set) return unsupported;
    const restore = !test_only and set and d == 15;
    const saved = if (restore) (try s.spsr()).* else 0;
    if (restore) _ = try bank(saved);
    const logic = k < 2 or (k >= 8 and k <= 9) or k >= 12;
    const reg = group == 0 and bit(o, 4);
    const x = if (group == 1) literal else s.shift(if (reg and m == 15) b +% 4 else b, kind, if (reg) s.r[rs] & 255 else imm, reg, set and logic);
    if (group == 1 and rot != 0 and set and logic) s.flag(C, x & N != 0);
    const c = s.cpsr & C != 0;
    const result = switch (k) {
        0, 8 => a & x,
        1, 9 => a ^ x,
        2, 10 => s.add(a, ~x, true, set),
        3 => s.add(x, ~a, true, set),
        4, 11 => s.add(a, x, false, set),
        5 => s.add(a, x, c, set),
        6 => s.add(a, ~x, c, set),
        7 => s.add(x, ~a, c, set),
        12 => a | x,
        13 => x,
        14 => a & ~x,
        15 => ~x,
    };
    if (set and logic) _ = s.nz(result);
    if (!test_only) {
        s.r[d] = result;
        if (d == 15) {
            if (restore) try s.switchStatus(saved);
            s.r[15] &= if (s.cpsr & T != 0) @as(u32, 0xfffffffe) else 0xfffffffc;
            return 3;
        }
    }
    return if (reg) 2 else 1;
}

fn thumb(s: *Cpu, bus: anytype, o: u32) !u8 {
    const pc = s.r[15] +% 2;
    const d = o & 7;
    const n = o >> 3 & 7;
    const m = o >> 6 & 7;
    const h = o >> 8 & 7;
    const imm = o & 255;
    const off = o >> 6 & 31;
    const x = s.r[d];
    const y = s.r[n];
    const c = s.cpsr & C != 0;
    switch (o >> 11) {
        0...2 => s.r[d] = s.nz(s.shift(y, @truncate(o >> 11), off, false, true)),
        3 => {
            const b = if (bit(o, 10)) m else s.r[m];
            const sub = bit(o, 9);
            s.r[d] = s.add(y, if (sub) ~b else b, sub, true);
        },
        4 => s.r[h] = s.nz(imm),
        5 => _ = s.add(s.r[h], ~imm, true, true),
        6 => s.r[h] = s.add(s.r[h], imm, false, true),
        7 => s.r[h] = s.add(s.r[h], ~imm, true, true),
        8 => {
            if (bit(o, 10)) {
                const dest = d | (o >> 4 & 8);
                const a = if (dest == 15) pc else s.r[dest];
                const src = o >> 3 & 15;
                const b = if (src == 15) pc else s.r[src];
                switch (o >> 8 & 3) {
                    0 => s.r[dest] = a +% b,
                    1 => {
                        _ = s.add(a, ~b, true, true);
                        return 1;
                    },
                    2 => s.r[dest] = b,
                    else => {
                        if (o & 0x87 != 0) return unsupported;
                        return s.bx(b);
                    },
                }
                if (dest == 15) {
                    s.r[15] &= 0xfffffffe;
                    return 3;
                }
                return 1;
            }
            const k: u4 = @truncate(o >> 6);
            const result = switch (k) {
                0, 8 => x & y,
                1 => x ^ y,
                2...4, 7 => s.shift(x, if (k == 7) 3 else @truncate(k - 2), y & 255, true, true),
                5 => s.add(x, y, c, true),
                6 => s.add(x, ~y, c, true),
                9 => s.add(0, ~y, true, true),
                10 => s.add(x, ~y, true, true),
                11 => s.add(x, y, false, true),
                12 => x | y,
                13 => x *% y,
                14 => x & ~y,
                15 => ~y,
            };
            _ = s.nz(result);
            if (k != 8 and k != 10 and k != 11) s.r[d] = result;
            if (k == 13 or k == 7 or (k >= 2 and k <= 4)) return 2;
        },
        9 => s.r[h] = word(bus, (pc & 0xfffffffc) +% (imm * 4)),
        10, 11 => return s.transfer(bus, @truncate(o >> 9), d, y +% s.r[m]),
        12...17 => {
            const codes = [_]u3{ 0, 4, 2, 6, 1, 5 };
            const i = (o >> 11) - 12;
            const size = [_]u32{ 4, 4, 1, 1, 2, 2 };
            return s.transfer(bus, codes[i], d, y +% (off * size[i]));
        },
        18, 19 => return s.transfer(bus, if (bit(o, 11)) 4 else 0, h, s.r[13] +% (imm * 4)),
        20, 21 => s.r[h] = (if (bit(o, 11)) s.r[13] else pc & 0xfffffffc) +% (imm * 4),
        22, 23 => {
            if (o & 0xff00 == 0xb000) {
                const delta = (o & 127) * 4;
                s.r[13] = if (bit(o, 7)) s.r[13] -% delta else s.r[13] +% delta;
                return 1;
            }
            if (o & 0xf600 != 0xb400) return unsupported;
            const pop = bit(o, 11);
            var list: u16 = @truncate(imm);
            if (bit(o, 8)) list |= if (pop) @as(u16, 0x8000) else @as(u16, 0x4000);
            return s.block(bus, 13, list, pop, pop, !pop, true, false);
        },
        24, 25 => return s.block(bus, h, @truncate(imm), bit(o, 11), true, false, true, false),
        26, 27 => {
            const k: u4 = @truncate(o >> 8);
            if (k == 15) return s.swi(bus, @truncate(o));
            if (k == 14) return unsupported;
            if (!s.cond(k)) return 1;
            s.r[15] = pc +% (sx(8, o) << 1);
            return 3;
        },
        28 => {
            s.r[15] = pc +% (sx(11, o) << 1);
            return 3;
        },
        30 => s.r[14] = pc +% (sx(11, o) << 12),
        31 => {
            s.r[15] = (s.r[14] +% ((o & 2047) << 1)) & 0xfffffffe;
            s.r[14] = pc -% 1;
            return 3;
        },
        else => return unsupported,
    }
    return if (o >> 11 == 9) 3 else 1;
}

pub fn step(s: *Cpu, bus: anytype) !u8 {
    const pc = s.r[15];
    errdefer s.r[15] = pc;
    if (s.cpsr & T != 0) {
        s.r[15] +%= 2;
        return s.thumb(bus, bus.read16(pc));
    }
    s.r[15] +%= 4;
    return s.arm(bus, bus.read32(pc));
}

const TestBus = struct {
    data: [256]u8 = @splat(0),
    fn read8(b: *TestBus, a: u32) u8 {
        return b.data[a & 255];
    }
    fn read16(b: *TestBus, a: u32) u16 {
        return @as(u16, b.read8(a)) | (@as(u16, b.read8(a +% 1)) << 8);
    }
    fn read32(b: *TestBus, a: u32) u32 {
        return @as(u32, b.read16(a)) | (@as(u32, b.read16(a +% 2)) << 16);
    }
    fn write8(b: *TestBus, a: u32, v: u8) void {
        b.data[a & 255] = v;
    }
    fn write16(b: *TestBus, a: u32, v: u16) void {
        b.write8(a, @truncate(v));
        b.write8(a +% 1, @truncate(v >> 8));
    }
    fn write32(b: *TestBus, a: u32, v: u32) void {
        b.write16(a, @truncate(v));
        b.write16(a +% 2, @truncate(v >> 16));
    }
};

test "FIQ swaps r8-r12; exception modes isolate SP, LR and SPSR" {
    var s: Cpu = .{};
    s.r[8] = 88;
    s.r[12] = 12;
    const modes = [_]u32{ 0x11, 0x12, 0x13, 0x17, 0x1b };
    for (modes) |mode| {
        try s.switchStatus(mode);
        s.r[13] = mode;
        s.r[14] = mode + 1;
        (try s.spsr()).* = mode + 2;
        if (mode == 0x11) s.r[8] = 99;
    }
    for (modes) |mode| {
        try s.switchStatus(mode);
        try std.testing.expect(s.r[13] == mode and s.r[14] == mode + 1);
        try std.testing.expect((try s.spsr()).* == mode + 2);
        try std.testing.expect(s.r[8] == (if (mode == 0x11) @as(u32, 99) else 88));
    }
    try s.switchStatus(0x10);
    try std.testing.expect(s.r[12] == 12 and s.r[13] == 0x03007f00);
    try std.testing.expectError(unsupported, s.spsr());
}

test "privileged transfers use user registers but retain the FIQ base" {
    var s: Cpu = .{};
    var bus: TestBus = .{};
    s.r[8] = 42;
    try s.switchStatus(0x11);
    s.r[13] = 0x80;
    bus.write32(0, 0xe8cd2100); // stmia sp, {r8,sp}^
    bus.write32(4, 0xe8dd2100); // ldmia sp, {r8,sp}^
    _ = try s.step(&bus);
    try std.testing.expect(bus.read32(0x80) == 42 and bus.read32(0x84) == 0x03007f00);
    bus.write32(0x80, 7);
    bus.write32(0x84, 8);
    _ = try s.step(&bus);
    try std.testing.expect(s.r[8] == 0 and s.r[13] == 0x80);
    try s.switchStatus(0x1f);
    try std.testing.expect(s.r[8] == 7 and s.r[13] == 8);
}

test "LDM exception return writes back IRQ SP before restoring Thumb state" {
    var s: Cpu = .{};
    var bus: TestBus = .{};
    s.cpsr |= T | Z;
    try s.irq();
    s.r[13] = 0x80;
    bus.write32(0x18, 0xe8fd8001); // ldmia sp!, {r0,pc}^
    bus.write32(0x80, 42);
    bus.write32(0x84, 0x08000007);
    _ = try s.step(&bus);
    try std.testing.expect(s.cpsr == (T | Z | 0x1f) and s.r[15] == 0x08000006);
    try std.testing.expect(s.r[0] == 42 and s.r[13] == 0x03007f00);
    try s.switchStatus(0x12);
    try std.testing.expectEqual(0x88, s.r[13]);
}

test "unaligned word rotates, odd signed halfword sign extends the byte" {
    var s: Cpu = .{};
    var bus: TestBus = .{};
    bus.write32(0x80, 0x1234fe78);
    _ = s.transfer(&bus, 4, 0, 0x81);
    _ = s.transfer(&bus, 5, 1, 0x81);
    _ = s.transfer(&bus, 7, 2, 0x81);
    try std.testing.expectEqualSlices(u32, &.{ 0x781234fe, 0x780000fe, 0xfffffffe }, s.r[0..3]);
}

test "ARM literal BX, Thumb stack and ALU, unsupported SWI" {
    var s: Cpu = .{};
    var bus: TestBus = .{};
    bus.write32(0, 0xe59f0000);
    bus.write32(4, 0xe12fff10);
    bus.write32(8, 0x0800000d);
    bus.write16(12, 0x2107);
    bus.write16(14, 0xb402);
    bus.write16(16, 0xbc04);
    bus.write16(18, 0x3a07);
    bus.write16(20, 0xdf00);
    for (0..6) |_| _ = try s.step(&bus);
    try std.testing.expect(s.r[1] == 7 and s.r[2] == 0 and s.r[13] == 0x03007f00);
    try std.testing.expect(s.cpsr & (Z | C | T) == Z | C | T);
    try std.testing.expectError(unsupported, s.step(&bus));
    try std.testing.expectEqual(@as(u32, 0x08000014), s.r[15]);
}

test "ARM conditional branch, pre/post addressing and signed overflow" {
    var s: Cpu = .{};
    var bus: TestBus = .{};
    s.r[0] = 0x7fffffff;
    s.r[1] = 64;
    bus.write32(0, 0xe2900001);
    bus.write32(4, 0x75810004);
    bus.write32(8, 0x65810004);
    bus.write32(12, 0xe4912004);
    bus.write32(16, 0xe5913000);
    bus.write32(20, 0xeafffffe);
    for (0..6) |_| _ = try s.step(&bus);
    try std.testing.expect(s.r[1] == 68 and s.r[2] == 0 and s.r[3] == N and s.r[15] == 0x08000014);
    try std.testing.expect(s.cpsr & (N | V | C | Z) == N | V);
}
