// SPDX-License-Identifier: MPL-2.0
//! Machine model identity: cartridge-header detection, known boot-firmware
//! digests/checksums and the model families they validate against.
//!
//! Pure data and predicates only; no state, allocation or I/O.
const std = @import("std");

/// Machine model at construction: `auto` picks the Game Boy family from the
/// cartridge header (see `autoModelForRom`), or from known boot firmware when
/// booting with a BIOS; `gb` (DMG), `gbc` (forced CGB), `gbc_auto` (CGB only if
/// the cart header asks, else DMG compat), `sgb`/`sgb2` (DMG plus Super Game
/// Boy ICD2, the latter with SGB2 boot registers), `gba`.
pub const Model = enum { auto, gb, gbc, gbc_auto, sgb, sgb2, gba, mgb, agb, scgb, dmg0, cgb0, cgbe };

/// Known boot firmware dumps: the MD5 digest each one hashes to and the model
/// it belongs to. `.gbc` also covers the `.gbc_auto` request.
const known_firmware = [_]struct { model: Model, md5: []const u8 }{
    .{ .model = .gb, .md5 = "32fbbd84168d3482956eb3c5051637f5" },
    .{ .model = .sgb, .md5 = "d574d4f9c12f305074798f54c091a8b4" },
    .{ .model = .sgb2, .md5 = "e0430bca9925fb9882148fd2dc2418c1" },
    .{ .model = .gbc, .md5 = "dbfce9db9deaa2567f6a84fde55f9680" },
    .{ .model = .gba, .md5 = "a860e8c0b6d573d191e4ec7db1b1e4f6" },
};

fn firmwareMd5(bytes: []const u8) [32]u8 {
    var digest: [16]u8 = undefined;
    std.crypto.hash.Md5.hash(bytes, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

/// Identifies a known firmware dump by its MD5: returns `.gb`, `.sgb`, `.sgb2`,
/// `.gbc` or `.gba` for the matching known image, or null for custom/unknown
/// bytes. Only the three firmware sizes (256, 2304, 16384 bytes) can match.
/// `.gbc_auto` is never returned; a matching GBC image reports `.gbc`.
pub fn firmwareModel(bytes: []const u8) ?Model {
    if (bytes.len != 256 and bytes.len != 2304 and bytes.len != 16384) return null;
    const actual = firmwareMd5(bytes);
    for (known_firmware) |entry| {
        if (std.mem.eql(u8, &actual, entry.md5)) return entry.model;
    }
    return firmwareModelByChecksum(bytes);
}

// Reference BIOS ROM CRC32 values (DMG/SGB/CGB/AGB families and revisions).
fn firmwareModelForCrc(crc: u32) ?Model {
    return switch (crc) {
        0xc2f5cc97 => .dmg0,
        0x59c8598e => .gb,
        0xe6920754 => .mgb,
        0xec8a83b9 => .sgb,
        0x53d0dd63 => .sgb2,
        0x41884e46 => .gbc,
        0xe8ef5318 => .cgb0,
        0xe95dc95d => .cgbe,
        0xffd6b0f1, 0x570337ea => .agb,
        // Bootleg console BIOSes recognised by mGBA (DMG-compatible except
        // KongFeng GBBC, which is CGB-compatible).
        0x66cc6d94, 0x908ba8de, 0x783e69c2 => .gb,
        0x69236128 => .gbc,
        else => null,
    };
}

/// Identifies a BIOS dump by its CRC32 canonical checksum. This catches known
/// revision ROMs even when their MD5 is not in the legacy five-entry table.
pub fn firmwareModelByChecksum(bytes: []const u8) ?Model {
    if (bytes.len != 256 and bytes.len != 2304 and bytes.len != 16384) return null;
    return firmwareModelForCrc(std.hash.Crc32.hash(bytes));
}

fn firmwareFamily(model: Model) u8 {
    return switch (model) {
        .gb, .mgb, .sgb, .sgb2, .dmg0 => 0,
        .gbc, .gbc_auto, .cgb0, .cgbe, .agb, .scgb => 1,
        .gba => 2,
        .auto => 255,
    };
}

/// Detects the Game Boy family from the cartridge header: CGB flag first
/// (0x143 bit 7), then a Super Game Boy title (0x146 = 0x03 and old licensee
/// 0x14B = 0x33), else DMG. Images shorter than the 0x150-byte header are
/// treated as DMG.
pub fn autoModelForRom(rom: []const u8) Model {
    if (rom.len >= 0x150 and rom[0x143] & 0x80 != 0) return .gbc;
    if (rom.len >= 0x150 and rom[0x146] == 0x03 and rom[0x14b] == 0x33) return .sgb;
    return .gb;
}

/// Validate firmware: a matching MD5/CRC32 must identify a known dump in the
/// requested family; unknown images return false. Other lengths give
/// `error.InvalidBiosSize`. `.auto` accepts 256, 2304 or 16384 bytes and is
/// true only for a known digest (`firmwareModel(bytes) != null`); concrete
/// models keep their single required size and digest.
pub fn knownFirmware(model: Model, bytes: []const u8) !bool {
    const size: usize = switch (model) {
        .gb, .sgb, .sgb2, .mgb, .dmg0 => 256,
        .gbc, .gbc_auto, .cgb0, .cgbe, .agb, .scgb => 2304,
        .gba => 16384,
        .auto => switch (bytes.len) {
            256, 2304, 16384 => bytes.len,
            else => return error.InvalidBiosSize,
        },
    };
    if (bytes.len != size) return error.InvalidBiosSize;
    if (model == .auto) return firmwareModel(bytes) != null;
    const expected = switch (model) {
        .gb, .mgb, .dmg0 => known_firmware[0].md5,
        .sgb => known_firmware[1].md5,
        .sgb2 => known_firmware[2].md5,
        .gbc, .gbc_auto, .cgb0, .cgbe, .agb, .scgb => known_firmware[3].md5,
        .gba => known_firmware[4].md5,
        .auto => unreachable,
    };
    if (std.mem.eql(u8, &firmwareMd5(bytes), expected)) return true;
    if (firmwareModelByChecksum(bytes)) |detected| return firmwareFamily(detected) == firmwareFamily(model);
    return false;
}

test "firmwareModel rejects unknown images and knownFirmware(.auto) validates sizes" {
    const zeros256: [256]u8 = @splat(0);
    const zeros2304: [2304]u8 = @splat(0);
    const zeros16384: [16384]u8 = @splat(0);
    const short: [255]u8 = @splat(0);
    const long: [2305]u8 = @splat(0);
    try std.testing.expect(firmwareModel(&.{}) == null);
    try std.testing.expect(firmwareModel(&zeros256) == null);
    try std.testing.expect(firmwareModel(&zeros2304) == null);
    try std.testing.expect(firmwareModel(&zeros16384) == null);
    // `.auto` accepts any of the three firmware sizes and no others.
    try std.testing.expect(!try knownFirmware(.auto, &zeros256));
    try std.testing.expect(!try knownFirmware(.auto, &zeros2304));
    try std.testing.expect(!try knownFirmware(.auto, &zeros16384));
    const bad_sizes = [_][]const u8{ &.{}, @as([]const u8, &short), @as([]const u8, &long), zeros16384[0..16383] };
    for (bad_sizes) |bad| {
        try std.testing.expectError(error.InvalidBiosSize, knownFirmware(.auto, bad));
    }
    // Concrete models keep their original single size and digest checks.
    try std.testing.expect(!try knownFirmware(.gb, &zeros256));
    try std.testing.expect(!try knownFirmware(.gbc, &zeros2304));
    try std.testing.expect(!try knownFirmware(.gba, &zeros16384));
    try std.testing.expectError(error.InvalidBiosSize, knownFirmware(.gb, &zeros2304));
    try std.testing.expectError(error.InvalidBiosSize, knownFirmware(.gba, &zeros2304));
    try std.testing.expectError(error.InvalidBiosSize, knownFirmware(.gbc, &zeros256));
    // A known digest is required for `.auto`: custom bytes of a valid size stay false.
    try std.testing.expect(!try knownFirmware(.auto, &zeros256));
}

test "BIOS CRC32 checksums identify DMG/SGB/CGB/AGB revisions and families" {
    try std.testing.expectEqual(@as(?Model, .dmg0), firmwareModelForCrc(0xc2f5cc97));
    try std.testing.expectEqual(@as(?Model, .gb), firmwareModelForCrc(0x59c8598e));
    try std.testing.expectEqual(@as(?Model, .mgb), firmwareModelForCrc(0xe6920754));
    try std.testing.expectEqual(@as(?Model, .sgb), firmwareModelForCrc(0xec8a83b9));
    try std.testing.expectEqual(@as(?Model, .sgb2), firmwareModelForCrc(0x53d0dd63));
    try std.testing.expectEqual(@as(?Model, .gbc), firmwareModelForCrc(0x41884e46));
    try std.testing.expectEqual(@as(?Model, .cgb0), firmwareModelForCrc(0xe8ef5318));
    try std.testing.expectEqual(@as(?Model, .cgbe), firmwareModelForCrc(0xe95dc95d));
    try std.testing.expectEqual(@as(?Model, .agb), firmwareModelForCrc(0xffd6b0f1));
    // Bootleg BIOS checksums (FORTUNE/GAMEFIGHTER/MAXSTATION DMG-compatible,
    // KONGFENG GBBC CGB-compatible).
    try std.testing.expectEqual(@as(?Model, .gb), firmwareModelForCrc(0x66cc6d94));
    try std.testing.expectEqual(@as(?Model, .gb), firmwareModelForCrc(0x908ba8de));
    try std.testing.expectEqual(@as(?Model, .gb), firmwareModelForCrc(0x783e69c2));
    try std.testing.expectEqual(@as(?Model, .gbc), firmwareModelForCrc(0x69236128));
    try std.testing.expect(firmwareModelForCrc(0) == null);
    const zeros256: [256]u8 = @splat(0);
    try std.testing.expect(firmwareModelByChecksum(&zeros256) == null);
    try std.testing.expectEqual(@as(u8, 0), firmwareFamily(.mgb));
    try std.testing.expectEqual(@as(u8, 0), firmwareFamily(.sgb2));
    try std.testing.expectEqual(@as(u8, 1), firmwareFamily(.cgbe));
    try std.testing.expectEqual(@as(u8, 1), firmwareFamily(.agb));
}
