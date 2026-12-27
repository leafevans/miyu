// SPDX-License-Identifier: MPL-2.0
//! GBA BIOS decompression (SWI 0x10..0x18): BitUnPack, LZ77, RLE, Huffman
//! and differential filters. Synchronous, capped at 256 KiB; approximate cycles.
// Decoders stop before output exceeds EWRAM.
const limit = 256 * 1024;

fn next(bus: anytype, src: *u32) u8 {
    defer src.* +%= 1;
    return bus.read8(src.*);
}

// `vbaBugCompat` is a GBA bus field; synthetic test buses and BIOS-only
// harnesses lack it, retaining hardware behavior.
fn vbaBugCompat(bus: anytype) bool {
    const T = @TypeOf(bus);
    const B = switch (@typeInfo(T)) {
        .pointer => |p| p.child,
        else => T,
    };
    switch (@typeInfo(B)) {
        .@"struct" => if (@hasField(B, "vba_bug_compat")) return bus.vba_bug_compat,
        else => {},
    }
    return false;
}

// Destination cursor for byte/halfword BIOS variants; halfword mode buffers an
// odd low byte so a back-reference can read it back in place.
const Output = struct {
    addr: u32,
    // Writes as halfwords rather than bytes.
    half: bool,
    // Low byte awaiting its partner in halfword mode.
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
/// (0x13), run-length (0x14/0x15) and differential filters (0x16..0x18).
/// `regs` is the ARM register file; the header at `regs[0]` carries output size
/// in its top 24 bits and `regs[1]` is the destination. Both advance past the
/// data; `cycles` gains approximate T-cycles.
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
                    // Back-reference can't reach before this call's output.
                    if (distance > len - remaining) return;
                    const block = (hi >> 4) + 3;
                    // The legacy BIOS bug allows a back-reference to exceed the declared output length.
                    // The bound is respected only in vbaBugCompat mode (Pokémon hacks);
                    // otherwise the whole block is copied, overrunning destination like hardware.
                    const count = if (vbaBugCompat(bus)) @min(remaining, block) else block;
                    cycles.* += count * @as(u32, if (out.half) 14 else 10);
                    for (0..count) |_| {
                        const addr = out.addr -% distance;
                        // A distance-one run may reference the buffered low byte.
                        const byte: u8 = if (!out.half)
                            bus.read8(addr)
                        else if (distance == 1 and out.addr & 1 != 0)
                            out.low
                        else
                            @truncate(bus.read16(addr & 0xfffffffe) >> @as(u4, @intCast((addr & 1) * 8)));
                        out.put(bus, byte);
                    }
                    remaining = if (remaining > block) remaining - block else 0;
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

// Differential filters 0x16..0x18: output is a running sum of the input.
// 0x16/0x17 accumulate bytes, 0x18 halfwords; halfword variants reject odd
// byte counts.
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

// Huffman decode. Each node is one byte: bits 0..5 child offset, bit 7 left leaf,
// bit 6 right leaf. Leaves hold 2/4/8-bit symbols packed LSB-first into 32-bit words;
// depth 0 means 8, others rejected. Bit budget caps malformed tree at 8 Mbit.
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

/// BIOS SWI 0x10 (BitUnPack): expands `len` bytes of `from`-bit fields into
/// `to`-bit fields, one 32-bit word at a time. `regs[2]` points to 8-byte param
/// block: source length, src/dst widths, bias added to nonzero fields (or all
/// if top bit set). `cycles` gains approximate T-cycles; registers advance.
pub fn unpack(bus: anytype, regs: *[4]u32, cycles: *u32) void {
    const info = regs[2];
    const len: u32 = bus.read16(info);
    const from = bus.read8(info +% 2);
    const to = bus.read8(info +% 3);
    if (from == 0 or from > 8 or from & (from - 1) != 0) return;
    // Any power-of-two to-width up to 32 accepted, even narrower than source.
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
