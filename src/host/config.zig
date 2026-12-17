// SPDX-License-Identifier: MPL-2.0
//! Miyu per-title overrides read from an INI file: GBA `[override.XXXX]` and
//! Game Boy `[gb.override.XXXXXXXX]`.
//!
//! GBA sections use `XXXX`, the four-byte game code at ROM offset 0xAC. Game
//! Boy sections use eight hex digits giving the CRC32 of the 80-byte cartridge
//! header (ROM 0x100..0x150). Section and key names are matched
//! case-insensitively, names and values are trimmed, blank lines and
//! full-line `#`/`;` comments are skipped, and repeated keys or sections use
//! the last value. Unknown sections, unknown keys and top-level settings are
//! tolerated so existing override files load unchanged.
//!
//! Recognized keys inside a GBA override section:
//! - `savetype`: SRAM, SRAM512, EEPROM, EEPROM512, FLASH512, FLASH1M, NONE or
//!   AUTODETECT, mapped to `Core.SaveKind`.
//! - `hardware`: decimal or `0x` hexadecimal hardware bitmask. RTC (1),
//!   RUMBLE (2), LIGHT_SENSOR (4), GYRO (8), TILT (16), GB_PLAYER (32),
//!   GB_PLAYER_DETECTION (64) and EREADER (128) are applied. Undefined bits are
//!   rejected with `error.UnsupportedHardware`, never approximated.
//!   `HW_NO_OVERRIDE` (0x8000) suppresses hardware replacement entirely.
//! - `idleLoop`: hexadecimal address applied as the GBA idle-loop override; an
//!   explicit address disables automatic loop detection (`0xFFFFFFFF` leaves
//!   automatic detection on). Reported through `ApplyResult.idle_loop_applied`.
//!
//! Recognized keys inside a GB override section:
//! - `model`: `auto`, `dmg`/`gb`, `cgb`/`gbc`, `sgb`, `sgb2`, `mgb`, `agb`,
//!   `scgb`, `dmg0`, `cgb0` or `cgbe` (case-insensitive). `.auto` keeps
//!   automatic selection. `hgb` reports `error.UnsupportedModel`; any other
//!   value fails with `error.InvalidConfigValue`. The model is informational:
//!   callers apply it before construction and it never overrides an explicit
//!   CLI model.
//! - `pal[0]`..`pal[11]`: decimal or `0x` hexadecimal 24-bit RGB (0xRRGGBB).
//!   The color is packed to 15-bit BGR555 as:
//!   `((c & 0xF8) << 7) | ((c & 0xF800) >> 6) | ((c & 0xF80000) >> 19)`.
//!   Writing `pal[i]` sets slot i, plus i+4 if i<8 and i+8 if i<4, so BG
//!   entries propagate to OBJ palettes 0/1. Slots not written keep the default
//!   DMG colors. Values above 0xFFFFFF and malformed numbers fail with
//!   `error.InvalidConfigValue`; a malformed `pal[...]` key or an index above
//!   11 is also `error.InvalidConfigValue`. Any `pal` key makes
//!   `GbApplyResult.palette_applied` true and replaces the core's 12-color
//!   palette via `Core.setDmgColors`.
//! - `mbc`: decimal or `0x` hexadecimal u32 naming the cartridge mapper
//!   override, mapped with the shared numeric table (`gbMbcFromValue`):
//!   0 NONE (`none`), 1 MBC1, 2 MBC2, 3 MBC3, 5 MBC5, 6 MBC6, 7 MBC7,
//!   0x10 MMM01, 0x11 HuC1, 0x12 HuC3, 0x13 Pocket Camera, 0x14 TAMA5,
//!   0x15 M161, 0x103 MBC3_RTC, 0x105 MBC5_RUMBLE, and the unlicensed ids
//!   0x200 wisdom_tree, 0x203 pkjd, 0x210..0x212 nt_old1/nt_old2/nt_new,
//!   0x220..0x223 bbd/hitek/li_cheng/ggb81, 0x230..0x231 sachen_mmc1/2 and
//!   0x240 sintax. Malformed
//!   numbers fail with `error.InvalidConfigValue`; well-formed numbers
//!   outside that table fail with `error.UnsupportedMbc`. The mapped value is
//!   reported in `GbApplyResult.mbc` but applied by the caller before
//!   construction: resolve it with `gbMbcOverride` and pass it to
//!   `Core.initWithMbc`, `Core.initIntoWithMbc` or `Core.bootIntoWithMbc`.
//!   An explicit CLI mapper wins over `mbc`, and `mbc` wins over header/board
//!   detection. `applyGb` never changes the running mapper and a mismatch is
//!   not an error.
//!
//! `Config.parse` owns its small override table and does not borrow the input
//! text. `applyGba` sets a save type before the first step (and before
//! `loadSave` sizes the battery image), so call it right after construction.
//! `applyGb` only applies palette data; model and MBC are resolved by the
//! caller before/at construction (`gbModelOverride`, `gbMbcOverride`).
const std = @import("std");
const Core = @import("../core.zig").Core;
const GbMbc = @import("../core.zig").GbMbc;
const gbMbcFromValue = @import("../core.zig").gbMbcFromValue;
const Model = @import("../core.zig").Model;
const DmgColors = @import("../core.zig").DmgColors;
const overrides = @import("../gba/overrides.zig");
const EReader = @import("../gba/ereader/device.zig").EReader;
const default_dmg_colors = @import("../gb/video.zig").default_dmg_colors;
const LogLevel = @import("log.zig").Level;

/// Selected GBA cartridge hardware, using same bit meanings as
/// `gba/overrides.zig`: `rtc`, `rumble`, `solar` (light sensor), `gyro`,
/// `tilt` and `ereader`.
pub const Hardware = overrides.Hardware;

const gb_types = struct {
    /// Result of `applyGb`: what a Game Boy title's header-CRC override selected.
    /// All fields default when no GB override matched.
    pub const GbApplyResult = struct {
        /// True when the ROM's header-CRC section supplied ≥1 recognized
        /// directive (`model`, any `pal[i]`, or `mbc`).
        matched: bool = false,
        /// `model` from the matched section (may be `.auto`). Informational only:
        /// callers resolve it before construction; a mismatch with the running
        /// core isn't an error (an explicit CLI model wins).
        model: ?Model = null,
        /// True when the matched section had ≥1 `pal[i]`, applied via
        /// `Core.setDmgColors`.
        palette_applied: bool = false,
        /// `mbc` declared by the matched section, mapped to `GbMbc`; null when
        /// the key is absent. Informational only: callers resolve it before
        /// construction with `gbMbcOverride` and pass it to the Core MBC entry
        /// points. `applyGb` never changes the mapper, and a mismatch with the
        /// running core is not an error.
        mbc: ?GbMbc = null,
    };
};

/// Result of applying GB overrides; also reachable as `Config.GbApplyResult`.
pub const GbApplyResult = gb_types.GbApplyResult;

/// Parsed override table. Obtain with `Config.parse` and release with `deinit`.
pub const Config = struct {
    allocator: std.mem.Allocator,
    overrides: []Override,
    gb_overrides: []GbOverride,
    /// Global `[miyu]`/top-level log level, or null when the INI does not set one.
    log_level: ?LogLevel = null,
    /// Global `[miyu]`/top-level warmup frames, or null when the INI does not set one.
    frameskip: ?u32 = null,

    /// Result of `applyGba`: the configuration selected for the cartridge.
    /// All fields are defaults when no override matched.
    pub const ApplyResult = struct {
        /// True when the ROM's game-code section supplied ≥1 recognized directive.
        matched: bool = false,
        /// `savetype` from the matched section; null if the key is absent or AUTODETECT.
        /// An absent key leaves the detected save kind alone (including the eReader default).
        save_kind: ?Core.SaveKind = null,
        /// Hardware replacement from the matched section; null if `hardware` is absent
        /// or = HW_NO_OVERRIDE (0x8000), leaving existing flags untouched.
        /// `hardware = 0` is present and non-null, clearing every flag.
        hardware_override: ?overrides.Hardware = null,
        /// True when the matched section had an `idleLoop`, applied to GBA idle-loop policy.
        idle_loop_applied: bool = false,
    };

    /// Alias so callers can spell save type as `Config.SaveKind`.
    pub const SaveKind = Core.SaveKind;
    /// Alias so callers can spell hardware mask as `Config.Hardware`.
    pub const Hardware = overrides.Hardware;
    /// Alias so callers can spell the GB result as `Config.GbApplyResult`.
    pub const GbApplyResult = gb_types.GbApplyResult;

    /// Parses `text` into an owned override table. `text` is borrowed only for
    /// the call and may be freed afterwards.
    ///
    /// Errors: `InvalidConfigEncoding` (non-UTF-8; a leading BOM is accepted),
    /// `InvalidConfigLine` (malformed line), `InvalidConfigValue` (recognized key,
    /// bad value), `UnsupportedHardware` (undefined hardware bits),
    /// `UnsupportedModel` (recognised GB model name without a modeled revision),
    /// `UnsupportedMbc` (well-formed GB `mbc` number outside the supported table).
    /// Nothing leaked on error.
    pub noinline fn parse(allocator: std.mem.Allocator, text: []const u8) !Config {
        if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidConfigEncoding;
        const body = if (std.mem.startsWith(u8, text, "\xef\xbb\xbf")) text[3..] else text;
        var list: std.ArrayList(Override) = .empty;
        errdefer list.deinit(allocator);
        var gb_list: std.ArrayList(GbOverride) = .empty;
        errdefer gb_list.deinit(allocator);
        // Index of current override record, or null when current section is unknown
        // or has not yet supplied a recognized key.
        var current: ?usize = null;
        // Game code of current `[override.XXXX]` section, if any.
        var current_code: ?[4]u8 = null;
        // Index of current GB override record, or null until its first
        // recognized key creates or joins one.
        var current_gb: ?usize = null;
        // CRC32 of the current `[gb.override.XXXXXXXX]` section, if any.
        var current_gb_crc: ?u32 = null;
        // True at top level and inside `[miyu]`; global logger/frameskip keys are
        // recognized only there.
        var current_global = true;
        var global_log_level: ?LogLevel = null;
        var global_frameskip: ?u32 = null;
        var lines = std.mem.splitScalar(u8, body, '\n');
        while (lines.next()) |raw| {
            const line = std.mem.trim(u8, raw, " \t\r");
            if (line.len == 0 or line[0] == '#' or line[0] == ';') continue;
            if (line[0] == '[') {
                if (line[line.len - 1] != ']') return error.InvalidConfigLine;
                const name = std.mem.trim(u8, line[1 .. line.len - 1], " \t");
                if (name.len == 0) return error.InvalidConfigLine;
                current = null;
                current_code = null;
                current_gb = null;
                current_gb_crc = null;
                current_global = false;
                const prefix = "override.";
                const gb_prefix = "gb.override.";
                if (name.len == prefix.len + 4 and std.ascii.eqlIgnoreCase(name[0..prefix.len], prefix)) {
                    const code: [4]u8 = name[prefix.len..][0..4].*;
                    current_code = code;
                    // A repeated section continues the existing record, so keys
                    // it omits keep values from earlier sections.
                    for (list.items, 0..) |item, i| {
                        if (std.ascii.eqlIgnoreCase(&item.code, &code)) {
                            current = i;
                            break;
                        }
                    }
                } else if (name.len == gb_prefix.len + 8 and std.ascii.eqlIgnoreCase(name[0..gb_prefix.len], gb_prefix) and allHex(name[gb_prefix.len..])) {
                    // GB sections key on the CRC32 of the 80-byte header; the 8
                    // hex digits are case-insensitive. A repeated section merges
                    // into the existing record, so omitted keys keep earlier values.
                    const crc = std.fmt.parseInt(u32, name[gb_prefix.len..], 16) catch unreachable;
                    current_gb_crc = crc;
                    for (gb_list.items, 0..) |item, i| {
                        if (item.crc == crc) {
                            current_gb = i;
                            break;
                        }
                    }
                } else if (std.ascii.eqlIgnoreCase(name, "miyu")) {
                    current_global = true;
                }
                continue;
            }
            const eq = std.mem.indexOfScalar(u8, line, '=') orelse return error.InvalidConfigLine;
            const key = std.mem.trim(u8, line[0..eq], " \t");
            if (key.len == 0) return error.InvalidConfigLine;
            const value = std.mem.trim(u8, line[eq + 1 ..], " \t");
            if (current_code) |code| {
                if (std.ascii.eqlIgnoreCase(key, "savetype")) {
                    const parsed = try parseSaveType(value);
                    current = try ensureEntry(allocator, &list, code, current);
                    list.items[current.?].save_kind = parsed;
                } else if (std.ascii.eqlIgnoreCase(key, "hardware")) {
                    const parsed = try parseHardware(value);
                    current = try ensureEntry(allocator, &list, code, current);
                    list.items[current.?].hardware = parsed;
                } else if (std.ascii.eqlIgnoreCase(key, "idleloop")) {
                    const parsed = try parseIdleLoop(value);
                    current = try ensureEntry(allocator, &list, code, current);
                    list.items[current.?].idle_loop = parsed;
                }
            } else if (current_gb_crc) |crc| {
                if (std.ascii.eqlIgnoreCase(key, "model")) {
                    const parsed = try parseGbModel(value);
                    current_gb = try ensureGbEntry(allocator, &gb_list, crc, current_gb);
                    gb_list.items[current_gb.?].model = parsed;
                } else if (std.ascii.eqlIgnoreCase(key, "mbc")) {
                    const parsed = try parseGbMbc(value);
                    current_gb = try ensureGbEntry(allocator, &gb_list, crc, current_gb);
                    gb_list.items[current_gb.?].mbc = parsed;
                } else if (try parsePaletteKey(key)) |index| {
                    const color = rgb24ToBgr555(try parseU24(value));
                    current_gb = try ensureGbEntry(allocator, &gb_list, crc, current_gb);
                    const entry = &gb_list.items[current_gb.?];
                    setDmgSlot(&entry.colors, index, color);
                    entry.has_palette = true;
                }
            } else if (current_global) {
                if (std.ascii.eqlIgnoreCase(key, "log_level")) {
                    global_log_level = LogLevel.parse(value) orelse return error.InvalidConfigValue;
                } else if (std.ascii.eqlIgnoreCase(key, "frameskip")) {
                    global_frameskip = try parseU32(value);
                }
            }
            // Any other key in an override section, and every key in an unknown
            // section, is tolerated and ignored.
        }
        const gba_overrides = try list.toOwnedSlice(allocator);
        errdefer allocator.free(gba_overrides);
        const gb_overrides = try gb_list.toOwnedSlice(allocator);
        return .{ .allocator = allocator, .overrides = gba_overrides, .gb_overrides = gb_overrides, .log_level = global_log_level, .frameskip = global_frameskip };
    }

    /// Releases both owned override tables. Safe to call more than once.
    pub fn deinit(self: *Config) void {
        if (self.overrides.len != 0) self.allocator.free(self.overrides);
        if (self.gb_overrides.len != 0) self.allocator.free(self.gb_overrides);
        self.overrides = &.{};
        self.gb_overrides = &.{};
    }

    /// Applies this config's override for cartridge's game code to a GBA core
    /// before its first step. See free `applyGba` for full contract.
    pub fn applyGba(self: *const Config, core: *Core) !@This().ApplyResult {
        return applyGbaInner(self, core);
    }

    /// Returns the `model` configured for the ROM's 80-byte cartridge-header
    /// CRC32 (including `.auto` when the key is `auto`), or null when no
    /// `[gb.override.XXXXXXXX]` section matches or it has no `model` key.
    pub fn gbModelOverride(self: *const Config, rom: []const u8) ?Model {
        return gbModelOverrideInner(self, rom);
    }

    /// Returns the mapper override configured for the ROM's 80-byte cartridge
    /// header CRC32 (`mbc`, mapped to `GbMbc`), or null when no
    /// `[gb.override.XXXXXXXX]` section matches or it has no `mbc` key. Never
    /// changes a core; resolve before construction and pass the result to
    /// `Core.initWithMbc`, `Core.initIntoWithMbc` or `Core.bootIntoWithMbc`.
    pub fn gbMbcOverride(self: *const Config, rom: []const u8) ?GbMbc {
        return gbMbcOverrideInner(self, rom);
    }

    /// Applies this config's GB header-CRC override to a Game Boy core. See
    /// free `applyGb` for the full contract.
    pub fn applyGb(self: *const Config, core: *Core) !@This().GbApplyResult {
        return applyGbInner(self, core);
    }
};

/// Result of applying a `Config` to a core; also reachable as
/// `Config.ApplyResult`.
pub const ApplyResult = Config.ApplyResult;

/// Applies a GBA game-code override (code read from `core.gba.bus.rom[0xAC..0xB0]`).
///
/// Non-GBA cores, ROMs too short, and codes with no override section are left
/// untouched (`matched == false`). On a match:
///  - `savetype` is applied via `Core.setSaveKind` — must run before the first
///    step; a late call returns `error.InvalidSaveOverride` without touching hardware.
///  - `hardware` replaces all cartridge flags (`rtc.enabled`, `gpio.solar/gyro/tilt/rumble`,
///    `reader`) with the selected bits. EREADER makes a fresh reader and calibrates
///    save (defaulting to 128 KiB flash if no `savetype`). `0` clears all flags,
///    `0x8000` means no replacement, absent key leaves flags as-is.
///  - `idleLoop` sets the GBA idle-loop address override (explicit address disables auto-detection).
pub noinline fn applyGba(config: *const Config, core: *Core) !ApplyResult {
    return applyGbaInner(config, core);
}

noinline fn applyGbaInner(config: *const Config, core: *Core) !ApplyResult {
    if (core.* != .gba) return .{};
    const bus = &core.gba.bus;
    if (bus.rom.len < 0xb0) return .{};
    const code = bus.rom[0xac..0xb0];
    const entry = findOverride(config, code) orelse return .{};
    const result: ApplyResult = .{
        .matched = true,
        .save_kind = entry.save_kind,
        .hardware_override = entry.hardware,
        .idle_loop_applied = entry.idle_loop != null,
    };
    // Save type first: setSaveKind rejects late calls, and we want hardware
    // untouched if it fails.
    if (entry.save_kind) |kind| try core.setSaveKind(kind);
    if (entry.hardware) |hw| {
        bus.rtc.enabled = hw.rtc;
        bus.gpio.solar = hw.solar;
        bus.gpio.gyro = hw.gyro;
        bus.gpio.tilt = hw.tilt;
        bus.gpio.rumble = hw.rumble;
        bus.gbp_detection = hw.gb_player_detection;
        if (hw.gb_player) bus.sio.gbp = .{ .keys_active = true };
        if (hw.ereader) {
            bus.reader = .{};
            // Default eReader carts to 128 KiB flash unless save type was set.
            if (entry.save_kind == null) bus.save.kind = .flash128;
            EReader.calibrate(bus.save.bytes());
        } else {
            // Non-EREADER replacement must not leave a detected reader active.
            bus.reader = null;
        }
    }
    if (entry.idle_loop) |addr| bus.idle.configure(addr);
    return result;
}

noinline fn findOverride(config: *const Config, code: []const u8) ?*const Override {
    for (config.overrides) |*entry| {
        if (std.ascii.eqlIgnoreCase(&entry.code, code)) return entry;
    }
    return null;
}

/// Returns the `model` configured for `rom`'s 80-byte cartridge-header CRC32
/// (ROM 0x100..0x150) in a `[gb.override.XXXXXXXX]` section, including `.auto`
/// when the key is `auto`. Null when the ROM is too short, no section matches
/// its header CRC, or the matched section has no `model` key. Never applies
/// anything; use before construction to pick the effective model.
pub fn gbModelOverride(config: *const Config, rom: []const u8) ?Model {
    return gbModelOverrideInner(config, rom);
}

noinline fn gbModelOverrideInner(config: *const Config, rom: []const u8) ?Model {
    const entry = findGbOverride(config, rom) orelse return null;
    return entry.model;
}

/// Returns the `mbc` mapper override configured for `rom`'s 80-byte cartridge
/// header CRC32 (ROM 0x100..0x150), or null when the ROM is too short, no
/// section matches its header CRC, or the matched section has no `mbc` key.
/// Never applies anything; resolve before construction and pass the value to
/// `Core.initWithMbc` / `initIntoWithMbc` / `bootIntoWithMbc`.
pub fn gbMbcOverride(config: *const Config, rom: []const u8) ?GbMbc {
    return gbMbcOverrideInner(config, rom);
}

noinline fn gbMbcOverrideInner(config: *const Config, rom: []const u8) ?GbMbc {
    const entry = findGbOverride(config, rom) orelse return null;
    return entry.mbc;
}

/// Applies a Game Boy `[gb.override.XXXXXXXX]` override (header CRC32 at ROM
/// 0x100..0x150) to a GB core. Non-GB cores, short ROMs and unmatched CRCs
/// are left untouched (`matched == false`). On a match:
///  - `model` is reported in `GbApplyResult.model` but never applied or checked
///    against the running core: callers resolve it before construction, and an
///    explicit model (for example from the CLI) wins. A mismatch is not an
///    error.
///  - any `pal[i]` replaces the core's whole 12-color palette via
///    `Core.setDmgColors`. The `i+4`/`i+8` expansions are applied in file
///    order at parse time, so later keys win; slots never written keep the
///    default DMG colors. Reported as `palette_applied`.
///  - `mbc` is reported in `GbApplyResult.mbc` (mapped at parse time) but is
///    never applied here: callers resolve it with `gbMbcOverride` before
///    construction and pass it to the Core MBC entry points. A difference from
///    the running mapper is not an error.
pub noinline fn applyGb(config: *const Config, core: *Core) !GbApplyResult {
    return applyGbInner(config, core);
}

noinline fn applyGbInner(config: *const Config, core: *Core) !GbApplyResult {
    if (core.* != .gb) return .{};
    const entry = findGbOverride(config, core.gb.bus.rom) orelse return .{};
    const result: GbApplyResult = .{
        .matched = true,
        .model = entry.model,
        .palette_applied = entry.has_palette,
        .mbc = entry.mbc,
    };
    if (entry.has_palette) try core.setDmgColors(entry.colors);
    return result;
}

noinline fn findGbOverride(config: *const Config, rom: []const u8) ?*const GbOverride {
    if (rom.len < 0x150) return null;
    const crc = std.hash.Crc32.hash(rom[0x100..0x150]);
    for (config.gb_overrides) |*entry| {
        if (entry.crc == crc) return entry;
    }
    return null;
}

// One merged `[override.XXXX]` record. A record is created only for sections
// supplying ≥1 recognized directive; unknown-only sections don't match.
const Override = struct {
    code: [4]u8,
    save_kind: ?Core.SaveKind = null,
    hardware: ?Hardware = null,
    idle_loop: ?u32 = null,
};

// One merged `[gb.override.XXXXXXXX]` record. Like GBA overrides, a record is
// created only for sections supplying at least one recognized directive;
// unknown-only and palette-less sections don't match.
const GbOverride = struct {
    crc: u32,
    model: ?Model = null,
    /// 12-color palette, starting from the default DMG colors. Each `pal[i]`
    /// write expands immediately, so a later key overwrites its own slot and
    /// any earlier key's expansion into it.
    colors: DmgColors = default_dmg_colors,
    has_palette: bool = false,
    mbc: ?GbMbc = null,
};

noinline fn ensureEntry(
    allocator: std.mem.Allocator,
    list: *std.ArrayList(Override),
    code: [4]u8,
    current: ?usize,
) !usize {
    if (current) |index| return index;
    try list.append(allocator, .{ .code = code });
    return list.items.len - 1;
}

noinline fn ensureGbEntry(
    allocator: std.mem.Allocator,
    list: *std.ArrayList(GbOverride),
    crc: u32,
    current: ?usize,
) !usize {
    if (current) |index| return index;
    try list.append(allocator, .{ .crc = crc });
    return list.items.len - 1;
}

noinline fn parseSaveType(value: []const u8) !Core.SaveKind {
    const names = [_]struct { name: []const u8, kind: Core.SaveKind }{
        .{ .name = "SRAM", .kind = .sram },
        .{ .name = "SRAM512", .kind = .sram64 },
        .{ .name = "EEPROM", .kind = .eeprom8k },
        .{ .name = "EEPROM512", .kind = .eeprom512 },
        .{ .name = "FLASH512", .kind = .flash64 },
        .{ .name = "FLASH1M", .kind = .flash128 },
        .{ .name = "NONE", .kind = .none },
        .{ .name = "AUTODETECT", .kind = .auto },
    };
    for (names) |entry| {
        if (std.ascii.eqlIgnoreCase(value, entry.name)) return entry.kind;
    }
    return error.InvalidConfigValue;
}

// Hardware mask bits.
const hw_rtc: u32 = 1;
const hw_rumble: u32 = 2;
const hw_light_sensor: u32 = 4;
const hw_gyro: u32 = 8;
const hw_tilt: u32 = 16;
const hw_gb_player: u32 = 32;
const hw_gb_player_detection: u32 = 64;
const hw_ereader: u32 = 128;
const hw_no_override: u32 = 0x8000;
const hw_supported: u32 = hw_rtc | hw_rumble | hw_light_sensor | hw_gyro | hw_tilt | hw_gb_player | hw_gb_player_detection | hw_ereader;
const hw_known: u32 = hw_supported | hw_no_override;

// Returns null for `HW_NO_OVERRIDE`: no hardware replacement at all. An empty
// `Hardware` is `hardware = 0`, which clears every flag.
noinline fn parseHardware(value: []const u8) !?Hardware {
    const raw = try parseU32(value);
    if (raw & ~hw_known != 0) return error.UnsupportedHardware;
    if (raw & hw_no_override != 0) return null;
    return Hardware{
        .rtc = raw & hw_rtc != 0,
        .solar = raw & hw_light_sensor != 0,
        .gyro = raw & hw_gyro != 0,
        .tilt = raw & hw_tilt != 0,
        .rumble = raw & hw_rumble != 0,
        .ereader = raw & hw_ereader != 0,
        .gb_player = raw & hw_gb_player != 0,
        .gb_player_detection = raw & hw_gb_player_detection != 0,
    };
}

// Parses an unsigned 32-bit integer as decimal digits or `0x`/`0X` hex.
noinline fn parseU32(value: []const u8) !u32 {
    if (value.len == 0) return error.InvalidConfigValue;
    if (value.len >= 2 and value[0] == '0' and (value[1] == 'x' or value[1] == 'X')) {
        const digits = value[2..];
        if (digits.len == 0) return error.InvalidConfigValue;
        for (digits) |ch| if (!std.ascii.isHex(ch)) return error.InvalidConfigValue;
        return std.fmt.parseInt(u32, digits, 16) catch error.InvalidConfigValue;
    }
    for (value) |ch| if (!std.ascii.isDigit(ch)) return error.InvalidConfigValue;
    return std.fmt.parseInt(u32, value, 10) catch error.InvalidConfigValue;
}

// `idleLoop` is hexadecimal with an optional `0x` prefix and is applied as the
// GBA idle-loop address override.
noinline fn parseIdleLoop(value: []const u8) !u32 {
    if (value.len == 0) return error.InvalidConfigValue;
    var digits = value;
    if (digits.len >= 2 and digits[0] == '0' and (digits[1] == 'x' or digits[1] == 'X')) digits = digits[2..];
    if (digits.len == 0) return error.InvalidConfigValue;
    for (digits) |ch| if (!std.ascii.isHex(ch)) return error.InvalidConfigValue;
    return std.fmt.parseInt(u32, digits, 16) catch error.InvalidConfigValue;
}

noinline fn allHex(digits: []const u8) bool {
    for (digits) |ch| if (!std.ascii.isHex(ch)) return false;
    return true;
}

// Decimal or `0x`/`0X` hex 24-bit RGB; values above 0xFFFFFF are invalid.
noinline fn parseU24(value: []const u8) !u32 {
    const raw = try parseU32(value);
    if (raw > 0xffffff) return error.InvalidConfigValue;
    return raw;
}

// Packing: 0xRRGGBB -> BGR555 with red in bits 0..4, green in 5..9 and blue
// in 10..14 (matching `DmgColors`).
fn rgb24ToBgr555(rgb: u32) u16 {
    return @intCast(((rgb & 0xF8) << 7) | ((rgb & 0xF800) >> 6) | ((rgb & 0xF80000) >> 19));
}

// `pal[i]` sets slot i plus i+4 when i<8 and i+8 when i<4, so BG shades also
// fill OBJ palettes 0 and 1.
fn setDmgSlot(colors: *DmgColors, index: usize, color: u16) void {
    colors[index] = color;
    if (index < 8) colors[index + 4] = color;
    if (index < 4) colors[index + 8] = color;
}

// Recognizes `pal[<index>]` (any key case). Returns null for unrelated keys;
// a malformed `pal[...]` key or an index outside 0..11 is InvalidConfigValue.
fn parsePaletteKey(key: []const u8) !?usize {
    if (key.len < 5 or !std.ascii.eqlIgnoreCase(key[0..4], "pal[")) return null;
    if (key[key.len - 1] != ']') return error.InvalidConfigValue;
    const digits = key[4 .. key.len - 1];
    if (digits.len == 0) return error.InvalidConfigValue;
    for (digits) |ch| if (!std.ascii.isDigit(ch)) return error.InvalidConfigValue;
    const index = std.fmt.parseInt(usize, digits, 10) catch return error.InvalidConfigValue;
    if (index > 11) return error.InvalidConfigValue;
    return index;
}

// `mbc` is a shared numeric mapper id (decimal or `0x` hex). Malformed numbers
// are InvalidConfigValue from parseU32; well-formed ids outside the supported
// table are UnsupportedMbc instead of being silently ignored.
noinline fn parseGbMbc(value: []const u8) !GbMbc {
    return gbMbcFromValue(try parseU32(value)) orelse error.UnsupportedMbc;
}

// `model` maps supported names to the model used before construction. HGB is
// the only recognised name without a modeled revision; it reports
// UnsupportedModel rather than being approximated. Anything else is malformed.
noinline fn parseGbModel(value: []const u8) !Model {
    const names = [_]struct { name: []const u8, model: Model }{
        .{ .name = "auto", .model = .auto },
        .{ .name = "DMG", .model = .gb },
        .{ .name = "GB", .model = .gb },
        .{ .name = "CGB", .model = .gbc },
        .{ .name = "GBC", .model = .gbc },
        .{ .name = "SGB", .model = .sgb },
        .{ .name = "SGB2", .model = .sgb2 },
        .{ .name = "MGB", .model = .mgb },
        .{ .name = "AGB", .model = .agb },
        .{ .name = "SCGB", .model = .scgb },
        .{ .name = "DMG0", .model = .dmg0 },
        .{ .name = "CGB0", .model = .cgb0 },
        .{ .name = "CGBE", .model = .cgbe },
    };
    for (names) |entry| {
        if (std.ascii.eqlIgnoreCase(value, entry.name)) return entry.model;
    }
    const unsupported = [_][]const u8{"HGB"};
    for (unsupported) |name| {
        if (std.ascii.eqlIgnoreCase(value, name)) return error.UnsupportedModel;
    }
    return error.InvalidConfigValue;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

noinline fn expectHardware(expected: Hardware, actual: Hardware) !void {
    try testing.expectEqual(expected.rtc, actual.rtc);
    try testing.expectEqual(expected.solar, actual.solar);
    try testing.expectEqual(expected.gyro, actual.gyro);
    try testing.expectEqual(expected.tilt, actual.tilt);
    try testing.expectEqual(expected.rumble, actual.rumble);
    try testing.expectEqual(expected.ereader, actual.ereader);
    try testing.expectEqual(expected.gb_player, actual.gb_player);
    try testing.expectEqual(expected.gb_player_detection, actual.gb_player_detection);
}

fn makeRom(code: []const u8) [0xb0]u8 {
    var rom: [0xb0]u8 = @splat(0);
    @memcpy(rom[0xac..0xb0], code);
    return rom;
}

noinline fn newGba(allocator: std.mem.Allocator, rom: []const u8) !*Core {
    const core = try allocator.create(Core);
    errdefer allocator.destroy(core);
    // Init in place: a Core temporary would put ~1 MB on the test stack, overflowing the runner.
    core.* = undefined;
    try core.initInto(.gba, rom, null);
    return core;
}

const default_gb_colors = default_dmg_colors;

// Synthetic GB cartridge: 32 KiB, plain ROM type (0x147 = 0), fixed title.
fn makeGbRom(title: []const u8) [0x8000]u8 {
    var rom: [0x8000]u8 = @splat(0);
    @memcpy(rom[0x134..][0..title.len], title);
    rom[0x147] = 0;
    return rom;
}

noinline fn gbCrc(rom: []const u8) u32 {
    return std.hash.Crc32.hash(rom[0x100..0x150]);
}

noinline fn newGb(allocator: std.mem.Allocator, rom: []const u8) !*Core {
    const core = try allocator.create(Core);
    errdefer allocator.destroy(core);
    core.* = undefined;
    try core.initInto(.gb, rom, null);
    return core;
}

// Formats `[gb.override.XXXXXXXX]` for the ROM's 80-byte header CRC, in either
// hex case (both must be accepted).
noinline fn gbHeader(rom: []const u8, upper: bool) [22]u8 {
    var header: [22]u8 = undefined;
    const crc = gbCrc(rom);
    const written = if (upper)
        std.fmt.bufPrint(&header, "[gb.override.{X:0>8}]", .{crc}) catch unreachable
    else
        std.fmt.bufPrint(&header, "[gb.override.{x:0>8}]", .{crc}) catch unreachable;
    return written[0..22].*;
}

// Bare eight-digit CRC hex (no brackets), for tests that spell their own
// section prefix in a specific case.
noinline fn gbHex(rom: []const u8, upper: bool) [8]u8 {
    var hex: [8]u8 = undefined;
    const crc = gbCrc(rom);
    const written = if (upper)
        std.fmt.bufPrint(&hex, "{X:0>8}", .{crc}) catch unreachable
    else
        std.fmt.bufPrint(&hex, "{x:0>8}", .{crc}) catch unreachable;
    return written[0..8].*;
}

fn appendFmt(buf: []u8, len: *usize, comptime fmt: []const u8, args: anytype) void {
    const written = std.fmt.bufPrint(buf[len.*..], fmt, args) catch unreachable;
    len.* += written.len;
}

test "savetype maps every standard name case-insensitively and last value wins" {
    const a = testing.allocator;
    const cases = [_]struct { value: []const u8, kind: Core.SaveKind }{
        .{ .value = "SRAM", .kind = .sram },
        .{ .value = "SRAM512", .kind = .sram64 },
        .{ .value = "EEPROM", .kind = .eeprom8k },
        .{ .value = "EEPROM512", .kind = .eeprom512 },
        .{ .value = "FLASH512", .kind = .flash64 },
        .{ .value = "FLASH1M", .kind = .flash128 },
        .{ .value = "NONE", .kind = .none },
        .{ .value = "AUTODETECT", .kind = .auto },
    };
    for (cases) |case| {
        var buffer: [96]u8 = undefined;
        const text = try std.fmt.bufPrint(&buffer, "[override.BPRE]\n  savetype = {s}  \n", .{case.value});
        var config = try Config.parse(a, text);
        defer config.deinit();
        try testing.expectEqual(@as(usize, 1), config.overrides.len);
        try testing.expectEqual(case.kind, config.overrides[0].save_kind.?);
        try testing.expect(config.overrides[0].hardware == null);
        try testing.expect(config.overrides[0].idle_loop == null);
    }
    // Values and keys are case-insensitive; repeated keys use the last value.
    var config = try Config.parse(a, "[override.BPRE]\nSaVeTyPe = flash1m\nsavetype = SRAM\nsavetype = eEpRoM512\n");
    defer config.deinit();
    try testing.expectEqual(@as(usize, 1), config.overrides.len);
    try testing.expectEqual(Core.SaveKind.eeprom512, config.overrides[0].save_kind.?);
}

test "invalid savetype reports InvalidConfigValue" {
    const a = testing.allocator;
    for ([_][]const u8{ "", "SRAMMEM", "SRAM 512", "FLASH2M", "auto", "SAVEDATA_FLASH1M", "0", "SRAM # inline comment" }) |bad| {
        var buffer: [128]u8 = undefined;
        const text = try std.fmt.bufPrint(&buffer, "[override.BPRE]\nsavetype = {s}\n", .{bad});
        try testing.expectError(error.InvalidConfigValue, Config.parse(a, text));
    }
}

test "hardware masks map to RTC, rumble, light sensor, gyro, tilt, Game Boy Player and eReader" {
    const a = testing.allocator;
    const cases = [_]struct { value: []const u8, hardware: Hardware }{
        .{ .value = "0", .hardware = .{} },
        .{ .value = "0x0", .hardware = .{} },
        .{ .value = "1", .hardware = .{ .rtc = true } },
        .{ .value = "2", .hardware = .{ .rumble = true } },
        .{ .value = "4", .hardware = .{ .solar = true } },
        .{ .value = "8", .hardware = .{ .gyro = true } },
        .{ .value = "16", .hardware = .{ .tilt = true } },
        .{ .value = "32", .hardware = .{ .gb_player = true } },
        .{ .value = "64", .hardware = .{ .gb_player_detection = true } },
        .{ .value = "96", .hardware = .{ .gb_player = true, .gb_player_detection = true } },
        .{ .value = "0xc0", .hardware = .{ .gb_player_detection = true, .ereader = true } },
        .{ .value = "128", .hardware = .{ .ereader = true } },
        .{ .value = "0x07", .hardware = .{ .rtc = true, .rumble = true, .solar = true } },
        .{ .value = "0X1E", .hardware = .{ .rumble = true, .solar = true, .gyro = true, .tilt = true } },
        .{ .value = "0x95", .hardware = .{ .rtc = true, .solar = true, .tilt = true, .ereader = true } },
        // Decimal "010" is 10, not octal 8: rumble + gyro.
        .{ .value = "010", .hardware = .{ .rumble = true, .gyro = true } },
        .{ .value = "136", .hardware = .{ .gyro = true, .ereader = true } },
    };
    for (cases) |case| {
        var buffer: [96]u8 = undefined;
        const text = try std.fmt.bufPrint(&buffer, "[override.BPRE]\nHaRdWaRe = {s}\n", .{case.value});
        var config = try Config.parse(a, text);
        defer config.deinit();
        try testing.expectEqual(@as(usize, 1), config.overrides.len);
        try expectHardware(case.hardware, config.overrides[0].hardware.?);
    }
}

test "hardware rejects undefined bits; 0x8000 is no override" {
    const a = testing.allocator;
    for ([_][]const u8{ "256", "0x100", "0x4000", "65536" }) |value| {
        var buffer: [96]u8 = undefined;
        const text = try std.fmt.bufPrint(&buffer, "[override.BPRE]\nhardware = {s}\n", .{value});
        try testing.expectError(error.UnsupportedHardware, Config.parse(a, text));
    }
    for ([_][]const u8{ "0x8000", "32768", "0X8000", "0x8020", "0x8040" }) |value| {
        var buffer: [96]u8 = undefined;
        const text = try std.fmt.bufPrint(&buffer, "[override.BPRE]\nhardware = {s}\n", .{value});
        var config = try Config.parse(a, text);
        defer config.deinit();
        try testing.expectEqual(@as(usize, 1), config.overrides.len);
        try testing.expect(config.overrides[0].hardware == null);
    }
    for ([_][]const u8{ "", "rtc", "0x", "0X", "-1", "+1", "0x1g", "1 2", "0b1", "0x100000000", "4294967296", "1.0", "0x-1" }) |value| {
        var buffer: [96]u8 = undefined;
        const text = try std.fmt.bufPrint(&buffer, "[override.BPRE]\nhardware = {s}\n", .{value});
        try testing.expectError(error.InvalidConfigValue, Config.parse(a, text));
    }
}

test "applyGba maps Game Boy Player hardware bits to detection and attach" {
    const a = testing.allocator;
    var rom = makeRom("BPRE");
    const core = try newGba(a, &rom);
    defer a.destroy(core);
    try testing.expect(!core.gba.bus.gbp_detection and core.gba.bus.sio.gbp == null);
    var detect_config = try Config.parse(a, "[override.BPRE]\nhardware = 0x40\n");
    defer detect_config.deinit();
    _ = try detect_config.applyGba(core);
    try testing.expect(core.gba.bus.gbp_detection and core.gba.bus.sio.gbp == null);
    var attach_config = try Config.parse(a, "[override.BPRE]\nhardware = 0x20\n");
    defer attach_config.deinit();
    _ = try attach_config.applyGba(core);
    try testing.expect(!core.gba.bus.gbp_detection and core.gba.bus.sio.gbp != null);
    try testing.expect(core.gba.bus.sio.gbp.?.keys_active);
}
test "applyGba sets savetype and replaces hardware flags before the first step" {
    const a = testing.allocator;
    var rom = makeRom("BPRE");
    const core = try newGba(a, &rom);
    defer a.destroy(core);
    // FireRed's built-in override: 128 KiB flash, no RTC.
    try testing.expectEqual(Core.SaveKind.flash128, core.gba.bus.save.kind);
    try testing.expect(!core.gba.bus.rtc.enabled);
    var config = try Config.parse(a, "[override.BPRE]\nsavetype = SRAM\nhardware = 0x2\n");
    defer config.deinit();
    const result = try config.applyGba(core);
    try testing.expect(result.matched);
    try testing.expectEqual(Core.SaveKind.sram, result.save_kind.?);
    try testing.expect(result.hardware_override != null);
    try expectHardware(.{ .rumble = true }, result.hardware_override.?);
    try testing.expect(!result.idle_loop_applied);
    try testing.expectEqual(Core.SaveKind.sram, core.gba.bus.save.kind);
    try testing.expectEqual(@as(usize, 0x8000), core.gba.bus.save.bytes().len);
    try testing.expect(!core.gba.bus.rtc.enabled);
    try testing.expect(core.gba.bus.gpio.rumble);
    try testing.expect(!core.gba.bus.gpio.solar);
    try testing.expect(!core.gba.bus.gpio.gyro);
    try testing.expect(!core.gba.bus.gpio.tilt);
    try testing.expect(core.gba.bus.reader == null);
}

test "applyGba honors AUTODETECT and every mapped save kind" {
    const a = testing.allocator;
    var rom = makeRom("BPRE");
    const core = try newGba(a, &rom);
    defer a.destroy(core);
    try testing.expectEqual(Core.SaveKind.flash128, core.gba.bus.save.kind);
    var auto_config = try Config.parse(a, "[override.BPRE]\nsavetype = AUTODETECT\n");
    defer auto_config.deinit();
    const auto_result = try auto_config.applyGba(core);
    try testing.expectEqual(Core.SaveKind.auto, auto_result.save_kind.?);
    try testing.expectEqual(Core.SaveKind.auto, core.gba.bus.save.kind);
    try testing.expectEqual(@as(usize, 0x8000), core.gba.bus.save.bytes().len);
    try testing.expect(auto_result.hardware_override == null);
    try testing.expect(core.gba.bus.reader == null);
    const cases = [_]struct { value: []const u8, kind: Core.SaveKind, size: usize }{
        .{ .value = "SRAM", .kind = .sram, .size = 0x8000 },
        .{ .value = "SRAM512", .kind = .sram64, .size = 0x10000 },
        .{ .value = "EEPROM", .kind = .eeprom8k, .size = 8192 },
        .{ .value = "EEPROM512", .kind = .eeprom512, .size = 512 },
        .{ .value = "FLASH512", .kind = .flash64, .size = 0x10000 },
        .{ .value = "FLASH1M", .kind = .flash128, .size = 0x20000 },
        .{ .value = "NONE", .kind = .none, .size = 0 },
    };
    for (cases) |case| {
        var buffer: [96]u8 = undefined;
        const text = try std.fmt.bufPrint(&buffer, "[override.BPRE]\nsavetype = {s}\n", .{case.value});
        var config = try Config.parse(a, text);
        defer config.deinit();
        core.gba.bus.save.kind = .auto;
        const result = try config.applyGba(core);
        try testing.expectEqual(case.kind, result.save_kind.?);
        try testing.expectEqual(case.kind, core.gba.bus.save.kind);
        try testing.expectEqual(case.size, core.gba.bus.save.bytes().len);
    }
}

test "hardware=0 clears every cartridge hardware flag" {
    const a = testing.allocator;
    var rom = makeRom("AXVE");
    const core = try newGba(a, &rom);
    defer a.destroy(core);
    core.gba.bus.gpio.solar = true;
    core.gba.bus.gpio.gyro = true;
    core.gba.bus.gpio.tilt = true;
    core.gba.bus.gpio.rumble = true;
    core.gba.bus.reader = .{};
    var config = try Config.parse(a, "[override.AXVE]\nhardware = 0\n");
    defer config.deinit();
    const result = try config.applyGba(core);
    try testing.expect(result.matched);
    try testing.expect(result.hardware_override != null);
    try expectHardware(.{}, result.hardware_override.?);
    try testing.expect(result.save_kind == null);
    try testing.expect(!core.gba.bus.rtc.enabled);
    try testing.expect(!core.gba.bus.gpio.solar);
    try testing.expect(!core.gba.bus.gpio.gyro);
    try testing.expect(!core.gba.bus.gpio.tilt);
    try testing.expect(!core.gba.bus.gpio.rumble);
    try testing.expect(core.gba.bus.reader == null);
}

test "absent hardware key leaves existing flags untouched" {
    const a = testing.allocator;
    var rom = makeRom("AXVE");
    const core = try newGba(a, &rom);
    defer a.destroy(core);
    core.gba.bus.rtc.enabled = true;
    core.gba.bus.gpio.gyro = true;
    core.gba.bus.gpio.tilt = true;
    var config = try Config.parse(a, "[override.AXVE]\nsavetype = SRAM512\n");
    defer config.deinit();
    const result = try config.applyGba(core);
    try testing.expect(result.matched);
    try testing.expect(result.hardware_override == null);
    try testing.expectEqual(Core.SaveKind.sram64, result.save_kind.?);
    try testing.expect(core.gba.bus.rtc.enabled);
    try testing.expect(core.gba.bus.gpio.gyro);
    try testing.expect(core.gba.bus.gpio.tilt);
    try testing.expect(!core.gba.bus.gpio.rumble);
    try testing.expectEqual(Core.SaveKind.sram64, core.gba.bus.save.kind);
}

test "present hardware mask selects exactly its bits and eReader flash default" {
    const a = testing.allocator;
    var rom = makeRom("AXVE");
    const core = try newGba(a, &rom);
    defer a.destroy(core);
    core.gba.bus.gpio.gyro = true;
    core.gba.bus.gpio.tilt = true;
    core.gba.bus.gpio.rumble = true;
    var config = try Config.parse(a, "[override.AXVE]\nhardware = 0x85\n");
    defer config.deinit();
    const result = try config.applyGba(core);
    try expectHardware(.{ .rtc = true, .solar = true, .ereader = true }, result.hardware_override.?);
    try testing.expect(result.save_kind == null);
    try testing.expect(core.gba.bus.rtc.enabled);
    try testing.expect(core.gba.bus.gpio.solar);
    try testing.expect(!core.gba.bus.gpio.gyro);
    try testing.expect(!core.gba.bus.gpio.tilt);
    try testing.expect(!core.gba.bus.gpio.rumble);
    try testing.expect(core.gba.bus.reader != null);
    try testing.expectEqual(Core.SaveKind.flash128, core.gba.bus.save.kind);
}

test "hardware=0x8000 is treated as no hardware override" {
    const a = testing.allocator;
    var rom = makeRom("AXVE");
    const core = try newGba(a, &rom);
    defer a.destroy(core);
    core.gba.bus.gpio.rumble = true;
    var config = try Config.parse(a, "[override.AXVE]\nhardware = 0x8000\n");
    defer config.deinit();
    const result = try config.applyGba(core);
    try testing.expect(result.matched);
    try testing.expect(result.hardware_override == null);
    try testing.expect(result.save_kind == null);
    try testing.expect(core.gba.bus.rtc.enabled);
    try testing.expect(core.gba.bus.gpio.rumble);
    core.gba.bus.rtc.enabled = false;
    core.gba.bus.gpio.rumble = false;
    const again = try config.applyGba(core);
    try testing.expect(again.hardware_override == null);
    try testing.expect(!core.gba.bus.rtc.enabled);
    try testing.expect(!core.gba.bus.gpio.rumble);
    try testing.expectEqual(Core.SaveKind.flash128, core.gba.bus.save.kind);
}

test "eReader hardware enables the reader, defaults to flash128 and calibrates" {
    const a = testing.allocator;
    var rom = makeRom("ZZZZ");
    const core = try newGba(a, &rom);
    defer a.destroy(core);
    try testing.expectEqual(Core.SaveKind.auto, core.gba.bus.save.kind);
    try testing.expect(core.gba.bus.reader == null);
    var default_config = try Config.parse(a, "[override.ZZZZ]\nhardware = 128\n");
    defer default_config.deinit();
    const result = try applyGba(&default_config, core);
    try testing.expect(result.matched);
    try testing.expect(result.save_kind == null);
    try expectHardware(.{ .ereader = true }, result.hardware_override.?);
    try testing.expect(core.gba.bus.reader != null);
    try testing.expectEqual(Core.SaveKind.flash128, core.gba.bus.save.kind);
    const bytes = core.gba.bus.save.bytes();
    try testing.expectEqual(@as(usize, 0x20000), bytes.len);
    try testing.expect(std.mem.startsWith(u8, bytes[0xd000..], "Card-E Reader 2001"));
    try testing.expect(std.mem.startsWith(u8, bytes[0xe000..], "Card-E Reader 2001"));
    try testing.expectEqual(@as(u8, 0xff), bytes[0]);
    try testing.expectEqual(@as(u8, 0xff), bytes[0xc000]);
    // An explicit savetype wins over the eReader flash default; the reader is
    // still enabled and calibration only writes inside the selected save.
    var explicit_config = try Config.parse(a, "[override.ZZZZ]\nsavetype = EEPROM512\nhardware = 128\n");
    defer explicit_config.deinit();
    core.gba.bus.save.kind = .auto;
    @memset(core.gba.bus.save.data[0..], 0xff);
    core.gba.bus.reader = null;
    const explicit = try explicit_config.applyGba(core);
    try testing.expectEqual(Core.SaveKind.eeprom512, explicit.save_kind.?);
    try testing.expect(core.gba.bus.reader != null);
    try testing.expectEqual(@as(usize, 512), core.gba.bus.save.bytes().len);
    try testing.expectEqual(@as(u8, 0xff), core.gba.bus.save.data[0xd000]);
    try testing.expectEqual(@as(u8, 0xff), core.gba.bus.save.data[0xe000]);
}

test "hardware overrides clear a detected eReader unless EREADER is selected" {
    const a = testing.allocator;
    var rom = makeRom("PEAJ");
    const core = try newGba(a, &rom);
    defer a.destroy(core);
    // Built-in detection enables the eReader and 128 KiB flash.
    try testing.expect(core.gba.bus.reader != null);
    try testing.expectEqual(Core.SaveKind.flash128, core.gba.bus.save.kind);
    // No hardware key: the reader stays.
    var save_only = try Config.parse(a, "[override.PEAJ]\nsavetype = SRAM\n");
    defer save_only.deinit();
    const saved = try save_only.applyGba(core);
    try testing.expectEqual(Core.SaveKind.sram, saved.save_kind.?);
    try testing.expect(saved.hardware_override == null);
    try testing.expect(core.gba.bus.reader != null);
    try testing.expectEqual(Core.SaveKind.sram, core.gba.bus.save.kind);
    // Present hardware without EREADER removes the reader; the save kind from
    // the earlier step is left alone when no savetype is given.
    var rtc_only = try Config.parse(a, "[override.PEAJ]\nhardware = 1\n");
    defer rtc_only.deinit();
    const rtc_result = try rtc_only.applyGba(core);
    try expectHardware(.{ .rtc = true }, rtc_result.hardware_override.?);
    try testing.expect(core.gba.bus.rtc.enabled);
    try testing.expect(core.gba.bus.reader == null);
    try testing.expectEqual(Core.SaveKind.sram, core.gba.bus.save.kind);
}

test "unmatched codes, non-GBA cores and short ROMs are left untouched" {
    const a = testing.allocator;
    var rom = makeRom("BPRE");
    const core = try newGba(a, &rom);
    defer a.destroy(core);
    var other = try Config.parse(a, "[override.AXVE]\nsavetype = SRAM\nhardware = 0x1\n[override.AAAA]\nidleLoop = 0x8000000\n");
    defer other.deinit();
    const result = try other.applyGba(core);
    try testing.expect(!result.matched);
    try testing.expect(result.save_kind == null);
    try testing.expect(result.hardware_override == null);
    try testing.expect(!result.idle_loop_applied);
    try testing.expectEqual(Core.SaveKind.flash128, core.gba.bus.save.kind);
    try testing.expect(!core.gba.bus.rtc.enabled);
    try testing.expect(!core.gba.bus.gpio.rumble);
    try testing.expect(core.gba.bus.reader == null);
    // Unknown-only override sections do not count as a match.
    var unknown = try Config.parse(a, "[override.BPRE]\nnotAKey = SRAM\n[some.other.section]\nsavetype = NONE\n");
    defer unknown.deinit();
    const unknown_result = try unknown.applyGba(core);
    try testing.expect(!unknown_result.matched);
    try testing.expectEqual(Core.SaveKind.flash128, core.gba.bus.save.kind);
    // GB cores are never touched.
    var gb_rom: [0x8000]u8 = @splat(0);
    try core.initInto(.gb, &gb_rom, null);
    var gb_config = try Config.parse(a, "[override.BPRE]\nsavetype = SRAM\nhardware = 0x1\n");
    defer gb_config.deinit();
    const gb_result = try gb_config.applyGba(core);
    try testing.expect(!gb_result.matched);
    try testing.expect(gb_result.save_kind == null);
    // GBA ROMs too short to hold a game code cannot match and must not crash.
    try core.initInto(.gba, &.{ 0, 0, 0, 0 }, null);
    const short_result = try gb_config.applyGba(core);
    try testing.expect(!short_result.matched);
    try testing.expectEqual(Core.SaveKind.auto, core.gba.bus.save.kind);
}

test "INI syntax tolerates comments, blank lines, CRLF, BOM, unknown settings and case" {
    const a = testing.allocator;
    const text =
        "\xef\xbb\xbf# standard override INI\r\n" ++
        "; full-line comment\r\n" ++
        "\r\n" ++
        "globalSetting = 123\r\n" ++
        "[Some Unknown Section]\r\n" ++
        "savetype = NONE\r\n" ++
        "hardware = 32\r\n" ++
        "[OVERRIDE.bpre]\r\n" ++
        "\t SaveType \t=\t SRAM \r\n" ++
        "futureKey = anything goes # not an inline comment\r\n" ++
        "[override.BPRE]\r\n" ++
        "savetype = FLASH1M\r\n" ++
        "hardware = 1\r\n" ++
        "[override.BPR]\r\n" ++
        "savetype = NONE\r\n" ++
        "[override.BPRE1]\r\n" ++
        "savetype = NONE\r\n" ++
        "[override.BPRE.extra]\r\n" ++
        "savetype = NONE\r\n" ++
        "[override.AAAA]\r\n" ++
        "idleLoop = 0x8000000\r\n";
    var config = try Config.parse(a, text);
    defer config.deinit();
    try testing.expectEqual(@as(usize, 2), config.overrides.len);
    var rom = makeRom("BPRE");
    const core = try newGba(a, &rom);
    defer a.destroy(core);
    const result = try config.applyGba(core);
    try testing.expect(result.matched);
    try testing.expectEqual(Core.SaveKind.flash128, result.save_kind.?);
    try testing.expect(result.hardware_override != null);
    try expectHardware(.{ .rtc = true }, result.hardware_override.?);
    try testing.expect(!result.idle_loop_applied);
    try testing.expectEqual(Core.SaveKind.flash128, core.gba.bus.save.kind);
    try testing.expect(core.gba.bus.rtc.enabled);
    try testing.expect(!core.gba.bus.gpio.rumble);
    try testing.expect(core.gba.bus.reader == null);
}

test "inline comments are not stripped from values" {
    const a = testing.allocator;
    try testing.expectError(error.InvalidConfigValue, Config.parse(a, "[override.BPRE]\nsavetype = SRAM # fast\r\n"));
    var config = try Config.parse(a, "[override.BPRE]\nunknown = value ; not a comment\nsavetype = SRAM\n");
    defer config.deinit();
    try testing.expectEqual(Core.SaveKind.sram, config.overrides[0].save_kind.?);
}

test "malformed lines and invalid encoding are rejected" {
    const a = testing.allocator;
    const bad_lines = [_][]const u8{
        "this is not a key value pair\n",
        "[override.BPRE]\nsavetype\n",
        "[override.BPRE]\n = SRAM\n",
        "[override.BPRE\nsavetype = SRAM\n",
        "[override.BPRE] trailing\n",
        "[]\n",
        "[override.BPRE]\n= \n",
        "[unknown]\nnot_a_pair\n",
        "[override.BPRE]\nsavetype = SRAM\n[override.AAAA\n",
    };
    for (bad_lines) |text| {
        try testing.expectError(error.InvalidConfigLine, Config.parse(a, text));
    }
    const invalid_utf8 = [_]u8{ '[', 'o', 'v', 'e', 'r', 'r', 'i', 'd', 'e', '.', 'B', 'P', 'R', 'E', ']', '\n', 0xff, 0xfe, '\n' };
    try testing.expectError(error.InvalidConfigEncoding, Config.parse(a, &invalid_utf8));
}

test "empty and comment-only configs parse to an empty table" {
    const a = testing.allocator;
    for ([_][]const u8{ "", "\n\n", "   \t \r\n", "# only\n; comments\n", "\xef\xbb\xbf" }) |text| {
        var config = try Config.parse(a, text);
        defer config.deinit();
        try testing.expectEqual(@as(usize, 0), config.overrides.len);
        try testing.expectEqual(@as(usize, 0), config.gb_overrides.len);
    }
}

test "save overrides are refused after the first step, before hardware changes" {
    const a = testing.allocator;
    var rom = makeRom("BPRE");
    const core = try newGba(a, &rom);
    defer a.destroy(core);
    var config = try Config.parse(a, "[override.BPRE]\nsavetype = SRAM\nhardware = 0x1\n");
    defer config.deinit();
    core.gba.cycles = 1;
    try testing.expectError(error.InvalidSaveOverride, config.applyGba(core));
    try testing.expectEqual(Core.SaveKind.flash128, core.gba.bus.save.kind);
    try testing.expect(!core.gba.bus.rtc.enabled);
    // Hardware-only overrides do not need the pre-step save constraint and
    // remain usable after the machine has started running.
    var hardware_only = try Config.parse(a, "[override.BPRE]\nhardware = 0x3\n");
    defer hardware_only.deinit();
    const result = try hardware_only.applyGba(core);
    try testing.expect(result.matched);
    try expectHardware(.{ .rtc = true, .rumble = true }, result.hardware_override.?);
    try testing.expect(core.gba.bus.rtc.enabled);
    try testing.expect(core.gba.bus.gpio.rumble);
    // A fresh core (cycles back at zero) accepts the save override.
    core.gba.cycles = 0;
    const retried = try config.applyGba(core);
    try testing.expectEqual(Core.SaveKind.sram, retried.save_kind.?);
    try testing.expectEqual(Core.SaveKind.sram, core.gba.bus.save.kind);
}

test "idleLoop is parsed, applied as the GBA idle override, and reported" {
    const a = testing.allocator;
    var rom = makeRom("BPRE");
    const core = try newGba(a, &rom);
    defer a.destroy(core);
    for ([_]struct { []const u8, u32 }{
        .{ "0x80008C6", 0x080008C6 },
        .{ "80008C6", 0x080008C6 },
        .{ "0X080008C6", 0x080008C6 },
        .{ "0x0", 0 },
        .{ "0", 0 },
    }) |case| {
        var buffer: [128]u8 = undefined;
        const text = try std.fmt.bufPrint(&buffer, "[override.BPRE]\nidleLoop = {s}\n", .{case[0]});
        var config = try Config.parse(a, text);
        defer config.deinit();
        const result = try config.applyGba(core);
        try testing.expect(result.matched);
        try testing.expect(result.idle_loop_applied);
        try testing.expect(result.save_kind == null);
        try testing.expect(result.hardware_override == null);
        // The idle address override is installed; other hardware stays as detected.
        try testing.expectEqual(case[1], core.gba.bus.idle.override_addr);
        try testing.expectEqual(case[1], core.gba.bus.idle.loop_addr);
        try testing.expectEqual(Core.SaveKind.flash128, core.gba.bus.save.kind);
        try testing.expect(!core.gba.bus.rtc.enabled);
        try testing.expect(!core.gba.bus.gpio.rumble);
        try testing.expect(core.gba.bus.reader == null);
    }
    for ([_][]const u8{ "", "xyz", "0x", "0x100000000", "12g", "-1" }) |bad| {
        var buffer: [128]u8 = undefined;
        const text = try std.fmt.bufPrint(&buffer, "[override.BPRE]\nidleLoop = {s}\n", .{bad});
        try testing.expectError(error.InvalidConfigValue, Config.parse(a, text));
    }
    // idleLoop for another game is not reported for this one.
    var other = try Config.parse(a, "[override.AAAA]\nidleLoop = 0x8000000\n");
    defer other.deinit();
    const other_result = try other.applyGba(core);
    try testing.expect(!other_result.matched);
    try testing.expect(!other_result.idle_loop_applied);
}

test "repeated override sections merge and later values win" {
    const a = testing.allocator;
    const text =
        "[override.BPRE]\r\n" ++
        "savetype = SRAM\r\n" ++
        "hardware = 0x1\r\n" ++
        "[override.BPRE]\r\n" ++
        "hardware = 0x2\r\n" ++
        "savetype = EEPROM512\r\n";
    var config = try Config.parse(a, text);
    defer config.deinit();
    try testing.expectEqual(@as(usize, 1), config.overrides.len);
    var rom = makeRom("BPRE");
    const core = try newGba(a, &rom);
    defer a.destroy(core);
    const result = try config.applyGba(core);
    try testing.expect(result.matched);
    try testing.expectEqual(Core.SaveKind.eeprom512, result.save_kind.?);
    try expectHardware(.{ .rumble = true }, result.hardware_override.?);
    try testing.expectEqual(Core.SaveKind.eeprom512, core.gba.bus.save.kind);
    try testing.expectEqual(@as(usize, 512), core.gba.bus.save.bytes().len);
    try testing.expect(!core.gba.bus.rtc.enabled);
    try testing.expect(core.gba.bus.gpio.rumble);
}

test "parsed config does not borrow the source text" {
    const a = testing.allocator;
    const source = try a.dupe(u8, "[override.BPRE]\nsavetype = EEPROM\nhardware = 0x8\n");
    var config = try Config.parse(a, source);
    defer config.deinit();
    @memset(source, 'X');
    a.free(source);
    var rom = makeRom("BPRE");
    const core = try newGba(a, &rom);
    defer a.destroy(core);
    const result = try config.applyGba(core);
    try testing.expect(result.matched);
    try testing.expectEqual(Core.SaveKind.eeprom8k, core.gba.bus.save.kind);
    try testing.expect(core.gba.bus.gpio.gyro);
}

test "gb override model maps supported names case-insensitively and last value wins" {
    const a = testing.allocator;
    var rom = makeGbRom("MIYUMODEL");
    const cases = [_]struct { value: []const u8, model: Model }{
        .{ .value = "auto", .model = .auto },
        .{ .value = "DMG", .model = .gb },
        .{ .value = "GB", .model = .gb },
        .{ .value = "CGB", .model = .gbc },
        .{ .value = "GBC", .model = .gbc },
        .{ .value = "SGB", .model = .sgb },
        .{ .value = "SGB2", .model = .sgb2 },
        .{ .value = "dMg", .model = .gb },
        .{ .value = "gB", .model = .gb },
        .{ .value = "cGb", .model = .gbc },
        .{ .value = "gBc", .model = .gbc },
        .{ .value = "sGb", .model = .sgb },
        .{ .value = "sGb2", .model = .sgb2 },
        .{ .value = "AUTO", .model = .auto },
    };
    const header = gbHeader(&rom, false);
    for (cases) |case| {
        var buffer: [128]u8 = undefined;
        const text = try std.fmt.bufPrint(&buffer, "{s}\nmodel = {s}\n", .{ header, case.value });
        var config = try Config.parse(a, text);
        defer config.deinit();
        try testing.expectEqual(@as(usize, 0), config.overrides.len);
        try testing.expectEqual(@as(usize, 1), config.gb_overrides.len);
        try testing.expectEqual(case.model, config.gb_overrides[0].model.?);
        try testing.expectEqual(@as(?Model, case.model), config.gbModelOverride(&rom));
    }
    // Repeated key: last value wins, including a return to `auto`.
    var buffer: [256]u8 = undefined;
    var text = try std.fmt.bufPrint(&buffer, "{s}\nmodel = dmg\nmodel = GBC\nmodel = sgb2\n", .{header});
    var config = try Config.parse(a, text);
    defer config.deinit();
    try testing.expectEqual(@as(usize, 1), config.gb_overrides.len);
    try testing.expectEqual(Model.sgb2, config.gb_overrides[0].model.?);
    try testing.expectEqual(@as(?Model, Model.sgb2), gbModelOverride(&config, &rom));
    text = try std.fmt.bufPrint(&buffer, "{s}\nmodel = SGB\nmodel = auto\n", .{header});
    var auto_config = try Config.parse(a, text);
    defer auto_config.deinit();
    try testing.expectEqual(@as(?Model, Model.auto), auto_config.gbModelOverride(&rom));
}

test "gb override accepts revision models and rejects unknown names" {
    const a = testing.allocator;
    var rom = makeGbRom("MIYUBADMDL");
    const header = gbHeader(&rom, false);
    for ([_][]const u8{ "MGB", "mgb", "AGB", "agb", "SCGB", "scgb", "DMG0", "dmg0", "CGB0", "cgb0", "CGBE", "cgbe" }) |name| {
        var buffer: [128]u8 = undefined;
        const text = try std.fmt.bufPrint(&buffer, "{s}\nmodel = {s}\n", .{ header, name });
        var config = try Config.parse(a, text);
        defer config.deinit();
        try testing.expect(config.gbModelOverride(&rom) != null);
        try testing.expect(config.gbModelOverride(&rom).? != .auto);
    }
    // HGB is not a modeled hardware revision.
    for ([_][]const u8{ "HGB", "hgb" }) |name| {
        var buffer: [128]u8 = undefined;
        const text = try std.fmt.bufPrint(&buffer, "{s}\nmodel = {s}\n", .{ header, name });
        try testing.expectError(error.UnsupportedModel, Config.parse(a, text));
    }
    // Anything else recognized-looking but not a supported name is a bad value.
    for ([_][]const u8{ "", "MGB2", "GBX", "GBA", "gbc_auto", "auto2", "SGB3", "CGB2", "0", "dmg pocket", "AUTO DETECT", "CGB-MODE", "GB.", "gba" }) |name| {
        var buffer: [128]u8 = undefined;
        const text = try std.fmt.bufPrint(&buffer, "{s}\nmodel = {s}\n", .{ header, name });
        try testing.expectError(error.InvalidConfigValue, Config.parse(a, text));
    }
}

test "gb override palettes convert 24-bit RGB and expand to OBJ slots" {
    const a = testing.allocator;
    var rom = makeGbRom("MIYUPAL");
    const header = gbHeader(&rom, false);
    const core = try newGb(a, &rom);
    defer a.destroy(core);
    // The synthetic title has no built-in colorization table: baseline is default.
    try testing.expectEqualSlices(u16, &default_gb_colors, &core.gb.bus.video.dmg_palette);
    // Each single key expands to i, i+4 (i<8) and i+8 (i<4); other slots stay default.
    const cases = [_]struct { key: []const u8, value: []const u8, color: u16, slots: []const usize }{
        .{ .key = "pal[0]", .value = "0xFF0000", .color = 0x001F, .slots = &.{ 0, 4, 8 } },
        .{ .key = "pal[1]", .value = "0x00FF00", .color = 0x03E0, .slots = &.{ 1, 5, 9 } },
        .{ .key = "pal[2]", .value = "0x0000FF", .color = 0x7C00, .slots = &.{ 2, 6, 10 } },
        .{ .key = "pal[3]", .value = "0xFFFFFF", .color = 0x7FFF, .slots = &.{ 3, 7, 11 } },
        .{ .key = "pal[4]", .value = "0x123456", .color = 0x28C2, .slots = &.{ 4, 8 } },
        .{ .key = "pal[5]", .value = "0xABCDEF", .color = 0x7735, .slots = &.{ 5, 9 } },
        .{ .key = "pal[6]", .value = "0x000000", .color = 0x0000, .slots = &.{ 6, 10 } },
        .{ .key = "pal[7]", .value = "0x7F7F7F", .color = 0x3DEF, .slots = &.{ 7, 11 } },
        .{ .key = "pal[8]", .value = "0x010203", .color = 0x0000, .slots = &.{8} },
        .{ .key = "pal[9]", .value = "0xF8F8F8", .color = 0x7FFF, .slots = &.{9} },
        .{ .key = "pal[10]", .value = "0x112233", .color = 0x1882, .slots = &.{10} },
        .{ .key = "pal[11]", .value = "0x445566", .color = 0x3148, .slots = &.{11} },
    };
    for (cases) |case| {
        var buffer: [128]u8 = undefined;
        const text = try std.fmt.bufPrint(&buffer, "{s}\n{s} = {s}\n", .{ header, case.key, case.value });
        var config = try Config.parse(a, text);
        defer config.deinit();
        var expected = default_gb_colors;
        for (case.slots) |slot| expected[slot] = case.color;
        const result = try config.applyGb(core);
        try testing.expect(result.matched);
        try testing.expect(result.palette_applied);
        try testing.expect(result.model == null);
        try testing.expect(result.mbc == null);
        try testing.expectEqualSlices(u16, &expected, &core.gb.bus.video.dmg_palette);
        // Unmatched CRCs and palette-only sections leave the model lookup null.
        try testing.expectEqual(@as(?Model, null), config.gbModelOverride(&rom));
        try core.setDmgColors(default_gb_colors);
    }
    // Decimal, mixed-case keys and 0X hex are accepted too.
    const dec_cases = [_]struct { key: []const u8, value: []const u8, color: u16, slots: []const usize }{
        .{ .key = "pal[0]", .value = "16711680", .color = 0x001F, .slots = &.{ 0, 4, 8 } },
        .{ .key = "pal[3]", .value = "16777215", .color = 0x7FFF, .slots = &.{ 3, 7, 11 } },
        .{ .key = "PAL[4]", .value = "0X00Ff00", .color = 0x03E0, .slots = &.{ 4, 8 } },
        .{ .key = "Pal[11]", .value = "0", .color = 0x0000, .slots = &.{11} },
    };
    for (dec_cases) |case| {
        var buffer: [128]u8 = undefined;
        const text = try std.fmt.bufPrint(&buffer, "{s}\n{s} = {s}\n", .{ header, case.key, case.value });
        var config = try Config.parse(a, text);
        defer config.deinit();
        var expected = default_gb_colors;
        for (case.slots) |slot| expected[slot] = case.color;
        _ = try config.applyGb(core);
        try testing.expectEqualSlices(u16, &expected, &core.gb.bus.video.dmg_palette);
        try core.setDmgColors(default_gb_colors);
    }
    // File order matters: a later pal[0] overwrites the OBJ slots an earlier
    // pal[4] wrote, while a later pal[4] overwrites only OBJ palette 0/1.
    var buffer: [256]u8 = undefined;
    var text = try std.fmt.bufPrint(&buffer, "{s}\npal[4] = 0x0000FF\npal[0] = 0xFF0000\n", .{header});
    var config = try Config.parse(a, text);
    defer config.deinit();
    var expected = default_gb_colors;
    expected[0] = 0x001F;
    expected[4] = 0x001F;
    expected[8] = 0x001F;
    _ = try config.applyGb(core);
    try testing.expectEqualSlices(u16, &expected, &core.gb.bus.video.dmg_palette);
    try core.setDmgColors(default_gb_colors);
    text = try std.fmt.bufPrint(&buffer, "{s}\npal[0] = 0xFF0000\npal[4] = 0x0000FF\n", .{header});
    var reverse = try Config.parse(a, text);
    defer reverse.deinit();
    expected = default_gb_colors;
    expected[0] = 0x001F;
    expected[4] = 0x7C00;
    expected[8] = 0x7C00;
    _ = try reverse.applyGb(core);
    try testing.expectEqualSlices(u16, &expected, &core.gb.bus.video.dmg_palette);
    // Full 12-key table: every slot ends at its own key's converted color.
    const full_rgbs = [_]u32{ 0xFF0000, 0x00FF00, 0x0000FF, 0xFFFFFF, 0x123456, 0xABCDEF, 0x000000, 0x7F7F7F, 0x010203, 0xF8F8F8, 0x112233, 0x445566 };
    const full_colors = [_]u16{ 0x001F, 0x03E0, 0x7C00, 0x7FFF, 0x28C2, 0x7735, 0x0000, 0x3DEF, 0x0000, 0x7FFF, 0x1882, 0x3148 };
    var full_buf: [1024]u8 = undefined;
    var full_len: usize = 0;
    appendFmt(&full_buf, &full_len, "{s}\n", .{header});
    for (full_rgbs, 0..) |rgb, i| appendFmt(&full_buf, &full_len, "pal[{d}] = 0x{X:0>6}\n", .{ i, rgb });
    var full = try Config.parse(a, full_buf[0..full_len]);
    defer full.deinit();
    _ = try full.applyGb(core);
    try testing.expectEqualSlices(u16, &full_colors, &core.gb.bus.video.dmg_palette);
    // Applying the same palette to a fresh core (default palette) gives the same set.
    try core.setDmgColors(default_gb_colors);
    _ = try full.applyGb(core);
    try testing.expectEqualSlices(u16, &full_colors, &core.gb.bus.video.dmg_palette);
}

test "gb override rejects malformed palette values and keys" {
    const a = testing.allocator;
    var rom = makeGbRom("MIYUBADPAL");
    const header = gbHeader(&rom, false);
    for ([_][]const u8{ "", "0x", "0X", "0x1000000", "16777216", "0xFFFFFFF", "4294967295", "4294967296", "-1", "+1", "0x1g", "1 2", "0b1", "0x-1", "1234567890123", "0xFF0000 # red", "0xFF0000;red", "red" }) |bad| {
        var buffer: [192]u8 = undefined;
        const text = try std.fmt.bufPrint(&buffer, "{s}\npal[0] = {s}\n", .{ header, bad });
        try testing.expectError(error.InvalidConfigValue, Config.parse(a, text));
    }
    for ([_][]const u8{ "pal[12]", "pal[13]", "pal[-1]", "pal[]", "pal[abc]", "pal[1.5]", "pal[0", "pal[0]junk", "pal[ 0]", "pal[0 ]", "PAL[99]", "pal[999999999999999999999]" }) |bad_key| {
        var buffer: [192]u8 = undefined;
        const text = try std.fmt.bufPrint(&buffer, "{s}\n{s} = 0xFF0000\n", .{ header, bad_key });
        try testing.expectError(error.InvalidConfigValue, Config.parse(a, text));
    }
    // Boundary values at both ends are valid; unrelated `palette` is unknown and ignored.
    var buffer: [256]u8 = undefined;
    const text = try std.fmt.bufPrint(&buffer, "{s}\npal[0] = 0xFFFFFF\npal[11] = 16777215\npal[1] = 0\npal[2] = 0x0\npalette = nonsense\n", .{header});
    var config = try Config.parse(a, text);
    defer config.deinit();
    try testing.expectEqual(@as(usize, 1), config.gb_overrides.len);
    try testing.expect(config.gb_overrides[0].has_palette);
    try testing.expectEqual(@as(u16, 0x7FFF), config.gb_overrides[0].colors[0]);
    try testing.expectEqual(@as(u16, 0x7FFF), config.gb_overrides[0].colors[4]);
    try testing.expectEqual(@as(u16, 0x7FFF), config.gb_overrides[0].colors[8]);
}

test "gb mbc maps every supported numeric value to GbMbc" {
    const a = testing.allocator;
    var rom = makeGbRom("MIYUMBC");
    const header = gbHeader(&rom, false);
    const core = try newGb(a, &rom);
    defer a.destroy(core);
    try testing.expect(core.gb.bus.mapper == .plain);
    const before_mapper = core.gb.bus.mapper;
    const cases = [_]struct { value: []const u8, raw: u32, mbc: GbMbc }{
        .{ .value = "0", .raw = 0, .mbc = .none },
        .{ .value = "1", .raw = 1, .mbc = .mbc1 },
        .{ .value = "2", .raw = 2, .mbc = .mbc2 },
        .{ .value = "3", .raw = 3, .mbc = .mbc3 },
        .{ .value = "5", .raw = 5, .mbc = .mbc5 },
        .{ .value = "6", .raw = 6, .mbc = .mbc6 },
        .{ .value = "7", .raw = 7, .mbc = .mbc7 },
        .{ .value = "0x10", .raw = 0x10, .mbc = .mmm01 },
        .{ .value = "0X11", .raw = 0x11, .mbc = .huc1 },
        .{ .value = "18", .raw = 0x12, .mbc = .huc3 },
        .{ .value = "0x13", .raw = 0x13, .mbc = .camera },
        .{ .value = "20", .raw = 0x14, .mbc = .tama5 },
        .{ .value = "0x15", .raw = 0x15, .mbc = .m161 },
        .{ .value = "0x103", .raw = 0x103, .mbc = .mbc3_rtc },
        .{ .value = "261", .raw = 0x105, .mbc = .mbc5_rumble },
        .{ .value = "0x200", .raw = 0x200, .mbc = .wisdom_tree },
        .{ .value = "0x203", .raw = 0x203, .mbc = .pkjd },
        .{ .value = "528", .raw = 0x210, .mbc = .nt_old1 },
        .{ .value = "0x211", .raw = 0x211, .mbc = .nt_old2 },
        .{ .value = "530", .raw = 0x212, .mbc = .nt_new },
        .{ .value = "0x220", .raw = 0x220, .mbc = .bbd },
        .{ .value = "0x221", .raw = 0x221, .mbc = .hitek },
        .{ .value = "546", .raw = 0x222, .mbc = .li_cheng },
        .{ .value = "0x223", .raw = 0x223, .mbc = .ggb81 },
        .{ .value = "0x230", .raw = 0x230, .mbc = .sachen_mmc1 },
        .{ .value = "561", .raw = 0x231, .mbc = .sachen_mmc2 },
        .{ .value = "0x240", .raw = 0x240, .mbc = .sintax },
    };
    for (cases) |case| {
        try testing.expectEqual(@as(?GbMbc, case.mbc), gbMbcFromValue(case.raw));
        var buffer: [160]u8 = undefined;
        const text = try std.fmt.bufPrint(&buffer, "{s}\nmbc = {s}\n", .{ header, case.value });
        var config = try Config.parse(a, text);
        defer config.deinit();
        try testing.expectEqual(@as(usize, 1), config.gb_overrides.len);
        try testing.expectEqual(@as(?GbMbc, case.mbc), config.gb_overrides[0].mbc);
        try testing.expectEqual(@as(?GbMbc, case.mbc), config.gbMbcOverride(&rom));
        try testing.expectEqual(@as(?GbMbc, case.mbc), gbMbcOverride(&config, &rom));
        try testing.expect(config.gbModelOverride(&rom) == null);
        const result = try config.applyGb(core);
        try testing.expect(result.matched);
        try testing.expectEqual(@as(?GbMbc, case.mbc), result.mbc);
        try testing.expect(result.model == null);
        try testing.expect(!result.palette_applied);
        // Informational only: applyGb leaves the detected mapper and palette alone.
        try testing.expectEqual(before_mapper, core.gb.bus.mapper);
        try testing.expectEqualSlices(u16, &default_gb_colors, &core.gb.bus.video.dmg_palette);
    }
    // Repeated mbc: last value wins; 0x105 / decimal 261 map to MBC5 rumble.
    var buffer: [256]u8 = undefined;
    const merged = try std.fmt.bufPrint(&buffer, "{s}\nmbc = 5\nmbc = 0x105\n", .{header});
    var config = try Config.parse(a, merged);
    defer config.deinit();
    try testing.expectEqual(@as(?GbMbc, .mbc5_rumble), config.gb_overrides[0].mbc);
    try testing.expectEqual(@as(?GbMbc, .mbc5_rumble), config.gbMbcOverride(&rom));
    const result = try config.applyGb(core);
    try testing.expect(result.matched);
    try testing.expectEqual(@as(?GbMbc, .mbc5_rumble), result.mbc);
    try testing.expect(core.gb.bus.mapper == .plain);
    // Lookup is header-CRC scoped; no mbc key, wrong ROM and short ROMs are null.
    var other = makeGbRom("MIYUOTHER");
    try testing.expect(config.gbMbcOverride(&other) == null);
    try testing.expect(config.gbMbcOverride(rom[0..0x14f]) == null);
    try testing.expect(config.gbMbcOverride(&.{}) == null);
    const model_only = try std.fmt.bufPrint(&buffer, "{s}\nmodel = gb\n", .{header});
    var no_mbc = try Config.parse(a, model_only);
    defer no_mbc.deinit();
    try testing.expect(no_mbc.gbMbcOverride(&rom) == null);
    // A GB section with only unknown keys creates no record and matches nothing.
    var unknown_buf: [256]u8 = undefined;
    const unknown_text = try std.fmt.bufPrint(&unknown_buf, "{s}\nfutureKey = MBC5\nmbc5 = 1\n", .{header});
    var unknown = try Config.parse(a, unknown_text);
    defer unknown.deinit();
    try testing.expectEqual(@as(usize, 0), unknown.gb_overrides.len);
    try testing.expect(unknown.gbMbcOverride(&rom) == null);
    const unknown_result = try unknown.applyGb(core);
    try testing.expect(!unknown_result.matched);
    try testing.expect(unknown_result.mbc == null);
    try testing.expectEqual(before_mapper, core.gb.bus.mapper);
}

test "gb mbc rejects unsupported ids and malformed numbers" {
    const a = testing.allocator;
    var rom = makeGbRom("MIYUBADMBC");
    const header = gbHeader(&rom, false);
    // Well-formed u32 values outside the supported table are never ignored or
    // approximated.
    const unsupported = [_]struct { value: []const u8, raw: u32 }{
        .{ .value = "4", .raw = 4 },
        .{ .value = "8", .raw = 8 },
        .{ .value = "9", .raw = 9 },
        .{ .value = "0x0A", .raw = 0x0a },
        .{ .value = "0x0f", .raw = 0x0f },
        .{ .value = "14", .raw = 14 },
        .{ .value = "0x16", .raw = 0x16 },
        .{ .value = "0x100", .raw = 0x100 },
        .{ .value = "0x104", .raw = 0x104 },
        .{ .value = "0x106", .raw = 0x106 },
        .{ .value = "0x1B", .raw = 0x1b },
        .{ .value = "27", .raw = 27 },
        .{ .value = "0x1ff", .raw = 0x1ff },
        .{ .value = "0x201", .raw = 0x201 },
        .{ .value = "0x202", .raw = 0x202 },
        .{ .value = "0x204", .raw = 0x204 },
        .{ .value = "0x20c", .raw = 0x20c },
        .{ .value = "0x232", .raw = 0x232 },
        .{ .value = "0x241", .raw = 0x241 },
        .{ .value = "0xFFFFFFFF", .raw = 0xffffffff },
        .{ .value = "4294967295", .raw = 0xffffffff },
    };
    for (unsupported) |case| {
        try testing.expect(gbMbcFromValue(case.raw) == null);
        var buffer: [192]u8 = undefined;
        const text = try std.fmt.bufPrint(&buffer, "{s}\nmbc = {s}\n", .{ header, case.value });
        try testing.expectError(error.UnsupportedMbc, Config.parse(a, text));
        // A valid model/palette in the same section does not soften the error.
        const full = try std.fmt.bufPrint(&buffer, "{s}\nmodel = gb\npal[0] = 0xFF0000\nmbc = {s}\n", .{ header, case.value });
        try testing.expectError(error.UnsupportedMbc, Config.parse(a, full));
    }
    for ([_][]const u8{ "", "0x", "0X", "-1", "+5", "0x1g", "1 2", "mbc5", "0b1", "4294967296", "0x100000000", "5.0", "0x1B # mbc5" }) |bad| {
        var buffer: [160]u8 = undefined;
        const text = try std.fmt.bufPrint(&buffer, "{s}\nmbc = {s}\n", .{ header, bad });
        try testing.expectError(error.InvalidConfigValue, Config.parse(a, text));
    }
}

test "gb model lookup is header-CRC scoped and applyGb leaves model mismatch nonfatal" {
    const a = testing.allocator;
    var rom = makeGbRom("MIYUONE");
    var other = makeGbRom("MIYUTWO");
    try testing.expect(gbCrc(&rom) != gbCrc(&other));
    const header = gbHeader(&rom, false);
    const other_header = gbHeader(&other, false);
    var buffer: [512]u8 = undefined;
    const text = try std.fmt.bufPrint(&buffer, "{s}\nmodel = SGB\n", .{header});
    var config = try Config.parse(a, text);
    defer config.deinit();
    const core = try newGb(a, &rom);
    defer a.destroy(core);
    try testing.expectEqual(@as(?Model, Model.sgb), config.gbModelOverride(&rom));
    try testing.expectEqual(@as(?Model, null), config.gbModelOverride(&other));
    try testing.expectEqual(@as(?Model, null), config.gbModelOverride(rom[0..0x14f]));
    try testing.expectEqual(@as(?Model, null), config.gbModelOverride(&.{}));
    const result = try config.applyGb(core);
    try testing.expect(result.matched);
    try testing.expectEqual(@as(?Model, Model.sgb), result.model);
    try testing.expect(!result.palette_applied);
    try testing.expect(result.mbc == null);
    // Informational only: the plain DMG core keeps its hardware and palette; no error.
    try testing.expect(!core.gb.bus.cgb_hw and !core.gb.bus.video.cgb and !core.gb.bus.video.sgb.enabled);
    try testing.expectEqualSlices(u16, &default_gb_colors, &core.gb.bus.video.dmg_palette);

    // A section for another title (model = auto) neither applies nor reports here.
    const auto_text = try std.fmt.bufPrint(&buffer, "{s}\nmodel = auto\n", .{other_header});
    var auto_config = try Config.parse(a, auto_text);
    defer auto_config.deinit();
    try testing.expectEqual(@as(?Model, Model.auto), auto_config.gbModelOverride(&other));
    const no_match = try auto_config.applyGb(core);
    try testing.expect(!no_match.matched);
    try testing.expect(no_match.model == null and !no_match.palette_applied and no_match.mbc == null);
    try testing.expectEqualSlices(u16, &default_gb_colors, &core.gb.bus.video.dmg_palette);

    // GBA and GB sections coexist in one config; each applier only touches its
    // own machine type, and a GB section keyed to a GBA header CRC cannot fire
    // on the GBA core.
    var gba_rom: [0x200]u8 = @splat(0);
    @memcpy(gba_rom[0xac..0xb0], "BPRE");
    const gba_crc = gbCrc(&gba_rom);
    var mixed_buf: [512]u8 = undefined;
    const mixed_text = try std.fmt.bufPrint(&mixed_buf, "{s}\nmodel = GBC\npal[0] = 0xFF0000\nmbc = 5\n[override.BPRE]\nsavetype = SRAM\n[gb.override.{x:0>8}]\nmodel = SGB\n", .{ header, gba_crc });
    var mixed = try Config.parse(a, mixed_text);
    defer mixed.deinit();
    try testing.expectEqual(@as(usize, 1), mixed.overrides.len);
    try testing.expectEqual(@as(usize, 2), mixed.gb_overrides.len);
    var expected = default_gb_colors;
    expected[0] = 0x001F;
    expected[4] = 0x001F;
    expected[8] = 0x001F;
    const gb_result = try mixed.applyGb(core);
    try testing.expect(gb_result.matched and gb_result.palette_applied);
    try testing.expectEqual(@as(?GbMbc, .mbc5), gb_result.mbc);
    try testing.expectEqual(@as(?Model, Model.gbc), gb_result.model);
    try testing.expectEqualSlices(u16, &expected, &core.gb.bus.video.dmg_palette);
    try testing.expect(!core.gb.bus.cgb_hw);
    const reversed = try mixed.applyGba(core);
    try testing.expect(!reversed.matched);
    try testing.expect(reversed.save_kind == null);
    const gba_core = try a.create(Core);
    defer a.destroy(gba_core);
    gba_core.* = undefined;
    try gba_core.initInto(.gba, &gba_rom, null);
    try testing.expectEqual(Core.SaveKind.flash128, gba_core.gba.bus.save.kind);
    // `applyGb` is a no-op on a GBA core even though its header CRC has a GB section.
    const gba_noop = try mixed.applyGb(gba_core);
    try testing.expect(!gba_noop.matched);
    try testing.expect(gba_noop.model == null and !gba_noop.palette_applied and gba_noop.mbc == null);
    try testing.expectEqual(Core.SaveKind.flash128, gba_core.gba.bus.save.kind);
    // `applyGba` still handles only GBA and applies the GBA section on that core.
    const gba_result = try mixed.applyGba(gba_core);
    try testing.expect(gba_result.matched);
    try testing.expectEqual(Core.SaveKind.sram, gba_result.save_kind.?);
    try testing.expectEqual(Core.SaveKind.sram, gba_core.gba.bus.save.kind);
}

test "gb override INI tolerates comments, CRLF, BOM, unknown settings and merges repeated sections" {
    const a = testing.allocator;
    var rom = makeGbRom("MIYUINI");
    var other = makeGbRom("MIYUOTHER");
    const upper = gbHex(&rom, true);
    const lower = gbHex(&rom, false);
    const other_hex = gbHex(&other, false);
    var buffer: [2048]u8 = undefined;
    const text = try std.fmt.bufPrint(&buffer, "\xef\xbb\xbf# gb override INI\r\n" ++
        "; full-line comment\r\n" ++
        "\r\n" ++
        "globalSetting = 123\r\n" ++
        "[Some Unknown Section]\r\n" ++
        "model = MGB\r\n" ++
        "pal[0] = 0xFF0000\r\n" ++
        "[override.BPRE]\r\n" ++
        "\t SaveType \t=\t SRAM \r\n" ++
        "[GB.OVERRIDE.{s}]\r\n" ++
        "  MoDeL = SGB \t\r\n" ++
        "futureKey = anything goes # not an inline comment\r\n" ++
        "pal[1] = 0x00FF00\r\n" ++
        "mbc = 5\r\n" ++
        "[gb.override.{s}]\r\n" ++
        "model = gbc\r\n" ++
        "pal[4] = 0x0000FF\r\n" ++
        "mbc = 0x105\r\n" ++
        "[gb.override.{s}]\r\n" ++
        "model = auto\r\n" ++
        "[gb.override.1234567G]\r\n" ++
        "model = MGB\r\n" ++
        "pal[12] = 0xFFFFFF\r\n" ++
        "[gb.override.{s}.extra]\r\n" ++
        "model = CGB0\r\n", .{ upper, lower, other_hex, lower });
    var config = try Config.parse(a, text);
    defer config.deinit();
    try testing.expectEqual(@as(usize, 1), config.overrides.len);
    try testing.expectEqual(@as(usize, 2), config.gb_overrides.len);
    try testing.expectEqual(@as(?Model, Model.gbc), config.gbModelOverride(&rom));
    try testing.expectEqual(@as(?Model, Model.auto), config.gbModelOverride(&other));
    try testing.expectEqual(@as(?GbMbc, .mbc5_rumble), config.gb_overrides[0].mbc);
    // Merged record for `rom`: case-insensitive section prefix/hex, later model
    // wins, and palette keys accumulate in file order (pal[1] green fills OBJ
    // slots 5/9; pal[4] blue then fills OBJ 0/1 slots 4/8).
    const core = try newGb(a, &rom);
    defer a.destroy(core);
    var expected = default_gb_colors;
    expected[1] = 0x03E0;
    expected[5] = 0x03E0;
    expected[9] = 0x03E0;
    expected[4] = 0x7C00;
    expected[8] = 0x7C00;
    const result = try config.applyGb(core);
    try testing.expect(result.matched);
    try testing.expectEqual(@as(?Model, Model.gbc), result.model);
    try testing.expect(result.palette_applied);
    try testing.expectEqual(@as(?GbMbc, .mbc5_rumble), result.mbc);
    try testing.expectEqualSlices(u16, &expected, &core.gb.bus.video.dmg_palette);
    // The GBA section in the same file still parses and applies as before.
    const gba_core = try a.create(Core);
    defer a.destroy(gba_core);
    var gba_rom = makeRom("BPRE");
    gba_core.* = undefined;
    try gba_core.initInto(.gba, &gba_rom, null);
    const gba_result = try config.applyGba(gba_core);
    try testing.expect(gba_result.matched);
    try testing.expectEqual(Core.SaveKind.sram, gba_result.save_kind.?);
    // Inline comments are not stripped from GB values either.
    for ([_][]const u8{ "pal[0] = 0xFF0000 # red", "pal[0] = 0xFF0000 ; red", "mbc = 5 # mbc5", "mbc = 5 ; mbc5", "model = gbc # comment" }) |line| {
        const bad_text = try std.fmt.bufPrint(&buffer, "[gb.override.{s}]\n{s}\n", .{ lower, line });
        try testing.expectError(error.InvalidConfigValue, Config.parse(a, bad_text));
    }
}

test "parsed config does not borrow GB override source text" {
    const a = testing.allocator;
    var rom = makeGbRom("MIYUOWN");
    const header = gbHeader(&rom, false);
    var buffer: [256]u8 = undefined;
    const text = try std.fmt.bufPrint(&buffer, "{s}\nmodel = gbc\npal[0] = 0xFF0000\nmbc = 5\n", .{header});
    const source = try a.dupe(u8, text);
    var config = try Config.parse(a, source);
    defer config.deinit();
    @memset(source, 'X');
    a.free(source);
    try testing.expectEqual(@as(?Model, Model.gbc), config.gbModelOverride(&rom));
    const core = try newGb(a, &rom);
    defer a.destroy(core);
    const result = try config.applyGb(core);
    try testing.expect(result.matched and result.palette_applied);
    try testing.expectEqual(@as(?GbMbc, .mbc5), result.mbc);
    try testing.expectEqual(@as(u16, 0x001F), core.gb.bus.video.dmg_palette[0]);
    try testing.expectEqual(@as(u16, 0x001F), core.gb.bus.video.dmg_palette[8]);
}

test "global INI settings parse log_level and frameskip without disturbing overrides" {
    const a = testing.allocator;
    var rom: [0x150]u8 = @splat(0);
    @memcpy(rom[0x134..0x13f], "MIYU GLOBAL");
    @memcpy(rom[0x13f..0x143], "MIYU");
    const header = gbHeader(&rom, false);
    var buffer: [1024]u8 = undefined;
    const text = try std.fmt.bufPrint(
        &buffer,
        "log_level = warn\n" ++
            "[miyu]\n" ++
            "LOG_LEVEL = Debug\n" ++
            "frameskip = 0x10\n" ++
            "unknown = ignored\n" ++
            "{s}\n" ++
            "model = gbc\n" ++
            "[miyu]\n" ++
            "frameskip = 3\n" ++
            "[other]\n" ++
            "log_level = trace\n" ++
            "frameskip = 99\n",
        .{header},
    );
    var config = try Config.parse(a, text);
    defer config.deinit();
    try testing.expectEqual(@as(?LogLevel, .debug), config.log_level);
    try testing.expectEqual(@as(?u32, 3), config.frameskip);
    try testing.expectEqual(@as(?Model, Model.gbc), config.gbModelOverride(&rom));
    try testing.expectEqual(@as(?u32, 3), config.frameskip);

    // Invalid global values fail loudly with InvalidConfigValue.
    for ([_][]const u8{
        "log_level = loud\n",
        "frameskip = -1\n",
        "frameskip = nope\n",
        "[miyu]\nlog_level = info # comment\n",
        "[miyu]\nframeskip = 4294967296\n",
    }) |bad| {
        try testing.expectError(error.InvalidConfigValue, Config.parse(a, bad));
    }
    // A setting inside an override section stays scoped there and is not global.
    var cfg2 = try Config.parse(a, "[override.BPRE]\nlog_level = trace\nframeskip = 7\n");
    defer cfg2.deinit();
    try testing.expect(cfg2.log_level == null and cfg2.frameskip == null);
}
