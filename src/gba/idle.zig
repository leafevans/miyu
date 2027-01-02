// SPDX-License-Identifier: MPL-2.0
//! GBA idle-loop optimization: detect register-stable polling loops or use a
//! configured address, then halt the CPU until an interrupt or relevant event
//! instead of running the loop body each cycle. Host timing policy: snapshots
//! keep only the armed loops and park wake subset (`Wake`); the configured
//! override, probe state, failure caches and halt counters stay host-local.
const std = @import("std");

pub const Idle = struct {
    /// Sentinel for "no explicit loop addr" (spans 32-bit PC space).
    pub const none: u32 = 0xffffffff;
    /// Sentinel loop address meaning "no idle handling at all": it differs
    /// from `none` so auto-detection stays off, and cannot match a 24-bit PC.
    pub const disabled: u32 = 0xfffffffe;
    /// Max auto-detected loops remembered at once (e.g. an outer
    /// VBlank wait + inner scanline wait in one polling routine).
    pub const max_loops = 4;

    /// Host/config addr; `none` enables auto-detection.
    override_addr: u32 = none,
    /// Primary idle addr (explicit or first detected); `none` = not armed.
    loop_addr: u32 = none,
    /// Extra auto-detected loops in the same code region.
    extra_loops: [max_loops - 1]u32 = @splat(none),
    extra_vcount: [max_loops - 1]bool = @splat(false),
    extra_keypad: [max_loops - 1]bool = @splat(false),
    extra_count: u8 = 0,
    /// One matching visit runs normally; the next halts.
    halt_pending: bool = false,
    /// Diagnostic halt-decision count (not snapshot state).
    halts: u64 = 0,

    // Auto-detect: watch one iteration from a backward branch target. A clean
    // iteration (GP regs unchanged, no side-effect accesses) arms the loop.
    probe_active: bool = false,
    probe_started: bool = false,
    probe_start: u32 = 0,
    probe_steps: u16 = 0,
    probe_dirty: bool = false,
    probe_regs: [16]u32 = @splat(0),
    /// Last failed probe target (diag/tests-visible) plus a small direct-mapped
    /// cache, so hot ordinary loops aren't re-probed when another loop runs
    /// between iterations. O(1) lookup keeps the backward-branch fast path cheap.
    failed_addr: u32 = none,
    failed_slots: [32]u32 = @splat(none),
    failed_count: u32 = 0,
    /// Volatile IO read by the current probe / armed loops. VCOUNT wakes per
    /// scanline; KEYINPUT wakes on host key change. Other IO reads still veto.
    probe_vcount: bool = false,
    probe_keypad: bool = false,
    poll_vcount: bool = false,
    poll_keypad: bool = false,
    /// True while halted by idle-loop detection (not guest HALT).
    /// Volatile-poll wakes clear this.
    waiting: bool = false,
    /// Volatile read may differ across a probe iteration (scanline/key edge);
    /// allow a few retries, then mark the target failed.
    probe_retries: u8 = 0,
    retry_addr: u32 = none,
    /// Logical CPU cycle from the bus before each `before` call. Used only to
    /// measure a polling loop's natural iteration length and phase; 0 for direct
    /// unit-test calls.
    now: u64 = 0,
    /// Logical cycle at which the current natural iteration began.
    entry_cycle: u64 = 0,
    entry_cycle_valid: bool = false,
    /// Measured natural iteration length in CPU cycles (0 = not measured yet).
    poll_period: u16 = 0,
    /// Cycles to wait after the next VCOUNT increment before waking; chosen at
    /// park time so the resumed iteration samples VCOUNT and any timer at the
    /// same phase as an uninterrupted loop.
    poll_delay: u16 = 0,
    /// Cycles remaining of a delayed VCOUNT wake (0 = none scheduled).
    poll_pending: u16 = 0,

    const max_probe_steps: u16 = 64;
    /// Only tight, stable polling loops park on a measured phase; long or
    /// interrupted ones fall back to normal execution.
    const max_park_period: u16 = 512;
    /// Auto-probe is an optional host optimization. If too many backward-branch
    /// candidates fail before the first hit, stop probing until reset/reconfigure
    /// rather than tax code dominated by ordinary loops.
    pub const max_failed_without_hit: u32 = 16;

    /// Installs a configured loop address, or clears it (`null`) to re-enable
    /// auto-detection. Transient detection state is discarded.
    pub fn configure(self: *Idle, address: ?u32) void {
        self.* = .{};
        if (address) |addr| {
            if (addr != none) {
                self.override_addr = addr;
                self.loop_addr = addr;
            }
        }
    }

    /// Clears transient state for Core.reset / snapshot load, keeping any
    /// configured address. Auto-detection starts over.
    pub fn afterReset(self: *Idle) void {
        const override = self.override_addr;
        self.* = .{};
        if (override != none) {
            self.override_addr = override;
            self.loop_addr = override;
        }
    }

    inline fn isFailed(self: *const Idle, addr: u32) bool {
        if (addr == self.failed_addr) return true;
        return self.failed_slots[(addr >> 1) & (self.failed_slots.len - 1)] == addr;
    }

    fn markFailed(self: *Idle, addr: u32) void {
        const slot = (addr >> 1) & (self.failed_slots.len - 1);
        if (self.failed_slots[slot] != addr) self.failed_count +%= 1;
        self.failed_slots[slot] = addr;
        self.failed_addr = addr;
    }

    fn probeReset(self: *Idle) void {
        self.probe_active = false;
        self.probe_started = false;
        self.probe_steps = 0;
        self.probe_dirty = false;
        self.probe_vcount = false;
        self.probe_keypad = false;
        self.entry_cycle_valid = false;
    }

    /// True when `pc` is one of the parked/detected loop entry addresses.
    pub inline fn isArmed(self: *const Idle, pc: u32) bool {
        if (self.loop_addr == none) return false;
        if (pc == self.loop_addr) return true;
        if (self.extra_count == 0) return false;
        for (self.extra_loops[0..@min(self.extra_count, self.extra_loops.len)]) |addr| {
            if (addr == pc) return true;
        }
        return false;
    }

    /// True when auto-probe exhausts its failure budget without an idle-loop hit.
    /// Explicit/armed loops are never quiesced.
    pub fn isQuiesced(self: *const Idle) bool {
        return self.override_addr == none and self.loop_addr == none and self.failed_count >= max_failed_without_hit;
    }

    fn addLoop(self: *Idle, addr: u32, vcount: bool, keypad: bool) bool {
        if (self.isArmed(addr)) {
            self.poll_vcount = self.poll_vcount or vcount;
            self.poll_keypad = self.poll_keypad or keypad;
            return true;
        }
        if (self.loop_addr == none) {
            self.loop_addr = addr;
            self.poll_vcount = vcount;
            self.poll_keypad = keypad;
            return true;
        }
        for (&self.extra_loops, 0..) |*slot, i| {
            if (i >= self.extra_count) {
                slot.* = addr;
                self.extra_count += 1;
                self.extra_vcount[i] = vcount;
                self.extra_keypad[i] = keypad;
                self.poll_vcount = self.poll_vcount or vcount;
                self.poll_keypad = self.poll_keypad or keypad;
                return true;
            }
            if (slot.* == none) {
                slot.* = addr;
                self.extra_vcount[i] = vcount;
                self.extra_keypad[i] = keypad;
                self.poll_vcount = self.poll_vcount or vcount;
                self.poll_keypad = self.poll_keypad or keypad;
                return true;
            }
        }
        return false;
    }

    /// Called by the timed CPU view on each data read.
    pub fn noteRead(self: *Idle, addr: u32) void {
        if (!self.probe_active or !self.probe_started) return;
        const region = addr >> 24;
        if (region == 2 or region == 3 or (region >= 8 and region <= 13)) return;
        // A polling loop may wait on VCOUNT or the keypad. Both have explicit
        // wake sources; skipping the loop body is safe only if no other volatile
        // IO or write is inside it.
        if (addr == 0x04000006 or addr == 0x04000007) {
            self.probe_vcount = true;
            return;
        }
        if (addr == 0x04000130 or addr == 0x04000131) {
            self.probe_keypad = true;
            return;
        }
        self.probe_dirty = true;
    }

    /// Called for each data write and each instruction with hidden side effects
    /// (SWI/HLE service); any of them vetoes the candidate loop.
    pub fn noteWrite(self: *Idle) void {
        if (self.probe_active and self.probe_started) self.probe_dirty = true;
    }

    /// Cheap inline gate for the common non-polling instruction. The full
    /// state machine only runs when a loop is armed or a probe is active.
    pub inline fn beforeFast(self: *Idle, pc: u32, regs: *const [16]u32, now: u64) Action {
        if (self.probe_active) {
            self.now = now;
            return self.before(pc, regs);
        }
        if (self.loop_addr == none) return .execute;
        if (pc == self.loop_addr or self.extra_count != 0) {
            self.now = now;
            return self.before(pc, regs);
        }
        return .execute;
    }

    /// Decides whether to execute the instruction at `pc` or halt instead.
    pub fn before(self: *Idle, pc: u32, regs: *const [16]u32) Action {
        if (self.isArmed(pc)) {
            // Both explicit and detected loops use the same two-visit rule:
            // execute one iteration after waking, then halt at the next visit.
            if (self.halt_pending) {
                self.halt_pending = false;
                if (self.entry_cycle_valid) {
                    // Duration of the iteration that just ran: the natural
                    // period an uninterrupted loop visits this entry with.
                    const measured = self.now -% self.entry_cycle;
                    self.entry_cycle_valid = false;
                    if (measured > max_park_period) return .execute;
                    if (measured != 0) self.poll_period = @intCast(measured);
                }
                self.waiting = true;
                self.halts +%= 1;
                return .halt;
            }
            self.halt_pending = true;
            self.entry_cycle = self.now;
            self.entry_cycle_valid = true;
            return .execute;
        }
        if (self.override_addr != none) return .execute;

        if (self.probe_active) {
            if (!self.probe_started) {
                if (pc != self.probe_start) {
                    self.markFailed(self.probe_start);
                    self.probe_retries = 0;
                    self.retry_addr = none;
                    self.probeReset();
                    return .execute;
                }
                self.probe_regs = regs.*;
                self.probe_started = true;
                self.probe_steps = 0;
                self.probe_dirty = false;
                self.probe_vcount = false;
                self.probe_keypad = false;
                self.entry_cycle = self.now;
                self.entry_cycle_valid = true;
                return .execute;
            }
            if (pc == self.probe_start) {
                const same_regs = std.mem.eql(u32, &self.probe_regs, regs);
                if (!self.probe_dirty and self.probe_steps > 0 and same_regs) {
                    if (!self.addLoop(self.probe_start, self.probe_vcount, self.probe_keypad)) {
                        self.markFailed(self.probe_start);
                        self.probe_retries = 0;
                        self.retry_addr = none;
                        self.probeReset();
                        return .execute;
                    }
                    self.probe_retries = 0;
                    self.retry_addr = none;
                    const measured = self.now -% self.entry_cycle;
                    self.probeReset();
                    self.halt_pending = false;
                    if (measured > max_park_period) return .execute;
                    if (measured != 0) self.poll_period = @intCast(measured);
                    self.waiting = true;
                    self.halts +%= 1;
                    return .halt;
                }
                // A volatile read may see a new value when the probe crosses a
                // scanline or key change; retry a couple of times, then veto.
                var diff_count: usize = 0;
                for (&self.probe_regs, regs) |was, now| {
                    if (was != now) diff_count += 1;
                }
                const volatile_only = !self.probe_dirty and (self.probe_vcount or self.probe_keypad);
                if (volatile_only and diff_count == 1 and self.probe_retries < 2) {
                    self.probe_retries += 1;
                    self.retry_addr = self.probe_start;
                } else {
                    self.markFailed(self.probe_start);
                    self.probe_retries = 0;
                    self.retry_addr = none;
                }
                self.probeReset();
                return .execute;
            }
            if (self.probe_steps >= max_probe_steps or (pc >> 24) != (self.probe_start >> 24)) {
                self.markFailed(self.probe_start);
                self.probe_retries = 0;
                self.retry_addr = none;
                self.probeReset();
            }
        }
        return .execute;
    }

    /// Leaves the idle wait (called by a wake source or on reset/load).
    pub fn wake(self: *Idle) void {
        self.waiting = false;
        self.poll_pending = 0;
        self.poll_delay = 0;
    }

    /// Schedules the VCOUNT wake for a loop parked at scanline position `dot`
    /// (`0..line-1`) on a `line`-cycle scanline. An uninterrupted loop samples
    /// VCOUNT at its natural poll phase after the boundary; waking at the
    /// boundary itself would run the loop body earlier and shift every
    /// subsequent VCOUNT/timer observation, so delay the wake to that phase.
    pub fn park(self: *Idle, dot: u16, line: u16) void {
        self.poll_pending = 0;
        self.poll_delay = 0;
        if (!self.pollsVcount()) return;
        const period = self.poll_period;
        if (period == 0) return;
        const delta: u32 = if (dot == 0) line else line - dot;
        self.poll_delay = @intCast((period - (delta % period)) % period);
    }

    /// True when any parked loop polls VCOUNT and should wake at each new line.
    pub fn pollsVcount(self: *const Idle) bool {
        return self.waiting and self.poll_vcount;
    }

    /// True when any parked loop polls KEYINPUT and should wake on key changes.
    pub fn pollsKeypad(self: *const Idle) bool {
        return self.waiting and self.poll_keypad;
    }

    /// Called after the instruction at `pc` moves CPU to `next_pc`. A backward
    /// branch opens a probe at its target; an unexpected branch within a probe
    /// aborts it.
    /// Skips the probe bookkeeping on ordinary forward execution.
    pub inline fn afterFast(self: *Idle, pc: u32, next_pc: u32) void {
        if (!self.probe_active and self.override_addr == none and next_pc > pc) return;
        self.after(pc, next_pc);
    }

    pub fn after(self: *Idle, pc: u32, next_pc: u32) void {
        if (self.probe_active) {
            if (!self.probe_started) return;
            self.probe_steps +|= 1;
            if (next_pc == self.probe_start) return;
            const sequential = next_pc == pc +% 2 or next_pc == pc +% 4;
            if (!sequential) {
                self.markFailed(self.probe_start);
                self.probe_retries = 0;
                self.retry_addr = none;
                self.probeReset();
            }
            return;
        }
        if (self.override_addr != none) return;
        if (next_pc > pc) return;
        if (self.isQuiesced()) return;
        if (self.isArmed(next_pc)) return;
        if (self.isFailed(next_pc)) return;
        if (next_pc != self.retry_addr) self.probe_retries = 0;
        self.probe_active = true;
        self.probe_started = false;
        self.probe_start = next_pc;
        self.probe_dirty = false;
        self.probe_steps = 0;
    }

    /// Armed loops + park phase that snapshots keep. Transient probing,
    /// failure caches and halt counters stay host-local.
    pub fn wakeState(self: *const Idle) Wake {
        return .{
            .loop_addr = self.loop_addr,
            .extra_loops = self.extra_loops,
            .extra_vcount = self.extra_vcount,
            .extra_keypad = self.extra_keypad,
            .extra_count = self.extra_count,
            .halt_pending = self.halt_pending,
            .poll_vcount = self.poll_vcount,
            .poll_keypad = self.poll_keypad,
            .waiting = self.waiting,
        };
    }

    /// Restores wake state after validation, keeping this core's override
    /// policy and clearing probe/failure history. A configured loop adopts the
    /// snapshot's park phase only if the snapshot parked on that same loop;
    /// otherwise the local config wins.
    pub fn restoreWake(self: *Idle, saved: Wake) void {
        const override = self.override_addr;
        if (override != none and saved.loop_addr != override) {
            self.afterReset();
            return;
        }
        self.* = .{};
        self.override_addr = override;
        self.loop_addr = saved.loop_addr;
        self.extra_loops = saved.extra_loops;
        self.extra_vcount = saved.extra_vcount;
        self.extra_keypad = saved.extra_keypad;
        self.extra_count = saved.extra_count;
        self.halt_pending = saved.halt_pending;
        self.poll_vcount = saved.poll_vcount;
        self.poll_keypad = saved.poll_keypad;
        self.waiting = saved.waiting;
    }
};

/// Wake-relevant idle state kept in snapshots.
pub const Wake = struct {
    loop_addr: u32 = Idle.none,
    extra_loops: [Idle.max_loops - 1]u32 = @splat(Idle.none),
    extra_vcount: [Idle.max_loops - 1]bool = @splat(false),
    extra_keypad: [Idle.max_loops - 1]bool = @splat(false),
    extra_count: u8 = 0,
    halt_pending: bool = false,
    poll_vcount: bool = false,
    poll_keypad: bool = false,
    waiting: bool = false,
};

/// Snapshot wire validation for the idle wake subset: even loop targets,
/// contiguous extra-loop slots, consistent poll flags, parked phase only with
/// an armed loop. Waiting-while-not-halted is rejected by the caller.
pub fn validWake(wake: Wake) bool {
    if (wake.extra_count > Idle.max_loops - 1) return false;
    if (wake.waiting and wake.halt_pending) return false;
    if (wake.loop_addr == Idle.none) {
        if (wake.extra_count != 0 or wake.waiting or wake.halt_pending or wake.poll_vcount or wake.poll_keypad) return false;
        for (wake.extra_loops) |addr| if (addr != Idle.none) return false;
        return true;
    }
    if (wake.loop_addr & 1 != 0) return false;
    var extra_vcount = false;
    var extra_keypad = false;
    for (0..Idle.max_loops - 1) |i| {
        if (i < wake.extra_count) {
            const addr = wake.extra_loops[i];
            if (addr == Idle.none or addr & 1 != 0 or addr == wake.loop_addr) return false;
            for (0..i) |j| if (wake.extra_loops[j] == addr) return false;
            extra_vcount = extra_vcount or wake.extra_vcount[i];
            extra_keypad = extra_keypad or wake.extra_keypad[i];
        } else if (wake.extra_loops[i] != Idle.none or wake.extra_vcount[i] or wake.extra_keypad[i]) {
            return false;
        }
    }
    if (extra_vcount and !wake.poll_vcount) return false;
    if (extra_keypad and !wake.poll_keypad) return false;
    return true;
}

pub const Action = enum { execute, halt };

test "idle probe accepts a stable RAM polling loop and rejects writes" {
    var idle: Idle = .{};
    var regs: [16]u32 = @splat(0);
    const loop: u32 = 0x08000002;
    regs[0] = 0x03000000;
    // First backward branch opens the probe; it starts at the target.
    idle.after(0x08000006, loop);
    try std.testing.expectEqual(Action.execute, idle.before(loop, &regs));
    idle.noteRead(0x03000000);
    idle.after(loop, loop + 2);
    idle.after(loop + 2, loop + 4);
    idle.after(loop + 4, loop);
    try std.testing.expectEqual(Action.halt, idle.before(loop, &regs));
    try std.testing.expectEqual(@as(u32, loop), idle.loop_addr);
    try std.testing.expectEqual(@as(u64, 1), idle.halts);

    // An IO read outside the two polling whitelists vetoes the candidate.
    idle.afterReset();
    idle.after(0x08000006, loop);
    _ = idle.before(loop, &regs);
    idle.noteRead(0x04000100);
    idle.after(loop, loop + 2);
    idle.after(loop + 2, loop);
    try std.testing.expectEqual(Action.execute, idle.before(loop, &regs));
    try std.testing.expectEqual(Idle.none, idle.loop_addr);
    try std.testing.expectEqual(@as(u32, loop), idle.failed_addr);

    // A write also vetoes; the failed target is not probed again.
    idle.afterReset();
    idle.after(0x08000006, loop);
    _ = idle.before(loop, &regs);
    idle.noteWrite();
    idle.after(loop, loop + 2);
    idle.after(loop + 2, loop);
    try std.testing.expectEqual(Action.execute, idle.before(loop, &regs));
    try std.testing.expectEqual(Action.execute, idle.before(loop, &regs));
}

test "idle probe accepts VCOUNT and KEYINPUT polling and exposes wake sources" {
    var idle: Idle = .{};
    var regs: [16]u32 = @splat(0);
    const loop: u32 = 0x0800000c;
    // VCOUNT poll: ldreh reads 0x04000006, regs unchanged.
    idle.after(0x08000012, loop);
    try std.testing.expectEqual(Action.execute, idle.before(loop, &regs));
    idle.noteRead(0x04000006);
    idle.after(loop, loop + 2);
    idle.after(loop + 2, loop);
    try std.testing.expectEqual(Action.halt, idle.before(loop, &regs));
    try std.testing.expectEqual(@as(u32, loop), idle.loop_addr);
    try std.testing.expect(idle.poll_vcount and !idle.poll_keypad);
    try std.testing.expect(idle.pollsVcount() and !idle.pollsKeypad());
    try std.testing.expectEqual(@as(u64, 1), idle.halts);

    // A 2nd loop in the same polling routine is remembered without replacing
    // the primary loop addr.
    const loop2 = loop + 0x10;
    idle.after(0x08000030, loop2);
    _ = idle.before(loop2, &regs);
    idle.noteRead(0x04000006);
    idle.after(loop2, loop2 + 2);
    idle.after(loop2 + 2, loop2);
    try std.testing.expectEqual(Action.halt, idle.before(loop2, &regs));
    try std.testing.expectEqual(@as(u32, loop), idle.loop_addr);
    try std.testing.expect(idle.isArmed(loop) and idle.isArmed(loop2));
    try std.testing.expect(idle.pollsVcount());

    // A scanline wake leaves the parked loop ready to run one iteration.
    idle.wake();
    try std.testing.expect(!idle.pollsVcount());
    try std.testing.expectEqual(Action.execute, idle.before(loop, &regs));
    try std.testing.expectEqual(Action.halt, idle.before(loop, &regs));

    // KEYINPUT poll wakes via setKeys (pollsKeypad), not from a scanline.
    idle.afterReset();
    idle.after(0x08000012, loop);
    _ = idle.before(loop, &regs);
    idle.noteRead(0x04000130);
    idle.after(loop, loop + 2);
    idle.after(loop + 2, loop);
    try std.testing.expectEqual(Action.halt, idle.before(loop, &regs));
    try std.testing.expect(idle.poll_keypad and !idle.poll_vcount);
    try std.testing.expect(idle.pollsKeypad() and !idle.pollsVcount());
    idle.wake();
    try std.testing.expect(!idle.pollsKeypad());
}

test "idle probe does not retry volatile loops forever" {
    var idle: Idle = .{};
    var regs: [16]u32 = @splat(0);
    const loop: u32 = 0x0800000c;
    var attempt: usize = 0;
    while (attempt < 4) : (attempt += 1) {
        idle.after(0x08000012, loop);
        _ = idle.before(loop, &regs);
        idle.noteRead(0x04000006);
        idle.after(loop, loop + 2);
        regs[2] +%= 1; // registers change every iteration: never an idle loop
        idle.after(loop + 2, loop);
        try std.testing.expectEqual(Action.execute, idle.before(loop, &regs));
    }
    try std.testing.expectEqual(@as(u32, loop), idle.failed_addr);
    try std.testing.expectEqual(Idle.none, idle.loop_addr);
}

test "auto-probe quiesces after its failure budget and reset restores it" {
    var idle: Idle = .{};
    var regs: [16]u32 = @splat(0);
    for (0..Idle.max_failed_without_hit) |i| {
        const loop: u32 = 0x08000100 + @as(u32, @intCast(i)) * 0x20;
        idle.after(loop + 6, loop);
        _ = idle.before(loop, &regs);
        idle.noteWrite();
        idle.after(loop, loop + 2);
        idle.after(loop + 2, loop);
        _ = idle.before(loop, &regs);
    }
    try std.testing.expect(idle.isQuiesced());
    // A fresh backward branch no longer opens a probe.
    idle.after(0x08002006, 0x08002000);
    try std.testing.expect(!idle.probe_active);
    // Reset clears the budget and allows detection again.
    idle.afterReset();
    try std.testing.expect(!idle.isQuiesced());
    const loop: u32 = 0x0800000c;
    idle.after(0x08000012, loop);
    _ = idle.before(loop, &regs);
    idle.noteRead(0x03000000);
    idle.after(loop, loop + 2);
    idle.after(loop + 2, loop);
    try std.testing.expectEqual(Action.halt, idle.before(loop, &regs));
    try std.testing.expectEqual(@as(u32, loop), idle.loop_addr);
}

test "idle wake state validation rejects inconsistent park state" {
    const good: Wake = .{
        .loop_addr = 0x0800000c,
        .extra_loops = .{ 0x08000020, Idle.none, Idle.none },
        .extra_vcount = .{ true, false, false },
        .extra_count = 1,
        .poll_vcount = true,
        .waiting = true,
    };
    try std.testing.expect(validWake(good));
    try std.testing.expect(validWake(.{}));
    var bad = good;
    bad.extra_count = 4;
    try std.testing.expect(!validWake(bad));
    bad = good;
    bad.halt_pending = true;
    try std.testing.expect(!validWake(bad));
    bad = good;
    bad.loop_addr = 0x0800000d;
    try std.testing.expect(!validWake(bad));
    bad = good;
    bad.poll_vcount = false;
    try std.testing.expect(!validWake(bad));
    bad = good;
    bad.extra_loops[1] = 0x08000030;
    try std.testing.expect(!validWake(bad));
    bad = good;
    bad.extra_vcount[1] = true;
    try std.testing.expect(!validWake(bad));
    bad = good;
    bad.extra_loops[0] = bad.loop_addr;
    try std.testing.expect(!validWake(bad));
    bad = .{ .waiting = true };
    try std.testing.expect(!validWake(bad));
}

test "idle wake restore keeps local override and restores detected loops" {
    var idle: Idle = .{};
    idle.configure(0x08000008);
    idle.restoreWake(.{ .loop_addr = 0x0800000c, .waiting = true, .poll_vcount = true });
    try std.testing.expectEqual(@as(u32, 0x08000008), idle.override_addr);
    try std.testing.expectEqual(@as(u32, 0x08000008), idle.loop_addr);
    try std.testing.expect(!idle.waiting and !idle.pollsVcount());

    idle.configure(0x08000008);
    idle.restoreWake(.{ .loop_addr = 0x08000008, .waiting = true, .poll_vcount = true });
    try std.testing.expectEqual(@as(u32, 0x08000008), idle.loop_addr);
    try std.testing.expect(idle.waiting and idle.pollsVcount());

    var auto: Idle = .{};
    auto.failed_count = 16;
    auto.restoreWake(.{ .loop_addr = 0x0800000c, .poll_vcount = true, .waiting = true });
    try std.testing.expectEqual(@as(u32, 0x0800000c), auto.loop_addr);
    try std.testing.expect(auto.waiting and auto.pollsVcount());
    try std.testing.expectEqual(@as(u32, 0), auto.failed_count);
}

test "long polling iterations stay unparked" {
    var idle: Idle = .{};
    var regs: [16]u32 = @splat(0);
    const loop: u32 = 0x0800000c;
    idle.loop_addr = loop;
    idle.poll_vcount = true;
    idle.now = 100;
    try std.testing.expectEqual(Action.execute, idle.before(loop, &regs));
    idle.now = 100 + @as(u64, Idle.max_park_period) + 1;
    try std.testing.expectEqual(Action.execute, idle.before(loop, &regs));
    try std.testing.expect(!idle.waiting);
    // A tight iteration still parks as usual.
    idle.now = 1000;
    try std.testing.expectEqual(Action.execute, idle.before(loop, &regs));
    idle.now = 1012;
    try std.testing.expectEqual(Action.halt, idle.before(loop, &regs));
    try std.testing.expect(idle.waiting and idle.poll_period == 12);
}

test "VCOUNT parking resumes at the loop's natural poll phase" {
    var auto: Idle = .{};
    var regs: [16]u32 = @splat(0);
    const loop: u32 = 0x0800000c;
    // Probe one 12-cycle VCOUNT-polling iteration: the bus stamps each loop
    // entry with its logical cycle count in `now`.
    auto.after(loop + 6, loop);
    auto.now = 100;
    try std.testing.expectEqual(Action.execute, auto.before(loop, &regs));
    auto.noteRead(0x04000006);
    auto.after(loop, loop + 2);
    auto.after(loop + 2, loop + 4);
    auto.after(loop + 4, loop);
    auto.now = 112;
    try std.testing.expectEqual(Action.halt, auto.before(loop, &regs));
    try std.testing.expectEqual(@as(u16, 12), auto.poll_period);
    try std.testing.expect(auto.waiting and auto.pollsVcount());

    // Parked at dot 165 of a 1232-cycle line: the boundary is on dot 0 and the
    // uninterrupted loop (dots 165 + 12k) would next sample VCOUNT at dot 1.
    auto.park(165, 1232);
    try std.testing.expectEqual(@as(u16, 1), auto.poll_delay);
    // A park exactly on the boundary resumes four cycles after the next one
    // (1232 mod 12 = 8), and a late-line park needs nine.
    auto.park(0, 1232);
    try std.testing.expectEqual(@as(u16, 4), auto.poll_delay);
    auto.park(1229, 1232);
    try std.testing.expectEqual(@as(u16, 9), auto.poll_delay);

    // Unknown period or a loop that does not poll VCOUNT keeps the raw wake.
    auto.poll_period = 0;
    auto.park(165, 1232);
    try std.testing.expectEqual(@as(u16, 0), auto.poll_delay);
    auto.poll_period = 12;
    auto.poll_vcount = false;
    auto.park(165, 1232);
    try std.testing.expectEqual(@as(u16, 0), auto.poll_delay);

    // Waking cancels any scheduled delayed wake so a later park starts clean.
    auto.poll_vcount = true;
    auto.park(165, 1232);
    auto.poll_pending = 3;
    auto.wake();
    try std.testing.expect(!auto.waiting and auto.poll_delay == 0 and auto.poll_pending == 0);
}
