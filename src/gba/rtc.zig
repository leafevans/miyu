// SPDX-License-Identifier: MPL-2.0

const std = @import("std");
const Self = @This();

const data_reg = 0x080000c4;
const dir_reg = 0x080000c6;
const ctrl_reg = 0x080000c8;
const hz = 1 << 24;
pub const save_size: usize = 24;

enabled: bool = false,
readable: bool = false,
direction: u8 = 0,
pins: u8 = 0,
sio: u8 = 2,
phase: enum { command, input, output, done } = .command,
buffer: [7]u8 = @splat(0),
bit: u3 = 0,
index: usize = 0,
length: usize = 0,

status: u8 = 0x40,
fraction: u32 = 0,
// Binary year, month, day, weekday, hour, minute, second (2000-01-01 Saturday).
clock: [7]u8 = .{ 0, 1, 1, 6, 0, 0, 0 },

pub fn init(rom: []const u8) Self {
    return .{ .enabled = std.mem.find(u8, rom, "SIIRTC_V") != null };
}

pub fn read(self: *Self, addr: u32) ?u16 {
    if (!self.enabled or !self.readable) return null;
    return switch (addr & ~@as(u32, 0x06000000)) {
        data_reg => self.pins | (self.sio & ~self.direction),
        dir_reg => self.direction,
        ctrl_reg => 1,
        else => null,
    };
}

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
    const cmd = if (raw & 15 == 6) @bitReverse(raw) else raw;
    self.phase = .done;
    self.length = switch (cmd) {
        0x60 => {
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
        const n = if (dst == &next[4]) raw & 0x7f else raw;
        if (n & 15 > 9 or n >> 4 > 9) return;
        dst.* = (n >> 4) * 10 + (n & 15);
    }
    if (self.status & 0x40 == 0) {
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
    return switch (month) {
        2 => if (year % 4 == 0) 29 else 28,
        4, 6, 9, 11 => 30,
        else => 31,
    };
}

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

// Battery-backed registers only; now is in seconds, not CPU cycles.
pub fn save(self: *const Self, out: []u8, now: i64) void {
    @memcpy(out[0..4], "RTC1");
    out[4] = self.status;
    @memcpy(out[5..12], &self.clock);
    std.mem.writeInt(u32, out[12..16], self.fraction, .little);
    std.mem.writeInt(i64, out[16..24], now, .little);
}

pub fn load(self: *Self, data: []const u8, now: i64) !void {
    if (data.len != save_size or !std.mem.eql(u8, data[0..4], "RTC1")) return error.InvalidRtc;
    const fraction = std.mem.readInt(u32, data[12..16], .little);
    if (fraction >= hz or !valid(data[5..12].*)) return error.InvalidRtc;
    const saved = std.mem.readInt(i64, data[16..24], .little);
    self.* = .{ .enabled = self.enabled, .clock = data[5..12].*, .status = data[4], .fraction = fraction };
    if (now > saved) self.advance(@intCast(@as(i128, now) - saved));
}

fn send(rtc: *Self, byte: u8) void {
    for (0..8) |i| {
        const pins = 4 | (((byte >> @intCast(i)) & 1) << 1);
        rtc.write(data_reg, pins);
        rtc.write(data_reg, pins);
        rtc.write(data_reg, pins | 1);
    }
}

fn start(rtc: *Self, cmd: u8) void {
    rtc.write(ctrl_reg, 1);
    rtc.write(dir_reg, 7);
    rtc.write(data_reg, 1);
    rtc.write(data_reg, 5);
    send(rtc, cmd);
}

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
