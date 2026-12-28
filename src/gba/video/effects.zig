// SPDX-License-Identifier: MPL-2.0
//! GBA window masking and color effects. `mask` resolves the per-pixel window
//! enable bits, and `uniformMask`/`maskRow` resolve the same 6-bit layer mask
//! for a whole scanline with the window bounds and inside/outside masks
//! hoisted out of the pixel loop. `disabled` recognizes BLDCNT states where
//! `mix` is the identity. `mix` alpha-blends or brightens and darkens the top
//! two layers into BGR555. EVA, EVB and EVY are clamped to 16 as on hardware.
const std = @import("std");
const cache = @import("cache.zig");

// IO byte offsets. WIN0 and WIN1 each have horizontal and vertical bounds;
// WININ holds their inside masks, WINOUT the outside mask and WINOBJ the
// OBJ-window mask. BLDCNT is a halfword: its low byte selects the effect mode
// and first targets, its high byte (0x51) the second targets. BLDALPHA's two
// bytes are EVA and EVB, and BLDY's low byte is EVY.
const window_h = [2]usize{ 0x40, 0x42 };
const window_v = [2]usize{ 0x44, 0x46 };
const window_inside = [2]usize{ 0x48, 0x49 };
const window_outside = 0x4a;
const window_obj = 0x4b;
const bldcnt = 0x50;
const bldcnt_hi = 0x51;
const eva = 0x52;
const evb = 0x53;
const evy = 0x54;

/// One layer competing for a pixel.
///
/// `color` is BGR555, `semi` marks a semi-transparent OBJ and `id` selects the
/// layer for BLDCNT and window tests.
pub const Layer = struct {
    color: u16,
    id: u3,
    semi: bool = false,
};

/// Layer ids used by `Layer.id` and the BLDCNT/window bit positions.
pub const obj_id: u3 = 4;
pub const backdrop_id: u3 = 5;
/// Mask bits returned by `mask`/`uniformMask`: BG0-3, OBJ, then color effects.
pub const obj_bit: u8 = 0x10;
pub const effect_bit: u8 = 0x20;
/// All drawable layers (BG0-3 and OBJ) without the effect-enabled bit.
pub const layer_bits: u8 = 0x1f;
/// Every bit of a layer mask: drawable layers plus color effects.
pub const all_bits: u8 = 0x3f;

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
    if (windows == 0) return all_bits;
    inline for (0..2) |n| {
        if (windows & (1 << n) != 0 and contains(io, window_v[n], y)) {
            return if (coversWidth(io, window_h[n])) io[window_inside[n]] & all_bits else null;
        }
    }
    // An OBJ window can still change the mask per pixel.
    if (windows & 4 != 0) return null;
    return io[window_outside] & all_bits;
}

/// Returns the 6-bit layer enable mask for a pixel: bits 0-3 for BG0-3, bit 4
/// for OBJ and bit 5 for color effects.
///
/// WIN0 takes precedence over WIN1, then the OBJ window, then WINOUT. When
/// DISPCNT enables no windows the result is `all_bits`. `obj_window` is true
/// when the OBJ layer marked this pixel as part of the OBJ window.
pub fn mask(io: []const u8, x: usize, y: usize, obj_window: bool) u8 {
    const windows = io[1] >> 5;
    if (windows == 0) return all_bits;
    inline for (0..2) |n| {
        if (windows & (1 << n) != 0 and contains(io, window_h[n], x) and contains(io, window_v[n], y)) {
            return io[window_inside[n]] & all_bits;
        }
    }
    if (windows & 4 != 0 and obj_window) return io[window_obj] & all_bits;
    return io[window_outside] & all_bits;
}

/// Resolves the 6-bit layer mask for a whole scanline, hoisting the window
/// vertical bounds and inside/outside masks out of the per-pixel loop.
pub fn maskRow(io: []const u8, y: usize, obj_window: bool, window: *const [240]bool, out: *[240]u8) void {
    const windows = io[1] >> 5;
    if (windows == 0) {
        @memset(out, all_bits);
        return;
    }
    const outside = io[window_outside] & all_bits;
    const obj_on = windows & 4 != 0 and obj_window;
    const obj_mask = io[window_obj] & all_bits;
    var on = [2]bool{ false, false };
    var start = [2]u8{ 0, 0 };
    var end = [2]u8{ 0, 0 };
    var inside = [2]u8{ 0, 0 };
    inline for (0..2) |n| {
        if (windows & (1 << n) != 0 and contains(io, window_v[n], y)) {
            on[n] = true;
            start[n] = io[window_h[n] + 1];
            end[n] = io[window_h[n]];
            inside[n] = io[window_inside[n]] & all_bits;
        }
    }
    var x: usize = 0;
    while (x < 240) : (x += 1) {
        var m = outside;
        // Window 0 takes precedence over window 1, then the OBJ window.
        if (on[0] and containsRange(start[0], end[0], x)) {
            m = inside[0];
        } else if (on[1] and containsRange(start[1], end[1], x)) {
            m = inside[1];
        } else if (obj_on and window[x]) {
            m = obj_mask;
        }
        out[x] = m;
    }
}

inline fn containsRange(start: u8, end: u8, x: usize) bool {
    if (start > end) return x >= start or x < end;
    return x >= start and x < end;
}

// EVA, EVB and EVY are 5-bit registers, but values above 16 act as 16.
fn coefficient(value: u8) u16 {
    return @min(value & 31, 16);
}

fn alpha(a: u16, b: u16, eva_weight: u16, evb_weight: u16) u16 {
    // Each 5-bit channel is weighted separately and saturates at 31.
    var result: u16 = 0;
    inline for (.{ 0, 5, 10 }) |shift| {
        const sum = ((a >> shift) & 31) * eva_weight + ((b >> shift) & 31) * evb_weight;
        result |= @as(u16, @min(sum >> 4, 31)) << shift;
    }
    return result;
}

fn brightness(color: u16, evy_weight: u16, brighten: bool) u16 {
    // EVY scales the distance to 31 (brighten) or 0 (darken), rounding down.
    var result: u16 = 0;
    inline for (.{ 0, 5, 10 }) |shift| {
        const channel = (color >> shift) & 31;
        const delta = (if (brighten) 31 - channel else channel) * evy_weight >> 4;
        result |= (if (brighten) channel + delta else channel - delta) << shift;
    }
    return result;
}

/// Returns the BLDCNT color-effect mode: 0 off, 1 alpha blend, 2/3 brightness.
pub fn blendMode(io: []const u8) u2 {
    return @truncate(io[bldcnt] >> 6);
}

/// Reports whether BLDCNT selects no effect mode and names no second target,
/// so `mix` would return the top color unchanged.
pub fn disabled(io: []const u8) bool {
    return blendMode(io) == 0 and io[bldcnt_hi] & 0x3f == 0;
}

/// Composes `top` over `below` and returns the BGR555 pixel to display.
///
/// `enabled` is the color-effect bit `mask` produced for this pixel, and `top`
/// must still be a BLDCNT first target. A semi-transparent OBJ forces alpha
/// even where a window disables effects; two OBJ layers never alpha-blend with
/// each other. BLDCNT modes 2 and 3 brighten and darken `top` with EVY.
pub fn mix(io: []const u8, top: Layer, below: ?Layer, enabled: bool) u16 {
    const color = top.color & cache.color_mask;
    const first = enabled and io[bldcnt] & (@as(u8, 1) << top.id) != 0;
    // A semi-transparent OBJ is always a 1st target regardless of BLDCNT bit 4,
    // so brightness modes still apply unless a 2nd-target pixel below wins with
    // semi-transparency (handled by the alpha branch above).
    const implicit_first = enabled and top.id == obj_id and top.semi;
    const mode = blendMode(io);
    // A semi-transparent OBJ forces alpha even when the window disables effects.
    if ((top.id == obj_id and top.semi) or (first and mode == 1)) {
        if (below) |back| {
            // Two OBJ layers do not alpha-blend with each other.
            if (!(top.id == obj_id and back.id == obj_id) and io[bldcnt_hi] & (@as(u8, 1) << back.id) != 0) {
                return alpha(color, back.color, coefficient(io[eva]), coefficient(io[evb]));
            }
        }
    }
    if ((first or implicit_first) and mode >= 2) return brightness(color, coefficient(io[evy]), mode == 2);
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

test "semi-transparent OBJ is an implicit first target for brightness" {
    var io: [0x56]u8 = @splat(0);
    io[0x50] = 0x80; // mode 2 (brightness increase), OBJ first-target bit clear
    io[0x54] = 16; // EVY 16/16
    const top = Layer{ .color = 0x001f, .id = obj_id, .semi = true };
    // No second target below: brightness applies despite BLDCNT bit 4 being clear.
    try expectEqual(@as(u16, 0x7fff), mix(&io, top, null, true));
    try expectEqual(@as(u16, 0x7fff), mix(&io, top, Layer{ .color = 0, .id = backdrop_id }, true));
    // A 2nd-target backdrop below wins with alpha blending; brightness is suppressed.
    io[0x51] = 1 << backdrop_id;
    io[0x52] = 16; // EVA 16/16, EVB 0
    try expectEqual(@as(u16, 0x001f), mix(&io, top, Layer{ .color = 0x7fff, .id = backdrop_id }, true));
}

test "alpha requires both targets and saturates after adding weighted channels" {
    var io: [0x56]u8 = @splat(0);
    io[0x50..0x54].* = .{ 0x41, 0x20, 8, 8 };
    const fg: Layer = .{ .id = 0, .color = 0x801f };
    const bg: Layer = .{ .id = backdrop_id, .color = 0x7c01 };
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
    const obj: Layer = .{ .id = obj_id, .color = 31, .semi = true };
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
    const bg: Layer = .{ .id = backdrop_id, .color = 0x001f };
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

test "color effects are off only without a mode or second target" {
    var io: [0x56]u8 = @splat(0);
    try std.testing.expect(disabled(&io));
    try expectEqual(0, blendMode(&io));
    io[0x51] = 1;
    try std.testing.expect(!disabled(&io));
    io[0x51] = 0;
    io[0x50] = 0x40;
    try std.testing.expect(!disabled(&io));
    try expectEqual(1, blendMode(&io));
}

test "maskRow matches per-pixel window masks" {
    var io: [0x56]u8 = @splat(0);
    var window: [240]bool = @splat(false);
    var out: [240]u8 = undefined;
    maskRow(&io, 10, false, &window, &out);
    for (0..240) |x| try expectEqual(mask(&io, x, 10, false), out[x]);
    io[0x01] = 0xa0; // WIN0, WIN1 and OBJ window enabled
    io[0x40] = 100; // WIN0 end
    io[0x41] = 20; // WIN0 start
    io[0x44] = 50; // WIN0 vertical end
    io[0x45] = 5; // WIN0 vertical start
    io[0x48] = 0x13;
    io[0x42] = 60; // WIN1 end (wraps)
    io[0x43] = 180; // WIN1 start
    io[0x46] = 10; // WIN1 vertical end (wraps)
    io[0x47] = 30; // WIN1 vertical start
    io[0x49] = 0x07;
    io[0x4a] = 0x1d;
    io[0x4b] = 0x0f;
    for (0..240) |x| window[x] = x % 5 == 0;
    for ([_]usize{ 0, 4, 10, 30, 40, 60, 125, 180, 239 }) |y| {
        for ([_]bool{ false, true }) |obj| {
            maskRow(&io, y, obj, &window, &out);
            for (0..240) |x| {
                try expectEqual(mask(&io, x, y, obj and window[x]), out[x]);
            }
        }
    }
}
