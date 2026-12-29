// SPDX-License-Identifier: MPL-2.0
//! Host x86-64 JIT for IWRAM ARM blocks: data processing, MUL/MLA and long
//! multiplies, single/halfword RAM transfers, direct Game Pak ROM loads, MRS/MSR
//! and B/BL. Unsupported or non-RAM forms bail before changing state so the
//! interpreter remains the reference implementation. Generated code lives in the
//! transient block cache's arena; fast.zig enables this path only when the
//! instruction trace is compiled out (ReleaseFast/ReleaseSmall) on Windows
//! x86-64, so Debug/ReleaseSafe keep the interpreter trace. Every memory access
//! checks its runtime cost against the caller's cycle budget (`Env.remaining`)
//! before committing.
const std = @import("std");
const builtin = @import("builtin");
const bcache = @import("block_cache.zig");
const Cpu = @import("../cpu/arm7tdmi.zig");

/// True when the host can execute the emitted x86-64 code (Windows x86-64).
pub const supported = builtin.cpu.arch == .x86_64 and builtin.os.tag == .windows;

/// Master switch for entering compiled blocks from the ARM fast lane.
pub const active = true;

const win = if (supported) struct {
    extern "kernel32" fn VirtualAlloc(lpAddress: ?*anyopaque, dwSize: usize, flAllocationType: u32, flProtect: u32) callconv(.winapi) ?*anyopaque;
    extern "kernel32" fn VirtualFree(lpAddress: ?*anyopaque, dwSize: usize, dwFreeType: u32) callconv(.winapi) i32;
} else struct {};

const pool_size = 16 * 1024 * 1024;

fn allocCode(cache: *bcache.Cache, len: usize) ?[*]u8 {
    if (comptime !supported) return null;
    if (cache.jit_disabled or len > pool_size) return null;
    if (cache.jit_pool == null) {
        const p = win.VirtualAlloc(null, pool_size, 0x3000, 0x40) orelse {
            cache.jit_disabled = true;
            return null;
        };
        cache.jit_pool = @ptrCast(@alignCast(p));
        cache.jit_pool_used = 0;
    }
    var aligned = (cache.jit_pool_used + 15) & ~@as(usize, 15);
    if (aligned + len > pool_size) {
        // Reclaim the arena and drop stale entries instead of disabling the
        // JIT for the rest of the cache's lifetime.
        cache.reclaimJitArena();
        aligned = 0;
    }
    const out = cache.jit_pool.? + aligned;
    cache.jit_pool_used = aligned + len;
    return out;
}

/// Releases the executable arena and drops cached code references.
pub fn releasePool(cache: *bcache.Cache) void {
    cache.reclaimJitArena();
    if (comptime supported) {
        if (cache.jit_pool) |p| {
            _ = win.VirtualFree(@ptrCast(p), 0, 0x8000);
            cache.jit_pool = null;
        }
    }
    cache.jit_pool_used = 0;
    cache.jit_disabled = false;
}

const max_ops = 48;
const max_code = 16384;

/// Per-call state shared with generated code. Field offsets are baked into the
/// code, so the layout is fixed here (all fields fit an 8-bit displacement).
pub const Env = struct {
    iwram: [*]u8,
    ewram: [*]u8,
    cache: *const bcache.Cache,
    rom: ?[*]const u8 = null,
    rom_len: u32 = 0,
    cycles: u32,
    pc: u32,
    ewram_wait: u32,
    stop: u32,
    branched: u32,
    branch_pc: u32,
    remaining: u32 = 0xffffffff,
};

comptime {
    if (@offsetOf(Env, "pc") > 127 or @offsetOf(Env, "branch_pc") > 127) @compileError("JIT Env layout");
}

const env_iwram: i32 = @intCast(@offsetOf(Env, "iwram"));
const env_ewram: i32 = @intCast(@offsetOf(Env, "ewram"));
const env_cache: i32 = @intCast(@offsetOf(Env, "cache"));
const env_rom: i32 = @intCast(@offsetOf(Env, "rom"));
const env_rom_len: i32 = @intCast(@offsetOf(Env, "rom_len"));
const env_cycles: i32 = @intCast(@offsetOf(Env, "cycles"));
const env_pc: i32 = @intCast(@offsetOf(Env, "pc"));
const env_ewram_wait: i32 = @intCast(@offsetOf(Env, "ewram_wait"));
const env_stop: i32 = @intCast(@offsetOf(Env, "stop"));
const env_branched: i32 = @intCast(@offsetOf(Env, "branched"));
const env_branch_pc: i32 = @intCast(@offsetOf(Env, "branch_pc"));
const env_remaining: i32 = @intCast(@offsetOf(Env, "remaining"));

// Persistent host registers: rdi = Cpu, rbx = Env, r13d = CPSR, r14d = cycles.
// The prologue saves all callee-saved registers so helpers may be called.
const cpu_reg: u8 = 7;
const env_reg: u8 = 3;
const psr_reg: u8 = 13;
const cyc_reg: u8 = 14;

const Emit = struct {
    buf: [max_code]u8 = undefined,
    n: usize = 0,
    overflow: bool = false,

    fn u8b(self: *Emit, v: u8) void {
        if (self.n >= self.buf.len) {
            self.overflow = true;
            return;
        }
        self.buf[self.n] = v;
        self.n += 1;
    }

    fn u32b(self: *Emit, v: u32) void {
        if (self.n + 4 > self.buf.len) {
            self.overflow = true;
            self.n = self.buf.len;
            return;
        }
        std.mem.writeInt(u32, self.buf[self.n..][0..4], v, .little);
        self.n += 4;
    }

    fn rex(self: *Emit, w: bool, r: u8, x: bool, b: u8) void {
        self.u8b(0x40 | (@as(u8, @intFromBool(w)) << 3) | ((r >> 3) << 2) | (@as(u8, @intFromBool(x)) << 1) | (b >> 3));
    }

    fn modrm(self: *Emit, mod: u2, reg: u8, rm: u8) void {
        self.u8b((@as(u8, mod) << 6) | ((reg & 7) << 3) | (rm & 7));
    }

    fn rmMem(self: *Emit, reg: u8, base: u8, disp: i32) void {
        if (disp >= -128 and disp <= 127) {
            self.modrm(1, reg, base);
            self.u8b(@bitCast(@as(i8, @intCast(disp))));
        } else {
            self.modrm(2, reg, base);
            self.u32b(@bitCast(disp));
        }
    }

    fn emitRex(self: *Emit, w: bool, reg: u8, base: u8) void {
        self.rex(w, reg, false, base);
    }

    fn pushReg(self: *Emit, r: u8) void {
        if (r >= 8) self.u8b(0x41);
        self.u8b(0x50 + (r & 7));
    }

    fn popReg(self: *Emit, r: u8) void {
        if (r >= 8) self.u8b(0x41);
        self.u8b(0x58 + (r & 7));
    }

    fn subRsp(self: *Emit, imm: u8) void {
        self.u8b(0x48);
        self.u8b(0x83);
        self.u8b(0xec);
        self.u8b(imm);
    }

    fn addRsp(self: *Emit, imm: u8) void {
        self.u8b(0x48);
        self.u8b(0x83);
        self.u8b(0xc4);
        self.u8b(imm);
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

    fn movRI64(self: *Emit, dst: u8, imm: u64) void {
        self.rex(true, 0, false, dst);
        self.u8b(0xb8 + (dst & 7));
        self.u32b(@truncate(imm));
        self.u32b(@truncate(imm >> 32));
    }

    fn movRM32(self: *Emit, dst: u8, base: u8, disp: i32) void {
        self.emitRex(false, dst, base);
        self.u8b(0x8b);
        self.rmMem(dst, base, disp);
    }

    fn movMR32(self: *Emit, base: u8, disp: i32, src: u8) void {
        self.emitRex(false, src, base);
        self.u8b(0x89);
        self.rmMem(src, base, disp);
    }

    fn movRM64(self: *Emit, dst: u8, base: u8, disp: i32) void {
        self.emitRex(true, dst, base);
        self.u8b(0x8b);
        self.rmMem(dst, base, disp);
    }

    fn movMIR32(self: *Emit, base: u8, disp: i32, imm: u32) void {
        self.emitRex(false, 0, base);
        self.u8b(0xc7);
        self.rmMem(0, base, disp);
        self.u32b(imm);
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

    fn shiftCL(self: *Emit, ext: u8, dst: u8) void {
        self.rex(false, 0, false, dst);
        self.u8b(0xd3);
        self.modrm(3, ext, dst);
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

    fn movzxRM8(self: *Emit, dst: u8, base: u8) void {
        self.emitRex(false, dst, base);
        self.u8b(0x0f);
        self.u8b(0xb6);
        self.modrm(0, dst, base);
    }

    fn movzxRM16(self: *Emit, dst: u8, base: u8) void {
        self.emitRex(false, dst, base);
        self.u8b(0x0f);
        self.u8b(0xb7);
        self.modrm(0, dst, base);
    }

    fn storeRM8(self: *Emit, base: u8, src: u8) void {
        if (src >= 4 or base >= 8) self.emitRex(false, src, base);
        self.u8b(0x88);
        self.modrm(0, src, base);
    }

    fn storeRM16(self: *Emit, base: u8, src: u8) void {
        self.u8b(0x66);
        if (src >= 8 or base >= 8) self.emitRex(false, src, base);
        self.u8b(0x89);
        self.modrm(0, src, base);
    }

    fn storeRM32(self: *Emit, base: u8, src: u8) void {
        self.emitRex(false, src, base);
        self.u8b(0x89);
        self.modrm(0, src, base);
    }

    fn addRR64(self: *Emit, dst: u8, src: u8) void {
        self.rex(true, src, false, dst);
        self.u8b(0x01);
        self.modrm(3, src, dst);
    }

    fn imulRR32(self: *Emit, dst: u8, src: u8) void {
        self.rex(false, dst, false, src);
        self.u8b(0x0f);
        self.u8b(0xaf);
        self.modrm(3, dst, src);
    }

    fn mulRM32(self: *Emit, reg: u8, signed: bool) void {
        self.rex(false, 0, false, reg);
        self.u8b(0xf7);
        self.modrm(3, if (signed) 5 else 4, reg);
    }

    fn callRAX(self: *Emit) void {
        self.u8b(0xff);
        self.u8b(0xd0);
    }

    fn jccPlaceholder(self: *Emit, cc: u8) usize {
        self.u8b(0x0f);
        self.u8b(0x80 + cc);
        const pos = self.n;
        self.u32b(0);
        return pos;
    }

    fn jmpPlaceholder(self: *Emit) usize {
        self.u8b(0xe9);
        const pos = self.n;
        self.u32b(0);
        return pos;
    }

    fn patch(self: *Emit, pos: usize) void {
        if (self.overflow or pos + 4 > self.n) return;
        const rel: u32 = @intCast(self.n - (pos + 4));
        std.mem.writeInt(u32, self.buf[pos..][0..4], rel, .little);
    }
};

const cpsr_off: i32 = @intCast(@offsetOf(Cpu, "cpsr"));
const r_off: i32 = @intCast(@offsetOf(Cpu, "r"));
comptime {
    if (cpsr_off > 127 or r_off != 0) @compileError("JIT Cpu layout");
}

inline fn roff(reg: u8) i32 {
    return r_off + @as(i32, reg) * 4;
}

/// Saves every callee-saved host register and binds the pinned register
/// convention shared by generated blocks.
fn emitPrologue(e: *Emit) void {
    inline for ([_]u8{ 3, 5, 7, 6, 12, 13, 14, 15 }) |r| e.pushReg(r);
    e.subRsp(40);
    e.movRR64(cpu_reg, 1);
    e.movRR64(env_reg, 2);
    e.movRR32(cyc_reg, 0);
    e.aluRR(0x31, cyc_reg, cyc_reg);
    e.movRM32(psr_reg, cpu_reg, cpsr_off);
    e.movMIR32(env_reg, env_stop, 0);
    e.movMIR32(env_reg, env_branched, 0);
}

/// Stores guest flags/cycles, restores the host stack and returns.
fn emitEpilogue(e: *Emit) void {
    e.movMR32(cpu_reg, cpsr_off, psr_reg);
    e.movMR32(env_reg, env_cycles, cyc_reg);
    e.addRsp(40);
    inline for ([_]u8{ 15, 14, 13, 12, 6, 7, 5, 3 }) |r| e.popReg(r);
    e.u8b(0xc3);
}

const CondSkip = struct {
    pos: [3]usize = undefined,
    n: u8 = 0,
};

fn addSkip(s: *CondSkip, pos: usize) void {
    s.pos[s.n] = pos;
    s.n += 1;
}

fn patchCondSkip(e: *Emit, s: CondSkip) void {
    for (s.pos[0..s.n]) |pos| e.patch(pos);
}

fn emitXorFlagTest(e: *Emit) void {
    e.movRR32(8, psr_reg);
    e.shiftImm(5, 8, 3);
    e.aluRR(0x31, 8, psr_reg);
    e.testRI(8, 0x10000000);
}

/// Emits a jump to the caller's skip target when `cond` is false, using host
/// flag branches directly instead of materializing a boolean.
fn emitCondSkip(e: *Emit, cond: u4) CondSkip {
    var s: CondSkip = .{};
    switch (cond) {
        0 => { // EQ
            e.btRI(psr_reg, 30);
            addSkip(&s, e.jccPlaceholder(3)); // jnc skip
        },
        1 => { // NE
            e.btRI(psr_reg, 30);
            addSkip(&s, e.jccPlaceholder(2)); // jc skip
        },
        2 => { // CS
            e.btRI(psr_reg, 29);
            addSkip(&s, e.jccPlaceholder(3));
        },
        3 => { // CC
            e.btRI(psr_reg, 29);
            addSkip(&s, e.jccPlaceholder(2));
        },
        4 => { // MI
            e.aluRR(0x85, psr_reg, psr_reg);
            addSkip(&s, e.jccPlaceholder(9)); // jns skip
        },
        5 => { // PL
            e.aluRR(0x85, psr_reg, psr_reg);
            addSkip(&s, e.jccPlaceholder(8)); // js skip
        },
        6 => { // VS
            e.btRI(psr_reg, 28);
            addSkip(&s, e.jccPlaceholder(3));
        },
        7 => { // VC
            e.btRI(psr_reg, 28);
            addSkip(&s, e.jccPlaceholder(2));
        },
        8 => { // HI: C && !Z
            e.btRI(psr_reg, 29);
            addSkip(&s, e.jccPlaceholder(3));
            e.btRI(psr_reg, 30);
            addSkip(&s, e.jccPlaceholder(2));
        },
        9 => { // LS: !C || Z
            e.btRI(psr_reg, 29);
            const ok1 = e.jccPlaceholder(3); // jnc ok
            e.btRI(psr_reg, 30);
            const ok2 = e.jccPlaceholder(2); // jc ok
            addSkip(&s, e.jmpPlaceholder());
            e.patch(ok1);
            e.patch(ok2);
        },
        10 => { // GE: !(N ^ V)
            emitXorFlagTest(e);
            addSkip(&s, e.jccPlaceholder(5)); // jnz skip
        },
        11 => { // LT: N ^ V
            emitXorFlagTest(e);
            addSkip(&s, e.jccPlaceholder(4)); // jz skip
        },
        12 => { // GT: !Z && !(N ^ V)
            e.btRI(psr_reg, 30);
            addSkip(&s, e.jccPlaceholder(2)); // jc skip
            emitXorFlagTest(e);
            addSkip(&s, e.jccPlaceholder(5)); // jnz skip
        },
        13 => { // LE: Z || (N ^ V)
            e.btRI(psr_reg, 30);
            const ok = e.jccPlaceholder(2); // jc ok
            emitXorFlagTest(e);
            addSkip(&s, e.jccPlaceholder(4)); // jz skip
            e.patch(ok);
        },
        15 => addSkip(&s, e.jmpPlaceholder()),
        14 => unreachable,
    }
    return s;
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
    var skip: CondSkip = .{};
    if (cond != 14) {
        skip = emitCondSkip(e, cond);
    }
    // lhs -> eax
    if (rn == 15) e.movRI32(0, pc +% 8) else e.movRM32(0, cpu_reg, roff(rn));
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
        if (rm == 15) e.movRI32(2, pc +% 8) else e.movRM32(2, cpu_reg, roff(rm));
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
                    e.movRR32(1, psr_reg);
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
            e.btRI(psr_reg, 29);
            e.aluRR(0x11, 0, 2); // ADC
        },
        6 => {
            e.movRR32(1, 2);
            e.not32(1);
            e.btRI(psr_reg, 29);
            e.aluRR(0x11, 0, 1);
        },
        7 => {
            e.movRR32(1, 0);
            e.movRR32(0, 2);
            e.not32(1);
            e.btRI(psr_reg, 29);
            e.aluRR(0x11, 0, 1);
        },
    }
    if (set) {
        if (logic) {
            const mask: u32 = if (carry_update) 0x1fffffff else 0x3fffffff;
            e.aluRI(4, psr_reg, mask);
            e.movRR32(9, 0);
            e.aluRI(4, 9, 0x80000000);
            e.aluRR(0x09, psr_reg, 9);
            e.aluRR(0x85, 0, 0); // test eax, eax
            e.setcc(4, 9);
            e.movzx8(9, 9);
            e.shiftImm(4, 9, 30);
            e.aluRR(0x09, psr_reg, 9);
            if (carry_update) {
                e.shiftImm(4, 8, 29);
                e.aluRR(0x09, psr_reg, 8);
            }
        } else {
            const sub_like = k == 2 or k == 3 or k == 10;
            e.setcc(if (sub_like) 3 else 2, 8); // C (SETAE for subtraction)
            e.setcc(0, 1); // V: seto cl
            e.setcc(8, 9); // N: sets r9b
            e.setcc(4, 2); // Z: setz dl
            e.aluRI(4, psr_reg, 0x0fffffff);
            e.movzx8(8, 8);
            e.shiftImm(4, 8, 29);
            e.aluRR(0x09, psr_reg, 8);
            e.movzx8(8, 1);
            e.shiftImm(4, 8, 28);
            e.aluRR(0x09, psr_reg, 8);
            e.movzx8(8, 9);
            e.shiftImm(4, 8, 31);
            e.aluRR(0x09, psr_reg, 8);
            e.movzx8(8, 2);
            e.shiftImm(4, 8, 30);
            e.aluRR(0x09, psr_reg, 8);
        }
    }
    if (k < 8 or k >= 12) e.movMR32(cpu_reg, roff(rd), 0);
    patchCondSkip(e, skip);
}

const MulInfo = struct {
    long: bool = false,
    signed: bool = false,
    accumulate: bool = false,
    set: bool = false,
    result: u8 = 0,
    low: u8 = 0,
    rs: u8 = 0,
    rm: u8 = 0,
};

const MemOff = enum { imm, shifted, reg };

const MemInfo = struct {
    load: bool = false,
    code: u3 = 0,
    rd: u8 = 0,
    rn: u8 = 0,
    pre: bool = false,
    up: bool = false,
    wb: bool = false,
    off: MemOff = .imm,
    imm: u32 = 0,
    rm: u8 = 0,
    skind: u2 = 0,
    samount: u32 = 0,
};

const MsrInfo = struct {
    imm: bool = false,
    value: u32 = 0,
    rm: u8 = 0,
    flags: bool = false,
    control: bool = false,
};

const BranchInfo = struct {
    link: bool = false,
    target: u32 = 0,
};

const Kind = enum { dp, mul, mem, mrs, msr, branch };

const Instr = struct {
    kind: Kind = .dp,
    mul: MulInfo = .{},
    mem: MemInfo = .{},
    msr: MsrInfo = .{},
    branch: BranchInfo = .{},
    rd: u8 = 0,
};

fn bit(x: u32, n: u5) bool {
    return x & (@as(u32, 1) << n) != 0;
}

inline fn sx24(x: u32) u32 {
    const v: i32 = @bitCast(x << 8);
    return @bitCast(v >> 8);
}

fn isDp(raw: u32) bool {
    const group = (raw >> 25) & 7;
    const imm_form = group == 1;
    if (!imm_form and !(group == 0 and raw & 0x10 == 0)) return false;
    const k: u4 = @truncate(raw >> 21);
    const set = raw & 0x100000 != 0;
    if (!set and k >= 8 and k <= 11) return false;
    return ((raw >> 12) & 15) != 15;
}

fn decodeInstr(raw: u32, pc: u32) ?Instr {
    const cond: u4 = @truncate(raw >> 28);
    const top_group = (raw >> 25) & 7;
    if (top_group == 5) {
        const link = bit(raw, 24);
        const target = pc +% 8 +% (sx24(raw) << 2);
        if ((target >> 24) != 3) return null;
        if (cond != 14 and cond != 15 and target == pc +% 4) return null;
        return .{ .kind = .branch, .branch = .{ .link = link, .target = target } };
    }
    if (isDp(raw)) return .{ .kind = .dp };
    const group = (raw >> 25) & 7;
    if (group == 0 and ((raw & 0x0f8000f0) == 0x00000090 or (raw & 0x0f8000f0) == 0x00800090)) {
        const long = (raw & 0x0f8000f0) == 0x00800090;
        const info = MulInfo{
            .long = long,
            .signed = long and bit(raw, 22),
            .accumulate = bit(raw, 21),
            .set = bit(raw, 20),
            .result = @intCast((raw >> 16) & 15),
            .low = @intCast((raw >> 12) & 15),
            .rs = @intCast((raw >> 8) & 15),
            .rm = @intCast(raw & 15),
        };
        if (long) {
            if (info.result == 15 or info.low == 15) return null;
        } else {
            if (info.result == 15) return null;
        }
        return .{ .kind = .mul, .mul = info };
    }
    if (group == 2 or group == 3) {
        if (!(group == 2 or !bit(raw, 4))) return null;
        const rd: u8 = @intCast((raw >> 12) & 15);
        const rn: u8 = @intCast((raw >> 16) & 15);
        const pre = bit(raw, 24);
        const up = bit(raw, 23);
        const load = bit(raw, 20);
        const wb = bit(raw, 21);
        if (rd == 15 or (rn == 15 and (wb or !pre))) return null;
        const b = bit(raw, 22);
        var info = MemInfo{
            .load = load,
            .rd = rd,
            .rn = rn,
            .pre = pre,
            .up = up,
            .code = if (load) (if (b) @as(u3, 6) else @as(u3, 4)) else (if (b) @as(u3, 2) else @as(u3, 0)),
        };
        info.wb = (wb or !pre) and !(load and rd == rn);
        if (group == 2) {
            info.off = .imm;
            info.imm = raw & 0xfff;
        } else {
            info.off = .shifted;
            info.rm = @intCast(raw & 15);
            info.skind = @truncate((raw >> 5) & 3);
            info.samount = (raw >> 7) & 31;
            if (info.skind == 3 and info.samount == 0) return null;
        }
        return .{ .kind = .mem, .mem = info };
    }
    if (group == 0 and (raw & 0x90) == 0x90) {
        const kind_bits = (raw >> 5) & 3;
        if (kind_bits == 0) return null;
        const rd: u8 = @intCast((raw >> 12) & 15);
        const rn: u8 = @intCast((raw >> 16) & 15);
        const pre = bit(raw, 24);
        const up = bit(raw, 23);
        const load = bit(raw, 20);
        const wb = bit(raw, 21);
        if (rd == 15 or (rn == 15 and (wb or !pre))) return null;
        const code: u3 = switch (kind_bits) {
            1 => if (load) 5 else 1,
            2 => if (load) 3 else 2,
            3 => if (load) 7 else 1,
            else => unreachable,
        };
        var info = MemInfo{
            .load = load,
            .rd = rd,
            .rn = rn,
            .pre = pre,
            .up = up,
            .code = code,
        };
        info.wb = (wb or !pre) and !(load and rd == rn);
        if (bit(raw, 22)) {
            info.off = .imm;
            info.imm = ((raw >> 4) & 0xf0) | (raw & 0xf);
        } else {
            info.off = .reg;
            info.rm = @intCast(raw & 15);
        }
        return .{ .kind = .mem, .mem = info };
    }
    if (group == 0 and (raw & 0x0fbf0fff) == 0x010f0000 and !bit(raw, 22)) {
        const rd: u8 = @intCast((raw >> 12) & 15);
        if (rd == 15) return null;
        return .{ .kind = .mrs, .rd = rd };
    }
    if (!bit(raw, 22)) {
        if (group == 0 and (raw & 0x0fb0fff0) == 0x0120f000) {
            return .{ .kind = .msr, .msr = .{ .rm = @intCast(raw & 15), .flags = bit(raw, 19), .control = bit(raw, 16) } };
        }
        if (group == 1 and (raw & 0x0fb0f000) == 0x0320f000) {
            const rot: u32 = (raw >> 8) & 15;
            return .{ .kind = .msr, .msr = .{ .imm = true, .value = ror32(raw & 0xff, @truncate(rot * 2)), .flags = bit(raw, 19), .control = bit(raw, 16) } };
        }
    }
    return null;
}

fn memWidth4(info: MemInfo) bool {
    return info.code == 0 or info.code == 4;
}

/// Game Pak timing and cartridge windows baked into direct ROM-load blocks.
/// Packed into a JIT cache key; zero (bit 31 clear) means ROM loads stay on
/// the interpreter fallback.
const RomTiming = struct {
    enabled: bool = false,
    first: [3]u8 = @splat(0),
    seq: [3]u8 = @splat(0),
    gpio: bool = false,
    agb: bool = false,
};

/// Packs Game Pak wait states and the GPIO/AgbPrint window flags into the
/// direct-ROM-load cache key; bit 31 is set so the key is never zero.
pub inline fn romConfig(first_wait: [3]u8, seq_wait: [3]u8, gpio: bool, agb: bool) u32 {
    return 0x80000000 |
        @as(u32, first_wait[0] & 0xf) |
        (@as(u32, first_wait[1] & 0xf) << 4) |
        (@as(u32, first_wait[2] & 0xf) << 8) |
        (@as(u32, seq_wait[0] & 0xf) << 12) |
        (@as(u32, seq_wait[1] & 0xf) << 16) |
        (@as(u32, seq_wait[2] & 0xf) << 20) |
        (@as(u32, @intFromBool(gpio)) << 24) |
        (@as(u32, @intFromBool(agb)) << 25);
}

fn decodeRomConfig(cfg: u32) RomTiming {
    return .{
        .enabled = cfg & 0x80000000 != 0,
        .first = .{ @truncate(cfg & 0xf), @truncate((cfg >> 4) & 0xf), @truncate((cfg >> 8) & 0xf) },
        .seq = .{ @truncate((cfg >> 12) & 0xf), @truncate((cfg >> 16) & 0xf), @truncate((cfg >> 20) & 0xf) },
        .gpio = cfg & (1 << 24) != 0,
        .agb = cfg & (1 << 25) != 0,
    };
}

/// Static cycle bound for instructions that are not budget-checked at run time.
/// Memory transfers only contribute their base cost here: the generated block
/// checks the actual region-dependent cost against `Env.remaining` before
/// committing the access, so the entry bound stays tight near a deadline.
fn maxCycles(ins: Instr) u32 {
    switch (ins.kind) {
        .dp => return 1,
        .mrs, .msr => return 1,
        .branch => return 3,
        .mul => {
            const m = ins.mul;
            if (m.long) return 6 + @as(u32, @intFromBool(m.accumulate));
            return 5 + @as(u32, @intFromBool(m.accumulate));
        },
        .mem => return if (ins.mem.load) 3 else 2,
    }
}

noinline fn jitCodeLineHit(cache: *const bcache.Cache, addr: u32, size: u32) callconv(.c) u32 {
    const hit = cache.lineHasCode(addr) or (size > 1 and cache.lineHasCode(addr +% size - 1));
    return @intFromBool(hit);
}

noinline fn jitMulCarry32(multiplicand: u32, multiplier: u32, accum: u32) callconv(.c) u32 {
    const carry = if (Cpu.mulFull(multiplier, true))
        Cpu.multiplyCarrySimple(multiplier)
    else
        Cpu.multiplyCarryLo(multiplicand, multiplier, accum);
    return @intFromBool(carry);
}

noinline fn jitMulCarryLongU(multiplicand: u32, multiplier: u32, acc_lo: u32, acc_hi: u32) callconv(.c) u32 {
    const carry = if (Cpu.mulFull(multiplier, false))
        Cpu.multiplyCarryHi(multiplicand, multiplier, acc_hi, false)
    else
        Cpu.multiplyCarryLo(multiplicand, multiplier, acc_lo);
    return @intFromBool(carry);
}

noinline fn jitMulCarryLongS(multiplicand: u32, multiplier: u32, acc_lo: u32, acc_hi: u32) callconv(.c) u32 {
    const carry = if (Cpu.mulFull(multiplier, true))
        Cpu.multiplyCarryHi(multiplicand, multiplier, acc_hi, true)
    else
        Cpu.multiplyCarryLo(multiplicand, multiplier, acc_lo);
    return @intFromBool(carry);
}

noinline fn jitMsrCpsr(cpu: *Cpu, raw: u32, operand: u32, cpsr: u32) callconv(.c) u32 {
    cpu.cpsr = cpsr;
    Cpu.writeStatus(cpu, raw, operand);
    return cpu.cpsr;
}

fn emitCall(e: *Emit, comptime func: anytype) void {
    e.movRI64(0, @intFromPtr(&func));
    e.callRAX();
}

fn emitBail(e: *Emit, pc_i: u32, jumps: *[max_ops * 2]usize, nj: *usize) void {
    e.movMIR32(env_reg, env_pc, pc_i);
    jumps[nj.*] = e.jmpPlaceholder();
    nj.* += 1;
}

fn emitMulCycles(e: *Emit, signed_arg: bool, long: bool, accumulate: bool) void {
    // Count the magnitude bands of the multiplier (in ebp) into r10d, then add
    // the base cycle plus the long/accumulate extras, mirroring mulCycles.
    e.movRR32(0, 5);
    if (signed_arg) {
        e.movRR32(2, 0);
        e.shiftImm(7, 2, 31);
        e.aluRR(0x31, 0, 2);
    }
    e.movRI32(10, 1);
    e.aluRI(7, 0, 0xff);
    e.setcc(7, 8);
    e.movzx8(8, 8);
    e.aluRR(0x01, 10, 8);
    e.aluRI(7, 0, 0xffff);
    e.setcc(7, 8);
    e.movzx8(8, 8);
    e.aluRR(0x01, 10, 8);
    e.aluRI(7, 0, 0xffffff);
    e.setcc(7, 8);
    e.movzx8(8, 8);
    e.aluRR(0x01, 10, 8);
    e.aluRI(0, 10, 1 + @as(u32, @intFromBool(long)) + @as(u32, @intFromBool(accumulate)));
}

fn emitMulInstr(e: *Emit, raw: u32, info: MulInfo, pc: u32) void {
    const cond: u4 = @truncate(raw >> 28);
    if (cond == 15) {
        e.aluRI(0, cyc_reg, 1);
        return;
    }
    var skip: CondSkip = .{};
    if (cond != 14) {
        skip = emitCondSkip(e, cond);
    }
    // bval -> r12d, rsval -> ebp
    if (info.rm == 15) e.movRI32(12, pc +% 8) else e.movRM32(12, cpu_reg, roff(info.rm));
    if (info.rs == 15) e.movRI32(5, pc +% 8) else e.movRM32(5, cpu_reg, roff(info.rs));
    if (!info.long) {
        if (info.accumulate) {
            if (info.low == 15) e.movRI32(6, pc +% 8) else e.movRM32(6, cpu_reg, roff(info.low));
        } else e.movRI32(6, 0);
        e.movRR32(0, 12);
        e.imulRR32(0, 5);
        if (info.accumulate) e.aluRR(0x01, 0, 6);
        if (info.set) {
            e.aluRR(0x85, 0, 0);
            e.setcc(8, 8);
            e.setcc(4, 9);
            e.movzx8(1, 8);
            e.shiftImm(4, 1, 31);
            e.movzx8(2, 9);
            e.shiftImm(4, 2, 30);
            e.aluRR(0x09, 1, 2);
            e.aluRI(4, psr_reg, 0x1fffffff);
            e.aluRR(0x09, psr_reg, 1);
        }
        e.movMR32(cpu_reg, roff(info.result), 0);
        if (info.set) {
            e.movRR32(1, 12);
            e.movRR32(2, 5);
            e.movRR32(8, 6);
            emitCall(e, jitMulCarry32);
            e.shiftImm(4, 0, 29);
            e.aluRR(0x09, psr_reg, 0);
        }
        emitMulCycles(e, true, false, info.accumulate);
    } else {
        if (info.accumulate) {
            e.movRM32(6, cpu_reg, roff(info.low));
            e.movRM32(15, cpu_reg, roff(info.result));
        } else {
            e.movRI32(6, 0);
            e.movRI32(15, 0);
        }
        e.movRR32(0, 12);
        e.mulRM32(5, info.signed);
        if (info.accumulate) {
            e.aluRR(0x01, 0, 6);
            e.aluRR(0x11, 2, 15);
        }
        if (info.set) {
            e.movRR32(1, 0);
            e.aluRR(0x09, 1, 2);
            e.aluRR(0x85, 1, 1);
            e.setcc(4, 8);
            e.aluRR(0x85, 2, 2);
            e.setcc(8, 9);
            e.movzx8(1, 8);
            e.shiftImm(4, 1, 30);
            e.movzx8(10, 9);
            e.shiftImm(4, 10, 31);
            e.aluRR(0x09, 1, 10);
            e.aluRI(4, psr_reg, 0x1fffffff);
            e.aluRR(0x09, psr_reg, 1);
        }
        e.movMR32(cpu_reg, roff(info.low), 0);
        e.movMR32(cpu_reg, roff(info.result), 2);
        if (info.set) {
            e.movRR32(1, 12);
            e.movRR32(2, 5);
            e.movRR32(8, 6);
            e.movRR32(9, 15);
            if (info.signed) emitCall(e, jitMulCarryLongS) else emitCall(e, jitMulCarryLongU);
            e.shiftImm(4, 0, 29);
            e.aluRR(0x09, psr_reg, 0);
        }
        emitMulCycles(e, info.signed, true, info.accumulate);
    }
    e.aluRR(0x01, cyc_reg, 10);
    if (cond != 14) {
        const done = e.jmpPlaceholder();
        patchCondSkip(e, skip);
        e.aluRI(0, cyc_reg, 1);
        e.patch(done);
    }
}

fn emitSignExtend(e: *Emit, reg: u8, bits: u8) void {
    e.shiftImm(4, reg, 32 - bits);
    e.shiftImm(7, reg, 32 - bits);
}

/// Bails before a memory transfer when its actual cost plus the static bound of
/// the remaining instructions would cross the caller's cycle budget.
fn emitBudgetCheck(e: *Emit, suffix: u32, pc: u32, jumps: *[max_ops * 2]usize, nj: *usize) void {
    e.movRR32(0, cyc_reg);
    e.aluRR(0x01, 0, 10);
    if (suffix != 0) e.aluRI(0, 0, suffix);
    e.movRM32(2, env_reg, env_remaining);
    e.aluRR(0x39, 0, 2);
    const fits = e.jccPlaceholder(6); // jbe: the rest of the block fits
    emitBail(e, pc, jumps, nj);
    e.patch(fits);
}

/// Emits the Game Pak ROM load path. Entry state: r12d = access address, r8/r9
/// and r10 free. On exit ebp (r5) holds the loaded value and r10d the access
/// cycles; out-of-range accesses bail before touching the destination register.
fn emitRomLoad(e: *Emit, info: MemInfo, pc: u32, rom: RomTiming, suffix: u32, jumps: *[max_ops * 2]usize, nj: *usize) void {
    // Aligned access address -> r8d, masked ROM offset -> r9d.
    e.movRR32(8, 12);
    const align_mask: u32 = switch (info.code) {
        4 => 0xfffffffc,
        5 => 0xfffffffe,
        else => 0xffffffff,
    };
    if (align_mask != 0xffffffff) e.aluRI(4, 8, align_mask);
    e.movRR32(9, 8);
    e.aluRI(4, 9, 0x01ffffff);
    // Bounds: off + width <= rom_len. The signed halfword form conservatively
    // reserves two bytes; its odd-address tail read then stays on the bus path.
    const width: u32 = switch (info.code) {
        4 => 4,
        5, 7 => 2,
        else => 1,
    };
    e.movRR32(0, 9);
    e.aluRI(0, 0, width);
    e.movRM32(2, env_reg, env_rom_len);
    e.aluRR(0x39, 0, 2);
    var ok = e.jccPlaceholder(6); // jbe: off + width <= rom_len
    emitBail(e, pc, jumps, nj);
    e.patch(ok);
    if (rom.gpio) {
        // The cartridge GPIO read window at 0x080000c4..0x080000c9 runs on the
        // bus, so direct loads inside it bail.
        e.movRR32(0, 8);
        e.aluRI(5, 0, 0x080000c4);
        e.aluRI(7, 0, 5);
        ok = e.jccPlaceholder(7); // ja: outside the window
        emitBail(e, pc, jumps, nj);
        e.patch(ok);
    }
    if (rom.agb) {
        // AgbPrint overlays the ROM tail by address low 24 bits; mirrored
        // addresses in the 0x0A/0x0C windows still read ordinary ROM.
        e.movRR32(0, 8);
        e.aluRI(4, 0, 0x00ffffff);
        e.aluRI(7, 0, 0x00fd0000);
        ok = e.jccPlaceholder(2); // jb: below the AgbPrint window
        emitBail(e, pc, jumps, nj);
        e.patch(ok);
    }
    // Cycle cost: first access + sequential wait for word loads + two clocks.
    const word = memWidth4(info);
    const costs = [3]u32{
        @as(u32, rom.first[0]) + 2 + (if (word) @as(u32, rom.seq[0]) else 0),
        @as(u32, rom.first[1]) + 2 + (if (word) @as(u32, rom.seq[1]) else 0),
        @as(u32, rom.first[2]) + 2 + (if (word) @as(u32, rom.seq[2]) else 0),
    };
    if (costs[0] == costs[1] and costs[1] == costs[2]) {
        e.movRI32(10, costs[0]);
    } else {
        // Bank = (Region - 8) >> 1; select the compile-time wait constants.
        e.movRR32(0, 12);
        e.shiftImm(5, 0, 24);
        e.aluRI(5, 0, 8);
        e.shiftImm(5, 0, 1);
        e.testRI(0, 1);
        const even_bank = e.jccPlaceholder(4); // jz: bank 0 or 2
        e.movRI32(10, costs[1]);
        const done = e.jmpPlaceholder();
        e.patch(even_bank);
        e.testRI(0, 2);
        const bank2 = e.jccPlaceholder(5); // jne: bank 2
        e.movRI32(10, costs[0]);
        const done0 = e.jmpPlaceholder();
        e.patch(bank2);
        e.movRI32(10, costs[2]);
        e.patch(done);
        e.patch(done0);
    }
    emitBudgetCheck(e, suffix, pc, jumps, nj);
    // Pointer: env.rom + off.
    e.movRM64(15, env_reg, env_rom);
    e.addRR64(15, 9);
    // Load per access width into ebp (5), with ARM's unaligned rotation.
    switch (info.code) {
        3, 6 => {
            e.movzxRM8(5, 15);
            if (info.code == 3) emitSignExtend(e, 5, 8);
        },
        4 => {
            e.movRM32(5, 15, 0);
            e.movRR32(1, 12);
            e.aluRI(4, 1, 3);
            e.shiftImm(4, 1, 3);
            e.shiftCL(1, 5);
        },
        5 => {
            e.movzxRM16(5, 15);
            e.movRR32(1, 12);
            e.aluRI(4, 1, 1);
            e.shiftImm(4, 1, 3);
            e.shiftCL(1, 5);
        },
        7 => {
            e.testRI(12, 1);
            const even = e.jccPlaceholder(4);
            e.movzxRM8(5, 15);
            emitSignExtend(e, 5, 8);
            const done2 = e.jmpPlaceholder();
            e.patch(even);
            e.movzxRM16(5, 15);
            emitSignExtend(e, 5, 16);
            e.patch(done2);
        },
        else => unreachable,
    }
    e.movMR32(cpu_reg, roff(info.rd), 5);
}

fn emitMemInstr(e: *Emit, raw: u32, info: MemInfo, pc: u32, rom: RomTiming, allow_rom: bool, suffix: u32, jumps: *[max_ops * 2]usize, nj: *usize) void {
    const cond: u4 = @truncate(raw >> 28);
    if (cond == 15) {
        e.aluRI(0, cyc_reg, 1);
        return;
    }
    var skip: CondSkip = .{};
    if (cond != 14) {
        skip = emitCondSkip(e, cond);
    }
    // base -> r8d
    if (info.rn == 15) e.movRI32(8, pc +% 8) else e.movRM32(8, cpu_reg, roff(info.rn));
    // offset -> r9d
    switch (info.off) {
        .imm => e.movRI32(9, info.imm),
        .reg => {
            if (info.rm == 15) e.movRI32(9, pc +% 8) else e.movRM32(9, cpu_reg, roff(info.rm));
        },
        .shifted => {
            if (info.rm == 15) e.movRI32(9, pc +% 8) else e.movRM32(9, cpu_reg, roff(info.rm));
            switch (info.skind) {
                0 => if (info.samount != 0) e.shiftImm(4, 9, @intCast(info.samount)),
                1 => if (info.samount == 0) e.movRI32(9, 0) else e.shiftImm(5, 9, @intCast(info.samount)),
                2 => if (info.samount == 0) e.shiftImm(7, 9, 31) else e.shiftImm(7, 9, @intCast(info.samount)),
                3 => e.shiftImm(1, 9, @intCast(info.samount)),
            }
        },
    }
    // dest -> esi, addr -> r12d
    e.movRR32(6, 8);
    e.aluRR(if (info.up) 0x01 else 0x29, 6, 9);
    e.movRR32(12, if (info.pre) 6 else 8);
    // Region dispatch: IWRAM (3) and EWRAM (2) stay in the JIT; loads may also
    // read the Game Pak ROM view directly while every other region bails.
    e.movRR32(0, 12);
    e.shiftImm(5, 0, 24);
    var rom_jump: usize = 0;
    var has_rom = false;
    var ok: usize = undefined;
    if (info.load and allow_rom and rom.enabled) {
        e.aluRI(5, 0, 2);
        e.aluRI(7, 0, 1);
        const ram = e.jccPlaceholder(6); // jbe ram: region 2..3
        e.aluRI(5, 0, 6);
        e.aluRI(7, 0, 4);
        const is_rom = e.jccPlaceholder(6); // jbe rom: region 8..12
        emitBail(e, pc, jumps, nj);
        e.patch(is_rom);
        emitRomLoad(e, info, pc, rom, suffix, jumps, nj);
        rom_jump = e.jmpPlaceholder();
        e.patch(ram);
        has_rom = true;
    } else {
        e.aluRI(5, 0, 2);
        e.aluRI(7, 0, 1);
        ok = e.jccPlaceholder(6); // jbe ok
        emitBail(e, pc, jumps, nj);
        e.patch(ok);
    }
    if (!info.load) {
        const sw: u32 = switch (info.code) {
            0 => 4,
            1 => 2,
            2 => 1,
            else => unreachable,
        };
        e.movRM64(1, env_reg, env_cache);
        e.movRR32(2, 12);
        e.movRI32(8, sw);
        emitCall(e, jitCodeLineHit);
        e.aluRR(0x85, 0, 0);
        ok = e.jccPlaceholder(4); // jz ok
        emitBail(e, pc, jumps, nj);
        e.patch(ok);
    }
    // region dispatch for pointer and cost
    e.movRR32(0, 12);
    e.shiftImm(5, 0, 24);
    e.aluRI(7, 0, 3);
    const to_ew = e.jccPlaceholder(5); // jne ewram
    e.movRM64(15, env_reg, env_iwram);
    e.movRR32(0, 12);
    const mask_iw: u32 = if (info.code == 0 or info.code == 4) 0x7ffc else if (info.code == 1 or info.code == 5) 0x7ffe else 0x7fff;
    e.aluRI(4, 0, mask_iw);
    e.addRR64(15, 0);
    e.movRI32(10, if (info.load) 3 else 2);
    const got_ptr = e.jmpPlaceholder();
    e.patch(to_ew);
    e.movRM64(15, env_reg, env_ewram);
    e.movRR32(0, 12);
    const mask_ew: u32 = if (info.code == 0 or info.code == 4) 0x3fffc else if (info.code == 1 or info.code == 5) 0x3fffe else 0x3ffff;
    e.aluRI(4, 0, mask_ew);
    e.addRR64(15, 0);
    e.movRM32(10, env_reg, env_ewram_wait);
    if (memWidth4(info)) {
        e.aluRR(0x01, 10, 10);
        e.aluRI(0, 10, (if (info.load) @as(u32, 4) else @as(u32, 3)));
    } else {
        e.aluRI(0, 10, if (info.load) 3 else 2);
    }
    e.patch(got_ptr);
    emitBudgetCheck(e, suffix, pc, jumps, nj);
    if (info.load) {
        switch (info.code) {
            3, 6 => {
                e.movzxRM8(5, 15);
                if (info.code == 3) emitSignExtend(e, 5, 8);
            },
            4 => {
                e.movRM32(5, 15, 0);
                e.movRR32(1, 12);
                e.aluRI(4, 1, 3);
                e.shiftImm(4, 1, 3);
                e.shiftCL(1, 5);
            },
            5 => {
                e.movzxRM16(5, 15);
                e.movRR32(1, 12);
                e.aluRI(4, 1, 1);
                e.shiftImm(4, 1, 3);
                e.shiftCL(1, 5);
            },
            7 => {
                e.testRI(12, 1);
                const even = e.jccPlaceholder(4); // jz even
                e.movzxRM8(5, 15);
                emitSignExtend(e, 5, 8);
                const done = e.jmpPlaceholder();
                e.patch(even);
                e.movzxRM16(5, 15);
                emitSignExtend(e, 5, 16);
                e.patch(done);
            },
            else => unreachable,
        }
        e.movMR32(cpu_reg, roff(info.rd), 5);
    } else {
        e.movRM32(5, cpu_reg, roff(info.rd));
        switch (info.code) {
            0 => e.storeRM32(15, 5),
            1 => e.storeRM16(15, 5),
            2 => e.storeRM8(15, 5),
            else => unreachable,
        }
    }
    if (has_rom) e.patch(rom_jump);
    e.aluRR(0x01, cyc_reg, 10);
    if (info.wb) e.movMR32(cpu_reg, roff(info.rn), 6);
    if (cond != 14) {
        const done = e.jmpPlaceholder();
        patchCondSkip(e, skip);
        e.aluRI(0, cyc_reg, 1);
        e.patch(done);
    }
}

const JitFn = *const fn (*Cpu, *Env) callconv(.c) void;

fn emitBranch(e: *Emit, raw: u32, info: BranchInfo, pc: u32, jumps: *[max_ops * 2]usize, nj: *usize) void {
    const cond: u4 = @truncate(raw >> 28);
    if (cond == 15) {
        e.aluRI(0, cyc_reg, 1);
        return;
    }
    var not_taken: CondSkip = .{};
    if (cond != 14) {
        not_taken = emitCondSkip(e, cond);
    }
    if (info.link) e.movMIR32(cpu_reg, roff(14), pc +% 4);
    e.aluRI(0, cyc_reg, 3);
    e.movMIR32(env_reg, env_pc, info.target);
    e.movMIR32(env_reg, env_branched, 1);
    e.movMIR32(env_reg, env_branch_pc, pc);
    jumps[nj.*] = e.jmpPlaceholder();
    nj.* += 1;
    if (cond != 14) {
        patchCondSkip(e, not_taken);
        e.aluRI(0, cyc_reg, 1);
    }
}

fn emitMrs(e: *Emit, raw: u32, rd: u8) void {
    const cond: u4 = @truncate(raw >> 28);
    if (cond == 15) {
        e.aluRI(0, cyc_reg, 1);
        return;
    }
    var skip: CondSkip = .{};
    if (cond != 14) {
        skip = emitCondSkip(e, cond);
    }
    e.movMR32(cpu_reg, roff(rd), psr_reg);
    patchCondSkip(e, skip);
    e.aluRI(0, cyc_reg, 1);
}

fn emitMsr(e: *Emit, raw: u32, info: MsrInfo, pc: u32, jumps: *[max_ops * 2]usize, nj: *usize) void {
    const cond: u4 = @truncate(raw >> 28);
    if (cond == 15) {
        e.aluRI(0, cyc_reg, 1);
        return;
    }
    var skip: CondSkip = .{};
    if (cond != 14) {
        skip = emitCondSkip(e, cond);
    }
    if (info.imm) {
        e.movRI32(8, info.value);
    } else if (info.rm == 15) {
        e.movRI32(8, pc +% 8);
    } else {
        e.movRM32(8, cpu_reg, roff(info.rm));
    }
    if (info.control) {
        e.movRR64(1, cpu_reg);
        e.movRI32(2, raw);
        e.movRR32(9, psr_reg);
        emitCall(e, jitMsrCpsr);
        e.movRR32(1, 0);
        e.aluRR(0x31, 1, psr_reg);
        e.testRI(1, 0xff);
        const cont = e.jccPlaceholder(4);
        e.movRR32(psr_reg, 0);
        e.aluRI(0, cyc_reg, 1);
        e.movMIR32(env_reg, env_pc, pc +% 4);
        e.movMIR32(env_reg, env_stop, 1);
        jumps[nj.*] = e.jmpPlaceholder();
        nj.* += 1;
        e.patch(cont);
        e.movRR32(psr_reg, 0);
    } else if (info.flags) {
        e.movRR32(1, 8);
        e.aluRI(4, 1, 0xf0000000);
        e.aluRI(4, psr_reg, 0x0fffffff);
        e.aluRR(0x09, psr_reg, 1);
    }
    e.aluRI(0, cyc_reg, 1);
    if (cond != 14) {
        const done = e.jmpPlaceholder();
        patchCondSkip(e, skip);
        e.aluRI(0, cyc_reg, 1);
        e.patch(done);
    }
}

inline fn readRaw(iwram: []const u8, pc: u32) u32 {
    return std.mem.readInt(u32, iwram[(pc & 0x7ffc)..][0..4], .little);
}

inline fn fresh(cache: *const bcache.Cache, e: *const bcache.JitEntry) bool {
    if (cache.code_epoch == e.code_epoch) return true;
    const base_line = bcache.wram_lines + ((e.pc & 0x7fff) >> 6);
    var lines: u32 = (@as(u32, e.pc & 63) + @as(u32, e.len) * 4 + 63) >> 6;
    if (lines == 0) lines = 1;
    if (cache.line_gen[base_line] != e.gen[0]) return false;
    if (lines >= 2 and cache.line_gen[base_line + 1] != e.gen[1]) return false;
    if (lines >= 3 and cache.line_gen[base_line + 2] != e.gen[2]) return false;
    if (lines >= 4 and cache.line_gen[base_line + 3] != e.gen[3]) return false;
    return true;
}

inline fn entryIdx(pc: u32) usize {
    return @intCast(((pc *% 0x9e3779b1) >> 20) & (bcache.jit_entry_count - 1));
}

const Scratch = struct {
    em: Emit = undefined,
    instrs: [max_ops]Instr = undefined,
    raws: [max_ops]u32 = undefined,
    jumps: [max_ops * 2]usize = undefined,
};

threadlocal var scratch: Scratch = undefined;

/// Returns a compiled block for `pc`, compiling and caching it on a miss. The
/// caller guarantees `pc` is in IWRAM in the canonical steady state (prefetch
/// enabled, no credit, empty fetch queue) and has checked the cycle budget.
pub inline fn getBlock(cache: *bcache.Cache, iwram: []const u8, pc: u32, ewram_wait: u8, rom_cfg: u32) ?*const bcache.JitEntry {
    if (comptime !supported) return null;
    const idx = entryIdx(pc);
    const e = &cache.jit_entries[idx];
    if (e.pc == pc and e.ewram_wait == ewram_wait and e.rom_cfg == rom_cfg and fresh(cache, e)) {
        return if (e.len != 0) e else null;
    }
    return compileBlock(cache, iwram, pc, ewram_wait, rom_cfg);
}

noinline fn compileBlock(cache: *bcache.Cache, iwram: []const u8, pc: u32, ewram_wait: u8, rom_cfg: u32) ?*const bcache.JitEntry {
    const rom = decodeRomConfig(rom_cfg);
    const e = &cache.jit_entries[entryIdx(pc)];
    const instrs = &scratch.instrs;
    const raws = &scratch.raws;
    const l0 = bcache.Cache.lineIndex(pc) orelse return null;
    var n: usize = 0;
    while (n < max_ops) : (n += 1) {
        const p = pc +% @as(u32, @intCast(n * 4));
        if ((p >> 24) != 3) break;
        if ((p & 0x1ffff) >= 0x1fff8) break;
        const raw = readRaw(iwram, p);
        const ins = decodeInstr(raw, p) orelse break;
        raws[n] = raw;
        instrs[n] = ins;
        if (ins.kind == .branch and @as(u4, @truncate(raw >> 28)) == 14) {
            n += 1;
            break;
        }
    }
    // Static bound of every instruction after i, used by the runtime budget
    // checks that sit in front of each memory transfer.
    var suffix: [max_ops]u32 = undefined;
    var max_cyc: u32 = 0;
    {
        var i: usize = n;
        while (i > 0) {
            i -= 1;
            suffix[i] = max_cyc;
            max_cyc += maxCycles(instrs[i]);
        }
    }
    if (n == 0) {
        // Remember that this PC has no compilable instruction until its code
        // line is written again.
        cache.markCodeLine(l0);
        var gen: [bcache.jit_max_lines]u32 = @splat(0);
        gen[0] = cache.line_gen[l0];
        e.* = .{ .pc = pc, .len = 0, .ewram_wait = ewram_wait, .rom_cfg = rom_cfg, .code_epoch = cache.code_epoch, .gen = gen, .code = null };
        return null;
    }
    const last_pc = pc +% @as(u32, @intCast(n)) * 4 -% 1;
    const l1 = bcache.Cache.lineIndex(last_pc) orelse return null;
    if (l1 < l0 or l1 - l0 >= bcache.jit_max_lines) return null;
    const em = &scratch.em;
    em.n = 0;
    em.overflow = false;
    emitPrologue(em);
    const jumps = &scratch.jumps;
    var nj: usize = 0;
    for (raws[0..n], instrs[0..n], 0..) |raw, ins, i| {
        const pc_i = pc +% @as(u32, @intCast(i * 4));
        switch (ins.kind) {
            .dp => {
                emitDp(em, raw, pc_i);
                em.aluRI(0, cyc_reg, 1);
            },
            .mul => emitMulInstr(em, raw, ins.mul, pc_i),
            .mem => emitMemInstr(em, raw, ins.mem, pc_i, rom, i + 1 < n, suffix[i], jumps, &nj),
            .mrs => emitMrs(em, raw, ins.rd),
            .msr => emitMsr(em, raw, ins.msr, pc_i, jumps, &nj),
            .branch => emitBranch(em, raw, ins.branch, pc_i, jumps, &nj),
        }
    }
    em.movMIR32(env_reg, env_pc, pc +% @as(u32, @intCast(n)) * 4);
    for (jumps[0..nj]) |pos| em.patch(pos);
    emitEpilogue(em);
    if (em.overflow) return null;
    const code = allocCode(cache, em.n) orelse return null;
    @memcpy(code[0..em.n], em.buf[0..em.n]);
    var gen: [bcache.jit_max_lines]u32 = @splat(0);
    var li = l0;
    while (li <= l1) : (li += 1) {
        cache.markCodeLine(li);
        gen[li - l0] = cache.line_gen[li];
    }
    e.* = .{
        .pc = pc,
        .len = @intCast(n),
        .ewram_wait = ewram_wait,
        .rom_cfg = rom_cfg,
        .code_epoch = cache.code_epoch,
        .max_cycles = @intCast(@min(max_cyc, 0xffff)),
        .gen = gen,
        .code = @ptrCast(code),
    };
    return e;
}

/// Calls one compiled block with the shared `Env`; the block reports cycles,
/// the next PC, branch and stop state back through `env`.
pub inline fn run(entry: *const bcache.JitEntry, cpu: *Cpu, env: *Env) void {
    const f: JitFn = @ptrCast(@alignCast(entry.code.?));
    f(cpu, env);
}

test "jit encodes and runs a small ARM DP block" {
    if (comptime !supported) return;
    const a = std.testing.allocator;
    const cache = try a.create(bcache.Cache);
    cache.* = .{};
    defer {
        releasePool(cache);
        a.destroy(cache);
    }
    const cpu = try a.create(Cpu);
    defer a.destroy(cpu);
    cpu.* = .{};
    cpu.r[1] = 5;
    cpu.r[2] = 7;
    var iwram: [0x8000]u8 = undefined;
    var ewram: [0x40000]u8 = undefined;
    {
        var i: usize = 0;
        while (i < 0x8000 / 4) : (i += 1) std.mem.writeInt(u32, iwram[i * 4 ..][0..4], 0xef000000, .little);
    }
    // ADD r0, r1, r2 (S=0)
    std.mem.writeInt(u32, iwram[0..][0..4], 0xe0810002, .little);
    // ADDS r3, r0, #1 (sets flags)
    std.mem.writeInt(u32, iwram[4..][0..4], 0xe2903001, .little);
    // MOVS r4, r3
    std.mem.writeInt(u32, iwram[8..][0..4], 0xe1b04003, .little);
    const e = getBlock(cache, iwram[0..], 0x03000000, 2, 0) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u8, 3), e.len);
    var env = Env{ .iwram = iwram[0..].ptr, .ewram = ewram[0..].ptr, .cache = cache, .cycles = 0, .pc = 0x03000000, .ewram_wait = 2, .stop = 0, .branched = 0, .branch_pc = 0 };
    run(e, cpu, &env);
    try std.testing.expectEqual(@as(u32, 12), cpu.r[0]);
    try std.testing.expectEqual(@as(u32, 13), cpu.r[3]);
    try std.testing.expectEqual(@as(u32, 13), cpu.r[4]);
    try std.testing.expectEqual(@as(u32, 3), env.cycles);
    try std.testing.expectEqual(@as(u32, 0x0300000c), env.pc);
}

test "jit rom load path values and cycles" {
    if (comptime !supported) return;
    const a = std.testing.allocator;
    const cache = try a.create(bcache.Cache);
    cache.* = .{};
    defer {
        releasePool(cache);
        a.destroy(cache);
    }
    const cpu = try a.create(Cpu);
    defer a.destroy(cpu);
    cpu.* = .{};
    var iwram: [0x8000]u8 = undefined;
    var ewram: [0x40000]u8 = undefined;
    @memset(&iwram, 0);
    @memset(&ewram, 0);
    var rom: [0x1000]u8 = undefined;
    for (&rom, 0..) |*b, i| b.* = @truncate(i * 7 + 3);
    // LDR r0, [r1]; ADD r2, r2, #1; then an undecodable word ends the block.
    std.mem.writeInt(u32, iwram[0..][0..4], 0xe5910000, .little);
    std.mem.writeInt(u32, iwram[4..][0..4], 0xe2822001, .little);
    std.mem.writeInt(u32, iwram[8..][0..4], 0xef000000, .little);
    const cfg = romConfig(.{ 4, 5, 9 }, .{ 2, 2, 9 }, false, false);
    const e = getBlock(cache, iwram[0..], 0x03000000, 2, cfg) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u8, 2), e.len);
    // ROM word load at bank 1: first 5 + seq 2 + 2 = 9, ADD 1 -> 10 cycles.
    cpu.r[1] = 0x0a000014;
    cpu.r[2] = 7;
    var env = Env{ .iwram = iwram[0..].ptr, .ewram = ewram[0..].ptr, .cache = cache, .rom = rom[0..].ptr, .rom_len = rom.len, .cycles = 0, .pc = 0x03000000, .ewram_wait = 2, .stop = 0, .branched = 0, .branch_pc = 0 };
    run(e, cpu, &env);
    try std.testing.expectEqual(std.mem.readInt(u32, rom[0x14..][0..4], .little), cpu.r[0]);
    try std.testing.expectEqual(@as(u32, 8), cpu.r[2]);
    try std.testing.expectEqual(@as(u32, 10), env.cycles);
    // An IWRAM load stays on the RAM path.
    cpu.r[1] = 0x03001000;
    var env2 = Env{ .iwram = iwram[0..].ptr, .ewram = ewram[0..].ptr, .cache = cache, .rom = rom[0..].ptr, .rom_len = rom.len, .cycles = 0, .pc = 0x03000000, .ewram_wait = 2, .stop = 0, .branched = 0, .branch_pc = 0 };
    run(e, cpu, &env2);
    try std.testing.expectEqual(@as(u32, 4), env2.cycles);
}

fn refMul(cpu: *Cpu, info: MulInfo, pc: u32) u32 {
    const N: u32 = 1 << 31;
    const Z: u32 = 1 << 30;
    const C: u32 = 1 << 29;
    const bval: u32 = if (info.rm == 15) pc +% 8 else cpu.r[info.rm];
    const rsval: u32 = if (info.rs == 15) pc +% 8 else cpu.r[info.rs];
    if (!info.long) {
        const acc: u32 = if (info.accumulate) (if (info.low == 15) pc +% 8 else cpu.r[info.low]) else 0;
        const x = bval *% rsval +% acc;
        if (info.set) {
            _ = Cpu.nz(cpu, x);
            const carry = if (Cpu.mulFull(rsval, true)) Cpu.multiplyCarrySimple(rsval) else Cpu.multiplyCarryLo(bval, rsval, acc);
            Cpu.flag(cpu, C, carry);
        }
        if (info.result != 15) cpu.r[info.result] = x;
        return Cpu.mulCycles(rsval, true, false, info.accumulate);
    }
    const acc_lo: u32 = if (info.accumulate) (if (info.low == 15) pc +% 8 else cpu.r[info.low]) else 0;
    const acc_hi: u32 = if (info.accumulate) (if (info.result == 15) pc +% 8 else cpu.r[info.result]) else 0;
    var x: u64 = if (info.signed)
        @bitCast(@as(i64, @as(i32, @bitCast(bval))) * @as(i32, @bitCast(rsval)))
    else
        @as(u64, bval) * rsval;
    if (info.accumulate) x +%= (@as(u64, acc_hi) << 32) | acc_lo;
    if (info.set) {
        Cpu.flag(cpu, N, x >> 63 != 0);
        Cpu.flag(cpu, Z, x == 0);
        const carry = if (Cpu.mulFull(rsval, info.signed))
            Cpu.multiplyCarryHi(bval, rsval, acc_hi, info.signed)
        else
            Cpu.multiplyCarryLo(bval, rsval, acc_lo);
        Cpu.flag(cpu, C, carry);
    }
    if (info.low != 15) cpu.r[info.low] = @truncate(x);
    if (info.result != 15) cpu.r[info.result] = @truncate(x >> 32);
    return Cpu.mulCycles(rsval, info.signed, true, info.accumulate);
}

fn sx(comptime width: comptime_int, x: u32) u32 {
    const v: i32 = @bitCast(x << (32 - width));
    return @bitCast(v >> (32 - width));
}

const MemResult = struct {
    cycles: u32,
    pc: u32,
};

fn refMem(cpu: *Cpu, iwram: []u8, ewram: []u8, cache: *const bcache.Cache, info: MemInfo, pc: u32, ewram_wait: u32) MemResult {
    const base: u32 = if (info.rn == 15) pc +% 8 else cpu.r[info.rn];
    const offset: u32 = switch (info.off) {
        .imm => info.imm,
        .reg => if (info.rm == 15) pc +% 8 else cpu.r[info.rm],
        .shifted => blk: {
            const rm_value = if (info.rm == 15) pc +% 8 else cpu.r[info.rm];
            break :blk Cpu.shift(cpu, rm_value, info.skind, info.samount, false, false);
        },
    };
    const dest = if (info.up) base +% offset else base -% offset;
    const addr = if (info.pre) dest else base;
    const region = addr >> 24;
    if (region != 2 and region != 3) return .{ .cycles = 0, .pc = pc };
    if (!info.load) {
        const sw: u32 = switch (info.code) {
            0 => 4,
            1 => 2,
            2 => 1,
            else => unreachable,
        };
        if (cache.lineHasCode(addr) or (sw > 1 and cache.lineHasCode(addr +% sw - 1))) return .{ .cycles = 0, .pc = pc };
    }
    const w4 = info.code == 0 or info.code == 4;
    const cycles: u32 = (if (info.load) @as(u32, 3) else 2) + (if (region == 2) (if (w4) 2 * ewram_wait + 1 else ewram_wait) else 0);
    const mem: []u8 = if (region == 2) ewram else iwram;
    const base_mask: u32 = if (region == 2) 0x3ffff else 0x7fff;
    if (info.load) {
        const width: u32 = switch (info.code) {
            3, 6 => 1,
            4 => 4,
            5 => 2,
            7 => if (addr & 1 != 0) 1 else 2,
            else => unreachable,
        };
        const a = (addr & ~(width - 1)) & base_mask;
        const v: u32 = switch (width) {
            1 => mem[a],
            2 => std.mem.readInt(u16, mem[a..][0..2], .little),
            4 => std.mem.readInt(u32, mem[a..][0..4], .little),
            else => unreachable,
        };
        const loaded: u32 = switch (info.code) {
            3 => sx(8, v),
            4 => ror32(v, @truncate(addr << 3)),
            5 => ror32(v, @truncate((addr & 1) << 3)),
            6 => v,
            7 => if (addr & 1 != 0) sx(8, v) else sx(16, v),
            else => unreachable,
        };
        cpu.r[info.rd] = loaded;
    } else {
        const value = cpu.r[info.rd];
        const width: u32 = switch (info.code) {
            0 => 4,
            1 => 2,
            2 => 1,
            else => unreachable,
        };
        const a = (addr & ~(width - 1)) & base_mask;
        switch (width) {
            1 => mem[a] = @truncate(value),
            2 => std.mem.writeInt(u16, mem[a..][0..2], @truncate(value), .little),
            4 => std.mem.writeInt(u32, mem[a..][0..4], value, .little),
            else => unreachable,
        }
    }
    if (info.wb) cpu.r[info.rn] = dest;
    return .{ .cycles = cycles, .pc = pc +% 4 };
}

test "jit matches reference for random ARM DP instructions" {
    if (comptime !supported) return;
    const a = std.testing.allocator;
    const cache = try a.create(bcache.Cache);
    cache.* = .{};
    defer {
        releasePool(cache);
        a.destroy(cache);
    }
    const cpu_jit = try a.create(Cpu);
    defer a.destroy(cpu_jit);
    const cpu_ref = try a.create(Cpu);
    defer a.destroy(cpu_ref);
    var prng = std.Random.DefaultPrng.init(0x9e3779b97f4a7c15);
    const rnd = prng.random();
    var iwram: [0x8000]u8 = undefined;
    var ewram: [0x40000]u8 = undefined;
    {
        var i: usize = 0;
        while (i < 0x8000 / 4) : (i += 1) std.mem.writeInt(u32, iwram[i * 4 ..][0..4], 0xef000000, .little);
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
        if (!isDp(raw)) continue;
        std.mem.writeInt(u32, iwram[0..][0..4], raw, .little);
        cache.jit_entries[entryIdx(0x03000000)] = .{};
        const e = getBlock(cache, iwram[0..], 0x03000000, 2, 0) orelse {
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
        var env = Env{ .iwram = iwram[0..].ptr, .ewram = ewram[0..].ptr, .cache = cache, .cycles = 0, .pc = 0x03000000, .ewram_wait = 2, .stop = 0, .branched = 0, .branch_pc = 0 };
        run(e, cpu_jit, &env);
        const cond4: u4 = @truncate(raw >> 28);
        if (cond4 == 0xe or Cpu.cond(cpu_ref, cond4)) refDp(cpu_ref, raw, 0x03000000);
        for (0..16) |ri| {
            if (cpu_jit.r[ri] != cpu_ref.r[ri]) {
                std.debug.panic("reg {d} raw={x} cpsr0={x} jit={x} ref={x} jitcpsr={x} refcpsr={x}", .{ ri, raw, cpsr0, cpu_jit.r[ri], cpu_ref.r[ri], cpu_jit.cpsr, cpu_ref.cpsr });
            }
        }
        if (cpu_jit.cpsr != cpu_ref.cpsr) {
            std.debug.panic("cpsr raw={x} jit={x} ref={x}", .{ raw, cpu_jit.cpsr, cpu_ref.cpsr });
        }
        try std.testing.expectEqual(@as(u32, 1), env.cycles);
        try std.testing.expectEqual(@as(u32, 0x03000004), env.pc);
    }
}

test "jit msr control matches reference writeStatus" {
    if (comptime !supported) return;
    const a = std.testing.allocator;
    const cache = try a.create(bcache.Cache);
    cache.* = .{};
    defer {
        releasePool(cache);
        a.destroy(cache);
    }
    const cpu_jit = try a.create(Cpu);
    defer a.destroy(cpu_jit);
    const cpu_ref = try a.create(Cpu);
    defer a.destroy(cpu_ref);
    var iwram: [0x8000]u8 = undefined;
    var ewram: [0x40000]u8 = undefined;
    @memset(&iwram, 0);
    const raw: u32 = 0xe121f000; // msr cpsr_c, r0
    std.mem.writeInt(u32, iwram[0..][0..4], raw, .little);
    std.mem.writeInt(u32, iwram[4..][0..4], 0xef000000, .little);
    const e = getBlock(cache, iwram[0..], 0x03000000, 2, 0) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u8, 1), e.len);
    const starts = [_]u32{ 0x1f, 0x10, 0x13, 0x92 };
    const operands = [_]u32{ 0x1f, 0x9f, 0x12, 0x13, 0xd3, 0x10 };
    for (starts) |start_cpsr| {
        for (operands) |operand| {
            cpu_jit.* = .{};
            cpu_jit.cpsr = start_cpsr;
            cpu_jit.r[0] = operand;
            for (0..16) |ri| cpu_jit.r[ri] = 0x1000 +% @as(u32, @intCast(ri)) * 0x111;
            cpu_jit.r[0] = operand;
            cpu_ref.* = cpu_jit.*;
            var env = Env{ .iwram = iwram[0..].ptr, .ewram = ewram[0..].ptr, .cache = cache, .cycles = 0, .pc = 0x03000000, .ewram_wait = 2, .stop = 0, .branched = 0, .branch_pc = 0 };
            run(e, cpu_jit, &env);
            const before = cpu_ref.cpsr;
            Cpu.writeStatus(cpu_ref, raw, operand);
            const expect_stop: u32 = @intFromBool((cpu_ref.cpsr ^ before) & 0xff != 0);
            if (!std.mem.eql(u32, &cpu_jit.r, &cpu_ref.r)) std.debug.panic("msr regs start={x} op={x}", .{ start_cpsr, operand });
            if (cpu_jit.cpsr != cpu_ref.cpsr) std.debug.panic("msr cpsr start={x} op={x} jit={x} ref={x}", .{ start_cpsr, operand, cpu_jit.cpsr, cpu_ref.cpsr });
            if (!std.mem.eql(u32, &cpu_jit.saved, &cpu_ref.saved)) std.debug.panic("msr spsr start={x} op={x}", .{ start_cpsr, operand });
            if (cpu_jit.irq_unmasked != cpu_ref.irq_unmasked) std.debug.panic("msr irq start={x} op={x}", .{ start_cpsr, operand });
            try std.testing.expectEqual(expect_stop, env.stop);
            try std.testing.expectEqual(@as(u32, 0x03000004), env.pc);
            try std.testing.expectEqual(@as(u32, 1), env.cycles);
        }
    }
}

test "jit condition codes match the reference truth table" {
    if (comptime !supported) return;
    const a = std.testing.allocator;
    const cache = try a.create(bcache.Cache);
    cache.* = .{};
    defer {
        releasePool(cache);
        a.destroy(cache);
    }
    const cpu = try a.create(Cpu);
    defer a.destroy(cpu);
    var iwram: [0x8000]u8 = undefined;
    var ewram: [0x40000]u8 = undefined;
    @memset(&iwram, 0);
    @memset(&ewram, 0);
    std.mem.writeInt(u32, iwram[4..][0..4], 0xef000000, .little);
    for (0..16) |cond| {
        const raw: u32 = (@as(u32, @intCast(cond)) << 28) | 0x03a00055; // movcc r0, #0x55
        std.mem.writeInt(u32, iwram[0..][0..4], raw, .little);
        cache.jit_entries[entryIdx(0x03000000)] = .{};
        const e = getBlock(cache, iwram[0..], 0x03000000, 2, 0) orelse return error.TestUnexpectedResult;
        for (0..16) |flags| {
            cpu.* = .{};
            cpu.cpsr = (@as(u32, @intCast(flags)) << 28) | 0x1f;
            const expect = if (cond == 14 or Cpu.cond(cpu, @intCast(cond))) @as(u32, 0x55) else 0;
            var env = Env{ .iwram = iwram[0..].ptr, .ewram = ewram[0..].ptr, .cache = cache, .cycles = 0, .pc = 0x03000000, .ewram_wait = 2, .stop = 0, .branched = 0, .branch_pc = 0 };
            run(e, cpu, &env);
            try std.testing.expectEqual(expect, cpu.r[0]);
            try std.testing.expectEqual(@as(u32, 1), env.cycles);
            try std.testing.expectEqual(@as(u32, 0x03000004), env.pc);
        }
    }
}

test "jit branches follow taken and fallthrough timing" {
    if (comptime !supported) return;
    const a = std.testing.allocator;
    const cache = try a.create(bcache.Cache);
    cache.* = .{};
    defer {
        releasePool(cache);
        a.destroy(cache);
    }
    const cpu = try a.create(Cpu);
    defer a.destroy(cpu);
    var iwram: [0x8000]u8 = undefined;
    var ewram: [0x40000]u8 = undefined;
    @memset(&iwram, 0);
    // beq +0x18 at 0x03000000 -> target 0x03000020; add r0,r1,r2 at +4; swi at +8
    std.mem.writeInt(u32, iwram[0..][0..4], 0x0a000006, .little);
    std.mem.writeInt(u32, iwram[4..][0..4], 0xe0810002, .little);
    std.mem.writeInt(u32, iwram[8..][0..4], 0xef000000, .little);
    const e = getBlock(cache, iwram[0..], 0x03000000, 2, 0) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u8, 2), e.len);
    var env = Env{ .iwram = iwram[0..].ptr, .ewram = ewram[0..].ptr, .cache = cache, .cycles = 0, .pc = 0x03000000, .ewram_wait = 2, .stop = 0, .branched = 0, .branch_pc = 0 };
    cpu.* = .{};
    cpu.r[1] = 5;
    cpu.r[2] = 7;
    env.cycles = 0;
    run(e, cpu, &env);
    try std.testing.expectEqual(@as(u32, 0), env.branched);
    try std.testing.expectEqual(@as(u32, 0x03000008), env.pc);
    try std.testing.expectEqual(@as(u32, 2), env.cycles);
    try std.testing.expectEqual(@as(u32, 12), cpu.r[0]);
    cpu.* = .{};
    cpu.cpsr |= 1 << 30;
    cpu.r[1] = 5;
    cpu.r[2] = 7;
    env = .{ .iwram = iwram[0..].ptr, .ewram = ewram[0..].ptr, .cache = cache, .cycles = 0, .pc = 0x03000000, .ewram_wait = 2, .stop = 0, .branched = 0, .branch_pc = 0 };
    run(e, cpu, &env);
    try std.testing.expectEqual(@as(u32, 1), env.branched);
    try std.testing.expectEqual(@as(u32, 0x03000000), env.branch_pc);
    try std.testing.expectEqual(@as(u32, 0x03000020), env.pc);
    try std.testing.expectEqual(@as(u32, 3), env.cycles);
    try std.testing.expectEqual(@as(u32, 0), cpu.r[0]);
    // bl +0x38 at 0x03000000 -> target 0x03000040, lr = 0x03000004
    cache.jit_entries[entryIdx(0x03000000)] = .{};
    std.mem.writeInt(u32, iwram[0..][0..4], 0xeb00000e, .little);
    const eb = getBlock(cache, iwram[0..], 0x03000000, 2, 0) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u8, 1), eb.len);
    cpu.* = .{};
    env = .{ .iwram = iwram[0..].ptr, .ewram = ewram[0..].ptr, .cache = cache, .cycles = 0, .pc = 0x03000000, .ewram_wait = 2, .stop = 0, .branched = 0, .branch_pc = 0 };
    run(eb, cpu, &env);
    try std.testing.expectEqual(@as(u32, 0x03000040), env.pc);
    try std.testing.expectEqual(@as(u32, 0x03000004), cpu.r[14]);
    try std.testing.expectEqual(@as(u32, 3), env.cycles);
    try std.testing.expectEqual(@as(u32, 1), env.branched);
}

test "jit matches reference for random ARM multiplies" {
    if (comptime !supported) return;
    const a = std.testing.allocator;
    const cache = try a.create(bcache.Cache);
    cache.* = .{};
    defer {
        releasePool(cache);
        a.destroy(cache);
    }
    const cpu_jit = try a.create(Cpu);
    defer a.destroy(cpu_jit);
    const cpu_ref = try a.create(Cpu);
    defer a.destroy(cpu_ref);
    var prng = std.Random.DefaultPrng.init(0x51ed270b);
    const rnd = prng.random();
    var iwram: [0x8000]u8 = undefined;
    var ewram: [0x40000]u8 = undefined;
    {
        var i: usize = 0;
        while (i < 0x8000 / 4) : (i += 1) std.mem.writeInt(u32, iwram[i * 4 ..][0..4], 0xef000000, .little);
    }
    var iter: usize = 0;
    while (iter < 8000) : (iter += 1) {
        const long = rnd.boolean();
        const signed = long and rnd.boolean();
        const accumulate = rnd.boolean();
        const set = rnd.boolean();
        const cond: u32 = rnd.intRangeAtMost(u32, 0, 15);
        const result: u32 = rnd.intRangeAtMost(u32, 0, 14);
        const low: u32 = rnd.intRangeAtMost(u32, 0, 14);
        const rs: u32 = rnd.intRangeAtMost(u32, 0, 14);
        const rm: u32 = rnd.intRangeAtMost(u32, 0, 14);
        const pattern: u32 = if (long) 0x00800090 else 0x00000090;
        const raw: u32 = (cond << 28) | (@as(u32, @intFromBool(signed)) << 22) | (@as(u32, @intFromBool(accumulate)) << 21) |
            (@as(u32, @intFromBool(set)) << 20) | (result << 16) | (low << 12) | (rs << 8) | pattern | rm;
        const ins = decodeInstr(raw, 0x03000000) orelse {
            std.debug.panic("jit rejected mul {x}", .{raw});
        };
        try std.testing.expectEqual(Kind.mul, ins.kind);
        std.mem.writeInt(u32, iwram[0..][0..4], raw, .little);
        cache.jit_entries[entryIdx(0x03000000)] = .{};
        const e = getBlock(cache, iwram[0..], 0x03000000, 2, 0) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(@as(u8, 1), e.len);
        var seed: u32 = 0x9e3779b9 ^ @as(u32, @intCast(iter));
        cpu_jit.* = .{};
        for (0..16) |ri| {
            seed = seed *% 1664525 +% 1013904223;
            cpu_jit.r[ri] = seed;
        }
        seed = seed *% 1664525 +% 1013904223;
        cpu_jit.cpsr = (seed & 0xffffffff) & 0xf0000000 | (cpu_jit.cpsr & 0x0fffffff);
        cpu_ref.* = cpu_jit.*;
        var env = Env{ .iwram = iwram[0..].ptr, .ewram = ewram[0..].ptr, .cache = cache, .cycles = 0, .pc = 0x03000000, .ewram_wait = 2, .stop = 0, .branched = 0, .branch_pc = 0 };
        run(e, cpu_jit, &env);
        const cond4: u4 = @truncate(raw >> 28);
        var exp_cycles: u32 = 1;
        if (cond4 == 0xe or Cpu.cond(cpu_ref, cond4)) exp_cycles = refMul(cpu_ref, ins.mul, 0x03000000);
        for (0..16) |ri| {
            if (cpu_jit.r[ri] != cpu_ref.r[ri]) {
                std.debug.panic("mul reg {d} raw={x} jit={x} ref={x}", .{ ri, raw, cpu_jit.r[ri], cpu_ref.r[ri] });
            }
        }
        if (cpu_jit.cpsr != cpu_ref.cpsr) {
            std.debug.panic("mul cpsr raw={x} jit={x} ref={x}", .{ raw, cpu_jit.cpsr, cpu_ref.cpsr });
        }
        try std.testing.expectEqual(exp_cycles, env.cycles);
        try std.testing.expectEqual(@as(u32, 0x03000004), env.pc);
    }
}

test "jit matches reference for random ARM memory transfers" {
    if (comptime !supported) return;
    const a = std.testing.allocator;
    const cache = try a.create(bcache.Cache);
    cache.* = .{};
    defer {
        releasePool(cache);
        a.destroy(cache);
    }
    const cpu_jit = try a.create(Cpu);
    defer a.destroy(cpu_jit);
    const cpu_ref = try a.create(Cpu);
    defer a.destroy(cpu_ref);
    var prng = std.Random.DefaultPrng.init(0x7f4a7c15);
    const rnd = prng.random();
    var iwram: [0x8000]u8 = undefined;
    var ewram: [0x40000]u8 = undefined;
    var iwram_ref: [0x8000]u8 = undefined;
    var ewram_ref: [0x40000]u8 = undefined;
    {
        var i: usize = 0;
        while (i < 0x8000 / 4) : (i += 1) std.mem.writeInt(u32, iwram[i * 4 ..][0..4], 0xef000000, .little);
    }
    var iter: usize = 0;
    while (iter < 8000) : (iter += 1) {
        const form = rnd.intRangeAtMost(u32, 0, 2);
        const cond: u32 = rnd.intRangeAtMost(u32, 0, 15);
        const load = rnd.boolean();
        const pre = rnd.boolean();
        const up = rnd.boolean();
        const wb = rnd.boolean();
        const rn: u32 = rnd.intRangeAtMost(u32, 0, 14);
        const rd: u32 = rnd.intRangeAtMost(u32, 0, 14);
        var raw: u32 = (cond << 28) | (@as(u32, @intFromBool(load)) << 20) | (@as(u32, @intFromBool(wb)) << 21) |
            (@as(u32, @intFromBool(up)) << 23) | (@as(u32, @intFromBool(pre)) << 24) | (rn << 16) | (rd << 12);
        if (form == 0) {
            raw |= 0x04000000 | (rnd.intRangeAtMost(u32, 0, 1) << 22) | rnd.intRangeAtMost(u32, 0, 0xfff);
        } else if (form == 1) {
            const kind = rnd.intRangeAtMost(u32, 0, 3);
            const amount = if (kind == 3) rnd.intRangeAtMost(u32, 1, 31) else rnd.intRangeAtMost(u32, 0, 31);
            raw |= 0x06000000 | (@as(u32, @intFromBool(rnd.boolean())) << 22) | (rnd.intRangeAtMost(u32, 0, 3) << 5) |
                (amount << 7) | rnd.intRangeAtMost(u32, 0, 14);
            raw = (raw & ~@as(u32, 0x60)) | (kind << 5);
        } else {
            const kb = rnd.intRangeAtMost(u32, 1, 3);
            const imm_off = rnd.boolean();
            raw |= (kb << 5) | 0x90;
            if (imm_off) {
                const half_off = rnd.intRangeAtMost(u32, 0, 255);
                raw |= (1 << 22) | ((half_off & 0xf0) << 4) | (half_off & 0x0f);
            } else {
                raw |= rnd.intRangeAtMost(u32, 0, 14);
            }
        }
        const ins = decodeInstr(raw, 0x03000000) orelse continue;
        if (ins.kind != .mem) continue;
        // Populate memories deterministically; avoid the code line for normal cases.
        for (&iwram, 0..) |*b, i| b.* = @truncate((i * 131 + iter * 17) >> 3);
        for (&ewram, 0..) |*b, i| b.* = @truncate((i * 29 + iter * 7) >> 2);
        std.mem.writeInt(u32, iwram[0..][0..4], raw, .little);
        std.mem.writeInt(u32, iwram[4..][0..4], 0xef000000, .little);
        iwram_ref = iwram;
        ewram_ref = ewram;
        cache.jit_entries[entryIdx(0x03000000)] = .{};
        const e = getBlock(cache, iwram[0..], 0x03000000, 2, 0) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(@as(u8, 1), e.len);
        var seed: u32 = 0x13579bdf ^ @as(u32, @intCast(iter));
        cpu_jit.* = .{};
        for (0..16) |ri| {
            seed = seed *% 1664525 +% 1013904223;
            cpu_jit.r[ri] = seed;
        }
        const region_sel = rnd.intRangeAtMost(u32, 0, 3);
        const base_addr: u32 = switch (region_sel) {
            0, 1 => 0x03001000 + (rnd.intRangeAtMost(u32, 0, 0x1f00) & ~@as(u32, 3)),
            2 => 0x02000000 + (rnd.intRangeAtMost(u32, 0, 0x3f000) & ~@as(u32, 3)),
            else => 0x03000000 + (rnd.intRangeAtMost(u32, 0, 0x3c) & ~@as(u32, 3)),
        };
        cpu_jit.r[rn] = base_addr;
        if (ins.mem.off != .imm) cpu_jit.r[ins.mem.rm] = rnd.intRangeAtMost(u32, 0, 0x400);
        if (ins.mem.off == .imm) cpu_jit.r[rn] = base_addr; // keep address in the selected region for small offsets
        seed = seed *% 1664525 +% 1013904223;
        cpu_jit.cpsr = (seed & 0xf0000000) | (cpu_jit.cpsr & 0x0fffffff);
        cpu_ref.* = cpu_jit.*;
        var env = Env{ .iwram = iwram[0..].ptr, .ewram = ewram[0..].ptr, .cache = cache, .cycles = 0, .pc = 0x03000000, .ewram_wait = 2, .stop = 0, .branched = 0, .branch_pc = 0 };
        run(e, cpu_jit, &env);
        const cond4: u4 = @truncate(raw >> 28);
        var exp = MemResult{ .cycles = 1, .pc = 0x03000004 };
        if (cond4 == 0xe or Cpu.cond(cpu_ref, cond4)) exp = refMem(cpu_ref, iwram_ref[0..], ewram_ref[0..], cache, ins.mem, 0x03000000, 2);
        for (0..16) |ri| {
            if (cpu_jit.r[ri] != cpu_ref.r[ri]) {
                std.debug.panic("mem reg {d} raw={x} jit={x} ref={x}", .{ ri, raw, cpu_jit.r[ri], cpu_ref.r[ri] });
            }
        }
        if (cpu_jit.cpsr != cpu_ref.cpsr) {
            std.debug.panic("mem cpsr raw={x} jit={x} ref={x}", .{ raw, cpu_jit.cpsr, cpu_ref.cpsr });
        }
        try std.testing.expectEqual(exp.cycles, env.cycles);
        try std.testing.expectEqual(exp.pc, env.pc);
        if (!std.mem.eql(u8, &iwram, &iwram_ref)) {
            std.debug.panic("mem iwram mismatch raw={x}", .{raw});
        }
        if (!std.mem.eql(u8, &ewram, &ewram_ref)) {
            std.debug.panic("mem ewram mismatch raw={x}", .{raw});
        }
    }
}

test "jit bails GPIO reads at 0x080000C9 and loads plain ROM above the window" {
    if (comptime !supported) return;
    const a = std.testing.allocator;
    const cache = try a.create(bcache.Cache);
    cache.* = .{};
    defer {
        releasePool(cache);
        a.destroy(cache);
    }
    const cpu = try a.create(Cpu);
    defer a.destroy(cpu);
    var iwram: [0x8000]u8 = undefined;
    var ewram: [0x40000]u8 = undefined;
    var rom: [0x1000]u8 = undefined;
    @memset(&iwram, 0);
    @memset(&ewram, 0);
    @memset(&rom, 0);
    rom[0xc8] = 0xa5;
    rom[0xc9] = 0x5a;
    rom[0xca] = 0x3c;
    // ldrb r0, [r1]; add r2, r2, #1; then an undecodable word ends the block.
    std.mem.writeInt(u32, iwram[0..][0..4], 0xe5d10000, .little);
    std.mem.writeInt(u32, iwram[4..][0..4], 0xe2822001, .little);
    std.mem.writeInt(u32, iwram[8..][0..4], 0xef000000, .little);
    const cfg = romConfig(.{ 4, 5, 9 }, .{ 2, 2, 9 }, true, false);
    const e = getBlock(cache, iwram[0..], 0x03000000, 2, cfg) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u8, 2), e.len);
    // The cartridge GPIO read window is 0x080000C4..0x080000C9: both C8 and C9
    // must bail before touching r0 or charging cycles.
    for ([_]u32{ 0x080000c8, 0x080000c9 }) |addr| {
        cpu.* = .{};
        cpu.r[1] = addr;
        var env = Env{ .iwram = iwram[0..].ptr, .ewram = ewram[0..].ptr, .cache = cache, .rom = rom[0..].ptr, .rom_len = rom.len, .cycles = 0, .pc = 0x03000000, .ewram_wait = 2, .stop = 0, .branched = 0, .branch_pc = 0 };
        run(e, cpu, &env);
        try std.testing.expectEqual(@as(u32, 0), env.cycles);
        try std.testing.expectEqual(@as(u32, 0x03000000), env.pc);
        try std.testing.expectEqual(@as(u32, 0), cpu.r[0]);
    }
    // 0x080000CA is outside the window and loads straight from ROM: bank 0
    // byte load costs first wait 4 + 2 clocks, then the ADD costs 1.
    cpu.* = .{};
    cpu.r[1] = 0x080000ca;
    var env = Env{ .iwram = iwram[0..].ptr, .ewram = ewram[0..].ptr, .cache = cache, .rom = rom[0..].ptr, .rom_len = rom.len, .cycles = 0, .pc = 0x03000000, .ewram_wait = 2, .stop = 0, .branched = 0, .branch_pc = 0 };
    run(e, cpu, &env);
    try std.testing.expectEqual(@as(u32, 0x3c), cpu.r[0]);
    try std.testing.expectEqual(@as(u32, 1), cpu.r[2]);
    try std.testing.expectEqual(@as(u32, 7), env.cycles);
    try std.testing.expectEqual(@as(u32, 0x03000008), env.pc);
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
