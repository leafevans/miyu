// SPDX-License-Identifier: MPL-2.0
//! Portable host directories for Miyu config, data and cache files.
//!
//! Per-directory order: `MIYU_CONFIG_DIR`/`MIYU_DATA_DIR`/`MIYU_CACHE_DIR`
//! (relative paths are allowed and resolved against the process cwd) >
//! `MIYU_HOME` + `config`/`data`/`cache` children > platform defaults
//! (APPDATA/LOCALAPPDATA on Windows, Application Support/Caches on macOS,
//! XDG_CONFIG_HOME/XDG_DATA_HOME/XDG_CACHE_HOME or HOME elsewhere). With no
//! home variables at all the fallback is `./.miyu/<kind>`. Whitespace-only
//! variables count as unset.
const std = @import("std");
const builtin = @import("builtin");

/// Owned directory set returned by `resolve`/`resolveFor`; free with `deinit`.
pub const Paths = struct {
    /// Basename looked up in `config_dir` by the CLI when `--config` is absent.
    pub const config_file_name = "miyu.ini";

    allocator: std.mem.Allocator,
    /// Owned directory for `miyu.ini` and other user configuration.
    config_dir: []u8,
    /// Owned directory for saves, firmware and other user data.
    data_dir: []u8,
    /// Owned directory for caches that may be recreated.
    cache_dir: []u8,

    /// Host conventions used to choose default directories when environment
    /// overrides are absent.
    pub const Platform = enum { windows, macos, linux };

    /// Frees the three owned directory strings and leaves the value undefined;
    /// call it once per resolved set.
    pub fn deinit(self: *Paths) void {
        self.allocator.free(self.config_dir);
        self.allocator.free(self.data_dir);
        self.allocator.free(self.cache_dir);
        self.* = undefined;
    }

    /// Resolves directories for the host platform and environment.
    pub fn resolve(allocator: std.mem.Allocator, env: anytype) !Paths {
        return resolveFor(allocator, env, currentPlatform());
    }

    /// Deterministic resolver for tests and cross-platform embedders.
    /// Environment variables are read through `env.get`, and every returned
    /// directory is owned by `allocator`.
    pub fn resolveFor(allocator: std.mem.Allocator, env: anytype, platform: Platform) !Paths {
        const config_dir = if (nonEmpty(env, "MIYU_CONFIG_DIR")) |dir|
            try allocator.dupe(u8, dir)
        else
            try defaultDir(allocator, env, platform, .config);
        errdefer allocator.free(config_dir);
        const data_dir = if (nonEmpty(env, "MIYU_DATA_DIR")) |dir|
            try allocator.dupe(u8, dir)
        else
            try defaultDir(allocator, env, platform, .data);
        errdefer allocator.free(data_dir);
        const cache_dir = if (nonEmpty(env, "MIYU_CACHE_DIR")) |dir|
            try allocator.dupe(u8, dir)
        else
            try defaultDir(allocator, env, platform, .cache);
        errdefer allocator.free(cache_dir);
        return .{ .allocator = allocator, .config_dir = config_dir, .data_dir = data_dir, .cache_dir = cache_dir };
    }
};

fn currentPlatform() Paths.Platform {
    return if (builtin.os.tag == .windows) .windows else if (builtin.os.tag == .macos) .macos else .linux;
}

/// Which of the three well-known directories is being resolved.
const DirectoryKind = enum { config, data, cache };

fn directoryName(kind: DirectoryKind) []const u8 {
    return switch (kind) {
        .config => "config",
        .data => "data",
        .cache => "cache",
    };
}

fn nonEmpty(env: anytype, key: []const u8) ?[]const u8 {
    const value = env.get(key) orelse return null;
    const trimmed = std.mem.trim(u8, value, " \t\r\n");
    return if (trimmed.len == 0) null else trimmed;
}

fn defaultDir(allocator: std.mem.Allocator, env: anytype, platform: Paths.Platform, kind: DirectoryKind) ![]u8 {
    // A single portable root keeps config/data/cache together next to a device
    // or USB stick while retaining the three well-known subdirectories.
    if (nonEmpty(env, "MIYU_HOME")) |root| {
        return std.fs.path.join(allocator, &.{ root, directoryName(kind) });
    }
    switch (platform) {
        .windows => {
            const home = nonEmpty(env, "USERPROFILE") orelse nonEmpty(env, "HOME");
            if (kind == .cache) {
                if (nonEmpty(env, "LOCALAPPDATA")) |local| return std.fs.path.join(allocator, &.{ local, "miyu", "cache" });
            } else if (nonEmpty(env, "APPDATA")) |roaming| {
                return std.fs.path.join(allocator, &.{ roaming, "miyu" });
            }
            if (home) |h| return std.fs.path.join(allocator, &.{ h, ".miyu", directoryName(kind) });
        },
        .macos => {
            if (nonEmpty(env, "HOME") orelse nonEmpty(env, "USERPROFILE")) |home| {
                return switch (kind) {
                    .config, .data => std.fs.path.join(allocator, &.{ home, "Library", "Application Support", "miyu" }),
                    .cache => std.fs.path.join(allocator, &.{ home, "Library", "Caches", "miyu" }),
                };
            }
        },
        .linux => {
            const home = nonEmpty(env, "HOME") orelse nonEmpty(env, "USERPROFILE");
            const xdg_key = switch (kind) {
                .config => "XDG_CONFIG_HOME",
                .data => "XDG_DATA_HOME",
                .cache => "XDG_CACHE_HOME",
            };
            if (nonEmpty(env, xdg_key)) |base| return std.fs.path.join(allocator, &.{ base, "miyu" });
            if (home) |h| {
                return std.fs.path.join(allocator, &.{ h, switch (kind) {
                    .config => ".config",
                    .data => ".local/share",
                    .cache => ".cache",
                }, "miyu" });
            }
        },
    }
    return std.fs.path.join(allocator, &.{ ".miyu", directoryName(kind) });
}

const FakeEnv = struct {
    entries: []const [2][]const u8,
    fn get(self: *const FakeEnv, key: []const u8) ?[]const u8 {
        for (self.entries) |entry| if (std.mem.eql(u8, entry[0], key)) return entry[1];
        return null;
    }
};

fn pathEql(a: []const u8, b: []const u8) bool {
    // Compare path components so tests accept either separator on any host.
    var ia = std.mem.tokenizeAny(u8, a, "/\\");
    var ib = std.mem.tokenizeAny(u8, b, "/\\");
    while (true) {
        const na = ia.next();
        const nb = ib.next();
        if (na == null or nb == null) return na == null and nb == null;
        if (!std.mem.eql(u8, na.?, nb.?)) return false;
    }
}

fn expectPaths(paths: *const Paths, expected_config: []const u8, expected_data: []const u8, expected_cache: []const u8) !void {
    try std.testing.expect(pathEql(expected_config, paths.config_dir));
    try std.testing.expect(pathEql(expected_data, paths.data_dir));
    try std.testing.expect(pathEql(expected_cache, paths.cache_dir));
}

test "paths resolve XDG and Windows defaults per platform" {
    const a = std.testing.allocator;
    const linux_env: FakeEnv = .{ .entries = &.{
        .{ "HOME", "/home/player" },
        .{ "XDG_CONFIG_HOME", "/cfg" },
    } };
    var linux = try Paths.resolveFor(a, &linux_env, .linux);
    defer linux.deinit();
    try expectPaths(&linux, "/cfg/miyu", "/home/player/.local/share/miyu", "/home/player/.cache/miyu");

    const win_env: FakeEnv = .{ .entries = &.{
        .{ "APPDATA", "C:\\Users\\player\\AppData\\Roaming" },
        .{ "LOCALAPPDATA", "C:\\Users\\player\\AppData\\Local" },
        .{ "USERPROFILE", "C:\\Users\\player" },
    } };
    var win = try Paths.resolveFor(a, &win_env, .windows);
    defer win.deinit();
    try expectPaths(&win, "C:\\Users\\player\\AppData\\Roaming\\miyu", "C:\\Users\\player\\AppData\\Roaming\\miyu", "C:\\Users\\player\\AppData\\Local\\miyu\\cache");

    const mac_env: FakeEnv = .{ .entries = &.{.{ "HOME", "/Users/player" }} };
    var mac = try Paths.resolveFor(a, &mac_env, .macos);
    defer mac.deinit();
    try expectPaths(&mac, "/Users/player/Library/Application Support/miyu", "/Users/player/Library/Application Support/miyu", "/Users/player/Library/Caches/miyu");
}

test "paths honor portable root and per-directory overrides" {
    const a = std.testing.allocator;
    const env: FakeEnv = .{ .entries = &.{
        .{ "MIYU_HOME", "portable/miyu" },
        .{ "MIYU_CONFIG_DIR", "custom-config" },
        .{ "MIYU_CACHE_DIR", "  /tmp/cache  " },
        .{ "HOME", "/home/player" },
    } };
    var paths = try Paths.resolveFor(a, &env, .linux);
    defer paths.deinit();
    try expectPaths(&paths, "custom-config", "portable/miyu/data", "/tmp/cache");

    // Without any home variables the fallback stays inside the current directory.
    const bare: FakeEnv = .{ .entries = &.{} };
    var fallback = try Paths.resolveFor(a, &bare, .linux);
    defer fallback.deinit();
    try expectPaths(&fallback, ".miyu/config", ".miyu/data", ".miyu/cache");

    // Empty or whitespace-only overrides are ignored rather than yielding empty paths.
    const blanks: FakeEnv = .{ .entries = &.{ .{ "MIYU_HOME", "   " }, .{ "MIYU_CONFIG_DIR", "" } } };
    var blank_paths = try Paths.resolveFor(a, &blanks, .windows);
    defer blank_paths.deinit();
    try expectPaths(&blank_paths, ".miyu/config", ".miyu/data", ".miyu/cache");
}
