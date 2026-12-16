// SPDX-License-Identifier: MPL-2.0
//! GB serial port: bit-level SB/SC transfer, internal-clock phase and completion.
//! Internal clock shifts SB once per serial clock (512 T-cycles normal, 16 T-cycles
//! CGB fast, doubled in CGB double speed). The first shift aligns to the
//! divider-derived clock phase; each shift inserts the incoming MSB (ones when
//! unconnected, printer bits when attached). After 8 shifts SC bit 7 clears and
//! IF bit 3 raises.
//!
//! In a local cable each port points at its peer. The master clocks both shift
//! registers each edge: its SB shifts in the peer MSB, the peer SB shifts in the
//! master MSB. A peer enabling the port (SC bit 7) while the other already clocks
//! aligns to that transfer; the first internal-clock start owns the clock. The
//! peer pointer is host-only and excluded from snapshots.
const GameBoyBus = @import("../gb.zig");

/// Serial transfer state owned by the GB bus.
pub const Serial = struct {
    /// Cable role: master drives the shift clock; slave waits for it.
    pub const Role = enum(u2) { idle, master, slave };

    /// Remaining T-cycles of the active transfer; zero when idle.
    remaining: u16 = 0,
    /// T-cycles until the next shift edge (master only).
    next_bit: u16 = 0,
    /// Current bit period in CPU T-cycles.
    period: u16 = 0,
    /// Shift edges still to occur (master) or clock edges still to receive
    /// (slave).
    bits_left: u8 = 0,
    /// Outgoing bits accumulated MSB-first; kept after completion for host
    /// serial-line inspectors and used for printer replies.
    outgoing: u8 = 0,
    role: Role = .idle,
    /// Host-only cable peer; never serialized.
    peer: ?*GameBoyBus = null,

    fn bitPeriod(bus: anytype, sc: u8) u16 {
        const base: u16 = if (bus.video.cgb and sc & 2 != 0) 16 else 512;
        return base << bus.speed();
    }

    fn resetTransfer(self: *Serial) void {
        self.remaining = 0;
        self.next_bit = 0;
        self.bits_left = 0;
        self.role = .idle;
    }

    /// Reset and preserve the cable peer pointer (used by Core.reset).
    pub fn reset(self: *Serial) void {
        const peer = self.peer;
        self.* = .{};
        self.peer = peer;
    }

    /// Time until the next observable serial event, or 0xffff when idle.
    pub fn nextEvent(self: *const Serial) u16 {
        if (self.role != .master or self.bits_left == 0 or self.next_bit == 0) return 0xffff;
        return self.next_bit;
    }

    /// Align an enabled peer as a slave for the transfer being started or
    /// restarted by this master.
    fn armPeer(self: *Serial) void {
        const peer_bus = self.peer orelse return;
        const peer = &peer_bus.serial;
        if (peer_bus.io[2] & 0x80 == 0) {
            if (peer.role == .master) peer.resetTransfer();
            return;
        }
        peer.role = .slave;
        peer.bits_left = self.bits_left;
        peer.outgoing = 0;
        peer.next_bit = 0;
        peer.remaining = self.remaining;
    }

    fn startMaster(self: *Serial, bus: anytype, sc: u8) void {
        self.period = bitPeriod(bus, sc);
        // Divider runs across transfers: first edge aligns to the current
        // clock phase, later edges use the full period.
        const phase = (bus.timer.divider +% 4) % self.period;
        self.next_bit = if (phase == 0) self.period else self.period - phase;
        self.remaining = 8 * self.period - phase;
        self.bits_left = 8;
        self.outgoing = 0;
        self.role = .master;
        self.armPeer();
    }

    fn joinAsSlave(self: *Serial, master: *Serial) void {
        self.role = .slave;
        self.bits_left = master.bits_left;
        self.outgoing = 0;
        self.next_bit = 0;
        self.remaining = master.remaining;
    }

    fn waitExternal(self: *Serial) void {
        self.role = .slave;
        self.bits_left = 8;
        self.outgoing = 0;
        self.next_bit = 0;
        self.remaining = 0;
    }

    /// Latches SC. Internal-clock start arms/restarts a transfer; external-clock
    /// enable arms the receiver; disabling aborts. If a peer already masters, this
    /// port joins as the clocked slave, so simultaneous starts have one clock owner
    /// (the first writer).
    pub fn write(self: *Serial, bus: anytype, v: u8) void {
        bus.io[2] = v;
        if (self.peer) |peer_bus| {
            const p = &peer_bus.serial;
            if (p.role == .master and p.bits_left != 0 and self.role != .master) {
                if (v & 0x80 != 0) self.joinAsSlave(p) else self.resetTransfer();
                return;
            }
        }
        if (v & 0x81 == 0x81) {
            self.startMaster(bus, v);
        } else if (v & 0x80 != 0) {
            self.waitExternal();
        } else {
            self.resetTransfer();
        }
    }

    fn finishSelf(self: *Serial, bus: anytype) void {
        if (bus.printer.enabled) bus.io[1] = bus.printer.transfer(self.outgoing);
        bus.io[2] &= 0x7f;
        bus.io[15] |= 8;
        self.resetTransfer();
    }

    fn finishPeer(self: *Serial, bus: *GameBoyBus) void {
        if (bus.printer.enabled) bus.io[1] = bus.printer.transfer(self.outgoing);
        bus.io[2] &= 0x7f;
        bus.io[15] |= 8;
        self.resetTransfer();
    }

    /// One serial clock edge: swap outgoing MSBs into both shift registers,
    /// finishing when each side's 8-bit transfer completes.
    fn shiftBit(self: *Serial, bus: anytype) void {
        const send_a: u8 = bus.io[1] & 0x80;
        self.outgoing = (self.outgoing << 1) | @intFromBool(send_a != 0);
        var peer_bus: ?*GameBoyBus = null;
        var peer_active = false;
        if (self.peer) |candidate| {
            const ps = &candidate.serial;
            if (candidate.io[2] & 0x80 != 0) {
                // Enabled peer joins; if misaligned (or trying to master),
                // align it to this clock owner.
                if (ps.role != .slave or ps.bits_left == 0 or ps.bits_left > self.bits_left) {
                    ps.role = .slave;
                    ps.bits_left = self.bits_left;
                    ps.outgoing = 0;
                }
                if (ps.role == .slave) {
                    peer_bus = candidate;
                    peer_active = true;
                }
            } else if (ps.role == .master) {
                ps.resetTransfer();
            }
        }
        const send_b: u8 = if (peer_active) peer_bus.?.io[1] & 0x80 else 0x80;
        bus.io[1] = (bus.io[1] << 1) | @intFromBool(send_b != 0);
        if (peer_active) {
            const ps = &peer_bus.?.serial;
            peer_bus.?.io[1] = (peer_bus.?.io[1] << 1) | @intFromBool(send_a != 0);
            ps.outgoing = (ps.outgoing << 1) | @intFromBool(send_a != 0);
            ps.bits_left -= 1;
            self.bits_left -= 1;
            if (ps.bits_left == 0) ps.finishPeer(peer_bus.?);
        } else {
            self.bits_left -= 1;
        }
        if (self.bits_left == 0) {
            self.finishSelf(bus);
        } else {
            self.next_bit = self.period;
            if (peer_active) peer_bus.?.serial.remaining = self.remaining;
        }
    }

    /// Advances a master transfer by `cycles` T-cycles. Slaves are driven by
    /// their master's shift edges, so their own tick is a no-op. The bus splits
    /// ticks at `nextEvent` to land edges exactly.
    pub fn tick(self: *Serial, bus: anytype, cycles: u8) void {
        if (self.role != .master or self.bits_left == 0) return;
        var left: u16 = cycles;
        while (left != 0 and self.role == .master and self.bits_left != 0) {
            if (left < self.next_bit) {
                self.next_bit -= @intCast(left);
                self.remaining -= @intCast(left);
                return;
            }
            left -= self.next_bit;
            self.remaining -= self.next_bit;
            self.next_bit = 0;
            self.shiftBit(bus);
        }
    }
};
