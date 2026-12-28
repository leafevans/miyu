// SPDX-License-Identifier: MPL-2.0
//! MBC3 real-time clock registers, latch handling and host-clock persistence.
//!
//! Seconds tick every 4194304 base-clock cycles while the day-counter halt flag
//! (reg 4 bit 6) is clear. A 0-to-1 write to the MBC3 latch register copies the
//! live counter into the visible RTC registers; reads always return those
//! visible registers, while the live counter keeps ticking until the next
//! latch. Writes update both live and visible registers. An optional host wall
//! clock can replace emulated-cycle ticking and synchronize on latch/write/save
//! so the clock stays correct under pause or fast-forward. HuC3/TAMA5 clocks
//! live in the cartridge `clock_mapper`.
const std = @import("std");

/// Bytes of the MBC3 battery trailer: five u32 LE live registers, five u32 LE
/// latched registers and a u64 LE Unix timestamp.
pub const trailer_size: usize = 48;
/// Alias of `trailer_size` kept for callers/tests that name the save trailer;
/// `Core.saveSize` reaches the same value through `gb.clockSize()`.
pub const save_size: usize = trailer_size;

/// Optional host wall-clock source. `now` returns Unix seconds; `context` is
/// borrowed for the lifetime of the source and never serialized.
pub const HostClock = struct {
    context: ?*anyopaque = null,
    now: *const fn (context: ?*anyopaque) i64,
};

/// MBC3 RTC state owned by the GB bus.
pub const Rtc = struct {
    /// Live registers: seconds, minutes, hours, days low, day high/flags.
    regs: [5]u8 = @splat(0),
    /// Latched copy of `regs`, valid while `latched` is true.
    snapshot: [5]u8 = @splat(0),
    /// True while `snapshot` holds a value latched by the 0-to-1 latch write.
    latched: bool = false,
    /// Last MBC3 latch-register value (retained in the snapshot layout).
    latch_cmd: u8 = 0xff,
    /// Base-clock cycles accumulated toward the next RTC second at 4194304 Hz.
    cycles: u32 = 0,
    /// Optional host wall-clock source. While set, emulated cycles don't advance
    /// the clock; latching, register writes and saves add elapsed host seconds
    /// instead. Host-local: never serialized.
    host_clock: ?HostClock = null,
    /// Host Unix seconds at the last synchronization. Host-local.
    host_last: i64 = 0,

    // Per-register write masks: 6-bit seconds/minutes, 5-bit hours, 8-bit day
    // low byte and the day-high byte with carry/halt flags.
    const write_masks = [5]u8{ 63, 63, 31, 255, 193 };

    /// MBC3 latch state machine: writing 1 while unlatched copies the live
    /// counter into the visible registers; writing 0 re-arms the next latch
    /// without changing the visible registers. Other/repeated writes are
    /// ignored, so the first 1 after reset latches without a prior 0.
    pub fn latchWrite(self: *Rtc, v: u8) void {
        if (self.latched and v == 0) {
            self.latched = false;
        } else if (!self.latched and v == 1) {
            self.syncHost();
            self.snapshot = self.regs;
            self.latched = true;
        }
        self.latch_cmd = v;
    }

    /// Writes RTC register `i` (0..4) with the per-register bit mask applied to
    /// both the live counter and the visible registers. Running host time is
    /// synchronized first so writes operate on the current calendar.
    pub fn writeReg(self: *Rtc, i: usize, v: u8) void {
        self.syncHost();
        const masked = v & write_masks[i];
        self.regs[i] = masked;
        self.snapshot[i] = masked;
    }

    /// Reads RTC register `i`; MBC3 exposes the visible register file, which
    /// changes only on a latch or a register write, not as the live counter
    /// ticks past it.
    pub fn readReg(self: *const Rtc, i: usize) u8 {
        return self.snapshot[i];
    }

    /// Enables, replaces or clears (`null`) the host wall-clock source. Replacing
    /// a source first folds elapsed host time into the live counter; the new
    /// source becomes the baseline for later latches. Host-local.
    pub fn setHostClock(self: *Rtc, clock: ?HostClock) void {
        if (self.host_clock != null) self.syncHost();
        self.host_clock = clock;
        if (clock) |host| self.host_last = host.now(host.context) else self.host_last = 0;
    }

    fn syncHost(self: *Rtc) void {
        const host = self.host_clock orelse return;
        self.syncHostAt(host.now(host.context));
    }

    fn syncHostAt(self: *Rtc, now: i64) void {
        if (now > self.host_last) {
            const elapsed: u64 = @intCast(now - self.host_last);
            if (self.regs[4] & 64 == 0) self.advanceBy(elapsed);
        }
        self.host_last = now;
    }

    /// Advances the RTC by `cycles` base-clock cycles. Seconds tick at 4194304
    /// Hz unless the day-counter halt flag is set; HuC3/TAMA5 clocks are
    /// advanced through the cartridge clock mapper instead.
    pub fn tick(self: *Rtc, bus: anytype, cycles: u8) void {
        // HuC3/TAMA5 keep their own cartridge clock; route that cold path out
        // of line so the per-tick frame stays small for the common MBC3 case.
        if (bus.mapper == .huc3 or bus.mapper == .tama5) {
            @branchHint(.unlikely);
            return tickCartClock(bus, cycles);
        }
        // Host mode samples wall time on latch/write/save instead.
        if (self.host_clock != null) {
            @branchHint(.unlikely);
            return;
        }
        if (self.regs[4] & 64 == 0 and bus.hasClock()) {
            self.cycles += cycles;
            if (self.cycles >= 4194304) {
                self.cycles -= 4194304;
                self.second();
            }
        }
    }

    /// Advances the HuC3/TAMA5 cartridge clock mapper; kept out of line because
    /// its state machine is only reachable for those two mappers.
    noinline fn tickCartClock(bus: anytype, cycles: u8) void {
        bus.clock_mapper.tick(cycles);
    }

    /// Advances seconds -> minutes -> hours -> days, toggling the day counter
    /// carry flag and setting the 512-day overflow flag when the counter wraps.
    fn second(self: *Rtc) void {
        // Guest register writes mask seconds/minutes to 6 bits and hours to 5,
        // so values like 63/31 are legal and wrap through zero with a carry.
        // Only a stored 255 would overflow the u8 increment below (e.g. corrupt
        // snapshot state); advanceBy rebuilds those fields from wide arithmetic.
        if (self.regs[0] == 255 or self.regs[1] == 255 or self.regs[2] == 255) {
            self.advanceBy(1);
            return;
        }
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

    /// Serialises MBC3 clock into caller-owned `out`, which must hold
    /// `trailer_size` bytes: five u32 LE live registers, five u32 LE visible
    /// registers and a u64 LE Unix timestamp. In host mode the live counter is
    /// first synchronized to `now`.
    pub fn save(self: *Rtc, out: []u8, now: i64) void {
        if (self.host_clock != null) self.syncHostAt(now);
        for (self.regs, 0..) |v, i| putU32(out, i * 4, v);
        for (self.snapshot, 0..) |v, i| putU32(out, 20 + i * 4, v);
        std.mem.writeInt(u64, out[40..48], @intCast(@max(now, 0)), .little);
    }

    /// Restores `trailer_size`-byte trailer and advances RTC by seconds elapsed
    /// since saved timestamp. Returns `error.InvalidClock` for bad length,
    /// out-of-range register field or reserved value.
    pub fn load(self: *Rtc, data: []const u8, now: i64) !void {
        if (data.len != trailer_size) return error.InvalidClock;
        var live: [5]u8 = undefined;
        var latched: [5]u8 = undefined;
        for (0..5) |i| {
            const l = std.mem.readInt(u32, data[i * 4 ..][0..4], .little);
            const s = std.mem.readInt(u32, data[20 + i * 4 ..][0..4], .little);
            if (l > 255 or s > 255) return error.InvalidClock;
            live[i] = @intCast(l);
            latched[i] = @intCast(s);
        }
        if (!valid(live) or !valid(latched)) return error.InvalidClock;
        // Reserved day-high bits not modeled; keep only flags Miyu owns.
        live[4] &= 0xc1;
        latched[4] &= 0xc1;
        const saved = std.mem.readInt(u64, data[40..48], .little);
        self.regs = live;
        self.snapshot = latched;
        self.latched = false;
        self.latch_cmd = 0xff;
        self.cycles = 0;
        if (self.host_clock != null) self.host_last = now;
        if (self.regs[4] & 64 != 0 or now <= 0) return;
        const current: u64 = @intCast(now);
        if (current > saved) self.advanceBy(current - saved);
    }

    // A latched or live register set: seconds/minutes/hours in range.
    fn valid(regs: [5]u8) bool {
        return regs[0] < 60 and regs[1] < 60 and regs[2] < 24;
    }

    // Advances the live registers by `elapsed` seconds, carrying the 9-bit day
    // counter and setting the 512-day overflow flag. Callers only enter while
    // the halt flag (reg 4 bit 6) is clear; the rewrite keeps the overflow flag
    // (bit 7) and rebuilds the day-high carry bit, leaving halt untouched at 0.
    fn advanceBy(self: *Rtc, elapsed: u64) void {
        const days = @as(u64, self.regs[3]) | (@as(u64, self.regs[4] & 1) << 8);
        const total = elapsed + ((days * 24 + self.regs[2]) * 60 + self.regs[1]) * 60 + self.regs[0];
        self.regs[0] = @intCast(total % 60);
        self.regs[1] = @intCast(total / 60 % 60);
        self.regs[2] = @intCast(total / 3600 % 24);
        self.regs[3] = @truncate(total / 86400);
        self.regs[4] = (self.regs[4] & 128) | @as(u8, @intCast(total / 86400 / 256 & 1));
        if (total / 86400 >= 512) self.regs[4] |= 128;
    }
};

fn putU32(out: []u8, offset: usize, value: u32) void {
    std.mem.writeInt(u32, out[offset..][0..4], value, .little);
}

fn trailerBytes(live: [5]u8, latched: [5]u8, unix_time: u64) [trailer_size]u8 {
    var out: [trailer_size]u8 = undefined;
    for (live, 0..) |v, i| putU32(&out, i * 4, v);
    for (latched, 0..) |v, i| putU32(&out, 20 + i * 4, v);
    std.mem.writeInt(u64, out[40..48], unix_time, .little);
    return out;
}

test "MBC3 reads use visible registers, ignore other latch values and relatch after 0" {
    var rtc: Rtc = .{ .regs = .{ 1, 2, 3, 4, 0 }, .snapshot = .{ 0, 0, 0, 0, 0 } };
    // Before the first latch the visible register file is still its reset value.
    try std.testing.expectEqual(@as(u8, 0), rtc.readReg(0));
    // First write of 1 latches even with no preceding 0.
    rtc.latchWrite(1);
    try std.testing.expect(rtc.latched);
    try std.testing.expectEqual([5]u8{ 1, 2, 3, 4, 0 }, rtc.snapshot);
    rtc.regs[0] = 9;
    rtc.latchWrite(2); // ignored while latched: still returns old snapshot
    rtc.latchWrite(1); // repeated 1 ignored
    try std.testing.expectEqual(@as(u8, 1), rtc.readReg(0));
    // Level 0 re-arms the latch but does not expose the live counter.
    rtc.latchWrite(0);
    try std.testing.expect(!rtc.latched);
    try std.testing.expectEqual(@as(u8, 1), rtc.readReg(0));
    rtc.latchWrite(3); // non-1 while released does not latch
    try std.testing.expect(!rtc.latched);
    rtc.regs[1] = 7;
    rtc.latchWrite(1); // relatches the current live values
    try std.testing.expectEqual([5]u8{ 9, 7, 3, 4, 0 }, rtc.snapshot);
    // Register writes update the live counter and the visible registers.
    rtc.writeReg(0, 70);
    try std.testing.expectEqual(@as(u8, 6), rtc.regs[0]);
    try std.testing.expectEqual(@as(u8, 6), rtc.readReg(0));
    try std.testing.expectEqual(@as(u8, 6), rtc.snapshot[0]);
}

test "RTC trailer loads live and latched registers and fast-forwards" {
    var rtc: Rtc = .{};
    // 23:59:59 on day 511, not halted, last latched at Unix 1000.
    var trailer = trailerBytes(.{ 59, 59, 23, 255, 0x01 }, .{ 10, 20, 3, 40, 0x40 }, 1000);
    try rtc.load(&trailer, 1001);
    try std.testing.expectEqual([5]u8{ 0, 0, 0, 0, 0x80 }, rtc.regs);
    try std.testing.expectEqual([5]u8{ 10, 20, 3, 40, 0x40 }, rtc.snapshot);
    try std.testing.expectEqual(@as(u8, 10), rtc.readReg(0));
    try std.testing.expect(!rtc.latched);
    try std.testing.expectEqual(@as(u32, 0), rtc.cycles);
    // A halted trailer is restored as-is even when the host clock is later.
    trailer = trailerBytes(.{ 1, 2, 3, 4, 0x40 }, .{ 5, 6, 7, 8, 0x41 }, 1000);
    try rtc.load(&trailer, 5000);
    try std.testing.expectEqual([5]u8{ 1, 2, 3, 4, 0x40 }, rtc.regs);
    try std.testing.expectEqual([5]u8{ 5, 6, 7, 8, 0x41 }, rtc.snapshot);
    // Timestamps in the future never move the clock backwards.
    trailer = trailerBytes(.{ 10, 20, 3, 40, 0x00 }, .{ 10, 20, 3, 40, 0x00 }, 1000);
    try rtc.load(&trailer, 900);
    try std.testing.expectEqual([5]u8{ 10, 20, 3, 40, 0x00 }, rtc.regs);
    // Registers advance by exactly one day per 86400 seconds.
    try rtc.load(&trailer, 1000 + 86400);
    try std.testing.expectEqual([5]u8{ 10, 20, 3, 41, 0x00 }, rtc.regs);
}

test "RTC trailer rejects malformed fields without touching state" {
    var rtc: Rtc = .{ .regs = .{ 1, 2, 3, 4, 5 }, .snapshot = .{ 6, 7, 8, 9, 10 }, .latched = true, .cycles = 99 };
    const cases = [_][5]u8{
        .{ 60, 0, 0, 0, 0 }, // seconds
        .{ 0, 60, 0, 0, 0 }, // minutes
        .{ 0, 0, 24, 0, 0 }, // hours
    };
    for (cases) |bad_live| {
        const trailer = trailerBytes(bad_live, .{ 0, 0, 0, 0, 0 }, 100);
        try std.testing.expectError(error.InvalidClock, rtc.load(&trailer, 200));
    }
    // Out-of-range 32-bit fields in either half are rejected.
    var trailer = trailerBytes(.{ 0, 0, 0, 0, 0 }, .{ 0, 0, 0, 0, 0 }, 100);
    putU32(&trailer, 12, 256);
    try std.testing.expectError(error.InvalidClock, rtc.load(&trailer, 200));
    trailer = trailerBytes(.{ 0, 0, 0, 0, 0 }, .{ 0, 0, 0, 0, 0 }, 100);
    putU32(&trailer, 28, 0x100);
    try std.testing.expectError(error.InvalidClock, rtc.load(&trailer, 200));
    try std.testing.expectError(error.InvalidClock, rtc.load(trailer[0..47], 200));
    try std.testing.expectEqual([5]u8{ 1, 2, 3, 4, 5 }, rtc.regs);
    try std.testing.expectEqual([5]u8{ 6, 7, 8, 9, 10 }, rtc.snapshot);
    try std.testing.expect(rtc.latched);
    try std.testing.expectEqual(@as(u32, 99), rtc.cycles);
}

test "RTC trailer writes live and visible registers plus timestamp" {
    // While a latch is held the second half stores the snapshot.
    var rtc: Rtc = .{ .regs = .{ 11, 22, 33, 44, 1 }, .snapshot = .{ 1, 2, 3, 4, 0 }, .latched = true, .cycles = 55 };
    var data: [save_size]u8 = undefined;
    rtc.save(&data, 1_700_000_000);
    const expected_latched = trailerBytes(.{ 11, 22, 33, 44, 1 }, .{ 1, 2, 3, 4, 0 }, 1_700_000_000);
    try std.testing.expectEqualSlices(u8, &expected_latched, &data);
    // The second half always stores the visible registers, even after release.
    rtc.latched = false;
    rtc.save(&data, 1_700_000_000);
    const expected_visible = trailerBytes(.{ 11, 22, 33, 44, 1 }, .{ 1, 2, 3, 4, 0 }, 1_700_000_000);
    try std.testing.expectEqualSlices(u8, &expected_visible, &data);
    try std.testing.expectEqual(@as(u8, 1), rtc.readReg(0));
    // Writing and loading round-trips without drift.
    rtc = .{ .regs = .{ 59, 59, 23, 255, 1 }, .cycles = 0 };
    rtc.save(&data, 1_700_000_000);
    try rtc.load(&data, 1_700_000_000);
    try std.testing.expectEqual([5]u8{ 59, 59, 23, 255, 1 }, rtc.regs);
    try rtc.load(&data, 1_700_000_001);
    try std.testing.expectEqual([5]u8{ 0, 0, 0, 0, 0x80 }, rtc.regs);
}

test "MBC3 host clock synchronizes on latch, write, save and load" {
    const Host = struct {
        var now: i64 = 1000;
        fn read(_: ?*anyopaque) i64 {
            return now;
        }
    };
    var rtc: Rtc = .{};
    Host.now = 1000;
    rtc.setHostClock(.{ .now = &Host.read });
    Host.now = 1090;
    rtc.latchWrite(1);
    try std.testing.expectEqual([5]u8{ 30, 1, 0, 0, 0 }, rtc.regs);
    try std.testing.expectEqual([5]u8{ 30, 1, 0, 0, 0 }, rtc.snapshot);
    try std.testing.expectEqual(@as(u8, 30), rtc.readReg(0));
    // Saving at a later time folds elapsed host seconds into the live counter,
    // while the visible registers stay at the last latch.
    Host.now = 1120;
    var data: [save_size]u8 = undefined;
    rtc.save(&data, Host.now);
    try std.testing.expectEqual([5]u8{ 0, 2, 0, 0, 0 }, rtc.regs);
    try std.testing.expectEqual([5]u8{ 30, 1, 0, 0, 0 }, rtc.snapshot);
    // Loading fast-forwards the live counter to the new timestamp and resets the
    // host baseline; the visible trailer half remains readable immediately.
    Host.now = 1180;
    try rtc.load(&data, Host.now);
    try std.testing.expectEqual([5]u8{ 0, 3, 0, 0, 0 }, rtc.regs);
    try std.testing.expectEqual(@as(u8, 30), rtc.readReg(0));
    Host.now = 1240;
    rtc.latchWrite(0);
    rtc.latchWrite(1);
    try std.testing.expectEqual([5]u8{ 0, 4, 0, 0, 0 }, rtc.snapshot);
    // Disabling host mode keeps the current counter and resumes deterministic ticking.
    rtc.setHostClock(null);
    try std.testing.expect(rtc.host_clock == null);
    try std.testing.expectEqual([5]u8{ 0, 4, 0, 0, 0 }, rtc.regs);
}

test "one-second tick normalises out-of-range stored registers without overflow" {
    var rtc: Rtc = .{ .regs = .{ 255, 0, 0, 0, 0 } };
    rtc.second();
    try std.testing.expectEqual([5]u8{ 16, 4, 0, 0, 0 }, rtc.regs);
    // Masked register values (60..63, 24..31) are legal guest state and keep
    // the wrapping carry-to-zero behavior instead of being normalised away.
    rtc = .{ .regs = .{ 63, 63, 31, 0, 0 } };
    rtc.second();
    try std.testing.expectEqual([5]u8{ 0, 0, 0, 1, 0 }, rtc.regs);
    rtc = .{ .regs = .{ 10, 70, 30, 0, 0 } };
    rtc.second();
    try std.testing.expectEqual([5]u8{ 11, 70, 30, 0, 0 }, rtc.regs);
}
