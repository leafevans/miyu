// SPDX-License-Identifier: MPL-2.0
//! GBA window masking and color effects. `mask` resolves the per-pixel window
//! enable bits and `mix` alpha-blends or brightens and darkens the top two
//! layers into BGR555. EVA, EVB and EVY are clamped to 16 as on hardware.
const std = @import("std");

/// One layer competing for a pixel.
///
/// `color` is BGR555, `semi` marks a semi-transparent OBJ and `id` selects the
/// layer for BLDCNT and window tests (BG0-3 are 0-3, OBJ is 4, backdrop 5).
pub const Layer = struct {
    color: u16,
    id: u3, // BG0..3, OBJ, backdrop
    semi: bool = false,
};

// Window bounds are half-open [start, end); a start above the end wraps.
fn contains(io: []const u8, reg: usize, position: usize) bool {
    const start = io[reg + 1];
    const end = io[reg];
    if (start > end) return position >= start or position < end;
    return position >= start and position < end;
}

// True when the horizontal window covers every visible pixel 0-239.
fn coversWidth(io: []const u8, reg: usize) bool {
    const start = io[reg + 1];
    const end = io[reg];
    if (start <= end) return start == 0 and end >= 240;
    return end >= 240;
}

/// Returns the layer mask shared by every visible pixel of scanline `y` when
/// the windows cannot vary across the line, or null when `mask` must be
/// evaluated per pixel.
pub fn uniformMask(io: []const u8, y: usize) ?u8 {
    const windows = io[1] >> 5;
    if (windows == 0) return 0x3f;
    if (windows & 1 != 0 and contains(io, 0x44, y)) {
        return if (coversWidth(io, 0x40)) io[0x48] & 0x3f else null;
    }
    if (windows & 2 != 0 and contains(io, 0x46, y)) {
        return if (coversWidth(io, 0x42)) io[0x49] & 0x3f else null;
    }
    // An OBJ window can still change the mask per pixel.
    if (windows & 4 != 0) return null;
    return io[0x4a] & 0x3f;
}

/// Returns the 6-bit layer enable mask for a pixel: bits 0-3 for BG0-3, bit 4
/// for OBJ and bit 5 for color effects.
///
/// WIN0 takes precedence over WIN1, then the OBJ window, then WINOUT. When
/// DISPCNT enables no windows the result is `0x3f`. `obj_window` is true when
/// the OBJ layer marked this pixel as part of the OBJ window.
pub fn mask(io: []const u8, x: usize, y: usize, obj_window: bool) u8 {
    const windows = io[1] >> 5;
    if (windows == 0) return 0x3f;
    inline for (0..2) |n| {
        if (windows & (1 << n) != 0 and contains(io, 0x40 + 2 * n, x) and contains(io, 0x44 + 2 * n, y)) {
            return io[0x48 + n] & 0x3f;
        }
    }
    if (windows & 4 != 0 and obj_window) return io[0x4b] & 0x3f;
    return io[0x4a] & 0x3f;
}

// EVA, EVB and EVY are 5-bit registers, but values above 16 act as 16.
fn coefficient(value: u8) u16 {
    return @min(value & 31, 16);
}

fn alpha(a: u16, b: u16, eva: u16, evb: u16) u16 {
    // Each 5-bit channel is weighted separately and saturates at 31.
    var result: u16 = 0;
    inline for (.{ 0, 5, 10 }) |shift| {
        const sum = ((a >> shift) & 31) * eva + ((b >> shift) & 31) * evb;
        result |= @as(u16, @min(sum >> 4, 31)) << shift;
    }
    return result;
}

fn brightness(color: u16, evy: u16, brighten: bool) u16 {
    // EVY scales the distance to 31 (brighten) or 0 (darken), rounding down.
    var result: u16 = 0;
    inline for (.{ 0, 5, 10 }) |shift| {
        const channel = (color >> shift) & 31;
        const delta = (if (brighten) 31 - channel else channel) * evy >> 4;
        result |= (if (brighten) channel + delta else channel - delta) << shift;
    }
    return result;
}

/// Composes `top` over `below` and returns the BGR555 pixel to display.
///
/// `enabled` is the color-effect bit `mask` produced for this pixel, and `top`
/// must still be a BLDCNT first target. A semi-transparent OBJ forces alpha
/// even where a window disables effects; two OBJ layers never alpha-blend with
/// each other. BLDCNT modes 2 and 3 brighten and darken `top` with EVY.
pub fn mix(io: []const u8, top: Layer, below: ?Layer, enabled: bool) u16 {
    const color = top.color & 0x7fff;
    const first = enabled and io[0x50] & (@as(u8, 1) << top.id) != 0;
    const mode = io[0x50] >> 6;
    // A semi-transparent OBJ forces alpha even when the window disables effects.
    if ((top.id == 4 and top.semi) or (first and mode == 1)) {
        if (below) |back| {
            // Two OBJ layers do not alpha-blend with each other.
            if (!(top.id == 4 and back.id == 4) and io[0x51] & (@as(u8, 1) << back.id) != 0) {
                return alpha(color, back.color, coefficient(io[0x52]), coefficient(io[0x53]));
            }
        }
    }
    if (first and mode >= 2) return brightness(color, coefficient(io[0x54]), mode == 2);
    return color;
}

const expectEqual = std.testing.expectEqual;

test "window priority, exclusive ends and reserved bits" {
    var io: [0x56]u8 = @splat(0);
    try expectEqual(0x3f, mask(&io, 0, 0, true));
    io[1] = 0xe0;
    io[0x40..0x4c].* = .{ 20, 10, 30, 0, 20, 10, 30, 0, 0xc1, 2, 4, 8 };
    try expectEqual(1, mask(&io, 10, 10, true));
    try expectEqual(2, mask(&io, 20, 10, true));
    try expectEqual(2, mask(&io, 10, 20, true));
    try expectEqual(8, mask(&io, 30, 30, true));
    try expectEqual(4, mask(&io, 30, 30, false));
    io[1] = 0x20;
    try expectEqual(4, mask(&io, 20, 20, true));
}

test "wrapping and empty window bounds" {
    var io: [0x56]u8 = @splat(0);
    io[1] = 0x20;
    io[0x40..0x46].* = .{ 5, 230, 0, 0, 8, 150 };
    io[0x48] = 1;
    try expectEqual(1, mask(&io, 230, 150, false));
    try expectEqual(1, mask(&io, 4, 7, false));
    try expectEqual(0, mask(&io, 5, 7, false));
    try expectEqual(0, mask(&io, 4, 8, false));
    io[0x41] = 5;
    try expectEqual(0, mask(&io, 5, 7, false));
}

test "alpha requires both targets and saturates after adding weighted channels" {
    var io: [0x56]u8 = @splat(0);
    io[0x50..0x54].* = .{ 0x41, 0x20, 8, 8 };
    const fg: Layer = .{ .id = 0, .color = 0x801f };
    const bg: Layer = .{ .id = 5, .color = 0x7c01 };
    try expectEqual(0x3c10, mix(&io, fg, bg, true));
    try expectEqual(31, mix(&io, fg, bg, false));
    try expectEqual(31, mix(&io, fg, null, true));
    try expectEqual(31, mix(&io, fg, .{ .id = 1, .color = 0 }, true));
    io[0x52] = 31;
    io[0x53] = 31;
    try expectEqual(0x7c1f, mix(&io, fg, bg, true));
    io[0x50] = 0x42;
    try expectEqual(31, mix(&io, fg, bg, true));
}

test "semi-transparent OBJ overrides effects only with a valid second target" {
    var io: [0x56]u8 = @splat(0);
    const obj: Layer = .{ .id = 4, .color = 31, .semi = true };
    const bg: Layer = .{ .id = 2, .color = 0x3e0 };
    io[0x50..0x55].* = .{ 0, 0x14, 8, 8, 16 };
    try expectEqual(0x1ef, mix(&io, obj, bg, false));
    io[0x50] = 0x90;
    try expectEqual(0x1ef, mix(&io, obj, bg, true));
    try expectEqual(0x7fff, mix(&io, obj, obj, true));
    try expectEqual(31, mix(&io, obj, null, false));
}

test "backdrop brightness rounds the delta down and clamps EVY" {
    var io: [0x56]u8 = @splat(0);
    const bg: Layer = .{ .id = 5, .color = 0x001f };
    io[0x50] = 0xa0;
    io[0x54] = 8;
    try expectEqual(0x3dff, mix(&io, bg, null, true));
    try expectEqual(31, mix(&io, bg, null, false));
    io[0x50] = 0xe0;
    try expectEqual(16, mix(&io, bg, null, true));
    io[0x54] = 31;
    try expectEqual(0, mix(&io, bg, null, true));
}

test "uniformMask detects full-line windows and defers partial ones" {
    var io: [0x56]u8 = @splat(0);
    try expectEqual(@as(?u8, 0x3f), uniformMask(&io, 0));
    io[1] = 0x40; // WIN1 only
    io[0x42] = 240;
    io[0x43] = 0;
    io[0x46] = 160;
    io[0x47] = 0;
    io[0x49] = 0x15;
    io[0x4a] = 0x0a;
    try expectEqual(@as(?u8, 0x15), uniformMask(&io, 159));
    try expectEqual(@as(?u8, 0x0a), uniformMask(&io, 160));
    io[1] = 0xc0; // OBJ window may still vary outside WIN1
    try expectEqual(null, uniformMask(&io, 160));
    io[1] = 0xe0; // WIN0, WIN1 and the OBJ window
    io[0x40] = 200;
    io[0x41] = 10;
    io[0x44] = 160;
    io[0x45] = 0;
    io[0x48] = 0x2a;
    try expectEqual(null, uniformMask(&io, 20));
    io[0x40] = 240;
    io[0x41] = 0;
    try expectEqual(@as(?u8, 0x2a), uniformMask(&io, 20));
}
