// SPDX-License-Identifier: MPL-2.0
//! GBA keypad: mirrors the ten buttons into KEYINPUT and implements the KEYCNT
//! interrupt condition. The host injects the pressed-button mask through
//! `setKeys`; the only input state retained is the chord that last matched.
const std = @import("std");
const Self = @This();

/// KEYCNT button selection from the previous check.
mask: u16 = 0,
/// Last chord that satisfied KEYCNT, or null when it did not.
last: ?u16 = null,

/// Sets the pressed-button mask (`keys` bit 0..9 set for held buttons) and
/// writes its inverse into KEYINPUT at 0x04000130. `io` is the 0x04000000 IO
/// page; the KEYCNT condition is re-evaluated afterwards.
pub fn setKeys(self: *Self, io: []u8, keys: u16) void {
    std.mem.writeInt(u16, io[0x130..0x132], ~keys & 0x3ff, .little);
    self.check(io);
}

/// Re-reads KEYINPUT/KEYCNT from `io` (the 0x04000000 IO page) and raises the
/// keypad interrupt (IF bit 12) when the selected buttons satisfy the KEYCNT
/// condition. Selecting additional buttons re-arms it, so a held chord can
/// fire again.
pub fn check(self: *Self, io: []u8) void {
    // KEYCNT bits 10..13 are unused and always read back low.
    io[0x133] &= 0xc3;
    const control = std.mem.readInt(u16, io[0x132..0x134], .little);
    const mask = control & 0x3ff;
    // A newly selected button counts as a fresh press even while held, so drop
    // the previous match for the buttons the mask just gained.
    if (self.last) |*last| last.* &= self.mask | ~mask;
    self.mask = mask;
    if (control & 0x4000 == 0) return;

    const keys = ~std.mem.readInt(u16, io[0x130..0x132], .little) & 0x3ff;
    const all = control & 0x8000 != 0;
    const hit = if (all) keys & mask == mask else keys & mask != 0;
    // AND mode fires once per new chord; OR mode follows the button level.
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
