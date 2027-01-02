// SPDX-License-Identifier: MPL-2.0
//! Marker-only save/RTC detection misses titles with stripped or renamed
//! libraries; these game-code entries select the save device and the cartridge
//! hardware before generic detection runs. The table is read-only, so a lookup
//! costs one short scan at construction.
const std = @import("std");

/// Cartridge hardware selected for a title.
pub const Hardware = packed struct(u8) {
    rtc: bool = false,
    solar: bool = false,
    gyro: bool = false,
    tilt: bool = false,
    rumble: bool = false,
    ereader: bool = false,
    gb_player: bool = false,
    gb_player_detection: bool = false,
};

/// Save device selected by an override; `auto` keeps marker-based detection.
pub const Save = enum { auto, none, sram, flash64, flash128, eeprom8k };

/// One game-code entry. `code` is the four-byte title code at ROM offset 0xAC.
pub const Entry = struct {
    code: [4]u8,
    save: Save = .auto,
    hardware: Hardware = .{},
    /// Known idle-loop address for the default "Remove Known" idle policy;
    /// data carried over from mGBA `src/gba/overrides.c` (MPL-2.0).
    idle_loop: ?u32 = null,
};

/// Sorted by game code so lookup stops early. Entries with no save or hardware
/// override are omitted; `none` save is explicit for boards without a battery.
pub const entries = [_]Entry{
    .{ .code = .{ '2', 'G', 'B', 'P' }, .save = .sram, .hardware = .{ .rumble = true } },
    .{ .code = .{ 'A', '2', 'Y', 'E' }, .save = .none },
    .{ .code = .{ 'A', '3', 'A', 'E' }, .save = .eeprom8k },
    .{ .code = .{ 'A', '3', 'A', 'E' }, .save = .eeprom8k, .idle_loop = 0x8002b9c },
    .{ .code = .{ 'A', '3', 'A', 'J' }, .save = .eeprom8k, .idle_loop = 0x8002b9c },
    .{ .code = .{ 'A', '3', 'A', 'P' }, .save = .eeprom8k, .idle_loop = 0x8002b9c },
    .{ .code = .{ 'A', 'A', '2', 'E' }, .save = .eeprom8k, .idle_loop = 0x800052e },
    .{ .code = .{ 'A', 'A', '2', 'J' }, .save = .eeprom8k, .idle_loop = 0x800052e },
    .{ .code = .{ 'A', 'A', '2', 'P' }, .save = .auto, .idle_loop = 0x800052e },
    .{ .code = .{ 'A', 'C', '8', 'E' }, .save = .eeprom8k },
    .{ .code = .{ 'A', 'C', '8', 'J' }, .save = .eeprom8k },
    .{ .code = .{ 'A', 'C', '8', 'P' }, .save = .eeprom8k },
    .{ .code = .{ 'A', 'F', 'X', 'E' }, .save = .flash64, .idle_loop = 0x8000428 },
    .{ .code = .{ 'A', 'G', 'F', 'E' }, .save = .flash64, .idle_loop = 0x801353a },
    .{ .code = .{ 'A', 'I', '2', 'E' }, .save = .none },
    .{ .code = .{ 'A', 'I', '2', 'P' }, .save = .none },
    .{ .code = .{ 'A', 'L', 'F', 'E' }, .save = .eeprom8k },
    .{ .code = .{ 'A', 'L', 'F', 'J' }, .save = .eeprom8k },
    .{ .code = .{ 'A', 'L', 'F', 'P' }, .save = .eeprom8k },
    .{ .code = .{ 'A', 'L', 'G', 'P' }, .save = .eeprom8k },
    .{ .code = .{ 'A', 'L', 'U', 'E' }, .save = .eeprom8k },
    .{ .code = .{ 'A', 'L', 'U', 'P' }, .save = .eeprom8k },
    .{ .code = .{ 'A', 'R', '8', 'E' }, .save = .eeprom8k },
    .{ .code = .{ 'A', 'R', 'E', 'E' }, .save = .sram, .idle_loop = 0x800032e },
    .{ .code = .{ 'A', 'R', 'O', 'P' }, .save = .eeprom8k },
    .{ .code = .{ 'A', 'S', 'L', 'E' }, .save = .none },
    .{ .code = .{ 'A', 'S', 'L', 'F' }, .save = .none },
    .{ .code = .{ 'A', 'W', '2', 'E' }, .save = .flash64, .idle_loop = 0x8036e08 },
    .{ .code = .{ 'A', 'W', '2', 'P' }, .save = .flash64, .idle_loop = 0x803719c },
    .{ .code = .{ 'A', 'W', 'R', 'E' }, .save = .flash64, .idle_loop = 0x8038810 },
    .{ .code = .{ 'A', 'W', 'R', 'P' }, .save = .flash64, .idle_loop = 0x8038810 },
    .{ .code = .{ 'A', 'X', '4', 'E' }, .save = .flash128, .idle_loop = 0x800072a },
    .{ .code = .{ 'A', 'X', '4', 'J' }, .save = .flash128, .idle_loop = 0x800072a },
    .{ .code = .{ 'A', 'X', '4', 'P' }, .save = .flash128, .idle_loop = 0x800072a },
    .{ .code = .{ 'A', 'X', 'P', 'D' }, .save = .flash128, .hardware = .{ .rtc = true } },
    .{ .code = .{ 'A', 'X', 'P', 'E' }, .save = .flash128, .hardware = .{ .rtc = true } },
    .{ .code = .{ 'A', 'X', 'P', 'F' }, .save = .flash128, .hardware = .{ .rtc = true } },
    .{ .code = .{ 'A', 'X', 'P', 'I' }, .save = .flash128, .hardware = .{ .rtc = true } },
    .{ .code = .{ 'A', 'X', 'P', 'J' }, .save = .flash128, .hardware = .{ .rtc = true } },
    .{ .code = .{ 'A', 'X', 'P', 'P' }, .save = .flash128, .hardware = .{ .rtc = true } },
    .{ .code = .{ 'A', 'X', 'P', 'S' }, .save = .flash128, .hardware = .{ .rtc = true } },
    .{ .code = .{ 'A', 'X', 'V', 'D' }, .save = .flash128, .hardware = .{ .rtc = true } },
    .{ .code = .{ 'A', 'X', 'V', 'E' }, .save = .flash128, .hardware = .{ .rtc = true } },
    .{ .code = .{ 'A', 'X', 'V', 'F' }, .save = .flash128, .hardware = .{ .rtc = true } },
    .{ .code = .{ 'A', 'X', 'V', 'I' }, .save = .flash128, .hardware = .{ .rtc = true } },
    .{ .code = .{ 'A', 'X', 'V', 'J' }, .save = .flash128, .hardware = .{ .rtc = true } },
    .{ .code = .{ 'A', 'X', 'V', 'P' }, .save = .flash128, .hardware = .{ .rtc = true } },
    .{ .code = .{ 'A', 'X', 'V', 'S' }, .save = .flash128, .hardware = .{ .rtc = true } },
    .{ .code = .{ 'A', 'Z', 'C', 'E' }, .save = .sram, .idle_loop = 0x80004e8 },
    .{ .code = .{ 'B', '2', '4', 'E' }, .save = .flash128 },
    .{ .code = .{ 'B', '2', '4', 'P' }, .save = .flash128 },
    .{ .code = .{ 'B', 'D', 'B', 'E' }, .save = .eeprom8k },
    .{ .code = .{ 'B', 'D', 'B', 'P' }, .save = .eeprom8k },
    .{ .code = .{ 'B', 'D', 'K', 'J' }, .save = .eeprom8k },
    .{ .code = .{ 'B', 'F', 'T', 'J' }, .save = .flash128 },
    .{ .code = .{ 'B', 'G', 'W', 'J' }, .save = .flash128 },
    .{ .code = .{ 'B', 'K', 'A', 'J' }, .save = .flash128, .hardware = .{ .rtc = true } },
    .{ .code = .{ 'B', 'L', 'J', 'J' }, .save = .flash64, .hardware = .{ .rtc = true } },
    .{ .code = .{ 'B', 'L', 'J', 'K' }, .save = .flash64, .hardware = .{ .rtc = true } },
    .{ .code = .{ 'B', 'L', 'V', 'J' }, .save = .flash64, .hardware = .{ .rtc = true } },
    .{ .code = .{ 'B', 'P', 'E', 'D' }, .save = .flash128, .hardware = .{ .rtc = true }, .idle_loop = 0x80008c6 },
    .{ .code = .{ 'B', 'P', 'E', 'E' }, .save = .flash128, .hardware = .{ .rtc = true }, .idle_loop = 0x80008c6 },
    .{ .code = .{ 'B', 'P', 'E', 'F' }, .save = .flash128, .hardware = .{ .rtc = true }, .idle_loop = 0x80008c6 },
    .{ .code = .{ 'B', 'P', 'E', 'I' }, .save = .flash128, .hardware = .{ .rtc = true }, .idle_loop = 0x80008c6 },
    .{ .code = .{ 'B', 'P', 'E', 'J' }, .save = .flash128, .hardware = .{ .rtc = true }, .idle_loop = 0x80008c6 },
    .{ .code = .{ 'B', 'P', 'E', 'P' }, .save = .flash128, .hardware = .{ .rtc = true }, .idle_loop = 0x80008c6 },
    .{ .code = .{ 'B', 'P', 'E', 'S' }, .save = .flash128, .hardware = .{ .rtc = true }, .idle_loop = 0x80008c6 },
    .{ .code = .{ 'B', 'P', 'G', 'D' }, .save = .flash128 },
    .{ .code = .{ 'B', 'P', 'G', 'E' }, .save = .flash128 },
    .{ .code = .{ 'B', 'P', 'G', 'F' }, .save = .flash128 },
    .{ .code = .{ 'B', 'P', 'G', 'I' }, .save = .flash128 },
    .{ .code = .{ 'B', 'P', 'G', 'J' }, .save = .flash128 },
    .{ .code = .{ 'B', 'P', 'G', 'P' }, .save = .flash128 },
    .{ .code = .{ 'B', 'P', 'G', 'S' }, .save = .flash128 },
    .{ .code = .{ 'B', 'P', 'R', 'D' }, .save = .flash128 },
    .{ .code = .{ 'B', 'P', 'R', 'E' }, .save = .flash128 },
    .{ .code = .{ 'B', 'P', 'R', 'F' }, .save = .flash128 },
    .{ .code = .{ 'B', 'P', 'R', 'I' }, .save = .flash128 },
    .{ .code = .{ 'B', 'P', 'R', 'J' }, .save = .flash128 },
    .{ .code = .{ 'B', 'P', 'R', 'P' }, .save = .flash128 },
    .{ .code = .{ 'B', 'P', 'R', 'S' }, .save = .flash128 },
    .{ .code = .{ 'B', 'R', '4', 'J' }, .save = .flash64, .hardware = .{ .rtc = true } },
    .{ .code = .{ 'B', 'S', 'M', 'E' }, .save = .eeprom8k, .idle_loop = 0x8000290 },
    .{ .code = .{ 'B', 'U', 'H', 'J' }, .save = .eeprom8k },
    .{ .code = .{ 'K', 'H', 'P', 'J' }, .save = .eeprom8k, .hardware = .{ .tilt = true } },
    .{ .code = .{ 'K', 'Y', 'G', 'E' }, .save = .eeprom8k, .hardware = .{ .tilt = true } },
    .{ .code = .{ 'K', 'Y', 'G', 'J' }, .save = .eeprom8k, .hardware = .{ .tilt = true } },
    .{ .code = .{ 'K', 'Y', 'G', 'P' }, .save = .eeprom8k, .hardware = .{ .tilt = true } },
    .{ .code = .{ 'P', 'E', 'A', 'J' }, .save = .flash128, .hardware = .{ .ereader = true } },
    .{ .code = .{ 'P', 'S', 'A', 'E' }, .save = .flash128, .hardware = .{ .ereader = true } },
    .{ .code = .{ 'P', 'S', 'A', 'J' }, .save = .flash128, .hardware = .{ .ereader = true } },
    .{ .code = .{ 'R', 'Z', 'W', 'E' }, .save = .sram, .hardware = .{ .gyro = true, .rumble = true } },
    .{ .code = .{ 'R', 'Z', 'W', 'J' }, .save = .sram, .hardware = .{ .gyro = true, .rumble = true } },
    .{ .code = .{ 'R', 'Z', 'W', 'P' }, .save = .sram, .hardware = .{ .gyro = true, .rumble = true } },
    .{ .code = .{ 'T', 'C', 'H', 'K' }, .save = .eeprom8k },
    .{ .code = .{ 'U', '3', '2', 'E' }, .save = .eeprom8k, .hardware = .{ .rtc = true, .solar = true } },
    .{ .code = .{ 'U', '3', '2', 'J' }, .save = .eeprom8k, .hardware = .{ .rtc = true, .solar = true } },
    .{ .code = .{ 'U', '3', '2', 'P' }, .save = .eeprom8k, .hardware = .{ .rtc = true, .solar = true } },
    .{ .code = .{ 'U', '3', '3', 'J' }, .save = .eeprom8k, .hardware = .{ .rtc = true, .solar = true } },
    .{ .code = .{ 'U', '3', 'I', 'E' }, .save = .eeprom8k, .hardware = .{ .rtc = true, .solar = true } },
    .{ .code = .{ 'U', '3', 'I', 'J' }, .save = .eeprom8k, .hardware = .{ .rtc = true, .solar = true } },
    .{ .code = .{ 'U', '3', 'I', 'P' }, .save = .eeprom8k, .hardware = .{ .rtc = true, .solar = true } },
    .{ .code = .{ 'V', '4', '9', 'E' }, .save = .sram, .hardware = .{ .rumble = true } },
    .{ .code = .{ 'V', '4', '9', 'J' }, .save = .sram, .hardware = .{ .rumble = true } },
    .{ .code = .{ 'V', '4', '9', 'P' }, .save = .sram, .hardware = .{ .rumble = true } },
};

/// Returns the override for `rom`, if its game code is known. Borrowed image;
/// lookup ignores ROM sizes too small to contain a header.
pub fn find(rom: []const u8) ?*const Entry {
    if (rom.len < 0xb0) return null;
    const code = rom[0xac..0xb0];
    for (&entries) |*entry| {
        const order = std.mem.order(u8, &entry.code, code);
        if (order == .eq) return entry;
        if (order == .gt) break;
    }
    return null;
}

// Known retail Pokémon Gen III CRCs. Hacks that keep a stock title or the
// Ruby game code but change the ROM fall through to the hack heuristic below.
const pokemon_crcs = [_]u32{
    0x4881f3f8, 0x8c4d3108, 0x1f1c08fb, 0x34c9df89, 0xa3fdccb1, 0xa0aec80a,
    0x1a81eedf, 0x3b2056e9, 0x5dc668f6, 0x73a72167, 0x84ee4776, 0x9f08064e,
    0xbb640df7, 0xdd88761c, 0x61641576, 0xaeac73e6, 0xf0815ee7,
};

/// True for Pokémon Gen III ROM hacks recognized by stock FireRed/Emerald title
/// or Ruby's ``AXVE`` code. These hacks keep the stock save library yet write
/// past 64 KiB, so Miyu picks 128 KiB Flash + RTC even with no static-table CRC.
pub fn isPokemonHack(rom: []const u8) bool {
    if (rom.len < 0x11c) return false;
    const stock_title = std.mem.eql(u8, rom[0x108..0x11c], "pokemon red version\x00") or
        (rom.len >= 0x120 and std.mem.eql(u8, rom[0x108..0x120], "pokemon emerald version\x00"));
    const ruby_code = std.mem.eql(u8, rom[0xac..0xb0], "AXVE");
    if (!stock_title and !ruby_code) return false;
    const crc = std.hash.Crc32.hash(rom);
    for (pokemon_crcs) |known| if (crc == known) return false;
    return true;
}

test "override table selects known save and hardware combinations" {
    var rom: [0xd0]u8 = @splat(0);
    @memcpy(rom[0xac..0xb0], "AXVE");
    const ruby = find(&rom).?;
    try std.testing.expectEqual(Save.flash128, ruby.save);
    try std.testing.expect(ruby.hardware.rtc);
    @memcpy(rom[0xac..0xb0], "BPRE");
    const fire = find(&rom).?;
    try std.testing.expectEqual(Save.flash128, fire.save);
    try std.testing.expect(!fire.hardware.rtc);
    @memcpy(rom[0xac..0xb0], "U3IE");
    const boktai = find(&rom).?;
    try std.testing.expect(boktai.hardware.rtc and boktai.hardware.solar);
    try std.testing.expectEqual(Save.eeprom8k, boktai.save);
    @memcpy(rom[0xac..0xb0], "RZWE");
    const twisted = find(&rom).?;
    try std.testing.expect(twisted.hardware.gyro and twisted.hardware.rumble);
    // Known idle-loop addresses travel with the game-code entry.
    @memcpy(rom[0xac..0xb0], "BPEE");
    try std.testing.expectEqual(@as(?u32, 0x80008c6), find(&rom).?.idle_loop);
    @memcpy(rom[0xac..0xb0], "AA2P");
    try std.testing.expectEqual(@as(?u32, 0x800052e), find(&rom).?.idle_loop);
    @memcpy(rom[0xac..0xb0], "BPRE");
    try std.testing.expectEqual(@as(?u32, null), find(&rom).?.idle_loop);
    @memcpy(rom[0xac..0xb0], "ZZZZ");
    try std.testing.expect(find(&rom) == null);
}

test "stock Pokémon title or AXVE code marks unknown ROM hashes as hacks" {
    var rom: [0x200]u8 = @splat(0);
    try std.testing.expect(!isPokemonHack(&rom));
    @memcpy(rom[0x108..0x11c], "pokemon red version\x00");
    try std.testing.expect(isPokemonHack(&rom));
    @memset(rom[0x108..0x11c], 0);
    @memcpy(rom[0xac..0xb0], "AXVE");
    try std.testing.expect(isPokemonHack(&rom));
}
