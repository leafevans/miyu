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

// Unmarked GBA carts start in the lazy `.auto` state. If a battery image is
// loaded before the game touches a save register, its length is the only clue,
// so adopt the matching chip (file restores, later rewritten with the standard
// trailer). A 64 KiB image is ambiguous: it starts as Flash64 with a host-local
// `ambiguous` hint, and the first save-window store picks SRAM64 unless it's
// the 0xAA flash-unlock write. `inferred` marks the chip came from image
// length, so `save` may follow a later DMA/bank width probe instead of rejecting.
fn inferUnmarkedSaveKind(core: *miyu.Core, data_len: usize) void {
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
