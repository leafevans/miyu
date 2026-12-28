// SPDX-License-Identifier: MPL-2.0
//! Side-effect-free memory searching. `findInRam` scans the ranges returned by
//! `ramRanges`: on GBA EWRAM, IWRAM, palette, VRAM and OAM (no MMIO/save/ROM
//! windows, so no EEPROM/RTC clocking); on GB VRAM, the cartridge RAM window,
//! WRAM and HRAM+IE only. `read` also accepts GBA cart ROM and GB mapped ranges,
//! but never reads MMIO/save windows with side effects.
const std = @import("std");
const Core = @import("../core.zig").Core;

/// Width of each compared value, little-endian.
pub const Width = enum(u8) { byte = 1, halfword = 2, word = 4 };
/// Value comparison on the current machine state.
pub const Condition = enum { equal, not_equal, greater, less, greater_or_equal, less_or_equal };
/// Comparison between a candidate's old and new value after emulation ran.
pub const Change = enum { changed, unchanged, increased, decreased, increased_or_equal, decreased_or_equal };

/// One address and the value observed there during the scan.
pub const Hit = struct { address: u32, value: u32 };
/// Half-open byte range `[start, end)`.
pub const Range = struct { start: u32, end: u32 };

/// Ranges searched by `findInRam`: writable console memory, not ROM or MMIO.
pub fn ramRanges(core: *Core) []const Range {
    return switch (core.*) {
        .gba => &.{
            .{ .start = 0x02000000, .end = 0x02040000 }, // EWRAM
            .{ .start = 0x03000000, .end = 0x03008000 }, // IWRAM
            .{ .start = 0x05000000, .end = 0x05000400 }, // palette
            .{ .start = 0x06000000, .end = 0x06018000 }, // VRAM
            .{ .start = 0x07000000, .end = 0x07000400 }, // OAM
        },
        .gb => &.{
            .{ .start = 0x8000, .end = 0xa000 }, // VRAM
            .{ .start = 0xa000, .end = 0xc000 }, // cartridge RAM window
            .{ .start = 0xc000, .end = 0xe000 }, // WRAM
            .{ .start = 0xff80, .end = 0xffff }, // HRAM and IE
        },
    };
}

fn rawByte(core: *Core, addr: u32) ?u8 {
    switch (core.*) {
        .gb => |*m| {
            if (addr > 0xffff) return null;
            const a: u16 = @intCast(addr);
            // Read plain storage directly above 0xbfff. Going through the
            // CPU bus would run the mapper's high-page side effects (a
            // Sachen MMC2 read at >= 0xc000 advances its overlay lock) and
            // apply OAM-DMA read blocking, mutating or hiding state while
            // searching. ROM, VRAM and the cartridge RAM window stay on the
            // mapping path, which does not clock RTC/EEPROM on a read.
            return switch (a) {
                0x0000...0xbfff => m.bus.readMapped(a),
                0xc000...0xfdff => m.bus.wram[gbWramBank(m, a) * 4096 + (a & 4095)],
                0xff80...0xffff => m.bus.io[a & 255],
                else => null,
            };
        },
        .gba => |*m| {
            const b = &m.bus;
            if (addr >= 0x02000000 and addr < 0x02040000) return b.ewram[addr - 0x02000000];
            if (addr >= 0x03000000 and addr < 0x03008000) return b.iwram[addr - 0x03000000];
            if (addr >= 0x05000000 and addr < 0x05000400) return b.palette[addr - 0x05000000];
            if (addr >= 0x06000000 and addr < 0x06018000) return b.vram[addr - 0x06000000];
            if (addr >= 0x07000000 and addr < 0x07000400) return b.oam[addr - 0x07000000];
            if (addr >= 0x08000000) {
                const offset = addr - 0x08000000;
                if (offset < b.rom.len) return b.rom[offset];
            }
            return null;
        },
    }
}

/// Bank selected for `addr` in the GB WRAM/echo window, matching the bus.
fn gbWramBank(m: anytype, addr: u16) usize {
    return if (addr & 0x1000 == 0) 0 else @max(1, m.bus.io[0x70]);
}

/// Reads one width-sized little-endian value from a raw searchable address, or
/// null when any byte is outside the safe address map.
pub fn read(core: *Core, addr: u32, width: Width) ?u32 {
    const bytes = @backingInt(width);
    const end = @as(u64, addr) + bytes;
    if (end > @as(u64, std.math.maxInt(u32)) + 1) return null;
    var value: u32 = 0;
    for (0..bytes) |i| {
        const byte = rawByte(core, addr + @as(u32, @intCast(i))) orelse return null;
        value |= @as(u32, byte) << @intCast(8 * i);
    }
    return value;
}

/// Mask of the bits a value of `width` occupies.
fn valueMask(width: Width) u32 {
    return switch (width) {
        .byte => 0xff,
        .halfword => 0xffff,
        .word => 0xffffffff,
    };
}

fn conditionMatches(condition: Condition, actual: u32, expected: u32) bool {
    return switch (condition) {
        .equal => actual == expected,
        .not_equal => actual != expected,
        .greater => actual > expected,
        .less => actual < expected,
        .greater_or_equal => actual >= expected,
        .less_or_equal => actual <= expected,
    };
}

/// Scans every byte offset in `[start, end)` for condition matches, appending
/// to `out` (kept across calls) until `limit` hits. Returns the total count.
pub fn find(allocator: std.mem.Allocator, core: *Core, start: u32, end: u32, width: Width, condition: Condition, value: u32, limit: usize, out: *std.ArrayList(Hit)) !usize {
    if (end < start or out.items.len >= limit) return out.items.len;
    const expected = value & valueMask(width);
    const bytes: u32 = @backingInt(width);
    var addr: u32 = start;
    while (addr < end and out.items.len < limit) {
        if (@as(u64, addr) + bytes > end) break;
        if (read(core, addr, width)) |actual| {
            if (conditionMatches(condition, actual, expected)) {
                try out.append(allocator, .{ .address = addr, .value = actual });
            }
        }
        addr += 1;
    }
    return out.items.len;
}

/// Runs `find` over every range returned by `ramRanges`.
pub fn findInRam(allocator: std.mem.Allocator, core: *Core, width: Width, condition: Condition, value: u32, limit: usize, out: *std.ArrayList(Hit)) !usize {
    for (ramRanges(core)) |range| _ = try find(allocator, core, range.start, range.end, width, condition, value, limit, out);
    return out.items.len;
}

fn changeMatches(change: Change, before: u32, after: u32) bool {
    return switch (change) {
        .changed => after != before,
        .unchanged => after == before,
        .increased => after > before,
        .decreased => after < before,
        .increased_or_equal => after >= before,
        .decreased_or_equal => after <= before,
    };
}

/// Filters `previous` hits by how their values changed, replacing `out` with
/// survivors and their new values. Pass the same width used by `find`.
pub fn refine(allocator: std.mem.Allocator, core: *Core, previous: []const Hit, width: Width, change: Change, limit: usize, out: *std.ArrayList(Hit)) !usize {
    out.clearRetainingCapacity();
    for (previous) |hit| {
        if (out.items.len >= limit) break;
        const now = read(core, hit.address, width) orelse continue;
        if (changeMatches(change, hit.value & valueMask(width), now)) try out.append(allocator, .{ .address = hit.address, .value = now });
    }
    return out.items.len;
}

const testing = std.testing;

test "memory search finds GB bytes and refines changed candidates" {
    var rom: [0x150]u8 = @splat(0);
    var core = try Core.init(.gb, &rom);
    core.gb.bus.write(0xc000, 0x20);
    core.gb.bus.write(0xc001, 0x20);
    core.gb.bus.write(0xc002, 0x99);
    var hits: std.ArrayList(Hit) = .empty;
    defer hits.deinit(testing.allocator);
    _ = try find(testing.allocator, &core, 0xc000, 0xc020, .byte, .equal, 0x20, 100, &hits);
    try testing.expectEqual(@as(usize, 2), hits.items.len);
    try testing.expectEqual(@as(u32, 0xc000), hits.items[0].address);
    core.gb.bus.write(0xc000, 0x1f);
    core.gb.bus.write(0xc001, 0x21);
    var next: std.ArrayList(Hit) = .empty;
    defer next.deinit(testing.allocator);
    _ = try refine(testing.allocator, &core, hits.items, .byte, .decreased, 100, &next);
    try testing.expectEqual(@as(usize, 1), next.items.len);
    try testing.expectEqual(@as(u32, 0xc000), next.items[0].address);
    try testing.expectEqual(@as(u32, 0x1f), next.items[0].value);
}

test "memory search reads raw GBA RAM and finds words across regions" {
    const rom = [_]u8{ 0, 0, 0, 0 };
    var core = try Core.init(.gba, &rom);
    core.gba.bus.write32(0x02000100, 0xdeadbeef);
    core.gba.bus.write32(0x03000020, 0xdeadbeef);
    core.gba.bus.write32(0x03000024, 0x12345678);
    var hits: std.ArrayList(Hit) = .empty;
    defer hits.deinit(testing.allocator);
    _ = try find(testing.allocator, &core, 0x02000000, 0x02000200, .word, .equal, 0xdeadbeef, 100, &hits);
    _ = try find(testing.allocator, &core, 0x03000000, 0x03000040, .word, .equal, 0xdeadbeef, 100, &hits);
    try testing.expectEqual(@as(usize, 2), hits.items.len);
    try testing.expectEqual(@as(u32, 0x02000100), hits.items[0].address);
    try testing.expectEqual(@as(u32, 0x03000020), hits.items[1].address);
    try testing.expect(read(&core, 0x04000000, .byte) == null);
    try testing.expect(read(&core, 0x0e000000, .byte) == null);
}

test "memory search respects limits and value comparisons" {
    var rom: [0x150]u8 = @splat(0);
    var core = try Core.init(.gb, &rom);
    for (0..8) |i| core.gb.bus.write(0xc100 + @as(u16, @intCast(i)), @intCast(i));
    var hits: std.ArrayList(Hit) = .empty;
    defer hits.deinit(testing.allocator);
    _ = try find(testing.allocator, &core, 0xc100, 0xc108, .byte, .greater, 4, 2, &hits);
    try testing.expectEqual(@as(usize, 2), hits.items.len);
    try testing.expectEqual(@as(u32, 0xc105), hits.items[0].address);
    try testing.expectEqual(@as(u32, 0xc106), hits.items[1].address);
}

test "GB search reads WRAM and HRAM without advancing a mapper or DMA state" {
    var rom: [0x8000]u8 = @splat(0);
    var core = try Core.initWithMbc(.gb, &rom, null, .sachen_mmc2);
    core.gb.bus.wram[5] = 0x5a; // 0xc005
    core.gb.bus.io[0x80] = 0x5a; // 0xff80
    try testing.expectEqual(@as(u8, 0), @backingInt(core.gb.bus.unlicensed.lock));
    var hits: std.ArrayList(Hit) = .empty;
    defer hits.deinit(testing.allocator);
    _ = try findInRam(testing.allocator, &core, .byte, .equal, 0x5a, 8, &hits);
    // A Sachen MMC2 read at >= 0xc000 normally flips the overlay lock from
    // DMG to CGB; scanning memory must not change guest state.
    try testing.expectEqual(@as(u8, 0), @backingInt(core.gb.bus.unlicensed.lock));
    try testing.expectEqual(@as(?u32, 0x5a), read(&core, 0xc005, .byte));
    try testing.expectEqual(@as(?u32, 0x5a), read(&core, 0xff80, .byte));
    try testing.expectEqual(@as(u8, 0), @backingInt(core.gb.bus.unlicensed.lock));
    // Echo RAM still mirrors the same bank as the bus.
    try testing.expectEqual(@as(?u32, 0x5a), read(&core, 0xe005, .byte));
}
