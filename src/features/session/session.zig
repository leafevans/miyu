// SPDX-License-Identifier: MPL-2.0
//! Host-facing session state: one borrowed Core plus rewind history, save slots,
//! movie input, cheats and presentation speed. The core must outlive the session
//! and is never owned; speed changes pacing only, never hardware clocks.
//! Cheat sets with a PC hook (`Cheats.hook_pc != null`) are not applied per
//! frame: the host owns that set through a `Core.StepHook`, as in the CLI.
const std = @import("std");
const Core = @import("../../core.zig").Core;
const Input = @import("input.zig");
const Rewind = @import("rewind.zig");
const Slots = @import("slots.zig");
const Cheats = @import("../cheats/cheats.zig");
const Self = @This();

/// How key input reaches the core for each frame.
pub const Mode = enum { live, record, playback };
/// Emulated frames per host refresh, from a quarter to quadruple speed.
pub const Speed = enum { quarter, half, normal, double, quadruple };

/// Borrowed machine; the session never frees it.
core: *Core,
/// Rewind history; null when the rewind budget is zero.
rewind: ?Rewind,
/// In-memory save slots; slot zero holds the autosave.
slots: Slots,
/// Recorded input, used when mode is record or playback.
movie: Input.Movie,
/// Host bindings, chords and turbo applied to live input.
input: Input = .{},
/// Cheat set applied to the core before each frame when it has no PC hook.
/// A hooked set is driven by the host's `Core.StepHook` instead; see `step`.
cheats: Cheats = .{},
/// While true, `refresh` returns zero without running frames; `step` still runs one.
paused: bool = false,
/// Index of the next frame to run.
frame: u64 = 0,
/// Minimum frames between autosaves; zero disables autosaving.
autosave_interval: u64 = 0,
/// Whether input is live, being recorded or replayed.
mode: Mode = .live,
/// Emulated frames per host refresh, from a quarter to quadruple.
speed: Speed = .normal,
/// Accumulated quarter-frame remainder used by speed scaling.
phase: u8 = 0,

/// Borrows one initialized core, which must outlive the session. A zero rewind
/// budget in bytes disables rewind.
pub fn init(allocator: std.mem.Allocator, core: *Core, budget: usize) !Self {
    return .{
        .core = core,
        .rewind = if (budget == 0) null else try .init(allocator, budget),
        .slots = .init(allocator),
        .movie = .init(allocator),
    };
}

/// Releases rewind, slot and movie storage. The borrowed core is left untouched.
pub fn deinit(self: *Self) void {
    if (self.rewind) |*rw| rw.deinit();
    self.slots.deinit();
    self.movie.deinit();
}

/// Advances one emulated frame even when paused, recording or replaying input
/// and pushing rewind first. Applies hook-free cheats (`hook_pc == null`) and
/// checks the autosave interval; a PC-hooked set must be applied by the host's
/// step hook (typically `CheatHook`) when `core.pc()` matches its range.
/// A checkpoint that outgrows the rewind budget drops the retained history
/// instead of wedging the session at the current frame.
pub fn step(self: *Self, keys: u16) !void {
    const resolved = if (self.mode == .playback) self.movie.keysAt(self.frame) else self.input.resolve(self.frame, keys);
    if (self.rewind) |*rw| rw.push(self.core) catch |err| switch (err) {
        // A snapshot can grow past the budget (for example a fuller audio
        // queue). Keeping a stale history would be wrong and retrying the
        // same push would fail forever, so forget history and run the frame.
        error.RewindBudgetTooSmall => rw.clear(),
        else => return err,
    };
    if (self.mode == .record) try self.movie.record(self.frame, resolved);
    self.core.setKeys(resolved);
    // A hooked set is gated by the pre-step PC; the host installs a Core step
    // hook for it (see the CLI CheatHook), so never apply it unconditionally
    // here or the hook is bypassed and operations run every frame.
    if (self.cheats.hook_pc == null) self.cheats.apply(self.core);
    _ = try self.core.runFrame();
    self.frame += 1;
    _ = try self.slots.autosave(self.core, self.frame, self.autosave_interval);
}

/// Advances one host refresh and returns how many emulated frames ran; zero when
/// paused. Speed scales presentation pacing, never hardware clocks.
pub fn refresh(self: *Self, keys: u16) !u8 {
    if (self.paused) return 0;
    self.phase += switch (self.speed) {
        .quarter => @as(u8, 1),
        .half => 2,
        .normal => 4,
        .double => 8,
        .quadruple => 16,
    };
    const frames = self.phase / 4;
    self.phase %= 4;
    for (0..frames) |_| try self.step(keys);
    return frames;
}

/// Moves the frame cursor without touching emulated state; recording drops every
/// change at or after the new frame so a later rewind branches cleanly.
fn seekTo(self: *Self, frame: u64) void {
    self.phase = 0;
    self.frame = frame;
    if (self.mode == .record) self.movie.truncateFrom(frame);
}

/// Rewinds one frame. Returns `error.RewindDisabled` when no history exists and
/// `error.RewindEmpty` when the history has no checkpoint.
pub fn back(self: *Self) !void {
    if (self.rewind) |*rw| try rw.pop(self.core) else return error.RewindDisabled;
    // A failed step() can leave a checkpoint pushed while the frame counter is
    // still zero (rewind is pushed before recording/running the frame); stay at
    // frame zero instead of underflowing the u64 cursor.
    self.seekTo(self.frame -| 1);
}

/// Saves the current core state to a slot and records its frame number.
/// Returns `error.InvalidSlot` when slot >= Slots.count.
pub fn save(self: *Self, slot: usize) !void {
    try self.slots.save(self.core, slot, self.frame);
}

/// Restores a slot, clears the rewind history and seeks to the saved frame, so
/// a later back() cannot mix states across the restore. Returns errors from
/// Slots.load.
pub fn restore(self: *Self, slot: usize) !void {
    const frame = try self.slots.load(self.core, slot);
    if (self.rewind) |*rw| rw.clear();
    self.seekTo(frame);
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
    try std.testing.expectEqual(0, try s.refresh(0));
    try s.step(1);
    try s.save(1);
    s.paused = false;
    s.autosave_interval = 2;
    s.speed = .half;
    try std.testing.expectEqual(0, try s.refresh(0));
    try std.testing.expectEqual(1, try s.refresh(2));
    try s.back();
    try s.step(4);
    try std.testing.expectEqual(4, s.movie.keysAt(1));
    try s.restore(1);
    try std.testing.expectEqual(1, s.frame);
    try s.restore(0);
    try std.testing.expectEqual(2, s.frame);
    try std.testing.expectError(error.RewindEmpty, s.back());
}

test "rewind after a failed step at frame zero stays at frame zero" {
    const a = std.testing.allocator;
    const core = try a.create(Core);
    defer a.destroy(core);
    core.* = try .init(.gba, &.{ 0xfe, 0xff, 0xff, 0xea });
    var s = try Self.init(a, core, 1024 * 1024);
    defer s.deinit();
    s.mode = .record;
    // step() pushes the pre-frame snapshot before recording input and running
    // the frame; a failure there leaves one checkpoint with frame still zero.
    try s.rewind.?.push(core);
    try s.movie.record(0, 1);
    try s.back();
    try std.testing.expectEqual(@as(u64, 0), s.frame);
    try std.testing.expectEqual(@as(u16, 0), s.movie.keysAt(0));
}

test "a snapshot larger than the rewind budget does not wedge the session" {
    const a = std.testing.allocator;
    const core = try a.create(Core);
    defer a.destroy(core);
    core.* = try Core.init(.gba, &.{ 0xfe, 0xff, 0xff, 0xea });
    var s = try Self.init(a, core, 64); // smaller than any state snapshot
    defer s.deinit();
    try s.step(0);
    try std.testing.expectEqual(@as(u64, 1), s.frame);
    try std.testing.expectError(error.RewindEmpty, s.back());
    try s.step(0);
    try std.testing.expectEqual(@as(u64, 2), s.frame);
}

test "hooked cheat sets are left to the host step hook" {
    const a = std.testing.allocator;
    const core = try a.create(Core);
    defer a.destroy(core);
    core.* = try .init(.gba, &.{ 0xfe, 0xff, 0xff, 0xea }); // b . at 0x08000000
    var s = try Self.init(a, core, 0);
    defer s.deinit();
    try s.cheats.load(.codebreaker, "10000100 0000\n82000000 FFFF");
    try std.testing.expectEqual(@as(?u32, 0x08000100), s.cheats.hook_pc);
    // The loop never reaches the hooked PC, so nothing may be applied.
    try s.step(0);
    try s.step(0);
    try std.testing.expectEqual(@as(u16, 0), core.gba.bus.read16(0x02000000));
}

test "a host step hook applies a hooked set at its PC" {
    const a = std.testing.allocator;
    const core = try a.create(Core);
    defer a.destroy(core);
    var rom: [0x200]u8 = @splat(0);
    std.mem.writeInt(u32, rom[0..4], 0xea00003e, .little); // b 0x08000100
    std.mem.writeInt(u32, rom[0x100..][0..4], 0xeafffffe, .little); // b .
    core.* = try Core.init(.gba, &rom);
    var s = try Self.init(a, core, 0);
    defer s.deinit();
    try s.cheats.load(.codebreaker, "10000100 0000\n82000000 FFFF");
    const Hook = struct {
        cheats: *const Cheats,
        fn run(ctx: *anyopaque, current: *Core) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (self.cheats.hook_pc) |pc| if (current.pc() == pc) self.cheats.apply(current);
        }
    };
    var hook: Hook = .{ .cheats = &s.cheats };
    core.setStepHook(.{ .context = &hook, .callback = Hook.run });
    try s.step(0);
    try std.testing.expectEqual(@as(u16, 0xffff), core.gba.bus.read16(0x02000000));
}
