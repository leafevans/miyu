// SPDX-License-Identifier: MPL-2.0
//! GB serial port: SB/SC transfer state, internal clock phase and completion.
//!
//! Writes to SC start or stop an internal-clock transfer. Completion fills SB
//! with the Game Boy Printer byte when printer routing is enabled (or the
//! open-bus value 0xFF otherwise), clears SC bit 7 and raises the serial
//! interrupt (IF bit 3).

/// Serial transfer state owned by the GB bus.
pub const Serial = struct {
    /// Remaining T-cycles of the active serial transfer; zero when idle.
    remaining: u16 = 0,

    /// Handles an SC write: latches the register and arms a transfer when both
    /// the enable bit and the internal-clock bit are set. Internal SCLK runs
    /// continuously, so SC does not reset its phase; the first bit is aligned to
    /// the internal clock edge the write cycle ends on. CGB fast serial
    /// (SC bit 1) uses a 16-T-cycle period instead of 512.
    pub fn write(self: *Serial, bus: anytype, v: u8) void {
        bus.io[2] = v;
        const period: u16 = if (bus.video.cgb and v & 2 != 0) 16 else 512;
        const phase = (bus.timer.divider +% 4) % period;
        self.remaining = if (v & 0x81 == 0x81) 8 * period - phase else 0;
    }

    /// Advances an active transfer by `cycles` CPU T-cycles and completes it
    /// when the counter expires.
    pub fn tick(self: *Serial, bus: anytype, cycles: u8) void {
        if (self.remaining == 0) return;
        self.remaining -|= cycles;
        if (self.remaining == 0) {
            bus.io[1] = if (bus.printer.enabled) bus.printer.transfer(bus.io[1]) else 255;
            bus.io[2] &= 0x7f;
            bus.io[15] |= 8;
        }
    }
};
