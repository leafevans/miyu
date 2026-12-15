// SPDX-License-Identifier: MPL-2.0
//! GBA idle-loop optimization: detect register-stable polling loops or use a
//! configured address, then halt the CPU until an interrupt or a relevant event
//! instead of running the loop body each cycle. This is host timing policy, not
//! guest state, so snapshots don't serialize it.
const std = @import("std");

pub const Idle = struct {
    /// Sentinel for "no explicit loop address" (spans 32-bit PC space).
    pub const none: u32 = 0xffffffff;
    /// Maximum auto-detected loops remembered at once (for example an outer
    /// VBlank wait and an inner scanline wait in the same polling routine).
    pub const max_loops = 4;

    /// Host/config-supplied address; `none` enables automatic detection.
    override_addr: u32 = none,
    /// Primary idle address (explicit or first detected); `none` = not armed.
    loop_addr: u32 = none,
    /// Additional auto-detected loops in the same code region.
    extra_loops: [max_loops - 1]u32 = @splat(none),
    extra_vcount: [max_loops - 1]bool = @splat(false),
    extra_keypad: [max_loops - 1]bool = @splat(false),
    extra_count: u8 = 0,
    /// One matching visit runs normally; the next halts.
    halt_pending: bool = false,
    /// Diagnostic halt-decision count (not snapshot state).
    halts: u64 = 0,

    // Auto-detection: observe one iteration from a backward branch target.
    // A clean iteration (general regs unchanged, no side-effect accesses) arms the loop.
    probe_active: bool = false,
    probe_started: bool = false,
    probe_start: u32 = 0,
    probe_steps: u16 = 0,
    probe_dirty: bool = false,
    probe_regs: [16]u32 = @splat(0),
    /// Latest failed probe target (visible to diagnostics/tests) plus a small
    /// cache so hot ordinary loops are not re-probed every time another loop
    /// runs between iterations.
    failed_addr: u32 = none,
    failed_addrs: [16]u32 = @splat(none),
    failed_count: u32 = 0,
    /// Volatile IO registers read by the current probe / the armed loops.
    /// VCOUNT polling wakes at each scanline boundary; KEYINPUT polling wakes
    /// when the host changes keys. All other IO reads still veto detection.
    probe_vcount: bool = false,
    probe_keypad: bool = false,
    poll_vcount: bool = false,
    poll_keypad: bool = false,
    /// True while the CPU is halted specifically because idle-loop detection
    /// (not a guest HALT) parked it. Volatile-poll wakes clear this.
    waiting: bool = false,
    /// A volatile read can differ across a probe iteration (scanline/key edge);
    /// allow a couple of retries, then remember the target as failed.
    probe_retries: u8 = 0,
    retry_addr: u32 = none,

    const max_probe_steps: u16 = 64;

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
        if (self.failed_count == 0) return false;
        const count: usize = @min(self.failed_count, self.failed_addrs.len);
        for (self.failed_addrs[0..count]) |entry| {
            if (entry == addr) return true;
        }
        return false;
    }

    fn markFailed(self: *Idle, addr: u32) void {
        if (!self.isFailed(addr)) {
            if (self.failed_count < self.failed_addrs.len) {
                self.failed_addrs[self.failed_count] = addr;
            } else {
                self.failed_addrs[self.failed_count % self.failed_addrs.len] = addr;
            }
            self.failed_count +%= 1;
        }
        self.failed_addr = addr;
    }

    fn probeReset(self: *Idle) void {
        self.probe_active = false;
        self.probe_started = false;
        self.probe_steps = 0;
        self.probe_dirty = false;
        self.probe_vcount = false;
        self.probe_keypad = false;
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

    fn addLoop(self: *Idle, addr: u32, vcount: bool, keypad: bool) bool {
        std.debug.print("ADD {x} v={} k={} count={}\n", .{ addr, vcount, keypad, self.failed_count });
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
        // A polling loop may wait on the scanline counter or the keypad. Both
        // have explicit wake sources; skipping their body is safe only while no
        // other volatile IO or write is part of the loop.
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

    /// Decides whether to execute the instruction at `pc` or halt instead.
    pub fn before(self: *Idle, pc: u32, regs: *const [16]u32) Action {
        if (self.isArmed(pc)) {
            // Both explicit and detected loops use the same two-visit rule:
            // execute one iteration after waking, then halt at the next visit.
            if (self.halt_pending) {
                self.halt_pending = false;
                self.waiting = true;
                self.halts +%= 1;
                return .halt;
            }
            self.halt_pending = true;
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
                    self.probeReset();
                    self.halt_pending = false;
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

    /// True while idle-loop parking is in effect (as opposed to guest HALT).
    pub fn isWaiting(self: *const Idle) bool {
        return self.waiting;
    }

    /// Leaves the idle wait (called by a wake source or on reset/load).
    pub fn wake(self: *Idle) void {
        self.waiting = false;
    }

    /// True when any parked loop polls VCOUNT and should wake at each new line.
    pub fn pollsVcount(self: *const Idle) bool {
        return self.waiting and self.poll_vcount;
    }

    /// True when any parked loop polls KEYINPUT and should wake on key changes.
    pub fn pollsKeypad(self: *const Idle) bool {
        return self.waiting and self.poll_keypad;
    }

    /// Called after an instruction at `pc` moves the CPU to `next_pc`. A
    /// backward branch opens a probe at its target; an unexpected branch inside
    /// a probe aborts it.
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
        if (self.isArmed(next_pc)) return;
        if (self.isFailed(next_pc)) return;
        if (next_pc != self.retry_addr) self.probe_retries = 0;
        self.probe_active = true;
        self.probe_started = false;
        self.probe_start = next_pc;
        self.probe_dirty = false;
        self.probe_steps = 0;
    }
};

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
    // VCOUNT poll: ldreh reads 0x04000006, registers unchanged.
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

    // A second loop in the same polling routine is remembered without
    // replacing the primary loop address.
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
