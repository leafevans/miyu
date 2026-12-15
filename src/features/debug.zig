// SPDX-License-Identifier: MPL-2.0
//! A non-invasive debugger whose breakpoints match logical PC, not bank or ISA.
//! Trace entries describe the next fetch, not retirement: an interrupt or
//! idle cycle can take the place of the displayed instruction. The core is
//! borrowed and must outlive the debugger.
const std = @import("std");
const Core = @import("../core.zig").Core;
const Symbols = @import("symbols.zig").Symbols;
const Self = @This();

core: *Core,
/// Optional ELF symbol table borrowed from the caller.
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
/// A contiguous byte range sampled at instruction boundaries. Watchpoints
/// detect changes made by a step; transient accesses that restore the same
/// bytes before the instruction ends are not observable this way.
pub const Watchpoint = struct { address: u32, length: u8 };

/// Creates a debugger over a borrowed core. The caller keeps ownership and must
/// not free the core while the debugger is in use.
pub fn init(core: *Core) Self {
    return .{ .core = core };
}

/// Attaches an ELF symbol table to trace/disassembly lookup. The caller keeps
/// ownership and must keep it alive while the debugger uses it.
pub fn setSymbols(self: *Self, symbols: ?*const Symbols) void {
    self.symbols = symbols;
}

/// Returns the symbol name covering `addr`, if any.
pub fn symbolAt(self: *const Self, addr: u32) ?[]const u8 {
    const symbols = self.symbols orelse return null;
    return symbols.nameAt(addr);
}

/// Copy of either CPU's register file, tagged with the active model.
pub const Registers = union(enum) {
    gb: @import("../cpu/sm83.zig"),
    gba: @import("../cpu/arm.zig"),
};

/// Returns a snapshot of the active CPU's registers by value; no reference into
/// the core is kept.
pub fn registers(self: *const Self) Registers {
    return switch (self.core.*) {
        .gb => |*m| .{ .gb = m.cpu },
        .gba => |*m| .{ .gba = m.cpu },
    };
}

/// Current CPU byte map, including GB access restrictions and 16-bit wrap.
/// Avoid GBA halfword reads: those can clock EEPROM or access RTC GPIO.
pub fn peek(self: *const Self, addr: u32) u8 {
    return switch (self.core.*) {
        .gb => |*m| m.bus.read(@truncate(addr)),
        .gba => |*m| m.bus.read8(addr),
    };
}

/// Writes one byte through the CPU byte map. GBA IO and save accesses keep
/// their normal side effects; this is a debugger poke, not a raw memory map.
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

/// Adds a logical PC breakpoint, ignoring duplicates. Returns
/// `error.InvalidAddress` for GB addresses above 0xffff and
/// `error.BreakpointsFull`
/// once 32 entries are present.
pub fn addBreakpoint(self: *Self, addr: u32) !void {
    if (self.core.* == .gb and addr > 0xffff) return error.InvalidAddress;
    if (self.index(addr) != null) return;
    if (self.count == self.points.len) return error.BreakpointsFull;
    self.points[self.count] = addr;
    self.count += 1;
}

/// Removes a breakpoint and returns whether it was present. Removal swaps the
/// last entry into the freed slot, so insertion order is not preserved.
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
    /// Copy of the CPU registers at capture time.
    regs: Registers,
    /// Elapsed console dots at capture time: GB base clock or GBA clock.
    cycles: u64,
    /// Disassembly of the next fetch; its text() borrows this field.
    instruction: Instruction,
    /// ELF symbol containing the next fetch PC, when a symbol table is loaded.
    symbol: ?[]const u8 = null,
};

/// Returns the current registers, dot count and disassembly of the next fetch
/// without stepping the core.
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

/// Steps once and returns the pre-step snapshot, ignoring a breakpoint at the
/// current PC. Sets `watch_hit` when a change watchpoint fired. Errors from
/// Core.step are propagated.
pub fn step(self: *Self) !Trace {
    const before = self.trace();
    try self.advance();
    return before;
}

/// Outcome of run or runTraced: why it stopped, how many steps ran and the PC
/// that was checked when it stopped.
pub const Stop = struct {
    /// Breakpoint, change watchpoint or budget, whichever the check reached first.
    reason: enum { breakpoint, watchpoint, budget },
    /// Number of completed Core.step calls in this run.
    steps: usize,
    /// PC inspected at the stop; that instruction has not run yet.
    pc: u32,
    /// First changed watched address when `reason == .watchpoint`.
    watch: ?u32 = null,
};

/// Runs until a breakpoint or until `budget` steps have run, without recording a
/// trace. Shared semantics live in runTraced.
pub fn run(self: *Self, budget: usize) !Stop {
    return self.runTraced(budget, &.{});
}

/// Records the first min(out.len, steps) snapshots; each step costs one unit
/// even in HALT. A breakpoint wins ties with budget exhaustion. Entries past
/// the stop stay untouched; step errors propagate.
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

/// One decoded instruction: fetch address, ISA, width and formatted text. The
/// text buffer is inline, so a copied Instruction keeps its text; `text()`
/// borrows the value and is invalidated on re-decode.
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

    /// Mnemonic and operands in the inline buffer; invalidated on re-decode or
    /// destroy.
    pub fn text(self: *const Instruction) []const u8 {
        return self.buffer[0..self.len];
    }

    fn print(self: *Instruction, comptime fmt: []const u8, args: anytype) void {
        self.len = (std.fmt.bufPrint(&self.buffer, fmt, args) catch unreachable).len;
    }
};

/// Decodes in the current CPU mode: common loads, arithmetic and control flow;
/// other encodings stay as data with their real width. Byte reads only, so GBA
/// save/GPIO registers aren't clocked.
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
