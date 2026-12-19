// SPDX-License-Identifier: MPL-2.0
//! Ten in-memory save slots, each owning a Core snapshot, a frame number and a
//! quarter-scale preview. Slot zero is reserved for autosaves; the host persists
//! exportData bytes, which carry a BLAKE3 checksum but not the slot number.
const std = @import("std");
const Core = @import("../../core.zig").Core;
const Frame = @import("../../core.zig").Frame;
const GbMappers = @import("../../cartridge/mappers.zig");
const Self = @This();

/// Number of slots, including the autosave slot.
pub const count = 10;
/// Slot index reserved for automatic saves.
pub const auto_slot = 0;

const magic = "MSL1";
const header_len = 12;
const checksum_len = 32;
const preview_scale = 4;

/// One saved snapshot with the frame it was taken at and a downscaled preview.
const SlotEntry = struct {
    state: []u8,
    frame: u64,
    preview: Frame,
};

allocator: std.mem.Allocator,
entries: [count]?SlotEntry = @splat(null),

/// Creates an empty store. No memory is allocated until a slot is saved.
pub fn init(allocator: std.mem.Allocator) Self {
    return .{ .allocator = allocator };
}

/// Frees every stored snapshot and preview.
pub fn deinit(self: *Self) void {
    for (0..count) |slot| self.clear(slot) catch unreachable;
}

/// Frees one slot. Returns `error.InvalidSlot` when slot >= count; clearing an
/// empty slot succeeds.
pub fn clear(self: *Self, slot: usize) !void {
    if (slot >= count) return error.InvalidSlot;
    if (self.entries[slot]) |old| {
        self.allocator.free(old.state);
        self.allocator.free(old.preview.pixels);
        self.entries[slot] = null;
    }
}

fn entryAt(self: *const Self, slot: usize) !SlotEntry {
    if (slot >= count) return error.InvalidSlot;
    return self.entries[slot] orelse error.EmptySlot;
}

/// Borrowed quarter-scale preview for `slot`; valid until the slot is
/// replaced/cleared or the store is destroyed. Fails with `error.EmptySlot`
/// or `error.InvalidSlot`.
pub fn thumbnail(self: *const Self, slot: usize) !Frame {
    return (try self.entryAt(slot)).preview;
}

/// Returns the emulated frame at which a slot was saved. Returns `error.EmptySlot`
/// or `error.InvalidSlot` when unavailable.
pub fn frameNumber(self: *const Self, slot: usize) !u64 {
    return (try self.entryAt(slot)).frame;
}

/// Takes ownership of `state` and stores it with a quarter-scale preview of
/// `source`; the previous contents of `slot` are released only after the
/// preview allocation succeeds.
fn store(self: *Self, slot: usize, state: []u8, frame: u64, source: Frame) !void {
    const width = source.width / preview_scale;
    const height = source.height / preview_scale;
    const pixels = try self.allocator.alloc(u16, width * height);
    for (0..height) |y| {
        for (0..width) |x| pixels[y * width + x] = source.pixels[preview_scale * y * source.width + preview_scale * x];
    }
    self.clear(slot) catch unreachable;
    self.entries[slot] = .{
        .state = state,
        .frame = frame,
        .preview = .{ .width = width, .height = height, .pixels = pixels },
    };
}

/// Snapshots the core into a slot, which owns the copy afterwards. Returns
/// `error.InvalidSlot` when slot >= count; allocation and serialization errors
/// pass through.
pub fn save(self: *Self, core: *const Core, slot: usize, frame: u64) !void {
    if (slot >= count) return error.InvalidSlot;
    const state = try core.saveState(self.allocator);
    errdefer self.allocator.free(state);
    try self.store(slot, state, frame, core.frame());
}

/// Saves to the autosave slot when at least interval frames have passed since
/// the stored frame, and returns whether a save occurred. Call after each frame;
/// zero disables autosaving. Rewinding starts a new interval.
pub fn autosave(self: *Self, core: *const Core, frame: u64, interval: u64) !bool {
    if (interval == 0) return false;
    const last = if (self.entries[auto_slot]) |entry| entry.frame else 0;
    if (frame >= last and frame - last < interval) return false;
    try self.save(core, auto_slot, frame);
    return true;
}

/// Restores a slot into the borrowed core and returns its frame number.
/// Returns `error.EmptySlot` or `error.InvalidSlot` when unavailable.
pub fn load(self: *const Self, core: *Core, slot: usize) !u64 {
    const entry = try self.entryAt(slot);
    try core.loadState(self.allocator, entry.state);
    return entry.frame;
}

// Layout: magic, the frame as a little-endian u64, a Core snapshot, then the
// BLAKE3 checksum of all preceding bytes. The preview is rebuilt from the
// validated snapshot instead of being stored twice.
fn checksum(data: []const u8) [checksum_len]u8 {
    var hash: [checksum_len]u8 = undefined;
    std.crypto.hash.Blake3.hash(data, &hash, .{});
    return hash;
}

/// Serializes a slot as MSL1 for the host to persist. Caller owns the returned
/// bytes; the slot number is not part of the file. Returns `error.EmptySlot` or
/// `error.InvalidSlot` when unavailable.
pub fn exportData(self: *const Self, allocator: std.mem.Allocator, slot: usize) ![]u8 {
    const entry = try self.entryAt(slot);
    const end = header_len + entry.state.len;
    const out = try allocator.alloc(u8, end + checksum_len);
    out[0..4].* = magic.*;
    std.mem.writeInt(u64, out[4..12], entry.frame, .little);
    @memcpy(out[header_len..end], entry.state);
    out[end..][0..checksum_len].* = checksum(out[0..end]);
    return out;
}

/// Imports MSL1 bytes into a slot. Validation runs on a temporary core, so
/// live state is untouched, and the slot is replaced only on success. Fails
/// with `error.InvalidSlotData` (bad header/checksum), `error.InvalidSlot`
/// (bad slot number), or the core's state errors (snapshot doesn't match the
/// cartridge).
pub fn importData(self: *Self, core: *const Core, slot: usize, data: []const u8) !void {
    if (slot >= count) return error.InvalidSlot;
    if (data.len <= header_len + checksum_len or !std.mem.eql(u8, data[0..4], magic)) return error.InvalidSlotData;
    const end = data.len - checksum_len;
    if (!std.mem.eql(u8, data[end..], &checksum(data[0..end]))) return error.InvalidSlotData;
    const temp = try self.allocator.create(Core);
    defer self.allocator.destroy(temp);
    temp.* = core.*;
    var temp_flash: ?*[GbMappers.flash_size]u8 = null;
    defer if (temp_flash) |flash| self.allocator.destroy(flash);
    // The scratch Core is a shallow copy: detach the live core's heap-owned
    // transients so loading cannot free or overwrite its buffers. `temp.deinit`
    // then releases only transients allocated for the imported state.
    switch (temp.*) {
        .gba => |*m| {
            m.bus.block_cache = null;
            m.bus.agb_print.buffer = null;
            m.bus.agb_print.allocated = false;
        },
        .gb => |*m| {
            // MBC6 flash is caller-owned, so the shallow scratch copy would
            // otherwise alias the live buffer and a successful decode would
            // overwrite the live core's flash while importing a different
            // snapshot. Give the scratch machine its own validation buffer.
            if (m.bus.flashSize() != 0) {
                const flash = try self.allocator.create([GbMappers.flash_size]u8);
                @memset(flash, 0xff);
                m.bus.flash = flash;
                temp_flash = flash;
            }
        },
    }
    defer temp.deinit();
    try temp.loadState(self.allocator, data[header_len..end]);
    const state = try self.allocator.dupe(u8, data[header_len..end]);
    errdefer self.allocator.free(state);
    try self.store(slot, state, std.mem.readInt(u64, data[4..12], .little), temp.frame());
}

test "manual saves survive automatic replacement and rewind" {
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

test "portable preview and transactional import" {
    const a = std.testing.allocator;
    const core = try a.create(Core);
    defer a.destroy(core);
    core.* = try Core.init(.gba, &@as([32768]u8, @splat(0)));
    var slots = init(a);
    defer slots.deinit();
    core.gba.bus.pixels[4] = 0x1234;
    try slots.save(core, 1, 0x100000001);
    const data = try slots.exportData(a, 1);
    defer a.free(data);
    try slots.clear(1);
    core.gba.bus.pixels[4] = 0;
    try slots.importData(core, 2, data);
    try std.testing.expectEqual(0, core.gba.bus.pixels[4]);
    const preview = try slots.thumbnail(2);
    try std.testing.expectEqual(60, preview.width);
    try std.testing.expectEqual(40, preview.height);
    try std.testing.expectEqual(0x1234, preview.pixels[1]);
    data[4] ^= 1;
    try std.testing.expectError(error.InvalidSlotData, slots.importData(core, 2, data));
    try std.testing.expectError(error.InvalidSlotData, slots.importData(core, 2, data[0..4]));
    try std.testing.expectEqual(0x100000001, try slots.load(core, 2));
    try std.testing.expectEqual(0x1234, core.gba.bus.pixels[4]);
}

test "MBC6 slot import validates with a private flash buffer and does not touch live flash" {
    const a = std.testing.allocator;
    var rom: [0x8000]u8 = @splat(0);
    rom[0x147] = 0x20; // MBC6
    rom[0x149] = 0x03; // 32 KiB RAM
    const live_flash = try a.create([GbMappers.flash_size]u8);
    defer a.destroy(live_flash);
    @memset(live_flash, 0x11);
    const core = try a.create(Core);
    defer a.destroy(core);
    try core.initInto(.gb, &rom, null);
    core.gb.bus.flash = live_flash;
    var slots = init(a);
    defer slots.deinit();
    try slots.save(core, 1, 0x100);
    const data = try slots.exportData(a, 1);
    defer a.free(data);
    @memset(live_flash, 0x22);
    try slots.importData(core, 2, data);
    // Importing into the slot store must not restore the slot into the live
    // machine (and must not leak a scratch decode's flash bytes into it).
    try std.testing.expect(std.mem.allEqual(u8, live_flash, 0x22));
    _ = try slots.load(core, 2);
    try std.testing.expect(std.mem.allEqual(u8, live_flash, 0x11));
}

test "slot import leaves the live core's AGB Print ring untouched" {
    const a = std.testing.allocator;
    const core = try a.create(Core);
    defer {
        core.deinit();
        a.destroy(core);
    }
    core.* = try Core.init(.gba, &@as([32768]u8, @splat(0)));
    const ring = &core.gba.bus.agb_print;
    try std.testing.expect(ring.ensureAllocated());
    ring.protect = 0x20;
    ring.buffer.?[0x10] = 'H';
    ring.buffer.?[0x11] = 'i';
    const live_buffer = ring.buffer.?;
    var slots = init(a);
    defer slots.deinit();

    // Snapshot without a ring: importing it must not release the live ring.
    try slots.save(core, 0, 0);
    const ring_snapshot = try slots.exportData(a, 0);
    defer a.free(ring_snapshot);
    const plain_core = try a.create(Core);
    defer {
        plain_core.deinit();
        a.destroy(plain_core);
    }
    plain_core.* = try Core.init(.gba, &@as([32768]u8, @splat(0)));
    try slots.save(plain_core, 1, 0);
    const plain_state = try slots.exportData(a, 1);
    defer a.free(plain_state);
    try slots.importData(core, 2, plain_state);
    try std.testing.expect(ring.allocated and ring.buffer == live_buffer);
    try std.testing.expectEqual(@as(?u16, 0x6948), ring.load16(0x08fd0010));

    // Snapshot with a different ring: importing must not overwrite the live one.
    const other = try a.create(Core);
    defer {
        other.deinit();
        a.destroy(other);
    }
    other.* = try Core.init(.gba, &@as([32768]u8, @splat(0)));
    const other_ring = &other.gba.bus.agb_print;
    try std.testing.expect(other_ring.ensureAllocated());
    other_ring.buffer.?[0x10] = 'O';
    other_ring.buffer.?[0x11] = 'K';
    try slots.save(other, 3, 0);
    const other_state = try slots.exportData(a, 3);
    defer a.free(other_state);
    try slots.importData(core, 4, other_state);
    try std.testing.expect(ring.allocated and ring.buffer == live_buffer);
    try std.testing.expectEqual(@as(?u16, 0x6948), ring.load16(0x08fd0010));
    // Restoring the imported slot yields the other ring's contents.
    _ = try slots.load(core, 4);
    try std.testing.expectEqual(@as(?u16, 0x4b4f), ring.load16(0x08fd0010));
}
