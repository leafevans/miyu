// SPDX-License-Identifier: MPL-2.0
//! GB timer: DIV/TIMA/TMA/TAC state, register writes and T-cycle ticking.
//!
//! TIMA counts falling edges of the divider bit selected by TAC. Overflow
//! raises IF bit 2 and reloads TMA four cycles later. The exact cycle a reload,
//! TIMA/TMA write or TAC enable lands on is observable, so the bus steps one
//! T-cycle at a time while the timer runs, a reload is pending or OAM DMA is
//! active.
const std = @import("std");

/// Marks the last T-cycle of a TIMA reload, once TMA has been copied.
const reloaded = 0xff;

// TAC clock select masks: 4096, 262144, 65536 and 16384 Hz.
const timer_masks = [4]u16{ 512, 8, 32, 128 };

/// DIV/TIMA state owned by the GB bus.
pub const Timer = struct {
    /// 16-bit divider counter; FF04 exposes the high byte and a write resets it.
    divider: u16 = 0xabc8,
    /// TIMA reload countdown in T-cycles; `reloaded` marks the cycle that copied TMA.
    reload: u8 = 0,

    /// True while the clock selected by TAC is high. Feeding a TAC write through
    /// this before and after the write reproduces the falling-edge sample taken
    /// in the write cycle itself.
    pub fn high(self: *const Timer, io: *const [256]u8) bool {
        const tac = io[7];
        return tac & 4 != 0 and self.divider & timer_masks[tac & 3] != 0;
    }

    /// Increments TIMA and arms the delayed reload when it wraps through zero.
    pub inline fn increment(self: *Timer, io: *[256]u8) void {
        io[5] +%= 1;
        if (io[5] == 0) self.reload = 4;
    }

    /// True when `cycles` T-cycles starting at the current divider contain no
    /// falling edge of the clock selected by TAC. The timer then never touches
    /// TIMA or arms a reload during the span, so the divider can advance in one
    /// add. With TAC off no edge exists at all.
    pub inline fn noEdgeSpan(self: *const Timer, io: *const [256]u8, cycles: u8) bool {
        const tac = io[7];
        if (tac & 4 == 0) return true;
        const mask: u16 = timer_masks[tac & 3];
        const offset: u16 = self.divider & (mask * 2 - 1);
        return offset + @as(u16, cycles) < mask * 2;
    }

    /// Handles FF04-FF07 writes: DIV reset, TIMA/TMA reload interaction and TAC
    /// edge sampling. A DIV write also resets the APU frame-sequencer phase.
    pub fn write(self: *Timer, bus: anytype, addr: u16, v: u8) void {
        const io = &bus.io;
        if (addr == 0xff04 or addr == 0xff07) {
            const old = self.high(io);
            const old_div = self.divider;
            if (addr == 0xff04) self.divider = 0 else io[7] = v & 7;
            // Enabling TAC (or resetting DIV) can produce a falling edge that
            // increments TIMA even though the timer was not clocked.
            if (old and !self.high(io)) self.increment(io);
            if (addr == 0xff04) bus.audio.divReset(old_div, bus.speed());
        } else if (addr == 0xff05) {
            // Writes during the reload cycle are ignored; otherwise the write
            // cancels a pending reload.
            if (self.reload == reloaded) return;
            io[5] = v;
            self.reload = 0;
        } else if (addr == 0xff06) {
            io[6] = v;
            // TMA written on the reload cycle replaces the value just copied.
            if (self.reload == reloaded) io[5] = v;
        }
    }

    /// Advances DIV and TIMA by `cycles` CPU T-cycles. When no reload or OAM DMA
    /// is pending and the span contains no falling edge of the selected clock
    /// (always true with TAC off), the divider advances in one batch; otherwise
    /// every T-cycle is stepped so falling edges, reload ticks and the OAM DMA
    /// byte slots land exactly. OAM DMA itself is clocked by `bus.dma.tickOam`
    /// from inside that loop.
    pub inline fn tick(self: *Timer, bus: anytype, cycles: u8) void {
        const io = &bus.io;
        if (self.reload == 0 and bus.dma.remaining == 0 and bus.dma.delay == 0 and self.noEdgeSpan(io, cycles)) {
            @branchHint(.likely);
            self.divider +%= cycles;
            return;
        }
        self.tickSlow(bus, cycles);
    }

    /// Cold half of `tick`: TIMA counting, a pending reload or OAM DMA is active,
    /// so the divider/TIMA/DMA are stepped one T-cycle at a time.
    noinline fn tickSlow(self: *Timer, bus: anytype, cycles: u8) void {
        const io = &bus.io;
        const tac = io[7];
        const timer_on = tac & 4 != 0;
        const mask = timer_masks[tac & 3];
        const dma_active = bus.dma.remaining != 0 or bus.dma.delay != 0;
        for (0..cycles) |_| {
            if (self.reload == reloaded) {
                self.reload = 0;
            } else if (self.reload != 0) {
                self.reload -= 1;
                if (self.reload == 0) {
                    self.reload = reloaded;
                    io[5] = io[6];
                    io[15] |= 4;
                }
            }
            const was_high = timer_on and self.divider & mask != 0;
            self.divider +%= 1;
            if (was_high and self.divider & mask == 0) self.increment(io);
            if (dma_active) bus.dma.tickOam(bus);
        }
    }
};

test "timer batches spans without a selected-clock falling edge" {
    const FakeDma = struct {
        remaining: u16 = 0,
        delay: u8 = 0,
        fn tickOam(_: *@This(), _: anytype) void {}
    };
    const FakeBus = struct {
        io: [256]u8 = @splat(0),
        dma: FakeDma = .{},
    };
    // TAC on, 4096 Hz (mask 512): no edge in a four-cycle span unless the divider
    // sits in the last four T-cycles before bit 9 falls.
    var bus: FakeBus = .{};
    bus.io[7] = 4;
    var t: Timer = .{ .divider = 0x0000 };
    try std.testing.expect(t.noEdgeSpan(&bus.io, 4));
    t.tick(&bus, 4);
    try std.testing.expectEqual(@as(u16, 4), t.divider);
    try std.testing.expectEqual(@as(u8, 0), bus.io[5]);
    // Four T-cycles before the falling edge (offset 1020..1023 for bit 9) must
    // take the per-cycle path and increment TIMA exactly once.
    t.divider = 0x3fc;
    try std.testing.expect(!t.noEdgeSpan(&bus.io, 4));
    t.tick(&bus, 4);
    try std.testing.expectEqual(@as(u16, 0x400), t.divider);
    try std.testing.expectEqual(@as(u8, 1), bus.io[5]);
    // A span just after the edge batches again and leaves TIMA alone.
    t.divider = 0x400;
    try std.testing.expect(t.noEdgeSpan(&bus.io, 4));
    t.tick(&bus, 4);
    try std.testing.expectEqual(@as(u16, 0x404), t.divider);
    try std.testing.expectEqual(@as(u8, 1), bus.io[5]);
}

test "timer batched ticks match per-cycle stepping across divider phases" {
    const FakeDma = struct {
        remaining: u16 = 0,
        delay: u8 = 0,
        fn tickOam(_: *@This(), _: anytype) void {}
    };
    const FakeBus = struct {
        io: [256]u8 = @splat(0),
        dma: FakeDma = .{},
    };
    for ([_]u8{ 0, 4 }) |tac| {
        var offset: u16 = 0;
        while (offset < 1024) : (offset += 1) {
            for ([_]u8{ 1, 2, 3, 4, 5, 8, 16, 255 }) |cycles| {
                var fast_bus: FakeBus = .{};
                fast_bus.io[7] = tac;
                fast_bus.io[5] = 0xfe;
                var fast: Timer = .{ .divider = offset };
                var slow_bus: FakeBus = .{};
                slow_bus.io[7] = tac;
                slow_bus.io[5] = 0xfe;
                var slow: Timer = .{ .divider = offset };
                fast.tick(&fast_bus, cycles);
                slow.tickSlow(&slow_bus, cycles);
                try std.testing.expectEqual(slow.divider, fast.divider);
                try std.testing.expectEqual(slow.reload, fast.reload);
                try std.testing.expectEqual(slow_bus.io[5], fast_bus.io[5]);
            }
        }
    }
}
