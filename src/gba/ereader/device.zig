// SPDX-License-Identifier: MPL-2.0
//! The Nintendo e-Reader cartridge for the GBA: a card scanner whose registers
//! mirror at 0x0df80000, a bit-banged serial port for its 0x5a bytes of settings
//! and a flash save chip. Cards are queued as dot strips and exposed one
//! 320-pixel scanline at a time; the struct owns its queue and scan state, and
//! every byte it hands out is a copy.
const std = @import("std");
const dot = @import("dot_code.zig");

// Two-wire serial port for the 0x5a settings bytes: bit 1 is the clock, bit 0
// the data line and bit 2 the direction. A start condition resets the port,
// 0x22 then selects an address, following bytes write data and 0x23 reads the
// addressed bytes back.
const Serial = struct {
    phase: enum { idle, start, transfer } = .idle,
    command: u8 = 0,
    index: u7 = 0,
    bits: u3 = 0,
    byte: u8 = 0,

    fn clock(self: *Serial, old: u8, pins: u8, regs: *[0x5a]u8) u8 {
        const falling = old & 2 != 0 and pins & 2 == 0;
        if (self.phase == .idle) {
            if (old & 3 == 3 and pins & 1 == 0) self.phase = .start;
        } else if (old & 3 == 2 and pins & 1 != 0) {
            self.phase = .idle;
        } else if (self.phase == .start) {
            if (falling) self.* = .{ .phase = .transfer, .index = self.index };
        } else if (falling and pins & 4 != 0) {
            self.byte = (self.byte << 1) | (pins & 1);
            self.bits +%= 1;
            if (self.bits == 0) {
                switch (self.command) {
                    0 => self.command = self.byte,
                    0x22 => {
                        self.index = @truncate(self.byte);
                        self.command = 1;
                    },
                    1 => {
                        if (self.index > 0 and self.index < 0x57) regs[self.index] = self.byte;
                        self.index +%= 1;
                    },
                    else => {},
                }
            }
        } else if (falling and self.command == 0x23) {
            const value = if (self.index < regs.len) regs[self.index] else 0;
            const bit = (value >> (7 - self.bits)) & 1;
            self.bits +%= 1;
            if (self.bits == 0) self.index +%= 1;
            return (pins & 0xfe) | bit;
        } else if (pins & 4 == 0) return pins & 0xfe;
        return pins;
    }
};

// Register window contents: the unknown and reset words, the serial control and
// status bytes, the LED value, the serial port and the last sampled scanline.
const Registers = struct {
    unknown: u16 = 0,
    reset: u16 = 4,
    control: u8 = 0,
    status: u8 = 0x80,
    led: u16 = 0,
    serial: Serial = .{},
    line: [40]u8 = @splat(0),
    irq: ?u32 = null,
};

/// Scanner state of one e-Reader: its register window, the serial settings the
/// game streams in, the card queue and the position of the current scan.
pub const EReader = struct {
    /// Register window (unknown, reset and scanline) and the serial port state.
    reg: Registers = .{},
    /// 0x5a bytes of settings the game reads and writes over the serial port.
    settings: [0x5a]u8 = @splat(0),
    /// Sensor column of the scan window in pixels; one dot spans three sensor
    /// pixels. Restarting a scan sets it to 0 and a newly queued card to -24.
    x: i32 = 0,
    /// Sensor row of the next sample, 0-129 within a card.
    y: u32 = 0,
    /// True while a card is on the glass.
    loaded: bool = false,
    /// Dots of the card currently being scanned.
    strip: dot.Strip = .{ .rows = @splat(@splat(0)) },
    /// Up to 16 decoded cards waiting to be scanned.
    cards: [16]dot.Strip = @splat(.{ .rows = @splat(@splat(0)) }),
    /// FIFO head into `cards`.
    head: u4 = 0,
    /// Number of cards in the queue.
    queued: u8 = 0,

    /// Fills the factory calibration pages into a blank flash image. Borrows
    /// `save` and overwrites only the 4 KiB pages at 0xd000 and 0xe000 that are
    /// still entirely erased (0xff), so an existing save keeps its data.
    pub fn calibrate(save: []u8) void {
        const template = [_]u8{
            0x43, 0x61, 0x72, 0x64, 0x2d, 0x45, 0x20, 0x52, 0x65, 0x61, 0x64, 0x65, 0x72, 0x20, 0x32, 0x30,
            0x30, 0x31, 0x00, 0x00, 0xcf, 0x72, 0x2f, 0x37, 0x3a, 0x3a, 0x3a, 0x38, 0x33, 0x30, 0x30, 0x37,
            0x3a, 0x39, 0x37, 0x35, 0x33, 0x2f, 0x2f, 0x34, 0x36, 0x36, 0x37, 0x36, 0x34, 0x31, 0x2d, 0x30,
            0x32, 0x34, 0x35, 0x35, 0x34, 0x30, 0x2a, 0x2d, 0x2d, 0x2f, 0x31, 0x32, 0x31, 0x2f, 0x29, 0x2a,
            0x2c, 0x2b, 0x2c, 0x2e, 0x2e, 0x2d, 0x18, 0x2d, 0x8f, 0x03, 0x00, 0x00, 0xc0, 0xfd, 0x77, 0x00,
            0x00, 0x00, 0x01,
        };
        for ([_]usize{ 0xd000, 0xe000 }) |base| {
            if (save.len < base + 0x1000) continue;
            const page = save[base..][0..0x1000];
            if (!std.mem.allEqual(u8, page, 0xff)) continue;
            @memset(page, 0);
            @memcpy(page[0..template.len], &template);
        }
    }

    /// Queues a card image for scanning. Returns false when `data` is not a
    /// valid card size or all 16 slots are full. The image is decoded now, so
    /// `data` is borrowed only for the duration of the call.
    pub fn queueCard(self: *EReader, data: []const u8) bool {
        if (!dot.valid(data.len)) return false;
        var strip: dot.Strip = undefined;
        strip.load(data);
        return self.queueStrip(strip);
    }

    /// Queues an already-decoded dot strip, as produced by the photo scanner.
    /// Returns false when all 16 slots are full. The strip is copied.
    pub fn queueStrip(self: *EReader, strip: dot.Strip) bool {
        if (self.queued == self.cards.len) return false;
        const tail: u4 = @truncate(self.queued + self.head);
        self.cards[tail] = strip;
        self.queued += 1;
        return true;
    }

    // Moves to the next queued card, if any, and rewinds the scan window.
    fn advance(self: *EReader) void {
        self.loaded = self.queued != 0;
        if (!self.loaded) return;
        self.strip = self.cards[self.head];
        self.head +%= 1;
        self.queued -= 1;
        self.x = -24;
    }

    /// Reads one of the three register groups mirrored every 0x20000 bytes: the
    /// unknown register, the reset register, or one of the 20 halfwords of the
    /// last scanline (0x0dfc0000-0x0dfc0026). Offsets outside them read 0.
    pub fn read(self: *const EReader, address: u32) u16 {
        const offset = address & 0x700fe;
        const i = offset & 0xfe;
        return switch (offset >> 17) {
            0 => self.reg.unknown,
            1 => self.reg.reset,
            2 => if (offset < 0x40028) std.mem.readInt(u16, self.reg.line[i..][0..2], .little) else 0,
            else => 0,
        };
    }

    /// Writes the unknown or reset register. Bit 1 of a reset-register write
    /// clears all register and serial state; any other value keeps bits 7 and 3
    /// and forces bit 2, the reader's idle value.
    pub fn write(self: *EReader, address: u32, value: u16) void {
        switch ((address >> 17) & 3) {
            0 => self.reg.unknown = value & 15,
            1 => if (value & 2 != 0) {
                self.reg = .{};
            } else {
                self.reg.reset = (value & 0x8a) | 4;
            },
            else => {},
        }
    }

    /// Returns a byte of the flash ports the game bit-bangs at 0x0e00ff80:
    /// 0xffb0 is the control register whose bit 0 is serial data out and 0xffb1
    /// the status byte whose bit 7 always reads 1. Other addresses read 0 and
    /// the bank bits are ignored, so 0x0e and 0x0f mirrors agree.
    pub fn readFlash(self: *const EReader, address: u32) u8 {
        return switch (address & 0xffff) {
            0xffb0 => self.reg.control,
            0xffb1 => self.reg.status,
            else => 0,
        };
    }

    /// Writes a flash port. 0xffb0 is the serial control register (bit 1 data
    /// in, bit 2 clock, bit 3 interrupt enable, bit 4 scan enable), 0xffb1 the
    /// scan status and 0xffb2/0xffb3 the 16-bit LED value. A rising edge on bit
    /// 4 restarts the scan at its origin and moves to the next queued card when a
    /// scan was already in progress.
    pub fn writeFlash(self: *EReader, address: u32, value: u8) void {
        const r = &self.reg;
        switch (address & 0xffff) {
            0xffb0 => {
                const old = r.control;
                r.control = r.serial.clock(old, value & 0x7f, &self.settings);
                if (old & 16 == 0 and r.control & 16 != 0) {
                    if (self.x > 0) self.advance();
                    self.x = 0;
                    self.y = 0;
                } else if (r.control & 0x18 == 0x18 and r.status & 2 == 0) self.sample();
            },
            0xffb1 => {
                r.status = (value & 0x32) | 0x80;
                if (r.control & 16 == 0 or r.status & 2 != 0) return;
                self.y +%= 1;
                if (self.y == std.mem.readInt(u16, self.settings[0x14..0x16], .big)) {
                    self.y = 0;
                    if (self.x < 4050) self.x += 210;
                }
                self.sample();
            },
            0xffb2 => r.led = (r.led & 0xff00) | value,
            0xffb3 => r.led = (r.led & 0xff) | (@as(u16, value) << 8),
            else => {},
        }
    }

    // Samples one 320-pixel scanline into the 40-byte register buffer and arms
    // the LED interrupt.
    fn sample(self: *EReader) void {
        const r = &self.reg;
        if (!self.loaded) self.advance();
        @memset(&r.line, 0);
        if (self.loaded and self.y >= 10 and self.y < 130) {
            // Each dot spans three sensor pixels; pixel 0 goes to the last byte,
            // bit 0, so a scanline is packed in reverse byte order.
            const row = (self.y - 10) / 3;
            const origin = self.x - 552;
            const first: usize = @intCast(@min(320, @max(0, -origin)));
            for (first..320) |pixel| {
                const x: u32 = @intCast(origin + @as(i32, @intCast(pixel)));
                const bit = self.strip.get(x / 3, row);
                r.line[39 - pixel / 8] |= bit << @intCast(pixel % 8);
            }
        }
        r.status |= 2;
        if (r.control & 8 != 0) {
            const delay = @min(r.led *% 2, 0x4000);
            r.irq = @min(r.irq orelse delay, delay);
        }
    }

    /// Advances the LED interrupt timer by `cycles` GBA cycles and returns true
    /// when it fires. `sample` sets the delay to twice the LED value, capped at
    /// 0x4000 cycles, and the earliest pending deadline wins.
    pub fn tick(self: *EReader, cycles: u32) bool {
        const delay = self.reg.irq orelse return false;
        if (delay > cycles) {
            self.reg.irq = delay - cycles;
            return false;
        }
        self.reg.irq = null;
        return true;
    }
};

fn send(reader: *EReader, data: []const u8) void {
    for ([_]u8{ 7, 6, 4 }) |v| reader.writeFlash(0xffb0, v);
    for (data) |b| {
        for (0..8) |i| {
            const bit = (b >> @intCast(7 - i)) & 1;
            reader.writeFlash(0xffb0, 6 | bit);
            reader.writeFlash(0xffb0, 4 | bit);
        }
    }
}

test "register mirrors, reset and serial burst" {
    var r: EReader = .{};
    r.write(0x0df80000, 0xab);
    try std.testing.expectEqual(11, r.read(0x0df90000));
    r.write(0x0dfa0000, 2);
    try std.testing.expectEqual(4, r.read(0x0dfa0000));
    try std.testing.expectEqual(0, r.read(0x0df80000));
    send(&r, &.{ 0x22, 0x94, 0xab, 0xcd });
    for ([_]u8{ 6, 7 }) |v| r.writeFlash(0xffb0, v);
    send(&r, &.{ 0x22, 0x14 });
    for ([_]u8{ 6, 7 }) |v| r.writeFlash(0xffb0, v);
    send(&r, &.{0x23});
    var result: u16 = 0;
    for (0..16) |_| {
        r.writeFlash(0xffb0, 2);
        r.writeFlash(0xffb0, 0);
        result = (result << 1) | (r.readFlash(0xffb0) & 1);
    }
    try std.testing.expectEqual(0xabcd, result);
}

test "bitmap FIFO, scanline packing and LED interrupt" {
    var r: EReader = .{};
    var data: [5456]u8 = @splat(0);
    data[160] = 0x80;
    try std.testing.expect(!r.queueCard(data[0..12]));
    try std.testing.expect(r.queueCard(data[0..3520]));
    for (0..15) |_| try std.testing.expect(r.queueCard(&data));
    try std.testing.expect(!r.queueCard(&data));
    send(&r, &.{ 0x22, 0x14, 0, 130 });
    r.writeFlash(0x0e00ffb2, 5);
    r.writeFlash(0xffb0, 0x18);
    for (0..270) |_| r.writeFlash(0xffb1, 0);
    try std.testing.expectEqual(0x82, r.readFlash(0xffb1));
    try std.testing.expectEqual(15, r.queued);
    // First dark dot at pixel 552 - (2 * 210 - 24) = 156.
    try std.testing.expectEqual(0x70, r.read(0x0dfc0014));
    try std.testing.expect(!r.tick(9));
    try std.testing.expect(r.tick(1));
    try std.testing.expect(!r.tick(1));
    r.writeFlash(0xffb0, 0);
    r.writeFlash(0xffb0, 0x18);
    try std.testing.expectEqual(14, r.queued);
}

test "calibration preserves existing pages" {
    var save: [0xf000]u8 = @splat(0xff);
    save[0xd020] = 1;
    EReader.calibrate(&save);
    try std.testing.expectEqual(1, save[0xd020]);
    try std.testing.expectEqualStrings("Card-E Reader 2001", save[0xe000..0xe012]);
}
