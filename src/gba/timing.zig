// SPDX-License-Identifier: MPL-2.0
//! GBA bus wait states and CPU pipeline timing. WAITCNT sets Game Pak and SRAM
//! costs; `View` charges fetch/data waits to the CPU, `Batch` serves repeated
//! fetches from live backing memory. Costs are CPU cycles.
const std = @import("std");
const hook = @import("../debugger/hook.zig");
const Timing = @This();

next_fetch: ?u32 = null,
pipeline_active: bool = false,
/// Game Pak prefetch credit in cycles, bounded to eight halfword fetches.
prefetch_credit: u8 = 0,
/// Cycles above 255 that the next `servicePending` call must still charge.
timing_debt: u32 = 0,
/// First-access wait per Game Pak bank WS0, WS1 and WS2, in CPU cycles.
first_wait: [3]u8 = @splat(5),
/// Sequential wait per Game Pak bank, in CPU cycles.
seq_wait: [3]u8 = .{ 3, 5, 9 },
/// SRAM wait selected by WAITCNT bits 0-1.
sram_wait: u8 = 5,
/// EWRAM wait states from the undocumented EXWAITCNT high byte: 16-bit
/// accesses cost `wait + 1` clocks and 32-bit accesses `2 * wait + 2`,
/// including the base clock. The reset default of 2 matches 3 and 6.
ewram_wait: u8 = 2,
prefetch_enabled: bool = false,

/// Transient two-slot instruction pipeline cache. While an instruction runs,
/// the CPU has already latched the next two fetches, so stores to writable code
/// memory can't change opcodes already in flight. The cache is rebuilt from
/// memory after branches, exceptions, and snapshot restores.
pub const FetchPipe = struct {
    /// Opcode that will execute at `addr` on the next step (already latched).
    current: u32 = 0,
    /// Opcode at `addr + width` (already latched two fetches ahead).
    following: u32 = 0,
    addr: u32 = 0,
    width: u32 = 0,
    valid: bool = false,
};

/// Applies a write to WAITCNT: the SRAM and Game Pak 0-2 first and sequential
/// waits plus the prefetch enable, then flushes the pipeline.
pub fn configure(timing: *Timing, control: u16) void {
    const cycles = [_]u8{ 5, 4, 3, 9 };
    timing.sram_wait = cycles[control & 3];
    inline for (0..3) |i| {
        timing.first_wait[i] = cycles[(control >> (2 + i * 3)) & 3];
        timing.seq_wait[i] = if (control & (1 << (4 + i * 3)) != 0) 2 else (1 << (i + 1)) + 1;
    }
    timing.prefetch_enabled = control & 0x4000 != 0;
    timing.flush();
}

// Losing Game Pak continuity does not rewind the CPU pipeline.
fn interruptFetch(timing: *Timing) void {
    timing.next_fetch = null;
    timing.prefetch_credit = 0;
}

/// Drops fetch continuity and the pipeline marker; the next fetch is charged
/// as a non-sequential access.
pub fn flush(timing: *Timing) void {
    timing.interruptFetch();
    timing.pipeline_active = false;
}

/// Restarts the fetch pipeline at `pc` and returns the cycles for its first
/// two fetches, beyond the two single-cycle slots the core already counts.
/// `width` is 2 (Thumb) or 4 (ARM); later fetches run two slots ahead.
/// `reuse_ok` lets a target already covered by the prefetched stream continue
/// sequentially; a branch to the very next instruction does not.
pub fn refill(timing: *Timing, pc: u32, width: u32, reuse_ok: bool) u8 {
    // A branch target still living in the prefetched stream (between the current
    // fetch head and the next address the prefetcher would read) is served along
    // the existing sequential stream, instead of restarting with a non-sequential
    // Game Pak access.
    var reuse = false;
    // Only a target at the buffer head may keep the remaining prefetch credit;
    // targets further inside the window restart the credit stream after their
    // two fetches.
    var keep_credit = false;
    if (reuse_ok and timing.prefetch_enabled and timing.prefetch_credit != 0) {
        if (timing.next_fetch) |next| {
            const region = next >> 25;
            if (region == pc >> 25 and region >= 4 and region <= 6 and next >= pc) {
                const span: u32 = @as(u32, timing.prefetch_credit / timing.seq_wait[region - 4]) * 2;
                if (next - pc <= span) {
                    reuse = true;
                    keep_credit = width == 2 and next == pc;
                }
            }
        }
    }
    if (reuse) {
        // Target and successor are already buffered; consume them from the
        // remaining prefetch credit. A Thumb target exactly at the buffer
        // head leaves the rest for following instructions.
        if (!keep_credit) timing.prefetch_credit = 0;
        timing.next_fetch = pc;
        const first = timing.fetch(pc, width);
        const second = timing.fetch(pc +% width, width);
        timing.pipeline_active = true;
        return first + second - 2;
    }
    // A branch into the in-flight prefetch window (just past the next fetch
    // head) refetches non-sequentially; the abandoned prefetch on the bus adds
    // four clocks.
    var ahead_penalty: u8 = 0;
    if (reuse_ok) {
        if (timing.next_fetch) |next| {
            const region = next >> 25;
            if (region == pc >> 25 and region >= 4 and region <= 6 and pc & 0x1ffff != 0 and pc > next and pc - next == 4) {
                ahead_penalty = 4;
            }
        }
    }
    // Restart the fetch pipeline: the first two fetches are non-sequential and
    // the second already continues the stream, so no prefetch credit applies.
    timing.next_fetch = null;
    timing.prefetch_credit = 0;
    timing.pipeline_active = false;
    const first = timing.cost(pc, width, false);
    const second_addr = pc +% width;
    const second = timing.cost(second_addr, width, second_addr & 0x1ffff != 0);
    timing.next_fetch = second_addr +% width;
    timing.pipeline_active = true;
    return first + second - 2 + ahead_penalty;
}

/// Inline refill selector for the interpreter hot paths. Non-cartridge targets
/// (BIOS, RAM, IO, palette/VRAM/OAM) can never reuse prefetched ROM credit, so
/// their refill is a few field writes; everything else uses the exact path.
pub inline fn refillFast(timing: *Timing, pc: u32, width: u32, reuse_ok: bool, prefetch: bool) u8 {
    if (pc >> 25 < 4) {
        timing.next_fetch = pc +% (2 * width);
        timing.prefetch_credit = 0;
        timing.pipeline_active = true;
        const region = pc >> 24;
        if (region == 2) {
            const wait: u8 = if (width == 4) 2 * timing.ewram_wait + 2 else timing.ewram_wait + 1;
            return 2 * wait - 2;
        }
        if (width == 4 and (region == 5 or region == 6)) return 2;
        return 0;
    }
    if (!prefetch or timing.prefetch_credit == 0) return timing.refillNoPrefetch(pc, width, reuse_ok);
    return timing.refill(pc, width, reuse_ok);
}

/// Refill for configurations with prefetch disabled: no credit or reuse,
/// leaving only the in-flight Game Pak ahead penalty.
pub inline fn refillNoPrefetch(timing: *Timing, pc: u32, width: u32, reuse_ok: bool) u8 {
    var ahead_penalty: u8 = 0;
    if (reuse_ok) {
        if (timing.next_fetch) |next| {
            const region = next >> 25;
            if (region == pc >> 25 and region >= 4 and region <= 6 and pc & 0x1ffff != 0 and
                pc > next and pc - next == 4)
            {
                ahead_penalty = 4;
            }
        }
    }
    timing.next_fetch = null;
    timing.prefetch_credit = 0;
    timing.pipeline_active = false;
    const first = timing.cost(pc, width, false);
    const second_addr = pc +% width;
    const second = timing.cost(second_addr, width, second_addr & 0x1ffff != 0);
    timing.next_fetch = second_addr +% width;
    timing.pipeline_active = true;
    return first + second - 2 + ahead_penalty;
}

/// Cost of the next instruction fetch at `pc` from the current fetch state,
/// without consuming it. An IRQ accepted from running code pays this for the
/// abandoned fetch at its return address before the BIOS vector is fetched.
pub fn nextFetchCost(timing: *const Timing, pc: u32, width: u32) u8 {
    var t = timing.*;
    const ahead = pc +% (2 * width);
    if (t.pipeline_active and t.next_fetch != null and t.next_fetch != ahead) t.flush();
    const fetch_pc = if (t.pipeline_active) ahead else pc;
    if (t.prefetch_credit == 0 and fetch_pc >> 24 == 3) return 1;
    return t.fetch(fetch_pc, width);
}

/// CPU cycles for a `width`-byte access at `addr`: Game Pak banks use first or
/// sequential wait (32-bit pays both); save accesses pay one SRAM wait.
pub inline fn cost(timing: *const Timing, addr: u32, width: u32, sequential: bool) u8 {
    const region = addr >> 24;
    const wide = width == 4;
    return switch (region) {
        2 => if (wide) 2 * timing.ewram_wait + 2 else timing.ewram_wait + 1,
        5, 6 => if (wide) 2 else 1,
        8...13 => blk: {
            const i = (region - 8) / 2;
            const first = if (sequential and addr & 0x1ffff != 0) timing.seq_wait[i] else timing.first_wait[i];
            break :blk if (wide) first + timing.seq_wait[i] else first;
        },
        14, 15 => timing.sram_wait, // Save bus selects a single byte lane.
        else => 1,
    };
}

inline fn fetch(timing: *Timing, pc: u32, width: u32) u8 {
    if (timing.prefetch_credit == 0) {
        const sequential = timing.next_fetch == pc and pc & 0x1ffff != 0;
        const cycles = timing.cost(pc, width, sequential);
        timing.next_fetch = pc +% width;
        return cycles;
    }
    const sequential = timing.next_fetch == pc and pc & 0x1ffff != 0;
    if (!sequential) timing.prefetch_credit = 0;
    const cycles = timing.cost(pc, width, sequential);
    const next = pc +% width;
    timing.next_fetch = next;
    const spent = @min(timing.prefetch_credit, cycles);
    timing.prefetch_credit -= spent;
    if (next >> 25 != pc >> 25) timing.prefetch_credit = 0;
    if (spent == cycles) timing.idle(1);
    return @max(1, cycles - spent);
}

// Credit represents Game Pak cycles spent fetching up to eight halfwords.
inline fn idle(timing: *Timing, cycles: u16) void {
    const addr = timing.next_fetch orelse return;
    if (!timing.prefetch_enabled or addr < 0x08000000 or addr >= 0x0e000000) return;
    const limit = 8 * timing.seq_wait[(addr >> 25) - 4];
    timing.prefetch_credit = @intCast(@min(limit, timing.prefetch_credit + cycles));
}

/// Public wrapper for the cached block executor's prefetch-idle accounting.
pub inline fn prefetchIdle(timing: *Timing, cycles: u16) void {
    timing.idle(cycles);
}

/// A live slice of one backing store that serves instruction fetches without
/// the byte bus. Any IO, save or cartridge access must call `sync` first.
pub const Batch = struct {
    /// First address covered by `bytes`; remapped when an access leaves it.
    base: u32 = 0,
    /// Borrowed EWRAM, IWRAM or ROM bytes; empty when no mapping is active.
    bytes: []const u8 = &.{},
    /// Cycles charged by earlier bus work and not yet ticked.
    pending: u16 = 0,
    /// Set by `sync`; the enclosing run must return to the regular bus.
    barrier: bool = false,

    inline fn map(self: *Batch, bus: anytype, addr: u32) void {
        switch (addr >> 24) {
            2 => {
                self.base = addr & 0xfffc0000;
                self.bytes = &bus.ewram;
            },
            3 => {
                self.base = addr & 0xffff8000;
                self.bytes = &bus.iwram;
            },
            8...13 => {
                self.base = addr & 0xfe000000;
                // GPIO and EEPROM reads can have side effects.
                const limit: usize = if (self.base == 0x0c000000) 0x1000000 else 0x2000000;
                const rom = if (@hasDecl(@TypeOf(bus.*), "activeRom")) bus.activeRom() else bus.rom;
                var end = @min(limit, rom.len);
                // AGB Print overlays the ROM tail once its ring exists; the raw
                // slice must not bypass that view (the block cache is dropped
                // at allocation time, and baseline fetches fall back here too).
                if (@hasDecl(@TypeOf(bus.*), "batchRomLimit")) end = @min(end, bus.batchRomLimit());
                self.bytes = rom[0..end];
                if (self.base == 0x08000000 and bus.hasGpio()) self.bytes = &.{};
            },
            else => self.bytes = &.{},
        }
    }

    inline fn load(self: *Batch, bus: anytype, comptime T: type, addr: u32) ?T {
        const size = @sizeOf(T);
        const a = addr & ~@as(u32, size - 1);
        const offset = a -% self.base;
        if (offset >= self.bytes.len or self.bytes.len - offset < size) {
            self.map(bus, a);
            const mapped = a -% self.base;
            if (mapped >= self.bytes.len or self.bytes.len - mapped < size) return null;
            return std.mem.readInt(T, self.bytes[mapped..][0..size], .little);
        }
        return std.mem.readInt(T, self.bytes[offset..][0..size], .little);
    }

    /// Charges pending cycles through the bus and marks a barrier so the
    /// caller returns to the byte bus for the next access.
    pub inline fn sync(self: *Batch, bus: anytype) void {
        if (self.pending != 0) bus.tick(self.pending);
        self.pending = 0;
        self.barrier = true;
    }
};

/// Unconditional branches and BX/BL invalidate the pipeline even when the
/// target equals the fallthrough instruction. Conditional forms are left to
/// the fallthrough comparison because a not-taken branch keeps the pipeline.
fn isBranch(value: u32, thumb: bool) bool {
    if (thumb) {
        const op = value & 0xffff;
        if ((op & 0xf000) == 0xe000) return true; // B or BLX suffix
        if ((op & 0xf800) == 0xf800) return true; // BL suffix
        if ((op & 0xff87) == 0x4700) return true; // BX/BLX register
        if ((op & 0xff00) == 0xbd00) return true; // POP with PC
        if ((op & 0xfc00) == 0x4400) {
            const kind = (op >> 8) & 3;
            const dest = (op & 7) | ((op >> 4) & 8);
            return dest == 15 and (kind == 0 or kind == 2); // ADD/MOV to PC
        }
        return false;
    }
    return ((value >> 25) & 7) == 5 and (value >> 28) == 0xe or
        (value & 0x0ffffff0) == 0x012fff10 and (value >> 28) == 0xe;
}

/// Timed bus view for the CPU only: charges wait states and pipeline
/// refills, serves IO and open-bus reads, carries cycles above 255 as
/// timing debt. Bus internals, DMA and debugger reads use `*bus` untimed.
pub fn View(comptime Bus: type) type {
    return struct {
        const Self = @This();
        bus: *Bus,
        batch: ?*Batch = null,
        fallthrough: u32 = 0,
        thumb: bool = false,
        swi_return: bool = false,
        data_count: u8 = 0,
        synced: u8 = 0,
        next_data: u32 = 0,
        extra: u32 = 0,
        /// Current instruction fetched from the pipeline cache this step.
        fetched: u32 = 0,
        has_fetched: bool = false,
        branch: bool = false,

        /// Reset per-instruction state. The next fetch overwrites
        /// `fallthrough`, `thumb`, `extra`; `next_data` is valid only after
        /// `data_count` records an earlier access.
        pub inline fn beginInstruction(self: *Self) void {
            // `branch` and `swi_return` are overwritten/handled by the fetch and
            // executeMode paths, so only the data-cycle counters reset here.
            self.data_count = 0;
            self.synced = 0;
        }

        inline fn noteIdleRead(self: *Self, addr: u32) void {
            if (comptime @hasField(@TypeOf(self.bus.*), "idle")) self.bus.idle.noteRead(addr);
        }

        inline fn noteIdleWrite(self: *Self) void {
            if (comptime @hasField(@TypeOf(self.bus.*), "idle")) self.bus.idle.noteWrite();
        }

        /// Sequential ARM fetch from IWRAM via the cached two-slot pipe.
        /// Mirrors the hot path of `beginFetch`/`beginPipe`/timing.fetch:
        /// one direct RAM load, no region/pipeable checks, no timing lookup.
        inline fn fastIwramArm(self: *Self, addr: u32) ?u32 {
            if (addr >> 24 != 3) return null;
            const bus = self.bus;
            const pipe = &bus.fetch_pipe;
            if (!pipe.valid or pipe.addr != addr or pipe.width != 4) return null;
            if (bus.dma.takeover_valid) return null;
            const timing = &bus.timing;
            if (!timing.pipeline_active or timing.prefetch_credit != 0) return null;
            const ahead = addr +% 8;
            if (timing.next_fetch == null or timing.next_fetch.? != ahead) return null;
            const raw_addr = (ahead & ~@as(u32, 3)) & 0x7fff;
            const raw = std.mem.readInt(u32, bus.iwram[raw_addr..][0..4], .little);
            const value = pipe.current;
            pipe.current = pipe.following;
            pipe.following = raw;
            pipe.addr = addr +% 4;
            self.fallthrough = addr +% 4;
            bus.cpu_fallthrough = self.fallthrough;
            self.thumb = false;
            bus.cpu_thumb = false;
            timing.next_fetch = ahead +% 4;
            self.extra = 0;
            self.branch = isBranch(value, false);
            return value;
        }

        /// Sequential ARM fetch from Game Pak ROM served from the live Batch
        /// while the pipeline already tracks `addr + 8`. Mirrors the hot path
        /// of `beginFetch`/`beginPipe`/`timing.fetch` for the non-pipeable ROM
        /// banks: no pipe latches, no region/cost switch, one Batch load.
        inline fn fastRomArm(self: *Self, addr: u32) ?u32 {
            const bus = self.bus;
            const ahead = addr +% 8;
            const region = ahead >> 24;
            if (region < 8 or region > 13 or (ahead & 0x1ffff) == 0) return null;
            const timing = &bus.timing;
            if (!timing.pipeline_active or timing.next_fetch != ahead) return null;
            if (bus.dma.takeover_valid or bus.fetch_pipe.valid) return null;
            const batch = self.batch orelse return null;
            const value = batch.load(bus, u32, addr) orelse return null;
            self.fallthrough = addr +% 4;
            bus.cpu_fallthrough = self.fallthrough;
            self.thumb = false;
            bus.cpu_thumb = false;
            const next = ahead +% 4;
            timing.next_fetch = next;
            // A 32-bit sequential Game Pak fetch pays two sequential waits.
            const fetch_cost: u16 = @as(u16, timing.seq_wait[(region - 8) >> 1]) * 2;
            const credit = timing.prefetch_credit;
            var extra: u16 = fetch_cost - 1;
            if (credit != 0) {
                const spent = @min(@as(u16, credit), fetch_cost);
                timing.prefetch_credit = @intCast(@as(u16, credit) - spent);
                if ((next >> 25) != (ahead >> 25)) timing.prefetch_credit = 0;
                if (spent == fetch_cost) Timing.prefetchIdle(timing, 1);
                extra = @max(@as(u16, 1), fetch_cost - spent) - 1;
            }
            self.extra = extra;
            self.branch = isBranch(value, false);
            return value;
        }

        /// Fetches `T` from `addr` and charges bus cost. A `Batch` mapping
        /// serves most fetches; IO returns the register value (even for
        /// write-only lanes) because DMA needs it.
        pub inline fn fetch(self: *Self, comptime T: type, addr: u32) T {
            if (T == u32 and comptime @hasField(@TypeOf(self.bus.*), "fetch_pipe")) {
                if (self.fastIwramArm(addr)) |value| return value;
                if (self.fastRomArm(addr)) |value| return value;
            }
            self.beginFetch(addr, @sizeOf(T));
            const value: T = if (self.has_fetched)
                (if (T == u16) @truncate(self.fetched) else self.fetched)
            else blk: {
                if (self.batch) |batch| {
                    if (batch.load(self.bus, T, addr)) |v| break :blk v;
                    if (addr >> 24 == 4) batch.sync(self.bus);
                }
                const io = addr >> 24 == 4;
                if (io) {
                    if (T == u16) break :blk self.ioHalf(addr);
                    break :blk self.ioHalf(addr) | (@as(u32, self.ioHalf(addr + 2)) << 16);
                }
                break :blk if (T == u16) self.bus.read16(addr) else self.bus.read32(addr);
            };
            self.branch = isBranch(@intCast(value), T == u16);
            return value;
        }

        inline fn beginFetch(self: *Self, addr: u32, width: u32) void {
            const timing = &self.bus.timing;
            // A DMA takeover window lasts for exactly the next instruction; a
            // later revisit of the same PC must use the normal open-bus path.
            if (self.bus.dma.takeover_valid and addr != self.bus.dma.takeover_pc) {
                self.bus.dma.takeover_valid = false;
            }
            self.fallthrough = addr +% width;
            self.bus.cpu_fallthrough = self.fallthrough;
            self.thumb = width == 2;
            if (comptime @hasField(@TypeOf(self.bus.*), "cpu_thumb")) self.bus.cpu_thumb = width == 2;
            const ahead = addr +% (2 * width);
            if (timing.pipeline_active and timing.next_fetch != null and timing.next_fetch != ahead) timing.flush();
            const fetch_pc = if (timing.pipeline_active) ahead else addr;
            if (timing.prefetch_credit == 0 and fetch_pc >> 24 == 3) {
                // IWRAM fetches always cost one clock and cannot accrue Game Pak credit.
                timing.next_fetch = fetch_pc +% width;
                self.extra = 0;
            } else {
                self.extra = timing.fetch(fetch_pc, width) - 1;
            }
            if (comptime @hasField(@TypeOf(self.bus.*), "fetch_pipe")) self.beginPipe(addr, width) else self.has_fetched = false;
        }

        inline fn pipeable(addr: u32) bool {
            return switch (addr >> 24) {
                2, 3, 5, 6, 7 => true,
                else => false,
            };
        }

        inline fn instruction(self: *Self, addr: u32, width: u32) u32 {
            if (width == 2) return self.ramLoad(u16, addr) orelse self.bus.read16(addr);
            return self.ramLoad(u32, addr) orelse self.bus.read32(addr);
        }

        /// Latches the instruction at `addr` and the next two fetches before
        /// the decoder touches data. Only writable user memory (EWRAM, IWRAM,
        /// palette, VRAM, OAM) is shadowed — ROM can't change, BIOS/IO stay open-bus.
        inline fn beginPipe(self: *Self, addr: u32, width: u32) void {
            const pipe = &self.bus.fetch_pipe;
            self.has_fetched = false;
            if (!pipeable(addr) or !pipeable(addr +% width) or !pipeable(addr +% (2 * width))) {
                pipe.valid = false;
                return;
            }
            var current = pipe.current;
            var next = pipe.following;
            if (!(pipe.valid and pipe.addr == addr and pipe.width == width)) {
                current = self.instruction(addr, width);
                next = self.instruction(addr +% width, width);
            }
            const ahead = self.instruction(addr +% (2 * width), width);
            self.fetched = current;
            self.has_fetched = true;
            pipe.current = next;
            pipe.following = ahead;
            pipe.addr = addr +% width;
            pipe.width = width;
            pipe.valid = true;
        }

        inline fn invalidatePipe(self: *Self) void {
            if (comptime @hasField(@TypeOf(self.bus.*), "fetch_pipe")) self.bus.fetch_pipe.valid = false;
        }

        inline fn access(self: *Self, addr: u32, width: u32, reading: bool) void {
            const timing = &self.bus.timing;
            self.data_count += 1;
            const region = addr >> 24;
            if (region == 2 or region == 3 or (region >= 5 and region <= 7)) {
                const cycles: u8 = switch (region) {
                    2 => if (width == 4) 2 * timing.ewram_wait + 2 else timing.ewram_wait + 1,
                    5, 6 => if (width == 4) 2 else 1,
                    else => 1,
                };
                self.next_data = addr +% width;
                self.extra += cycles - 1;
                if (timing.prefetch_enabled) timing.idle(cycles) else timing.interruptFetch();
                return;
            }
            if (region == 4 or region == 8 or region == 13) {
                if (self.batch) |batch| batch.sync(self.bus);
            }
            const sequential = self.data_count != 1 and self.next_data == addr;
            const cycles = timing.cost(addr, width, sequential);
            self.next_data = addr +% width;
            self.extra += cycles - 1;
            // Timer IO observes time at the data beat, not at instruction decode.
            if (addr >= 0x04000100 and addr < 0x04000110) {
                // Counter reads sample two clocks before completion. Writes commit at the beat.
                const end: u8 = @intCast(self.extra + self.data_count + 1);
                const at = if (reading and addr & 2 == 0) @max(self.synced, end -| 2) else end;
                self.bus.tick(at - self.synced);
                self.synced = at;
            }
            if (region >= 8 and region <= 15) {
                // A Game Pak data request can cancel a partial prefetch except
                // on the final clock of a halfword already on the bus.
                if (timing.prefetch_credit != 0) {
                    const period = timing.seq_wait[(timing.next_fetch.? >> 25) - 4];
                    if (timing.prefetch_credit % period == period - 1) self.extra += 1;
                }
                timing.interruptFetch();
            } else if (timing.prefetch_enabled) {
                timing.idle(cycles);
            } else timing.interruptFetch();
        }

        /// Executes one instruction via the specialized `mode` decoder if non-null,
        /// returning cycles capped at 255 and refilling the pipe after a branch or ISA change.
        pub inline fn executeMode(self: *Self, cpu: anytype, comptime mode: ?bool) !u8 {
            const timing = &self.bus.timing;
            errdefer timing.flush();
            errdefer self.invalidatePipe();
            const base = if (mode) |thumb_mode| try cpu.stepMode(self, thumb_mode) else try cpu.step(self);
            const thumb = cpu.cpsr & 0x20 != 0;
            if (!self.branch and self.fallthrough == cpu.r[15] and self.thumb == thumb) {
                if (self.swi_return) {
                    // HLE BIOS call returns via refill; must refetch, not reuse prefetches.
                    self.invalidatePipe();
                    self.swi_return = false;
                } else {
                    // Internal cycles (multiply, shift, load) break sequential
                    // fetch unless the prefetcher owns the bus.
                    const internal = base -| (self.data_count + 1);
                    if (internal != 0) {
                        if (timing.prefetch_enabled) timing.idle(internal) else timing.interruptFetch();
                    }
                }
            } else {
                const same_isa_fallthrough = self.branch and self.thumb == thumb and self.fallthrough == cpu.r[15];
                self.extra += timing.refill(cpu.r[15], if (thumb) 2 else 4, !same_isa_fallthrough);
                self.invalidatePipe();
                self.swi_return = false;
            }
            // Slow block transfers and BIOS calls can blow the step budget.
            const total = self.extra + base;
            timing.timing_debt = total -| 255;
            return @intCast(@min(total, 255));
        }

        /// True when firmware is installed; the ARM core then vectors into the
        /// real BIOS instead of the HLE `swi` path.
        pub fn nativeBios(self: *Self) bool {
            return self.bus.firmware != null;
        }

        /// Runs an HLE SWI and charges for it: service-byte read, `bios.service`
        /// body, return-address refill. `regs` is r0-r3 in/out; returns capped cycles.
        pub fn swi(self: *Self, id: u8, regs: *[4]u32) !u8 {
            self.noteIdleWrite();
            if (self.batch) |batch| batch.sync(self.bus);
            const timing = &self.bus.timing;
            const resume_pc = self.fallthrough;
            const width: u32 = if (self.thumb) 2 else 4;
            // BIOS reads the service byte at LR-2, then restores PC. HLE counts
            // base clocks only, no bus waits.
            self.extra += timing.cost(resume_pc -% 2, 1, false) - 1;
            const total = try self.bus.swi(id, regs);
            self.extra += @import("bios.zig").dispatchCycles(id);
            self.extra += timing.refill(resume_pc, width, false);
            self.swi_return = true;
            self.extra += total -| 255;
            return @intCast(@min(total, 255));
        }

        /// CPU-aware HLE SWI entry. SoftReset switches CPU banks and jumps to a
        /// ROM/EWRAM entry point instead of returning, so no return refill is charged.
        pub fn swiWithCpu(self: *Self, cpu: anytype, id: u8) !u8 {
            self.noteIdleWrite();
            if (id != 0x00) return self.swi(id, cpu.r[0..4]);
            if (self.batch) |batch| batch.sync(self.bus);
            const total = try self.bus.swiWithCpu(cpu, id);
            self.swi_return = false;
            self.extra += total -| 255;
            return @intCast(@min(total, 255));
        }

        // Reconstruct the fetch-stage value for an undriven data read only.
        fn openBus(self: *Self) u32 {
            // A transfer scheduled during the previous instruction leaves its
            // data on the bus for the immediately following one.
            const dma = &self.bus.dma;
            if (dma.takeover_valid) {
                const width: u32 = if (self.thumb) 2 else 4;
                if (self.fallthrough -% width == dma.takeover_pc) return dma.bus_value;
            }
            const next = self.fallthrough;
            if (next >> 24 == 4 or next >= 0x0d000000) return 0;
            if (!self.thumb) return self.bus.read32(next +% 4);
            const ahead: u32 = self.bus.read16(next +% 2);
            return switch (next >> 24) {
                0, 7 => (ahead << 16) | self.bus.read16(next),
                3 => if (next & 2 == 0) (ahead << 16) | self.bus.read16(next) else ahead | (@as(u32, self.bus.read16(next)) << 16),
                else => ahead * 0x10001,
            };
        }

        /// Current prefetch-stage value on the bus. The ARM7TDMI CP14 debug
        /// comms channel returns this from MRC with no other side effects.
        pub fn openBusValue(self: *Self) u32 {
            return self.openBus();
        }

        // DMA and the renderer still need the internal write-only register values.
        pub fn ioHalf(self: *Self, address: u32) u16 {
            const offset = address & 0x00fffffe;
            return switch (offset) {
                // Sound1-4 and SOUNDCNT_L read back zero while the master
                // SOUNDCNT_X enable is clear.
                0x60...0x80 => if (self.bus.read8(0x04000084) & 0x80 != 0) self.bus.read16(address) else 0,
                0x00...0x0e, 0x48, 0x4a, 0x50, 0x52, 0x82...0x8a, 0x90...0x9e, 0x100...0x10e, 0x120...0x12a, 0x130...0x134, 0x140, 0x150...0x158, 0x200...0x204, 0x208, 0x300, 0x800, 0x802 => self.bus.read16(address),
                0xb8, 0xc4, 0xd0, 0xdc, 0x136, 0x142, 0x15a, 0x206, 0x20a, 0x302 => 0,
                0xba, 0xc6, 0xd2 => self.bus.read16(address) & 0xf7e0,
                0xde => self.bus.read16(address) & 0xffe0,
                0xfff780 => self.bus.read16(address),
                else => @truncate(self.openBus() >> @as(u5, if (address & 2 == 0) 0 else 16)),
            };
        }

        fn protectedRead(self: *Self, comptime T: type, addr: u32) ?T {
            // First access is instruction fetch, not a CPU data read.
            if (self.data_count == 0) return null;
            const word = if (addr < 0x4000) blk: {
                const pc = self.fallthrough -% @as(u32, if (self.thumb) 2 else 4);
                if (pc < 0x4000) return null;
                break :blk self.bus.bios_prefetch;
            } else self.openBus();
            // Pick the aligned lane; ARM rotates unaligned loads itself.
            const lane = addr & (4 - @sizeOf(T));
            return @truncate(word >> @as(u5, @intCast(lane * 8)));
        }

        /// Direct EWRAM/IWRAM load/store fast paths. These RAM regions have no
        /// device side effects; billing/timing still goes through `access`.
        inline fn ramLoad(self: *Self, comptime T: type, addr: u32) ?T {
            if (comptime @hasField(@TypeOf(self.bus.*), "iwram")) {
                const a = addr & ~@as(u32, @sizeOf(T) - 1);
                const data: *const [@sizeOf(T)]u8 = switch (a >> 24) {
                    2 => self.bus.ewram[a & 0x3ffff ..][0..@sizeOf(T)],
                    3 => self.bus.iwram[a & 0x7fff ..][0..@sizeOf(T)],
                    else => return null,
                };
                return std.mem.readInt(T, data, .little);
            }
            return null;
        }

        /// Billing-included RAM fast paths: avoid the generic access switch and
        /// second region check for the dominant EWRAM/IWRAM data traffic.
        inline fn fastRamRead(self: *Self, comptime T: type, addr: u32) ?T {
            if (comptime @hasField(@TypeOf(self.bus.*), "iwram")) {
                const region = addr >> 24;
                if (region != 2 and region != 3) return null;
                const timing = &self.bus.timing;
                self.data_count += 1;
                self.next_data = addr +% @sizeOf(T);
                if (region == 2) {
                    const wait = timing.ewram_wait;
                    const cycles: u8 = if (@sizeOf(T) == 4) 2 * wait + 2 else wait + 1;
                    self.extra += cycles - 1;
                    if (timing.prefetch_enabled) timing.idle(cycles) else timing.interruptFetch();
                } else {
                    if (timing.prefetch_enabled) timing.idle(1) else timing.interruptFetch();
                }
                const a = addr & ~@as(u32, @sizeOf(T) - 1);
                const data: *const [@sizeOf(T)]u8 = if (region == 2)
                    self.bus.ewram[a & 0x3ffff ..][0..@sizeOf(T)]
                else
                    self.bus.iwram[a & 0x7fff ..][0..@sizeOf(T)];
                return std.mem.readInt(T, data, .little);
            }
            return null;
        }

        inline fn fastRamWrite(self: *Self, comptime T: type, addr: u32, value: T) bool {
            if (comptime @hasField(@TypeOf(self.bus.*), "iwram")) {
                const region = addr >> 24;
                if (region != 2 and region != 3) return false;
                const timing = &self.bus.timing;
                self.data_count += 1;
                self.next_data = addr +% @sizeOf(T);
                if (region == 2) {
                    const wait = timing.ewram_wait;
                    const cycles: u8 = if (@sizeOf(T) == 4) 2 * wait + 2 else wait + 1;
                    self.extra += cycles - 1;
                    if (timing.prefetch_enabled) timing.idle(cycles) else timing.interruptFetch();
                } else {
                    if (timing.prefetch_enabled) timing.idle(1) else timing.interruptFetch();
                }
                const a = addr & ~@as(u32, @sizeOf(T) - 1);
                if (@hasDecl(@TypeOf(self.bus.*), "noteCodeWrite")) self.bus.noteCodeWrite(a, @sizeOf(T));
                const data: *[@sizeOf(T)]u8 = if (region == 2)
                    self.bus.ewram[a & 0x3ffff ..][0..@sizeOf(T)]
                else
                    self.bus.iwram[a & 0x7fff ..][0..@sizeOf(T)];
                std.mem.writeInt(T, data, value, .little);
                return true;
            }
            return false;
        }

        /// Read one byte through the timed bus and charge the access. A BIOS
        /// read below 0x4000 returns the protected fetch value, not firmware.
        pub fn read8(self: *Self, addr: u32) u8 {
            self.noteIdleRead(addr);
            if (self.fastRamRead(u8, addr)) |v| {
                hook.note(self.bus, addr, 1, false, v);
                return v;
            }
            self.access(addr, 1, true);
            const value: u8 = blk: {
                if (addr < 0x02000000 or addr >= 0x10000000) {
                    if (self.protectedRead(u8, addr)) |v| break :blk v;
                }
                if (addr >> 24 == 4) break :blk @truncate(self.ioHalf(addr & ~@as(u32, 1)) >> @as(u4, if (addr & 1 == 0) 0 else 8));
                break :blk self.bus.read8(addr);
            };
            hook.note(self.bus, addr, 1, false, value);
            return value;
        }

        /// Writes one byte through the timed bus and charges the access.
        pub fn write8(self: *Self, addr: u32, value: u8) void {
            self.noteIdleWrite();
            if (self.fastRamWrite(u8, addr, value)) {
                hook.note(self.bus, addr, 1, true, value);
                return;
            }
            self.access(addr, 1, false);
            self.bus.dma.cpu_write = true;
            self.beginBiosWrite();
            self.bus.write8(addr, value);
            self.endBiosWrite();
            self.bus.dma.cpu_write = false;
            hook.note(self.bus, addr, 1, true, value);
        }

        /// Reads one halfword through the timed bus and charges the access.
        pub inline fn read16(self: *Self, addr: u32) u16 {
            self.noteIdleRead(addr);
            if (self.fastRamRead(u16, addr)) |v| {
                hook.note(self.bus, addr, 2, false, v);
                return v;
            }
            self.access(addr, 2, true);
            const value: u16 = blk: {
                if (addr < 0x02000000 or addr >= 0x10000000) {
                    if (self.protectedRead(u16, addr)) |v| break :blk v;
                }
                if (addr >> 24 == 4) break :blk self.ioHalf(addr & ~@as(u32, 1));
                break :blk self.bus.read16(addr);
            };
            hook.note(self.bus, addr, 2, false, value);
            return value;
        }

        /// Writes one halfword through the timed bus and charges the access.
        pub inline fn write16(self: *Self, addr: u32, value: u16) void {
            self.noteIdleWrite();
            if (self.fastRamWrite(u16, addr, value)) {
                hook.note(self.bus, addr, 2, true, value);
                return;
            }
            self.access(addr, 2, false);
            self.bus.dma.cpu_write = true;
            self.beginBiosWrite();
            self.bus.write16(addr, value);
            self.endBiosWrite();
            self.bus.dma.cpu_write = false;
            hook.note(self.bus, addr, 2, true, value);
        }

        /// Reads one word through the timed bus and charges the access.
        pub inline fn read32(self: *Self, addr: u32) u32 {
            self.noteIdleRead(addr);
            if (self.fastRamRead(u32, addr)) |v| {
                hook.note(self.bus, addr, 4, false, v);
                return v;
            }
            self.access(addr, 4, true);
            const value: u32 = blk: {
                if (addr < 0x02000000 or addr >= 0x10000000) {
                    if (self.protectedRead(u32, addr)) |v| break :blk v;
                }
                if (addr >> 24 == 4) {
                    const a = addr & ~@as(u32, 3);
                    break :blk self.ioHalf(a) | (@as(u32, self.ioHalf(a + 2)) << 16);
                }
                break :blk self.bus.read32(addr);
            };
            hook.note(self.bus, addr, 4, false, value);
            return value;
        }

        /// Write one word through the timed bus and charge the access.
        pub inline fn write32(self: *Self, addr: u32, value: u32) void {
            self.noteIdleWrite();
            if (self.fastRamWrite(u32, addr, value)) {
                hook.note(self.bus, addr, 4, true, value);
                return;
            }
            self.access(addr, 4, false);
            self.bus.dma.cpu_write = true;
            self.beginBiosWrite();
            self.bus.write32(addr, value);
            self.endBiosWrite();
            self.bus.dma.cpu_write = false;
            hook.note(self.bus, addr, 4, true, value);
        }

        /// Tag CPU stores with the writing instruction's region. BIOS-only regs
        /// (POSTFLG/HALTCNT) use this, not the post-store fetch, so an instruction
        /// at ROM's end can't borrow BIOS region from a following SWI/vector.
        inline fn beginBiosWrite(self: *Self) void {
            if (comptime @hasField(@TypeOf(self.bus.*), "cpu_bios_write")) {
                const width: u32 = if (self.thumb) 2 else 4;
                self.bus.cpu_bios_write = self.fallthrough -% width < 0x4000;
            }
        }

        /// Host, DMA and peripheral stores leave the flag clear.
        inline fn endBiosWrite(self: *Self) void {
            if (comptime @hasField(@TypeOf(self.bus.*), "cpu_bios_write")) self.bus.cpu_bios_write = false;
        }
    };
}

const DmaStub = struct {
    takeover_valid: bool = false,
    takeover_pc: u32 = 0,
    bus_value: u32 = 0,
};

const TestBus = struct {
    timing: Timing = .{},
    cpu_fallthrough: u32 = 0,
    dma: DmaStub = .{},

    fn tick(_: *@This(), _: u16) void {}

    fn swi(_: *@This(), _: u8, _: *[4]u32) !u32 {
        return 3;
    }
};

test "HLE SWI reads the service byte and resumes with a refilled ROM pipeline" {
    for ([_]u32{ 2, 4 }) |width| {
        var bus: TestBus = .{};
        var view: View(TestBus) = .{ .bus = &bus };
        const pc = 0x08000000;
        view.beginFetch(pc, width);
        const before = view.extra;
        var regs: [4]u32 = @splat(0);
        _ = try view.swi(6, &regs);
        const waits: u32 = if (width == 2) 10 else 16;
        try std.testing.expectEqual(waits + @import("bios.zig").dispatchCycles(6), view.extra - before);
        try std.testing.expectEqual(pc + 3 * width, bus.timing.next_fetch.?);
        try std.testing.expect(bus.timing.pipeline_active);
    }
}

test "internal cycles break ROM continuity only without prefetch" {
    const Cpu = struct {
        r: [16]u32 = @splat(0x08000000),
        cpsr: u32 = 0,

        fn step(cpu: *@This(), view: *View(TestBus)) !u8 {
            view.beginFetch(cpu.r[15], 4);
            cpu.r[15] += 4;
            return 3;
        }
    };
    for ([_]u16{ 0, 0x4000 }) |control| {
        var bus: TestBus = .{};
        bus.timing.configure(control);
        var cpu: Cpu = .{};
        _ = bus.timing.refill(cpu.r[15], 4, false);
        var view: View(TestBus) = .{ .bus = &bus };
        try std.testing.expectEqual(8, try view.executeMode(&cpu, null));
        const expected: u8 = if (control == 0) 8 else 4;
        try std.testing.expectEqual(expected, bus.timing.fetch(0x0800000c, 4));
    }
}

test "ROM data waits only for the final prefetch clock during a block transfer" {
    for (1..5) |beats| {
        var bus: TestBus = .{};
        bus.timing.configure(0x4000);
        var view: View(TestBus) = .{ .bus = &bus };
        view.beginFetch(0x08001000, 2);
        for (0..beats) |i| view.access(0x08000000 - @as(u32, @intCast((beats - i) * 4)), 4, true);
        const before = view.extra;
        view.access(0x08000000, 4, true);
        try std.testing.expectEqual(@as(u32, if (beats == 2) 8 else 7), view.extra - before);
        try std.testing.expectEqual(0, bus.timing.prefetch_credit);
        try std.testing.expectEqual(5, bus.timing.fetch(0x08001002, 2));
    }
}

test "data access breaks sequential fetch without rewinding the pipeline" {
    for ([_]u32{ 2, 4 }) |width| {
        var timing: Timing = .{};
        const start = 0x08020000 - 4 * width;
        _ = timing.refill(start, width, false);
        timing.interruptFetch();
        try std.testing.expect(timing.pipeline_active and timing.next_fetch == null);
        const first = timing.cost(0x08020000, width, false);
        try std.testing.expectEqual(first, timing.fetch(start + 2 * width, width));
        try std.testing.expectEqual(timing.cost(start, width, true), timing.fetch(start + 3 * width, width));
        try std.testing.expectEqual(first, timing.fetch(0x08020000, width));
    }
}

test "WAITCNT banks, SRAM and 128 KiB boundary" {
    var timing: Timing = .{};
    const eq = std.testing.expectEqual;
    try eq(8, timing.fetch(0x08000000, 4));
    try eq(6, timing.fetch(0x08000004, 4));
    try eq(10, timing.cost(0x0a000000, 4, false));
    try eq(14, timing.cost(0x0c000000, 4, false));
    try eq(5, timing.cost(0x08020000, 2, true));
    timing.configure(0x7ff);
    try eq(9, timing.cost(0x0e000000, 1, false));
    for ([_]u32{ 0x08000000, 0x0a000000, 0x0c000000 }) |addr| {
        try eq(11, timing.cost(addr, 4, false));
        try eq(4, timing.cost(addr + 4, 4, true));
    }
}

test "prefetch credit is bounded and flushed on discontinuities" {
    var timing: Timing = .{};
    timing.configure(0x4000);
    _ = timing.fetch(0x08000000, 2);
    timing.idle(100);
    try std.testing.expectEqual(24, timing.prefetch_credit);
    for (1..9) |i| try std.testing.expectEqual(1, timing.fetch(0x08000000 + @as(u32, @intCast(2 * i)), 2));
    try std.testing.expectEqual(1, timing.fetch(0x08000012, 2));
    try std.testing.expectEqual(1, timing.fetch(0x08000014, 2));
    try std.testing.expectEqual(1, timing.fetch(0x08000016, 2));
    try std.testing.expectEqual(1, timing.fetch(0x08000018, 2));
    try std.testing.expectEqual(3, timing.fetch(0x0800001a, 2));
    timing.idle(9);
    try std.testing.expectEqual(5, timing.fetch(0x08001000, 2));
    timing.idle(9);
    timing.configure(0);
    try std.testing.expectEqual(5, timing.fetch(0x08001002, 2));
}

test "branch into the prefetched stream continues sequentially" {
    var timing: Timing = .{};
    timing.configure(0x4014);
    timing.pipeline_active = true;
    timing.next_fetch = 0x08000174;
    timing.prefetch_credit = 12;
    // 0x08000170 lies two words behind the prefetch head, inside the buffered window.
    try std.testing.expectEqual(@as(u8, 6), timing.refill(0x08000170, 4, true));
    try std.testing.expectEqual(@as(u32, 0x08000178), timing.next_fetch.?);
    try std.testing.expectEqual(@as(u8, 0), timing.prefetch_credit);
    // Without buffered coverage the same branch restarts non-sequentially: 6 + 4 - 2 = 8.
    timing.pipeline_active = true;
    timing.next_fetch = 0x08000180;
    timing.prefetch_credit = 0;
    try std.testing.expectEqual(@as(u8, 8), timing.refill(0x08000190, 4, true));
}

test "branch into the in-flight prefetch window pays the abandoned fetch" {
    var timing: Timing = .{};
    timing.configure(0x4014);
    timing.pipeline_active = true;
    timing.next_fetch = 0x080001a0;
    timing.prefetch_credit = 0;
    // Thumb target two halfwords past the fetch head: 4 + 2 - 2 + 4.
    try std.testing.expectEqual(@as(u8, 8), timing.refill(0x080001a4, 2, true));
    // Across the 128 KiB boundary the prefetcher stops instead: no penalty.
    timing.pipeline_active = true;
    timing.next_fetch = 0x0801fffe;
    timing.prefetch_credit = 8;
    try std.testing.expectEqual(@as(u8, 4), timing.refill(0x08020000, 2, true));
}

test "branch to the next instruction refetches non-sequentially" {
    var timing: Timing = .{};
    timing.configure(0x4014);
    timing.pipeline_active = true;
    timing.next_fetch = 0x0800015a;
    timing.prefetch_credit = 12;
    // The prefetched stream covers 0x08000154, but an unconditional branch to
    // the fallthrough instruction still restarts the fetch: 4 + 2 - 2 = 4.
    try std.testing.expectEqual(@as(u8, 4), timing.refill(0x08000154, 2, false));
}

test "unconditional branch encodings invalidate the pipeline at fallthrough" {
    const eq = std.testing.expectEqual;
    try eq(true, isBranch(0xe7ff, true)); // Thumb b
    try eq(true, isBranch(0x4778, true)); // Thumb bx r15
    try eq(true, isBranch(0xf800, true)); // Thumb BL suffix
    try eq(true, isBranch(0xe800, true)); // Thumb BLX suffix
    try eq(true, isBranch(0xbd00, true)); // Thumb pop {pc}
    try eq(true, isBranch(0x4687, true)); // Thumb mov pc, r0
    try eq(true, isBranch(0x4487, true)); // Thumb add pc, r0
    try eq(false, isBranch(0x4587, true)); // Thumb cmp does not write pc
    try eq(false, isBranch(0x1c00, true)); // Thumb mov r0,r0
    try eq(false, isBranch(0xd120, true)); // Thumb bne
    try eq(true, isBranch(0xea000001, false)); // ARM b
    try eq(true, isBranch(0xe12fff12, false)); // ARM bx r2
    try eq(false, isBranch(0x1a000001, false)); // ARM bne
    try eq(false, isBranch(0xe1a00000, false)); // ARM mov r0,r0
}
