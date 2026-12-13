// SPDX-License-Identifier: MPL-2.0

const std = @import("std");
const Timing = @This();

next: ?u32 = null,
pipeline: bool = false,
credit: u8 = 0,
debt: u8 = 0,
first: [3]u8 = @splat(5),
seq: [3]u8 = .{ 3, 5, 9 },
sram: u8 = 5,
prefetch: bool = false,

pub fn configure(t: *Timing, control: u16) void {
    const cycles = [_]u8{ 5, 4, 3, 9 };
    t.sram = cycles[control & 3];
    inline for (0..3) |i| {
        t.first[i] = cycles[(control >> (2 + i * 3)) & 3];
        t.seq[i] = if (control & (1 << (4 + i * 3)) != 0) 2 else (1 << (i + 1)) + 1;
    }
    t.prefetch = control & 0x4000 != 0;
    t.flush();
}

pub fn flush(t: *Timing) void {
    t.next = null;
    t.pipeline = false;
    t.credit = 0;
}

// The core already counts the two refill accesses as single cycles.
// Subsequent fetches are two slots ahead of the executing instruction.
pub fn refill(t: *Timing, pc: u32, width: u32) u8 {
    t.flush();
    const first = t.fetch(pc, width);
    const second = t.fetch(pc +% width, width);
    t.pipeline = true;
    return first + second - 2;
}

pub fn cost(t: *const Timing, addr: u32, width: u32, sequential: bool) u8 {
    const region = addr >> 24;
    const wide = width == 4;
    return switch (region) {
        2 => if (wide) 6 else 3,
        5, 6 => if (wide) 2 else 1,
        8...13 => blk: {
            const i = (region - 8) / 2;
            const first = if (sequential and addr & 0x1ffff != 0) t.seq[i] else t.first[i];
            break :blk if (wide) first + t.seq[i] else first;
        },
        14, 15 => if (wide) 2 * t.sram else t.sram,
        else => 1,
    };
}

fn fetch(t: *Timing, pc: u32, width: u32) u8 {
    const sequential = t.next == pc and pc & 0x1ffff != 0;
    if (!sequential) t.credit = 0;
    const cycles = t.cost(pc, width, sequential);
    t.next = pc +% width;
    const spent = @min(t.credit, cycles);
    t.credit -= spent;
    return @max(1, cycles - spent);
}

// Credit represents Game Pak cycles spent fetching up to eight halfwords.
fn idle(t: *Timing, cycles: u16) void {
    const addr = t.next orelse return;
    if (!t.prefetch or addr < 0x08000000 or addr >= 0x0e000000) return;
    const limit = 8 * t.seq[(addr >> 25) - 4];
    t.credit = @intCast(@min(limit, t.credit + cycles));
}

// Only the CPU uses this view. Bus internals and debugger reads are untimed.
pub fn View(comptime Bus: type) type {
    return struct {
        const Self = @This();
        bus: *Bus,
        fallthrough: ?u32 = null,
        thumb: bool = false,
        data_count: u8 = 0,
        next_data: ?u32 = null,
        extra: u16 = 0,
        idle_cycles: u16 = 0,

        fn access(self: *Self, addr: u32, width: u32) void {
            const t = &self.bus.timing;
            if (self.fallthrough == null) {
                self.fallthrough = addr +% width;
                self.thumb = width == 2;
                const ahead = addr +% (2 * width);
                if (t.pipeline and t.next != ahead) t.flush();
                self.extra = t.fetch(if (t.pipeline) ahead else addr, width) - 1;
                return;
            }
            self.data_count += 1;
            const cycles = t.cost(addr, width, self.next_data == addr);
            self.next_data = addr +% width;
            self.extra += cycles - 1;
            if (!t.prefetch or (addr >= 0x08000000 and addr < 0x10000000)) {
                t.flush();
            } else self.idle_cycles += cycles;
        }

        pub fn execute(self: *Self, cpu: anytype) !u8 {
            const t = &self.bus.timing;
            errdefer t.flush();
            const base = try cpu.step(self);
            const thumb = cpu.cpsr & 0x20 != 0;
            if (self.fallthrough != cpu.r[15] or self.thumb != thumb) {
                self.extra += t.refill(cpu.r[15], if (thumb) 2 else 4);
            } else {
                t.idle(self.idle_cycles + (base -| (self.data_count + 1)));
            }
            // A full register list in slow ROM can exceed the u8 step budget.
            const total = self.extra + base;
            t.debt = @intCast(total -| 255);
            return @intCast(@min(total, 255));
        }

        pub fn nativeBios(self: *Self) bool {
            return self.bus.firmware != null;
        }

        pub fn swi(self: *Self, id: u8, regs: *[4]u32) !u8 {
            self.bus.timing.flush();
            return self.bus.swi(id, regs);
        }

        pub fn read8(self: *Self, addr: u32) u8 {
            self.access(addr, 1);
            return self.bus.read8(addr);
        }

        pub fn write8(self: *Self, addr: u32, value: u8) void {
            self.access(addr, 1);
            self.bus.write8(addr, value);
        }

        pub fn read16(self: *Self, addr: u32) u16 {
            self.access(addr, 2);
            return self.bus.read16(addr);
        }

        pub fn write16(self: *Self, addr: u32, value: u16) void {
            self.access(addr, 2);
            self.bus.write16(addr, value);
        }

        pub fn read32(self: *Self, addr: u32) u32 {
            self.access(addr, 4);
            return self.bus.read32(addr);
        }

        pub fn write32(self: *Self, addr: u32, value: u32) void {
            self.access(addr, 4);
            self.bus.write32(addr, value);
        }
    };
}

test "WAITCNT banks, SRAM and 128 KiB boundary" {
    var t: Timing = .{};
    const eq = std.testing.expectEqual;
    try eq(8, t.fetch(0x08000000, 4));
    try eq(6, t.fetch(0x08000004, 4));
    try eq(10, t.cost(0x0a000000, 4, false));
    try eq(14, t.cost(0x0c000000, 4, false));
    try eq(5, t.cost(0x08020000, 2, true));
    t.configure(0x7ff);
    try eq(9, t.cost(0x0e000000, 1, false));
    for ([_]u32{ 0x08000000, 0x0a000000, 0x0c000000 }) |addr| {
        try eq(11, t.cost(addr, 4, false));
        try eq(4, t.cost(addr + 4, 4, true));
    }
}

test "prefetch credit is bounded and flushed on discontinuities" {
    var t: Timing = .{};
    t.configure(0x4000);
    _ = t.fetch(0x08000000, 2);
    t.idle(100);
    try std.testing.expectEqual(24, t.credit);
    for (1..9) |i| try std.testing.expectEqual(1, t.fetch(0x08000000 + @as(u32, @intCast(2 * i)), 2));
    try std.testing.expectEqual(3, t.fetch(0x08000012, 2));
    t.idle(9);
    try std.testing.expectEqual(5, t.fetch(0x08001000, 2));
    t.idle(9);
    t.configure(0);
    try std.testing.expectEqual(5, t.fetch(0x08001002, 2));
}
