// SPDX-License-Identifier: MPL-2.0

const std = @import("std");
const Core = @import("../root.zig").Core;
const Frame = @import("../root.zig").Frame;
const Self = @This();

pub const count = 10;
pub const auto_slot = 0;

const Entry = struct {
    state: []u8,
    frame: u64,
    preview: Frame,
};

allocator: std.mem.Allocator,
entries: [count]?Entry = @splat(null),

pub fn init(allocator: std.mem.Allocator) Self {
    return .{ .allocator = allocator };
}

pub fn deinit(self: *Self) void {
    for (0..count) |slot| self.clear(slot) catch unreachable;
}

pub fn clear(self: *Self, slot: usize) !void {
    if (slot >= count) return error.InvalidSlot;
    if (self.entries[slot]) |old| {
        self.allocator.free(old.state);
        self.allocator.free(old.preview.pixels);
        self.entries[slot] = null;
    }
}

fn get(self: *const Self, slot: usize) !Entry {
    if (slot >= count) return error.InvalidSlot;
    return self.entries[slot] orelse error.EmptySlot;
}

/// Borrowed until this slot changes or the store is destroyed.
pub fn thumbnail(self: *const Self, slot: usize) !Frame {
    return (try self.get(slot)).preview;
}

pub fn frameNumber(self: *const Self, slot: usize) !u64 {
    return (try self.get(slot)).frame;
}

fn replace(self: *Self, slot: usize, state: []u8, frame: u64, source: Frame) !void {
    const w = source.width / 4;
    const h = source.height / 4;
    const pixels = try self.allocator.alloc(u16, w * h);
    for (0..h) |y| {
        for (0..w) |x| pixels[y * w + x] = source.pixels[4 * y * source.width + 4 * x];
    }
    self.clear(slot) catch unreachable;
    self.entries[slot] = .{
        .state = state,
        .frame = frame,
        .preview = .{ .width = w, .height = h, .pixels = pixels },
    };
}

pub fn save(self: *Self, core: *const Core, slot: usize, frame: u64) !void {
    if (slot >= count) return error.InvalidSlot;
    const state = try core.saveState(self.allocator);
    errdefer self.allocator.free(state);
    try self.replace(slot, state, frame, core.frame());
}

/// Call after each frame. Zero disables autosaving. Rewinding starts a new interval.
pub fn autosave(self: *Self, core: *const Core, frame: u64, interval: u64) !bool {
    if (interval == 0) return false;
    const last = if (self.entries[auto_slot]) |entry| entry.frame else 0;
    if (frame >= last and frame - last < interval) return false;
    try self.save(core, auto_slot, frame);
    return true;
}

pub fn load(self: *const Self, core: *Core, slot: usize) !u64 {
    const entry = try self.get(slot);
    try core.loadState(self.allocator, entry.state);
    return entry.frame;
}

// MSL1 | frame (LE64) | Core snapshot | BLAKE3 of preceding bytes.
// Regenerate the preview from the validated snapshot instead of storing it twice.
fn digest(data: []const u8) [32]u8 {
    var hash: [32]u8 = undefined;
    std.crypto.hash.Blake3.hash(data, &hash, .{});
    return hash;
}

/// Caller owns the returned bytes. The slot number is not part of the file.
pub fn exportSlot(self: *const Self, allocator: std.mem.Allocator, slot: usize) ![]u8 {
    const entry = try self.get(slot);
    const end = 12 + entry.state.len;
    const out = try allocator.alloc(u8, end + 32);
    out[0..4].* = "MSL1".*;
    std.mem.writeInt(u64, out[4..12], entry.frame, .little);
    @memcpy(out[12..end], entry.state);
    out[end..][0..32].* = digest(out[0..end]);
    return out;
}

/// Validate against the running cartridge without changing its live state.
pub fn importSlot(self: *Self, core: *const Core, slot: usize, data: []const u8) !void {
    if (slot >= count) return error.InvalidSlot;
    if (data.len <= 44 or !std.mem.eql(u8, data[0..4], "MSL1")) return error.InvalidSlotData;
    const end = data.len - 32;
    if (!std.mem.eql(u8, data[end..], &digest(data[0..end]))) return error.InvalidSlotData;
    const temp = try self.allocator.create(Core);
    defer self.allocator.destroy(temp);
    temp.* = core.*;
    try temp.loadState(self.allocator, data[12..end]);
    const state = try self.allocator.dupe(u8, data[12..end]);
    errdefer self.allocator.free(state);
    try self.replace(slot, state, std.mem.readInt(u64, data[4..12], .little), temp.frame());
}

test "miyu slots: manual saves survive automatic replacement and rewind" {
    const a = std.testing.allocator;
    const core = try a.create(Core);
    defer a.destroy(core);
    core.* = try Core.init(.gb, &@as([32768]u8, @splat(0)));
    var slots = init(a);
    defer slots.deinit();
    try std.testing.expectError(error.EmptySlot, slots.load(core, 1));
    try std.testing.expectError(error.InvalidSlot, slots.save(core, count, 0));
    try slots.save(core, 9, 1);
    try std.testing.expect(!try slots.autosave(core, 9, 10));
    core.gb.cpu.pc = 1234;
    try std.testing.expect(try slots.autosave(core, 10, 10));
    try std.testing.expect(!try slots.autosave(core, 15, 10));
    try std.testing.expect(!try slots.autosave(core, 20, 0));
    try std.testing.expectEqual(1, try slots.load(core, 9));
    try std.testing.expectEqual(0x100, core.pc());
    try std.testing.expectEqual(10, try slots.load(core, 0));
    try std.testing.expectEqual(1234, core.pc());
    try std.testing.expect(try slots.autosave(core, 2, 10));
    try std.testing.expectEqual(2, try slots.frameNumber(0));
    try std.testing.expectEqual(1, try slots.frameNumber(9));
}

test "miyu slots: portable preview and transactional import" {
    const a = std.testing.allocator;
    const core = try a.create(Core);
    defer a.destroy(core);
    core.* = try Core.init(.gba, &@as([32768]u8, @splat(0)));
    var slots = init(a);
    defer slots.deinit();
    core.gba.bus.pixels[4] = 0x1234;
    try slots.save(core, 1, 0x100000001);
    const data = try slots.exportSlot(a, 1);
    defer a.free(data);
    try slots.clear(1);
    core.gba.bus.pixels[4] = 0;
    try slots.importSlot(core, 2, data);
    try std.testing.expectEqual(0, core.gba.bus.pixels[4]);
    const preview = try slots.thumbnail(2);
    try std.testing.expectEqual(60, preview.width);
    try std.testing.expectEqual(40, preview.height);
    try std.testing.expectEqual(0x1234, preview.pixels[1]);
    data[4] ^= 1;
    try std.testing.expectError(error.InvalidSlotData, slots.importSlot(core, 2, data));
    try std.testing.expectError(error.InvalidSlotData, slots.importSlot(core, 2, data[0..4]));
    try std.testing.expectEqual(0x100000001, try slots.load(core, 2));
    try std.testing.expectEqual(0x1234, core.gba.bus.pixels[4]);
}
