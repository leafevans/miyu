// SPDX-License-Identifier: MPL-2.0

const std = @import("std");
const miyu = @import("miyu");

pub fn load(io: std.Io, arena: std.mem.Allocator, core: *miyu.Core, path: []const u8) !void {
    // Allow room for RTC metadata and saves larger than the autodetected default.
    const data = std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(256 * 1024)) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer arena.free(data);
    try core.loadSave(data, std.Io.Clock.real.now(io).toSeconds());
}

pub fn save(io: std.Io, arena: std.mem.Allocator, core: *miyu.Core, path: []const u8) !void {
    const size = core.saveSize();
    if (size == 0) return;
    const data = try arena.alloc(u8, size);
    defer arena.free(data);
    try core.writeSave(data, std.Io.Clock.real.now(io).toSeconds());

    var tmp = try std.Io.Dir.cwd().createFileAtomic(io, path, .{ .replace = true });
    defer tmp.deinit(io);
    try tmp.file.writeStreamingAll(io, data);
    try tmp.file.sync(io);
    try tmp.replace(io);
}
