// SPDX-License-Identifier: MPL-2.0
//! GBA SIIRTC_V real-time clock on the cartridge GPIO registers at
//! 0x080000C4, 0x080000C6 and 0x080000C8: the bit-serial command protocol,
//! seven date-time fields and the battery-backed save trailer. Detection
//! relies on the "SIIRTC_V" library string, so cartridges without it never see
//! a clock.
const std = @import("std");
const Self = @This();

// GPIO data pins.
const data_reg = 0x080000c4;
// Pin direction: 1 selects an output.
const dir_reg = 0x080000c6;
// Bit 0 enables register readback.
const ctrl_reg = 0x080000c8;
// CPU cycles per second at 16.777216 MHz.
const hz = 1 << 24;

/// Bytes of the battery-save trailer: magic, status, seven date fields, the
/// sub-second fraction and the Unix timestamp. The host owns the buffer.
pub const save_size: usize = 24;

/// Set when the ROM contains the SIIRTC_V marker.
enabled: bool = false,
/// Control register bit 0; register reads fail while clear.
readable: bool = false,
/// Pin direction latch; a set bit drives that pin.
direction: u8 = 0,
/// Driven levels: bit 0 SCK, bit 1 data, bit 2 CS.
pins: u8 = 0,
/// Clock data output on bit 1, high when nothing drives it.
sio: u8 = 2,
/// Protocol phase: `.input` while the GBA clocks data in, `.output` while the
/// clock returns data.
phase: enum { command, input, output, done } = .command,
/// Command byte or latched reply.
buffer: [7]u8 = @splat(0),
/// Bit position within the current byte.
bit: u3 = 0,
/// Byte position within the current transfer.
index: usize = 0,
/// Expected data length for the active command.
length: usize = 0,

/// Status register; bit 6 set selects 24-hour mode.
status: u8 = 0x40,
/// CPU cycles toward the next second, below hz.
fraction: u32 = 0,
/// Binary year, month, day, weekday, hour, minute, second (2000-01-01 Saturday).
clock: [7]u8 = .{ 0, 1, 1, 6, 0, 0, 0 },

/// Returns a clock enabled only when `rom` contains the "SIIRTC_V" driver
/// marker. The ROM slice is borrowed for this call only and not retained.
pub fn init(rom: []const u8) Self {
    return .{ .enabled = std.mem.find(u8, rom, "SIIRTC_V") != null };
}

/// Returns the GPIO register value at `addr`, or null when the clock is
/// disabled, register readback is still locked or `addr` is not one of the
/// three GPIO registers or a mirror. The data register mixes driven pins with
/// the clock's own output where the GBA is not driving.
pub fn read(self: *Self, addr: u32) ?u16 {
    if (!self.enabled or !self.readable) return null;
    // Mask bits 25..26 so the 0x0A000000 ROM mirror reaches the same registers.
    return switch (addr & ~@as(u32, 0x06000000)) {
        data_reg => self.pins | (self.sio & ~self.direction),
        dir_reg => self.direction,
        ctrl_reg => 1,
        else => null,
    };
}

/// Writes one GPIO register. Only the low four bits are used: direction bits
/// mark outputs, the data register drives the selected pins and the control
/// register's bit 0 unlocks readback. Ignored while the clock is disabled.
pub fn write(self: *Self, addr: u32, v: u16) void {
    if (!self.enabled) return;
    const value: u8 = @truncate(v & 15);
    switch (addr & ~@as(u32, 0x06000000)) {
        ctrl_reg => self.readable = value & 1 != 0,
        dir_reg => {
            self.direction = value;
            self.drive(self.pins & value);
        },
        data_reg => self.drive(value & self.direction),
        else => {},
    }
}

fn drive(self: *Self, pins: u8) void {
    const old = self.pins;
    self.pins = pins;
    if (pins & 4 == 0) {
        // Deasserting CS aborts the transfer and idles the data output high.
        self.phase = .command;
        self.bit = 0;
        self.index = 0;
        self.sio = 2;
        return;
    }
    // CS starts with SCK logically high. Shift out on falling edges and sample on rising.
    const high = old & 4 == 0 or old & 1 != 0;
    if (high == (pins & 1 != 0) or self.phase == .done) return;
    const byte = &self.buffer[self.index];
    if (self.phase == .output) {
        if (!high) return;
        self.sio = ((byte.* >> self.bit) & 1) << 1;
    } else {
        if (high) return;
        if (self.bit == 0) byte.* = 0;
        byte.* |= ((pins >> 1) & 1) << self.bit;
    }
    self.bit +%= 1;
    if (self.bit != 0) return;
    if (self.phase == .command) return self.begin(byte.*);
    self.index += 1;
    if (self.index == self.length) {
        self.index = 0;
        if (self.phase == .input) self.commit();
    }
}

fn begin(self: *Self, raw: u8) void {
    // Drivers may clock the command byte out LSB first, so 0x62 arrives as
    // 0x46; a low nibble of 6 identifies the reversed form.
    const cmd = if (raw & 15 == 6) @bitReverse(raw) else raw;
    self.phase = .done;
    self.length = switch (cmd) {
        0x60 => {
            // 0x60 resets the status register to zero.
            self.status = 0;
            return;
        },
        0x62, 0x63 => 1,
        0x64, 0x65 => 7,
        0x66, 0x67 => 3,
        else => return, // No cartridge IRQ line.
    };
    self.phase = if (cmd & 1 != 0) .output else .input;
    if (self.phase != .output) return;
    if (self.length == 1) {
        self.buffer[0] = self.status;
        return;
    }
    // Latch the entire response so a rollover cannot tear a read.
    for (self.clock[7 - self.length ..], 0..) |n, i| self.buffer[i] = bcd(n);
    if (self.status & 0x40 == 0) {
        // 12-hour mode: the hour is 0..11 with bit 7 as the PM flag.
        const hour = self.clock[4];
        self.buffer[self.length - 3] = bcd(hour % 12) | (if (hour >= 12) @as(u8, 0x80) else 0);
    }
}

fn bcd(n: u8) u8 {
    return (n / 10) << 4 | (n % 10);
}

fn commit(self: *Self) void {
    if (self.length == 1) {
        self.status = self.buffer[0];
        return;
    }
    var next = self.clock;
    for (next[7 - self.length ..], self.buffer[0..self.length]) |*dst, raw| {
        // The hour's top bit is the PM flag in 12-hour mode.
        const n = if (dst == &next[4]) raw & 0x7f else raw;
        // One invalid BCD digit rejects the whole write, leaving the clock as is.
        if (n & 15 > 9 or n >> 4 > 9) return;
        dst.* = (n >> 4) * 10 + (n & 15);
    }
    if (self.status & 0x40 == 0) {
        // Convert the 12-hour field to 24 hours before validating the date.
        if (next[4] > 12) return;
        next[4] %= 12;
        if (self.buffer[self.length - 3] & 0x80 != 0) next[4] += 12;
    }
    if (!valid(next)) return;
    self.clock = next;
    self.fraction = 0;
}

fn valid(c: [7]u8) bool {
    return c[0] < 100 and c[1] >= 1 and c[1] <= 12 and c[2] >= 1 and c[2] <= monthDays(c[0], c[1]) and
        c[3] < 7 and c[4] < 24 and c[5] < 60 and c[6] < 60;
}

fn monthDays(year: u8, month: u8) u8 {
    // The two-digit year stops at 2099, so the simple mod-4 leap rule is exact.
    return switch (month) {
        2 => if (year % 4 == 0) 29 else 28,
        4, 6, 9, 11 => 30,
        else => 31,
    };
}

/// Unix timestamp of 2000-01-01T00:00:00Z, the earliest RTC calendar date.
pub const unix_epoch: i64 = 946_684_800;
/// Exclusive upper bound: 2100-01-01T00:00:00Z.
pub const unix_limit: i64 = 4_102_444_800;

/// Loads the calendar from Unix seconds, interpreted as a plain UTC-style
/// wall clock (the SIIRTC has no timezone notion). The sub-second fraction is
/// reset. Dates outside 2000..2099 are rejected before changing the clock.
pub fn setUnix(self: *Self, unix_seconds: i64) !void {
    if (!self.enabled) return error.RtcUnavailable;
    if (unix_seconds < unix_epoch or unix_seconds >= unix_limit) return error.InvalidRtcTime;
    const since = unix_seconds - unix_epoch;
    var days: u32 = @intCast(@divTrunc(since, 86400));
    const rem: u32 = @intCast(@mod(since, 86400));
    var year: u8 = 0;
    while (true) {
        const year_days: u32 = if (year % 4 == 0) 366 else 365;
        if (days < year_days) break;
        days -= year_days;
        year += 1;
    }
    var month: u8 = 1;
    while (true) {
        const days_in_month: u32 = monthDays(year, month);
        if (days < days_in_month) break;
        days -= days_in_month;
        month += 1;
    }
    self.clock = .{
        year,
        month,
        @intCast(days + 1),
        @intCast(@mod(6 + @divTrunc(since, 86400), 7)), // 2000-01-01 was Saturday
        @intCast(rem / 3600),
        @intCast(rem / 60 % 60),
        @intCast(rem % 60),
    };
    self.fraction = 0;
}

/// Advances the clock by `cycles` CPU cycles. The clock runs at the CPU rate,
/// so 1<<24 cycles make one second and `fraction` carries the remainder.
pub fn tick(self: *Self, cycles: u8) void {
    if (!self.enabled) return;
    self.fraction += cycles;
    if (self.fraction >= hz) {
        self.fraction -= hz;
        self.advance(1);
    }
}

fn advance(self: *Self, seconds: u64) void {
    const c = &self.clock;
    const time = seconds % 86400 + @as(u32, c[4]) * 3600 + @as(u32, c[5]) * 60 + c[6];
    c[4] = @intCast(time / 3600 % 24);
    c[5] = @intCast(time / 60 % 60);
    c[6] = @intCast(time % 60);
    const days = seconds / 86400 + time / 86400;
    c[3] = @intCast((days + c[3]) % 7);
    // Two-digit year repeats after 36525 days; weekday is independent.
    var day = days % 36525 + c[2];
    while (day > monthDays(c[0], c[1])) {
        day -= monthDays(c[0], c[1]);
        c[1] += 1;
        if (c[1] == 13) {
            c[1] = 1;
            c[0] = (c[0] + 1) % 100;
        }
    }
    c[2] = @intCast(day);
}

/// Writes the battery-backed state into the caller-owned `out` buffer of
/// `save_size` bytes: magic, status, the seven binary date-time fields, the
/// sub-second fraction and `now` in Unix seconds (not CPU cycles). Protocol
/// state is not saved.
pub fn save(self: *const Self, out: []u8, now: i64) void {
    @memcpy(out[0..4], "RTC1");
    out[4] = self.status;
    @memcpy(out[5..12], &self.clock);
    std.mem.writeInt(u32, out[12..16], self.fraction, .little);
    std.mem.writeInt(i64, out[16..24], now, .little);
}

/// Restores state written by `save` and fast-forwards the clock to `now` Unix
/// seconds, ignoring a timestamp that would move it backwards. Returns
/// `error.InvalidRtc` for a bad length, magic, fraction or out-of-range date
/// field, leaving the clock untouched.
pub fn load(self: *Self, data: []const u8, now: i64) !void {
    if (data.len != save_size or !std.mem.eql(u8, data[0..4], "RTC1")) return error.InvalidRtc;
    const fraction = std.mem.readInt(u32, data[12..16], .little);
    if (fraction >= hz or !valid(data[5..12].*)) return error.InvalidRtc;
    const saved = std.mem.readInt(i64, data[16..24], .little);
    self.* = .{ .enabled = self.enabled, .clock = data[5..12].*, .status = data[4], .fraction = fraction };
    if (now > saved) self.advance(@intCast(@as(i128, now) - saved));
}

// Clocks one byte out LSB first with CS asserted; `drive` shifts it in on the
// rising SCK edges.
fn send(rtc: *Self, byte: u8) void {
    for (0..8) |i| {
        const pins = 4 | (((byte >> @intCast(i)) & 1) << 1);
        rtc.write(data_reg, pins);
        rtc.write(data_reg, pins | 1);
    }
}

// Starts a transfer: unlocks readback, drives every pin and raises CS while SCK
// idles high, then clocks the command byte.
fn start(rtc: *Self, cmd: u8) void {
    rtc.write(ctrl_reg, 1);
    rtc.write(dir_reg, 7);
    rtc.write(data_reg, 1);
    rtc.write(data_reg, 5);
    send(rtc, cmd);
}

// Clocks one byte in from the data pin LSB first, sampling after each SCK pulse.
fn receive(rtc: *Self) u8 {
    rtc.write(dir_reg, 5);
    var result: u8 = 0;
    for (0..8) |i| {
        rtc.write(data_reg, 4);
        rtc.write(data_reg, 5);
        const pins: u8 = @intCast(rtc.read(data_reg).?);
        result |= ((pins >> 1) & 1) << @intCast(i);
    }
    return result;
}

test "GPIO detection, direction, mirrors and ROM fallback" {
    var rtc = init("SRAM_V");
    rtc.write(ctrl_reg, 1);
    try std.testing.expect(rtc.read(ctrl_reg) == null);
    rtc = init("abcSIIRTC_V001");
    try std.testing.expect(rtc.read(data_reg) == null);
    rtc.write(dir_reg, 0xff);
    rtc.write(ctrl_reg, 1);
    try std.testing.expectEqual(@as(u16, 15), rtc.read(0x0a0000c6).?);
    try std.testing.expect(rtc.read(0x090000c6) == null);
    rtc.write(ctrl_reg, 0);
    try std.testing.expect(rtc.read(dir_reg) == null);
}

test "setUnix maps calendar fields, leap years and weekday" {
    var rtc: Self = .{ .enabled = true, .fraction = 42 };
    try rtc.setUnix(unix_epoch);
    try std.testing.expectEqual([7]u8{ 0, 1, 1, 6, 0, 0, 0 }, rtc.clock);
    try std.testing.expectEqual(0, rtc.fraction);
    try rtc.setUnix(1_700_000_000); // 2023-11-14 22:13:20 UTC, Tuesday
    try std.testing.expectEqual([7]u8{ 23, 11, 14, 2, 22, 13, 20 }, rtc.clock);
    try rtc.setUnix(1_709_164_800); // 2024-02-29 00:00:00 UTC, Thursday
    try std.testing.expectEqual([7]u8{ 24, 2, 29, 4, 0, 0, 0 }, rtc.clock);
    try std.testing.expectError(error.InvalidRtcTime, rtc.setUnix(unix_epoch - 1));
    try std.testing.expectError(error.InvalidRtcTime, rtc.setUnix(unix_limit));
    try std.testing.expectEqual([7]u8{ 24, 2, 29, 4, 0, 0, 0 }, rtc.clock);
    var disabled: Self = .{};
    try std.testing.expectError(error.RtcUnavailable, disabled.setUnix(unix_epoch));
}

test "serial datetime read stays latched over leap day rollover" {
    var rtc = init("SIIRTC_V");
    const date = [_]u8{ 0x24, 2, 0x28, 3, 0x23, 0x59, 0x59 };
    start(&rtc, 0x64);
    for (date) |v| send(&rtc, v);
    start(&rtc, 0xa6);
    rtc.fraction = hz - 2;
    rtc.tick(3);
    for (date) |v| try std.testing.expectEqual(v, receive(&rtc));
    start(&rtc, 0x65);
    for ([_]u8{ 0x24, 2, 0x29, 4, 0, 0, 0 }) |v| try std.testing.expectEqual(v, receive(&rtc));
}

test "status reset, PM, invalid BCD and aborted writes" {
    var rtc = init("SIIRTC_V");
    start(&rtc, 0x06);
    start(&rtc, 0x63);
    try std.testing.expectEqual(0, receive(&rtc));
    start(&rtc, 0x66);
    for ([_]u8{ 0x81, 0x30, 0x45 }) |v| send(&rtc, v);
    start(&rtc, 0x66);
    send(&rtc, 0);
    start(&rtc, 0x66);
    for ([_]u8{ 1, 0x1a, 0 }) |v| send(&rtc, v);
    start(&rtc, 0x62);
    send(&rtc, 0x40);
    start(&rtc, 0x67);
    for ([_]u8{ 0x13, 0x30, 0x45 }) |v| try std.testing.expectEqual(v, receive(&rtc));
}

test "battery save preserves fractions, handles time rollback and rejects corruption" {
    var rtc: Self = .{ .enabled = true, .clock = .{ 99, 12, 31, 4, 23, 59, 59 }, .fraction = 42 };
    var data: [save_size]u8 = undefined;
    rtc.save(&data, 100);
    try rtc.load(&data, 101);
    try std.testing.expectEqual([7]u8{ 0, 1, 1, 5, 0, 0, 0 }, rtc.clock);
    try std.testing.expectEqual(42, rtc.fraction);
    try rtc.load(&data, 90);
    try std.testing.expectEqual(99, rtc.clock[0]);
    try std.testing.expectError(error.InvalidRtc, rtc.load(data[0..10], 100));
    data[6] = 13;
    try std.testing.expectError(error.InvalidRtc, rtc.load(&data, 110));
    try std.testing.expectEqual(12, rtc.clock[1]);
}
