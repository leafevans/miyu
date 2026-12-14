// Copyright (c) 2013-2015 Jeffrey Pfau
// SPDX-License-Identifier: MPL-2.0
// Dolphin protocol reference: Copyright (c) 2013-2017 Jeffrey Pfau

const std = @import("std");
const Self = @This();

control: u8 = 0,
status: u8 = 0,
rx: [4]u8 = @splat(0),
tx: [4]u8 = @splat(0),

pub const Reply = struct {
    data: [5]u8 = @splat(0),
    len: u8,
    irq: bool,
};

pub fn read(self: *Self, offset: u16) u8 {
    return switch (offset) {
        0x140 => self.control,
        0x150...0x153 => blk: {
            self.status &= ~@as(u8, 2);
            break :blk self.rx[offset - 0x150];
        },
        0x158 => self.status,
        else => 0,
    };
}

pub fn write(self: *Self, offset: u16, v: u8) void {
    switch (offset) {
        0x140 => self.control = (v & 0x40) | (self.control & ~v & 7),
        0x154...0x157 => {
            self.tx[offset - 0x154] = v;
            self.status |= 8;
        },
        0x158 => self.status = (self.status & 0x0a) | (v & 0x30),
        else => {},
    }
}

/// One complete Dolphin data packet, without the separate clock stream.
pub fn command(self: *Self, packet: []const u8) ?Reply {
    if (packet.len == 0) return null;
    const cmd = packet[0];
    if (packet.len != @as(usize, if (cmd == 0x15) 5 else 1)) return null;
    const irq = self.control & 0x40 != 0;
    switch (cmd) {
        0xff, 0x00 => {
            if (cmd == 0xff) self.control |= 1;
            return .{ .data = .{ 0, 4, self.status, 0, 0 }, .len = 3, .irq = irq and cmd == 0xff };
        },
        0x14 => {
            // Sample status before acknowledging the outgoing word.
            const data = self.tx ++ [1]u8{self.status};
            self.status &= ~@as(u8, 8);
            self.control |= 4;
            return .{ .data = data, .len = 5, .irq = irq };
        },
        0x15 => {
            self.rx = packet[1..5].*;
            self.status |= 2;
            self.control |= 2;
            return .{ .data = .{ self.status, 0, 0, 0, 0 }, .len = 1, .irq = irq };
        },
        else => return null,
    }
}

test "Dolphin command lengths, status ordering and independent acknowledgements" {
    var joy: Self = .{};
    try std.testing.expect(!(joy.command(&.{0xff}).?).irq);
    joy.write(0x140, 0x41);
    joy.write(0x158, 0xff);
    for (0..4) |n| joy.write(@intCast(0x154 + n), @intCast(n + 1));
    const poll = joy.command(&.{0}).?;
    try std.testing.expect(!poll.irq);
    try std.testing.expectEqualSlices(u8, &.{ 0, 4, 0x38 }, poll.data[0..poll.len]);
    try std.testing.expect(joy.command(&.{0xff}).?.irq);
    const rx = joy.command(&.{ 0x15, 9, 8, 7, 6 }).?;
    try std.testing.expect(rx.irq);
    try std.testing.expectEqualSlices(u8, &.{0x3a}, rx.data[0..rx.len]);
    joy.write(0x158, 0);
    const tx = joy.command(&.{0x14}).?;
    try std.testing.expect(tx.irq);
    try std.testing.expectEqualSlices(u8, &.{ 1, 2, 3, 4, 10 }, tx.data[0..tx.len]);
    try std.testing.expectEqual(2, joy.read(0x158));
    try std.testing.expectEqual(0x47, joy.read(0x140));
    joy.write(0x140, 0x45);
    try std.testing.expectEqual(0x42, joy.read(0x140));
    try std.testing.expectEqual(6, joy.read(0x153));
    try std.testing.expectEqual(0, joy.read(0x158));
    try std.testing.expectEqual(9, joy.read(0x150));
}

test "invalid JoyBus packets do not change registers" {
    var joy: Self = .{};
    for ([_][]const u8{ &.{}, &.{1}, &.{ 0xff, 0 }, &.{ 0x15, 1, 2, 3 }, &.{ 0x15, 1, 2, 3, 4, 5 } }) |packet| {
        try std.testing.expect(joy.command(packet) == null);
    }
    try std.testing.expectEqualDeep(Self{}, joy);
}
