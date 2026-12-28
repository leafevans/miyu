// SPDX-License-Identifier: MPL-2.0
//! GBA serial port: normal 8/32-bit, multi-player and UART modes in SIOCNT at
//! 0x04000120..0x0400012B, GPIO/RCNT pins and JoyBus dispatch. With no cable,
//! normal and multi-player transfers still complete through a dummy partner
//! that shifts in zeroes; the host injects UART frames and drains completed
//! ones.
const std = @import("std");
const Self = @This();
const BattleChip = @import("battlechip.zig").BattleChip;
const GameBoyPlayer = @import("gameboyplayer.zig").GameBoyPlayer;
// UART baud rates selected by SIOCNT bits 0-1.
const uart_baud = [4]u32{ 9600, 38400, 57600, 115200 };
// Multi-mode transfer cycles for one connected device, indexed by baud.
const multi_cycles = [4]u16{ 63427, 16241, 10998, 5755 };
// Multi-mode transfer cycles with no connected device, indexed by baud. An
// unconnected master transfer also spends the start-bit loader outside its
// bit cells, like a normal internal-clock transfer.
const multi_dummy_cycles = [4]u16{
    31976 + normal_start_clocks,
    8378 + normal_start_clocks,
    5750 + normal_start_clocks,
    3140 + normal_start_clocks,
};
/// Upper bound for an active transfer countdown: the slowest connected-device
/// multi transfer (9600 baud via a Battle Chip Gate). A no-device dummy transfer
/// is shorter, so snapshot validation must admit the gate countdown too.
pub const max_remaining: u16 = blk: {
    var bound: u16 = 0;
    for (multi_cycles ++ multi_dummy_cycles) |cycles| bound = @max(bound, cycles);
    break :blk bound;
};
/// Extra CPU cycles a normal internal-clock transfer spends outside its bit
/// cells: the start edge arms after the store beat and completion is flagged
/// after the last cell, so 8-bit/256 kHz occupies 516 cycles rather than 512.
const normal_start_clocks: u16 = 4;

/// True while a local multiplayer cable owns this port; multi-mode reads and
/// writes then go through the cable scheduler.
linked: bool = false,
/// Optional Battle Chip Gate (or Progress/Beast Link variant) multi-mode device.
battlechip: ?BattleChip = null,
/// Optional Game Boy Player normal-32 serial device.
gbp: ?GameBoyPlayer = null,
/// One received byte per player slot in multi mode.
multi: [8]u8 = @splat(0),
/// SIODATA32, the 32-bit normal-mode shift register.
data: [4]u8 = @splat(0),
/// SIODATA8 send word; multi mode sends both bytes.
send: [2]u8 = @splat(0),
/// SIOCNT low byte.
control: u8 = 0,
/// SIOCNT high byte: baud, mode and control bits.
config: u8 = 0,
/// GPIO latch and direction, low and high nibbles.
gpio: u8 = 0,
/// RCNT high byte; bit 7 enables general-purpose/JoyBus mode and bit 6 selects
/// JoyBus.
rcnt: u8 = 0x80,
/// JoyBus port; commands arrive through `joyCommand`.
joy: JoyBus = .{},
/// Received UART frames not read yet.
rx: Queue = .{},
/// UART frames waiting to be shifted out.
tx: Queue = .{},
/// Frames completed by `tick`, for the host to drain.
output: Queue = .{},
/// Set when a received frame arrived with the receive FIFO full (SIOCNT bit 6).
overrun: bool = false,
/// CPU cycles left in the active transfer, zero when idle.
remaining: u16 = 0,
/// UART SIO IRQ latched until the bus raises it (transient, not snapshotted).
irq_pending: bool = false,

// SIOCNT bits 12..13 select 8-bit, 32-bit, multi-player or UART mode.
const Mode = enum(u2) { normal8, normal32, multi, uart };

/// JoyBus port reached through the same register window at
/// 0x04000140..0x04000158.
pub const JoyBus = @import("joybus.zig");

// One- or four-byte UART FIFO; pushes assume the caller checked capacity.
const Queue = struct {
    bytes: [4]u8 = @splat(0),
    len: u8 = 0,

    fn push(q: *Queue, v: u8) void {
        q.bytes[q.len] = v;
        q.len += 1;
    }

    fn pop(q: *Queue) ?u8 {
        if (q.len == 0) return null;
        const byte = q.bytes[0];
        q.bytes[0..3].* = q.bytes[1..4].*;
        q.len -= 1;
        return byte;
    }
};

/// Forwards one complete Dolphin packet to the JoyBus port when RCNT selects
/// JoyBus mode. Returns null otherwise or when the packet is invalid.
pub fn joyCommand(self: *Self, packet: []const u8) ?JoyBus.Reply {
    if (self.rcnt & 0xc0 != 0xc0) return null;
    return self.joy.command(packet);
}

fn uartActive(self: *const Self) bool {
    return self.rcnt & 0x80 == 0 and self.mode() == .uart;
}

fn capacity(self: *const Self) u8 {
    // SIOCNT bit 8 enables the four-byte FIFO.
    return if (self.config & 1 != 0) 4 else 1;
}

fn uartByte(self: *const Self, byte: u8) u8 {
    // The top data bit is dropped unless SIOCNT bit 7 selects 8-bit data.
    return if (self.control & 0x80 != 0) byte else byte & 0x7f;
}

/// Latches the SIO IRQ when a UART status bit (send full, receive empty or
/// error) transitions 0->1 and SIOCNT bit 14 enables it.
fn uartIrq(self: *Self) void {
    if (self.config & 0x40 != 0) self.irq_pending = true;
}

/// Takes the pending UART SIO IRQ (transient; consumed by the bus after the
/// access that raised it).
pub fn takeIrq(self: *Self) bool {
    const pending = self.irq_pending;
    self.irq_pending = false;
    return pending;
}

/// Injects one received UART frame; true means the caller should raise the
/// serial IRQ (an overrun sets the error flag and IRQs when enabled). A frame
/// hitting a full FIFO sets the overrun flag; ignored unless UART mode is
/// active with RX enabled. Filling the FIFO only clears the receive-empty flag
/// (1->0), which does not raise the SIO IRQ. Return value reports a pending
/// IRQ for this receive (the bus consumes it through `takeIrq`).
pub fn uartReceive(self: *Self, byte: u8) bool {
    if (!self.uartActive() or self.config & 8 == 0) return false;
    if (self.rx.len == self.capacity()) {
        if (!self.overrun) {
            self.overrun = true;
            self.uartIrq();
        }
    } else {
        self.rx.push(self.uartByte(byte));
    }
    return self.takeIrq();
}

/// Removes and returns one UART frame that has finished shifting out, or null
/// when none is waiting. The host can drain up to four frames between calls.
pub fn uartTake(self: *Self) ?u8 {
    return self.output.pop();
}

fn startFrame(self: *Self) void {
    if (self.tx.len == 0 or self.config & 4 == 0) return;
    // One frame is a start bit, 7 or 8 data bits, an optional parity bit and a
    // stop bit.
    const bits: u32 = 9 + @as(u32, self.control >> 7) + ((self.config >> 1) & 1);
    const rate = uart_baud[self.control & 3];
    self.remaining = @intCast((16777216 * bits + rate - 1) / rate);
}

fn mode(self: *const Self) Mode {
    return @fromBackingInt(@intCast(@as(u2, @truncate(self.config >> 4))));
}

fn gateActive(self: *const Self) bool {
    return self.battlechip != null and !self.linked and self.mode() == .multi;
}

fn gbpActive(self: *const Self) bool {
    return self.gbp != null and !self.linked and self.mode() == .normal32;
}

fn normalBits(self: *const Self) u16 {
    return if (self.mode() == .normal8) 8 else 32;
}

fn normalPeriod(self: *const Self) u16 {
    return if (self.control & 3 == 3) 8 else 64;
}

/// True while a normal internal-clock transfer with no cable/accessory owns its
/// own bit clock. Linked, Game Boy Player and external-clock transfers keep
/// their existing shared/scheduled completion behaviour.
fn shiftsNormal(self: *const Self) bool {
    if (self.linked or self.gateActive() or self.gbpActive()) return false;
    if (self.rcnt & 0x80 != 0 or self.control & 0x81 != 0x81) return false;
    return self.mode() == .normal8 or self.mode() == .normal32;
}

fn updateGate(self: *Self) void {
    if (!self.gateActive()) return;
    // The gate's writeSIOCNT clears slave/ready and reports ready (master, id 0).
    self.control = (self.control & ~@as(u8, 0x04)) | 0x08;
    if (self.control & 0x80 == 0) {
        self.remaining = 0;
        return;
    }
    if (self.remaining == 0) self.remaining = multi_cycles[self.control & 3];
}

fn pins(self: *const Self) u8 {
    // GPIO inputs float high. Other modes drive the pins independently
    // of the GPIO output latch.
    if (self.rcnt & 0x80 != 0) {
        if (self.rcnt & 0x40 != 0) return 0x0c;
        return (self.gpio | ~(self.gpio >> 4)) & 0x0f;
    }
    return switch (self.mode()) {
        .normal8, .normal32 => 0x05 | (self.control & 8),
        .multi, .uart => 0x0f,
    };
}

/// Returns the serial register byte at `offset` (IO 0x0120..0x0158). UART reads
/// pop queued frames from SIODATA8 and clear overrun; normal transfers with no
/// cable report SI high, and multi-mode slots read the last received words.
pub fn read(self: *Self, offset: u16) u8 {
    if (self.gateActive()) {
        if (offset >= 0x120 and offset <= 0x127) return self.multi[offset - 0x120];
        if (offset == 0x128) return self.control;
    }
    if (self.gbpActive() and offset == 0x128) return self.control;
    if (self.linked) {
        if (self.mode() == .multi and offset >= 0x120 and offset <= 0x127) return self.multi[offset - 0x120];
        if (offset == 0x128 and self.mode() != .uart) return self.control;
    }
    if (self.mode() == .multi and offset >= 0x120 and offset <= 0x127) return self.multi[offset - 0x120];
    return switch (offset) {
        0x120...0x123 => if (self.mode() == .normal32) self.data[offset - 0x120] else 0,
        0x128 => self.control | switch (self.mode()) {
            .normal8, .normal32 => @as(u8, 0x04), // SI pulled high
            .multi => @as(u8, 0x0c), // No linked master
            // UART status: send FIFO full, receive FIFO empty and the error flag.
            .uart => blk: {
                const status: u8 = @as(u8, if (self.tx.len == self.capacity()) 0x10 else 0) |
                    @as(u8, if (self.rx.len == 0) 0x20 else 0) |
                    @as(u8, if (self.overrun) 0x40 else 0);
                // Reading SIOCNT automatically resets the error flag.
                self.overrun = false;
                break :blk status;
            },
        },
        0x129 => self.config,
        0x12a, 0x12b => if (self.mode() != .uart) self.send[offset - 0x12a] else blk: {
            if (offset == 0x12b) return 0;
            self.overrun = false;
            const byte = self.rx.pop();
            // The last received byte makes the receive FIFO empty: bit 5
            // transitions 0->1 and raises the SIO IRQ when enabled.
            if (byte != null and self.rx.len == 0) self.uartIrq();
            break :blk byte orelse 0;
        },
        0x134 => (self.gpio & 0xf0) | self.pins(),
        0x135 => self.rcnt,
        0x140, 0x150...0x158 => self.joy.read(offset),
        else => 0,
    };
}

/// Writes the serial register byte at `offset`. Starting a transfer arms the
/// clock counter; in UART mode a SIODATA8 write queues a frame for transmit.
pub fn write(self: *Self, offset: u16, v: u8) void {
    switch (offset) {
        0x120...0x123 => if (self.mode() == .normal32) {
            self.data[offset - 0x120] = v;
        },
        0x128 => {
            if (self.linked and self.mode() == .multi) {
                // A linked slave keeps its ID and ready/busy bits.
                const mask: u8 = if (self.control & 4 == 0) 0x83 else 3;
                self.control = (self.control & ~mask) | (v & mask);
                return;
            }
            const changed = self.control ^ v;
            self.control = v & 0x8f;
            if (self.gbpActive()) self.control &= 0xfb;
            if (changed & 0x83 != 0 and !self.uartActive()) self.updateClock();
            if (self.gateActive()) self.updateGate();
            if (self.gbpActive() and changed & 0x80 != 0 and v & 0x80 != 0) {
                if (self.gbp) |*gbp| gbp.start(std.mem.readInt(u32, &self.data, .little));
            }
        },
        0x129 => {
            const changed = self.config ^ v;
            self.config = v & 0x7f;
            if (self.gbp != null and !self.linked and (self.config >> 4 & 3) == 1) self.config &= 0x78;
            if (changed & 0x30 != 0) self.control &= 0x8f;
            if (self.uartActive()) {
                if (changed & 0x39 != 0) {
                    self.rx = .{};
                    self.overrun = false;
                }
                if (changed & 0x35 != 0) {
                    self.tx = .{};
                    self.remaining = 0;
                }
            }
            // The bus may deliver START before the mode byte.
            if (changed & 0x30 != 0) self.updateClock();
            if (self.gateActive()) self.updateGate();
        },
        0x12a, 0x12b => if (self.mode() != .uart) {
            self.send[offset - 0x12a] = v;
        } else if (offset == 0x12a and self.uartActive() and self.config & 4 != 0 and self.tx.len < self.capacity()) {
            self.tx.push(self.uartByte(v));
            // Filling the send buffer sets send-full (bit 4) and raises the
            // SIO IRQ; draining below capacity only clears it.
            if (self.tx.len == self.capacity()) self.uartIrq();
            if (self.remaining == 0) self.startFrame();
        },
        0x134 => self.gpio = v,
        0x135 => {
            const changed = self.rcnt ^ v;
            self.rcnt = v & 0xc1;
            if (changed & 0xc0 != 0) {
                self.rx = .{};
                self.tx = .{};
                self.overrun = false;
                self.updateClock();
            }
        },
        0x140, 0x150...0x158 => self.joy.write(offset, v),
        else => {},
    }
}

fn updateClock(self: *Self) void {
    // A started normal transfer always completes: the internal clock uses
    // 256/2048-cycle timing from the speed bit, the external clock uses the
    // slower dummy 256 kHz timing. Unconnected multi transfers complete via a
    // dummy master after the baud-dependent no-device delay.
    self.remaining = 0;
    if (self.rcnt & 0x80 != 0 or self.control & 0x80 == 0) return;
    switch (self.mode()) {
        .normal8, .normal32 => {
            // A linked normal transfer is owned by the cable scheduler and
            // still only counts with the internal clock selected.
            if (self.linked and self.control & 1 == 0) return;
            const bits = self.normalBits();
            // The 2 MHz speed bit only applies with the internal clock; an
            // external clock always uses the 256 kHz dummy rate.
            self.remaining = bits * self.normalPeriod();
            // The start-bit loader and completion flag sit outside the bit
            // cells of a self-clocked, uncabled transfer.
            if (!self.linked and !self.gbpActive() and self.control & 1 != 0) self.remaining += normal_start_clocks;
        },
        .multi => {
            // Gate and linked multi transfers are scheduled by their owners.
            if (self.linked or self.gateActive()) return;
            self.multi = @splat(0xff);
            self.remaining = multi_dummy_cycles[self.control & 3];
        },
        .uart => {},
    }
}

/// Shifts one serial cell: the outgoing word's MSB is clocked out and the
/// undriven SI pull-up shifts into the low bit. Eight-bit transfers use
/// SIODATA8's low byte and keep the upper byte; 32-bit transfers rotate the
/// full SIODATA32 word.
fn shiftNormalBit(self: *Self) void {
    const incoming: u8 = 1;
    if (self.mode() == .normal32) {
        const word = std.mem.readInt(u32, &self.data, .little);
        std.mem.writeInt(u32, &self.data, (word << 1) | incoming, .little);
    } else {
        self.send[0] = @truncate((@as(u16, self.send[0]) << 1) | incoming);
    }
}

/// Applies every bit cell edge crossed while `remaining` fell from `before`.
/// Edges sit one clock before each cell end: start offset + bit * period - 1,
/// so the final bit lands one cycle before the completion flag clears START.
fn shiftNormalBits(self: *Self, before: u16) void {
    const bits: u32 = self.normalBits();
    const period: u32 = self.normalPeriod();
    const total: u32 = bits * period + normal_start_clocks;
    if (before > total) return;
    const elapsed_before = total - before;
    const elapsed_after = total - self.remaining;
    var bit: u32 = 1;
    while (bit <= bits) : (bit += 1) {
        const at = normal_start_clocks + bit * period - 1;
        if (at > elapsed_after) break;
        if (at > elapsed_before) self.shiftNormalBit();
    }
}

/// Advances the serial clock by `cycles`; returns whether the completion IRQ
/// should fire. Unconnected transfers finish once with zero data. The span is
/// a full u16 tick span, not capped at 255: countdowns such as the 63427-cycle
/// 9600-baud gate transfer or this function's own 2052-cycle normal32 transfer
/// exceed a byte.
pub fn tick(self: *Self, cycles: u16) bool {
    if (self.remaining == 0) return false;
    const elapsed = self.remaining;
    const normal_shift = self.shiftsNormal();
    self.remaining -|= cycles;
    if (normal_shift) self.shiftNormalBits(elapsed);
    if (self.remaining != 0) return false;
    if (self.uartActive()) {
        if (self.output.len == 4) _ = self.output.pop();
        self.output.push(self.tx.pop().?);
        self.startFrame();
        self.remaining -|= cycles - elapsed;
        // Frame completion clears send-full (1->0) when the FIFO drains; it
        // does not raise the SIO IRQ (IRQs are on 0->1 status transitions).
        return self.takeIrq();
    }

    if (self.gateActive()) {
        self.control &= ~@as(u8, 0x80);
        self.control &= ~@as(u8, 0x30);
        const cmd = @as(u16, self.send[0]) | (@as(u16, self.send[1]) << 8);
        if (self.battlechip) |*chip| {
            const words = chip.finish(cmd);
            for (words, 0..) |word, i| {
                self.multi[2 * i] = @truncate(word);
                self.multi[2 * i + 1] = @truncate(word >> 8);
            }
        }
        return self.config & 0x40 != 0;
    }

    if (self.gbpActive()) {
        self.control &= ~@as(u8, 0x80);
        if (self.gbp) |*gbp| std.mem.writeInt(u32, &self.data, gbp.nextReply(), .little);
        return self.config & 0x40 != 0;
    }

    if (self.mode() == .multi) {
        self.control &= ~@as(u8, 0x80);
        self.multi = @splat(0);
        return self.config & 0x40 != 0;
    }

    self.control &= ~@as(u8, 0x80);
    // A self-clocked normal transfer has already shifted the undriven SI
    // pull-up through every cell; scheduled/linked paths retain their dummy
    // zero partner.
    if (!normal_shift) {
        if (self.mode() == .normal32) {
            self.data = @splat(0);
        } else {
            self.send[0] = 0;
        }
    }
    return self.config & 0x40 != 0;
}

test "serial register masks and disconnected pins" {
    var sio: Self = .{};
    for ([_]u8{ 0, 0x10, 0x20, 0x30, 0, 0 }, [_]u8{ 0, 0, 0, 0, 0x80, 0xc0 }, [_]u8{ 0xf5, 0xf5, 0xff, 0xff, 0xff, 0xfc }) |config, rcnt, pins_low| {
        sio.write(0x135, rcnt | 0x3f);
        sio.write(0x134, 0xff);
        sio.write(0x129, config | 0xcf);
        try std.testing.expectEqual(pins_low, sio.read(0x134));
        try std.testing.expectEqual(rcnt | 1, sio.read(0x135));
        try std.testing.expectEqual(config | 0x4f, sio.read(0x129));
        sio.write(0x128, 0xff);
        try std.testing.expectEqual(@as(u8, if (config == 0x30) 0xaf else 0x8f), sio.read(0x128));
        sio.write(0x128, 0);
    }
    sio.write(0x140, 0xff);
    try std.testing.expectEqual(0x40, sio.read(0x140));
    sio.write(0x154, 0xff);
    sio.write(0x158, 0xff);
    try std.testing.expectEqual(0, sio.read(0x154));
    try std.testing.expectEqual(0x38, sio.read(0x158));
}

test "normal transfers finish exactly once at both widths and rates" {
    for ([_]u8{ 0, 0, 0x10, 0x10 }, [_]u8{ 1, 3, 1, 3 }, [_]u16{ 516, 68, 2052, 260 }) |width, clock, cycles| {
        var sio: Self = .{};
        sio.write(0x135, 0);
        sio.write(0x128, clock | 0x80);
        sio.write(0x129, width | 0x40);
        for (1..cycles) |_| try std.testing.expect(!sio.tick(1));
        try std.testing.expect(sio.read(0x128) & 0x80 != 0);
        try std.testing.expect(sio.tick(1));
        try std.testing.expect(sio.read(0x128) & 0x80 == 0);
        // The undriven SI line floats high, so a self-clocked transfer shifts in ones.
        try std.testing.expectEqual(0xFF, sio.read(if (width == 0) 0x12a else 0x123));
        try std.testing.expect(!sio.tick(255));
    }
}

test "normal internal transfers shift one data bit per cell and hold received data" {
    var sio: Self = .{};
    sio.write(0x135, 0);
    sio.write(0x12a, 0x55);
    sio.write(0x12b, 0x0a);
    sio.write(0x129, 0x40);
    sio.write(0x128, 0x81);
    try std.testing.expectEqual(@as(u16, 516), sio.remaining);
    // First cell ends one clock after 67 cycles: 0x55 shifts to 0xAB.
    try std.testing.expect(!sio.tick(66));
    try std.testing.expectEqual(@as(u8, 0x55), sio.read(0x12a));
    try std.testing.expect(!sio.tick(1));
    try std.testing.expectEqual(@as(u8, 0xab), sio.read(0x12a));
    try std.testing.expect(sio.read(0x128) & 0x80 != 0);
    while (sio.remaining != 1) try std.testing.expect(!sio.tick(1));
    try std.testing.expect(sio.tick(1));
    try std.testing.expectEqual(@as(u8, 0xff), sio.read(0x12a));
    try std.testing.expectEqual(@as(u8, 0x0a), sio.read(0x12b));
    try std.testing.expect(sio.read(0x128) & 0x80 == 0);
}

test "external clock transfers finish, clearing start cancels and IRQ is optional" {
    var sio: Self = .{};
    sio.write(0x135, 0);
    sio.write(0x129, 0x40);
    sio.write(0x128, 0x82);
    try std.testing.expectEqual(@as(u16, 512), sio.remaining);
    for (1..512) |_| try std.testing.expect(!sio.tick(1));
    try std.testing.expect(sio.tick(1));
    try std.testing.expect(sio.read(0x128) & 0x80 == 0);
    try std.testing.expectEqual(0, sio.read(0x12a));
    sio.write(0x128, 0x83);
    try std.testing.expectEqual(@as(u16, 68), sio.remaining);
    try std.testing.expect(!sio.tick(32));
    sio.write(0x128, 3);
    try std.testing.expect(!sio.tick(64));
    try std.testing.expectEqual(@as(u16, 0), sio.remaining);
    // Three 2 MHz bit cells elapsed before START was cleared: the low bits hold the shifted pull-up.
    try std.testing.expectEqual(0x07, sio.read(0x12a));
    sio.write(0x129, 0);
    sio.write(0x128, 0x83);
    try std.testing.expect(!sio.tick(68));
    try std.testing.expect(sio.read(0x128) & 0x80 == 0);
    try std.testing.expectEqual(0xff, sio.read(0x12a));
}

test "unconnected multi transfers finish with zero words after the dummy delay" {
    var sio: Self = .{};
    sio.write(0x135, 0);
    sio.write(0x129, 0x60); // multi mode, SIO IRQ enabled
    try std.testing.expect(sio.read(0x128) & 0x0c == 0x0c);
    sio.write(0x128, 0x80); // baud 0, master start
    try std.testing.expectEqual(@as(u16, 31980), sio.remaining);
    try std.testing.expectEqual(@as(u8, 0xff), sio.read(0x120));
    var fired = false;
    while (sio.remaining != 0) fired = sio.tick(255);
    try std.testing.expect(fired);
    try std.testing.expect(sio.read(0x128) & 0x80 == 0);
    for (0x120..0x128) |offset| try std.testing.expectEqual(@as(u8, 0), sio.read(@intCast(offset)));
    // Baud index 1 selects the shorter no-device delay.
    sio.write(0x128, 0x81);
    try std.testing.expectEqual(@as(u16, 8382), sio.remaining);
}

test "UART timed FIFO transmit and receive interrupts" {
    var sio: Self = .{};
    sio.write(0x135, 0);
    sio.write(0x128, 0x83);
    sio.write(0x129, 0x7d);
    // Sending raises the IRQ when the fourth byte fills the TX FIFO (bit4 0->1).
    for (0..4) |n| {
        sio.write(0x12a, @intCast(0xf0 + n));
        try std.testing.expectEqual(n == 3, sio.takeIrq());
    }
    // Receiving into a non-full FIFO only clears receive-empty (1->0): no IRQ.
    for (0..4) |n| {
        try std.testing.expect(!sio.uartReceive(@intCast(n + 1)));
        try std.testing.expect(!sio.takeIrq());
    }
    try std.testing.expectEqual(0x93, sio.read(0x128));
    try std.testing.expectEqual(1457, sio.remaining);
    // A fifth byte overruns: error flag bit6 0->1 raises the IRQ.
    try std.testing.expect(sio.uartReceive(42));
    try std.testing.expectEqual(0xd3, sio.read(0x128));
    try std.testing.expect(sio.read(0x128) & 0x40 == 0); // reading SIOCNT clears error
    try std.testing.expectEqual(0, sio.read(0x12b));
    for (0..4) |n| {
        try std.testing.expectEqual(n + 1, sio.read(0x12a));
        // Reading the last received byte empties the RX FIFO: bit5 0->1 raises IRQ.
        try std.testing.expectEqual(n == 3, sio.takeIrq());
        for (1..1457) |_| try std.testing.expect(!sio.tick(1));
        // Frame completion only clears send-full (1->0), so no IRQ fires.
        try std.testing.expect(!sio.tick(1));
        try std.testing.expectEqual(0xf0 + n, sio.uartTake().?);
    }
    try std.testing.expectEqual(0xa3, sio.read(0x128));
    try std.testing.expect(sio.uartTake() == null);
}

test "UART SIO IRQ fires on send-full, receive-empty and error edges" {
    var sio: Self = .{};
    sio.write(0x135, 0);
    sio.write(0x129, 0x7c); // UART, IRQ enabled, RX+TX enabled, FIFO off
    try std.testing.expect(!sio.takeIrq());
    // Non-FIFO send buffer capacity is one: the write fills it (bit4 0->1).
    sio.write(0x12a, 0x41);
    try std.testing.expect(sio.takeIrq());
    var ticks: usize = 0;
    while (sio.remaining != 0) : (ticks += 1) try std.testing.expect(!sio.tick(1));
    try std.testing.expect(ticks != 0 and !sio.takeIrq());
    // A first receive clears receive-empty (1->0) and does not raise IRQ.
    try std.testing.expect(!sio.uartReceive(0x42));
    try std.testing.expect(!sio.takeIrq());
    // The next byte sees a full FIFO: error flag bit6 0->1 raises the IRQ.
    try std.testing.expect(sio.uartReceive(0x43));
    try std.testing.expect(!sio.takeIrq());
    // SIOCNT read reports the error once and automatically resets it.
    try std.testing.expect(sio.read(0x128) & 0x40 != 0);
    try std.testing.expect(sio.read(0x128) & 0x40 == 0);
    // Popping the last RX byte sets receive-empty (bit5 0->1): IRQ.
    try std.testing.expectEqual(@as(u8, 0x42), sio.read(0x12a));
    try std.testing.expect(sio.takeIrq());
    try std.testing.expectEqual(@as(u8, 0), sio.read(0x12a));
    try std.testing.expect(!sio.takeIrq());
}

test "UART seven bit frames, disabled IRQ and mode cancellation" {
    var sio: Self = .{};
    sio.write(0x129, 0x3e);
    try std.testing.expect(!sio.uartReceive(0xff));
    sio.write(0x135, 0);
    try std.testing.expect(!sio.uartReceive(0xfe));
    try std.testing.expectEqual(0x7e, sio.read(0x12a));
    sio.write(0x12a, 0xff);
    try std.testing.expectEqual(17477, sio.remaining);
    while (sio.remaining != 0) try std.testing.expect(!sio.tick(255));
    try std.testing.expectEqual(0x7f, sio.uartTake().?);
    sio.write(0x12a, 1);
    sio.write(0x135, 0xc0);
    try std.testing.expectEqual(0, sio.remaining);
    sio.write(0x140, 0x40);
    try std.testing.expect(sio.joyCommand(&.{ 0x15, 3, 4, 5, 6 }).?.irq);
    try std.testing.expectEqual(3, sio.read(0x150));
    sio.write(0x135, 0);
    try std.testing.expect(sio.joyCommand(&.{0xff}) == null);
}

test "linked slave writes retain ID, ready and busy" {
    var sio: Self = .{ .linked = true, .rcnt = 0, .config = 0x20, .control = 0x9c };
    sio.write(0x128, 3);
    try std.testing.expectEqual(0x9f, sio.read(0x128));
    sio.control = 0x1c;
    sio.write(0x128, 0x80);
    try std.testing.expectEqual(0x1c, sio.read(0x128));
}

test "Battle Chip Gate answers multi-mode transfers and advances state" {
    var sio: Self = .{};
    sio.battlechip = BattleChip.init(.battlechip);
    sio.write(0x129, 0x60); // multi mode, SIO IRQ enabled
    sio.write(0x12a, 0xff);
    sio.write(0x12b, 0x8f); // SIOMLT_SEND = 0x8FFF (sync/OK command)
    sio.write(0x128, 0x80); // master start
    try std.testing.expectEqual(@as(u8, 0x88), sio.read(0x128));
    try std.testing.expectEqual(@as(u16, 63427), sio.remaining);
    var fired = false;
    while (sio.remaining != 0) fired = sio.tick(255);
    try std.testing.expect(fired);
    try std.testing.expect(sio.read(0x128) & 0x80 == 0);
    try std.testing.expectEqualSlices(u8, &.{ 0xff, 0x8f, 0xc6, 0xff, 0xff, 0xff, 0xff, 0xff }, sio.multi[0..8]);
}

test "Game Boy Player replies in normal32 mode and handles late rumble commands" {
    var sio: Self = .{};
    sio.gbp = .{};
    sio.write(0x135, 0); // RCNT: normal serial mode, internal clock
    sio.write(0x129, 0x50); // normal32 + SIO IRQ
    sio.write(0x128, 0x81); // internal clock + start
    try std.testing.expectEqual(@as(u16, 2048), sio.remaining);
    try std.testing.expectEqual(@as(u8, 0x81), sio.read(0x128));
    var fired = false;
    while (sio.remaining != 0) fired = sio.tick(255);
    try std.testing.expect(fired);
    try std.testing.expectEqual(@as(u8, 0x4e), sio.read(0x120));
    try std.testing.expectEqual(@as(u8, 0x49), sio.read(0x121));
    try std.testing.expectEqual(@as(u8, 0x00), sio.read(0x122));
    try std.testing.expectEqual(@as(u8, 0x00), sio.read(0x123));
    // Second reply in the same frame repeats 0x0000494E.
    sio.write(0x128, 0x81);
    while (sio.remaining != 0) fired = sio.tick(255);
    try std.testing.expectEqual(@as(u8, 0x4e), sio.data[0]);
    // Late command 0x22 toggles rumble.
    sio.gbp.?.tx_position = 12;
    sio.data = .{ 0x22, 0, 0, 0 };
    sio.write(0x128, 0x81);
    try std.testing.expect(sio.gbp.?.rumble);
    sio.gbp.?.frame();
    try std.testing.expectEqual(@as(u8, 0), sio.gbp.?.tx_position);
}

test "9600-baud Battle Chip Gate countdown round-trips through a snapshot" {
    // A connected gate runs the slowest multi transfer (63427 cycles), above
    // the no-device dummy bound of 31980. Snapshot validation used to reject
    // that reachable in-flight state as InvalidState.
    const Core = @import("../core.zig").Core;
    const alloc = std.testing.allocator;
    const core = try alloc.create(Core);
    defer alloc.destroy(core);
    const restored = try alloc.create(Core);
    defer alloc.destroy(restored);
    const rom = [_]u8{ 0, 0, 0, 0 };
    try core.initInto(.gba, &rom, null);
    try restored.initInto(.gba, &rom, null);
    try core.attachBattleChipGate(.progress);
    const sio = &core.gba.bus.sio;
    sio.write(0x129, 0x20); // multi mode, 9600 baud
    sio.write(0x128, 0x80); // master start: gate arms its transfer
    try std.testing.expectEqual(@as(u16, 63427), sio.remaining);
    try std.testing.expectEqual(max_remaining, sio.remaining);
    const state = try core.saveState(alloc);
    defer alloc.free(state);
    try restored.loadState(alloc, state);
    try std.testing.expectEqual(@as(u16, 63427), restored.gba.bus.sio.remaining);
}
