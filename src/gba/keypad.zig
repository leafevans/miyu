// SPDX-License-Identifier: MPL-2.0
//! GBA keypad: mirrors the ten buttons into KEYINPUT and implements the KEYCNT IRQ
//! condition. The host injects the pressed-button mask via `setKeys`; the only
//! retained input state is the chord that last matched.
const std = @import("std");
const Self = @This();
const registers = @import("register_map.zig");

/// KEYCNT button selection from the previous check.
mask: u16 = 0,
/// Last chord that satisfied KEYCNT, or null if it didn't.
last: ?u16 = null,

/// Sets the pressed-button mask (`keys` bits 0..9 set for held buttons) and writes
/// its inverse into KEYINPUT at 0x04000130. `io` is the 0x04000000 IO page; the
/// KEYCNT condition is re-evaluated afterwards.
pub fn setKeys(self: *Self, io: []u8, keys: u16) void {
    std.mem.writeInt(u16, io[registers.keyinput..][0..2], ~keys & 0x3ff, .little);
    self.check(io);
}

/// Re-reads KEYINPUT/KEYCNT from `io` (0x04000000 IO page) and raises the keypad IRQ
/// (IF bit 12) when the selected buttons satisfy the KEYCNT condition. Selecting more
/// buttons re-arms it, so a held chord can fire again.
pub fn check(self: *Self, io: []u8) void {
    // KEYCNT bits 10..13 are unused, always read back low.
    io[registers.keycnt + 1] &= 0xc3;
    const control = std.mem.readInt(u16, io[registers.keycnt..][0..2], .little);
    const mask = control & 0x3ff;
    // A newly selected button counts as a fresh press even while held, so drop the
    // previous match for the buttons the mask just gained.
    if (self.last) |*last| last.* &= self.mask | ~mask;
    self.mask = mask;
    if (control & 0x4000 == 0) return;

    const keys = ~std.mem.readInt(u16, io[registers.keyinput..][0..2], .little) & 0x3ff;
    const all = control & 0x8000 != 0;
    const hit = if (all) keys & mask == mask else keys & mask != 0;
    // AND mode fires once per new chord; OR mode follows the button level.
    if (hit and (!all or self.last != keys)) io[registers.iflag + 1] |= 0x10;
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
