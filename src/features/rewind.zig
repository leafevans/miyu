// SPDX-License-Identifier: MPL-2.0
//! Byte-budgeted rewind history of Core snapshots. Only the newest snapshot is
//! stored whole; earlier checkpoints are reverse patches, so a failed restore
//! leaves both the core and the history untouched. Buffers belong to the
//! history's allocator.
const std = @import("std");
const Core = @import("../core.zig").Core;
const Self = @This();

allocator: std.mem.Allocator,
budget: usize,
latest: []u8 = &.{},
patches: std.DoublyLinkedList = .{},
patch_bytes: usize = 0,

/// The budget in bytes covers retained snapshots, reverse patches and list
/// nodes. Temporary serialization and restore buffers are separate.
pub fn init(allocator: std.mem.Allocator, budget: usize) !Self {
    return .{ .allocator = allocator, .budget = budget };
}

/// Frees every retained snapshot and patch.
pub fn deinit(self: *Self) void {
    self.clear();
    self.* = undefined;
}

/// Drops all retained snapshots and patches, leaving the budget unchanged.
/// Later pops return `error.RewindEmpty` until push is called again.
pub fn clear(self: *Self) void {
    while (self.patches.popFirst()) |node| self.release(node);
    self.allocator.free(self.latest);
    self.latest = &.{};
}

fn release(self: *Self, node: *std.DoublyLinkedList.Node) void {
    const patch: *Patch = @fieldParentPtr("node", node);
    self.patch_bytes -= @sizeOf(Patch) + patch.data.len;
    self.allocator.free(patch.data);
    self.allocator.destroy(patch);
}

/// Captures the current state before running a frame. The caller must clear the
/// history when changing cartridges. Returns `error.RewindBudgetTooSmall` when a
/// snapshot or patch cannot fit the budget.
pub fn push(self: *Self, core: *const Core) !void {
    const next = try core.saveState(self.allocator);
    errdefer self.allocator.free(next);
    if (next.len > self.budget) return error.RewindBudgetTooSmall;

    const room = self.budget - next.len;
    if (self.latest.len != 0 and room >= @sizeOf(Patch)) {
        const bytes = try diff(self.allocator, self.latest, next);
        errdefer self.allocator.free(bytes);
        if (bytes.len <= room - @sizeOf(Patch)) {
            const patch = try self.allocator.create(Patch);
            patch.* = .{ .old_len = self.latest.len, .data = bytes };
            const cost = @sizeOf(Patch) + bytes.len;
            while (self.patch_bytes > room - cost) self.release(self.patches.popFirst().?);
            self.patches.append(&patch.node);
            self.patch_bytes += cost;
            self.allocator.free(self.latest);
            self.latest = next;
            return;
        }
        self.allocator.free(bytes);
    }
    // Without the newest snapshot no earlier patch can be applied, so drop the
    // chain and keep this snapshot as the new base.
    self.clear();
    self.latest = next;
}

/// Restores the previous checkpoint, then frees the consumed snapshot. A failed
/// core.loadState leaves the history unchanged. Returns `error.RewindEmpty` when
/// no checkpoint is retained.
pub fn pop(self: *Self, core: *Core) !void {
    if (self.latest.len == 0) return error.RewindEmpty;
    const previous: []u8 = if (self.patches.last) |node| blk: {
        const patch: *Patch = @fieldParentPtr("node", node);
        break :blk try patch.restore(self.allocator, self.latest);
    } else &.{};
    errdefer self.allocator.free(previous);
    try core.loadState(self.allocator, self.latest);
    if (self.patches.popLast()) |node| self.release(node);
    self.allocator.free(self.latest);
    self.latest = previous;
}

// Each run holds a u32 offset, a u32 size and the old bytes of changed 32-byte
// blocks. A shorter new snapshot records the missing tail as changed, so
// reversing a patch cannot increase total retained bytes.
const block = 32;
const Patch = struct {
    node: std.DoublyLinkedList.Node = .{},
    old_len: usize,
    data: []u8,

    fn restore(self: *const Patch, allocator: std.mem.Allocator, current: []const u8) ![]u8 {
        const old = try allocator.alloc(u8, self.old_len);
        const common = @min(old.len, current.len);
        @memcpy(old[0..common], current[0..common]);
        var rest = self.data;
        while (rest.len != 0) {
            const offset = std.mem.readInt(u32, rest[0..4], .little);
            const size = std.mem.readInt(u32, rest[4..8], .little);
            @memcpy(old[offset..][0..size], rest[8..][0..size]);
            rest = rest[8 + size ..];
        }
        return old;
    }
};

fn diff(allocator: std.mem.Allocator, old: []const u8, current: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var start: ?usize = null;
    var i: usize = 0;
    while (i < old.len) {
        const end = @min(i + block, old.len);
        const changed = end > current.len or !std.mem.eql(u8, old[i..end], current[i..end]);
        if (changed and start == null) start = i;
        if (start != null and (!changed or end == old.len)) {
            const from = start.?;
            const to = if (changed) end else i;
            const header = try out.addManyAsSlice(allocator, 8);
            std.mem.writeInt(u32, header[0..4], @intCast(from), .little);
            std.mem.writeInt(u32, header[4..8], @intCast(to - from), .little);
            try out.appendSlice(allocator, old[from..to]);
            start = null;
        }
        i = end;
    }
    return out.toOwnedSlice(allocator);
}

test "branch, variable audio size and failed restore" {
    const a = std.testing.allocator;
    var history = try init(a, 1024 * 1024);
    defer history.deinit();
    var rom: [512]u8 = @splat(0);
    const core = try a.create(Core);
    defer a.destroy(core);
    try core.initInto(.gb, &rom, null);
    core.gb.bus.audio.samples[0] = .{ 4, -7 };
    core.gb.bus.audio.count = 1;
    try history.push(core);
    core.gb.bus.audio.count = 0;
    core.gb.cycles = 2;
    try history.push(core);
    core.gb.cycles = 3;
    rom[0] = 1;
    try std.testing.expectError(error.StateImageMismatch, history.pop(core));
    rom[0] = 0;
    try history.pop(core);
    try std.testing.expectEqual(2, core.gb.cycles);
    core.gb.cycles = 9;
    try history.push(core);
    core.gb.cycles = 10;
    try history.pop(core);
    try std.testing.expectEqual(9, core.gb.cycles);
    try history.pop(core);
    try std.testing.expectEqual(0, core.gb.cycles);
    var out: [1][2]i16 = undefined;
    try std.testing.expectEqual(1, core.drainAudio(&out));
    try std.testing.expectEqual([2]i16{ 4, -7 }, out[0]);
    try std.testing.expectError(error.RewindEmpty, history.pop(core));
}

test "byte budget evicts oldest and clear permits reuse" {
    const a = std.testing.allocator;
    const rom: [512]u8 = @splat(0);
    const core = try a.create(Core);
    defer a.destroy(core);
    try core.initInto(.gba, &rom, null);
    const snapshot = try core.saveState(a);
    defer a.free(snapshot);
    var history = try init(a, snapshot.len + @sizeOf(Patch));
    defer history.deinit();
    try history.push(core);
    core.gba.cycles = 7;
    try history.push(core);
    try history.push(core);
    try history.push(core);
    try std.testing.expectEqual(@sizeOf(Patch), history.patch_bytes);
    for (0..2) |_| {
        core.gba.cycles = 8;
        try history.pop(core);
        try std.testing.expectEqual(7, core.gba.cycles);
    }
    try std.testing.expectError(error.RewindEmpty, history.pop(core));
    try history.push(core);
    history.clear();
    try std.testing.expectError(error.RewindEmpty, history.pop(core));
    try history.push(core);
    core.gba.bus.audio.psg.count = 32;
    @memset(core.gba.bus.audio.psg.samples[0..32], .{ 0, 0 });
    try std.testing.expectError(error.RewindBudgetTooSmall, history.push(core));
    try history.pop(core);
}
