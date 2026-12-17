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
