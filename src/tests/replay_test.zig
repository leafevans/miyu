// SPDX-License-Identifier: MPL-2.0

const std = @import("std");
const miyu = @import("../root.zig");
const allocator = std.testing.allocator;

fn replay(core: *miyu.Core, samples: [][2]i16) !usize {
    var n: usize = 0;
    for ([_]u16{ 1, 0x21, 0, 0x80 }) |keys| {
        core.setKeys(keys);
        _ = try core.runFrame();
        n += core.drainAudio(samples[n..]);
    }
    return n;
}

test "HALT batches match scalar steps at VBlank and frame boundaries" {
    const core = try allocator.create(miyu.Core);
    defer allocator.destroy(core);
    var rom: [32768]u8 = @splat(0);
    rom[0x100..][0..3].* = .{ 0x76, 0x18, 0xfd };
    for ([_]miyu.Model{ .gb, .gbc }) |model| {
        for ([_]bool{ false, true }) |lcd| {
            core.* = try .init(model, &rom);
            const b = &core.gb.bus;
            b.write(0xff0f, 0);
            b.write(0xffff, 1);
            if (!lcd) b.write(0xff40, 0);
            if (model == .gbc) b.io[0x4d] = 0x80;
            _ = try core.step();
            try std.testing.expect(core.gb.cpu.halted);
            const start = try core.saveState(allocator);
            defer allocator.free(start);
            _ = try core.runFrame();
            try std.testing.expectEqual(70224, core.gb.cycles);
            const batched = try core.saveState(allocator);
            defer allocator.free(batched);
            try core.loadState(allocator, start);
            while (core.gb.cycles < 70224) _ = try core.step();
            const scalar = try core.saveState(allocator);
            defer allocator.free(scalar);
            try std.testing.expectEqualSlices(u8, scalar, batched);
        }
    }
}

test "mid-frame restore reproduces video, audio and all machine state" {
    const core = try allocator.create(miyu.Core);
    defer allocator.destroy(core);
    var rom: [32768]u8 = @splat(0);
    rom[0..4].* = .{ 0xfe, 0xff, 0xff, 0xea };
    rom[0x100..][0..5].* = .{ 0x3c, 0xe0, 0x43, 0x18, 0xfb };
    for ([_]miyu.Model{ .gb, .gbc, .gba }) |model| {
        core.* = try .init(model, &rom);
        switch (core.*) {
            .gb => |*m| {
                m.bus.write(0xff26, 0x80);
                m.bus.write(0xff24, 0x77);
                m.bus.write(0xff25, 0x11);
                m.bus.write(0xff12, 0xf0);
                m.bus.write(0xff14, 0x80);
                m.bus.video.vram[0][0] = 0x55;
            },
            .gba => |*m| {
                m.bus.write16(0x04000000, 0x403);
                m.bus.write8(0x04000084, 0x80);
                m.bus.write8(0x04000083, 3);
                m.bus.write32(0x040000a0, 0x41424344);
                m.bus.write32(0x04000100, 0x0080fe00);
                m.bus.write32(0x02000000, 0x12341234);
                m.bus.write32(0x040000d4, 0x02000000);
                m.bus.write32(0x040000d8, 0x06000000);
                m.bus.write32(0x040000dc, 0x85000400);
            },
        }
        for (0..137) |_| _ = try core.step();
        const state = try core.saveState(allocator);
        defer allocator.free(state);
        var a: [4096][2]i16 = undefined;
        var b: [4096][2]i16 = undefined;
        const n = try replay(core, &a);
        try std.testing.expect(n > 3000);
        const pixels = try allocator.dupe(u16, core.frame().pixels);
        defer allocator.free(pixels);
        const end = try core.saveState(allocator);
        defer allocator.free(end);
        try core.loadState(allocator, state);
        try std.testing.expectEqual(n, try replay(core, &b));
        try std.testing.expectEqualSlices(u8, std.mem.sliceAsBytes(a[0..n]), std.mem.sliceAsBytes(b[0..n]));
        try std.testing.expectEqualSlices(u16, pixels, core.frame().pixels);
        state[state.len - 1] ^= 1;
        if (core.loadState(allocator, state)) |_| return error.AcceptedCorruptState else |_| {}
        const actual = try core.saveState(allocator);
        defer allocator.free(actual);
        try std.testing.expectEqualSlices(u8, end, actual);
    }
}

test "snapshot during HALT with timer IRQ delivery pending" {
    const core = try allocator.create(miyu.Core);
    defer allocator.destroy(core);
    core.* = try .init(.gba, &.{ 0xfe, 0xff, 0xff, 0xea });
    const b = &core.gba.bus;
    b.write16(0x04000200, 8);
    b.write16(0x04000208, 1);
    b.write32(0x04000100, 0x00c0ff80);
    b.write8(0x04000301, 0);
    _ = try core.step();
    try std.testing.expect(b.halted and b.read16(0x04000202) == 8);
    const state = try core.saveState(allocator);
    defer allocator.free(state);
    for (0..2) |i| {
        if (i == 1) try core.loadState(allocator, state);
        try std.testing.expectEqual(7, try core.step());
        try std.testing.expect(b.halted);
        _ = try core.step();
        try std.testing.expectEqual(0x18, core.pc());
        try std.testing.expectEqual(0x08000004, core.gba.cpu.r[14]);
    }
}
