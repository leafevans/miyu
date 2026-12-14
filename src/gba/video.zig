// SPDX-License-Identifier: MPL-2.0
//! Composites one GBA scanline into the BGR555 framebuffer from the enabled
//! backgrounds, objects, windows and color effects, or reuses a cached line
//! when nothing it depends on changed.
//!
//! The PPU is modelled a scanline at a time: the whole line is rendered at its
//! HBlank edge from the registers as they stand then. A write during the
//! visible part of line y (before dot 1008) therefore changes all of that line,
//! while a write during HBlank only reaches line y+1; hardware instead changes
//! the remaining pixels of the current line from the written dot onwards.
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
// Background layers enabled per DISPCNT display mode.
const layer_mask = [8]u8{ 15, 7, 12, 4, 4, 4, 0, 0 };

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
    bus.affine.scanline(io, y, active);
    if (bus.video_cache.reuse(bus, y)) return;
    if (io[0] & 0x80 != 0) return @memset(row, 0x7fff);
    compose(bus, y, io, mode, active, row);
    if (io[2] & 1 != 0) greenSwap(row);
    bus.affine.endLine();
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

test "HBlank PD and same-value reference writes affect subsequent scanlines" {
    const std = @import("std");
    const Gba = @import("../gba.zig");
    const b = try std.testing.allocator.create(Gba);
    defer std.testing.allocator.destroy(b);
    b.* = try .init(&.{ 0, 0, 0, 0 });
    b.write16(0x04000000, 0x0403);
    b.write16(0x06000000, 11);
    b.write16(0x060001e0, 22);
    b.write16(0x060005a0, 33);
    for ([_]u16{ 11, 22, 33, 11 }, 0..) |color, y| {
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
