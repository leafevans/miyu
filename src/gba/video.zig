// SPDX-License-Identifier: MPL-2.0

const background = @import("video/background.zig");
const object = @import("video/object.zig");
const effects = @import("video/effects.zig");

const Plane = struct {
    id: u3,
    priority: u2,
};

pub fn draw(bus: anytype, y: usize) void {
    const row = bus.pixels[y * 240 ..][0..240];
    const io = &bus.io;
    if (io[0] & 0x80 != 0) return @memset(row, 0x7fff);
    const mode = io[0] & 7;
    const active = io[1] & ([_]u8{ 15, 7, 12, 4, 4, 4, 0, 0 })[mode];
    const backdrop: effects.Layer = .{ .id = 5, .color = bus.palette[0] | (@as(u16, bus.palette[1] & 127) << 8) };

    // Stable front-to-back order: lower BG number wins ties.
    var planes: [4]Plane = undefined;
    var count: usize = 0;
    for (0..4) |id| {
        if (active & (@as(u8, 1) << @intCast(id)) == 0) continue;
        const priority: u2 = @truncate(io[8 + 2 * id]);
        var pos = count;
        while (pos > 0 and planes[pos - 1].priority > priority) : (pos -= 1) planes[pos] = planes[pos - 1];
        planes[pos] = .{ .id = @intCast(id), .priority = priority };
        count += 1;
    }

    var sprites: [240]?object.Pixel = @splat(null);
    var window: [240]bool = @splat(false);
    if (io[1] & 0x10 != 0) object.draw(bus, y, &sprites, &window);
    for (row, 0..) |*pixel, x| {
        const mask = effects.mask(io, x, y, window[x]);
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
            const color = background.sample(bus, mode, plane.id, x, y) orelse continue;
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
