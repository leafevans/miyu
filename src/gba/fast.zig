// SPDX-License-Identifier: MPL-2.0
//! Steady-state ARM fast path. Handles sequential ROM code with
//! local fetch-credit and cycle accounting; any peripheral, unaligned edge or
//! unsupported form returns to the exact interpreter before changing state.
const std = @import("std");
const Timing = @import("timing.zig");
const AgbPrint = @import("cartridge/agbprint.zig");
const ArmOps = @import("../cpu/arm7tdmi.zig");
const Idle = @import("idle.zig").Idle;
pub const Result = enum { fallthrough, stop, io, budget };
const hook = @import("../debugger/hook.zig");
const trace = @import("../trace.zig");
const jit = @import("jit.zig");

const N: u32 = 1 << 31;
const Z: u32 = 1 << 30;
const C: u32 = 1 << 29;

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

/// RTC/GPIO registers alias into the ROM mirror at 0x080000C4..0x080000C8;
/// code fetches there must go through the bus rather than the ROM slice.
inline fn gpioCode(addr: u32) bool {
    const offset = addr & 0x01ffffff;
    return offset >= 0xc0 and offset < 0xcc;
}

inline fn readRam32(bus: anytype, addr: u32) ?u32 {
    if (addr & 3 != 0) return null;
    switch (addr >> 24) {
        2 => {
            const off = addr & 0x3ffff;
            if (off + 4 > 0x40000) return null;
            return std.mem.readInt(u32, bus.ewram[off..][0..4], .little);
        },
        3 => {
            const off = addr & 0x7fff;
            if (off + 4 > 0x8000) return null;
            return std.mem.readInt(u32, bus.iwram[off..][0..4], .little);
        },
        else => return null,
    }
}

inline fn readRom32(rom: []const u8, addr: u32, gpio: bool, agb: bool) ?u32 {
    if (addr & 3 != 0) return null;
    const region = addr >> 24;
    if (region < 8 or region > 12) return null;
    if (gpio and gpioCode(addr)) return null;
    if (agb and (addr & 0x00ffffff) >= AgbPrint.base) return null;
    const off = addr & 0x01ffffff;
    if (off + 4 > rom.len) return null;
    return std.mem.readInt(u32, rom[off..][0..4], .little);
}

inline fn readSpace32(bus: anytype, rom: []const u8, addr: u32, gpio: bool, agb: bool, comptime ram: bool) ?u32 {
    return if (ram) readRam32(bus, addr) else readRom32(rom, addr, gpio, agb);
}

inline fn codeOkThumb(rom: []const u8, addr: u32, gpio: bool, agb: bool) bool {
    const region = addr >> 24;
    if (region < 8 or region > 12 or addr & 1 != 0) return false;
    if (gpio and gpioCode(addr)) return false;
    if (agb and (addr & 0x01ffffff) >= AgbPrint.base) return false;
    return (addr & 0x01ffffff) + 2 <= rom.len;
}

inline fn idleAdd(seq_wait: [3]u8, next_fetch: u32, credit: u16, add: u16) u16 {
    if (next_fetch < 0x08000000 or next_fetch >= 0x0e000000) return credit;
    const limit: u16 = @as(u16, seq_wait[(next_fetch >> 25) - 4]) * 8;
    return @min(limit, credit + add);
}

inline fn applyFetch(comptime width: comptime_int, comptime ram: bool, seq_wait: [3]u8, first_wait: [3]u8, ewram_wait: u8, ahead: u32, credit: *u16, steady: *bool) ?u32 {
    const region = ahead >> 24;
    if (comptime ram) {
        if (region != 2 and region != 3) return null;
        if (region == 3) {
            // IWRAM fetches always cost one cycle; prefetch credit only drains.
            const sequential = steady.* and (ahead & 0x1ffff) != 0;
            steady.* = true;
            var c = credit.*;
            if (!sequential) c = 0;
            if (c != 0) {
                c -= 1;
                if (((ahead +% width) >> 25) != (ahead >> 25)) c = 0;
            }
            credit.* = c;
            return 0;
        }
        const cost: u16 = if (region == 2)
            (if (width == 4) 2 * @as(u16, ewram_wait) + 2 else @as(u16, ewram_wait) + 1)
        else
            1;
        const sequential = steady.* and (ahead & 0x1ffff) != 0;
        const next = ahead +% width;
        steady.* = true;
        var c = credit.*;
        if (!sequential) c = 0;
        var extra: u16 = cost - 1;
        if (c != 0) {
            const spent = @min(c, cost);
            c -= spent;
            if ((next >> 25) != (ahead >> 25)) c = 0;
            extra = @max(@as(u16, 1), cost - spent) - 1;
        }
        credit.* = c;
        return extra;
    }
    if (region < 8 or region > 12) return null;
    const bank = (region - 8) >> 1;
    const sw: u16 = seq_wait[bank];
    const sequential = steady.* and (ahead & 0x1ffff) != 0;
    const cost: u16 = (if (sequential) sw else @as(u16, first_wait[bank])) + (if (width == 4) sw else 0);
    const next = ahead +% width;
    steady.* = true;
    var c = credit.*;
    if (!sequential) c = 0;
    var extra: u16 = cost - 1;
    if (c != 0) {
        const spent = @min(c, cost);
        c -= spent;
        if ((next >> 25) != (ahead >> 25)) c = 0;
        if (spent == cost) c = idleAdd(seq_wait, next, c, 1);
        extra = @max(@as(u16, 1), cost - spent) - 1;
    }
    credit.* = c;
    return extra;
}

/// ARM fetch timing: steady sequential ROM code without prefetch credit takes
/// exactly the 32-bit sequential wait twice; IWRAM fetches never wait (only
/// the prefetch credit drains); everything else uses applyFetch.
inline fn armFetch(comptime space: ArmSpace, seq_wait: [3]u8, first_wait: [3]u8, ewram_wait: u8, ahead: u32, credit: *u16, steady: *bool, cached: u32) ?u32 {
    if (comptime space == .iwram) {
        // IWRAM has no wait states: the fetch itself adds nothing, and the
        // prefetched credit stream just loses one step per instruction.
        if (steady.* and credit.* == 0 and (ahead & 0x1ffff) != 0) return 0;
        var c = credit.*;
        if (steady.* and (ahead & 0x1ffff) != 0) {
            if (c != 0) {
                c -= 1;
                if (((ahead +% 4) >> 25) != (ahead >> 25)) c = 0;
            }
        } else c = 0;
        steady.* = true;
        credit.* = c;
        return 0;
    }
    if (steady.* and credit.* == 0) return cached;
    return applyFetch(4, space != .rom, seq_wait, first_wait, ewram_wait, ahead, credit, steady);
}

/// IO reads mirror Timing.View.ioHalf: write-only and unmapped registers
/// return zero or open-bus data instead of whatever the byte bus stores.
inline fn ioLoad(bus: anytype, pc: u32, width: u32, addr: u32, comptime thumb: bool) u32 {
    var view: Timing.View(@TypeOf(bus.*)) = .{ .bus = bus, .fallthrough = pc +% (if (thumb) @as(u32, 2) else 4), .thumb = thumb };
    return switch (width) {
        1 => @as(u8, @truncate(view.ioHalf(addr & ~@as(u32, 1)) >> @as(u4, if (addr & 1 == 0) 0 else 8))),
        2 => view.ioHalf(addr & ~@as(u32, 1)),
        4 => blk: {
            const a = addr & ~@as(u32, 3);
            break :blk @as(u32, view.ioHalf(a)) | (@as(u32, view.ioHalf(a + 2)) << 16);
        },
        else => unreachable,
    };
}

inline fn fastLoad(bus: anytype, addr: u32, width: u32) u32 {
    const a = addr & ~(width - 1);
    return switch (a >> 24) {
        2 => switch (width) {
            1 => bus.ewram[a & 0x3ffff],
            2 => std.mem.readInt(u16, bus.ewram[a & 0x3ffff ..][0..2], .little),
            4 => std.mem.readInt(u32, bus.ewram[a & 0x3ffff ..][0..4], .little),
            else => unreachable,
        },
        3 => switch (width) {
            1 => bus.iwram[a & 0x7fff],
            2 => std.mem.readInt(u16, bus.iwram[a & 0x7fff ..][0..2], .little),
            4 => std.mem.readInt(u32, bus.iwram[a & 0x7fff ..][0..4], .little),
            else => unreachable,
        },
        else => switch (width) {
            1 => bus.read8(a),
            2 => bus.read16(a),
            4 => bus.read32(a),
            else => unreachable,
        },
    };
}

inline fn fastStoreIo(bus: anytype, io: bool, addr: u32, width: u32, value: u32) void {
    // CPU writes to DMA registers start transfers; the bus checks this flag.
    if (io) bus.dma.cpu_write = true;
    fastStore(bus, addr, width, value);
    if (io) bus.dma.cpu_write = false;
}

inline fn fastStore(bus: anytype, addr: u32, width: u32, value: u32) void {
    const a = addr & ~(width - 1);
    switch (a >> 24) {
        2 => {
            bus.noteCodeWrite(a, width);
            switch (width) {
                1 => bus.ewram[a & 0x3ffff] = @truncate(value),
                2 => std.mem.writeInt(u16, bus.ewram[a & 0x3ffff ..][0..2], @truncate(value), .little),
                4 => std.mem.writeInt(u32, bus.ewram[a & 0x3ffff ..][0..4], value, .little),
                else => unreachable,
            }
        },
        3 => {
            bus.noteCodeWrite(a, width);
            switch (width) {
                1 => bus.iwram[a & 0x7fff] = @truncate(value),
                2 => std.mem.writeInt(u16, bus.iwram[a & 0x7fff ..][0..2], @truncate(value), .little),
                4 => std.mem.writeInt(u32, bus.iwram[a & 0x7fff ..][0..4], value, .little),
                else => unreachable,
            }
        },
        else => switch (width) {
            1 => bus.write8(a, @truncate(value)),
            2 => bus.write16(a, @truncate(value)),
            4 => bus.write32(a, value),
            else => unreachable,
        },
    }
}

inline fn fastLoadIwram(bus: anytype, addr: u32, comptime width: u32) u32 {
    return switch (width) {
        1 => bus.iwram[addr & 0x7fff],
        2 => std.mem.readInt(u16, bus.iwram[(addr & ~@as(u32, 1)) & 0x7fff ..][0..2], .little),
        4 => std.mem.readInt(u32, bus.iwram[(addr & ~@as(u32, 3)) & 0x7fff ..][0..4], .little),
        else => unreachable,
    };
}

inline fn fastLoadRom(rom: []const u8, addr: u32, width: u32) u32 {
    const a = addr & ~(width - 1);
    const off = a & 0x01ffffff;
    return switch (width) {
        1 => rom[off],
        2 => std.mem.readInt(u16, rom[off..][0..2], .little),
        4 => std.mem.readInt(u32, rom[off..][0..4], .little),
        else => unreachable,
    };
}

inline fn fastLoadData(bus: anytype, rom: []const u8, addr: u32, width: u32, direct: bool) u32 {
    if (direct) return fastLoadRom(rom, addr, width);
    return fastLoad(bus, addr, width);
}

inline fn fastLoadAt(comptime width: u32, rom: bool, bus: anytype, addr: u32) u32 {
    return if (rom) fastLoadRom(bus.rom, addr, width) else fastLoadIwram(bus, addr, width);
}

inline fn fastStoreIwram(bus: anytype, addr: u32, comptime width: u32, value: u32) void {
    const a = (addr & ~@as(u32, width - 1)) & 0x7fff;
    switch (width) {
        1 => bus.iwram[a] = @truncate(value),
        2 => std.mem.writeInt(u16, bus.iwram[a..][0..2], @truncate(value), .little),
        4 => std.mem.writeInt(u32, bus.iwram[a..][0..4], value, .little),
        else => unreachable,
    }
}

noinline fn execLdmStm(comptime ram: bool, bus: anytype, cpu: anytype, raw: u32, pc: u32, ahead: u32, seq_wait: [3]u8, first_wait: [3]u8, ewram_wait: u8, prefetch: bool, credit: *u16, steady: *bool, cycles: *u64, pending: *u32) bool {
    var c = credit.*;
    var st = steady.*;
    const load = bit(raw, 20);
    const up = bit(raw, 23);
    const pre = bit(raw, 24);
    const wb = bit(raw, 21);
    const rn: usize = (raw >> 16) & 15;
    const list: u16 = @truncate(raw);
    if (bit(raw, 22) or rn == 15 or list == 0 or (list & 0x8000) != 0) return false;
    if (!load and wb and (list & (@as(u16, 1) << @intCast(rn))) != 0) return false;
    const count: u32 = @popCount(list);
    const base = cpu.r[rn];
    const size: u32 = count * 4;
    const end = if (up) base +% size else base -% size;
    var a = if (up) base else end;
    if (pre == up) a +%= 4;
    const first_addr = a & 0xfffffffc;
    const last_addr = (a +% (count - 1) * 4) & 0xfffffffc;
    const reg = first_addr >> 24;
    if (!(reg == 2 or reg == 3 or (reg >= 5 and reg <= 7)) or (last_addr >> 24) != reg) return false;
    const extra = applyFetch(4, ram, seq_wait, first_wait, ewram_wait, ahead, &c, &st) orelse return false;
    if (comptime trace.supported) if (bus.trace) |t| t.instruction(pc, cycles.*, cpu.cpsr);
    const dcycles: u16 = if (reg == 2)
        2 * ewram_wait + 2
    else if (reg == 3)
        1
    else if (reg == 5 or reg == 6)
        2
    else
        1;
    const data_extra: u32 = count * @as(u32, dcycles - 1);
    if (prefetch) {
        c = idleAdd(seq_wait, ahead +% 4, c, dcycles * @as(u16, @intCast(count)));
    } else {
        st = false;
        c = 0;
    }
    var left = list;
    var addr = first_addr;
    while (left != 0) : (left &= left - 1) {
        const d: usize = @ctz(left);
        if (load) {
            const v = fastLoad(bus, addr, 4);
            hook.note(bus, addr, 4, false, v);
            cpu.r[d] = v;
        } else {
            const value = cpu.r[d];
            fastStore(bus, addr, 4, value);
            hook.note(bus, addr, 4, true, value);
        }
        addr +%= 4;
    }
    const loads_base = load and (list & (@as(u16, 1) << @intCast(rn))) != 0;
    if (wb and !loads_base) cpu.r[rn] = end;
    if (load) {
        if (prefetch) {
            c = idleAdd(seq_wait, ahead +% 4, c, 1);
        } else {
            st = false;
            c = 0;
        }
    }
    const base_cycles: u32 = count + @as(u32, if (load) 2 else 1);
    const total = extra + data_extra + base_cycles;
    cycles.* += total;
    pending.* += total;
    credit.* = c;
    steady.* = st;
    return true;
}

const ArmSpace = enum { rom, ewram, iwram };

/// ARM instruction classes used by the steady-state loop. The first 32
/// entries enumerate data processing by opcode and form, so a single table
/// lookup selects a comptime-specialized handler.
const ArmClass = enum(u8) {
    dp_imm_0,
    dp_imm_1,
    dp_imm_2,
    dp_imm_3,
    dp_imm_4,
    dp_imm_5,
    dp_imm_6,
    dp_imm_7,
    dp_imm_8,
    dp_imm_9,
    dp_imm_10,
    dp_imm_11,
    dp_imm_12,
    dp_imm_13,
    dp_imm_14,
    dp_imm_15,
    dp_reg_0,
    dp_reg_1,
    dp_reg_2,
    dp_reg_3,
    dp_reg_4,
    dp_reg_5,
    dp_reg_6,
    dp_reg_7,
    dp_reg_8,
    dp_reg_9,
    dp_reg_10,
    dp_reg_11,
    dp_reg_12,
    dp_reg_13,
    dp_reg_14,
    dp_reg_15,
    branch,
    block,
    mul,
    transfer,
    slow,
};

fn dpClass(imm: bool, k: u4) ArmClass {
    return @fromBackingInt(@intCast((if (imm) @as(u8, 0) else 16) + @as(u8, k)));
}

/// Maps the bits that decide an ARM instruction's class: bits 27:20 (group,
/// opcode, S bit) and 7:4 (shift form / transfer group).
fn classifyArm(raw: u32) ArmClass {
    const group = (raw >> 25) & 7;
    const bit4 = raw & 0x10 != 0;
    if (group == 1 or (group == 0 and !bit4)) {
        const k: u4 = @truncate(raw >> 21);
        const set = raw & (@as(u32, 1) << 20) != 0;
        // S=0 test/compare opcodes and status-register transfers are not
        // plain data processing; they stay on the exact slow path.
        if (!set and k >= 8 and k <= 11) return .slow;
        return dpClass(group == 1, k);
    }
    if (group == 5) return .branch;
    if (group == 4) return .block;
    if (group == 2 or group == 3) return .transfer;
    if (group == 0 and (raw & 0x90) == 0x90) {
        if ((raw & 0x0f8000f0) == 0x00000090 or (raw & 0x0f8000f0) == 0x00800090) return .mul;
        return .transfer;
    }
    return .slow;
}

const arm_class_table: [4096]ArmClass = blk: {
    @setEvalBranchQuota(20000);
    var table: [4096]ArmClass = undefined;
    for (&table, 0..) |*slot, index| {
        const hi: u32 = @as(u32, @intCast(index)) >> 4;
        const low: u32 = @as(u32, @intCast(index)) & 0xf;
        slot.* = classifyArm((hi << 20) | (low << 4));
    }
    break :blk table;
};

inline fn armClassKey(raw: u32) usize {
    return @intCast(((raw >> 16) & 0xff0) | ((raw >> 4) & 0xf));
}

const DpResult = enum { done, fallback, stop };

/// Data processing with the opcode and addressing form known at compile time.
/// `fallback` means the instruction must go through the exact slow path (PC
/// destination); `stop` means the fetch left the fast region.
inline fn armDataProcessing(
    comptime space: ArmSpace,
    comptime k: u4,
    comptime imm: bool,
    bus: anytype,
    cpu: anytype,
    pc: u32,
    ahead: u32,
    raw: u32,
    seq_wait: [3]u8,
    first_wait: [3]u8,
    ewram_wait: u8,
    fetch_extra: u32,
    credit: *u16,
    steady: *bool,
    cycles: *u64,
    pending: *u32,
) DpResult {
    const rd: usize = (raw >> 12) & 15;
    if (rd == 15) return .fallback;
    const rn: usize = (raw >> 16) & 15;
    const set = bit(raw, 20);
    const logic = comptime k < 2 or (k >= 8 and k <= 9) or k >= 12;
    const cpsr_before = cpu.cpsr;
    const lhs = if (rn == 15) pc +% 8 else cpu.r[rn];
    var x: u32 = undefined;
    if (comptime imm) {
        const rot_bits: u32 = (raw >> 8) & 15;
        x = ror(raw & 0xff, @truncate(rot_bits * 2));
    } else {
        const rm: usize = raw & 15;
        const rm_value = if (rm == 15) pc +% 8 else cpu.r[rm];
        const amount: u32 = (raw >> 7) & 31;
        const kind: u2 = @truncate((raw >> 5) & 3);
        x = ArmOps.shift(cpu, rm_value, kind, amount, false, set and logic);
    }
    const extra = armFetch(space, seq_wait, first_wait, ewram_wait, ahead, credit, steady, fetch_extra) orelse return .stop;
    if (comptime trace.supported) if (bus.trace) |t| t.instruction(pc, cycles.*, cpsr_before);
    if (comptime imm) {
        if (set and logic and ((raw >> 8) & 15) != 0) {
            ArmOps.flag(cpu, C, x & N != 0);
        }
    }
    const carry = cpu.cpsr & C != 0;
    const carry_value: u32 = @intFromBool(carry);
    const result: u32 = switch (k) {
        0, 8 => lhs & x,
        1, 9 => lhs ^ x,
        2, 10 => if (set) ArmOps.add(cpu, lhs, ~x, true, true) else lhs -% x,
        3 => if (set) ArmOps.add(cpu, x, ~lhs, true, true) else x -% lhs,
        4, 11 => if (set) ArmOps.add(cpu, lhs, x, false, true) else lhs +% x,
        5 => if (set) ArmOps.add(cpu, lhs, x, carry, true) else lhs +% x +% carry_value,
        6 => if (set) ArmOps.add(cpu, lhs, ~x, carry, true) else lhs +% ~x +% carry_value,
        7 => if (set) ArmOps.add(cpu, x, ~lhs, carry, true) else x +% ~lhs +% carry_value,
        12 => lhs | x,
        13 => x,
        14 => lhs & ~x,
        15 => ~x,
    };
    if (set and logic) _ = ArmOps.nz(cpu, result);
    if (comptime k < 8 or k >= 12) cpu.r[rd] = result;
    const total = extra + 1;
    cycles.* += total;
    pending.* += total;
    return .done;
}

pub fn runArm(bus: anytype, cpu: anytype, cyc: *u64, batch: *Timing.Batch, dl: u16, pc_in: u32) Result {
    return switch (pc_in >> 24) {
        2 => runArmSpaceImpl(.ewram, false, bus, cpu, cyc, batch, dl, pc_in),
        3 => runArmSpaceImpl(.iwram, true, bus, cpu, cyc, batch, dl, pc_in),
        else => runArmSpaceImpl(.rom, false, bus, cpu, cyc, batch, dl, pc_in),
    };
}

fn runArmSpaceImpl(comptime space: ArmSpace, comptime allow_jit: bool, bus: anytype, cpu: anytype, cyc: *u64, batch: *Timing.Batch, dl: u16, pc_in: u32) Result {
    const ram = comptime space != .rom;
    const region_const: u32 = switch (space) {
        .ewram => 2,
        .iwram => 3,
        .rom => 0,
    };
    const region_end: u32 = switch (space) {
        .ewram => 0x03000000,
        .iwram => 0x04000000,
        .rom => 0,
    };
    const timing = &bus.timing;
    if (!timing.pipeline_active or cpu.cpsr & 0x20 != 0) return .fallthrough;
    if (timing.next_fetch) |nf| {
        if (nf != pc_in +% 8) return .fallthrough;
    }
    if (bus.dma.takeover_valid or bus.dma.ready != 0 or bus.dma.overlap) return .fallthrough;
    if (timing.timing_debt != 0 or bus.irq_gather != 0 or bus.irq_inflight or cpu.irq_unmasked) return .fallthrough;
    if (bus.halted or bus.stopped or bus.pending != null) return .fallthrough;
    if (bus.idle.probe_active or bus.idle.override_addr != Idle.none) return .fallthrough;
    if (pc_in == bus.idle.loop_addr or (bus.idle.extra_count != 0 and bus.idle.isArmed(pc_in))) return .fallthrough;
    if (bus.matrix != null or bus.vfame != null or bus.multicart != null or bus.reader != null) return .fallthrough;
    if (bus.irq_delay != 7 or cpu.ldm_glitch or cpu.ldm_glitch_read) return .fallthrough;
    const rom = bus.rom;
    // AgbPrint swaps the ROM tail for its ring buffer; code there must run on the bus.
    const gpio = bus.hasGpio();
    const agb = bus.agb_print.allocated;
    const rom_len: u32 = @intCast(rom.len);
    if (readSpace32(bus, rom, pc_in, gpio, agb, ram) == null) return .fallthrough;
    if (bus.fetch_pipe.valid and (!ram or bus.fetch_pipe.addr != pc_in or bus.fetch_pipe.width != 4)) return .fallthrough;
    const seq_wait = timing.seq_wait;
    const first_wait = timing.first_wait;
    const ewram_wait = timing.ewram_wait;
    const prefetch = timing.prefetch_enabled;
    var credit: u16 = timing.prefetch_credit;
    var steady = timing.next_fetch != null;
    var pending: u32 = batch.pending;
    var cycles = cyc.*;
    var pc = pc_in;
    var executed = false;
    var stop = false;
    var refilled = false;
    var queue_n: u8 = 0;
    var q0: u32 = 0;
    var q1: u32 = 0;
    var smc_pipe = false;
    var budget_hit = false;
    var jit_skip_pc: u32 = 0xffffffff;
    const guard: u32 = @min(@as(u32, dl), 0xff00);
    var limit: u32 = 0;
    var fetch_extra: u32 = 0;
    if (ram) {
        if (bus.fetch_pipe.valid) {
            q0 = bus.fetch_pipe.current;
            q1 = bus.fetch_pipe.following;
            queue_n = 2;
        }
        bus.noteFastCode(pc_in);
    }
    // The ISA cannot change inside the loop; baseline mode switches set this.
    bus.cpu_thumb = false;
    const jit_enabled = comptime allow_jit and jit.supported and jit.active and !trace.supported and space == .iwram and @hasField(@TypeOf(bus.*), "block_cache");
    const jit_cache = if (comptime jit_enabled) bus.block_cache else null;
    const hook_armed = if (comptime jit_enabled) hook.isArmed() else false;
    const jit_ready = if (comptime jit_enabled) jit_cache != null and !hook_armed else false;
    const rom_cfg = if (comptime jit_enabled) jit.romConfig(first_wait, seq_wait, gpio, agb) else 0;
    var jit_env: jit.Env = undefined;
    if (comptime jit_enabled) {
        if (jit_cache) |cache| jit_env = .{ .iwram = bus.iwram[0..].ptr, .ewram = bus.ewram[0..].ptr, .cache = cache, .rom = rom.ptr, .rom_len = rom_len, .cycles = 0, .pc = pc_in, .ewram_wait = ewram_wait, .stop = 0, .branched = 0, .branch_pc = 0 };
    }

    arm_loop: while (true) {
        if (pending >= guard) {
            budget_hit = true;
            break;
        }
        if (comptime jit_enabled) {
            // An IWRAM instruction fetch costs nothing whether or not the prefetch
            // stream is steady: an unsteady fetch just clears the credit and marks
            // the stream steady. Generated blocks therefore start from the state
            // the interpreter would reach after that first fetch.
            if (jit_ready and queue_n == 0 and (steady or credit == 0) and (pc >> 24) == 3 and pc != jit_skip_pc) {
                const cache = jit_cache.?;
                if (jit.getBlock(cache, bus.iwram[0..], pc, ewram_wait, rom_cfg)) |jb| {
                    if (@as(u32, pending) + @as(u32, jb.max_cycles) <= guard) {
                        jit_env.remaining = guard - @as(u32, pending);
                        jit.run(jb, cpu, &jit_env);
                        if (jit_env.cycles != 0) {
                            steady = true;
                            credit = 0;
                            const adv = jit_env.cycles;
                            pending += adv;
                            cycles += adv;
                            if (jit_env.branched != 0) {
                                const bfrom = jit_env.branch_pc;
                                pc = jit_env.pc;
                                executed = true;
                                bus.cpu_fallthrough = bfrom +% 4;
                                bus.idle.afterFast(bfrom, pc);
                                if (bus.idle.probe_active or pc == bus.idle.loop_addr or (bus.idle.extra_count != 0 and bus.idle.isArmed(pc))) {
                                    break :arm_loop;
                                }
                                bus.noteFastCode(pc);
                                limit = 0;
                                steady = true;
                                refilled = false;
                                queue_n = 0;
                            } else {
                                pc = jit_env.pc;
                                executed = true;
                                bus.cpu_fallthrough = pc;
                                if (jit_env.stop != 0) {
                                    stop = true;
                                    break :arm_loop;
                                }
                            }
                            continue :arm_loop;
                        }
                        jit_skip_pc = pc;
                    }
                } else {
                    jit_skip_pc = pc;
                }
            }
        }
        const ahead = pc +% 8;
        var raw: u32 = undefined;
        if (comptime ram) {
            if (pc >= limit) {
                if ((pc >> 24) != region_const) break;
                const bad = @min(region_end, (pc & 0xfffe0000) +% 0x00020000);
                if (bad <= pc +% 8) break;
                limit = bad - 8;
                fetch_extra = switch (space) {
                    .iwram => 0,
                    .ewram => 2 * @as(u32, ewram_wait) + 1,
                    .rom => unreachable,
                };
            }
            if (queue_n != 0) {
                raw = q0;
                if (queue_n == 2) {
                    q0 = q1;
                    queue_n = 1;
                } else queue_n = 0;
            } else switch (space) {
                .ewram => raw = std.mem.readInt(u32, bus.ewram[(pc & 0x3fffc)..][0..4], .little),
                .iwram => raw = std.mem.readInt(u32, bus.iwram[(pc & 0x7ffc)..][0..4], .little),
                .rom => unreachable,
            }
            const off = pc & 63;
            if (off == 0 or off == 56) bus.noteFastCode(pc);
        } else {
            if (pc >= limit) {
                if (readRom32(rom, pc, gpio, agb) == null) break;
                const bad = romLimit(pc, rom_len, gpio, agb);
                if (bad <= pc +% 8) break;
                limit = bad - 8;
                fetch_extra = @as(u32, seq_wait[(pc >> 25) - 4]) * 2 - 1;
            }
            raw = std.mem.readInt(u32, rom[(pc & 0x01ffffff)..][0..4], .little);
        }
        // Mirror beginFetch: the DMA open-bus reconstruction keys off the
        // fallthrough of the instruction that triggered the transfer.
        bus.cpu_fallthrough = pc +% 4;
        const cond: u4 = @truncate(raw >> 28);
        if (cond != 0xe and !ArmOps.cond(cpu, cond)) {
            const extra = armFetch(space, seq_wait, first_wait, ewram_wait, ahead, &credit, &steady, fetch_extra) orelse {
                break;
            };
            if (comptime trace.supported) if (bus.trace) |t| t.instruction(pc, cycles, cpu.cpsr);
            const total = extra + 1;
            cycles += total;
            pending += total;
            pc +%= 4;
            executed = true;

            continue;
        }
        // One lookup selects a comptime-specialized data-processing handler;
        // every other class keeps the exact slow-path dispatch below.
        const cls = arm_class_table[armClassKey(raw)];
        switch (cls) {
            inline else => |tag| {
                if (comptime @backingInt(tag) < 32) {
                    const k: u4 = @truncate(@backingInt(tag) & 15);
                    const res = armDataProcessing(space, k, @backingInt(tag) < 16, bus, cpu, pc, ahead, raw, seq_wait, first_wait, ewram_wait, fetch_extra, &credit, &steady, &cycles, &pending);
                    switch (res) {
                        .done => {
                            pc +%= 4;
                            executed = true;
                            continue :arm_loop;
                        },
                        .stop => break :arm_loop,
                        .fallback => {},
                    }
                }
            },
        }
        if (comptime space == .iwram) {
            if (cls == .transfer) xfer_fast: {
                const rd: usize = (raw >> 12) & 15;
                const rn: usize = (raw >> 16) & 15;
                if (rd == 15) break :xfer_fast;
                const pre = bit(raw, 24);
                const up = bit(raw, 23);
                const wb = bit(raw, 21);
                if (rn == 15 and (wb or !pre)) break :xfer_fast;
                const group = (raw >> 25) & 7;
                var code: u3 = undefined;
                var offset: u32 = 0;
                if (group == 2) {
                    code = if (bit(raw, 20)) (if (bit(raw, 22)) 6 else 4) else (if (bit(raw, 22)) 2 else 0);
                    offset = raw & 0xfff;
                } else if (group == 3 and !bit(raw, 4)) {
                    const rm: usize = raw & 15;
                    const rm_value = if (rm == 15) pc +% 8 else cpu.r[rm];
                    const kind: u2 = @truncate((raw >> 5) & 3);
                    const amount: u32 = (raw >> 7) & 31;
                    offset = ArmOps.shift(cpu, rm_value, kind, amount, false, false);
                    code = if (bit(raw, 20)) (if (bit(raw, 22)) 6 else 4) else (if (bit(raw, 22)) 2 else 0);
                } else if (group == 0 and (raw & 0x90) == 0x90) {
                    const kind_bits = (raw >> 5) & 3;
                    if (kind_bits == 0) break :xfer_fast;
                    const load = bit(raw, 20);
                    code = switch (kind_bits) {
                        1 => if (load) 5 else 1,
                        2 => if (load) 3 else 2,
                        3 => if (load) 7 else 1,
                        else => unreachable,
                    };
                    if (bit(raw, 22)) {
                        offset = ((raw >> 4) & 0xf0) | (raw & 0xf);
                    } else {
                        const rm: usize = raw & 15;
                        offset = if (rm == 15) pc +% 8 else cpu.r[rm];
                    }
                } else break :xfer_fast;
                const base = if (rn == 15) pc +% 8 else cpu.r[rn];
                const dest = if (up) base +% offset else base -% offset;
                const addr = if (pre) dest else base;
                const is_load = code >= 3;
                const width: u32 = if (code == 7)
                    (if (addr & 1 != 0) 1 else 2)
                else
                    @as(u32, 4) >> @intCast(@min(code & 3, 2));
                const region = addr >> 24;
                var rom_load = false;
                if (region != 3) {
                    if (!is_load or region < 8 or region > 12 or credit != 0) break :xfer_fast;
                    const ra = addr & ~@as(u32, width - 1);
                    const off = ra & 0x01ffffff;
                    if ((gpio and ra >= 0x080000c4 and ra <= 0x080000c8) or
                        (agb and (ra & 0x00ffffff) >= AgbPrint.base) or off + width > rom_len) break :xfer_fast;
                    rom_load = true;
                }
                const wb_eff = (wb or !pre) and !(is_load and rd == rn);
                const smc_candidate = !is_load and bus.codeLineHit(addr, width);
                var store_next: u32 = 0;
                var store_follow: u32 = 0;
                if (smc_candidate) {
                    store_next = if (queue_n != 0) q0 else readRam32(bus, pc +% 4) orelse break :xfer_fast;
                    store_follow = readRam32(bus, pc +% 8) orelse break :xfer_fast;
                }
                const extra = armFetch(space, seq_wait, first_wait, ewram_wait, ahead, &credit, &steady, fetch_extra) orelse break :arm_loop;
                if (comptime trace.supported) if (bus.trace) |t| t.instruction(pc, cycles, cpu.cpsr);
                if (is_load) {
                    switch (code) {
                        3 => {
                            const v = fastLoadAt(1, rom_load, bus, addr);
                            hook.note(bus, addr, 1, false, v);
                            cpu.r[rd] = sx(8, v);
                        },
                        4 => {
                            const v = fastLoadAt(4, rom_load, bus, addr);
                            hook.note(bus, addr, 4, false, v);
                            cpu.r[rd] = ror(v, @truncate(addr << 3));
                        },
                        5 => {
                            const v = fastLoadAt(2, rom_load, bus, addr);
                            hook.note(bus, addr, 2, false, v);
                            cpu.r[rd] = ror(v, @truncate((addr & 1) << 3));
                        },
                        6 => {
                            const v = fastLoadAt(1, rom_load, bus, addr);
                            hook.note(bus, addr, 1, false, v);
                            cpu.r[rd] = v;
                        },
                        7 => if (addr & 1 != 0) {
                            const v = fastLoadAt(1, rom_load, bus, addr);
                            hook.note(bus, addr, 1, false, v);
                            cpu.r[rd] = sx(8, v);
                        } else {
                            const v = fastLoadAt(2, rom_load, bus, addr);
                            hook.note(bus, addr, 2, false, v);
                            cpu.r[rd] = sx(16, v);
                        },
                        else => unreachable,
                    }
                } else {
                    const value = cpu.r[rd];
                    if (smc_candidate) bus.noteCodeWrite(addr & ~@as(u32, width - 1), width);
                    switch (code) {
                        0 => fastStoreIwram(bus, addr, 4, value),
                        1 => fastStoreIwram(bus, addr, 2, value),
                        else => fastStoreIwram(bus, addr, 1, value),
                    }
                    hook.note(bus, addr, @intCast(width), true, if (width < 4) @as(u32, @truncate(value)) else value);
                }
                if (wb_eff) cpu.r[rn] = dest;
                var total: u32 = undefined;
                if (rom_load) {
                    const bank = (region - 8) >> 1;
                    const dcycles: u32 = if (width == 4) @as(u32, first_wait[bank]) + seq_wait[bank] else first_wait[bank];
                    total = extra + (dcycles - 1) + 3;
                    steady = false;
                    credit = 0;
                } else {
                    total = extra + @as(u32, if (is_load) 3 else 2);
                    if (!prefetch) {
                        steady = false;
                        credit = 0;
                    }
                }
                cycles += total;
                pending += total;
                pc +%= 4;
                executed = true;
                if (!is_load and smc_candidate) {
                    if (bus.fastSmcTakeover(pc, 4, store_next, store_follow)) {
                        smc_pipe = true;
                        break :arm_loop;
                    }
                }
                continue :arm_loop;
            }
        }
        const group = (raw >> 25) & 7;
        // B / BL
        if (group == 5) {
            const link = bit(raw, 24);
            const target = pc +% 8 +% (sx(24, raw) << 2);
            const extra = armFetch(space, seq_wait, first_wait, ewram_wait, ahead, &credit, &steady, fetch_extra) orelse {
                break;
            };
            if (comptime trace.supported) if (bus.trace) |t| t.instruction(pc, cycles, cpu.cpsr);
            if (link) cpu.r[14] = pc +% 4;
            if (cond != 0xe and target == pc +% 4) {
                if (prefetch) {
                    credit = idleAdd(seq_wait, ahead +% 4, credit, 2);
                } else {
                    steady = false;
                    credit = 0;
                }
                const total = extra + 3;
                cycles += total;
                pending += total;
                pc = target;
                executed = true;

                continue;
            }
            const reuse_ok = if (cond == 0xe) target != pc +% 4 else true;
            timing.next_fetch = ahead +% 4;
            timing.prefetch_credit = @intCast(credit);
            const refill = timing.refillFast(target, 4, reuse_ok, prefetch);
            refilled = true;
            credit = timing.prefetch_credit;
            const total = extra + refill + 3;
            cycles += total;
            pending += total;
            bus.idle.afterFast(pc, target);
            pc = target;
            executed = true;

            if (bus.idle.probe_active or ((ram and (target >> 24) != region_const) or readSpace32(bus, rom, target, gpio, agb, ram) == null) or target == bus.idle.loop_addr or
                (bus.idle.extra_count != 0 and bus.idle.isArmed(target)))
            {
                break;
            }
            steady = true;
            refilled = false;
            queue_n = 0;
            if (ram) bus.noteFastCode(target);
            limit = 0;
            continue;
        }
        if (group == 4) {
            var ldm_next: u32 = 0;
            var ldm_follow: u32 = 0;
            if (ram and !bit(raw, 20)) {
                ldm_next = if (queue_n != 0) q0 else readRam32(bus, pc +% 4) orelse break;
                ldm_follow = readRam32(bus, pc +% 8) orelse break;
            }
            if (execLdmStm(ram, bus, cpu, raw, pc, ahead, seq_wait, first_wait, ewram_wait, prefetch, &credit, &steady, &cycles, &pending)) {
                pc +%= 4;
                executed = true;
                if (ram and !bit(raw, 20) and bus.fastSmcTakeover(pc, 4, ldm_next, ldm_follow)) {
                    smc_pipe = true;
                    break;
                }
                continue;
            }
            break;
        }
        // MUL / MLA and long multiplies.
        if (group == 0 and ((raw & 0x0f8000f0) == 0x00000090 or (raw & 0x0f8000f0) == 0x00800090)) {
            const set = bit(raw, 20);
            const wb = bit(raw, 21);
            const n: usize = (raw >> 16) & 15;
            const d: usize = (raw >> 12) & 15;
            const rs: usize = (raw >> 8) & 15;
            const m: usize = raw & 15;
            const bval: u32 = if (m == 15) pc +% 8 else cpu.r[m];
            const rsval: u32 = if (rs == 15) pc +% 8 else cpu.r[rs];
            const is_long = (raw & 0x0f8000f0) == 0x00800090;
            const signed = is_long and bit(raw, 22);
            var base: u32 = undefined;
            var extra: u32 = 0;
            if (!is_long) {
                const acc: u32 = if (wb) (if (d == 15) pc +% 8 else cpu.r[d]) else 0;
                base = ArmOps.mulCycles(rsval, true, false, wb);
                extra = armFetch(space, seq_wait, first_wait, ewram_wait, ahead, &credit, &steady, fetch_extra) orelse break;
                if (comptime trace.supported) if (bus.trace) |t| t.instruction(pc, cycles, cpu.cpsr);
                const x = bval *% rsval +% acc;
                if (set) {
                    _ = ArmOps.nz(cpu, x);
                    const carry = if (ArmOps.mulFull(rsval, true)) ArmOps.multiplyCarrySimple(rsval) else ArmOps.multiplyCarryLo(bval, rsval, acc);
                    ArmOps.flag(cpu, C, carry);
                }
                if (n != 15) cpu.r[n] = x;
            } else {
                const acc_lo: u32 = if (wb) (if (d == 15) pc +% 8 else cpu.r[d]) else 0;
                const acc_hi: u32 = if (wb) (if (n == 15) pc +% 8 else cpu.r[n]) else 0;
                base = ArmOps.mulCycles(rsval, signed, true, wb);
                extra = armFetch(space, seq_wait, first_wait, ewram_wait, ahead, &credit, &steady, fetch_extra) orelse break;
                if (comptime trace.supported) if (bus.trace) |t| t.instruction(pc, cycles, cpu.cpsr);
                var x: u64 = if (signed)
                    @bitCast(@as(i64, @as(i32, @bitCast(bval))) * @as(i32, @bitCast(rsval)))
                else
                    @as(u64, bval) * rsval;
                if (wb) x +%= (@as(u64, acc_hi) << 32) | acc_lo;
                if (set) {
                    ArmOps.flag(cpu, N, x >> 63 != 0);
                    ArmOps.flag(cpu, Z, x == 0);
                    const carry = if (ArmOps.mulFull(rsval, signed))
                        ArmOps.multiplyCarryHi(bval, rsval, acc_hi, signed)
                    else
                        ArmOps.multiplyCarryLo(bval, rsval, acc_lo);
                    ArmOps.flag(cpu, C, carry);
                }
                if (d != 15) cpu.r[d] = @truncate(x);
                if (n != 15) cpu.r[n] = @truncate(x >> 32);
            }
            const internal = base - 1;
            if (internal != 0) {
                if (prefetch and steady) {
                    credit = idleAdd(seq_wait, ahead +% 4, credit, @intCast(internal));
                } else if (!prefetch) {
                    steady = false;
                    credit = 0;
                }
            }
            const total = extra + base;
            cycles += total;
            pending += total;
            pc +%= 4;
            executed = true;
            continue;
        }
        // Single and halfword transfers (one data access).
        var code: u3 = 0;
        var rd: usize = 0;
        var rn: usize = 0;
        var addr: u32 = 0;
        var wb_addr: u32 = 0;
        var is_store = false;
        var width: u32 = 0;
        var eligible = false;
        var io_seq = false;
        var io_at: u32 = 0;
        if (group == 2 or group == 3) {
            rn = (raw >> 16) & 15;
            rd = (raw >> 12) & 15;
            const load = bit(raw, 20);
            const pre = bit(raw, 24);
            const up = bit(raw, 23);
            const wb = bit(raw, 21);
            if (rd != 15 and !(rn == 15 and (wb or !pre))) {
                const base = if (rn == 15) pc +% 8 else cpu.r[rn];
                var offset: u32 = 0;
                if (group == 2) {
                    offset = raw & 0xfff;
                } else if (!bit(raw, 4)) {
                    const rm: usize = raw & 15;
                    const amount: u32 = (raw >> 7) & 31;
                    const kind: u2 = @truncate((raw >> 5) & 3);
                    offset = ArmOps.shift(cpu, if (rm == 15) pc +% 8 else cpu.r[rm], kind, amount, false, false);
                }
                if (group == 2 or !bit(raw, 4)) {
                    const dest = if (up) base +% offset else base -% offset;
                    addr = if (pre) dest else base;
                    wb_addr = dest;
                    const b = bit(raw, 22);
                    code = if (load) (if (b) 6 else 4) else (if (b) 2 else 0);
                    width = if (b) 1 else 4;
                    is_store = !load;
                    const wb_eff = (wb or !pre) and !(load and rd == rn);
                    if (rn == 15 and wb_eff) {
                        eligible = false;
                    } else {
                        eligible = true;
                        // writeback flag stored in bit0 of a local through recomputation below
                    }
                }
            }
        } else if (group == 0 and (raw & 0x90) == 0x90) {
            const kind_bits = (raw >> 5) & 3;
            if (kind_bits != 0) {
                rn = (raw >> 16) & 15;
                rd = (raw >> 12) & 15;
                const load = bit(raw, 20);
                const pre = bit(raw, 24);
                const up = bit(raw, 23);
                const wb = bit(raw, 21);
                if (rd != 15 and !(rn == 15 and (wb or !pre))) {
                    const base = if (rn == 15) pc +% 8 else cpu.r[rn];
                    const offset: u32 = if (bit(raw, 22))
                        ((raw >> 4) & 0xf0) | (raw & 15)
                    else blk: {
                        const rm: usize = raw & 15;
                        break :blk if (rm == 15) pc +% 8 else cpu.r[rm];
                    };
                    const dest = if (up) base +% offset else base -% offset;
                    addr = if (pre) dest else base;
                    wb_addr = dest;
                    code = switch (kind_bits) {
                        1 => if (load) 5 else 1,
                        2 => if (load) 3 else 2,
                        3 => if (load) 7 else 1,
                        else => unreachable,
                    };
                    width = switch (code) {
                        0, 4 => 4,
                        1, 5 => 2,
                        2, 3, 6 => 1,
                        7 => if (addr & 1 != 0) 1 else 2,
                    };
                    is_store = !load;
                    eligible = true;
                }
            }
        }
        if (eligible) {
            const region = addr >> 24;
            const fast_region = region == 2 or region == 3 or (region >= 5 and region <= 7);
            const rom_read = !is_store and region >= 8 and region <= 12;
            io_seq = region == 4;
            if (!fast_region and !rom_read and !io_seq) eligible = false;
        }
        if (!eligible) {
            // Data-processing PC writes (S=0), kept off the hot DP path.
            if (bit(raw, 20) == false and ((raw >> 12) & 15) == 15 and
                (group == 1 or (group == 0 and (raw & 0x90) != 0x90)))
            {
                const k: u4 = @truncate(raw >> 21);
                if (k < 8 or k >= 12) {
                    const reg_form = group == 0 and bit(raw, 4);
                    const logic = k < 2 or (k >= 8 and k <= 9) or k >= 12;
                    const dp_rn: usize = (raw >> 16) & 15;
                    const lhs = if (dp_rn == 15) pc +% 8 +% @as(u32, if (reg_form) 4 else 0) else cpu.r[dp_rn];
                    var x: u32 = undefined;
                    if (group == 1) {
                        const rot_bits: u32 = (raw >> 8) & 15;
                        x = ror(raw & 0xff, @truncate(rot_bits * 2));
                    } else {
                        const rm: usize = raw & 15;
                        const rm_value = if (rm == 15) pc +% 8 +% @as(u32, if (reg_form) 4 else 0) else cpu.r[rm];
                        const rs: usize = (raw >> 8) & 15;
                        const amount: u32 = if (reg_form) (if (rs == 15) pc +% 8 else cpu.r[rs]) & 255 else (raw >> 7) & 31;
                        const kind: u2 = @truncate((raw >> 5) & 3);
                        x = ArmOps.shift(cpu, rm_value, kind, amount, reg_form, false);
                    }
                    const extra = armFetch(space, seq_wait, first_wait, ewram_wait, ahead, &credit, &steady, fetch_extra) orelse break;
                    if (comptime trace.supported) if (bus.trace) |t| t.instruction(pc, cycles, cpu.cpsr);
                    const carry = cpu.cpsr & C != 0;
                    const carry_value: u32 = @intFromBool(carry);
                    _ = logic;
                    const result: u32 = switch (k) {
                        0, 8 => lhs & x,
                        1, 9 => lhs ^ x,
                        2, 10 => lhs -% x,
                        3 => x -% lhs,
                        4, 11 => lhs +% x,
                        5 => lhs +% x +% carry_value,
                        6 => lhs +% ~x +% carry_value,
                        7 => x +% ~lhs +% carry_value,
                        12 => lhs | x,
                        13 => x,
                        14 => lhs & ~x,
                        15 => ~x,
                    };
                    const from = pc;
                    const target = result & 0xfffffffc;
                    const branch_base: u32 = if (reg_form) 4 else 3;
                    if (target == pc +% 4) {
                        const internal = branch_base - 1;
                        if (internal != 0) {
                            if (prefetch and steady) {
                                credit = idleAdd(seq_wait, ahead +% 4, credit, @intCast(internal));
                            } else if (!prefetch) {
                                steady = false;
                                credit = 0;
                            }
                        }
                        const total = extra + branch_base;
                        cycles += total;
                        pending += total;
                        pc +%= 4;
                        executed = true;
                        continue;
                    }
                    timing.next_fetch = ahead +% 4;
                    timing.prefetch_credit = @intCast(credit);
                    const refill = timing.refillFast(target, 4, true, prefetch);
                    refilled = true;
                    credit = timing.prefetch_credit;
                    const total = extra + refill + branch_base;
                    cycles += total;
                    pending += total;
                    bus.idle.afterFast(from, target);
                    pc = target;
                    executed = true;
                    if (bus.idle.probe_active or ((ram and (target >> 24) != region_const) or readSpace32(bus, rom, target, gpio, agb, ram) == null) or
                        target == bus.idle.loop_addr or (bus.idle.extra_count != 0 and bus.idle.isArmed(target)))
                    {
                        break;
                    }
                    queue_n = 0;
                    if (ram) bus.noteFastCode(target);
                    limit = 0;
                    steady = true;
                    refilled = false;
                    continue;
                }
            }
            // MRS / MSR (status register transfers).
            if (group == 0 and (raw & 0x0fbf0fff) == 0x010f0000 and ((raw >> 12) & 15) != 15) {
                const extra = armFetch(space, seq_wait, first_wait, ewram_wait, ahead, &credit, &steady, fetch_extra) orelse break;
                if (comptime trace.supported) if (bus.trace) |t| t.instruction(pc, cycles, cpu.cpsr);
                cpu.r[(raw >> 12) & 15] = ArmOps.readStatus(cpu, raw);
                const total = extra + 1;
                cycles += total;
                pending += total;
                pc +%= 4;
                executed = true;
                continue;
            }
            if ((group == 0 and (raw & 0x0fb0fff0) == 0x0120f000) or (group == 1 and (raw & 0x0fb0f000) == 0x0320f000)) {
                const extra = armFetch(space, seq_wait, first_wait, ewram_wait, ahead, &credit, &steady, fetch_extra) orelse break;
                const before = cpu.cpsr;
                if (comptime trace.supported) if (bus.trace) |t| t.instruction(pc, cycles, cpu.cpsr);
                const operand: u32 = if (group == 1)
                    ror(raw & 255, @truncate((raw >> 8 & 15) * 2))
                else blk: {
                    const m: usize = raw & 15;
                    break :blk if (m == 15) pc +% 8 else cpu.r[m];
                };
                ArmOps.writeStatus(cpu, raw, operand);
                const total = extra + 1;
                cycles += total;
                pending += total;
                pc +%= 4;
                executed = true;
                if ((cpu.cpsr ^ before) & 0xff != 0) {
                    stop = true;
                    break;
                }
                continue;
            }
            break;
        }
        // Recompute writeback decision (single/halfword forms differ only in bit20/bit21 semantics).
        const load = code >= 3;
        const pre = bit(raw, 24);
        const wb = bit(raw, 21);
        const wb_eff = (wb or !pre) and !(load and rd == rn);
        var store_next: u32 = 0;
        var store_follow: u32 = 0;
        const smc_candidate = ram and is_store and bus.codeLineHit(addr, width);
        if (smc_candidate) {
            store_next = if (queue_n != 0) q0 else readRam32(bus, pc +% 4) orelse break;
            store_follow = readRam32(bus, pc +% 8) orelse break;
        }
        const extra = armFetch(space, seq_wait, first_wait, ewram_wait, ahead, &credit, &steady, fetch_extra) orelse {
            break;
        };
        if (comptime trace.supported) if (bus.trace) |t| t.instruction(pc, cycles, cpu.cpsr);
        const region = addr >> 24;
        const fast_region = region == 2 or region == 3 or (region >= 5 and region <= 7);
        // Data timing before the access (same order as Timing.View.access).
        var dcycles: u16 = 0;
        if (region == 4) {
            dcycles = 1;
        } else if (fast_region) {
            dcycles = if (region == 2)
                (if (width == 4) 2 * ewram_wait + 2 else ewram_wait + 1)
            else if (region == 3) 1 else if (region == 5 or region == 6) (if (width == 4) 2 else 1) else 1;
        } else {
            const bank = (region - 8) >> 1;
            dcycles = if (width == 4) @as(u16, first_wait[bank]) + seq_wait[bank] else first_wait[bank];
        }
        var data_extra: u16 = dcycles - 1;
        if (io_seq) {
            if (pending != 0) bus.tick(@intCast(pending));
            batch.pending = 0;
            batch.barrier = true;
            pending = 0;
            if (addr >= 0x04000100 and addr < 0x04000110) {
                const end: u32 = extra + 2;
                io_at = if (!is_store and addr & 2 == 0) end - 2 else end;
                if (io_at != 0) bus.tick(@intCast(io_at));
            }
        }
        if (load) {
            switch (code) {
                3 => {
                    const v = if (io_seq) ioLoad(bus, pc, 1, addr, false) else fastLoad(bus, addr, 1);
                    hook.note(bus, addr, 1, false, v);
                    cpu.r[rd] = sx(8, v);
                },
                4 => {
                    const v = if (io_seq) ioLoad(bus, pc, 4, addr, false) else fastLoad(bus, addr, 4);
                    hook.note(bus, addr, 4, false, v);
                    cpu.r[rd] = ror(v, @truncate(addr << 3));
                },
                5 => {
                    const v = if (io_seq) ioLoad(bus, pc, 2, addr, false) else fastLoad(bus, addr, 2);
                    hook.note(bus, addr, 2, false, v);
                    cpu.r[rd] = ror(v, @truncate((addr & 1) << 3));
                },
                6 => {
                    const v = if (io_seq) ioLoad(bus, pc, 1, addr, false) else fastLoad(bus, addr, 1);
                    hook.note(bus, addr, 1, false, v);
                    cpu.r[rd] = v;
                },
                7 => if (addr & 1 != 0) {
                    const v = if (io_seq) ioLoad(bus, pc, 1, addr, false) else fastLoad(bus, addr, 1);
                    hook.note(bus, addr, 1, false, v);
                    cpu.r[rd] = sx(8, v);
                } else {
                    const v = if (io_seq) ioLoad(bus, pc, 2, addr, false) else fastLoad(bus, addr, 2);
                    hook.note(bus, addr, 2, false, v);
                    cpu.r[rd] = sx(16, v);
                },
                else => unreachable,
            }
        } else {
            const value: u32 = if (rd == 15) cpu.r[15] +% 8 else cpu.r[rd];
            switch (code) {
                0 => {
                    fastStoreIo(bus, io_seq, addr, 4, value);
                    hook.note(bus, addr, 4, true, value);
                },
                1 => {
                    fastStoreIo(bus, io_seq, addr, 2, value);
                    hook.note(bus, addr, 2, true, @as(u16, @truncate(value)));
                },
                2 => {
                    fastStoreIo(bus, io_seq, addr, 1, value);
                    hook.note(bus, addr, 1, true, @as(u8, @truncate(value)));
                },
                else => unreachable,
            }
        }
        if (wb_eff) cpu.r[rn] = wb_addr;
        if (fast_region or io_seq) {
            if (prefetch) {
                credit = idleAdd(seq_wait, ahead +% 4, credit, dcycles);
            } else {
                steady = false;
                credit = 0;
            }
        } else {
            if (credit != 0) {
                const period: u16 = seq_wait[((ahead +% 4) >> 25) - 4];
                if (credit % period == period - 1) data_extra += 1;
            }
            steady = false;
            credit = 0;
        }
        if (load and prefetch and steady) {
            credit = idleAdd(seq_wait, ahead +% 4, credit, 1);
        }
        const base: u32 = if (load) 3 else 2;
        const total = extra + data_extra + base;
        cycles += total;
        if (io_seq) {
            const remaining = total - io_at;
            if (remaining != 0) bus.tick(@intCast(remaining));
            pending = 0;
            batch.pending = 0;
            pc +%= 4;
            cpu.r[15] = pc;
            executed = true;
            stop = true;
            break;
        }
        pending += total;
        pc +%= 4;
        executed = true;

        if (smc_candidate and bus.fastSmcTakeover(pc, 4, store_next, store_follow)) {
            smc_pipe = true;
            break;
        }
    }
    if (!executed) return .fallthrough;
    if (!refilled) timing.next_fetch = if (steady) pc +% 8 else null;
    timing.prefetch_credit = @intCast(@min(credit, 255));
    timing.pipeline_active = true;
    if (!smc_pipe) {
        if (ram and queue_n != 0) {
            const fol = readRam32(bus, pc +% 4) orelse 0;
            bus.fetch_pipe = .{ .current = q0, .following = fol, .addr = pc, .width = 4, .valid = true };
        } else bus.fetch_pipe.valid = false;
    }
    batch.pending = @intCast(pending);
    cyc.* = cycles;
    cpu.r[15] = pc;
    if (stop) return .stop;
    return if (budget_hit) .budget else .fallthrough;
}

inline fn thumbWidth(code: u3, addr: u32) u32 {
    return switch (code) {
        0, 4 => 4,
        1, 5 => 2,
        2, 3, 6 => 1,
        7 => if (addr & 1 != 0) 1 else 2,
    };
}

/// Thumb fetch timing with the steady, credit-free sequential path inlined and
/// the steady sequential credit path reduced to the same arithmetic the ALU
/// loop uses (the sequential wait is constant inside a Game Pak bank).
inline fn thumbFetch(seq_wait: [3]u8, first_wait: [3]u8, ewram_wait: u8, ahead: u32, credit: *u16, steady: *bool, cached: u32) ?u32 {
    if (steady.* and credit.* == 0) return cached;
    if (steady.* and (ahead & 0x1ffff) != 0) {
        const region = ahead >> 24;
        if (region < 8 or region > 12) return null;
        const sw: u16 = seq_wait[(region - 8) >> 1];
        const c = credit.*;
        if (c >= sw) {
            const inc = c - sw + 1;
            const cap = sw * 8;
            const capped = if (inc > cap) cap else inc;
            // Crossing into the next Game Pak bank restarts the buffer at one.
            credit.* = if (ahead +% 2 >= (ahead & 0xfe000000) +% 0x02000000) 1 else capped;
            return 0;
        }
        credit.* = 0;
        return @as(u32, sw) - c - 1;
    }
    return applyFetch(2, false, seq_wait, first_wait, ewram_wait, ahead, credit, steady);
}

/// First ROM address after `pc` that the Thumb fetch path must not enter: a
/// cartridge-register or AgbPrint window, the ROM end, or the end of region 8..12.
inline fn romLimit(pc: u32, rom_len: u32, gpio: bool, agb: bool) u32 {
    var bad: u32 = 0x0d000000;
    // Sequential fetches also depend on the 128 KiB page and the timing bank.
    bad = @min(bad, (pc & 0xfffe0000) +% 0x00020000);
    if (pc < 0x0a000000) {
        bad = @min(bad, 0x0a000000);
    } else if (pc < 0x0c000000) {
        bad = @min(bad, 0x0c000000);
    }
    if (agb) bad = @min(bad, (pc & 0xff000000) +% 0x00fd0000);
    const base32 = pc & 0xfe000000;
    if (gpio) {
        const off = pc & 0x01ffffff;
        bad = @min(bad, base32 +% (if (off < 0xc0) @as(u32, 0xc0) else 0x020000c0));
    }
    if (rom_len < 0x02000000) bad = @min(bad, base32 +% rom_len);
    return bad;
}

/// Gate for entering the Thumb fast loop at `pc_in`. Also used to decide
/// whether an IO barrier may re-enter the loop without a scheduler round.
inline fn thumbEntryOk(bus: anytype, cpu: anytype, pc_in: u32) bool {
    const timing = &bus.timing;
    if (!timing.pipeline_active or cpu.cpsr & 0x20 == 0) return false;
    if (timing.next_fetch) |nf| {
        if (nf != pc_in +% 4) return false;
    }
    if (bus.fetch_pipe.valid or bus.dma.takeover_valid or bus.dma.ready != 0 or bus.dma.overlap) return false;
    if (timing.timing_debt != 0 or bus.irq_gather != 0 or bus.irq_inflight or cpu.irq_unmasked) return false;
    if (bus.halted or bus.stopped or bus.pending != null) return false;
    if (bus.idle.probe_active or bus.idle.override_addr != Idle.none) return false;
    if (pc_in == bus.idle.loop_addr or (bus.idle.extra_count != 0 and bus.idle.isArmed(pc_in))) return false;
    if (bus.matrix != null or bus.vfame != null or bus.multicart != null or bus.reader != null) return false;
    if (bus.irq_delay != 7 or cpu.ldm_glitch or cpu.ldm_glitch_read) return false;
    return true;
}

/// Thumb counterpart of `runArm`: steady ROM execution with local timing.
pub fn runThumb(bus: anytype, cpu: anytype, cyc: *u64, batch: *Timing.Batch, dl: u16, pc_in: u32, io_span: *u16, dl_out: *u16) Result {
    const timing = &bus.timing;
    if (!thumbEntryOk(bus, cpu, pc_in)) return .fallthrough;
    const rom = bus.rom;
    // AgbPrint swaps the ROM tail for its ring buffer; code there must run on the bus.
    const gpio = bus.hasGpio();
    const agb = bus.agb_print.allocated;
    const rom_len: u32 = @intCast(rom.len);
    const seq_wait = timing.seq_wait;
    const first_wait = timing.first_wait;
    const ewram_wait = timing.ewram_wait;
    const prefetch = timing.prefetch_enabled;
    var credit: u16 = timing.prefetch_credit;
    var steady = timing.next_fetch != null;
    var pending: u32 = batch.pending;
    var cycles = cyc.*;
    var pc = pc_in;
    var executed = false;
    var stop = false;
    var refilled = false;
    var io_done = false;
    var io_remaining: u16 = 0;
    var budget_hit = false;
    var deadline: u16 = dl;
    var guard: u32 = @min(@as(u32, deadline), 0xff00);
    var limit: u32 = 0;
    var fetch_extra: u32 = 0;
    // Cached credit parameters for the current limit segment: the sequential
    // wait is constant within a 128 KiB page/32 MiB bank, and the prefetch
    // buffer only refills inside the current Game Pak bank.
    var seq_w: u16 = seq_wait[0];
    var sw8: u16 = 0;
    var bank_end: u32 = 0;
    // The ISA cannot change inside the loop; baseline mode switches set this.
    bus.cpu_thumb = true;
    while (true) {
        if (pending >= guard) {
            budget_hit = true;
            break;
        }
        // Sequential code stays valid until the next cartridge/ROM boundary;
        // only revalidate and recompute the limit when pc reaches it.
        if (pc >= limit) {
            if (!codeOkThumb(rom, pc, gpio, agb)) break;
            const bad = romLimit(pc, rom_len, gpio, agb);
            if (bad <= pc +% 4) break;
            limit = bad - 4;
            seq_w = seq_wait[(pc >> 25) - 4];
            fetch_extra = @as(u32, seq_w) - 1;
            sw8 = seq_w * 8;
            bank_end = (pc & 0xfe000000) +% 0x02000000;
        }
        const ahead = pc +% 4;
        const raw = std.mem.readInt(u16, rom[(pc & 0x01ffffff)..][0..2], .little);
        const grp = raw >> 11;
        const next = pc +% 2;
        // ALU register/immediate groups share one fetch and no data eligibility.
        if (grp <= 7 or (grp == 8 and (raw & 0x400) == 0)) {
            // The tight ALU loop tracks the sequential ROM fetch inline and
            // stops only at a guard, page boundary or non-ALU opcode.
            executed = true;
            var p = pc;
            var g = grp;
            var r = raw;
            while (true) {
                var fextra: u32 = undefined;
                if (steady and credit == 0) {
                    fextra = fetch_extra;
                } else if (!steady) {
                    steady = true;
                    credit = 0;
                    const ahead_p = p +% 4;
                    const bank = (((ahead_p >> 24) - 8) >> 1);
                    fextra = @as(u32, first_wait[bank]) - 1;
                } else {
                    if (credit >= seq_w) {
                        const inc = credit - seq_w + 1;
                        const capped = if (inc > sw8) sw8 else inc;
                        // Crossing into the next Game Pak bank restarts the
                        // buffer at one cycle instead of carrying credit over.
                        credit = if (p +% 6 >= bank_end) 1 else capped;
                        fextra = 0;
                    } else {
                        fextra = seq_w - credit - 1;
                        credit = 0;
                    }
                }
                if (comptime trace.supported) if (bus.trace) |t| t.instruction(p, cycles, cpu.cpsr);
                var base: u32 = 1;
                if (g <= 7) {
                    switch (g) {
                        0, 1, 2 => ArmOps.thumbShiftImmOp(cpu, r & 7, (r >> 3) & 7, @intCast(g), (r >> 6) & 31),
                        3 => ArmOps.thumbAddSubOp(cpu, r & 7, (r >> 3) & 7, (r >> 6) & 7, (r & 0x400) != 0, (r & 0x200) != 0),
                        4 => cpu.r[(r >> 8) & 7] = ArmOps.nz(cpu, r & 255),
                        5 => _ = ArmOps.add(cpu, cpu.r[(r >> 8) & 7], ~@as(u32, r & 255), true, true),
                        6 => {
                            const d: usize = (r >> 8) & 7;
                            cpu.r[d] = ArmOps.add(cpu, cpu.r[d], r & 255, false, true);
                        },
                        7 => {
                            const d: usize = (r >> 8) & 7;
                            cpu.r[d] = ArmOps.add(cpu, cpu.r[d], ~@as(u32, r & 255), true, true);
                        },
                        else => unreachable,
                    }
                } else {
                    base = ArmOps.thumbAluLowOp(cpu, r & 7, (r >> 3) & 7, @truncate(r >> 6));
                }
                p +%= 2;
                if (base != 1) {
                    const internal = base - 1;
                    if (prefetch) {
                        credit = idleAdd(seq_wait, p +% 4, credit, @intCast(internal));
                    } else {
                        steady = false;
                        credit = 0;
                    }
                }
                const total = fextra + base;
                cycles += total;
                pending += total;
                if (pending >= guard or p >= limit) {
                    pc = p;
                    bus.cpu_fallthrough = p;
                    break;
                }
                r = std.mem.readInt(u16, rom[(p & 0x01ffffff)..][0..2], .little);
                g = r >> 11;
                if (!(g <= 7 or (g == 8 and (r & 0x400) == 0))) {
                    pc = p;
                    bus.cpu_fallthrough = p;
                    break;
                }
            }
            continue;
        }
        // Only instructions that can observe r15 need it published; plain ALU
        // groups never read the program counter.
        cpu.r[15] = pc;
        // ALU instructions defer this store to the epilogue; every other form
        // publishes its fallthrough before any bus work below.
        bus.cpu_fallthrough = pc +% 2;
        // Branch, high-register and load-address forms never touch memory or
        // block lists; decode them without the shared pre-decode block.
        if (grp == 8 or grp == 20 or grp == 21 or grp == 26 or grp == 27 or grp == 28 or grp == 30 or grp == 31) {
            if ((grp == 26 or grp == 27) and ((raw >> 8) & 15) >= 14) break;
            const extra = thumbFetch(seq_wait, first_wait, ewram_wait, ahead, &credit, &steady, fetch_extra) orelse break;
            if (comptime trace.supported) if (bus.trace) |t| t.instruction(pc, cycles, cpu.cpsr);
            var base: u32 = 1;
            var control = false;
            var target: u32 = next;
            var reuse_ok = true;
            var refill_width: u32 = 2;
            switch (grp) {
                8 => {
                    const src: u32 = (raw >> 3) & 15;
                    const kind: u2 = @truncate((raw >> 8) & 3);
                    if (kind == 3) {
                        if (raw & 7 != 0) break;
                        const v: u32 = if (src == 15) pc +% 4 else cpu.r[src];
                        base = 3;
                        control = true;
                        if (v & 1 == 0) {
                            ArmOps.flag(cpu, 0x20, false);
                            target = v & 0xfffffffc;
                            refill_width = 4;
                            stop = true;
                        } else {
                            target = v & 0xfffffffe;
                            reuse_ok = target != next;
                        }
                    } else {
                        const dest: u32 = (raw & 7) | ((raw >> 4) & 8);
                        const bval: u32 = if (src == 15) pc +% 4 else cpu.r[src];
                        if (dest == 15) {
                            switch (kind) {
                                0 => {
                                    const t = (pc +% 4 +% bval) & 0xfffffffe;
                                    base = 3;
                                    if (t != next) {
                                        control = true;
                                        target = t;
                                    }
                                },
                                1 => {
                                    base = 1;
                                    _ = ArmOps.add(cpu, pc +% 4, ~bval, true, true);
                                },
                                2 => {
                                    const t = bval & 0xfffffffe;
                                    base = 3;
                                    if (t != next) {
                                        control = true;
                                        target = t;
                                    }
                                },
                                else => unreachable,
                            }
                        } else {
                            ArmOps.thumbHiOp(cpu, dest, src, kind, pc +% 4);
                        }
                    }
                },
                20 => cpu.r[(raw >> 8) & 7] = ((pc +% 4) & 0xfffffffc) +% (@as(u32, raw & 255) * 4),
                21 => cpu.r[(raw >> 8) & 7] = cpu.r[13] +% (@as(u32, raw & 255) * 4),
                26, 27 => {
                    if (ArmOps.cond(cpu, @intCast((raw >> 8) & 15))) {
                        base = 3;
                        const t = pc +% 4 +% (sx(8, raw) *% 2);
                        if (t != next) {
                            control = true;
                            target = t;
                        }
                    }
                },
                28 => {
                    base = 3;
                    control = true;
                    target = pc +% 4 +% (sx(11, raw) *% 2);
                    reuse_ok = target != next;
                },
                30 => cpu.r[14] = pc +% 4 +% (sx(11, raw) *% 4096),
                31 => {
                    const t = (cpu.r[14] +% (@as(u32, raw & 0x7ff) * 2)) & 0xfffffffe;
                    cpu.r[14] = pc +% 3;
                    base = 3;
                    if (t != next) {
                        control = true;
                        target = t;
                    }
                },
                else => unreachable,
            }
            if (control) {
                cpu.r[15] = target;

                bus.cpu_fallthrough = next;
                timing.next_fetch = ahead +% 2;
                timing.prefetch_credit = @intCast(credit);
                const refill = timing.refillFast(target, refill_width, reuse_ok, prefetch);
                refilled = true;
                credit = timing.prefetch_credit;
                const total = extra + refill + base;
                cycles += total;
                pending += total;
                bus.idle.afterFast(pc, target);
                pc = target;
                executed = true;
                if (stop or bus.idle.probe_active or !codeOkThumb(rom, target, gpio, agb) or target == bus.idle.loop_addr or
                    (bus.idle.extra_count != 0 and bus.idle.isArmed(target)))
                {
                    break;
                }
                steady = true;
                refilled = false;
                continue;
            }
            const internal = base -| 1;
            if (internal != 0) {
                if (prefetch and steady) {
                    credit = idleAdd(seq_wait, ahead +% 2, credit, @intCast(internal));
                } else if (!prefetch) {
                    steady = false;
                    credit = 0;
                }
            }
            const total = extra + base;
            cycles += total;
            pending += total;
            pc = next;
            cpu.r[15] = next;
            executed = true;
            continue;
        }
        // Pre-decode data addresses and block lists; reject unsafe forms before timing.
        var mem = false;
        var addr: u32 = 0;
        var code: u3 = 0;
        var width: u32 = 0;
        var load = false;
        var blk = false;
        var invalid = false;
        var blk_list: u16 = 0;
        var blk_count: u32 = 0;
        var blk_reg: usize = 0;
        var blk_end: u32 = 0;
        var blk_a: u32 = 0;
        var blk_dcycles: u16 = 0;
        var blk_load = false;
        var blk_wb = false;
        var io_seq = false;
        var rom_seq = false;
        var rom_direct = false;
        switch (grp) {
            9 => {
                mem = true;
                addr = ((pc +% 4) & 0xfffffffc) +% (@as(u32, raw & 255) * 4);
                code = 4;
                width = 4;
                load = true;
            },
            10, 11 => {
                mem = true;
                code = @intCast((raw >> 9) & 7);
                load = code >= 3;
                addr = cpu.r[(raw >> 3) & 7] +% cpu.r[(raw >> 6) & 7];
                width = thumbWidth(code, addr);
            },
            12...17 => {
                mem = true;
                code = switch (grp) {
                    12 => 0,
                    13 => 4,
                    14 => 2,
                    15 => 6,
                    16 => 1,
                    else => 5,
                };
                load = code >= 3;
                const off: u32 = switch (grp) {
                    12, 13 => @as(u32, raw >> 6 & 31) * 4,
                    16, 17 => @as(u32, raw >> 6 & 31) * 2,
                    else => raw >> 6 & 31,
                };
                addr = cpu.r[(raw >> 3) & 7] +% off;
                width = thumbWidth(code, addr);
            },
            18, 19 => {
                mem = true;
                code = if (grp == 18) 0 else 4;
                load = grp == 19;
                addr = cpu.r[13] +% (@as(u32, raw & 255) * 4);
                width = 4;
            },
            22, 23 => {
                if ((raw & 0xff00) != 0xb000) {
                    if ((raw & 0xf600) != 0xb400) {
                        invalid = true;
                    } else {
                        blk = true;
                        blk_reg = 13;
                        blk_load = (raw >> 11) & 1 != 0;
                        var list: u16 = @truncate(raw & 255);
                        if (raw & 0x100 != 0) list |= if (blk_load) 0x8000 else 0x4000;
                        blk_list = if (list == 0) 0x8000 else list;
                        blk_count = @popCount(blk_list);
                        const size: u32 = if (list == 0) 64 else blk_count * 4;
                        const base = cpu.r[13];
                        blk_end = if (blk_load) base +% size else base -% size;
                        blk_a = if (blk_load) base else blk_end;
                        blk_wb = true;
                    }
                }
            },
            24, 25 => {
                blk = true;
                blk_reg = (raw >> 8) & 7;
                blk_load = grp == 25;
                const list: u16 = @truncate(raw & 255);
                blk_list = if (list == 0) 0x8000 else list;
                blk_count = @popCount(blk_list);
                const size: u32 = if (list == 0) 64 else blk_count * 4;
                const base = cpu.r[blk_reg];
                blk_end = base +% size;
                blk_a = base;
                blk_wb = true;
            },
            26, 27 => if ((raw >> 8) & 15 >= 14) {
                invalid = true;
            },
            8, 20, 21, 28, 30, 31 => {},
            else => invalid = true,
        }
        if (invalid) {
            break;
        }
        if (blk) {
            if (!blk_load and (blk_list & 0x8000) != 0) {
                break;
            }
            if (!blk_load and blk_wb and (blk_list & (@as(u16, 1) << @intCast(blk_reg))) != 0) {
                break;
            }
            const first = blk_a & 0xfffffffc;
            const last = (blk_a +% (blk_count - 1) * 4) & 0xfffffffc;
            const region = first >> 24;
            if (!(region == 2 or region == 3 or (region >= 5 and region <= 7)) or (last >> 24) != region) {
                break;
            }
            blk_dcycles = if (region == 2) 2 * ewram_wait + 2 else if (region == 3) 1 else if (region == 5 or region == 6) 2 else 1;
        }
        if (mem) {
            const region = addr >> 24;
            const fast_region = region == 2 or region == 3 or (region >= 5 and region <= 7);
            const rom_read = load and region >= 8 and region <= 12;
            // IO and ROM reads settle pending bus cycles in View.access.
            io_seq = load and region == 4;
            rom_seq = rom_read;
            if (!fast_region and !rom_read and !io_seq) {
                break;
            }
            if (rom_read) {
                const ra = addr & ~@as(u32, width - 1);
                const off = ra & 0x01ffffff;
                if (!(gpio and ra >= 0x080000c4 and ra <= 0x080000c8) and
                    !(agb and (ra & 0x00ffffff) >= AgbPrint.base) and off + width <= rom_len)
                {
                    rom_direct = true;
                }
            }
        }
        const extra = thumbFetch(seq_wait, first_wait, ewram_wait, ahead, &credit, &steady, fetch_extra) orelse break;
        if (comptime trace.supported) if (bus.trace) |t| t.instruction(pc, cycles, cpu.cpsr);
        var base: u32 = 1;
        var control = false;
        var target: u32 = next;
        var reuse_ok = true;
        var refill_width: u32 = 2;
        var dc: u32 = 0;
        var data_extra: u32 = 0;
        var io_at: u32 = 0;
        switch (grp) {
            8 => {
                const src: u32 = (raw >> 3) & 15;
                const kind: u2 = @truncate((raw >> 8) & 3);
                if (kind == 3) {
                    if (raw & 7 != 0) {
                        break;
                    }
                    const v: u32 = if (src == 15) pc +% 4 else cpu.r[src];
                    base = 3;
                    control = true;
                    if (v & 1 == 0) {
                        ArmOps.flag(cpu, 0x20, false);
                        target = v & 0xfffffffc;
                        refill_width = 4;
                        stop = true;
                    } else {
                        target = v & 0xfffffffe;
                        reuse_ok = target != next;
                    }
                } else {
                    const dest: u32 = (raw & 7) | ((raw >> 4) & 8);
                    const bval: u32 = if (src == 15) pc +% 4 else cpu.r[src];
                    if (dest == 15) {
                        switch (kind) {
                            0 => {
                                const t = (pc +% 4 +% bval) & 0xfffffffe;
                                base = 3;
                                if (t != next) {
                                    control = true;
                                    target = t;
                                }
                            },
                            1 => {
                                base = 1;
                                _ = ArmOps.add(cpu, pc +% 4, ~bval, true, true);
                            },
                            2 => {
                                const t = bval & 0xfffffffe;
                                base = 3;
                                if (t != next) {
                                    control = true;
                                    target = t;
                                }
                            },
                            else => unreachable,
                        }
                    } else {
                        ArmOps.thumbHiOp(cpu, dest, src, kind, pc +% 4);
                    }
                }
            },
            9...19 => {
                const region = addr >> 24;
                const fast_region = region == 2 or region == 3 or (region >= 5 and region <= 7);
                var dcycles: u16 = 0;
                if (region == 4) {
                    dcycles = 1;
                } else if (fast_region) {
                    dcycles = if (region == 2)
                        (if (width == 4) 2 * ewram_wait + 2 else ewram_wait + 1)
                    else if (region == 3)
                        1
                    else if (region == 5 or region == 6)
                        (if (width == 4) 2 else 1)
                    else
                        1;
                } else {
                    const bank = (region - 8) >> 1;
                    dcycles = if (width == 4) @as(u16, first_wait[bank]) + seq_wait[bank] else first_wait[bank];
                }
                data_extra = @as(u32, dcycles - 1);
                dc = 1;
                const rd: usize = if (grp == 9 or grp == 18 or grp == 19) (raw >> 8) & 7 else raw & 7;
                if (io_seq or rom_seq) {
                    if (pending != 0) bus.tick(@intCast(pending));
                    batch.pending = 0;
                    batch.barrier = true;
                    pending = 0;
                    if (addr >= 0x04000100 and addr < 0x04000110) {
                        // Counters sample aligned reads two clocks before completion;
                        // writes (handled by the baseline) commit at the data beat.
                        const end: u32 = extra + 2;
                        io_at = if (addr & 2 == 0) end - 2 else end;
                        if (io_at != 0) bus.tick(@intCast(io_at));
                    }
                }
                if (load) {
                    switch (code) {
                        3 => {
                            const v = if (io_seq) ioLoad(bus, pc, 1, addr, true) else fastLoadData(bus, rom, addr, 1, rom_direct);
                            hook.note(bus, addr, 1, false, v);
                            cpu.r[rd] = sx(8, v);
                        },
                        4 => {
                            const v = if (io_seq) ioLoad(bus, pc, 4, addr, true) else fastLoadData(bus, rom, addr, 4, rom_direct);
                            hook.note(bus, addr, 4, false, v);
                            cpu.r[rd] = ror(v, @truncate(addr << 3));
                        },
                        5 => {
                            const v = if (io_seq) ioLoad(bus, pc, 2, addr, true) else fastLoadData(bus, rom, addr, 2, rom_direct);
                            hook.note(bus, addr, 2, false, v);
                            cpu.r[rd] = ror(v, @truncate((addr & 1) << 3));
                        },
                        6 => {
                            const v = if (io_seq) ioLoad(bus, pc, 1, addr, true) else fastLoadData(bus, rom, addr, 1, rom_direct);
                            hook.note(bus, addr, 1, false, v);
                            cpu.r[rd] = v;
                        },
                        7 => if (addr & 1 != 0) {
                            const v = if (io_seq) ioLoad(bus, pc, 1, addr, true) else fastLoadData(bus, rom, addr, 1, rom_direct);
                            hook.note(bus, addr, 1, false, v);
                            cpu.r[rd] = sx(8, v);
                        } else {
                            const v = if (io_seq) ioLoad(bus, pc, 2, addr, true) else fastLoadData(bus, rom, addr, 2, rom_direct);
                            hook.note(bus, addr, 2, false, v);
                            cpu.r[rd] = sx(16, v);
                        },
                        else => unreachable,
                    }
                } else {
                    const value = cpu.r[rd];
                    switch (code) {
                        0 => {
                            fastStore(bus, addr, 4, value);
                            hook.note(bus, addr, 4, true, value);
                        },
                        1 => {
                            fastStore(bus, addr, 2, value);
                            hook.note(bus, addr, 2, true, @as(u16, @truncate(value)));
                        },
                        2 => {
                            fastStore(bus, addr, 1, value);
                            hook.note(bus, addr, 1, true, @as(u8, @truncate(value)));
                        },
                        else => unreachable,
                    }
                }
                if (fast_region or io_seq) {
                    if (prefetch) {
                        credit = idleAdd(seq_wait, ahead +% 2, credit, dcycles);
                    } else {
                        steady = false;
                        credit = 0;
                    }
                } else {
                    if (credit != 0) {
                        const period = seq_wait[((ahead +% 2) >> 25) - 4];
                        if (credit % period == period - 1) data_extra += 1;
                    }
                    steady = false;
                    credit = 0;
                }
                base = if (load) 3 else 2;
            },
            20 => cpu.r[(raw >> 8) & 7] = ((pc +% 4) & 0xfffffffc) +% (@as(u32, raw & 255) * 4),
            21 => cpu.r[(raw >> 8) & 7] = cpu.r[13] +% (@as(u32, raw & 255) * 4),
            22, 23 => {
                if ((raw & 0xff00) == 0xb000) {
                    const imm = @as(u32, raw & 127) * 4;
                    cpu.r[13] = if (raw & 0x80 != 0) cpu.r[13] -% imm else cpu.r[13] +% imm;
                } else {
                    data_extra = blk_count * @as(u32, blk_dcycles - 1);
                    dc = blk_count;
                    if (prefetch) {
                        credit = idleAdd(seq_wait, ahead +% 2, credit, blk_dcycles * @as(u16, @intCast(blk_count)));
                    } else {
                        steady = false;
                        credit = 0;
                    }
                    var left = blk_list;
                    var a = blk_a;
                    while (left != 0) : (left &= left - 1) {
                        const d: usize = @ctz(left);
                        const baddr = a & 0xfffffffc;
                        if (blk_load) {
                            const v = fastLoad(bus, baddr, 4);
                            hook.note(bus, baddr, 4, false, v);
                            cpu.r[d] = v;
                        } else {
                            const value = cpu.r[d];
                            fastStore(bus, baddr, 4, value);
                            hook.note(bus, baddr, 4, true, value);
                        }
                        a +%= 4;
                    }
                    if (blk_wb and !(blk_load and (blk_list & (@as(u16, 1) << @intCast(blk_reg))) != 0)) cpu.r[blk_reg] = blk_end;
                    if (blk_load and (blk_list & 0x8000) != 0) {
                        cpu.r[15] &= 0xfffffffe;
                        base = blk_count + 4;
                        const t = cpu.r[15];
                        if (t != next) {
                            control = true;
                            target = t;
                        }
                    } else {
                        base = blk_count + @as(u32, if (blk_load) 2 else 1);
                    }
                }
            },
            24, 25 => {
                data_extra = blk_count * @as(u32, blk_dcycles - 1);
                dc = blk_count;
                if (prefetch) {
                    credit = idleAdd(seq_wait, ahead +% 2, credit, blk_dcycles * @as(u16, @intCast(blk_count)));
                } else {
                    steady = false;
                    credit = 0;
                }
                var left = blk_list;
                var a = blk_a;
                while (left != 0) : (left &= left - 1) {
                    const d: usize = @ctz(left);
                    const baddr = a & 0xfffffffc;
                    if (blk_load) {
                        const v = fastLoad(bus, baddr, 4);
                        hook.note(bus, baddr, 4, false, v);
                        cpu.r[d] = v;
                    } else {
                        const value = cpu.r[d];
                        fastStore(bus, baddr, 4, value);
                        hook.note(bus, baddr, 4, true, value);
                    }
                    a +%= 4;
                }
                if (blk_wb and !(blk_load and (blk_list & (@as(u16, 1) << @intCast(blk_reg))) != 0)) cpu.r[blk_reg] = blk_end;
                if (blk_load and (blk_list & 0x8000) != 0) {
                    cpu.r[15] &= 0xfffffffe;
                    base = blk_count + 4;
                    const t = cpu.r[15];
                    if (t != next) {
                        control = true;
                        target = t;
                    }
                } else {
                    base = blk_count + @as(u32, if (blk_load) 2 else 1);
                }
            },
            26, 27 => {
                if (ArmOps.cond(cpu, @intCast((raw >> 8) & 15))) {
                    base = 3;
                    const t = pc +% 4 +% (sx(8, raw) *% 2);
                    if (t != next) {
                        control = true;
                        target = t;
                    }
                }
            },
            28 => {
                base = 3;
                control = true;
                target = pc +% 4 +% (sx(11, raw) *% 2);
                reuse_ok = target != next;
            },
            30 => cpu.r[14] = pc +% 4 +% (sx(11, raw) *% 4096),
            31 => {
                const t = (cpu.r[14] +% (@as(u32, raw & 0x7ff) * 2)) & 0xfffffffe;
                cpu.r[14] = pc +% 3;
                base = 3;
                if (t != next) {
                    control = true;
                    target = t;
                }
            },
            else => unreachable,
        }
        if (control) {
            cpu.r[15] = target;

            bus.cpu_fallthrough = next;
            timing.next_fetch = ahead +% 2;
            timing.prefetch_credit = @intCast(credit);
            const refill = timing.refillFast(target, refill_width, reuse_ok, prefetch);
            refilled = true;
            credit = timing.prefetch_credit;
            const total = extra + data_extra + refill + base;
            cycles += total;
            pending += total;
            bus.idle.afterFast(pc, target);
            pc = target;
            executed = true;
            if (stop or bus.idle.probe_active or !codeOkThumb(rom, target, gpio, agb) or target == bus.idle.loop_addr or
                (bus.idle.extra_count != 0 and bus.idle.isArmed(target)))
            {
                break;
            }
            steady = true;
            refilled = false;
            continue;
        }
        const internal = base -| (dc + 1);
        if (internal != 0) {
            if (prefetch and steady) {
                credit = idleAdd(seq_wait, ahead +% 2, credit, @intCast(internal));
            } else if (!prefetch) {
                steady = false;
                credit = 0;
            }
        }
        const total = extra + data_extra + base;
        cycles += total;
        if (io_seq or rom_seq) {
            // The access already settled prior pending cycles; charge this
            // instruction and re-enter the straight-line loop with a fresh
            // deadline when the machine is still quiet.
            const remaining = total - io_at;
            if (remaining != 0) bus.tick(@intCast(remaining));
            pending = 0;
            batch.pending = 0;
            pc = next;
            cpu.r[15] = next;
            executed = true;
            // Publish the same pipeline state the epilogue would write before the
            // scheduler re-enters, then check the full entry gate for the new PC.
            timing.next_fetch = if (steady) pc +% 4 else null;
            timing.prefetch_credit = @intCast(@min(credit, 255));
            timing.pipeline_active = true;
            bus.fetch_pipe.valid = false;
            if (remaining < deadline and bus.straightContinuable(cpu, 0x20) and thumbEntryOk(bus, cpu, pc)) {
                const next_dl = bus.nextEventWide(deadline - @as(u16, @intCast(remaining)));
                if (next_dl != 0) {
                    deadline = next_dl;
                    guard = @min(@as(u32, deadline), 0xff00);
                    dl_out.* = next_dl;
                    batch.barrier = false;
                    continue;
                }
            }
            io_done = true;
            io_remaining = @intCast(remaining);
            break;
        }
        pending += total;
        pc = next;
        cpu.r[15] = next;
        executed = true;
    }
    if (!executed) return if (budget_hit) .budget else .fallthrough;
    if (!refilled) timing.next_fetch = if (steady) pc +% 4 else null;
    timing.prefetch_credit = @intCast(@min(credit, 255));
    timing.pipeline_active = true;
    bus.fetch_pipe.valid = false;
    batch.pending = @intCast(pending);
    cyc.* = cycles;
    cpu.r[15] = pc;
    if (io_done) {
        io_span.* = io_remaining;
        return .io;
    }
    return if (stop) .stop else if (budget_hit) .budget else .fallthrough;
}
