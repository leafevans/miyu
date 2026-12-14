// SPDX-License-Identifier: MPL-2.0
//! MBC3 real-time clock registers, latch handling and host-clock persistence.
//!
//! The RTC advances one second every 4194304 base-clock cycles while the day
//! counter halt flag (reg 4 bit 6) is clear. A 0-to-1 write to the MBC3 latch
//! register snapshots the five registers; writing 0 releases the snapshot so
//! reads return the live values again. HuC3/TAMA5 clocks live in the cartridge
//! `clock_mapper`; this state belongs to MBC3 timer boards.
const std = @import("std");

/// MBC3 RTC state owned by the GB bus.
pub const Rtc = struct {
    /// Live registers: seconds, minutes, hours, days low, day high/flags.
    regs: [5]u8 = @splat(0),
    /// Latched copy of `regs`, valid while `latched` is true.
    snapshot: [5]u8 = @splat(0),
    /// True while `snapshot` holds a value latched by the 0-to-1 latch write.
    latched: bool = false,
    /// Previous MBC3 latch-register value, used to detect the 0-to-1 edge.
    latch_cmd: u8 = 0xff,
    /// Base-clock cycles accumulated toward the next RTC second at 4194304 Hz.
    cycles: u32 = 0,

    // Per-register write masks: 6-bit seconds/minutes, 5-bit hours, 8-bit day
    // low byte and the day-high byte with carry/halt flags.
    const write_masks = [5]u8{ 63, 63, 31, 255, 193 };

    /// Handles an MBC3 latch-register write. A 0-to-1 write latches a snapshot;
    /// writing 0 releases it so later reads return the running RTC again.
    pub fn latchWrite(self: *Rtc, v: u8) void {
        if (v == 0) {
            self.latched = false;
        } else if (v == 1 and self.latch_cmd == 0) {
            self.snapshot = self.regs;
            self.latched = true;
        }
        self.latch_cmd = v;
    }

    /// Writes RTC register `i` (0..4) with the per-register bit mask applied.
    pub fn writeReg(self: *Rtc, i: usize, v: u8) void {
        self.regs[i] = v & write_masks[i];
    }

    /// Reads RTC register `i`, returning the latched snapshot while active.
    pub fn readReg(self: *const Rtc, i: usize) u8 {
        return if (self.latched) self.snapshot[i] else self.regs[i];
    }

    /// Advances the RTC by `cycles` base-clock cycles. Seconds tick at 4194304
    /// Hz unless the day-counter halt flag is set; HuC3/TAMA5 clocks are
    /// advanced through the cartridge clock mapper instead.
    pub fn tick(self: *Rtc, bus: anytype, cycles: u8) void {
        if (bus.mapper == .huc3 or bus.mapper == .tama5) return bus.clock_mapper.tick(cycles);
        if (bus.hasClock() and self.regs[4] & 64 == 0) {
            self.cycles += cycles;
            if (self.cycles >= 4194304) {
                self.cycles -= 4194304;
                self.second();
            }
        }
    }

    /// Advances seconds -> minutes -> hours -> days, toggling the day counter
    /// carry flag and setting the 512-day overflow flag when the counter wraps.
    fn second(self: *Rtc) void {
        for ([_]u8{ 60, 60, 24 }, 0..) |limit, i| {
            self.regs[i] += 1;
            if (self.regs[i] < limit) return;
            self.regs[i] = 0;
        }
        self.regs[3] +%= 1;
        if (self.regs[3] == 0) {
            self.regs[4] ^= 1;
            if (self.regs[4] & 1 == 0) self.regs[4] |= 128;
        }
    }

    /// Serialises the MBC3 clock into caller-owned `out` (20 bytes): "MB1", the
    /// five registers, the sub-second cycle count and the host timestamp `now`.
    pub fn save(self: *const Rtc, out: []u8, now: i64) void {
        @memcpy(out[0..3], "MB1");
        out[3..8].* = self.regs;
        std.mem.writeInt(u32, out[8..12], self.cycles, .little);
        std.mem.writeInt(i64, out[12..20], now, .little);
    }

    /// Restores an MBC3 clock image written by `save` and advances the RTC by
    /// the seconds elapsed between the stored timestamp and `now`. Returns
    /// `error.InvalidClock` for a wrong signature or an out-of-range cycle count.
    pub fn load(self: *Rtc, data: []const u8, now: i64) !void {
        if (data.len != 20) return error.InvalidClock;
        const sub = std.mem.readInt(u32, data[8..12], .little);
        if (!std.mem.eql(u8, data[0..3], "MB1") or sub >= 4194304) return error.InvalidClock;
        self.regs = data[3..8].*;
        self.cycles = sub;
        self.latched = false;
        const saved = std.mem.readInt(i64, data[12..20], .little);
        if (self.regs[4] & 64 != 0 or now <= saved) return;
        const days = @as(u64, self.regs[3]) | (@as(u64, self.regs[4] & 1) << 8);
        const elapsed: u64 = @intCast(now -| saved);
        const total = elapsed + ((days * 24 + self.regs[2]) * 60 + self.regs[1]) * 60 + self.regs[0];
        self.regs[0] = @intCast(total % 60);
        self.regs[1] = @intCast(total / 60 % 60);
        self.regs[2] = @intCast(total / 3600 % 24);
        self.regs[3] = @truncate(total / 86400);
        self.regs[4] = (self.regs[4] & 128) | @as(u8, @intCast(total / 86400 / 256 & 1));
        if (total / 86400 >= 512) self.regs[4] |= 128;
    }
};
