// SPDX-License-Identifier: MPL-2.0
//! GB/GBA cart peripherals: GBA solar/gyro/rumble/tilt, the MBC7
//! accelerometer + its serial EEPROM, and the Game Boy Printer.
//! All plain state — callers pass pin levels, the EEPROM slice or serial
//! bytes per transfer; nothing allocated.
const std = @import("std");

/// Cartridge GPIO cluster on port 0x080000c4. The bus owns latch/direction/
/// readback state and passes shared pin levels here; device callbacks read
/// those pins and drive outputs back onto input bits (gyro bit 2, light
/// comparator bit 3). Tilt uses the SRAM window.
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
    /// Angular velocity in raw counts, sampled while pin 0 is high.
    gyro_rate: u16 = 0x6c0,
    /// `solar_level` captured when the sensor is latched.
    solar_threshold: u8 = 255,
    /// Pulses counted since the last latch.
    solar_pulses: u8 = 0,
    /// Gyro value captured while pin 0 is high, shifted out MSB first.
    gyro_sample: u16 = 0,
    /// Previous gyro clock (pin 1) level, for falling-edge detection.
    gyro_edge: bool = false,
    /// Current rumble motor level, from bit 3 of the shared pins.
    rumble_motor: bool = false,
    /// Previous light clock (pin 0) level, for pulse counting.
    light_edge: bool = false,
    /// Host tilt readings, normalised to 12 bits around 0x3A0.
    tilt_input_x: u16 = 0x3a0,
    tilt_input_y: u16 = 0x3a0,
    /// Latched tilt values returned via the register window; power-on defaults
    /// match the reference before the first 0x55/0xAA latch (0xFFF = no source).
    tilt_x: u16 = 0x0fff,
    tilt_y: u16 = 0x0fff,
    /// Set by 0x55 at 0x8000, consumed by 0xAA at 0x8100.
    tilt_armed: bool = false,

    /// Update host tilt readings; they take effect on the next latch
    /// (0x55/0xAA protocol).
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

    /// Runs device pin handlers on the shared pins: gyro (bit 0 samples,
    /// pin 1 falling edges shift data onto bit 2), rumble (bit 3), light
    /// sensor (pin 2 low selects; pin 1 high resets+samples host level;
    /// pin 0 rising pulses count toward the bit 3 comparator). Outputs land
    /// on input pins only; CPU-driven bits are unchanged.
    pub fn readPins(self: *Gpio, pins: *u8, direction: u8) void {
        if (self.gyro) {
            var do_output = self.gyro_edge and pins.* & 2 == 0;
            if (pins.* & 1 != 0) {
                self.gyro_sample = self.gyro_rate;
                do_output = true;
            }
            if (do_output) {
                const bit: u8 = @intCast(self.gyro_sample >> 15);
                self.gyro_sample <<= 1;
                outputPins(pins, direction, bit << 2);
            }
            self.gyro_edge = pins.* & 2 != 0;
        }
        if (self.rumble) self.rumble_motor = pins.* & 8 != 0;
        if (self.solar and pins.* & 4 == 0) {
            if (pins.* & 2 != 0) {
                self.solar_threshold = self.solar_level;
                self.solar_pulses = 0;
                self.light_edge = true;
            }
            if (pins.* & 1 != 0 and self.light_edge) self.solar_pulses +|= 1;
            self.light_edge = pins.* & 1 == 0;
            const comparator: u8 = if (self.solar_pulses >= self.solar_threshold) 8 else 0;
            outputPins(pins, direction, comparator | (pins.* & 7));
        }
    }

    /// Reads tilt registers at byte offsets 0x8200-0x8500 in the cart SRAM
    /// window; high nibbles carry sensor values, unused bits read as 1,
    /// like the GPIO chip.
    pub fn tiltRead(self: *const Gpio, offset: u16) u8 {
        return switch (offset) {
            0x8200 => @truncate(self.tilt_x),
            0x8300 => @as(u8, @truncate(self.tilt_x >> 8)) | 0x80,
            0x8400 => @truncate(self.tilt_y),
            0x8500 => @truncate((self.tilt_y >> 8) & 0xf),
            else => 0xff,
        };
    }

    /// Tilt latch protocol: 0x55 to 0x8000 arms, 0xAA to 0x8100 samples the
    /// host readings. Other offsets are ignored.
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

fn outputPins(pins: *u8, direction: u8, levels: u8) void {
    pins.* = (pins.* & direction) | (levels & ~direction & 15);
}

fn clampTiltUnit(value: f32) f32 {
    if (std.math.isNan(value)) return 0;
    return std.math.clamp(value, -1.0, 1.0);
}

/// Maps a normalised tilt axis (-1..+1) into the 12-bit GBA sensor window,
/// centred on 0x3A0: -1→0, 0→0x3A0, +1→0xFFF. Each side is piecewise linear;
/// values outside -1..+1 saturate.
pub fn gbaTiltFromNormalized(axis: f32) u16 {
    const v = clampTiltUnit(axis);
    const center: f32 = 0x3a0;
    const raw = if (v >= 0) center + v * (0xfff - center) else center + v * center;
    return @intFromFloat(@round(raw));
}

/// Maps a normalised tilt axis (-1..+1) into the MBC7's 16-bit accelerometer
/// range, centred on 0x81D0. Endpoints are 0 and 0xFFFF, with saturation.
pub fn mbc7TiltFromNormalized(axis: f32) u16 {
    const v = clampTiltUnit(axis);
    const center: f32 = 0x81d0;
    const raw = if (v >= 0) center + v * (0xffff - center) else center + v * center;
    return @intFromFloat(@round(std.math.clamp(raw, 0, 65535)));
}

/// MBC7 accelerometer + its 256B serial EEPROM. The mapper handles ROM banking
/// and both register enables, so this only decodes 0xa000-0xa0ff: tilt regs,
/// the accel latch and the EEPROM bit stream.
pub const Mbc7 = struct {
    /// Host tilt values read live at 0xa020-0xa05f; 0x81d0 is mid-scale.
    /// `Core.setTilt` stores these directly.
    tilt_x: u16 = 0x81d0,
    tilt_y: u16 = 0x81d0,
    /// Once a host reading has been supplied; without one, tilt reads use the
    /// no-sensor fallback (low 0xff, high 0x07).
    has_tilt: bool = false,
    /// Masked accelerometer latch: bit 0 set by `(value & 0x55) == 0x55` at
    /// 0xa000; 0xa010 ORs `value & 0xaa` and samples at 0xab before clearing.
    latch: u8 = 0,
    /// EEPROM port bits as last written: bit 7 CS, bit 6 clock,
    /// bit 1 data in, bit 0 data out.
    pins: u8 = 1,
    /// EEPROM write enable, set by EWEN and cleared by EWDS.
    writable: bool = false,
    /// EEPROM command sequencer.
    phase: enum { idle, command, data, fill, output } = .idle,
    /// Serial shift register: 10 command bits in, 16 data bits out.
    shift: u16 = 0,
    /// Bits still to shift for the current phase.
    bits: u8 = 0,
    /// Word address into the 128 words (256 bytes) of EEPROM.
    address: u7 = 0,

    /// Register byte at `addr` in 0xa000-0xa0ff: tilt values at 0x20-0x5f,
    /// zero at 0x60, EEPROM port at 0x80; anything else reads 0xff.
    pub fn read(self: *const Mbc7, addr: u16) u8 {
        return switch (addr & 0xf0) {
            0x20 => if (self.has_tilt) @truncate(self.tilt_x) else 0xff,
            0x30 => if (self.has_tilt) @truncate(self.tilt_x >> 8) else 0x07,
            0x40 => if (self.has_tilt) @truncate(self.tilt_y) else 0xff,
            0x50 => if (self.has_tilt) @truncate(self.tilt_y >> 8) else 0x07,
            0x60 => 0,
            0x80 => self.pins,
            else => 0xff,
        };
    }

    /// Decodes a register write (0xa000-0xa0ff mirrors via `addr & 0xf0`):
    /// 0xa000 latches a masked arm `(value & 0x55) == 0x55`; 0xa010 ORs
    /// `value & 0xaa` and samples the tilt source when the latch hits 0xab,
    /// then clears it. 0xa080 drives the EEPROM bit stream, borrowing `sram`
    /// (must be >= 256 bytes). Tilt reads stay live; the latch only samples.
    pub fn write(self: *Mbc7, addr: u16, value: u8, sram: []u8) void {
        switch (addr & 0xf0) {
            0 => self.latch = if (value & 0x55 == 0x55) 1 else 0,
            0x10 => {
                self.latch |= value & 0xaa;
                // A host sample would occur at latch == 0xab; Miyu's tilt
                // source is already the live host value, so reads copy nothing.
                self.latch = 0;
            },
            0x80 => if (sram.len >= 256) self.serial(value, sram[0..256]),
            else => {},
        }
    }

    // 2 Kbit EEPROM port: bit 7 CS, bit 6 clock (samples data in on rising
    // edge), bit 1 data in, bit 0 data out. Clearing CS aborts the phase.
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
                if (self.bits == 0) self.phase = .idle; // one word per READ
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
        // Top 2 bits are the opcode, rest an 8-bit address; ranges below test
        // only the opcode, and A7 drops when truncated to 7 bits.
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

/// Game Boy Printer: a serial device on the 0xff01 shift register. Parses
/// 0x88/0x33 framed packets, decompresses tile data, renders 160px pages
/// read back via `pixel`. Fixed buffers; nothing allocated.
pub const Printer = struct {
    /// Set by the host when a printer is attached to the link port.
    enabled: bool = false,
    /// Status byte of the last reply: bit 0 checksum error, bit 4 bad packet.
    /// Reads 6 then 4 while printing, 8 while a full image waits.
    status: u8 = 0,
    /// Pages printed since power-on.
    pages: u32 = 0,
    /// Height in pixels of the last page: one tile row per 320 bytes.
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
    /// Staged page: 20x18 tiles of 16 bytes each, 2 bits per pixel.
    tiles: [20 * 18 * 16]u8 = @splat(0),
    /// Last completed page, copied from `tiles` by a print command.
    page: [20 * 18 * 16]u8 = @splat(0),

    /// Feeds one serial byte from the Game Boy and returns the byte to shift
    /// back: 0x81 on ack, then the status on the next transfer. Call once per
    /// completed transfer while connected.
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

    // Runs a validated packet: 1 init, 2 print the staged page,
    // 4 append tile data, 0x0f poll status.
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
                // Advance mechanical busy state on polls, not wall time.
                if (self.status == 6) self.status = 4 else if (self.status == 4) self.status = 0;
            },
            else => return false,
        }
        return true;
    }

    fn append(self: *Printer) bool {
        var remaining: []const u8 = self.packet[0..self.length];
        var end = self.used;
        // Only commit the new end after decoding the whole packet.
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

    /// Shade of the last page at (`x`, `y`) on a 160px-wide page:
    /// 0 white, 3 black; out-of-page reads 0.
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
    const out_direction: u8 = 7;
    var pins: u8 = 2;
    g.readPins(&pins, out_direction); // reset latches the current solar level
    g.setSolarLevel(10);
    pins = 1;
    g.readPins(&pins, out_direction);
    pins = 1;
    g.readPins(&pins, out_direction);
    try std.testing.expectEqual(@as(u8, 0), pins & 8);
    pins = 0;
    g.readPins(&pins, out_direction);
    pins = 1;
    g.readPins(&pins, out_direction);
    try std.testing.expect(pins & 8 != 0);
    // With CS high the comparator output stays on the input pin until driven.
    pins = (pins & ~out_direction) | 4;
    g.readPins(&pins, out_direction);
    try std.testing.expect(pins & 8 != 0);
    pins = (pins & ~@as(u8, 0x0f)) | 4;
    g.readPins(&pins, 0x0f);
    try std.testing.expectEqual(@as(u8, 0), pins & 8);

    g = .{ .gyro = true, .gyro_rate = 0xa4c1 };
    const expected: u16 = 0xa4c1;
    var word: u16 = 0;
    var state: u8 = 1;
    // Sampling on pin 0 high drives the top bit onto pin 2 at once.
    g.readPins(&state, 3);
    word = word << 1 | @as(u16, (state >> 2) & 1);
    g.setGyroRate(0);
    for (1..16) |_| {
        state = 2;
        g.readPins(&state, 3);
        state = 0;
        g.readPins(&state, 3);
        word = word << 1 | @as(u16, (state >> 2) & 1);
    }
    try std.testing.expectEqual(expected, word);
}

test "cartDevices rumble and tilt protocols" {
    var g: Gpio = .{ .rumble = true, .tilt = true, .tilt_input_x = 0x123, .tilt_input_y = 0x456 };
    var pins: u8 = 8;
    g.readPins(&pins, 8);
    try std.testing.expect(g.rumble_motor);
    pins = 0;
    g.readPins(&pins, 8);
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
    const bare: Mbc7 = .{};
    try std.testing.expectEqual(0xff, bare.read(0xa020));
    try std.testing.expectEqual(0x07, bare.read(0xa030));
    var d: Mbc7 = .{ .tilt_y = 0x8123, .has_tilt = true };
    var ram: [256]u8 = @splat(0xff);
    // Tilt reads stay live even before any latch.
    try std.testing.expectEqual(0x23, d.read(0xa040));
    try std.testing.expectEqual(0x81, d.read(0xa050));
    // Masked latch: (0x57 & 0x55)==0x55 arms; (0xab & 0xaa) hits 0xab,
    // samples + clears. Reads stay live, not a latched copy.
    d.write(0xa000, 0x57, &ram);
    try std.testing.expectEqual(1, d.latch);
    d.write(0xa010, 0xab, &ram);
    try std.testing.expectEqual(0, d.latch);
    d.tilt_y = 0;
    try std.testing.expectEqual(0x00, d.read(0xa040));
    try std.testing.expectEqual(0x00, d.read(0xa050));
    d.write(0xa000, 0x54, &ram); // not an arm
    try std.testing.expectEqual(0, d.latch);
    d.write(0xa000, 0x55, &ram);
    d.write(0xa010, 0x0a, &ram); // latch 0x0b, not 0xab
    try std.testing.expectEqual(0, d.latch);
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
    try std.testing.expect(d.phase == .idle); // READ stops after one word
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

test "cartDevices normalised tilt mapping saturates at hardware endpoints" {
    try std.testing.expectEqual(@as(u16, 0x3a0), gbaTiltFromNormalized(0));
    try std.testing.expectEqual(@as(u16, 0x000), gbaTiltFromNormalized(-1));
    try std.testing.expectEqual(@as(u16, 0xfff), gbaTiltFromNormalized(1));
    try std.testing.expectEqual(@as(u16, 0x000), gbaTiltFromNormalized(-9));
    try std.testing.expectEqual(@as(u16, 0xfff), gbaTiltFromNormalized(9));
    try std.testing.expectEqual(@as(u16, 0x3a0), gbaTiltFromNormalized(std.math.nan(f32)));
    try std.testing.expect(gbaTiltFromNormalized(0.5) > 0x3a0 and gbaTiltFromNormalized(0.5) < 0xfff);
    try std.testing.expectEqual(@as(u16, 0x81d0), mbc7TiltFromNormalized(0));
    try std.testing.expectEqual(@as(u16, 0x0000), mbc7TiltFromNormalized(-1));
    try std.testing.expectEqual(@as(u16, 0xffff), mbc7TiltFromNormalized(1));
    try std.testing.expectEqual(@as(u16, 0xffff), mbc7TiltFromNormalized(4));
    try std.testing.expectEqual(@as(u16, 0x81d0), mbc7TiltFromNormalized(std.math.nan(f32)));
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
