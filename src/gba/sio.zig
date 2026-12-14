// SPDX-License-Identifier: MPL-2.0

const std = @import("std");
const Self = @This();

linked: bool = false,
multi: [8]u8 = @splat(0xff),
data: [4]u8 = @splat(0),
send: [2]u8 = @splat(0),
control: u8 = 0,
config: u8 = 0,
gpio: u8 = 0,
rcnt: u8 = 0x80,
joycnt: u8 = 0,
joystat: u8 = 0,
remaining: u16 = 0,

const Mode = enum(u2) { normal8, normal32, multi, uart };

fn mode(self: *const Self) Mode {
    return @fromBackingInt(@intCast(@as(u2, @truncate(self.config >> 4))));
}

fn pins(self: *const Self) u8 {
    // GPIO inputs float high. Other modes drive the pins independently
    // of the GPIO output latch.
    if (self.rcnt & 0x80 != 0) {
        if (self.rcnt & 0x40 != 0) return 0x0c;
        return (self.gpio | ~(self.gpio >> 4)) & 0x0f;
    }
    return switch (self.mode()) {
        .normal8, .normal32 => 0x05 | (self.control & 8),
        .multi, .uart => 0x0f,
    };
}

pub fn read(self: *Self, offset: u16) u8 {
    if (self.linked) {
        if (self.mode() == .multi and offset >= 0x120 and offset <= 0x127) return self.multi[offset - 0x120];
        if (offset == 0x128 and self.mode() != .uart) return self.control;
    }
    return switch (offset) {
        0x120...0x123 => if (self.mode() == .normal32) self.data[offset - 0x120] else 0,
        0x128 => self.control | switch (self.mode()) {
            .normal8, .normal32 => @as(u8, 0x04), // SI pulled high
            .multi => @as(u8, 0x0c), // No linked master
            .uart => @as(u8, 0x20), // Receive buffer empty
        },
        0x129 => self.config,
        0x12a, 0x12b => if (self.mode() == .uart) 0 else self.send[offset - 0x12a],
        0x134 => (self.gpio & 0xf0) | self.pins(),
        0x135 => self.rcnt,
        0x140 => self.joycnt,
        0x158 => self.joystat,
        // No peer supplies multiplayer or JoyBus receive data.
        else => 0,
    };
}

pub fn write(self: *Self, offset: u16, v: u8) void {
    switch (offset) {
        0x120...0x123 => if (self.mode() == .normal32) {
            self.data[offset - 0x120] = v;
        },
        0x128 => {
            const changed = self.control ^ v;
            self.control = v & 0x8f;
            if (changed & 0x83 != 0) self.updateClock();
        },
        0x129 => {
            const changed = self.config ^ v;
            self.config = v & 0x7f;
            // The bus may deliver START before the mode byte.
            if (changed & 0x30 != 0) self.updateClock();
        },
        0x12a, 0x12b => if (self.mode() != .uart) {
            self.send[offset - 0x12a] = v;
        },
        0x134 => self.gpio = v,
        0x135 => {
            const changed = self.rcnt ^ v;
            self.rcnt = v & 0xc1;
            if (changed & 0xc0 != 0) self.updateClock();
        },
        0x140 => self.joycnt = v & 0x40,
        0x154...0x157 => self.joystat |= 8,
        0x158 => self.joystat = (self.joystat & 8) | (v & 0x30),
        else => {},
    }
}

fn updateClock(self: *Self) void {
    self.remaining = 0;
    if (self.rcnt & 0x80 != 0 or self.control & 0x81 != 0x81) return;
    const bits: u16 = switch (self.mode()) {
        .normal8 => 8,
        .normal32 => 32,
        .multi, .uart => return,
    };
    const clocks_per_bit: u16 = if (self.control & 2 != 0) 8 else 64;
    self.remaining = bits * clocks_per_bit;
}

pub fn tick(self: *Self, cycles: u8) bool {
    if (self.remaining == 0) return false;
    self.remaining -|= cycles;
    if (self.remaining != 0) return false;

    self.control &= ~@as(u8, 0x80);
    // Unconnected SI shifts in ones.
    if (self.mode() == .normal32) {
        self.data = @splat(0xff);
    } else {
        self.send[0] = 0xff;
    }
    return self.config & 0x40 != 0;
}

test "serial register masks and disconnected pins" {
    var sio: Self = .{};
    for ([_]u8{ 0, 0x10, 0x20, 0x30, 0, 0 }, [_]u8{ 0, 0, 0, 0, 0x80, 0xc0 }, [_]u8{ 0xf5, 0xf5, 0xff, 0xff, 0xff, 0xfc }) |config, rcnt, pins_low| {
        sio.write(0x135, rcnt | 0x3f);
        sio.write(0x134, 0xff);
        sio.write(0x129, config | 0xcf);
        try std.testing.expectEqual(pins_low, sio.read(0x134));
        try std.testing.expectEqual(rcnt | 1, sio.read(0x135));
        try std.testing.expectEqual(config | 0x4f, sio.read(0x129));
        sio.write(0x128, 0xff);
        try std.testing.expectEqual(@as(u8, if (config == 0x30) 0xaf else 0x8f), sio.read(0x128));
        sio.write(0x128, 0);
    }
    sio.write(0x140, 0xff);
    try std.testing.expectEqual(0x40, sio.read(0x140));
    sio.write(0x154, 0xff);
    sio.write(0x158, 0xff);
    try std.testing.expectEqual(0, sio.read(0x154));
    try std.testing.expectEqual(0x38, sio.read(0x158));
}

test "normal internal clocks finish exactly once at both widths and rates" {
    for ([_]u8{ 0, 0, 0x10, 0x10 }, [_]u8{ 1, 3, 1, 3 }, [_]u16{ 512, 64, 2048, 256 }) |width, clock, cycles| {
        var sio: Self = .{};
        sio.write(0x135, 0);
        sio.write(0x128, clock | 0x80);
        sio.write(0x129, width | 0x40);
        for (1..cycles) |_| try std.testing.expect(!sio.tick(1));
        try std.testing.expect(sio.read(0x128) & 0x80 != 0);
        try std.testing.expect(sio.tick(1));
        try std.testing.expect(sio.read(0x128) & 0x80 == 0);
        try std.testing.expectEqual(0xff, sio.read(if (width == 0) 0x12a else 0x123));
        try std.testing.expect(!sio.tick(255));
    }
}

test "unclocked transfers wait, clearing start cancels, IRQ is optional" {
    var sio: Self = .{};
    sio.write(0x135, 0);
    sio.write(0x129, 0x40);
    sio.write(0x128, 0x82);
    try std.testing.expect(!sio.tick(255));
    try std.testing.expect(sio.read(0x128) & 0x80 != 0);
    sio.write(0x128, 0x83);
    try std.testing.expect(!sio.tick(32));
    sio.write(0x128, 3);
    try std.testing.expect(!sio.tick(64));
    try std.testing.expectEqual(0, sio.read(0x12a));
    sio.write(0x129, 0);
    sio.write(0x128, 0x83);
    try std.testing.expect(!sio.tick(100));
    try std.testing.expectEqual(0xff, sio.read(0x12a));
}
