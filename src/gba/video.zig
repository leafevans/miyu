// SPDX-License-Identifier: MPL-2.0
//! Composites one GBA scanline into the BGR555 framebuffer from the enabled
//! backgrounds, objects, windows and color effects, or reuses a cached line
//! when nothing it depends on changed.
//!
//! Most lines are composed at their HBlank edge from the state of that moment;
//! text, windowed, blended and sprite scenes keep that fast path. Simple bitmap
//! and affine-tile scenes (modes 2-4 with BG layers only) are instead captured
//! pixel by pixel when their fetch dot (32 + 4x, or 32 + 2x in mode 2) arrives,
//! so HBlank DMA and mid-line enable writes only reach the pixels fetched after
//! them, as on hardware. The affine origin and PB/PD step are latched at dot 0,
//! and the STEREOCNT green-swap bit is sampled per output pixel, so mid-line
//! writes to either register only affect the pixels fetched after the change.
//! Layer enables written mid-frame go through the enable pipeline in `Affine`,
//! so a layer switched on while the display runs appears one to three lines
//! later, as on hardware.
const background = @import("video/background.zig");
const object = @import("video/object.zig");
const effects = @import("video/effects.zig");

/// Per-line scanline state: affine references for BG2 and BG3 plus the enable
/// pipeline and reference latches, re-exported for the bus.
pub const Affine = background.Affine;

const Plane = struct {
    id: u3,
    priority: u2,
    row: ?*const [240]u16 = null,
};
const TextPlane = struct { id: usize, priority: u2 };
const layer_mask = background.layer_mask;

/// Renders visible scanline `y` (0-159) into `bus.pixels` as 240 BGR555 pixels.
///
/// Honors forced blank, layer enables, windows, blending and the per-line
/// cache. The caller invokes it once per visible line at HBlank; it advances
/// the affine references and enable pipelines around the cached composition.
pub fn draw(bus: anytype, y: usize) void {
    const row: *[240]u16 = bus.pixels[y * 240 ..][0..240];
    const io = &bus.io;
    const mode = io[0] & 7;
    bus.affine.beginLine(y);
    const active = bus.affine.drawn(io[1] & layer_mask[mode]);
    // Usually latched at the dot-0 line boundary; the first line after reset
    // has no boundary event yet, and direct callers (unit tests) draw without
    // advancing the clock at all.
    if (bus.affine.latched_line != y) bus.affine.beginVisible(io, y);
    // A STEREOCNT change inside the line makes the result depend on the dot
    // it arrived at, so such lines are never served from or written to cache.
    const swap_active = bus.video_cache.swapActive();
    // A line whose pixels were captured at their fetch cycles must not be
    // overwritten from the end-of-line state, nor reused from the cache.
    const captured = bus.video_cache.captured_line == y;
    if (!captured and !swap_active and bus.video_cache.reuse(bus, y)) return;
    if (io[0] & 0x80 != 0) return @memset(row, 0x7fff);
    if (captured) {
        const flag = @as(u32, 1) << @intCast(y % 32);
        bus.video_cache.dirty[y / 32] |= flag;
        bus.video_cache.general[y / 32] |= flag;
    } else compose(bus, y, io, mode, active, row);
    if (swap_active) {
        timedGreenSwap(&bus.video_cache, row);
        const flag = @as(u32, 1) << @intCast(y % 32);
        bus.video_cache.dirty[y / 32] |= flag;
        bus.video_cache.general[y / 32] |= flag;
    } else if (io[2] & 1 != 0) greenSwap(row);
    bus.affine.endLine();
}

/// Arms per-pixel capture for visible line `y` when it starts in a simple
/// bitmap/affine scene: mode 2-4, BG layers only, no window, sprite, mosaic or
/// color-effect unit. Those lines sample VRAM and DISPCNT at each pixel's
/// fetch cycle, so HBlank DMA and mid-line enable writes only reach the
/// pixels fetched after them.
pub fn beginCapture(bus: anytype, y: usize) void {
    const step = captureStep(bus) orelse return;
    bus.video_cache.refreshPalette(&bus.palette);
    bus.video_cache.beginCapture(@intCast(y), step);
}

fn captureStep(bus: anytype) ?u8 {
    const io = &bus.io;
    if (io[0] & 0x80 != 0) return null;
    const mode = io[0] & 7;
    if (mode < 2 or mode > 4) return null;
    if (io[1] & 0xf0 != 0 or io[0x50] & 0xc0 != 0) return null;
    if (io[12] & 0x40 != 0) return null;
    if (mode == 2 and io[14] & 0x40 != 0) return null;
    return if (mode == 2) 2 else 4;
}

/// Advances the pixel currently being captured up to the machine's dot. Each
/// pixel is sampled when its fetch dot (32 + step*x) has been reached, using
/// the VRAM, layer enables and affine reference valid at that moment. The
/// line is aborted if the scene stops being a simple mode 2-4 screen; the
/// normal HBlank compose then draws it instead.
pub fn captureAdvance(bus: anytype) void {
    const cache = &bus.video_cache;
    const y = cache.capture_line;
    if (y == 0xff) return;
    const step = captureStep(bus) orelse {
        cache.capture_line = 0xff;
        return;
    };
    if (step != cache.capture_step) {
        cache.capture_line = 0xff;
        return;
    }
    const row: *[240]u16 = bus.pixels[@as(usize, y) * 240 ..][0..240];
    while (cache.capture_next < 240 and cache.capture_dot <= bus.dot) {
        const x: usize = cache.capture_next;
        row[x] = capturePixel(bus, @intCast(y), x);
        cache.capture_next += 1;
        cache.capture_dot +%= cache.capture_step;
    }
    if (cache.capture_next == 240) {
        cache.capture_line = 0xff;
        cache.captured_line = y;
    }
}

/// Samples one pixel of a simple mode 2-4 line at its fetch cycle.
fn capturePixel(bus: anytype, y: usize, x: usize) u16 {
    const io = &bus.io;
    const backdrop = @as(u16, bus.palette[0]) | (@as(u16, bus.palette[1] & 127) << 8);
    const mode = io[0] & 7;
    if (mode == 2) {
        var best: ?u16 = null;
        var best_prio: u8 = 4;
        if (io[1] & 4 != 0) {
            if (background.sample(bus, 2, 2, x, y)) |color| {
                best = color;
                best_prio = io[8] & 3;
            }
        }
        if (io[1] & 8 != 0) {
            if (background.sample(bus, 2, 3, x, y)) |color| {
                const prio = io[10] & 3;
                if (best == null or prio < best_prio) {
                    best = color;
                    best_prio = prio;
                }
            }
        }
        return best orelse backdrop;
    }
    // Modes 3 and 4: BG2 direct bitmap with the affine matrix applied.
    if (io[1] & 4 == 0) return backdrop;
    const origin = bus.affine.origin[0];
    const pa: i32 = @as(i16, @bitCast(@as(u16, io[0x20]) | (@as(u16, io[0x21]) << 8)));
    const pc: i32 = @as(i16, @bitCast(@as(u16, io[0x24]) | (@as(u16, io[0x25]) << 8)));
    const fx = @as(i32, origin[0]) + @as(i32, @intCast(x)) * pa;
    const fy = @as(i32, origin[1]) + @as(i32, @intCast(x)) * pc;
    const u = @as(u32, @bitCast(fx)) >> 8;
    const v = @as(u32, @bitCast(fy)) >> 8;
    if (u >= 240 or v >= 160) return backdrop;
    if (mode == 3) {
        const offset: usize = @intCast(v * 480 + u * 2);
        return (@as(u16, bus.vram[offset]) | (@as(u16, bus.vram[offset + 1]) << 8)) & 0x7fff;
    }
    const page: usize = if (io[0] & 16 != 0) 0xa000 else 0;
    const index: usize = bus.vram[page + @as(usize, @intCast(v * 240 + u))];
    if (index == 0) return backdrop;
    return @as(u16, bus.palette[index * 2]) | (@as(u16, bus.palette[index * 2 + 1] & 0x7f) << 8);
}
/// Applies the green channel swap per output pixel: hardware samples
/// STEREOCNT at the pixel fetch cycle (dot 32 + 4x), so a mid-line write only
/// affects the pixels fetched after it. Each swapped pixel takes the green
/// channel of its pair neighbour from the originally composed row.
fn timedGreenSwap(cache: anytype, row: *[240]u16) void {
    const original = row.*;
    for (row, 0..) |*pixel, x| {
        if (!cache.swapAt(@intCast(32 + 4 * x))) continue;
        pixel.* = (original[x] & 0x7c1f) | (original[x ^ 1] & 0x03e0);
    }
}

/// Swaps the five-bit green channel between adjacent pixel pairs (0-1, 2-3,
/// ...) of one completed line, as the STEREOCNT (GREENSWAP) register requests.
fn greenSwap(row: *[240]u16) void {
    var x: usize = 0;
    while (x < row.len) : (x += 2) {
        const a = row[x];
        const b = row[x + 1];
        row[x] = (a & 0x7c1f) | (b & 0x03e0);
        row[x + 1] = (b & 0x7c1f) | (a & 0x03e0);
    }
}

/// Composes one uncached, non-blank line into `row`.
fn compose(bus: anytype, y: usize, io: anytype, mode: u8, active: u8, row: *[240]u16) void {
    const backdrop: effects.Layer = .{ .id = 5, .color = bus.palette[0] | (@as(u16, bus.palette[1] & 127) << 8) };
    // Fast path when no window is enabled and BLDCNT selects no color effect.
    const simple = io[1] & 0xe0 == 0 and io[0x50] & 0xc0 == 0;
    if (simple and io[1] & 0x10 == 0) {
        if (active == 0) return @memset(row, backdrop.color);
        if (mode >= 3 and background.bitmapRow(bus, mode, row, backdrop.color)) {
            const source_y = @as(u32, @bitCast(@as(i32, bus.affine.origin[0][1]))) >> 8;
            if (source_y < (if (mode == 5) @as(u32, 128) else 160)) {
                const stride: usize = if (mode == 3) 480 else if (mode == 4) 240 else 320;
                const page: usize = if (mode != 3 and io[0] & 16 != 0) 0xa000 else 0;
                bus.video_cache.bitmap(y, page + source_y * stride, stride);
            }
            return;
        }
    }

    var sprites: [240]?object.Pixel = @splat(null);
    const obj_window_enabled = io[1] & 0x80 != 0;
    var window: [240]bool = undefined;
    if (obj_window_enabled) @memset(&window, false);
    if (io[1] & 0x10 != 0) object.draw(bus, y, &sprites, &window);
    const uniform = effects.uniformMask(io, y);
    const no_effects = io[0x50] & 0xc0 == 0 and io[0x51] & 0x3f == 0;
    // Compose text layers directly from their tagged pixels. Higher-priority
    // layers write first; lower layers skip covered pixels before looking them
    // up, and sprites are merged once at the end.
    if (no_effects and (mode == 0 or (mode == 1 and active & 0x0c == 0))) {
        if (uniform) |mask| {
            if (mask & 0x1f == 0x1f) {
                var text_planes: [4]TextPlane = undefined;
                var text_count: usize = 0;
                var usable = true;
                for (0..4) |id| {
                    if (active & (@as(u8, 1) << @intCast(id)) == 0) continue;
                    if (io[8 + 2 * id] & 0x40 != 0) {
                        usable = false;
                        break;
                    }
                    const priority: u2 = @truncate(io[8 + 2 * id]);
                    var pos = text_count;
                    while (pos > 0 and text_planes[pos - 1].priority > priority) : (pos -= 1) {
                        text_planes[pos] = text_planes[pos - 1];
                    }
                    text_planes[pos] = .{ .id = id, .priority = priority };
                    text_count += 1;
                }
                if (usable) {
                    var bg: [240]u16 = @splat(0);
                    var bg_priority: [240]u8 = undefined;
                    for (text_planes[0..text_count]) |plane| {
                        _ = background.textRowOver(bus, mode, plane.id, y, &bg, &bg_priority, plane.priority);
                    }
                    for (row, 0..) |*pixel, x| {
                        const bg_color = bg[x];
                        var color = if (bg_color & 0x8000 != 0) bg_color & 0x7fff else backdrop.color;
                        const priority: u3 = if (bg_color & 0x8000 != 0) @intCast(bg_priority[x]) else 4;
                        if (sprites[x]) |s| {
                            if (@as(u3, s.priority) <= priority) color = s.color;
                        }
                        pixel.* = color;
                    }
                    return;
                }
            }
        }
    }

    // Text layers are rasterised once per scanline as tagged rows.
    var rows: [4][240]u16 = undefined;
    var have_row: [4]bool = @splat(false);
    if (mode <= 1) {
        for (0..4) |id| {
            if (active & (@as(u8, 1) << @intCast(id)) == 0) continue;
            if (background.textRow(bus, mode, id, y, &rows[id])) have_row[id] = true;
        }
    }

    // Insertion sort by priority; equal priorities keep the lower BG number
    // first, as hardware does.
    var planes: [4]Plane = undefined;
    var count: usize = 0;
    for (0..4) |id| {
        if (active & (@as(u8, 1) << @intCast(id)) == 0) continue;
        const priority: u2 = @truncate(io[8 + 2 * id]);
        var pos = count;
        while (pos > 0 and planes[pos - 1].priority > priority) : (pos -= 1) planes[pos] = planes[pos - 1];
        planes[pos] = .{ .id = @intCast(id), .priority = priority, .row = if (have_row[id]) &rows[id] else null };
        count += 1;
    }

    var masks: [240]u8 = undefined;
    if (uniform == null) {
        if (io[1] & 0xe0 != 0) {
            if (obj_window_enabled) {
                for (0..240) |x| masks[x] = effects.mask(io, x, y, window[x]);
            } else {
                for (0..240) |x| masks[x] = effects.mask(io, x, y, false);
            }
        } else @memset(&masks, 0x3f);
    }
    // With no color effect and no second target, the first opaque layer wins.
    if (no_effects) {
        if (uniform) |mask| {
            if (mask & 0x1f == 0x1f) {
                for (row, 0..) |*pixel, x| {
                    const sprite = sprites[x];
                    pixel.* = blk: {
                        for (planes[0..count]) |plane| {
                            if (sprite) |s| {
                                if (s.priority <= plane.priority) break :blk s.color;
                            }
                            const color = planeColor(bus, mode, plane, x, y) orelse continue;
                            break :blk color;
                        }
                        if (sprite) |s| break :blk s.color;
                        break :blk backdrop.color;
                    };
                }
                return;
            }
        }
        for (row, 0..) |*pixel, x| {
            const mask = uniform orelse masks[x];
            const sprite = if (mask & 0x10 != 0) sprites[x] else null;
            pixel.* = blk: {
                for (planes[0..count]) |plane| {
                    if (sprite) |s| {
                        if (s.priority <= plane.priority) break :blk s.color;
                    }
                    if (mask & (@as(u8, 1) << plane.id) == 0) continue;
                    const color = planeColor(bus, mode, plane, x, y) orelse continue;
                    break :blk color;
                }
                if (sprite) |s| break :blk s.color;
                break :blk backdrop.color;
            };
        }
        return;
    }
    for (row, 0..) |*pixel, x| {
        const mask = uniform orelse masks[x];
        var sprite = if (mask & 0x10 != 0) sprites[x] else null;
        var pair = [2]effects.Layer{ backdrop, backdrop };
        var used: usize = 0;
        for (planes[0..count]) |plane| {
            if (sprite) |obj| {
                if (obj.priority <= plane.priority) {
                    pair[used] = .{ .id = 4, .color = obj.color, .semi = obj.semi };
                    sprite = null;
                    used += 1;
                    if (used == 2) break;
                }
            }
            if (mask & (@as(u8, 1) << plane.id) == 0) continue;
            const color = planeColor(bus, mode, plane, x, y) orelse continue;
            pair[used] = .{ .id = plane.id, .color = color };
            used += 1;
            if (used == 2) break;
        }
        if (used < 2) {
            if (sprite) |obj| {
                pair[used] = .{ .id = 4, .color = obj.color, .semi = obj.semi };
                used += 1;
            }
        }
        pixel.* = effects.mix(io, pair[0], if (used == 0) null else pair[1], mask & 0x20 != 0);
    }
}

inline fn planeColor(bus: anytype, mode: u8, plane: Plane, x: usize, y: usize) ?u16 {
    if (plane.row) |row| {
        const value = row[x];
        return if (value & 0x8000 != 0) value & 0x7fff else null;
    }
    return background.sample(bus, mode, plane.id, x, y);
}

test "HBlank affine step and reference writes apply from the next visible line" {
    const std = @import("std");
    const Gba = @import("../gba.zig");
    const b = try std.testing.allocator.create(Gba);
    defer std.testing.allocator.destroy(b);
    b.* = try .init(&.{ 0, 0, 0, 0 });
    b.write16(0x04000000, 0x0403);
    b.write16(0x06000000, 11);
    b.write16(0x060001e0, 22);
    b.write16(0x060003c0, 33);
    b.write16(0x060005a0, 44);
    b.write16(0x06000780, 55);
    // PD=2.0 written in HBlank 0 doubles the step from line 1 on; BG2Y=0
    // written in HBlank 2 reloads Y for line 3 before that line's PD step.
    for ([_]u16{ 11, 33, 55, 33, 55, 0 }, 0..) |color, y| {
        for (0..4) |_| b.tick(252);
        try std.testing.expectEqual(color, b.pixels[y * 240]);
        if (y == 0) b.write16(0x04000026, 512);
        if (y == 2) b.write16(0x0400002c, 0);
        b.tick(224);
    }
}

test "WIN0 masks OBJ before blending with the bitmap below" {
    const std = @import("std");
    const Gba = @import("../gba.zig");
    const b = try std.testing.allocator.create(Gba);
    defer std.testing.allocator.destroy(b);
    b.* = try .init(&.{ 0, 0, 0, 0 });
    b.write16(0x04000000, 0x3403); // WIN0, OBJ and BG2
    b.write16(0x04000040, 0x0001);
    b.write16(0x04000044, 0x0001);
    b.write16(0x04000048, 0x24); // hide OBJ inside
    b.write16(0x0400004a, 0x34);
    b.write16(0x04000050, 0x0400); // BG2 is a second target
    b.write16(0x04000052, 0x0808);
    b.write32(0x06000000, 0x001f001f);
    b.write16(0x05000202, 0x7c00);
    b.write16(0x07000000, 0x0400); // semi-transparent OBJ
    b.write16(0x07000004, 512);
    b.write16(0x06014000, 0x1111);
    draw(b, 0);
    try std.testing.expectEqualSlices(u16, &.{ 0x001f, 0x3c0f }, b.pixels[0..2]);
}

test "cached lines track palette, tiles, sprites, scroll and state restoration" {
    const std = @import("std");
    const Core = @import("../core.zig").Core;
    const alloc = std.testing.allocator;
    const core = try alloc.create(Core);
    defer alloc.destroy(core);
    core.* = try .init(.gba, &.{ 0, 0, 0, 0 });
    const b = &core.gba.bus;
    b.write16(0x04000000, 0x0100);
    b.write16(0x04000008, 0x0800);
    b.write16(0x05000002, 31);
    b.write16(0x06000000, 1);
    draw(b, 0);
    try std.testing.expectEqual(31, b.pixels[0]);
    const saved = try core.saveState(alloc);
    defer alloc.free(saved);
    b.write16(0x06000000, 1);
    try std.testing.expect(b.video_cache.reuse(b, 0));
    b.write16(0x05000002, 42);
    draw(b, 0);
    try std.testing.expectEqual(42, b.pixels[0]);
    b.write16(0x04000010, 1);
    draw(b, 0);
    try std.testing.expectEqual(0, b.pixels[0]);
    b.write16(0x06000000, 0x10);
    draw(b, 0);
    try std.testing.expectEqual(42, b.pixels[0]);
    b.write16(0x07000000, 0x200);
    try std.testing.expect(b.video_cache.dirty[0] & 1 != 0);
    try core.loadState(alloc, saved);
    try std.testing.expect(b.video_cache.palette_dirty);
    draw(b, 0);
    try std.testing.expectEqual(31, b.pixels[0]);
}
