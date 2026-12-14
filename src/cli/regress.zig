// SPDX-License-Identifier: MPL-2.0
//! Verify the pinned Acid2 ROMs and their frame 30 RGB24 output by SHA-256.
//!
//! Point the binary at a directory containing `dmg-acid2` and `cgb-acid2`; any
//! digest mismatch returns `error.DigestMismatch`.
const std = @import("std");
const miyu = @import("miyu");

const Case = struct { model: miyu.Model, path: []const u8, rom: [64]u8, rgb: [64]u8 };
const cases = [_]Case{
    .{ .model = .gb, .path = "dmg-acid2/test.gb", .rom = "464e14b7d42e7feea0b7ede42be7071dc88913f75b9ffa444299424b63d1dff1".*, .rgb = "fb6d4b23289189c88a57aa8c25c7e091e0c37271529d50ade6f0fef69967ebad".* },
    .{ .model = .gbc, .path = "cgb-acid2/test.gbc", .rom = "197fb0bcec544f0400527fc707e0a94f55435974986e6986b424ace5de81720e".*, .rgb = "df86492849e620d0cd2d421013795997d083ddc2a1ef216b44bf6b9b2f603803".* },
};

fn verify(bytes: []const u8, expected: [64]u8) !void {
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &hash, .{});
    const actual = std.fmt.bytesToHex(hash, .lower);
    if (!std.mem.eql(u8, &actual, &expected)) {
        std.debug.print("expected {s}, got {s}\n", .{ expected, actual });
        return error.DigestMismatch;
    }
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 2) return error.ExpectedAcidDirectory;
    const core = try arena.create(miyu.Core);
    for (cases) |case| {
        const path = try std.fs.path.join(arena, &.{ args[1], case.path });
        std.debug.print("{s}: ROM ", .{path});
        const rom = try std.Io.Dir.cwd().readFileAlloc(init.io, path, arena, .limited(8 * 1024 * 1024));
        try verify(rom, case.rom);
        core.* = try .init(case.model, rom);
        for (0..30) |_| _ = try core.runFrame();
        const frame = core.frame();
        const rgb = try arena.alloc(u8, frame.pixels.len * 3);
        frame.rgb24(rgb);
        std.debug.print("OK, frame 30 RGB ", .{});
        try verify(rgb, case.rgb);
        std.debug.print("OK\n", .{});
    }
}
