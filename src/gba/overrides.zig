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
    _reserved: u2 = 0,
};

/// Save device selected by an override; `auto` keeps marker-based detection.
pub const Save = enum { auto, none, sram, flash64, flash128, eeprom512 };

/// One game-code entry. `code` is the four-byte title code at ROM offset 0xAC.
pub const Entry = struct {
    code: [4]u8,
    save: Save = .auto,
    hardware: Hardware = .{},
};

/// Sorted by game code so lookup stops early. Entries with no save or hardware
/// override are omitted; `none` save is explicit for boards without a battery.
pub const entries = [_]Entry{
    .{ .code = .{ '2', 'G', 'B', 'P' }, .save = .sram, .hardware = .{ .rumble = true } },
    .{ .code = .{ 'A', '2', 'Y', 'E' }, .save = .none },
    .{ .code = .{ 'A', '3', 'A', 'E' }, .save = .eeprom512 },
    .{ .code = .{ 'A', '3', 'A', 'J' }, .save = .eeprom512 },
    .{ .code = .{ 'A', '3', 'A', 'P' }, .save = .eeprom512 },
    .{ .code = .{ 'A', 'A', '2', 'E' }, .save = .eeprom512 },
    .{ .code = .{ 'A', 'A', '2', 'J' }, .save = .eeprom512 },
    .{ .code = .{ 'A', 'A', '2', 'P' }, .save = .auto },
    .{ .code = .{ 'A', 'C', '8', 'E' }, .save = .eeprom512 },
    .{ .code = .{ 'A', 'C', '8', 'J' }, .save = .eeprom512 },
    .{ .code = .{ 'A', 'C', '8', 'P' }, .save = .eeprom512 },
    .{ .code = .{ 'A', 'F', 'X', 'E' }, .save = .flash64 },
    .{ .code = .{ 'A', 'G', 'F', 'E' }, .save = .flash64 },
    .{ .code = .{ 'A', 'I', '2', 'E' }, .save = .none },
    .{ .code = .{ 'A', 'I', '2', 'P' }, .save = .none },
    .{ .code = .{ 'A', 'L', 'F', 'E' }, .save = .eeprom512 },
    .{ .code = .{ 'A', 'L', 'F', 'J' }, .save = .eeprom512 },
    .{ .code = .{ 'A', 'L', 'F', 'P' }, .save = .eeprom512 },
    .{ .code = .{ 'A', 'L', 'G', 'P' }, .save = .eeprom512 },
    .{ .code = .{ 'A', 'L', 'U', 'E' }, .save = .eeprom512 },
    .{ .code = .{ 'A', 'L', 'U', 'P' }, .save = .eeprom512 },
    .{ .code = .{ 'A', 'R', '8', 'E' }, .save = .eeprom512 },
    .{ .code = .{ 'A', 'R', 'E', 'E' }, .save = .sram },
    .{ .code = .{ 'A', 'R', 'O', 'P' }, .save = .eeprom512 },
    .{ .code = .{ 'A', 'S', 'L', 'E' }, .save = .none },
    .{ .code = .{ 'A', 'S', 'L', 'F' }, .save = .none },
    .{ .code = .{ 'A', 'W', '2', 'E' }, .save = .flash64 },
    .{ .code = .{ 'A', 'W', '2', 'P' }, .save = .flash64 },
    .{ .code = .{ 'A', 'W', 'R', 'E' }, .save = .flash64 },
    .{ .code = .{ 'A', 'W', 'R', 'P' }, .save = .flash64 },
    .{ .code = .{ 'A', 'X', '4', 'E' }, .save = .flash128 },
    .{ .code = .{ 'A', 'X', '4', 'J' }, .save = .flash128 },
    .{ .code = .{ 'A', 'X', '4', 'P' }, .save = .flash128 },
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
    .{ .code = .{ 'A', 'Z', 'C', 'E' }, .save = .sram },
    .{ .code = .{ 'B', '2', '4', 'E' }, .save = .flash128 },
    .{ .code = .{ 'B', '2', '4', 'P' }, .save = .flash128 },
    .{ .code = .{ 'B', 'D', 'B', 'E' }, .save = .eeprom512 },
    .{ .code = .{ 'B', 'D', 'B', 'P' }, .save = .eeprom512 },
    .{ .code = .{ 'B', 'D', 'K', 'J' }, .save = .eeprom512 },
    .{ .code = .{ 'B', 'F', 'T', 'J' }, .save = .flash128 },
    .{ .code = .{ 'B', 'G', 'W', 'J' }, .save = .flash128 },
    .{ .code = .{ 'B', 'K', 'A', 'J' }, .save = .flash128, .hardware = .{ .rtc = true } },
    .{ .code = .{ 'B', 'L', 'J', 'J' }, .save = .flash64, .hardware = .{ .rtc = true } },
    .{ .code = .{ 'B', 'L', 'J', 'K' }, .save = .flash64, .hardware = .{ .rtc = true } },
    .{ .code = .{ 'B', 'L', 'V', 'J' }, .save = .flash64, .hardware = .{ .rtc = true } },
    .{ .code = .{ 'B', 'P', 'E', 'D' }, .save = .flash128, .hardware = .{ .rtc = true } },
    .{ .code = .{ 'B', 'P', 'E', 'E' }, .save = .flash128, .hardware = .{ .rtc = true } },
    .{ .code = .{ 'B', 'P', 'E', 'F' }, .save = .flash128, .hardware = .{ .rtc = true } },
    .{ .code = .{ 'B', 'P', 'E', 'I' }, .save = .flash128, .hardware = .{ .rtc = true } },
    .{ .code = .{ 'B', 'P', 'E', 'J' }, .save = .flash128, .hardware = .{ .rtc = true } },
    .{ .code = .{ 'B', 'P', 'E', 'P' }, .save = .flash128, .hardware = .{ .rtc = true } },
    .{ .code = .{ 'B', 'P', 'E', 'S' }, .save = .flash128, .hardware = .{ .rtc = true } },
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
    .{ .code = .{ 'B', 'S', 'M', 'E' }, .save = .eeprom512 },
    .{ .code = .{ 'B', 'U', 'H', 'J' }, .save = .eeprom512 },
    .{ .code = .{ 'K', 'H', 'P', 'J' }, .save = .eeprom512, .hardware = .{ .tilt = true } },
    .{ .code = .{ 'K', 'Y', 'G', 'E' }, .save = .eeprom512, .hardware = .{ .tilt = true } },
    .{ .code = .{ 'K', 'Y', 'G', 'J' }, .save = .eeprom512, .hardware = .{ .tilt = true } },
    .{ .code = .{ 'K', 'Y', 'G', 'P' }, .save = .eeprom512, .hardware = .{ .tilt = true } },
    .{ .code = .{ 'P', 'E', 'A', 'J' }, .save = .flash128, .hardware = .{ .ereader = true } },
    .{ .code = .{ 'P', 'S', 'A', 'E' }, .save = .flash128, .hardware = .{ .ereader = true } },
    .{ .code = .{ 'P', 'S', 'A', 'J' }, .save = .flash128, .hardware = .{ .ereader = true } },
    .{ .code = .{ 'R', 'Z', 'W', 'E' }, .save = .sram, .hardware = .{ .gyro = true, .rumble = true } },
    .{ .code = .{ 'R', 'Z', 'W', 'J' }, .save = .sram, .hardware = .{ .gyro = true, .rumble = true } },
    .{ .code = .{ 'R', 'Z', 'W', 'P' }, .save = .sram, .hardware = .{ .gyro = true, .rumble = true } },
    .{ .code = .{ 'T', 'C', 'H', 'K' }, .save = .eeprom512 },
    .{ .code = .{ 'U', '3', '2', 'E' }, .save = .eeprom512, .hardware = .{ .rtc = true, .solar = true } },
    .{ .code = .{ 'U', '3', '2', 'J' }, .save = .eeprom512, .hardware = .{ .rtc = true, .solar = true } },
    .{ .code = .{ 'U', '3', '2', 'P' }, .save = .eeprom512, .hardware = .{ .rtc = true, .solar = true } },
    .{ .code = .{ 'U', '3', '3', 'J' }, .save = .eeprom512, .hardware = .{ .rtc = true, .solar = true } },
    .{ .code = .{ 'U', '3', 'I', 'E' }, .save = .eeprom512, .hardware = .{ .rtc = true, .solar = true } },
    .{ .code = .{ 'U', '3', 'I', 'J' }, .save = .eeprom512, .hardware = .{ .rtc = true, .solar = true } },
    .{ .code = .{ 'U', '3', 'I', 'P' }, .save = .eeprom512, .hardware = .{ .rtc = true, .solar = true } },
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
    try std.testing.expectEqual(Save.eeprom512, boktai.save);
    @memcpy(rom[0xac..0xb0], "RZWE");
    const twisted = find(&rom).?;
    try std.testing.expect(twisted.hardware.gyro and twisted.hardware.rumble);
    @memcpy(rom[0xac..0xb0], "ZZZZ");
    try std.testing.expect(find(&rom) == null);
}
