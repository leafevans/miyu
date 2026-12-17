// SPDX-License-Identifier: MPL-2.0
//! Deterministic local cable for the GB/GBC serial port and GBA SIO. Both cores
//! are borrowed and must be advanced only via this object until disconnect. GB
//! serial transfers shift both SB registers on the clock owner's bit edges; GBA
//! transfers remain instruction-interleaved.
const std = @import("std");
const core_module = @import("../../core.zig");
const Core = core_module.Core;
const Frame = core_module.Frame;
const Sio = @import("../../gba/sio.zig");
const Self = @This();
const Multiplayer = @import("multiplayer.zig");
/// Cable schedule shared with Multiplayer; Core snapshots are saved
/// separately in port order.
pub const State = Multiplayer.State;

ports: [2]*Core,
/// Per-port elapsed clock units (GB dots or GBA T-cycles), indexed by port.
elapsed: [2]u64 = .{ 0, 0 },
/// Cycle count both ports have been advanced to by runCycles.
target: u64 = 0,
/// Shared GBA multiplayer transfer state used to drive normal-mode pins.
transfer: Multiplayer.Transfer = .{},

/// Captures the cable schedule only; save each Core separately and restore them
/// in port order.
pub fn saveState(self: *const Self) State {
    return .{
        .count = 2,
        .gba = self.ports[0].* == .gba,
        .elapsed = self.elapsed ++ .{ 0, 0 },
        .target = self.target,
        .transfer = self.transfer,
    };
}

/// Restores a schedule captured by saveState. Returns `error.InvalidLinkState`
/// when the state was taken for a different port count or platform, or its
/// clocks fall outside the tolerated window.
pub fn loadState(self: *Self, state: State) !void {
    try state.validate(2, self.ports[0].* == .gba);
    self.elapsed = state.elapsed[0..2].*;
    self.target = state.target;
    self.transfer = state.transfer;
}

/// Borrows two distinct cores of the same platform. The first machine is player
/// zero in GBA multiplayer mode. Returns `error.InvalidLinkPair` if the ports
/// alias or mix GB/GBC with GBA.
pub fn init(a: *Core, b: *Core) !Self {
    if (a == b or (a.* == .gb) != (b.* == .gb)) return error.InvalidLinkPair;
    var self: Self = .{ .ports = .{ a, b } };
    switch (a.*) {
        .gb => {
            const serial_a = &a.gb.bus.serial;
            const serial_b = &b.gb.bus.serial;
            serial_a.peer = &b.gb.bus;
            serial_b.peer = &a.gb.bus;
            // Both ports already armed an internal-clock transfer before the
            // cable was attached: port zero owns the clock; port one joins as
            // the aligned slave.
            if (serial_a.role == .master and serial_b.role == .master) {
                serial_b.role = .slave;
                serial_b.bits_left = serial_a.bits_left;
                serial_b.outgoing = 0;
                serial_b.next_bit = 0;
                serial_b.remaining = serial_a.remaining;
            }
        },
        .gba => self.syncPins(),
    }
    return self;
}

/// Stops driving the borrowed cores and invalidates this object. Standalone
/// serial register reads resume; an internal-clock transfer may finish
/// unconnected.
pub fn disconnect(self: *Self) void {
    switch (self.ports[0].*) {
        .gb => for (self.ports) |port| {
            const s = &port.gb.bus.serial;
            s.peer = null;
            if (s.role != .master) {
                s.role = .idle;
                s.bits_left = 0;
                s.outgoing = 0;
                s.remaining = 0;
                s.next_bit = 0;
            }
        },
        .gba => for (self.ports) |port| {
            const s = &port.gba.bus.sio;
            s.linked = false;
            if (s.config & 0x30 == 0x20) s.control &= 3;
        },
    }
    self.* = undefined;
}

/// Clock position of the less advanced port.
fn oldestElapsed(self: *const Self) u64 {
    return @min(self.elapsed[0], self.elapsed[1]);
}

/// Step the less advanced machine, breaking ties in port order. GB machine
/// steps already report LCD dots, including when the CPU is in double speed.
pub fn step(self: *Self) !void {
    try self.advancePort();
    self.target = self.oldestElapsed();
}

/// Steps the less advanced port, breaking ties in port order.
fn advancePort(self: *Self) !void {
    const port_index: usize = @intFromBool(self.elapsed[1] < self.elapsed[0]);
    const port = self.ports[port_index];
    const peer = self.ports[port_index ^ 1];
    switch (port.*) {
        .gb => {
            // Serial ports own the cable peer; the clock owner shifts both SB
            // registers on each bit edge within its own bus tick.
            self.elapsed[port_index] += try port.step();
        },
        .gba => {
            self.syncPins();
            const sio = &port.gba.bus.sio;
            const peer_sio = &peer.gba.bus.sio;
            const remaining = sio.remaining;
            const data = sio.data;
            const byte = sio.send[0];
            const cycles = try port.step();
            self.elapsed[port_index] += cycles;
            if (remaining != 0 and remaining <= cycles and sio.remaining == 0 and
                sio.control & 0x81 == 1 and peer_sio.control & 0x81 == 0x80 and
                normalMode(sio) and sameMode(sio, peer_sio))
            {
                if (sio.config & 0x10 != 0) {
                    sio.data = peer_sio.data;
                    peer_sio.data = data;
                } else {
                    sio.send[0] = peer_sio.send[0];
                    peer_sio.send[0] = byte;
                }
                finishTransfer(peer);
            }
            self.syncPins();
        },
    }
}

/// Carry instruction overshoot into the next call instead of accumulating
/// drift when a host divides a frame into small execution budgets.
pub fn runCycles(self: *Self, cycles: u64) !void {
    self.target += cycles;
    while (self.oldestElapsed() < self.target) try self.advancePort();
}

/// Runs both machines to the next frame boundary and returns their frames in
/// port order. A frame is 70224 GB dots or 280896 GBA cycles; the pixels are
/// borrowed until either core steps again.
pub fn runFrame(self: *Self) ![2]Frame {
    const period: u64 = if (self.ports[0].* == .gb) 70224 else 280896;
    try self.runCycles(period - self.target % period);
    return .{ self.ports[0].frame(), self.ports[1].frame() };
}

fn normalMode(sio: *const Sio) bool {
    return sio.rcnt & 0x80 == 0 and sio.config & 0x20 == 0;
}

fn sameMode(a: *const Sio, peer: *const Sio) bool {
    return peer.rcnt & 0x80 == 0 and (a.config ^ peer.config) & 0x30 == 0;
}

/// Clears the transfer-busy bit and raises the SIO IRQ when enabled.
fn finishTransfer(port: *Core) void {
    const bus = &port.gba.bus;
    bus.sio.control &= 0x7f;
    if (bus.sio.config & 0x40 != 0) bus.io[0x202] |= 0x80;
}

fn syncPins(self: *Self) void {
    const first = &self.ports[0].gba.bus.sio;
    const second = &self.ports[1].gba.bus.sio;
    self.transfer.sync(&self.ports, &self.elapsed);
    for ([_]*Sio{ first, second }, [_]*Sio{ second, first }) |sio, peer| {
        if (normalMode(sio)) {
            sio.linked = sameMode(sio, peer);
            sio.control = (sio.control & 0x8b) | ((peer.control & 8) >> 1);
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
        try link.runCycles(m.serial.remaining - 4);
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

test "local cable: GB serial shifts both SB registers at each bit edge" {
    const a = try allocator.create(Core);
    defer allocator.destroy(a);
    const b = try allocator.create(Core);
    defer allocator.destroy(b);
    const rom: [0x150]u8 = @splat(0);
    a.* = try .init(.gb, &rom);
    b.* = try .init(.gb, &rom);
    a.gb.cpu.halted = true;
    b.gb.cpu.halted = true;
    var link = try init(a, b);
    defer link.disconnect();
    const m = &a.gb.bus;
    const p = &b.gb.bus;
    m.write(0xff0f, 0);
    p.write(0xff0f, 0);
    m.write(0xff01, 0xa5);
    p.write(0xff01, 0x3c);
    p.write(0xff02, 0x80);
    m.timer.divider = 508; // normal-clock phase zero: edges at 512, 1024, ...
    m.write(0xff02, 0x81);
    try std.testing.expect(m.serial.remaining == 4096 and m.serial.nextEvent() == 512);
    try std.testing.expect(p.serial.role == .slave and p.serial.remaining == 4096);
    try link.runCycles(1536);
    try std.testing.expect(m.read(0xff01) == 0x29);
    try std.testing.expect(p.read(0xff01) == 0xe5);
    try std.testing.expect(m.read(0xff02) & 0x80 != 0 and p.read(0xff02) & 0x80 != 0);
    try std.testing.expect(m.read(0xff0f) & 8 == 0 and p.read(0xff0f) & 8 == 0);
    try std.testing.expect(m.serial.bits_left == 5 and p.serial.bits_left == 5);
    try link.runCycles(2560);
    try std.testing.expect(m.read(0xff01) == 0x3c);
    try std.testing.expect(p.read(0xff01) == 0xa5);
    try std.testing.expect(m.read(0xff02) & 0x80 == 0 and p.read(0xff02) & 0x80 == 0);
    try std.testing.expect(m.read(0xff0f) & 8 != 0 and p.read(0xff0f) & 8 != 0);
    try std.testing.expect(m.serial.role == .idle and p.serial.role == .idle);
}

test "local cable: simultaneous internal-clock starts elect the first writer" {
    const a = try allocator.create(Core);
    defer allocator.destroy(a);
    const b = try allocator.create(Core);
    defer allocator.destroy(b);
    const rom: [0x150]u8 = @splat(0);
    a.* = try .init(.gb, &rom);
    b.* = try .init(.gb, &rom);
    a.gb.cpu.halted = true;
    b.gb.cpu.halted = true;
    var link = try init(a, b);
    defer link.disconnect();
    const m = &a.gb.bus;
    const p = &b.gb.bus;
    m.write(0xff0f, 0);
    p.write(0xff0f, 0);
    m.write(0xff01, 0x5a);
    p.write(0xff01, 0xc3);
    p.timer.divider = 508;
    p.write(0xff02, 0x81);
    m.write(0xff02, 0x81);
    try std.testing.expect(p.serial.role == .master and m.serial.role == .slave);
    try std.testing.expect(m.read(0xff02) & 0x80 != 0 and p.read(0xff02) & 0x80 != 0);
    try link.runCycles(4096);
    try std.testing.expect(m.read(0xff01) == 0xc3);
    try std.testing.expect(p.read(0xff01) == 0x5a);
    try std.testing.expect(m.read(0xff02) & 0x80 == 0 and p.read(0xff02) & 0x80 == 0);
    try std.testing.expect(m.read(0xff0f) & 8 != 0 and p.read(0xff0f) & 8 != 0);
}

test "local cable: master rewrite restarts and abort stops the clock" {
    const a = try allocator.create(Core);
    defer allocator.destroy(a);
    const b = try allocator.create(Core);
    defer allocator.destroy(b);
    const rom: [0x150]u8 = @splat(0);
    a.* = try .init(.gb, &rom);
    b.* = try .init(.gb, &rom);
    a.gb.cpu.halted = true;
    b.gb.cpu.halted = true;
    var link = try init(a, b);
    defer link.disconnect();
    const m = &a.gb.bus;
    const p = &b.gb.bus;
    m.write(0xff0f, 0);
    p.write(0xff0f, 0);
    m.write(0xff01, 0xa5);
    p.write(0xff01, 0x3c);
    p.write(0xff02, 0x80);
    m.timer.divider = 508;
    m.write(0xff02, 0x81);
    try link.runCycles(1024);
    try std.testing.expect(m.read(0xff01) == 0x94 and p.read(0xff01) == 0xf2);
    m.write(0xff02, 0x81);
    try std.testing.expect(m.serial.bits_left == 8 and p.serial.bits_left == 8 and m.serial.remaining == 4096);
    try link.runCycles(512);
    try std.testing.expect(m.read(0xff01) == 0x29 and p.read(0xff01) == 0xe5);
    m.write(0xff02, 0x00);
    try std.testing.expect(m.serial.role == .idle and p.serial.role == .slave);
    try link.runCycles(4096);
    try std.testing.expect(m.read(0xff01) == 0x29 and p.read(0xff01) == 0xe5);
    try std.testing.expect(m.read(0xff02) & 0x80 == 0 and p.read(0xff02) & 0x80 != 0);
    try std.testing.expect(m.read(0xff0f) & 8 == 0 and p.read(0xff0f) & 8 == 0);
}

test "local cable: GB bit transfer survives link and core snapshots" {
    const a = try allocator.create(Core);
    defer allocator.destroy(a);
    const b = try allocator.create(Core);
    defer allocator.destroy(b);
    const rom: [0x150]u8 = @splat(0);
    a.* = try .init(.gb, &rom);
    b.* = try .init(.gb, &rom);
    a.gb.cpu.halted = true;
    b.gb.cpu.halted = true;
    var link = try init(a, b);
    defer link.disconnect();
    const m = &a.gb.bus;
    const p = &b.gb.bus;
    m.write(0xff0f, 0);
    p.write(0xff0f, 0);
    m.write(0xff01, 0xa5);
    p.write(0xff01, 0x3c);
    p.write(0xff02, 0x80);
    m.timer.divider = 508;
    m.write(0xff02, 0x81);
    try link.runCycles(1024);
    const m_state = try a.saveState(allocator);
    defer allocator.free(m_state);
    const p_state = try b.saveState(allocator);
    defer allocator.free(p_state);
    const link_state = link.saveState();
    try link.runCycles(512);
    try std.testing.expect(m.read(0xff01) == 0x29 and p.read(0xff01) == 0xe5);
    try a.loadState(allocator, m_state);
    try b.loadState(allocator, p_state);
    try link.loadState(link_state);
    try std.testing.expect(m.serial.bits_left == 6 and p.serial.bits_left == 6);
    try std.testing.expect(m.serial.remaining == 3072);
    try std.testing.expect(m.read(0xff01) == 0x94 and p.read(0xff01) == 0xf2);
    try link.runCycles(3072);
    try std.testing.expect(m.read(0xff01) == 0x3c);
    try std.testing.expect(p.read(0xff01) == 0xa5);
    try std.testing.expect(m.read(0xff0f) & 8 != 0 and p.read(0xff0f) & 8 != 0);
}

test "local cable: reset preserves wiring and disconnect lets a master finish unconnected" {
    const a = try allocator.create(Core);
    defer allocator.destroy(a);
    const b = try allocator.create(Core);
    defer allocator.destroy(b);
    const rom: [0x150]u8 = @splat(0);
    a.* = try .init(.gb, &rom);
    b.* = try .init(.gb, &rom);
    var link = try init(a, b);
    var open = true;
    defer if (open) link.disconnect();
    try a.reset(allocator, 0);
    try b.reset(allocator, 0);
    a.gb.cpu.halted = true;
    b.gb.cpu.halted = true;
    const m = &a.gb.bus;
    const p = &b.gb.bus;
    m.write(0xff01, 0x81);
    p.write(0xff01, 0x42);
    p.write(0xff02, 0x80);
    m.timer.divider = 508;
    m.write(0xff02, 0x81);
    try link.runCycles(4096);
    try std.testing.expect(m.read(0xff01) == 0x42 and p.read(0xff01) == 0x81);
    // Disconnect halfway through: the master keeps its clock and shifts in
    // ones; the peer keeps its armed SC but receives no further clocks.
    m.write(0xff0f, 0);
    p.write(0xff0f, 0);
    m.write(0xff01, 0xa5);
    p.write(0xff01, 0x3c);
    p.write(0xff02, 0x80);
    m.timer.divider = 508;
    m.write(0xff02, 0x81);
    try link.runCycles(1024);
    link.disconnect();
    open = false;
    _ = try a.runFrame();
    try std.testing.expect(m.read(0xff01) == 0x3f);
    try std.testing.expect(m.read(0xff02) & 0x80 == 0 and m.read(0xff0f) & 8 != 0);
    try std.testing.expect(p.read(0xff01) == 0xf2);
    try std.testing.expect(p.read(0xff02) & 0x80 != 0 and p.read(0xff0f) & 8 == 0);
}

fn setupGba(core: *Core) !void {
    // The four-byte ROM is `b .`, an endless branch that keeps the CPU in place.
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
    const saved = link.saveState();
    try link.loadState(saved);
    try expect(5755, saved.transfer.deadline.?);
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
    // Multi-mode slots keep last words after detach, like SIOMULTI regs.
    try expect(0x56781234, x.read32(0x04000120));
}
