// SPDX-License-Identifier: MPL-2.0
//! Battery and snapshot file helpers shared by the CLI binaries.
//!
//! All writes replace their target atomically; all reads use the arena that the
//! caller passes in.
const std = @import("std");
const miyu = @import("miyu");

/// Read a battery image into `core` and return its size. A missing file is not
/// an error: the caller receives `null` and may create the image on exit.
pub fn load(io: std.Io, arena: std.mem.Allocator, core: *miyu.Core, path: []const u8) !?usize {
    // Allow room for RTC metadata and saves larger than the autodetected default.
    const data = std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(2 * 1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer arena.free(data);
    try core.loadSave(data, std.Io.Clock.real.now(io).toSeconds());
    return data.len;
}

/// Replace the battery image at `path`. `loaded_size` guards against a save type
/// that changed after the original file was read; a mismatch fails before the
/// file is touched.
pub fn save(io: std.Io, arena: std.mem.Allocator, core: *miyu.Core, path: []const u8, loaded_size: ?usize) !void {
    const size = core.saveSize();
    // A later DMA probe can contradict the size inferred from the original save.
    if (loaded_size) |original| {
        if (original != size) return error.InvalidSaveSize;
    }
    if (size == 0) return;
    const data = try arena.alloc(u8, size);
    defer arena.free(data);
    try core.writeSave(data, std.Io.Clock.real.now(io).toSeconds());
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
