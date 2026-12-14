// SPDX-License-Identifier: MPL-2.0
// Protocol reference: mGBA src/gba/cart/ereader.c
// Copyright (c) 2013-2020 Jeffrey Pfau
//
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at http://mozilla.org/MPL/2.0/.

const std = @import("std");
const dot = @import("dotcode.zig");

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

pub const EReader = struct {
    reg: Registers = .{},
    settings: [0x5a]u8 = @splat(0),
    x: i32 = 0,
    y: u32 = 0,
    loaded: bool = false,
    strip: dot.Strip = .{ .rows = @splat(@splat(0)) },
    cards: [16]dot.Strip = @splat(.{ .rows = @splat(@splat(0)) }),
    head: u4 = 0,
    queued: u8 = 0,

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

    pub fn queueCard(self: *EReader, data: []const u8) bool {
        if (!dot.valid(data.len) or self.queued == self.cards.len) return false;
        const tail: u4 = @truncate(self.queued + self.head);
        self.cards[tail].load(data);
        self.queued += 1;
        return true;
    }

    fn advance(self: *EReader) void {
        self.loaded = self.queued != 0;
        if (!self.loaded) return;
        self.strip = self.cards[self.head];
        self.head +%= 1;
        self.queued -= 1;
        self.x = -24;
    }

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

    pub fn readFlash(self: *const EReader, address: u32) u8 {
        return switch (address & 0xffff) {
            0xffb0 => self.reg.control,
            0xffb1 => self.reg.status,
            else => 0,
        };
    }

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

    fn sample(self: *EReader) void {
        const r = &self.reg;
        if (!self.loaded) self.advance();
        @memset(&r.line, 0);
        if (self.loaded and self.y >= 10 and self.y < 130) {
            // Each dot spans three sensor pixels. Bytes arrive in reverse order.
            const row = (self.y - 10) / 3;
            for (0..320) |pixel| {
                const x = self.x + @as(i32, @intCast(pixel)) - 552;
                if (x < 0) continue;
                const bit = self.strip.get(@as(u32, @intCast(x)) / 3, row);
                r.line[39 - pixel / 8] |= bit << @intCast(pixel % 8);
            }
        }
        r.status |= 2;
        if (r.control & 8 != 0) {
            const delay = @min(r.led *% 2, 0x4000);
            r.irq = @min(r.irq orelse delay, delay);
        }
    }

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
