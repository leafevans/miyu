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
// with the standard trailer). A 64 KiB image is ambiguous: it starts as Flash64
// (the historical default, still forcing --save-kind sram64 explicitly if
// wanted) but keeps a provisional hint; the first save-window store selects
// SRAM64 when it is not the 0xAA flash-unlock write. Runtime chip probes may
// still change the final size; `save` writes the current chip image instead of
// rejecting that valid refinement.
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

/// Replace the battery image at `path`. A runtime save-type probe may change
/// the chip width after an image chosen by length was loaded (for example an
/// inferred 512-byte EEPROM widened by a 14-bit DMA command, or an inferred
/// Flash64 widened to Flash128). For those host-inferred kinds the current
/// chip image is written with the already loaded bytes preserved; growth keeps
/// the backing store's erased 0xFF tail, while narrowing writes the bytes used
/// by the detected part. Hardware-marker kinds still reject a mismatched
/// original image with `InvalidSaveSize` so a wrong-sized external save is not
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

/// Write `data` through a temporary file and rename it over `path`, so a crash
/// never leaves a half-written image behind.
pub fn writeAtomic(io: std.Io, path: []const u8, data: []const u8) !void {
    var tmp = try std.Io.Dir.cwd().createFileAtomic(io, path, .{ .replace = true });
    defer tmp.deinit(io);
    try tmp.file.writeStreamingAll(io, data);
    try tmp.file.sync(io);
    try tmp.replace(io);
}
