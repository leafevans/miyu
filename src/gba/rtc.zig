// SPDX-License-Identifier: MPL-2.0
//! GBA SIIRTC_V real-time clock on cartridge GPIO registers at
//! 0x080000C4, 0x080000C6 and 0x080000C8: bit-serial command protocol,
//! seven date-time fields and battery-backed save trailer. Card detection
//! uses the "SIIRTC_V" library string; known-title overrides may also enable it.
const std = @import("std");
const Self = @This();
const Gpio = @import("../cartridge/devices.zig").Gpio;

// GPIO data pins.
const data_reg = 0x080000c4;
// Pin direction: 1 selects output.
const dir_reg = 0x080000c6;
// Bit 0 enables register readback.
const ctrl_reg = 0x080000c8;
// CPU cycles per second at 16.777216 MHz.
const hz = 1 << 24;

/// Battery trailer bytes: seven BCD calendar fields, control register and
/// u64 LE Unix time of last update.
pub const trailer_size: usize = 16;
/// Trailer size written by `save` and expected by `Core.saveSize`.
pub const save_size: usize = trailer_size;

/// Host wall-clock callback. `now` returns Unix seconds in UTC; `context` is
/// borrowed for the lifetime of the source and is never serialized.
pub const HostClock = struct {
    context: ?*anyopaque = null,
    now: *const fn (context: ?*anyopaque) i64,
};

/// Set when ROM contains SIIRTC_V marker.
enabled: bool = false,
/// Control register bit 0; register reads fail while clear.
readable: bool = false,
/// Pin direction latch; set bit drives that pin.
direction: u8 = 0,
/// Last value written to the data register (low nibble).
write_latch: u8 = 0,
/// Actual GPIO pin levels, including device-driven inputs.
pin_state: u8 = 0,
/// True once any GPIO register has been written; before that reads fall
/// through to the cartridge ROM words.
touched: bool = false,
/// Clock data output on bit 1, high when undriven.
sio: u8 = 2,
/// SCK level seen on the previous pin refresh, for edge detection.
sck_edge: bool = true,
/// Protocol phase: `.input` clocks data in, `.output` returns data.
phase: enum { command, input, output, done } = .command,
/// Command byte or latched reply.
buffer: [7]u8 = @splat(0),
/// Bit position within current byte.
bit: u3 = 0,
/// Byte position within current transfer.
index: usize = 0,
/// Expected data length for active command.
length: usize = 0,

/// Status register; bit 6 selects 24-hour mode.
status: u8 = 0x40,
/// CPU cycles toward next second, below hz.
fraction: u32 = 0,
/// Binary year, month, day, weekday, hour, minute, second (2000-01-01 Saturday).
clock: [7]u8 = .{ 0, 1, 1, 6, 0, 0, 0 },
/// Optional host clock source. When set, calendar reads sample this clock
/// instead of advancing by emulated cycles, so the RTC stays independent of
/// emulation speed. Host-local configuration: never serialized.
host_clock: ?HostClock = null,
/// Minutes east of UTC applied when converting a Unix timestamp to the
/// calendar fields. Default 0 keeps the deterministic UTC default. Host-local.
utc_offset_minutes: i32 = 0,
/// Difference added to the host clock after `setUnix`, pinning it in host mode.
host_bias: i64 = 0,

/// Returns clock enabled only if `rom` contains "SIIRTC_V" marker.
/// ROM slice borrowed for this call only.
pub fn init(rom: []const u8) Self {
    return .{ .enabled = std.mem.find(u8, rom, "SIIRTC_V") != null };
}

/// Return the GPIO register value at `addr`, or null if the clock is disabled,
/// readback is locked, no GPIO write has happened yet, or `addr` isn't a GPIO
/// register/mirror. Data returns shared pin levels (driven outputs + device
/// inputs); direction returns the direction latch.
pub fn read(self: *Self, addr: u32) ?u16 {
    if (!self.enabled or !self.readable or !self.touched) return null;
    // Mask bits 25..26 so the 0x0A000000 ROM mirror reaches the same registers.
    return switch (addr & ~@as(u32, 0x06000000)) {
        data_reg => self.pin_state,
        dir_reg => self.direction,
        ctrl_reg => 1,
        else => null,
    };
}

/// Writes one GPIO register through the RTC-only path (companion devices are
/// covered by `gpioWrite`).
pub fn write(self: *Self, addr: u32, v: u16) void {
    if (!self.enabled) return;
    self.writeReg(addr, v, false);
    self.refresh(addr, null, false);
}

/// Write one GPIO register: update the latch, direction, readback control and
/// shared pins, then run RTC pin logic and device handlers when a DATA or
/// (non-compat) DIR write recomputes pins. With `compat`, the raw data latch
/// stays as-is and DIR writes skip pin recompute and device edge logic.
pub fn gpioWrite(self: *Self, addr: u32, v: u16, compat: bool, gpio: *Gpio) void {
    self.writeReg(addr, v, compat);
    self.refresh(addr, gpio, compat);
}

fn writeReg(self: *Self, addr: u32, v: u16, compat: bool) void {
    const reg = addr & ~@as(u32, 0x06000000) & ~@as(u32, 1);
    if (reg != data_reg and reg != dir_reg and reg != ctrl_reg) return;
    self.touched = true;
    const value: u8 = @truncate(v & 15);
    switch (reg) {
        data_reg => {
            self.write_latch = value;
            if (compat) {
                self.pin_state = value;
            } else {
                self.pin_state = (self.pin_state & ~self.direction) | (value & self.direction);
            }
        },
        dir_reg => {
            self.direction = value;
            if (!compat) self.pin_state = (self.pin_state & ~self.direction) | (self.write_latch & self.direction);
        },
        ctrl_reg => self.readable = value & 1 != 0,
        else => {},
    }
}

fn refresh(self: *Self, addr: u32, gpio: ?*Gpio, compat: bool) void {
    const reg = addr & ~@as(u32, 0x06000000) & ~@as(u32, 1);
    if (!(reg == data_reg or (reg == dir_reg and !compat))) return;
    if (self.enabled) self.readPins(compat);
    if (gpio) |g| g.readPins(&self.pin_state, self.direction);
}

/// Applies the RTC transfer state machine to the shared pins and writes the
/// RTC's SIO output back into them, following the cartridge pin semantics.
fn readPins(self: *Self, compat: bool) void {
    if (self.pin_state & 4 == 0) {
        // CS low: abort the transfer and hold SIO high when it is an input.
        self.phase = .command;
        self.bit = 0;
        self.index = 0;
        self.length = 0;
        self.sio = 2;
        self.sck_edge = true;
        self.outputPins(2, compat);
        return;
    }
    if (self.phase == .done) {
        self.sck_edge = self.pin_state & 1 != 0;
        return;
    }
    const high = self.pin_state & 1 != 0;
    if (self.phase == .output) {
        if (self.sck_edge and !high) {
            const byte = &self.buffer[self.index];
            self.sio = @as(u8, (byte.* >> self.bit) & 1) << 1;
            self.bit +%= 1;
            if (self.bit == 0) {
                self.index += 1;
                if (self.index == self.length) self.index = 0;
            }
        }
        // The RTC drives SIO on input pin 1 for the whole read phase.
        self.outputPins(self.sio, false);
    } else {
        self.outputPins(2, compat);
        if (!self.sck_edge and high) {
            const byte = &self.buffer[self.index];
            if (self.bit == 0) byte.* = 0;
            byte.* |= @as(u8, @intCast((self.pin_state >> 1) & 1)) << self.bit;
            self.bit +%= 1;
            if (self.bit == 0) {
                if (self.phase == .command) {
                    self.begin(byte.*);
                } else {
                    self.index += 1;
                    if (self.index == self.length) {
                        self.index = 0;
                        if (self.phase == .input) self.commit();
                    }
                }
            }
        }
    }
    self.sck_edge = high;
}

/// Puts device-driven `pins` on input bits, keeping CPU-driven bits.
fn outputPins(self: *Self, pins: u8, compat: bool) void {
    if (compat and self.direction & 4 != 0 and self.direction & 2 == 0) {
        // Legacy latch: while CS is driven and SIO is input, the raw data
        // latch still reaches the RTC and stays readable.
        self.pin_state = (self.pin_state & self.direction) |
            (pins & ~self.direction & ~@as(u8, 2) & 15) |
            (self.write_latch & 2);
    } else {
        self.pin_state = (self.pin_state & self.direction) | (pins & ~self.direction & 15);
    }
}

fn begin(self: *Self, raw: u8) void {
    // Drivers may clock command byte LSB first (0x62 arrives as 0x46);
    // low nibble of 6 identifies reversed form.
    const cmd = if (raw & 15 == 6) @bitReverse(raw) else raw;
    self.phase = .done;
    self.length = switch (cmd) {
        0x60 => {
            // 0x60 resets status register to zero.
            self.status = 0;
            return;
        },
        0x62, 0x63 => 1,
        0x64, 0x65 => 7,
        0x66, 0x67 => 3,
        else => return, // No cartridge IRQ line.
    };
    // Date/time read commands latch the calendar atomically. In host mode the
    // shared RTC calibrates its calendar from the host clock at this point.
    if (cmd == 0x64 or cmd == 0x65 or cmd == 0x66 or cmd == 0x67) self.syncHost();
    self.phase = if (cmd & 1 != 0) .output else .input;
    if (self.phase != .output) return;
    if (self.length == 1) {
        self.buffer[0] = self.status;
        return;
    }
    // Latch entire response so rollover cannot tear a read.
    for (self.clock[7 - self.length ..], 0..) |n, i| self.buffer[i] = bcd(n);
    if (self.status & 0x40 == 0) {
        // 12-hour mode: hour is 0..11 with bit 7 as PM flag.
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

/// Unix timestamp of 2000-01-01T00:00:00Z, earliest RTC date.
pub const unix_epoch: i64 = 946_684_800;
/// Exclusive upper bound: 2100-01-01T00:00:00Z.
pub const unix_limit: i64 = 4_102_444_800;

/// Loads calendar from Unix seconds as plain UTC wall clock (no timezone).
/// Sub-second fraction reset. Dates outside 2000..2099 rejected.
pub fn setUnix(self: *Self, unix_seconds: i64) !void {
    if (!self.enabled) return error.RtcUnavailable;
    if (self.host_clock) |host| {
        // Remember the requested instant relative to the live host clock so
        // subsequent latches keep advancing at host pace from the pinned time.
        self.host_bias = unix_seconds -| host.now(host.context);
    }
    try self.setCalendar(unix_seconds);
}

/// Calendar conversion from a UTC Unix timestamp, with the configured local
/// offset. The deterministic default (offset 0) is plain UTC.
fn setCalendar(self: *Self, unix_seconds: i64) !void {
    if (unix_seconds < unix_epoch or unix_seconds >= unix_limit) return error.InvalidRtcTime;
    const local = unix_seconds + @as(i64, self.utc_offset_minutes) * 60;
    if (local < unix_epoch or local >= unix_limit) return error.InvalidRtcTime;
    const since = local - unix_epoch;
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

/// Enables, replaces or clears the host clock source. Passing null returns to
/// the deterministic emulated-cycle clock, continuing from the last calendar.
/// A new source clears any time pinned by `setUnix` and samples immediately.
pub fn setHostClock(self: *Self, clock: ?HostClock) void {
    self.host_clock = clock;
    self.host_bias = 0;
    if (clock != null) self.syncHost();
}

/// Sets the local offset in minutes east of UTC (-720..+840). Applies to host
/// sourced time and to subsequent `setUnix` conversions; synchronizes at once
/// when a host clock is active.
pub fn setUtcOffsetMinutes(self: *Self, minutes: i32) !void {
    if (minutes < -720 or minutes > 840) return error.InvalidRtcOffset;
    self.utc_offset_minutes = minutes;
    if (self.host_clock != null) self.syncHost();
}

// Samples the host clock into the calendar. Invalid or out-of-range host
// readings leave the calendar untouched.
fn syncHost(self: *Self) void {
    const host = self.host_clock orelse return;
    const unix = host.now(host.context) +| self.host_bias;
    self.setCalendar(unix) catch return;
}

/// Advances the clock by `cycles` CPU cycles. The clock runs at the CPU rate,
/// so 1<<24 cycles make one second and `fraction` carries the remainder.
pub fn tick(self: *Self, cycles: u8) void {
    if (!self.enabled) return;
    // The host source is independent of emulated speed: the calendar is
    // sampled on latch instead of being advanced by CPU cycles.
    if (self.host_clock != null) return;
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

/// Writes battery-backed state into caller-owned `out` buffer, which must hold
/// `trailer_size` bytes: seven BCD clock fields (24-hour), control register
/// and `now` as last-latch timestamp. Protocol state not saved.
pub fn save(self: *Self, out: []u8, now: i64) void {
    self.syncHost();
    for (self.clock, 0..) |n, i| out[i] = bcd(n);
    out[7] = self.status;
    std.mem.writeInt(u64, out[8..16], @intCast(@max(now, 0)), .little);
}

/// Restores a `trailer_size`-byte trailer and fast-forwards the clock from the
/// saved timestamp to `now`. Ignores backward timestamps. The control register
/// is honored unless it is 0x01 filler (older FlashGBX), which keeps the
/// current status. Sub-second fraction resets to zero. Returns
/// `error.InvalidRtc` for a bad length or out-of-range field, leaving the clock
/// untouched.
pub fn load(self: *Self, data: []const u8, now: i64) !void {
    if (data.len != trailer_size) return error.InvalidRtc;
    const control = data[7];
    // Older FlashGBX sets the control byte to 0x01 instead of the control flag;
    // since bit 0 is invalid on hardware, it is treated as filler.
    const status: u8 = if (control != 1) control else self.status;
    var c: [7]u8 = undefined;
    for (data[0..7], 0..) |raw, i| {
        if (i == 4 and status & 0x40 == 0) {
            // 12-hour mode: bit 7 is the PM flag; the hour is 0..11 on hardware.
            const hour = fromBcd(raw & 0x7f) orelse return error.InvalidRtc;
            if (hour > 12) return error.InvalidRtc;
            c[i] = hour % 12 + @as(u8, if (raw & 0x80 != 0) 12 else 0);
        } else {
            c[i] = fromBcd(raw) orelse return error.InvalidRtc;
        }
    }
    if (!valid(c)) return error.InvalidRtc;
    const last_latch = std.mem.readInt(u64, data[8..16], .little);
    self.* = .{
        .enabled = self.enabled,
        .status = status,
        .clock = c,
        .fraction = 0,
        .host_clock = self.host_clock,
        .utc_offset_minutes = self.utc_offset_minutes,
        .host_bias = self.host_bias,
    };
    self.advanceTo(last_latch, now);
}

fn fromBcd(raw: u8) ?u8 {
    if (raw & 15 > 9 or raw >> 4 > 9) return null;
    return (raw >> 4) * 10 + (raw & 15);
}

// Fast-forwards from a little-endian u64 last-latch timestamp, ignoring a
// timestamp that is in the future (or outside the signed host clock range).
fn advanceTo(self: *Self, saved: u64, now: i64) void {
    if (now <= 0) return;
    const current: u64 = @intCast(now);
    if (current > saved) self.advance(current - saved);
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

test "RTC trailer loads BCD time, control and fast-forwards from lastLatch" {
    // 2023-11-14 22:13:20 UTC, Tuesday; last latched at 1_700_000_000.
    var trailer = [_]u8{ 0x23, 0x11, 0x14, 0x02, 0x22, 0x13, 0x20, 0x40 } ++
        @as([8]u8, @bitCast(@as(u64, 1_700_000_000)));
    var rtc: Self = .{ .enabled = true, .status = 0x40, .fraction = 99 };
    try rtc.load(&trailer, 1_700_003_600);
    try std.testing.expectEqual([7]u8{ 23, 11, 14, 2, 23, 13, 20 }, rtc.clock);
    try std.testing.expectEqual(@as(u8, 0x40), rtc.status);
    try std.testing.expectEqual(@as(u32, 0), rtc.fraction);
    // A timestamp earlier than lastLatch never moves the clock backwards.
    try rtc.load(&trailer, 1_699_999_000);
    try std.testing.expectEqual([7]u8{ 23, 11, 14, 2, 22, 13, 20 }, rtc.clock);
    // The 0x01 control filler keeps the current status.
    trailer[7] = 0x01;
    rtc.status = 0x40;
    try rtc.load(&trailer, 1_700_000_000);
    try std.testing.expectEqual(@as(u8, 0x40), rtc.status);
    // A 12-hour trailer carries the PM flag in bit 7 of the hour byte.
    var twelve = trailer;
    twelve[7] = 0x00;
    twelve[4] = 0x90; // 10 PM == 22:00
    try rtc.load(&twelve, 1_700_000_000);
    try std.testing.expectEqual([7]u8{ 23, 11, 14, 2, 22, 13, 20 }, rtc.clock);
    try std.testing.expectEqual(@as(u8, 0x00), rtc.status);
    // Invalid BCD digits, dates and lengths are rejected without touching state.
    var bad = trailer;
    bad[7] = 0x40;
    bad[5] = 0x1a;
    try std.testing.expectError(error.InvalidRtc, rtc.load(&bad, 1_700_000_000));
    try std.testing.expectEqual([7]u8{ 23, 11, 14, 2, 22, 13, 20 }, rtc.clock);
    bad = trailer;
    bad[7] = 0x40;
    bad[2] = 0x32; // day 32
    try std.testing.expectError(error.InvalidRtc, rtc.load(&bad, 1_700_000_000));
    try std.testing.expectError(error.InvalidRtc, rtc.load(trailer[0..15], 1_700_000_000));
    try std.testing.expectError(error.InvalidRtc, rtc.load(trailer[0..8], 1_700_000_000));
    try std.testing.expectEqual([7]u8{ 23, 11, 14, 2, 22, 13, 20 }, rtc.clock);
}

test "RTC trailer writes BCD clock, control and lastLatch" {
    var rtc: Self = .{ .enabled = true, .clock = .{ 99, 12, 31, 4, 23, 59, 59 }, .fraction = 42 };
    var data: [save_size]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 16), data.len);
    rtc.save(&data, 100);
    try std.testing.expectEqualSlices(u8, &.{ 0x99, 0x12, 0x31, 0x04, 0x23, 0x59, 0x59, 0x40, 100, 0, 0, 0, 0, 0, 0, 0 }, &data);
    try rtc.load(&data, 101);
    try std.testing.expectEqual([7]u8{ 0, 1, 1, 5, 0, 0, 0 }, rtc.clock);
    try std.testing.expectEqual(@as(u32, 0), rtc.fraction);
    // Only the 16-byte trailer is accepted; any other length is rejected.
    try std.testing.expectError(error.InvalidRtc, rtc.load(data[0..15], 1_700_000_000));
    try std.testing.expectError(error.InvalidRtc, rtc.load(data[0..8], 1_700_000_000));
}

fn testHostNow(context: ?*anyopaque) i64 {
    return @as(*const i64, @ptrCast(@alignCast(context.?))).*;
}

test "host RTC source samples wall time independent of emulated cycles" {
    var now: i64 = 1_700_000_000; // 2023-11-14 22:13:20 UTC, Tuesday
    var rtc = init("SIIRTC_V");
    rtc.setHostClock(.{ .context = &now, .now = &testHostNow });
    try std.testing.expectEqual([7]u8{ 23, 11, 14, 2, 22, 13, 20 }, rtc.clock);
    // Emulated seconds passing must not move a host-sourced calendar.
    for (0..10) |_| rtc.tick(255);
    rtc.tick(1);
    try std.testing.expectEqual([7]u8{ 23, 11, 14, 2, 22, 13, 20 }, rtc.clock);
    // The game's serial time latch samples the callback again.
    now += 3600;
    start(&rtc, 0x67);
    for ([_]u8{ 0x23, 0x13, 0x20 }) |v| try std.testing.expectEqual(v, receive(&rtc));
    // Saving samples the live host time into the trailer and stores UTC now.
    now += 60;
    var trailer: [16]u8 = undefined;
    rtc.save(&trailer, now);
    try std.testing.expectEqualSlices(u8, &.{ 0x23, 0x11, 0x14, 0x02, 0x23, 0x14, 0x20, 0x40 }, trailer[0..8]);
    try std.testing.expectEqual(@as(u64, @intCast(now)), std.mem.readInt(u64, trailer[8..16], .little));
    // Clearing the source resumes deterministic ticking from the frozen time.
    rtc.setHostClock(null);
    const before = rtc.clock;
    for (0..2) |_| rtc.tick(255);
    rtc.tick(1);
    try std.testing.expectEqual(before, rtc.clock);
    rtc.fraction = hz - 1;
    rtc.tick(2);
    try std.testing.expectEqual(before[6] + 1, rtc.clock[6]);
}

test "host RTC local offset and setUnix pinning" {
    var now: i64 = 1_700_000_000; // 22:13:20 UTC
    var rtc = init("SIIRTC_V");
    try rtc.setUtcOffsetMinutes(8 * 60);
    // Without a host source the stored calendar is left as it was.
    try std.testing.expectEqual([7]u8{ 0, 1, 1, 6, 0, 0, 0 }, rtc.clock);
    rtc.setHostClock(.{ .context = &now, .now = &testHostNow });
    // +08:00 rolls into the next local day and weekday.
    try std.testing.expectEqual([7]u8{ 23, 11, 15, 3, 6, 13, 20 }, rtc.clock);
    now += 86_400;
    start(&rtc, 0x65);
    for ([_]u8{ 0x23, 0x11, 0x16, 0x04, 0x06, 0x13, 0x20 }) |v| try std.testing.expectEqual(v, receive(&rtc));
    try std.testing.expectError(error.InvalidRtcOffset, rtc.setUtcOffsetMinutes(-721));
    try std.testing.expectError(error.InvalidRtcOffset, rtc.setUtcOffsetMinutes(841));
    // Pinning keeps the requested UTC instant while advancing at host pace.
    rtc.setHostClock(.{ .context = &now, .now = &testHostNow });
    try rtc.setUnix(1_700_000_000);
    try std.testing.expectEqual([7]u8{ 23, 11, 15, 3, 6, 13, 20 }, rtc.clock);
    now += 7200;
    start(&rtc, 0x67);
    for ([_]u8{ 0x08, 0x13, 0x20 }) |v| try std.testing.expectEqual(v, receive(&rtc));
    try rtc.setUtcOffsetMinutes(0);
    try std.testing.expectEqual([7]u8{ 23, 11, 15, 3, 0, 13, 20 }, rtc.clock);
}
