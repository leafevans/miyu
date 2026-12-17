// SPDX-License-Identifier: MPL-2.0
//! Per-pixel capture of simple mode 2-4 scanlines.
//!
//! Text, windowed, blended and sprite scenes are composed whole at HBlank from
//! the state of that moment. Simple bitmap and affine-tile scenes (modes 2-4,
//! BG layers only, no OBJ, window, mosaic or color-effect mode) instead sample
//! VRAM, DISPCNT and the affine matrix at each pixel's fetch dot, so HBlank DMA
//! and mid-line register writes only reach pixels fetched after them, as on
//! hardware. The cursor lives in `video.cache`: `begin` arms it when a visible
//! line starts and `advance` drains pixels as the machine dot reaches each
//! fetch cycle.
const std = @import("std");
const background = @import("background.zig");
const cache = @import("cache.zig");

// IO byte offsets read here: DISPCNT and its high byte of layer enables, the
// BLDCNT effect mode, BG2/BG3 control and the BG2 affine matrix.
const dispcnt = 0x00;
const dispcnt_hi = 0x01;
const bg2_control = 0x0c;
const bg3_control = 0x0e;
const bg2_pa = 0x20;
const bg2_pc = 0x24;
const bldcnt = 0x50;

/// Arms per-pixel capture for visible line `y` when it starts in a simple
/// bitmap/affine scene. Other lines are composed at HBlank instead.
pub fn begin(bus: anytype, y: usize) void {
    const step = captureStep(bus) orelse return;
    bus.video_cache.refreshPalette(&bus.palette);
    // Modes 3-4 read VRAM at the third cycle of each four-cycle pixel group,
    // dots 35 + 4x; a mode 2 affine pixel is fetched every two cycles from dot
    // 32. Mid-line DMA writes are ordered against those actual bus accesses.
    bus.video_cache.beginCapture(@intCast(y), step, if (step == 4) 35 else 32);
}

/// Returns the dot spacing between captured pixels, or null when the line is
/// not a plain BG-only mode 2-4 scene.
fn captureStep(bus: anytype) ?u8 {
    const io = &bus.io;
    if (io[dispcnt] & 0x80 != 0) return null; // forced blank
    const mode = io[dispcnt] & 7;
    if (mode < 2 or mode > 4) return null;
    // Only BG layers may be active: no OBJ or windows, no color-effect mode,
    // and no mosaic on a layer the mode samples (BG2, plus BG3 in mode 2).
    if (io[dispcnt_hi] & 0xf0 != 0 or io[bldcnt] & 0xc0 != 0) return null;
    if (io[bg2_control] & 0x40 != 0) return null;
    if (mode == 2 and io[bg3_control] & 0x40 != 0) return null;
    return if (mode == 2) 2 else 4;
}

/// Advances the pixel currently being captured up to the machine's dot. A
/// pixel is sampled once its fetch dot (32 + step*x) has been reached, using
/// the VRAM, layer enables and affine reference valid at that moment. The line
/// is abandoned if the scene stops being a simple mode 2-4 screen; the normal
/// HBlank compose then draws it instead.
pub fn advance(bus: anytype) void {
    const video_cache = &bus.video_cache;
    const y = video_cache.capture_line;
    if (y == 0xff) return;
    const step = captureStep(bus) orelse {
        video_cache.capture_line = 0xff;
        return;
    };
    if (step != video_cache.capture_step) {
        video_cache.capture_line = 0xff;
        return;
    }
    const row: *[240]u16 = bus.pixels[@as(usize, y) * 240 ..][0..240];
    while (video_cache.capture_next < 240 and video_cache.capture_dot <= bus.dot) {
        const x: usize = video_cache.capture_next;
        row[x] = samplePixel(bus, y, x);
        video_cache.capture_next += 1;
        video_cache.capture_dot +%= video_cache.capture_step;
    }
    if (video_cache.capture_next == 240) {
        video_cache.capture_line = 0xff;
        video_cache.captured_line = y;
    }
}

/// Samples one pixel of a simple mode 2-4 line at its fetch cycle.
fn samplePixel(bus: anytype, y: usize, x: usize) u16 {
    const io = &bus.io;
    const backdrop = cache.backdrop(bus);
    const mode = io[dispcnt] & 7;
    if (mode == 2) return sampleMode2(bus, x, y, backdrop);
    // Modes 3 and 4 draw with BG2's direct bitmap and affine matrix.
    if (io[dispcnt_hi] & 4 == 0) return backdrop;
    const origin = bus.affine.origin[0];
    const pa: i32 = std.mem.readInt(i16, io[bg2_pa..][0..2], .little);
    const pc: i32 = std.mem.readInt(i16, io[bg2_pc..][0..2], .little);
    const fx = @as(i32, origin[0]) + @as(i32, @intCast(x)) * pa;
    const fy = @as(i32, origin[1]) + @as(i32, @intCast(x)) * pc;
    // Negative fixed-point references bitcast to huge unsigned coordinates
    // and fail the bitmap bounds check below.
    const u = @as(u32, @bitCast(fx)) >> 8;
    const v = @as(u32, @bitCast(fy)) >> 8;
    if (u >= 240 or v >= 160) return backdrop;
    if (mode == 3) {
        const offset: usize = @intCast(v * 480 + u * 2);
        return std.mem.readInt(u16, bus.vram[offset..][0..2], .little) & cache.color_mask;
    }
    const page: usize = if (io[dispcnt] & 16 != 0) 0xa000 else 0;
    const index: usize = bus.vram[page + @as(usize, @intCast(v * 240 + u))];
    if (index == 0) return backdrop;
    return cache.color(bus, index);
}

/// Mode 2 pixel: BG2 and BG3 affine tiles compete by priority, and BG2 wins
/// equal priorities because it is the lower-numbered layer.
fn sampleMode2(bus: anytype, x: usize, y: usize, backdrop: u16) u16 {
    const io = &bus.io;
    var best: ?u16 = null;
    var best_priority: u8 = 4;
    if (io[dispcnt_hi] & 4 != 0) {
        if (background.sample(bus, 2, 2, x, y)) |color| {
            best = color;
            best_priority = io[8] & 3;
        }
    }
    if (io[dispcnt_hi] & 8 != 0) {
        if (background.sample(bus, 2, 3, x, y)) |color| {
            const priority = io[10] & 3;
            if (best == null or priority < best_priority) {
                best = color;
                best_priority = priority;
            }
        }
    }
    return best orelse backdrop;
}
