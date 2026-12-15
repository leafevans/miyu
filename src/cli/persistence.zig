// SPDX-License-Identifier: MPL-2.0
//! Battery and snapshot file helpers shared by the CLI binaries.
//!
//! All writes replace their target atomically; all reads use the arena that the
//! caller passes in.
const std = @import("std");
const miyu = @import("miyu");

/// Read a battery image into `core` and return its size. A missing file is not
/// an error: the caller receives `null` and may create the image on exit.
pub fn load(io: std.Io, arena: std.mem.Allocator, core: *miyu.Core, path: []const u8, now: i64) !?usize {
    // Allow room for RTC metadata and saves larger than the autodetected default.
    const data = std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(2 * 1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer arena.free(data);
    inferUnmarkedSaveKind(core, data.len);
    try core.loadSave(data, now);
    return data.len;
}

// Unmarked GBA carts start in the lazy `.auto` state. When an existing battery
// image is loaded before the game touches a save register, its length is the
// only clue; adopt the matching chip so the file can be restored (and rewritten
// in the selected trailer format). Ambiguous 64 KiB images pick Flash64; pass
// --save-kind sram64 for a 64 KiB SRAM cart.
fn inferUnmarkedSaveKind(core: *miyu.Core, data_len: usize) void {
    switch (core.*) {
        .gb => {},
        .gba => |*m| {
            if (m.bus.save.kind != .auto) return;
            const rtc_sizes = [_]usize{ 0, if (m.bus.rtc.enabled) 16 else 0, if (m.bus.rtc.enabled) 24 else 0 };
            const candidates = [_]struct { len: usize, kind: @TypeOf(m.bus.save.kind) }{
                .{ .len = 512, .kind = .eeprom512 },
                .{ .len = 8192, .kind = .eeprom8k },
                .{ .len = 32768, .kind = .sram },
                .{ .len = 65536, .kind = .flash64 },
                .{ .len = 131072, .kind = .flash128 },
            };
            for (candidates) |candidate| {
                for (rtc_sizes) |trailer| {
                    if (data_len == candidate.len + trailer) {
                        m.bus.save.kind = candidate.kind;
                        return;
                    }
                }
            }
        },
    }
}

/// Replace the battery image at `path`. `loaded_size` guards against a save type
/// that changed after the original file was read; a mismatch fails before the
/// file is touched.
pub fn save(io: std.Io, arena: std.mem.Allocator, core: *miyu.Core, path: []const u8, loaded_size: ?usize, now: i64, format: miyu.RtcSaveFormat) !void {
    const size = core.saveSizeFor(format);
    // A later DMA probe can contradict the size inferred from the original save.
    // A legacy RTC trailer may be rewritten as an mGBA trailer (or vice versa),
    // so either known clock-trailer size is acceptable as the loaded size.
    if (loaded_size) |original| {
        if (original != core.saveSizeFor(.mgba) and original != core.saveSizeFor(.miyu)) return error.InvalidSaveSize;
    }
    if (size == 0) return;
    const data = try arena.alloc(u8, size);
    defer arena.free(data);
    try core.writeSaveFormat(data, now, format);
    try writeAtomic(io, path, data);
}

/// Write `data` through a temporary file and rename it over `path`, so a crash
/// never leaves a half-written image behind.
pub fn writeAtomic(io: std.Io, path: []const u8, data: []const u8) !void {
    var tmp = try std.Io.Dir.cwd().createFileAtomic(io, path, .{ .replace = true });
    defer tmp.deinit(io);
    try tmp.file.writeStreamingAll(io, data);
    try tmp.file.sync(io);
    try tmp.replace(io);
}
