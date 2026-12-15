// SPDX-License-Identifier: MPL-2.0
//! mGBA-compatible per-title GBA overrides read from INI text.
//!
//! Only `[override.XXXX]` sections, where `XXXX` is the four-byte game code
//! at ROM offset 0xAC, are interpreted. Section and key names are matched
//! case-insensitively, names and values are trimmed, blank lines and
//! full-line `#`/`;` comments are skipped, and repeated keys or sections use
//! the last value. Unknown sections, unknown keys and top-level settings are
//! tolerated so an existing mGBA configuration file loads unchanged.
//!
//! Recognized keys inside an override section:
//! - `savetype`: SRAM, SRAM512, EEPROM, EEPROM512, FLASH512, FLASH1M, NONE or
//!   AUTODETECT, mapped to `Core.SaveKind`.
//! - `hardware`: decimal or `0x` hexadecimal mGBA hardware bitmask. RTC (1),
//!   RUMBLE (2), LIGHT_SENSOR (4), GYRO (8), TILT (16) and EREADER (128) are
//!   applied. GB_PLAYER (32), GB_PLAYER_DETECTION (64) and undefined bits are
//!   rejected with `error.UnsupportedHardware`, never approximated.
//!   `HW_NO_OVERRIDE` (0x8000) suppresses hardware replacement entirely.
//! - `idleLoop`: hexadecimal address. Miyu has no idle-loop skipping, so the
//!   value is validated, never applied, and reported through
//!   `ApplyResult.idle_loop_ignored` instead of being silently dropped.
//!
//! `Config.parse` owns its small override table and does not borrow the input
//! text. `applyGba` sets a save type before the first step (and before
//! `loadSave` sizes the battery image), so call it right after construction.
const std = @import("std");
const Core = @import("../core.zig").Core;
const overrides = @import("../gba/overrides.zig");
const EReader = @import("../gba/ereader.zig").EReader;

/// Selected GBA cartridge hardware, using same bit meanings as
/// `gba/overrides.zig`: `rtc`, `rumble`, `solar` (light sensor), `gyro`,
/// `tilt` and `ereader`.
pub const Hardware = overrides.Hardware;

/// Parsed override table. Obtain with `Config.parse` and release with `deinit`.
pub const Config = struct {
    allocator: std.mem.Allocator,
    overrides: []Override,

    /// Result of `applyGba`: what configuration selected for running cartridge.
    /// All fields are defaults when no override matched.
    pub const ApplyResult = struct {
        /// True when section for ROM's game code supplied at least one recognized directive.
        matched: bool = false,
        /// `savetype` from matched section; null when key absent or AUTODETECT not written.
        /// Absent key leaves detected save kind alone (including eReader default).
        save_kind: ?Core.SaveKind = null,
        /// Hardware replacement from matched section; null when `hardware` key absent or
        /// carried `HW_NO_OVERRIDE` (0x8000), leaving core's existing flags untouched.
        /// `hardware = 0` is present and non-null, clearing every hardware flag.
        hardware_override: ?overrides.Hardware = null,
        /// True when matched section contained an `idleLoop`. Miyu has no idle-loop skip,
        /// so value is deliberately not applied.
        idle_loop_ignored: bool = false,
    };

    /// Alias so callers can spell save type as `Config.SaveKind`.
    pub const SaveKind = Core.SaveKind;
    /// Alias so callers can spell hardware mask as `Config.Hardware`.
    pub const Hardware = overrides.Hardware;

    /// Parses `text` into owned override table. `text` borrowed only for duration
    /// of call and may be freed afterwards.
    ///
    /// Errors: `error.InvalidConfigEncoding` for non-UTF-8 input (leading UTF-8 BOM
    /// accepted), `error.InvalidConfigLine` for structurally malformed line,
    /// `error.InvalidConfigValue` for recognized key with malformed value, and
    /// `error.UnsupportedHardware` for hardware bits Miyu cannot represent. Nothing
    /// leaked on error.
    pub noinline fn parse(allocator: std.mem.Allocator, text: []const u8) !Config {
        if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidConfigEncoding;
        const body = if (std.mem.startsWith(u8, text, "\xef\xbb\xbf")) text[3..] else text;
        var list: std.ArrayList(Override) = .empty;
        errdefer list.deinit(allocator);
        // Index of current override record, or null when current section is unknown
        // or has not yet supplied a recognized key.
        var current: ?usize = null;
        // Game code of current `[override.XXXX]` section, if any.
        var current_code: ?[4]u8 = null;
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
                const prefix = "override.";
                if (name.len == prefix.len + 4 and std.ascii.eqlIgnoreCase(name[0..prefix.len], prefix)) {
                    const code: [4]u8 = name[prefix.len..][0..4].*;
                    current_code = code;
                    // Repeated section continues existing record so keys it omits keep
                    // values from earlier sections.
                    for (list.items, 0..) |item, i| {
                        if (std.ascii.eqlIgnoreCase(&item.code, &code)) {
                            current = i;
                            break;
                        }
                    }
                }
                continue;
            }
            const eq = std.mem.indexOfScalar(u8, line, '=') orelse return error.InvalidConfigLine;
            const key = std.mem.trim(u8, line[0..eq], " \t");
            if (key.len == 0) return error.InvalidConfigLine;
            const value = std.mem.trim(u8, line[eq + 1 ..], " \t");
            const code = current_code orelse continue;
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
            // Any other key in override section, and every key in unknown section,
            // is tolerated and ignored.
        }
        return .{ .allocator = allocator, .overrides = try list.toOwnedSlice(allocator) };
    }

    /// Releases owned override table. Safe to call more than once.
    pub fn deinit(self: *Config) void {
        if (self.overrides.len != 0) self.allocator.free(self.overrides);
        self.overrides = &.{};
    }

    /// Applies this config's override for cartridge's game code to a GBA core
    /// before its first step. See free `applyGba` for full contract.
    pub fn applyGba(self: *const Config, core: *Core) !@This().ApplyResult {
        return applyGbaInner(self, core);
    }
};

/// Result of applying a `Config` to a core; also reachable as
/// `Config.ApplyResult`.
pub const ApplyResult = Config.ApplyResult;

/// Applies override for GBA cartridge's game code, read from
/// `core.gba.bus.rom[0xAC..0xB0]`.
///
/// Non-GBA cores, ROMs too short for game code and codes without an override
/// section are left completely untouched (`matched == false`). For a match,
/// explicit `savetype` is set first through `Core.setSaveKind`, so it must be
/// applied before first step; late call returns `error.InvalidSaveOverride`
/// without changing hardware. Present `hardware` key replaces every cartridge
/// hardware flag (`rtc.enabled`, `gpio.solar`, `gpio.gyro`, `gpio.tilt`,
/// `gpio.rumble` and `reader`) with exactly selected supported bits. EREADER
/// creates fresh reader and calibrates save; without explicit `savetype` that
/// also selects eReader default of 128 KiB flash. `hardware = 0` clears all
/// flags, `hardware = 0x8000` is no replacement at all, absent key leaves
/// existing flags untouched. `idleLoop` is never applied.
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
        .idle_loop_ignored = entry.idle_loop != null,
    };
    // Set save type first: Core.setSaveKind rejects late calls, and we want
    // hardware untouched when it does.
    if (entry.save_kind) |kind| try core.setSaveKind(kind);
    if (entry.hardware) |hw| {
        bus.rtc.enabled = hw.rtc;
        bus.gpio.solar = hw.solar;
        bus.gpio.gyro = hw.gyro;
        bus.gpio.tilt = hw.tilt;
        bus.gpio.rumble = hw.rumble;
        if (hw.ereader) {
            bus.reader = .{};
            // gba.zig selects 128 KiB flash for eReader carts unless user
            // explicitly chose another save type.
            if (entry.save_kind == null) bus.save.kind = .flash128;
            EReader.calibrate(bus.save.bytes());
        } else {
            // Hardware replacement without EREADER must not leave previously
            // detected reader active.
            bus.reader = null;
        }
    }
    return result;
}

noinline fn findOverride(config: *const Config, code: []const u8) ?*const Override {
    for (config.overrides) |*entry| {
        if (std.ascii.eqlIgnoreCase(&entry.code, code)) return entry;
    }
    return null;
}

// One merged `[override.XXXX]` record. Only sections that supplied at least
// one recognized directive create a record; unknown-only sections do not
// count as a match.
const Override = struct {
    code: [4]u8,
    save_kind: ?Core.SaveKind = null,
    hardware: ?Hardware = null,
    idle_loop: ?u32 = null,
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

// mGBA hardware mask bits.
const hw_rtc: u32 = 1;
const hw_rumble: u32 = 2;
const hw_light_sensor: u32 = 4;
const hw_gyro: u32 = 8;
const hw_tilt: u32 = 16;
const hw_gb_player: u32 = 32;
const hw_gb_player_detection: u32 = 64;
const hw_ereader: u32 = 128;
const hw_no_override: u32 = 0x8000;
const hw_supported: u32 = hw_rtc | hw_rumble | hw_light_sensor | hw_gyro | hw_tilt | hw_ereader;
const hw_unsupported: u32 = hw_gb_player | hw_gb_player_detection;
const hw_known: u32 = hw_supported | hw_unsupported | hw_no_override;

// Returns null for `HW_NO_OVERRIDE`: no hardware replacement at all. An empty
// `Hardware` is `hardware = 0`, which clears every flag.
noinline fn parseHardware(value: []const u8) !?Hardware {
    const raw = try parseU32(value);
    if (raw & ~hw_known != 0) return error.UnsupportedHardware;
    if (raw & hw_unsupported != 0) return error.UnsupportedHardware;
    if (raw & hw_no_override != 0) return null;
    return Hardware{
        .rtc = raw & hw_rtc != 0,
        .solar = raw & hw_light_sensor != 0,
        .gyro = raw & hw_gyro != 0,
        .tilt = raw & hw_tilt != 0,
        .rumble = raw & hw_rumble != 0,
        .ereader = raw & hw_ereader != 0,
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

// mGBA parses `idleLoop` as base 16 with an optional `0x` prefix. Miyu only
// validates it (and reports it as ignored); it is never applied.
noinline fn parseIdleLoop(value: []const u8) !u32 {
    if (value.len == 0) return error.InvalidConfigValue;
    var digits = value;
    if (digits.len >= 2 and digits[0] == '0' and (digits[1] == 'x' or digits[1] == 'X')) digits = digits[2..];
    if (digits.len == 0) return error.InvalidConfigValue;
    for (digits) |ch| if (!std.ascii.isHex(ch)) return error.InvalidConfigValue;
    return std.fmt.parseInt(u32, digits, 16) catch error.InvalidConfigValue;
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
}

fn makeRom(code: []const u8) [0xb0]u8 {
    var rom: [0xb0]u8 = @splat(0);
    @memcpy(rom[0xac..0xb0], code);
    return rom;
}

noinline fn newGba(allocator: std.mem.Allocator, rom: []const u8) !*Core {
    const core = try allocator.create(Core);
    errdefer allocator.destroy(core);
    // Initialize in place: a Core temporary would be nearly a megabyte of
    // test stack, which overflows the test runner's stack.
    core.* = undefined;
    try core.initInto(.gba, rom, null);
    return core;
}

test "savetype maps every mGBA name case-insensitively and last value wins" {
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

test "hardware masks map to RTC, rumble, light sensor, gyro, tilt and eReader" {
    const a = testing.allocator;
    const cases = [_]struct { value: []const u8, hardware: Hardware }{
        .{ .value = "0", .hardware = .{} },
        .{ .value = "0x0", .hardware = .{} },
        .{ .value = "1", .hardware = .{ .rtc = true } },
        .{ .value = "2", .hardware = .{ .rumble = true } },
        .{ .value = "4", .hardware = .{ .solar = true } },
        .{ .value = "8", .hardware = .{ .gyro = true } },
        .{ .value = "16", .hardware = .{ .tilt = true } },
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

test "hardware rejects GB Player, detection and undefined bits; 0x8000 is no override" {
    const a = testing.allocator;
    for ([_][]const u8{ "32", "0x20", "64", "0x40", "33", "0xc0", "0x8020", "0x8040", "256", "0x100", "0x4000", "65536" }) |value| {
        var buffer: [96]u8 = undefined;
        const text = try std.fmt.bufPrint(&buffer, "[override.BPRE]\nhardware = {s}\n", .{value});
        try testing.expectError(error.UnsupportedHardware, Config.parse(a, text));
    }
    for ([_][]const u8{ "0x8000", "32768", "0X8000", "0x8001" }) |value| {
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
    try testing.expect(!result.idle_loop_ignored);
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
    try testing.expect(!result.idle_loop_ignored);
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
        "\xef\xbb\xbf# mGBA-style config\r\n" ++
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
    try testing.expect(!result.idle_loop_ignored);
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
        "[unknown]\nbareword\n",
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

test "idleLoop is parsed, never applied, and reported as ignored" {
    const a = testing.allocator;
    var rom = makeRom("BPRE");
    const core = try newGba(a, &rom);
    defer a.destroy(core);
    for ([_][]const u8{ "0x80008C6", "80008C6", "0X080008C6", "0x0", "0" }) |value| {
        var buffer: [128]u8 = undefined;
        const text = try std.fmt.bufPrint(&buffer, "[override.BPRE]\nidleLoop = {s}\n", .{value});
        var config = try Config.parse(a, text);
        defer config.deinit();
        const result = try config.applyGba(core);
        try testing.expect(result.matched);
        try testing.expect(result.idle_loop_ignored);
        try testing.expect(result.save_kind == null);
        try testing.expect(result.hardware_override == null);
        // Nothing else changes: save kind and hardware stay as detected.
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
    try testing.expect(!other_result.idle_loop_ignored);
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
