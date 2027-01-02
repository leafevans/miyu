// SPDX-License-Identifier: MPL-2.0
//! Pure helpers for the libretro frontend adapter: pad mapping, bitmask input,
//! BGR555 conversion to XRGB8888/RGB565, low-pass audio filtering, sensor and
//! solar-sensor conversion, and libretro cheat-code normalization. Kept
//! separate from the exported ABI so they can be unit-tested without a
//! frontend or a loaded ROM.
const std = @import("std");

pub const RetroInputState = *const fn (port: c_uint, device: c_uint, index: c_uint, id: c_uint) callconv(.c) i16;

/// libretro joypad ids: B=0, Y=1, SELECT=2, START=3, UP=4, DOWN=5, LEFT=6,
/// RIGHT=7, A=8, X=9, L=10, R=11, L3=14, R3=15. Miyu's mask is A,B,Select,
/// Start,Right,Left,Up,Down,R,L (bits 0..9).
pub const KeyBinding = struct { retro_id: c_uint, miyu_mask: u16 };
pub const key_bindings = [_]KeyBinding{
    .{ .retro_id = 8, .miyu_mask = 1 << 0 }, // A
    .{ .retro_id = 0, .miyu_mask = 1 << 1 }, // B
    .{ .retro_id = 2, .miyu_mask = 1 << 2 }, // Select
    .{ .retro_id = 3, .miyu_mask = 1 << 3 }, // Start
    .{ .retro_id = 7, .miyu_mask = 1 << 4 }, // Right
    .{ .retro_id = 6, .miyu_mask = 1 << 5 }, // Left
    .{ .retro_id = 4, .miyu_mask = 1 << 6 }, // Up
    .{ .retro_id = 5, .miyu_mask = 1 << 7 }, // Down
    .{ .retro_id = 11, .miyu_mask = 1 << 8 }, // R
    .{ .retro_id = 10, .miyu_mask = 1 << 9 }, // L
};

/// RETRO_DEVICE_ID_JOYPAD_MASK: query id used to fetch the whole joypad state
/// as a bitmask when the frontend advertises GET_INPUT_BITMASKS.
pub const joypad_mask_id: c_uint = 256;
pub const joypad_device: c_uint = 1;

pub fn readKeyMask(input: RetroInputState) u16 {
    var mask: u16 = 0;
    for (key_bindings) |binding| {
        if (input(0, 1, 0, binding.retro_id) != 0) mask |= binding.miyu_mask;
    }
    return mask;
}

/// Reads the frontend's joypad bitmask in a single input_state call.
pub fn readJoypadMask(input: RetroInputState) u16 {
    return @bitCast(input(0, joypad_device, 0, joypad_mask_id));
}

/// Maps a libretro joypad bitmask (bit N = RETRO_DEVICE_ID_JOYPAD_* id N) to
/// Miyu's 10-bit key mask. Unmapped bits (Y, X, L3, R3) are ignored.
pub fn joypadMaskToKeyMask(joypad_mask: u16) u16 {
    var mask: u16 = 0;
    for (key_bindings) |binding| {
        const bit: u16 = @as(u16, 1) << @intCast(binding.retro_id);
        if (joypad_mask & bit != 0) mask |= binding.miyu_mask;
    }
    return mask;
}

pub fn bgr555ToXrgb(pixel: u16) u32 {
    const r5: u32 = pixel & 0x1f;
    const g5: u32 = (pixel >> 5) & 0x1f;
    const b5: u32 = (pixel >> 10) & 0x1f;
    const r8 = (r5 << 3) | (r5 >> 2);
    const g8 = (g5 << 3) | (g5 >> 2);
    const b8 = (b5 << 3) | (b5 >> 2);
    return 0xff000000 | (r8 << 16) | (g8 << 8) | b8;
}

pub fn bgr555ToRgb565(pixel: u16) u16 {
    const r5: u16 = pixel & 0x1f;
    const g5: u16 = (pixel >> 5) & 0x1f;
    const b5: u16 = (pixel >> 10) & 0x1f;
    const g6: u16 = (g5 << 1) | (g5 >> 4);
    return (r5 << 11) | (g6 << 5) | b5;
}

const V16u16 = @Vector(16, u16);
const V16u32 = @Vector(16, u32);
const V16u5 = @Vector(16, u5);
const V16u4 = @Vector(16, u4);

/// Converts a whole BGR555 frame to XRGB8888, sixteen pixels per vector step.
pub fn convertBgr555ToXrgb(src: []const u16, dst: []u32) void {
    var i: usize = 0;
    while (i + 16 <= src.len) : (i += 16) {
        const p: V16u16 = src[i..][0..16].*;
        const w: V16u32 = @intCast(p);
        const mask: V16u32 = @splat(0x1f);
        const r5 = w & mask;
        const g5 = (w >> @as(V16u5, @splat(5))) & mask;
        const b5 = (w >> @as(V16u5, @splat(10))) & mask;
        const r8 = (r5 << @as(V16u5, @splat(3))) | (r5 >> @as(V16u5, @splat(2)));
        const g8 = (g5 << @as(V16u5, @splat(3))) | (g5 >> @as(V16u5, @splat(2)));
        const b8 = (b5 << @as(V16u5, @splat(3))) | (b5 >> @as(V16u5, @splat(2)));
        const out = @as(V16u32, @splat(0xff000000)) | (r8 << @as(V16u5, @splat(16))) | (g8 << @as(V16u5, @splat(8))) | b8;
        dst[i..][0..16].* = out;
    }
    while (i < src.len) : (i += 1) dst[i] = bgr555ToXrgb(src[i]);
}

/// Converts a whole BGR555 frame to RGB565, sixteen pixels per vector step.
pub fn convertBgr555ToRgb565(src: []const u16, dst: []u16) void {
    var i: usize = 0;
    while (i + 16 <= src.len) : (i += 16) {
        const p: V16u16 = src[i..][0..16].*;
        const mask: V16u16 = @splat(0x1f);
        const r5 = p & mask;
        const g5 = (p >> @as(V16u4, @splat(5))) & mask;
        const b5 = (p >> @as(V16u4, @splat(10))) & mask;
        const g6 = (g5 << @as(V16u4, @splat(1))) | (g5 >> @as(V16u4, @splat(4)));
        const out = (r5 << @as(V16u4, @splat(11))) | (g6 << @as(V16u4, @splat(5))) | b5;
        dst[i..][0..16].* = out;
    }
    while (i < src.len) : (i += 1) dst[i] = bgr555ToRgb565(src[i]);
}

/// 16.16 fixed-point single-pole low-pass factor, matching mGBA's
/// `_loadAudioLowPassFilterSettings`: `factorA = range * 0x10000 / 100`.
pub fn lowPassFactor(range_percent: u32) i32 {
    const clamped = @min(range_percent, 100);
    return @intCast((@as(u64, clamped) * 0x10000) / 100);
}

/// Stateful but self-contained equivalent of mGBA's `_audioLowPassFilter`:
/// per-channel previous sample, factorA = range*0x10000/100, factorB = 0x10000
/// - factorA, each sample `x = (x*factorA + sample*factorB) >> 16`.
pub const LowPassFilter = struct {
    left: i32 = 0,
    right: i32 = 0,

    pub fn reset(self: *LowPassFilter) void {
        self.left = 0;
        self.right = 0;
    }

    pub fn apply(self: *LowPassFilter, samples: [][2]i16, range_percent: u32) void {
        const factor_a: i64 = lowPassFactor(range_percent);
        const factor_b: i64 = 0x10000 - factor_a;
        var left: i64 = self.left;
        var right: i64 = self.right;
        for (samples) |*frame| {
            left = (left * factor_a + @as(i64, frame[0]) * factor_b) >> 16;
            right = (right * factor_a + @as(i64, frame[1]) * factor_b) >> 16;
            self.left = @intCast(left);
            self.right = @intCast(right);
            frame[0] = @truncate(left);
            frame[1] = @truncate(right);
        }
    }
};

/// mGBA's `GBA_LUX_LEVELS` from `src/gba/cart/gpio.c` (MPL-2.0).
pub const gba_lux_levels = [_]u16{ 5, 11, 18, 27, 42, 62, 84, 109, 139, 183 };

/// Converts a 0..10 solar-sensor option level to Miyu's GBA light threshold
/// (0xFF = darkest, 0 = brightest), matching mGBA's `_updateLux`/`_readLux`:
/// `luxLevel = 0x16 + (index > 0 ? GBA_LUX_LEVELS[index-1] : 0)` and
/// `light = 0xFF - luxLevel`.
pub fn solarLightForLevel(index: u8) u8 {
    const level: usize = @min(index, 10);
    var lux: u16 = 0x16;
    if (level > 0) lux += gba_lux_levels[level - 1];
    return @intCast(0xFF - @min(lux, 0xFF));
}

/// Converts a libretro illuminance reading in lux to Miyu's light threshold:
/// `light = 0xFF - clamp(cbrt(lux) * 8, 0, 255)`. Non-finite or non-positive
/// readings map to full darkness (mGBA uses 0 lux when no sensor is present).
pub fn solarLightForLux(lux: f32) u8 {
    var level: u8 = 0;
    if (std.math.isFinite(lux) and lux > 0) {
        const scaled = std.math.cbrt(lux) * 8.0;
        const clamped = std.math.clamp(scaled, 0.0, 255.0);
        level = @intFromFloat(clamped);
    }
    return 0xFF - level;
}

/// Scales a normalized sensor reading, clamping to [-1, 1] before converting
/// to an integer so a wild frontend value cannot overflow the float-to-int
/// conversion. Truncation toward zero matches mGBA's float-to-int32 cast.
fn sensorScaledToInt(sensor: f32, scale: f32) i32 {
    if (std.math.isNan(sensor)) return 0;
    // clamp() maps infinities to the matching +/-1 endpoint.
    const clamped = std.math.clamp(sensor, -1.0, 1.0);
    const scaled = clamped * scale;
    return @intFromFloat(scaled);
}

/// GBA accelerometer X to Miyu's 12-bit raw tilt:
/// `raw = 0x3A0 - ((sensor_x * 3e8) >> 22)` clamped to 0..0xFFF.
pub fn tiltRawX(sensor_x: f32) u16 {
    const raw: i32 = 0x3A0 - (sensorScaledToInt(sensor_x, 3.0e8) >> 22);
    return @intCast(std.math.clamp(raw, 0, 0xFFF));
}

/// GBA accelerometer Y to raw tilt, using mGBA's inverted -3e8 scale.
pub fn tiltRawY(sensor_y: f32) u16 {
    const raw: i32 = 0x3A0 - (sensorScaledToInt(sensor_y, -3.0e8) >> 22);
    return @intCast(std.math.clamp(raw, 0, 0xFFF));
}

/// GBA gyroscope Z to Miyu's raw rate:
/// `clamp(((sensor_z * -5.5e8) >> 21) + 0x700, 0, 0xFFFF)`.
pub fn gyroRateZ(sensor_z: f32) u16 {
    const raw: i32 = (sensorScaledToInt(sensor_z, -5.5e8) >> 21) + 0x700;
    return @intCast(std.math.clamp(raw, 0, 0xFFFF));
}

pub const CheatPlatform = enum { gba, gb };

fn pushCheatLine(out: *std.ArrayList(u8), allocator: std.mem.Allocator, line: []const u8) !void {
    const trimmed = std.mem.trim(u8, line, " \t\r\n");
    if (trimmed.len == 0) return;
    if (out.items.len != 0) try out.append(allocator, '\n');
    try out.appendSlice(allocator, trimmed);
}

fn allHex(text: []const u8) bool {
    if (text.len == 0) return false;
    for (text) |c| if (!std.ascii.isHex(c)) return false;
    return true;
}

/// Formats 16 (8+8) or 12 (8+4) GBA hex digits as one `XXXXXXXX XXXX` line.
fn emitGbaDigits(out: *std.ArrayList(u8), allocator: std.mem.Allocator, digits: []const u8) !void {
    var line: [20]u8 = undefined;
    @memcpy(line[0..8], digits[0..8]);
    line[8] = ' ';
    const suffix = digits[8..];
    @memcpy(line[9 .. 9 + suffix.len], suffix);
    try pushCheatLine(out, allocator, line[0 .. 9 + suffix.len]);
}

fn emitGbaPair(out: *std.ArrayList(u8), allocator: std.mem.Allocator, a: []const u8, b: []const u8) !void {
    var digits: [16]u8 = undefined;
    const total = a.len + b.len;
    @memcpy(digits[0..a.len], a);
    @memcpy(digits[a.len..total], b);
    try emitGbaDigits(out, allocator, digits[0..total]);
}

/// Normalizes one non-VBA GBA code line. Contiguous digits are grouped every 16
/// (`XXXXXXXX XXXXXXXX`) or, when the total is a multiple of 12, every 12
/// (`XXXXXXXX XXXX`). Mixed 16- and 12-digit codes separated by spaces or `+`
/// (for example `AAAAAAAA BBBBBBBB+82000000 0001`) are parsed per hex run.
/// Anything unrecognizable is passed through trimmed so the core reports the
/// parse error.
fn appendGbaCodeLine(out: *std.ArrayList(u8), allocator: std.mem.Allocator, line: []const u8) !void {
    var total: usize = 0;
    for (line) |c| {
        if (std.ascii.isHex(c)) {
            total += 1;
        } else if (c != ' ' and c != '\t' and c != '+') {
            try pushCheatLine(out, allocator, line);
            return;
        }
    }
    if (total == 0) return;
    if (total % 16 == 0 or total % 12 == 0) {
        const chunk: usize = if (total % 16 == 0) 16 else 12;
        var digits: std.ArrayList(u8) = .empty;
        defer digits.deinit(allocator);
        for (line) |c| {
            if (std.ascii.isHex(c)) try digits.append(allocator, c);
        }
        var at: usize = 0;
        while (at < total) : (at += chunk) try emitGbaDigits(out, allocator, digits.items[at .. at + chunk]);
        return;
    }
    var runs: std.ArrayList([]const u8) = .empty;
    defer runs.deinit(allocator);
    var tokens = std.mem.tokenizeAny(u8, line, " \t+");
    while (tokens.next()) |token| try runs.append(allocator, token);
    var staging: std.ArrayList(u8) = .empty;
    defer staging.deinit(allocator);
    var idx: usize = 0;
    var offset: usize = 0;
    var ok = true;
    while (idx < runs.items.len) {
        const remain = runs.items[idx][offset..];
        if (remain.len == 16 or remain.len == 12) {
            try emitGbaDigits(&staging, allocator, remain);
            idx += 1;
            offset = 0;
        } else if (remain.len == 8) {
            if (idx + 1 >= runs.items.len) {
                ok = false;
                break;
            }
            const next = runs.items[idx + 1];
            if (next.len == 8 or next.len == 4) {
                try emitGbaPair(&staging, allocator, remain, next);
                idx += 2;
                offset = 0;
            } else if (next.len > 8) {
                try emitGbaPair(&staging, allocator, remain, next[0..8]);
                idx += 1;
                offset = 8;
            } else {
                ok = false;
                break;
            }
        } else if (remain.len > 16 and remain.len % 16 == 0) {
            var at: usize = 0;
            while (at < remain.len) : (at += 16) try emitGbaDigits(&staging, allocator, remain[at .. at + 16]);
            idx += 1;
            offset = 0;
        } else if (remain.len > 12 and remain.len % 12 == 0) {
            var at: usize = 0;
            while (at < remain.len) : (at += 12) try emitGbaDigits(&staging, allocator, remain[at .. at + 12]);
            idx += 1;
            offset = 0;
        } else {
            ok = false;
            break;
        }
    }
    if (!ok or offset != 0) {
        try pushCheatLine(out, allocator, line);
        return;
    }
    var chunks = std.mem.tokenizeScalar(u8, staging.items, '\n');
    while (chunks.next()) |chunk| try pushCheatLine(out, allocator, chunk);
}

/// Normalizes one GBA libretro code string: strips spaces and `+`, splits every
/// 16 hex digits into `XXXXXXXX XXXXXXXX` and every 12 (8+4) into
/// `XXXXXXXX XXXX`, and keeps VBA `AAAAAAAA:VV` codes verbatim.
fn appendGbaCheats(out: *std.ArrayList(u8), allocator: std.mem.Allocator, code: []const u8) !void {
    var lines = std.mem.tokenizeAny(u8, code, "\r\n");
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t");
        if (line.len == 0) continue;
        if (std.mem.indexOfScalar(u8, line, ':') != null) {
            // VBA lines may still be packed with `+` or whitespace.
            var tokens = std.mem.tokenizeAny(u8, line, "+ \t");
            while (tokens.next()) |token| {
                const trimmed = std.mem.trim(u8, token, "\r\n");
                if (trimmed.len == 0) continue;
                if (std.mem.indexOfScalar(u8, trimmed, ':') != null) {
                    try pushCheatLine(out, allocator, trimmed);
                } else {
                    try appendGbaCodeLine(out, allocator, trimmed);
                }
            }
            continue;
        }
        try appendGbaCodeLine(out, allocator, line);
    }
}

/// Normalizes a GB libretro code string: `+`/newline/whitespace separate codes;
/// `XXX-XXX-XXX` and 8-digit forms (and `AAA:VV` / `AAAAAA-VV`) are preserved;
/// long contiguous hex runs split into 8-digit codes and 9 hex digits become
/// `XXX-XXX-XXX`.
fn appendGbCheats(out: *std.ArrayList(u8), allocator: std.mem.Allocator, code: []const u8) !void {
    var tokens = std.mem.tokenizeAny(u8, code, "+ \t\r\n");
    while (tokens.next()) |raw| {
        const token = std.mem.trim(u8, raw, " \t\r\n");
        if (token.len == 0) continue;
        if (std.mem.indexOfAny(u8, token, ":-") != null) {
            try pushCheatLine(out, allocator, token);
            continue;
        }
        if (!allHex(token)) {
            try pushCheatLine(out, allocator, token);
            continue;
        }
        if (token.len == 9) {
            var line: [11]u8 = undefined;
            @memcpy(line[0..3], token[0..3]);
            line[3] = '-';
            @memcpy(line[4..7], token[3..6]);
            line[7] = '-';
            @memcpy(line[8..11], token[6..9]);
            try pushCheatLine(out, allocator, &line);
        } else if (token.len > 8 and token.len % 8 == 0) {
            var at: usize = 0;
            while (at < token.len) : (at += 8) try pushCheatLine(out, allocator, token[at .. at + 8]);
        } else {
            try pushCheatLine(out, allocator, token);
        }
    }
}

/// Converts a libretro `retro_cheat_set` code string into newline-separated
/// lines accepted by `miyu_cheat_add`. The caller owns the returned
/// NUL-terminated buffer.
pub fn normalizeCheatCodes(allocator: std.mem.Allocator, platform: CheatPlatform, code: []const u8) ![:0]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    switch (platform) {
        .gba => try appendGbaCheats(&out, allocator, code),
        .gb => try appendGbCheats(&out, allocator, code),
    }
    return out.toOwnedSliceSentinel(allocator, 0);
}

test "libretro pad mapping covers every Miyu key bit" {
    const Mock = struct {
        var pressed: u16 = 0;
        fn input(_: c_uint, device: c_uint, _: c_uint, id: c_uint) callconv(.c) i16 {
            _ = device;
            for (key_bindings) |binding| {
                if (binding.retro_id == id) return if (pressed & binding.miyu_mask != 0) 1 else 0;
            }
            return 0;
        }
    };
    try std.testing.expectEqual(@as(u16, 0), readKeyMask(&Mock.input));
    var all: u16 = 0;
    for (key_bindings) |binding| {
        Mock.pressed = binding.miyu_mask;
        try std.testing.expectEqual(binding.miyu_mask, readKeyMask(&Mock.input));
        all |= binding.miyu_mask;
    }
    try std.testing.expectEqual(@as(u16, 0x3ff), all);
    Mock.pressed = 0x3ff;
    try std.testing.expectEqual(@as(u16, 0x3ff), readKeyMask(&Mock.input));
}

test "libretro bitmask input maps joypad bits in one query" {
    const Mock = struct {
        var queries: u32 = 0;
        var mask: i16 = 0;
        fn input(_: c_uint, device: c_uint, _: c_uint, id: c_uint) callconv(.c) i16 {
            _ = device;
            queries += 1;
            if (id == joypad_mask_id) return mask;
            return 0;
        }
    };
    Mock.mask = 0;
    Mock.queries = 0;
    try std.testing.expectEqual(@as(u16, 0), readJoypadMask(&Mock.input));
    try std.testing.expectEqual(@as(u32, 1), Mock.queries);
    var all: u16 = 0;
    for (key_bindings) |binding| {
        const bit: u16 = @as(u16, 1) << @intCast(binding.retro_id);
        try std.testing.expectEqual(binding.miyu_mask, joypadMaskToKeyMask(bit));
        Mock.mask = @bitCast(bit);
        try std.testing.expectEqual(binding.miyu_mask, joypadMaskToKeyMask(readJoypadMask(&Mock.input)));
        all |= binding.miyu_mask;
    }
    try std.testing.expectEqual(@as(u16, 0x3ff), all);
    // Bits 0..9 cover A/B/Select/Start/dpad; bit 9 is X (unmapped).
    try std.testing.expectEqual(@as(u16, 0x0ff), joypadMaskToKeyMask(0x03ff));
    // A is joypad id 8; R and L live at ids 11 and 10 (bits 10 and 11).
    try std.testing.expectEqual(@as(u16, 0x3ff), joypadMaskToKeyMask(0x0dff));
    // Y(1), X(9), L3(14) and R3(15) are not Miyu key bits.
    try std.testing.expectEqual(@as(u16, 0), joypadMaskToKeyMask(0x8202));
    Mock.mask = @bitCast(@as(u16, 0x8202));
    try std.testing.expectEqual(@as(u16, 0), joypadMaskToKeyMask(readJoypadMask(&Mock.input)));
}

test "libretro BGR555 conversion to XRGB8888 and RGB565" {
    try std.testing.expectEqual(@as(u32, 0xff000000), bgr555ToXrgb(0));
    try std.testing.expectEqual(@as(u32, 0xffff0000), bgr555ToXrgb(0x001f));
    try std.testing.expectEqual(@as(u32, 0xff00ff00), bgr555ToXrgb(0x03e0));
    try std.testing.expectEqual(@as(u32, 0xff0000ff), bgr555ToXrgb(0x7c00));
    try std.testing.expectEqual(@as(u32, 0xffffffff), bgr555ToXrgb(0x7fff));
    try std.testing.expectEqual(@as(u32, 0xff848484), bgr555ToXrgb((16 << 10) | (16 << 5) | 16));
    try std.testing.expectEqual(@as(u16, 0x0000), bgr555ToRgb565(0));
    try std.testing.expectEqual(@as(u16, 0xf800), bgr555ToRgb565(0x001f));
    try std.testing.expectEqual(@as(u16, 0x07e0), bgr555ToRgb565(0x03e0));
    try std.testing.expectEqual(@as(u16, 0x001f), bgr555ToRgb565(0x7c00));
    try std.testing.expectEqual(@as(u16, 0xffff), bgr555ToRgb565(0x7fff));
    try std.testing.expectEqual(@as(u16, 0x8430), bgr555ToRgb565((16 << 10) | (16 << 5) | 16));
}

test "libretro slice conversions match the scalar helpers" {
    var src: [64]u16 = undefined;
    var xrgb: [64]u32 = undefined;
    var rgb565: [64]u16 = undefined;
    for (&src, 0..) |*p, i| p.* = @truncate(i * 1031 + 7);
    convertBgr555ToXrgb(&src, &xrgb);
    convertBgr555ToRgb565(&src, &rgb565);
    for (src, 0..) |p, i| {
        try std.testing.expectEqual(bgr555ToXrgb(p), xrgb[i]);
        try std.testing.expectEqual(bgr555ToRgb565(p), rgb565[i]);
    }
    var all: [65536]u16 = undefined;
    var out_x: [65536]u32 = undefined;
    var out_5: [65536]u16 = undefined;
    for (&all, 0..) |*p, i| p.* = @truncate(i);
    convertBgr555ToXrgb(&all, &out_x);
    convertBgr555ToRgb565(&all, &out_5);
    for (all, 0..) |p, i| {
        try std.testing.expectEqual(bgr555ToXrgb(p), out_x[i]);
        try std.testing.expectEqual(bgr555ToRgb565(p), out_5[i]);
    }
}

test "libretro low-pass filter matches mGBA 16.16 fixed point" {
    try std.testing.expectEqual(@as(i32, 39321), lowPassFactor(60));
    try std.testing.expectEqual(@as(i32, 0x10000 - 39321), @as(i32, 0x10000) - lowPassFactor(60));
    try std.testing.expectEqual(@as(i32, 3276), lowPassFactor(5));
    try std.testing.expectEqual(@as(i32, 62259), lowPassFactor(95));
    try std.testing.expectEqual(@as(i32, 0x10000), lowPassFactor(100));
    try std.testing.expectEqual(@as(i32, 0x10000), lowPassFactor(500));

    const range: u32 = 60;
    const factor_a: i64 = lowPassFactor(range);
    const factor_b: i64 = 0x10000 - factor_a;
    const input = [_][2]i16{ .{ 10000, -10000 }, .{ 20000, 5000 }, .{ -30000, 32767 }, .{ 1234, -4321 } };
    var filtered = input;
    var filter = LowPassFilter{};
    filter.apply(&filtered, range);
    var left: i64 = 0;
    var right: i64 = 0;
    for (input, 0..) |frame, i| {
        left = (left * factor_a + @as(i64, frame[0]) * factor_b) >> 16;
        right = (right * factor_a + @as(i64, frame[1]) * factor_b) >> 16;
        try std.testing.expectEqual(@as(i16, @truncate(left)), filtered[i][0]);
        try std.testing.expectEqual(@as(i16, @truncate(right)), filtered[i][1]);
    }
    try std.testing.expectEqual(@as(i32, @intCast(left)), filter.left);
    try std.testing.expectEqual(@as(i32, @intCast(right)), filter.right);
    try std.testing.expectEqual(@as(i16, 4000), filtered[0][0]);
    try std.testing.expectEqual(@as(i16, -4001), filtered[0][1]);

    // State carries across calls; reset restores a fresh filter.
    var tail = [_][2]i16{.{ 4321, -1234 }};
    filter.apply(&tail, range);
    const expected_left = (left * factor_a + @as(i64, 4321) * factor_b) >> 16;
    const expected_right = (right * factor_a + @as(i64, -1234) * factor_b) >> 16;
    try std.testing.expectEqual(@as(i16, @truncate(expected_left)), tail[0][0]);
    try std.testing.expectEqual(@as(i16, @truncate(expected_right)), tail[0][1]);
    filter.reset();
    try std.testing.expectEqual(@as(i32, 0), filter.left);
    try std.testing.expectEqual(@as(i32, 0), filter.right);
    var fresh = [_][2]i16{.{ 4321, -1234 }};
    var fresh_filter = LowPassFilter{};
    fresh_filter.apply(&fresh, range);
    var reset_tail = [_][2]i16{.{ 4321, -1234 }};
    filter.apply(&reset_tail, range);
    try std.testing.expectEqualSlices(i16, &fresh[0], &reset_tail[0]);
    // 0% passes samples through untouched (factorB = 0x10000 puts nothing on prev).
    var bypass = [_][2]i16{.{ 1000, -1000 }};
    var bypass_filter = LowPassFilter{};
    bypass_filter.apply(&bypass, 0);
    try std.testing.expectEqual(@as(i16, 1000), bypass[0][0]);
    try std.testing.expectEqual(@as(i16, -1000), bypass[0][1]);
}

test "libretro solar sensor conversion matches mGBA GBA_LUX_LEVELS" {
    try std.testing.expectEqual(@as(u8, 0xFF - 0x16), solarLightForLevel(0));
    try std.testing.expectEqual(@as(u8, 0xFF - (0x16 + 5)), solarLightForLevel(1));
    try std.testing.expectEqual(@as(u8, 0xFF - (0x16 + 42)), solarLightForLevel(5));
    try std.testing.expectEqual(@as(u8, 0xFF - (0x16 + 183)), solarLightForLevel(10));
    try std.testing.expectEqual(solarLightForLevel(10), solarLightForLevel(200));
    try std.testing.expectEqual(@as(u8, 0xFF), solarLightForLux(0));
    try std.testing.expectEqual(@as(u8, 0xFF - 8), solarLightForLux(1));
    try std.testing.expectEqual(@as(u8, 0xFF - 16), solarLightForLux(8));
    try std.testing.expectEqual(@as(u8, 0), solarLightForLux(1.0e12));
    try std.testing.expectEqual(@as(u8, 0xFF), solarLightForLux(-5));
    try std.testing.expectEqual(@as(u8, 0xFF), solarLightForLux(std.math.nan(f32)));
    try std.testing.expectEqual(@as(u8, 0xFF), solarLightForLux(std.math.inf(f32)));
}

test "libretro tilt and gyro sensor conversion clamps to mGBA raw ranges" {
    try std.testing.expectEqual(@as(u16, 0x3A0), tiltRawX(0));
    try std.testing.expectEqual(@as(u16, 0x3A0), tiltRawY(0));
    try std.testing.expectEqual(@as(u16, 0x3A0 - 71), tiltRawX(1.0));
    try std.testing.expectEqual(@as(u16, 0x3A0 - 71), tiltRawY(-1.0));
    try std.testing.expectEqual(@as(u16, 0x3A0 + 72), tiltRawX(-1.0));
    try std.testing.expectEqual(@as(u16, 0x3A0 + 72), tiltRawY(1.0));
    try std.testing.expectEqual(@as(u16, 0x700), gyroRateZ(0));
    try std.testing.expectEqual(@as(u16, 0x700 - 263), gyroRateZ(1.0));
    try std.testing.expectEqual(@as(u16, 0x700 + 262), gyroRateZ(-1.0));
    try std.testing.expectEqual(tiltRawX(1.0), tiltRawX(1.0e9));
    try std.testing.expectEqual(tiltRawX(1.0), tiltRawX(std.math.inf(f32)));
    try std.testing.expectEqual(tiltRawX(-1.0), tiltRawX(-1.0e9));
    try std.testing.expectEqual(gyroRateZ(1.0), gyroRateZ(1.0e9));
    try std.testing.expectEqual(gyroRateZ(0), gyroRateZ(std.math.nan(f32)));
}

test "libretro cheat normalization formats GBA code strings" {
    const allocator = std.testing.allocator;
    const cases = [_]struct { input: []const u8, expected: []const u8 }{
        .{ .input = "AAAAAAAA BBBBBBBB", .expected = "AAAAAAAA BBBBBBBB" },
        .{ .input = "AAAAAAAABBBBBBBB", .expected = "AAAAAAAA BBBBBBBB" },
        .{ .input = "AAAAAAAA+BBBBBBBB", .expected = "AAAAAAAA BBBBBBBB" },
        .{ .input = "  AAAAAAAA   BBBBBBBB  ", .expected = "AAAAAAAA BBBBBBBB" },
        .{ .input = "82000000 0001", .expected = "82000000 0001" },
        .{ .input = "82000000+0001", .expected = "82000000 0001" },
        .{ .input = "82000000 0001+82000010 0002", .expected = "82000000 0001\n82000010 0002" },
        .{ .input = "AAAAAAAA BBBBBBBB\nCCCCCCCC DDDDDDDD", .expected = "AAAAAAAA BBBBBBBB\nCCCCCCCC DDDDDDDD" },
        .{ .input = "AAAAAAAA BBBBBBBB+CCCCCCCC DDDDDDDD", .expected = "AAAAAAAA BBBBBBBB\nCCCCCCCC DDDDDDDD" },
        .{ .input = "AAAAAAAA BBBBBBBB+82000000 0001", .expected = "AAAAAAAA BBBBBBBB\n82000000 0001" },
        .{ .input = "82000000 0001+AAAAAAAA BBBBBBBB", .expected = "82000000 0001\nAAAAAAAA BBBBBBBB" },
        .{ .input = "82000000 0001 82000010 0002", .expected = "82000000 0001\n82000010 0002" },
        .{ .input = "12345678:0001", .expected = "12345678:0001" },
        .{ .input = "12345678:0001+87654321:0002", .expected = "12345678:0001\n87654321:0002" },
        .{ .input = "12345678:0001\n87654321:0002", .expected = "12345678:0001\n87654321:0002" },
        .{ .input = "   \n+  ", .expected = "" },
        .{ .input = "GGGGGGGG GGGGGGGG", .expected = "GGGGGGGG GGGGGGGG" },
    };
    for (cases) |case| {
        const got = try normalizeCheatCodes(allocator, .gba, case.input);
        defer allocator.free(got);
        try std.testing.expectEqualStrings(case.expected, got);
    }
}

test "libretro cheat normalization keeps GB code shapes" {
    const allocator = std.testing.allocator;
    const cases = [_]struct { input: []const u8, expected: []const u8 }{
        .{ .input = "ABC-DEF-123", .expected = "ABC-DEF-123" },
        .{ .input = "01ABCDEF", .expected = "01ABCDEF" },
        .{ .input = "01ABCDEF+89ABCDEF", .expected = "01ABCDEF\n89ABCDEF" },
        .{ .input = "01ABCDEF\n89ABCDEF", .expected = "01ABCDEF\n89ABCDEF" },
        .{ .input = "ABC-DEF-123+456-789-ABC", .expected = "ABC-DEF-123\n456-789-ABC" },
        .{ .input = "0123456789ABCDEF", .expected = "01234567\n89ABCDEF" },
        .{ .input = "ABCDEF123", .expected = "ABC-DEF-123" },
        .{ .input = "123:45", .expected = "123:45" },
        .{ .input = "123456-VV", .expected = "123456-VV" },
        .{ .input = " +  \n ", .expected = "" },
    };
    for (cases) |case| {
        const got = try normalizeCheatCodes(allocator, .gb, case.input);
        defer allocator.free(got);
        try std.testing.expectEqualStrings(case.expected, got);
    }
}
