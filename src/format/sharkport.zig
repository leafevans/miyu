// SPDX-License-Identifier: MPL-2.0
//! SharkPort (.sps) and GameShark (.gsv) snapshot containers for GBA battery
//! saves. SPS stores a 28-byte ROM identity and GSV only the 12-byte title, so a
//! save cannot be restored into a different cartridge; `encode` and `decode`
//! allocate their output and leave the caller to free it.
const std = @import("std");
const mem = std.mem;

/// `sps` is the SharkPort USB-link container and `gsv` the GameShark container.
pub const Format = enum { sps, gsv };
const sps_magic = "\x0d\x00\x00\x00SharkPortSave";
const gsv_magic = "ADVSAVEG";
const gsv_start = 0x430;
const sizes = [_]usize{ 32768, 512, 8192, 65536, 131072 }; // GSV types 2 through 6

/// Returns the container format of `snapshot`, or null when neither magic
/// matches.
pub fn detect(snapshot: []const u8) ?Format {
    if (mem.startsWith(u8, snapshot, sps_magic)) return .sps;
    if (mem.startsWith(u8, snapshot, gsv_magic)) return .gsv;
    return null;
}

// Maps a battery size to the GSV save type id, 2 through 6.
fn saveType(size: usize) !u32 {
    for (sizes, 2..) |n, id| if (n == size) return @intCast(id);
    return error.InvalidBatterySize;
}

// Both containers store EEPROM in big-endian 64-bit words, so the 512-byte
// and 8 KiB dumps are stored with each group of eight bytes reversed.
fn transfer(dst: []u8, src: []const u8) void {
    if (src.len == 512 or src.len == 8192) {
        for (dst, 0..) |*byte, i| byte.* = src[i ^ 7];
    } else {
        @memcpy(dst, src);
    }
}

// The 28-byte block compared on decode: the 16 title and game-code bytes, the
// maker byte at 0xb0, the header complement at 0xbd and a marker byte.
fn identity(rom: []const u8) [28]u8 {
    var id = @as([28]u8, @splat(0));
    @memcpy(id[0..16], rom[0xa0..0xb0]);
    id[18] = rom[0xbd];
    id[19] = rom[0xb0];
    id[20] = 1;
    return id;
}

// SharkPort checksum: every byte is rotated left by the running sum modulo 24
// and added. `signed_header` also sign-extends the 28-byte identity block, as
// legacy exports did, so legacy and current files disagree only when an identity
// byte has bit 7 set.
fn checksum(body: []const u8, signed_header: bool) u32 {
    var sum: u32 = 0;
    for (body, 0..) |byte, i| {
        const value: i32 = if (i < 28 and !signed_header) byte else @as(i8, @bitCast(byte));
        sum +%= @as(u32, @bitCast(value)) << @intCast(sum % 24);
    }
    return sum;
}

/// Writes `battery` into a new container that the caller frees with `allocator`.
/// `rom` is borrowed and only read. Returns `error.InvalidRom` when it is
/// shorter than 0xc0 bytes and `error.InvalidBatterySize` unless `battery` is
/// 32 KiB, 512 B, 8 KiB, 64 KiB or 128 KiB. GSV exports leave the checksum
/// field zero.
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

// Reads one length-prefixed SPS field and advances `rest` past it; returns
// `error.InvalidSnapshot` when the length runs past the end.
fn field(rest: *[]const u8) ![]const u8 {
    if (rest.len < 4) return error.InvalidSnapshot;
    const n = mem.readInt(u32, rest.*[0..4], .little);
    rest.* = rest.*[4..];
    if (n > rest.len) return error.InvalidSnapshot;
    const value = rest.*[0..n];
    rest.* = rest.*[n..];
    return value;
}

// Validates an SPS container and returns the borrowed battery bytes: the
// 0xf0000 signature word, the field framing, the ROM identity, the save size and
// the checksum must all agree.
fn spsPayload(rom: []const u8, data: []const u8) ![]const u8 {
    if (data.len < 21 or mem.readInt(u32, data[17..21], .little) != 0xf0000) return error.InvalidSnapshot;
    var rest = data[21..];
    for (0..3) |_| _ = try field(&rest);
    const body = try field(&rest);
    if (body.len < 28 or rest.len != 4) return error.InvalidSnapshot;
    _ = try saveType(body.len - 28);
    if (!mem.eql(u8, body[0..28], &identity(rom))) return error.RomMismatch;
    const stored = mem.readInt(u32, rest[0..4], .little);
    // Accept both signed and unsigned header bytes in legacy checksums.
    if (stored != checksum(body, false) and stored != checksum(body, true)) return error.ChecksumMismatch;
    return body[28..];
}

// Validates a GSV container and returns the borrowed battery bytes. The
// 0x12345678 sentinel word at 0x42c, the title and the size type are the only
// integrity checks the format offers.
fn gsvPayload(rom: []const u8, data: []const u8) ![]const u8 {
    if (data.len < gsv_start or mem.readInt(u32, data[0x42c..gsv_start], .little) != 0x12345678) return error.InvalidSnapshot;
    if (!mem.eql(u8, data[12..24], rom[0xa0..0xac])) return error.RomMismatch;
    const payload = data[gsv_start..];
    if (mem.readInt(u32, data[28..32], .little) != try saveType(payload.len)) return error.InvalidSnapshot;
    return payload;
}

/// Decodes a container into a new battery image that the caller frees with
/// `allocator`. `rom` is borrowed and only read. Returns `error.InvalidRom` for
/// a short ROM, `error.InvalidSnapshot` when the container is truncated or
/// malformed, `error.InvalidBatterySize` for an unknown payload size,
/// `error.RomMismatch` when the recorded identity differs and
/// `error.ChecksumMismatch` for a bad SPS checksum. GSV validates structure and
/// title only.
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
