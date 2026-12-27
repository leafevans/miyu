// SPDX-License-Identifier: MPL-2.0
//! Pure helpers for the libretro frontend adapter: pad mapping and BGR555
//! conversion to XRGB8888/RGB565. Kept separate from the exported ABI so they
//! can be unit-tested without a frontend or a loaded ROM.
const std = @import("std");

pub const RetroInputState = *const fn (port: c_uint, device: c_uint, index: c_uint, id: c_uint) callconv(.c) i16;

/// libretro joypad ids: B=0, Y=1, SELECT=2, START=3, UP=4, DOWN=5, LEFT=6,
/// RIGHT=7, A=8, X=9, L=10, R=11. Miyu's mask is A,B,Select,Start,Right,
/// Left,Up,Down,R,L (bits 0..9).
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

pub fn readKeyMask(input: RetroInputState) u16 {
    var mask: u16 = 0;
    for (key_bindings) |binding| {
        if (input(0, 1, 0, binding.retro_id) != 0) mask |= binding.miyu_mask;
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
