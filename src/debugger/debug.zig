// SPDX-License-Identifier: MPL-2.0
//! Non-invasive debugger: breakpoints match logical PC, not bank/ISA. Trace
//! entries describe the next fetch, not retirement — an interrupt or idle cycle
//! can replace the shown instruction. Core is borrowed, outlives the debugger.
const std = @import("std");
const Core = @import("../core.zig").Core;
const Symbols = @import("symbols.zig").Symbols;
const Self = @This();

core: *Core,
/// Optional ELF symbol table, borrowed.
symbols: ?*const Symbols = null,
points: [32]u32 = undefined,
count: usize = 0,
watchpoints: [max_watchpoints]Watchpoint = undefined,
watch_count: usize = 0,
watch_before: [max_watchpoints][max_watch_bytes]u8 = undefined,
/// First byte changed by the most recent step, if any.
watch_hit: ?u32 = null,

pub const max_watchpoints = 16;
pub const max_watch_bytes = 32;
/// Contiguous byte range sampled at instruction boundaries. Detects changes
/// made by a step; accesses restored within the same instruction aren't seen.
pub const Watchpoint = struct { address: u32, length: u8 };

/// Debugger over a borrowed core; caller owns the core and keeps it alive.
pub fn init(core: *Core) Self {
    return .{ .core = core };
}

/// Attaches a borrowed ELF symbol table for trace/disassembly lookup; caller
/// keeps it alive.
pub fn setSymbols(self: *Self, symbols: ?*const Symbols) void {
    self.symbols = symbols;
}

/// Symbol name covering `addr`, if any.
pub fn symbolAt(self: *const Self, addr: u32) ?[]const u8 {
    const symbols = self.symbols orelse return null;
    return symbols.nameAt(addr);
}

/// Copy of either CPU's register file, tagged with the active model.
pub const Registers = union(enum) {
    gb: @import("../cpu/sm83.zig"),
    gba: @import("../cpu/arm.zig"),
};

/// Snapshot of the active CPU's registers by value; no reference into the core.
pub fn registers(self: *const Self) Registers {
    return switch (self.core.*) {
        .gb => |*m| .{ .gb = m.cpu },
        .gba => |*m| .{ .gba = m.cpu },
    };
}

fn eqName(a: []const u8, b: []const u8) bool {
    return std.ascii.eqlIgnoreCase(a, b);
}

fn gbaRegisterIndex(name: []const u8) ?u8 {
    if (name.len >= 2 and (name[0] == 'r' or name[0] == 'R')) {
        const register_index = std.fmt.parseInt(u8, name[1..], 10) catch return null;
        return if (register_index <= 15) register_index else null;
    }
    if (eqName(name, "sp")) return 13;
    if (eqName(name, "lr")) return 14;
    if (eqName(name, "pc")) return 15;
    if (eqName(name, "ip")) return 12;
    return null;
}

/// Reads a named CPU register (ARM r0-r15/ip/sp/lr/pc/cpsr; SM83
/// a/b/c/d/e/f/h/l/af/bc/de/hl/pc/sp), ASCII case-insensitive.
pub fn readRegister(self: *const Self, name: []const u8) ?i32 {
    switch (self.core.*) {
        .gba => |*m| {
            if (gbaRegisterIndex(name)) |register_index| return @bitCast(m.cpu.r[register_index]);
            if (eqName(name, "cpsr")) return @bitCast(m.cpu.cpsr);
            return null;
        },
        .gb => |*m| {
            const cpu = &m.cpu;
            if (eqName(name, "a")) return cpu.a;
            if (eqName(name, "f")) return cpu.f;
            if (eqName(name, "b")) return @as(i32, @intCast(cpu.bc >> 8));
            if (eqName(name, "c")) return @as(i32, @intCast(cpu.bc & 0xff));
            if (eqName(name, "d")) return @as(i32, @intCast(cpu.de >> 8));
            if (eqName(name, "e")) return @as(i32, @intCast(cpu.de & 0xff));
            if (eqName(name, "h")) return @as(i32, @intCast(cpu.hl >> 8));
            if (eqName(name, "l")) return @as(i32, @intCast(cpu.hl & 0xff));
            if (eqName(name, "af")) return @intCast((@as(u32, cpu.a) << 8) | (cpu.f & 0xf0));
            if (eqName(name, "bc")) return cpu.bc;
            if (eqName(name, "de")) return cpu.de;
            if (eqName(name, "hl")) return cpu.hl;
            if (eqName(name, "pc")) return cpu.pc;
            if (eqName(name, "sp")) return cpu.sp;
            return null;
        },
    }
}

/// Writes a named CPU register; false for an unknown name. Values are masked
/// like the hardware fields (8-bit SM83 registers, 16-bit pairs, CPSR as given).
pub fn writeRegister(self: *Self, name: []const u8, value: i32) bool {
    const raw: u32 = @bitCast(value);
    switch (self.core.*) {
        .gba => |*m| {
            if (gbaRegisterIndex(name)) |register_index| {
                m.cpu.r[register_index] = raw;
                return true;
            }
            if (eqName(name, "cpsr")) {
                m.cpu.cpsr = raw;
                return true;
            }
            return false;
        },
        .gb => |*m| {
            const cpu = &m.cpu;
            if (eqName(name, "a")) {
                cpu.a = @truncate(raw);
                return true;
            }
            if (eqName(name, "f")) {
                cpu.f = @truncate(raw & 0xf0);
                return true;
            }
            if (eqName(name, "b") or eqName(name, "c")) {
                cpu.bc = setPairByte(cpu.bc, eqName(name, "b"), raw);
                return true;
            }
            if (eqName(name, "d") or eqName(name, "e")) {
                cpu.de = setPairByte(cpu.de, eqName(name, "d"), raw);
                return true;
            }
            if (eqName(name, "h") or eqName(name, "l")) {
                cpu.hl = setPairByte(cpu.hl, eqName(name, "h"), raw);
                return true;
            }
            if (eqName(name, "af")) {
                cpu.a = @truncate(raw >> 8);
                cpu.f = @truncate(raw & 0xf0);
                return true;
            }
            if (eqName(name, "bc")) {
                cpu.bc = @truncate(raw);
                return true;
            }
            if (eqName(name, "de")) {
                cpu.de = @truncate(raw);
                return true;
            }
            if (eqName(name, "hl")) {
                cpu.hl = @truncate(raw);
                return true;
            }
            if (eqName(name, "pc")) {
                cpu.pc = @truncate(raw);
                return true;
            }
            if (eqName(name, "sp")) {
                cpu.sp = @truncate(raw);
                return true;
            }
            return false;
        },
    }
}

fn setPairByte(pair: u16, high: bool, value: u32) u16 {
    const byte: u16 = @truncate(value);
    return if (high) (pair & 0x00ff) | ((byte & 0xff) << 8) else (pair & 0xff00) | (byte & 0xff);
}

/// Current CPU byte map (GB access restrictions, 16-bit wrap). Avoid GBA
/// halfword reads: they can clock EEPROM or RTC GPIO.
pub fn peek(self: *const Self, addr: u32) u8 {
    return switch (self.core.*) {
        .gb => |*m| m.bus.read(@truncate(addr)),
        .gba => |*m| m.bus.read8(addr),
    };
}

/// Writes one byte through the CPU byte map; GBA IO/save side effects apply.
/// This is a debugger poke, not a raw memory write.
pub fn poke(self: *Self, addr: u32, value: u8) void {
    switch (self.core.*) {
        .gb => |*m| m.bus.write(@truncate(addr), value),
        .gba => |*m| m.bus.write8(addr, value),
    }
}

fn index(self: *const Self, addr: u32) ?usize {
    for (self.points[0..self.count], 0..) |pc, i| if (pc == addr) return i;
    return null;
}

/// Adds a logical PC breakpoint, ignoring duplicates. Errors:
/// `InvalidAddress` for GB addresses above 0xffff, `BreakpointsFull` at 32.
pub fn addBreakpoint(self: *Self, addr: u32) !void {
    if (self.core.* == .gb and addr > 0xffff) return error.InvalidAddress;
    if (self.index(addr) != null) return;
    if (self.count == self.points.len) return error.BreakpointsFull;
    self.points[self.count] = addr;
    self.count += 1;
}

/// Removes a breakpoint, returning whether it was present. Swaps the last entry
/// into the freed slot, so insertion order isn't preserved.
pub fn removeBreakpoint(self: *Self, addr: u32) bool {
    const i = self.index(addr) orelse return false;
    self.count -= 1;
    self.points[i] = self.points[self.count];
    return true;
}

/// Adds a byte-range change watchpoint (`length` 1..32, must stay in the
/// address space). Errors: `InvalidWatchpointLength`, `InvalidAddress`,
/// `WatchpointsFull`.
pub fn addWatchpoint(self: *Self, addr: u32, length: u8) !void {
    if (length == 0 or length > max_watch_bytes) return error.InvalidWatchpointLength;
    const end = @as(u64, addr) + length;
    if (self.core.* == .gb and end > 0x10000) return error.InvalidAddress;
    if (end > @as(u64, 1) << 32) return error.InvalidAddress;
    if (self.watch_count == max_watchpoints) return error.WatchpointsFull;
    self.watchpoints[self.watch_count] = .{ .address = addr, .length = length };
    self.watch_count += 1;
}

/// Removes all change watchpoints and clears the last hit.
pub fn clearWatchpoints(self: *Self) void {
    self.watch_count = 0;
    self.watch_hit = null;
}

fn captureWatch(self: *Self) void {
    for (self.watchpoints[0..self.watch_count], 0..) |watch, wi| {
        for (0..watch.length) |i| {
            self.watch_before[wi][i] = self.peek(watch.address + @as(u32, @intCast(i)));
        }
    }
}

fn checkWatch(self: *Self) void {
    self.watch_hit = null;
    for (self.watchpoints[0..self.watch_count], 0..) |watch, wi| {
        for (0..watch.length) |i| {
            const address = watch.address + @as(u32, @intCast(i));
            if (self.peek(address) != self.watch_before[wi][i]) {
                self.watch_hit = address;
                return;
            }
        }
    }
}

fn advance(self: *Self) !void {
    self.captureWatch();
    _ = try self.core.step();
    self.checkWatch();
}

/// A debugger snapshot: register copies, elapsed dots and the next instruction.
pub const Trace = struct {
    /// CPU registers copied at capture time.
    regs: Registers,
    /// Elapsed console dots at capture: GB base clock or GBA clock.
    cycles: u64,
    /// Disassembly of the next fetch; its text() borrows this field.
    instruction: Instruction,
    /// ELF symbol containing the next fetch PC, if a symbol table is loaded.
    symbol: ?[]const u8 = null,
};

/// Current registers, dot count and next-fetch disassembly without stepping.
pub fn trace(self: *const Self) Trace {
    return .{
        .regs = self.registers(),
        .cycles = switch (self.core.*) {
            inline else => |*m| m.cycles,
        },
        .instruction = self.disassemble(self.core.pc()),
        .symbol = self.symbolAt(self.core.pc()),
    };
}

/// Steps once, returning the pre-step snapshot and ignoring a breakpoint at the
/// current PC. Sets `watch_hit` if a change watchpoint fired. Errors from
/// Core.step propagate.
pub fn step(self: *Self) !Trace {
    const before = self.trace();
    try self.advance();
    return before;
}

/// Outcome of run/runTraced: why it stopped, steps completed and the PC checked
/// at the stop.
pub const Stop = struct {
    /// Breakpoint, change watchpoint or budget, whichever was reached first.
    reason: enum { breakpoint, watchpoint, budget },
    /// Completed Core.step calls in this run.
    steps: usize,
    /// PC inspected at the stop; that instruction hasn't run yet.
    pc: u32,
    /// First changed watched address when `reason == .watchpoint`.
    watch: ?u32 = null,
};

/// Runs until a breakpoint or `budget` steps, without recording a trace. Shared
/// semantics live in runTraced.
pub fn run(self: *Self, budget: usize) !Stop {
    return self.runTraced(budget, &.{});
}

/// Records the first min(out.len, steps) snapshots (one unit per step, even in
/// HALT). Breakpoints win ties with budget exhaustion; entries past the stop
/// stay untouched; step errors propagate.
pub fn runTraced(self: *Self, budget: usize, out: []Trace) !Stop {
    self.watch_hit = null;
    var n: usize = 0;
    while (true) : (n += 1) {
        const pc = self.core.pc();
        if (self.index(pc) != null) return .{ .reason = .breakpoint, .steps = n, .pc = pc };
        if (n == budget) return .{ .reason = .budget, .steps = n, .pc = pc };
        if (n < out.len) {
            out[n] = try self.step();
        } else {
            try self.advance();
        }
        if (self.watch_hit) |address| return .{ .reason = .watchpoint, .steps = n + 1, .pc = self.core.pc(), .watch = address };
    }
}

/// One decoded instruction: fetch address, ISA, width and formatted text.
/// The inline buffer survives copies; `text()` borrows the value and is
/// invalidated on re-decode.
pub const Instruction = struct {
    /// Logical decode address; GB addresses are masked to 16 bits.
    address: u32,
    /// Instruction set selected from the current CPU mode.
    isa: enum { sm83, arm, thumb },
    /// Fetch width in bytes, 1 to 4.
    size: u8,
    /// Raw fetched bytes; only the first `size` are meaningful.
    bytes: [4]u8 = @splat(0),
    buffer: [64]u8 = undefined,
    len: usize = 0,

    /// Mnemonic and operands; invalidated on re-decode or destroy.
    pub fn text(self: *const Instruction) []const u8 {
        return self.buffer[0..self.len];
    }

    fn print(self: *Instruction, comptime fmt: []const u8, args: anytype) void {
        self.len = (std.fmt.bufPrint(&self.buffer, fmt, args) catch unreachable).len;
    }
};

/// Decodes one instruction in the current CPU mode: common loads, arithmetic
/// and control flow; other encodings stay as data at their real width. Byte
/// reads only (no save/GPIO clocking).
pub fn disassemble(self: *const Self, addr: u32) Instruction {
    var ins: Instruction = switch (self.core.*) {
        .gb => .{ .address = addr & 0xffff, .isa = .sm83, .size = gbSize(self.peek(addr)) },
        .gba => |*m| if (m.cpu.cpsr & 32 != 0)
            .{ .address = addr, .isa = .thumb, .size = 2 }
        else
            .{ .address = addr, .isa = .arm, .size = 4 },
    };
    for (ins.bytes[0..ins.size], 0..) |*b, i| b.* = self.peek(addr +% @as(u32, @intCast(i)));
    switch (ins.isa) {
        .sm83 => decodeGb(&ins),
        .thumb => decodeThumb(&ins, std.mem.readInt(u16, ins.bytes[0..2], .little)),
        .arm => decodeArm(&ins, std.mem.readInt(u32, &ins.bytes, .little)),
    }
    return ins;
}

fn gbSize(op: u8) u8 {
    return switch (op) {
        0x01, 0x08, 0x11, 0x21, 0x31, 0xc2, 0xc3, 0xc4, 0xca, 0xcc, 0xcd, 0xd2, 0xd4, 0xda, 0xdc, 0xea, 0xfa => 3,
        0x06, 0x0e, 0x10, 0x16, 0x18, 0x1e, 0x20, 0x26, 0x28, 0x2e, 0x30, 0x36, 0x38, 0x3e, 0xc6, 0xcb, 0xce, 0xd6, 0xde, 0xe0, 0xe6, 0xe8, 0xee, 0xf0, 0xf6, 0xf8, 0xfe => 2,
        else => 1,
    };
}

fn decodeGb(ins: *Instruction) void {
    const r = [_][]const u8{ "b", "c", "d", "e", "h", "l", "(hl)", "a" };
    const rr = [_][]const u8{ "bc", "de", "hl", "sp" };
    const alu = [_][]const u8{ "add a,", "adc a,", "sub", "sbc a,", "and", "xor", "or", "cp" };
    const op = ins.bytes[0];
    const y = (op >> 3) & 7;
    const v = ins.bytes[1];
    const w = std.mem.readInt(u16, ins.bytes[1..3], .little);
    switch (op) {
        0 => ins.print("nop", .{}),
        0x10 => ins.print("stop", .{}),
        0x76 => ins.print("halt", .{}),
        0xc9 => ins.print("ret", .{}),
        0xd9 => ins.print("reti", .{}),
        0xf3 => ins.print("di", .{}),
        0xfb => ins.print("ei", .{}),
        0x01, 0x11, 0x21, 0x31 => ins.print("ld {s}, ${x:0>4}", .{ rr[y >> 1], w }),
        0x06, 0x0e, 0x16, 0x1e, 0x26, 0x2e, 0x36, 0x3e => ins.print("ld {s}, ${x:0>2}", .{ r[y], v }),
        0x40...0x75, 0x77...0x7f => ins.print("ld {s}, {s}", .{ r[y], r[op & 7] }),
        0x80...0xbf => ins.print("{s} {s}", .{ alu[y], r[op & 7] }),
        0xc6, 0xce, 0xd6, 0xde, 0xe6, 0xee, 0xf6, 0xfe => ins.print("{s} ${x:0>2}", .{ alu[y], v }),
        0xea => ins.print("ld (${x:0>4}), a", .{w}),
        0xfa => ins.print("ld a, (${x:0>4})", .{w}),
        0xc3 => ins.print("jp ${x:0>4}", .{w}),
        0xcd => ins.print("call ${x:0>4}", .{w}),
        0x18, 0x20, 0x28, 0x30, 0x38 => {
            const cc = [_][]const u8{ "", "nz, ", "z, ", "nc, ", "c, " };
            const delta: u16 = @bitCast(@as(i16, @as(i8, @bitCast(v))));
            ins.print("jr {s}${x:0>4}", .{ cc[y - 3], @as(u16, @truncate(ins.address)) +% 2 +% delta });
        },
        0xcb => {
            const shifts = [_][]const u8{ "rlc", "rrc", "rl", "rr", "sla", "sra", "swap", "srl" };
            const group = [_][]const u8{ "bit", "res", "set" };
            const bit = (v >> 3) & 7;
            if (v < 64) return ins.print("{s} {s}", .{ shifts[bit], r[v & 7] });
            ins.print("{s} {d}, {s}", .{ group[(v >> 6) - 1], bit, r[v & 7] });
        },
        else => switch (ins.size) {
            1 => ins.print(".db ${x:0>2}", .{op}),
            2 => ins.print(".db ${x:0>2}, ${x:0>2}", .{ op, v }),
            else => ins.print(".db ${x:0>2}, ${x:0>2}, ${x:0>2}", .{ op, v, ins.bytes[2] }),
        },
    }
}

const conditions = [_][]const u8{ "eq", "ne", "cs", "cc", "mi", "pl", "vs", "vc", "hi", "ls", "ge", "lt", "gt", "le", "" };

fn signedOffset(comptime bits: comptime_int, op: u32) u32 {
    const value: i32 = @bitCast(op << (32 - bits));
    return @bitCast(value >> (32 - bits));
}

fn decodeThumb(ins: *Instruction, op: u16) void {
    const imm = [_][]const u8{ "movs", "cmp", "adds", "subs" };
    const pc = ins.address +% 4;
    switch (op) {
        0x2000...0x3fff => ins.print("{s} r{d}, #{d}", .{ imm[(op >> 11) & 3], (op >> 8) & 7, op & 255 }),
        0x4800...0x4fff => ins.print("ldr r{d}, [pc, #{d}]", .{ (op >> 8) & 7, (op & 255) * 4 }),
        0xd000...0xddff => ins.print("b{s} 0x{x:0>8}", .{ conditions[(op >> 8) & 15], pc +% (signedOffset(8, op) << 1) }),
        0xdf00...0xdfff => ins.print("swi #{d}", .{op & 255}),
        0xe000...0xe7ff => ins.print("b 0x{x:0>8}", .{pc +% (signedOffset(11, op) << 1)}),
        else => if (op & 0xff87 == 0x4700)
            ins.print("bx r{d}", .{(op >> 3) & 15})
        else
            ins.print(".hword 0x{x:0>4}", .{op}),
    }
}

fn decodeArm(ins: *Instruction, op: u32) void {
    const code = op >> 28;
    if (code < 15) {
        const cc = conditions[code];
        if (op & 0x0ffffff0 == 0x012fff10) return ins.print("bx{s} r{d}", .{ cc, op & 15 });
        if (op & 0x0e000000 == 0x0a000000) {
            const target = ins.address +% 8 +% (signedOffset(24, op) << 2);
            return ins.print("b{s}{s} 0x{x:0>8}", .{ if (op & 0x01000000 != 0) "l" else "", cc, target });
        }
        const rd = (op >> 12) & 15;
        const rn = (op >> 16) & 15;
        const rot: u5 = @intCast(((op >> 8) & 15) * 2);
        const v = ((op & 255) >> rot) | ((op & 255) << (0 -% rot));
        switch ((op >> 20) & 255) {
            0x3a => return ins.print("mov{s} r{d}, #{d}", .{ cc, rd, v }),
            0x35 => return ins.print("cmp{s} r{d}, #{d}", .{ cc, rn, v }),
            0x28, 0x24 => return ins.print("{s}{s} r{d}, r{d}, #{d}", .{ if (op & 0x800000 != 0) "add" else "sub", cc, rd, rn, v }),
            0x58, 0x59 => return ins.print("{s}{s} r{d}, [r{d}, #{d}]", .{ if (op & 0x100000 != 0) "ldr" else "str", cc, rd, rn, op & 0xfff }),
            0xf0...0xff => return ins.print("swi{s} #{d}", .{ cc, op & 0xffffff }),
            else => {},
        }
    }
    ins.print(".word 0x{x:0>8}", .{op});
}

test "GB breakpoint priority, trace ownership and bounded loop" {
    var rom: [0x150]u8 = @splat(0);
    @memcpy(rom[0x100..0x106], &[_]u8{ 0x3e, 42, 0x18, 0xfe, 0xcb, 0x7c });
    var core = try Core.init(.gb, &rom);
    var dbg = init(&core);
    try dbg.addBreakpoint(0x102);
    try dbg.addBreakpoint(0x102);
    try std.testing.expectError(error.InvalidAddress, dbg.addBreakpoint(65536));
    var history: [1]Trace = undefined;
    const hit = try dbg.runTraced(1, &history);
    try std.testing.expect(hit.reason == .breakpoint and hit.steps == 1 and hit.pc == 0x102);
    try std.testing.expectEqualStrings("ld a, $2a", history[0].instruction.text());
    try std.testing.expect(history[0].regs.gb.a == 1 and dbg.registers().gb.a == 42);
    try std.testing.expect((try dbg.run(0)).reason == .breakpoint);
    const branch = try dbg.step();
    try std.testing.expectEqualStrings("jr $0102", branch.instruction.text());
    try std.testing.expect(branch.cycles > 0 and dbg.removeBreakpoint(0x102));
    const stop = try dbg.runTraced(4, &history);
    try std.testing.expect(stop.reason == .budget and stop.steps == 4 and stop.pc == 0x102);
    try std.testing.expectEqualStrings("bit 7, h", dbg.disassemble(0x104).text());
}

test "GBA byte view preserves EEPROM and decodes both modes" {
    const rom = [_]u8{ 42, 0, 0xa0, 0xe3, 0xfe, 0xff, 0xff, 0xea, 0xfe, 0xe7, 0, 0 };
    var core = try Core.init(.gba, &rom);
    try core.setSaveKind(.eeprom512);
    core.gba.bus.save.output_bits = 8;
    var dbg = init(&core);
    _ = dbg.disassemble(0x0d000000);
    try std.testing.expectEqual(8, core.gba.bus.save.output_bits);
    const before = try dbg.step();
    try std.testing.expectEqualStrings("mov r0, #42", before.instruction.text());
    try std.testing.expect(before.regs.gba.r[0] == 0 and dbg.registers().gba.r[0] == 42);
    try std.testing.expectEqualStrings("b 0x08000004", dbg.trace().instruction.text());
    core.gba.cpu.cpsr |= 32;
    try std.testing.expectEqualStrings("b 0x08000008", dbg.disassemble(0x08000008).text());
    try std.testing.expectEqualStrings(".hword 0x0000", dbg.disassemble(0x0800000a).text());
}

test "change watchpoints stop on the instruction that modifies watched bytes" {
    var rom: [0x150]u8 = @splat(0);
    // ld a,$42; ld ($c000),a; ld a,$43; ld ($c001),a; jr -2
    @memcpy(rom[0x100..0x10c], &[_]u8{ 0x3e, 0x42, 0xea, 0x00, 0xc0, 0x3e, 0x43, 0xea, 0x01, 0xc0, 0x18, 0xfe });
    var core = try Core.init(.gb, &rom);
    var dbg = init(&core);
    try std.testing.expectError(error.InvalidWatchpointLength, dbg.addWatchpoint(0xc000, 0));
    try std.testing.expectError(error.InvalidAddress, dbg.addWatchpoint(0xffff, 2));
    try dbg.addWatchpoint(0xc000, 2);
    const stop = try dbg.run(10);
    try std.testing.expect(stop.reason == .watchpoint and stop.steps == 2 and stop.pc == 0x105);
    try std.testing.expectEqual(@as(?u32, 0xc000), stop.watch);
    try std.testing.expect(dbg.watch_hit.? == 0xc000 and dbg.peek(0xc000) == 0x42);
    try std.testing.expectEqual(@as(u8, 0x42), dbg.peek(0xc000));
    try std.testing.expectEqual(@as(u8, 0x42), core.gb.bus.wram[0]);
    // Next step changes the same watched range at its second byte.
    const next = try dbg.run(2);
    try std.testing.expect(next.reason == .watchpoint and next.steps == 2 and next.watch.? == 0xc001);
    dbg.clearWatchpoints();
    const after = try dbg.run(100);
    try std.testing.expect(after.reason == .budget);
}

test "debugger traces expose the ELF symbol covering the next PC" {
    const rom = [_]u8{ 0, 0, 0xa0, 0xe3 };
    var core = try Core.init(.gba, &rom);
    var entries = [_]@import("symbols.zig").Entry{.{ .address = 0x08000000, .size = 4, .name = "main" }};
    var bytes: [0]u8 = .{};
    var symbols: Symbols = .{ .bytes = bytes[0..], .entries = entries[0..] };
    var dbg = init(&core);
    dbg.setSymbols(&symbols);
    try std.testing.expectEqualStrings("main", dbg.symbolAt(0x08000002).?);
    try std.testing.expectEqualStrings("main", dbg.trace().symbol.?);
    dbg.setSymbols(null);
    try std.testing.expect(dbg.trace().symbol == null);
}
