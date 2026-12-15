// SPDX-License-Identifier: MPL-2.0
//! Cartridge peripherals that share the GB/GBA bus with the mapper: the GBA
//! solar, gyro, rumble and tilt devices, the MBC7 accelerometer with its serial
//! EEPROM and the Game Boy Printer. Every device is plain state: callers pass the driven
//! pin levels, the EEPROM slice or the serial byte per transfer, and nothing
//! is allocated.
const std = @import("std");

/// The bus supplies driven pins and masks the returned input bits by direction.
/// Models the solar, gyro, rumble and tilt cartridges. The first three sit on
/// GPIO port 0x080000c4; tilt exposes four byte registers in the SRAM window.
pub const Gpio = struct {
    /// Enables the solar sensor model.
    solar: bool = false,
    /// Enables the gyro model.
    gyro: bool = false,
    /// Enables the rumble motor on GPIO pin 3.
    rumble: bool = false,
    /// Enables the Koro Koro / Yoshi tilt sensor register window.
    tilt: bool = false,
    solar_level: u8 = 255, // Clock threshold; smaller means brighter.
    /// Angular velocity in raw sensor counts, shifted out one bit per clock.
    gyro_rate: u16 = 0x6c0,
    /// Pin levels from the previous write, used for edge detection.
    previous_pins: u8 = 0,
    /// Copy of `solar_level` taken when the sensor is latched.
    solar_threshold: u8 = 255,
    /// Rising edges counted since the last latch.
    solar_pulses: u8 = 0,
    /// Gyro value captured while bit 0 of the written pins is high, shifted out
    /// MSB first.
    gyro_sample: u16 = 0,
    /// Current gyro data bit, presented on bit 2 of a read.
    gyro_output: u8 = 0,
    /// Current rumble motor level, updated from bit 3 of the driven pins.
    rumble_motor: bool = false,
    /// Host-supplied tilt readings, normalised to 12 bits around 0x3A0.
    tilt_input_x: u16 = 0x3a0,
    tilt_input_y: u16 = 0x3a0,
    /// Latched tilt values returned by the register window.
    tilt_x: u16 = 0x3a0,
    tilt_y: u16 = 0x3a0,
    /// Set by writing 0x55 to 0x8000 and consumed by 0xAA at 0x8100.
    tilt_armed: bool = false,

    /// Update the host-supplied tilt readings; they take effect on the next
    /// cartridge latch (0x55/0xAA protocol).
    pub fn setTiltInput(self: *Gpio, x: u16, y: u16) void {
        self.tilt_input_x = x;
        self.tilt_input_y = y;
    }

    /// Update the raw angular-velocity count captured at the next gyro sample.
    pub fn setGyroRate(self: *Gpio, rate: u16) void {
        self.gyro_rate = rate;
    }

    /// Update the ambient light level (smaller is brighter).
    pub fn setSolarLevel(self: *Gpio, level: u8) void {
        self.solar_level = level;
    }

    /// Latches the pins driven by the bus. With the solar sensor selected (bit
    /// 2 low), a high bit 1 latches the current brightness and clears the pulse
    /// count, and every rising edge on bit 0 counts one pulse. The gyro captures
    /// `rotation` while bit 0 is high and shifts a new data bit out on each
    /// falling edge of bit 1.
    pub fn write(self: *Gpio, pins: u8) void {
        if (self.solar and pins & 4 == 0) {
            if (pins & 2 != 0) {
                self.solar_threshold = self.solar_level;
                self.solar_pulses = 0;
            }
            if (pins & 1 != 0 and self.previous_pins & 1 == 0) self.solar_pulses +|= 1;
        }
        if (self.gyro) {
            if (pins & 1 != 0) self.gyro_sample = self.gyro_rate;
            if (self.previous_pins & 2 != 0 and pins & 2 == 0) {
                self.gyro_output = @intCast((self.gyro_sample >> 15) << 2);
                self.gyro_sample <<= 1;
            }
        }
        if (self.rumble) self.rumble_motor = pins & 8 != 0;
        self.previous_pins = pins;
    }

    /// Returns the input pins: bit 3 reports the solar comparator and bit 2 the
    /// current gyro data bit. Every other bit reads 0 so the bus can mask in
    /// the direction register.
    pub fn read(self: *const Gpio) u8 {
        var result: u8 = if (self.gyro) self.gyro_output else 0;
        if (self.solar and self.previous_pins & 4 == 0 and self.solar_pulses >= self.solar_threshold) result |= 8;
        return result;
    }

    /// Reads the tilt sensor registers at byte offsets 0x8200-0x8500 in the
    /// cartridge SRAM window. The high nibbles carry the sensor values and
    /// unused bits read as one, matching the GPIO chip.
    pub fn tiltRead(self: *const Gpio, offset: u16) u8 {
        return switch (offset) {
            0x8200 => @truncate(self.tilt_x),
            0x8300 => @as(u8, @truncate(self.tilt_x >> 8)) | 0x80,
            0x8400 => @truncate(self.tilt_y),
            0x8500 => @truncate((self.tilt_y >> 8) & 0xf),
            else => 0xff,
        };
    }

    /// Decodes the tilt latch protocol: 0x55 to 0x8000 arms it, then 0xAA to
    /// 0x8100 samples the host-supplied readings. Other offsets are ignored.
    pub fn tiltWrite(self: *Gpio, offset: u16, value: u8) void {
        switch (offset) {
            0x8000 => self.tilt_armed = value == 0x55,
            0x8100 => {
                if (self.tilt_armed and value == 0xaa) {
                    self.tilt_x = self.tilt_input_x;
                    self.tilt_y = self.tilt_input_y;
                    self.tilt_armed = false;
                }
            },
            else => {},
        }
    }
};

/// The MBC7 accelerometer and its 256-byte serial EEPROM. ROM banking and both
/// register enables are handled by the mapper, so this only decodes the
/// 0xa000-0xa0ff window: the tilt registers, the accelerometer latch and the
/// EEPROM bit stream.
pub const Mbc7 = struct {
    /// Host-supplied acceleration in raw 16-bit sensor counts; 0x8000 is mid-scale.
    tilt_x: u16 = 0x81d0,
    tilt_y: u16 = 0x81d0,
    /// Latched values the game reads back at 0xa020-0xa05f.
    x: u16 = 0x8000,
    y: u16 = 0x8000,
    /// Set by writing 0x55 to 0xa000 and consumed by the 0xaa latch at 0xa010.
    armed: bool = false,
    /// EEPROM port bits as last written: bit 7 chip select, bit 6 clock, bit 1
    /// data in and bit 0 data out.
    pins: u8 = 1,
    /// EEPROM write enable, set by EWEN and cleared by EWDS.
    writable: bool = false,
    /// EEPROM command sequencer.
    phase: enum { idle, command, data, fill, output } = .idle,
    /// Serial shift register: ten command bits in, sixteen data bits out.
    shift: u16 = 0,
    /// Bits still to shift for the current phase.
    bits: u8 = 0,
    /// Word address into the 128 words (256 bytes) of EEPROM.
    address: u7 = 0,

    /// Returns the register byte at `addr` in 0xa000-0xa0ff: the tilt values at
    /// 0x20-0x5f, zero at 0x60 and the EEPROM port at 0x80. Any other address
    /// reads 0xff.
    pub fn read(self: *const Mbc7, addr: u16) u8 {
        return switch (addr & 0xf0) {
            0x20 => @truncate(self.x),
            0x30 => @truncate(self.x >> 8),
            0x40 => @truncate(self.y),
            0x50 => @truncate(self.y >> 8),
            0x60 => 0,
            0x80 => self.pins,
            else => 0xff,
        };
    }

    /// Decodes a write in 0xa000-0xa0ff. Writing 0x55 to 0xa000 arms the tilt
    /// latch and resets the readable values to mid-scale; writing 0xaa to 0xa010
    /// then copies `tilt_x` and `tilt_y` across and always clears the arming.
    /// 0xa080 drives the EEPROM bit stream and borrows the battery slice
    /// `sram`, which must be at least 256 bytes long.
    pub fn write(self: *Mbc7, addr: u16, value: u8, sram: []u8) void {
        switch (addr & 0xf0) {
            0 => {
                self.armed = value == 0x55;
                if (self.armed) {
                    self.x = 0x8000;
                    self.y = 0x8000;
                }
            },
            0x10 => {
                if (self.armed and value == 0xaa) {
                    self.x = self.tilt_x;
                    self.y = self.tilt_y;
                }
                self.armed = false;
            },
            0x80 => if (sram.len >= 256) self.serial(value, sram[0..256]),
            else => {},
        }
    }

    // 2 Kbit EEPROM port: bit 7 is chip select, bit 6 the clock that samples
    // data in on its rising edge, bit 1 data in and bit 0 data out. Clearing
    // chip select aborts the current phase.
    fn serial(self: *Mbc7, value: u8, ram: *[256]u8) void {
        const old = self.pins;
        self.pins = (value & 0xc2) | (old & 1);
        if (value & 0x80 == 0) {
            self.phase = .idle;
            self.pins |= 1;
            return;
        }
        if (old & 0x40 != 0 or value & 0x40 == 0) return;
        self.pins |= 1;
        const input = (value >> 1) & 1;
        const offset = @as(usize, self.address) * 2;
        switch (self.phase) {
            .idle => if (input != 0) {
                self.phase = .command;
                self.bits = 10;
                self.shift = 0;
            },
            .output => {
                self.pins = (self.pins & 0xfe) | @as(u8, @intCast(self.shift >> 15));
                self.shift <<= 1;
                self.bits -= 1;
                if (self.bits == 0) {
                    self.address +%= 1;
                    self.load(ram);
                }
            },
            .command, .data, .fill => {
                self.shift = (self.shift << 1) | input;
                self.bits -= 1;
                if (self.bits != 0) return;
                if (self.phase == .command) return self.decode(ram);
                if (self.writable) {
                    const target: []u8 = if (self.phase == .fill) ram else ram[offset..][0..2];
                    for (0..target.len / 2) |i| {
                        target[i * 2] = @truncate(self.shift >> 8);
                        target[i * 2 + 1] = @truncate(self.shift);
                    }
                }
                self.phase = .idle;
            },
        }
    }

    // Fills the shift register with the addressed word, high byte first.
    fn load(self: *Mbc7, ram: *const [256]u8) void {
        const i = @as(usize, self.address) * 2;
        self.shift = (@as(u16, ram[i]) << 8) | ram[i + 1];
        self.bits = 16;
    }

    fn decode(self: *Mbc7, ram: *[256]u8) void {
        self.address = @truncate(self.shift);
        self.phase = .idle;
        self.bits = 16;
        // The top two bits are the opcode and the rest an eight-bit address;
        // the ranges below only test the opcode, and A7 is dropped when the word
        // address is truncated to seven bits.
        switch (self.shift >> 6) {
            0 => self.writable = false,
            1 => self.phase = .fill,
            2 => if (self.writable) {
                @memset(ram, 0xff);
            },
            3 => self.writable = true,
            4...7 => self.phase = .data,
            8...11 => {
                self.phase = .output;
                self.pins &= 0xfe; // Dummy zero before the first word.
                self.load(ram);
            },
            12...15 => if (self.writable) {
                const i = @as(usize, self.address) * 2;
                @memset(ram[i..][0..2], 0xff);
            },
            else => unreachable,
        }
    }
};

/// The Game Boy Printer: a serial device on the 0xff01 shift register that
/// parses the 0x88/0x33 framed packets, decompresses their tile data and
/// renders 160-pixel pages that host code reads back through `pixel`. All
/// buffers are fixed size, so nothing is allocated.
pub const Printer = struct {
    /// Set by the host when a printer is attached to the link port.
    enabled: bool = false,
    /// Status byte of the last reply: bit 0 flags a checksum error and bit 4 a
    /// packet that could not run. The value reads 6 then 4 while a page prints,
    /// and 8 while a full image waits.
    status: u8 = 0,
    /// Number of pages printed since power-on.
    pages: u32 = 0,
    /// Height in pixels of the last printed page: one tile row per 320 bytes.
    height: u8 = 0,
    settings: [4]u8 = .{ 1, 0, 0xe4, 0x40 }, // Copies, margins, palette, exposure.
    /// Protocol state machine; see `transfer`.
    phase: enum { sync, magic, command, compression, low, high, data, sum_low, sum_high, ack, reply } = .sync,
    command: u8 = 0,
    compression: u8 = 0,
    length: u16 = 0,
    index: u16 = 0,
    checksum: u16 = 0,
    /// Packet body, at most two tile rows of 20 tiles.
    packet: [640]u8 = @splat(0),
    /// Bytes of tile data staged in `tiles` since the last print.
    used: usize = 0,
    /// Staged page: 20 by 18 tiles of 16 bytes each, 2 bits per pixel.
    tiles: [20 * 18 * 16]u8 = @splat(0),
    /// Last completed page, copied from `tiles` by a print command.
    page: [20 * 18 * 16]u8 = @splat(0),

    /// Feeds one serial byte received from the Game Boy and returns the byte to
    /// shift back: 0x81 once a packet is acknowledged and the status on the
    /// following transfer. Call once per completed transfer while connected.
    pub fn transfer(self: *Printer, out: u8) u8 {
        switch (self.phase) {
            .sync => if (out == 0x88) {
                self.phase = .magic;
            },
            .magic => self.phase = switch (out) {
                0x33 => .command,
                0x88 => .magic,
                else => .sync,
            },
            .command => {
                self.command = out;
                self.checksum = out;
                self.phase = .compression;
            },
            .compression => {
                self.compression = out;
                self.checksum +%= out;
                self.phase = .low;
            },
            .low => {
                self.length = out;
                self.checksum +%= out;
                self.phase = .high;
            },
            .high => {
                self.length |= @as(u16, out) << 8;
                self.checksum +%= out;
                self.index = 0;
                self.phase = if (self.length == 0) .sum_low else .data;
            },
            .data => {
                if (self.index < self.packet.len) self.packet[self.index] = out;
                self.checksum +%= out;
                self.index += 1;
                if (self.index == self.length) self.phase = .sum_low;
            },
            .sum_low => {
                self.checksum ^= out;
                self.phase = .sum_high;
            },
            .sum_high => {
                self.checksum ^= @as(u16, out) << 8;
                self.phase = .ack;
            },
            .ack => {
                self.phase = .reply;
                return 0x81;
            },
            .reply => {
                self.phase = .sync;
                self.status &= ~@as(u8, 0x11);
                if (self.checksum != 0) {
                    self.status |= 1;
                } else if (!self.execute()) self.status |= 0x10;
                return self.status;
            },
        }
        return 0;
    }

    // Runs a validated packet: 1 initialises, 2 prints the staged page, 4
    // appends tile data and 0x0f is a status poll.
    fn execute(self: *Printer) bool {
        if (self.length > self.packet.len or self.compression > 1) return false;
        if (self.command != 4 and self.compression != 0) return false;
        switch (self.command) {
            1 => {
                if (self.length != 0) return false;
                self.used = 0;
                self.status = 0;
            },
            2 => {
                if (self.length != 4 or self.used < 320 or self.used % 320 != 0) return false;
                self.settings = self.packet[0..4].*;
                @memcpy(self.page[0..self.used], self.tiles[0..self.used]);
                self.height = @intCast(self.used / 320 * 8);
                self.pages +%= 1;
                self.used = 0;
                self.status = 6;
            },
            4 => {
                if (!self.append()) return false;
                if (self.used >= 640) self.status = 8;
            },
            0x0f => {
                if (self.length != 0) return false;
                // Advance mechanical busy state on status polls, not wall time.
                if (self.status == 6) self.status = 4 else if (self.status == 4) self.status = 0;
            },
            else => return false,
        }
        return true;
    }

    fn append(self: *Printer) bool {
        var remaining: []const u8 = self.packet[0..self.length];
        var end = self.used;
        // Only commit the new end after decoding the entire packet.
        while (remaining.len != 0) {
            var count = remaining.len;
            var repeat = false;
            if (self.compression != 0) {
                repeat = remaining[0] & 0x80 != 0;
                count = (remaining[0] & 0x7f) + 1 + @as(usize, @intFromBool(repeat));
                remaining = remaining[1..];
            }
            const consumed = if (repeat) 1 else count;
            if (consumed > remaining.len or count > self.tiles.len - end) return false;
            const target = self.tiles[end..][0..count];
            if (repeat) @memset(target, remaining[0]) else @memcpy(target, remaining[0..count]);
            remaining = remaining[consumed..];
            end += count;
        }
        self.used = end;
        return true;
    }

    /// Returns the shade of the last completed page at (`x`, `y`), which is 160
    /// pixels wide. Shade 0 is white and 3 is black; positions outside the page
    /// read 0.
    pub fn pixel(self: *const Printer, x: usize, y: usize) u2 {
        if (x >= 160 or y >= self.height) return 0;
        const i = (y / 8 * 20 + x / 8) * 16 + y % 8 * 2;
        const bit: u3 = @intCast(7 - x % 8);
        const color = ((self.page[i] >> bit) & 1) | (((self.page[i + 1] >> bit) & 1) << 1);
        return @truncate(self.settings[2] >> @as(u3, @intCast(color * 2)));
    }
};

test "cartDevices GPIO clocks and samples" {
    var g: Gpio = .{ .solar = true, .solar_level = 2 };
    g.write(2);
    g.setSolarLevel(10);
    g.write(1);
    g.write(1);
    try std.testing.expectEqual(0, g.read());
    g.write(0);
    g.write(1);
    try std.testing.expectEqual(8, g.read());
    g.write(4);
    try std.testing.expectEqual(0, g.read());
    g = .{ .gyro = true, .gyro_rate = 0xa4c1 };
    g.write(1);
    g.setGyroRate(0);
    var word: u16 = 0;
    for (0..16) |_| {
        g.write(2);
        g.write(0);
        word = word << 1 | (g.read() >> 2);
    }
    try std.testing.expectEqual(0xa4c1, word);
}

test "cartDevices rumble and tilt protocols" {
    var g: Gpio = .{ .rumble = true, .tilt = true, .tilt_input_x = 0x123, .tilt_input_y = 0x456 };
    g.write(8);
    try std.testing.expect(g.rumble_motor);
    g.write(0);
    try std.testing.expect(!g.rumble_motor);
    g.tiltWrite(0x8000, 0x55);
    g.tiltWrite(0x8100, 0xaa);
    g.tilt_input_x = 0;
    try std.testing.expectEqual(0x23, g.tiltRead(0x8200));
    try std.testing.expectEqual(0x81, g.tiltRead(0x8300));
    try std.testing.expectEqual(0x56, g.tiltRead(0x8400));
    try std.testing.expectEqual(0x04, g.tiltRead(0x8500));
    try std.testing.expectEqual(0xff, g.tiltRead(0x8600));
    g.tiltWrite(0x8000, 0x55);
    g.tiltWrite(0x8100, 0x00);
    g.tiltWrite(0x8100, 0xaa);
    try std.testing.expectEqual(0x00, g.tilt_x);
}

fn clock(dev: *Mbc7, ram: []u8, word: u16, n: usize) u16 {
    var result: u16 = 0;
    for (0..n) |i| {
        const v: u8 = 0x80 | @as(u8, @intCast((word >> @as(u4, @intCast(n - i - 1))) & 1)) << 1;
        dev.write(0xa080, v, ram);
        dev.write(0xa080, v | 0x40, ram);
        result = result << 1 | (dev.read(0xa080) & 1);
    }
    return result;
}

test "cartDevices MBC7 latch and EEPROM commands" {
    var d: Mbc7 = .{ .tilt_y = 0x8123 };
    var ram: [256]u8 = @splat(0xff);
    d.write(0xa000, 0x55, &ram);
    d.write(0xa010, 0xaa, &ram);
    d.tilt_y = 0;
    try std.testing.expectEqual(0x23, d.read(0xa040));
    try std.testing.expectEqual(0x81, d.read(0xa050));
    _ = clock(&d, &ram, 0x57f, 11);
    _ = clock(&d, &ram, 0xabcd, 16);
    try std.testing.expectEqual(0xff, ram[254]);
    _ = clock(&d, &ram, 0x4c0, 11);
    _ = clock(&d, &ram, 0x57f, 11);
    _ = clock(&d, &ram, 0xabcd, 16);
    try std.testing.expectEqual(0xab, ram[254]);
    try std.testing.expectEqual(0xcd, ram[255]);
    _ = clock(&d, &ram, 0x67f, 11);
    try std.testing.expectEqual(0xabcd, clock(&d, &ram, 0, 16));
    d.write(0xa080, 0, &ram);
    _ = clock(&d, &ram, 0x77f, 11);
    try std.testing.expectEqual(0xff, ram[255]);
    _ = clock(&d, &ram, 0x440, 11);
    _ = clock(&d, &ram, 0x1234, 16);
    try std.testing.expectEqual(0x12, ram[0]);
    try std.testing.expectEqual(0x34, ram[255]);
    _ = clock(&d, &ram, 0x480, 11);
    try std.testing.expectEqual(0xff, ram[0]);
}

fn send(p: *Printer, cmd: u8, compressed: u8, data: []const u8, corrupt: bool) !u8 {
    var sum: u16 = @intFromBool(corrupt);
    _ = p.transfer(0x88);
    _ = p.transfer(0x33);
    for ([_]u8{ cmd, compressed, @truncate(data.len), @truncate(data.len >> 8) }) |v| {
        sum +%= v;
        _ = p.transfer(v);
    }
    for (data) |v| {
        sum +%= v;
        _ = p.transfer(v);
    }
    _ = p.transfer(@truncate(sum));
    _ = p.transfer(@truncate(sum >> 8));
    try std.testing.expectEqual(0x81, p.transfer(0));
    return p.transfer(0);
}

test "cartDevices printer packet integrity, RLE, print and status" {
    var p: Printer = .{};
    try std.testing.expectEqual(0, try send(&p, 1, 0, &.{}, false));
    try std.testing.expectEqual(1, try send(&p, 4, 0, &.{ 1, 2 }, true));
    try std.testing.expectEqual(0x10, try send(&p, 4, 1, &.{ 0x80, 3, 1 }, false));
    try std.testing.expectEqual(0, p.used);
    const strip = [_]u8{ 1, 0x80, 0x40, 0xff, 0, 0xff, 0, 0xff, 0, 0xff, 0, 0xf8, 0 };
    try std.testing.expectEqual(8, try send(&p, 4, 1, &strip, false));
    try std.testing.expectEqual(640, p.used);
    try std.testing.expectEqual(6, try send(&p, 2, 0, &.{ 1, 0, 0xe4, 0x40 }, false));
    try std.testing.expectEqual(16, p.height);
    try std.testing.expectEqual(1, p.pixel(0, 0));
    try std.testing.expectEqual(2, p.pixel(1, 0));
    try std.testing.expectEqual(4, try send(&p, 15, 0, &.{}, false));
    try std.testing.expectEqual(0, try send(&p, 15, 0, &.{}, false));
}
