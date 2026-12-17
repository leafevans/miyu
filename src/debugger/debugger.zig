// SPDX-License-Identifier: MPL-2.0
//! Non-invasive debugger: breakpoints match logical PC, not bank/ISA. Trace
//! entries describe the next fetch, not retirement — an interrupt or idle cycle
//! can replace the shown instruction. Core is borrowed, outlives the debugger.
const std = @import("std");
const Core = @import("../core.zig").Core;
const Symbols = @import("symbols.zig").Symbols;
const hook = @import("hook.zig");
const Self = @This();

core: *Core,
/// Optional ELF symbol table, borrowed.
symbols: ?*const Symbols = null,
points: [32]u32 = undefined,
count: usize = 0,
point_conditions: [32]Condition = @splat(Condition{}),
watchpoints: [max_watchpoints]Watchpoint = undefined,
watch_count: usize = 0,
/// First byte of the first watchpoint match during the most recent step.
watch_hit: ?u32 = null,
/// Kind of the watchpoint that produced `watch_hit`.
watch_hit_kind: ?WatchpointKind = null,
/// Index into `watchpoints` of the watchpoint that produced `watch_hit`.
watch_hit_index: ?usize = null,
access_log: [max_access_log]Access = undefined,
access_log_count: usize = 0,
access_log_enabled: bool = false,
/// Logical PC of the instruction currently stepped; context for hook records.
step_pc: u32 = 0,

pub const max_watchpoints = 16;
pub const max_watch_bytes = 32;
pub const max_access_log = 256;
pub const max_condition_bytes = 64;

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

/// Fixed-size condition storage; no allocation. Empty (`len == 0`) means
/// unconditional. Text is copied and trimmed on install.
pub const Condition = struct {
    text: [max_condition_bytes]u8 = @splat(0),
    len: u8 = 0,

    pub fn slice(self: *const Condition) []const u8 {
        return self.text[0..self.len];
    }

    pub fn isEmpty(self: *const Condition) bool {
        return self.len == 0;
    }
};

/// Errors from installing a condition. `InvalidCondition` covers syntax errors,
/// unknown register names and `value`/`address` outside a watchpoint condition;
/// `ConditionTooLong` is returned above 64 bytes.
pub const ConditionError = error{ InvalidCondition, ConditionTooLong };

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
    gba: @import("../cpu/arm7tdmi.zig"),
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
    try self.storeCondition(&self.point_conditions[i], text, false);
}

/// Adds a breakpoint that stops only when `text` is true; if `addr` is already
/// a breakpoint its condition is replaced. Invalid text installs nothing and
/// leaves any existing breakpoint untouched.
pub fn addConditionalBreakpoint(self: *Self, addr: u32, text: []const u8) !void {
    var stored: Condition = .{};
    try self.storeCondition(&stored, text, false);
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

/// Adds a write (change) watchpoint for backwards compat: stops after any CPU
/// write touching `address..address+length`, including a same-value write.
/// `length` 1..32 and must stay in the address space. Errors:
/// `InvalidWatchpointLength`, `InvalidAddress`, `WatchpointsFull`.
pub fn addWatchpoint(self: *Self, addr: u32, length: u8) !void {
    return self.addWatchpointKind(addr, length, .write);
}

/// Adds a `kind` watchpoint over `address..address+length` (1..32 bytes, within
/// the active address space). Duplicates allowed so one range can be watched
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
    try self.storeCondition(&stored, text, true);
    try self.validateWatchRange(addr, length);
    if (self.watch_count == max_watchpoints) return error.WatchpointsFull;
    self.watchpoints[self.watch_count] = .{ .address = addr, .length = length, .kind = kind, .condition = stored };
    self.watch_count += 1;
}

/// Removes the watchpoint at `index` (insertion order), shifting later entries
/// down to keep indices stable; returns whether the index was valid. Pending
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
    self.watch_hit = null;
    self.watch_hit_kind = null;
    self.watch_hit_index = null;
}

/// Number of installed watchpoints (insertion order).
pub fn watchpointCount(self: *const Self) usize {
    return self.watch_count;
}

/// Copy of the watchpoint at `index` (insertion order), if any.
pub fn watchpointAt(self: *const Self, slot: usize) ?Watchpoint {
    if (slot >= self.watch_count) return null;
    return self.watchpoints[slot];
}

/// Replaces the condition on watchpoint `index`; empty text clears it. For
/// watchpoint conditions, `value` is the accessed byte's value (new on write,
/// read on read) and `address` is that byte's address; registers are read at
/// the moment of access. Invalid text leaves the prior condition. Errors:
/// `WatchpointNotFound`, `InvalidCondition`, `ConditionTooLong`.
pub fn setWatchpointCondition(self: *Self, slot: usize, text: []const u8) !void {
    if (slot >= self.watch_count) return error.WatchpointNotFound;
    try self.storeCondition(&self.watchpoints[slot].condition, text, true);
}

/// Like `setWatchpointCondition`, selecting the first watchpoint matching
/// `address` + `kind`. Errors: `WatchpointNotFound`, `InvalidCondition`,
/// `ConditionTooLong`.
pub fn setWatchpointConditionAt(self: *Self, addr: u32, kind: WatchpointKind, text: []const u8) !void {
    for (self.watchpoints[0..self.watch_count], 0..) |watch, i| {
        if (watch.address == addr and watch.kind == kind) {
            try self.storeCondition(&self.watchpoints[i].condition, text, true);
            return;
        }
    }
    return error.WatchpointNotFound;
}

/// Clears watchpoint `index`'s condition; returns whether the index was valid.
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

pub fn accessLogEnabled(self: *const Self) bool {
    return self.access_log_enabled;
}

/// Drops every recorded access without changing whether logging is enabled.
pub fn clearAccessLog(self: *Self) void {
    self.access_log_count = 0;
}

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
                matched = self.evaluateCondition(&watch.condition, byte_address, byte_value, true);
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

fn advance(self: *Self) !void {
    self.watch_hit = null;
    self.watch_hit_kind = null;
    self.watch_hit_index = null;
    self.step_pc = self.core.pc();
    // The access hook is armed only for the duration of a step, and only when
    // it has something to report (watchpoints or access logging).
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
    self.watch_hit = null;
    self.watch_hit_kind = null;
    self.watch_hit_index = null;
    var n: usize = 0;
    while (true) : (n += 1) {
        const pc = self.core.pc();
        if (self.index(pc)) |bi| {
            if (self.evaluateCondition(&self.point_conditions[bi], 0, 0, false)) {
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

/// Fixed-size heuristic stack frame. `symbol` borrows the attached symbol
/// table (null without symbols or when no symbol covers `pc`).
pub const Frame = struct {
    /// Logical PC of the frame.
    pc: u32,
    /// Stack pointer associated with the frame: the live SP for the current
    /// frame (and for a caller derived only from LR); the slot just past the
    /// saved return address for a caller found by scanning the stack.
    sp: u32,
    /// Symbol covering `pc`, if a symbol table is attached.
    symbol: ?[]const u8 = null,
};

/// Maximum number of stack words one heuristic scan inspects (GBA 64 words =
/// 256 bytes, GB 64 words = 128 bytes). Bounds false positives and work;
/// deeper callers are not reported.
pub const max_stack_scan_words = 64;

fn stackPointer(self: *const Self) u32 {
    return switch (self.core.*) {
        .gb => |*m| m.cpu.sp,
        .gba => |*m| m.cpu.r[13],
    };
}

/// Highest address (exclusive) a stack scan may read for the live SP, or null
/// when SP is not in a plausible stack area (GBA EWRAM/IWRAM; GB WRAM, echo
/// RAM or HRAM). Scans never read outside that area.
fn stackScanEnd(self: *const Self) ?u32 {
    switch (self.core.*) {
        .gb => |*m| {
            const sp = m.cpu.sp;
            if (sp >= 0xff80) return 0x10000;
            if (sp >= 0xc000 and sp < 0xfe00) return 0xfe00;
            return null;
        },
        .gba => |*m| {
            const sp = m.cpu.r[13];
            if (sp >= 0x03000000 and sp < 0x04000000) return 0x04000000;
            if (sp >= 0x02000000 and sp < 0x02040000) return 0x02040000;
            return null;
        },
    }
}

fn readGbaWord(self: *const Self, addr: u32) u32 {
    return @as(u32, self.peek(addr)) |
        (@as(u32, self.peek(addr +% 1)) << 8) |
        (@as(u32, self.peek(addr +% 2)) << 16) |
        (@as(u32, self.peek(addr +% 3)) << 24);
}

fn readGbWord(self: *const Self, addr: u32) u32 {
    return @as(u32, self.peek(addr)) | (@as(u32, self.peek(addr +% 1)) << 8);
}

/// Addresses treated as executable code by the heuristic unwinder: GBA ROM
/// (with its mirrors) and EWRAM/IWRAM, where small routines and copied code
/// live.
fn isGbaCodeAddress(addr: u32) bool {
    return (addr >= 0x08000000 and addr < 0x0e000000) or (addr >= 0x02000000 and addr < 0x04000000);
}

/// Validates a raw return address / LR value. Bit 0 is the Thumb marker and is
/// masked off; Thumb returns (bit 0 set) must be halfword aligned, ARM returns
/// (bit 0 clear) word aligned. Returns the target PC or null.
fn plausibleGbaReturn(raw: u32) ?u32 {
    const thumb = raw & 1 != 0;
    const pc = raw & 0xfffffffe;
    if (!isGbaCodeAddress(pc)) return null;
    if (!thumb and pc & 3 != 0) return null;
    return pc;
}

/// Plausible SM83 return address: ROM only (`0x0001..0x7fff`). Address 0 is
/// excluded because no ROM call can push it, so it usually means zeroed stack.
fn plausibleGbReturn(raw: u32) ?u32 {
    if (raw == 0 or raw >= 0x8000) return null;
    return raw;
}

fn gbaStackReturn(self: *const Self) ?u32 {
    const sp = self.core.gba.cpu.r[13];
    const end = self.stackScanEnd() orelse return null;
    var slot = sp;
    var n: usize = 0;
    while (n < max_stack_scan_words and slot + 4 <= end) : ({
        slot += 4;
        n += 1;
    }) {
        if (plausibleGbaReturn(self.readGbaWord(slot))) |pc| return pc;
    }
    return null;
}

fn gbStackReturn(self: *const Self) ?u32 {
    const sp = self.core.gb.cpu.sp;
    const end = self.stackScanEnd() orelse return null;
    var slot: u32 = sp;
    var n: usize = 0;
    while (n < max_stack_scan_words and slot + 2 <= end) : ({
        slot += 2;
        n += 1;
    }) {
        if (plausibleGbReturn(self.readGbWord(slot))) |pc| return pc;
    }
    return null;
}

/// Best-effort return address of the function containing the current PC.
/// ARM/Thumb prefer LR (masked and validated) and fall back to stack words from
/// SP; SM83 only has the stack. Null when no plausible candidate exists.
fn returnAddress(self: *const Self) ?u32 {
    switch (self.core.*) {
        .gba => |*m| {
            if (plausibleGbaReturn(m.cpu.r[14])) |pc| return pc;
            return self.gbaStackReturn();
        },
        .gb => return self.gbStackReturn(),
    }
}

fn frameSeen(frames: []const Frame, pc: u32) bool {
    for (frames) |frame| if (frame.pc == pc) return true;
    return false;
}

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
/// possible. `finish` uses the same candidate rules. `symbol` is filled from
/// `symbolAt`.
pub fn stackTrace(self: *const Self, out: []Frame) usize {
    if (out.len == 0) return 0;
    const current_pc = self.core.pc();
    const current_sp = self.stackPointer();
    out[0] = .{ .pc = current_pc, .sp = current_sp, .symbol = self.symbolAt(current_pc) };
    var count: usize = 1;
    if (self.core.* == .gba and count < out.len) {
        if (plausibleGbaReturn(self.core.gba.cpu.r[14])) |pc| {
            if (!frameSeen(out[0..count], pc)) {
                out[count] = .{ .pc = pc, .sp = current_sp, .symbol = self.symbolAt(pc) };
                count += 1;
            }
        }
    }
    if (count >= out.len) return count;
    const end = self.stackScanEnd() orelse return count;
    var slot = current_sp;
    var n: usize = 0;
    switch (self.core.*) {
        .gba => while (count < out.len and n < max_stack_scan_words and slot + 4 <= end) : ({
            slot += 4;
            n += 1;
        }) {
            const candidate = plausibleGbaReturn(self.readGbaWord(slot)) orelse continue;
            if (frameSeen(out[0..count], candidate)) break;
            out[count] = .{ .pc = candidate, .sp = slot + 4, .symbol = self.symbolAt(candidate) };
            count += 1;
        },
        .gb => while (count < out.len and n < max_stack_scan_words and slot + 2 <= end) : ({
            slot += 2;
            n += 1;
        }) {
            const candidate = plausibleGbReturn(self.readGbWord(slot)) orelse continue;
            if (frameSeen(out[0..count], candidate)) break;
            out[count] = .{ .pc = candidate, .sp = slot + 2, .symbol = self.symbolAt(candidate) };
            count += 1;
        },
    }
    return count;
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
    return self.evaluateCondition(&self.point_conditions[bi], 0, 0, false);
}

/// Whether the Thumb instruction at `pc` is a 32-bit BL/BLX pair. The
/// ARM7TDMI core steps such a pair as two halfwords; debugger-level stepping
/// executes both halves as one instruction.
fn thumbPairAt(self: *const Self, pc: u32) bool {
    if (self.core.* != .gba or self.core.gba.cpu.cpsr & 32 == 0) return false;
    const h1 = self.readGbWord(pc);
    if ((h1 & 0xf800) != 0xf000) return false;
    const h2 = self.readGbWord(pc +% 2);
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
                const h1 = self.readGbWord(pc);
                if ((h1 & 0xf800) == 0xf000) {
                    const h2 = self.readGbWord(pc +% 2);
                    if ((h2 & 0xe800) == 0xe800) return pc +% 4;
                }
                if (h1 & 0xff87 == 0x4780) return pc +% 2; // blx rM
                return null;
            }
            const op = self.readGbaWord(pc);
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
    const return_pc = self.returnAddress() orelse return error.NoReturnAddress;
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
    /// Inline formatted text buffer; sized for a full ARM register list.
    buffer: [128]u8 = undefined,
    len: usize = 0,

    /// Mnemonic and operands; invalidated on re-decode or destroy.
    pub fn text(self: *const Instruction) []const u8 {
        return self.buffer[0..self.len];
    }

    fn print(self: *Instruction, comptime fmt: []const u8, args: anytype) void {
        self.len = (std.fmt.bufPrint(&self.buffer, fmt, args) catch unreachable).len;
    }
};

/// Decodes one instruction in the current CPU mode using only byte reads of the
/// CPU map (`peek`; no save/GPIO clocking), so it has no side effects.
///
/// Coverage and syntax:
/// - SM83: all 245 defined main opcodes and all 256 CB opcodes. The 11
///   undefined main opcodes (D3, DB, DD, E3, E4, EB, EC, ED, F4, FC, FD) are
///   emitted as `.db $xx`. Lowercase mnemonics, `$xx`/`$xxxx` hex literals,
///   `ld a, $2a`, `jr $0102`, `bit 7, h` style. Illegal / unsupported
///   encodings are data directives at their real width.
/// - Thumb: the Thumb-1 instruction set: immediate shifts, add/sub register
///   and 3-bit immediate, mov/cmp/add/sub 8-bit immediate, ALU register ops,
///   high-register add/cmp/mov, BX/BLX, PC-relative load, register-offset and
///   immediate-offset word/byte/halfword loads and stores, sign-extended
///   loads, SP-relative load/store, ADR, ADD Rd,SP,#imm, ADD/SUB SP, SXTH/SXTB/
///   UXTH/UXTB, PUSH/POP, CPS, REV/REV16/REVSH, BKPT, STMIA/LDMIA, conditional
///   and unconditional branches, SWI, and the 32-bit BL/BLX pair. NOP
///   (0x46C0) is printed as `nop`. Encodings not in that list (CBZ/CBNZ,
///   SETEND, Thumb-2, unallocated patterns such as 0xDE00, stray second
///   halfwords) are emitted as `.hword 0x....` at width 2.
/// - ARM: data processing with rotated immediate / immediate shift / register
///   shift (and, eor, sub, rsb, add, adc, sbc, rsc, tst, teq, cmp, cmn, orr,
///   mov, bic, mvn, optional S and condition suffix), MUL/MLA, long multiplies
///   (UMULL/UMLAL/SMULL/SMLAL), SWP/SWPB, MRS/MSR, halfword/signed byte/halfword
///   transfers (LDRH/STRH/LDRSB/LDRSH), single data transfer LDR/STR/LDRB/STRB
///   with immediate or register offset and pre/post-index/writeback, LDM/STM,
///   B/BL, BX, BLX register and BLX immediate, SWI, and `nop` for `mov r0, r0`.
///   Coprocessor, DSP/media, Thumb-2 and other ARMv5+ encodings are emitted as
///   `.word 0x........`.
///
/// Condition suffixes follow the base mnemonic: `addeq`, `addseq`, `ldrbeq`,
/// `ldmiaeq`, `bleq`, `swieq`. Register lists are `{r0, r1, lr}`. Unsupported
/// encodings always fall back to `.db`/`.hword`/`.word` data so no instruction
/// is invented.
pub fn disassemble(self: *const Self, addr: u32) Instruction {
    var ins: Instruction = switch (self.core.*) {
        .gb => .{ .address = addr & 0xffff, .isa = .sm83, .size = gbSize(self.peek(addr)) },
        .gba => |*m| if (m.cpu.cpsr & 32 != 0) blk: {
            const h1 = self.readGbWord(addr);
            var size: u8 = 2;
            if ((h1 & 0xf800) == 0xf000) {
                const h2 = self.readGbWord(addr +% 2);
                if ((h2 & 0xe800) == 0xe800) size = 4; // BL / BLX pair
            }
            break :blk .{ .address = addr, .isa = .thumb, .size = size };
        } else .{ .address = addr, .isa = .arm, .size = 4 },
    };
    for (ins.bytes[0..ins.size], 0..) |*b, i| b.* = self.peek(addr +% @as(u32, @intCast(i)));
    switch (ins.isa) {
        .sm83 => decodeGb(&ins),
        .thumb => decodeThumb(&ins, std.mem.readInt(u16, ins.bytes[0..2], .little), if (ins.size == 4) std.mem.readInt(u16, ins.bytes[2..4], .little) else 0),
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

const gb_regs = [_][]const u8{ "b", "c", "d", "e", "h", "l", "(hl)", "a" };

fn decodeGb(ins: *Instruction) void {
    const r = gb_regs;
    const rr = [_][]const u8{ "bc", "de", "hl", "sp" };
    const rr_af = [_][]const u8{ "bc", "de", "hl", "af" };
    const alu = [_][]const u8{ "add a,", "adc a,", "sub", "sbc a,", "and", "xor", "or", "cp" };
    const cc = [_][]const u8{ "nz", "z", "nc", "c" };
    const op = ins.bytes[0];
    const y = (op >> 3) & 7;
    const v = ins.bytes[1];
    const w = std.mem.readInt(u16, ins.bytes[1..3], .little);
    const cond = (op >> 3) & 3;
    switch (op) {
        0x00 => ins.print("nop", .{}),
        0x10 => ins.print("stop", .{}),
        0x76 => ins.print("halt", .{}),
        0xf3 => ins.print("di", .{}),
        0xfb => ins.print("ei", .{}),
        0x07 => ins.print("rlca", .{}),
        0x0f => ins.print("rrca", .{}),
        0x17 => ins.print("rla", .{}),
        0x1f => ins.print("rra", .{}),
        0x27 => ins.print("daa", .{}),
        0x2f => ins.print("cpl", .{}),
        0x37 => ins.print("scf", .{}),
        0x3f => ins.print("ccf", .{}),
        0x01, 0x11, 0x21, 0x31 => ins.print("ld {s}, ${x:0>4}", .{ rr[y >> 1], w }),
        0x03, 0x13, 0x23, 0x33 => ins.print("inc {s}", .{rr[y >> 1]}),
        0x0b, 0x1b, 0x2b, 0x3b => ins.print("dec {s}", .{rr[y >> 1]}),
        0x02 => ins.print("ld (bc), a", .{}),
        0x12 => ins.print("ld (de), a", .{}),
        0x22 => ins.print("ld (hl+), a", .{}),
        0x32 => ins.print("ld (hl-), a", .{}),
        0x0a => ins.print("ld a, (bc)", .{}),
        0x1a => ins.print("ld a, (de)", .{}),
        0x2a => ins.print("ld a, (hl+)", .{}),
        0x3a => ins.print("ld a, (hl-)", .{}),
        0x04, 0x0c, 0x14, 0x1c, 0x24, 0x2c, 0x34, 0x3c => ins.print("inc {s}", .{r[y]}),
        0x05, 0x0d, 0x15, 0x1d, 0x25, 0x2d, 0x35, 0x3d => ins.print("dec {s}", .{r[y]}),
        0x06, 0x0e, 0x16, 0x1e, 0x26, 0x2e, 0x36, 0x3e => ins.print("ld {s}, ${x:0>2}", .{ r[y], v }),
        0x08 => ins.print("ld (${x:0>4}), sp", .{w}),
        0x09, 0x19, 0x29, 0x39 => ins.print("add hl, {s}", .{rr[y >> 1]}),
        0xc1, 0xd1, 0xe1, 0xf1 => ins.print("pop {s}", .{rr_af[(op >> 4) & 3]}),
        0xc5, 0xd5, 0xe5, 0xf5 => ins.print("push {s}", .{rr_af[(op >> 4) & 3]}),
        0xc0, 0xc8, 0xd0, 0xd8 => ins.print("ret {s}", .{cc[cond]}),
        0xc9 => ins.print("ret", .{}),
        0xd9 => ins.print("reti", .{}),
        0xc2, 0xca, 0xd2, 0xda => ins.print("jp {s}, ${x:0>4}", .{ cc[cond], w }),
        0xc3 => ins.print("jp ${x:0>4}", .{w}),
        0xe9 => ins.print("jp (hl)", .{}),
        0xc4, 0xcc, 0xd4, 0xdc => ins.print("call {s}, ${x:0>4}", .{ cc[cond], w }),
        0xcd => ins.print("call ${x:0>4}", .{w}),
        0xc6, 0xce, 0xd6, 0xde, 0xe6, 0xee, 0xf6, 0xfe => ins.print("{s} ${x:0>2}", .{ alu[y], v }),
        0xc7, 0xcf, 0xd7, 0xdf, 0xe7, 0xef, 0xf7, 0xff => ins.print("rst ${x:0>2}", .{op & 0x38}),
        0x18 => ins.print("jr ${x:0>4}", .{@as(u16, @truncate(ins.address)) +% 2 +% @as(u16, @bitCast(@as(i16, @as(i8, @bitCast(v)))))}),
        0x20, 0x28, 0x30, 0x38 => {
            const delta: u16 = @bitCast(@as(i16, @as(i8, @bitCast(v))));
            ins.print("jr {s}, ${x:0>4}", .{ cc[cond], @as(u16, @truncate(ins.address)) +% 2 +% delta });
        },
        0x40...0x75, 0x77...0x7f => ins.print("ld {s}, {s}", .{ r[y], r[op & 7] }),
        0x80...0xbf => ins.print("{s} {s}", .{ alu[y], r[op & 7] }),
        0xea => ins.print("ld (${x:0>4}), a", .{w}),
        0xfa => ins.print("ld a, (${x:0>4})", .{w}),
        0xe0 => ins.print("ldh ($ff00+${x:0>2}), a", .{v}),
        0xf0 => ins.print("ldh a, ($ff00+${x:0>2})", .{v}),
        0xe2 => ins.print("ldh ($ff00+c), a", .{}),
        0xf2 => ins.print("ldh a, ($ff00+c)", .{}),
        0xe8 => ins.print("add sp, {s}${x:0>2}", .{ if (v & 0x80 != 0) "-" else "+", if (v & 0x80 != 0) @as(u8, 0 -% v) else v }),
        0xf8 => ins.print("ld hl, sp{s}${x:0>2}", .{ if (v & 0x80 != 0) "-" else "+", if (v & 0x80 != 0) @as(u8, 0 -% v) else v }),
        0xf9 => ins.print("ld sp, hl", .{}),
        0xcb => {
            const shifts = [_][]const u8{ "rlc", "rrc", "rl", "rr", "sla", "sra", "swap", "srl" };
            const group = [_][]const u8{ "bit", "res", "set" };
            const bit = (v >> 3) & 7;
            if (v < 64) return ins.print("{s} {s}", .{ shifts[bit], r[v & 7] });
            ins.print("{s} {d}, {s}", .{ group[(v >> 6) - 1], bit, r[v & 7] });
        },
        // The 11 undefined opcodes (D3, DB, DD, E3, E4, EB, EC, ED, F4, FC, FD)
        // have no SM83 instruction; keep them as data.
        else => ins.print(".db ${x:0>2}", .{op}),
    }
}

const conditions = [_][]const u8{ "eq", "ne", "cs", "cc", "mi", "pl", "vs", "vc", "hi", "ls", "ge", "lt", "gt", "le", "" };

fn signedOffset(comptime bits: comptime_int, op: u32) u32 {
    const value: i32 = @bitCast(op << (32 - bits));
    return @bitCast(value >> (32 - bits));
}

const reg_names = [_][]const u8{ "r0", "r1", "r2", "r3", "r4", "r5", "r6", "r7", "r8", "r9", "r10", "r11", "r12", "sp", "lr", "pc" };

/// Formats a 16-bit register mask as `r0, r1, lr` into `buf` (which must hold at
/// least 96 bytes) and returns the used slice.
fn appendRegs(buf: []u8, mask: u16) []const u8 {
    var len: usize = 0;
    var first = true;
    for (0..16) |i| {
        if (mask & (@as(u16, 1) << @intCast(i)) == 0) continue;
        if (!first) {
            buf[len] = ',';
            buf[len + 1] = ' ';
            len += 2;
        }
        first = false;
        const name = reg_names[i];
        @memcpy(buf[len..][0..name.len], name);
        len += name.len;
    }
    return buf[0..len];
}

const thumb_alu_ops = [_][]const u8{ "ands", "eors", "lsls", "lsrs", "asrs", "adcs", "sbcs", "rors", "tst", "negs", "cmp", "cmn", "orrs", "muls", "bics", "mvns" };
const thumb_reg_ops = [_][]const u8{ "str", "strh", "strb", "ldrsb", "ldr", "ldrh", "ldrb", "ldrsh" };
const thumb_extend_ops = [_][]const u8{ "sxth", "sxtb", "uxth", "uxtb" };

fn decodeThumb(ins: *Instruction, op: u16, op2: u16) void {
    const imm = [_][]const u8{ "movs", "cmp", "adds", "subs" };
    const pc = ins.address +% 4;
    const rd = op & 7;
    const rs = (op >> 3) & 7;
    switch (op) {
        0x0000...0x07ff => ins.print("lsls r{d}, r{d}, #{d}", .{ rd, rs, (op >> 6) & 31 }),
        0x0800...0x0fff => {
            const amount = (op >> 6) & 31;
            ins.print("lsrs r{d}, r{d}, #{d}", .{ rd, rs, if (amount == 0) @as(u16, 32) else amount });
        },
        0x1000...0x17ff => {
            const amount = (op >> 6) & 31;
            ins.print("asrs r{d}, r{d}, #{d}", .{ rd, rs, if (amount == 0) @as(u16, 32) else amount });
        },
        0x1800...0x1fff => {
            const kind = (op >> 9) & 3;
            const other = (op >> 6) & 7;
            switch (kind) {
                0 => ins.print("adds r{d}, r{d}, r{d}", .{ rd, rs, other }),
                1 => ins.print("subs r{d}, r{d}, r{d}", .{ rd, rs, other }),
                2 => ins.print("adds r{d}, r{d}, #{d}", .{ rd, rs, other }),
                3 => ins.print("subs r{d}, r{d}, #{d}", .{ rd, rs, other }),
                else => unreachable,
            }
        },
        0x2000...0x3fff => ins.print("{s} r{d}, #{d}", .{ imm[(op >> 11) & 3], (op >> 8) & 7, op & 255 }),
        0x4000...0x43ff => ins.print("{s} r{d}, r{d}", .{ thumb_alu_ops[(op >> 6) & 15], rd, rs }),
        0x4400...0x47ff => {
            const kind = (op >> 8) & 3;
            if (kind == 3) {
                const rm = (op >> 3) & 15;
                if (op & 0x80 != 0) ins.print("blx r{d}", .{rm}) else ins.print("bx r{d}", .{rm});
            } else {
                const hi_rd = (@as(u16, (op >> 7) & 1) << 3) | rd;
                const hi_rs = (@as(u16, (op >> 6) & 1) << 3) | rs;
                switch (kind) {
                    0 => ins.print("add r{d}, r{d}", .{ hi_rd, hi_rs }),
                    1 => ins.print("cmp r{d}, r{d}", .{ hi_rd, hi_rs }),
                    2 => if (op == 0x46c0) ins.print("nop", .{}) else ins.print("mov r{d}, r{d}", .{ hi_rd, hi_rs }),
                    else => unreachable,
                }
            }
        },
        0x4800...0x4fff => ins.print("ldr r{d}, [pc, #{d}]", .{ (op >> 8) & 7, (op & 255) * 4 }),
        0x5000...0x5fff => ins.print("{s} r{d}, [r{d}, r{d}]", .{ thumb_reg_ops[(op >> 9) & 7], rd, rs, (op >> 6) & 7 }),
        0x6000...0x67ff => ins.print("str r{d}, [r{d}, #{d}]", .{ rd, rs, ((op >> 6) & 31) * 4 }),
        0x6800...0x6fff => ins.print("ldr r{d}, [r{d}, #{d}]", .{ rd, rs, ((op >> 6) & 31) * 4 }),
        0x7000...0x77ff => ins.print("strb r{d}, [r{d}, #{d}]", .{ rd, rs, (op >> 6) & 31 }),
        0x7800...0x7fff => ins.print("ldrb r{d}, [r{d}, #{d}]", .{ rd, rs, (op >> 6) & 31 }),
        0x8000...0x87ff => ins.print("strh r{d}, [r{d}, #{d}]", .{ rd, rs, ((op >> 6) & 31) * 2 }),
        0x8800...0x8fff => ins.print("ldrh r{d}, [r{d}, #{d}]", .{ rd, rs, ((op >> 6) & 31) * 2 }),
        0x9000...0x97ff => ins.print("str r{d}, [sp, #{d}]", .{ (op >> 8) & 7, (op & 255) * 4 }),
        0x9800...0x9fff => ins.print("ldr r{d}, [sp, #{d}]", .{ (op >> 8) & 7, (op & 255) * 4 }),
        0xa000...0xa7ff => ins.print("adr r{d}, 0x{x:0>8}", .{ (op >> 8) & 7, (pc & 0xfffffffc) +% (@as(u32, op & 255) << 2) }),
        0xa800...0xafff => ins.print("add r{d}, sp, #{d}", .{ (op >> 8) & 7, (op & 255) * 4 }),
        0xb000...0xb07f => ins.print("add sp, #{d}", .{(op & 0x7f) * 4}),
        0xb080...0xb0ff => ins.print("sub sp, #{d}", .{(op & 0x7f) * 4}),
        0xb200...0xb2ff => ins.print("{s} r{d}, r{d}", .{ thumb_extend_ops[(op >> 6) & 3], rd, rs }),
        0xb400...0xb5ff => {
            var list_buf: [96]u8 = undefined;
            const mask: u16 = (op & 0xff) | (if (op & 0x100 != 0) @as(u16, 0x4000) else 0);
            ins.print("push {{{s}}}", .{appendRegs(&list_buf, mask)});
        },
        0xb600...0xb6ff => {
            if ((op & 0xffe0) == 0xb660 and (((op >> 3) & 3) == 0 or ((op >> 3) & 3) == 2)) {
                const enable = ((op >> 3) & 3) == 0;
                var flags: [3]u8 = undefined;
                var flen: usize = 0;
                if (op & 4 != 0) {
                    flags[flen] = 'a';
                    flen += 1;
                }
                if (op & 2 != 0) {
                    flags[flen] = 'i';
                    flen += 1;
                }
                if (op & 1 != 0) {
                    flags[flen] = 'f';
                    flen += 1;
                }
                const op_name: []const u8 = if (enable) "cpsie" else "cpsid";
                if (flen == 0) ins.print("{s}", .{op_name}) else ins.print("{s} {s}", .{ op_name, flags[0..flen] });
            } else ins.print(".hword 0x{x:0>4}", .{op});
        },
        0xba00...0xbaff => {
            const sub = (op >> 6) & 3;
            const name: ?[]const u8 = switch (sub) {
                0 => "rev",
                1 => "rev16",
                3 => "revsh",
                else => null,
            };
            if (name) |n| ins.print("{s} r{d}, r{d}", .{ n, rd, rs }) else ins.print(".hword 0x{x:0>4}", .{op});
        },
        0xbc00...0xbdff => {
            var list_buf: [96]u8 = undefined;
            const mask: u16 = (op & 0xff) | (if (op & 0x100 != 0) @as(u16, 0x8000) else 0);
            ins.print("pop {{{s}}}", .{appendRegs(&list_buf, mask)});
        },
        0xbe00...0xbeff => ins.print("bkpt #{d}", .{op & 255}),
        0xc000...0xc7ff => {
            var list_buf: [96]u8 = undefined;
            ins.print("stmia r{d}!, {{{s}}}", .{ (op >> 8) & 7, appendRegs(&list_buf, op & 0xff) });
        },
        0xc800...0xcfff => {
            var list_buf: [96]u8 = undefined;
            ins.print("ldmia r{d}!, {{{s}}}", .{ (op >> 8) & 7, appendRegs(&list_buf, op & 0xff) });
        },
        0xd000...0xddff => ins.print("b{s} 0x{x:0>8}", .{ conditions[(op >> 8) & 15], pc +% (signedOffset(8, op) << 1) }),
        0xdf00...0xdfff => ins.print("swi #{d}", .{op & 255}),
        0xe000...0xe7ff => ins.print("b 0x{x:0>8}", .{pc +% (signedOffset(11, op) << 1)}),
        0xf000...0xf7ff => {
            if (ins.size == 4 and (op2 & 0xe800) == 0xe800) {
                const hi: u32 = op & 0x7ff;
                const lo: u32 = op2 & 0x7ff;
                const offset = signedOffset(23, (hi << 12) | (lo << 1));
                if ((op2 & 0xf800) == 0xe800) {
                    ins.print("blx 0x{x:0>8}", .{(((ins.address +% 4) & 0xfffffffc) +% offset) & 0xfffffffc});
                } else {
                    ins.print("bl 0x{x:0>8}", .{ins.address +% 4 +% offset});
                }
            } else ins.print(".hword 0x{x:0>4}", .{op});
        },
        // Unallocated Thumb-1 encodings (e.g. 0xDE00), CBZ/CBNZ (ARMv7),
        // SETEND (ARMv6), Thumb-2 and stray second halfwords stay as data.
        else => ins.print(".hword 0x{x:0>4}", .{op}),
    }
}

const arm_data_ops = [_][]const u8{ "and", "eor", "sub", "rsb", "add", "adc", "sbc", "rsc", "tst", "teq", "cmp", "cmn", "orr", "mov", "bic", "mvn" };

/// Formats `cpsr_c` / `spsr_fc` style PSR names into `buf` (at least 12 bytes).
fn armPsrName(buf: []u8, spsr: bool, mask: u32) []const u8 {
    var len: usize = 0;
    const root = if (spsr) "spsr" else "cpsr";
    @memcpy(buf[len..][0..root.len], root);
    len += root.len;
    // Callers pass the 4-bit MSR field mask (bit 0 = control, 1 = extension,
    // 2 = status, 3 = flags); fields follow one underscore, e.g. cpsr_cf.
    if (mask & 15 != 0) {
        buf[len] = '_';
        len += 1;
        const fields = "cxsf";
        for (0..4) |i| {
            if (mask & (@as(u32, 1) << @intCast(i)) != 0) {
                buf[len] = fields[i];
                len += 1;
            }
        }
    }
    return buf[0..len];
}

fn armRotatedImmediate(op: u32) u32 {
    const rot: u5 = @intCast(((op >> 8) & 15) * 2);
    const imm8: u32 = op & 0xff;
    if (rot == 0) return imm8;
    return (imm8 >> rot) | (imm8 << (0 -% rot));
}

fn decodeArm(ins: *Instruction, op: u32) void {
    if (op == 0xe1a00000) return ins.print("nop", .{});
    const code: u4 = @truncate(op >> 28);
    const cc: []const u8 = if (code == 15) "" else conditions[code];
    if (code == 15) {
        // Unconditional space: BLX(1) immediate (1111 101H imm24) and SWI.
        if (op & 0xfe000000 == 0xfa000000) {
            const h: u32 = (op >> 24) & 1;
            const target = (ins.address +% 8 +% (signedOffset(24, op) << 2) +% (h << 1)) & 0xfffffffc;
            return ins.print("blx 0x{x:0>8}", .{target});
        }
        if (op & 0x0f000000 == 0x0f000000) return ins.print("swi #{d}", .{op & 0xffffff});
        return ins.print(".word 0x{x:0>8}", .{op});
    }
    if (op & 0x0f000000 == 0x0f000000) return ins.print("swi{s} #{d}", .{ cc, op & 0xffffff });
    if (op & 0x0ffffff0 == 0x012fff10) return ins.print("bx{s} r{d}", .{ cc, op & 15 });
    if (op & 0x0ffffff0 == 0x012fff30) return ins.print("blx{s} r{d}", .{ cc, op & 15 });
    if (op & 0x0e000000 == 0x0a000000) {
        const target = ins.address +% 8 +% (signedOffset(24, op) << 2);
        return ins.print("{s}{s} 0x{x:0>8}", .{ if (op & 0x01000000 != 0) "bl" else "b", cc, target });
    }
    const group = (op >> 25) & 7;
    switch (group) {
        0, 1 => {
            // Multiply and multiply-accumulate: bits 27:22 = 0, bits 7:4 = 1001.
            if ((op & 0x0fc00000) == 0 and (op & 0xf0) == 0x90) {
                const accumulate = (op >> 21) & 1 != 0;
                const set_flags = (op >> 20) & 1 != 0;
                const rd = (op >> 16) & 15;
                const rn = (op >> 12) & 15;
                const rs_ = (op >> 8) & 15;
                const rm = op & 15;
                if (accumulate) return ins.print("mla{s}{s} r{d}, r{d}, r{d}, r{d}", .{ if (set_flags) "s" else "", cc, rd, rm, rs_, rn });
                return ins.print("mul{s}{s} r{d}, r{d}, r{d}", .{ if (set_flags) "s" else "", cc, rd, rm, rs_ });
            }
            // Long multiplies: bits 27:23 = 00001, bits 7:4 = 1001. Bit 22 set
            // selects the signed form (SMULL/SMLAL), clear the unsigned form.
            if ((op & 0x0f8000f0) == 0x00800090) {
                const signed = (op >> 22) & 1 != 0;
                const accumulate = (op >> 21) & 1 != 0;
                const set_flags = (op >> 20) & 1 != 0;
                const rdhi = (op >> 16) & 15;
                const rdlo = (op >> 12) & 15;
                const rs_ = (op >> 8) & 15;
                const rm = op & 15;
                const base: []const u8 = if (signed)
                    (if (accumulate) "smlal" else "smull")
                else
                    (if (accumulate) "umlal" else "umull");
                return ins.print("{s}{s}{s} r{d}, r{d}, r{d}, r{d}", .{ base, if (set_flags) "s" else "", cc, rdlo, rdhi, rm, rs_ });
            }
            // SWP/SWPB: bits 27:23 = 00010, bits 21:20 = 00, bits 11:4 = 00001001.
            if ((op & 0x0fb00ff0) == 0x01000090) {
                const byte = (op >> 22) & 1 != 0;
                return ins.print("swp{s}{s} r{d}, r{d}, [r{d}]", .{ if (byte) "b" else "", cc, (op >> 12) & 15, op & 15, (op >> 16) & 15 });
            }
            // MRS: bits 27:23 = 00010, bits 21:20 = 00, Rn = 1111, bits 11:0 = 0.
            if ((op & 0x0fbf0fff) == 0x010f0000) {
                return ins.print("mrs{s} r{d}, {s}", .{ cc, (op >> 12) & 15, if (op & 0x00400000 != 0) "spsr" else "cpsr" });
            }
            // MSR register (00010 R 10 mask 1111 00000000 Rn) and immediate
            // (00110 R 10 mask 1111 rotate imm8) forms.
            if ((op & 0x0fb0fff0) == 0x0120f000) {
                var psr_buf: [16]u8 = undefined;
                return ins.print("msr{s} {s}, r{d}", .{ cc, armPsrName(&psr_buf, op & 0x00400000 != 0, (op >> 16) & 15), op & 15 });
            }
            if ((op & 0x0fb0f000) == 0x0320f000) {
                var psr_buf: [16]u8 = undefined;
                return ins.print("msr{s} {s}, #{d}", .{ cc, armPsrName(&psr_buf, op & 0x00400000 != 0, (op >> 16) & 15), armRotatedImmediate(op) });
            }
            // Halfword and signed byte/halfword transfers: bits 27:25 = 000,
            // bits 7:4 = 1001, bits 6:5 = kind (00 is multiply/SWP/undefined).
            if ((op & 0x0e000090) == 0x00000090) {
                const sh = (op >> 5) & 3;
                const load = (op >> 20) & 1 != 0;
                const base: ?[]const u8 = switch (sh) {
                    1 => if (load) "ldrh" else "strh",
                    2 => if (load) "ldrsb" else null,
                    3 => if (load) "ldrsh" else null,
                    else => null,
                };
                const mnemonic = base orelse return ins.print(".word 0x{x:0>8}", .{op});
                const pre = (op >> 24) & 1 != 0;
                const up = (op >> 23) & 1 != 0;
                const writeback = (op >> 21) & 1 != 0;
                const rn = (op >> 16) & 15;
                const rd_ = (op >> 12) & 15;
                var off_buf: [24]u8 = undefined;
                const off: []const u8 = if (op & 0x00400000 != 0) blk: {
                    const imm = ((op >> 4) & 0xf0) | (op & 0xf);
                    break :blk std.fmt.bufPrint(&off_buf, "#{s}{d}", .{ if (up or imm == 0) "" else "-", imm }) catch unreachable;
                } else blk: {
                    break :blk std.fmt.bufPrint(&off_buf, "{s}r{d}", .{ if (up) "" else "-", op & 15 }) catch unreachable;
                };
                var addr_buf: [40]u8 = undefined;
                const addr = if (pre)
                    std.fmt.bufPrint(&addr_buf, "[r{d}, {s}]{s}", .{ rn, off, if (writeback) "!" else "" }) catch unreachable
                else
                    std.fmt.bufPrint(&addr_buf, "[r{d}], {s}", .{ rn, off }) catch unreachable;
                return ins.print("{s}{s} r{d}, {s}", .{ mnemonic, cc, rd_, addr });
            }
            // Data processing: cond 00 I opcode S Rn Rd operand2.
            const set_flags = (op >> 20) & 1 != 0;
            const opcode = (op >> 21) & 15;
            const test_only = opcode >= 8 and opcode <= 11;
            if (test_only and !set_flags) return ins.print(".word 0x{x:0>8}", .{op});
            const rn = (op >> 16) & 15;
            const rd_ = (op >> 12) & 15;
            var op2_buf: [48]u8 = undefined;
            var op2: []const u8 = undefined;
            if (op & 0x02000000 != 0) {
                op2 = std.fmt.bufPrint(&op2_buf, "#{d}", .{armRotatedImmediate(op)}) catch unreachable;
            } else {
                const rm = op & 15;
                const shift_type = (op >> 5) & 3;
                const shift_names = [_][]const u8{ "lsl", "lsr", "asr", "ror" };
                if (op & 0x10 != 0) {
                    // Register-specified shift; bit 7 must be zero.
                    if (op & 0x80 != 0) return ins.print(".word 0x{x:0>8}", .{op});
                    op2 = std.fmt.bufPrint(&op2_buf, "r{d}, {s} r{d}", .{ rm, shift_names[shift_type], (op >> 8) & 15 }) catch unreachable;
                } else {
                    const amount = (op >> 7) & 31;
                    if (amount == 0) {
                        if (shift_type == 0) {
                            op2 = std.fmt.bufPrint(&op2_buf, "r{d}", .{rm}) catch unreachable;
                        } else if (shift_type == 3) {
                            op2 = std.fmt.bufPrint(&op2_buf, "r{d}, rrx", .{rm}) catch unreachable;
                        } else {
                            op2 = std.fmt.bufPrint(&op2_buf, "r{d}, {s} #32", .{ rm, shift_names[shift_type] }) catch unreachable;
                        }
                    } else {
                        op2 = std.fmt.bufPrint(&op2_buf, "r{d}, {s} #{d}", .{ rm, shift_names[shift_type], amount }) catch unreachable;
                    }
                }
            }
            const base = arm_data_ops[opcode];
            if (test_only) return ins.print("{s}{s} r{d}, {s}", .{ base, cc, rn, op2 });
            const s_suffix: []const u8 = if (set_flags) "s" else "";
            // MOV (13) and MVN (15) have no Rn operand; BIC (14) has one.
            if (opcode == 13 or opcode == 15) return ins.print("{s}{s}{s} r{d}, {s}", .{ base, s_suffix, cc, rd_, op2 });
            return ins.print("{s}{s}{s} r{d}, r{d}, {s}", .{ base, s_suffix, cc, rd_, rn, op2 });
        },
        // Single data transfer: cond 01 I P U B W L Rn Rd offset12. I=0 (group
        // 2) is a 12-bit immediate, I=1 (group 3) a shifted register.
        2, 3 => {
            const pre = (op >> 24) & 1 != 0;
            const up = (op >> 23) & 1 != 0;
            const byte = (op >> 22) & 1 != 0;
            const writeback = (op >> 21) & 1 != 0;
            const load = (op >> 20) & 1 != 0;
            const rn = (op >> 16) & 15;
            const rd_ = (op >> 12) & 15;
            const base: []const u8 = if (load) (if (byte) "ldrb" else "ldr") else (if (byte) "strb" else "str");
            var off_buf: [40]u8 = undefined;
            const off: []const u8 = if (group == 2) blk: {
                const imm = op & 0xfff;
                break :blk std.fmt.bufPrint(&off_buf, "#{s}{d}", .{ if (up or imm == 0) "" else "-", imm }) catch unreachable;
            } else blk: {
                const rm = op & 15;
                const shift_type = (op >> 5) & 3;
                const shift_names = [_][]const u8{ "lsl", "lsr", "asr", "ror" };
                const amount = (op >> 7) & 31;
                if (amount == 0) {
                    break :blk std.fmt.bufPrint(&off_buf, "{s}r{d}", .{ if (up) "" else "-", rm }) catch unreachable;
                }
                break :blk std.fmt.bufPrint(&off_buf, "{s}r{d}, {s} #{d}", .{ if (up) "" else "-", rm, shift_names[shift_type], amount }) catch unreachable;
            };
            var addr_buf: [64]u8 = undefined;
            const addr = if (pre)
                std.fmt.bufPrint(&addr_buf, "[r{d}, {s}]{s}", .{ rn, off, if (writeback) "!" else "" }) catch unreachable
            else
                std.fmt.bufPrint(&addr_buf, "[r{d}], {s}", .{ rn, off }) catch unreachable;
            return ins.print("{s}{s} r{d}, {s}", .{ base, cc, rd_, addr });
        },
        4 => {
            const pre = (op >> 24) & 1 != 0;
            const up = (op >> 23) & 1 != 0;
            const user = (op >> 22) & 1 != 0;
            const writeback = (op >> 21) & 1 != 0;
            const load = (op >> 20) & 1 != 0;
            const rn = (op >> 16) & 15;
            const mode: []const u8 = if (pre) (if (up) "ib" else "db") else (if (up) "ia" else "da");
            var list_buf: [112]u8 = undefined;
            return ins.print("{s}{s}{s} r{d}{s}, {{{s}}}{s}", .{
                if (load) "ldm" else "stm",
                mode,
                cc,
                rn,
                if (writeback) "!" else "",
                appendRegs(&list_buf, @truncate(op)),
                if (user) "^" else "",
            });
        },
        else => return ins.print(".word 0x{x:0>8}", .{op}),
    }
}

const ConditionParseError = error{InvalidCondition};

/// Condition operand: a boolean subexpression or an unsigned numeric value.
const ConditionValue = union(enum) {
    boolean: bool,
    number: u64,

    fn truthy(self: ConditionValue) bool {
        return switch (self) {
            .boolean => |b| b,
            .number => |n| n != 0,
        };
    }

    fn asNumber(self: ConditionValue) u64 {
        return switch (self) {
            .boolean => |b| @intFromBool(b),
            .number => |n| n,
        };
    }
};

const CompareOp = enum { eq, ne, lt, le, gt, ge };

/// Recursive-descent evaluator for breakpoint/watchpoint conditions. Grammar
/// (lowest to highest precedence):
///   or      := and ('||' and)*
///   and     := not ('&&' not)*
///   not     := '!' not | comparison
///   compare := primary (('==' | '!=' | '<' | '<=' | '>' | '>=') primary)?
///   primary := number | register | 'value' | 'address' | '(' or ')'
/// Numeric operands are unsigned 64-bit values: registers are zero-extended
/// 32-bit (GB 16-bit) register contents, literals are decimal or 0x hex, and
/// comparisons are unsigned. A bare numeric primary is truthy when nonzero.
/// `value` and `address` are only allowed in watchpoint conditions. Both sides
/// of &&/|| are always parsed, so short-circuiting cannot hide invalid text.
const ConditionParser = struct {
    debugger: *const Self,
    text: []const u8,
    pos: usize = 0,
    allow_access: bool,
    value: u64 = 0,
    address: u64 = 0,
    validation: bool = false,

    fn skip(self: *ConditionParser) void {
        while (self.pos < self.text.len and std.ascii.isWhitespace(self.text[self.pos])) self.pos += 1;
    }

    fn take(self: *ConditionParser, token: []const u8) bool {
        self.skip();
        if (std.mem.startsWith(u8, self.text[self.pos..], token)) {
            self.pos += token.len;
            return true;
        }
        return false;
    }

    fn parseOr(self: *ConditionParser) ConditionParseError!ConditionValue {
        var result = try self.parseAnd();
        while (self.take("||")) {
            const left = result.truthy();
            const right = (try self.parseAnd()).truthy();
            result = .{ .boolean = left or right };
        }
        return result;
    }

    fn parseAnd(self: *ConditionParser) ConditionParseError!ConditionValue {
        var result = try self.parseNot();
        while (self.take("&&")) {
            const left = result.truthy();
            const right = (try self.parseNot()).truthy();
            result = .{ .boolean = left and right };
        }
        return result;
    }

    fn parseNot(self: *ConditionParser) ConditionParseError!ConditionValue {
        self.skip();
        if (self.pos < self.text.len and self.text[self.pos] == '!' and
            !(self.pos + 1 < self.text.len and self.text[self.pos + 1] == '='))
        {
            self.pos += 1;
            const inner = try self.parseNot();
            return .{ .boolean = !inner.truthy() };
        }
        return self.parseComparison();
    }

    fn parseComparison(self: *ConditionParser) ConditionParseError!ConditionValue {
        const left = try self.parsePrimary();
        self.skip();
        const rest = self.text[self.pos..];
        const op: ?CompareOp = if (std.mem.startsWith(u8, rest, "=="))
            .eq
        else if (std.mem.startsWith(u8, rest, "!="))
            .ne
        else if (std.mem.startsWith(u8, rest, "<="))
            .le
        else if (std.mem.startsWith(u8, rest, ">="))
            .ge
        else if (std.mem.startsWith(u8, rest, "<"))
            .lt
        else if (std.mem.startsWith(u8, rest, ">"))
            .gt
        else
            null;
        const comparison = op orelse return left;
        self.pos += switch (comparison) {
            .lt, .gt => 1,
            else => 2,
        };
        const right = try self.parsePrimary();
        const a = left.asNumber();
        const b = right.asNumber();
        return .{ .boolean = switch (comparison) {
            .eq => a == b,
            .ne => a != b,
            .lt => a < b,
            .le => a <= b,
            .gt => a > b,
            .ge => a >= b,
        } };
    }

    fn parsePrimary(self: *ConditionParser) ConditionParseError!ConditionValue {
        self.skip();
        if (self.pos >= self.text.len) return error.InvalidCondition;
        const c = self.text[self.pos];
        if (c == '(') {
            self.pos += 1;
            const inner = try self.parseOr();
            if (!self.take(")")) return error.InvalidCondition;
            return inner;
        }
        if (std.ascii.isDigit(c)) return .{ .number = try self.parseLiteral() };
        if (std.ascii.isAlphabetic(c) or c == '_') {
            const start = self.pos;
            while (self.pos < self.text.len and (std.ascii.isAlphanumeric(self.text[self.pos]) or self.text[self.pos] == '_')) self.pos += 1;
            const name = self.text[start..self.pos];
            if (std.ascii.eqlIgnoreCase(name, "value")) {
                if (!self.allow_access) return error.InvalidCondition;
                return .{ .number = self.value };
            }
            if (std.ascii.eqlIgnoreCase(name, "address")) {
                if (!self.allow_access) return error.InvalidCondition;
                return .{ .number = self.address };
            }
            const register = self.debugger.conditionRegister(name, self.validation) orelse return error.InvalidCondition;
            return .{ .number = register };
        }
        return error.InvalidCondition;
    }

    fn parseLiteral(self: *ConditionParser) ConditionParseError!u64 {
        const start = self.pos;
        if (self.text[self.pos] == '0' and self.pos + 1 < self.text.len and
            (self.text[self.pos + 1] == 'x' or self.text[self.pos + 1] == 'X'))
        {
            self.pos += 2;
            const digits_start = self.pos;
            while (self.pos < self.text.len and std.ascii.isHex(self.text[self.pos])) self.pos += 1;
            if (self.pos == digits_start) return error.InvalidCondition;
            if (self.pos < self.text.len and (std.ascii.isAlphabetic(self.text[self.pos]) or self.text[self.pos] == '_')) return error.InvalidCondition;
            return std.fmt.parseInt(u64, self.text[digits_start..self.pos], 16) catch error.InvalidCondition;
        }
        while (self.pos < self.text.len and std.ascii.isDigit(self.text[self.pos])) self.pos += 1;
        if (self.pos == start) return error.InvalidCondition;
        if (self.pos < self.text.len and (std.ascii.isAlphabetic(self.text[self.pos]) or self.text[self.pos] == '_')) return error.InvalidCondition;
        return std.fmt.parseInt(u64, self.text[start..self.pos], 10) catch error.InvalidCondition;
    }
};

fn gbConditionRegister(name: []const u8) bool {
    const names = [_][]const u8{ "a", "b", "c", "d", "e", "f", "h", "l", "af", "bc", "de", "hl", "pc", "sp" };
    for (names) |n| if (eqName(name, n)) return true;
    return false;
}

/// Register lookup for conditions. During validation only the name is checked
/// and zero is returned, so validity never depends on current register values.
fn conditionRegister(self: *const Self, name: []const u8, validation: bool) ?u64 {
    if (validation) {
        const known = switch (self.core.*) {
            .gba => gbaRegisterIndex(name) != null or eqName(name, "cpsr"),
            .gb => gbConditionRegister(name),
        };
        return if (known) 0 else null;
    }
    const value = self.readRegister(name) orelse return null;
    return switch (self.core.*) {
        .gb => @intCast(value),
        .gba => @as(u32, @bitCast(value)),
    };
}

fn validateCondition(self: *const Self, text: []const u8, allow_access: bool) ConditionParseError!void {
    var parser: ConditionParser = .{ .debugger = self, .text = text, .allow_access = allow_access, .validation = true };
    _ = try parser.parseOr();
    parser.skip();
    if (parser.pos != parser.text.len) return error.InvalidCondition;
}

/// Copies a validated, trimmed condition into `dest`; empty text clears it.
/// `dest` is only written after validation succeeds.
fn storeCondition(self: *const Self, dest: *Condition, text: []const u8, allow_access: bool) ConditionError!void {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    if (trimmed.len > max_condition_bytes) return error.ConditionTooLong;
    if (trimmed.len == 0) {
        dest.* = .{};
        return;
    }
    try self.validateCondition(trimmed, allow_access);
    var stored: Condition = .{};
    stored.len = @intCast(trimmed.len);
    @memcpy(stored.text[0..trimmed.len], trimmed);
    dest.* = stored;
}

/// Evaluates a condition; empty is true. A malformed expression or unknown
/// operand evaluates false (never stops and never surfaces an error); stored
/// conditions were validated on install, so this only guards against misuse.
fn evaluateCondition(self: *const Self, condition: *const Condition, address: u64, value: u64, allow_access: bool) bool {
    if (condition.isEmpty()) return true;
    var parser: ConditionParser = .{ .debugger = self, .text = condition.slice(), .allow_access = allow_access, .value = value, .address = address };
    const result = parser.parseOr() catch return false;
    parser.skip();
    if (parser.pos != parser.text.len) return false;
    return result.truthy();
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
    // 0x0000 is a defined Thumb-1 LSLS r0, r0, #0; unallocated Thumb patterns
    // (e.g. 0xDE00) still fall back to .hword, tested below.
    try std.testing.expectEqualStrings("lsls r0, r0, #0", dbg.disassemble(0x0800000a).text());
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
    const next_stop = try dbg.run(2);
    try std.testing.expect(next_stop.reason == .watchpoint and next_stop.steps == 2 and next_stop.watch.? == 0xc001);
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

const TestRig = struct {
    core: *Core,
    dbg: Self,

    fn init(model: @import("../core.zig").Model, rom: []const u8) !TestRig {
        const core = try std.heap.page_allocator.create(Core);
        errdefer std.heap.page_allocator.destroy(core);
        core.* = try Core.init(model, rom);
        return .{ .core = core, .dbg = Self.init(core) };
    }

    fn deinit(self: *TestRig) void {
        std.heap.page_allocator.destroy(self.core);
    }
};

test "GBA write, read and access watchpoints catch same-value writes and reads" {
    // mov r0,#42; mov r1,#0x02000000; str r0,[r1]; str r0,[r1]; ldr r2,[r1]; b .
    const rom = [_]u8{
        0x2a, 0x00, 0xa0, 0xe3,
        0x02, 0x14, 0xa0, 0xe3,
        0x00, 0x00, 0x81, 0xe5,
        0x00, 0x00, 0x81, 0xe5,
        0x00, 0x20, 0x91, 0xe5,
        0xfe, 0xff, 0xff, 0xea,
    };
    {
        var rig = try TestRig.init(.gba, &rom);
        defer rig.deinit();
        const dbg = &rig.dbg;
        // Seed the watched word with the value both stores write: a snapshot
        // diff would miss them, the CPU access hook must not.
        rig.core.gba.bus.ewram[0] = 42;
        try std.testing.expectError(error.InvalidWatchpointLength, dbg.addWatchpoint(0x02000000, 0));
        try std.testing.expectError(error.InvalidWatchpointLength, dbg.addWatchpoint(0x02000000, 33));
        // GBA has a full 32-bit space; ranges may end exactly at 2^32.
        try dbg.addWatchpointKind(0xffffffe0, 32, .write);
        try std.testing.expectError(error.InvalidAddress, dbg.addWatchpointKind(0xffffffe1, 32, .write));
        try dbg.addWatchpointKind(0xffffffff, 1, .write);
        dbg.clearWatchpoints();
        try dbg.addWatchpoint(0x02000000, 4);
        const first = try dbg.run(10);
        try std.testing.expect(first.reason == .watchpoint and first.steps == 3 and first.pc == 0x0800000c);
        try std.testing.expectEqual(@as(?u32, 0x02000000), first.watch);
        try std.testing.expect(first.watch_kind.? == .write);
        try std.testing.expect(dbg.watch_hit.? == 0x02000000 and dbg.watch_hit_kind.? == .write and dbg.watch_hit_index.? == 0);
        // The second store writes the same value again and still stops.
        const same = try dbg.run(10);
        try std.testing.expect(same.reason == .watchpoint and same.steps == 1 and same.pc == 0x08000010);
        try std.testing.expectEqual(@as(?u32, 0x02000000), same.watch);
        dbg.clearWatchpoints();
        try std.testing.expectEqual(@as(usize, 0), dbg.watchpointCount());
        // A read watchpoint ignores both stores and fires on the load.
        try dbg.addWatchpointKind(0x02000000, 4, .read);
        const read_stop = try dbg.run(10);
        try std.testing.expect(read_stop.reason == .watchpoint and read_stop.steps == 1 and read_stop.pc == 0x08000014);
        try std.testing.expect(read_stop.watch_kind.? == .read);
        try std.testing.expect(dbg.watch_hit_kind.? == .read);
        // Looping at `b .` has no data access: no more watchpoint stops.
        const idle = try dbg.run(10);
        try std.testing.expect(idle.reason == .budget and idle.watch == null and idle.watch_kind == null);
        try std.testing.expect(dbg.watch_hit == null);
    }
    // Read watchpoint from the start: both stores are ignored; the load is
    // step 5 and leaves the PC at `b .` (0x08000014).
    {
        var rig = try TestRig.init(.gba, &rom);
        defer rig.deinit();
        try rig.dbg.addWatchpointKind(0x02000000, 4, .read);
        const from_start = try rig.dbg.run(10);
        try std.testing.expect(from_start.reason == .watchpoint and from_start.steps == 5 and from_start.pc == 0x08000014);
        try std.testing.expect(from_start.watch_kind.? == .read);
    }
    // Access watchpoint: first the store, then the store again, then the load.
    {
        var rig = try TestRig.init(.gba, &rom);
        defer rig.deinit();
        const dbg = &rig.dbg;
        try dbg.addWatchpointKind(0x02000000, 4, .access);
        const a1 = try dbg.run(10);
        try std.testing.expect(a1.reason == .watchpoint and a1.steps == 3 and a1.pc == 0x0800000c and a1.watch_kind.? == .access);
        const a2 = try dbg.run(10);
        try std.testing.expect(a2.reason == .watchpoint and a2.steps == 1 and a2.pc == 0x08000010 and a2.watch_kind.? == .access);
        const a3 = try dbg.run(10);
        try std.testing.expect(a3.reason == .watchpoint and a3.steps == 1 and a3.pc == 0x08000014 and a3.watch_kind.? == .access);
    }
    // A range starting mid-word reports the first byte the access touches.
    {
        var rig = try TestRig.init(.gba, &rom);
        defer rig.deinit();
        try rig.dbg.addWatchpointKind(0x02000002, 2, .write);
        const mid = try rig.dbg.run(10);
        try std.testing.expect(mid.reason == .watchpoint and mid.steps == 3 and mid.watch.? == 0x02000002);
    }
    // A range the store does not touch never fires; the run hits its budget.
    {
        var rig = try TestRig.init(.gba, &rom);
        defer rig.deinit();
        try rig.dbg.addWatchpointKind(0x02000004, 2, .write);
        const miss = try rig.dbg.run(10);
        try std.testing.expect(miss.reason == .budget and miss.steps == 10);
    }
    // Access watchpoint on a read-only program also fires on the load.
    {
        const read_only = [_]u8{
            0x02, 0x14, 0xa0, 0xe3, // mov r1, #0x02000000
            0x00, 0x20, 0x91, 0xe5, // ldr r2, [r1]
            0xfe, 0xff, 0xff, 0xea, // b .
        };
        var rig = try TestRig.init(.gba, &read_only);
        defer rig.deinit();
        try rig.dbg.addWatchpointKind(0x02000000, 4, .access);
        const ro_stop = try rig.dbg.run(10);
        try std.testing.expect(ro_stop.reason == .watchpoint and ro_stop.steps == 2 and ro_stop.pc == 0x08000008);
        try std.testing.expect(ro_stop.watch_kind.? == .access);
    }
}

test "GB write, read and access watchpoints distinguish CPU data accesses" {
    // ld a,$42; ld ($c000),a; ld a,($c000); ld ($c000),a; jr -2
    var rom: [0x150]u8 = @splat(0);
    @memcpy(rom[0x100..0x10d], &[_]u8{ 0x3e, 0x42, 0xea, 0x00, 0xc0, 0xfa, 0x00, 0xc0, 0xea, 0x00, 0xc0, 0x18, 0xfe });
    {
        var rig = try TestRig.init(.gb, &rom);
        defer rig.deinit();
        const dbg = &rig.dbg;
        rig.core.gb.bus.wram[0] = 0x42; // the first store writes the same value
        // Legacy addWatchpoint is a write watchpoint and catches the same-value store.
        try dbg.addWatchpoint(0xc000, 1);
        const w1 = try dbg.run(10);
        try std.testing.expect(w1.reason == .watchpoint and w1.steps == 2 and w1.pc == 0x105);
        try std.testing.expectEqual(@as(?u32, 0xc000), w1.watch);
        try std.testing.expect(w1.watch_kind.? == .write);
        try std.testing.expectEqual(@as(u8, 0x42), dbg.peek(0xc000));
        // Read and second same-value write follow; only the write stops.
        const w2 = try dbg.run(10);
        try std.testing.expect(w2.reason == .watchpoint and w2.steps == 2 and w2.pc == 0x10b);
        try std.testing.expect(w2.watch_kind.? == .write);
        dbg.clearWatchpoints();
    }
    // Read watchpoint ignores the stores and fires on the load.
    {
        var rig = try TestRig.init(.gb, &rom);
        defer rig.deinit();
        const dbg = &rig.dbg;
        try dbg.addWatchpointKind(0xc000, 1, .read);
        const r = try dbg.run(10);
        try std.testing.expect(r.reason == .watchpoint and r.steps == 3 and r.pc == 0x108);
        try std.testing.expect(r.watch_kind.? == .read and dbg.watch_hit_kind.? == .read);
        try std.testing.expect(dbg.registers().gb.a == 0x42);
    }
    // Access watchpoint fires on each access in program order; capacity and
    // range validation apply to every kind.
    {
        var rig = try TestRig.init(.gb, &rom);
        defer rig.deinit();
        const dbg = &rig.dbg;
        try dbg.addWatchpointKind(0xc000, 1, .access);
        const a1 = try dbg.run(10);
        try std.testing.expect(a1.reason == .watchpoint and a1.steps == 2 and a1.pc == 0x105 and a1.watch_kind.? == .access);
        const a2 = try dbg.run(10);
        try std.testing.expect(a2.reason == .watchpoint and a2.steps == 1 and a2.pc == 0x108 and a2.watch_kind.? == .access);
        const a3 = try dbg.run(10);
        try std.testing.expect(a3.reason == .watchpoint and a3.steps == 1 and a3.pc == 0x10b and a3.watch_kind.? == .access);
        try std.testing.expectError(error.InvalidWatchpointLength, dbg.addWatchpoint(0xc000, 0));
        try std.testing.expectError(error.InvalidWatchpointLength, dbg.addWatchpoint(0xc000, 33));
        try std.testing.expectError(error.InvalidAddress, dbg.addWatchpoint(0xffff, 2));
        try std.testing.expectError(error.InvalidAddress, dbg.addWatchpointKind(0xffff, 2, .read));
        dbg.clearWatchpoints();
        try dbg.addWatchpoint(0xffe0, 32);
        try std.testing.expectError(error.InvalidAddress, dbg.addWatchpoint(0xffe1, 32));
        dbg.clearWatchpoints();
        // Capacity: 16 entries, removal shifts indices, clear resets.
        for (0..max_watchpoints) |_| try dbg.addWatchpoint(0xc000, 1);
        try std.testing.expectError(error.WatchpointsFull, dbg.addWatchpoint(0xc001, 1));
        try std.testing.expectError(error.WatchpointsFull, dbg.addWatchpointKind(0xc001, 1, .read));
        try std.testing.expectEqual(@as(usize, max_watchpoints), dbg.watchpointCount());
        try std.testing.expect(!dbg.removeWatchpoint(max_watchpoints));
        try std.testing.expect(dbg.removeWatchpoint(0));
        try std.testing.expectEqual(@as(usize, max_watchpoints - 1), dbg.watchpointCount());
        try dbg.addWatchpointKind(0xc123, 2, .read);
        try std.testing.expectEqual(@as(usize, max_watchpoints), dbg.watchpointCount());
        try std.testing.expectEqual(@as(?u32, 0xc123), dbg.watchpointAt(max_watchpoints - 1).?.address);
        try std.testing.expect(dbg.watchpointAt(max_watchpoints) == null);
        try std.testing.expectError(error.WatchpointsFull, dbg.addWatchpointKind(0xc123, 2, .read));
        dbg.clearWatchpoints();
        try std.testing.expectEqual(@as(usize, 0), dbg.watchpointCount());
        // removeWatchpointAt matches address and kind (not length).
        try dbg.addWatchpointKind(0xc000, 1, .write);
        try dbg.addWatchpointKind(0xc000, 1, .read);
        try std.testing.expect(dbg.removeWatchpointAt(0xc000, .read));
        try std.testing.expectEqual(@as(usize, 1), dbg.watchpointCount());
        try std.testing.expect(dbg.watchpointAt(0).?.kind == .write);
        try std.testing.expect(!dbg.removeWatchpointAt(0xc000, .read));
        try std.testing.expect(dbg.removeWatchpointAt(0xc000, .write));
        try std.testing.expectEqual(@as(usize, 0), dbg.watchpointCount());
    }
}

test "conditional breakpoints on GB and GBA" {
    // GB: ld a,0; inc a; jr -3 (loop at inc).
    var rom: [0x150]u8 = @splat(0);
    @memcpy(rom[0x100..0x105], &[_]u8{ 0x3e, 0x00, 0x3c, 0x18, 0xfd });
    {
        var rig = try TestRig.init(.gb, &rom);
        defer rig.deinit();
        const dbg = &rig.dbg;
        try dbg.addBreakpoint(0x102);
        try std.testing.expectError(error.BreakpointNotFound, dbg.setBreakpointCondition(0x999, "a == 1"));
        try std.testing.expectError(error.InvalidCondition, dbg.setBreakpointCondition(0x102, "a =="));
        try dbg.setBreakpointCondition(0x102, "a == 3");
        const stop = try dbg.run(20);
        try std.testing.expect(stop.reason == .breakpoint and stop.steps == 7 and stop.pc == 0x102);
        try std.testing.expect(dbg.registers().gb.a == 3);
        // False condition: the loop keeps running until the budget expires.
        try dbg.setBreakpointCondition(0x102, "a == 0x99");
        const missed = try dbg.run(20);
        try std.testing.expect(missed.reason == .budget and missed.steps == 20);
        // A failed update leaves the previous stored condition untouched.
        try std.testing.expectError(error.InvalidCondition, dbg.setBreakpointCondition(0x102, "a =="));
        try std.testing.expectEqualStrings("a == 0x99", dbg.point_conditions[dbg.index(0x102).?].slice());
        try std.testing.expect(dbg.clearBreakpointCondition(0x102));
        try std.testing.expect(dbg.point_conditions[dbg.index(0x102).?].isEmpty());
        try std.testing.expect(!dbg.clearBreakpointCondition(0x999));
    }
    // Invalid conditional adds install nothing and report the right error.
    {
        var rig = try TestRig.init(.gb, &rom);
        defer rig.deinit();
        const dbg = &rig.dbg;
        try std.testing.expectError(error.InvalidCondition, dbg.addConditionalBreakpoint(0x102, "a =="));
        try std.testing.expectError(error.InvalidCondition, dbg.addConditionalBreakpoint(0x102, "bogus == 1"));
        try std.testing.expectError(error.InvalidCondition, dbg.addConditionalBreakpoint(0x102, "1 || bogus"));
        try std.testing.expectError(error.InvalidCondition, dbg.addConditionalBreakpoint(0x102, "value == 1"));
        try std.testing.expectError(error.InvalidCondition, dbg.addConditionalBreakpoint(0x102, "address == 1"));
        const long = "a == 1 && a == 1 && a == 1 && a == 1 && a == 1 && a == 1 && a == 1 && a == 1";
        try std.testing.expect(long.len > max_condition_bytes);
        try std.testing.expectError(error.ConditionTooLong, dbg.addConditionalBreakpoint(0x102, long));
        try std.testing.expectEqual(@as(usize, 0), dbg.count);
        // Parentheses, negation, &&, || and pc work; the condition is validated
        // and copied, so changing the caller's buffer afterwards is harmless.
        var text_buf: [64]u8 = undefined;
        const text = "a >= 3 && !(a == 4) && (pc == 0x102)";
        @memcpy(text_buf[0..text.len], text);
        try dbg.addConditionalBreakpoint(0x102, text_buf[0..text.len]);
        @memset(text_buf[0..text.len], '?');
        const cond_stop = try dbg.run(20);
        try std.testing.expect(cond_stop.reason == .breakpoint and cond_stop.steps == 7 and cond_stop.pc == 0x102);
        try std.testing.expect(dbg.registers().gb.a == 3);
        // A conditional add on an existing breakpoint replaces its condition.
        try dbg.addConditionalBreakpoint(0x102, "a == 4");
        const loop = try dbg.run(6);
        try std.testing.expect(loop.reason == .breakpoint and loop.pc == 0x102 and dbg.registers().gb.a == 4);
        try std.testing.expectEqual(@as(usize, 1), dbg.count);
    }
    // GBA: mov r0,#0; add r0,r0,#1; b 0x08000004 (loop at add).
    {
        const gba_rom = [_]u8{
            0x00, 0x00, 0xa0, 0xe3,
            0x01, 0x00, 0x80, 0xe2,
            0xfd, 0xff, 0xff, 0xea,
        };
        var rig = try TestRig.init(.gba, &gba_rom);
        defer rig.deinit();
        const dbg = &rig.dbg;
        try dbg.addConditionalBreakpoint(0x08000004, "r0 == 2 && cpsr != 0");
        const gba_stop = try dbg.run(20);
        try std.testing.expect(gba_stop.reason == .breakpoint and gba_stop.steps == 5 and gba_stop.pc == 0x08000004);
        try std.testing.expect(dbg.registers().gba.r[0] == 2);
        try std.testing.expectError(error.InvalidCondition, dbg.setBreakpointCondition(0x08000004, "q0 == 2"));
        try dbg.setBreakpointCondition(0x08000004, "r0 == 2 || r0 == 0xdeadbeef");
        try dbg.setBreakpointCondition(0x08000004, "r0 == 0xdeadbeef && r0 == 0");
        const gba_miss = try dbg.run(10);
        try std.testing.expect(gba_miss.reason == .budget);
    }
}

test "conditional watchpoints check accessed bytes and registers" {
    // GB: ld a,$10; ld ($c000),a; ld a,$20; ld ($c000),a; jr -2
    var rom: [0x150]u8 = @splat(0);
    @memcpy(rom[0x100..0x10c], &[_]u8{ 0x3e, 0x10, 0xea, 0x00, 0xc0, 0x3e, 0x20, 0xea, 0x00, 0xc0, 0x18, 0xfe });
    {
        var rig = try TestRig.init(.gb, &rom);
        defer rig.deinit();
        const dbg = &rig.dbg;
        try std.testing.expectError(error.InvalidWatchpointLength, dbg.addConditionalWatchpoint(0xc000, 0, .write, "value == 0x20"));
        try std.testing.expectError(error.InvalidAddress, dbg.addConditionalWatchpoint(0xffff, 2, .write, "value == 0x20"));
        try std.testing.expectError(error.InvalidCondition, dbg.addConditionalWatchpoint(0xc000, 1, .write, "value =="));
        try std.testing.expectError(error.InvalidCondition, dbg.addConditionalWatchpoint(0xc000, 1, .write, "q0 == 1"));
        try std.testing.expectEqual(@as(usize, 0), dbg.watchpointCount());
        // The first write (0x10) does not match; the second write (0x20) does.
        try dbg.addConditionalWatchpoint(0xc000, 1, .write, "value == 0x20");
        const stop = try dbg.run(10);
        try std.testing.expect(stop.reason == .watchpoint and stop.steps == 4 and stop.pc == 0x10a);
        try std.testing.expectEqual(@as(?u32, 0xc000), stop.watch);
        try std.testing.expect(stop.watch_kind.? == .write);
        try std.testing.expectEqual(@as(u8, 0x20), dbg.peek(0xc000));
    }
    // A false condition leaves the run to the budget even though writes happen.
    {
        var rig = try TestRig.init(.gb, &rom);
        defer rig.deinit();
        const dbg = &rig.dbg;
        try dbg.addConditionalWatchpoint(0xc000, 1, .write, "value == 0x99");
        const no_hit = try dbg.run(8);
        try std.testing.expect(no_hit.reason == .budget and no_hit.watch == null);
        try std.testing.expectEqual(@as(u8, 0x20), dbg.peek(0xc000));
        // A failed update leaves the stored condition unchanged.
        try std.testing.expectError(error.InvalidCondition, dbg.setWatchpointCondition(0, "value =="));
        try std.testing.expectEqualStrings("value == 0x99", dbg.watchpointAt(0).?.condition.slice());
        try std.testing.expectError(error.WatchpointNotFound, dbg.setWatchpointCondition(4, "value == 1"));
        try std.testing.expectError(error.WatchpointNotFound, dbg.setWatchpointConditionAt(0xc000, .read, "value == 1"));
        try std.testing.expect(dbg.clearWatchpointCondition(0));
        try std.testing.expect(!dbg.clearWatchpointCondition(4));
    }
    // GB address byte: a two-byte range matches only the byte whose address and
    // value satisfy the condition (the access lands at 0xc001, value 0x20).
    {
        var addr_rom: [0x150]u8 = @splat(0);
        @memcpy(addr_rom[0x100..0x107], &[_]u8{ 0x3e, 0x20, 0xea, 0x01, 0xc0, 0x18, 0xfe });
        var rig = try TestRig.init(.gb, &addr_rom);
        defer rig.deinit();
        try rig.dbg.addConditionalWatchpoint(0xc000, 2, .write, "address == 0xc001 && value == 0x20");
        const addr_stop = try rig.dbg.run(10);
        try std.testing.expect(addr_stop.reason == .watchpoint and addr_stop.steps == 2 and addr_stop.pc == 0x105);
        try std.testing.expectEqual(@as(?u32, 0xc001), addr_stop.watch);
    }
    // GB read condition: `value` is the byte that was read; the write before it
    // is ignored. The condition text is copied from the caller's buffer.
    {
        var read_rom: [0x150]u8 = @splat(0);
        @memcpy(read_rom[0x100..0x108], &[_]u8{ 0x3e, 0x42, 0xea, 0x00, 0xc0, 0xfa, 0x00, 0xc0 });
        var rig = try TestRig.init(.gb, &read_rom);
        defer rig.deinit();
        var condition_buf = [_]u8{ 'v', 'a', 'l', 'u', 'e', ' ', '=', '=', ' ', '0', 'x', '4', '2' };
        try rig.dbg.addConditionalWatchpoint(0xc000, 1, .read, &condition_buf);
        @memset(&condition_buf, '?');
        const read_stop = try rig.dbg.run(10);
        try std.testing.expect(read_stop.reason == .watchpoint and read_stop.steps == 3 and read_stop.pc == 0x108);
        try std.testing.expect(read_stop.watch_kind.? == .read);
        try std.testing.expectEqual(@as(?u32, 0xc000), read_stop.watch);
    }
    // GBA: mov r0,#1; mov r1,#0x02000000; str r0,[r1]; mov r0,#2; str r0,[r1]; b .
    {
        const gba_rom = [_]u8{
            0x01, 0x00, 0xa0, 0xe3,
            0x02, 0x14, 0xa0, 0xe3,
            0x00, 0x00, 0x81, 0xe5,
            0x02, 0x00, 0xa0, 0xe3,
            0x00, 0x00, 0x81, 0xe5,
            0xfe, 0xff, 0xff, 0xea,
        };
        var rig = try TestRig.init(.gba, &gba_rom);
        defer rig.deinit();
        const dbg = &rig.dbg;
        try dbg.addConditionalWatchpoint(0x02000000, 4, .write, "value == 2 && r0 == 2");
        const gba_stop = try dbg.run(20);
        try std.testing.expect(gba_stop.reason == .watchpoint and gba_stop.steps == 5 and gba_stop.pc == 0x08000014);
        try std.testing.expectEqual(@as(?u32, 0x02000000), gba_stop.watch);
        try std.testing.expect(gba_stop.watch_kind.? == .write);
        try std.testing.expectError(error.InvalidCondition, dbg.setWatchpointCondition(0, "value == 2 && r0 = 2"));
        try std.testing.expectEqualStrings("value == 2 && r0 == 2", dbg.watchpointAt(0).?.condition.slice());
        // setWatchpointConditionAt selects by address and kind.
        try dbg.setWatchpointConditionAt(0x02000000, .write, "value == 0x99");
        try std.testing.expectEqualStrings("value == 0x99", dbg.watchpointAt(0).?.condition.slice());
        try dbg.setWatchpointCondition(0, "");
        try std.testing.expect(dbg.watchpointAt(0).?.condition.isEmpty());
    }
}

test "access log records CPU data accesses, is bounded and works without watchpoints" {
    // mov r0,#0x42; mov r1,#0x02000000; str r0,[r1]; ldr r2,[r1];
    // ldrb r3,[r1,#1]; strh r0,[r1,#2]; b .
    const rom = [_]u8{
        0x2a, 0x00, 0xa0, 0xe3,
        0x02, 0x14, 0xa0, 0xe3,
        0x00, 0x00, 0x81, 0xe5,
        0x00, 0x20, 0x91, 0xe5,
        0x01, 0x30, 0xd1, 0xe5,
        0xb2, 0x00, 0xc1, 0xe1,
        0xfe, 0xff, 0xff, 0xea,
    };
    {
        var rig = try TestRig.init(.gba, &rom);
        defer rig.deinit();
        const dbg = &rig.dbg;
        try std.testing.expect(!dbg.accessLogEnabled() and dbg.accessLogCount() == 0);
        dbg.setAccessLogEnabled(true);
        try std.testing.expect(dbg.accessLogEnabled());
        const stop = try dbg.run(6);
        try std.testing.expect(stop.reason == .budget and stop.steps == 6 and stop.pc == 0x08000018);
        const log = dbg.accessLog();
        try std.testing.expectEqual(@as(usize, 4), log.len);
        try std.testing.expectEqual(@as(usize, 4), dbg.accessLogCount());
        try std.testing.expect(log[0].address == 0x02000000 and log[0].size == 4 and log[0].is_write and log[0].value == 0x2a and log[0].pc == 0x08000008);
        try std.testing.expect(log[1].address == 0x02000000 and log[1].size == 4 and !log[1].is_write and log[1].value == 0x2a and log[1].pc == 0x0800000c);
        try std.testing.expect(log[2].address == 0x02000001 and log[2].size == 1 and !log[2].is_write and log[2].value == 0x00 and log[2].pc == 0x08000010);
        try std.testing.expect(log[3].address == 0x02000002 and log[3].size == 2 and log[3].is_write and log[3].value == 0x2a and log[3].pc == 0x08000014);
        // Disabling keeps existing entries and stops recording; clear only empties.
        dbg.setAccessLogEnabled(false);
        _ = try dbg.run(2);
        try std.testing.expectEqual(@as(usize, 4), dbg.accessLogCount());
        dbg.clearAccessLog();
        try std.testing.expectEqual(@as(usize, 0), dbg.accessLogCount());
        try std.testing.expectEqual(@as(usize, 0), dbg.accessLog().len);
        try std.testing.expect(!dbg.accessLogEnabled());
    }
    // Bounded retention: a tight write/read loop keeps only the last 256
    // accesses, oldest first. No watchpoints are installed.
    {
        const loop_rom = [_]u8{
            0x07, 0x00, 0xa0, 0xe3, // mov r0, #7
            0x02, 0x14, 0xa0, 0xe3, // mov r1, #0x02000000
            0x00, 0x00, 0x81, 0xe5, // str r0, [r1]
            0x00, 0x20, 0x91, 0xe5, // ldr r2, [r1]
            0xfc, 0xff, 0xff, 0xea, // b 0x08000008
        };
        var rig = try TestRig.init(.gba, &loop_rom);
        defer rig.deinit();
        const dbg = &rig.dbg;
        dbg.setAccessLogEnabled(true);
        const bounded = try dbg.run(400);
        try std.testing.expect(bounded.reason == .budget and dbg.watchpointCount() == 0);
        const ring = dbg.accessLog();
        try std.testing.expectEqual(@as(usize, max_access_log), ring.len);
        for (ring, 0..) |entry, i| {
            // 266 accesses happened; the first 10 were dropped, so the oldest
            // retained entry is the 11th access: a write, then read, alternating.
            try std.testing.expectEqual(i % 2 == 0, entry.is_write);
            try std.testing.expectEqual(@as(u32, 0x02000000), entry.address);
            try std.testing.expectEqual(@as(u8, 4), entry.size);
            try std.testing.expectEqual(@as(u32, 7), entry.value);
            try std.testing.expectEqual(if (i % 2 == 0) @as(u32, 0x08000008) else @as(u32, 0x0800000c), entry.pc);
        }
    }
    // GB: instruction fetches and internal bus reads are not logged; only the
    // CPU data write and read are. Access log works with zero watchpoints.
    {
        var gb_rom: [0x150]u8 = @splat(0);
        @memcpy(gb_rom[0x100..0x10a], &[_]u8{ 0x3e, 0x42, 0xea, 0x00, 0xc0, 0xfa, 0x00, 0xc0, 0x18, 0xfe });
        var rig = try TestRig.init(.gb, &gb_rom);
        defer rig.deinit();
        const dbg = &rig.dbg;
        dbg.setAccessLogEnabled(true);
        const gb_stop = try dbg.run(3);
        try std.testing.expect(gb_stop.reason == .budget and gb_stop.steps == 3 and gb_stop.pc == 0x108);
        const gb_log = dbg.accessLog();
        try std.testing.expectEqual(@as(usize, 2), gb_log.len);
        try std.testing.expect(gb_log[0].address == 0xc000 and gb_log[0].size == 1 and gb_log[0].is_write and gb_log[0].value == 0x42 and gb_log[0].pc == 0x102);
        try std.testing.expect(gb_log[1].address == 0xc000 and gb_log[1].size == 1 and !gb_log[1].is_write and gb_log[1].value == 0x42 and gb_log[1].pc == 0x105);
        _ = try dbg.run(1);
        try std.testing.expectEqual(@as(usize, 2), dbg.accessLogCount());
    }
}

fn expectDecoded(dbg: *const Self, addr: u32, text: []const u8, size: u8) !void {
    const ins = dbg.disassemble(addr);
    try std.testing.expectEqual(size, ins.size);
    try std.testing.expectEqualStrings(text, ins.text());
    try std.testing.expectEqual(addr, ins.address);
}

fn putGba(rom: []u8, addr: u32, bytes: []const u8) void {
    const off: usize = @intCast(addr - 0x08000000);
    @memcpy(rom[off..][0..bytes.len], bytes);
}

fn testPokeWord(dbg: *Self, addr: u32, value: u32) void {
    for (0..4) |i| dbg.poke(addr + @as(u32, @intCast(i)), @truncate(value >> @as(u5, @intCast(i * 8))));
}

fn testPokeWord16(dbg: *Self, addr: u32, value: u16) void {
    dbg.poke(addr, @truncate(value));
    dbg.poke(addr + 1, @truncate(value >> 8));
}

test "SM83 disassembly covers the defined main and CB opcode spaces" {
    var rom: [0x800]u8 = @splat(0);
    var core = try Core.init(.gb, &rom);
    var dbg = init(&core);
    const illegal = [_]u8{ 0xd3, 0xdb, 0xdd, 0xe3, 0xe4, 0xeb, 0xec, 0xed, 0xf4, 0xfc, 0xfd };
    var defined: usize = 0;
    for (0..256) |i| {
        const op: u8 = @intCast(i);
        const addr: u32 = 0x100 + @as(u32, @intCast(i)) * 4;
        const at: usize = @intCast(addr);
        rom[at] = op;
        rom[at + 1] = 0x34;
        rom[at + 2] = 0x12;
        const ins = dbg.disassemble(addr);
        try std.testing.expectEqual(gbSize(op), ins.size);
        try std.testing.expectEqual(addr, ins.address);
        try std.testing.expectEqual(op, ins.bytes[0]);
        try std.testing.expect(ins.size >= 1 and ins.size <= 3);
        if (op == 0xcb) {
            try std.testing.expectEqual(@as(u8, 0x34), ins.bytes[1]);
        }
        var is_illegal = false;
        for (illegal) |bad| {
            if (bad == op) is_illegal = true;
        }
        if (is_illegal) {
            try std.testing.expect(std.mem.startsWith(u8, ins.text(), ".db $"));
            try std.testing.expectEqual(@as(usize, 7), ins.text().len);
        } else {
            defined += 1;
            try std.testing.expect(ins.text().len > 0);
            try std.testing.expect(!std.mem.startsWith(u8, ins.text(), ".db"));
            try std.testing.expect(!std.mem.startsWith(u8, ins.text(), ".hword"));
        }
    }
    try std.testing.expectEqual(@as(usize, 245), defined);
    // CB-prefixed space: 256 two-byte instructions, none left as data.
    for (0..256) |i| {
        const v: u8 = @intCast(i);
        const addr: u32 = 0x500 + @as(u32, @intCast(i)) * 2;
        const at: usize = @intCast(addr);
        rom[at] = 0xcb;
        rom[at + 1] = v;
        const ins = dbg.disassemble(addr);
        try std.testing.expectEqual(@as(u8, 2), ins.size);
        try std.testing.expectEqual(@as(u8, 0xcb), ins.bytes[0]);
        try std.testing.expectEqual(v, ins.bytes[1]);
        try std.testing.expect(ins.text().len > 0 and !std.mem.startsWith(u8, ins.text(), ".db"));
    }
}

test "SM83 disassembly representative formats preserve existing strings" {
    var rom: [0x200]u8 = @splat(0);
    const program = [_]u8{
        0x00, // nop
        0x3e, 0x2a, // ld a, $2a
        0xcd, 0x34, 0x12, // call $1234
        0xc4, 0x34, 0x12, // call nz, $1234
        0xdc, 0x34, 0x12, // call c, $1234
        0xc7, // rst $00
        0xff, // rst $38
        0xe0, 0x40, // ldh ($ff00+$40), a
        0xf0, 0x44, // ldh a, ($ff00+$44)
        0xe2, // ldh ($ff00+c), a
        0xf2, // ldh a, ($ff00+c)
        0xea, 0x00, 0xc0, // ld ($c000), a
        0xfa, 0x00, 0xc0, // ld a, ($c000)
        0x08, 0x00, 0xc0, // ld ($c000), sp
        0xe8, 0xfe, // add sp, -$02
        0xf8, 0x02, // ld hl, sp+$02
        0xc1, // pop bc
        0xf5, // push af
        0x22, // ld (hl+), a
        0x3a, // ld a, (hl-)
        0x09, // add hl, bc
        0x39, // add hl, sp
        0xcb, 0x7c, // bit 7, h
        0xcb, 0x00, // rlc b
        0xcb, 0x37, // swap a
        0xcb, 0x86, // res 0, (hl)
        0xcb, 0xc6, // set 0, (hl)
        0xd3, // .db $d3
        0x76, // halt
        0xd9, // reti
        0x01, 0x34, 0x12, // ld bc, $1234
        0x11, 0x78, 0x56, // ld de, $5678
        0x21, 0xbc, 0x9a, // ld hl, $9abc
        0x31, 0xf0, 0xdf, // ld sp, $dff0
        0x34, // inc (hl)
        0x35, // dec (hl)
        0x36, 0x12, // ld (hl), $12
        0x0a, // ld a, (bc)
        0x12, // ld (de), a
        0x07, // rlca
        0x0f, // rrca
        0x17, // rla
        0x1f, // rra
        0x27, // daa
        0x2f, // cpl
        0x37, // scf
        0x3f, // ccf
        0x80, // add a, b
        0xc6, 0x12, // add a, $12
        0x90, // sub b
        0xd6, 0x12, // sub $12
        0xa0, // and b
        0xe6, 0x12, // and $12
        0xa8, // xor b
        0xee, 0x12, // xor $12
        0xb0, // or b
        0xf6, 0x12, // or $12
        0xb8, // cp b
        0xfe, 0x12, // cp $12
        0x40, // ld b, b
        0x77, // ld (hl), a
        0x7e, // ld a, (hl)
        0xc0, // ret nz
        0xc8, // ret z
        0xd0, // ret nc
        0xd8, // ret c
        0xc2, 0x34, 0x12, // jp nz, $1234
        0xca, 0x34, 0x12, // jp z, $1234
        0xc3, 0x34, 0x12, // jp $1234
        0xcd, 0x20, 0x01, // call $0120
        0xc9, // ret
    };
    @memcpy(rom[0x100..][0..program.len], &program);
    rom[0x1c0] = 0x28;
    rom[0x1c1] = 0x02;
    rom[0x1c2] = 0x20;
    rom[0x1c3] = 0xfe;
    var core = try Core.init(.gb, &rom);
    var dbg = init(&core);
    const Case = struct { text: []const u8, size: u8 };
    const cases = [_]Case{
        .{ .text = "nop", .size = 1 },
        .{ .text = "ld a, $2a", .size = 2 },
        .{ .text = "call $1234", .size = 3 },
        .{ .text = "call nz, $1234", .size = 3 },
        .{ .text = "call c, $1234", .size = 3 },
        .{ .text = "rst $00", .size = 1 },
        .{ .text = "rst $38", .size = 1 },
        .{ .text = "ldh ($ff00+$40), a", .size = 2 },
        .{ .text = "ldh a, ($ff00+$44)", .size = 2 },
        .{ .text = "ldh ($ff00+c), a", .size = 1 },
        .{ .text = "ldh a, ($ff00+c)", .size = 1 },
        .{ .text = "ld ($c000), a", .size = 3 },
        .{ .text = "ld a, ($c000)", .size = 3 },
        .{ .text = "ld ($c000), sp", .size = 3 },
        .{ .text = "add sp, -$02", .size = 2 },
        .{ .text = "ld hl, sp+$02", .size = 2 },
        .{ .text = "pop bc", .size = 1 },
        .{ .text = "push af", .size = 1 },
        .{ .text = "ld (hl+), a", .size = 1 },
        .{ .text = "ld a, (hl-)", .size = 1 },
        .{ .text = "add hl, bc", .size = 1 },
        .{ .text = "add hl, sp", .size = 1 },
        .{ .text = "bit 7, h", .size = 2 },
        .{ .text = "rlc b", .size = 2 },
        .{ .text = "swap a", .size = 2 },
        .{ .text = "res 0, (hl)", .size = 2 },
        .{ .text = "set 0, (hl)", .size = 2 },
        .{ .text = ".db $d3", .size = 1 },
        .{ .text = "halt", .size = 1 },
        .{ .text = "reti", .size = 1 },
        .{ .text = "ld bc, $1234", .size = 3 },
        .{ .text = "ld de, $5678", .size = 3 },
        .{ .text = "ld hl, $9abc", .size = 3 },
        .{ .text = "ld sp, $dff0", .size = 3 },
        .{ .text = "inc (hl)", .size = 1 },
        .{ .text = "dec (hl)", .size = 1 },
        .{ .text = "ld (hl), $12", .size = 2 },
        .{ .text = "ld a, (bc)", .size = 1 },
        .{ .text = "ld (de), a", .size = 1 },
        .{ .text = "rlca", .size = 1 },
        .{ .text = "rrca", .size = 1 },
        .{ .text = "rla", .size = 1 },
        .{ .text = "rra", .size = 1 },
        .{ .text = "daa", .size = 1 },
        .{ .text = "cpl", .size = 1 },
        .{ .text = "scf", .size = 1 },
        .{ .text = "ccf", .size = 1 },
        .{ .text = "add a, b", .size = 1 },
        .{ .text = "add a, $12", .size = 2 },
        .{ .text = "sub b", .size = 1 },
        .{ .text = "sub $12", .size = 2 },
        .{ .text = "and b", .size = 1 },
        .{ .text = "and $12", .size = 2 },
        .{ .text = "xor b", .size = 1 },
        .{ .text = "xor $12", .size = 2 },
        .{ .text = "or b", .size = 1 },
        .{ .text = "or $12", .size = 2 },
        .{ .text = "cp b", .size = 1 },
        .{ .text = "cp $12", .size = 2 },
        .{ .text = "ld b, b", .size = 1 },
        .{ .text = "ld (hl), a", .size = 1 },
        .{ .text = "ld a, (hl)", .size = 1 },
        .{ .text = "ret nz", .size = 1 },
        .{ .text = "ret z", .size = 1 },
        .{ .text = "ret nc", .size = 1 },
        .{ .text = "ret c", .size = 1 },
        .{ .text = "jp nz, $1234", .size = 3 },
        .{ .text = "jp z, $1234", .size = 3 },
        .{ .text = "jp $1234", .size = 3 },
        .{ .text = "call $0120", .size = 3 },
        .{ .text = "ret", .size = 1 },
    };
    var pc: u32 = 0x100;
    for (cases) |c| {
        try expectDecoded(&dbg, pc, c.text, c.size);
        pc += c.size;
    }
    try expectDecoded(&dbg, 0x1c0, "jr z, $01c4", 2);
    try expectDecoded(&dbg, 0x1c2, "jr nz, $01c2", 2);
}

test "Thumb disassembly covers Thumb-1 forms and falls back on unallocated encodings" {
    var rom: [0x400]u8 = @splat(0);
    const Case = struct { bytes: []const u8, text: []const u8 };
    const cases = [_]Case{
        .{ .bytes = &.{ 0x00, 0x00 }, .text = "lsls r0, r0, #0" },
        .{ .bytes = &.{ 0x49, 0x00 }, .text = "lsls r1, r1, #1" },
        .{ .bytes = &.{ 0x00, 0x08 }, .text = "lsrs r0, r0, #32" },
        .{ .bytes = &.{ 0x1a, 0x11 }, .text = "asrs r2, r3, #4" },
        .{ .bytes = &.{ 0x88, 0x18 }, .text = "adds r0, r1, r2" },
        .{ .bytes = &.{ 0x88, 0x1a }, .text = "subs r0, r1, r2" },
        .{ .bytes = &.{ 0x48, 0x1c }, .text = "adds r0, r1, #1" },
        .{ .bytes = &.{ 0x48, 0x1e }, .text = "subs r0, r1, #1" },
        .{ .bytes = &.{ 0x01, 0x20 }, .text = "movs r0, #1" },
        .{ .bytes = &.{ 0x05, 0x28 }, .text = "cmp r0, #5" },
        .{ .bytes = &.{ 0x01, 0x30 }, .text = "adds r0, #1" },
        .{ .bytes = &.{ 0x01, 0x38 }, .text = "subs r0, #1" },
        .{ .bytes = &.{ 0x08, 0x40 }, .text = "ands r0, r1" },
        .{ .bytes = &.{ 0x48, 0x43 }, .text = "muls r0, r1" },
        .{ .bytes = &.{ 0x88, 0x44 }, .text = "add r8, r1" },
        .{ .bytes = &.{ 0x88, 0x45 }, .text = "cmp r8, r1" },
        .{ .bytes = &.{ 0x40, 0x46 }, .text = "mov r0, r8" },
        .{ .bytes = &.{ 0xc0, 0x46 }, .text = "nop" },
        .{ .bytes = &.{ 0x70, 0x47 }, .text = "bx r14" },
        .{ .bytes = &.{ 0x98, 0x47 }, .text = "blx r3" },
        .{ .bytes = &.{ 0x01, 0x48 }, .text = "ldr r0, [pc, #4]" },
        .{ .bytes = &.{ 0x88, 0x58 }, .text = "ldr r0, [r1, r2]" },
        .{ .bytes = &.{ 0x88, 0x50 }, .text = "str r0, [r1, r2]" },
        .{ .bytes = &.{ 0x88, 0x5a }, .text = "ldrh r0, [r1, r2]" },
        .{ .bytes = &.{ 0x88, 0x56 }, .text = "ldrsb r0, [r1, r2]" },
        .{ .bytes = &.{ 0x88, 0x5e }, .text = "ldrsh r0, [r1, r2]" },
        .{ .bytes = &.{ 0x88, 0x5c }, .text = "ldrb r0, [r1, r2]" },
        .{ .bytes = &.{ 0x88, 0x52 }, .text = "strh r0, [r1, r2]" },
        .{ .bytes = &.{ 0x88, 0x54 }, .text = "strb r0, [r1, r2]" },
        .{ .bytes = &.{ 0x48, 0x68 }, .text = "ldr r0, [r1, #4]" },
        .{ .bytes = &.{ 0x48, 0x60 }, .text = "str r0, [r1, #4]" },
        .{ .bytes = &.{ 0x48, 0x70 }, .text = "strb r0, [r1, #1]" },
        .{ .bytes = &.{ 0x48, 0x78 }, .text = "ldrb r0, [r1, #1]" },
        .{ .bytes = &.{ 0x48, 0x80 }, .text = "strh r0, [r1, #2]" },
        .{ .bytes = &.{ 0x48, 0x88 }, .text = "ldrh r0, [r1, #2]" },
        .{ .bytes = &.{ 0x01, 0x90 }, .text = "str r0, [sp, #4]" },
        .{ .bytes = &.{ 0x01, 0x98 }, .text = "ldr r0, [sp, #4]" },
        .{ .bytes = &.{ 0x01, 0xa0 }, .text = "adr r0, 0x0800019c" },
        .{ .bytes = &.{ 0x01, 0xa8 }, .text = "add r0, sp, #4" },
        .{ .bytes = &.{ 0x01, 0xb0 }, .text = "add sp, #4" },
        .{ .bytes = &.{ 0x81, 0xb0 }, .text = "sub sp, #4" },
        .{ .bytes = &.{ 0x00, 0xb2 }, .text = "sxth r0, r0" },
        .{ .bytes = &.{ 0x48, 0xb2 }, .text = "sxtb r0, r1" },
        .{ .bytes = &.{ 0x88, 0xb2 }, .text = "uxth r0, r1" },
        .{ .bytes = &.{ 0xc8, 0xb2 }, .text = "uxtb r0, r1" },
        .{ .bytes = &.{ 0x10, 0xb5 }, .text = "push {r4, lr}" },
        .{ .bytes = &.{ 0x10, 0xbd }, .text = "pop {r4, pc}" },
        .{ .bytes = &.{ 0x03, 0xb4 }, .text = "push {r0, r1}" },
        .{ .bytes = &.{ 0x03, 0xbc }, .text = "pop {r0, r1}" },
        .{ .bytes = &.{ 0x00, 0xba }, .text = "rev r0, r0" },
        .{ .bytes = &.{ 0x48, 0xba }, .text = "rev16 r0, r1" },
        .{ .bytes = &.{ 0xc8, 0xba }, .text = "revsh r0, r1" },
        .{ .bytes = &.{ 0x62, 0xb6 }, .text = "cpsie i" },
        .{ .bytes = &.{ 0x72, 0xb6 }, .text = "cpsid i" },
        .{ .bytes = &.{ 0x71, 0xb6 }, .text = "cpsid f" },
        .{ .bytes = &.{ 0x01, 0xbe }, .text = "bkpt #1" },
        .{ .bytes = &.{ 0x0c, 0xc9 }, .text = "ldmia r1!, {r2, r3}" },
        .{ .bytes = &.{ 0x0c, 0xc1 }, .text = "stmia r1!, {r2, r3}" },
        .{ .bytes = &.{ 0x02, 0xd0 }, .text = "beq 0x080001f0" },
        .{ .bytes = &.{ 0xfe, 0xdb }, .text = "blt 0x080001ec" },
        .{ .bytes = &.{ 0xfe, 0xe7 }, .text = "b 0x080001f0" },
        .{ .bytes = &.{ 0x05, 0xdf }, .text = "swi #5" },
        .{ .bytes = &.{ 0x00, 0xf0, 0x0e, 0xf8 }, .text = "bl 0x08000218" },
        .{ .bytes = &.{ 0x00, 0xf0, 0x0c, 0xe8 }, .text = "blx 0x08000218" },
        .{ .bytes = &.{ 0x00, 0xde }, .text = ".hword 0xde00" },
        .{ .bytes = &.{ 0x00, 0xb1 }, .text = ".hword 0xb100" },
    };
    for (cases, 0..) |c, i| {
        const addr: u32 = 0x08000100 + @as(u32, @intCast(i)) * 4;
        putGba(&rom, addr, c.bytes);
    }
    var core = try Core.init(.gba, &rom);
    core.gba.cpu.cpsr |= 32;
    var dbg = init(&core);
    for (cases, 0..) |c, i| {
        const addr: u32 = 0x08000100 + @as(u32, @intCast(i)) * 4;
        try expectDecoded(&dbg, addr, c.text, @intCast(c.bytes.len));
        const ins = dbg.disassemble(addr);
        for (c.bytes, 0..) |b, bi| try std.testing.expectEqual(b, ins.bytes[bi]);
    }
    // A 0xF000 prefix whose second halfword is not a BL/BLX suffix is not
    // swallowed: the first halfword stays a .hword at width 2.
    putGba(&rom, 0x08000208, &.{ 0x00, 0xf0, 0x00, 0x00 });
    try expectDecoded(&dbg, 0x08000208, ".hword 0xf000", 2);
    try expectDecoded(&dbg, 0x0800020a, "lsls r0, r0, #0", 2);
}

test "ARM disassembly covers data processing, transfers, blocks and branches" {
    var rom: [0x400]u8 = @splat(0);
    const Case = struct { word: u32, text: []const u8 };
    const cases = [_]Case{
        .{ .word = 0xe3a0002a, .text = "mov r0, #42" },
        .{ .word = 0xe1a00000, .text = "nop" },
        .{ .word = 0xe0810002, .text = "add r0, r1, r2" },
        .{ .word = 0xe2910001, .text = "adds r0, r1, #1" },
        .{ .word = 0xe0410102, .text = "sub r0, r1, r2, lsl #2" },
        .{ .word = 0xe00431a5, .text = "and r3, r4, r5, lsr #3" },
        .{ .word = 0xe1810352, .text = "orr r0, r1, r2, asr r3" },
        .{ .word = 0xe3510005, .text = "cmp r1, #5" },
        .{ .word = 0xe1120003, .text = "tst r2, r3" },
        .{ .word = 0x03a00001, .text = "moveq r0, #1" },
        .{ .word = 0xe1a00001, .text = "mov r0, r1" },
        .{ .word = 0xe2610000, .text = "rsb r0, r1, #0" },
        .{ .word = 0xe1e00001, .text = "mvn r0, r1" },
        .{ .word = 0xe1c10002, .text = "bic r0, r1, r2" },
        .{ .word = 0xe0000291, .text = "mul r0, r1, r2" },
        .{ .word = 0xe0203291, .text = "mla r0, r1, r2, r3" },
        .{ .word = 0xe0100291, .text = "muls r0, r1, r2" },
        .{ .word = 0xe0810392, .text = "umull r0, r1, r2, r3" },
        .{ .word = 0xe0c10392, .text = "smull r0, r1, r2, r3" },
        .{ .word = 0xe0b10392, .text = "umlals r0, r1, r2, r3" },
        .{ .word = 0xe1020091, .text = "swp r0, r1, [r2]" },
        .{ .word = 0xe1420091, .text = "swpb r0, r1, [r2]" },
        .{ .word = 0xe10f0000, .text = "mrs r0, cpsr" },
        .{ .word = 0xe321f0d3, .text = "msr cpsr_c, #211" },
        .{ .word = 0xe129f000, .text = "msr cpsr_cf, r0" },
        .{ .word = 0xe1d100b2, .text = "ldrh r0, [r1, #2]" },
        .{ .word = 0xe1c320b4, .text = "strh r2, [r3, #4]" },
        .{ .word = 0xe19100d2, .text = "ldrsb r0, [r1, r2]" },
        .{ .word = 0xe1d100f2, .text = "ldrsh r0, [r1, #2]" },
        .{ .word = 0xe5910008, .text = "ldr r0, [r1, #8]" },
        .{ .word = 0xe5032004, .text = "str r2, [r3, #-4]" },
        .{ .word = 0xe7d10002, .text = "ldrb r0, [r1, r2]" },
        .{ .word = 0xe4910004, .text = "ldr r0, [r1], #4" },
        .{ .word = 0xe7a10102, .text = "str r0, [r1, r2, lsl #2]!" },
        .{ .word = 0xe8b0000e, .text = "ldmia r0!, {r1, r2, r3}" },
        .{ .word = 0xe92d4001, .text = "stmdb r13!, {r0, lr}" },
        .{ .word = 0x08d08002, .text = "ldmiaeq r0, {r1, pc}^" },
        .{ .word = 0xe1b00000, .text = "movs r0, r0" },
        .{ .word = 0xe19100b2, .text = "ldrh r0, [r1, r2]" },
        .{ .word = 0xe0d100f2, .text = "ldrsh r0, [r1], #2" },
        .{ .word = 0xeb000002, .text = "bl 0x080000b0" },
        .{ .word = 0x0b000002, .text = "bleq 0x080000b4" },
        .{ .word = 0xea000000, .text = "b 0x080000b0" },
        .{ .word = 0x1afffffe, .text = "bne 0x080000ac" },
        .{ .word = 0xe12fff1e, .text = "bx r14" },
        .{ .word = 0xe12fff33, .text = "blx r3" },
        .{ .word = 0x012fff13, .text = "bxeq r3" },
        .{ .word = 0xef000000, .text = "swi #0" },
        .{ .word = 0xee000000, .text = ".word 0xee000000" },
        .{ .word = 0xdeadbeef, .text = ".word 0xdeadbeef" },
        .{ .word = 0xfa000000, .text = "blx 0x080000d0" },
        .{ .word = 0xe8b0ffff, .text = "ldmia r0!, {r0, r1, r2, r3, r4, r5, r6, r7, r8, r9, r10, r11, r12, sp, lr, pc}" },
        .{ .word = 0xe1b00000, .text = "movs r0, r0" },
    };
    for (cases, 0..) |c, i| {
        std.mem.writeInt(u32, rom[i * 4 ..][0..4], c.word, .little);
    }
    var core = try Core.init(.gba, &rom);
    var dbg = init(&core);
    for (cases, 0..) |c, i| {
        const addr: u32 = 0x08000000 + @as(u32, @intCast(i)) * 4;
        try expectDecoded(&dbg, addr, c.text, 4);
        const ins = dbg.disassemble(addr);
        var bytes: [4]u8 = undefined;
        std.mem.writeInt(u32, &bytes, c.word, .little);
        for (bytes, 0..) |b, bi| try std.testing.expectEqual(b, ins.bytes[bi]);
    }
}

test "next steps over ARM calls and honours breakpoints and budgets" {
    const rom = [_]u8{
        0x02, 0x00, 0x00, 0xeb, // 0x08000000: bl 0x08000010
        0x02, 0x00, 0xa0, 0xe3, // 0x08000004: mov r0, #2  (return address)
        0x00, 0x00, 0xa0, 0xe3, // 0x08000008: mov r0, #0
        0xfe, 0xff, 0xff, 0xea, // 0x0800000c: b .
        0x01, 0x00, 0xa0, 0xe3, // 0x08000010: mov r0, #1
        0x1e, 0xff, 0x2f, 0xe1, // 0x08000014: bx r14
    };
    // step() enters the callee; next() runs the call, callee and return and
    // stops on the caller's next instruction without executing it.
    {
        var rig = try TestRig.init(.gba, &rom);
        defer rig.deinit();
        _ = try rig.dbg.step();
        try std.testing.expectEqual(@as(u32, 0x08000010), rig.core.pc());
    }
    {
        var rig = try TestRig.init(.gba, &rom);
        defer rig.deinit();
        const dbg = &rig.dbg;
        const stop = try dbg.next(32);
        try std.testing.expect(stop.reason == .step and stop.steps == 3 and stop.pc == 0x08000004);
        try std.testing.expect(dbg.registers().gba.r[0] == 1);
        try std.testing.expectEqualStrings("mov r0, #2", dbg.trace().instruction.text());
        // A non-call next is a single instruction.
        const after = try dbg.next(32);
        try std.testing.expect(after.reason == .step and after.steps == 1 and after.pc == 0x08000008);
        try std.testing.expect(dbg.registers().gba.r[0] == 2);
        // A breakpoint at the next PC stops a non-call next before it runs.
        try dbg.addBreakpoint(0x0800000c);
        const at_bp = try dbg.next(32);
        try std.testing.expect(at_bp.reason == .breakpoint and at_bp.steps == 1 and at_bp.pc == 0x0800000c);
        try std.testing.expect(dbg.registers().gba.r[0] == 0);
    }
    // A breakpoint at the original PC does not stop next at all.
    {
        var rig = try TestRig.init(.gba, &rom);
        defer rig.deinit();
        try rig.dbg.addBreakpoint(0x08000000);
        const stop = try rig.dbg.next(32);
        try std.testing.expect(stop.reason == .step and stop.steps == 3 and stop.pc == 0x08000004);
        try std.testing.expect(rig.core.gba.cpu.r[0] == 1);
    }
    // Breakpoints inside the callee or at its return address are hit first.
    {
        var rig = try TestRig.init(.gba, &rom);
        defer rig.deinit();
        try rig.dbg.addBreakpoint(0x08000010);
        const stop = try rig.dbg.next(32);
        try std.testing.expect(stop.reason == .breakpoint and stop.steps == 1 and stop.pc == 0x08000010);
        try std.testing.expect(rig.core.gba.cpu.r[0] == 0);
    }
    {
        var rig = try TestRig.init(.gba, &rom);
        defer rig.deinit();
        try rig.dbg.addBreakpoint(0x08000014);
        const stop = try rig.dbg.next(32);
        try std.testing.expect(stop.reason == .breakpoint and stop.steps == 2 and stop.pc == 0x08000014);
        try std.testing.expect(rig.core.gba.cpu.r[0] == 1);
    }
    {
        var rig = try TestRig.init(.gba, &rom);
        defer rig.deinit();
        try rig.dbg.addBreakpoint(0x08000004);
        const stop = try rig.dbg.next(32);
        try std.testing.expect(stop.reason == .breakpoint and stop.steps == 3 and stop.pc == 0x08000004);
        try std.testing.expect(rig.core.gba.cpu.r[0] == 1);
    }
    // Budget: zero executes nothing, a partial budget stops inside the callee.
    {
        var rig = try TestRig.init(.gba, &rom);
        defer rig.deinit();
        const zero = try rig.dbg.next(0);
        try std.testing.expect(zero.reason == .budget and zero.steps == 0 and zero.pc == 0x08000000);
        const one = try rig.dbg.next(1);
        try std.testing.expect(one.reason == .budget and one.steps == 1 and one.pc == 0x08000010);
        // Once the call has started, the callee instructions are non-calls.
        const two = try rig.dbg.next(1);
        try std.testing.expect(two.reason == .step and two.steps == 1 and two.pc == 0x08000014);
        const three = try rig.dbg.next(1);
        try std.testing.expect(three.reason == .step and three.steps == 1 and three.pc == 0x08000004);
        // Budget 2 on a fresh call stops inside the callee.
        var rig2 = try TestRig.init(.gba, &rom);
        defer rig2.deinit();
        const partial = try rig2.dbg.next(2);
        try std.testing.expect(partial.reason == .budget and partial.steps == 2 and partial.pc == 0x08000014);
    }
    // Conditional BL: not taken it falls through in one step; taken it runs the
    // callee. The target is the same as the unconditional BL above.
    const cond_rom = [_]u8{
        0x02, 0x00, 0x00, 0x0b, // 0x08000000: bleq 0x08000010
        0x02, 0x00, 0xa0, 0xe3, // 0x08000004: mov r0, #2 (return address)
        0x00, 0x00, 0xa0, 0xe3, // 0x08000008: mov r0, #0
        0xfe, 0xff, 0xff, 0xea, // 0x0800000c: b .
        0x01, 0x00, 0xa0, 0xe3, // 0x08000010: mov r0, #1
        0x1e, 0xff, 0x2f, 0xe1, // 0x08000014: bx r14
    };
    {
        var rig = try TestRig.init(.gba, &cond_rom);
        defer rig.deinit();
        // Z is clear after reset: BLEQ is not taken.
        try std.testing.expect(rig.core.gba.cpu.cpsr & 0x40000000 == 0);
        const stop = try rig.dbg.next(32);
        try std.testing.expect(stop.reason == .step and stop.steps == 1 and stop.pc == 0x08000004);
        try std.testing.expect(rig.core.gba.cpu.r[0] == 0);
    }
    {
        var rig = try TestRig.init(.gba, &cond_rom);
        defer rig.deinit();
        rig.core.gba.cpu.cpsr |= 0x40000000; // Z set: BLEQ is taken.
        const stop = try rig.dbg.next(32);
        try std.testing.expect(stop.reason == .step and stop.steps == 3 and stop.pc == 0x08000004);
        try std.testing.expect(rig.core.gba.cpu.r[0] == 1);
    }
}

test "next keeps watchpoints and the access log armed across a stepped-over call" {
    const rom = [_]u8{
        0x02, 0x00, 0x00, 0xeb, // 0x08000000: bl 0x08000010
        0x02, 0x00, 0xa0, 0xe3, // 0x08000004: mov r0, #2  (return address)
        0xfe, 0xff, 0xff, 0xea, // 0x08000008: b .
        0x00, 0x00, 0xa0, 0xe3, // 0x0800000c: padding
        0x2a, 0x00, 0xa0, 0xe3, // 0x08000010: mov r0, #42
        0x02, 0x14, 0xa0, 0xe3, // 0x08000014: mov r1, #0x02000000
        0x00, 0x00, 0x81, 0xe5, // 0x08000018: str r0, [r1]
        0x1e, 0xff, 0x2f, 0xe1, // 0x0800001c: bx r14
    };
    var rig = try TestRig.init(.gba, &rom);
    defer rig.deinit();
    const dbg = &rig.dbg;
    try dbg.addWatchpointKind(0x02000000, 4, .write);
    dbg.setAccessLogEnabled(true);
    const stop = try dbg.next(32);
    try std.testing.expect(stop.reason == .watchpoint and stop.steps == 4 and stop.pc == 0x0800001c);
    try std.testing.expectEqual(@as(?u32, 0x02000000), stop.watch);
    try std.testing.expect(stop.watch_kind.? == .write);
    try std.testing.expect(dbg.watch_hit.? == 0x02000000 and dbg.watch_hit_kind.? == .write);
    const log = dbg.accessLog();
    try std.testing.expectEqual(@as(usize, 1), log.len);
    try std.testing.expect(log[0].address == 0x02000000 and log[0].size == 4 and log[0].is_write and log[0].value == 42 and log[0].pc == 0x08000018);
    // Resuming with next from bx lr returns to the caller and clears the hit.
    const returned = try dbg.next(32);
    try std.testing.expect(returned.reason == .step and returned.steps == 1 and returned.pc == 0x08000004);
    try std.testing.expect(dbg.watch_hit == null);
    try std.testing.expectEqual(@as(usize, 1), dbg.accessLogCount());
}

test "next steps over Thumb BL pairs and single-steps Thumb instructions" {
    const rom = [_]u8{
        0x00, 0xf0, 0x06, 0xf8, // 0x08000000: bl 0x08000010
        0x02, 0x20, // 0x08000004: movs r0, #2 (return address)
        0xfe, 0xe7, // 0x08000006: b .
        0x00, 0x00, // padding
        0x00, 0x00, // padding
        0x00, 0x00, // padding
        0x00, 0x00, // padding
        0x01, 0x20, // 0x08000010: movs r0, #1
        0x70, 0x47, // 0x08000012: bx r14
    };
    {
        var rig = try TestRig.init(.gba, &rom);
        defer rig.deinit();
        rig.core.gba.cpu.cpsr |= 32;
        // The CPU core steps the two halfwords of BL separately, so a raw
        // step() stops inside the pair; next() treats the pair as one step.
        _ = try rig.dbg.step();
        try std.testing.expectEqual(@as(u32, 0x08000002), rig.core.pc());
    }
    {
        var rig = try TestRig.init(.gba, &rom);
        defer rig.deinit();
        rig.core.gba.cpu.cpsr |= 32;
        const dbg = &rig.dbg;
        const stop = try dbg.next(32);
        try std.testing.expect(stop.reason == .step and stop.steps == 3 and stop.pc == 0x08000004);
        try std.testing.expect(dbg.registers().gba.r[0] == 1);
        try std.testing.expect(rig.core.gba.cpu.cpsr & 32 != 0);
        try std.testing.expectEqualStrings("movs r0, #2", dbg.trace().instruction.text());
        const after = try dbg.next(32);
        try std.testing.expect(after.reason == .step and after.steps == 1 and after.pc == 0x08000006);
        try std.testing.expect(dbg.registers().gba.r[0] == 2);
        // A self-branch at the original PC is a plain single step.
        try dbg.addBreakpoint(0x08000006);
        const loop = try dbg.next(32);
        try std.testing.expect(loop.reason == .step and loop.steps == 1 and loop.pc == 0x08000006);
    }
    {
        var rig = try TestRig.init(.gba, &rom);
        defer rig.deinit();
        rig.core.gba.cpu.cpsr |= 32;
        try rig.dbg.addBreakpoint(0x08000000);
        const stop = try rig.dbg.next(32);
        try std.testing.expect(stop.reason == .step and stop.steps == 3 and stop.pc == 0x08000004);
    }
    {
        var rig = try TestRig.init(.gba, &rom);
        defer rig.deinit();
        rig.core.gba.cpu.cpsr |= 32;
        try rig.dbg.addBreakpoint(0x08000004);
        const stop = try rig.dbg.next(32);
        try std.testing.expect(stop.reason == .breakpoint and stop.steps == 3 and stop.pc == 0x08000004);
    }
    {
        var rig = try TestRig.init(.gba, &rom);
        defer rig.deinit();
        rig.core.gba.cpu.cpsr |= 32;
        try rig.dbg.addBreakpoint(0x08000012);
        const stop = try rig.dbg.next(32);
        try std.testing.expect(stop.reason == .breakpoint and stop.steps == 2 and stop.pc == 0x08000012);
        try std.testing.expect(rig.core.gba.cpu.r[0] == 1);
    }
    {
        var rig = try TestRig.init(.gba, &rom);
        defer rig.deinit();
        rig.core.gba.cpu.cpsr |= 32;
        const stop = try rig.dbg.next(1);
        try std.testing.expect(stop.reason == .budget and stop.steps == 1 and stop.pc == 0x08000010);
    }
}

test "next steps over SM83 CALL and RST and single-steps other opcodes" {
    var rom: [0x150]u8 = @splat(0);
    @memcpy(rom[0x100..0x107], &[_]u8{ 0xcd, 0x20, 0x01, 0x3e, 0x02, 0x18, 0xfe });
    @memcpy(rom[0x120..0x123], &[_]u8{ 0x3e, 0x77, 0xc9 });
    {
        var rig = try TestRig.init(.gb, &rom);
        defer rig.deinit();
        const dbg = &rig.dbg;
        const stop = try dbg.next(20);
        try std.testing.expect(stop.reason == .step and stop.steps == 3 and stop.pc == 0x103);
        try std.testing.expect(dbg.registers().gb.a == 0x77);
        const after = try dbg.next(20);
        try std.testing.expect(after.reason == .step and after.steps == 1 and after.pc == 0x105);
        try std.testing.expect(dbg.registers().gb.a == 2);
    }
    // A breakpoint at the original PC is ignored; one at the return address is hit.
    {
        var rig = try TestRig.init(.gb, &rom);
        defer rig.deinit();
        try rig.dbg.addBreakpoint(0x100);
        const stop = try rig.dbg.next(20);
        try std.testing.expect(stop.reason == .step and stop.steps == 3 and stop.pc == 0x103);
    }
    {
        var rig = try TestRig.init(.gb, &rom);
        defer rig.deinit();
        try rig.dbg.addBreakpoint(0x103);
        const stop = try rig.dbg.next(20);
        try std.testing.expect(stop.reason == .breakpoint and stop.steps == 3 and stop.pc == 0x103);
    }
    // A breakpoint at the callee entry or on its RET stops before it runs.
    {
        var rig = try TestRig.init(.gb, &rom);
        defer rig.deinit();
        try rig.dbg.addBreakpoint(0x120);
        const stop = try rig.dbg.next(20);
        try std.testing.expect(stop.reason == .breakpoint and stop.steps == 1 and stop.pc == 0x120);
    }
    {
        var rig = try TestRig.init(.gb, &rom);
        defer rig.deinit();
        try rig.dbg.addBreakpoint(0x122);
        const stop = try rig.dbg.next(20);
        try std.testing.expect(stop.reason == .breakpoint and stop.steps == 2 and stop.pc == 0x122);
    }
    // Budget exhaustion inside the callee.
    {
        var rig = try TestRig.init(.gb, &rom);
        defer rig.deinit();
        const zero = try rig.dbg.next(0);
        try std.testing.expect(zero.reason == .budget and zero.steps == 0 and zero.pc == 0x100);
        const one = try rig.dbg.next(1);
        try std.testing.expect(one.reason == .budget and one.steps == 1 and one.pc == 0x120);
        // Once in the callee the remaining instructions are non-calls.
        const two = try rig.dbg.next(1);
        try std.testing.expect(two.reason == .step and two.steps == 1 and two.pc == 0x122);
        const three = try rig.dbg.next(1);
        try std.testing.expect(three.reason == .step and three.steps == 1 and three.pc == 0x103);
        // Budget 2 on a fresh call stops before the RET.
        var rig2 = try TestRig.init(.gb, &rom);
        defer rig2.deinit();
        const partial = try rig2.dbg.next(2);
        try std.testing.expect(partial.reason == .budget and partial.steps == 2 and partial.pc == 0x122);
    }
    // Conditional CALL: not taken falls through in one step, taken runs the callee.
    {
        var cond_rom: [0x150]u8 = @splat(0);
        @memcpy(cond_rom[0x100..0x105], &[_]u8{ 0xc4, 0x20, 0x01, 0x18, 0xfe });
        @memcpy(cond_rom[0x120..0x123], &[_]u8{ 0x3e, 0x77, 0xc9 });
        {
            var rig = try TestRig.init(.gb, &cond_rom);
            defer rig.deinit();
            _ = rig.dbg.writeRegister("f", 0x80); // Z set: CALL NZ is not taken.
            const stop = try rig.dbg.next(20);
            try std.testing.expect(stop.reason == .step and stop.steps == 1 and stop.pc == 0x103);
            try std.testing.expect(rig.core.gb.cpu.a == 0x01);
        }
        {
            var rig = try TestRig.init(.gb, &cond_rom);
            defer rig.deinit();
            _ = rig.dbg.writeRegister("f", 0); // Z clear: CALL NZ is taken.
            const stop = try rig.dbg.next(20);
            try std.testing.expect(stop.reason == .step and stop.steps == 3 and stop.pc == 0x103);
            try std.testing.expect(rig.core.gb.cpu.a == 0x77);
        }
    }
    // RST pushes PC+1; next steps over the handler and its RET.
    {
        var rst_rom: [0x150]u8 = @splat(0);
        rst_rom[0x100] = 0xff; // rst $38
        rst_rom[0x38] = 0xc9; // ret
        var rig = try TestRig.init(.gb, &rst_rom);
        defer rig.deinit();
        const stop = try rig.dbg.next(20);
        try std.testing.expect(stop.reason == .step and stop.steps == 2 and stop.pc == 0x101);
        try std.testing.expectEqual(@as(u16, 0xfffe), rig.core.gb.cpu.sp);
    }
}

test "next on GB keeps watchpoints and the access log armed across a call" {
    var rom: [0x150]u8 = @splat(0);
    @memcpy(rom[0x100..0x107], &[_]u8{ 0xcd, 0x20, 0x01, 0x3e, 0x02, 0x18, 0xfe });
    @memcpy(rom[0x120..0x126], &[_]u8{ 0x3e, 0x2a, 0xea, 0x00, 0xc0, 0xc9 });
    var rig = try TestRig.init(.gb, &rom);
    defer rig.deinit();
    const dbg = &rig.dbg;
    try dbg.addWatchpointKind(0xc000, 1, .write);
    dbg.setAccessLogEnabled(true);
    const stop = try dbg.next(20);
    try std.testing.expect(stop.reason == .watchpoint and stop.steps == 3 and stop.pc == 0x125);
    try std.testing.expectEqual(@as(?u32, 0xc000), stop.watch);
    try std.testing.expect(stop.watch_kind.? == .write);
    // The CALL pushed its return address first (two stack writes); the watched
    // write to 0xc000 is the third data access.
    const log = dbg.accessLog();
    try std.testing.expectEqual(@as(usize, 3), log.len);
    try std.testing.expect(log[0].is_write and log[1].is_write and log[1].address >= 0xfffc);
    try std.testing.expect(log[2].address == 0xc000 and log[2].size == 1 and log[2].is_write and log[2].value == 0x2a and log[2].pc == 0x122);
    try std.testing.expectEqual(@as(u8, 0x2a), dbg.peek(0xc000));
    const returned = try dbg.next(20);
    try std.testing.expect(returned.reason == .step and returned.steps == 1 and returned.pc == 0x103);
    try std.testing.expect(dbg.watch_hit == null);
    // RET then popped two stack bytes, which the access log also records.
    try std.testing.expectEqual(@as(usize, 5), dbg.accessLogCount());
}

test "finish runs an ARM function to its caller with breakpoints and budgets" {
    const rom = [_]u8{
        0x01, 0x00, 0xa0, 0xe3, // 0x08000000: mov r0, #1
        0x05, 0x00, 0x80, 0xe2, // 0x08000004: add r0, r0, #5
        0x1e, 0xff, 0x2f, 0xe1, // 0x08000008: bx r14
        0x03, 0x00, 0xa0, 0xe3, // 0x0800000c: mov r0, #3 (caller)
        0xfe, 0xff, 0xff, 0xea, // 0x08000010: b .
    };
    {
        var rig = try TestRig.init(.gba, &rom);
        defer rig.deinit();
        _ = rig.dbg.writeRegister("lr", 0x0800000c);
        const stop = try rig.dbg.finish(20);
        try std.testing.expect(stop.reason == .finish and stop.steps == 3 and stop.pc == 0x0800000c);
        try std.testing.expect(rig.core.gba.cpu.r[0] == 6);
        try std.testing.expectEqual(@as(u32, 0x03007f00), rig.core.gba.cpu.r[13]);
        try std.testing.expectEqualStrings("mov r0, #3", rig.dbg.trace().instruction.text());
        // The caller's instruction at the return address has not executed.
        const after = try rig.dbg.next(20);
        try std.testing.expect(after.reason == .step and after.steps == 1 and after.pc == 0x08000010);
        try std.testing.expect(rig.core.gba.cpu.r[0] == 3);
    }
    // A breakpoint at the entry PC is ignored until the function loops back.
    {
        var rig = try TestRig.init(.gba, &rom);
        defer rig.deinit();
        _ = rig.dbg.writeRegister("lr", 0x0800000c);
        try rig.dbg.addBreakpoint(0x08000000);
        const stop = try rig.dbg.finish(20);
        try std.testing.expect(stop.reason == .finish and stop.steps == 3 and stop.pc == 0x0800000c);
    }
    {
        var rig = try TestRig.init(.gba, &rom);
        defer rig.deinit();
        _ = rig.dbg.writeRegister("lr", 0x0800000c);
        try rig.dbg.addBreakpoint(0x08000004);
        const stop = try rig.dbg.finish(20);
        try std.testing.expect(stop.reason == .breakpoint and stop.steps == 1 and stop.pc == 0x08000004);
        try std.testing.expect(rig.core.gba.cpu.r[0] == 1);
    }
    {
        var rig = try TestRig.init(.gba, &rom);
        defer rig.deinit();
        _ = rig.dbg.writeRegister("lr", 0x0800000c);
        try rig.dbg.addBreakpoint(0x0800000c);
        const stop = try rig.dbg.finish(20);
        try std.testing.expect(stop.reason == .breakpoint and stop.steps == 3 and stop.pc == 0x0800000c);
        try std.testing.expect(rig.core.gba.cpu.r[0] == 6);
    }
    // Budget exhaustion stops at the next PC with steps counted so far.
    {
        var rig = try TestRig.init(.gba, &rom);
        defer rig.deinit();
        _ = rig.dbg.writeRegister("lr", 0x0800000c);
        const zero = try rig.dbg.finish(0);
        try std.testing.expect(zero.reason == .budget and zero.steps == 0 and zero.pc == 0x08000000);
        const partial = try rig.dbg.finish(2);
        try std.testing.expect(partial.reason == .budget and partial.steps == 2 and partial.pc == 0x08000008);
        try std.testing.expect(rig.core.gba.cpu.r[0] == 6);
        const rest = try rig.dbg.finish(1);
        try std.testing.expect(rest.reason == .finish and rest.steps == 1 and rest.pc == 0x0800000c);
    }
    // Looping back to the entry PC lets its breakpoint fire.
    {
        const loop_rom = [_]u8{
            0x01, 0x00, 0x80, 0xe2, // 0x08000000: add r0, r0, #1
            0x03, 0x00, 0x50, 0xe3, // 0x08000004: cmp r0, #3
            0xfc, 0xff, 0xff, 0xba, // 0x08000008: blt 0x08000000
            0x1e, 0xff, 0x2f, 0xe1, // 0x0800000c: bx r14
            0xfe, 0xff, 0xff, 0xea, // 0x08000010: b .
        };
        var rig = try TestRig.init(.gba, &loop_rom);
        defer rig.deinit();
        _ = rig.dbg.writeRegister("lr", 0x08000010);
        try rig.dbg.addBreakpoint(0x08000000);
        const stop = try rig.dbg.finish(20);
        try std.testing.expect(stop.reason == .breakpoint and stop.steps == 3 and stop.pc == 0x08000000);
        try std.testing.expect(rig.core.gba.cpu.r[0] == 1);
    }
}

test "finish on GBA prefers LR, falls back to the stack and reports missing returns" {
    // The function returns through the stack (ldr pc, [sp], #4), so a missing
    // LR is exercised by the stack-scan fallback just as a real pop/pc would.
    const rom = [_]u8{
        0x01, 0x00, 0xa0, 0xe3, // 0x08000000: mov r0, #1
        0x05, 0x00, 0x80, 0xe2, // 0x08000004: add r0, r0, #5
        0x04, 0xf0, 0x9d, 0xe4, // 0x08000008: ldr pc, [sp], #4
        0x03, 0x00, 0xa0, 0xe3, // 0x0800000c: mov r0, #3
        0xfe, 0xff, 0xff, 0xea, // 0x08000010: b .
    };
    // No LR and a zeroed stack: no plausible return address, nothing executes.
    {
        var rig = try TestRig.init(.gba, &rom);
        defer rig.deinit();
        try std.testing.expectError(error.NoReturnAddress, rig.dbg.finish(20));
        try std.testing.expectEqual(@as(u32, 0x08000000), rig.core.pc());
        try std.testing.expect(rig.dbg.watch_hit == null);
    }
    // LR is not code (0): the stack word at SP is the return address.
    {
        var rig = try TestRig.init(.gba, &rom);
        defer rig.deinit();
        _ = rig.dbg.writeRegister("lr", 0);
        _ = rig.dbg.writeRegister("sp", 0x03007f00);
        testPokeWord(&rig.dbg, 0x03007f00, 0x0800000c);
        const stop = try rig.dbg.finish(20);
        try std.testing.expect(stop.reason == .finish and stop.steps == 3 and stop.pc == 0x0800000c);
        try std.testing.expect(rig.core.gba.cpu.r[0] == 6);
        try std.testing.expectEqual(@as(u32, 0x03007f04), rig.core.gba.cpu.r[13]);
    }
    // A plausible LR wins over a different stack candidate: this variant
    // returns via bx lr, so only the LR target lets finish complete.
    const lr_rom = [_]u8{
        0x01, 0x00, 0xa0, 0xe3, // 0x08000000: mov r0, #1
        0x05, 0x00, 0x80, 0xe2, // 0x08000004: add r0, r0, #5
        0x1e, 0xff, 0x2f, 0xe1, // 0x08000008: bx r14
        0x03, 0x00, 0xa0, 0xe3, // 0x0800000c: mov r0, #3
        0xfe, 0xff, 0xff, 0xea, // 0x08000010: b .
    };
    {
        var rig = try TestRig.init(.gba, &lr_rom);
        defer rig.deinit();
        _ = rig.dbg.writeRegister("lr", 0x0800000c);
        testPokeWord(&rig.dbg, 0x03007f00, 0x08000009); // would target 0x08000008
        const stop = try rig.dbg.finish(20);
        try std.testing.expect(stop.reason == .finish and stop.steps == 3 and stop.pc == 0x0800000c);
    }
    // An LR outside code memory is ignored in favour of the stack.
    {
        var rig = try TestRig.init(.gba, &rom);
        defer rig.deinit();
        _ = rig.dbg.writeRegister("lr", 0x12345678);
        testPokeWord(&rig.dbg, 0x03007f00, 0x0800000d); // Thumb-tagged -> 0x0800000c
        testPokeWord(&rig.dbg, 0x03007f04, 0xdeadbeef);
        const stop = try rig.dbg.finish(20);
        try std.testing.expect(stop.reason == .finish and stop.steps == 3 and stop.pc == 0x0800000c);
    }
}

test "finish arms watchpoints and the access log on GBA" {
    const rom = [_]u8{
        0x2a, 0x00, 0xa0, 0xe3, // 0x08000000: mov r0, #42
        0x02, 0x14, 0xa0, 0xe3, // 0x08000004: mov r1, #0x02000000
        0x00, 0x00, 0x81, 0xe5, // 0x08000008: str r0, [r1]
        0x1e, 0xff, 0x2f, 0xe1, // 0x0800000c: bx r14
        0x03, 0x00, 0xa0, 0xe3, // 0x08000010: mov r0, #3 (return address)
        0xfe, 0xff, 0xff, 0xea, // 0x08000014: b .
    };
    var rig = try TestRig.init(.gba, &rom);
    defer rig.deinit();
    const dbg = &rig.dbg;
    _ = dbg.writeRegister("lr", 0x08000010);
    try dbg.addWatchpointKind(0x02000000, 4, .write);
    dbg.setAccessLogEnabled(true);
    const stop = try dbg.finish(20);
    try std.testing.expect(stop.reason == .watchpoint and stop.steps == 3 and stop.pc == 0x0800000c);
    try std.testing.expectEqual(@as(?u32, 0x02000000), stop.watch);
    try std.testing.expect(stop.watch_kind.? == .write);
    const log = dbg.accessLog();
    try std.testing.expectEqual(@as(usize, 1), log.len);
    try std.testing.expect(log[0].address == 0x02000000 and log[0].size == 4 and log[0].is_write and log[0].value == 42 and log[0].pc == 0x08000008);
    try std.testing.expect(dbg.watch_hit.? == 0x02000000);
    // Second finish: no more writes, returns to the caller, fresh hit state.
    const ret = try dbg.finish(20);
    try std.testing.expect(ret.reason == .finish and ret.steps == 1 and ret.pc == 0x08000010);
    try std.testing.expect(dbg.watch_hit == null);
}

test "finish runs a Thumb function back to its caller" {
    const rom = [_]u8{
        0x01, 0x20, // 0x08000000: movs r0, #1
        0x05, 0x30, // 0x08000002: adds r0, #5
        0x70, 0x47, // 0x08000004: bx r14
        0x03, 0x20, // 0x08000006: movs r0, #3 (caller)
        0xfe, 0xe7, // 0x08000008: b .
        0x00, 0x00,
        0x00, 0x00,
        0x00, 0x00,
    };
    {
        var rig = try TestRig.init(.gba, &rom);
        defer rig.deinit();
        rig.core.gba.cpu.cpsr |= 32;
        _ = rig.dbg.writeRegister("lr", 0x08000007); // Thumb return: bit 0 set.
        const stop = try rig.dbg.finish(20);
        try std.testing.expect(stop.reason == .finish and stop.steps == 3 and stop.pc == 0x08000006);
        try std.testing.expect(rig.core.gba.cpu.r[0] == 6);
        try std.testing.expect(rig.core.gba.cpu.cpsr & 32 != 0);
        try std.testing.expectEqualStrings("movs r0, #3", rig.dbg.trace().instruction.text());
    }
    // LR = 0: the stack supplies the (odd, Thumb-tagged) return address. This
    // function returns with pop {pc}, so the return target is the stack word.
    const stack_rom = [_]u8{
        0x01, 0x20, // 0x08000000: movs r0, #1
        0x05, 0x30, // 0x08000002: adds r0, #5
        0x00, 0xbd, // 0x08000004: pop {pc}
        0x03, 0x20, // 0x08000006: movs r0, #3 (caller)
        0xfe, 0xe7, // 0x08000008: b .
        0x00, 0x00,
        0x00, 0x00,
    };
    {
        var rig = try TestRig.init(.gba, &stack_rom);
        defer rig.deinit();
        rig.core.gba.cpu.cpsr |= 32;
        _ = rig.dbg.writeRegister("lr", 0);
        testPokeWord(&rig.dbg, 0x03007f00, 0x08000007);
        const stop = try rig.dbg.finish(20);
        try std.testing.expect(stop.reason == .finish and stop.steps == 3 and stop.pc == 0x08000006);
        try std.testing.expect(rig.core.gba.cpu.r[0] == 6);
        try std.testing.expectEqual(@as(u32, 0x03007f04), rig.core.gba.cpu.r[13]);
    }
    // Nothing plausible: NoReturnAddress without executing.
    {
        var rig = try TestRig.init(.gba, &rom);
        defer rig.deinit();
        rig.core.gba.cpu.cpsr |= 32;
        try std.testing.expectError(error.NoReturnAddress, rig.dbg.finish(20));
        try std.testing.expectEqual(@as(u32, 0x08000000), rig.core.pc());
    }
}

test "finish runs an SM83 function back to its caller via the stack" {
    var rom: [0x150]u8 = @splat(0);
    @memcpy(rom[0x100..0x109], &[_]u8{ 0x3e, 0x01, 0xcd, 0x20, 0x01, 0x3e, 0x03, 0x18, 0xfe });
    @memcpy(rom[0x120..0x123], &[_]u8{ 0x3e, 0x02, 0xc9 });
    {
        var rig = try TestRig.init(.gb, &rom);
        defer rig.deinit();
        const dbg = &rig.dbg;
        const reached = try dbg.run(2);
        try std.testing.expect(reached.reason == .budget and reached.pc == 0x120);
        try std.testing.expectEqual(@as(u16, 0xfffc), rig.core.gb.cpu.sp);
        const stop = try dbg.finish(20);
        try std.testing.expect(stop.reason == .finish and stop.steps == 2 and stop.pc == 0x105);
        try std.testing.expect(dbg.registers().gb.a == 2);
        try std.testing.expectEqual(@as(u16, 0xfffe), rig.core.gb.cpu.sp);
        try std.testing.expectEqualStrings("ld a, $03", dbg.trace().instruction.text());
        // The caller's instruction at the return address has not run yet.
        const after = try dbg.next(20);
        try std.testing.expect(after.reason == .step and after.steps == 1 and after.pc == 0x107);
        try std.testing.expect(dbg.registers().gb.a == 3);
    }
    // Breakpoint inside the callee and at the return address.
    {
        var rig = try TestRig.init(.gb, &rom);
        defer rig.deinit();
        _ = try rig.dbg.run(2);
        try rig.dbg.addBreakpoint(0x122);
        const stop = try rig.dbg.finish(20);
        try std.testing.expect(stop.reason == .breakpoint and stop.steps == 1 and stop.pc == 0x122);
        try std.testing.expect(rig.core.gb.cpu.a == 2);
    }
    {
        var rig = try TestRig.init(.gb, &rom);
        defer rig.deinit();
        _ = try rig.dbg.run(2);
        try rig.dbg.addBreakpoint(0x105);
        const stop = try rig.dbg.finish(20);
        try std.testing.expect(stop.reason == .breakpoint and stop.steps == 2 and stop.pc == 0x105);
        try std.testing.expect(rig.core.gb.cpu.a == 2);
    }
    // Budget exhaustion inside the callee.
    {
        var rig = try TestRig.init(.gb, &rom);
        defer rig.deinit();
        _ = try rig.dbg.run(2);
        const stop = try rig.dbg.finish(1);
        try std.testing.expect(stop.reason == .budget and stop.steps == 1 and stop.pc == 0x122);
    }
    // No plausible return address: zeroed WRAM stack and an SP outside stack memory.
    {
        var ret_rom: [0x150]u8 = @splat(0);
        ret_rom[0x100] = 0xc9;
        var rig = try TestRig.init(.gb, &ret_rom);
        defer rig.deinit();
        _ = rig.dbg.writeRegister("sp", 0xd000);
        try std.testing.expectError(error.NoReturnAddress, rig.dbg.finish(20));
        try std.testing.expectEqual(@as(u32, 0x100), rig.core.pc());
        _ = rig.dbg.writeRegister("sp", 0x0000);
        try std.testing.expectError(error.NoReturnAddress, rig.dbg.finish(20));
    }
}

test "stackTrace unwinds GBA frames from LR and stack words with symbols" {
    const rom: [0x100]u8 = @splat(0);
    var rig = try TestRig.init(.gba, &rom);
    defer rig.deinit();
    const dbg = &rig.dbg;
    _ = dbg.writeRegister("sp", 0x03007f00);
    _ = dbg.writeRegister("lr", 0x08000105); // Thumb-tagged return -> 0x08000104
    _ = dbg.writeRegister("pc", 0x08000000);
    var entries = [_]@import("symbols.zig").Entry{
        .{ .address = 0x08000000, .size = 0x20, .name = "current_fn" },
        .{ .address = 0x08000104, .size = 0x10, .name = "caller_fn" },
        .{ .address = 0x08000206, .size = 0x10, .name = "grand_fn" },
    };
    var bytes: [0]u8 = .{};
    var symbols: Symbols = .{ .bytes = bytes[0..], .entries = entries[0..] };
    dbg.setSymbols(&symbols);
    testPokeWord(dbg, 0x03007f00, 0x12345678); // data: not a code address, skipped
    testPokeWord(dbg, 0x03007f04, 0x08000207); // Thumb return -> 0x08000206
    testPokeWord(dbg, 0x03007f08, 0x08000300); // ARM return (word aligned)
    testPokeWord(dbg, 0x03007f0c, 0x08000207); // repeat -> scan stops
    dbg.setAccessLogEnabled(true); // stackTrace must not log or step anything
    var frames: [8]Frame = undefined;
    const n = dbg.stackTrace(&frames);
    try std.testing.expectEqual(@as(usize, 4), n);
    try std.testing.expect(frames[0].pc == 0x08000000 and frames[0].sp == 0x03007f00);
    try std.testing.expectEqualStrings("current_fn", frames[0].symbol.?);
    try std.testing.expect(frames[1].pc == 0x08000104 and frames[1].sp == 0x03007f00);
    try std.testing.expectEqualStrings("caller_fn", frames[1].symbol.?);
    try std.testing.expect(frames[2].pc == 0x08000206 and frames[2].sp == 0x03007f08);
    try std.testing.expectEqualStrings("grand_fn", frames[2].symbol.?);
    try std.testing.expect(frames[3].pc == 0x08000300 and frames[3].sp == 0x03007f0c and frames[3].symbol == null);
    try std.testing.expectEqual(@as(usize, 0), dbg.accessLogCount());
    try std.testing.expectEqual(@as(u32, 0x08000000), rig.core.pc());
    // Cap to the caller's buffer.
    var one: [1]Frame = undefined;
    try std.testing.expectEqual(@as(usize, 1), dbg.stackTrace(&one));
    try std.testing.expect(one[0].pc == 0x08000000);
    var two: [2]Frame = undefined;
    try std.testing.expectEqual(@as(usize, 2), dbg.stackTrace(&two));
    try std.testing.expect(two[1].pc == 0x08000104);
    try std.testing.expectEqual(@as(usize, 0), dbg.stackTrace(frames[0..0]));
    // LR = 0 and SP outside stack memory: only the current frame.
    _ = dbg.writeRegister("lr", 0);
    _ = dbg.writeRegister("sp", 0x00000000);
    try std.testing.expectEqual(@as(usize, 1), dbg.stackTrace(&frames));
    try std.testing.expect(frames[0].pc == 0x08000000 and frames[0].sp == 0 and frames[0].symbol != null);
}

test "stackTrace walks SM83 return addresses from the stack" {
    var rom: [0x150]u8 = @splat(0);
    var core = try Core.init(.gb, &rom);
    var dbg = init(&core);
    var entries = [_]@import("symbols.zig").Entry{
        .{ .address = 0x0200, .size = 0x10, .name = "gb_caller" },
    };
    var bytes: [0]u8 = .{};
    var symbols: Symbols = .{ .bytes = bytes[0..], .entries = entries[0..] };
    dbg.setSymbols(&symbols);
    _ = dbg.writeRegister("sp", 0xd000);
    // [SP] = caller, [SP+2] = invalid, [SP+4] = caller's caller, [SP+6] = repeat.
    testPokeWord16(&dbg, 0xd000, 0x0200);
    testPokeWord16(&dbg, 0xd002, 0xffff);
    testPokeWord16(&dbg, 0xd004, 0x0300);
    testPokeWord16(&dbg, 0xd006, 0x0200);
    var frames: [8]Frame = undefined;
    const n = dbg.stackTrace(&frames);
    try std.testing.expectEqual(@as(usize, 3), n);
    try std.testing.expect(frames[0].pc == 0x0100 and frames[0].sp == 0xd000 and frames[0].symbol == null);
    try std.testing.expect(frames[1].pc == 0x0200 and frames[1].sp == 0xd002);
    try std.testing.expectEqualStrings("gb_caller", frames[1].symbol.?);
    try std.testing.expect(frames[2].pc == 0x0300 and frames[2].sp == 0xd006 and frames[2].symbol == null);
    // Cap to out.len.
    var one: [1]Frame = undefined;
    try std.testing.expectEqual(@as(usize, 1), dbg.stackTrace(&one));
    try std.testing.expect(one[0].pc == 0x0100);
    var two: [2]Frame = undefined;
    try std.testing.expectEqual(@as(usize, 2), dbg.stackTrace(&two));
    try std.testing.expect(two[1].pc == 0x0200);
    try std.testing.expectEqual(@as(usize, 0), dbg.stackTrace(frames[0..0]));
    // A repeated candidate ends the scan.
    testPokeWord16(&dbg, 0xd002, 0x0200);
    try std.testing.expectEqual(@as(usize, 2), dbg.stackTrace(&frames));
    // A candidate equal to the current PC is a repeat.
    testPokeWord16(&dbg, 0xd000, 0x0100);
    try std.testing.expectEqual(@as(usize, 1), dbg.stackTrace(&frames));
    // SP outside stack memory: only the current frame.
    _ = dbg.writeRegister("sp", 0x0000);
    try std.testing.expectEqual(@as(usize, 1), dbg.stackTrace(&frames));
    try std.testing.expect(frames[0].pc == 0x0100 and frames[0].sp == 0);
    // Default HRAM stack: a return address at 0xFFFC is found.
    _ = dbg.writeRegister("sp", 0xfffc);
    testPokeWord16(&dbg, 0xfffc, 0x0456);
    try std.testing.expectEqual(@as(usize, 2), dbg.stackTrace(&frames));
    try std.testing.expect(frames[1].pc == 0x0456 and frames[1].sp == 0xfffe);
}
