// SPDX-License-Identifier: MPL-2.0
//! Game Boy Player serial protocol (normal-32 mode). The host attaches a
//! player explicitly; its reply table and rumble state serialize with the
//! SIO state.
const std = @import("std");

const reply_data = [_]u32{
    0x0000494e, 0x0000494e, 0xb6b1494e, 0xb6b1544e,
    0xabb1544e, 0xabb14e45, 0xb1ba4e45, 0xb1ba4f44,
    0xb0bb4f44, 0xb0bb8002, 0x10000010, 0x20000013,
    0x30000003,
};

pub const GameBoyPlayer = struct {
    tx_position: u8 = 0,
    rumble: bool = false,
    /// Key-pattern phase, advanced mod 3 on each matching logo frame.
    inputs_posted: u8 = 0,
    /// True while the GBP key callback is installed; a non-matching logo frame
    /// restores the host callback (host keys then apply again).
    keys_active: bool = false,

    /// Resets the reply cursor at the start of a display frame.
    pub fn frame(self: *GameBoyPlayer) void {
        self.tx_position = 0;
    }

    /// One VBlank update: a matching logo advances the 3-frame key pattern and
    /// resets the reply cursor; a mismatch restores the host key callback.
    pub fn update(self: *GameBoyPlayer, matched: bool) void {
        if (matched) {
            self.inputs_posted = (self.inputs_posted + 1) % 3;
        } else {
            self.keys_active = false;
        }
        self.tx_position = 0;
    }

    /// Returns the next normal-32 reply. Positions 13..16 clamp to the final
    /// table entry until the next frame resets the cursor.
    pub fn nextReply(self: *GameBoyPlayer) u32 {
        if (self.tx_position > 16) {
            self.tx_position = 0;
        } else if (self.tx_position > 12) {
            self.tx_position = 12;
        }
        const reply = reply_data[self.tx_position];
        self.tx_position += 1;
        return reply;
    }

    /// Handles the normal-32 start command used for rumble control. Only
    /// commands after the initial reply table are interpreted.
    pub fn start(self: *GameBoyPlayer, rx: u32) void {
        if (self.tx_position >= 12) self.rumble = (rx & 0x33) == 0x22;
    }
};

const logo_palette = [128]u8{
    0xdf, 0xff, 0x0c, 0x64, 0x0c, 0xe4, 0x2d, 0xe4, 0x4e, 0x64, 0x4e, 0xe4, 0x6e, 0xe4, 0xaf, 0x68,
    0xb0, 0xe8, 0xd0, 0x68, 0xf0, 0x68, 0x11, 0x69, 0x11, 0xe9, 0x32, 0x6d, 0x32, 0xed, 0x73, 0xed,
    0x93, 0x6d, 0x94, 0xed, 0xb4, 0x6d, 0xd5, 0xf1, 0xf5, 0x71, 0xf6, 0xf1, 0x16, 0x72, 0x57, 0x72,
    0x57, 0xf6, 0x78, 0x76, 0x78, 0xf6, 0x99, 0xf6, 0xb9, 0xf6, 0xd9, 0x76, 0xda, 0xf6, 0x1b, 0x7b,
    0x1b, 0xfb, 0x3c, 0xfb, 0x5c, 0x7b, 0x7d, 0x7b, 0x7d, 0xff, 0x9d, 0x7f, 0xbe, 0x7f, 0xff, 0x7f,
    0x2d, 0x64, 0x8e, 0x64, 0x8f, 0xe8, 0xf1, 0xe8, 0x52, 0x6d, 0x73, 0x6d, 0xb4, 0xf1, 0x16, 0xf2,
    0x37, 0x72, 0x98, 0x76, 0xfa, 0x7a, 0xfa, 0xfa, 0x5c, 0xfb, 0xbe, 0xff, 0xde, 0x7f, 0xff, 0xff,
    0xff, 0xff, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
};
const logo_hash: u32 = 0xeeda6963;

/// Screen check: exact 128 palette bytes plus Murmur3-32 of the 16 KiB at
/// VRAM offset 0x4000 must match the Game Boy Player logo.
pub fn checkScreen(palette: []const u8, vram: []const u8) bool {
    if (palette.len < logo_palette.len or vram.len < 0x4000) return false;
    if (!std.mem.eql(u8, palette[0..logo_palette.len], &logo_palette)) return false;
    return hash32(vram[0..0x4000], 0) == logo_hash;
}

fn rotl32(value: u32, count: u5) u32 {
    return (value << count) | (value >> @intCast(32 - @as(u6, count)));
}

fn fmix32(input: u32) u32 {
    var h = input;
    h ^= h >> 16;
    h *%= 0x85ebca6b;
    h ^= h >> 13;
    h *%= 0xc2b2ae35;
    h ^= h >> 16;
    return h;
}

/// MurmurHash3 x86-32 with an explicit seed.
pub fn hash32(data: []const u8, seed: u32) u32 {
    const c1: u32 = 0xcc9e2d51;
    const c2: u32 = 0x1b873593;
    var h1: u32 = seed;
    var offset: usize = 0;
    while (offset + 4 <= data.len) : (offset += 4) {
        var k1 = std.mem.readInt(u32, data[offset..][0..4], .little);
        k1 *%= c1;
        k1 = rotl32(k1, 15);
        k1 *%= c2;
        h1 ^= k1;
        h1 = rotl32(h1, 13);
        h1 = h1 *% 5 +% 0xe6546b64;
    }
    var tail: u32 = 0;
    const remaining = data.len - offset;
    if (remaining >= 3) tail ^= @as(u32, data[offset + 2]) << 16;
    if (remaining >= 2) tail ^= @as(u32, data[offset + 1]) << 8;
    if (remaining >= 1) {
        tail ^= data[offset];
        tail *%= c1;
        tail = rotl32(tail, 15);
        tail *%= c2;
        h1 ^= tail;
    }
    h1 ^= @intCast(data.len);
    return fmix32(h1);
}

const testing = std.testing;

test "Murmur3 hash32 matches known vectors" {
    const bytes = [_]u8{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 0xa, 0xb, 0xc, 0xd, 0xe, 0xf };
    try testing.expectEqual(@as(u32, 0x191573dd), hash32(&bytes, 0));
    try testing.expectEqual(@as(u32, 0xbba77653), hash32(&bytes, 1));
    var padded: [17]u8 = undefined;
    padded[0] = 0;
    @memcpy(padded[1..], &bytes);
    try testing.expectEqual(hash32(&bytes, 0), hash32(padded[1..], 0));
}

test "Game Boy Player screen check rejects a non-logo palette or VRAM" {
    var zeros: [0x4000]u8 = @splat(0);
    var zero_palette: [128]u8 = @splat(0);
    try testing.expect(!checkScreen(&zero_palette, &zeros));
    try testing.expect(!checkScreen(&logo_palette, &zeros));
}

test "Game Boy Player reply sequence clamps and resets per frame" {
    var gbp: GameBoyPlayer = .{};
    try testing.expectEqual(@as(u32, 0x0000494e), gbp.nextReply());
    try testing.expectEqual(@as(u32, 0x0000494e), gbp.nextReply());
    try testing.expectEqual(@as(u32, 0xb6b1494e), gbp.nextReply());
    for (0..10) |_| _ = gbp.nextReply();
    try testing.expectEqual(@as(u8, 13), gbp.tx_position);
    try testing.expectEqual(@as(u32, 0x30000003), gbp.nextReply());
    try testing.expectEqual(@as(u8, 13), gbp.tx_position);
    gbp.frame();
    try testing.expectEqual(@as(u32, 0x0000494e), gbp.nextReply());
}

test "Game Boy Player rumble uses the late start command bits" {
    var gbp: GameBoyPlayer = .{};
    gbp.start(0x22);
    try testing.expect(!gbp.rumble); // early commands are ignored
    gbp.tx_position = 12;
    gbp.start(0x22);
    try testing.expect(gbp.rumble);
    gbp.start(0x11);
    try testing.expect(!gbp.rumble);
}

test "Game Boy Player key pattern advances per matching frame and restores host keys" {
    var gbp: GameBoyPlayer = .{ .keys_active = true };
    try testing.expectEqual(@as(u8, 0), gbp.inputs_posted);
    gbp.update(true);
    try testing.expectEqual(@as(u8, 1), gbp.inputs_posted);
    gbp.update(true);
    try testing.expectEqual(@as(u8, 2), gbp.inputs_posted);
    try testing.expect(gbp.keys_active);
    gbp.update(true);
    try testing.expectEqual(@as(u8, 0), gbp.inputs_posted);
    gbp.tx_position = 7;
    gbp.update(true);
    try testing.expectEqual(@as(u8, 1), gbp.inputs_posted);
    try testing.expectEqual(@as(u8, 0), gbp.tx_position);
    gbp.update(false);
    try testing.expect(!gbp.keys_active);
    try testing.expectEqual(@as(u8, 1), gbp.inputs_posted); // phase only advances on matches
    gbp.update(true);
    try testing.expectEqual(@as(u8, 2), gbp.inputs_posted);
    try testing.expect(!gbp.keys_active); // non-match restored the host callback for good
}
