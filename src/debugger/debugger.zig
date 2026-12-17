// SPDX-License-Identifier: MPL-2.0
//! Non-invasive debugger facade: breakpoints match logical PC, not bank/ISA.
//! Trace entries describe the next fetch, not retirement — an interrupt or
//! idle cycle can replace the shown instruction. `Core` is borrowed and must
//! outlive the debugger. Focused helpers live beside this file: `registers`,
//! `memory`, `condition`, `disasm` and `stack`. `Debugger` re-exports their
//! public types so callers keep one namespace, and owns the stateful parts:
//! breakpoints, watchpoints, the access log, trace capture and stepping.
const std = @import("std");
const Core = @import("../core.zig").Core;
const Symbols = @import("symbols.zig").Symbols;
const hook = @import("hook.zig");
const regs = @import("registers.zig");
const memory = @import("memory.zig");
const condition = @import("condition.zig");
const disasm = @import("disasm.zig");
const stack = @import("stack.zig");
const Self = @This();

/// Borrowed machine; the caller keeps it alive for the debugger's lifetime.
core: *Core,
/// Optional ELF symbol table, borrowed.
symbols: ?*const Symbols = null,
/// Logical PC breakpoints in insertion order; `count` entries are live.
points: [32]u32 = undefined,
count: usize = 0,
/// Condition per breakpoint slot; empty means unconditional.
point_conditions: [32]Condition = @splat(Condition{}),
/// Installed watchpoints in insertion order; `watch_count` entries are live.
watchpoints: [max_watchpoints]Watchpoint = undefined,
watch_count: usize = 0,
/// First byte of the first watchpoint match during the most recent step.
watch_hit: ?u32 = null,
/// Kind of the watchpoint that produced `watch_hit`.
watch_hit_kind: ?WatchpointKind = null,
/// Index into `watchpoints` of the watchpoint that produced `watch_hit`.
watch_hit_index: ?usize = null,
/// Ring of recorded CPU data accesses; `access_log_count` entries are live.
access_log: [max_access_log]Access = undefined,
access_log_count: usize = 0,
access_log_enabled: bool = false,
/// Logical PC of the instruction currently stepped; context for hook records.
step_pc: u32 = 0,

pub const max_watchpoints = 16;
pub const max_watch_bytes = 32;
pub const max_access_log = 256;
/// Maximum stored condition length in bytes; see `condition.max_bytes`.
pub const max_condition_bytes = condition.max_bytes;

/// Which CPU data accesses a watchpoint matches.
pub const WatchpointKind = enum {
    /// Any CPU write to the range, including a write of the same value (Z2).
    write,
    /// Any CPU read from the range (Z3).
    read,
    /// Any CPU read or write touching the range (Z4).
    access,
};

/// A byte range watched for CPU data accesses of `kind`. `condition` is an
/// optional expression evaluated per accessed byte (see `setWatchpointCondition`).
pub const Watchpoint = struct {
    address: u32,
    length: u8,
    kind: WatchpointKind = .write,
    condition: Condition = .{},
};

/// One recorded CPU data access. `pc` is the address of the instruction that
/// made the access; `value` is the read result or written data zero-extended.
pub const Access = struct {
    address: u32,
    size: u8,
    is_write: bool,
    value: u32,
    pc: u32,
};

/// Fixed-size stored condition text and length; see `condition.Condition`.
pub const Condition = condition.Condition;

/// Errors from installing a condition: `InvalidCondition` or `ConditionTooLong`.
pub const ConditionError = condition.Error;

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
pub const Registers = regs.Registers;

/// Snapshot of the active CPU's registers by value; no reference into the core.
pub fn registers(self: *const Self) Registers {
    return regs.snapshot(self.core);
}

/// Reads a named CPU register (ARM `r0`-`r15`/`ip`/`sp`/`lr`/`pc`/`cpsr`; SM83
/// `a`/`b`/`c`/`d`/`e`/`f`/`h`/`l`/`af`/`bc`/`de`/`hl`/`pc`/`sp`), ASCII
/// case-insensitive. Returns null for an unknown name.
pub fn readRegister(self: *const Self, name: []const u8) ?i32 {
    return regs.read(self.core, name);
}

/// Writes a named CPU register; false for an unknown name. Values are masked
/// like the hardware fields (8-bit SM83 registers, 16-bit pairs, CPSR as given).
pub fn writeRegister(self: *Self, name: []const u8, value: i32) bool {
    return regs.write(self.core, name, value);
}

/// Current CPU byte map (GB access restrictions, 16-bit wrap). Avoid GBA
/// halfword reads: they can clock EEPROM or RTC GPIO. See `memory.peek`.
pub fn peek(self: *const Self, addr: u32) u8 {
    return memory.peek(self.core, addr);
}

/// Writes one byte through the CPU byte map; GBA IO/save side effects apply.
/// This is a debugger poke, not a raw memory write. See `memory.poke`.
pub fn poke(self: *Self, addr: u32, value: u8) void {
    memory.poke(self.core, addr, value);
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
    self.point_conditions[self.count] = .{};
    self.count += 1;
}

/// Removes a breakpoint, returning whether it was present. Swaps the last entry
/// into the freed slot, so insertion order isn't preserved.
pub fn removeBreakpoint(self: *Self, addr: u32) bool {
    const i = self.index(addr) orelse return false;
    self.count -= 1;
    self.points[i] = self.points[self.count];
    self.point_conditions[i] = self.point_conditions[self.count];
    self.point_conditions[self.count] = .{};
    return true;
}

/// Removes a breakpoint condition; returns whether the breakpoint exists.
pub fn clearBreakpointCondition(self: *Self, addr: u32) bool {
    const i = self.index(addr) orelse return false;
    self.point_conditions[i] = .{};
    return true;
}

/// Replaces the breakpoint condition at `addr`; empty or whitespace-only text
/// clears it. Registers are read at the current PC before the instruction runs.
/// Invalid text leaves the prior condition. Errors: `BreakpointNotFound`,
/// `InvalidCondition`, `ConditionTooLong`.
pub fn setBreakpointCondition(self: *Self, addr: u32, text: []const u8) !void {
    const i = self.index(addr) orelse return error.BreakpointNotFound;
    try condition.store(self.core, &self.point_conditions[i], text, false);
}

/// Adds a breakpoint that stops only when `text` is true; if `addr` is already
/// a breakpoint its condition is replaced. Invalid text installs nothing and
/// leaves any existing breakpoint untouched.
pub fn addConditionalBreakpoint(self: *Self, addr: u32, text: []const u8) !void {
    var stored: Condition = .{};
    try condition.store(self.core, &stored, text, false);
    try self.addBreakpoint(addr);
    const i = self.index(addr).?;
    self.point_conditions[i] = stored;
}

fn validateWatchRange(self: *const Self, addr: u32, length: u8) !void {
    if (length == 0 or length > max_watch_bytes) return error.InvalidWatchpointLength;
    const end = @as(u64, addr) + length;
    if (self.core.* == .gb and end > 0x10000) return error.InvalidAddress;
    if (end > @as(u64, 1) << 32) return error.InvalidAddress;
}

/// Adds a write watchpoint: stops after any CPU write touching
/// `addr..addr+length`, including a store of the same value. `length` is 1..32
/// bytes and the range must stay in the active address space. Errors:
/// `InvalidWatchpointLength`, `InvalidAddress`, `WatchpointsFull`.
pub fn addWatchpoint(self: *Self, addr: u32, length: u8) !void {
    return self.addWatchpointKind(addr, length, .write);
}

/// Adds a `kind` watchpoint over `addr..addr+length` (1..32 bytes, within the
/// active address space). Duplicates are allowed so one range can be watched
/// for several kinds. Errors: `InvalidWatchpointLength`, `InvalidAddress`,
/// `WatchpointsFull`.
pub fn addWatchpointKind(self: *Self, addr: u32, length: u8, kind: WatchpointKind) !void {
    try self.validateWatchRange(addr, length);
    if (self.watch_count == max_watchpoints) return error.WatchpointsFull;
    self.watchpoints[self.watch_count] = .{ .address = addr, .length = length, .kind = kind };
    self.watch_count += 1;
}

/// Adds a watchpoint + condition in one step. Condition is validated before
/// anything is installed; a failed call installs nothing. Errors are those of
/// `addWatchpointKind` plus `InvalidCondition`, `ConditionTooLong`.
pub fn addConditionalWatchpoint(self: *Self, addr: u32, length: u8, kind: WatchpointKind, text: []const u8) !void {
    var stored: Condition = .{};
    try condition.store(self.core, &stored, text, true);
    try self.validateWatchRange(addr, length);
    if (self.watch_count == max_watchpoints) return error.WatchpointsFull;
    self.watchpoints[self.watch_count] = .{ .address = addr, .length = length, .kind = kind, .condition = stored };
    self.watch_count += 1;
}

/// Removes the watchpoint at `slot` (insertion order), shifting later entries
/// down to keep indices stable; returns whether the slot was valid. Pending
/// `watch_hit` state is left untouched.
pub fn removeWatchpoint(self: *Self, slot: usize) bool {
    if (slot >= self.watch_count) return false;
    self.watch_count -= 1;
    var i = slot;
    while (i < self.watch_count) : (i += 1) self.watchpoints[i] = self.watchpoints[i + 1];
    return true;
}

/// Removes the first watchpoint matching `address` + `kind` (length ignored,
/// mirroring GDB's `z2`/`z3`/`z4` removal); returns whether one was found.
pub fn removeWatchpointAt(self: *Self, addr: u32, kind: WatchpointKind) bool {
    for (self.watchpoints[0..self.watch_count], 0..) |watch, i| {
        if (watch.address == addr and watch.kind == kind) return self.removeWatchpoint(i);
    }
    return false;
}

/// Removes all watchpoints and clears the last hit.
pub fn clearWatchpoints(self: *Self) void {
    self.watch_count = 0;
    self.clearWatchHit();
}

/// Number of installed watchpoints (insertion order), at most `max_watchpoints`.
pub fn watchpointCount(self: *const Self) usize {
    return self.watch_count;
}

/// Copy of the watchpoint at `slot` (insertion order), or null past the end.
pub fn watchpointAt(self: *const Self, slot: usize) ?Watchpoint {
    if (slot >= self.watch_count) return null;
    return self.watchpoints[slot];
}

/// Replaces the condition on watchpoint `slot`; empty text clears it. For
/// watchpoint conditions, `value` is the accessed byte's value (new on write,
/// read on read) and `address` is that byte's address; registers are read at
/// the moment of access. Invalid text leaves the prior condition. Errors:
/// `WatchpointNotFound`, `InvalidCondition`, `ConditionTooLong`.
pub fn setWatchpointCondition(self: *Self, slot: usize, text: []const u8) !void {
    if (slot >= self.watch_count) return error.WatchpointNotFound;
    try condition.store(self.core, &self.watchpoints[slot].condition, text, true);
}

/// Like `setWatchpointCondition`, selecting the first watchpoint matching
/// `addr` + `kind`. Errors: `WatchpointNotFound`, `InvalidCondition`,
/// `ConditionTooLong`.
pub fn setWatchpointConditionAt(self: *Self, addr: u32, kind: WatchpointKind, text: []const u8) !void {
    for (self.watchpoints[0..self.watch_count], 0..) |watch, i| {
        if (watch.address == addr and watch.kind == kind) {
            try condition.store(self.core, &self.watchpoints[i].condition, text, true);
            return;
        }
    }
    return error.WatchpointNotFound;
}

/// Clears watchpoint `slot`'s condition; returns whether the slot was valid.
pub fn clearWatchpointCondition(self: *Self, slot: usize) bool {
    if (slot >= self.watch_count) return false;
    self.watchpoints[slot].condition = .{};
    return true;
}

/// Enables/disables recording CPU data accesses into the bounded access log.
/// Existing entries are kept; `clearAccessLog` empties them. The log is
/// independent of watchpoints and records only while stepping or running.
pub fn setAccessLogEnabled(self: *Self, enabled: bool) void {
    self.access_log_enabled = enabled;
}

/// Whether CPU data accesses are currently being recorded.
pub fn accessLogEnabled(self: *const Self) bool {
    return self.access_log_enabled;
}

/// Drops every recorded access without changing whether logging is enabled.
pub fn clearAccessLog(self: *Self) void {
    self.access_log_count = 0;
}

/// Number of recorded accesses (0..`max_access_log`).
pub fn accessLogCount(self: *const Self) usize {
    return self.access_log_count;
}

/// Recorded data accesses in chronological order, oldest first. Bounded to
/// `max_access_log` entries; when full, the oldest entry is dropped per access.
pub fn accessLog(self: *const Self) []const Access {
    return self.access_log[0..self.access_log_count];
}

fn appendAccess(self: *Self, access: hook.Access) void {
    const entry: Access = .{ .address = access.address, .size = access.size, .is_write = access.is_write, .value = access.value, .pc = self.step_pc };
    if (self.access_log_count == max_access_log) {
        std.mem.copyForwards(Access, self.access_log[0 .. max_access_log - 1], self.access_log[1..max_access_log]);
        self.access_log[max_access_log - 1] = entry;
    } else {
        self.access_log[self.access_log_count] = entry;
        self.access_log_count += 1;
    }
}

fn onAccess(ctx: *anyopaque, access: hook.Access) void {
    const self: *Self = @ptrCast(@alignCast(ctx));
    self.observe(access);
}

/// Called synchronously for every CPU data access while the hook is armed.
fn observe(self: *Self, access: hook.Access) void {
    // GB instruction fetches share Timed.read with data reads. At hook time
    // PC still points at the fetched byte, so filter that one case (a data read
    // whose address equals the live PC is skipped too). GBA fetches bypass the
    // hooked data methods entirely.
    if (self.core.* == .gb and !access.is_write and (access.address & 0xffff) == self.core.gb.cpu.pc) return;
    if (self.access_log_enabled) self.appendAccess(access);
    if (self.watch_hit != null) return;
    const access_start: u64 = access.address;
    const access_end: u64 = access_start + access.size;
    for (self.watchpoints[0..self.watch_count], 0..) |watch, wi| {
        switch (watch.kind) {
            .write => if (!access.is_write) continue,
            .read => if (access.is_write) continue,
            .access => {},
        }
        const watch_start: u64 = watch.address;
        const watch_end: u64 = watch_start + watch.length;
        if (access_start >= watch_end or watch_start >= access_end) continue;
        var byte_address = @max(access_start, watch_start);
        const end = @min(access_end, watch_end);
        while (byte_address < end) : (byte_address += 1) {
            const hit_address: u32 = @intCast(byte_address);
            var matched = true;
            if (!watch.condition.isEmpty()) {
                const bit_offset: u6 = @intCast((byte_address - access_start) * 8);
                const byte_value: u64 = (@as(u64, access.value) >> bit_offset) & 0xff;
                matched = condition.evaluate(self.core, &watch.condition, byte_address, byte_value, true);
            }
            if (matched) {
                self.watch_hit = hit_address;
                self.watch_hit_kind = watch.kind;
                self.watch_hit_index = wi;
                return;
            }
        }
    }
}

/// Executes one core step. The access hook is armed only for the duration of
/// the step and only when a watchpoint or the access log needs it. Clears the
/// previous watch hit and records `step_pc` so hook entries name the right
/// instruction. Errors from `Core.step` propagate.
fn advance(self: *Self) !void {
    self.clearWatchHit();
    self.step_pc = self.core.pc();
    if (self.watch_count != 0 or self.access_log_enabled) {
        const bus: *anyopaque = switch (self.core.*) {
            .gb => |*m| @ptrCast(&m.bus),
            .gba => |*m| @ptrCast(&m.bus),
        };
        hook.arm(bus, self, onAccess);
        defer hook.disarm();
        _ = try self.core.step();
    } else {
        _ = try self.core.step();
    }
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
/// current PC. Sets `watch_hit`/`watch_hit_kind`/`watch_hit_index` if a
/// watchpoint matched during the stepped instruction. Errors from Core.step
/// propagate.
pub fn step(self: *Self) !Trace {
    const before = self.trace();
    try self.advance();
    return before;
}

/// Outcome of run/runTraced: why it stopped, steps completed and the PC checked
/// at the stop. `next` and `finish` return the same shape: `.step` means the
/// requested instruction (or call, for `next`) completed; `.finish` means the
/// current function returned to its caller. `run`/`runTraced` only ever report
/// `.breakpoint`, `.watchpoint` or `.budget`.
pub const Stop = struct {
    /// Breakpoint (whose condition held), watchpoint, budget, or the successful
    /// completion of a `next` (`.step`) or `finish` (`.finish`).
    reason: enum { breakpoint, watchpoint, budget, step, finish },
    /// Completed steps: Core.step calls for `run`/`runTraced`; for `next` and
    /// `finish`, executed instructions, where a 32-bit Thumb BL/BLX pair counts
    /// once even though the CPU core steps it as two halfwords.
    steps: usize,
    /// PC inspected at the stop; that instruction hasn't run yet.
    pc: u32,
    /// First matched watched byte address when `reason == .watchpoint`.
    watch: ?u32 = null,
    /// Kind of the watchpoint that fired when `reason == .watchpoint`.
    watch_kind: ?WatchpointKind = null,
};

/// Runs until a breakpoint (whose condition holds), a watchpoint match or
/// `budget` steps, without recording a trace. Shared semantics live in runTraced.
pub fn run(self: *Self, budget: usize) !Stop {
    return self.runTraced(budget, &.{});
}

/// Records the first min(out.len, steps) snapshots (one unit per step, even in
/// HALT). Breakpoints (condition true) win ties with budget exhaustion; a
/// breakpoint whose condition is false does not stop the run. Watchpoints fire
/// during the step that made the matching CPU data access, even when the
/// instructions at the start and end of the step leave memory unchanged.
/// Entries past the stop stay untouched; step errors propagate.
pub fn runTraced(self: *Self, budget: usize, out: []Trace) !Stop {
    self.clearWatchHit();
    var n: usize = 0;
    while (true) : (n += 1) {
        const pc = self.core.pc();
        if (self.index(pc)) |bi| {
            if (condition.evaluate(self.core, &self.point_conditions[bi], 0, 0, false)) {
                return .{ .reason = .breakpoint, .steps = n, .pc = pc };
            }
        }
        if (n == budget) return .{ .reason = .budget, .steps = n, .pc = pc };
        if (n < out.len) {
            out[n] = try self.step();
        } else {
            try self.advance();
        }
        if (self.watch_hit) |address| return .{ .reason = .watchpoint, .steps = n + 1, .pc = self.core.pc(), .watch = address, .watch_kind = self.watch_hit_kind };
    }
}

/// Fixed-size heuristic stack frame; see `stack.Frame`.
pub const Frame = stack.Frame;

/// Maximum number of stack words one heuristic scan inspects (GBA 64 words =
/// 256 bytes, GB 64 words = 128 bytes). Bounds false positives and work;
/// deeper callers are not reported.
pub const max_stack_scan_words = stack.max_scan_words;

/// Fills `out` with the current frame first, then caller frames found by a
/// bounded, allocation-free heuristic; returns how many were written (at most
/// `out.len`). The current frame is `(pc, sp)` from the live registers. On
/// GBA the immediate caller comes from LR when it looks like code, then stack
/// words from SP are scanned for return addresses. On SM83 only stack words
/// from SP are scanned (little-endian); LR does not exist there.
///
/// This is not a DWARF or frame-pointer unwinder. A stack word is accepted when
/// it lands in a valid code region after masking bit 0 (GBA: ROM 0x08000000-
/// 0x0E000000 or EWRAM/IWRAM 0x02000000-0x04000000, with alignment checked;
/// GB: ROM 0x0001-0x7fff). Words that do not look like return addresses are
/// skipped: on ARM they are usually saved registers, on SM83 locals or pushed
/// data. A candidate that repeats a frame already in `out` ends the scan to
/// avoid cycles; the scan also stops at `out.len`, after `max_stack_scan_words`
/// words, or at the end of the plausible stack area. False positives (a data
/// word that looks like code) and false negatives (return addresses outside
/// the accepted regions, deep stacks, or code running from other memory) are
/// possible. `finish` uses the same candidate rules through `stack.returnAddress`.
/// `symbol` is filled from the attached symbol table via `symbolAt`.
pub fn stackTrace(self: *const Self, out: []Frame) usize {
    return stack.trace(self.core, self.symbols, out);
}

/// Clears the pending watchpoint hit so a fresh control operation reports only
/// its own accesses.
fn clearWatchHit(self: *Self) void {
    self.watch_hit = null;
    self.watch_hit_kind = null;
    self.watch_hit_index = null;
}

/// Stop value for a watchpoint matched by the most recent step, if any.
fn watchStopResult(self: *const Self, steps: usize) ?Stop {
    const address = self.watch_hit orelse return null;
    return .{ .reason = .watchpoint, .steps = steps, .pc = self.core.pc(), .watch = address, .watch_kind = self.watch_hit_kind };
}

/// Whether a breakpoint at `pc` exists and its condition holds right now.
fn breakpointHit(self: *const Self, pc: u32) bool {
    const bi = self.index(pc) orelse return false;
    return condition.evaluate(self.core, &self.point_conditions[bi], 0, 0, false);
}

/// Whether the Thumb instruction at `pc` is a 32-bit BL/BLX pair. The
/// ARM7TDMI core steps such a pair as two halfwords; debugger-level stepping
/// executes both halves as one instruction.
fn thumbPairAt(self: *const Self, pc: u32) bool {
    if (self.core.* != .gba or self.core.gba.cpu.cpsr & 32 == 0) return false;
    const h1 = memory.readWord16(self.core, pc);
    if ((h1 & 0xf800) != 0xf000) return false;
    const h2 = memory.readWord16(self.core, pc +% 2);
    return (h2 & 0xe800) == 0xe800;
}

/// One debugger-level instruction: a normal `advance`, except that a 32-bit
/// Thumb BL/BLX pair is executed to completion (both halfwords, each with the
/// access hook armed) so next/finish never stop between the two halves and
/// count the pair as one step.
fn advanceInstruction(self: *Self) !void {
    const pair = self.thumbPairAt(self.core.pc());
    try self.advance();
    if (pair) try self.advance();
}

/// Return address of a call instruction at `pc`, or null when the instruction
/// is not a call. Only PC, CPU mode and fetched bytes are inspected, so a
/// conditional call is still treated as a call: if its condition fails, one
/// step falls through to the same return address and `next` completes.
/// ARM: BL, BLX register and BLX immediate (all conditions); Thumb: the 32-bit
/// BL/BLX pair and BLX register; SM83: CALL (0xCD/0xC4/0xCC/0xD4/0xDC) and RST.
fn callReturnAddress(self: *const Self, pc: u32) ?u32 {
    switch (self.core.*) {
        .gb => {
            return switch (self.peek(pc)) {
                0xc4, 0xcc, 0xcd, 0xd4, 0xdc => pc +% 3,
                0xc7, 0xcf, 0xd7, 0xdf, 0xe7, 0xef, 0xf7, 0xff => pc +% 1,
                else => null,
            };
        },
        .gba => |*m| {
            if (m.cpu.cpsr & 32 != 0) {
                const h1 = memory.readWord16(self.core, pc);
                if ((h1 & 0xf800) == 0xf000) {
                    const h2 = memory.readWord16(self.core, pc +% 2);
                    if ((h2 & 0xe800) == 0xe800) return pc +% 4;
                }
                if (h1 & 0xff87 == 0x4780) return pc +% 2; // blx rM
                return null;
            }
            const op = memory.readWord32(self.core, pc);
            const cc: u4 = @truncate(op >> 28);
            if (cc == 15) {
                // BLX(1) immediate: 1111 101H imm24.
                if (op & 0xfe000000 == 0xfa000000) return pc +% 4;
                return null;
            }
            if (op & 0x0f000000 == 0x0b000000) return pc +% 4; // BL
            if (op & 0x0ffffff0 == 0x012fff30) return pc +% 4; // BLX register
            return null;
        },
    }
}

/// Steps over one instruction. If the instruction at the current PC is a call
/// it executes the call and keeps stepping until the call returns to the
/// instruction after it, so the caller's next instruction has not run yet.
/// Non-call instructions behave like `step`: exactly one instruction runs.
///
/// A breakpoint at the original PC is ignored for the whole operation; a
/// breakpoint (whose condition holds) elsewhere, including at the call's
/// return address, stops the operation with `.breakpoint` before that
/// instruction runs. Watchpoints and the access log stay armed exactly as for
/// `step`; a watchpoint hit stops with `.watchpoint` after the accessing
/// instruction (its PC is the next instruction, as in `run`). Budget
/// exhaustion returns `.budget` with steps == budget; budget 0 executes
/// nothing. On success the reason is `.step` (one instruction, or a call
/// completed). No hardware breakpoints or snapshots are used.
pub fn next(self: *Self, budget: usize) !Stop {
    self.clearWatchHit();
    const start_pc = self.core.pc();
    if (budget == 0) return .{ .reason = .budget, .steps = 0, .pc = start_pc };
    const return_pc = self.callReturnAddress(start_pc);
    var n: usize = 0;
    while (true) {
        try self.advanceInstruction();
        n += 1;
        if (self.watchStopResult(n)) |stop| return stop;
        const pc = self.core.pc();
        if (pc != start_pc and self.breakpointHit(pc)) return .{ .reason = .breakpoint, .steps = n, .pc = pc };
        if (return_pc) |ret| {
            if (pc == ret) return .{ .reason = .step, .steps = n, .pc = pc };
            if (n == budget) return .{ .reason = .budget, .steps = n, .pc = pc };
        } else {
            return .{ .reason = .step, .steps = n, .pc = pc };
        }
    }
}

/// Runs until the current function returns to its caller; at the stop PC the
/// return address has been reached (the caller's instruction there has not run
/// yet) and the reason is `.finish`. The return target is chosen before
/// stepping: ARM/Thumb use LR masked and validated as code, falling back to
/// stack words from SP; SM83 scans stack words from SP for a ROM return
/// address (see `stackTrace` for the candidate rules). If none is plausible,
/// returns `error.NoReturnAddress` without executing anything.
///
/// Normal breakpoint (condition true) and watchpoint checks apply. A
/// breakpoint at the starting PC is ignored until the function loops back to
/// it; a breakpoint at the return address wins and reports `.breakpoint` at
/// that PC. Watchpoint hits stop after the accessing instruction with
/// `.watchpoint`. Budget exhaustion (after budget steps without reaching the
/// return address) returns `.budget`; budget 0 executes nothing. Hooks and the
/// access log are armed per step exactly as in `step`, and `watch_hit` is
/// fresh for each call.
pub fn finish(self: *Self, budget: usize) !Stop {
    self.clearWatchHit();
    const return_pc = stack.returnAddress(self.core) orelse return error.NoReturnAddress;
    const start_pc = self.core.pc();
    var n: usize = 0;
    while (true) {
        const pc = self.core.pc();
        if ((n != 0 or pc != start_pc) and self.breakpointHit(pc)) return .{ .reason = .breakpoint, .steps = n, .pc = pc };
        if (pc == return_pc) return .{ .reason = .finish, .steps = n, .pc = pc };
        if (n == budget) return .{ .reason = .budget, .steps = n, .pc = pc };
        try self.advanceInstruction();
        n += 1;
        if (self.watchStopResult(n)) |stop| return stop;
    }
}

/// Instruction set selected from the current CPU mode; see `disasm.Isa`.
pub const Isa = disasm.Isa;

/// One decoded instruction: fetch address, ISA, width and formatted text.
/// The inline buffer survives copies; `text()` borrows the value and is
/// invalidated on re-decode.
pub const Instruction = disasm.Instruction;

/// Decodes one instruction in the current CPU mode using only byte reads of the
/// CPU map (`peek`; no save/GPIO clocking), so it has no side effects. Coverage
/// and syntax are documented on `disasm.disassemble`.
pub fn disassemble(self: *const Self, addr: u32) Instruction {
    return disasm.disassemble(self.core, addr);
}

test {
    _ = @import("tests.zig");
}
