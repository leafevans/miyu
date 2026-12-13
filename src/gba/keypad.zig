// SPDX-License-Identifier: MPL-2.0

const std = @import("std");
const Self = @This();

mask: u16 = 0,
last: ?u16 = null,

pub fn setKeys(self: *Self, io: []u8, keys: u16) void {
    std.mem.writeInt(u16, io[0x130..0x132], ~keys & 0x3ff, .little);
    self.check(io);
}

pub fn check(self: *Self, io: []u8) void {
    io[0x133] &= 0xc3;
    const control = std.mem.readInt(u16, io[0x132..0x134], .little);
    const mask = control & 0x3ff;
    // Newly selected keys must count as fresh presses even when already held.
    if (self.last) |*last| last.* &= self.mask | ~mask;
    self.mask = mask;
    if (control & 0x4000 == 0) return;

    const keys = ~std.mem.readInt(u16, io[0x130..0x132], .little) & 0x3ff;
    const all = control & 0x8000 != 0;
    const hit = if (all) keys & mask == mask else keys & mask != 0;
    if (hit and (!all or self.last != keys)) io[0x203] |= 0x10;
    self.last = if (hit) keys else null;
}

test "expanding a held chord rearms KEYCNT once" {
    var pad: Self = .{};
    var io: [0x204]u8 = @splat(0);
    io[0x132] = 1;
    io[0x133] = 0xc0;
    pad.setKeys(&io, 3);
    try std.testing.expectEqual(0x10, io[0x203]);
    io[0x203] = 0;
    io[0x132] = 3;
    pad.check(&io);
    try std.testing.expectEqual(0x10, io[0x203]);
    io[0x203] = 0;
    pad.check(&io);
    try std.testing.expectEqual(0, io[0x203]);
}
