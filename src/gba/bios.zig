// SPDX-License-Identifier: MPL-2.0
//! HLE implementations of the GBA BIOS SWIs: integer math, affine transforms,
//! decompression, memory copy/fill and reset. Clock counts approximate the BIOS
//! loops. SoftReset needs CPU context and lives in `Gba.swiWithCpu`; sound
//! driver/music player services are safe no-ops except SWI 0x2A, which fills
//! the caller's callable jump list; unknown ids are safe no-ops.
const std = @import("std");
const decompress = @import("decompress.zig");

const io = 0x04000000;

/// Synthetic `bx lr` at the end of the BIOS image, used as the callable pointer
/// written into SoundDriverGetJumpList entries. `Gba.read8` supplies its bytes.
pub const nop_call: u32 = 0x00003ffc;

/// Fixed clocks a SWI adds beyond the instruction fetch. The hardware GBASwi16
/// call charges 45 for Div/DivArm/Sqrt/ArcTan/ArcTan2 (two already counted as
/// refill slots); transfer calls add 48 for setup, failed final condition, and
/// register restore.
pub fn dispatchCycles(id: u8) u32 {
    return switch (id) {
        0x06...0x0a => 45 - 2,
        0x0b, 0x0c => 45 - 2 + 48,
        else => 0,
    };
}

/// Runs HLE BIOS call `id` with r0–r3 from `regs`, returning the clocks it
/// consumes including base dispatch. Results write back through `regs`; bus
/// accesses go through the borrowed `bus`. Unimplemented services are stubs
/// that leave registers untouched.
pub fn service(bus: anytype, id: u8, regs: *[4]u32) !u32 {
    var cycles: u32 = 3;
    switch (id) {
        // No-op services: SoundDriver* (0x1a..0x1e), MusicPlayer* (0x20..0x24),
        // 0x25..0x27, SoundDriverVsync* (0x28..0x29), MultiBoot, HardReset,
        // CustomHalt and SoundChannelClear. Real BIOS returns at once and the
        // HLE table treats them as no-ops, so a plain return matches. SoftReset
        // (0x00) is handled earlier by `Gba.swiWithCpu`; the 0x00 case here is
        // a defensive no-op. SoundDriverGetJumpList (0x2a) is implemented below.
        0x00, 0x1a...0x1e, 0x20...0x29 => {},
        0x01 => cycles += reset(bus, regs[0]),
        0x06, 0x07 => cycles += divide(regs, id == 0x07),
        0x08 => regs[0] = sqrt(regs[0], &cycles),
        0x09 => regs[0] = @bitCast(arcTan(@bitCast(regs[0]), regs, &cycles)),
        0x0a => {
            regs[0] = arcTan2(@bitCast(regs[0]), @bitCast(regs[1]), regs, &cycles);
            regs[3] = 0x170;
        },
        0x0d => regs.* = .{ 0xbaae187f, 1, regs[2], 0x4000 },
        0x0e, 0x0f => {
            if (regs[2] > 0x10000) return cycles;
            affine(bus, regs, id == 0x0f);
            cycles += regs[2] * @as(u32, if (id == 0x0f) 7 else 13);
        },
        0x10 => decompress.unpack(bus, regs, &cycles),
        0x11...0x18 => decompress.decode(bus, id, regs, &cycles),
        // Transfer SWIs normally queue through the bus (gba.zig); direct HLE
        // callers still see the official BIOS clobber of r3.
        0x0b, 0x0c => regs[3] = 0x170,
        0x19 => {
            const mode = bus.read16(io + 0x88) & 0xc000;
            bus.write16(io + 0x88, mode | @as(u16, if (regs[0] == 0) 0 else 0x200));
        },
        0x1f => {
            const freq: f64 = @floatFromInt(bus.read32(regs[0] +% 4));
            const key: f64 = @floatFromInt(regs[1] & 0xff);
            const fine: f64 = @floatFromInt(regs[2] & 0xff);
            regs[0] = @intFromFloat(@min(0xffffffff, freq * @exp2((key + fine / 256 - 180) / 12)));
        },
        0x2a => {
            // SoundDriverGetJumpList: four stmia {r1,r3-r10} write 36 copies of the NopCall
            // pointer (144 bytes); r0 advances by 144, r1 becomes 0, and r3 is clobbered
            // with the pointer.
            var addr = regs[0];
            for (0..36) |_| {
                bus.write32(addr, nop_call);
                addr +%= 4;
            }
            regs[0] = addr;
            regs[1] = 0;
            regs[3] = nop_call;
        },
        // Unknown SWIs: safe stub, keep the machine alive instead of failing.
        else => {},
    }
    return cycles;
}

fn reset(bus: anytype, flags: u32) u32 {
    bus.write16(io, 0x80);
    var cycles: u32 = 1;
    // Leave the top 512 bytes of IWRAM for BIOS stacks and IRQ state.
    inline for (.{ .{ 2, 0x40000, 6 }, .{ 3, 0x7e00, 1 }, .{ 5, 0x400, 2 }, .{ 6, 0x18000, 2 }, .{ 7, 0x400, 1 } }, 0..) |region, bit| {
        if (flags & (1 << bit) != 0) {
            for (0..region[1] / 4) |i| bus.write32((region[0] << 24) + @as(u32, @intCast(i * 4)), 0);
            cycles += region[1] / 4 * region[2];
        }
    }
    if (flags & 0x20 != 0) {
        for ([_]u32{ 0x128, 0x12a, 0x140 }) |i| bus.write16(io + i, 0);
        bus.write16(io + 0x134, 0x8000);
        bus.write32(io + 0x150, 0);
        bus.write32(io + 0x154, 0);
        cycles += 6;
    }
    if (flags & 0x40 != 0) {
        // Channel 3 plays a wave bank the CPU can't see; enable the unit so
        // bank select and wave RAM writes apply, swap once to wipe the playing
        // bank, swap back, and clear the CPU-visible bank too.
        bus.write16(io + 0x84, 0x80);
        bus.write16(io + 0x70, 0x40);
        for (0..4) |i| bus.write32(io + 0x90 + @as(u32, @intCast(i * 4)), 0);
        bus.write16(io + 0x70, 0);
        for (0x60 / 2..0x86 / 2) |i| bus.write16(io + @as(u32, @intCast(i * 2)), 0);
        bus.write16(io + 0x88, 0x200);
        for (0..4) |i| bus.write32(io + 0x90 + @as(u32, @intCast(i * 4)), 0);
        cycles += 24;
    }
    if (flags & 0x80 != 0) {
        bus.write16(io + 4, 0);
        for (0x08 / 2..0x56 / 2) |i| {
            const addr: u32 = @intCast(i * 2);
            bus.write16(io + addr, switch (addr) {
                0x20, 0x26, 0x30, 0x36 => 0x100,
                else => 0,
            });
        }
        for (0xb0 / 4..0xe0 / 4) |i| bus.write32(io + @as(u32, @intCast(i * 4)), 0);
        for (0x100 / 4..0x110 / 4) |i| bus.write32(io + @as(u32, @intCast(i * 4)), 0);
        bus.write16(io + 0x200, 0);
        bus.write16(io + 0x202, 0xffff);
        bus.write16(io + 0x204, 0);
        bus.write16(io + 0x208, 0);
        cycles += 60;
    }
    return cycles;
}

fn mulWait(product: i32) u32 {
    const bits: u32 = @bitCast(if (product < 0) ~product else product);
    return @max(1, 4 - @clz(bits) / 8);
}

// Preserve the fixed-point intermediates exposed in the scratch registers.
fn arcTan(x: i32, regs: *[4]u32, cycles: *u32) i32 {
    const square = x *% x;
    cycles.* += 37 + mulWait(square);
    const a = -(square >> 14);
    var b: i32 = 0xa9;
    for ([_]i32{ 0x390, 0x91c, 0xfb6, 0x16aa, 0x2081, 0x3651, 0xa2f9 }) |k| {
        const product = b *% a;
        cycles.* += mulWait(product);
        b = (product >> 14) + k;
    }
    regs[1] = @bitCast(a);
    regs[3] = @bitCast(b);
    return (x *% b) >> 16;
}

fn arcTan2(x: i32, y: i32, regs: *[4]u32, cycles: *u32) u32 {
    if (x == 0 or y == 0) cycles.* += 11;
    if (y == 0) return if (x < 0) 0x8000 else 0;
    if (x == 0) return if (y < 0) 0xc000 else 0x4000;
    const horizontal = @abs(x) >= @abs(y);
    const num: i64 = if (horizontal) y else x;
    const angle = arcTan(@intCast(@divTrunc(num << 14, if (horizontal) x else y)), regs, cycles);
    const base: i32 = if (horizontal) (if (x < 0) 0x8000 else 0x10000) else (if (y < 0) 0xc000 else 0x4000);
    return @as(u32, @intCast(if (horizontal) base + angle else base - angle)) & 0xffff;
}

fn signed(v: u16) i32 {
    return @as(i16, @bitCast(v));
}

fn affine(bus: anytype, regs: *const [4]u32, obj: bool) void {
    var src = regs[0];
    var dst = regs[1];
    const stride = if (obj) regs[3] else 2;
    for (0..regs[2]) |_| {
        const scale = if (obj) src else src +% 12;
        const sx = signed(bus.read16(scale));
        const sy = signed(bus.read16(scale +% 2));
        const phase: f64 = @floatFromInt(bus.read16(scale +% 4) >> 8);
        const angle = phase * (std.math.pi / 128.0);
        const sin: i32 = @intFromFloat(@sin(angle) * 16384);
        const cos: i32 = @intFromFloat(@cos(angle) * 16384);
        const a = (sx * cos) >> 14;
        const b = -((sx * sin) >> 14);
        const c = (sy * sin) >> 14;
        const d = (sy * cos) >> 14;
        if (!obj) {
            const cx = signed(bus.read16(src +% 8));
            const cy = signed(bus.read16(src +% 10));
            const rx = bus.read32(src) -% @as(u32, @bitCast(a * cx +% b * cy));
            const ry = bus.read32(src +% 4) -% @as(u32, @bitCast(c * cx +% d * cy));
            bus.write32(dst +% 8, rx);
            bus.write32(dst +% 12, ry);
        }
        for ([_]i32{ a, b, c, d }) |v| {
            bus.write16(dst, @truncate(@as(u32, @bitCast(v))));
            dst +%= stride;
        }
        if (!obj) dst +%= 8;
        src +%= if (obj) @as(u32, 8) else 20;
    }
}

fn divide(regs: *[4]u32, reverse: bool) u32 {
    const n: i32 = @bitCast(regs[@intFromBool(reverse)]);
    const d: i32 = @bitCast(regs[@intFromBool(!reverse)]);
    // Match the non-blocking HLE result on division by zero. Widen before dividing.
    const q: i64 = if (d == 0) (if (n < 0) @as(i64, -1) else 1) else @divTrunc(@as(i64, n), d);
    regs[0] = @truncate(@as(u64, @bitCast(q)));
    regs[1] = @bitCast(@as(i32, @intCast(n - q * d)));
    regs[3] = @intCast(@abs(q));
    const loops: u32 = @max(1, @clz(d) -| @clz(n));
    return 11 + 13 * loops;
}

fn sqrt(value: u32, cycles: *u32) u32 {
    if (value == 0) {
        cycles.* += 53;
        return 0;
    }
    cycles.* += 15;
    var bound: u32 = 1;
    var upper = value;
    while (bound < upper) {
        upper >>= 1;
        bound <<= 1;
        cycles.* += 6;
    }
    const limit = value >> 1;
    while (true) {
        // Count the BIOS shift/subtract loops but use native division.
        var lower = bound;
        cycles.* += 6 + 5 + 8;
        while (lower <= limit) : (lower <<= 1) {
            cycles.* += 8;
            if (lower < limit) cycles.* += 5;
        }
        const next = (bound + value / bound) >> 1;
        if (next >= bound) return bound;
        bound = next;
    }
}

/// A queued CpuSet or CpuFastSet transfer. `advance` moves at most eight units
/// per call so the CPU can interleave; `init` returns null when the count is
/// zero or the source is below EWRAM.
pub const Transfer = struct {
    /// Source address, advanced after each copied unit.
    src: u32,
    /// Destination address, advanced after each written unit.
    dst: u32,
    /// Units left: CpuSet count, or CpuFastSet rounded up to a group of 8.
    remaining: u32,
    /// Transfer width in bytes, 2 or 4.
    width: u32,
    /// True for CpuFastSet (always word groups of eight).
    fast: bool,
    /// Preloaded value for a fixed source, or null when every unit is read.
    fill: ?u32,

    /// Parses source/dest/control in `regs` and latches a fill value. `fast`
    /// selects CpuFastSet. Returns null for a zero count or a source below
    /// EWRAM (DMA can't read it). The BIOS also clobbers r3 with 0x170.
    pub fn init(bus: anytype, regs: *[4]u32, fast: bool) ?Transfer {
        regs[3] = 0x170;
        const control = regs[2];
        const count = control & 0x1fffff;
        if (count == 0 or regs[0] < 0x02000000) return null;
        const width: u32 = if (fast or control & (1 << 26) != 0) 4 else 2;
        const fixed = control & (1 << 24) != 0;
        // The bus aligns normal memory, but SRAM decodes every address bit.
        const src = if (fixed) regs[0] & ~(width - 1) else regs[0];
        return .{
            .src = src,
            .dst = regs[1],
            .width = width,
            .fast = fast,
            .remaining = if (fast) (count + 7) & ~@as(u32, 7) else count,
            .fill = if (!fixed) null else if (width == 4) bus.read32(src) else bus.read16(src),
        };
    }

    /// Runs one batch of at most eight units, returning its clocks capped at
    /// 255 (the rest goes to timing debt). Fast copies load the whole register
    /// group before the first store.
    pub fn advance(self: *Transfer, bus: anytype) u8 {
        const count: u8 = @min(self.remaining, 8);
        // hle-bios.s: CMP, LDM (+2), STM (+1), taken branch. CpuFastSet
        // amortizes the loop over eight words; a fill omits the LDM.
        const loops: u16 = if (self.fast) 1 else count;
        var cycles: u16 = loops * @as(u16, if (self.fill == null) 7 else 5);
        for (0..count) |i| {
            const offset = @as(u32, @intCast(i)) * self.width;
            const sequential = self.fast and i != 0;
            if (self.fill == null) cycles += bus.timing.cost(self.src +% offset, self.width, sequential);
            cycles += bus.timing.cost(self.dst +% offset, self.width, sequential);
        }
        if (self.fast) {
            var words: [8]u32 = undefined;
            for (&words) |*word| {
                word.* = self.fill orelse bus.read32(self.src);
                self.src +%= 4;
            }
            for (words) |word| {
                bus.write32(self.dst, word);
                self.dst +%= 4;
            }
        } else for (0..count) |_| {
            if (self.width == 4) {
                bus.write32(self.dst, self.fill orelse bus.read32(self.src));
            } else {
                // An odd ARM7 LDRH rotates the low byte out of the following STRH.
                const value = self.fill orelse bus.read16(self.src);
                bus.write16(self.dst, @truncate(if (self.src & 1 != 0) value >> 8 else value));
            }
            self.src +%= self.width;
            self.dst +%= self.width;
        }
        self.remaining -= count;
        bus.timing.timing_debt += cycles -| 255;
        return @intCast(@min(cycles, 255));
    }
};

test "signed division and HLE edge cases" {
    const cases = [_][5]i64{
        .{ 7, 3, 2, 1, 2 },                               .{ -7, 3, -2, -1, 2 },
        .{ 7, -3, -2, 1, 2 },                             .{ -7, -3, 2, -1, 2 },
        .{ -9, 0, -1, -9, 1 },                            .{ 0, 0, 1, 0, 1 },
        .{ -2147483648, -1, -2147483648, 0, 2147483648 },
    };
    for (cases) |v| {
        var regs = [4]u32{ @bitCast(@as(i32, @intCast(v[0]))), @bitCast(@as(i32, @intCast(v[1]))), 42, 0 };
        _ = divide(&regs, false);
        try std.testing.expectEqual(v[2], @as(i32, @bitCast(regs[0])));
        try std.testing.expectEqual(v[3], @as(i32, @bitCast(regs[1])));
        try std.testing.expectEqual(42, regs[2]);
        try std.testing.expectEqual(v[4], regs[3]);
    }
    var cycles: u32 = 0;
    for ([_]u32{ 0, 1, 15, 16, 17, 0xffffffff }, [_]u32{ 0, 1, 3, 4, 4, 65535 }) |x, y| try std.testing.expectEqual(y, sqrt(x, &cycles));
}

const TestBus = struct {
    timing: @import("timing.zig") = .{},
    mem: [256]u8 = @splat(0),
    bytes: usize = 0,
    pub fn read8(self: *TestBus, addr: u32) u8 {
        return self.mem[addr & 255];
    }
    pub fn write8(self: *TestBus, addr: u32, v: u8) void {
        self.bytes += 1;
        self.mem[addr & 255] = v;
    }
    pub fn read16(self: *TestBus, addr: u32) u16 {
        return std.mem.readInt(u16, self.mem[addr & 255 ..][0..2], .little);
    }
    pub fn write16(self: *TestBus, addr: u32, v: u16) void {
        std.mem.writeInt(u16, self.mem[addr & 255 ..][0..2], v, .little);
    }
    pub fn read32(self: *TestBus, addr: u32) u32 {
        return std.mem.readInt(u32, self.mem[addr & 255 ..][0..4], .little);
    }
    pub fn write32(self: *TestBus, addr: u32, v: u32) void {
        std.mem.writeInt(u32, self.mem[addr & 255 ..][0..4], v, .little);
    }
};

test "CpuFastSet charges sequential bursts and skips loads on fill" {
    var bus: TestBus = .{};
    var regs = [4]u32{ 0x08000000, 0x02000040, 8, 0x55 };
    var copy = Transfer.init(&bus, &regs, true).?;
    try std.testing.expectEqual(0x170, regs[3]);
    try std.testing.expectEqual(7 + 8 + 7 * 6 + 8 * 6, copy.advance(&bus));
    regs[2] |= 1 << 24;
    regs[3] = 0;
    var fill = Transfer.init(&bus, &regs, true).?;
    try std.testing.expectEqual(0x170, regs[3]);
    try std.testing.expectEqual(5 + 8 * 6, fill.advance(&bus));
}

test "CpuSet and CpuFastSet preserve byte addresses on the save bus" {
    var bus: TestBus = .{};
    for ([_]bool{ false, true }) |fast| {
        for (1..4) |offset| {
            const lane: u32 = @intCast(offset);
            var regs = [4]u32{ 0x0e000000 + lane, 0x0f000040 + lane % 3 + 1, (1 << 26) | 8, 0 };
            bus.write32(regs[0], 0x12345678);
            bus.write32(regs[1], 0);
            var transfer = Transfer.init(&bus, &regs, fast).?;
            _ = transfer.advance(&bus);
            try std.testing.expectEqual(0x12345678, bus.read32(regs[1]));
        }
    }
}

test "CpuSet and CpuFastSet reject BIOS and unmapped sources below EWRAM" {
    var bus: TestBus = .{};
    for ([_]bool{ false, true }) |fast| {
        for ([_]u32{ 0, 0x3fff, 0x4000, 0x01ffffff }) |src| {
            var regs = [4]u32{ src, 0x03000000, 8, 0 };
            try std.testing.expect(Transfer.init(&bus, &regs, fast) == null);
        }
        var regs = [4]u32{ 0x02000000, 0x03000000, 8, 0 };
        try std.testing.expect(Transfer.init(&bus, &regs, fast) != null);
    }
}

test "math SWIs include dispatch once, independently of operand stalls" {
    var bus: TestBus = .{};
    const cases = [_][4]u32{
        .{ 6, 1, 2, 70 },
        .{ 7, 1, 256, 161 },
        .{ 8, 0, 0, 99 },
        .{ 8, 255, 0, 214 },
        .{ 9, 255, 0, 99 },
        .{ 10, 0, 1, 57 },
    };
    for (cases) |case| {
        const id: u8 = @intCast(case[0]);
        var regs = [4]u32{ case[1], case[2], 0, 0 };
        try std.testing.expectEqual(case[3], dispatchCycles(id) + try service(&bus, id, &regs));
    }
}

test "BIOS math accounts for operand-dependent stalls without truncation" {
    var bus: TestBus = .{};
    var r = [4]u32{ 1, 0x80000000, 0, 0 };
    try std.testing.expectEqual(417, try service(&bus, 7, &r));
    try std.testing.expectEqual(0x80000000, r[0]);
    r = .{ 0, 0, 0, 0 };
    try std.testing.expectEqual(56, try service(&bus, 8, &r));
    try std.testing.expectEqual(48, try service(&bus, 9, &r));
    try std.testing.expectEqual(14, try service(&bus, 10, &r));
    r = .{ 0x80000000, 0x80000000, 0, 0 };
    _ = try service(&bus, 10, &r);
    try std.testing.expectEqual(0xa000, r[0]);
    for (0..65536) |i| {
        const n: u32 = @intCast(i * i);
        var cycles: u32 = 0;
        try std.testing.expectEqual(i, sqrt(n, &cycles));
        if (i != 0) try std.testing.expectEqual(i - 1, sqrt(n - 1, &cycles));
    }
}

test "checksum, pitch scaling and sound bias preserve mode bits" {
    var bus: TestBus = .{};
    var r = [4]u32{ 0, 0, 99, 0 };
    _ = try service(&bus, 0x0d, &r);
    try std.testing.expectEqualSlices(u32, &.{ 0xbaae187f, 1, 99, 0x4000 }, &r);
    bus.write32(4, 32768);
    r = .{ 0, 60, 0, 0 };
    _ = try service(&bus, 0x1f, &r);
    try std.testing.expectEqual(32, r[0]);
    bus.write16(io + 0x88, 0x8000);
    _ = try service(&bus, 0x19, &r);
    try std.testing.expectEqual(0x8200, bus.read16(io + 0x88));
    r[0] = 0;
    _ = try service(&bus, 0x19, &r);
    try std.testing.expectEqual(0x8000, bus.read16(io + 0x88));
}

test "RegisterRamReset preserves BIOS stack and resets IO through the bus" {
    const Probe = struct {
        last: u32 = 0,
        ports: [0x210 / 2]u16 = @splat(0xffff),
        fn write16(self: *@This(), addr: u32, value: u16) void {
            self.ports[(addr - io) / 2] = value;
        }
        fn write32(self: *@This(), addr: u32, value: u32) void {
            if (addr < io) {
                self.last = addr;
            } else {
                self.write16(addr, @truncate(value));
                self.write16(addr + 2, @truncate(value >> 16));
            }
        }
    };
    var probe: Probe = .{};
    try std.testing.expect(reset(&probe, 0xe2) > 255);
    try std.testing.expectEqual(0x03007dfc, probe.last);
    try std.testing.expectEqual(0x80, probe.ports[0]);
    try std.testing.expectEqual(0x100, probe.ports[0x36 / 2]);
    try std.testing.expectEqual(0x8000, probe.ports[0x134 / 2]);
    try std.testing.expectEqual(0x200, probe.ports[0x88 / 2]);
    try std.testing.expectEqual(0, probe.ports[0x208 / 2]);
}

test "differential filters wrap at input width and reject partial halfwords" {
    var bus: TestBus = .{};
    bus.write32(0, 0x481);
    bus.write32(4, 0xff0102ff);
    for ([_]u8{ 0x16, 0x17, 0x18 }) |id| {
        bus.write32(64, 0);
        var r = [4]u32{ 0, 64, 7, 9 };
        _ = try service(&bus, id, &r);
        try std.testing.expectEqual(@as(u32, if (id == 0x18) 0x020002ff else 0x010201ff), bus.read32(64));
        try std.testing.expectEqualSlices(u32, &.{ 8, 68, 7, 9 }, &r);
    }
    try std.testing.expectEqual(4, bus.bytes);
    bus.write32(0, 0x382);
    var r = [4]u32{ 0, 64, 0, 0 };
    _ = try service(&bus, 0x18, &r);
    try std.testing.expectEqual(64, r[1]);
}

test "VRAM LZ handles distance one and a final odd byte" {
    var bus: TestBus = .{};
    bus.write32(0, 0x1110);
    bus.write32(4, 0x00d04140);
    var r = [4]u32{ 0, 64, 0, 0 };
    try std.testing.expect(try service(&bus, 0x12, &r) > 255);
    try std.testing.expectEqualSlices(u8, "AAAAAAAAAAAAAAAAA\x00", bus.mem[64..82]);
    try std.testing.expectEqual(81, r[1]);
    try std.testing.expectEqual(0, bus.bytes);
}

test "ArcTan signed result and ArcTan2 quadrants" {
    var bus: TestBus = .{};
    var r = [4]u32{ 0xffffc000, 0, 0, 0 };
    _ = try service(&bus, 9, &r);
    try std.testing.expectEqual(0xffffe000, r[0]);
    for ([_]u32{ 1, 0xffffffff, 0xffffffff, 1 }, [_]u32{ 1, 1, 0xffffffff, 0xffffffff }, [_]u32{ 0x2000, 0x6000, 0xa000, 0xe000 }) |x, y, angle| {
        r = .{ x, y, 0, 0 };
        _ = try service(&bus, 10, &r);
        try std.testing.expectEqual(angle, r[0]);
        try std.testing.expectEqual(0x170, r[3]);
    }
    // Unknown and sound/music SWIs are safe no-op stubs, not fatal errors.
    for ([_]u8{ 0xff, 0x00, 0x1a, 0x1b, 0x1c, 0x1d, 0x1e, 0x20, 0x21, 0x22, 0x23, 0x24, 0x25, 0x26, 0x27, 0x28, 0x29 }) |id| {
        r = .{ 0x12345678, 0x9abcdef0, 0x13579bdf, 0x2468ace0 };
        try std.testing.expectEqual(@as(u32, 3), try service(&bus, id, &r));
        try std.testing.expectEqualSlices(u32, &.{ 0x12345678, 0x9abcdef0, 0x13579bdf, 0x2468ace0 }, &r);
    }
}

test "background origin and strided sprite affine coefficients" {
    var bus: TestBus = .{};
    bus.write32(0, 0x300);
    bus.write32(8, 0xffff0002);
    bus.write32(12, 0x02000100);
    var r = [4]u32{ 0, 32, 1, 8 };
    _ = try service(&bus, 14, &r);
    try std.testing.expectEqual(0x100, bus.read32(40));
    try std.testing.expectEqual(0x200, bus.read32(44));
    bus.write16(16, 0x40ff);
    r = .{ 12, 64, 1, 8 };
    _ = try service(&bus, 15, &r);
    try std.testing.expectEqual(0xff00, bus.read16(72));
    try std.testing.expectEqual(0x200, bus.read16(80));
}

test "LZ overlap and RLE literal, repeat, padding on both output widths" {
    for ([_]u8{ 0, 1 }) |wide| {
        var bus: TestBus = .{};
        @memcpy(bus.mem[0..9], &[_]u8{ 0x10, 8, 0, 0, 0x20, 65, 66, 0x30, 1 });
        var r = [4]u32{ 0, 64, 0, 1 };
        _ = try service(&bus, 0x11 + wide, &r);
        try std.testing.expectEqualSlices(u8, "ABABABAB", bus.mem[64..72]);
        try std.testing.expectEqualSlices(u32, &.{ 9, 72, 0, 0 }, &r);
        @memcpy(bus.mem[0..9], &[_]u8{ 0x30, 5, 0, 0, 1, 65, 66, 0x80, 67 });
        r = .{ 0, 64, 0, 0 };
        _ = try service(&bus, 0x14 + wide, &r);
        try std.testing.expectEqualSlices(u8, "ABCCC\x00\x00\x00", bus.mem[64..72]);
        try std.testing.expectEqual(@as(usize, if (wide == 1) 0 else 16), bus.bytes);
    }
}

test "Huffman MSB stream with LSB-first symbols and BitUnPack bias" {
    var bus: TestBus = .{};
    bus.write32(0, 0x424);
    bus.write32(4, 0x0201c001);
    bus.write32(8, 0x55000000);
    var r = [4]u32{ 0, 64, 0, 0 };
    _ = try service(&bus, 0x13, &r);
    try std.testing.expectEqual(0x21212121, bus.read32(64));
    bus.write32(0, 0x428);
    r = .{ 0, 64, 0, 0 };
    _ = try service(&bus, 0x13, &r);
    try std.testing.expectEqual(0x02010201, bus.read32(64));
    bus.write32(0, 0xe4);
    bus.write32(16, 0x08020001);
    bus.write32(20, 3);
    r = .{ 0, 64, 16, 0 };
    _ = try service(&bus, 0x10, &r);
    try std.testing.expectEqual(0x06050400, bus.read32(64));
}

test "malformed streams and excessive lengths stop before writes" {
    var bus: TestBus = .{};
    for ([_]u8{ 0x11, 0x13, 0x14, 0x10, 0x0e }, [_]u32{ 0x410, 0x428, 0xffffff30, 0, 0 }) |id, header| {
        bus.write32(0, header);
        bus.write32(4, 0x80);
        if (id == 0x13) bus.write32(4, 0xff01);
        var r = [4]u32{ 0, 64, if (id == 14) 0xffffffff else 0, 0 };
        _ = try service(&bus, id, &r);
        try std.testing.expectEqual(0, bus.read32(64));
    }
}

test "BitUnPack narrows widths and Huffman accepts 2-bit and zero-depth symbols" {
    var bus: TestBus = .{};
    @memcpy(bus.mem[0..8], &[_]u8{ 0x02, 0x04, 0x06, 0x08, 0x0a, 0x0c, 0x0e, 0x00 });
    bus.write16(16, 8); // eight source bytes
    bus.write8(18, 8); // from 8 bits
    bus.write8(19, 4); // to 4 bits (narrower than the source)
    bus.write32(20, 0);
    var r = [4]u32{ 0, 64, 16, 0 };
    _ = try service(&bus, 0x10, &r);
    try std.testing.expectEqual(0x0eca8642, bus.read32(64));
    try std.testing.expectEqualSlices(u32, &.{ 8, 68, 16, 0 }, &r);
    // Two-bit Huffman symbols: alternating left/right leaves give 1 and 2.
    bus.write32(0, 0x422);
    bus.write32(4, 0x0201c001);
    bus.write32(8, 0x55555555);
    r = .{ 0, 64, 0, 0 };
    _ = try service(&bus, 0x13, &r);
    try std.testing.expectEqual(0x99999999, bus.read32(64));
    // A zero depth nibble means 8-bit symbols.
    bus.write32(0, 0x420);
    bus.write32(8, 0x55000000);
    r = .{ 0, 64, 0, 0 };
    _ = try service(&bus, 0x13, &r);
    try std.testing.expectEqual(0x02010201, bus.read32(64));
    // One-bit symbols stay unsupported and leave the output untouched.
    bus.write32(64, 0);
    bus.write32(0, 0x421);
    bus.write32(8, 0xffffffff);
    r = .{ 0, 64, 0, 0 };
    _ = try service(&bus, 0x13, &r);
    try std.testing.expectEqual(0, bus.read32(64));
}

test "SoundDriverGetJumpList fills 36 stub pointers and updates registers" {
    var bus: TestBus = .{};
    var regs = [4]u32{ 0x03000000, 0x1234, 0x5678, 0x9abc };
    try std.testing.expectEqual(@as(u32, 3), try service(&bus, 0x2a, &regs));
    try std.testing.expectEqual(@as(u32, 0x03000090), regs[0]);
    try std.testing.expectEqual(@as(u32, 0), regs[1]);
    try std.testing.expectEqual(@as(u32, 0x5678), regs[2]);
    try std.testing.expectEqual(nop_call, regs[3]);
    for (0..36) |i| try std.testing.expectEqual(nop_call, bus.read32(@intCast(i * 4)));
}
