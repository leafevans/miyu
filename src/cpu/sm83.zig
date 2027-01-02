// SPDX-License-Identifier: MPL-2.0
//! SM83 CPU core shared by GB and GBC. Owns register/interrupt state, fetches
//! bytes through the caller's bus, and returns T-cycles from `step`. Opcode
//! timing can lengthen when the bus inserts idle cycles.
const Cpu = @This();
const builtin = @import("builtin");
const Z: u8 = 0x80;
const N: u8 = 0x40;
const H: u8 = 0x20;
const C: u8 = 0x10;

/// Program counter; post-boot entry is 0x0100 and `fetch` increments it per byte.
pc: u16 = 0x100,
/// Stack pointer; push decrements before writing, pop reads then adds two.
sp: u16 = 0xfffe,
/// Accumulator.
a: u8 = 1,
/// Flags: Z, N, H, C in bits 7-4; POP AF discards the low nibble.
f: u8 = 0xb0,
/// BC register pair (B high byte, C low byte).
bc: u16 = 0x13,
/// DE register pair (D high byte, E low byte).
de: u16 = 0xd8,
/// HL register pair (H high byte, L low byte).
hl: u16 = 0x14d,
/// Interrupt master enable; EI sets it after one more instruction.
ime: bool = false,
/// Set by EI; IME set after the next instruction unless DI.
enable_next: bool = false,
/// HALT state; any enabled pending interrupt clears it, IME or not.
halted: bool = false,
/// HALT bug: the next instruction fetch omits the usual PC increment.
halt_bug: bool = false,
/// True if initialised in CGB post-boot state.
cgb_mode: bool = false,

/// Returns a CPU in DMG or CGB post-boot register state. The caller supplies the
/// bus on every `step`; the core borrows no memory.
pub fn init(cgb: bool) Cpu {
    if (!cgb) return .{};
    return .{ .a = 0x11, .f = Z, .bc = 0, .de = 0xff56, .hl = 0xd, .cgb_mode = true };
}

/// CPU in the post-boot register state for the given hardware and mode. A CGB
/// running a DMG-only cart in compat mode leaves A/F as the CGB boot ROM does,
/// but sets DE=0x0008, HL=0x007C and doesn't record CGB mode.
pub fn initModel(cgb_hw: bool, cgb_mode: bool) Cpu {
    if (!cgb_hw) return .{};
    if (cgb_mode) return init(true);
    return .{ .a = 0x11, .f = Z, .bc = 0, .de = 0x0008, .hl = 0x007c };
}

/// Returns a CPU in the Super Game Boy post-boot register state left by the
/// SGB boot ROM: A=01 F=00 BC=0014 DE=0000 HL=C060.
pub fn initSgb() Cpu {
    return .{ .a = 0x01, .f = 0, .bc = 0x0014, .de = 0, .hl = 0xc060 };
}

/// Super Game Boy 2 leaves the same BC/DE/HL as SGB but A=FF and F=00.
pub fn initSgb2() Cpu {
    return .{ .a = 0xff, .f = 0, .bc = 0x0014, .de = 0, .hl = 0xc060 };
}

inline fn pair(self: *Cpu, p: u2) *u16 {
    return switch (p) {
        0 => &self.bc,
        1 => &self.de,
        2 => &self.hl,
        3 => &self.sp,
    };
}

// Byte offsets of the 8-bit register file inside `Cpu` in hardware encoding
// order B,C,D,E,H,L,(HL placeholder),A. The LD/ALU hot lanes index this table
// instead of branching through a register switch; get/put below serve the
// remaining general-register sites the same way.
const little_endian = builtin.cpu.arch.endian() == .little;
const byte_hi: usize = if (little_endian) 1 else 0;
const byte_lo: usize = if (little_endian) 0 else 1;
const reg_offset = [8]usize{
    @offsetOf(Cpu, "bc") + byte_hi,
    @offsetOf(Cpu, "bc") + byte_lo,
    @offsetOf(Cpu, "de") + byte_hi,
    @offsetOf(Cpu, "de") + byte_lo,
    @offsetOf(Cpu, "hl") + byte_hi,
    @offsetOf(Cpu, "hl") + byte_lo,
    0,
    @offsetOf(Cpu, "a"),
};

inline fn get(self: *Cpu, bus: anytype, r: u3) u8 {
    if (r == 6) return bus.read(self.hl);
    const bytes: [*]u8 = @ptrCast(self);
    return bytes[reg_offset[r]];
}

inline fn put(self: *Cpu, bus: anytype, r: u3, v: u8) void {
    if (r == 6) {
        bus.write(self.hl, v);
        return;
    }
    const bytes: [*]u8 = @ptrCast(self);
    bytes[reg_offset[r]] = v;
}

inline fn word(hi: u8, lo: u8) u16 {
    return (@as(u16, hi) << 8) | lo;
}

inline fn signed(v: u8) u16 {
    return @bitCast(@as(i16, @as(i8, @bitCast(v))));
}

inline fn fetch(self: *Cpu, bus: anytype) u8 {
    const v = bus.read(self.pc);
    self.pc +%= 1;
    return v;
}

inline fn immediate(self: *Cpu, bus: anytype) u16 {
    const lo = self.fetch(bus);
    return word(self.fetch(bus), lo);
}

inline fn push(self: *Cpu, bus: anytype, v: u16) void {
    idle(bus);
    self.sp -%= 1;
    bus.write(self.sp, @truncate(v >> 8));
    self.sp -%= 1;
    bus.write(self.sp, @truncate(v));
}

inline fn pop(self: *Cpu, bus: anytype) u16 {
    const lo = bus.read(self.sp);
    self.sp +%= 2;
    return word(bus.read(self.sp -% 1), lo);
}

inline fn flag(ok: bool, mask: u8) u8 {
    return if (ok) mask else 0;
}

inline fn cond(self: *Cpu, cc: u2) bool {
    const mask = if (cc < 2) Z else C;
    return (self.f & mask != 0) == (cc & 1 != 0);
}

// Buses that charge internal cycles expose `idle`; test buses may omit it.
inline fn idle(bus: anytype) void {
    if (@hasDecl(@TypeOf(bus.*), "idle")) bus.idle();
}

// Live IF & IE, read without spending bus cycles. Used for HALT because an
// interrupt can become pending during the HALT opcode's own fetch M-cycle.
inline fn pendingInterrupts(bus: anytype) u8 {
    // A timed bus may still hold deferred plain-access cycles; bring the
    // machine up to this boundary before sampling IF/IE.
    if (@hasDecl(@TypeOf(bus.*), "flush")) bus.flush();
    const irq_bus = if (@hasField(@TypeOf(bus.*), "irq_bus")) bus.irq_bus else bus;
    // Buses with direct interrupt-flag storage (the GB bus) answer from their
    // I/O state instead of routing two read-only bus transactions per step.
    if (@hasDecl(@TypeOf(irq_bus.*), "pendingIrq")) return irq_bus.pendingIrq();
    const requests = irq_bus.read(0xff0f);
    return if (requests & 31 == 0) 0 else requests & irq_bus.read(0xffff) & 31;
}

inline fn alu(self: *Cpu, op: u3, v: u8) void {
    const a = self.a;
    switch (op) {
        4 => {
            const result = a & v;
            self.a = result;
            self.f = flag(result == 0, Z) | H;
        },
        5 => {
            const result = a ^ v;
            self.a = result;
            self.f = flag(result == 0, Z);
        },
        6 => {
            const result = a | v;
            self.a = result;
            self.f = flag(result == 0, Z);
        },
        else => {
            const sub = op == 2 or op == 3 or op == 7;
            const carry: u16 = @intFromBool((op == 1 or op == 3) and self.f & C != 0);
            const rhs = @as(u16, v) + carry;
            const lhs = @as(u16, a);
            const result = if (sub) lhs -% rhs else lhs + rhs;
            const low: u8 = @truncate(result);
            self.f = flag(low == 0, Z) | flag(sub, N) |
                flag((result ^ lhs ^ @as(u16, v)) & 16 != 0, H) | flag(result > 255, C);
            if (op != 7) self.a = low;
        },
    }
}

fn daa(self: *Cpu) void {
    const add = self.f & N == 0;
    const carry = self.f & C != 0 or (add and self.a > 0x99);
    const half = self.f & H != 0 or (add and self.a & 15 > 9);
    const adjust = flag(carry, 0x60) | flag(half, 6);
    self.a = if (add) self.a +% adjust else self.a -% adjust;
    self.f = (self.f & N) | flag(carry, C) | flag(self.a == 0, Z);
}

inline fn rotate(self: *Cpu, op: u3, v: u8) u8 {
    const carry = (self.f & C) >> 4;
    const result = switch (op) {
        0 => (v << 1) | (v >> 7),
        1 => (v >> 1) | (v << 7),
        2 => (v << 1) | carry,
        3 => (v >> 1) | (carry << 7),
        4 => v << 1,
        5 => (v >> 1) | (v & 0x80),
        6 => (v << 4) | (v >> 4),
        7 => v >> 1,
    };
    const out = if (op & 1 == 0) v >> 7 else v & 1;
    self.f = flag(result == 0, Z) | flag(op != 6 and out != 0, C);
    return result;
}

inline fn prefix(self: *Cpu, bus: anytype) u8 {
    const op = self.fetch(bus);
    const r: u3 = @truncate(op);
    const bit: u3 = @truncate(op >> 3);
    const mask = @as(u8, 1) << bit;
    const v = self.get(bus, r);
    switch (op >> 6) {
        0 => self.put(bus, r, self.rotate(bit, v)),
        1 => {
            self.f = (self.f & C) | H | flag(v & mask == 0, Z);
            return if (r == 6) 12 else 8;
        },
        2 => self.put(bus, r, v & ~mask),
        else => self.put(bus, r, v | mask),
    }
    return if (r == 6) 16 else 8;
}

// Interrupt dispatch is rare relative to instruction execution; keeping its
// stack writes and IRQ-mask read out of line avoids bloating every `step`.
noinline fn dispatchInterrupt(self: *Cpu, bus: anytype) u8 {
    const irq_bus = if (@hasField(@TypeOf(bus.*), "irq_bus")) bus.irq_bus else bus;
    self.ime = false;
    self.enable_next = false;
    self.halt_bug = false;
    idle(bus);
    idle(bus);
    self.sp -%= 1;
    bus.write(self.sp, @truncate(self.pc >> 8));
    // IE can change through the high-byte push, cancelling or redirecting
    // dispatch; the low byte is pushed too late.
    const active = pendingInterrupts(bus);
    self.sp -%= 1;
    bus.write(self.sp, @truncate(self.pc));
    self.pc = 0;
    if (active != 0) {
        const irq: u3 = @intCast(@ctz(active));
        irq_bus.write(0xff0f, irq_bus.read(0xff0f) & ~(@as(u8, 1) << irq));
        self.pc = 0x40 + @as(u16, irq) * 8;
    }
    return 20;
}

// HALT samples live IF/IE after its fetch. Keeping it out of the LD r,r' lane
// keeps the common register-register path free of the HALT state machine.
noinline fn halt(self: *Cpu, bus: anytype) u8 {
    const live = pendingInterrupts(bus);
    if (live != 0) {
        if (self.ime) {
            self.pc -%= 1;
            self.halted = false;
        } else {
            self.halt_bug = true;
        }
    } else {
        self.halted = true;
    }
    return 4;
}

/// Execute one instruction, HALT wait or interrupt dispatch, returning
/// T-cycles. Undefined opcodes hang the CPU (IME cleared, PC left on the
/// opcode byte, 4 T-cycles per step), matching hardware/mGBA behavior. Bus
/// must expose `read`/`write`; `irq_bus`, `idle` and `stop` are optional.
pub fn step(self: *Cpu, bus: anytype) !u8 {
    // A pending interrupt only changes this step when it can dispatch (IME set)
    // or wake a halted CPU; otherwise the check below is a no-op.
    if (self.ime or self.halted) {
        const pending = pendingInterrupts(bus);
        if (pending != 0) {
            @branchHint(.unlikely);
            self.halted = false;
            if (self.ime) return self.dispatchInterrupt(bus);
        }
    }
    if (self.halted) return 4;
    // EI's delayed IME takes effect before this instruction runs, so HALT sees
    // the new value; a dispatch above still decided using the old value. DI in
    // execute clears IME again, and EI itself only arms `enable_next`.
    if (self.enable_next) {
        self.enable_next = false;
        self.ime = true;
    }
    const op = bus.read(self.pc);
    if (isIllegalOpcode(op)) {
        // Hang forever: clear IME, leave PC on the illegal opcode and keep
        // consuming 4 T-cycles per step so clocks and PPU keep running.
        self.ime = false;
        self.halt_bug = false;
        return 4;
    }
    if (self.halt_bug) {
        self.halt_bug = false;
    } else {
        self.pc +%= 1;
    }
    return self.execute(bus, op);
}

/// Undefined SM83 opcodes. Executing one hangs the CPU rather than failing the
/// host frame.
pub fn isIllegalOpcode(op: u8) bool {
    return switch (op) {
        0xd3, 0xdb, 0xdd, 0xe3, 0xe4, 0xeb, 0xec, 0xed, 0xf4, 0xfc, 0xfd => true,
        else => false,
    };
}

fn execute(self: *Cpu, bus: anytype, op: u8) !u8 {
    const y: u3 = @truncate(op >> 3);
    const z: u3 = @truncate(op);
    const p: u2 = @truncate(op >> 4);
    const cc: u2 = @truncate(y);
    switch (op >> 6) {
        0 => switch (z) {
            0 => switch (y) {
                0 => return 4,
                1 => {
                    const addr = self.immediate(bus);
                    bus.write(addr, @truncate(self.sp));
                    bus.write(addr +% 1, @truncate(self.sp >> 8));
                    return 20;
                },
                2 => {
                    // STOP has a padding byte but only one opcode fetch cycle.
                    self.pc +%= 1;
                    if (@hasDecl(@TypeOf(bus.*), "stop")) bus.stop() else self.halted = true;
                    return 4;
                },
                else => {
                    const delta = signed(self.fetch(bus));
                    if (y != 3 and !self.cond(cc)) return 8;
                    self.pc +%= delta;
                    return 12;
                },
            },
            1 => {
                const rr = self.pair(p);
                if (y & 1 == 0) {
                    rr.* = self.immediate(bus);
                    return 12;
                }
                const sum = @as(u32, self.hl) + rr.*;
                self.f = (self.f & Z) | flag((self.hl ^ rr.* ^ sum) & 0x1000 != 0, H) | flag(sum > 0xffff, C);
                self.hl = @truncate(sum);
                return 8;
            },
            2 => {
                const addr = if (p < 2) self.pair(p).* else self.hl;
                if (y & 1 == 0) bus.write(addr, self.a) else self.a = bus.read(addr);
                if (p == 2) self.hl +%= 1;
                if (p == 3) self.hl -%= 1;
                return 8;
            },
            3 => {
                const rr = self.pair(p);
                if (y & 1 == 0) rr.* +%= 1 else rr.* -%= 1;
                return 8;
            },
            4, 5 => {
                const v = self.get(bus, y);
                const result = if (z == 4) v +% 1 else v -% 1;
                self.f = (self.f & C) | flag(z == 5, N) | flag(result == 0, Z) | flag((result ^ v) & 16 != 0, H);
                self.put(bus, y, result);
                return if (y == 6) 12 else 4;
            },
            6 => {
                const value = self.fetch(bus);
                if (y == 6) {
                    bus.write(self.hl, value);
                    return 12;
                }
                const bytes: [*]u8 = @ptrCast(self);
                bytes[reg_offset[y]] = value;
                return 8;
            },
            7 => {
                switch (y) {
                    0...3 => {
                        self.a = self.rotate(y, self.a);
                        self.f &= C;
                    },
                    4 => self.daa(),
                    5 => {
                        self.a = ~self.a;
                        self.f |= N | H;
                    },
                    6 => self.f = (self.f & Z) | C,
                    7 => self.f = (self.f & (Z | C)) ^ C,
                }
                return 4;
            },
        },
        1 => {
            // 0x40-0x7f: LD r,r' and HALT (y=z=6). Register moves are a
            // direct byte copy through the offset table; (HL) is the only
            // memory operand.
            const bytes: [*]u8 = @ptrCast(self);
            if (y == 6) {
                if (z == 6) {
                    @branchHint(.unlikely);
                    return self.halt(bus);
                }
                bus.write(self.hl, bytes[reg_offset[z]]);
                return 8;
            }
            if (z == 6) {
                bytes[reg_offset[y]] = bus.read(self.hl);
                return 8;
            }
            bytes[reg_offset[y]] = bytes[reg_offset[z]];
            return 4;
        },
        2 => {
            // 0x80-0xbf: ALU A,r / ALU A,(HL).
            if (z == 6) {
                self.alu(y, bus.read(self.hl));
                return 8;
            }
            const bytes: [*]u8 = @ptrCast(self);
            self.alu(y, bytes[reg_offset[z]]);
            return 4;
        },
        else => switch (op) {
            0xc0, 0xc8, 0xd0, 0xd8 => {
                if (!self.cond(cc)) return 8;
                idle(bus);
                self.pc = self.pop(bus);
                return 20;
            },
            0xc9, 0xd9 => {
                self.pc = self.pop(bus);
                if (op == 0xd9) self.ime = true;
                return 16;
            },
            0xc1, 0xd1, 0xe1, 0xf1 => {
                const v = self.pop(bus);
                if (p == 3) {
                    self.a = @truncate(v >> 8);
                    self.f = @truncate(v & 0xf0);
                } else self.pair(p).* = v;
                return 12;
            },
            0xc5, 0xd5, 0xe5, 0xf5 => {
                self.push(bus, if (p == 3) word(self.a, self.f) else self.pair(p).*);
                return 16;
            },
            0xc2, 0xca, 0xd2, 0xda, 0xc3, 0xc4, 0xcc, 0xd4, 0xdc, 0xcd => {
                const addr = self.immediate(bus);
                if (op != 0xc3 and op != 0xcd and !self.cond(cc)) return 12;
                const call = z >= 4;
                if (call) self.push(bus, self.pc);
                self.pc = addr;
                return if (call) 24 else 16;
            },
            0xc6, 0xce, 0xd6, 0xde, 0xe6, 0xee, 0xf6, 0xfe => {
                self.alu(y, self.fetch(bus));
                return 8;
            },
            0xc7, 0xcf, 0xd7, 0xdf, 0xe7, 0xef, 0xf7, 0xff => {
                self.push(bus, self.pc);
                self.pc = op & 0x38;
                return 16;
            },
            0xcb => return self.prefix(bus),
            0xe0, 0xf0 => {
                const addr = word(0xff, self.fetch(bus));
                if (op == 0xe0) bus.write(addr, self.a) else self.a = bus.read(addr);
                return 12;
            },
            0xe2, 0xf2 => {
                const addr = 0xff00 | (self.bc & 255);
                if (op == 0xe2) bus.write(addr, self.a) else self.a = bus.read(addr);
                return 8;
            },
            0xea, 0xfa => {
                const addr = self.immediate(bus);
                if (op == 0xea) bus.write(addr, self.a) else self.a = bus.read(addr);
                return 16;
            },
            0xe8, 0xf8 => {
                const offset = signed(self.fetch(bus));
                const result = self.sp +% offset;
                const carries = self.sp ^ offset ^ result;
                self.f = flag(carries & 16 != 0, H) | flag(carries & 256 != 0, C);
                if (op == 0xf8) {
                    self.hl = result;
                    return 12;
                }
                self.sp = result;
                return 16;
            },
            0xe9 => {
                self.pc = self.hl;
                return 4;
            },
            0xf9 => {
                self.sp = self.hl;
                return 8;
            },
            0xf3 => {
                self.ime = false;
                return 4;
            },
            0xfb => {
                self.enable_next = true;
                return 4;
            },
            else => return error.IllegalOpcode, // unreachable: step filters undefined opcodes
        },
    }
}

const expect = @import("std").testing.expect;
const Ram = struct {
    mem: [65536]u8 = @splat(0),
    fn read(self: *Ram, addr: u16) u8 {
        return self.mem[addr];
    }
    fn write(self: *Ram, addr: u16, value: u8) void {
        self.mem[addr] = value;
    }
};

test "all base and CB opcodes decode, with separate BIT (HL) timing" {
    var bus: Ram = .{};
    for (0..256) |i| {
        var cpu = init(false);
        bus.mem[0x100] = @intCast(i);
        bus.mem[0x101] = 0;
        switch (i) {
            0xd3, 0xdb, 0xdd, 0xe3, 0xe4, 0xeb, 0xec, 0xed, 0xf4, 0xfc, 0xfd => {
                // Undefined opcodes hang: PC stays on the byte, IME clears, and
                // every step keeps consuming 4 T-cycles.
                cpu.ime = true;
                try expect(try cpu.step(&bus) == 4);
                try expect(cpu.pc == 0x100 and !cpu.ime);
                try expect(try cpu.step(&bus) == 4);
                try expect(cpu.pc == 0x100);
            },
            else => try expect(try cpu.step(&bus) >= 4),
        }
        cpu = init(true);
        bus.mem[0x100] = 0xcb;
        bus.mem[0x101] = @intCast(i);
        const ticks: u8 = if (i & 7 != 6) 8 else if (i >> 6 == 1) 12 else 16;
        try expect(try cpu.step(&bus) == ticks);
    }
}

test "EI delay, IRQ priority, stack and RETI" {
    var cpu: Cpu = .{};
    var bus: Ram = .{};
    bus.mem[0x100] = 0xfb;
    bus.mem[0x48] = 0xd9;
    bus.mem[0xff0f] = 0xe6;
    bus.mem[0xffff] = 6;
    try expect(try cpu.step(&bus) == 4 and !cpu.ime);
    try expect(try cpu.step(&bus) == 4 and cpu.ime);
    try expect(try cpu.step(&bus) == 20 and cpu.pc == 0x48 and !cpu.ime);
    try expect(bus.mem[0xff0f] == 0xe4 and bus.mem[0xfffc] == 2 and bus.mem[0xfffd] == 1);
    try expect(try cpu.step(&bus) == 16 and cpu.pc == 0x102 and cpu.ime);
}

test "EI; HALT with a pending interrupt returns to the HALT address" {
    var cpu: Cpu = .{};
    var bus: Ram = .{};
    bus.mem[0x100] = 0xfb; // EI
    bus.mem[0x101] = 0x76; // HALT
    bus.mem[0x102] = 0x00; // NOP; must not run before the interrupt
    bus.mem[0x48] = 0xd9; // STAT handler: RETI
    bus.mem[0xff0f] = 0x02; // STAT is already pending when EI runs
    bus.mem[0xffff] = 0x02;
    try expect(try cpu.step(&bus) == 4 and !cpu.ime);
    // The delayed IME applies before HALT; HALT sees the pending IRQ, leaves
    // PC on itself and lets the next step dispatch with that return address.
    try expect(try cpu.step(&bus) == 4 and cpu.ime and !cpu.halted and cpu.pc == 0x101);
    try expect(try cpu.step(&bus) == 20 and cpu.pc == 0x48 and !cpu.ime);
    try expect(bus.mem[0xfffc] == 0x01 and bus.mem[0xfffd] == 0x01);
    try expect(try cpu.step(&bus) == 16 and cpu.pc == 0x101 and cpu.ime);
    // RETI returned to HALT; with no interrupt pending it now actually halts.
    try expect(try cpu.step(&bus) == 4 and cpu.halted and cpu.pc == 0x102);
}

test "interrupt selection sees IE written by the high push but not the low push" {
    var bus: Ram = .{};
    for ([_]u16{ 0, 1, 0 }, [_]u16{ 0x1200, 0x1200, 0x0200 }, [_]u16{ 0, 0x40, 0x48 }) |sp, pc, vector| {
        var cpu: Cpu = .{ .ime = true, .sp = sp, .pc = pc };
        bus.mem[0xffff] = 1;
        bus.mem[0xff0f] = if (pc == 0x0200) 3 else 1;
        try expect(try cpu.step(&bus) == 20 and cpu.pc == vector and !cpu.ime);
        try expect(cpu.sp == sp -% 2 and bus.mem[0xff0f] == @intFromBool(vector != 0x40));
    }
}

test "HALT bug suppresses exactly one fetch increment" {
    var cpu: Cpu = .{};
    var bus: Ram = .{};
    bus.mem[0x100] = 0x76;
    bus.mem[0x101] = 0x3e;
    bus.mem[0xff0f] = 1;
    bus.mem[0xffff] = 1;
    _ = try cpu.step(&bus);
    _ = try cpu.step(&bus);
    try expect(cpu.a == 0x3e and cpu.pc == 0x102);
}

test "BCD, borrow, and signed stack displacement" {
    var cpu: Cpu = .{ .a = 0x99, .sp = 1 };
    var bus: Ram = .{};
    cpu.alu(0, 1);
    cpu.daa();
    try expect(cpu.a == 0 and cpu.f == Z | C);
    cpu.alu(3, 0xff);
    try expect(cpu.a == 0 and cpu.f == Z | N | H | C);
    bus.mem[0x100] = 0xf8;
    bus.mem[0x101] = 0xff;
    try expect(try cpu.step(&bus) == 12 and cpu.hl == 0 and cpu.f == H | C);
}
