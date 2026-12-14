// SPDX-License-Identifier: MPL-2.0
//! GBA rendering tests for Mode 0 scrolling, background priority and palette
//! index transparency.
const std = @import("std");
const Core = @import("../root.zig").Core;

fn checkPixel(frame: usize, x: usize, y: usize, expected: u16, actual: u16) !void {
    if (actual == expected) return;
    std.debug.print("frame {d}, first mismatch ({d}, {d}): expected 0x{x:0>4}, got 0x{x:0>4}\n", .{ frame, x, y, expected, actual });
    return error.TestExpectedEqual;
}

test "Mode 0 ARM scroll across four screen blocks with repeated HBlank DMA" {
    // Each frame starts one word later in the scroll table. The CPU writes
    // line zero; each visible HBlank supplies the next pair of offsets.
    const program = [_]u32{
        0xe3a00301, // mov r0, #0x04000000
        0xe3a01403, // mov r1, #0x03000000
        0xe2802010, // add r2, r0, #BG0HOFS
        0xe58020b4, // str r2, [r0, #DMA0DAD]
        0xe59f3030, // ldr r3, =0xa6400001
        0xe3a04000, // mov r4, #0
        0xe58040b8, // restart: disable DMA0
        0xe4915004, // ldr r5, [r1], #4
        0xe5825000, // str r5, [r2]
        0xe58010b0, // str r1, [r0, #DMA0SAD]
        0xe58030b8, // enable HBlank repeat, word, fixed destination
        0xe5d06006, // wait for visible lines: ldrb r6, [r0, #VCOUNT]
        0xe35600a0, // cmp r6, #160
        0x2afffffc, // bhs wait for visible lines
        0xe5d06006, // wait for VBlank: ldrb r6, [r0, #VCOUNT]
        0xe35600a0, // cmp r6, #160
        0x3afffffc, // blo wait for VBlank
        0xeafffff3, // b restart
        0xa6400001,
    };
    var rom: [program.len * 4]u8 = undefined;
    for (program, 0..) |op, i| std.mem.writeInt(u32, rom[i * 4 ..][0..4], op, .little);
    const core = try std.testing.allocator.create(Core);
    defer std.testing.allocator.destroy(core);
    core.* = try .init(.gba, &rom);
    const bus = &core.gba.bus;
    bus.write16(0x04000000, 0x0100);
    bus.write16(0x04000008, 0xc800); // 512x512, screen blocks 8..11
    for (0..164) |i| {
        const n: u32 = @intCast(i);
        bus.write32(0x03000000 + 4 * n, ((221 + n) << 16) | ((243 + 5 * n) & 511));
    }
    // Distinct palette banks identify quadrants. Tile phase also depends on
    // the row and column within the block, not just the sub-tile position.
    for (0..64) |i| {
        const color: u16 = @intCast(i * 317);
        bus.write16(0x05000000 + @as(u32, @intCast(2 * i)), color);
    }
    for (0..15) |tile| {
        for (0..8) |row| {
            var bits: u32 = 0;
            for (0..8) |col| {
                const index: u32 = @intCast(1 + (tile + row * 3 + col) % 15);
                bits |= index << @intCast(col * 4);
            }
            bus.write32(0x06000000 + @as(u32, @intCast(tile * 32 + row * 4)), bits);
        }
    }
    for (0..4096) |i| {
        const tile = (i % 32 + 7 * (i / 32 % 32)) % 15;
        bus.write16(0x06004000 + @as(u32, @intCast(2 * i)), @intCast((i / 1024 << 12) | tile));
    }
    for (0..3) |f| {
        const frame = try core.runFrame();
        for (0..160) |y| {
            const sy = (221 + 2 * y + f) % 512;
            for (0..240) |x| {
                const sx = (x + 243 + 5 * (y + f)) % 512;
                const bank = sx / 256 + 2 * (sy / 256);
                const phase = sx % 256 / 8 + 7 * (sy % 256 / 8);
                const index = 16 * bank + 1 + (phase + 3 * (sy % 8) + sx % 8) % 15;
                try checkPixel(f, x, y, @intCast(index * 317), frame.pixels[y * 240 + x]);
            }
        }
    }
}

test "Mode 0 BG priority, ties and transparent palette indices" {
    const core = try std.testing.allocator.create(Core);
    defer std.testing.allocator.destroy(core);
    core.* = try .init(.gba, &.{ 0xfe, 0xff, 0xff, 0xea }); // b .
    const bus = &core.gba.bus;
    bus.write16(0x04000000, 0x0300);
    bus.write16(0x0400000a, 0x0901);
    bus.write16(0x05000000, 0x7c00); // backdrop
    bus.write16(0x05000020, 0x7fff); // bank 1 index zero must not show
    bus.write16(0x05000022, 0x001f);
    bus.write16(0x05000004, 0x03e0);
    for (0..8) |row| {
        const offset: u32 = @intCast(4 * row);
        bus.write32(0x06000000 + offset, 0x00110011);
        bus.write32(0x06000020 + offset, 0x02020202);
    }
    for (0..1024) |i| {
        const offset: u32 = @intCast(2 * i);
        bus.write16(0x06004000 + offset, 0x1000);
        bus.write16(0x06004800 + offset, 1);
    }
    for (0..3) |priority| {
        bus.write16(0x04000008, @intCast(0x0800 + priority));
        const frame = try core.runFrame();
        const colors = [_]u16{ if (priority <= 1) 0x001f else 0x03e0, 0x001f, 0x03e0, 0x7c00 };
        for (frame.pixels, 0..) |actual, i| try checkPixel(priority, i % 240, i / 240, colors[i % 4], actual);
    }
}

// Pushes exactly one scanline from dot 0: four 252-cycle steps reach the HBlank
// edge (dot 1008) where the renderer draws, then 224 cycles wrap to line y+1.
fn nextLine(bus: anytype) void {
    for (0..4) |_| bus.tick(252);
    bus.tick(224);
}

test "GREENSWAP swaps green between adjacent pixels and invalidates cached lines" {
    const core = try std.testing.allocator.create(Core);
    defer std.testing.allocator.destroy(core);
    core.* = try .init(.gba, &.{ 0xfe, 0xff, 0xff, 0xea }); // b .
    const bus = &core.gba.bus;
    // BG0 in mode 0: 4bpp, char base 1 (0x4000), screen base 0. Every map entry
    // selects tile 1, whose rows repeat palette indices 1, 2, 3 and 4.
    bus.write16(0x04000008, 0x0004);
    for (0..32) |i| bus.write16(0x06000000 + @as(u32, @intCast(2 * i)), 1);
    for (0..8) |row| bus.write32(0x06004020 + @as(u32, @intCast(4 * row)), 0x43214321);
    bus.write16(0x05000002, 0x001f); // 1 red
    bus.write16(0x05000004, 0x03e0); // 2 green
    bus.write16(0x05000006, 0x7c00); // 3 blue
    bus.write16(0x05000008, 0x7fff); // 4 white
    bus.write16(0x04000002, 1); // STEREOCNT / GREENSWAP
    bus.write16(0x04000000, 0x0100);
    var frame = try core.runFrame();
    const plain = [_]u16{ 0x001f, 0x03e0, 0x7c00, 0x7fff, 0x001f, 0x03e0, 0x7c00, 0x7fff };
    const swapped = [_]u16{ 0x03ff, 0x0000, 0x7fe0, 0x7c1f, 0x03ff, 0x0000, 0x7fe0, 0x7c1f };
    for (swapped, 0..) |expect, x| try std.testing.expectEqual(expect, frame.pixels[2 * 240 + x]);
    // Switching the register back off must invalidate cached lines: the cache
    // key includes STEREOCNT, not just DISPCNT.
    bus.write16(0x04000002, 0);
    frame = try core.runFrame();
    for (plain, 0..) |expect, x| try std.testing.expectEqual(expect, frame.pixels[2 * 240 + x]);
    // A byte write to the low register byte toggles green swap as well.
    bus.write8(0x04000002, 1);
    frame = try core.runFrame();
    for (swapped, 0..) |expect, x| try std.testing.expectEqual(expect, frame.pixels[2 * 240 + x]);
}

test "video register writes mask readback like the PPU" {
    const core = try std.testing.allocator.create(Core);
    defer std.testing.allocator.destroy(core);
    core.* = try .init(.gba, &.{ 0xfe, 0xff, 0xff, 0xea });
    const b = &core.gba.bus;
    // BGxHOFS/VOFS are nine bits wide.
    for ([_]u32{ 0x04000010, 0x04000012, 0x04000014, 0x04000016, 0x04000018, 0x0400001a, 0x0400001c, 0x0400001e }) |addr| {
        b.write16(addr, 0xffff);
        try std.testing.expectEqual(@as(u16, 0x01ff), b.read16(addr));
    }
    // BLDCNT keeps 14 bits; BLDALPHA reads back two raw five-bit weights while
    // BLDY clamps to the 16/16 maximum.
    b.write16(0x04000050, 0xffff);
    try std.testing.expectEqual(@as(u16, 0x3fff), b.read16(0x04000050));
    b.write16(0x04000052, 0xffff);
    try std.testing.expectEqual(@as(u16, 0x1f1f), b.read16(0x04000052));
    b.write16(0x04000054, 0xffff);
    try std.testing.expectEqual(@as(u16, 0x0010), b.read16(0x04000054));
    b.write16(0x04000054, 0x0011);
    try std.testing.expectEqual(@as(u16, 0x0010), b.read16(0x04000054));
    b.write16(0x04000054, 0x000c);
    try std.testing.expectEqual(@as(u16, 0x000c), b.read16(0x04000054));
    // WIN0H/WIN1H clamp an end above 240 and wrap a start past 240 that also
    // lies beyond the end.
    b.write16(0x04000040, 0x00ff);
    try std.testing.expectEqual(@as(u16, 0x00f0), b.read16(0x04000040));
    b.write16(0x04000040, 0xfa0a);
    try std.testing.expectEqual(@as(u16, 0x000a), b.read16(0x04000040));
    b.write16(0x04000042, 0xc8fa);
    try std.testing.expectEqual(@as(u16, 0xc8f0), b.read16(0x04000042));
    // BG0CNT/BG1CNT have no display-area overflow bit; BG2CNT/BG3CNT keep it.
    b.write16(0x04000008, 0xffff);
    try std.testing.expectEqual(@as(u16, 0xdfff), b.read16(0x04000008));
    b.write16(0x0400000c, 0xffff);
    try std.testing.expectEqual(@as(u16, 0xffff), b.read16(0x0400000c));
}

test "mid-frame BG enable waits three scanlines like the reference PPU" {
    const core = try std.testing.allocator.create(Core);
    defer std.testing.allocator.destroy(core);
    core.* = try .init(.gba, &.{ 0xfe, 0xff, 0xff, 0xea });
    const b = &core.gba.bus;
    // BG0 (priority 1) is solid blue; BG1 (priority 0) is solid red from palette
    // bank 1. Both use tile 1 at char base 0, with BG1's map at screen block 17.
    b.write16(0x05000002, 0x7c00);
    b.write16(0x05000022, 0x001f);
    for (0..8) |row| b.write32(0x06000020 + @as(u32, @intCast(4 * row)), 0x11111111);
    for (0..640) |i| {
        b.write16(0x06008000 + @as(u32, @intCast(2 * i)), 0x0001);
        b.write16(0x06008800 + @as(u32, @intCast(2 * i)), 0x1001);
    }
    b.write16(0x04000008, 0x1001); // BG0CNT: screen base 16, priority 1
    b.write16(0x0400000a, 0x1100); // BG1CNT: screen base 17, priority 0
    b.write16(0x04000000, 0x0100); // BG0 only
    for (0..2) |_| {
        var y: usize = 0;
        while (y < 160) : (y += 1) {
            if (y == 80) b.write16(0x04000000, 0x0300); // BG1 enabled mid-frame
            nextLine(b);
        }
        // VBlank write disables BG1 for the next frame, as the probe ROM does.
        b.write16(0x04000000, 0x0100);
        const frame = core.frame();
        // The enable at line 80 only shows from line 83: the reference PPU hides
        // a mid-frame enable for three scanlines, and the scanline cache then
        // keeps lines 80-82 blue while BG1 stays enabled.
        for ([_]usize{ 0, 79, 80, 81, 82 }) |row| try std.testing.expectEqual(@as(u16, 0x7c00), frame.pixels[row * 240]);
        for ([_]usize{ 83, 100, 159 }) |row| try std.testing.expectEqual(@as(u16, 0x001f), frame.pixels[row * 240]);
        // 68 VBlank lines bring VCOUNT back to 0 for the next frame.
        for (0..68) |_| nextLine(b);
    }
}
