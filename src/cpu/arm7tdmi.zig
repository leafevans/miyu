// SPDX-License-Identifier: MPL-2.0
//! ARM7TDMI interpreter. r15 holds the next fetch address between steps. The
//! bus supplies fetch and data accessors; unpredictable encodings take the
//! undefined-instruction exception (or the reference's permissive mapping).
//! Only a missing host SWI hook returns `error.UnsupportedInstruction`.
const std = @import("std");
const Cpu = @This();
/// The 16 architectural registers; r13/14/15 are SP/LR/PC.
r: [16]u32 = .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x03007f00, 0, 0x08000000 },
/// Current program status register: flags, interrupt masks and mode.
cpsr: u32 = 0x1f,
/// Saved status register (SPSR) per banked exception mode.
saved: [6]u32 = @splat(0),
/// Banked SP/LR per mode, indexed by `bank()`: 0 User/System, 1 FIQ, 2 IRQ,
/// 3 Supervisor, 4 Abort, 5 Undefined.
banks: [6][2]u32 = .{ .{ 0, 0 }, .{ 0, 0 }, .{ 0x03007fa0, 0 }, .{ 0x03007fe0, 0 }, .{ 0, 0 }, .{ 0, 0 } },
/// r8-r12 of the inactive FIQ bank; swapped with `r[8..13]` on FIQ entry/exit.
inactive_high: [5]u32 = @splat(0),
/// Set when an MSR clears the IRQ mask. The GBA bus consumes it to delay the
/// next IRQ by the interrupt-enable latency, instead of vectoring before the
/// instruction after the CPSR write.
irq_unmasked: bool = false,
/// LDM^/STM^ glitch pending for the next ARM instruction: banked registers
/// read back ORed with their user-bank values (hardware quirk). Transient.
ldm_glitch: bool = false,
/// Active glitch reads for the instruction currently executing.
ldm_glitch_read: bool = false,

const N: u32 = 1 << 31;
const Z: u32 = 1 << 30;
const C: u32 = 1 << 29;
const V: u32 = 1 << 28;
const T: u32 = 1 << 5;
const unsupported = error.UnsupportedInstruction;

inline fn bit(x: u32, n: u5) bool {
    return x & (@as(u32, 1) << n) != 0;
}

inline fn sx(comptime width: comptime_int, x: u32) u32 {
    const s: i32 = @bitCast(x << (32 - width));
    return @bitCast(s >> (32 - width));
}

inline fn ror(x: u32, n: u5) u32 {
    return (x >> n) | (x << (0 -% n));
}

pub inline fn flag(s: *Cpu, mask: u32, on: bool) void {
    s.cpsr = if (on) s.cpsr | mask else s.cpsr & ~mask;
}

pub inline fn nz(s: *Cpu, x: u32) u32 {
    s.cpsr = (s.cpsr & ~(N | Z)) | (x & N) | (if (x == 0) Z else 0);
    return x;
}

// Each entry is a bitmask of the 16 NZCV states where condition `k` holds.
// The state index is CPSR bits 31-28 (N, Z, C, V) shifted down by 28.
const cond_masks = blk: {
    @setEvalBranchQuota(2000);
    var masks: [16]u16 = undefined;
    for (0..16) |k| {
        var mask: u16 = 0;
        for (0..16) |state| {
            const n = state & 8 != 0;
            const z = state & 4 != 0;
            const c = state & 2 != 0;
            const v = state & 1 != 0;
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
            if (yes != (k & 1 != 0)) mask |= @as(u16, 1) << @intCast(state);
        }
        masks[k] = mask;
    }
    break :blk masks;
};

pub inline fn cond(s: *const Cpu, k: u4) bool {
    return (cond_masks[k] >> @truncate(s.cpsr >> 28)) & 1 != 0;
}

// Addition with complemented operands also implements subtraction without borrow.
pub inline fn add(s: *Cpu, a: u32, b: u32, carry: bool, set: bool) u32 {
    const sum = @as(u64, a) + b + @as(u64, @intFromBool(carry));
    const x: u32 = @truncate(sum);
    if (set) {
        s.cpsr = (s.cpsr & ~(N | Z | C | V)) |
            (if (sum >> 32 != 0) C else 0) |
            (if ((a ^ x) & (b ^ x) & N != 0) V else 0) |
            (if (x == 0) Z else 0) | (x & N);
    }
    return x;
}

pub inline fn shift(s: *Cpu, x: u32, kind: u2, amount: u32, reg: bool, set: bool) u32 {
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

// ARM7TDMI consumes one multiplier byte per internal cycle, terminating early
// on zero high bytes (or all-ones for a negative signed multiplier).
pub inline fn mulCycles(multiplier: u32, signed: bool, long: bool, accumulate: bool) u8 {
    const bits = if (signed and multiplier & N != 0) ~multiplier else multiplier;
    const extra: u8 = if (bits <= 0xff) 1 else if (bits <= 0xffff) 2 else if (bits <= 0xffffff) 3 else 4;
    return 1 + extra + @as(u8, @intFromBool(long)) + @as(u8, @intFromBool(accumulate));
}

// ARM7TDMI's Booth multiplier: with early termination, C is the final adder
// carry, not a property of the result. It is set only when the decoded
// multiplier still needs all four multiplier bytes.
pub inline fn mulFull(multiplier: u32, signed: bool) bool {
    const bits = if (signed and multiplier & N != 0) ~multiplier else multiplier;
    return bits > 0xffffff;
}

pub fn multiplyCarrySimple(multiplier: u32) bool {
    // The final Booth addend is negative only when the top two bits are 10.
    return multiplier >> 30 == 2;
}

pub fn multiplyCarryLo(multiplicand: u32, multiplier: u32, accum: u32) bool {
    const multiplicand_ex = multiplicand | 1;
    var accum_ex = accum;
    var booth: i32 = @as(i32, @bitCast(multiplier << 31)) >> 31;
    var carry: u32 = multiplicand_ex *% @as(u32, @bitCast(booth));
    var sum: u32 = carry +% accum_ex;
    var sh: i32 = 29;
    while (true) {
        for (0..4) |_| {
            const s: u5 = @truncate(@as(u32, @bitCast(sh)));
            const next_booth: i32 = @as(i32, @bitCast(multiplier << s)) >> s;
            const factor: u32 = @bitCast(next_booth - booth);
            booth = next_booth;
            const addend: u32 = multiplicand_ex *% factor;
            accum_ex ^= carry ^ addend;
            sum +%= addend;
            carry = sum -% accum_ex;
            sh -= 2;
        }
        if (booth == @as(i32, @bitCast(multiplier))) break;
    }
    return carry >> 31 != 0;
}

pub fn multiplyCarryHiImpl(multiplicand: u32, multiplier: u32, accum_hi: u32) bool {
    const multiplicand_ex = multiplicand | 1;
    const carry: u32 = ~accum_hi & 0x20000000;
    var accum: u32 = accum_hi -% 0x08000000;
    const booth0: i32 = @as(i32, @bitCast(multiplier << 27)) >> 27;
    const booth1: i32 = @as(i32, @bitCast(multiplier << 29)) >> 29;
    const booth2: i32 = @as(i32, @bitCast(multiplier << 31)) >> 31;
    const factor0: u32 = multiplier -% @as(u32, @bitCast(booth0));
    const factor1: u32 = @as(u32, @bitCast(booth0)) -% @as(u32, @bitCast(booth1));
    const factor2: u32 = @as(u32, @bitCast(booth1)) -% @as(u32, @bitCast(booth2));
    var addend: u32 = multiplicand_ex *% factor2;
    accum -%= addend & 0x10000000;
    addend = multiplicand_ex *% factor1;
    accum -%= addend & 0x40000000;
    var sum: u32 = accum +% (addend & 0x20000000);
    accum -%= carry;
    addend = multiplicand_ex *% factor0;
    sum +%= addend & 0x40000000;
    return (sum ^ accum) >> 31 != 0;
}

pub fn multiplyCarryHi(multiplicand: u32, multiplier: u32, accum_hi: u32, signed: bool) bool {
    if (signed) {
        const a: i32 = @bitCast(multiplicand);
        const b: i32 = @bitCast(multiplier);
        return multiplyCarryHiImpl(@bitCast(a >> 6), @bitCast(b >> 26), accum_hi);
    }
    return multiplyCarryHiImpl(multiplicand >> 6, multiplier >> 26, accum_hi);
}

inline fn bx(s: *Cpu, target: u32) u8 {
    const to_thumb = target & 1 != 0;
    s.flag(T, to_thumb);
    s.r[15] = target & (if (to_thumb) @as(u32, 0xfffffffe) else @as(u32, 0xfffffffc));
    return 3;
}

pub inline fn word(bus: anytype, a: u32) u32 {
    // The bus aligns normal memory but loads need the original byte lane.
    return ror(bus.read32(a), @truncate(a << 3));
}

// Transfer codes follow Thumb register-offset encodings.
pub inline fn transfer(s: *Cpu, bus: anytype, kind: u3, d: u32, a: u32) u8 {
    const x = if (d == 15) s.r[15] +% 8 else s.r[d];
    switch (kind) {
        0 => bus.write32(a, x),
        1 => bus.write16(a, @truncate(x)),
        2 => bus.write8(a, @truncate(x)),
        3 => s.r[d] = sx(8, bus.read8(a)),
        4 => s.r[d] = word(bus, a),
        5 => s.r[d] = ror(bus.read16(a), @truncate((a & 1) << 3)),
        6 => s.r[d] = bus.read8(a),
        7 => s.r[d] = if (a & 1 != 0) sx(8, bus.read8(a)) else sx(16, bus.read16(a)),
    }
    if (kind >= 3 and d == 15) {
        s.r[d] &= 0xfffffffc;
        return 5;
    }
    return if (kind >= 3) 3 else 2;
}

fn userRegister(s: *Cpu, d: usize) *u32 {
    const mode = s.cpsr & 31;
    if (mode == 0x11 and d >= 8 and d <= 12) return &s.inactive_high[d - 8];
    if (mode != 0x10 and mode != 0x1f and (d == 13 or d == 14)) return &s.banks[0][d - 13];
    return &s.r[d];
}

/// Value read from register `d`. During an LDM^/STM^ glitch instruction, banked
/// SP/LR (and FIQ r8-r12) read as the banked value bitwise-OR'd with the
/// user-bank value.
inline fn glitchReg(s: *const Cpu, d: usize) u32 {
    const value = s.r[d];
    if (s.ldm_glitch_read) return glitchRegSlow(s, d, value);
    return value;
}

/// Cold half of `glitchReg`: only LDM^/STM^ instructions arm `ldm_glitch_read`,
/// so keep the banked-register OR out of the inline hot paths.
noinline fn glitchRegSlow(s: *const Cpu, d: usize, value: u32) u32 {
    if (d >= 8 and d <= 12 and (s.cpsr & 31) == 0x11) return value | s.inactive_high[d - 8];
    if (d == 13) return value | s.banks[0][0];
    if (d == 14) return value | s.banks[0][1];
    return value;
}

fn block(s: *Cpu, bus: anytype, n: u32, mask: u16, load: bool, up: bool, pre: bool, wb: bool, special: bool) !u8 {
    if (n == 15) return s.undef();
    // Empty lists transfer just PC but address and write back as 16 registers.
    const list: u16 = if (mask == 0) 0x8000 else mask;
    const restore = special and load and bit(list, 15) and hasSpsr(s.cpsr);
    const saved = if (restore) (try s.spsr()).* else 0;
    if (restore) _ = try bank(saved);
    const user = special and !restore;
    const count: u8 = @popCount(list);
    const size: u32 = if (mask == 0) 64 else @as(u32, count) * 4;
    const base = glitchReg(s, n);
    const end = if (up) base +% size else base -% size;
    var a = if (up) base else end;
    if (pre == up) a +%= 4;
    var left = list;
    const pc_offset: u32 = if (s.cpsr & T != 0) 4 else 8;
    while (left != 0) : (left &= left - 1) {
        const d = @ctz(left);
        const reg = if (user) s.userRegister(d) else &s.r[d];
        if (load) {
            reg.* = bus.read32(a & 0xfffffffc);
        } else {
            const value = if (d == 15) s.r[15] +% pc_offset else if (wb and reg == &s.r[n] and left != list) end else reg.*;
            bus.write32(a & 0xfffffffc, value);
        }
        a +%= 4;
    }
    const loads_base = load and bit(list, @truncate(n)) and (!user or s.userRegister(n) == &s.r[n]);
    if (wb and !loads_base) s.r[n] = end;
    if (restore) try s.switchStatus(saved);
    // A user-bank LDM^/STM^ leaves the ORed user/banked read glitch for the
    // immediately following ARM instruction. Loading PC restores CPSR and skips
    // the user-bank path, so it does not arm the glitch.
    if (special and load and !bit(list, 15)) s.ldm_glitch = true;
    if (load and bit(list, 15)) {
        s.r[15] &= if (s.cpsr & T != 0) @as(u32, 0xfffffffe) else @as(u32, 0xfffffffc);
        return count + 4;
    }
    return count + @as(u8, if (load) 2 else 1);
}

fn bank(mode: u32) !usize {
    return switch (mode & 31) {
        0x10, 0x1f => 0,
        0x11...0x13 => (mode & 31) - 0x10,
        0x17 => 4,
        0x1b => 5,
        // Unarchitected mode numbers have no banked regs in the reference;
        // the CPSR bits still store, but the user bank keeps applying.
        else => 0,
    };
}

// User and System modes have no SPSR; every other mode (including
// unarchitected ones) follows the reference's `_ARMModeHasSPSR` test.
inline fn hasSpsr(cpsr: u32) bool {
    const mode = cpsr & 31;
    return mode != 0x10 and mode != 0x1f;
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
    return &s.saved[index];
}

fn exception(s: *Cpu, mode: u32, vector: u32, link: u32) !void {
    const old = s.cpsr;
    s.ldm_glitch = false;
    s.ldm_glitch_read = false;
    try s.switchStatus((old & ~@as(u32, 0x3f)) | 0x80 | mode);
    (try s.spsr()).* = old;
    s.r[14] = link;
    s.r[15] = vector;
}

/// Takes the IRQ exception if CPSR doesn't mask it: LR gets the return address,
/// PC the vector at 0x18.
pub fn irq(s: *Cpu) !void {
    if (s.cpsr & 0x80 == 0) try s.exception(0x12, 0x18, s.r[15] +% 4);
}

/// Applies the state left by the HLE BIOS `SoftReset`: clears r0-r12, installs
/// the System, IRQ and Supervisor stacks, sets LR to the restart target, clears
/// flags and resumes at `target` in System mode. The HLE sequence returns via
/// `movs pc, lr`, so the old System SP/LR don't survive the call.
pub fn softReset(s: *Cpu, target: u32) void {
    const current: usize = bank(s.cpsr) catch 0;
    if (current == 1) std.mem.swap([5]u32, s.r[8..13], &s.inactive_high);
    if (current != 0) {
        s.banks[current] = s.r[13..15].*;
        s.r[13..15].* = s.banks[0];
    }
    @memset(s.r[0..13], 0);
    s.banks[0] = .{ 0x03007f00, target };
    s.banks[2] = .{ 0x03007fa0, 0 };
    s.banks[3] = .{ 0x03007fe0, 0 };
    s.r[13] = 0x03007f00;
    s.r[14] = target;
    s.saved[2] = 0;
    s.saved[3] = 0;
    s.cpsr = 0x1f;
    s.r[15] = target;
    s.irq_unmasked = false;
    s.ldm_glitch = false;
    s.ldm_glitch_read = false;
}

fn undef(s: *Cpu) !u8 {
    try s.exception(0x1b, 4, s.r[15]);
    return 3;
}

/// Reads the CPSR/SPSR for an MRS instruction (user/system SPSR mirrors CPSR).
pub fn readStatus(s: *Cpu, op: u32) u32 {
    if (bit(op, 22) and hasSpsr(s.cpsr)) {
        const psr = s.spsr() catch return s.cpsr;
        return psr.*;
    }
    return s.cpsr;
}

/// Applies an MSR write using the same masks and mode banking as the baseline.
pub fn writeStatus(s: *Cpu, op: u32, value: u32) void {
    s.status(op, value) catch {};
}

fn status(s: *Cpu, op: u32, value: u32) !void {
    const saved = bit(op, 22);
    var mask: u32 = if (bit(op, 19)) 0xf0000000 else 0;
    if (bit(op, 16) and s.cpsr & 31 != 0x10) mask |= if (saved) @as(u32, 0xff) else 0xdf;
    // The ARM7TDMI forces the upper mode bit whenever a control byte is
    // written, even for unarchitected mode numbers (e.g. 0x03 -> 0x13).
    const written = value | 0x10;
    if (saved) {
        // User and System modes have no SPSR: writes are ignored, and reads
        // mirror CPSR (handled by the MRS decoder below).
        if (!hasSpsr(s.cpsr)) return;
        const psr = try s.spsr();
        psr.* = (psr.* & ~mask) | (written & mask);
    } else {
        const before = s.cpsr;
        const after = (before & ~mask) | (written & mask);
        try s.switchStatus(after);
        if (before & 0x80 != 0 and after & 0x80 == 0) s.irq_unmasked = true;
    }
}

fn swi(s: *Cpu, bus: anytype, id: u8) !u8 {
    if (@hasDecl(@TypeOf(bus.*), "nativeBios") and bus.nativeBios()) {
        try s.exception(0x13, 8, s.r[15]);
        return 3;
    }
    if (@hasDecl(@TypeOf(bus.*), "swiWithCpu")) return bus.swiWithCpu(s, id);
    if (@hasDecl(@TypeOf(bus.*), "swi")) return bus.swi(id, s.r[0..4]);
    return unsupported;
}

inline fn arm(s: *Cpu, bus: anytype, o: u32, pc: u32) !u8 {
    const condition = o >> 28;
    if (condition != 0xe and !s.cond(@truncate(condition))) return 1;
    const group = o >> 25 & 7;
    // Hot lanes for the most common encodings: branches (group 5) and the
    // S=0 data-processing forms. They mirror the generic paths below exactly;
    // every other encoding (multiplies, transfers, block moves, flag-setting
    // operations, exceptions) still goes through the generic decoder.
    if (group == 5) {
        if (bit(o, 24)) s.r[14] = s.r[15];
        s.r[15] = pc +% (sx(24, o) << 2);
        return 3;
    }
    // Hot lanes for the common pre-indexed, increment, no-writeback transfers
    // with an immediate offset: `strh/ldrh rd,[rn,#imm]` and `str/ldr
    // rd,[rn,#imm]`. Both mirror the generic halfword/single-transfer paths
    // below exactly, including PC base/source handling and load alignment.
    if ((o & 0x0fe000f0) == 0x01c000b0) {
        const dn = o >> 12 & 15;
        const rn = o >> 16 & 15;
        const a = if (rn == 15) pc else glitchReg(s, rn);
        const addr = a +% (((o >> 4) & 0xf0) | (o & 15));
        // Keep the transfer code a compile-time constant so the generic
        // kind switch folds away (store is the common case).
        if (bit(o, 20)) return s.transfer(bus, 5, dn, addr);
        return s.transfer(bus, 1, dn, addr);
    }
    if ((o & 0x0fe00000) == 0x05800000) {
        const dn = o >> 12 & 15;
        const rn = o >> 16 & 15;
        const a = if (rn == 15) pc else glitchReg(s, rn);
        const addr = a +% (o & 4095);
        if (bit(o, 20)) {
            const value = word(bus, addr);
            if (dn == 15) {
                s.r[15] = value & 0xfffffffc;
                return 5;
            }
            s.r[dn] = value;
            return 3;
        }
        bus.write32(addr, if (dn == 15) s.r[15] +% 8 else s.r[dn]);
        return 2;
    }
    const k: u4 = @truncate(o >> 21);
    const set = bit(o, 20);
    const n = o >> 16 & 15;
    const d = o >> 12 & 15;
    if (!set and (k < 8 or k >= 12) and (group == 1 or (group == 0 and (o & 0x90) != 0x90))) {
        // Group 1 is a plain immediate operand and group 0's multiply, swap,
        // halfword and status-register encodings all use the 0x90 nibble
        // pattern or k=8/9, so the remaining forms are plain data processing.
        const reg = group == 0 and bit(o, 4);
        const a = if (n == 15) pc else glitchReg(s, n);
        const lhs = if (reg and n == 15) a +% 4 else a;
        const x = if (group == 1)
            ror(o & 255, @truncate((o >> 8 & 15) * 2))
        else blk: {
            const m = o & 15;
            const b = if (m == 15) pc else glitchReg(s, m);
            const rs = o >> 8 & 15;
            const amount = if (reg) (if (rs == 15) pc else glitchReg(s, rs)) & 255 else o >> 7 & 31;
            break :blk s.shift(if (reg and m == 15) b +% 4 else b, @truncate(o >> 5), amount, reg, false);
        };
        const carry = @as(u32, @intFromBool(s.cpsr & C != 0));
        const result = switch (k) {
            0, 8 => lhs & x,
            1, 9 => lhs ^ x,
            2, 10 => lhs -% x,
            3 => x -% lhs,
            4, 11 => lhs +% x,
            5 => lhs +% x +% carry,
            6 => lhs +% ~x +% carry,
            7 => x +% ~lhs +% carry,
            12 => lhs | x,
            13 => x,
            14 => lhs & ~x,
            15 => ~x,
        };
        if (d == 15) {
            s.r[15] = result & (if (s.cpsr & T != 0) @as(u32, 0xfffffffe) else @as(u32, 0xfffffffc));
            return if (reg) 4 else 3;
        }
        s.r[d] = result;
        return if (reg) 2 else 1;
    }
    // Hot lane for flag-setting data processing with a non-PC destination.
    // These mirror the generic S=1 path exactly: no SPSR restore or bank switch
    // is reachable when Rd != 15, and group 0's 0x90 nibble is excluded so no
    // multiply, swap or halfword encoding can enter. Keeping this before the
    // generic decoder avoids the multiply/BX/MRS/MSR probes and restore
    // bookkeeping that dominate flag-setting ALU code.
    if (set and d != 15 and (group == 1 or (group == 0 and (o & 0x90) != 0x90))) {
        const reg = group == 0 and bit(o, 4);
        const a = if (n == 15) pc else glitchReg(s, n);
        const lhs = if (reg and n == 15) a +% 4 else a;
        const logic = k < 2 or (k >= 8 and k <= 9) or k >= 12;
        const x = if (group == 1)
            ror(o & 255, @truncate((o >> 8 & 15) * 2))
        else blk: {
            const mm = o & 15;
            const b = if (mm == 15) pc else glitchReg(s, mm);
            const rsx = o >> 8 & 15;
            const amount = if (reg) (if (rsx == 15) pc else glitchReg(s, rsx)) & 255 else o >> 7 & 31;
            break :blk s.shift(if (reg and mm == 15) b +% 4 else b, @truncate(o >> 5), amount, reg, logic);
        };
        if (group == 1 and (o >> 8 & 15) != 0 and logic) s.flag(C, x & N != 0);
        const carry = s.cpsr & C != 0;
        const result = switch (k) {
            0, 8 => lhs & x,
            1, 9 => lhs ^ x,
            2, 10 => s.add(lhs, ~x, true, true),
            3 => s.add(x, ~lhs, true, true),
            4, 11 => s.add(lhs, x, false, true),
            5 => s.add(lhs, x, carry, true),
            6 => s.add(lhs, ~x, carry, true),
            7 => s.add(x, ~lhs, carry, true),
            12 => lhs | x,
            13 => x,
            14 => lhs & ~x,
            15 => ~x,
        };
        if (logic) _ = s.nz(result);
        if (k < 8 or k >= 12) s.r[d] = result;
        return if (reg) 2 else 1;
    }
    const m = o & 15;
    const rs = o >> 8 & 15;
    const pre = bit(o, 24);
    const up = bit(o, 23);
    const wb = bit(o, 21);
    switch (group) {
        0, 1 => {},
        2, 3 => {
            const kind: u2 = @truncate(o >> 5);
            const imm = o >> 7 & 31;
            if (group == 3 and bit(o, 4)) return s.undef();
            const a = if (n == 15) pc else glitchReg(s, n);
            const offset = if (group == 2) o & 4095 else s.shift(if (m == 15) pc else glitchReg(s, m), kind, imm, false, false);
            const dest = if (up) a +% offset else a -% offset;
            const code: u3 = if (bit(o, 22)) (if (set) 6 else 2) else if (set) 4 else 0;
            // On ARM7TDMI the PC can act as base with writeback: the adjusted
            // address is written back to PC and becomes the next fetch address.
            // Both PC as base and PC as destination is not modelled.
            if (n == 15 and wb and d == 15) return s.undef();
            const cycles = s.transfer(bus, code, d, if (pre) dest else a);
            if ((!pre or wb) and !(set and n == d)) {
                if (n == 15) s.r[15] = dest & 0xfffffffc else s.r[n] = dest;
            }
            return cycles;
        },
        4 => return s.block(bus, n, @truncate(o), set, up, pre, wb, bit(o, 22)),
        5 => {
            if (pre) s.r[14] = s.r[15];
            s.r[15] = pc +% (sx(24, o) << 2);
            return 3;
        },
        else => {
            if (group == 7 and pre) return s.swi(bus, @truncate(o >> 16));
            // MRC/MCR to CP14 (the debug comms channel). GBAHawk models MRC as
            // a load of the value currently on the bus (the prefetch word at
            // instruction address + 8) and MCR as a write-only no-op.
            if (group == 7 and !pre and o & 0x10 != 0 and (o >> 8 & 15) == 14) {
                if (bit(o, 20)) {
                    const value: u32 = if (@hasDecl(@TypeOf(bus.*), "openBusValue")) bus.openBusValue() else 0;
                    if (d == 15) {
                        s.flag(N, value & N != 0);
                        s.flag(Z, value & Z != 0);
                        s.flag(C, value & C != 0);
                        s.flag(V, value & V != 0);
                        return 3;
                    }
                    s.r[d] = value;
                    return 3;
                }
                return 2;
            }
            return s.undef();
        },
    }
    const a = if (n == 15) pc else glitchReg(s, n);
    const b = if (m == 15) pc else glitchReg(s, m);
    const kind: u2 = @truncate(o >> 5);
    const imm = o >> 7 & 31;
    // Group 0 with bits 4 and 7 set holds multiply, swap and halfword transfers.
    if (group == 0 and o & 0x90 == 0x90) {
        // PC operands of multiply instructions read as instruction address + 8.
        const rhs = if (rs == 15) pc else glitchReg(s, rs);
        const raw_b = if (m == 15) pc else s.r[m];
        const raw_rhs = if (rs == 15) pc else s.r[rs];
        // MUL/MLA: bit 22 is ignored by the decoder and shares its encoding
        // space with long multiplies (discriminated by bit 23).
        if (o & 0x0f8000f0 == 0x00000090) {
            // Accumulating forms read the multiplier operands raw from the banked
            // registers; only the accumulate register is glitched.
            const mul_b = if (wb) raw_b else b;
            const mul_rhs = if (wb) raw_rhs else rhs;
            const acc: u32 = if (wb) (if (d == 15) pc else glitchReg(s, d)) else 0;
            const cycles = mulCycles(mul_rhs, true, false, wb);
            const x = mul_b *% mul_rhs +% acc;
            if (set) {
                _ = s.nz(x);
                const carry = if (mulFull(mul_rhs, true)) multiplyCarrySimple(mul_rhs) else multiplyCarryLo(mul_b, mul_rhs, acc);
                s.flag(C, carry);
            }
            // A multiply destination of PC is ignored; execution continues.
            if (n != 15) s.r[n] = x;
            return cycles;
        }
        if (o & 0x0f8000f0 == 0x00800090) {
            const signed = bit(o, 22);
            const long_b = if (wb) raw_b else b;
            const long_rhs = if (wb) raw_rhs else rhs;
            const accum_lo: u32 = if (wb) (if (d == 15) pc else glitchReg(s, d)) else 0;
            const accum_hi: u32 = if (wb) (if (n == 15) pc else a) else 0;
            const cycles = mulCycles(long_rhs, signed, true, wb);
            var x: u64 = if (signed) @bitCast(@as(i64, @as(i32, @bitCast(long_b))) * @as(i32, @bitCast(long_rhs))) else @as(u64, long_b) * long_rhs;
            if (wb) x +%= (@as(u64, accum_hi) << 32) | accum_lo;
            if (set) {
                s.flag(N, x >> 63 != 0);
                s.flag(Z, x == 0);
                const carry = if (mulFull(long_rhs, signed))
                    multiplyCarryHi(long_b, long_rhs, accum_hi, signed)
                else
                    multiplyCarryLo(long_b, long_rhs, accum_lo);
                s.flag(C, carry);
            }
            // Low word is written before the high word, so when RdLo == RdHi
            // the high word survives. Writes aimed at PC are dropped.
            if (d != 15) s.r[d] = @truncate(x);
            if (n != 15) s.r[n] = @truncate(x >> 32);
            return cycles;
        }
        // SWP/SWPB: bits 23, 21 and 20 are ignored by the decoder; bit 22 is B.
        if (o & 0x0f000ff0 == 0x01000090) {
            const byte = bit(o, 22);
            // PC as an address operand is the usual instruction address + 8; PC as the
            // value operand is instruction address + 12.
            // SWP's source Rm is not part of the LDM^ read glitch (only its base is).
            const value = if (m == 15) s.r[15] +% 8 else s.r[m];
            const old = if (byte) @as(u32, bus.read8(a)) else word(bus, a);
            if (byte) bus.write8(a, @truncate(value)) else bus.write32(a, value);
            if (d == 15) s.r[15] = old & 0xfffffffc else s.r[d] = old;
            return 4;
        }
        const offset = if (bit(o, 22)) ((o >> 4 & 0xf0) | m) else b;
        const dest = if (up) a +% offset else a -% offset;
        const code: u3 = switch (kind) {
            0 => return s.undef(),
            1 => if (set) 5 else 1,
            // With L clear the signed variants are ordinary byte/halfword stores.
            2 => if (set) 3 else 2,
            3 => if (set) 7 else 1,
        };
        const cycles = s.transfer(bus, code, d, if (pre) dest else a);
        if ((!pre or wb) and !(set and n == d)) {
            // Halfword transfers write back PC + 4 when the adjusted base is PC.
            if (n == 15) s.r[15] = (dest +% 4) & 0xfffffffc else s.r[n] = dest;
        }
        return cycles;
    }
    // Bits 5 and 6 of the BX encoding are ignored by the ARM7TDMI decoder.
    if (group == 0 and o & 0x0fffff90 == 0x012fff10) return s.bx(b);
    const literal = if (group == 1) ror(o & 255, @truncate(rs * 2)) else 0;
    if (group == 0 and o & 0x0fbf0fff == 0x010f0000 and d != 15) {
        s.r[d] = if (bit(o, 22) and hasSpsr(s.cpsr)) (try s.spsr()).* else s.cpsr;
        return 1;
    }
    if ((group == 0 and o & 0x0fb0fff0 == 0x0120f000) or (group == 1 and o & 0x0fb0f000 == 0x0320f000)) {
        try s.status(o, if (group == 1) literal else b);
        return 1;
    }
    // Most compiled ARM code uses S=0 data processing: skip the restore/flag
    // bookkeeping and apply the result directly.
    if (!set) {
        if (k >= 8 and k <= 11) return s.undef();
        const reg = group == 0 and bit(o, 4);
        const amount = if (reg) (if (rs == 15) pc else glitchReg(s, rs)) & 255 else imm;
        const lhs = if (reg and n == 15) a +% 4 else a;
        const x = if (group == 1) literal else s.shift(if (reg and m == 15) b +% 4 else b, kind, amount, reg, false);
        const carry = @as(u32, @intFromBool(s.cpsr & C != 0));
        const result = switch (k) {
            0, 8 => lhs & x,
            1, 9 => lhs ^ x,
            2, 10 => lhs -% x,
            3 => x -% lhs,
            4, 11 => lhs +% x,
            5 => lhs +% x +% carry,
            6 => lhs +% ~x +% carry,
            7 => x +% ~lhs +% carry,
            12 => lhs | x,
            13 => x,
            14 => lhs & ~x,
            15 => ~x,
        };
        if (d == 15) {
            s.r[15] = result & (if (s.cpsr & T != 0) @as(u32, 0xfffffffe) else 0xfffffffc);
            return if (reg) 4 else 3;
        }
        s.r[d] = result;
        return if (reg) 2 else 1;
    }
    const test_only = k >= 8 and k <= 11;
    if (test_only and !set) return s.undef();
    // Any data-processing op with S=1 and Rd=PC restores CPSR from SPSR in a
    // privileged mode. For TST/TEQ/CMP/CMN the comparison result is discarded and
    // execution continues at the next instruction; the restored flags win.
    const restore = set and d == 15 and hasSpsr(s.cpsr);
    const saved = if (restore) (try s.spsr()).* else 0;
    if (restore) _ = try bank(saved);
    const logic = k < 2 or (k >= 8 and k <= 9) or k >= 12;
    const reg = group == 0 and bit(o, 4);
    // Rs is sampled before the extra register-shift cycle, Rn and Rm after.
    const amount = if (reg) (if (rs == 15) pc else glitchReg(s, rs)) & 255 else imm;
    const lhs = if (reg and n == 15) a +% 4 else a;
    const x = if (group == 1) literal else s.shift(if (reg and m == 15) b +% 4 else b, kind, amount, reg, set and logic);
    if (group == 1 and rs != 0 and set and logic) s.flag(C, x & N != 0);
    const c = s.cpsr & C != 0;
    const result = switch (k) {
        0, 8 => lhs & x,
        1, 9 => lhs ^ x,
        2, 10 => s.add(lhs, ~x, true, set),
        3 => s.add(x, ~lhs, true, set),
        4, 11 => s.add(lhs, x, false, set),
        5 => s.add(lhs, x, c, set),
        6 => s.add(lhs, ~x, c, set),
        7 => s.add(x, ~lhs, c, set),
        12 => lhs | x,
        13 => x,
        14 => lhs & ~x,
        15 => ~x,
    };
    if (set and logic) _ = s.nz(result);
    if (!test_only) {
        s.r[d] = result;
        if (d == 15) {
            if (restore) try s.switchStatus(saved);
            s.r[15] &= if (s.cpsr & T != 0) @as(u32, 0xfffffffe) else 0xfffffffc;
            return if (reg) 4 else 3;
        }
    } else if (d == 15 and restore) {
        try s.switchStatus(saved);
    }
    return if (reg) 2 else 1;
}

inline fn thumb(s: *Cpu, bus: anytype, o: u32, pc: u32) !u8 {
    const d = o & 7;
    const n = o >> 3 & 7;
    const m = o >> 6 & 7;
    const h = o >> 8 & 7;
    const imm = o & 255;
    const off = o >> 6 & 31;
    const group = o >> 11;
    switch (group) {
        0...2 => s.r[d] = s.nz(s.shift(s.r[n], @truncate(o >> 11), off, false, true)),
        3 => {
            const y = s.r[n];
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
                        // The ARM7TDMI has no BLX register form: bit 7 is
                        // ignored and the encoding branches like BX.
                        if (o & 0x07 != 0) return s.undef();
                        return s.bx(b);
                    },
                }
                if (dest == 15) {
                    s.r[15] &= 0xfffffffe;
                    return 3;
                }
                return 1;
            }
            const x = s.r[d];
            const y = s.r[n];
            const c = s.cpsr & C != 0;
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
            if (k == 13) {
                const carry = if (mulFull(x, true)) multiplyCarrySimple(x) else multiplyCarryLo(y, x, 0);
                s.flag(C, carry);
                return mulCycles(x, true, false, false);
            }
            if (k == 7 or (k >= 2 and k <= 4)) return 2;
        },
        9 => s.r[h] = word(bus, (pc & 0xfffffffc) +% (imm * 4)),
        10, 11 => return s.transfer(bus, @truncate(o >> 9), d, s.r[n] +% s.r[m]),
        12 => return s.transfer(bus, 0, d, s.r[n] +% (off * 4)),
        13 => return s.transfer(bus, 4, d, s.r[n] +% (off * 4)),
        14 => return s.transfer(bus, 2, d, s.r[n] +% off),
        15 => return s.transfer(bus, 6, d, s.r[n] +% off),
        16 => return s.transfer(bus, 1, d, s.r[n] +% (off * 2)),
        17 => return s.transfer(bus, 5, d, s.r[n] +% (off * 2)),
        18 => return s.transfer(bus, 0, h, s.r[13] +% (imm * 4)),
        19 => return s.transfer(bus, 4, h, s.r[13] +% (imm * 4)),
        20, 21 => s.r[h] = (if (bit(o, 11)) s.r[13] else pc & 0xfffffffc) +% (imm * 4),
        22, 23 => {
            if (o & 0xff00 == 0xb000) {
                const delta = (o & 127) * 4;
                s.r[13] = if (bit(o, 7)) s.r[13] -% delta else s.r[13] +% delta;
                return 1;
            }
            if (o & 0xf600 != 0xb400) return s.undef();
            const pop = bit(o, 11);
            var list: u16 = @truncate(imm);
            if (bit(o, 8)) list |= if (pop) @as(u16, 0x8000) else @as(u16, 0x4000);
            return s.block(bus, 13, list, pop, pop, !pop, true, false);
        },
        24, 25 => return s.block(bus, h, @truncate(imm), bit(o, 11), true, false, true, false),
        26, 27 => {
            const k: u4 = @truncate(o >> 8);
            if (k == 15) return s.swi(bus, @truncate(o));
            if (k == 14) return s.undef();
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
        else => return s.undef(),
    }
    return if (group == 9) 3 else 1;
}

/// Pre-decoded Thumb operation helpers used by `Gba.runCachedStraight`. They
/// mirror the corresponding `thumb()` cases exactly without opcode decoding.
pub inline fn thumbShiftImmOp(s: *Cpu, d: u32, n: u32, kind: u2, off: u32) void {
    s.r[d] = s.nz(s.shift(s.r[n], kind, off, false, true));
}

pub inline fn thumbAddSubOp(s: *Cpu, d: u32, n: u32, m: u32, imm_form: bool, sub: bool) void {
    const y = s.r[n];
    const b = if (imm_form) m else s.r[m];
    s.r[d] = s.add(y, if (sub) ~b else b, sub, true);
}

pub inline fn thumbAluLowOp(s: *Cpu, d: u32, n: u32, k: u4) u8 {
    const x = s.r[d];
    const y = s.r[n];
    const c = s.cpsr & C != 0;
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
    if (k == 13) {
        const carry = if (mulFull(x, true)) multiplyCarrySimple(x) else multiplyCarryLo(y, x, 0);
        s.flag(C, carry);
        return mulCycles(x, true, false, false);
    }
    if (k == 7 or (k >= 2 and k <= 4)) return 2;
    return 1;
}

/// High-register ADD/CMP/MOV with a non-PC destination (PC writes stay on the
/// baseline decoder so the branch-refill path is unchanged).
pub inline fn thumbHiOp(s: *Cpu, dest: u32, src: u32, kind: u32, pc_arg: u32) void {
    const a = s.r[dest];
    const b = if (src == 15) pc_arg else s.r[src];
    switch (kind) {
        0 => s.r[dest] = a +% b,
        1 => _ = s.add(a, ~b, true, true),
        2 => s.r[dest] = b,
        else => unreachable,
    }
}

/// Thumb block transfer with writeback (push/pop, LDMIA/STMIA) for the cached
/// executor. Mirrors `block()` with `special = false` and a Thumb caller: no
/// user-bank or SPSR paths are reachable, and the base is never r15. Returns
/// the same cycle count as `block()`, with every access charged through `bus`.
pub inline fn thumbBlockOp(s: *Cpu, bus: anytype, n: u32, list_in: u16, load: bool, up: bool, pre: bool, wb: bool) u8 {
    // Empty lists transfer just PC but address and write back as 64 bytes.
    const list: u16 = if (list_in == 0) 0x8000 else list_in;
    const count: u8 = @popCount(list);
    const size: u32 = if (list_in == 0) 64 else @as(u32, count) * 4;
    const base = s.r[n];
    const end = if (up) base +% size else base -% size;
    var a = if (up) base else end;
    if (pre == up) a +%= 4;
    var left = list;
    const pc_offset: u32 = if (s.cpsr & T != 0) 4 else 8;
    while (left != 0) : (left &= left - 1) {
        const d = @ctz(left);
        if (load) {
            s.r[d] = bus.read32(a & 0xfffffffc);
        } else {
            const value = if (d == 15) s.r[15] +% pc_offset else if (wb and d == n and left != list) end else s.r[d];
            bus.write32(a & 0xfffffffc, value);
        }
        a +%= 4;
    }
    const loads_base = load and bit(list, @truncate(n));
    if (wb and !loads_base) s.r[n] = end;
    if (load and bit(list, 15)) {
        s.r[15] &= 0xfffffffe;
        return count + 4;
    }
    return count + @as(u8, if (load) 2 else 1);
}

/// Executes one instruction in the current instruction set, returning its cost
/// in CPU cycles. Errors propagate, with r15 restored so the instruction retries.
pub fn step(s: *Cpu, bus: anytype) !u8 {
    return if (s.cpsr & T != 0) s.stepMode(bus, true) else s.stepMode(bus, false);
}

/// Executes one instruction with the decoder picked by `is_thumb`, ignoring the
/// CPSR T bit. The bus supplies `fetch` when present, else the word/halfword
/// accessors; returns the same errors and cycles as `step`.
pub inline fn stepMode(s: *Cpu, bus: anytype, comptime is_thumb: bool) !u8 {
    const pc = s.r[15];
    errdefer s.r[15] = pc;
    if (is_thumb) {
        s.ldm_glitch = false;
        s.ldm_glitch_read = false;
        const next = pc +% 2;
        s.r[15] = next;
        return s.thumb(bus, if (@hasDecl(@TypeOf(bus.*), "fetch")) bus.fetch(u16, pc) else bus.read16(pc), next +% 2);
    }
    s.ldm_glitch_read = s.ldm_glitch;
    s.ldm_glitch = false;
    errdefer s.ldm_glitch = false;
    defer s.ldm_glitch_read = false;
    const next = pc +% 4;
    s.r[15] = next;
    return s.arm(bus, if (@hasDecl(@TypeOf(bus.*), "fetch")) bus.fetch(u32, pc) else bus.read32(pc), next +% 4);
}

const TestBus = struct {
    data: [256]u8 = @splat(0),
    prefetch_value: u32 = 0,
    pub fn openBusValue(b: *TestBus) u32 {
        return b.prefetch_value;
    }
    fn read8(b: *TestBus, a: u32) u8 {
        return b.data[a & 255];
    }
    fn read16(b: *TestBus, addr: u32) u16 {
        const a = addr & 0xfffffffe;
        return @as(u16, b.read8(a)) | (@as(u16, b.read8(a +% 1)) << 8);
    }
    fn read32(b: *TestBus, addr: u32) u32 {
        const a = addr & 0xfffffffc;
        return @as(u32, b.read16(a)) | (@as(u32, b.read16(a +% 2)) << 16);
    }
    fn write8(b: *TestBus, a: u32, v: u8) void {
        b.data[a & 255] = v;
    }
    fn write16(b: *TestBus, addr: u32, v: u16) void {
        const a = addr & 0xfffffffe;
        b.write8(a, @truncate(v));
        b.write8(a +% 1, @truncate(v >> 8));
    }
    fn write32(b: *TestBus, addr: u32, v: u32) void {
        const a = addr & 0xfffffffc;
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
    // User/System have no architectural SPSR; this low-level accessor yields
    // saved[0], while MRS mirrors CPSR and MSR ignores SPSR writes.
    try std.testing.expectEqual(@as(u32, 0), (try s.spsr()).*);
}

test "LDM^ glitch reads banked registers ORed with user values and accumulating MUL uses raw operands" {
    var s: Cpu = .{ .cpsr = 0x11 };
    var bus: TestBus = .{};
    s.r[1] = 0x80;
    s.r[8] = 0x1248;
    s.r[9] = 0x8421;
    s.r[10] = 0x0f;
    bus.write32(0x80, 0x00002481);
    bus.write32(0x84, 0x00004218);
    bus.write32(0x88, 0x000000f0);
    bus.write32(0, 0xE8D10700); // ldm r1, {r8,r9,r10}^
    bus.write32(4, 0xE022A998); // mla r2, r8, r9, r10
    _ = try s.step(&bus);
    try std.testing.expectEqual(@as(u32, 0x1248), s.r[8]);
    _ = try s.step(&bus);
    // Product operands are raw; only the accumulate register (r10) is ORed.
    try std.testing.expectEqual(@as(u32, 0x096f7c47), s.r[2]);
    try std.testing.expectEqual(@as(u32, 0x1248), s.r[8]);
}

test "MSR forces the upper mode bit and System SPSR accesses mirror CPSR" {
    var s: Cpu = .{};
    var bus: TestBus = .{};
    s.cpsr = 0x1f;
    s.r[2] = 0x17;
    bus.write32(0, 0xE161F002); // msr spsr_c, r2 (System: ignored)
    _ = try s.step(&bus);
    try std.testing.expectEqual(@as(u32, 0x1f), s.cpsr & 0xff);
    try std.testing.expectEqual(@as(u32, 0), s.saved[0]);
    bus.write32(4, 0xE14F1000); // mrs r1, spsr (System: reads CPSR)
    _ = try s.step(&bus);
    try std.testing.expectEqual(@as(u32, 0x1f), s.r[1] & 0xff);
    s.r[2] = 0x03;
    bus.write32(8, 0xE121F002); // msr cpsr_c, r2 -> supervisor mode 0x13
    _ = try s.step(&bus);
    try std.testing.expectEqual(@as(u32, 0x13), s.cpsr & 0xff);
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

test "empty ARM STM uses all four address modes with one PC transfer" {
    for ([_]u32{ 0xe8a00000, 0xe9a00000, 0xe8200000, 0xe9200000 }, [_]u32{ 128, 132, 68, 64 }) |op, addr| {
        var s: Cpu = .{};
        var bus: TestBus = .{};
        s.r[0] = 129;
        bus.write32(0, op);
        _ = try s.step(&bus);
        try std.testing.expectEqual(0x0800000c, bus.read32(addr));
        try std.testing.expectEqual(if (addr >= 128) @as(u32, 193) else 65, s.r[0]);
    }
}

test "empty Thumb push and pop transfer PC and preserve state" {
    var s: Cpu = .{};
    var bus: TestBus = .{};
    s.cpsr |= T;
    s.r[13] = 192;
    bus.write16(0, 0xb400);
    bus.write16(2, 0xbc00);
    _ = try s.step(&bus);
    try std.testing.expect(s.r[13] == 128 and bus.read32(128) == 0x08000006);
    bus.write32(128, 0x1237);
    try std.testing.expectEqual(5, try s.step(&bus));
    try std.testing.expect(s.r[13] == 192 and s.r[15] == 0x1236 and s.cpsr & T != 0);
}

test "register shifts sample PC and use the low byte of the shift count" {
    var s: Cpu = .{};
    var bus: TestBus = .{};
    s.r[1] = 256;
    s.cpsr |= C;
    bus.write32(0, 0xe09f011f); // adds r0, pc, pc, lsl r1
    bus.write32(4, 0xe1b02060); // movs r2, r0, rrx
    try std.testing.expectEqual(2, try s.step(&bus));
    try std.testing.expectEqual(0x10000018, s.r[0]);
    s.cpsr |= C;
    _ = try s.step(&bus);
    try std.testing.expect(s.r[2] == 0x8800000c and s.cpsr & C == 0);
    try std.testing.expect(s.shift(1, 0, 32, true, true) == 0 and s.cpsr & C != 0);
    try std.testing.expect(s.shift(N, 1, 33, true, true) == 0 and s.cpsr & C == 0);
    try std.testing.expect(s.shift(N, 2, 255, true, true) == 0xffffffff and s.cpsr & C != 0);
    try std.testing.expect(s.shift(1, 3, 32, true, true) == 1 and s.cpsr & C == 0);
}

test "signed and unsigned long multiply termination, accumulation and Thumb operand order" {
    var s: Cpu = .{};
    var bus: TestBus = .{};
    s.r[0] = 2;
    s.r[1] = 0xffffffff;
    bus.write32(0, 0xe0d32190); // smulls r2,r3,r0,r1
    bus.write32(4, 0xe0b32190); // umlals r2,r3,r0,r1
    try std.testing.expectEqual(3, try s.step(&bus));
    try std.testing.expect(s.r[2] == 0xfffffffe and s.r[3] == 0xffffffff and s.cpsr & N != 0);
    try std.testing.expectEqual(7, try s.step(&bus));
    try std.testing.expect(s.r[2] == 0xfffffffc and s.r[3] == 1 and s.cpsr & (N | Z) == 0);
    s.cpsr |= T;
    s.r[0] = 0x1000000;
    bus.write16(8, 0x4348); // mul r0,r1
    try std.testing.expectEqual(5, try s.step(&bus));
    try std.testing.expectEqual(0xff000000, s.r[0]);
}

test "undefined instruction saves next PC and returns in the original state" {
    for ([_]u32{ 0xe7f000f0, 0xee000010, 0xde00, 0xe800 }) |opcode| {
        var s: Cpu = .{};
        var bus: TestBus = .{};
        const narrow = opcode <= 0xffff;
        const next: u32 = if (narrow) 0x08000002 else 0x08000004;
        if (narrow) s.cpsr |= T;
        const old = s.cpsr;
        bus.write32(0, opcode);
        bus.write32(4, 0xe1b0f00e); // movs pc,lr
        try std.testing.expectEqual(3, try s.step(&bus));
        try std.testing.expect(s.r[15] == 4 and s.r[14] == next and s.cpsr == 0x9b);
        try s.irq();
        try std.testing.expect(s.cpsr == 0x9b and (try s.spsr()).* == old);
        _ = try s.step(&bus);
        try std.testing.expect(s.r[15] == next and s.cpsr == old);
    }
}

test "unpredictable ARM encodings take undefined instead of aborting" {
    const opcodes = [_]u32{
        0xe89f0001, // ldmia pc, {r0}: PC as base is unpredictable.
        0xe7f000f0, // permanently undefined encoding space.
    };
    for (opcodes) |opcode| {
        var s: Cpu = .{};
        var bus: TestBus = .{};
        bus.write32(0, opcode);
        const old = s.cpsr;
        try std.testing.expectEqual(@as(u8, 3), try s.step(&bus));
        try std.testing.expectEqual(@as(u32, 4), s.r[15]);
        try std.testing.expectEqual(@as(u32, 0x1b), s.cpsr & 0x1f);
        try std.testing.expectEqual(@as(u32, 0x08000004), s.r[14]);
        try std.testing.expectEqual(old, (try s.spsr()).*);
    }
}

test "comparison with PC and S restores CPSR from SPSR without branching" {
    // CMP pc, pc in FIQ mode returns to System via SPSR_fiq. The zero comparison
    // result is discarded and execution continues at the next instruction.
    var s: Cpu = .{};
    var bus: TestBus = .{};
    s.r[8] = 32;
    try s.switchStatus(0x11);
    s.r[8] = 64;
    s.saved[1] = 0x1f;
    bus.write32(0, 0xe15ff000); // cmp pc, pc
    try std.testing.expectEqual(@as(u8, 1), try s.step(&bus));
    try std.testing.expectEqual(@as(u32, 0x1f), s.cpsr & 0x3f);
    try std.testing.expectEqual(@as(u32, 32), s.r[8]);
    try std.testing.expectEqual(@as(u32, 0x08000004), s.r[15]);
    // Outside a mode with an SPSR there is no restore: PC still flows and the
    // comparison flags apply.
    var sys: Cpu = .{};
    var sys_bus: TestBus = .{};
    sys.r[0] = 0x08000008; // cmp pc, r0 compares the pipelined PC with itself
    sys_bus.write32(0, 0xe15ff000);
    try std.testing.expectEqual(@as(u8, 1), try sys.step(&sys_bus));
    try std.testing.expectEqual(@as(u32, 0x1f), sys.cpsr & 0x1f);
    try std.testing.expect(sys.cpsr & Z != 0 and sys.cpsr & N == 0);
    try std.testing.expectEqual(@as(u32, 0x08000004), sys.r[15]);
}

test "multiply PC operands, ignored destinations, RdLo==RdHi and bit 22" {
    // mul pc, r0, r1: the PC write is dropped and execution continues.
    var s: Cpu = .{ .cpsr = 0x1f };
    var bus: TestBus = .{};
    s.r[0] = 3;
    s.r[1] = 4;
    bus.write32(0, 0xe00f0190);
    try std.testing.expectEqual(@as(u8, 2), try s.step(&bus));
    try std.testing.expectEqual(@as(u32, 0x08000004), s.r[15]);
    // umull r1, r1, r0, r0: the high word is written last and wins.
    var l: Cpu = .{ .cpsr = 0x1f };
    var lbus: TestBus = .{};
    l.r[0] = 0xffffffff;
    lbus.write32(0, 0xe0811090);
    _ = try l.step(&lbus);
    try std.testing.expectEqual(@as(u32, 0xfffffffe), l.r[1]);
    try std.testing.expectEqual(@as(u32, 0x08000004), l.r[15]);
    // Bit 22 is ignored by the MUL decoder: 0xE0400091 is mul r0, r1, r0 too.
    var b: Cpu = .{ .cpsr = 0x1f };
    var bbus: TestBus = .{};
    b.r[0] = 0xfffffffc;
    b.r[1] = 8;
    bbus.write32(0, 0xe0400091);
    _ = try b.step(&bbus);
    try std.testing.expectEqual(@as(u32, 0xffffffe0), b.r[0]);
    // mul r1, r3, pc: the PC multiplier reads as instruction address + 8.
    var p: Cpu = .{ .cpsr = 0x1f };
    var pbus: TestBus = .{};
    p.r[3] = 5;
    pbus.write32(0, 0xe0013f93);
    _ = try p.step(&pbus);
    try std.testing.expectEqual(@as(u32, 5 * 0x08000008), p.r[1]);
}

test "SWP ignores reserved bits and supports PC operands and PC destination" {
    // Bit 22 selects SWPB; bits 23, 21 and 20 are ignored by the decoder.
    var s: Cpu = .{ .cpsr = 0x1f };
    var bus: TestBus = .{};
    s.r[0] = 0x11;
    s.r[1] = 0x42;
    s.r[11] = 0x80;
    bus.write8(0x80, 0x7f);
    bus.write32(0, 0xe1fb1090); // swpb r1, r0, [r11] with bits 23/21/20 set
    _ = try s.step(&bus);
    try std.testing.expectEqual(@as(u32, 0x7f), s.r[1]);
    try std.testing.expectEqual(@as(u8, 0x11), bus.read8(0x80));
    // swp r2, pc, [mem]: the stored PC value is instruction address + 12.
    var p: Cpu = .{ .cpsr = 0x1f };
    var pbus: TestBus = .{};
    p.r[11] = 0x80;
    pbus.write32(0x80, 0x12345678);
    pbus.write32(0, 0xe10b209f);
    _ = try p.step(&pbus);
    try std.testing.expectEqual(@as(u32, 0x12345678), p.r[2]);
    try std.testing.expectEqual(@as(u32, 0x0800000c), pbus.read32(0x80));
    // swp r1, r0, pc: the PC address operand is instruction address + 8.
    var b: Cpu = .{ .cpsr = 0x1f };
    var bbus: TestBus = .{};
    b.r[0] = 0xaa;
    bbus.write32(0x08, 0xdeadbeef);
    bbus.write32(0, 0xe10f1090);
    _ = try b.step(&bbus);
    try std.testing.expectEqual(@as(u32, 0xdeadbeef), b.r[1]);
    try std.testing.expectEqual(@as(u32, 0x08000004), b.r[15]);
    // swp pc, r0, [mem]: the loaded word becomes the next fetch address.
    var l: Cpu = .{ .cpsr = 0x1f };
    var lbus: TestBus = .{};
    l.r[0] = 0x55;
    l.r[11] = 0x80;
    lbus.write32(0x80, 0x08000060);
    lbus.write32(0, 0xe10bf090);
    _ = try l.step(&lbus);
    try std.testing.expectEqual(@as(u32, 0x08000060), l.r[15]);
    try std.testing.expectEqual(@as(u32, 0x55), lbus.read32(0x80));
}

test "halfword PC base writeback adds 4 and STRH of PC stores instruction address + 12" {
    // ldrh r0, [pc, 4]! at 0x08000040 reads [0x4c] and writes PC = 0x4c + 4.
    var s: Cpu = .{ .cpsr = 0x1f };
    var bus: TestBus = .{};
    bus.write32(0, 0xe1ff00b4);
    bus.write16(0x0c, 0x1234);
    try std.testing.expectEqual(@as(u8, 3), try s.step(&bus));
    try std.testing.expectEqual(@as(u32, 0x1234), s.r[0]);
    try std.testing.expectEqual(@as(u32, 0x08000010), s.r[15]);
    // strh pc, [r11] stores instruction address + 12.
    var st: Cpu = .{ .cpsr = 0x1f };
    var stbus: TestBus = .{};
    st.r[11] = 0x80;
    stbus.write32(0, 0xe1cbf0b0); // strh pc, [r11, #0]
    _ = try st.step(&stbus);
    try std.testing.expectEqual(@as(u16, 0x000c), stbus.read16(0x80));
    // L=0 signed halfword/byte encodings are plain STRH/STRB.
    var h: Cpu = .{ .cpsr = 0x1f };
    var hbus: TestBus = .{};
    h.r[11] = 0x80;
    h.r[2] = 0x42;
    hbus.write32(0x80, 0xffffffff);
    hbus.write32(0, 0xe1cb20f0); // strsh r2, [r11, #0]
    _ = try h.step(&hbus);
    try std.testing.expectEqual(@as(u32, 0xffff0042), hbus.read32(0x80));
    // Plain LDRH/LDRSH with an immediate offset take the halfword transfer lanes.
    var uh: Cpu = .{ .cpsr = 0x1f };
    var uhbus: TestBus = .{};
    uh.r[11] = 0x80;
    uhbus.write16(0x80, 0x8001);
    uhbus.write32(0, 0xe1db00b0); // ldrh r0, [r11, #0]
    _ = try uh.step(&uhbus);
    try std.testing.expectEqual(@as(u32, 0x00008001), uh.r[0]);
    var sh: Cpu = .{ .cpsr = 0x1f };
    var shbus: TestBus = .{};
    sh.r[11] = 0x80;
    shbus.write16(0x80, 0x8001);
    shbus.write32(0, 0xe1db00f0); // ldrsh r0, [r11, #0]
    _ = try sh.step(&shbus);
    try std.testing.expectEqual(@as(u32, 0xffff8001), sh.r[0]);
    var b: Cpu = .{ .cpsr = 0x1f };
    var bbus: TestBus = .{};
    b.r[11] = 0x80;
    b.r[2] = 0xffffffbd;
    bbus.write32(0x80, 0xffffffff);
    bbus.write32(0, 0xe1cb20d0); // strsb r2, [r11, #0]
    _ = try b.step(&bbus);
    try std.testing.expectEqual(@as(u32, 0xffffffbd), bbus.read32(0x80));
}

test "word transfers with PC base write the adjusted address back to PC" {
    var s: Cpu = .{ .cpsr = 0x1f };
    var bus: TestBus = .{};
    s.r[0] = 0x12345678;
    bus.write32(0, 0xe5af0004); // str r0, [pc, #4]! at 0x08000000
    try std.testing.expectEqual(@as(u8, 2), try s.step(&bus));
    try std.testing.expectEqual(@as(u32, 0x0800000c), s.r[15]);
    try std.testing.expectEqual(@as(u32, 0x12345678), bus.read32(0x0c));
    var l: Cpu = .{ .cpsr = 0x1f };
    var lbus: TestBus = .{};
    lbus.write32(0x0c, 0x12345678);
    lbus.write32(0, 0xe5bf0004); // ldr r0, [pc, #4]!
    try std.testing.expectEqual(@as(u8, 3), try l.step(&lbus));
    try std.testing.expectEqual(@as(u32, 0x12345678), l.r[0]);
    try std.testing.expectEqual(@as(u32, 0x0800000c), l.r[15]);
    // Post-indexed: str r0, [pc], #4 writes back (instr + 8) + 4 to PC.
    var p: Cpu = .{ .cpsr = 0x1f };
    var pbus: TestBus = .{};
    p.r[0] = 0x99;
    pbus.write32(0, 0xe4af0004);
    _ = try p.step(&pbus);
    try std.testing.expectEqual(@as(u32, 0x0800000c), p.r[15]);
}

test "Thumb 0x4780 branches like BX and ARM BX ignores bits 5 and 6" {
    var t: Cpu = .{ .cpsr = 0x3f };
    var tbus: TestBus = .{};
    t.r[0] = 0x08000040;
    tbus.write16(0, 0x4780);
    try std.testing.expectEqual(@as(u8, 3), try t.step(&tbus));
    try std.testing.expectEqual(@as(u32, 0x08000040), t.r[15]);
    try std.testing.expect(t.cpsr & T == 0);
    var a: Cpu = .{ .cpsr = 0x1f };
    var abus: TestBus = .{};
    a.r[0] = 0x08000040;
    abus.write32(0, 0xe12fff30);
    try std.testing.expectEqual(@as(u8, 3), try a.step(&abus));
    try std.testing.expectEqual(@as(u32, 0x08000040), a.r[15]);
    try std.testing.expect(a.cpsr & T == 0);
}

test "CP14 MRC reads the prefetched bus word and MCR is a no-op" {
    // MRC p14, 0, r0, c0, c0, 0 returns the word the pipeline has prefetched.
    var s: Cpu = .{ .cpsr = 0x1f };
    var bus: TestBus = .{ .prefetch_value = 0xe20330ff };
    bus.write32(0, 0xee100e10);
    try std.testing.expectEqual(@as(u8, 3), try s.step(&bus));
    try std.testing.expectEqual(@as(u32, 0xe20330ff), s.r[0]);
    // With Rd = PC the four condition flags come from the loaded value.
    var f: Cpu = .{ .cpsr = 0x1f };
    var fbus: TestBus = .{ .prefetch_value = 0xe20330ff };
    fbus.write32(0, 0xee11fe10);
    _ = try f.step(&fbus);
    try std.testing.expectEqual(@as(u32, 0x08000004), f.r[15]);
    try std.testing.expect(f.cpsr & (N | Z | C | V) == (N | Z | C));
    // MCR p14, 0, r1, c1, c0, 0 updates nothing visible and continues.
    var m: Cpu = .{ .cpsr = 0x1f };
    var mbus: TestBus = .{};
    m.r[1] = 0x12345678;
    mbus.write32(0, 0xee011e10);
    try std.testing.expectEqual(@as(u8, 2), try m.step(&mbus));
    try std.testing.expectEqual(@as(u32, 0x12345678), m.r[1]);
    try std.testing.expectEqual(@as(u32, 0x08000004), m.r[15]);
    // Other coprocessor numbers still take the undefined-instruction trap.
    var u: Cpu = .{ .cpsr = 0x1f };
    var ubus: TestBus = .{};
    ubus.write32(0, 0xee100010);
    _ = try u.step(&ubus);
    try std.testing.expectEqual(@as(u32, 0x1b), u.cpsr & 0x1f);
    try std.testing.expectEqual(@as(u32, 0x08000004), u.r[14]);
}

test "user-mode SPSR reads mirror CPSR and bad modes use the user bank" {
    var s: Cpu = .{ .cpsr = 0x10 };
    var bus: TestBus = .{};
    s.saved[0] = 0x12345678;
    bus.write32(0, 0xe14f0000); // mrs r0, spsr in User mode: reads CPSR
    _ = try s.step(&bus);
    try std.testing.expectEqual(@as(u32, 0x10), s.r[0]);
    // movs pc, lr in User mode is a plain PC write, not a CPSR restore.
    s.r[14] = 0x1236;
    bus.write32(4, 0xe1b0f00e);
    _ = try s.step(&bus);
    try std.testing.expectEqual(@as(u32, 0x1234), s.r[15]);
    try std.testing.expectEqual(@as(u32, 0x10), s.cpsr & 0x1f);
    // Writing an unarchitected mode number keeps the value without faulting;
    // the reference maps it to the unbanked (user) register set.
    try s.switchStatus(0x1e);
    try std.testing.expectEqual(@as(u32, 0x1e), s.cpsr & 0x1f);
    _ = try s.spsr();
}

test "failed condition suppresses undefined and NV instructions" {
    var s: Cpu = .{};
    var bus: TestBus = .{};
    bus.write32(0, 0x07f000f0);
    bus.write32(4, 0xffffffff);
    try std.testing.expectEqual(1, try s.step(&bus));
    try std.testing.expectEqual(1, try s.step(&bus));
    try std.testing.expect(s.cpsr == 0x1f and s.r[15] == 0x08000008);
}

test "long multiply S takes C from the Booth carry-save adder" {
    const Case = struct { opcode: u32, a: u32, b: u32, carry: bool, hi: u32 };
    const cases = [_]Case{
        // UMULLS 1 * 1 -> 0:00000001, C clear.
        .{ .opcode = 0xe0932190, .a = 1, .b = 1, .carry = false, .hi = 0 },
        // UMULLS -1 * -1 -> FFFFFFFE:00000001, C set.
        .{ .opcode = 0xe0932190, .a = 0xffffffff, .b = 0xffffffff, .carry = true, .hi = 0xfffffffe },
        // SMULLS 0 * INT_MIN -> 0, C set even though result is zero.
        .{ .opcode = 0xe0d32190, .a = 0, .b = 0x80000000, .carry = true, .hi = 0 },
        // SMULLS INT_MIN * 1 -> FFFFFFFF:80000000, C clear.
        .{ .opcode = 0xe0d32190, .a = 0x80000000, .b = 1, .carry = false, .hi = 0xffffffff },
        // SMULLS 0x7FFFFFFF * -1 -> FFFFFFFF:80000001, C clear.
        .{ .opcode = 0xe0d32190, .a = 0x7fffffff, .b = 0xffffffff, .carry = false, .hi = 0xffffffff },
    };
    for (cases) |v| {
        var s: Cpu = .{ .cpsr = 0x1f };
        var bus: TestBus = .{};
        s.r[0] = v.a;
        s.r[1] = v.b;
        bus.write32(0, v.opcode);
        _ = try s.step(&bus);
        try std.testing.expectEqual(v.carry, s.cpsr & C != 0);
        try std.testing.expect(s.cpsr & V == 0);
        try std.testing.expectEqual(v.hi, s.r[3]);
    }
}

test "ARM S=1 data processing fast lane: arithmetic flags, shifter carry and test ops" {
    var s: Cpu = .{};
    var bus: TestBus = .{};
    // adds r0, r1, r2: signed overflow without carry out.
    s.r[1] = 0x7fffffff;
    s.r[2] = 1;
    bus.write32(0, 0xe0910002);
    _ = try s.step(&bus);
    try std.testing.expectEqual(@as(u32, 0x80000000), s.r[0]);
    try std.testing.expect(s.cpsr & (N | Z | C | V) == N | V);
    // adds r0, r1, r2, lsl #1: the adder produces zero and replaces the shifter
    // carry with its own carry-out, so C is clear (Z only).
    s.r[1] = 0;
    s.r[2] = 0x80000000;
    bus.write32(4, 0xe0910082);
    _ = try s.step(&bus);
    try std.testing.expectEqual(@as(u32, 0), s.r[0]);
    try std.testing.expect(s.cpsr & (N | Z | C | V) == Z);
    // movs r0, #0xff, ror #2 -> 0xc000003f; rotated-immediate carry sets N|C.
    bus.write32(8, 0xe3b001ff);
    _ = try s.step(&bus);
    try std.testing.expectEqual(@as(u32, 0xc000003f), s.r[0]);
    try std.testing.expect(s.cpsr & (N | Z | C | V) == N | C);
    // subs r3, r4, r5, lsr #1 with r4=0, r5=1: shift carry makes 0 - 0 with C=1.
    s.r[4] = 0;
    s.r[5] = 1;
    bus.write32(12, 0xe05430a1);
    _ = try s.step(&bus);
    try std.testing.expectEqual(@as(u32, 0), s.r[3]);
    try std.testing.expect(s.cpsr & (N | Z | C | V) == Z | C);
    // tst r1, r2, lsr r3 with r3=32 shifts out all bits and leaves the last
    // shifted-out bit (bit 31) in C. TST discards the result and does not write Rd.
    s.r[1] = 0;
    s.r[2] = 0x80000000;
    s.r[3] = 32;
    bus.write32(16, 0xe1110332);
    _ = try s.step(&bus);
    try std.testing.expectEqual(@as(u32, 0xc000003f), s.r[0]);
    try std.testing.expect(s.cpsr & (N | Z | C | V) == Z | C);
    // adds r0, pc, #4 at instruction address 0x08000014 reads the pipelined
    // PC (0x0800001c) and writes 0x08000020.
    bus.write32(20, 0xe29f0004);
    _ = try s.step(&bus);
    try std.testing.expectEqual(@as(u32, 0x08000020), s.r[0]);
    try std.testing.expect(s.cpsr & (N | Z | C | V) == 0);
    // movs r4, r2, lsl #1: r4 = 0 sets Z, and the logical shift's carry-out
    // (bit 31 of r2) lands in C.
    s.r[2] = 0x80000000;
    bus.write32(24, 0xe1b04082);
    _ = try s.step(&bus);
    try std.testing.expectEqual(@as(u32, 0), s.r[4]);
    try std.testing.expect(s.cpsr & (N | Z | C | V) == Z | C);
    // adcs r0, r1, r4 consumes that carry: 0 + 0 + 1 = 1, all flags clear.
    s.r[1] = 0;
    bus.write32(28, 0xe0b10004);
    _ = try s.step(&bus);
    try std.testing.expectEqual(@as(u32, 1), s.r[0]);
    try std.testing.expect(s.cpsr & (N | Z | C | V) == 0);
}

test "cached Thumb block helper matches block() for push, pop, LDM and STM" {
    const Case = struct { list: u16, load: bool, up: bool, pre: bool, wb: bool, n: u32 };
    const cases = [_]Case{
        .{ .list = 0x4005, .load = false, .up = false, .pre = true, .wb = true, .n = 13 }, // push {r0,r2,lr}
        .{ .list = 0x8012, .load = true, .up = true, .pre = false, .wb = true, .n = 13 }, // pop {r1,r4,pc}
        .{ .list = 0x0009, .load = true, .up = true, .pre = false, .wb = true, .n = 1 }, // ldmia r1!, {r0,r3}
        .{ .list = 0x0009, .load = false, .up = true, .pre = false, .wb = true, .n = 1 }, // stmia r1!, {r0,r3}
        .{ .list = 0x0000, .load = false, .up = false, .pre = true, .wb = true, .n = 13 }, // empty push -> PC
        .{ .list = 0x0000, .load = true, .up = true, .pre = false, .wb = true, .n = 13 }, // empty pop -> PC
    };
    for (cases) |v| {
        var a: Cpu = .{};
        var b: Cpu = .{};
        var ba: TestBus = .{};
        var bb: TestBus = .{};
        a.cpsr |= T;
        a.r[0] = 0x11;
        a.r[1] = 0x60;
        a.r[2] = 0x22;
        a.r[3] = 0x33;
        a.r[4] = 0x44;
        a.r[13] = 0xc0;
        a.r[14] = 0x08000008;
        a.r[15] = 0x08000020;
        b.r = a.r;
        b.cpsr = a.cpsr;
        for (0..256) |i| ba.data[i] = @truncate(i * 3 + 1);
        bb.data = ba.data;
        const ca = try a.block(&ba, v.n, v.list, v.load, v.up, v.pre, v.wb, false);
        const cb = b.thumbBlockOp(&bb, v.n, v.list, v.load, v.up, v.pre, v.wb);
        try std.testing.expectEqual(ca, cb);
        try std.testing.expectEqualSlices(u32, a.r[0..], b.r[0..]);
        try std.testing.expectEqual(a.cpsr, b.cpsr);
        try std.testing.expectEqualSlices(u8, ba.data[0..], bb.data[0..]);
    }
}
