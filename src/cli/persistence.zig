// SPDX-License-Identifier: MPL-2.0
//! Battery and snapshot file helpers shared by the CLI binaries.
//!
//! All writes replace their target atomically; all reads use the caller-supplied arena.
const std = @import("std");
const miyu = @import("miyu");

/// Handles the `--path` probe shared by the CLI tool binaries: prints argv[0]
/// on stdout and returns true, or returns false when the arguments are not the
/// probe. Reading the executable path lets scripts locate a sibling `miyu`.
pub fn probePath(io: std.Io, args: []const []const u8) !bool {
    if (args.len != 2 or !std.mem.eql(u8, args[1], "--path")) return false;
    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(io, &buffer);
    try stdout.interface.print("{s}\n", .{args[0]});
    try stdout.interface.flush();
    return true;
}

/// Read a battery image into `core`, returning its size. A missing file isn't an error:
/// the caller gets `null` and may create the image on exit.
pub fn load(io: std.Io, arena: std.mem.Allocator, core: *miyu.Core, path: []const u8, now: i64) !?usize {
    // Room for RTC metadata and saves larger than the autodetected default.
    const data = std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(2 * 1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer arena.free(data);
    inferUnmarkedSaveKind(core, data.len);
    try core.loadSave(data, now);
    return data.len;
}

/// Unmarked GBA carts start in the lazy `.auto` state. If a battery image is
/// loaded before the game touches a save register, its length is the only clue,
/// so adopt the matching chip (file restores and `--import-save`, later rewritten
/// with the standard trailer). A 64 KiB image is ambiguous: it starts as Flash64
/// with a host-local `ambiguous` hint, and the first save-window store picks
/// SRAM64 unless it's the 0xAA flash-unlock write. `inferred` marks the chip came
/// from image length, so `save` may follow a later DMA/bank width probe instead
/// of rejecting.
pub fn inferUnmarkedSaveKind(core: *miyu.Core, data_len: usize) void {
    switch (core.*) {
        .gb => {},
        .gba => |*m| {
            if (m.bus.save.kind != .auto) return;
            m.bus.save.inferred = false;
            m.bus.save.ambiguous = false;
            const rtc_sizes = [_]usize{ 0, if (m.bus.rtc.enabled) 16 else 0 };
            const candidates = [_]struct { len: usize, kind: @TypeOf(m.bus.save.kind), ambiguous: bool }{
                .{ .len = 512, .kind = .eeprom512, .ambiguous = false },
                .{ .len = 8192, .kind = .eeprom8k, .ambiguous = false },
                .{ .len = 32768, .kind = .sram, .ambiguous = false },
                .{ .len = 65536, .kind = .flash64, .ambiguous = true },
                .{ .len = 131072, .kind = .flash128, .ambiguous = false },
            };
            for (candidates) |candidate| {
                for (rtc_sizes) |trailer| {
                    if (data_len == candidate.len + trailer) {
                        m.bus.save.kind = candidate.kind;
                        m.bus.save.inferred = true;
                        m.bus.save.ambiguous = candidate.ambiguous;
                        return;
                    }
                }
            }
        },
    }
}

/// Applies raw imported GBA battery bytes (`--import-save`). Without a forced
/// kind, an unmarked `.auto` cart adopts the chip matching the image length
/// (including the ambiguous 64 KiB hint) before the exact-width check, so SPS/
/// GSV files behave like `--save` images. A marker-pinned 512-byte EEPROM still
/// accepts an 8 KiB image. Returns `error.InvalidSaveSize` before touching RAM
/// when the image does not match the selected chip; `forced_kind` preserves an
/// explicit `--save-kind` selection. GBA cores only.
pub fn importBattery(core: *miyu.Core, raw: []const u8, forced_kind: bool) !void {
    if (core.* != .gba) return error.InvalidModel;
    const chip = &core.gba.bus.save;
    if (!forced_kind) {
        inferUnmarkedSaveKind(core, raw.len);
        if (chip.kind == .eeprom512 and raw.len == 8192) chip.kind = .eeprom8k;
    }
    if (chip.bytes().len != raw.len) return error.InvalidSaveSize;
    @memcpy(chip.bytes(), raw);
}

/// Replace the battery image at `path`. A runtime probe may widen an inferred
/// chip after load (e.g. a 512-byte EEPROM widened by a 14-bit DMA, or
/// Flash64 -> Flash128). Host-inferred kinds write the current chip image with
/// loaded bytes preserved: growth keeps the erased 0xFF tail, narrowing writes
/// only the detected part. Hardware-marker kinds still reject a mismatched
/// original with `InvalidSaveSize`, so a wrong-sized external save isn't
/// silently resized.
pub fn save(io: std.Io, arena: std.mem.Allocator, core: *miyu.Core, path: []const u8, loaded_size: ?usize, now: i64) !void {
    const size = core.saveSize();
    if (loaded_size) |original| {
        if (original != size) {
            const inferred = switch (core.*) {
                .gba => |*m| m.bus.save.inferred,
                .gb => false,
            };
            if (!inferred) return error.InvalidSaveSize;
        }
    }
    if (size == 0) return;
    const data = try arena.alloc(u8, size);
    defer arena.free(data);
    try core.writeSave(data, now);
    try writeAtomic(io, path, data);
}

/// Write `data` via a temp file renamed over `path`, so a crash never leaves a
/// half-written image.
pub fn writeAtomic(io: std.Io, path: []const u8, data: []const u8) !void {
    var tmp = try std.Io.Dir.cwd().createFileAtomic(io, path, .{ .replace = true });
    defer tmp.deinit(io);
    try tmp.file.writeStreamingAll(io, data);
    try tmp.file.sync(io);
    try tmp.replace(io);
}

test "importBattery infers unmarked GBA chips from the image length" {
    const a = std.testing.allocator;
    var rom: [0x200]u8 = @splat(0);
    const core = try a.create(miyu.Core);
    defer a.destroy(core);
    const cases = [_]struct { len: usize, kind: miyu.Core.SaveKind, ambiguous: bool }{
        .{ .len = 512, .kind = .eeprom512, .ambiguous = false },
        .{ .len = 8192, .kind = .eeprom8k, .ambiguous = false },
        .{ .len = 32768, .kind = .sram, .ambiguous = false },
        .{ .len = 65536, .kind = .flash64, .ambiguous = true },
        .{ .len = 131072, .kind = .flash128, .ambiguous = false },
    };
    for (cases) |case| {
        core.* = undefined;
        try core.initInto(.gba, &rom, null);
        try std.testing.expectEqual(miyu.Core.SaveKind.auto, core.gba.bus.save.kind);
        const raw = try a.alloc(u8, case.len);
        defer a.free(raw);
        for (raw, 0..) |*byte, i| byte.* = @truncate(i * 31 + 7);
        try importBattery(core, raw, false);
        try std.testing.expectEqual(case.kind, core.gba.bus.save.kind);
        try std.testing.expect(core.gba.bus.save.inferred);
        try std.testing.expectEqual(case.ambiguous, core.gba.bus.save.ambiguous);
        try std.testing.expectEqualSlices(u8, raw, core.gba.bus.save.bytes());
    }
}

test "importBattery keeps an explicit save kind and upgrades marked EEPROM" {
    const a = std.testing.allocator;
    var rom: [0x200]u8 = @splat(0);
    const core = try a.create(miyu.Core);
    defer a.destroy(core);
    // Explicit `--save-kind` wins over length inference.
    core.* = undefined;
    try core.initInto(.gba, &rom, null);
    try core.setSaveKind(.flash128);
    const forced = try a.alloc(u8, 131072);
    defer a.free(forced);
    @memset(forced, 0x5a);
    try importBattery(core, forced, true);
    try std.testing.expectEqual(miyu.Core.SaveKind.flash128, core.gba.bus.save.kind);
    try std.testing.expect(!core.gba.bus.save.inferred);
    try std.testing.expectEqualSlices(u8, forced, core.gba.bus.save.bytes());
    const wrong = try a.alloc(u8, 8192);
    defer a.free(wrong);
    @memset(wrong, 0x33);
    try std.testing.expectError(error.InvalidSaveSize, importBattery(core, wrong, true));
    try std.testing.expectEqualSlices(u8, forced, core.gba.bus.save.bytes());

    // Explicit `--save-kind auto` still infers from the imported length.
    core.* = undefined;
    try core.initInto(.gba, &rom, null);
    try core.setSaveKind(.auto);
    const inferred = try a.alloc(u8, 8192);
    defer a.free(inferred);
    @memset(inferred, 0x77);
    try importBattery(core, inferred, false);
    try std.testing.expectEqual(miyu.Core.SaveKind.eeprom8k, core.gba.bus.save.kind);
    try std.testing.expect(core.gba.bus.save.inferred);
    try std.testing.expectEqualSlices(u8, inferred, core.gba.bus.save.bytes());

    // A ROM marker pins the 512-byte EEPROM; an 8 KiB import upgrades it.
    var marked: [0x200]u8 = @splat(0);
    @memcpy(marked[0x100..0x108], "EEPROM_V");
    core.* = undefined;
    try core.initInto(.gba, &marked, null);
    try std.testing.expectEqual(miyu.Core.SaveKind.eeprom512, core.gba.bus.save.kind);
    try importBattery(core, inferred, false);
    try std.testing.expectEqual(miyu.Core.SaveKind.eeprom8k, core.gba.bus.save.kind);
    try std.testing.expectEqualSlices(u8, inferred, core.gba.bus.save.bytes());

    // Non-GBA cores reject the import instead of reaching into the GBA arm.
    var gb_rom: [0x200]u8 = @splat(0);
    core.* = undefined;
    try core.initInto(.gb, &gb_rom, null);
    try std.testing.expectError(error.InvalidModel, importBattery(core, inferred, false));
}
