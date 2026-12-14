// SPDX-License-Identifier: MPL-2.0
// Protocol reference: mGBA cart/gpio.c, gb/mbc/mbc.c and gb/sio/printer.c
// Copyright (c) Jeffrey Pfau and mGBA contributors.

const std = @import("std");

/// The bus supplies driven pins and masks the returned input bits by direction.
pub const Gpio = struct {
    solar: bool = false,
    gyro: bool = false,
    light: u8 = 255, // Clock threshold; smaller means brighter.
    rotation: u16 = 0x6c0,
    previous: u8 = 0,
    threshold: u8 = 255,
    pulses: u8 = 0,
    sample: u16 = 0,
    output: u8 = 0,

    pub fn write(self: *Gpio, pins: u8) void {
        if (self.solar and pins & 4 == 0) {
            if (pins & 2 != 0) {
                self.threshold = self.light;
                self.pulses = 0;
            }
            if (pins & 1 != 0 and self.previous & 1 == 0) self.pulses +|= 1;
        }
        if (self.gyro) {
            if (pins & 1 != 0) self.sample = self.rotation;
            if (self.previous & 2 != 0 and pins & 2 == 0) {
                self.output = @intCast((self.sample >> 15) << 2);
                self.sample <<= 1;
            }
        }
        self.previous = pins;
    }

    pub fn read(self: *const Gpio) u8 {
        var result: u8 = if (self.gyro) self.output else 0;
        if (self.solar and self.previous & 4 == 0 and self.pulses >= self.threshold) result |= 8;
        return result;
    }
};

/// ROM banking and both register enables are handled by the mapper.
pub const Mbc7 = struct {
    tilt_x: u16 = 0x81d0,
    tilt_y: u16 = 0x81d0,
    x: u16 = 0x8000,
    y: u16 = 0x8000,
    armed: bool = false,
    pins: u8 = 1,
    writable: bool = false,
    phase: enum { idle, command, data, fill, output } = .idle,
    shift: u16 = 0,
    bits: u8 = 0,
    address: u7 = 0,

    pub fn read(self: *const Mbc7, addr: u16) u8 {
        return switch (addr & 0xf0) {
            0x20 => @truncate(self.x),
            0x30 => @truncate(self.x >> 8),
            0x40 => @truncate(self.y),
            0x50 => @truncate(self.y >> 8),
            0x60 => 0,
            0x80 => self.pins,
            else => 0xff,
        };
    }

    pub fn write(self: *Mbc7, addr: u16, value: u8, sram: []u8) void {
        switch (addr & 0xf0) {
            0 => {
                self.armed = value == 0x55;
                if (self.armed) {
                    self.x = 0x8000;
                    self.y = 0x8000;
                }
            },
            0x10 => {
                if (self.armed and value == 0xaa) {
                    self.x = self.tilt_x;
                    self.y = self.tilt_y;
                }
                self.armed = false;
            },
            0x80 => if (sram.len >= 256) self.serial(value, sram[0..256]),
            else => {},
        }
    }

    fn serial(self: *Mbc7, value: u8, ram: *[256]u8) void {
        const old = self.pins;
        self.pins = (value & 0xc2) | (old & 1);
        if (value & 0x80 == 0) {
            self.phase = .idle;
            self.pins |= 1;
            return;
        }
        if (old & 0x40 != 0 or value & 0x40 == 0) return;
        self.pins |= 1;
        const input = (value >> 1) & 1;
        const offset = @as(usize, self.address) * 2;
        switch (self.phase) {
            .idle => if (input != 0) {
                self.phase = .command;
                self.bits = 10;
                self.shift = 0;
            },
            .output => {
                self.pins = (self.pins & 0xfe) | @as(u8, @intCast(self.shift >> 15));
                self.shift <<= 1;
                self.bits -= 1;
                if (self.bits == 0) {
                    self.address +%= 1;
                    self.load(ram);
                }
            },
            .command, .data, .fill => {
                self.shift = (self.shift << 1) | input;
                self.bits -= 1;
                if (self.bits != 0) return;
                if (self.phase == .command) return self.decode(ram);
                if (self.writable) {
                    const target: []u8 = if (self.phase == .fill) ram else ram[offset..][0..2];
                    for (0..target.len / 2) |i| {
                        target[i * 2] = @truncate(self.shift >> 8);
                        target[i * 2 + 1] = @truncate(self.shift);
                    }
                }
                self.phase = .idle;
            },
        }
    }

    fn load(self: *Mbc7, ram: *const [256]u8) void {
        const i = @as(usize, self.address) * 2;
        self.shift = (@as(u16, ram[i]) << 8) | ram[i + 1];
        self.bits = 16;
    }

    fn decode(self: *Mbc7, ram: *[256]u8) void {
        self.address = @truncate(self.shift);
        self.phase = .idle;
        self.bits = 16;
        // Two opcode bits followed by eight address bits (A7 ignored).
        switch (self.shift >> 6) {
            0 => self.writable = false,
            1 => self.phase = .fill,
            2 => if (self.writable) {
                @memset(ram, 0xff);
            },
            3 => self.writable = true,
            4...7 => self.phase = .data,
            8...11 => {
                self.phase = .output;
                self.pins &= 0xfe; // Dummy zero before the first word.
                self.load(ram);
            },
            12...15 => if (self.writable) {
                const i = @as(usize, self.address) * 2;
                @memset(ram[i..][0..2], 0xff);
            },
            else => unreachable,
        }
    }
};

pub const Printer = struct {
    enabled: bool = false,
    status: u8 = 0,
    pages: u32 = 0,
    height: u8 = 0,
    settings: [4]u8 = .{ 1, 0, 0xe4, 0x40 }, // Copies, margins, palette, exposure.
    phase: enum { sync, magic, command, compression, low, high, data, sum_low, sum_high, ack, reply } = .sync,
    command: u8 = 0,
    compression: u8 = 0,
    length: u16 = 0,
    index: u16 = 0,
    checksum: u16 = 0,
    packet: [640]u8 = @splat(0),
    used: usize = 0,
    tiles: [20 * 18 * 16]u8 = @splat(0),
    page: [20 * 18 * 16]u8 = @splat(0),

    /// Call once per serial byte when the printer is connected.
    pub fn transfer(self: *Printer, out: u8) u8 {
        switch (self.phase) {
            .sync => if (out == 0x88) {
                self.phase = .magic;
            },
            .magic => self.phase = switch (out) {
                0x33 => .command,
                0x88 => .magic,
                else => .sync,
            },
            .command => {
                self.command = out;
                self.checksum = out;
                self.phase = .compression;
            },
            .compression => {
                self.compression = out;
                self.checksum +%= out;
                self.phase = .low;
            },
            .low => {
                self.length = out;
                self.checksum +%= out;
                self.phase = .high;
            },
            .high => {
                self.length |= @as(u16, out) << 8;
                self.checksum +%= out;
                self.index = 0;
                self.phase = if (self.length == 0) .sum_low else .data;
            },
            .data => {
                if (self.index < self.packet.len) self.packet[self.index] = out;
                self.checksum +%= out;
                self.index += 1;
                if (self.index == self.length) self.phase = .sum_low;
            },
            .sum_low => {
                self.checksum ^= out;
                self.phase = .sum_high;
            },
            .sum_high => {
                self.checksum ^= @as(u16, out) << 8;
                self.phase = .ack;
            },
            .ack => {
                self.phase = .reply;
                return 0x81;
            },
            .reply => {
                self.phase = .sync;
                self.status &= ~@as(u8, 0x11);
                if (self.checksum != 0) {
                    self.status |= 1;
                } else if (!self.execute()) self.status |= 0x10;
                return self.status;
            },
        }
        return 0;
    }

    fn execute(self: *Printer) bool {
        if (self.length > self.packet.len or self.compression > 1) return false;
        if (self.command != 4 and self.compression != 0) return false;
        switch (self.command) {
            1 => {
                if (self.length != 0) return false;
                self.used = 0;
                self.status = 0;
            },
            2 => {
                if (self.length != 4 or self.used < 320 or self.used % 320 != 0) return false;
                self.settings = self.packet[0..4].*;
                @memcpy(self.page[0..self.used], self.tiles[0..self.used]);
                self.height = @intCast(self.used / 320 * 8);
                self.pages +%= 1;
                self.used = 0;
                self.status = 6;
            },
            4 => {
                if (!self.append()) return false;
                if (self.used >= 640) self.status = 8;
            },
            0x0f => {
                if (self.length != 0) return false;
                // Advance mechanical busy state on status polls, not wall time.
                if (self.status == 6) self.status = 4 else if (self.status == 4) self.status = 0;
            },
            else => return false,
        }
        return true;
    }

    fn append(self: *Printer) bool {
        var remaining: []const u8 = self.packet[0..self.length];
        var end = self.used;
        // Only commit the new end after decoding the entire packet.
        while (remaining.len != 0) {
            var count = remaining.len;
            var repeat = false;
            if (self.compression != 0) {
                repeat = remaining[0] & 0x80 != 0;
                count = (remaining[0] & 0x7f) + 1 + @as(usize, @intFromBool(repeat));
                remaining = remaining[1..];
            }
            const consumed = if (repeat) 1 else count;
            if (consumed > remaining.len or count > self.tiles.len - end) return false;
            const target = self.tiles[end..][0..count];
            if (repeat) @memset(target, remaining[0]) else @memcpy(target, remaining[0..count]);
            remaining = remaining[consumed..];
            end += count;
        }
        self.used = end;
        return true;
    }

    /// Last completed page, 160 pixels wide. Shade 0 is white, 3 is black.
    pub fn pixel(self: *const Printer, x: usize, y: usize) u2 {
        if (x >= 160 or y >= self.height) return 0;
        const i = (y / 8 * 20 + x / 8) * 16 + y % 8 * 2;
        const bit: u3 = @intCast(7 - x % 8);
        const color = ((self.page[i] >> bit) & 1) | (((self.page[i + 1] >> bit) & 1) << 1);
        return @truncate(self.settings[2] >> @as(u3, @intCast(color * 2)));
    }
};

test "cartDevices GPIO clocks and samples" {
    var g: Gpio = .{ .solar = true, .light = 2 };
    g.write(2);
    g.light = 10;
    g.write(1);
    g.write(1);
    try std.testing.expectEqual(0, g.read());
    g.write(0);
    g.write(1);
    try std.testing.expectEqual(8, g.read());
    g.write(4);
    try std.testing.expectEqual(0, g.read());
    g = .{ .gyro = true, .rotation = 0xa4c1 };
    g.write(1);
    g.rotation = 0;
    var word: u16 = 0;
    for (0..16) |_| {
        g.write(2);
        g.write(0);
        word = word << 1 | (g.read() >> 2);
    }
    try std.testing.expectEqual(0xa4c1, word);
}

fn clock(dev: *Mbc7, ram: []u8, word: u16, n: usize) u16 {
    var result: u16 = 0;
    for (0..n) |i| {
        const v: u8 = 0x80 | @as(u8, @intCast((word >> @as(u4, @intCast(n - i - 1))) & 1)) << 1;
        dev.write(0xa080, v, ram);
        dev.write(0xa080, v | 0x40, ram);
        result = result << 1 | (dev.read(0xa080) & 1);
    }
    return result;
}

test "cartDevices MBC7 latch and EEPROM commands" {
    var d: Mbc7 = .{ .tilt_y = 0x8123 };
    var ram: [256]u8 = @splat(0xff);
    d.write(0xa000, 0x55, &ram);
    d.write(0xa010, 0xaa, &ram);
    d.tilt_y = 0;
    try std.testing.expectEqual(0x23, d.read(0xa040));
    try std.testing.expectEqual(0x81, d.read(0xa050));
    _ = clock(&d, &ram, 0x57f, 11);
    _ = clock(&d, &ram, 0xabcd, 16);
    try std.testing.expectEqual(0xff, ram[254]);
    _ = clock(&d, &ram, 0x4c0, 11);
    _ = clock(&d, &ram, 0x57f, 11);
    _ = clock(&d, &ram, 0xabcd, 16);
    try std.testing.expectEqual(0xab, ram[254]);
    try std.testing.expectEqual(0xcd, ram[255]);
    _ = clock(&d, &ram, 0x67f, 11);
    try std.testing.expectEqual(0xabcd, clock(&d, &ram, 0, 16));
    d.write(0xa080, 0, &ram);
    _ = clock(&d, &ram, 0x77f, 11);
    try std.testing.expectEqual(0xff, ram[255]);
    _ = clock(&d, &ram, 0x440, 11);
    _ = clock(&d, &ram, 0x1234, 16);
    try std.testing.expectEqual(0x12, ram[0]);
    try std.testing.expectEqual(0x34, ram[255]);
    _ = clock(&d, &ram, 0x480, 11);
    try std.testing.expectEqual(0xff, ram[0]);
}

fn send(p: *Printer, cmd: u8, compressed: u8, data: []const u8, corrupt: bool) !u8 {
    var sum: u16 = @intFromBool(corrupt);
    _ = p.transfer(0x88);
    _ = p.transfer(0x33);
    for ([_]u8{ cmd, compressed, @truncate(data.len), @truncate(data.len >> 8) }) |v| {
        sum +%= v;
        _ = p.transfer(v);
    }
    for (data) |v| {
        sum +%= v;
        _ = p.transfer(v);
    }
    _ = p.transfer(@truncate(sum));
    _ = p.transfer(@truncate(sum >> 8));
    try std.testing.expectEqual(0x81, p.transfer(0));
    return p.transfer(0);
}

test "cartDevices printer packet integrity, RLE, print and status" {
    var p: Printer = .{};
    try std.testing.expectEqual(0, try send(&p, 1, 0, &.{}, false));
    try std.testing.expectEqual(1, try send(&p, 4, 0, &.{ 1, 2 }, true));
    try std.testing.expectEqual(0x10, try send(&p, 4, 1, &.{ 0x80, 3, 1 }, false));
    try std.testing.expectEqual(0, p.used);
    const strip = [_]u8{ 1, 0x80, 0x40, 0xff, 0, 0xff, 0, 0xff, 0, 0xff, 0, 0xf8, 0 };
    try std.testing.expectEqual(8, try send(&p, 4, 1, &strip, false));
    try std.testing.expectEqual(640, p.used);
    try std.testing.expectEqual(6, try send(&p, 2, 0, &.{ 1, 0, 0xe4, 0x40 }, false));
    try std.testing.expectEqual(16, p.height);
    try std.testing.expectEqual(1, p.pixel(0, 0));
    try std.testing.expectEqual(2, p.pixel(1, 0));
    try std.testing.expectEqual(4, try send(&p, 15, 0, &.{}, false));
    try std.testing.expectEqual(0, try send(&p, 15, 0, &.{}, false));
}
