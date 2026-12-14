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
