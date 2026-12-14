// SPDX-License-Identifier: MPL-2.0
//! Game Boy Camera register file. The host supplies a 112x128 luminance frame
//! instead of a device handle; a capture expands it into 2-bit tiles in
//! cartridge RAM and leaves the rest of the album untouched.
const Self = @This();

/// A host-provided exposure: 112 rows of 128 samples, 0 black to 255 white.
pub const Image = [112][128]u8;

/// Retained value of each of the 54 registers at 0xA000-0xA07F.
registers: [54]u8 = @splat(0),
/// Optional host frame; capture does nothing while this is null.
image: ?Image = null,

/// Applies a write to the 0xA000-0xA07F register window and captures the host
/// frame when bit 0 of register 0 is set. The frame becomes the 0xE00 tile bytes
/// at offset 0x100 of `ram`; registers outside 0x00-0x35 are ignored, register 0
/// keeps only its two gain bits, and a capture needs `image` to be set.
pub fn write(self: *Self, addr: u16, value: u8, ram: *[0x20000]u8) void {
    const index = addr & 0x7f;
    if (index >= self.registers.len) return;
    self.registers[index] = if (index == 0) value & 6 else value;
    if (index != 0 or value & 1 == 0) return;
    const image = if (self.image) |*frame| frame else return;
    const exposure = (@as(u32, self.registers[2]) << 8) | self.registers[3];
    const tiles = ram[0x100..][0 .. 128 * 112 / 4];
    @memset(tiles, 0);
    for (image, 0..) |*line, y| {
        const row = (y / 8) * 256 + 2 * (y % 8);
        const matrix_row = 6 + 12 * (y % 4);
        for (line, 0..) |sample, x| {
            const gray = (@as(u32, sample) + 1) * exposure >> 8;
            // Registers 0x06-0x35 hold three thresholds for each of the sixteen
            // positions in a 4x4 block, selected by the pixel's position.
            const limits = self.registers[matrix_row + 3 * (x % 4) ..][0..3];
            const color: u8 = if (gray < limits[0]) 3 else if (gray < limits[1]) 2 else if (gray < limits[2]) 1 else 0;
            const offset = row + (x / 8) * 16;
            const shift: u3 = @intCast(7 - x % 8);
            tiles[offset] |= (color & 1) << shift;
            tiles[offset + 1] |= (color >> 1) << shift;
        }
    }
}
