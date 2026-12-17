// SPDX-License-Identifier: MPL-2.0
//! Side-effect-conscious CPU byte-map access for debugger inspection, stack
//! walks and disassembly. Everything goes through the active machine's bus
//! byte view so GB access restrictions and 16-bit wrapping apply. GBA IO and
//! save devices keep their read side effects, which is why disassembly and
//! stack scans only use byte reads: halfword reads can clock EEPROM or RTC
//! GPIO. Pokes are debugger writes through the same map, not raw memory writes.

const Core = @import("../core.zig").Core;

/// Current CPU byte map (GB access restrictions, 16-bit wrap). Avoid GBA
/// halfword reads here: they can clock EEPROM or RTC GPIO.
pub fn peek(core: *Core, addr: u32) u8 {
    return switch (core.*) {
        .gb => |*m| m.bus.read(@truncate(addr)),
        .gba => |*m| m.bus.read8(addr),
    };
}

/// Writes one byte through the CPU byte map; GBA IO/save side effects apply.
pub fn poke(core: *Core, addr: u32, value: u8) void {
    switch (core.*) {
        .gb => |*m| m.bus.write(@truncate(addr), value),
        .gba => |*m| m.bus.write8(addr, value),
    }
}

/// Little-endian 16-bit value assembled from two byte-map reads.
pub fn readWord16(core: *Core, addr: u32) u32 {
    return @as(u32, peek(core, addr)) | (@as(u32, peek(core, addr +% 1)) << 8);
}

/// Little-endian 32-bit value assembled from four byte-map reads.
pub fn readWord32(core: *Core, addr: u32) u32 {
    return @as(u32, peek(core, addr)) |
        (@as(u32, peek(core, addr +% 1)) << 8) |
        (@as(u32, peek(core, addr +% 2)) << 16) |
        (@as(u32, peek(core, addr +% 3)) << 24);
}
