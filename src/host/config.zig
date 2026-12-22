// SPDX-License-Identifier: MPL-2.0
//! Per-title host configuration parsed from a Miyu INI file: global `[miyu]`
//! settings and the GBA `[override.XXXX]` / Game Boy `[gb.override.XXXXXXXX]`
//! override sections.
//!
//! Section and key names are matched case-insensitively, names and values are
//! trimmed, blank lines and full-line `#`/`;` comments are skipped, and
//! repeated keys or sections use the last value. A repeated section merges into
//! its earlier record, so keys it omits keep their values. Inline `#`/`;` text
//! is never stripped from a value. Unknown sections, unknown keys and other
//! top-level settings are tolerated so existing override files load unchanged.
//!
//! Global keys are recognized at top level and inside `[miyu]` only:
//! - `log_level`: `err`/`error`, `warn`/`warning`, `info`, `debug` or `trace`
//!   (case-insensitive), exposed as `Config.log_level`.
//! - `frameskip`: unsigned decimal or `0x` hexadecimal warmup frame count,
//!   exposed as `Config.frameskip`.
//!
//! GBA `[override.XXXX]` keys (`savetype`, `hardware`, `idleLoop`) are
//! documented in `config/gba.zig`; Game Boy `[gb.override.XXXXXXXX]` keys
//! (`model`, `pal[i]`, `mbc`) in `config/gb.zig`.
//!
//! `Config.parse` owns its small override table and borrows nothing from the
//! input text. `applyGba` sets a save type before the first step (and before
//! `loadSave` sizes the battery image), so call it right after construction.
//! `applyGb` only applies palette data; model and MBC are resolved by the
//! caller before/at construction via `gbModelOverride` and `gbMbcOverride`.
const std = @import("std");
const Core = @import("../core.zig").Core;
const GbMbc = @import("../core.zig").GbMbc;
const Model = @import("../core.zig").Model;
const gba = @import("config/gba.zig");
const gb = @import("config/gb.zig");
const ini = @import("config/ini.zig");
const LogLevel = @import("log.zig").Level;

/// Selected GBA cartridge hardware, using the same bit meanings as
/// `gba/overrides.zig`: `rtc`, `rumble`, `solar` (light sensor), `gyro`,
/// `tilt`, `ereader`, `gb_player` and `gb_player_detection`.
pub const Hardware = gba.Hardware;
/// One merged `[override.XXXX]` record; see `config/gba.zig`.
pub const GbaOverride = gba.GbaOverride;
/// One merged `[gb.override.XXXXXXXX]` record; see `config/gb.zig`.
pub const GbOverride = gb.GbOverride;
/// Result of applying a GBA override; also reachable as `Config.GbaApplyResult`.
pub const GbaApplyResult = gba.GbaApplyResult;
/// Result of applying a GB override; also reachable as `Config.GbApplyResult`.
pub const GbApplyResult = gb.GbApplyResult;
/// Alias for `GbaApplyResult`, the result type of `applyGba`.
pub const ApplyResult = GbaApplyResult;

/// Parsed override table. Obtain with `Config.parse` and release with `deinit`.
pub const Config = struct {
    allocator: std.mem.Allocator,
    /// Merged GBA `[override.XXXX]` records in first-appearance order.
    gba_overrides: []gba.GbaOverride,
    /// Merged Game Boy `[gb.override.XXXXXXXX]` records in first-appearance order.
    gb_overrides: []gb.GbOverride,
    /// Global `[miyu]`/top-level log level, or null when the INI does not set one.
    log_level: ?LogLevel = null,
    /// Global `[miyu]`/top-level warmup frame count, or null when the INI does not set one.
    frameskip: ?u32 = null,

    /// Result of `applyGba`, the GBA override selected for the cartridge.
    pub const ApplyResult = gba.GbaApplyResult;
    /// Result of `applyGba` under the explicit name matching `GbApplyResult`.
    pub const GbaApplyResult = gba.GbaApplyResult;
    /// Result of `applyGb`, the GB override selected for the cartridge.
    pub const GbApplyResult = gb.GbApplyResult;
    /// Alias so callers can spell save type as `Config.SaveKind`.
    pub const SaveKind = Core.SaveKind;
    /// Alias so callers can spell the hardware mask as `Config.Hardware`.
    pub const Hardware = gba.Hardware;
    /// Alias so callers can spell GBA override records as `Config.GbaOverride`.
    pub const GbaOverride = gba.GbaOverride;
    /// Alias so callers can spell GB override records as `Config.GbOverride`.
    pub const GbOverride = gb.GbOverride;

    /// Parses `text` into an owned override table. `text` is borrowed only for the
    /// call and may be freed afterwards.
    ///
    /// Errors: `InvalidConfigEncoding` (non-UTF-8; a leading BOM is accepted),
    /// `InvalidConfigLine` (malformed line), `InvalidConfigValue` (recognized key,
    /// bad value), `UnsupportedHardware` (undefined hardware bits),
    /// `UnsupportedModel` (recognized GB model name without a modeled revision),
    /// `UnsupportedMbc` (well-formed GB `mbc` number outside the supported table).
    /// Nothing leaked on error.
    pub fn parse(allocator: std.mem.Allocator, text: []const u8) !Config {
        const body = try ini.body(text);
        var gba_table = gba.Table.init(allocator);
        errdefer gba_table.deinit();
        var gb_table = gb.Table.init(allocator);
        errdefer gb_table.deinit();

        // Top level and `[miyu]` recognize the global logger/frameskip keys;
        // every other section scopes them away.
        var in_global = true;
        var in_gba = false;
        var in_gb = false;
        var global_log_level: ?LogLevel = null;
        var global_frameskip: ?u32 = null;
        var lines = ini.Iterator.init(body);
        while (try lines.next()) |line| {
            switch (line) {
                .section => |name| {
                    in_global = std.ascii.eqlIgnoreCase(name, "miyu");
                    in_gba = gba_table.beginSection(name);
                    in_gb = gb_table.beginSection(name);
                },
                .pair => |pair| {
                    if (in_gba) {
                        try gba_table.applyKey(pair.key, pair.value);
                    } else if (in_gb) {
                        try gb_table.applyKey(pair.key, pair.value);
                    } else if (in_global) {
                        if (std.ascii.eqlIgnoreCase(pair.key, "log_level")) {
                            global_log_level = LogLevel.parse(pair.value) orelse return error.InvalidConfigValue;
                        } else if (std.ascii.eqlIgnoreCase(pair.key, "frameskip")) {
                            global_frameskip = try ini.parseU32(pair.value);
                        }
                    }
                    // Any other key in an override section, and every key in an
                    // unknown section, is tolerated and ignored.
                },
            }
        }

        const gba_overrides = try gba_table.toOwnedSlice();
        errdefer allocator.free(gba_overrides);
        const gb_overrides = try gb_table.toOwnedSlice();
        return .{
            .allocator = allocator,
            .gba_overrides = gba_overrides,
            .gb_overrides = gb_overrides,
            .log_level = global_log_level,
            .frameskip = global_frameskip,
        };
    }

    /// Releases both owned override tables and clears them. Safe to call more
    /// than once.
    pub fn deinit(self: *Config) void {
        if (self.gba_overrides.len != 0) self.allocator.free(self.gba_overrides);
        if (self.gb_overrides.len != 0) self.allocator.free(self.gb_overrides);
        self.gba_overrides = &.{};
        self.gb_overrides = &.{};
    }

    /// Applies this config's override for cartridge's game code to a GBA core
    /// before its first step. The per-key contract is in `config/gba.zig`.
    pub fn applyGba(self: *const Config, core: *Core) !gba.GbaApplyResult {
        return gba.apply(self.gba_overrides, core);
    }

    /// Returns the `model` configured for the ROM's 80-byte cartridge-header
    /// CRC32 (including `.auto` when the key is `auto`), or null when no
    /// `[gb.override.XXXXXXXX]` section matches or it has no `model` key.
    pub fn gbModelOverride(self: *const Config, rom: []const u8) ?Model {
        return gb.modelOverride(self.gb_overrides, rom);
    }

    /// Returns the mapper override configured for the ROM's 80-byte cartridge
    /// header CRC32 (`mbc`, mapped to `GbMbc`), or null when no
    /// `[gb.override.XXXXXXXX]` section matches or it has no `mbc` key. Never
    /// changes a core; resolve before construction and pass the result to
    /// `Core.initWithMbc`, `Core.initIntoWithMbc` or `Core.bootIntoWithMbc`.
    pub fn gbMbcOverride(self: *const Config, rom: []const u8) ?GbMbc {
        return gb.mbcOverride(self.gb_overrides, rom);
    }

    /// Applies this config's GB header-CRC override to a Game Boy core. The
    /// per-key contract is in `config/gb.zig`.
    pub fn applyGb(self: *const Config, core: *Core) !gb.GbApplyResult {
        return gb.apply(self.gb_overrides, core);
    }
};

/// Free-function form of `Config.applyGba`: applies the override matching the
/// cartridge's game code to a GBA core. Per-key behaviour and error cases are
/// documented in `config/gba.zig`.
pub fn applyGba(config: *const Config, core: *Core) !GbaApplyResult {
    return config.applyGba(core);
}

/// Free-function form of `Config.gbModelOverride`; see `config/gb.zig` for the
/// key and matching rules.
pub fn gbModelOverride(config: *const Config, rom: []const u8) ?Model {
    return config.gbModelOverride(rom);
}

/// Free-function form of `Config.gbMbcOverride`; see `config/gb.zig` for the
/// key and matching rules.
pub fn gbMbcOverride(config: *const Config, rom: []const u8) ?GbMbc {
    return config.gbMbcOverride(rom);
}

/// Free-function form of `Config.applyGb`: applies the override matching the
/// cartridge's header CRC to a Game Boy core. Per-key behaviour is documented
/// in `config/gb.zig`.
pub fn applyGb(config: *const Config, core: *Core) !GbApplyResult {
    return config.applyGb(core);
}

test {
    _ = @import("config/tests.zig");
}
