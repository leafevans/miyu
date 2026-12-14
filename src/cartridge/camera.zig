// SPDX-License-Identifier: MPL-2.0
// Reference: mGBA gb/mbc/pocket-cam.c, Jeffrey Pfau and contributors.

const Self = @This();
pub const Image = [112][128]u8;

registers: [54]u8 = @splat(0),
image: ?Image = null,

/// The host supplies a deterministic monochrome exposure, not a device handle.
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
        for (line, 0..) |sample, x| {
            const gray = (@as(u32, sample) + 1) * exposure >> 8;
            const matrix = 6 + 3 * ((y % 4) * 4 + (x % 4));
            const limits = self.registers[matrix..][0..3];
            const color: u8 = if (gray < limits[0]) 3 else if (gray < limits[1]) 2 else if (gray < limits[2]) 1 else 0;
            const offset = ((y / 8) * 16 + x / 8) * 16 + 2 * (y % 8);
            const shift: u3 = @intCast(7 - x % 8);
            tiles[offset] |= (color & 1) << shift;
            tiles[offset + 1] |= (color >> 1) << shift;
        }
    }
}
