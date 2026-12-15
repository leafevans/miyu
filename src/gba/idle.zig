// SPDX-License-Identifier: MPL-2.0
//! GBA idle-loop optimization: detect register-stable polling loops or use a
//! configured address, then halt the CPU until an interrupt instead of running
//! the loop body each cycle. This is host timing policy, not guest state, so
//! snapshots don't serialize it.
const std = @import("std");

pub const Idle = struct {
    /// Sentinel for "no explicit loop address" (spans 32-bit PC space).
    pub const none: u32 = 0xffffffff;
    /// Host/config-supplied address; `none` enables automatic detection.
    override_addr: u32 = none,
    /// Address currently treated as idle (explicit or detected); `none` = not armed.
    loop_addr: u32 = none,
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
    /// A failed probe isn't retried until its target changes.
    failed_addr: u32 = none,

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

    fn probeReset(self: *Idle) void {
        self.probe_active = false;
        self.probe_started = false;
        self.probe_steps = 0;
        self.probe_dirty = false;
    }

    /// A data read during a probe is harmless only from cartridge ROM or
    /// internal/EWRAM. IO, palette, VRAM, OAM, BIOS and save reads have side
    /// effects or change without an interrupt, so they veto the candidate.
    fn allowedProbeRead(addr: u32) bool {
        const region = addr >> 24;
        return region == 2 or region == 3 or (region >= 8 and region <= 13);
    }

    /// Called by the timed CPU view for each data read.
    pub fn noteRead(self: *Idle, addr: u32) void {
        if (!self.probe_active or !self.probe_started) return;
        if (!allowedProbeRead(addr)) self.probe_dirty = true;
    }

    /// Called for each data write and each instruction with hidden side effects
    /// (SWI/HLE service); any of them vetoes the candidate loop.
    pub fn noteWrite(self: *Idle) void {
        if (self.probe_active and self.probe_started) self.probe_dirty = true;
    }

    /// Decides whether to execute the instruction at `pc` or halt instead.
    pub fn before(self: *Idle, pc: u32, regs: *const [16]u32) Action {
        if (self.loop_addr != none) {
            // Both explicit and detected loops use the same two-visit rule:
            // execute one iteration after waking, then halt at the next visit.
            if (pc == self.loop_addr) {
                if (self.halt_pending) {
                    self.halt_pending = false;
                    self.halts +%= 1;
                    return .halt;
                }
                self.halt_pending = true;
            }
            return .execute;
        }
        if (self.override_addr != none) return .execute;

        if (self.probe_active) {
            if (!self.probe_started) {
                if (pc != self.probe_start) {
                    self.failed_addr = self.probe_start;
                    self.probeReset();
                    return .execute;
                }
                self.probe_regs = regs.*;
                self.probe_started = true;
                self.probe_steps = 0;
                self.probe_dirty = false;
                return .execute;
            }
            if (pc == self.probe_start) {
                const same_regs = std.mem.eql(u32, &self.probe_regs, regs);
                if (!self.probe_dirty and self.probe_steps > 0 and same_regs) {
                    self.loop_addr = self.probe_start;
                    self.probeReset();
                    self.halt_pending = false;
                    self.halts +%= 1;
                    return .halt;
                }
                self.failed_addr = self.probe_start;
                self.probeReset();
                return .execute;
            }
            if (self.probe_steps >= max_probe_steps or (pc >> 24) != (self.probe_start >> 24)) {
                self.failed_addr = self.probe_start;
                self.probeReset();
            }
        }
        return .execute;
    }

    /// Called after an instruction at `pc` advanced the CPU to `next_pc`.
    /// A backward branch opens a probe at its target; any unexpected branch
    /// inside a probe aborts it.
    pub fn after(self: *Idle, pc: u32, next_pc: u32) void {
        if (self.probe_active) {
            if (!self.probe_started) return;
            self.probe_steps +|= 1;
            if (next_pc == self.probe_start) return;
            const sequential = next_pc == pc +% 2 or next_pc == pc +% 4;
            if (!sequential) {
                self.failed_addr = self.probe_start;
                self.probeReset();
            }
            return;
        }
        if (self.override_addr != none or self.loop_addr != none) return;
        if (next_pc > pc) return;
        if (next_pc == self.failed_addr) return;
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

    // An IO read (even without a register change) vetoes the candidate.
    idle.afterReset();
    idle.after(0x08000006, loop);
    _ = idle.before(loop, &regs);
    idle.noteRead(0x04000006);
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
