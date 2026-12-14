// SPDX-License-Identifier: MPL-2.0
//! Deterministic, instruction-interleaved local cable. Both cores are borrowed;
//! advance them only through this object until disconnecting.
const std = @import("std");
const root = @import("../root.zig");
const Core = root.Core;
const Sio = @import("../gba/sio.zig");
const Self = @This();

ports: [2]*Core,
elapsed: [2]u64 = .{ 0, 0 },
target: u64 = 0,
multi_end: ?u64 = null,
multi_data: [4]u8 = undefined,

/// The first machine is player zero in GBA multiplayer mode.
pub fn init(a: *Core, b: *Core) !Self {
    if (a == b or (a.* == .gb) != (b.* == .gb)) return error.InvalidLinkPair;
    var self: Self = .{ .ports = .{ a, b } };
    if (a.* == .gba) self.syncPins();
    return self;
}

/// Restore standalone register reads. Internal clocks can finish unconnected.
pub fn disconnect(self: *Self) void {
    if (self.ports[0].* == .gba) {
        for (self.ports) |port| {
            const s = &port.gba.bus.sio;
            s.linked = false;
            if (s.config & 0x30 == 0x20) s.control &= 3;
        }
    }
    self.* = undefined;
}

fn now(self: *const Self) u64 {
    return @min(self.elapsed[0], self.elapsed[1]);
}

/// Step the less advanced machine, breaking ties in port order. GB machine
/// steps already report LCD dots, including when the CPU is in double speed.
pub fn step(self: *Self) !void {
    try self.advance();
    self.target = self.now();
}

fn advance(self: *Self) !void {
    const i: usize = @intFromBool(self.elapsed[1] < self.elapsed[0]);
    const a = self.ports[i];
    const b = self.ports[i ^ 1];
    switch (a.*) {
        .gb => {
            const master = &a.gb.bus;
            const peer = &b.gb.bus;
            const remaining = master.serial;
            const sent = master.io[1];
            const speed: u1 = @intCast(master.io[0x4d] >> 7);
            const dots = try a.step();
            self.elapsed[i] += dots;
            // The internal clock already raised IF and shifted in open-bus ones.
            if (remaining != 0 and remaining <= @as(u16, dots) << speed and master.serial == 0 and
                master.io[2] & 0x81 == 1 and peer.io[2] & 0x81 == 0x80)
            {
                master.io[1] = peer.io[1];
                peer.io[1] = sent;
                peer.io[2] &= 0x7f;
                peer.io[15] |= 8;
            }
        },
        .gba => {
            self.syncPins();
            const s = &a.gba.bus.sio;
            const p = &b.gba.bus.sio;
            const remaining = s.remaining;
            const data = s.data;
            const byte = s.send[0];
            const cycles = try a.step();
            self.elapsed[i] += cycles;
            if (remaining != 0 and remaining <= cycles and s.remaining == 0 and
                s.control & 0x81 == 1 and p.control & 0x81 == 0x80 and
                normal(s) and sameMode(s, p))
            {
                if (s.config & 0x10 != 0) {
                    s.data = p.data;
                    p.data = data;
                } else {
                    s.send[0] = p.send[0];
                    p.send[0] = byte;
                }
                finish(b);
            }
            self.syncPins();
        },
    }
}

/// Carry instruction overshoot into the next call instead of accumulating
/// drift when a host divides a frame into small execution budgets.
pub fn runCycles(self: *Self, cycles: u64) !void {
    self.target += cycles;
    while (self.now() < self.target) try self.advance();
}

pub fn runFrame(self: *Self) ![2]root.Frame {
    const period: u64 = if (self.ports[0].* == .gb) 70224 else 280896;
    try self.runCycles(period - self.target % period);
    return .{ self.ports[0].frame(), self.ports[1].frame() };
}

fn normal(s: *const Sio) bool {
    return s.rcnt & 0x80 == 0 and s.config & 0x20 == 0;
}

fn sameMode(a: *const Sio, b: *const Sio) bool {
    return b.rcnt & 0x80 == 0 and (a.config ^ b.config) & 0x30 == 0;
}

fn finish(port: *Core) void {
    const bus = &port.gba.bus;
    bus.sio.control &= 0x7f;
    if (bus.sio.config & 0x40 != 0) bus.io[0x202] |= 0x80;
}

fn syncPins(self: *Self) void {
    const a = &self.ports[0].gba.bus.sio;
    const b = &self.ports[1].gba.bus.sio;
    const ready = a.rcnt & 0x80 == 0 and sameMode(a, b);
    const multi = ready and a.config & 0x30 == 0x20;
    if (!multi or a.control & 0x80 == 0) self.multi_end = null;
    if (multi and a.control & 0x80 != 0 and self.multi_end == null) {
        // mGBA GBASIOCyclesPerTransfer, one connected peer, baud 0..3.
        const duration = [_]u16{ 63427, 16241, 10998, 5755 };
        self.multi_end = self.elapsed[0] + duration[a.control & 3];
        self.multi_data = a.send ++ b.send;
        a.multi = @splat(0xff);
        b.multi = @splat(0xff);
    }
    if (self.multi_end) |end| {
        if (self.now() >= end) {
            for (self.ports) |port| {
                port.gba.bus.sio.multi[0..4].* = self.multi_data;
                finish(port);
            }
            self.multi_end = null;
        }
    }
    for ([_]*Sio{ a, b }, [_]*Sio{ b, a }, 0..) |s, peer, id| {
        s.linked = ready and (multi or normal(s));
        if (s.config & 0x30 == 0x20) {
            const role: u8 = if (id == 0) 0 else 0x14;
            const busy: u8 = if (self.multi_end != null) 0x80 else 0;
            s.control = (s.control & 3) | role | busy;
            if (multi) s.control |= 8;
        } else if (normal(s)) {
            s.control = (s.control & 0x8b) | ((peer.control & 8) >> 1);
        }
    }
}

const expect = std.testing.expectEqual;
const allocator = std.testing.allocator;

test "local cable: GB and GBC exchange bytes in both clock directions" {
    const a = try allocator.create(Core);
    defer allocator.destroy(a);
    const b = try allocator.create(Core);
    defer allocator.destroy(b);
    const rom: [0x150]u8 = @splat(0);
    a.* = try .init(.gb, &rom);
    b.* = try .init(.gbc, &rom);
    a.gb.cpu.halted = true;
    b.gb.cpu.halted = true;
    try std.testing.expectError(error.InvalidLinkPair, init(a, a));
    var link = try init(a, b);
    defer link.disconnect();
    for ([_]*Core{ a, b }, [_]*Core{ b, a }, [_]u8{ 0x81, 0x83 }) |tx, rx, sc| {
        const m = &tx.gb.bus;
        const p = &rx.gb.bus;
        m.write(0xff0f, 0);
        p.write(0xff0f, 0);
        m.write(0xff01, 0x42);
        p.write(0xff01, 0x87);
        p.write(0xff02, 0x80);
        m.write(0xff02, sc);
        try link.runCycles(m.serial - 4);
        try expect(0x80, p.read(0xff02) & 0x80);
        try link.runCycles(4);
        try expect(0x87, m.read(0xff01));
        try expect(0x42, p.read(0xff01));
        for ([_]@TypeOf(m){ m, p }) |bus| {
            try expect(0, bus.read(0xff02) & 0x80);
            try expect(8, bus.read(0xff0f) & 8);
        }
    }
    const frames = try link.runFrame();
    try expect(160, frames[1].width);
    try expect(70224, a.gb.cycles);
    try expect(a.gb.cycles, b.gb.cycles);
}

fn setupGba(core: *Core) !void {
    core.* = try .init(.gba, &.{ 0xfe, 0xff, 0xff, 0xea }); // b .
    core.gba.bus.write16(0x04000134, 0);
}

test "local cable: GBA normal 8 and 32 with independent IRQ enables" {
    const a = try allocator.create(Core);
    defer allocator.destroy(a);
    const b = try allocator.create(Core);
    defer allocator.destroy(b);
    try setupGba(a);
    try setupGba(b);
    var link = try init(a, b);
    defer link.disconnect();
    const x = &a.gba.bus;
    const y = &b.gba.bus;
    x.write8(0x0400012a, 0x31);
    y.write8(0x0400012a, 0xac);
    x.write16(0x04000128, 0x4080);
    y.write16(0x04000128, 0x0083);
    try link.runCycles(80);
    try expect(0xac, x.read8(0x0400012a));
    try expect(0x31, y.read8(0x0400012a));
    try expect(0x80, x.read16(0x04000202) & 0x80);
    try expect(0, y.read16(0x04000202) & 0x80);
    x.write16(0x04000202, 0x80);
    x.write16(0x04000128, 0x1000);
    y.write16(0x04000128, 0x5000);
    x.write32(0x04000120, 0x12345678);
    y.write32(0x04000120, 0xabcdef01);
    y.write8(0x04000128, 0x80);
    x.write8(0x04000128, 0x81);
    try link.runCycles(2000);
    try expect(0x80, y.read8(0x04000128) & 0x80);
    try link.runCycles(80);
    try expect(0xabcdef01, x.read32(0x04000120));
    try expect(0x12345678, y.read32(0x04000120));
    try expect(0, x.read16(0x04000202) & 0x80);
    try expect(0x80, y.read16(0x04000202) & 0x80);
}

test "local cable: GBA multiplayer busy, player IDs, receive slots and IRQ" {
    const a = try allocator.create(Core);
    defer allocator.destroy(a);
    const b = try allocator.create(Core);
    defer allocator.destroy(b);
    try setupGba(a);
    try setupGba(b);
    const x = &a.gba.bus;
    const y = &b.gba.bus;
    x.write16(0x04000128, 0x6003);
    y.write16(0x04000128, 0x6003);
    var link = try init(a, b);
    try expect(0x600b, x.read16(0x04000128));
    try expect(0x601f, y.read16(0x04000128));
    x.write16(0x0400012a, 0x1234);
    y.write16(0x0400012a, 0x5678);
    x.write8(0x04000128, 0x83);
    try link.runCycles(5700);
    y.write16(0x0400012a, 0xabcd);
    try expect(0xffff, x.read16(0x04000120));
    try expect(0x80, y.read8(0x04000128) & 0x80);
    try link.runCycles(80);
    for ([_]@TypeOf(x){ x, y }) |bus| {
        try expect(0x56781234, bus.read32(0x04000120));
        try expect(0xffffffff, bus.read32(0x04000124));
        try expect(0, bus.read8(0x04000128) & 0x80);
        try expect(0x80, bus.read16(0x04000202) & 0x80);
    }
    link.disconnect();
    try expect(0, x.read32(0x04000120));
}
