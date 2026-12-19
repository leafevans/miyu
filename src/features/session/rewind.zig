// SPDX-License-Identifier: MPL-2.0
//! Byte-budgeted rewind history of Core snapshots. Only the newest snapshot is
//! stored whole; earlier checkpoints are reverse deltas, so a failed restore
//! leaves both the core and the history untouched. Buffers belong to the
//! history's allocator.
const std = @import("std");
const Core = @import("../../core.zig").Core;
const GbMappers = @import("../../cartridge/mappers.zig");
const Self = @This();

const diff_block_size = 32;

allocator: std.mem.Allocator,
budget: usize,
newest: []u8 = &.{},
patches: std.DoublyLinkedList = .{},
/// Bytes charged to retained deltas, including their list nodes.
delta_bytes: usize = 0,

/// The budget in bytes covers retained snapshots, reverse deltas and list
/// nodes. Temporary serialization and restore buffers are separate.
pub fn init(allocator: std.mem.Allocator, budget: usize) !Self {
    return .{ .allocator = allocator, .budget = budget };
}

/// Frees every retained snapshot and delta.
pub fn deinit(self: *Self) void {
    self.clear();
    self.* = undefined;
}

/// Drops all retained snapshots and deltas, leaving the budget unchanged.
/// Later pops return `error.RewindEmpty` until push is called again.
pub fn clear(self: *Self) void {
    while (self.patches.popFirst()) |node| self.freeDelta(node);
    self.allocator.free(self.newest);
    self.newest = &.{};
}

fn freeDelta(self: *Self, node: *std.DoublyLinkedList.Node) void {
    const delta: *Delta = @fieldParentPtr("node", node);
    self.delta_bytes -= @sizeOf(Delta) + delta.bytes.len;
    self.allocator.free(delta.bytes);
    self.allocator.destroy(delta);
}

/// Captures the current state before running a frame. The caller must clear the
/// history when changing cartridges. Returns `error.RewindBudgetTooSmall` when a
/// snapshot or delta cannot fit the budget.
pub fn push(self: *Self, core: *const Core) !void {
    const snapshot = try core.saveState(self.allocator);
    errdefer self.allocator.free(snapshot);
    if (snapshot.len > self.budget) return error.RewindBudgetTooSmall;

    const room = self.budget - snapshot.len;
    if (self.newest.len != 0 and room >= @sizeOf(Delta)) {
        const bytes = try diffSnapshots(self.allocator, self.newest, snapshot);
        errdefer self.allocator.free(bytes);
        if (bytes.len <= room - @sizeOf(Delta)) {
            const delta = try self.allocator.create(Delta);
            delta.* = .{ .previous_len = self.newest.len, .bytes = bytes };
            const cost = @sizeOf(Delta) + bytes.len;
            while (self.delta_bytes > room - cost) self.freeDelta(self.patches.popFirst().?);
            self.patches.append(&delta.node);
            self.delta_bytes += cost;
            self.allocator.free(self.newest);
            self.newest = snapshot;
            return;
        }
        self.allocator.free(bytes);
    }
    // Without the newest snapshot no earlier delta can be applied, so drop the
    // chain and keep this snapshot as the new base.
    self.clear();
    self.newest = snapshot;
}

/// Restores the previous checkpoint, then frees the consumed snapshot. A failed
/// core.loadState leaves the history unchanged. Returns `error.RewindEmpty` when
/// no checkpoint is retained.
pub fn pop(self: *Self, core: *Core) !void {
    if (self.newest.len == 0) return error.RewindEmpty;
    const restored: []u8 = if (self.patches.last) |node| blk: {
        const delta: *Delta = @fieldParentPtr("node", node);
        break :blk try delta.reconstruct(self.allocator, self.newest);
    } else &.{};
    errdefer self.allocator.free(restored);
    try core.loadState(self.allocator, self.newest);
    if (self.patches.popLast()) |node| self.freeDelta(node);
    self.allocator.free(self.newest);
    self.newest = restored;
}

// Each run holds a u32 offset, a u32 size and the old bytes of changed 32-byte
// blocks. A shorter new snapshot records the missing tail as changed, so
// reversing a delta cannot increase total retained bytes.
const Delta = struct {
    node: std.DoublyLinkedList.Node = .{},
    previous_len: usize,
    bytes: []u8,

    /// Rebuilds the previous snapshot from `current` and this delta's old bytes.
    fn reconstruct(self: *const Delta, allocator: std.mem.Allocator, current: []const u8) ![]u8 {
        const previous = try allocator.alloc(u8, self.previous_len);
        const common = @min(previous.len, current.len);
        @memcpy(previous[0..common], current[0..common]);
        var rest = self.bytes;
        while (rest.len != 0) {
            const offset = std.mem.readInt(u32, rest[0..4], .little);
            const size = std.mem.readInt(u32, rest[4..8], .little);
            @memcpy(previous[offset..][0..size], rest[8..][0..size]);
            rest = rest[8 + size ..];
        }
        return previous;
    }
};

fn diffSnapshots(allocator: std.mem.Allocator, old: []const u8, current: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var start: ?usize = null;
    var i: usize = 0;
    while (i < old.len) {
        const end = @min(i + diff_block_size, old.len);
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
    var history = try init(a, snapshot.len + @sizeOf(Delta));
    defer history.deinit();
    try history.push(core);
    core.gba.cycles = 7;
    try history.push(core);
    try history.push(core);
    try history.push(core);
    try std.testing.expectEqual(@sizeOf(Delta), history.delta_bytes);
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

test "MBC6 flash changes are rewound with the large snapshot" {
    // A v3 MBC6 snapshot carries the whole 1 MiB flash buffer, so the history
    // budget must fit a ~1.5 MiB base plus compact reverse deltas. Restoring a
    // checkpoint must put the old flash bytes back into the caller-owned buffer.
    const a = std.testing.allocator;
    var rom: [0x8000]u8 = @splat(0);
    rom[0x147] = 0x20; // MBC6
    rom[0x149] = 0x03; // 32 KiB RAM
    const flash = try a.create([GbMappers.flash_size]u8);
    defer a.destroy(flash);
    @memset(flash, 0xff);
    const core = try a.create(Core);
    defer a.destroy(core);
    try core.initInto(.gb, &rom, null);
    core.gb.bus.flash = flash;
    const base = try core.saveState(a);
    defer a.free(base);
    try std.testing.expect(base.len > GbMappers.flash_size);
    // Room for one full snapshot plus a few small deltas.
    var history = try init(a, base.len + @sizeOf(Delta) + 4096);
    defer history.deinit();

    try history.push(core); // A0: erased flash
    flash[0x0123] = 0x11;
    try history.push(core); // A
    flash[0x0123] = 0x22;
    flash[flash.len - 1] = 0x33;
    try history.push(core); // B
    flash[0x0123] = 0x44;
    try history.push(core); // C
    try std.testing.expect(history.delta_bytes > 0 and history.delta_bytes < 4096);

    // pop() restores the newest checkpoint first, then its predecessors.
    try history.pop(core); // C: 0x44 / last 0x33
    try std.testing.expectEqual(@as(u8, 0x44), flash[0x0123]);
    try std.testing.expectEqual(@as(u8, 0x33), flash[flash.len - 1]);
    try history.pop(core); // B: 0x22 / last 0x33
    try std.testing.expectEqual(@as(u8, 0x22), flash[0x0123]);
    try std.testing.expectEqual(@as(u8, 0x33), flash[flash.len - 1]);
    try history.pop(core); // A: 0x11 / last 0xff
    try std.testing.expectEqual(@as(u8, 0x11), flash[0x0123]);
    try std.testing.expectEqual(@as(u8, 0xff), flash[flash.len - 1]);
    try history.pop(core); // A0: the erased buffer
    try std.testing.expectEqual(@as(u8, 0xff), flash[0x0123]);
    try std.testing.expect(std.mem.allEqual(u8, flash, 0xff));
    try std.testing.expectError(error.RewindEmpty, history.pop(core));
}
