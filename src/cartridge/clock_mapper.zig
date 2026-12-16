// SPDX-License-Identifier: MPL-2.0
//! HuC3 and TAMA5/TAMA6 cartridge clock and battery-RAM controllers. Both keep
//! a battery-backed calendar beside the save data but expose it differently:
//! HuC3 via a nibble command port inside SRAM space, TAMA5 via a bank of 4-bit
//! I/O ports. The bus owns the ROM/RAM latches, borrowed per call.
const std = @import("std");
const hz = 4194304;

/// State of one cartridge clock chip: `tama` selects the TAMA5 port interface
/// and `pages`; otherwise the HuC3 command port and `huc` nibbles are used.
pub const ClockMapper = struct {
    /// Selects the TAMA5 interface; `false` models the HuC3.
    tama: bool = false,
    /// T-cycles left over from the last `tick`, so spans need not be whole
    /// clock units.
    cycles: u32 = 0,
    /// HuC3 register latch: 0 read-only SRAM, 0x0a read-write SRAM, 0x0b/0x0c
    /// write/read sides of the command port, 0x0d the execute strobe.
    mode: u8 = 0,
    /// HuC3 IR mode (0x0e): last written output bit and host-supplied receiver bit.
    ir_output: bool = false,
    ir_input: bool = false,
    /// Nibble index into `huc`, stepped by every 0x1x and 0x3x command.
    index: u8 = 0,
    /// HuC3 command latch; reads always return bit 7 set.
    command: u8 = 0,
    /// 256 HuC3 nibbles: 0x00-0x05 mirror the clock (transfer command),
    /// 0x10-0x12 count minutes, 0x13-0x15 count days.
    huc: [256]u8 = @splat(0),
    /// TAMA5 ports 0-6, selected by the nibble written to the odd address;
    /// port 7 strobes an operation.
    ports: [8]u8 = @splat(0),
    /// TAMA5 pages: four 16-nibble banks. Bank 0 holds seconds, minutes, hours,
    /// weekday, day, month, year as decimal digits; nibble 13 of each bank
    /// mirrors shared flags (incl. clock-run). Bank 1 nibble 10 selects 24-hour
    /// mode, nibble 11 counts leap years.
    pages: [64]u8 = initialPages(),

    // Starts at day 1, month 1, clock running; flags each bank with its index.
    fn initialPages() [64]u8 {
        var pages: [64]u8 = @splat(0);
        pages[7] = 1;
        pages[9] = 1;
        for (0..4) |i| pages[i * 16 + 13] = @intCast(8 + i);
        return pages;
    }

    /// Handles the mapper registers in 0x0000-0x5fff. HuC3 only: 0x0000 sets
    /// `mode`, 0x2000 the low seven ROM bank bits, 0x4000 the RAM bank (written
    /// back via `rom` and `bank`).
    pub fn control(self: *ClockMapper, addr: u16, v: u8, rom: *u16, bank: *u8) void {
        if (self.tama) return;
        switch (addr >> 13) {
            0 => self.mode = v & 0x0f,
            1 => rom.* = v & 0x7f,
            2 => bank.* = v & 0x7f,
            else => {},
        }
    }

    /// Reads or writes the 0xa000-0xbfff window (`value` null for a read).
    /// HuC3: mode 0 reads SRAM, 0x0a reads/writes it, 0x0b/0x0c write/read the
    /// command port, 0x0d executes the latched command. Returns 0xff in modes
    /// that don't respond. Borrows the battery slice `ram`; TAMA5 shares this
    /// entry point.
    pub fn access(self: *ClockMapper, addr: u16, value: ?u8, ram: []u8, rom: *u16, bank: u8) u8 {
        if (self.tama) return self.tamaAccess(addr, value, ram, rom);
        switch (self.mode) {
            0xe => {
                if (value) |v| self.ir_output = v & 1 != 0;
                return 0x80 | @as(u8, @intFromBool(self.ir_input));
            },
            0, 0xa => {
                if (ram.len == 0) return 0xff;
                const cell = &ram[(@as(usize, bank) * 0x2000 + (addr & 0x1fff)) % ram.len];
                if (value) |v| {
                    if (self.mode == 0xa) cell.* = v;
                }
                return cell.*;
            },
            0xb, 0xc => {
                if (value) |v| {
                    if (self.mode == 0xb) self.command = 0x80 | v;
                }
                return self.command | 0x80;
            },
            0xd => if (value != null) self.commit(),
            else => {},
        }
        return 0xff;
    }

    /// HuC3 speaker request: tone 0..3 when the speaker-enable nibble (0x27)
    /// equals 1, else null. The tone command latches the same registers; hosts
    /// can use this for alarm/buzzer policy without changing snapshot state.
    pub fn buzzerTone(self: *const ClockMapper) ?u8 {
        if (self.tama or self.huc[0x27] != 1) return null;
        return self.huc[0x26] & 3;
    }

    // Executes the latched command: 0x1x reads and 0x3x writes the nibble at
    // `index` (advancing it), 0x4x/0x5x set the low/high index nibble, 0x6x
    // swaps clock nibbles with the 0x00 copies.
    fn commit(self: *ClockMapper) void {
        const data = self.command & 15;
        switch (self.command & 0x70) {
            0x10, 0x30 => {
                if (self.command & 0x20 == 0) {
                    self.command = 0x90 | self.huc[self.index];
                } else self.huc[self.index] = data;
                self.index +%= 1;
            },
            0x40 => self.index = (self.index & 0xf0) | data,
            0x50 => self.index = (self.index & 15) | (data << 4),
            0x60 => {
                switch (data) {
                    0 => self.huc[0..6].* = self.huc[16..22].*,
                    1 => self.huc[16..22].* = self.huc[0..6].*,
                    else => {},
                }
                self.command = 0xe1;
            },
            else => {},
        }
    }

    fn tamaAccess(self: *ClockMapper, addr: u16, value: ?u8, ram: []u8, rom: *u16) u8 {
        if (addr & 1 != 0) {
            if (value) |v| self.mode = v;
            return 0xff;
        }
        const p = &self.ports;
        if (value) |v| {
            if (self.mode >= p.len) return 0xff;
            p[self.mode] = v & 15;
            if (self.mode < 2) rom.* = p[0] | (p[1] << 4);
            if (self.mode != 7) return 0xff;
        } else if (self.mode != 0xc and self.mode != 0xd) return 0xf1;

        // Port 7 strobes the selected operation. Ports C/D return its nibbles.
        const slot = ((p[6] & 1) << 4) | p[7];
        const op = p[6] >> 1;
        const offset = (p[7] >> 1) * 16 + p[4];
        if (value != null) {
            switch (op) {
                0 => if (slot < ram.len) {
                    ram[slot] = p[4] | (p[5] << 4);
                },
                2 => switch (slot) {
                    0, 1, 0x10, 0x11 => {
                        const mask: u8 = if (slot < 16) 8 else 4;
                        self.pageFlags((self.pages[13] & ~mask) | (if (slot & 1 != 0) mask else 0));
                        if (slot == 1) {
                            self.pages[0..2].* = .{ 0, 0 };
                            self.cycles = 0;
                        }
                    },
                    4, 5 => self.pages[2 + (slot - 4) * 2 ..][0..2].* = p[4..6].*,
                    else => {},
                },
                4 => if (p[7] < 8 and p[7] & 1 == 0 and p[4] < 13) {
                    const masks = [2][13]u8{
                        .{ 15, 7, 15, 7, 15, 3, 7, 15, 3, 15, 1, 15, 15 },
                        .{ 0, 0, 15, 7, 15, 3, 7, 15, 3, 0, 1, 3, 0 },
                    };
                    self.pages[offset] = p[5] & (if (offset < 32) masks[offset >> 4][p[4]] else 15);
                },
                else => {},
            }
            return 0xff;
        }
        const result: u8 = switch (op) {
            1 => if (slot < ram.len) ram[slot] else 0xff,
            2 => switch (slot) {
                6 => self.pages[2] | (self.pages[3] << 4),
                7 => self.pages[4] | (self.pages[5] << 4),
                else => slot,
            },
            4 => if (p[7] < 8 and p[7] & 1 != 0 and p[4] <= 13) self.pages[offset] else 0,
            else => 0xf0,
        };
        return 0xf0 | (if (self.mode == 0xd) result >> 4 else result);
    }

    // Mirrors the two shared flag bits into all four banks, keeping each bank's
    // own index in the low two bits.
    fn pageFlags(self: *ClockMapper, flags: u8) void {
        for (0..4) |i| self.pages[16 * i + 13] = (flags & 12) | @as(u8, @intCast(i));
    }

    /// Advances the clock by `cycles` T-cycles at 4194304 Hz, carrying the
    /// remainder over. One unit is a minute (HuC3) or a second (TAMA5); the
    /// TAMA5 clock stops while its run bit (`pages[13]` bit 3) is clear.
    pub fn tick(self: *ClockMapper, cycles: u32) void {
        if (self.tama and self.pages[13] & 8 == 0) return;
        const unit: u32 = if (self.tama) hz else 60 * hz;
        const total = @as(u64, self.cycles) + cycles;
        if (total >= unit) {
            self.cycles = @intCast(total % unit);
            self.advance(total / unit);
        } else self.cycles = @intCast(total);
    }

    // Replays `units` clock units. HuC3 keeps minutes/days as 12-bit triplets;
    // TAMA5 uses decimal digits and walks the calendar month by month, with the
    // leap year taken from `pages[27]`.
    fn advance(self: *ClockMapper, units: u64) void {
        if (units == 0) return;
        if (!self.tama) {
            const minutes = units + triple(self.huc[16..19]);
            putTriple(self.huc[16..19], minutes % 1440);
            putTriple(self.huc[19..22], triple(self.huc[19..22]) + minutes / 1440);
            return;
        }
        if (self.pages[13] & 8 == 0) return;
        const p = &self.pages;
        const seconds = units + decimal(p[0..2]);
        const minutes = seconds / 60 + decimal(p[2..4]);
        const full = p[26] & 1 != 0;
        const hour = if (full) decimal(p[4..6]) else p[4] + (p[5] & 1) * 10 + (p[5] & 2) * 6;
        const hours = minutes / 60 + hour;
        putDecimal(p[0..2], seconds % 60);
        putDecimal(p[2..4], minutes % 60);
        putDecimal(p[4..6], if (full) hours % 24 else hours % 12);
        if (!full and hours % 24 >= 12) p[5] |= 2;
        const days = hours / 24;
        if (days == 0) return;
        p[6] = @intCast((p[6] + days) % 7);

        // Skip whole four-year cycles even for very old battery timestamps.
        var year = decimal(p[11..13]) + days / 1461 * 4;
        var month = std.math.clamp(decimal(p[9..11]), 1, 12);
        var day = @max(1, decimal(p[7..9])) + days % 1461;
        const lengths = [_]u8{ 31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 };
        while (true) {
            const len = lengths[@intCast(month - 1)] + @as(u8, @intFromBool(month == 2 and p[27] & 3 == 0));
            if (day <= len) break;
            day -= len;
            month += 1;
            if (month == 13) {
                year += 1;
                p[27] = (p[27] + 1) & 3;
                month = 1;
            }
        }
        putDecimal(p[7..9], day);
        putDecimal(p[9..11], month);
        putDecimal(p[11..13], year % 100);
    }

    /// Size of a `save` image: 136 bytes (HuC3) or 40 (TAMA5).
    pub fn saveSize(self: *const ClockMapper) usize {
        return if (self.tama) 40 else 136;
    }

    /// Writes `saveSize()` bytes: registers packed two nibbles per byte, then
    /// the Unix second the state corresponds to, so `load` can replay the time
    /// the battery was out. TAMA5 stamps `now`; HuC3 subtracts the seconds it
    /// has already accumulated this minute.
    pub fn save(self: *const ClockMapper, out: []u8, now: i64) void {
        const regs: []const u8 = if (self.tama) &self.pages else &self.huc;
        const n = regs.len / 2;
        for (out[0..n], 0..) |*b, i| b.* = regs[2 * i] | (regs[2 * i + 1] << 4);
        const age: i64 = if (self.tama) 0 else self.cycles / hz;
        std.mem.writeInt(i64, out[n..][0..8], now -| age, .little);
    }

    /// Restores a `save()` image and replays real time since its stamp, clamping
    /// future stamps to zero. False (mapper untouched) unless `data` is exactly
    /// `saveSize()` bytes.
    pub fn load(self: *ClockMapper, data: []const u8, now: i64) bool {
        if (data.len != self.saveSize()) return false;
        const regs: []u8 = if (self.tama) &self.pages else &self.huc;
        const n = regs.len / 2;
        for (data[0..n], 0..) |b, i| {
            regs[2 * i] = b & 15;
            regs[2 * i + 1] = b >> 4;
        }
        const saved = std.mem.readInt(i64, data[n..][0..8], .little);
        const elapsed: u64 = @intCast(@max(0, now -| saved));
        if (self.tama) self.pageFlags(self.pages[13]);
        self.cycles = if (self.tama) 0 else @intCast((elapsed % 60) * hz);
        self.advance(if (self.tama) elapsed else elapsed / 60);
        return true;
    }
};

// Three nibbles as a 12-bit value, low nibble first.
fn triple(p: *const [3]u8) u64 {
    return p[0] + @as(u64, p[1]) * 16 + @as(u64, p[2]) * 256;
}

fn putTriple(p: *[3]u8, value: u64) void {
    p.* = .{ @intCast(value & 15), @intCast((value >> 4) & 15), @intCast((value >> 8) & 15) };
}

// Two nibbles as a two-digit decimal value, low digit first.
fn decimal(p: *const [2]u8) u64 {
    return p[0] + @as(u64, p[1]) * 10;
}

fn putDecimal(p: *[2]u8, value: u64) void {
    p.* = .{ @intCast(value % 10), @intCast(value / 10) };
}

const expect = std.testing.expect;

const Bus = struct {
    mapper: ClockMapper = .{},
    rom: u16 = 1,
    bank: u8 = 0,
    ram: [0x4000]u8 = @splat(0),

    fn select(self: *Bus, v: u8) void {
        self.mapper.control(0, v, &self.rom, &self.bank);
    }

    fn io(self: *Bus, v: ?u8) u8 {
        return self.mapper.access(0xa000, v, &self.ram, &self.rom, self.bank);
    }

    fn send(self: *Bus, v: u8) u8 {
        self.select(0xb);
        _ = self.io(v);
        self.select(0xd);
        _ = self.io(0xfe);
        self.select(0xc);
        return self.io(null);
    }

    fn port(self: *Bus, reg: u8, value: ?u8) u8 {
        _ = self.mapper.access(0xa001, reg, &self.ram, &self.rom, 0);
        return self.io(value);
    }

    fn transfer(self: *Bus, op: u8, slot: u8, data: u8) void {
        _ = self.port(4, data & 15);
        _ = self.port(5, data >> 4);
        _ = self.port(6, (op << 1) | (slot >> 4));
        _ = self.port(7, slot & 15);
    }
};

test "HuC3 ROM and read-only SRAM banks" {
    var b: Bus = .{};
    b.mapper.control(0x2000, 0x85, &b.rom, &b.bank);
    b.mapper.control(0x4000, 1, &b.rom, &b.bank);
    try expect(b.rom == 5);
    b.select(10);
    _ = b.io(0x51);
    b.select(0);
    _ = b.io(0x61);
    try expect(b.io(null) == 0x51 and b.ram[0] == 0);
}

test "HuC3 IR mode reads the receiver line and writes the output bit" {
    var m: ClockMapper = .{};
    var rom: u16 = 0;
    var bank: u8 = 0;
    var scratch: [1]u8 = .{0};
    m.control(0x0000, 0xfe, &rom, &bank); // lower nibble selects IR mode (0xE)
    try std.testing.expectEqual(@as(u8, 0x0e), m.mode);
    try std.testing.expectEqual(@as(u8, 0x80), m.access(0xa123, null, scratch[0..0], &rom, bank));
    m.ir_input = true;
    try std.testing.expectEqual(@as(u8, 0x81), m.access(0xbfff, null, scratch[0..0], &rom, bank));
    _ = m.access(0xa555, 0xff, scratch[0..0], &rom, bank);
    try std.testing.expect(m.ir_output);
    _ = m.access(0xa555, 0xfe, scratch[0..0], &rom, bank);
    try std.testing.expect(!m.ir_output);
}

test "HuC3 speaker nibbles expose the active buzzer tone" {
    var m: ClockMapper = .{};
    try std.testing.expect(m.buzzerTone() == null);
    m.huc[0x27] = 1;
    m.huc[0x26] = 2;
    try std.testing.expectEqual(@as(?u8, 2), m.buzzerTone());
    m.huc[0x26] = 0xfe; // only the low two bits select the tone
    try std.testing.expectEqual(@as(?u8, 2), m.buzzerTone());
    m.huc[0x27] = 0;
    try std.testing.expect(m.buzzerTone() == null);
    var tama: ClockMapper = .{ .tama = true };
    tama.huc[0x27] = 1;
    try std.testing.expect(tama.buzzerTone() == null);
}

test "HuC3 set, latch and wrap after 4096 days" {
    var b: Bus = .{};
    for ([_]u8{ 0x3f, 0x39, 0x35, 0x3f, 0x3f, 0x3f }) |v| _ = b.send(v);
    try expect(b.send(0x61) == 0xe1);
    b.mapper.tick(hz * 59);
    var save: [136]u8 = undefined;
    b.mapper.save(&save, 100);
    try expect(save[8] == 0x9f and save[9] == 0xf5 and save[128] == 41);
    try expect(!b.mapper.load(save[0..135], 101));
    try expect(b.mapper.load(&save, 101));
    _ = b.send(0x40);
    try expect(b.send(0x10) == 0x9f);
    _ = b.send(0x60);
    _ = b.send(0x40);
    for (0..6) |_| try expect(b.send(0x10) == 0x90);
    _ = b.send(0x5f);
    _ = b.send(0x4f);
    _ = b.send(0x3a);
    try expect(b.mapper.index == 0 and b.mapper.huc[255] == 10);
}

test "TAMA5 bank and nibble SRAM interface, TAMA6 independent pages" {
    var b: Bus = .{ .mapper = .{ .tama = true } };
    try expect(b.port(10, null) == 0xf1);
    _ = b.port(0, 2);
    _ = b.port(1, 1);
    try expect(b.rom == 18);
    b.transfer(0, 31, 0xab);
    b.transfer(1, 31, 0);
    try expect(b.port(12, null) == 0xfb and b.port(13, null) == 0xfa);
    for (0..4) |i| b.transfer(4, @intCast(i * 2), @intCast(i * 16 + 4));
    for (0..4) |i| {
        b.transfer(4, @intCast(i * 2 + 1), 4);
        try expect(b.port(12, null) == 0xf0 + i);
    }
    b.transfer(4, 2, 0xff);
    b.transfer(4, 2, 0xfb);
    b.transfer(4, 3, 11);
    try expect(b.port(12, null) == 0xf3);
}

test "TAMA6 leap day, clock stop, battery catch-up and restart" {
    var b: Bus = .{ .mapper = .{ .tama = true } };
    b.transfer(4, 2, 0x1a);
    b.transfer(4, 0, 0x87);
    b.transfer(4, 0, 0x28);
    b.transfer(4, 0, 0x29);
    b.transfer(2, 4, 0x59);
    b.transfer(2, 5, 0x23);
    b.transfer(2, 7, 0);
    try expect(b.port(12, null) == 0xf3 and b.port(13, null) == 0xf2);
    b.mapper.tick(hz * 59);
    var save: [40]u8 = undefined;
    b.mapper.save(&save, 100);
    try expect(save[0] == 0x59 and save[1] == 0x59 and save[2] == 0x23);
    try expect(b.mapper.load(&save, 101));
    const p = &b.mapper.pages;
    try expect(decimal(p[7..9]) == 29 and p[6] == 1 and decimal(p[4..6]) == 0);
    b.transfer(2, 0, 0);
    b.mapper.save(&save, 101);
    try expect(b.mapper.load(&save, 101 + 86400));
    b.mapper.tick(hz);
    try expect(decimal(p[7..9]) == 29 and p[0] == 0);
    b.transfer(2, 1, 0);
    b.mapper.tick(hz);
    try expect(p[0] == 1);
    b.mapper.save(&save, 101);
    try expect(b.mapper.load(&save, 101 + 86400));
    try expect(decimal(p[7..9]) == 1 and p[9] == 3);
}
