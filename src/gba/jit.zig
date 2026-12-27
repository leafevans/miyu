// SPDX-License-Identifier: MPL-2.0
//! Host x86-64 JIT for straight-line IWRAM ARM data-processing runs. The
//! interpreter remains the reference implementation; this path is enabled only
//! in ReleaseFast on Windows x86-64, so Debug/ReleaseSafe keep the exact
//! instruction trace through the interpreter.
const std = @import("std");
const builtin = @import("builtin");
const bcache = @import("block_cache.zig");
const Cpu = @import("../cpu/arm7tdmi.zig");

pub const supported = builtin.cpu.arch == .x86_64 and builtin.os.tag == .windows;

/// Off until the JIT covers memory, multiply and Thumb blocks: the first ARM
/// data-processing slice was verified correct but measured neutral.
pub const active = false;

const win = if (supported) struct {
    extern "kernel32" fn VirtualAlloc(lpAddress: ?*anyopaque, dwSize: usize, flAllocationType: u32, flProtect: u32) callconv(.winapi) ?*anyopaque;
} else struct {};

const pool_size = 4 * 1024 * 1024;
threadlocal var pool_base: ?[*]u8 = null;
threadlocal var pool_used: usize = 0;

fn allocCode(len: usize) ?[*]u8 {
    if (comptime !supported) return null;
    if (pool_base == null) {
        const p = win.VirtualAlloc(null, pool_size, 0x3000, 0x40) orelse return null;
        pool_base = @ptrCast(@alignCast(p));
    }
    const aligned = (pool_used + 15) & ~@as(usize, 15);
    if (aligned + len > pool_size) return null;
    const out = pool_base.? + aligned;
    pool_used = aligned + len;
    return out;
}

const max_ops = 16;
const max_code = 8192;

const Emit = struct {
    buf: [max_code]u8 = undefined,
    n: usize = 0,

    fn u8b(self: *Emit, v: u8) void {
        self.buf[self.n] = v;
        self.n += 1;
    }

    fn u32b(self: *Emit, v: u32) void {
        std.mem.writeInt(u32, self.buf[self.n..][0..4], v, .little);
        self.n += 4;
    }

    fn rex(self: *Emit, w: bool, r: u8, x: bool, b: u8) void {
        self.u8b(0x40 | (@as(u8, @intFromBool(w)) << 3) | ((r >> 3) << 2) | (@as(u8, @intFromBool(x)) << 1) | (b >> 3));
    }

    fn modrm(self: *Emit, mod: u2, reg: u8, rm: u8) void {
        self.u8b((@as(u8, mod) << 6) | ((reg & 7) << 3) | (rm & 7));
    }

    fn movRR32(self: *Emit, dst: u8, src: u8) void {
        self.rex(false, src, false, dst);
        self.u8b(0x89);
        self.modrm(3, src, dst);
    }

    fn movRR64(self: *Emit, dst: u8, src: u8) void {
        self.rex(true, src, false, dst);
        self.u8b(0x89);
        self.modrm(3, src, dst);
    }

    fn movRI32(self: *Emit, dst: u8, imm: u32) void {
        self.rex(false, 0, false, dst);
        self.u8b(0xb8 + (dst & 7));
        self.u32b(imm);
    }

    fn movRM32(self: *Emit, dst: u8, base: u8, disp: u8) void {
        self.rex(false, dst, false, base);
        self.u8b(0x8b);
        self.modrm(1, dst, base);
        self.u8b(disp);
    }

    fn movMR32(self: *Emit, base: u8, disp: u8, src: u8) void {
        self.rex(false, src, false, base);
        self.u8b(0x89);
        self.modrm(1, src, base);
        self.u8b(disp);
    }

    fn aluRR(self: *Emit, opcode: u8, dst: u8, src: u8) void {
        self.rex(false, src, false, dst);
        self.u8b(opcode);
        self.modrm(3, src, dst);
    }

    fn aluRI(self: *Emit, ext: u8, dst: u8, imm: u32) void {
        self.rex(false, 0, false, dst);
        self.u8b(0x81);
        self.modrm(3, ext, dst);
        self.u32b(imm);
    }

    fn testRI(self: *Emit, dst: u8, imm: u32) void {
        self.rex(false, 0, false, dst);
        self.u8b(0xf7);
        self.modrm(3, 0, dst);
        self.u32b(imm);
    }

    fn shiftImm(self: *Emit, ext: u8, dst: u8, amount: u8) void {
        self.rex(false, 0, false, dst);
        self.u8b(0xc1);
        self.modrm(3, ext, dst);
        self.u8b(amount);
    }

    fn not32(self: *Emit, dst: u8) void {
        self.rex(false, 0, false, dst);
        self.u8b(0xf7);
        self.modrm(3, 2, dst);
    }

    fn setcc(self: *Emit, cc: u8, dst: u8) void {
        self.rex(false, 0, false, dst);
        self.u8b(0x0f);
        self.u8b(0x90 + cc);
        self.modrm(3, 0, dst);
    }

    fn btRI(self: *Emit, dst: u8, bit_index: u8) void {
        self.rex(false, 0, false, dst);
        self.u8b(0x0f);
        self.u8b(0xba);
        self.modrm(3, 4, dst);
        self.u8b(bit_index);
    }

    fn movzx8(self: *Emit, dst: u8, src: u8) void {
        self.rex(false, dst, false, src);
        self.u8b(0x0f);
        self.u8b(0xb6);
        self.modrm(3, dst, src);
    }

    fn jccPlaceholder(self: *Emit, cc: u8) usize {
        self.u8b(0x0f);
        self.u8b(0x80 + cc);
        const pos = self.n;
        self.u32b(0);
        return pos;
    }

    fn patch(self: *Emit, pos: usize) void {
        const rel: u32 = @intCast(self.n - (pos + 4));
        std.mem.writeInt(u32, self.buf[pos..][0..4], rel, .little);
    }
};

const cpsr_off: u8 = @intCast(@offsetOf(Cpu, "cpsr"));
const r_off: u8 = @intCast(@offsetOf(Cpu, "r"));
comptime {
    if (cpsr_off > 127 or r_off != 0) @compileError("JIT Cpu layout");
}

fn emitCond(e: *Emit, cond: u4) void {
    switch (cond) {
        0 => { // EQ
            e.movRR32(8, 11);
            e.shiftImm(5, 8, 30);
            e.aluRI(4, 8, 1);
        },
        1 => { // NE
            e.movRR32(8, 11);
            e.shiftImm(5, 8, 30);
            e.aluRI(4, 8, 1);
            e.aluRI(6, 8, 1);
        },
        2 => { // CS
            e.movRR32(8, 11);
            e.shiftImm(5, 8, 29);
            e.aluRI(4, 8, 1);
        },
        3 => { // CC
            e.movRR32(8, 11);
            e.shiftImm(5, 8, 29);
            e.aluRI(4, 8, 1);
            e.aluRI(6, 8, 1);
        },
        4 => { // MI
            e.movRR32(8, 11);
            e.shiftImm(5, 8, 31);
        },
        5 => { // PL
            e.movRR32(8, 11);
            e.shiftImm(5, 8, 31);
            e.aluRI(6, 8, 1);
        },
        6 => { // VS
            e.movRR32(8, 11);
            e.shiftImm(5, 8, 28);
            e.aluRI(4, 8, 1);
        },
        7 => { // VC
            e.movRR32(8, 11);
            e.shiftImm(5, 8, 28);
            e.aluRI(4, 8, 1);
            e.aluRI(6, 8, 1);
        },
        8 => { // HI: C && !Z
            e.movRR32(8, 11);
            e.shiftImm(5, 8, 29);
            e.aluRI(4, 8, 1);
            e.movRR32(1, 11);
            e.shiftImm(5, 1, 30);
            e.aluRI(4, 1, 1);
            e.aluRI(6, 1, 1);
            e.aluRR(0x21, 8, 1);
        },
        9 => { // LS: !C || Z
            e.movRR32(8, 11);
            e.shiftImm(5, 8, 29);
            e.aluRI(4, 8, 1);
            e.aluRI(6, 8, 1);
            e.movRR32(1, 11);
            e.shiftImm(5, 1, 30);
            e.aluRI(4, 1, 1);
            e.aluRR(0x09, 8, 1);
        },
        10 => { // GE: !(N ^ V)
            e.movRR32(8, 11);
            e.shiftImm(5, 8, 31);
            e.movRR32(1, 11);
            e.shiftImm(5, 1, 28);
            e.aluRI(4, 1, 1);
            e.aluRR(0x31, 8, 1);
            e.aluRI(6, 8, 1);
        },
        11 => { // LT: N ^ V
            e.movRR32(8, 11);
            e.shiftImm(5, 8, 31);
            e.movRR32(1, 11);
            e.shiftImm(5, 1, 28);
            e.aluRI(4, 1, 1);
            e.aluRR(0x31, 8, 1);
        },
        12 => { // GT: !Z && !(N ^ V)
            e.movRR32(8, 11);
            e.shiftImm(5, 8, 31);
            e.movRR32(1, 11);
            e.shiftImm(5, 1, 28);
            e.aluRI(4, 1, 1);
            e.aluRR(0x31, 8, 1);
            e.aluRI(6, 8, 1);
            e.movRR32(1, 11);
            e.shiftImm(5, 1, 30);
            e.aluRI(4, 1, 1);
            e.aluRI(6, 1, 1);
            e.aluRR(0x21, 8, 1);
        },
        13 => { // LE: Z || (N ^ V)
            e.movRR32(8, 11);
            e.shiftImm(5, 8, 31);
            e.movRR32(1, 11);
            e.shiftImm(5, 1, 28);
            e.aluRI(4, 1, 1);
            e.aluRR(0x31, 8, 1);
            e.movRR32(1, 11);
            e.shiftImm(5, 1, 30);
            e.aluRI(4, 1, 1);
            e.aluRR(0x09, 8, 1);
        },
        15 => e.movRI32(8, 0),
        14 => unreachable,
    }
}

fn ror32(x: u32, n: u5) u32 {
    const k: u5 = n & 31;
    if (k == 0) return x;
    return (x >> k) | (x << (0 -% k));
}

/// Emits one register-only ARM data-processing instruction. `pc` is the
/// instruction's own address. Caller has already verified eligibility.
fn emitDp(e: *Emit, raw: u32, pc: u32) void {
    const cond: u4 = @truncate(raw >> 28);
    const group = (raw >> 25) & 7;
    const imm_form = group == 1;
    const k: u4 = @truncate(raw >> 21);
    const set = raw & 0x100000 != 0;
    const rd: u8 = @intCast((raw >> 12) & 15);
    const rn: u8 = @intCast((raw >> 16) & 15);
    const logic = k < 2 or (k >= 8 and k <= 9) or k >= 12;
    var skip: ?usize = null;
    if (cond != 14) {
        emitCond(e, cond);
        e.aluRR(0x85, 8, 8); // test r8d, r8d
        skip = e.jccPlaceholder(4); // jz skip
    }
    // lhs -> eax
    if (rn == 15) e.movRI32(0, pc +% 8) else e.movRM32(0, 10, r_off + rn * 4);
    // operand x -> edx
    var carry_update = false;
    if (imm_form) {
        const rot: u32 = (raw >> 8) & 15;
        const val: u32 = ror32(raw & 0xff, @truncate(rot * 2));
        e.movRI32(2, val);
        carry_update = set and logic and rot != 0;
        if (carry_update) {
            e.movRR32(8, 2);
            e.shiftImm(5, 8, 31);
        }
    } else {
        const rm: u8 = @intCast(raw & 15);
        const kind: u2 = @truncate((raw >> 5) & 3);
        const amount: u32 = (raw >> 7) & 31;
        if (rm == 15) e.movRI32(2, pc +% 8) else e.movRM32(2, 10, r_off + rm * 4);
        carry_update = set and logic and !(kind == 0 and amount == 0);
        switch (kind) {
            0 => {
                if (amount != 0) {
                    if (carry_update) {
                        e.btRI(2, @intCast(32 - amount));
                        e.setcc(2, 8);
                        e.movzx8(8, 8);
                    }
                    e.shiftImm(4, 2, @intCast(amount));
                }
            },
            1 => {
                if (amount == 0) {
                    if (carry_update) {
                        e.btRI(2, 31);
                        e.setcc(2, 8);
                        e.movzx8(8, 8);
                    }
                    e.movRI32(2, 0);
                } else {
                    if (carry_update) {
                        e.btRI(2, @intCast(amount - 1));
                        e.setcc(2, 8);
                        e.movzx8(8, 8);
                    }
                    e.shiftImm(5, 2, @intCast(amount));
                }
            },
            2 => {
                if (amount == 0) {
                    if (carry_update) {
                        e.btRI(2, 31);
                        e.setcc(2, 8);
                        e.movzx8(8, 8);
                    }
                    e.shiftImm(7, 2, 31);
                } else {
                    if (carry_update) {
                        e.btRI(2, @intCast(amount - 1));
                        e.setcc(2, 8);
                        e.movzx8(8, 8);
                    }
                    e.shiftImm(7, 2, @intCast(amount));
                }
            },
            else => {
                if (amount == 0) {
                    if (carry_update) {
                        e.btRI(2, 0);
                        e.setcc(2, 8);
                        e.movzx8(8, 8);
                    }
                    e.movRR32(1, 11);
                    e.shiftImm(5, 1, 29);
                    e.aluRI(4, 1, 1);
                    e.shiftImm(4, 1, 31);
                    e.shiftImm(5, 2, 1);
                    e.aluRR(0x09, 2, 1);
                } else {
                    if (carry_update) {
                        e.btRI(2, @intCast(amount - 1));
                        e.setcc(2, 8);
                        e.movzx8(8, 8);
                    }
                    e.shiftImm(1, 2, @intCast(amount));
                }
            },
        }
    }
    // Execute. eax still holds lhs.
    switch (k) {
        0, 8 => e.aluRR(0x21, 0, 2), // AND/TST
        1, 9 => e.aluRR(0x31, 0, 2), // EOR/TEQ
        12 => e.aluRR(0x09, 0, 2), // ORR
        13 => e.movRR32(0, 2), // MOV
        14 => {
            e.not32(2);
            e.aluRR(0x21, 0, 2);
        },
        15 => {
            e.movRR32(0, 2);
            e.not32(0);
        },
        2, 10 => e.aluRR(0x29, 0, 2), // SUB/CMP
        3 => {
            e.movRR32(1, 0);
            e.movRR32(0, 2);
            e.aluRR(0x29, 0, 1);
        },
        4, 11 => e.aluRR(0x01, 0, 2), // ADD/CMN
        5 => {
            e.btRI(11, 29);
            e.aluRR(0x11, 0, 2); // ADC
        },
        6 => {
            e.movRR32(1, 2);
            e.not32(1);
            e.btRI(11, 29);
            e.aluRR(0x11, 0, 1);
        },
        7 => {
            e.movRR32(1, 0);
            e.movRR32(0, 2);
            e.not32(1);
            e.btRI(11, 29);
            e.aluRR(0x11, 0, 1);
        },
    }
    if (set) {
        if (logic) {
            const mask: u32 = if (carry_update) 0x1fffffff else 0x3fffffff;
            e.aluRI(4, 11, mask);
            e.movRR32(9, 0);
            e.aluRI(4, 9, 0x80000000);
            e.aluRR(0x09, 11, 9);
            e.aluRR(0x85, 0, 0); // test eax, eax
            e.setcc(4, 9);
            e.movzx8(9, 9);
            e.shiftImm(4, 9, 30);
            e.aluRR(0x09, 11, 9);
            if (carry_update) {
                e.shiftImm(4, 8, 29);
                e.aluRR(0x09, 11, 8);
            }
        } else {
            const sub_like = k == 2 or k == 3 or k == 10;
            e.setcc(if (sub_like) 3 else 2, 8); // C (SETAE for subtraction)
            e.setcc(0, 1); // V: seto cl
            e.setcc(8, 9); // N: sets r9b
            e.setcc(4, 2); // Z: setz dl
            e.aluRI(4, 11, 0x0fffffff);
            e.movzx8(8, 8);
            e.shiftImm(4, 8, 29);
            e.aluRR(0x09, 11, 8);
            e.movzx8(8, 1);
            e.shiftImm(4, 8, 28);
            e.aluRR(0x09, 11, 8);
            e.movzx8(8, 9);
            e.shiftImm(4, 8, 31);
            e.aluRR(0x09, 11, 8);
            e.movzx8(8, 2);
            e.shiftImm(4, 8, 30);
            e.aluRR(0x09, 11, 8);
        }
    }
    if (k < 8 or k >= 12) e.movMR32(10, r_off + rd * 4, 0);
    if (skip) |pos| e.patch(pos);
}

const JitFn = *const fn (*Cpu) callconv(.c) void;

inline fn readRaw(iwram: []const u8, pc: u32) u32 {
    return std.mem.readInt(u32, iwram[(pc & 0x7ffc)..][0..4], .little);
}

fn eligible(raw: u32) bool {
    const group = (raw >> 25) & 7;
    const imm_form = group == 1;
    if (!imm_form and !(group == 0 and raw & 0x10 == 0)) return false;
    const k: u4 = @truncate(raw >> 21);
    const set = raw & 0x100000 != 0;
    if (!set and k >= 8 and k <= 11) return false;
    return ((raw >> 12) & 15) != 15;
}

fn fresh(cache: *const bcache.Cache, e: *const bcache.JitEntry) bool {
    const l0 = bcache.Cache.lineIndex(e.pc) orelse return false;
    if (cache.line_gen[l0] != e.gen[0]) return false;
    const last = e.pc +% @as(u32, e.len) * 4 - 1;
    const l1 = bcache.Cache.lineIndex(last) orelse return false;
    if (l1 == l0) return true;
    if (l1 != l0 + 1) return false;
    return cache.line_gen[l1] == e.gen[1];
}

inline fn entryIdx(pc: u32) usize {
    return @intCast(((pc >> 2) ^ (pc >> 11) ^ (pc >> 20)) & (bcache.jit_entry_count - 1));
}

/// Returns a compiled block for `pc`, compiling and caching it on a miss. The
/// caller guarantees `pc` is in IWRAM and has already classified it as a
/// data-processing instruction.
pub fn getBlock(cache: *bcache.Cache, iwram: []const u8, pc: u32) ?*const bcache.JitEntry {
    if (comptime !supported) return null;
    const idx = entryIdx(pc);
    const e = &cache.jit_entries[idx];
    if (e.pc == pc and e.len != 0 and fresh(cache, e)) return e;
    var raws: [max_ops]u32 = undefined;
    var n: usize = 0;
    while (n < max_ops) : (n += 1) {
        const p = pc +% @as(u32, @intCast(n * 4));
        if ((p >> 24) != 3) break;
        const raw = readRaw(iwram, p);
        if (!eligible(raw)) break;
        raws[n] = raw;
    }
    if (n == 0) return null;
    var em: Emit = .{};
    em.movRR64(10, 1); // mov r10, rcx (Cpu pointer)
    em.movRM32(11, 10, cpsr_off);
    for (raws[0..n], 0..) |raw, i| emitDp(&em, raw, pc +% @as(u32, @intCast(i * 4)));
    em.movMR32(10, cpsr_off, 11);
    em.u8b(0xc3);
    if (em.n + 16 > max_code) return null;
    const code = allocCode(em.n) orelse return null;
    @memcpy(code[0..em.n], em.buf[0..em.n]);
    const l0 = bcache.Cache.lineIndex(pc) orelse return null;
    const last = pc +% @as(u32, @intCast(n)) * 4 - 1;
    const l1 = bcache.Cache.lineIndex(last) orelse return null;
    if (l1 < l0 or l1 - l0 > 1) return null;
    cache.markCodeLine(l0);
    var gen: [2]u32 = .{ cache.line_gen[l0], 0 };
    if (l1 != l0) {
        cache.markCodeLine(l1);
        gen[1] = cache.line_gen[l1];
    } else gen[1] = gen[0];
    e.* = .{ .pc = pc, .len = @intCast(n), .gen = gen, .code = @ptrCast(code) };
    return e;
}

pub inline fn run(entry: *const bcache.JitEntry, cpu: *Cpu) void {
    const f: JitFn = @ptrCast(@alignCast(entry.code.?));
    f(cpu);
}

test "jit encodes and runs a small ARM DP block" {
    if (comptime !supported) return;
    const a = std.testing.allocator;
    const cache = try a.create(bcache.Cache);
    defer a.destroy(cache);
    cache.* = .{};
    const cpu = try a.create(Cpu);
    defer a.destroy(cpu);
    cpu.* = .{};
    cpu.r[1] = 5;
    cpu.r[2] = 7;
    var iwram: [0x8000]u8 = undefined;
    {
        var i: usize = 0;
        while (i < 0x8000 / 4) : (i += 1) std.mem.writeInt(u32, iwram[i * 4 ..][0..4], 0xea000000, .little);
    }
    // ADD r0, r1, r2 (S=0)
    std.mem.writeInt(u32, iwram[0..][0..4], 0xe0810002, .little);
    // ADDS r3, r0, #1 (sets flags)
    std.mem.writeInt(u32, iwram[4..][0..4], 0xe2903001, .little);
    // MOVS r4, r3 (conditional? plain)
    std.mem.writeInt(u32, iwram[8..][0..4], 0xe1b04003, .little);
    const e = getBlock(cache, iwram[0..], 0x03000000) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u8, 3), e.len);
    run(e, cpu);
    try std.testing.expectEqual(@as(u32, 12), cpu.r[0]);
    try std.testing.expectEqual(@as(u32, 13), cpu.r[3]);
    try std.testing.expectEqual(@as(u32, 13), cpu.r[4]);
}

test "jit matches reference for random ARM DP instructions" {
    if (comptime !supported) return;
    const a = std.testing.allocator;
    const cache = try a.create(bcache.Cache);
    defer a.destroy(cache);
    cache.* = .{};
    const cpu_jit = try a.create(Cpu);
    defer a.destroy(cpu_jit);
    const cpu_ref = try a.create(Cpu);
    defer a.destroy(cpu_ref);
    var prng = std.Random.DefaultPrng.init(0x9e3779b97f4a7c15);
    const rnd = prng.random();
    var iwram: [0x8000]u8 = undefined;
    {
        var i: usize = 0;
        while (i < 0x8000 / 4) : (i += 1) std.mem.writeInt(u32, iwram[i * 4 ..][0..4], 0xea000000, .little);
    }
    var iter: usize = 0;
    while (iter < 20000) : (iter += 1) {
        const cond: u32 = rnd.intRangeAtMost(u32, 0, 15);
        const imm_form = rnd.boolean();
        const k: u32 = rnd.intRangeAtMost(u32, 0, 15);
        const set: u32 = rnd.intRangeAtMost(u32, 0, 1);
        const rn: u32 = rnd.intRangeAtMost(u32, 0, 15);
        const rd: u32 = rnd.intRangeAtMost(u32, 0, 14);
        var raw: u32 = (cond << 28) | (k << 21) | (set << 20) | (rn << 16) | (rd << 12);
        if (imm_form) {
            raw |= 1 << 25;
            raw |= rnd.intRangeAtMost(u32, 0, 15) << 8;
            raw |= rnd.intRangeAtMost(u32, 0, 255);
        } else {
            const rm: u32 = rnd.intRangeAtMost(u32, 0, 15);
            const kind: u32 = rnd.intRangeAtMost(u32, 0, 3);
            const amount: u32 = rnd.intRangeAtMost(u32, 0, 31);
            raw |= rm | (kind << 5) | (amount << 7);
        }
        if (!eligible(raw)) continue;
        std.mem.writeInt(u32, iwram[0..][0..4], raw, .little);
        cache.jit_entries[entryIdx(0x03000000)] = .{};
        const e = getBlock(cache, iwram[0..], 0x03000000) orelse {
            std.debug.panic("jit rejected {x}", .{raw});
        };
        try std.testing.expectEqual(@as(u8, 1), e.len);
        var seed: u32 = 0x12345678 ^ @as(u32, @intCast(iter));
        cpu_jit.* = .{};
        for (0..16) |ri| {
            seed = seed *% 1664525 +% 1013904223;
            cpu_jit.r[ri] = seed;
        }
        seed = seed *% 1664525 +% 1013904223;
        cpu_jit.cpsr = (seed & 0xf0000000) | (cpu_jit.cpsr & 0x0fffffff);
        const cpsr0 = cpu_jit.cpsr;
        cpu_ref.* = cpu_jit.*;
        run(e, cpu_jit);
        refDp(cpu_ref, raw, 0x03000000);
        for (0..16) |ri| {
            if (cpu_jit.r[ri] != cpu_ref.r[ri]) {
                std.debug.panic("reg {d} raw={x} cpsr0={x} jit={x} ref={x} jitcpsr={x} refcpsr={x}", .{ ri, raw, cpsr0, cpu_jit.r[ri], cpu_ref.r[ri], cpu_jit.cpsr, cpu_ref.cpsr });
            }
        }
        if (cpu_jit.cpsr != cpu_ref.cpsr) {
            std.debug.panic("cpsr raw={x} jit={x} ref={x}", .{ raw, cpu_jit.cpsr, cpu_ref.cpsr });
        }
    }
}

fn refDp(cpu: *Cpu, raw: u32, pc: u32) void {
    const cond: u4 = @truncate(raw >> 28);
    if (cond != 0xe and !Cpu.cond(cpu, cond)) return;
    const k: u4 = @truncate(raw >> 21);
    const set = raw & 0x100000 != 0;
    const group = (raw >> 25) & 7;
    const imm_form = group == 1;
    const rd: usize = (raw >> 12) & 15;
    const rn: usize = (raw >> 16) & 15;
    const logic = k < 2 or (k >= 8 and k <= 9) or k >= 12;
    const N: u32 = 1 << 31;
    const C: u32 = 1 << 29;
    const lhs = if (rn == 15) pc +% 8 else cpu.r[rn];
    var x: u32 = undefined;
    if (imm_form) {
        const rot: u32 = (raw >> 8) & 15;
        x = ror32(raw & 0xff, @truncate(rot * 2));
        if (set and logic and rot != 0) Cpu.flag(cpu, C, x & N != 0);
    } else {
        const rm: usize = raw & 15;
        const rm_value = if (rm == 15) pc +% 8 else cpu.r[rm];
        const kind: u2 = @truncate((raw >> 5) & 3);
        const amount: u32 = (raw >> 7) & 31;
        x = Cpu.shift(cpu, rm_value, kind, amount, false, set and logic);
    }
    const carry = cpu.cpsr & C != 0;
    const carry_value: u32 = @intFromBool(carry);
    const result: u32 = switch (k) {
        0, 8 => lhs & x,
        1, 9 => lhs ^ x,
        2, 10 => if (set) Cpu.add(cpu, lhs, ~x, true, true) else lhs -% x,
        3 => if (set) Cpu.add(cpu, x, ~lhs, true, true) else x -% lhs,
        4, 11 => if (set) Cpu.add(cpu, lhs, x, false, true) else lhs +% x,
        5 => if (set) Cpu.add(cpu, lhs, x, carry, true) else lhs +% x +% carry_value,
        6 => if (set) Cpu.add(cpu, lhs, ~x, carry, true) else lhs +% ~x +% carry_value,
        7 => if (set) Cpu.add(cpu, x, ~lhs, carry, true) else x +% ~lhs +% carry_value,
        12 => lhs | x,
        13 => x,
        14 => lhs & ~x,
        15 => ~x,
    };
    if (set and logic) _ = Cpu.nz(cpu, result);
    if (k < 8 or k >= 12) cpu.r[rd] = result;
}
