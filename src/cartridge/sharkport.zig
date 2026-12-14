// SPDX-License-Identifier: MPL-2.0
// Copyright (c) 2013-2021 Jeffrey Pfau
//
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at http://mozilla.org/MPL/2.0/.

const std = @import("std");
const mem = std.mem;

pub const Format = enum { sps, gsv };
const sps_magic = "\x0d\x00\x00\x00SharkPortSave";
const gsv_magic = "ADVSAVEG";
const gsv_start = 0x430;
const sizes = [_]usize{ 32768, 512, 8192, 65536, 131072 }; // GSV types 2 through 6

pub fn detect(snapshot: []const u8) ?Format {
    if (mem.startsWith(u8, snapshot, sps_magic)) return .sps;
    if (mem.startsWith(u8, snapshot, gsv_magic)) return .gsv;
    return null;
}

fn saveType(size: usize) !u32 {
    for (sizes, 2..) |n, id| if (n == size) return @intCast(id);
    return error.InvalidBatterySize;
}

// Both containers store EEPROM in big-endian 64-bit words.
fn transfer(dst: []u8, src: []const u8) void {
    if (src.len == 512 or src.len == 8192) {
        for (dst, 0..) |*byte, i| byte.* = src[i ^ 7];
    } else {
        @memcpy(dst, src);
    }
}

fn identity(rom: []const u8) [28]u8 {
    var id = @as([28]u8, @splat(0));
    @memcpy(id[0..16], rom[0xa0..0xb0]);
    id[18] = rom[0xbd];
    id[19] = rom[0xb0];
    id[20] = 1;
    return id;
}

fn checksum(body: []const u8, signed_header: bool) u32 {
    var sum: u32 = 0;
    for (body, 0..) |byte, i| {
        const value: i32 = if (i < 28 and !signed_header) byte else @as(i8, @bitCast(byte));
        sum +%= @as(u32, @bitCast(value)) << @intCast(sum % 24);
    }
    return sum;
}

/// Caller owns the returned snapshot. GSV checksums are unknown to mGBA.
pub fn encode(allocator: mem.Allocator, format: Format, rom: []const u8, battery: []const u8) ![]u8 {
    if (rom.len < 0xc0) return error.InvalidRom;
    const kind = try saveType(battery.len);
    const title = rom[0xa0..0xac];
    switch (format) {
        .sps => {
            // Length-prefixed title, empty timestamp and notes, then body.
            const out = try allocator.alloc(u8, 49 + 28 + battery.len + 4);
            @memcpy(out[0..17], sps_magic);
            mem.writeInt(u32, out[17..21], 0xf0000, .little);
            mem.writeInt(u32, out[21..25], title.len, .little);
            @memcpy(out[25..37], title);
            @memset(out[37..45], 0);
            const body = out[49 .. out.len - 4];
            mem.writeInt(u32, out[45..49], @intCast(body.len), .little);
            @memcpy(body[0..28], &identity(rom));
            transfer(body[28..], battery);
            mem.writeInt(u32, out[out.len - 4 ..][0..4], checksum(body, false), .little);
            return out;
        },
        .gsv => {
            const out = try allocator.alloc(u8, gsv_start + battery.len);
            @memset(out[0..gsv_start], 0);
            @memcpy(out[0..8], gsv_magic);
            @memcpy(out[12..24], title);
            mem.writeInt(u32, out[28..32], kind, .little);
            mem.writeInt(u32, out[0x42c..gsv_start], 0x12345678, .little);
            transfer(out[gsv_start..], battery);
            return out;
        },
    }
}

fn field(rest: *[]const u8) ![]const u8 {
    if (rest.len < 4) return error.InvalidSnapshot;
    const n = mem.readInt(u32, rest.*[0..4], .little);
    rest.* = rest.*[4..];
    if (n > rest.len) return error.InvalidSnapshot;
    const value = rest.*[0..n];
    rest.* = rest.*[n..];
    return value;
}

fn spsPayload(rom: []const u8, data: []const u8) ![]const u8 {
    if (data.len < 21 or mem.readInt(u32, data[17..21], .little) != 0xf0000) return error.InvalidSnapshot;
    var rest = data[21..];
    for (0..3) |_| _ = try field(&rest);
    const body = try field(&rest);
    if (body.len < 28 or rest.len != 4) return error.InvalidSnapshot;
    _ = try saveType(body.len - 28);
    if (!mem.eql(u8, body[0..28], &identity(rom))) return error.RomMismatch;
    const stored = mem.readInt(u32, rest[0..4], .little);
    // mGBA reads unsigned header bytes but may write signed chars.
    if (stored != checksum(body, false) and stored != checksum(body, true)) return error.ChecksumMismatch;
    return body[28..];
}

fn gsvPayload(rom: []const u8, data: []const u8) ![]const u8 {
    if (data.len < gsv_start or mem.readInt(u32, data[0x42c..gsv_start], .little) != 0x12345678) return error.InvalidSnapshot;
    if (!mem.eql(u8, data[12..24], rom[0xa0..0xac])) return error.RomMismatch;
    const payload = data[gsv_start..];
    if (mem.readInt(u32, data[28..32], .little) != try saveType(payload.len)) return error.InvalidSnapshot;
    return payload;
}

/// Caller owns the returned battery. GSV validates structure and title only.
pub fn decode(allocator: mem.Allocator, rom: []const u8, snapshot: []const u8) ![]u8 {
    if (rom.len < 0xc0) return error.InvalidRom;
    const payload = switch (detect(snapshot) orelse return error.InvalidSnapshot) {
        .sps => try spsPayload(rom, snapshot),
        .gsv => try gsvPayload(rom, snapshot),
    };
    const out = try allocator.alloc(u8, payload.len);
    transfer(out, payload);
    return out;
}

const testing = std.testing;

test "SPS and GSV battery sizes, wire order and identity" {
    const a = testing.allocator;
    var rom: [0xc0]u8 = @splat(0);
    @memcpy(rom[0xa0..0xb0], "SNAPSHOTTESTABCD");
    rom[0xbd] = 0xfa;
    for (sizes, 2..) |size, kind| {
        const battery = try a.alloc(u8, size);
        defer a.free(battery);
        for (battery, 0..) |*b, i| b.* = @truncate(i);
        for ([_]Format{ .sps, .gsv }) |format| {
            const file = try encode(a, format, &rom, battery);
            defer a.free(file);
            try testing.expectEqual(format, detect(file).?);
            const start: usize = if (format == .sps) 77 else 0x430;
            if (format == .gsv) try testing.expectEqual(kind, file[28]);
            try testing.expectEqual(@as(u8, if (kind == 3 or kind == 4) 7 else 0), file[start]);
            const raw = try decode(a, &rom, file);
            defer a.free(raw);
            try testing.expectEqualSlices(u8, battery, raw);
            rom[0xa0] ^= 1;
            try testing.expectError(error.RomMismatch, decode(a, &rom, file));
            rom[0xa0] ^= 1;
        }
    }
}

test "reject damaged metadata, truncated data and invalid checksums" {
    const a = testing.allocator;
    const rom: [0xc0]u8 = @splat(0);
    const battery: [512]u8 = @splat(0);
    try testing.expectError(error.InvalidRom, encode(a, .sps, "", &battery));
    try testing.expectError(error.InvalidBatterySize, encode(a, .gsv, &rom, ""));
    const sps = try encode(a, .sps, &rom, &battery);
    defer a.free(sps);
    for (0..sps.len) |n| try testing.expectError(error.InvalidSnapshot, decode(a, &rom, sps[0..n]));
    try testing.expectEqual(1, sps[sps.len - 4]);
    sps[77] = 0xff;
    try testing.expectError(error.ChecksumMismatch, decode(a, &rom, sps));
    @memset(sps[21..25], 0xff);
    try testing.expectError(error.InvalidSnapshot, decode(a, &rom, sps));
    const gsv = try encode(a, .gsv, &rom, &battery);
    defer a.free(gsv);
    try testing.expectError(error.InvalidBatterySize, decode(a, &rom, gsv[0 .. gsv.len - 1]));
    gsv[28] = 2;
    try testing.expectError(error.InvalidSnapshot, decode(a, &rom, gsv));
    gsv[28] = 3;
    gsv[0x42c] = 0;
    try testing.expectError(error.InvalidSnapshot, decode(a, &rom, gsv));
}
