// SPDX-License-Identifier: MPL-2.0

const std = @import("std");
const m = @import("../root.zig");
const Self = @This();

core: *m.Core,
history: ?m.Rewind,
slots: m.Slots,
movie: m.Input.Movie,
input: m.Input = .{},
cheats: m.Cheats = .{},
paused: bool = false,
frame: u64 = 0,
autosave_interval: u64 = 0,
mode: enum { live, record, playback } = .live,
speed: enum { quarter, half, normal, double, quadruple } = .normal,
phase: u8 = 0,

/// Borrows one initialized core. A zero budget disables rewind.
pub fn init(allocator: std.mem.Allocator, core: *m.Core, budget: usize) !Self {
    return .{ .core = core, .history = if (budget == 0) null else try .init(allocator, budget), .slots = .init(allocator), .movie = .init(allocator) };
}

pub fn deinit(self: *Self) void {
    if (self.history) |*h| h.deinit();
    self.slots.deinit();
    self.movie.deinit();
}

/// Advance one emulated frame, even when paused.
pub fn step(self: *Self, keys: u16) !void {
    const resolved = if (self.mode == .playback) self.movie.keysAt(self.frame) else self.input.resolve(self.frame, keys);
    if (self.history) |*h| try h.push(self.core);
    if (self.mode == .record) try self.movie.record(self.frame, resolved);
    self.core.setKeys(resolved);
    self.cheats.apply(self.core);
    _ = try self.core.runFrame();
    self.frame += 1;
    _ = try self.slots.autosave(self.core, self.frame, self.autosave_interval);
}

/// One host refresh. Change presentation speed, never hardware clocks.
pub fn tick(self: *Self, keys: u16) !u8 {
    if (self.paused) return 0;
    self.phase += switch (self.speed) {
        .quarter => @as(u8, 1),
        .half => 2,
        .normal => 4,
        .double => 8,
        .quadruple => 16,
    };
    const n = self.phase / 4;
    self.phase %= 4;
    for (0..n) |_| try self.step(keys);
    return n;
}

fn seek(self: *Self, frame: u64) void {
    self.phase = 0;
    self.frame = frame;
    if (self.mode == .record) self.movie.truncateFrom(frame);
}

pub fn back(self: *Self) !void {
    if (self.history) |*h| try h.pop(self.core) else return error.RewindDisabled;
    self.seek(self.frame - 1);
}

pub fn save(self: *Self, slot: usize) !void {
    try self.slots.save(self.core, slot, self.frame);
}

pub fn restore(self: *Self, slot: usize) !void {
    const frame = try self.slots.load(self.core, slot);
    if (self.history) |*h| h.clear();
    self.seek(frame);
}

test "MBC7 register enables and tilt latch" {
    const a = std.testing.allocator;
    const core = try a.create(m.Core);
    defer a.destroy(core);
    var rom: [32768]u8 = @splat(0);
    rom[0x147] = 0x22;
    core.* = try .init(.gbc, &rom);
    const b = &core.gb.bus;
    try std.testing.expectEqual(256, core.saveSize());
    b.write(0, 10);
    try std.testing.expectEqual(0xff, b.read(0xa020));
    b.write(0x4000, 0x40);
    b.mbc7.tilt_x = 0x8271;
    b.write(0xa000, 0x55);
    b.write(0xa010, 0xaa);
    try std.testing.expectEqual(0x71, b.read(0xa020));
    try std.testing.expectEqual(0x82, b.read(0xa030));
}

test "printer receives serial bytes only after transfer completion" {
    const a = std.testing.allocator;
    const core = try a.create(m.Core);
    defer a.destroy(core);
    const rom: [32768]u8 = @splat(0);
    core.* = try .init(.gb, &rom);
    const b = &core.gb.bus;
    b.printer.enabled = true;
    b.write(0xff01, 0x88);
    b.write(0xff02, 0x81);
    try std.testing.expect(b.printer.phase == .sync);
    for (0..32) |_| b.tick(128);
    try std.testing.expect(b.printer.phase == .magic and b.read(0xff0f) & 8 != 0);
}

test "solar sensor drives only input pins" {
    const a = std.testing.allocator;
    const core = try a.create(m.Core);
    defer a.destroy(core);
    core.* = try .init(.gba, &.{ 0, 0, 0, 0 });
    const b = &core.gba.bus;
    b.gpio.solar = true;
    b.gpio.light = 1;
    b.write16(0x080000c8, 1);
    b.write16(0x080000c6, 7);
    b.write16(0x080000c4, 2);
    try std.testing.expectEqual(2, b.read16(0x080000c4));
    b.write16(0x080000c4, 1);
    try std.testing.expectEqual(9, b.read16(0x080000c4));
}

test "session speed, rewind branch and automatic slot" {
    const a = std.testing.allocator;
    const core = try a.create(m.Core);
    defer a.destroy(core);
    core.* = try .init(.gba, &.{ 0xfe, 0xff, 0xff, 0xea });
    var s = try Self.init(a, core, 2 * 1024 * 1024);
    defer s.deinit();
    s.mode = .record;
    s.paused = true;
    try std.testing.expectEqual(0, try s.tick(0));
    try s.step(1);
    try s.save(1);
    s.paused = false;
    s.autosave_interval = 2;
    s.speed = .half;
    try std.testing.expectEqual(0, try s.tick(0));
    try std.testing.expectEqual(1, try s.tick(2));
    try s.back();
    try s.step(4);
    try std.testing.expectEqual(4, s.movie.keysAt(1));
    try s.restore(1);
    try std.testing.expectEqual(1, s.frame);
    try s.restore(0);
    try std.testing.expectEqual(2, s.frame);
    try std.testing.expectError(error.RewindEmpty, s.back());
}
