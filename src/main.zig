// SPDX-License-Identifier: MPL-2.0

const std = @import("std");
const miyu = @import("miyu");

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len < 3 or args.len > 5) {
        std.debug.print("usage: miyu gb|gbc|gba ROM [frames] [output.ppm]\n", .{});
        return error.InvalidArguments;
    }
    const model = std.meta.stringToEnum(miyu.Model, args[1]) orelse return error.InvalidModel;
    const count = if (args.len >= 4) try std.fmt.parseInt(u32, args[3], 10) else 1;
    const cwd = std.Io.Dir.cwd();
    const rom = try cwd.readFileAlloc(init.io, args[2], arena, .limited(32 * 1024 * 1024 + 1));
    const core = try arena.create(miyu.Core);
    core.* = try .init(model, rom);
    for (0..count) |_| _ = try core.runFrame();
    const frame = core.frame();
    std.debug.print("{s} {d}x{d} frames={d}\n", .{ args[1], frame.width, frame.height, count });
    if (args.len == 5) {
        const data = try arena.alloc(u8, 32 + frame.pixels.len * 3);
        const header = try std.fmt.bufPrint(data, "P6\n{d} {d}\n255\n", .{ frame.width, frame.height });
        const end = header.len + frame.pixels.len * 3;
        frame.rgb24(data[header.len..end]);
        try cwd.writeFile(init.io, .{ .sub_path = args[4], .data = data[0..end] });
    }
}
