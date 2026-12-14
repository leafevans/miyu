// SPDX-License-Identifier: MPL-2.0
//! IPS, UPS and BPS ROM patch files. `apply` returns a new image and the caller
//! owns it; UPS also reverses when the input already matches the patch target.
const std = @import("std");
const crc = std.hash.Crc32.hash;
const max_size = 32 * 1024 * 1024; // GBA cartridge window

/// Returns the patched image, which the caller owns; `rom` and `patch` are
/// borrowed. Accepts IPS, UPS and BPS, verifies the UPS/BPS checksums, and
/// reverses UPS when `rom` matches the stored target. BPS is forward-only.
/// Errors: `error.RomTooLarge` above 32 MiB, `error.SourceMismatch` when `rom`
/// matches neither UPS side or is not the BPS source, and
/// `error.UnsupportedPatch`, `error.InvalidPatch`,
/// `error.PatchChecksumMismatch` or `error.TargetChecksumMismatch` for bad input.
pub fn apply(allocator: std.mem.Allocator, rom: []const u8, patch: []const u8) ![]u8 {
    if (rom.len > max_size) return error.RomTooLarge;
    if (std.mem.startsWith(u8, patch, "PATCH")) {
        const size = try ips(patch[5..], rom.len, null);
        const out = try allocator.alloc(u8, size);
        errdefer allocator.free(out);
        initialize(out, rom);
        _ = try ips(patch[5..], rom.len, out);
        return out;
    }

    const reversible = std.mem.startsWith(u8, patch, "UPS1");
    if (!reversible and !std.mem.startsWith(u8, patch, "BPS1")) return error.UnsupportedPatch;
    if (patch.len < 16) return error.InvalidPatch;
    const end = patch.len - 12;
    const footer = patch[end..][0..12];
    if (crc(patch[0 .. end + 8]) != std.mem.readInt(u32, footer[8..12], .little)) return error.PatchChecksumMismatch;
    var reader: Reader = .{ .data = patch[4..end] };
    const source = try reader.number();
    const target = try reader.number();
    if (source > max_size or target > max_size) return error.RomTooLarge;
    const source_crc = std.mem.readInt(u32, footer[0..4], .little);
    const target_crc = std.mem.readInt(u32, footer[4..8], .little);
    const actual = crc(rom);
    const forward = source == rom.len and source_crc == actual;
    if (!forward and !(reversible and target == rom.len and target_crc == actual)) return error.SourceMismatch;

    const out = try allocator.alloc(u8, if (forward) target else source);
    errdefer allocator.free(out);
    if (reversible) {
        initialize(out, rom);
        try ups(&reader, out, @max(source, target));
    } else {
        try bps(&reader, rom, out);
    }
    if (crc(out) != (if (forward) target_crc else source_crc)) return error.TargetChecksumMismatch;
    return out;
}

fn initialize(out: []u8, rom: []const u8) void {
    const n = @min(out.len, rom.len);
    @memcpy(out[0..n], rom[0..n]);
    @memset(out[n..], 0);
}

const Reader = struct {
    data: []const u8,

    fn take(self: *Reader, n: usize) ![]const u8 {
        if (n > self.data.len) return error.InvalidPatch;
        const bytes = self.data[0..n];
        self.data = self.data[n..];
        return bytes;
    }

    fn big(self: *Reader, comptime T: type) !usize {
        const n = @bitSizeOf(T) / 8;
        return std.mem.readInt(T, (try self.take(n))[0..n], .big);
    }

    // The high bit ends the number. Each continuation adds the next place value,
    // so each value has exactly one encoding.
    fn number(self: *Reader) !usize {
        var value: usize = 0;
        var scale: usize = 1;
        while (true) {
            const byte = (try self.take(1))[0];
            const digit = std.math.mul(usize, byte & 127, scale) catch return error.InvalidPatch;
            value = std.math.add(usize, value, digit) catch return error.InvalidPatch;
            if (byte & 128 != 0) return value;
            scale = std.math.mul(usize, scale, 128) catch return error.InvalidPatch;
            value = std.math.add(usize, value, scale) catch return error.InvalidPatch;
        }
    }

    fn relative(self: *Reader, base: usize) !usize {
        const delta = try self.number();
        const distance = delta >> 1;
        if (delta & 1 == 0) return std.math.add(usize, base, distance) catch return error.InvalidPatch;
        if (distance > base) return error.InvalidPatch;
        return base - distance;
    }
};

// With no output buffer this pass only measures the image, so the size is known
// before the buffer is allocated. The three bytes after EOF can still truncate it.
fn ips(data: []const u8, initial: usize, out: ?[]u8) !usize {
    var r: Reader = .{ .data = data };
    var size = initial;
    while (true) {
        const offset = try r.big(u24);
        if (offset == 0x454f46) return switch (r.data.len) {
            0 => size,
            3 => try r.big(u24),
            else => error.InvalidPatch,
        };
        const literal = try r.big(u16);
        const length = if (literal == 0) try r.big(u16) else literal;
        if (length == 0) return error.InvalidPatch;
        const bytes = try r.take(if (literal == 0) 1 else length);
        size = @max(size, offset + length);
        if (out) |dst| {
            if (offset >= dst.len) continue;
            const span = dst[offset..@min(dst.len, offset + length)];
            if (literal == 0) @memset(span, bytes[0]) else @memcpy(span, bytes[0..span.len]);
        }
    }
}

fn ups(r: *Reader, out: []u8, limit: usize) !void {
    var pos: usize = 0;
    while (r.data.len != 0) {
        const skip = try r.number();
        if (pos >= limit or skip >= limit - pos) return error.InvalidPatch;
        pos += skip;
        while (true) {
            const mask = (try r.take(1))[0];
            if (mask == 0) break;
            if (pos >= limit) return error.InvalidPatch;
            // A reverse patch can shrink the image, but the XOR stream still
            // covers the discarded tail, so consume it without writing.
            if (pos < out.len) out[pos] ^= mask;
            pos += 1;
        }
        pos += 1;
    }
}

fn bps(r: *Reader, rom: []const u8, out: []u8) !void {
    _ = try r.take(try r.number()); // metadata
    var written: usize = 0;
    var source: usize = 0;
    var target: usize = 0;
    while (r.data.len != 0) {
        const command = try r.number();
        const n = (command >> 2) + 1;
        if (n > out.len - written) return error.InvalidPatch;
        const dst = out[written..][0..n];
        switch (command & 3) {
            0 => {
                if (written + n > rom.len) return error.InvalidPatch;
                @memcpy(dst, rom[written..][0..n]);
            },
            1 => @memcpy(dst, try r.take(n)),
            2 => {
                source = try r.relative(source);
                if (source > rom.len or n > rom.len - source) return error.InvalidPatch;
                @memcpy(dst, rom[source..][0..n]);
                source += n;
            },
            3 => {
                target = try r.relative(target);
                if (target >= written) return error.InvalidPatch;
                // The copy may overlap bytes already written, repeating the run;
                // it must stay a byte loop rather than a bulk copy.
                for (dst, 0..) |*byte, i| byte.* = out[target + i];
                target += n;
            },
            else => unreachable,
        }
        written += n;
    }
    if (written != out.len) return error.InvalidPatch;
}

fn fixture(comptime body: []const u8, from: []const u8, to: []const u8) [body.len + 12]u8 {
    var bytes: [body.len + 12]u8 = undefined;
    @memcpy(bytes[0..body.len], body);
    const footer = bytes[body.len..];
    std.mem.writeInt(u32, footer[0..4], crc(from), .little);
    std.mem.writeInt(u32, footer[4..8], crc(to), .little);
    std.mem.writeInt(u32, footer[8..12], crc(bytes[0 .. body.len + 8]), .little);
    return bytes;
}

test "cartpatch IPS records, holes, truncation and malformed input" {
    const a = std.testing.allocator;
    const body = "PATCH\x00\x00\x01\x00\x01X\x00\x00\x04\x00\x00\x00\x03YEOF";
    const result = try apply(a, "ab", body);
    defer a.free(result);
    try std.testing.expectEqualStrings("aX\x00\x00YYY", result);
    const clipped = try apply(a, "ab", body ++ "\x00\x00\x05");
    defer a.free(clipped);
    try std.testing.expectEqualStrings(result[0..5], clipped);
    for (5..body.len) |i| try std.testing.expectError(error.InvalidPatch, apply(a, "ab", body[0..i]));
    try std.testing.expectError(error.InvalidPatch, apply(a, "ab", body ++ "!"));
}

test "cartpatch UPS reversible extension and checksums" {
    const a = std.testing.allocator;
    var p = fixture("UPS1\x82\x83\x80\x20\x00\x80c\x00", "ab", "Abc");
    const forward = try apply(a, "ab", &p);
    defer a.free(forward);
    const reverse = try apply(a, forward, &p);
    defer a.free(reverse);
    try std.testing.expectEqualStrings("Abc", forward);
    try std.testing.expectEqualStrings("ab", reverse);
    try std.testing.expectError(error.SourceMismatch, apply(a, "xx", &p));
    p[7] ^= 1;
    try std.testing.expectError(error.PatchChecksumMismatch, apply(a, "ab", &p));
    try std.testing.expectError(error.TargetChecksumMismatch, apply(a, "ab", &fixture("UPS1\x82\x82", "ab", "cd")));
}

test "cartpatch BPS metadata, all commands, signed seeks and overlapping copies" {
    const p = fixture("BPS1\x83\x89\x81!\x80\x81X\x82\x84\x82\x85\x93\x84", "abc", "aXcbcbcbc");
    const out = try apply(std.testing.allocator, "abc", &p);
    defer std.testing.allocator.free(out);
    try std.testing.expectEqualStrings("aXcbcbcbc", out);
}

test "cartpatch rejects invalid offsets, overflow, incomplete or excess writes" {
    inline for (.{
        "BPS1\x81\x81\x80\x83\x80",
        "BPS1\x81\x81\x80\x82\x83",
        "BPS1\x81\x81\x80\x81",
        "BPS1\x81\x81\x80\x84",
        "BPS1\x81\x81\x80",
        "BPS1\x7f\x7f\x7f\x7f\x7f\x7f\x7f\x7f\x7f\x7f\x7f\x7f",
        "UPS1\x81\x81\x80X",
        "UPS1\x81\x81\x81X\x00",
    }) |body| try std.testing.expectError(error.InvalidPatch, apply(std.testing.allocator, "a", &fixture(body, "a", "a")));
}

test "cartpatch rejects oversized images, truncated metadata and out-of-range tails" {
    const a = std.testing.allocator;
    try std.testing.expectError(error.RomTooLarge, apply(a, "", &fixture("UPS1\x80\x01\x7f\x7e\x8e", "", "")));
    try std.testing.expectError(error.InvalidPatch, apply(a, "", &fixture("BPS1\x80\x80\x81", "", "")));
    try std.testing.expectError(error.InvalidPatch, apply(a, "ab", &fixture("UPS1\x82\x80\x81XY\x00", "ab", "")));
    try std.testing.expectError(error.InvalidPatch, apply(a, "", "PATCH\x00\x00\x00\x00\x00\x00\x00XEOF"));
    const empty = try apply(a, "ab", &fixture("UPS1\x82\x80\x80ab\x00", "ab", ""));
    defer a.free(empty);
    try std.testing.expectEqual(0, empty.len);
}
