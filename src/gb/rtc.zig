// SPDX-License-Identifier: MPL-2.0
//! MBC3 real-time clock registers, latch handling and host-clock persistence.
//!
//! The RTC advances one second every 4194304 base-clock cycles while the day
//! counter halt flag (reg 4 bit 6) is clear. A 0-to-1 write to the MBC3 latch
//! register snapshots the five registers; writing 0 releases the snapshot so
//! reads return the live values again. HuC3/TAMA5 clocks live in the cartridge
//! `clock_mapper`; this state belongs to MBC3 timer boards.
const std = @import("std");

/// Bytes of the mGBA-compatible MBC3 battery trailer: five u32 LE live
/// registers, five u32 LE latched registers and a u64 LE Unix timestamp.
pub const mgba_save_size: usize = 48;
/// Bytes of the legacy Miyu MBC3 trailer: "MB1", five registers, the u32
/// sub-second cycle count and an i64 Unix timestamp.
pub const miyu_save_size: usize = 20;
/// Default trailer size written by `save`.
pub const save_size: usize = mgba_save_size;
/// Selects the trailer layout written by `saveFormat`.
pub const SaveFormat = enum { mgba, miyu };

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

    /// Serialises the MBC3 clock into caller-owned `out` using the default
    /// (mGBA-compatible) 48-byte layout.
    pub fn save(self: *const Rtc, out: []u8, now: i64) void {
        self.saveFormat(out, now, .mgba);
    }

    /// Writes the trailer in the selected layout. `.mgba` is 48 bytes: five
    /// u32 LE live registers, five u32 LE latched registers (the snapshot while
    /// a latch is held, otherwise the live registers) and a u64 LE Unix
    /// timestamp. `.miyu` is the legacy 20-byte "MB1" image.
    pub fn saveFormat(self: *const Rtc, out: []u8, now: i64, format: SaveFormat) void {
        switch (format) {
            .mgba => {
                for (self.regs, 0..) |v, i| putU32(out, i * 4, v);
                const latched_regs = if (self.latched) self.snapshot else self.regs;
                for (latched_regs, 0..) |v, i| putU32(out, 20 + i * 4, v);
                std.mem.writeInt(u64, out[40..48], @intCast(@max(now, 0)), .little);
            },
            .miyu => {
                @memcpy(out[0..3], "MB1");
                out[3..8].* = self.regs;
                std.mem.writeInt(u32, out[8..12], self.cycles, .little);
                std.mem.writeInt(i64, out[12..20], now, .little);
            },
        }
    }

    /// Restores a trailer in either layout and advances the RTC by the seconds
    /// elapsed since its saved timestamp. mGBA trailers have no magic and are
    /// recognised by their 48-byte length; the legacy Miyu "MB1" image keeps
    /// its 20-byte length and signature. Returns `error.InvalidClock` for a
    /// bad length, signature, out-of-range register field or cycle count.
    pub fn load(self: *Rtc, data: []const u8, now: i64) !void {
        if (data.len == mgba_save_size) return self.loadMgba(data, now);
        if (data.len == miyu_save_size) return self.loadMiyu(data, now);
        return error.InvalidClock;
    }

    fn loadMiyu(self: *Rtc, data: []const u8, now: i64) !void {
        const sub = std.mem.readInt(u32, data[8..12], .little);
        if (!std.mem.eql(u8, data[0..3], "MB1") or sub >= 4194304) return error.InvalidClock;
        self.regs = data[3..8].*;
        self.cycles = sub;
        self.latched = false;
        const saved = std.mem.readInt(i64, data[12..20], .little);
        if (self.regs[4] & 64 != 0 or now <= saved) return;
        self.advanceBy(@intCast(now -| saved));
    }

    fn loadMgba(self: *Rtc, data: []const u8, now: i64) !void {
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
        // Reserved day-high bits are not modelled; keep only the flags Miyu owns.
        live[4] &= 0xc1;
        latched[4] &= 0xc1;
        const saved = std.mem.readInt(u64, data[40..48], .little);
        self.regs = live;
        self.snapshot = latched;
        self.latched = false;
        self.latch_cmd = 0xff;
        self.cycles = 0;
        if (self.regs[4] & 64 != 0 or now <= 0) return;
        const current: u64 = @intCast(now);
        if (current > saved) self.advanceBy(current - saved);
    }

    // A latched or live mGBA register set: seconds/minutes/hours in range and
    // days/day-high within the 8-bit fields the cartridge registers expose.
    fn valid(regs: [5]u8) bool {
        return regs[0] < 60 and regs[1] < 60 and regs[2] < 24;
    }

    // Advances the live registers by `elapsed` seconds, carrying the 9-bit day
    // counter and setting the 512-day overflow flag; bit 6 (halt) is preserved.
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

test "legacy MB1 trailer round-trips and fast-forwards unless halted" {
    var rtc: Rtc = .{ .regs = .{ 59, 59, 23, 255, 1 }, .cycles = 1234 };
    var data: [miyu_save_size]u8 = undefined;
    rtc.saveFormat(&data, 100, .miyu);
    try std.testing.expectEqualSlices(u8, "MB1", data[0..3]);
    try rtc.load(&data, 101);
    try std.testing.expectEqual([5]u8{ 0, 0, 0, 0, 128 }, rtc.regs);
    try std.testing.expectEqual(@as(u32, 1234), rtc.cycles);
    // Halted clocks keep their registers and sub-second cycles.
    rtc = .{ .regs = .{ 1, 2, 3, 4, 0x40 }, .cycles = 77 };
    rtc.saveFormat(&data, 100, .miyu);
    rtc.regs = @splat(0);
    try rtc.load(&data, 500);
    try std.testing.expectEqual([5]u8{ 1, 2, 3, 4, 0x40 }, rtc.regs);
    try std.testing.expectEqual(@as(u32, 77), rtc.cycles);
    // Bad magic, cycle count and length are rejected before touching registers.
    data[0] = 'X';
    try std.testing.expectError(error.InvalidClock, rtc.load(&data, 500));
    try std.testing.expectEqual([5]u8{ 1, 2, 3, 4, 0x40 }, rtc.regs);
    rtc.saveFormat(&data, 100, .miyu);
    std.mem.writeInt(u32, data[8..12], 4194304, .little);
    try std.testing.expectError(error.InvalidClock, rtc.load(&data, 500));
    try std.testing.expectError(error.InvalidClock, rtc.load(data[0..19], 500));
}

fn mGbaTrailer(live: [5]u8, latched: [5]u8, unix_time: u64) [mgba_save_size]u8 {
    var out: [mgba_save_size]u8 = undefined;
    for (live, 0..) |v, i| putU32(&out, i * 4, v);
    for (latched, 0..) |v, i| putU32(&out, 20 + i * 4, v);
    std.mem.writeInt(u64, out[40..48], unix_time, .little);
    return out;
}

test "mGBA GB trailer loads live and latched registers and fast-forwards" {
    var rtc: Rtc = .{};
    // 23:59:59 on day 511, not halted, last latched at Unix 1000.
    var trailer = mGbaTrailer(.{ 59, 59, 23, 255, 0x01 }, .{ 10, 20, 3, 40, 0x40 }, 1000);
    try rtc.load(&trailer, 1001);
    try std.testing.expectEqual([5]u8{ 0, 0, 0, 0, 0x80 }, rtc.regs);
    try std.testing.expectEqual([5]u8{ 10, 20, 3, 40, 0x40 }, rtc.snapshot);
    try std.testing.expect(!rtc.latched);
    try std.testing.expectEqual(@as(u32, 0), rtc.cycles);
    // A halted trailer is restored as-is even when the host clock is later.
    trailer = mGbaTrailer(.{ 1, 2, 3, 4, 0x40 }, .{ 5, 6, 7, 8, 0x41 }, 1000);
    try rtc.load(&trailer, 5000);
    try std.testing.expectEqual([5]u8{ 1, 2, 3, 4, 0x40 }, rtc.regs);
    try std.testing.expectEqual([5]u8{ 5, 6, 7, 8, 0x41 }, rtc.snapshot);
    // Timestamps in the future never move the clock backwards.
    trailer = mGbaTrailer(.{ 10, 20, 3, 40, 0x00 }, .{ 10, 20, 3, 40, 0x00 }, 1000);
    try rtc.load(&trailer, 900);
    try std.testing.expectEqual([5]u8{ 10, 20, 3, 40, 0x00 }, rtc.regs);
    // Registers advance by exactly one day per 86400 seconds.
    try rtc.load(&trailer, 1000 + 86400);
    try std.testing.expectEqual([5]u8{ 10, 20, 3, 41, 0x00 }, rtc.regs);
}

test "mGBA GB trailer rejects malformed fields without touching state" {
    var rtc: Rtc = .{ .regs = .{ 1, 2, 3, 4, 5 }, .snapshot = .{ 6, 7, 8, 9, 10 }, .latched = true, .cycles = 99 };
    const cases = [_][5]u8{
        .{ 60, 0, 0, 0, 0 }, // seconds
        .{ 0, 60, 0, 0, 0 }, // minutes
        .{ 0, 0, 24, 0, 0 }, // hours
    };
    for (cases) |bad_live| {
        const trailer = mGbaTrailer(bad_live, .{ 0, 0, 0, 0, 0 }, 100);
        try std.testing.expectError(error.InvalidClock, rtc.load(&trailer, 200));
    }
    // Out-of-range 32-bit fields in either half are rejected.
    var trailer = mGbaTrailer(.{ 0, 0, 0, 0, 0 }, .{ 0, 0, 0, 0, 0 }, 100);
    putU32(&trailer, 12, 256);
    try std.testing.expectError(error.InvalidClock, rtc.load(&trailer, 200));
    trailer = mGbaTrailer(.{ 0, 0, 0, 0, 0 }, .{ 0, 0, 0, 0, 0 }, 100);
    putU32(&trailer, 28, 0x100);
    try std.testing.expectError(error.InvalidClock, rtc.load(&trailer, 200));
    try std.testing.expectError(error.InvalidClock, rtc.load(trailer[0..47], 200));
    try std.testing.expectEqual([5]u8{ 1, 2, 3, 4, 5 }, rtc.regs);
    try std.testing.expectEqual([5]u8{ 6, 7, 8, 9, 10 }, rtc.snapshot);
    try std.testing.expect(rtc.latched);
    try std.testing.expectEqual(@as(u32, 99), rtc.cycles);
}

test "mGBA default GB trailer writes live, latched-or-live and timestamp" {
    // While a latch is held the second half stores the snapshot.
    var rtc: Rtc = .{ .regs = .{ 11, 22, 33, 44, 1 }, .snapshot = .{ 1, 2, 3, 4, 0 }, .latched = true, .cycles = 55 };
    var data: [save_size]u8 = undefined;
    rtc.save(&data, 1_700_000_000);
    const expected_latched = mGbaTrailer(.{ 11, 22, 33, 44, 1 }, .{ 1, 2, 3, 4, 0 }, 1_700_000_000);
    try std.testing.expectEqualSlices(u8, &expected_latched, &data);
    // Without a held latch both halves carry the live registers.
    rtc.latched = false;
    rtc.save(&data, 1_700_000_000);
    const expected_live = mGbaTrailer(.{ 11, 22, 33, 44, 1 }, .{ 11, 22, 33, 44, 1 }, 1_700_000_000);
    try std.testing.expectEqualSlices(u8, &expected_live, &data);
    // Default write round-trips through auto-detecting load without drift.
    rtc = .{ .regs = .{ 59, 59, 23, 255, 1 }, .cycles = 0 };
    rtc.save(&data, 1_700_000_000);
    try rtc.load(&data, 1_700_000_000);
    try std.testing.expectEqual([5]u8{ 59, 59, 23, 255, 1 }, rtc.regs);
    try rtc.load(&data, 1_700_000_001);
    try std.testing.expectEqual([5]u8{ 0, 0, 0, 0, 0x80 }, rtc.regs);
}
