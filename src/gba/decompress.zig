// SPDX-License-Identifier: MPL-2.0
//! GBA BIOS decompression services (SWI 0x10..0x18): BitUnPack, LZ77,
//! run-length, Huffman and the differential filters, writing through the bus.
//! Decoding is synchronous and capped at 256 KiB, and the cycle counts are
//! approximate.
// Synchronous decoders stop before the output would exceed EWRAM.
const limit = 256 * 1024;

fn next(bus: anytype, src: *u32) u8 {
    defer src.* +%= 1;
    return bus.read8(src.*);
}

// Destination cursor for the byte and halfword BIOS variants; halfword output
// buffers an odd low byte so a back-reference can read it back in place.
const Output = struct {
    addr: u32,
    // Writes go out as halfwords rather than bytes.
    half: bool,
    // Low byte waiting for its partner in halfword mode.
    low: u8 = 0,

    fn put(self: *Output, bus: anytype, byte: u8) void {
        if (!self.half) {
            bus.write8(self.addr, byte);
        } else if (self.addr & 1 == 0) {
            self.low = byte;
        } else {
            bus.write16(self.addr - 1, self.low | (@as(u16, byte) << 8));
        }
        self.addr +%= 1;
    }
};

/// Runs the BIOS block-decompression services: LZ77 (0x11/0x12), Huffman
/// (0x13), run-length (0x14/0x15) and the differential filters (0x16..0x18). `regs`
/// holds the ARM register file; the 32-bit header at `regs[0]` supplies the
/// output size in its top 24 bits and `regs[1]` is the destination address.
/// Both are advanced past the data and `cycles` gains approximate T-cycles.
pub fn decode(bus: anytype, id: u8, regs: *[4]u32, cycles: *u32) void {
    const base = regs[0] & 0xfffffffc;
    const header = bus.read32(base);
    const len = header >> 8;
    if (len == 0 or len > limit) return;
    cycles.* += 20;
    if (id == 0x13) return huffman(bus, regs, base, len, @truncate(header), cycles);
    if (id >= 0x16) return unfilter(bus, regs, base +% 4, len, id, cycles);
    var src = base +% 4;
    var out: Output = .{ .addr = regs[1], .half = id == 0x12 or id == 0x15 };
    // The *Vram variants (0x12, 0x15) write halfwords.
    if (out.half) out.addr &= 0xfffffffe;
    var remaining = len;
    if (id <= 0x12) {
        while (remaining != 0) {
            cycles.* += 14;
            var flags = next(bus, &src);
            for (0..8) |_| {
                if (remaining == 0) break;
                cycles.* += 32;
                if (flags & 0x80 == 0) {
                    out.put(bus, next(bus, &src));
                    remaining -= 1;
                } else {
                    const hi: u32 = next(bus, &src);
                    const distance = ((hi & 15) << 8) + next(bus, &src) + 1;
                    // A back-reference may not reach before the start of this
                    // call's output.
                    if (distance > len - remaining) return;
                    const count = @min(remaining, (hi >> 4) + 3);
                    cycles.* += count * @as(u32, if (out.half) 14 else 10);
                    for (0..count) |_| {
                        const addr = out.addr -% distance;
                        // A distance-one run can reference the buffered low byte.
                        const byte: u8 = if (!out.half)
                            bus.read8(addr)
                        else if (distance == 1 and out.addr & 1 != 0)
                            out.low
                        else
                            @truncate(bus.read16(addr & 0xfffffffe) >> @as(u4, @intCast((addr & 1) * 8)));
                        out.put(bus, byte);
                    }
                    remaining -= count;
                }
                flags <<= 1;
            }
        }
        // Flush a buffered low byte so a Vram output ends on a whole halfword.
        if (out.half and out.addr & 1 != 0) bus.write16(out.addr - 1, out.low);
        regs[3] = 0;
    } else {
        while (remaining != 0) {
            const control: u32 = next(bus, &src);
            const repeat = control & 128 != 0;
            const count = @min(remaining, if (repeat) (control & 127) + 3 else control + 1);
            cycles.* += 1 + count * @as(u32, if (repeat) 1 else 2);
            const value = if (repeat) next(bus, &src) else 0;
            for (0..count) |_| out.put(bus, if (repeat) value else next(bus, &src));
            remaining -= count;
        }
        for (0..((4 -% len) & 3)) |_| out.put(bus, 0);
    }
    regs[0] = src;
    regs[1] = out.addr;
}

// Differential filters 0x16..0x18: the output is a running sum of the input.
// 0x16 and 0x17 accumulate bytes and 0x18 halfwords, and the halfword variants
// reject an odd byte count.
fn unfilter(bus: anytype, regs: *[4]u32, start: u32, len: u32, id: u8, cycles: *u32) void {
    var src = start;
    var out: Output = .{ .addr = regs[1], .half = id != 0x16 };
    if (out.half) {
        if (len & 1 != 0) return;
        out.addr &= 0xfffffffe;
    }
    if (id == 0x18) {
        var sum: u16 = 0;
        for (0..len / 2) |_| {
            sum +%= bus.read16(src);
            bus.write16(out.addr, sum);
            src +%= 2;
            out.addr +%= 2;
        }
    } else {
        var sum: u8 = 0;
        for (0..len) |_| {
            sum +%= next(bus, &src);
            out.put(bus, sum);
        }
    }
    cycles.* += len * @as(u32, if (id == 0x18) 2 else 4);
    regs[0] = src;
    regs[1] = out.addr;
}

// Huffman decode. Each tree node is one byte: bits 0..5 offset its children,
// bit 7 marks a left leaf and bit 6 a right leaf. Leaves hold 2-, 4- or
// 8-bit symbols packed least significant first into 32-bit words; a zero
// depth byte means 8 and other depths are rejected. The bit budget bounds a
// malformed tree to 8 Mbit of input so a bad stream cannot stall.
fn huffman(bus: anytype, regs: *[4]u32, base: u32, len: u32, kind: u8, cycles: *u32) void {
    var width = kind & 15;
    if (width == 0) width = 8;
    if (width == 1 or 32 % width != 0) return;
    const symbol_mask: u32 = (@as(u32, 1) << @intCast(width)) - 1;
    const tree = base +% 4;
    const size = (@as(u32, bus.read8(tree)) + 1) * 2;
    var src = tree +% size;
    var dst = regs[1];
    var bits: u32 = 0;
    var left: u8 = 0;
    var budget: u32 = limit * 32;
    defer cycles.* += limit * 32 - budget;
    for (0..(len + 3) / 4) |_| {
        var word: u32 = 0;
        var shift: u8 = 0;
        while (shift < 32) : (shift += width) {
            var pos: u32 = 1;
            while (true) {
                if (budget == 0) return;
                budget -= 1;
                if (left == 0) {
                    bits = bus.read32(src);
                    src +%= 4;
                    left = 32;
                }
                const right = bits >> 31;
                bits <<= 1;
                left -= 1;
                const node = bus.read8(tree +% pos);
                pos = (pos & 0xfffffffe) + 2 * (@as(u32, node & 63) + 1) + right;
                if (pos >= size) return;
                if (node & (if (right == 0) @as(u8, 128) else 64) != 0) {
                    const symbol: u32 = bus.read8(tree +% pos);
                    word |= (symbol & symbol_mask) << @intCast(shift);
                    break;
                }
            }
        }
        bus.write32(dst, word);
        dst +%= 4;
    }
    regs[0] = src;
    regs[1] = dst;
}

/// Runs BIOS SWI 0x10 (BitUnPack): expands `len` bytes of `from`-bit fields
/// into `to`-bit fields, one 32-bit output word at a time. `regs[2]` points at
/// the 8-byte parameter block: source length, source and destination widths,
/// then a bias added to nonzero fields, or to every field when its top bit is
/// set. `cycles` gains approximate T-cycles and the registers are advanced.
pub fn unpack(bus: anytype, regs: *[4]u32, cycles: *u32) void {
    const info = regs[2];
    const len: u32 = bus.read16(info);
    const from = bus.read8(info +% 2);
    const to = bus.read8(info +% 3);
    if (from == 0 or from > 8 or from & (from - 1) != 0) return;
    // Any to-width from {1, 2, 4, 8, 16, 32} is accepted, including narrower
    // fields than the source; BitUnPack is not limited to widening.
    if (to == 0 or to > 32 or to & (to - 1) != 0 or len * to / from > limit) return;
    const fields: u32 = 8 / @as(u32, from);
    cycles.* += len * (fields + 1);
    const bias = bus.read32(info +% 4);
    const mask = (@as(u32, 1) << @intCast(from)) - 1;
    var shift: u8 = 0;
    var word: u32 = 0;
    for (0..len) |_| {
        var byte: u32 = next(bus, &regs[0]);
        for (0..fields) |_| {
            var value = byte & mask;
            byte >>= @intCast(from);
            if (value != 0 or bias >> 31 != 0) value += bias & 0x7fffffff;
            word |= value << @intCast(shift);
            shift += to;
            if (shift == 32) {
                bus.write32(regs[1], word);
                regs[1] +%= 4;
                word = 0;
                shift = 0;
            }
        }
    }
}
