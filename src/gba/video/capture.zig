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
    // While the affine layer-enable pipeline is mid-transition, let the normal
    // HBlank compose path handle the delay; per-pixel sampling must not re-arm
    // capture every line while `pipelineBusy` would keep the composed path busy.
    if (bus.affine.pipelineBusy()) return null;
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
/// pixel is sampled once its fetch dot (32 + 2*x in mode 2, 35 + 4*x in modes
/// 3-4) has been reached, using
/// the VRAM, layer enables and affine reference valid at that moment. The line
/// is abandoned if the scene stops being a simple mode 2-4 screen; the normal
/// HBlank compose then draws it instead.
pub fn advance(bus: anytype) void {
    // Called on every timing tick; keep the common idle-line check (no
    // capture armed, e.g. VBlank or non-bitmap scenes) out of line so the
    // function has no heavy prologue when there is nothing to drain.
    const y = bus.video_cache.capture_line;
    if (y == 0xff) return;
    advanceCapture(bus, y);
}

noinline fn advanceCapture(bus: anytype, y: u8) void {
    const video_cache = &bus.video_cache;
    const step = captureStep(bus) orelse {
        video_cache.capture_line = 0xff;
        return;
    };
    if (step != video_cache.capture_step) {
        video_cache.capture_line = 0xff;
        return;
    }
    const start: usize = video_cache.capture_next;
    if (start >= 240 or video_cache.capture_dot > bus.dot) return;
    // Every pixel whose fetch dot the machine clock has reached is due; a
    // normal HBlank tick drains the rest of the line in one span.
    const step_shift: u5 = if (step == 4) 2 else 1;
    const reached = @as(u32, bus.dot - video_cache.capture_dot) >> step_shift;
    const count: usize = @min(240 - start, @as(usize, reached) + 1);
    const row: *[240]u16 = bus.pixels[@as(usize, y) * 240 ..][0..240];
    captureSpan(bus, y, start, count, row);
    video_cache.capture_next = @intCast(start + count);
    video_cache.capture_dot +%= @intCast(count * step);
    if (video_cache.capture_next == 240) {
        video_cache.capture_line = 0xff;
        video_cache.captured_line = y;
    }
}

/// Samples `count` pixels starting at `start` of a simple mode 2-4 line. The
/// line-invariant state (mode, backdrop, affine origin and matrix) is read
/// once; only VRAM and layer enables could have changed since the last tick.
noinline fn captureSpan(bus: anytype, y: usize, start: usize, count: usize, row: *[240]u16) void {
    const io = &bus.io;
    const backdrop = cache.backdrop(bus);
    const mode = io[dispcnt] & 7;
    if (mode == 2) {
        for (start..start + count) |x| row[x] = sampleMode2(bus, x, y, backdrop);
        return;
    }
    // Modes 3 and 4 draw with BG2's direct bitmap and affine matrix.
    if (io[dispcnt_hi] & 4 == 0) {
        @memset(row[start .. start + count], backdrop);
        return;
    }
    const origin = bus.affine.origin[0];
    const pa: i32 = std.mem.readInt(i16, io[bg2_pa..][0..2], .little);
    const pc: i32 = std.mem.readInt(i16, io[bg2_pc..][0..2], .little);
    if (mode == 3) {
        // The overwhelmingly common identity orientation (PA=1.0, PC=0) maps
        // pixel x to a fixed destination row and consecutive source columns.
        if (pa == 256 and pc == 0 and origin[0] >= 0) {
            const v = @as(u32, @bitCast(@as(i32, origin[1]))) >> 8;
            const end = start + count;
            if (v >= 160) {
                @memset(row[start..end], backdrop);
                return;
            }
            // With a non-negative X reference and PA = 1.0, screen column x
            // samples bitmap column first_col + x: columns below 240 are read
            // from VRAM and the rest are the backdrop. Copy the in-bounds run
            // as bitmap bytes instead of testing each pixel.
            const first_col = @as(u32, @bitCast(@as(i32, origin[0]))) >> 8;
            const base: usize = @as(usize, @intCast(v)) * 480;
            if (first_col >= end) {
                @memset(row[start..end], backdrop);
                return;
            }
            const in_end = @min(end, 240 - @as(usize, first_col));
            if (in_end > start) {
                const first = base + (@as(usize, first_col) + start) * 2;
                background.copyPixels(row[start..in_end], bus.vram[first..]);
            }
            if (in_end < end) @memset(row[in_end..end], backdrop);
            return;
        }
        // Negative fixed-point references bitcast to huge unsigned coordinates
        // and fail the bitmap bounds check. Stepping the references by the
        // matrix avoids re-multiplying both axes for every pixel.
        var fx: i32 = @as(i32, origin[0]) + @as(i32, @intCast(start)) * pa;
        var fy: i32 = @as(i32, origin[1]) + @as(i32, @intCast(start)) * pc;
        for (start..start + count) |x| {
            const u = @as(u32, @bitCast(fx)) >> 8;
            const v = @as(u32, @bitCast(fy)) >> 8;
            row[x] = if (u < 240 and v < 160)
                std.mem.readInt(u16, bus.vram[@as(usize, v) * 480 + @as(usize, u) * 2 ..][0..2], .little) & cache.color_mask
            else
                backdrop;
            fx +%= pa;
            fy +%= pc;
        }
        return;
    }
    const page: usize = if (io[dispcnt] & 16 != 0) 0xa000 else 0;
    var fx: i32 = @as(i32, origin[0]) + @as(i32, @intCast(start)) * pa;
    var fy: i32 = @as(i32, origin[1]) + @as(i32, @intCast(start)) * pc;
    for (start..start + count) |x| {
        const u = @as(u32, @bitCast(fx)) >> 8;
        const v = @as(u32, @bitCast(fy)) >> 8;
        if (u < 240 and v < 160) {
            const index = bus.vram[page + @as(usize, v) * 240 + @as(usize, u)];
            row[x] = if (index == 0) backdrop else cache.color(bus, index);
        } else row[x] = backdrop;
        fx +%= pa;
        fy +%= pc;
    }
}

/// Mode 2 pixel: BG2 and BG3 affine tiles compete by priority, and BG2 wins
/// equal priorities because it is the lower-numbered layer.
fn sampleMode2(bus: anytype, x: usize, y: usize, backdrop: u16) u16 {
    const io = &bus.io;
    // Honour the same affine enable pipeline as composed lines: a layer enabled
    // mid-frame stays hidden for the 1-3 line delay in per-pixel capture too.
    const active = bus.affine.visibleLayers(io[dispcnt_hi] & background.layers_by_mode[2]);
    var best: ?u16 = null;
    var best_priority: u8 = 4;
    if (active & 4 != 0) {
        if (background.sample(bus, 2, 2, x, y)) |color| {
            best = color;
            best_priority = io[bg2_control] & 3;
        }
    }
    if (active & 8 != 0) {
        if (background.sample(bus, 2, 3, x, y)) |color| {
            const priority = io[bg3_control] & 3;
            if (best == null or priority < best_priority) {
                best = color;
                best_priority = priority;
            }
        }
    }
    return best orelse backdrop;
}

test "captureStep declines while the affine enable pipeline is busy" {
    const Fake = struct { io: [0x56]u8 = @splat(0), affine: background.Affine = .{} };
    var fake: Fake = .{};
    fake.io[dispcnt] = 2; // mode 2, LCD on
    fake.affine.enabled[2] = 1; // BG2 mid enable delay
    try std.testing.expect(captureStep(&fake) == null);
    fake.affine.enabled[2] = background.Affine.drawn_level;
    try std.testing.expectEqual(@as(?u8, 2), captureStep(&fake));
}

test "mode 2 capture picks the layer by BG2CNT/BG3CNT priority" {
    const Gba = @import("../../gba.zig");
    const b = try std.testing.allocator.create(Gba);
    defer std.testing.allocator.destroy(b);
    b.* = try .init(&.{ 0, 0, 0, 0 });
    // Mode 2 with BG2 and BG3 on; BG0CNT/BG1CNT name the opposite priorities so
    // reading them instead of BG2CNT/BG3CNT would let BG2 win the tie.
    b.write16(0x04000000, 0x0c02);
    b.write16(0x04000008, 0x0000); // BG0CNT priority 0
    b.write16(0x0400000a, 0x0000); // BG1CNT priority 0
    b.write16(0x0400000c, 0x0403); // BG2CNT: screen base 4, priority 3
    b.write16(0x0400000e, 0x0500); // BG3CNT: screen base 5, priority 0
    // Both affine maps select a tile whose pixel 0 is palette index 1 / 2.
    b.write16(0x06002000, 1);
    b.write16(0x06002800, 2);
    b.write16(0x06000040, 0x0001); // tile 1, row 0, index 1
    b.write16(0x06000080, 0x0002); // tile 2, row 0, index 2
    b.write16(0x05000002, 0x001f); // red
    b.write16(0x05000004, 0x7c00); // blue
    // Identity matrices and zero references for BG2 and BG3.
    b.write16(0x04000020, 0x0100);
    b.write16(0x04000026, 0x0100);
    b.write16(0x04000030, 0x0100);
    b.write16(0x04000036, 0x0100);
    begin(b, 0);
    b.dot = 800;
    advance(b);
    // BG3 has the higher priority, so its opaque pixel wins.
    try std.testing.expectEqual(@as(u16, 0x7c00), b.pixels[0]);
    try std.testing.expectEqual(@as(u16, 0), b.pixels[1]);
}
