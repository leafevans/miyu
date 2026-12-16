// SPDX-License-Identifier: MPL-2.0
//! ROM-adjacent sidecar discovery for the CLI. Explicit flags always win;
//! otherwise the first existing same-stem file for each category is used.
const std = @import("std");

pub const patch_extensions = [_][]const u8{ ".ips", ".ups", ".bps" };
pub const save_extensions = [_][]const u8{ ".sav", ".srm" };
pub const cheats_extensions = [_][]const u8{".cheats"};
pub const state_extensions = [_][]const u8{".state"};
pub const symbols_extensions = [_][]const u8{ ".sym", ".elf" };

/// Replaces the final extension of `rom_path` (after the last separator) with
/// `suffix`, preserving its directory and any earlier dots.
pub fn candidate(allocator: std.mem.Allocator, rom_path: []const u8, suffix: []const u8) ![]u8 {
    var last_sep: ?usize = null;
    for (rom_path, 0..) |c, i| if (c == '/' or c == '\\') {
        last_sep = i;
    };
    const search_start = if (last_sep) |i| i + 1 else 0;
    var stem_end = rom_path.len;
    if (std.mem.lastIndexOfScalar(u8, rom_path, '.')) |dot| {
        if (dot >= search_start) stem_end = dot;
    }
    return std.fmt.allocPrint(allocator, "{s}{s}", .{ rom_path[0..stem_end], suffix });
}

/// Finds the first existing same-stem sidecar for any of `extensions`.
pub fn findFirst(io: anytype, cwd: std.Io.Dir, allocator: std.mem.Allocator, rom_path: []const u8, extensions: []const []const u8) !?[]const u8 {
    for (extensions) |ext| {
        const path = try candidate(allocator, rom_path, ext);
        if (cwd.statFile(io, path, .{})) |_| {
            return path;
        } else |err| switch (err) {
            error.FileNotFound => allocator.free(path),
            else => return err,
        }
    }
    return null;
}

test "sidecar candidates replace only the final extension" {
    const a = std.testing.allocator;
    const p = try candidate(a, "/games/Pokemon.v1.gb", ".sav");
    defer a.free(p);
    try std.testing.expectEqualStrings("/games/Pokemon.v1.sav", p);
    const w = try candidate(a, "C:\\roms\\Tetris.gbc", ".ips");
    defer a.free(w);
    try std.testing.expectEqualStrings("C:\\roms\\Tetris.ips", w);
    const bare = try candidate(a, "rom", ".state");
    defer a.free(bare);
    try std.testing.expectEqualStrings("rom.state", bare);
    const hidden = try candidate(a, "/dir/.gb", ".cheats");
    defer a.free(hidden);
    try std.testing.expectEqualStrings("/dir/.gb.cheats", hidden);
}
