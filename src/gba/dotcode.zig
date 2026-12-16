// SPDX-License-Identifier: MPL-2.0
//! Renders and decodes the dot code stored on e-Reader cards: a 40-row,
//! 992-dot raster split into 35-dot data blocks with address blocks between
//! them and RS(64,48) parity inside each block. Only the dots are kept, so the
//! white margins around the printed block are implied.
const std = @import("std");

/// Returns whether `size` is one of the card image sizes `Strip.load` accepts:
/// raw dot columns, addressed blocks, expanded codewords or reduced images.
pub fn valid(size: usize) bool {
    return switch (size) {
        1308, 1344, 1872, 3520, 2076, 2112, 2912, 5456 => true,
        else => false,
    };
}

/// One decoded card strip: 40 rows of 992 dot columns, packed MSB first with
/// the white margins excluded.
pub const Strip = struct {
    /// Dot rows, 124 bytes each; bit 7 of a byte is its leftmost column.
    rows: [40][124]u8,

    /// Returns the dot at column `x` (0-991) and row `y` (0-39) as 0 or 1, and 0
    /// outside the strip.
    pub fn get(self: *const Strip, x: usize, y: usize) u8 {
        if (x >= 992 or y >= 40) return 0;
        return (self.rows[y][x / 8] >> @intCast(7 - x % 8)) & 1;
    }

    // Sets one dot at column `x` and row `y`; callers stay inside the raster.
    pub fn mark(self: *Strip, x: usize, y: usize) void {
        self.rows[y][x / 8] |= @as(u8, 0x80) >> @intCast(x % 8);
    }

    // Draws the rounded 5x5 alignment blocks and the 16-bit address code that
    // separates this data block from the next.
    fn boundary(self: *Strip, x: usize, index: usize) void {
        for ([_]usize{ 0, 35 }) |top| {
            for (0..5) |dy| {
                const inset: usize = @intFromBool(dy == 0 or dy == 4);
                for (inset..5 - inset) |dx| self.mark(x + dx, top + dy);
            }
        }
        // Address parity is affine in the six index bits, so XORing the basis
        // word of every set bit gives the parity word for this block.
        var code: u16 = 1023;
        for ([_]u16{ 1174, 2628, 4233, 8826, 16629, 33410 }, 0..) |basis, bit| {
            if ((index >> @intCast(bit)) & 1 != 0) code ^= basis ^ 1023;
        }
        self.mark(x + 2, 7);
        for (0..16) |bit| {
            if ((code >> @intCast(bit)) & 1 != 0) self.mark(x + 2, 31 - bit);
        }
    }

    // Draws one 104-byte data block: one fixed 5-bit symbol per nibble, most
    // significant bit first, inside the block's rounded corners.
    fn draw(self: *Strip, x: usize, data: []const u8) void {
        for ([_]usize{ 2, 37 }) |y| {
            for (0..6) |i| {
                self.mark(x + 8 + 2 * i, y);
                self.mark(x + 21 + 2 * i, y);
            }
        }
        const symbols = [_]u8{ 0, 1, 2, 18, 4, 5, 6, 22, 8, 9, 10, 20, 12, 13, 17, 16 };
        var pos: usize = 0;
        for (4..36) |y| {
            const inset: usize = if (y < 7 or y >= 33) 7 else 3;
            for (inset..40 - inset) |dx| {
                const byte = data[pos / 10];
                const symbol = symbols[if (pos % 10 < 5) byte >> 4 else byte & 15];
                if ((symbol >> @intCast(4 - pos % 5)) & 1 != 0) self.mark(x + dx, y);
                pos += 1;
            }
        }
    }

    /// Decodes `data` into dots and asserts `valid(data.len)`. Raw dot columns
    /// (3520 or 5456 bytes, 44 rows) copy source rows 2-41 into strip rows 0-39
    /// and clear the low five bits of each row's final byte; other sizes arrive
    /// as 104-byte blocks or as reduced images that get a generated header block
    /// first.
    pub fn load(self: *Strip, data: []const u8) void {
        std.debug.assert(valid(data.len));
        for (&self.rows) |*row| @memset(row, 0);
        if (data.len == 3520 or data.len == 5456) {
            const width = data.len / 44;
            for (&self.rows, 2..) |*row, y| {
                @memcpy(row[0..width], data[y * width ..][0..width]);
                row[123] &= 0xe0;
            }
            return;
        }
        const long = data.len >= 2076;
        const count: usize = if (long) 28 else 18;
        const start: usize = if (long) 25 else 1;
        var raw: [2912]u8 = undefined;
        const blocks = if (data.len == count * 104) data else encode(&raw, data, long);
        for (0..count + 1) |i| self.boundary(i * 35, start + i);
        for (0..count) |i| self.draw(i * 35, blocks[i * 104 ..][0..104]);
    }

    /// Packs the strip back into a raw scanner bitmap: 44 rows with two blank
    /// rows above and below the 40 dot rows. `out.len` must be 5456 (full
    /// 124-byte rows) or 3520 (short 80-byte rows); returns false otherwise.
    /// `load` reverses this for both sizes.
    pub fn writeRaw(self: *const Strip, out: []u8) bool {
        if (out.len != 5456 and out.len != 3520) return false;
        @memset(out, 0);
        const width = out.len / 44;
        const copy = @min(width, self.rows[0].len);
        for (&self.rows, 2..) |*row, y| {
            @memcpy(out[y * width ..][0..copy], row[0..copy]);
            // Match `load`: raw rows use only the upper three bits of byte 123.
            if (width == 124) out[y * width + 123] &= 0xe0;
        }
        return true;
    }
};

// Carry-less product in GF(256) reduced by x^8 + x^7 + x^2 + x + 1.
fn multiply(a: u8, b: u8) u8 {
    var x = a;
    var y = b;
    var product: u8 = 0;
    while (y != 0) : (y >>= 1) {
        if (y & 1 != 0) product ^= x;
        x = (x << 1) ^ (if (x & 0x80 != 0) @as(u8, 0x87) else 0);
    }
    return product;
}

// RS(64,48) over GF(256) with the 0x187 field polynomial. The 16 parity
// bytes are stored inverted (complemented).
fn parity(data: []const u8) [16]u8 {
    const generator = [_]u8{ 241, 159, 42, 218, 101, 142, 1, 62, 1, 142, 101, 218, 42, 159, 241, 1 };
    var p: [16]u8 = @splat(0);
    for (data) |byte| {
        const feedback = byte ^ p[0];
        for (generator[0..15], 0..) |g, j| p[j] = multiply(feedback, g) ^ p[j + 1];
        p[15] = multiply(feedback, generator[15]);
    }
    for (&p) |*b| b.* = ~b.*;
    return p;
}

// Builds the 48-byte header codeword that reduced images leave out: the fixed
// publisher fields with the card's own 12 header bytes folded in and the two
// checksums.
fn expand(data: []const u8, long: bool) [48]u8 {
    var h: [48]u8 = @splat(0);
    h[0..16].* = if (long) .{ 0x00, 0x30, 0x01, 0x02, 0x00, 0x01, 0x08, 0x10, 0x00, 0x00, 0x10, 0x12, 0x00, 0x00, 0x01, 0x00 } else .{ 0x00, 0x30, 0x01, 0x01, 0x00, 0x01, 0x05, 0x10, 0x00, 0x00, 0x10, 0x13, 0x00, 0x00, 0x02, 0x00 };
    h[16..38].* = .{ 0x00, 0x00, 0x10, 0x00, 0x00, 0x19, 0x00, 0x00, 0x00, 0x08, 0x4e, 0x49, 0x4e, 0x54, 0x45, 0x4e, 0x44, 0x4f, 0x00, 0x22, 0x00, 0x09 };
    h[12] = data[1];
    h[13] = data[0];
    @memcpy(h[16..18], data[2..4]);
    @memcpy(h[38..46], data[4..12]);
    for (data[0..12]) |b| h[46] ^= b;
    var sum: u16 = 0;
    var i: usize = 12;
    while (i < data.len) : (i += 48) {
        var fragment: u8 = 0;
        for (0..24) |j| {
            const word = data[i + 2 * j ..][0..2];
            fragment ^= word[0] ^ word[1];
            sum +%= std.mem.readInt(u16, word, .big);
        }
        h[47] +%= fragment;
    }
    std.mem.writeInt(u16, h[19..21], ~sum, .big);
    for (h[0..47]) |b| h[47] +%= b;
    h[47] = ~h[47];
    return h;
}

// Packs card data into the raw strip image: 18 blocks of 104 bytes for a short
// card or 28 for a long one, each starting with two address bytes.
// Writes through `raw`; the returned slice is the part that is used.
fn encode(raw: *[2912]u8, data: []const u8, long: bool) []const u8 {
    const headers = [2][24]u8{
        .{ 0x00, 0x02, 0x00, 0x01, 0x40, 0x10, 0x00, 0x1c, 0x10, 0x6f, 0x40, 0xda, 0x39, 0x25, 0x8e, 0xe0, 0x7b, 0xb5, 0x98, 0xb6, 0x5b, 0xcf, 0x7f, 0x72 },
        .{ 0x00, 0x03, 0x00, 0x19, 0x40, 0x10, 0x00, 0x2c, 0x0e, 0x88, 0xed, 0x82, 0x50, 0x67, 0xfb, 0xd1, 0x43, 0xee, 0x03, 0xc6, 0xc6, 0x2b, 0x2c, 0x93 },
    };
    const header = headers[@intFromBool(long)];
    const count: usize = if (long) 44 else 28;
    const reduced = data.len < count * 48;
    const out = raw[0..if (long) @as(usize, 2912) else 1872];
    @memset(out, 0);
    for (0..out.len / 104) |i| @memcpy(out[i * 104 ..][0..2], header[i * 2 % 24 ..][0..2]);
    // Interleave codewords by column, skipping the two address bytes.
    for (0..count) |i| {
        var word: [64]u8 = undefined;
        if (reduced and i == 0) {
            word[0..48].* = expand(data, long);
        } else {
            const offset = if (reduced) i * 48 - 36 else i * 48;
            @memcpy(word[0..48], data[offset..][0..48]);
        }
        word[48..64].* = parity(word[0..48]);
        for (word, 0..) |b, j| {
            const n = j * count + i;
            out[n / 102 * 104 + 2 + n % 102] = b;
        }
    }
    return out;
}

test "RS parity for sequential input" {
    var data: [48]u8 = undefined;
    for (&data, 0..) |*b, i| b.* = @intCast(i);
    try std.testing.expectEqualSlices(u8, &.{ 104, 185, 81, 99, 228, 223, 32, 224, 6, 8, 37, 174, 70, 181, 4, 216 }, &parity(&data));
}

test "short and long reduced, parsed and raw strips agree" {
    for ([_]usize{ 1308, 2076 }) |size| {
        var input: [2076]u8 = undefined;
        for (&input, 0..) |*b, i| b.* = @truncate(i);
        const data = input[0..size];
        var full: [2112]u8 = undefined;
        full[0..48].* = expand(data, size == 2076);
        @memcpy(full[48 .. size + 36], data[12..]);
        var a: Strip = undefined;
        var b: Strip = undefined;
        a.load(data);
        b.load(full[0 .. size + 36]);
        try std.testing.expectEqualDeep(a, b);
        var raw: [2912]u8 = undefined;
        b.load(encode(&raw, data, size == 2076));
        try std.testing.expectEqualDeep(a, b);
        try std.testing.expect(a.get(1, 0) == 1 and a.get(0, 0) == 0);
    }
}
