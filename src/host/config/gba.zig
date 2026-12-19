// SPDX-License-Identifier: MPL-2.0
//! GBA per-title overrides read from `[override.XXXX]` INI sections.
//!
//! `XXXX` is the four-byte game code at ROM offset 0xAC, matched
//! case-insensitively. A record is created only for sections that supply at
//! least one recognized directive, and a repeated section merges into the
//! earlier record so keys it omits keep their values. Unknown keys are
//! ignored; unknown-only sections never match a ROM.
//!
//! Recognized keys:
//! - `savetype`: SRAM, SRAM512, EEPROM, EEPROM512, FLASH512, FLASH1M, NONE or
//!   AUTODETECT, mapped to `Core.SaveKind`. An absent key leaves the detected
//!   save kind alone; AUTODETECT maps to `.auto` and defers to core detection.
//! - `hardware`: decimal or `0x` hexadecimal hardware bitmask. RTC (1),
//!   RUMBLE (2), LIGHT_SENSOR (4), GYRO (8), TILT (16), GB_PLAYER (32),
//!   GB_PLAYER_DETECTION (64) and EREADER (128) are applied. Undefined bits are
//!   rejected with `error.UnsupportedHardware`, never approximated.
//!   `HW_NO_OVERRIDE` (0x8000) suppresses hardware replacement entirely; the
//!   other bits of that mask are validated but ignored.
//! - `idleLoop`: hexadecimal address (optional `0x` prefix) applied as the GBA
//!   idle-loop override; an explicit address disables automatic loop detection
//!   (`0xFFFFFFFF` leaves automatic detection on). Reported through
//!   `GbaApplyResult.idle_loop_applied`.
//!
//! Applying `hardware` replaces all cartridge flags: `0` clears every flag,
//! EREADER creates a fresh reader, calibrates it and defaults the save kind to
//! 128 KiB flash unless `savetype` was also present, and any other replacement
//! clears a detected reader and detaches an attached Game Boy Player unless
//! its bit is set. `savetype` must be applied before the first step:
//! a late call fails with `error.InvalidSaveOverride` before any hardware is
//! touched. `hardware`-only overrides remain valid after the machine starts.
const std = @import("std");
const Core = @import("../../core.zig").Core;
const EReader = @import("../../gba/ereader/device.zig").EReader;
const ini = @import("ini.zig");

/// Cartridge hardware mask selected by a `hardware` key; fields and bit layout
/// match `gba/overrides.zig`.
pub const Hardware = @import("../../gba/overrides.zig").Hardware;

/// Game code offset in the GBA ROM header; the four bytes live at 0xAC..0xB0.
const game_code_offset = 0xac;
const game_code_len = 4;
/// Section prefix followed by the four-byte game code.
const section_prefix = "override.";

/// One merged `[override.XXXX]` record. `game_code` is the four-byte title
/// code at ROM offset 0xAC.
pub const GbaOverride = struct {
    game_code: [4]u8,
    save_kind: ?Core.SaveKind = null,
    hardware: ?Hardware = null,
    idle_loop: ?u32 = null,
};

/// Result of applying a GBA override to a core. All fields stay at their
/// defaults when no override matched.
pub const GbaApplyResult = struct {
    /// True when the ROM's game-code section supplied at least one recognized directive.
    matched: bool = false,
    /// `savetype` from the matched section, or null when the key is absent.
    /// `AUTODETECT` maps to `.auto`, leaving save detection to the core.
    save_kind: ?Core.SaveKind = null,
    /// Hardware replacement from the matched section; null when `hardware` is
    /// absent or `HW_NO_OVERRIDE` (0x8000), leaving existing flags untouched.
    /// `hardware = 0` is present and non-null, clearing every flag.
    hardware_override: ?Hardware = null,
    /// True when the matched section had an `idleLoop`, applied to the GBA
    /// idle-loop policy.
    idle_loop_applied: bool = false,
};

/// Accumulates `[override.XXXX]` sections into merged records. The INI owner
/// calls `beginSection` for each header and `applyKey` for each assignment in
/// that section, then takes ownership through `toOwnedSlice`. Unknown sections
/// and keys are ignored.
pub const Table = struct {
    allocator: std.mem.Allocator,
    records: std.ArrayList(GbaOverride) = .empty,
    /// Index of the record for the active section, if it already exists.
    current: ?usize = null,
    /// Game code of the active `[override.XXXX]` section, or null elsewhere.
    current_code: ?[4]u8 = null,

    pub fn init(allocator: std.mem.Allocator) Table {
        return .{ .allocator = allocator };
    }

    /// Frees records still owned by the builder; safe after `toOwnedSlice`.
    pub fn deinit(self: *Table) void {
        self.records.deinit(self.allocator);
    }

    /// Starts a new section header and returns true when `name` is a valid
    /// `[override.XXXX]` section. A repeated section resumes its earlier record.
    pub fn beginSection(self: *Table, name: []const u8) bool {
        self.current = null;
        self.current_code = null;
        if (name.len != section_prefix.len + game_code_len or
            !std.ascii.eqlIgnoreCase(name[0..section_prefix.len], section_prefix)) return false;
        const game_code: [4]u8 = name[section_prefix.len..][0..game_code_len].*;
        self.current_code = game_code;
        for (self.records.items, 0..) |record, index| {
            if (std.ascii.eqlIgnoreCase(&record.game_code, &game_code)) {
                self.current = index;
                break;
            }
        }
        return true;
    }

    /// Applies one assignment from the active GBA section. Unknown keys are
    /// ignored; recognized keys with malformed values return their parser error.
    pub fn applyKey(self: *Table, key: []const u8, value: []const u8) !void {
        const game_code = self.current_code orelse return;
        if (std.ascii.eqlIgnoreCase(key, "savetype")) {
            const save_kind = try parseSaveType(value);
            const record = try self.ensureRecord(game_code);
            record.save_kind = save_kind;
        } else if (std.ascii.eqlIgnoreCase(key, "hardware")) {
            const hardware = try parseHardware(value);
            const record = try self.ensureRecord(game_code);
            record.hardware = hardware;
        } else if (std.ascii.eqlIgnoreCase(key, "idleloop")) {
            const idle_loop = try ini.parseHexU32(value);
            const record = try self.ensureRecord(game_code);
            record.idle_loop = idle_loop;
        }
    }

    /// Releases the builder and returns the merged records as an owned slice
    /// allocated with the builder's allocator.
    pub fn toOwnedSlice(self: *Table) ![]GbaOverride {
        return self.records.toOwnedSlice(self.allocator);
    }

    fn ensureRecord(self: *Table, game_code: [4]u8) !*GbaOverride {
        if (self.current) |index| return &self.records.items[index];
        try self.records.append(self.allocator, .{ .game_code = game_code });
        self.current = self.records.items.len - 1;
        return &self.records.items[self.current.?];
    }
};

/// Applies the override matching `core`'s game code to a GBA core. Non-GBA
/// cores, ROMs too short to hold a game code and unmatched codes return a
/// default result and leave the core untouched; see the module docs for the
/// per-key behaviour.
pub fn apply(records: []const GbaOverride, core: *Core) !GbaApplyResult {
    if (core.* != .gba) return .{};
    const bus = &core.gba.bus;
    if (bus.rom.len < game_code_offset + game_code_len) return .{};
    const entry = find(records, bus.rom[game_code_offset..][0..game_code_len]) orelse return .{};
    const result: GbaApplyResult = .{
        .matched = true,
        .save_kind = entry.save_kind,
        .hardware_override = entry.hardware,
        .idle_loop_applied = entry.idle_loop != null,
    };
    // Save type first: setSaveKind rejects late calls, and a failure must leave
    // the cartridge hardware untouched.
    if (entry.save_kind) |kind| try core.setSaveKind(kind);
    if (entry.hardware) |hw| {
        bus.rtc.enabled = hw.rtc;
        bus.gpio.solar = hw.solar;
        bus.gpio.gyro = hw.gyro;
        bus.gpio.tilt = hw.tilt;
        bus.gpio.rumble = hw.rumble;
        bus.gbp_detection = hw.gb_player_detection;
        // A replacement without the GBP bit detaches an attached player, like
        // the other cartridge flags it clears (including a detected reader).
        if (hw.gb_player) try core.attachGameBoyPlayer() else core.detachGameBoyPlayer();
        if (hw.ereader) {
            bus.reader = .{};
            // Default eReader carts to 128 KiB flash unless savetype was set.
            if (entry.save_kind == null) bus.save.kind = .flash128;
            EReader.calibrate(bus.save.bytes());
        } else {
            // A non-EREADER replacement must not leave a detected reader active.
            bus.reader = null;
        }
    }
    if (entry.idle_loop) |address| bus.idle.configure(address);
    return result;
}

fn find(records: []const GbaOverride, game_code: []const u8) ?*const GbaOverride {
    for (records) |*entry| {
        if (std.ascii.eqlIgnoreCase(&entry.game_code, game_code)) return entry;
    }
    return null;
}

const save_kinds = [_]struct { name: []const u8, kind: Core.SaveKind }{
    .{ .name = "SRAM", .kind = .sram },
    .{ .name = "SRAM512", .kind = .sram64 },
    .{ .name = "EEPROM", .kind = .eeprom8k },
    .{ .name = "EEPROM512", .kind = .eeprom512 },
    .{ .name = "FLASH512", .kind = .flash64 },
    .{ .name = "FLASH1M", .kind = .flash128 },
    .{ .name = "NONE", .kind = .none },
    .{ .name = "AUTODETECT", .kind = .auto },
};

/// Maps a `savetype` value name case-insensitively; any other value fails with
/// `error.InvalidConfigValue`.
fn parseSaveType(value: []const u8) !Core.SaveKind {
    for (save_kinds) |entry| {
        if (std.ascii.eqlIgnoreCase(value, entry.name)) return entry.kind;
    }
    return error.InvalidConfigValue;
}

/// Bit layout of the `hardware` key; bit meanings match the `Hardware` fields
/// and the hardware flags documented in `gba/overrides.zig`.
const HardwareBits = struct {
    const rtc: u32 = 1 << 0;
    const rumble: u32 = 1 << 1;
    const light_sensor: u32 = 1 << 2;
    const gyro: u32 = 1 << 3;
    const tilt: u32 = 1 << 4;
    const gb_player: u32 = 1 << 5;
    const gb_player_detection: u32 = 1 << 6;
    const ereader: u32 = 1 << 7;
    /// `HW_NO_OVERRIDE`: suppress hardware replacement entirely.
    const no_override: u32 = 0x8000;
    const supported: u32 = rtc | rumble | light_sensor | gyro | tilt | gb_player | gb_player_detection | ereader;
    const known: u32 = supported | no_override;
};

/// Parses the `hardware` bitmask. Returns null for `HW_NO_OVERRIDE`, which
/// suppresses hardware replacement; `hardware = 0` yields an all-false
/// `Hardware` that clears every flag. Bits outside the documented mask fail
/// with `error.UnsupportedHardware`.
fn parseHardware(value: []const u8) !?Hardware {
    const raw = try ini.parseU32(value);
    if (raw & ~HardwareBits.known != 0) return error.UnsupportedHardware;
    if (raw & HardwareBits.no_override != 0) return null;
    return .{
        .rtc = raw & HardwareBits.rtc != 0,
        .solar = raw & HardwareBits.light_sensor != 0,
        .gyro = raw & HardwareBits.gyro != 0,
        .tilt = raw & HardwareBits.tilt != 0,
        .rumble = raw & HardwareBits.rumble != 0,
        .ereader = raw & HardwareBits.ereader != 0,
        .gb_player = raw & HardwareBits.gb_player != 0,
        .gb_player_detection = raw & HardwareBits.gb_player_detection != 0,
    };
}
