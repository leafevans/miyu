// SPDX-License-Identifier: MPL-2.0

const std = @import("std");
const Core = @import("../core.zig").Core;
const Input = @import("input.zig");
const Rewind = @import("rewind.zig");
const Slots = @import("slots.zig");
const Cheats = @import("cheats.zig");
const Self = @This();

core: *Core,
history: ?Rewind,
slots: Slots,
movie: Input.Movie,
input: Input = .{},
cheats: Cheats = .{},
paused: bool = false,
frame: u64 = 0,
autosave_interval: u64 = 0,
mode: enum { live, record, playback } = .live,
speed: enum { quarter, half, normal, double, quadruple } = .normal,
phase: u8 = 0,

/// Borrows one initialized core. A zero budget disables rewind.
pub fn init(allocator: std.mem.Allocator, core: *Core, budget: usize) !Self {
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

test "session speed, rewind branch and automatic slot" {
    const a = std.testing.allocator;
    const core = try a.create(Core);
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
