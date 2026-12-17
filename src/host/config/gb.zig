// SPDX-License-Identifier: MPL-2.0
//! Game Boy per-title overrides read from `[gb.override.XXXXXXXX]` INI sections.
//!
//! `XXXXXXXX` is the CRC32 of the 80-byte cartridge header (ROM 0x100..0x150)
//! written as eight hex digits in either case. A record is created only for
//! sections that supply at least one recognized directive, and a repeated
//! section merges into the earlier record so keys it omits keep their values.
//! Unknown keys are ignored; unknown-only sections never match a ROM.
//!
//! Recognized keys:
//! - `model`: `auto`, `dmg`/`gb`, `cgb`/`gbc`, `sgb`, `sgb2`, `mgb`, `agb`,
//!   `scgb`, `dmg0`, `cgb0` or `cgbe` (case-insensitive). `.auto` keeps
//!   automatic selection. `hgb` reports `error.UnsupportedModel` because Miyu
//!   does not model that revision; any other value fails with
//!   `error.InvalidConfigValue`. The model is informational: callers apply it
//!   before construction and it never overrides an explicit CLI model.
//! - `pal[0]`..`pal[11]`: decimal or `0x` hexadecimal 24-bit RGB (0xRRGGBB).
//!   The color is packed to 15-bit BGR555 as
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
//!   0x240 sintax. Malformed numbers fail with `error.InvalidConfigValue`;
//!   well-formed numbers outside that table fail with `error.UnsupportedMbc`.
//!   The mapped value is reported in `GbApplyResult.mbc` but applied by the
//!   caller before construction: resolve it with `gbMbcOverride` and pass it to
//!   `Core.initWithMbc`, `Core.initIntoWithMbc` or `Core.bootIntoWithMbc`.
//!   An explicit CLI mapper wins over `mbc`, and `mbc` wins over header/board
//!   detection. `apply` never changes the running mapper and a mismatch is not
//!   an error.
//!
//! `apply` only applies palette data; model and MBC are resolved by the caller
//! before/at construction (`modelOverride`, `mbcOverride`). The `pal[i]`
//! expansions happen in file order at parse time, so later keys win.
const std = @import("std");
const Core = @import("../../core.zig").Core;
const GbMbc = @import("../../core.zig").GbMbc;
const gbMbcFromValue = @import("../../core.zig").gbMbcFromValue;
const Model = @import("../../core.zig").Model;
const DmgColors = @import("../../core.zig").DmgColors;
const default_dmg_colors = @import("../../gb/video.zig").default_dmg_colors;
const ini = @import("ini.zig");

/// Cartridge header bytes covered by the per-title CRC32 (ROM 0x100..0x150).
const header_offset = 0x100;
const header_end = 0x150;
/// Section prefix followed by eight hex digits of the header CRC32.
const section_prefix = "gb.override.";

/// One merged `[gb.override.XXXXXXXX]` record. `header_crc` is the CRC32 of
/// the 80-byte cartridge header (ROM 0x100..0x150).
pub const GbOverride = struct {
    header_crc: u32,
    model: ?Model = null,
    /// 12-color palette starting from the default DMG colors. Each `pal[i]`
    /// write expands immediately, so a later key overwrites its own slot and
    /// any earlier key's expansion into it.
    colors: DmgColors = default_dmg_colors,
    has_palette: bool = false,
    mbc: ?GbMbc = null,
};

/// Result of applying a GB override to a core. All fields stay at their
/// defaults when no override matched.
pub const GbApplyResult = struct {
    /// True when the ROM's header-CRC section supplied at least one recognized
    /// directive (`model`, any `pal[i]`, or `mbc`).
    matched: bool = false,
    /// `model` from the matched section (may be `.auto`). Informational only:
    /// callers resolve it before construction; a mismatch with the running
    /// core is not an error (an explicit CLI model wins).
    model: ?Model = null,
    /// True when the matched section had at least one `pal[i]`, applied via
    /// `Core.setDmgColors`.
    palette_applied: bool = false,
    /// `mbc` declared by the matched section, mapped to `GbMbc`; null when the
    /// key is absent. Informational only: callers resolve it before
    /// construction with `gbMbcOverride` and pass it to the Core MBC entry
    /// points. `apply` never changes the mapper, and a mismatch with the
    /// running core is not an error.
    mbc: ?GbMbc = null,
};

/// Accumulates `[gb.override.XXXXXXXX]` sections into merged records. The INI
/// owner calls `beginSection` for each header and `applyKey` for each
/// assignment in that section, then takes ownership through `toOwnedSlice`.
/// Unknown sections and keys are ignored.
pub const Table = struct {
    allocator: std.mem.Allocator,
    records: std.ArrayList(GbOverride) = .empty,
    /// Index of the record for the active section, if it already exists.
    current: ?usize = null,
    /// Header CRC of the active `[gb.override.XXXXXXXX]` section, or null elsewhere.
    current_crc: ?u32 = null,

    pub fn init(allocator: std.mem.Allocator) Table {
        return .{ .allocator = allocator };
    }

    /// Frees records still owned by the builder; safe after `toOwnedSlice`.
    pub fn deinit(self: *Table) void {
        self.records.deinit(self.allocator);
    }

    /// Starts a new section header and returns true when `name` is a valid
    /// `[gb.override.XXXXXXXX]` section (eight hex digits of either case). A
    /// repeated section resumes its earlier record.
    pub fn beginSection(self: *Table, name: []const u8) bool {
        self.current = null;
        self.current_crc = null;
        if (name.len != section_prefix.len + 8 or
            !std.ascii.eqlIgnoreCase(name[0..section_prefix.len], section_prefix)) return false;
        const digits = name[section_prefix.len..];
        if (!ini.isHexDigits(digits)) return false;
        const header_crc = std.fmt.parseInt(u32, digits, 16) catch unreachable;
        self.current_crc = header_crc;
        for (self.records.items, 0..) |record, index| {
            if (record.header_crc == header_crc) {
                self.current = index;
                break;
            }
        }
        return true;
    }

    /// Applies one assignment from the active GB section. Unknown keys are
    /// ignored; recognized keys with malformed values return their parser error.
    pub fn applyKey(self: *Table, key: []const u8, value: []const u8) !void {
        const header_crc = self.current_crc orelse return;
        if (std.ascii.eqlIgnoreCase(key, "model")) {
            const model = try parseGbModel(value);
            const record = try self.ensureRecord(header_crc);
            record.model = model;
        } else if (std.ascii.eqlIgnoreCase(key, "mbc")) {
            const mbc = try parseGbMbc(value);
            const record = try self.ensureRecord(header_crc);
            record.mbc = mbc;
        } else if (try parsePaletteKey(key)) |index| {
            const color = rgb24ToBgr555(try parseU24(value));
            const record = try self.ensureRecord(header_crc);
            setDmgSlot(&record.colors, index, color);
            record.has_palette = true;
        }
    }

    /// Releases the builder and returns the merged records as an owned slice
    /// allocated with the builder's allocator.
    pub fn toOwnedSlice(self: *Table) ![]GbOverride {
        return self.records.toOwnedSlice(self.allocator);
    }

    fn ensureRecord(self: *Table, header_crc: u32) !*GbOverride {
        if (self.current) |index| return &self.records.items[index];
        try self.records.append(self.allocator, .{ .header_crc = header_crc });
        self.current = self.records.items.len - 1;
        return &self.records.items[self.current.?];
    }
};

/// Returns the `model` override for the ROM's header CRC32, including `.auto`
/// when the key is `auto`. Null when the ROM is too short, no section matches
/// its header CRC, or the matched section has no `model` key. Never applies
/// anything; use it before construction to pick the effective model.
pub fn modelOverride(records: []const GbOverride, rom: []const u8) ?Model {
    const entry = find(records, rom) orelse return null;
    return entry.model;
}

/// Returns the `mbc` mapper override for the ROM's header CRC32, or null when
/// the ROM is too short, no section matches, or the matched section has no
/// `mbc` key. Never applies anything; resolve before construction and pass the
/// value to `Core.initWithMbc` / `initIntoWithMbc` / `bootIntoWithMbc`.
pub fn mbcOverride(records: []const GbOverride, rom: []const u8) ?GbMbc {
    const entry = find(records, rom) orelse return null;
    return entry.mbc;
}

/// Applies the override matching `core`'s header CRC32 to a Game Boy core.
/// Non-GB cores, short ROMs and unmatched CRCs return a default result and
/// leave the core untouched. On a match, `model` and `mbc` are reported but
/// never applied or checked against the running core; an explicit model or
/// mapper wins and a mismatch is not an error. A matched section with any
/// `pal[i]` replaces the core's whole 12-color palette via `Core.setDmgColors`.
pub fn apply(records: []const GbOverride, core: *Core) !GbApplyResult {
    if (core.* != .gb) return .{};
    const entry = find(records, core.gb.bus.rom) orelse return .{};
    const result: GbApplyResult = .{
        .matched = true,
        .model = entry.model,
        .palette_applied = entry.has_palette,
        .mbc = entry.mbc,
    };
    if (entry.has_palette) try core.setDmgColors(entry.colors);
    return result;
}

fn find(records: []const GbOverride, rom: []const u8) ?*const GbOverride {
    if (rom.len < header_end) return null;
    const crc = std.hash.Crc32.hash(rom[header_offset..header_end]);
    for (records) |*entry| {
        if (entry.header_crc == crc) return entry;
    }
    return null;
}

const model_names = [_]struct { name: []const u8, model: Model }{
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

/// Recognized model names without a modeled revision: `hgb` reports
/// `error.UnsupportedModel` instead of being approximated.
const unsupported_model_names = [_][]const u8{"HGB"};

/// Maps a `model` value name case-insensitively to the model used before
/// construction. `HGB` is the only recognized name without a modeled revision;
/// anything else fails with `error.InvalidConfigValue`.
fn parseGbModel(value: []const u8) !Model {
    for (model_names) |entry| {
        if (std.ascii.eqlIgnoreCase(value, entry.name)) return entry.model;
    }
    for (unsupported_model_names) |name| {
        if (std.ascii.eqlIgnoreCase(value, name)) return error.UnsupportedModel;
    }
    return error.InvalidConfigValue;
}

/// Parses the `mbc` key as a shared numeric mapper id (decimal or `0x` hex).
/// Malformed numbers fail with `error.InvalidConfigValue`; well-formed ids
/// outside the supported table fail with `error.UnsupportedMbc` instead of
/// being silently ignored.
fn parseGbMbc(value: []const u8) !GbMbc {
    return gbMbcFromValue(try ini.parseU32(value)) orelse error.UnsupportedMbc;
}

/// Parses a 24-bit RGB value; values above `0xFFFFFF` fail with
/// `error.InvalidConfigValue`.
fn parseU24(value: []const u8) !u32 {
    const rgb = try ini.parseU32(value);
    if (rgb > 0xffffff) return error.InvalidConfigValue;
    return rgb;
}

/// Packs 24-bit `0xRRGGBB` into BGR555 with red in bits 0..4, green in 5..9 and
/// blue in 10..14, matching `DmgColors`.
fn rgb24ToBgr555(rgb: u32) u16 {
    return @intCast(((rgb & 0xF8) << 7) | ((rgb & 0xF800) >> 6) | ((rgb & 0xF80000) >> 19));
}

/// Writes `color` to slot `index` and mirrors BG entries into the OBJ palettes:
/// slot `i` also fills `i + 4` when `i < 8` and `i + 8` when `i < 4`.
fn setDmgSlot(colors: *DmgColors, index: usize, color: u16) void {
    colors[index] = color;
    if (index < 8) colors[index + 4] = color;
    if (index < 4) colors[index + 8] = color;
}

/// Recognizes `pal[<index>]` (any key case). Returns null for unrelated keys;
/// a malformed `pal[...]` key or an index above 11 fails with
/// `error.InvalidConfigValue`.
fn parsePaletteKey(key: []const u8) !?usize {
    if (key.len < 5 or !std.ascii.eqlIgnoreCase(key[0..4], "pal[")) return null;
    if (key[key.len - 1] != ']') return error.InvalidConfigValue;
    const digits = key[4 .. key.len - 1];
    if (digits.len == 0 or !isDecimalDigits(digits)) return error.InvalidConfigValue;
    const index = std.fmt.parseInt(usize, digits, 10) catch return error.InvalidConfigValue;
    if (index > 11) return error.InvalidConfigValue;
    return index;
}

/// True when `digits` is non-empty and consists only of ASCII decimal digits.
fn isDecimalDigits(digits: []const u8) bool {
    if (digits.len == 0) return false;
    for (digits) |ch| if (!std.ascii.isDigit(ch)) return false;
    return true;
}
