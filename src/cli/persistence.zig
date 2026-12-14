// SPDX-License-Identifier: MPL-2.0

const std = @import("std");
const miyu = @import("miyu");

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

pub fn writeAtomic(io: std.Io, path: []const u8, data: []const u8) !void {
    var tmp = try std.Io.Dir.cwd().createFileAtomic(io, path, .{ .replace = true });
    defer tmp.deinit(io);
    try tmp.file.writeStreamingAll(io, data);
    try tmp.file.sync(io);
    try tmp.replace(io);
}
