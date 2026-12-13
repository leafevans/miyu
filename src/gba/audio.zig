// SPDX-License-Identifier: MPL-2.0

const std = @import("std");
const Self = @This();

const Fifo = struct {
    data: [32]i8 = @splat(0),
    head: u5 = 0,
    len: u8 = 0,
    sample: i8 = 0,

    fn push(self: *Fifo, value: u8) void {
        if (self.len == self.data.len) return;
        self.data[self.head +% @as(u5, @truncate(self.len))] = @bitCast(value);
        self.len += 1;
    }

    fn consume(self: *Fifo, count: u32) void {
        // Only the last sample is audible after a batch. Hold it on underrun.
        const n: u8 = @intCast(@min(count, self.len));
        if (n == 0) return;
        self.head +%= @truncate(n);
        self.sample = self.data[self.head -% 1];
        self.len -= n;
    }
};

const Psg = @import("../audio.zig");

psg: Psg = .{ .powered = false, .regs = @splat(0) },
fifo: [2]Fifo = @splat(.{}),
enabled: bool = false,
volume: u8 = 0,
routing: u8 = 0,
dac: Psg.Gba = .{},
phase: u2 = 0,

fn address(offset: u16) u16 {
    return switch (offset) {
        0x60 => 0xff10,
        0x62...0x65 => 0xff11 + (offset - 0x62),
        0x68, 0x69 => 0xff16 + (offset - 0x68),
        0x6c, 0x6d => 0xff18 + (offset - 0x6c),
        0x70 => 0xff1a,
        0x72...0x75 => 0xff1b + (offset - 0x72),
        0x78, 0x79 => 0xff20 + (offset - 0x78),
        0x7c, 0x7d => 0xff22 + (offset - 0x7c),
        0x80, 0x81 => 0xff24 + (offset - 0x80),
        else => 0,
    };
}

pub fn read(self: *Self, offset: u16) u8 {
    const mask: u8 = switch (offset) {
        0x60 => 0x7f,
        0x62, 0x68 => 0xc0,
        0x63, 0x69, 0x79, 0x7c, 0x81 => 0xff,
        0x65, 0x6d, 0x75, 0x7d => 0x40,
        0x70 => return self.dac.control,
        0x73 => return self.dac.volume,
        0x80 => 0x77,
        0x82 => return self.volume,
        0x83 => return self.routing,
        0x84 => return self.psg.read(0xff26) & 0x8f,
        0x88 => return @truncate(self.dac.bias),
        0x89 => return @truncate(self.dac.bias >> 8),
        0x90...0x9f => return self.dac.cpu_wave[offset - 0x90],
        else => return 0,
    };
    return self.psg.read(address(offset)) & mask;
}

pub fn write(self: *Self, offset: u16, v: u8) void {
    switch (offset) {
        0x82 => self.volume = v & 0x0f,
        0x83 => {
            self.routing = v & 0x77;
            if (v & 0x08 != 0) self.fifo[0] = .{};
            if (v & 0x80 != 0) self.fifo[1] = .{};
        },
        0x84 => {
            self.enabled = v & 0x80 != 0;
            self.psg.write(0xff26, v & 0x80);
            if (!self.enabled) {
                self.volume = 0;
                self.dac.select(&self.psg, 0);
                self.dac.volume = 0;
            }
        },
        0x88 => self.dac.bias = (self.dac.bias & 0xff00) | (v & 0xfe),
        0x89 => self.dac.bias = (self.dac.bias & 0xff) | (@as(u16, v & 0xc3) << 8),
        0x90...0x9f => self.dac.cpu_wave[offset - 0x90] = v,
        0xa0...0xa7 => self.fifo[(offset - 0xa0) / 4].push(v),
        else => {
            if (!self.enabled) return;
            const addr = address(offset);
            if (addr == 0) return;
            if (offset == 0x70) {
                // The CPU sees the bank opposite the one played by channel 3.
                self.dac.select(&self.psg, v);
                self.psg.write(addr, v & 0x80);
            } else if (offset == 0x73) {
                self.dac.volume = v & 0xe0;
                self.psg.write(addr, v & 0x60);
            } else {
                self.psg.write(addr, if (offset == 0x80) v & 0x77 else v);
            }
        },
    }
}

pub fn overflow(self: *Self, timer: usize, count: u32) u2 {
    if (!self.enabled or timer > 1 or count == 0) return 0;
    var requests: u2 = 0;
    for (&self.fifo, 0..) |*channel, i| {
        const route = self.routing >> @intCast(i * 4);
        if (route & 3 == 0 or (route >> 2) & 1 != timer) continue;
        channel.consume(count);
        if (channel.len <= 16) requests |= @as(u2, 1) << @intCast(i);
    }
    return requests;
}

fn mix(self: *const Self) [2]i32 {
    var stereo: [2]i32 = .{ 0, 0 };
    if (!self.enabled) return stereo;
    for (self.fifo, 0..) |channel, i| {
        const route = self.routing >> @intCast(i * 4);
        const full = self.volume & (@as(u8, 4) << @intCast(i)) != 0;
        const pcm = @as(i32, channel.sample) * @as(i32, if (full) 256 else 128);
        if (route & 2 != 0) stereo[0] += pcm;
        if (route & 1 != 0) stereo[1] += pcm;
    }
    return stereo;
}

pub fn tick(self: *Self, cycles: u8) void {
    const total = @as(u16, cycles) + self.phase;
    self.phase = @truncate(total);
    if (total < 4) return;
    const dots = total >> 2;
    if (!self.psg.sampleDue(dots)) {
        self.psg.tickWithGba(dots, 0, 0, &self.dac);
        return;
    }
    const pcm = self.mix();
    self.psg.psg_shift = 2 -| @as(u2, @truncate(self.volume));
    self.psg.tickWithGba(dots, pcm[0], pcm[1], &self.dac);
}

pub fn drain(self: *Self, out: [][2]i16) usize {
    return self.psg.drain(out);
}

test "GBA masks PSG readback and swaps wave banks" {
    var a: Self = .{};
    a.write(0x90, 0x12);
    a.write(0x84, 0x80);
    a.write(0x62, 0xff);
    a.write(0x70, 0xc0);
    a.write(0x90, 0x34);
    try std.testing.expectEqual(0xc0, a.read(0x62));
    try std.testing.expectEqual(0x12, a.psg.read(0xff30));
    a.write(0x70, 0x80);
    try std.testing.expectEqual(0x12, a.read(0x90));
    try std.testing.expectEqual(0x34, a.psg.read(0xff30));
    a.write(0x84, 0);
    try std.testing.expectEqual(0, a.read(0x62));
    try std.testing.expectEqual(2, a.read(0x89));
}

test "64-sample wave swaps the CPU bank at wrap and honors forced volume" {
    var a: Self = .{};
    a.write(0x84, 0x80);
    a.write(0x80, 0x77);
    a.write(0x81, 0x44);
    a.write(0x82, 2);
    for (0x90..0xa0) |addr| a.write(@intCast(addr), 0xff);
    a.write(0x70, 0xa0);
    a.write(0x73, 0x80);
    a.write(0x74, 0xff);
    a.write(0x75, 0x87);
    a.tick(255);
    try std.testing.expectEqual(0xa0, a.read(0x70));
    a.tick(1);
    try std.testing.expectEqual(0xe0, a.read(0x70));
    try std.testing.expectEqual(0, a.read(0x90));
    a.write(0x90, 0x12);
    a.tick(96);
    try std.testing.expectEqual([2]i16{ 5632, 5632 }, a.psg.samples[0]);
    a.tick(160);
    try std.testing.expectEqual(0xa0, a.read(0x70));
    try std.testing.expectEqual(0x12, a.psg.wave[0]);
    a.write(0x70, 0x80);
    a.tick(255);
    a.tick(1);
    try std.testing.expectEqual(0x80, a.read(0x70));
}

test "SOUNDBIAS quantizes signed stereo and clips before removing bias" {
    var a: Self = .{};
    a.write(0x84, 0x80);
    a.write(0x83, 0x12);
    a.fifo[0].sample = 7;
    a.fifo[1].sample = -7;
    for ([_]i16{ 896, 768, 512, 0 }, 0..) |positive, i| {
        a.write(0x89, 2 | (@as(u8, @intCast(i)) << 6));
        a.tick(176);
        a.tick(176);
        try std.testing.expectEqual([2]i16{ positive, if (i == 0) -896 else -1024 }, a.psg.samples[i]);
    }
    a.write(0x89, 0);
    a.tick(176);
    a.tick(176);
    try std.testing.expectEqual([2]i16{ 896, 0 }, a.psg.samples[4]);
}

test "GBA FIFO half-full DMA requests, wraparound and reset" {
    var a: Self = .{};
    a.write(0x84, 0x80);
    a.write(0x83, 0x31);
    for (0..32) |i| a.write(0xa0, @intCast(i));
    a.write(0xa0, 99);
    try std.testing.expectEqual(2, a.overflow(0, 15));
    try std.testing.expectEqual(3, a.overflow(0, 1));
    try std.testing.expectEqual(15, a.fifo[0].sample);
    a.write(0xa3, 0xff);
    try std.testing.expectEqual(3, a.overflow(0, 17));
    try std.testing.expectEqual(-1, a.fifo[0].sample);
    a.write(0x83, 0x39);
    try std.testing.expectEqual(0x31, a.read(0x83));
    try std.testing.expectEqual(0, a.fifo[0].sample);
}

test "GBA Direct Sound timers, signed stereo and fractional clock" {
    var a: Self = .{};
    a.write(0x83, 0x52);
    a.write(0xa0, 0x80);
    a.write(0xa4, 0x40);
    try std.testing.expectEqual(0, a.overflow(0, 1));
    a.write(0x84, 0x80);
    a.write(0x82, 4);
    try std.testing.expectEqual(1, a.overflow(0, 1));
    try std.testing.expectEqual(2, a.overflow(1, 1));
    try std.testing.expectEqual([2]i32{ -32768, 8192 }, a.mix());
    a.tick(255);
    a.tick(1);
    try std.testing.expectEqual(0, a.phase);
    for (0..64) |_| a.tick(128);
    var frames: [64][2]i16 = undefined;
    try std.testing.expect(a.drain(&frames) > 0);
}
