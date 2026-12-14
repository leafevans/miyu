// SPDX-License-Identifier: MPL-2.0
//! Long-run determinism check: hash video and audio in 600-frame blocks and
//! compare runs that start from a snapshot with runs that start from reset.
//!
//! The final machine state is written atomically to the path given last.
const std = @import("std");
const miyu = @import("miyu");
const persistence = @import("persistence.zig");
const Hash = std.crypto.hash.Blake3;

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    var buf: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(init.io, &buf);
    const out = &stdout.interface;
    if (args.len == 2 and std.mem.eql(u8, args[1], "--path")) {
        try out.print("{s}\n", .{args[0]});
        return out.flush();
    }
    if (args.len != 6) return error.ExpectedModelRomStartCountState;
    const model = std.meta.stringToEnum(miyu.Model, args[1]) orelse return error.InvalidModel;
    const cwd = std.Io.Dir.cwd();
    const rom = try cwd.readFileAlloc(init.io, args[2], arena, .limited(32 * 1024 * 1024 + 1));
    const start = try std.fmt.parseInt(u32, args[3], 10);
    const count = try std.fmt.parseInt(u32, args[4], 10);
    const core = try arena.create(miyu.Core);
    core.* = try .init(model, rom);
    if (start != 0) {
        const data = try cwd.readFileAlloc(init.io, args[5], arena, .limited(4 * 1024 * 1024));
        try core.loadState(arena, data);
    }
    var samples: [4096][2]i16 = undefined;
    var video = Hash.init(.{});
    var audio = Hash.init(.{});
    var total: u64 = 0;
    for (0..count) |i| {
        const index = start + i;
        core.setKeys(switch (index % 120) {
            0...29 => 1,
            30...59 => 3,
            60...89 => 0x10,
            else => 0,
        });
        const frame = try core.runFrame();
        video.update(std.mem.sliceAsBytes(frame.pixels));
        const n = core.drainAudio(&samples);
        total += n;
        audio.update(std.mem.sliceAsBytes(samples[0..n]));
        if ((index + 1) % 600 == 0) {
            var v: [32]u8 = undefined;
            var a: [32]u8 = undefined;
            video.final(&v);
            audio.final(&a);
            std.debug.print("{d} {d} {x} {x}\n", .{ index + 1, total, &v, &a });
            video = Hash.init(.{});
            audio = Hash.init(.{});
            total = 0;
        }
    }
    const state = try core.saveState(arena);
    try persistence.writeAtomic(init.io, args[5], state);
}
