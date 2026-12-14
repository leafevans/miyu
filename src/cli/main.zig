// SPDX-License-Identifier: MPL-2.0
//! Headless CLI: parse options, prepare cartridge images and run a fixed number
//! of frames before writing snapshots, battery data or a PPM frame.
//!
//! Every path is borrowed from the argument arena. The core lives on the heap
//! because a machine contains several hundred kilobytes of embedded RAM.
const std = @import("std");
const miyu = @import("miyu");
const persistence = @import("persistence.zig");

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const raw = try init.minimal.args.toSlice(arena);
    var args = raw;
    var bios_path: ?[]const u8 = null;
    var patch_path: ?[]const u8 = null;
    var input: ?[]const u8 = null;
    var save_path: ?[]const u8 = null;
    var card: ?[]const u8 = null;
    var imported: ?[]const u8 = null;
    var exported: ?[]const u8 = null;
    var mapper: ?miyu.MapperKind = null;
    var state_in: ?[]const u8 = null;
    var state_out: ?[]const u8 = null;
    var kind: ?miyu.Core.SaveKind = null;
    while (args.len >= 3 and std.mem.startsWith(u8, args[1], "--")) : (args = args[2..]) {
        const option = args[1];
        if (std.mem.eql(u8, option, "--bios")) {
            bios_path = args[2];
        } else if (std.mem.eql(u8, option, "--patch")) {
            patch_path = args[2];
        } else if (std.mem.eql(u8, option, "--input")) {
            input = args[2];
        } else if (std.mem.eql(u8, option, "--card")) {
            card = args[2];
        } else if (std.mem.eql(u8, option, "--mapper")) {
            mapper = std.meta.stringToEnum(miyu.MapperKind, args[2]) orelse return error.InvalidMapper;
        } else if (std.mem.eql(u8, option, "--import-save")) {
            imported = args[2];
        } else if (std.mem.eql(u8, option, "--export-save")) {
            exported = args[2];
        } else if (std.mem.eql(u8, option, "--save")) {
            save_path = args[2];
        } else if (std.mem.eql(u8, option, "--state-in")) {
            state_in = args[2];
        } else if (std.mem.eql(u8, option, "--state-out")) {
            state_out = args[2];
        } else if (std.mem.eql(u8, option, "--save-kind")) {
            kind = std.meta.stringToEnum(miyu.Core.SaveKind, args[2]) orelse return error.InvalidSaveKind;
        } else return error.InvalidArguments;
    }
    const replay = input != null;
    if (args.len < 3 or args.len > 5) {
        std.debug.print("usage: miyu [--bios FILE] [--patch FILE] [--card FILE] [--mapper TYPE] [--import-save FILE] [--export-save FILE.sps|FILE.gsv] [--input FRAME:KEYS,...] [--save FILE] [--state-in FILE] [--state-out FILE] [--save-kind TYPE] gb|gbc|gbc_auto|gba ROM [frames] [output.ppm]\n", .{});
        return error.InvalidArguments;
    }
    const model = std.meta.stringToEnum(miyu.Model, args[1]) orelse return error.InvalidModel;
    const count = if (args.len >= 4) try std.fmt.parseInt(u32, args[3], 10) else 1;
    const cwd = std.Io.Dir.cwd();
    if ((card != null or imported != null or exported != null) and model != .gba) return error.ExpectedGba;
    if (imported != null and (state_in != null or save_path != null)) return error.ConflictingSaveSources;
    const output = if (args.len == 5) args[4] else null;
    const outputs = [_]?[]const u8{ output, state_out, save_path, exported };
    for (outputs, 0..) |maybe, i| {
        const dest = maybe orelse continue;
        for ([_]?[]const u8{ args[2], bios_path, patch_path, imported, card }) |source_path| {
            if (source_path) |source| if (std.mem.eql(u8, dest, source)) return error.ConflictingPaths;
        }
        for (outputs[0..i]) |other| {
            if (other) |previous| if (std.mem.eql(u8, dest, previous)) return error.ConflictingPaths;
        }
    }
    if (state_in != null and save_path != null) return error.ConflictingSaveSources;
    const source = try cwd.readFileAlloc(init.io, args[2], arena, .limited(32 * 1024 * 1024 + 1));
    const rom = if (patch_path) |path| try miyu.Patch.apply(arena, source, try cwd.readFileAlloc(init.io, path, arena, .limited(64 * 1024 * 1024))) else source;
    const core = try arena.create(miyu.Core);
    if (bios_path) |path| {
        const image = try cwd.readFileAlloc(init.io, path, arena, .limited(16385));
        const known = try miyu.knownFirmware(model, image);
        std.debug.print("BIOS: {s}\n", .{if (known) "known" else "custom"});
        try core.bootInto(model, rom, image, mapper);
    } else try core.initInto(model, rom, mapper);
    if (core.* == .gb and core.gb.bus.flashSize() != 0) {
        // MBC6 keeps its 1 MiB flash off the machine; the CLI owns the buffer.
        const flash = try arena.create([0x100000]u8);
        @memset(flash, 0xff);
        core.gb.bus.flash = flash;
    }
    if (kind) |k| try core.setSaveKind(k);
    var loaded_size: ?usize = null;
    if (save_path) |path| {
        loaded_size = try persistence.load(init.io, arena, core, path);
    }
    if (imported) |path| {
        const raw_save = try miyu.SharkPort.decode(arena, rom, try cwd.readFileAlloc(init.io, path, arena, .limited(1024 * 1024)));
        const chip = &core.gba.bus.save;
        if (kind == null and chip.kind == .eeprom512 and raw_save.len == 8192) chip.kind = .eeprom8k;
        if (chip.bytes().len != raw_save.len) return error.InvalidSaveSize;
        @memcpy(chip.bytes(), raw_save);
    }
    if (core.* == .gba and core.gba.bus.reader != null) miyu.EReader.calibrate(core.gba.bus.save.bytes());
    if (state_in) |path| {
        const data = try cwd.readFileAlloc(init.io, path, arena, .limited(4 * 1024 * 1024));
        defer arena.free(data);
        try core.loadState(arena, data);
    } else if (bios_path != null) {
        var elapsed: u64 = 0;
        // Cap boot at roughly ten seconds of emulated time (about 597 frames).
        const entry: u32 = if (model == .gba) 0x08000000 else 0x100;
        const budget: u64 = if (model == .gba) 167772160 else 41943040;
        errdefer std.debug.print("Boot failed: pc=0x{x} cycles={d}\n", .{ core.pc(), elapsed });
        while (core.pc() != entry or (model != .gba and core.gb.bus.boot != null)) {
            if (elapsed >= budget) return error.BootTimeout;
            elapsed += try core.step();
        }
        std.debug.print("Boot: pc=0x{x} cycles={d}\n", .{ core.pc(), elapsed });
    }
    if (card) |path| {
        const reader = if (core.gba.bus.reader) |*device| device else return error.ExpectedEReader;
        if (!reader.queueCard(try cwd.readFileAlloc(init.io, path, arena, .limited(5457)))) return error.InvalidCard;
    }
    const origin = if (model == .gba) core.gba.cycles / 280896 * 280896 else 0;
    var next: u32 = 0;
    if (input) |events_text| {
        var events = std.mem.tokenizeScalar(u8, events_text, ',');
        while (events.next()) |event| {
            const sep = std.mem.indexOfScalar(u8, event, ':') orelse return error.InvalidInput;
            const at = try std.fmt.parseInt(u32, event[0..sep], 10);
            if (at < next) return error.InvalidInput;
            if (at >= count) break;
            // Cinema samples input at the preceding VBlank, before line zero.
            if (model == .gba and at != 0) {
                const cycle = origin + @as(u64, at - 1) * 280896 + 160 * 1232;
                while (core.gba.cycles < cycle) _ = try core.step();
            } else for (next..at) |_| _ = try core.runFrame();
            core.setKeys(try std.fmt.parseInt(u16, event[sep + 1 ..], 16));
            next = at;
        }
    }
    if (replay and model == .gba) {
        while (core.gba.cycles < origin + @as(u64, count) * 280896) _ = try core.runFrame();
    } else for (next..count) |_| _ = try core.runFrame();
    if (exported) |path| {
        const format: miyu.SharkPort.Format = if (std.ascii.endsWithIgnoreCase(path, ".gsv")) .gsv else if (std.ascii.endsWithIgnoreCase(path, ".sps") or std.ascii.endsWithIgnoreCase(path, ".xps")) .sps else return error.InvalidSaveFormat;
        const encoded = try miyu.SharkPort.encode(arena, format, rom, core.gba.bus.save.bytes());
        try persistence.writeAtomic(init.io, path, encoded);
    }
    if (save_path) |path| try persistence.save(init.io, arena, core, path, loaded_size);
    if (state_out) |path| {
        const data = try core.saveState(arena);
        defer arena.free(data);
        try persistence.writeAtomic(init.io, path, data);
    }
    const frame = core.frame();
    std.debug.print("{s} {d}x{d} frames={d}\n", .{ args[1], frame.width, frame.height, count });
    if (output) |path| {
        const data = try arena.alloc(u8, 32 + frame.pixels.len * 3);
        const header = try std.fmt.bufPrint(data, "P6\n{d} {d}\n255\n", .{ frame.width, frame.height });
        const end = header.len + frame.pixels.len * 3;
        frame.rgb24(data[header.len..end]);
        try cwd.writeFile(init.io, .{ .sub_path = path, .data = data[0..end] });
    }
}
