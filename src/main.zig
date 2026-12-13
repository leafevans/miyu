// SPDX-License-Identifier: MPL-2.0

const std = @import("std");
const miyu = @import("miyu");

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const raw = try init.minimal.args.toSlice(arena);
    const native = raw.len >= 2 and std.mem.eql(u8, raw[1], "--bios");
    const replay = raw.len >= 3 and std.mem.eql(u8, raw[1], "--input");
    const args = if ((native or replay) and raw.len >= 3) raw[2..] else raw;
    if (args.len < 3 or args.len > 5) {
        std.debug.print("usage: miyu [--bios FILE | --input FRAME:KEYS,...] gb|gbc|gba ROM [frames] [output.ppm]\n", .{});
        return error.InvalidArguments;
    }
    const model = std.meta.stringToEnum(miyu.Model, args[1]) orelse return error.InvalidModel;
    const count = if (args.len >= 4) try std.fmt.parseInt(u32, args[3], 10) else 1;
    const cwd = std.Io.Dir.cwd();
    const rom = try cwd.readFileAlloc(init.io, args[2], arena, .limited(32 * 1024 * 1024 + 1));
    const core = try arena.create(miyu.Core);
    if (native) {
        const image = try cwd.readFileAlloc(init.io, raw[2], arena, .limited(16385));
        const known = try miyu.knownFirmware(model, image);
        std.debug.print("BIOS: {s}\n", .{if (known) "known" else "custom"});
        core.* = try .initWithBios(model, rom, image);
        var elapsed: u64 = 0;
        const entry: u32 = if (model == .gba) 0x08000000 else 0x100;
        const budget: u64 = if (model == .gba) 167772160 else 41943040;
        errdefer std.debug.print("Boot failed: pc=0x{x} cycles={d}\n", .{ core.pc(), elapsed });
        while (core.pc() != entry or (model != .gba and core.gb.bus.boot != null)) {
            if (elapsed >= budget) return error.BootTimeout;
            elapsed += try core.step();
        }
        std.debug.print("Boot: pc=0x{x} cycles={d}\n", .{ core.pc(), elapsed });
    } else core.* = try .init(model, rom);
    var next: u32 = 0;
    if (replay) {
        var events = std.mem.tokenizeScalar(u8, raw[2], ',');
        while (events.next()) |event| {
            const sep = std.mem.indexOfScalar(u8, event, ':') orelse return error.InvalidInput;
            const at = try std.fmt.parseInt(u32, event[0..sep], 10);
            if (at < next) return error.InvalidInput;
            if (at >= count) break;
            // Cinema samples input at the preceding VBlank, before line zero.
            if (model == .gba and at != 0) {
                const cycle = @as(u64, at - 1) * 280896 + 160 * 1232;
                while (core.gba.cycles < cycle) _ = try core.step();
            } else for (next..at) |_| _ = try core.runFrame();
            core.setKeys(try std.fmt.parseInt(u16, event[sep + 1 ..], 16));
            next = at;
        }
    }
    if (replay and model == .gba) {
        while (core.gba.cycles < @as(u64, count) * 280896) _ = try core.runFrame();
    } else for (next..count) |_| _ = try core.runFrame();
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
