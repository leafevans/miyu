// SPDX-License-Identifier: MPL-2.0
//! Composites one GBA scanline into the BGR555 framebuffer from the enabled
//! backgrounds, objects, windows and color effects, or reuses a cached line
//! when nothing it depends on changed.
//!
//! Most lines are composed at their HBlank edge from the state of that moment;
//! text, windowed, blended and sprite scenes keep that fast path. Simple bitmap
//! and affine-tile scenes (modes 2-4 with BG layers only) are instead captured
//! pixel by pixel in `capture.zig` when their fetch dot arrives, so HBlank DMA
//! and mid-line enable writes only reach the pixels fetched after them, as on
//! hardware. For affine tile layers the sampled reference is refreshed when
//! the line is composed (so mid-line BGxX/BGxY writes affect that line, while
//! mosaic keeps holding the group's first origin), and the PB/PD step is
//! applied after drawing; HBlank writes therefore replace the stepped
//! reference for the next line instead of being stepped again. The STEREOCNT
//! green-swap bit is sampled per output pixel, so mid-line writes only affect
//! the pixels fetched after the change. Layer
//! enables written mid-frame go through the enable pipeline in `Affine`, so a
//! layer switched on while the display runs appears one to three lines later,
//! as on hardware.
const background = @import("video/background.zig");
const object = @import("video/object.zig");
const effects = @import("video/effects.zig");
const capture = @import("video/capture.zig");
const cache = @import("video/cache.zig");

/// Per-line scanline state: affine references for BG2 and BG3 plus the enable
/// pipeline and reference latches, re-exported for the bus.
pub const Affine = background.Affine;

/// Arms per-pixel capture for visible line `y`; see `capture.begin`.
pub const beginCapture = capture.begin;
/// Advances in-progress pixel capture to the machine dot; see `capture.advance`.
pub const captureAdvance = capture.advance;

// IO byte offsets read by the compositor; background, object, effects and
// capture decode their own registers.
const dispcnt = 0x00;
const dispcnt_hi = 0x01;
const stereocnt = 0x02;
const bg_control = 0x08;
const bg_hscroll = 0x10;
const bg_vscroll = 0x12;

inline fn ioHalf(io: []const u8, at: usize) u16 {
    return @as(u16, io[at]) | (@as(u16, io[at + 1]) << 8);
}

/// Copies a 240-pixel circular slice of a cached 256-pixel tile-map row.
inline fn copyCircularRow(src: *const [256]u16, dst: *[240]u16, hscroll: u16) void {
    const start: usize = hscroll & 255;
    const first = @min(@as(usize, 240), 256 - start);
    copyRowPixels(dst[0..first], src[start..][0..first]);
    if (first < 240) copyRowPixels(dst[first..240], src[0..][0 .. 240 - first]);
}

inline fn copyRowPixels(dst: []u16, src: []const u16) void {
    const Lanes = @Vector(16, u16);
    var i: usize = 0;
    while (i + 16 <= dst.len) : (i += 16) {
        const value: Lanes = src[i..][0..16].*;
        dst[i..][0..16].* = value;
    }
    while (i < dst.len) : (i += 1) dst[i] = src[i];
}

// Output pixels reach the palette/output stage at dot 47 + 4x, where hardware
// samples STEREOCNT. BGR555 lays green out in bits 5-9, so a swap trades only
// that field between a pixel and its pair neighbour.
const green_bits: u16 = 0x03e0;
const red_blue_bits: u16 = 0x7c1f;
const swap_dot_start = 47;
const swap_dot_step = 4;
// Forced blank drives every pixel white.
const blank_pixel: u16 = 0x7fff;

/// One background layer in compositor draw order. A pre-rasterized text row
/// holds pixels tagged with `cache.opaque_tag`; a null row samples per pixel.
const BgLayer = struct {
    id: u3,
    priority: u2,
    row: ?*const [240]u16 = null,
};

/// Renders visible scanline `y` (0-159) into `bus.pixels` as 240 BGR555 pixels.
///
/// Honors forced blank, layer enables, windows, blending and the per-line
/// cache. The caller invokes it once per visible line at HBlank; it advances
/// the affine references and enable pipelines around the cached composition.
pub fn draw(bus: anytype, y: usize) void {
    // OAM writes need the bus array base to map a written byte to its entry.
    bus.video_cache.oam_base = bus.oam[0..].ptr;
    // The palette mirror must be current before any path reaches `compose`:
    // captured and green-swapped lines skip `reuse()`, which is otherwise the
    // only place that refreshes it after a cache reset (fresh bus, state load).
    bus.video_cache.refreshPalette(&bus.palette);
    const row: *[240]u16 = bus.pixels[y * 240 ..][0..240];
    const io = &bus.io;
    const mode = io[dispcnt] & 7;
    // A BGxX/BGxY write during the visible line changes the reference used
    // for this scanline's HBlank composition. Mosaic keeps holding the group's
    // first origin instead.
    if (mode != 0 and io[dispcnt] & 0x80 == 0) {
        const affine_layers = background.layers_by_mode[mode];
        if (affine_layers & 4 != 0 and io[bg_control + 4] & 0x40 == 0) bus.affine.origin[0] = bus.affine.next[0];
        if (affine_layers & 8 != 0 and io[bg_control + 6] & 0x40 == 0) bus.affine.origin[1] = bus.affine.next[1];
    }
    bus.affine.prepareLine(y);
    const active = bus.affine.visibleLayers(io[dispcnt_hi] & background.layers_by_mode[mode]);
    // Usually latched at the dot-0 line boundary; the first line after reset
    // has no boundary event yet, and direct callers (unit tests) draw without
    // advancing the clock at all.
    if (bus.affine.latched_line != y) bus.affine.beginVisible(io, y);
    // A STEREOCNT change inside the line makes the result depend on the dot
    // it arrived at, so such lines are never served from or written to cache.
    const timed_swap = bus.video_cache.swapActive();
    // A line whose pixels were captured at their fetch cycles must not be
    // overwritten from the end-of-line state, nor reused from the cache.
    const captured = bus.video_cache.captured_line == y;
    // Reuse is only valid when no enable delay is in flight: otherwise a line
    // cached in an earlier frame (same DISPCNT, different write history) could
    // show a layer too early, and the early return below would starve
    // `finishLine` so the pipeline never completed.
    if (!captured and !timed_swap and !bus.affine.pipelineBusy() and bus.video_cache.reuse(bus, y)) return;
    if (io[dispcnt] & 0x80 != 0) {
        // Forced blank wins over every layer and over captured pixels, but the
        // affine enable pipeline still advances on blanked scanlines.
        @memset(row, blank_pixel);
        bus.affine.finishLine();
        return;
    }
    if (captured) {
        bus.video_cache.invalidateLine(y);
    } else compose(bus, y, io, mode, active, row);
    if (timed_swap) {
        timedGreenSwap(&bus.video_cache, row);
        bus.video_cache.invalidateLine(y);
    } else if (io[stereocnt] & 1 != 0) greenSwap(row);
    bus.affine.finishLine();
}

/// Applies the green channel swap per output pixel: hardware samples
/// STEREOCNT when a pixel reaches the output stage (dot 47 + 4x), so a
/// mid-line write only affects the pixels output after it. Each swapped pixel takes the green
/// channel of its pair neighbour from the originally composed row.
fn timedGreenSwap(video_cache: anytype, row: *[240]u16) void {
    const original = row.*;
    for (row, 0..) |*pixel, x| {
        if (!video_cache.swapAt(@intCast(swap_dot_start + swap_dot_step * x))) continue;
        pixel.* = (original[x] & red_blue_bits) | (original[x ^ 1] & green_bits);
    }
}

/// Swaps the five-bit green channel between adjacent pixel pairs (0-1, 2-3,
/// ...) of one completed line, as the STEREOCNT (GREENSWAP) register requests.
fn greenSwap(row: *[240]u16) void {
    var x: usize = 0;
    while (x < row.len) : (x += 2) {
        const a = row[x];
        const b = row[x + 1];
        row[x] = (a & red_blue_bits) | (b & green_bits);
        row[x + 1] = (b & red_blue_bits) | (a & green_bits);
    }
}

/// Composes one uncached, non-blank line into `row`.
/// True when any present OBJ pixel carries the semi-transparent flag.
fn spriteSemiAny(sprites: *const [240]u32) bool {
    const V = @Vector(8, u32);
    const need: u32 = object.present_bit | (@as(u32, 1) << 18);
    var acc: V = @splat(0);
    var x: usize = 0;
    while (x < 240) : (x += 8) {
        const v: V = sprites[x..][0..8].*;
        acc |= v & @as(V, @splat(need));
    }
    return @reduce(.Or, acc) == need;
}

/// True when a BG layer can be the topmost opaque BG at some pixel under the
/// line's window mask. Unknown higher layers are ignored and a missing target
/// row is treated as possible, so a false result is only returned when the
/// layer is provably hidden.
fn layerCanBeTop(layers: []const BgLayer, id: u3, masks: ?*const [240]u8, uniform: ?u8) bool {
    var idx: usize = 0;
    while (idx < layers.len) : (idx += 1) {
        if (layers[idx].id == id) break;
    }
    if (idx == layers.len) return false;
    const row = layers[idx].row orelse return true;
    const L = @Vector(16, u16);
    const Bytes = @Vector(16, u8);
    const tag: L = @splat(cache.opaque_tag);
    const zero: L = @splat(0);
    const zero8: Bytes = @splat(0);
    const bit: u8 = @as(u8, 1) << id;
    if (uniform) |m| {
        if (m & bit == 0) return false;
    }
    var x: usize = 0;
    while (x < 240) : (x += 16) {
        const mvec: ?Bytes = if (masks) |mp| mp[x..][0..16].* else null;
        const ont: @Vector(16, bool) = if (mvec) |mv|
            (mv & @as(Bytes, @splat(bit))) != zero8
        else
            @splat(true);
        var blocked: @Vector(16, bool) = @splat(false);
        for (layers[0..idx]) |above| {
            if (above.row) |r| {
                const on: @Vector(16, bool) = if (mvec) |mv|
                    (mv & @as(Bytes, @splat(@as(u8, 1) << above.id))) != zero8
                else
                    @splat(true);
                const v: L = r[x..][0..16].*;
                blocked = blocked | (((v & tag) != zero) & on);
            }
        }
        const tv: L = row[x..][0..16].*;
        if (@reduce(.Or, ((tv & tag) != zero) & ont & !blocked)) return true;
    }
    return false;
}

/// True when BLDCNT's first targets can never be the topmost opaque pixel on
/// this line (windows included) and no semi-transparent OBJ forces an implicit
/// target, so every effects.mix call would return the top color unchanged.
fn effectsIdentity(io: []const u8, layers: []const BgLayer, sprites: *const [240]u32, sprite_any: bool, masks: ?*const [240]u8, uniform: ?u8) bool {
    const bldcnt = io[0x50];
    const mode = effects.blendMode(io);
    if (sprite_any and spriteSemiAny(sprites)) return false;
    if (bldcnt & 0x10 != 0 and sprite_any) return false;
    if (mode == 0) return true;
    const targets: u8 = bldcnt & 0x0f;
    var id: u3 = 0;
    while (id < 4) : (id += 1) {
        if (targets & (@as(u8, 1) << id) != 0 and layerCanBeTop(layers, id, masks, uniform)) return false;
    }
    return true;
}
fn compose(bus: anytype, y: usize, io: []const u8, mode: u8, active: u8, row: *[240]u16) void {
    const backdrop = effects.Layer{ .id = effects.backdrop_id, .color = cache.backdrop(bus) };
    // Fast path when no window is enabled, no OBJ is shown and BLDCNT selects
    // no color-effect mode.
    const plain = io[dispcnt_hi] & 0xe0 == 0 and effects.blendMode(io) == 0;
    if (plain and io[dispcnt_hi] & effects.obj_bit == 0) {
        if (active == 0) return @memset(row, backdrop.color);
        if (mode >= 3 and background.bitmapRow(bus, mode, y, row, backdrop.color)) return;
    }

    const vc = &bus.video_cache;
    const rows = vc.textRows();
    var sprite_buf: [240]u32 = undefined;
    var sprite_ptr: *const [240]u32 = &sprite_buf;
    const obj_window = io[dispcnt_hi] & 0x80 != 0;
    var window: [240]bool = undefined;
    if (obj_window) @memset(&window, false);
    var sprite_any = false;
    if (io[dispcnt_hi] & effects.obj_bit != 0) {
        const control = ioHalf(io, 0);
        if (control & 0x8000 == 0) {
            // OBJ window off: sprite pixels depend only on OBJ state, so reuse
            // the rendered line while the entries covering it, the OBJ palette
            // and OBJ VRAM are unchanged.
            const skey = cache.SpriteKey{
                .control = control,
                .mosaic = bus.io[0x4d],
                .oam_stamp = vc.oam_line_gen[y],
                .palette_gen = vc.palette_obj_gen,
                .vram_gen = vc.vram_obj_gen,
                .valid = true,
            };
            const slot = &rows.sprite_keys[y];
            if (slot.matches(skey)) {
                sprite_any = slot.any;
            } else {
                @memset(&rows.sprites[y], 0);
                sprite_any = object.draw(bus, y, &rows.sprites[y], &window);
                slot.* = skey;
                slot.any = sprite_any;
            }
            sprite_ptr = &rows.sprites[y];
        } else {
            @memset(&sprite_buf, 0);
            sprite_any = object.draw(bus, y, &sprite_buf, &window);
        }
    } else {
        @memset(&sprite_buf, 0);
    }
    const sprites: *const [240]u32 = sprite_ptr;
    const uniform_mask = effects.uniformMask(io, y);
    var no_effects = effects.disabled(io);

    // Text layers are rasterised once per scanline as tagged rows; unchanged
    // layers reuse the row kept from the last time this line needed them.
    // A 32x32 map keeps a circular 256-pixel row keyed without the horizontal
    // scroll, so horizontal scrolling takes a circular slice instead of
    // decoding the tiles again.
    var row_ptrs: [4]?*const [240]u16 = @splat(null);
    var shifted_rows: [4][240]u16 = undefined;
    if (mode <= 1) {
        for (0..4) |id| {
            if (!layerEnabled(active, id)) continue;
            const control = ioHalf(io, bg_control + id * 2);
            const hscroll = ioHalf(io, bg_hscroll + id * 4);
            const vscroll = ioHalf(io, bg_vscroll + id * 4);
            const pixels_all: *[256]u16 = &rows.pixels[y][id];
            const slot = &rows.keys[y][id];
            // Mode 1's BG2 is affine, not text: rasterize it into a tagged row
            // so composition reads the row instead of sampling every pixel.
            if (mode == 1 and id == 2) {
                const pixels: *[240]u16 = @ptrCast(pixels_all);
                // The affine row reuses the slot's text-row buffer, so any
                // stored text key for it is stale: drop it on both outcomes.
                slot.valid = false;
                if (background.affineRow(bus, mode, id, pixels)) {
                    row_ptrs[id] = pixels;
                }
                continue;
            }
            const circular_ok = (control & 0xc040) == 0 and (mode == 0 or id < 2);
            if (circular_ok) {
                const ckey = cache.TextKey{
                    .control = control,
                    .hscroll = 0,
                    .vscroll = vscroll,
                    .mode = mode,
                    .valid = true,
                    .circular = true,
                    .palette_gen = vc.palette_bg_gen,
                    .vram_gen = vc.vram_gen,
                };
                if (!slot.matches(ckey)) {
                    if (background.textRowCircular(bus, mode, id, y, pixels_all)) {
                        slot.* = ckey;
                    } else {
                        slot.valid = false;
                        continue;
                    }
                }
                copyCircularRow(pixels_all, &shifted_rows[id], hscroll);
                row_ptrs[id] = &shifted_rows[id];
            } else {
                const key = cache.TextKey{
                    .control = control,
                    .hscroll = hscroll,
                    .vscroll = vscroll,
                    .mode = mode,
                    .valid = true,
                    .palette_gen = vc.palette_bg_gen,
                    .vram_gen = vc.vram_gen,
                };
                const pixels: *[240]u16 = @ptrCast(pixels_all);
                if (slot.matches(key)) {
                    row_ptrs[id] = pixels;
                } else if (background.textRow(bus, mode, id, y, pixels)) {
                    slot.* = key;
                    row_ptrs[id] = pixels;
                } else {
                    slot.valid = false;
                }
            }
        }
    }

    // Highest priority first; equal priorities keep the lower BG number first,
    // as hardware does.
    var layers: [4]BgLayer = undefined;
    var count: usize = 0;
    for (0..4) |id| {
        if (!layerEnabled(active, id)) continue;
        insertLayer(&layers, &count, .{
            .id = @intCast(id),
            .priority = @truncate(io[bg_control + 2 * id]),
            .row = row_ptrs[id],
        });
    }

    var masks: [240]u8 = undefined;
    if (uniform_mask == null) {
        // The windows vary across the line: resolve the whole row with the
        // window bounds and masks hoisted out of the per-pixel loop.
        effects.maskRow(io, y, obj_window, &window, &masks);
    }
    const line_masks: ?*const [240]u8 = if (uniform_mask == null) &masks else null;
    if (!no_effects and effectsIdentity(io, layers[0..count], sprites, sprite_any, line_masks, uniform_mask)) no_effects = true;
    // With no color effect and no second target, the first opaque layer wins.
    if (no_effects) {
        if (uniform_mask) |mask| {
            if (mask & effects.layer_bits == effects.layer_bits) {
                const bg = backdrop.color;
                if (count == 0) {
                    if (sprite_any) {
                        for (row, 0..) |*pixel, x| {
                            const sprite = sprites[x];
                            pixel.* = if (sprite != 0) object.colorOf(sprite) else bg;
                        }
                    } else @memset(row, bg);
                    return;
                }
                var rasters: [4]*const [240]u16 = undefined;
                var all_rows = true;
                for (layers[0..count], 0..) |layer, i| {
                    if (layer.row) |raster| {
                        rasters[i] = raster;
                    } else {
                        all_rows = false;
                        break;
                    }
                }
                if (all_rows) {
                    if (sprite_any) {
                        switch (count) {
                            1 => mergeRows(true, 1, &rasters, &layers, sprites, row, bg),
                            2 => mergeRows(true, 2, &rasters, &layers, sprites, row, bg),
                            3 => mergeRows(true, 3, &rasters, &layers, sprites, row, bg),
                            4 => mergeRows(true, 4, &rasters, &layers, sprites, row, bg),
                            else => unreachable,
                        }
                    } else {
                        switch (count) {
                            1 => mergeRows(false, 1, &rasters, &layers, sprites, row, bg),
                            2 => mergeRows(false, 2, &rasters, &layers, sprites, row, bg),
                            3 => mergeRows(false, 3, &rasters, &layers, sprites, row, bg),
                            4 => mergeRows(false, 4, &rasters, &layers, sprites, row, bg),
                            else => unreachable,
                        }
                    }
                    return;
                }
                for (row, 0..) |*pixel, x| {
                    const sprite = sprites[x];
                    pixel.* = blk: {
                        for (layers[0..count]) |layer| {
                            if (sprite & object.present_bit != 0) {
                                if (object.priorityOf(sprite) <= layer.priority) break :blk object.colorOf(sprite);
                            }
                            const color = layerColor(bus, mode, layer, x, y) orelse continue;
                            break :blk color;
                        }
                        if (sprite & object.present_bit != 0) break :blk object.colorOf(sprite);
                        break :blk backdrop.color;
                    };
                }
                return;
            }
        }
        var raster_rows = true;
        for (layers[0..count]) |layer| {
            if (layer.row == null) {
                raster_rows = false;
                break;
            }
        }
        if (raster_rows) {
            const masks_ptr: ?*const [240]u8 = if (uniform_mask == null) &masks else null;
            const uniform = uniform_mask orelse 0;
            if (sprite_any) {
                switch (count) {
                    0 => maskedMergeRows(true, 0, &layers, sprites, row, backdrop.color, masks_ptr, uniform),
                    1 => maskedMergeRows(true, 1, &layers, sprites, row, backdrop.color, masks_ptr, uniform),
                    2 => maskedMergeRows(true, 2, &layers, sprites, row, backdrop.color, masks_ptr, uniform),
                    3 => maskedMergeRows(true, 3, &layers, sprites, row, backdrop.color, masks_ptr, uniform),
                    4 => maskedMergeRows(true, 4, &layers, sprites, row, backdrop.color, masks_ptr, uniform),
                    else => unreachable,
                }
            } else {
                switch (count) {
                    0 => maskedMergeRows(false, 0, &layers, sprites, row, backdrop.color, masks_ptr, uniform),
                    1 => maskedMergeRows(false, 1, &layers, sprites, row, backdrop.color, masks_ptr, uniform),
                    2 => maskedMergeRows(false, 2, &layers, sprites, row, backdrop.color, masks_ptr, uniform),
                    3 => maskedMergeRows(false, 3, &layers, sprites, row, backdrop.color, masks_ptr, uniform),
                    4 => maskedMergeRows(false, 4, &layers, sprites, row, backdrop.color, masks_ptr, uniform),
                    else => unreachable,
                }
            }
            return;
        }
        for (row, 0..) |*pixel, x| {
            const mask = uniform_mask orelse masks[x];
            const sprite: u32 = if (mask & effects.obj_bit != 0) sprites[x] else 0;
            pixel.* = blk: {
                for (layers[0..count]) |layer| {
                    if (sprite & object.present_bit != 0) {
                        if (object.priorityOf(sprite) <= layer.priority) break :blk object.colorOf(sprite);
                    }
                    if (mask & (@as(u8, 1) << layer.id) == 0) continue;
                    const color = layerColor(bus, mode, layer, x, y) orelse continue;
                    break :blk color;
                }
                if (sprite & object.present_bit != 0) break :blk object.colorOf(sprite);
                break :blk backdrop.color;
            };
        }
        return;
    }
    for (row, 0..) |*pixel, x| {
        const mask = uniform_mask orelse masks[x];
        var sprite = if (mask & effects.obj_bit != 0) object.unpack(sprites[x]) else null;
        var pair = [2]effects.Layer{ backdrop, backdrop };
        var used: usize = 0;
        for (layers[0..count]) |layer| {
            if (sprite) |obj| {
                if (obj.priority <= layer.priority) {
                    pair[used] = .{ .id = effects.obj_id, .color = obj.color, .semi = obj.semi };
                    sprite = null;
                    used += 1;
                    if (used == 2) break;
                }
            }
            if (mask & (@as(u8, 1) << layer.id) == 0) continue;
            const color = layerColor(bus, mode, layer, x, y) orelse continue;
            pair[used] = .{ .id = layer.id, .color = color };
            used += 1;
            if (used == 2) break;
        }
        if (used < 2) {
            if (sprite) |obj| {
                pair[used] = .{ .id = effects.obj_id, .color = obj.color, .semi = obj.semi };
                used += 1;
            }
        }
        pixel.* = effects.mix(io, pair[0], if (used == 0) null else pair[1], mask & effects.effect_bit != 0);
    }
}

/// Merges pre-rasterized tagged rows in priority order into `row`, optionally
/// letting the packed sprite words of this line win where their priority allows.
/// `count` layers are already sorted highest priority first.
fn mergeRows(comptime with_sprites: bool, comptime count: usize, rasters: *const [4]*const [240]u16, layers: *const [4]BgLayer, sprites: *const [240]u32, row: *[240]u16, backdrop: u16) void {
    const Lanes = @Vector(16, u16);
    const tag: Lanes = @splat(cache.opaque_tag);
    const mask: Lanes = @splat(cache.color_mask);
    const zero: Lanes = @splat(0);
    const bg: Lanes = @splat(backdrop);
    var x: usize = 0;
    if (!with_sprites) {
        // Highest priority last so an opaque pixel overwrites lower layers.
        while (x < 240) : (x += 16) {
            var out = bg;
            inline for (0..count) |j| {
                const i = count - 1 - j;
                const value: Lanes = rasters[i][x..][0..16].*;
                const solid = (value & tag) != zero;
                out = @select(u16, solid, value & mask, out);
            }
            row[x..][0..16].* = out;
        }
        return;
    }
    // Sixteen pixels at a time: the low half of each packed sprite word is
    // already the tagged pixel word, and the high half holds its priority.
    const Packed = @Vector(8, u32);
    const Half = @Vector(8, u16);
    const shift16: @Vector(8, u5) = @splat(16);
    const three: Packed = @splat(3);
    const concat = [16]i32{ 0, 1, 2, 3, 4, 5, 6, 7, -1, -2, -3, -4, -5, -6, -7, -8 };
    while (x < 240) : (x += 16) {
        const lo: Packed = sprites[x..][0..8].*;
        const hi: Packed = sprites[x + 8 ..][0..8].*;
        const color_lo: Half = @truncate(lo);
        const color_hi: Half = @truncate(hi);
        const prio_lo: Half = @truncate((lo >> shift16) & three);
        const prio_hi: Half = @truncate((hi >> shift16) & three);
        const sprite: Lanes = @shuffle(u16, color_lo, color_hi, concat);
        const priority: Lanes = @shuffle(u16, prio_lo, prio_hi, concat);
        const present = (sprite & tag) != zero;
        var out: Lanes = @select(u16, present, sprite & mask, bg);
        inline for (0..count) |j| {
            const i = count - 1 - j;
            const value: Lanes = rasters[i][x..][0..16].*;
            const solid = (value & tag) != zero;
            const above = priority > @as(Lanes, @splat(@as(u16, layers[i].priority)));
            // A layer shows through where the sprite is absent or sits above it.
            const win = solid & (!present | above);
            out = @select(u16, win, value & mask, out);
        }
        row[x..][0..16].* = out;
    }
}

/// Merges rasterized rows with a per-pixel window mask (or one uniform mask),
/// in the same priority order as the scalar loop in `compose`.
fn maskedMergeRows(comptime with_sprites: bool, comptime count: usize, layers: *const [4]BgLayer, sprites: *const [240]u32, row: *[240]u16, backdrop: u16, masks: ?*const [240]u8, uniform: u8) void {
    const Lanes = @Vector(16, u16);
    const Bytes = @Vector(16, u8);
    const Packed = @Vector(8, u32);
    const Half = @Vector(8, u16);
    const tag: Lanes = @splat(cache.opaque_tag);
    const maskbits: Lanes = @splat(cache.color_mask);
    const zero: Lanes = @splat(0);
    const bg: Lanes = @splat(backdrop);
    const shift16: @Vector(8, u5) = @splat(16);
    const three: Packed = @splat(3);
    const concat = [16]i32{ 0, 1, 2, 3, 4, 5, 6, 7, -1, -2, -3, -4, -5, -6, -7, -8 };
    var x: usize = 0;
    while (x < 240) : (x += 16) {
        const mask_vec: Bytes = if (masks) |m| m[x..][0..16].* else @splat(uniform);
        var present: @Vector(16, bool) = @splat(false);
        var priority: Lanes = @splat(3);
        var sprite: Lanes = @splat(0);
        if (with_sprites) {
            const lo: Packed = sprites[x..][0..8].*;
            const hi: Packed = sprites[x + 8 ..][0..8].*;
            const color_lo: Half = @truncate(lo);
            const color_hi: Half = @truncate(hi);
            const prio_lo: Half = @truncate((lo >> shift16) & three);
            const prio_hi: Half = @truncate((hi >> shift16) & three);
            sprite = @shuffle(u16, color_lo, color_hi, concat);
            priority = @shuffle(u16, prio_lo, prio_hi, concat);
            const obj_on = (mask_vec & @as(Bytes, @splat(effects.obj_bit))) != @as(Bytes, @splat(0));
            present = ((sprite & tag) != zero) & obj_on;
        }
        var out: Lanes = bg;
        if (with_sprites) out = @select(u16, present, sprite & maskbits, bg);
        inline for (0..count) |j| {
            const i = count - 1 - j;
            const value: Lanes = layers[i].row.?[x..][0..16].*;
            const on = (mask_vec & @as(Bytes, @splat(@as(u8, 1) << layers[i].id))) != @as(Bytes, @splat(0));
            const solid = ((value & tag) != zero) & on;
            if (with_sprites) {
                const above = priority > @as(Lanes, @splat(@as(u16, layers[i].priority)));
                out = @select(u16, solid & (!present | above), value & maskbits, out);
            } else {
                out = @select(u16, solid, value & maskbits, out);
            }
        }
        row[x..][0..16].* = out;
    }
}

inline fn layerColor(bus: anytype, mode: u8, layer: BgLayer, x: usize, y: usize) ?u16 {
    if (layer.row) |raster| {
        const value = raster[x];
        return if (value & cache.opaque_tag != 0) value & cache.color_mask else null;
    }
    return background.sample(bus, mode, layer.id, x, y);
}

inline fn layerEnabled(active: u8, id: usize) bool {
    return active & (@as(u8, 1) << @intCast(id)) != 0;
}

/// Inserts a layer into an ascending-priority list, keeping equal priorities
/// in insertion order (lower BG number first).
fn insertLayer(layers: *[4]BgLayer, count: *usize, layer: BgLayer) void {
    var pos = count.*;
    while (pos > 0 and layers[pos - 1].priority > layer.priority) : (pos -= 1) layers[pos] = layers[pos - 1];
    layers[pos] = layer;
    count.* += 1;
}

test "HBlank affine writes replace the stepped reference on the next line" {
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
    // Reset PD is 1.0, so line 1 uses row 1 (22). PD=2.0 written in HBlank 0
    // makes line 2 step to row 3 (44). BG2Y=0 written in HBlank 2 replaces
    // the stepped reference directly: line 3 uses row 0 (11), then steps by
    // 2.0 to row 2 (33) and row 4 (55).
    for ([_]u16{ 11, 22, 44, 11, 33, 55 }, 0..) |color, y| {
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

test "mode switch back to text re-rasterizes the BG2 row after an affine frame" {
    const std = @import("std");
    const Gba = @import("../gba.zig");
    const alloc = std.testing.allocator;
    const Configure = struct {
        fn apply(b: *Gba) !void {
            b.* = try .init(&.{ 0, 0, 0, 0 });
            b.write16(0x04000000, 0x0400); // mode 0, BG2 on
            b.write16(0x0400000c, 0x0100); // BG2CNT: screen base 1, 32x32 4bpp
            b.write16(0x06000800, 3); // map entry 0 -> tile 3
            b.write16(0x06000060, 0x0021); // tile 3 row 0: indices 1, 2
            b.write16(0x05000002, 0x001f); // red
            b.write16(0x05000004, 0x7c00); // blue
        }
    };
    const a = try alloc.create(Gba);
    defer alloc.destroy(a);
    try Configure.apply(a);
    draw(a, 0);
    try std.testing.expectEqual(@as(u16, 0x001f), a.pixels[0]);
    // Mode 1 reinterprets the same BG2CNT map as affine bytes; tile 3's 8bpp
    // tile data is empty, so the row becomes backdrop.
    a.write16(0x04000000, 0x0401);
    draw(a, 0);
    try std.testing.expectEqual(@as(u16, 0), a.pixels[0]);
    // Back to the exact mode 0 text state without touching VRAM or palette.
    a.write16(0x04000000, 0x0400);
    draw(a, 0);
    const b = try alloc.create(Gba);
    defer alloc.destroy(b);
    try Configure.apply(b);
    draw(b, 0);
    try std.testing.expectEqualSlices(u16, b.pixels[0..240], a.pixels[0..240]);
    try std.testing.expectEqual(@as(u16, 0x001f), a.pixels[0]);
}

test "effects identity respects windows and semi-transparent objects" {
    const std = @import("std");
    var row_bg0: [240]u16 = @splat(cache.opaque_tag | 0x001f);
    var row_bg1: [240]u16 = @splat(cache.opaque_tag | 0x03e0);
    var sprites: [240]u32 = @splat(0);
    const layers = [_]BgLayer{
        .{ .id = 0, .priority = 0, .row = &row_bg0 },
        .{ .id = 1, .priority = 1, .row = &row_bg1 },
    };
    var io: [0x56]u8 = @splat(0);
    io[0x50] = 0x42; // alpha mode, BG1 is a first target
    try std.testing.expect(effectsIdentity(&io, &layers, &sprites, false, null, 0x3f));
    var masks: [240]u8 = @splat(0x3f);
    masks[5] &= ~@as(u8, 1); // WIN disables BG0 at x=5; BG1 becomes top
    try std.testing.expect(!effectsIdentity(&io, &layers, &sprites, false, &masks, null));
    // A uniform mask that disables the first target can never blend.
    try std.testing.expect(effectsIdentity(&io, &layers, &sprites, false, null, 0x3d));
    sprites[7] = object.present_bit | (@as(u32, 1) << 18) | 0x1f;
    try std.testing.expect(!effectsIdentity(&io, &layers, &sprites, true, null, 0x3f));
    sprites[7] = 0;
    io[0x50] = 0x10; // OBJ is a first target
    sprites[7] = object.present_bit | 0x1f;
    try std.testing.expect(!effectsIdentity(&io, &layers, &sprites, true, null, 0x3f));
}

test "green-swapped line refreshes the palette mirror after a state load" {
    const std = @import("std");
    const Core = @import("../core.zig").Core;
    const alloc = std.testing.allocator;
    const core = try alloc.create(Core);
    defer alloc.destroy(core);
    core.* = try .init(.gba, &.{ 0, 0, 0, 0 });
    const b = &core.gba.bus;
    b.write16(0x04000000, 0x0100); // mode 0, BG0 on
    b.write16(0x04000008, 0x0000); // BG0CNT: 32x32 4bpp, screen base 0
    b.write16(0x06000000, 1); // map entry 0 -> tile 1
    for (0..8) |row| b.write16(0x06000020 + @as(u32, @intCast(row * 4)), 0x0021);
    b.write16(0x05000002, 0x03e0); // green
    b.write16(0x05000004, 0x001f); // red
    b.write16(0x04000002, 1); // STEREOCNT green swap on
    // Save during HBlank after line 0 drew, so the next HBlank composes line 1
    // on the timed-swap path without any chance to reuse line 0 first.
    for (0..4) |_| b.tick(252);
    const saved = try core.saveState(alloc);
    defer alloc.free(saved);
    try core.loadState(alloc, saved);
    // A restored state resets the video cache bookkeeping; simulate the stale
    // mirror that `palette_dirty` then has to rebuild from palette memory.
    b.video_cache.colors = @splat(0);
    b.video_cache.text4 = @splat(0);
    b.video_cache.text8 = @splat(0);
    b.video_cache.palette_dirty = true;
    b.tick(224); // line boundary: latches swap on for line 1
    b.tick(1008); // line 1 HBlank composes and swaps
    // Green (0x03e0) and red (0x001f) swap green channels per pair: pixel 0
    // loses its green, pixel 1 becomes 0x001f | 0x03e0.
    try std.testing.expectEqual(@as(u16, 0), b.pixels[240]);
    try std.testing.expectEqual(@as(u16, 0x03ff), b.pixels[241]);
}
