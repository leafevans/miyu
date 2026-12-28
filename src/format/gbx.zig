// SPDX-License-Identifier: MPL-2.0
//! GBX v1.0 cartridge metadata footer reader. A GBX image is raw ROM bytes plus a
//! 64-byte footer: mapper id, battery/rumble/timer flags, ROM/RAM sizes, eight
//! mapper vars, footer size/version, and the `GBX!` signature. All integers big-endian.
//! The ROM body itself is unchanged.
const std = @import("std");

/// GBX parse errors: not a GBX footer, or a footer with invalid size/version/prefix.
pub const Error = error{ NotGbx, InvalidGbx };

/// GBX mapper identifiers: the four-character footer id, plus the standard
/// ROM-only and MBC families miyu can model.
pub const Mapper = enum { unknown, rom, mbc1, mbc2, mbc3, mbc5, mbc7, mbc1m, mmm01, camera, huc1, huc3, tama5, mbc6 };

/// Parsed 64-byte GBX footer: mapper identity, cartridge flags, sizes, mapper
/// variables and format version.
pub const Meta = struct {
    /// Raw 4-byte mapper id exactly as stored (NUL/space padded).
    mapper_id: [4]u8,
    mapper: Mapper,
    battery: bool,
    rumble: bool,
    timer: bool,
    rom_size: u32,
    ram_size: u32,
    vars: [8]u32,
    footer_size: u32,
    major: u32,
    minor: u32,

    /// Borrows the ROM portion before the footer. A slice shorter than the
    /// footer yields an empty ROM instead of underflowing the subtraction.
    pub fn romBytes(self: Meta, data: []const u8) []const u8 {
        return data[0..data.len -| self.footer_size];
    }
};

fn readBe32(data: []const u8) u32 {
    return std.mem.readInt(u32, data[0..4], .big);
}

fn mapperFor(id: []const u8) Mapper {
    const table = [_]struct { key: []const u8, mapper: Mapper }{
        .{ .key = "ROM", .mapper = .rom },     .{ .key = "MBC1", .mapper = .mbc1 },
        .{ .key = "MBC2", .mapper = .mbc2 },   .{ .key = "MBC3", .mapper = .mbc3 },
        .{ .key = "MBC5", .mapper = .mbc5 },   .{ .key = "MBC7", .mapper = .mbc7 },
        .{ .key = "MB1M", .mapper = .mbc1m },  .{ .key = "MMM1", .mapper = .mmm01 },
        .{ .key = "CAMR", .mapper = .camera }, .{ .key = "HUC1", .mapper = .huc1 },
        .{ .key = "HUC3", .mapper = .huc3 },   .{ .key = "TAM5", .mapper = .tama5 },
        .{ .key = "MBC6", .mapper = .mbc6 },
    };
    for (table) |entry| if (std.mem.eql(u8, id, entry.key)) return entry.mapper;
    return .unknown;
}

/// Parses the GBX footer at the end of `data`. Returns `NotGbx` if the last four bytes
/// aren't `GBX!` (plain GB/GBC image), or `InvalidGbx` if the signature is present but
/// footer size/version/prefix is invalid.
pub fn parse(data: []const u8) Error!Meta {
    if (data.len < 64 or !std.mem.eql(u8, data[data.len - 4 ..], "GBX!")) return error.NotGbx;
    const footer_size = readBe32(data[data.len - 16 ..][0..4]);
    const major = readBe32(data[data.len - 12 ..][0..4]);
    const minor = readBe32(data[data.len - 8 ..][0..4]);
    if (footer_size != 64 or major != 1) return error.InvalidGbx;
    const footer = data[data.len - 64 ..];
    const mapper_id: [4]u8 = footer[0..4].*;
    var id_len: usize = mapper_id.len;
    while (id_len > 0 and (mapper_id[id_len - 1] == 0 or mapper_id[id_len - 1] == ' ')) id_len -= 1;
    const trimmed = mapper_id[0..id_len];
    var vars: [8]u32 = undefined;
    for (&vars, 0..) |*v, i| v.* = readBe32(footer[16 + i * 4 ..][0..4]);
    return .{
        .mapper_id = mapper_id,
        .mapper = mapperFor(trimmed),
        .battery = footer[4] == 1,
        .rumble = footer[5] == 1,
        .timer = footer[6] == 1,
        .rom_size = readBe32(footer[8..12]),
        .ram_size = readBe32(footer[12..16]),
        .vars = vars,
        .footer_size = footer_size,
        .major = major,
        .minor = minor,
    };
}

test "GBX footer parses mapper flags and big-endian sizes" {
    var data: [0x100 + 64]u8 = @splat(0x11);
    const f = data[0x100..];
    @memcpy(f[0..4], "MBC5");
    f[4] = 1; // battery
    f[5] = 1; // rumble
    f[6] = 0; // no timer
    std.mem.writeInt(u32, f[8..12], 0x100, .big);
    std.mem.writeInt(u32, f[12..16], 0x2000, .big);
    std.mem.writeInt(u32, f[16..20], 0x12345678, .big);
    std.mem.writeInt(u32, f[48..52], 64, .big);
    std.mem.writeInt(u32, f[52..56], 1, .big);
    std.mem.writeInt(u32, f[56..60], 0, .big);
    @memcpy(f[60..64], "GBX!");
    const meta = try parse(&data);
    try std.testing.expectEqual(Mapper.mbc5, meta.mapper);
    try std.testing.expect(meta.battery and meta.rumble and !meta.timer);
    try std.testing.expectEqual(@as(u32, 0x100), meta.rom_size);
    try std.testing.expectEqual(@as(u32, 0x2000), meta.ram_size);
    try std.testing.expectEqual(@as(u32, 0x12345678), meta.vars[0]);
    try std.testing.expectEqual(@as(usize, 0x100), meta.romBytes(&data).len);
    try std.testing.expectEqual(@as(u8, 0x11), meta.romBytes(&data)[0]);
    // A mismatched/short buffer must not underflow the footer subtraction.
    try std.testing.expectEqual(@as(usize, 0), meta.romBytes(data[0..16]).len);
    // Ordinary GB images and malformed footer versions are distinguished.
    var plain: [64]u8 = @splat(0);
    try std.testing.expectError(error.NotGbx, parse(&plain));
    std.mem.writeInt(u32, f[52..56], 2, .big);
    try std.testing.expectError(error.InvalidGbx, parse(&data));
    std.mem.writeInt(u32, f[52..56], 1, .big);
    std.mem.writeInt(u32, f[48..52], 32, .big);
    try std.testing.expectError(error.InvalidGbx, parse(&data));
}

test "GBX minimal footer parses MBC1 with big-endian version fields" {
    var data: [64]u8 = @splat(0);
    @memcpy(data[0..4], "MBC1");
    data[48] = 0;
    data[49] = 0;
    data[50] = 0;
    data[51] = 64;
    data[55] = 1;
    data[52] = 0;
    data[53] = 0;
    data[54] = 0;
    @memcpy(data[60..64], "GBX!");
    const meta = try parse(&data);
    try std.testing.expectEqual(Mapper.mbc1, meta.mapper);
}

test "GBX MBC6 mapper id parses" {
    var data: [64]u8 = @splat(0);
    @memcpy(data[0..4], "MBC6");
    std.mem.writeInt(u32, data[48..52], 64, .big);
    std.mem.writeInt(u32, data[52..56], 1, .big);
    std.mem.writeInt(u32, data[56..60], 0, .big);
    @memcpy(data[60..64], "GBX!");
    const meta = try parse(&data);
    try std.testing.expectEqual(Mapper.mbc6, meta.mapper);
}
