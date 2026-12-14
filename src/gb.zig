// SPDX-License-Identifier: MPL-2.0
//! GB/GBC bus and cartridge mappers. The ROM image is borrowed for the lifetime
//! of the value; work RAM, cartridge RAM and I/O state are owned. Timing runs in
//! CPU T-cycles, while video and HDMA run in base-clock dots.
const std = @import("std");
const Self = @This();
const expect = std.testing.expect;
const maps = @import("cartridge/mappers.zig");
const unl = @import("cartridge/unlicensed.zig");
const Mapper = enum { plain, mbc1, mbc2, mbc3, mbc5, huc1, mbc7, camera, mbc1m, mmm01, mbc6, m161, huc3, tama5, unlicensed };

/// Sound state: PSG channels and the 48 kHz sample ring.
audio: @import("audio.zig") = .{},
/// Pixel processing unit state, including the owned 160x144 framebuffer.
video: @import("gb/video.zig") = .{},
/// Borrowed cartridge image; must outlive the bus.
rom: []const u8,
/// Borrowed firmware image, retained so a snapshot restore can remap boot.
firmware: ?[]const u8 = null,
/// Active boot mapping while firmware is still mapped; FF50 clears it.
boot: ?[]const u8 = null,
/// True when the hardware is a CGB, even if a DMG-only cartridge puts it in
/// DMG compatibility mode. CGB-only hardware registers (BGPI/OBPI, PCM and
/// the VRAM bank readback) stay visible; `video.cgb` selects CGB mode.
cgb_hw: bool = false,
/// Cartridge mapper selected from the header, or forced by `initWithMapper`.
mapper: Mapper,
/// Latched mapper bank state for MMM01, MBC6 and M161.
banks: maps.Banks = .{},
/// HuC3 and TAMA5 clock and bank registers.
clock_mapper: @import("cartridge/clock_mapper.zig").ClockMapper = .{},
/// Selected unlicensed mapper state.
unlicensed: unl.Mapper = unl.Mapper.init(.wisdom_tree),
/// Pocket Camera registers and capture state.
camera: @import("cartridge/camera.zig") = .{},
/// MBC7 accelerometer and EEPROM state.
mbc7: @import("cartridge/devices.zig").Mbc7 = .{},
/// Game Boy Printer state used when serial is routed to it.
printer: @import("cartridge/devices.zig").Printer = .{},
/// Rumble motor state, updated by the MBC5 bank register or an unlicensed board.
rumble: bool = false,
/// HuC1 IR transmitter bit written through the cartridge RAM port.
ir_output: bool = false,
/// HuC1 IR receiver bit returned by the cartridge RAM port.
ir_input: bool = false,
/// Selected 16 KiB ROM bank for the 4000-7FFF window.
rom_bank: u16 = 1,
/// Selected cartridge RAM bank; MBC3 uses 8-12 for the RTC registers.
ram_bank: u8 = 0,
/// MBC1 banking mode: 0 keeps the low ROM window fixed and selects RAM bank 0,
/// 1 applies the upper bank bits to both windows.
ram_mode: bool = false,
/// Cartridge RAM enable latch; plain cartridges leave it always enabled.
ram_enabled: bool,
/// Active cartridge RAM size in bytes; zero means the board has no RAM.
ram_size: usize,
/// Cartridge RAM; sized by `ram_size` and initialised to 0xff.
sram: [0x20000]u8 = @splat(0xff),
/// Optional caller-owned flash buffer for MBC6; null when none is attached.
flash: ?*[maps.flash_size]u8 = null,
/// 32 KiB work RAM in eight 4 KiB banks; SVBK selects the bank at D000-DFFF
/// (0 maps bank 1).
wram: [0x8000]u8 = @splat(0),
/// Low address byte indexes I/O, HRAM and IE, so this covers 0xff00-0xffff.
io: [256]u8 = @splat(0),
/// Active-high button mask: A, B, Select, Start in bits 0-3 and Right, Left,
/// Up, Down in bits 4-7.
keys: u8 = 0,
/// 16-bit divider counter; FF04 exposes the high byte and a write resets it.
divider: u16 = 0xabc8,
/// TIMA reload countdown in T-cycles; `reloaded` marks the cycle that copied TMA.
reload: u8 = 0,
/// Remaining T-cycles of the active serial transfer; zero when idle.
serial: u16 = 0,
/// Remaining T-cycles of an active OAM DMA transfer.
dma: u16 = 0,
/// Base address of the active OAM DMA transfer, remapped for the E0-FF alias.
dma_source: u16 = 0,
/// T-cycles before a pending OAM DMA takes over the bus.
dma_delay: u8 = 0,
/// True while HBlank HDMA is armed to copy one 16-byte block per mode 0.
hblank_dma: bool = false,
/// Bytes left in the current HDMA block, from 16 down to 0.
hdma_left: u8 = 0,
/// Toggles each dot so one 16-byte HDMA block takes 32 dots.
hdma_half: bool = false,
/// Blocks still queued for the active HDMA/GDMA transfer (up to 128).
hdma_steps: u8 = 0,
/// True while a block is actively being copied (GDMA or an HDMA block).
hdma_on: bool = false,
/// CGB half-dot remainder carried between ticks at double speed.
half_dot: u1 = 0,
/// Remaining steps of the CGB speed-switch settling period entered through STOP.
switch_wait: u16 = 0,
/// STOP mode; cleared when a selected joypad line falls.
stopped: bool = false,
/// MBC3 RTC registers: seconds, minutes, hours, days low, day high/flags.
rtc: [5]u8 = @splat(0),
/// Latched copy of `rtc`, valid while `latched` is true.
snapshot: [5]u8 = @splat(0),
/// True while `snapshot` holds a value latched by the 0-to-1 latch write.
latched: bool = false,
/// Previous MBC3 latch-register value, used to detect the 0-to-1 edge.
latch_cmd: u8 = 0xff,
/// Base-clock cycles accumulated toward the next RTC second at 4194304 Hz.
rtc_cycles: u32 = 0,

const reloaded = 0xff; // Marks the last T-cycle of a TIMA reload, once TMA has been copied.
// TAC clock select masks: 4096, 262144, 65536 and 16384 Hz.
const timer_masks = [4]u16{ 512, 8, 32, 128 };

// Post-boot HRAM left by the CGB boot ROM.
const cgb_bios_hram = [127]u8{
    0xCE, 0xED, 0x66, 0x66, 0xCC, 0x0D, 0x00, 0x0B, 0x03, 0x73, 0x00, 0x83, 0x00, 0x0C, 0x00, 0x0D,
    0x00, 0x08, 0x11, 0x1F, 0x88, 0x89, 0x00, 0x0E, 0xDC, 0xCC, 0x6E, 0xE6, 0xDD, 0xDD, 0xD9, 0x99,
    0xBB, 0xBB, 0x67, 0x63, 0x6E, 0x0E, 0xEC, 0xCC, 0xDD, 0xDC, 0x99, 0x9F, 0xBB, 0xB9, 0x33, 0x3E,
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x71, 0x02, 0x4D, 0x01, 0xC1, 0xFF, 0x0D, 0x00, 0xD3, 0x05, 0xF9, 0x00, 0x00,
};

/// Switches to an unlicensed mapper and recomputes RAM size from the cartridge header.
pub fn setMapper(self: *Self, kind: unl.Kind) void {
    self.mapper = .unlicensed;
    self.unlicensed = unl.Mapper.init(kind);
    self.ram_size = unl.ramSize(kind, headerRamSize(self.rom[0x149]));
    self.rumble = false;
}

fn headerRamSize(code: u8) usize {
    return switch (code) {
        1 => 0x800,
        2 => 0x2000,
        3 => 0x8000,
        4 => 0x20000,
        5 => 0x10000,
        else => 0,
    };
}

/// True when the cartridge type wires external RAM. Test/homebrew ROMs built on
/// RAM-capable boards sometimes leave the RAM-size header byte at zero
/// (blargg's halt_bug and interrupt_time write their report to A000 that way).
fn typeHasRam(kind: u8) bool {
    return switch (kind) {
        0x02, 0x03, 0x08, 0x09, 0x0a, 0x0b, 0x0c, 0x0d, 0x10, 0x12, 0x13, 0x1a, 0x1b, 0x1d, 0x1e, 0xfe, 0xff => true,
        else => false,
    };
}

/// Creates a bus for `rom` without firmware and borrows the ROM slice.
/// Returns `error.InvalidRom` for images shorter than 0x150 bytes and
/// `error.UnsupportedMapper` when the header names an unknown mapper.
pub fn init(rom: []const u8, cgb: bool) !Self {
    return initWithMapper(rom, cgb, null);
}

/// Creates a bus for `rom`, forcing `override` as the unlicensed mapper when set.
/// Borrows `rom` for the lifetime of the bus and returns the same errors as `init`.
pub fn initWithMapper(rom: []const u8, cgb: bool, override: ?unl.Kind) !Self {
    return initWithModes(rom, cgb, cgb, override);
}

/// Creates a bus for a CGB that may be in DMG compatibility mode. `cgb_hw`
/// enables CGB hardware registers; `cgb_mode` selects CGB mode for the PPU,
/// APU, register writes, speed switch and post-boot register values. A
/// DMG-only cartridge on CGB hardware uses `cgb_hw = true, cgb_mode = false`.
pub fn initWithModes(rom: []const u8, cgb_hw: bool, cgb_mode: bool, override: ?unl.Kind) !Self {
    if (rom.len < 0x150) return error.InvalidRom;
    const cart = maps.header(rom);
    const kind = override orelse if (cart.len == rom.len) unl.detect(rom) else null;
    const mapper: Mapper = if (kind != null) .unlicensed else if (maps.isM161(rom)) .m161 else switch (cart[0x147]) {
        0, 8, 9 => .plain,
        1...3 => if (maps.isMulticart(rom)) .mbc1m else .mbc1,
        0x0b...0x0d => .mmm01,
        0x20 => .mbc6,
        0xfd => .tama5,
        0xfe => .huc3,
        5, 6 => .mbc2,
        0x0f...0x13 => .mbc3,
        0x19...0x1e => .mbc5,
        0x22 => .mbc7,
        0xfc => .camera,
        0xff => .huc1,
        else => return error.UnsupportedMapper,
    };
    var self: Self = .{
        .rom = rom,
        .mapper = mapper,
        .ram_enabled = mapper == .plain,
        .ram_size = headerRamSize(cart[0x149]),
        .cgb_hw = cgb_hw,
    };
    // A RAM-capable board with a zero size byte still has its RAM chip wired;
    // assume the smallest bank so reports/saves written there are kept.
    if (self.ram_size == 0 and typeHasRam(cart[0x147])) self.ram_size = 0x2000;
    self.video.cgb = cgb_mode;
    self.video.cgb_hw = cgb_hw;
    switch (mapper) {
        .camera => self.ram_size = 0x20000,
        .mbc2 => self.ram_size = 512,
        .mbc7 => self.ram_size = 256,
        .mbc6 => self.ram_size = std.math.clamp(self.ram_size, 0x2000, 0x8000),
        .mmm01 => self.rom_bank = @truncate(rom.len / 0x4000 -| 1),
        .m161 => self.ram_size = 0,
        .tama5 => {
            self.ram_size = 32;
            self.clock_mapper.tama = true;
        },
        .unlicensed => self.setMapper(kind.?),
        else => {},
    }
    self.audio.cgb = cgb_mode;
    // The bus clocks the PSG frame sequencer from DIV falling edges.
    self.audio.external_frame = true;
    // Post-boot sound state (DMG and CGB): the boot chime has decayed, but
    // channel 1 remains enabled with NR11=0x80/NR12=0xF3, so NR52 reads 0xF1.
    self.audio.regs[1] = 0x80;
    self.audio.regs[2] = 0xf3;
    self.audio.voices[0].active = true;
    self.io[0x0f] = 1;
    self.io[0x46] = 0xff;
    self.io[0x55] = 0xff;
    self.io[0x70] = 1;
    if (cgb_hw) {
        // CGB state shared by CGB mode and DMG compatibility: JOYP reads 0xFF,
        // the HDMA registers read 0xFF, VRAM bank 0 is mapped and the boot ROM's
        // HRAM image is left behind.
        self.io[0x00] = 0xff;
        self.io[0x4f] = 0;
        self.io[0x50] = 0xff;
        self.io[0x51] = 0xff;
        self.io[0x52] = 0xff;
        self.io[0x53] = 0xff;
        self.io[0x54] = 0xff;
        if (cgb_mode) {
            // CGB mode: the boot ROM leaves DIV at 0x2F and palette indices at
            // 0x80/0x00.
            self.divider = 0x2f00;
            self.io[0x68] = 0x80;
            self.io[0x6a] = 0;
            self.video.index[0] = 0x80;
            self.video.index[1] = 0;
        } else {
            // DMG compatibility: the CGB boot ROM leaves DIV at 0x26 with this
            // phase (mooneye boot_div-cgbABCDE) and its faked 4-entry BG /
            // 8-entry OBJ palette writes leave BGPI=0x88 and OBPI=0x90.
            self.divider = 0x2674;
            self.io[0x68] = 0x88;
            self.io[0x6a] = 0x90;
            self.video.index[0] = 0x88;
            self.video.index[1] = 0x90;
        }
        self.io[0x80..0xff].* = cgb_bios_hram;
    }
    return self;
}

/// Returns the MBC6 external flash size in bytes, or zero for other mappers.
pub fn flashSize(self: *const Self) usize {
    return if (self.mapper == .mbc6) maps.flash_size else 0;
}

/// Serialises the cartridge clock into caller-owned `out`, which must hold
/// `clockSize()` bytes. `now` is Unix seconds and is stored for the next load.
pub fn writeClock(self: *const Self, out: []u8, now: i64) void {
    if (self.mapper == .huc3 or self.mapper == .tama5) return self.clock_mapper.save(out, now);
    @memcpy(out[0..3], "MB1");
    out[3..8].* = self.rtc;
    std.mem.writeInt(u32, out[8..12], self.rtc_cycles, .little);
    std.mem.writeInt(i64, out[12..20], now, .little);
}

/// Restores a clock image written by `writeClock`, advancing the MBC3 RTC by the
/// seconds elapsed between the stored timestamp and `now`. Returns
/// `error.InvalidClock` for a wrong length, signature or cycle count.
pub fn loadClock(self: *Self, data: []const u8, now: i64) !void {
    if (data.len != self.clockSize()) return error.InvalidClock;
    if (self.mapper == .huc3 or self.mapper == .tama5) {
        if (!self.clock_mapper.load(data, now)) return error.InvalidClock;
        return;
    }
    if (data.len != 20) return error.InvalidClock;
    const sub = std.mem.readInt(u32, data[8..12], .little);
    if (!std.mem.eql(u8, data[0..3], "MB1") or sub >= 4194304) return error.InvalidClock;
    self.rtc = data[3..8].*;
    self.rtc_cycles = sub;
    self.latched = false;
    const saved = std.mem.readInt(i64, data[12..20], .little);
    if (self.rtc[4] & 64 != 0 or now <= saved) return;
    const days = @as(u64, self.rtc[3]) | (@as(u64, self.rtc[4] & 1) << 8);
    const elapsed: u64 = @intCast(now -| saved);
    const total = elapsed + ((days * 24 + self.rtc[2]) * 60 + self.rtc[1]) * 60 + self.rtc[0];
    self.rtc[0] = @intCast(total % 60);
    self.rtc[1] = @intCast(total / 60 % 60);
    self.rtc[2] = @intCast(total / 3600 % 24);
    self.rtc[3] = @truncate(total / 86400);
    self.rtc[4] = (self.rtc[4] & 128) | @as(u8, @intCast(total / 86400 / 256 & 1));
    if (total / 86400 >= 512) self.rtc[4] |= 128;
}

/// Returns the byte count `writeClock` needs, or zero when the board has no clock.
pub fn clockSize(self: *const Self) usize {
    if (self.mapper == .huc3 or self.mapper == .tama5) return self.clock_mapper.saveSize();
    return if (self.hasClock()) 20 else 0;
}

/// Returns whether the mapper exposes an RTC (MBC3 timer carts, HuC3 or TAMA5).
pub fn hasClock(self: *const Self) bool {
    return self.mapper == .huc3 or self.mapper == .tama5 or
        (self.mapper == .mbc3 and (self.rom[0x147] == 0x0f or self.rom[0x147] == 0x10));
}

// MBC30 extends the MBC3 bank registers for cartridges above 2 MiB / 32 KiB.
fn extended(self: *const Self) bool {
    return self.rom.len > 0x200000 or self.ram_size > 0x8000;
}

fn select(self: *Self, addr: u16, v: u8) void {
    switch (self.mapper) {
        .m161 => return self.banks.selectM161(v),
        .mmm01 => return self.banks.selectMmm01(addr, v, &self.rom_bank, &self.ram_bank, &self.ram_enabled),
        .mbc6 => return self.banks.selectMbc6(addr, v, &self.ram_enabled),
        .huc3, .tama5 => return self.clock_mapper.control(addr, v, &self.rom_bank, &self.ram_bank),
        .unlicensed => {
            self.unlicensed.write(self.sram[0..self.ram_size], addr, v);
            self.rumble = self.unlicensed.rumble;
            return;
        },
        else => {},
    }
    if (self.mapper == .camera) {
        switch (addr) {
            0...0x1fff => self.ram_enabled = v & 15 == 10,
            0x2000...0x3fff => self.rom_bank = v & 63,
            0x4000...0x5fff => self.ram_bank = v,
            else => {},
        }
        return;
    }
    if (self.mapper == .mbc7) {
        switch (addr) {
            0...0x1fff => self.ram_enabled = v & 15 == 10,
            0x2000...0x3fff => self.rom_bank = v & 127,
            0x4000...0x5fff => self.ram_bank = v & 0x40,
            else => {},
        }
        return;
    }
    if (self.mapper == .plain) return;
    if (self.mapper == .mbc2) {
        if (addr < 0x4000) {
            if (addr & 0x100 == 0) self.ram_enabled = v & 15 == 10 else self.rom_bank = @max(1, v & 15);
        }
        return;
    }
    switch (addr) {
        0...0x1fff => self.ram_enabled = if (self.mapper == .huc1) v != 14 else v & 15 == 10,
        0x2000...0x3fff => self.rom_bank = switch (self.mapper) {
            .mbc1 => @max(1, v & 31),
            .mbc1m => @max(1, v & 31) & 15,
            .mbc3 => @max(1, if (self.extended()) v else v & 127),
            .huc1 => v & 63,
            .mbc5 => if (addr < 0x3000) (self.rom_bank & 0x100) | v else (self.rom_bank & 255) | (@as(u16, v & 1) << 8),
            else => unreachable,
        },
        0x4000...0x5fff => {
            const motor = self.mapper == .mbc5 and self.rom[0x147] >= 0x1c;
            self.rumble = motor and v & 8 != 0;
            self.ram_bank = v & @as(u8, if (self.mapper == .mbc1 or self.mapper == .mbc1m or self.mapper == .huc1) 3 else if (motor) 7 else 15);
        },
        else => if (self.mapper == .mbc1 or self.mapper == .mbc1m) {
            self.ram_mode = v & 1 != 0;
        } else if (self.hasClock()) {
            // A 0-to-1 write latches a snapshot; writing 0 releases it so later
            // reads return the running RTC again.
            if (v == 0) {
                self.latched = false;
            } else if (v == 1 and self.latch_cmd == 0) {
                self.snapshot = self.rtc;
                self.latched = true;
            }
            self.latch_cmd = v;
        },
    }
}

fn cartRam(self: *Self, addr: u16, value: ?u8) u8 {
    if (self.mapper == .huc3 or self.mapper == .tama5)
        return self.clock_mapper.access(addr, value, self.sram[0..self.ram_size], &self.rom_bank, self.ram_bank);
    if (self.mapper == .unlicensed) {
        const ram = self.sram[0..self.ram_size];
        if (value) |v| {
            self.unlicensed.write(ram, addr, v);
            return v;
        }
        return self.unlicensed.read(self.rom, ram, addr);
    }
    if (self.mapper == .camera and self.ram_bank >= 16) {
        if (value) |v| self.camera.write(addr, v, self.sram[0..0x20000]);
        return if (addr & 0x7f == 0) self.camera.registers[0] else 0;
    }
    if (self.mapper == .huc1 and !self.ram_enabled) {
        if (value) |v| self.ir_output = v & 1 != 0;
        return 0xc0 | @as(u8, @intFromBool(self.ir_input));
    }
    if (!self.ram_enabled) return 0xff;
    if (self.mapper == .mbc7) {
        if (self.ram_bank == 0 or addr >= 0xb000) return 0xff;
        if (value) |v| self.mbc7.write(addr, v, self.sram[0..256]);
        return self.mbc7.read(addr);
    }
    if (self.mapper == .mbc6) {
        const ptr = &self.sram[self.banks.ramIndex(addr) % self.ram_size];
        if (value) |v| ptr.* = v;
        return ptr.*;
    }
    const bank: usize = if ((self.mapper == .mbc1 or self.mapper == .mbc1m) and !self.ram_mode) 0 else self.ram_bank;
    if (self.mapper == .mbc3 and bank >= (if (self.extended()) @as(usize, 8) else 4)) {
        if (!self.hasClock() or bank < 8 or bank > 12) return 0xff;
        const i = bank - 8;
        if (value) |v| self.rtc[i] = v & ([_]u8{ 63, 63, 31, 255, 193 })[i];
        return if (self.latched) self.snapshot[i] else self.rtc[i];
    }
    if (self.ram_size == 0) return 0xff;
    const ptr = &self.sram[(bank * 0x2000 + (addr & 0x1fff)) % self.ram_size];
    if (value) |v| ptr.* = if (self.mapper == .mbc2) v | 0xf0 else v;
    return ptr.*;
}

fn workRam(self: *Self, addr: u16) *u8 {
    const bank: usize = if (addr & 0x1000 == 0) 0 else @max(1, self.io[0x70]);
    return &self.wram[bank * 4096 + (addr & 4095)];
}

fn joypad(self: *Self) u8 {
    var result = self.io[0] | 0xcf;
    if (result & 0x20 == 0) result &= ~(self.keys & 15);
    if (result & 0x10 == 0) result &= ~(self.keys >> 4);
    return result;
}

fn updateKeys(self: *Self, keys: u8, lines: u8) void {
    const old = self.joypad();
    self.keys = keys;
    self.io[0] = lines & 0x30;
    if (old & ~self.joypad() & 15 != 0) {
        self.io[15] |= 16;
        self.stopped = false;
    }
}

/// Sets the active-high button mask and raises the joypad interrupt on a new press.
pub fn setKeys(self: *Self, keys: u8) void {
    self.updateKeys(keys, self.io[0]);
}

fn blocked(self: *const Self, addr: u16) bool {
    if (self.dma == 0 or addr >= 0xff00) return false;
    if (addr >= 0xfe00) return true;
    const vram = addr >= 0x8000 and addr < 0xa000;
    const source_vram = self.dma_source >= 0x8000 and self.dma_source < 0xa000;
    if (vram or source_vram) return vram and source_vram;
    return !self.video.cgb or (addr >= 0xc000) == (self.dma_source >= 0xc000);
}

/// Reads `addr` as the CPU sees it, including OAM DMA blocking and boot-ROM mapping.
pub fn read(self: *Self, addr: u16) u8 {
    if (self.blocked(addr)) return 0xff;
    return self.readMapped(addr);
}

fn readMapped(self: *Self, addr: u16) u8 {
    if (self.boot) |image| {
        if (addr < 0x100 or (addr >= 0x200 and addr < image.len)) return image[addr];
        if (addr == 0xff50) return 0xfe;
    }
    if (addr >= 0xc000 and self.mapper == .unlicensed and self.unlicensed.kind == .sachen_mmc2)
        _ = self.unlicensed.read(self.rom, self.sram[0..self.ram_size], addr);
    return switch (addr) {
        0...0x7fff => blk: {
            var bank: usize = if (addr < 0x4000) 0 else self.rom_bank;
            switch (self.mapper) {
                .mbc1, .mbc1m => if (self.ram_mode or addr >= 0x4000) {
                    bank |= @as(usize, self.ram_bank) << @as(u5, if (self.mapper == .mbc1m) 4 else 5);
                },
                .m161 => bank += self.banks.base,
                .mmm01 => if (addr < 0x4000) {
                    bank = if (self.banks.locked) self.banks.base else self.rom.len / 0x4000 -| 2;
                },
                .mbc6 => if (addr >= 0x4000) return self.banks.readMbc6(self.rom, if (self.flash) |flash| flash else &.{}, addr),
                .unlicensed => return self.unlicensed.read(self.rom, self.sram[0..self.ram_size], addr),
                else => {},
            }
            const index = bank * 0x4000 + (addr & 0x3fff);
            break :blk self.rom[if (index < self.rom.len) index else index % self.rom.len];
        },
        0x8000...0x9fff, 0xfe00...0xfe9f, 0xff40...0xff45, 0xff47...0xff4b, 0xff4f, 0xff68...0xff6b => self.video.read(addr),
        0xa000...0xbfff => self.cartRam(addr, null),
        0xc000...0xfdff => self.workRam(addr).*,
        0xff00 => self.joypad(),
        0xff02 => self.io[2] | 0x7e,
        0xff04 => @truncate(self.divider >> 8),
        0xff07 => self.io[7] | 0xf8,
        0xff0f => self.io[15] | 0xe0,
        0xff4d => if (self.video.cgb) self.io[0x4d] | 0x7e else 0xff,
        0xff51...0xff54 => if (self.video.cgb) self.io[addr & 255] else 0xff,
        0xff55 => if (self.video.cgb) self.io[0x55] else 0xff,
        0xff56 => if (self.video.cgb) 0x3e else 0xff,
        0xff6c => if (self.video.cgb) self.io[0x6c] | 0xfe else 0xff,
        0xff70 => if (self.video.cgb) self.io[0x70] | 0xf8 else 0xff,
        0xff72 => if (self.cgb_hw) self.io[0x72] else 0xff,
        0xff73 => if (self.cgb_hw) self.io[0x73] else 0xff,
        0xff75 => if (self.cgb_hw) self.io[0x75] | 0x8f else 0xff,
        0xff76 => if (self.cgb_hw) self.audio.pcm(false) else 0xff,
        0xff77 => if (self.cgb_hw) self.audio.pcm(true) else 0xff,
        0xff10...0xff3f => self.audio.read(addr),
        0xff01, 0xff05, 0xff06, 0xff46, 0xff80...0xffff => self.io[addr & 255],
        else => 0xff,
    };
}

/// Writes `addr` through the CPU bus, applying mapper, boot-ROM and I/O side effects.
pub fn write(self: *Self, addr: u16, v: u8) void {
    if (self.blocked(addr)) return;
    if (addr == 0xff50 and v != 0) self.boot = null;
    if (addr >= 0xc000 and addr < 0xe000 and self.mapper == .unlicensed and self.unlicensed.kind == .sachen_mmc2)
        self.unlicensed.write(self.sram[0..self.ram_size], addr, v);
    const reg = &self.io[addr & 255];
    switch (addr) {
        0...0x7fff => self.select(addr, v),
        0x8000...0x9fff, 0xfe00...0xfe9f, 0xff40...0xff45, 0xff47...0xff4b, 0xff4f, 0xff68...0xff6b => {
            self.video.write(addr, v);
            if (addr == 0xff40 or addr == 0xff41 or addr == 0xff45) self.io[15] |= self.video.tick(0);
        },
        0xa000...0xbfff => _ = self.cartRam(addr, v),
        0xc000...0xfdff => self.workRam(addr).* = v,
        0xff00 => self.updateKeys(self.keys, v),
        0xff02 => {
            reg.* = v;
            // Internal SCLK runs continuously; SC does not reset its phase.
            const period: u16 = if (self.video.cgb and v & 2 != 0) 16 else 512;
            // Align the transfer with the internal clock edge the write cycle ends on.
            const phase = (self.divider +% 4) % period;
            self.serial = if (v & 0x81 == 0x81) 8 * period - phase else 0;
        },
        0xff04, 0xff07 => {
            const old = self.timerHigh();
            const old_div = self.divider;
            if (addr == 0xff04) self.divider = 0 else reg.* = v & 7;
            if (old and !self.timerHigh()) self.increment();
            if (addr == 0xff04) self.audio.divReset(old_div, self.speed());
        },
        0xff05 => {
            if (self.reload == reloaded) return;
            reg.* = v;
            self.reload = 0;
        },
        0xff06 => {
            reg.* = v;
            if (self.reload == reloaded) self.io[5] = v;
        },
        0xff46 => {
            reg.* = v;
            self.dma_delay = 8;
        },
        0xff4d => if (self.video.cgb) {
            reg.* = (reg.* & 0x80) | (v & 1);
        },
        0xff51...0xff54, 0xff6c => if (self.video.cgb) {
            reg.* = v;
        },
        // FF72-FF75 are CGB hardware registers even in DMG compatibility mode:
        // FF72/FF73/FF75 are writable PCM latches and FF74 is write-only storage.
        0xff72...0xff75 => if (self.cgb_hw) {
            reg.* = v;
        },
        0xff55 => if (self.video.cgb) {
            // Writing with bit 7 clear while an HBlank transfer is armed cancels
            // it; the low seven bits reload the remaining block count and bit 7
            // of HDMA5 reads back set.
            if (v & 0x80 == 0 and self.hblank_dma) {
                self.hdma_steps = (v & 0x7f) + 1;
                self.hblank_dma = false;
                self.hdma_on = false;
                self.hdma_left = 0;
                self.syncHdma55();
                return;
            }
            // The source is aligned to 16 bytes; a source inside VRAM is invalid
            // and rejects the write (HDMA5 reads back with bit 7 set).
            const src: u16 = (@as(u16, self.io[0x51]) << 8 | self.io[0x52]) & 0xfff0;
            if (src >= 0x8000 and src < 0xa000) {
                self.io[0x55] = v | 0x80;
                return;
            }
            self.hdma_steps = (v & 0x7f) + 1;
            // Mask the destination to VRAM (0x8000-0x9FF0) and the source low
            // nibble, as the hardware does when a transfer starts.
            self.io[0x52] &= 0xf0;
            self.io[0x53] = (self.io[0x53] & 0x1f) | 0x80;
            self.io[0x54] &= 0xf0;
            self.hdma_half = false;
            self.hdma_left = 0;
            if (v & 0x80 != 0) {
                self.hblank_dma = true;
                self.hdma_on = false;
                // Starting during mode 0 (which also reads as 0 while the LCD is
                // off) transfers the first block immediately; the rest wait for
                // HBlank, so a stopped LCD leaves it mid-transfer.
                if (self.video.mode == 0) self.startHdmaBlock();
            } else {
                self.hblank_dma = false;
                self.startHdmaBlock();
            }
            self.syncHdma55();
        },
        0xff70 => if (self.video.cgb) {
            reg.* = v & 7;
        },
        0xff10...0xff3f => {
            const was_powered = self.audio.powered;
            self.audio.write(addr, v);
            // Powering the APU on while DIV bit 4 (bit 5 at double speed) is
            // set swallows the first frame-sequencer step.
            if (addr == 0xff26 and !was_powered and self.audio.powered and
                self.divider & (@as(u16, 0x1000) << self.speed()) != 0) self.audio.frame_skip = true;
        },
        0xff01, 0xff0f, 0xff80...0xffff => reg.* = v,
        else => {},
    }
}

const Cpu = @import("cpu/sm83.zig");

// Interrupt arbitration is internal. Instruction accesses, including stack
// writes, sample the external bus at the end of their own M-cycle.
const Timed = struct {
    irq_bus: *Self,
    elapsed: u8 = 0,

    /// Spends one four-T-cycle machine cycle on the bus and records it.
    pub fn idle(t: *Timed) void {
        t.irq_bus.tick(4);
        t.elapsed += 4;
    }

    /// Reads through the bus after an idle cycle, landing the access at M-cycle end.
    pub fn read(t: *Timed, addr: u16) u8 {
        t.idle();
        return t.irq_bus.read(addr);
    }

    /// Writes through the bus after an idle cycle; TAC writes instead straddle the
    /// divider edge because the register latches on the final T-cycle.
    pub fn write(t: *Timed, addr: u16, value: u8) void {
        // TAC gates the divider edge on the last T-cycle of the write.
        if (addr == 0xff07) {
            t.irq_bus.tick(3);
            t.irq_bus.write(addr, value);
            t.irq_bus.tick(1);
            t.elapsed += 4;
            return;
        }
        t.idle();
        t.irq_bus.write(addr, value);
    }

    /// Forwards STOP to the bus so it can model the speed switch or halt.
    pub fn stop(t: *Timed) void {
        t.irq_bus.stop();
    }
};

/// Handles STOP: resets the divider, then either starts a CGB speed switch or halts.
pub fn stop(self: *Self) void {
    self.write(0xff04, 0);
    if (self.video.cgb and self.io[0x4d] & 1 != 0) {
        self.io[0x4d] = ~self.io[0x4d] & 0x80;
        self.switch_wait = 2050;
    } else self.stopped = self.joypad() & 15 == 15;
}

fn speed(self: *const Self) u1 {
    return @intCast(self.io[0x4d] >> 7);
}

/// Advances in one batch only when VBlank is the only possible wake event.
/// Returns zero when another source could fire within `budget`, otherwise the
/// base-clock dots skipped; the caller adds them to its own cycle count.
pub fn idleFrame(self: *Self, budget: u64) u8 {
    if (self.stopped or self.switch_wait != 0 or self.serial != 0 or self.io[7] & 4 != 0 or
        self.reload != 0 or self.dma != 0 or self.dma_delay != 0 or self.hdma_left != 0 or
        self.io[0x55] < 128 or self.io[255] & 2 != 0 or self.video.pending != 0 or
        self.io[15] & self.io[255] & 31 != 0) return 0;
    const shift = self.speed();
    const dots: u16 = @intCast(@min(budget, 456 - self.video.dot, @as(u16, 252) >> shift));
    const cycles: u8 = @intCast((dots << shift) & 0xfc);
    if (cycles < 8) return 0;
    self.tick(cycles);
    return cycles >> shift;
}

/// Advances one instruction or wait step and returns base-clock dots, not CPU
/// T-cycles. The bus advances devices as each memory access consumes cycles.
pub fn step(self: *Self, cpu: *Cpu) !u8 {
    const shift = self.speed();
    if (self.stopped) {
        self.tickClock(4);
        return 4;
    }
    if (self.switch_wait != 0) {
        self.switch_wait -= 1;
        const dots = @as(u8, 4) >> (shift ^ 1);
        self.tickBase(dots, self.divider, 0);
        return dots;
    }
    if (self.hdma_left != 0) {
        self.tick(4);
        return @as(u8, 4) >> shift;
    }
    var bus: Timed = .{ .irq_bus = self };
    const cycles = try cpu.step(&bus);
    if (cycles > bus.elapsed) self.tick(cycles - bus.elapsed);
    return cycles >> shift;
}

/// Mirrors the HDMA state into HDMA5 as the hardware reports it: bit 7 is set
/// when idle, bits 0-6 hold blocks remaining minus one. Steps == 0 wraps to
/// 0x7F, which is also the idle readback (0xFF).
fn syncHdma55(self: *Self) void {
    self.io[0x55] = (if (self.hdma_on or self.hblank_dma) @as(u8, 0) else 0x80) |
        ((self.hdma_steps -% 1) & 0x7f);
}

/// Starts copying one 16-byte HDMA block (or the next GDMA block).
fn startHdmaBlock(self: *Self) void {
    if (self.hdma_steps == 0) return;
    self.hdma_on = true;
    self.hdma_left = 16;
    self.hdma_half = false;
}

fn copyByte(self: *Self) void {
    const src = @as(u16, self.io[0x51]) << 8 | self.io[0x52];
    const dst = @as(u16, self.io[0x53]) << 8 | self.io[0x54];
    self.video.vram[self.video.bank][dst & 0x1fff] = self.readMapped(src);
    self.io[0x51] = @truncate((src +% 1) >> 8);
    self.io[0x52] +%= 1;
    self.io[0x53] = @truncate((dst +% 1) >> 8);
    self.io[0x54] +%= 1;
    self.hdma_left -= 1;
    if (self.hdma_left != 0) return;
    self.hdma_steps -= 1;
    if (self.hdma_steps == 0) {
        // Transfer complete: HDMA5 reads 0xFF and HDMA1-4 hold the final addresses.
        self.hdma_on = false;
        self.hblank_dma = false;
        self.io[0x51] = @truncate(src +% 1 >> 8);
        self.io[0x52] = @truncate(src +% 1);
        self.io[0x53] = @truncate((dst +% 1) >> 8);
        self.io[0x54] = @truncate(dst +% 1);
    } else if (self.hblank_dma) {
        // Armed HBlank: stop at the block boundary and wait for the next mode 0.
        self.hdma_on = false;
    } else {
        // GDMA keeps the CPU blocked and starts the next block immediately.
        self.hdma_left = 16;
        self.hdma_half = false;
    }
    self.syncHdma55();
}

fn timerHigh(self: *Self) bool {
    const tac = self.io[7];
    return tac & 4 != 0 and self.divider & timer_masks[tac & 3] != 0;
}

fn increment(self: *Self) void {
    self.io[5] +%= 1;
    if (self.io[5] == 0) self.reload = 4;
}

fn second(self: *Self) void {
    for ([_]u8{ 60, 60, 24 }, 0..) |limit, i| {
        self.rtc[i] += 1;
        if (self.rtc[i] < limit) return;
        self.rtc[i] = 0;
    }
    self.rtc[3] +%= 1;
    if (self.rtc[3] == 0) {
        self.rtc[4] ^= 1;
        if (self.rtc[4] & 1 == 0) self.rtc[4] |= 128;
    }
}

/// Advances the timer, serial, OAM/HBlank DMA and PPU by `cycles` CPU T-cycles.
/// At CGB double speed the internal dot count advances by half as much, with the
/// remainder carried in `half_dot`.
pub fn tick(self: *Self, cycles: u8) void {
    const old_div = self.divider;
    const total = @as(u16, cycles) + self.half_dot;
    const dots: u8 = @intCast(total >> self.speed());
    self.half_dot = @truncate(total & self.speed());
    if (self.serial != 0) {
        self.serial -|= cycles;
        if (self.serial == 0) {
            self.io[1] = if (self.printer.enabled) self.printer.transfer(self.io[1]) else 255;
            self.io[2] &= 0x7f;
            self.io[15] |= 8;
        }
    }
    if (self.io[7] & 4 == 0 and self.reload == 0 and self.dma == 0 and self.dma_delay == 0) {
        self.divider +%= cycles;
    } else {
        const tac = self.io[7];
        const timer_on = tac & 4 != 0;
        const mask = timer_masks[tac & 3];
        for (0..cycles) |_| {
            if (self.reload == reloaded) {
                self.reload = 0;
            } else if (self.reload != 0) {
                self.reload -= 1;
                if (self.reload == 0) {
                    self.reload = reloaded;
                    self.io[5] = self.io[6];
                    self.io[15] |= 4;
                }
            }
            const high = timer_on and self.divider & mask != 0;
            self.divider +%= 1;
            if (high and self.divider & mask == 0) self.increment();
            // The old transfer runs until the new page takes over on M2.
            self.dma -|= 1;
            if (self.dma_delay != 0) {
                self.dma_delay -= 1;
                if (self.dma_delay == 0) {
                    const page = self.io[0x46];
                    self.dma_source = @as(u16, if (page >= 0xe0) page & 0xdf else page) << 8;
                    self.dma = 640;
                }
            }
            if (self.dma != 0 and self.dma % 4 == 0) {
                const i = 160 - self.dma / 4;
                const src = self.dma_source | i;
                self.video.oam[i] = if (src >= 0x8000 and src < 0xa000)
                    self.video.vram[self.video.bank][src & 0x1fff]
                else
                    self.readMapped(src);
            }
        }
    }
    self.tickBase(dots, old_div, cycles);
}

fn tickBase(self: *Self, dots: u8, old_div: u16, advance: u16) void {
    // Split the audio tick around a DIV falling edge so the PSG frame sequencer
    // is clocked at the exact half-dot. Edges occur every 8192 dots (16384 in
    // double speed), so at most one fits in one bus tick.
    const speed_bit = self.speed();
    const period: u16 = @as(u16, 0x2000) << speed_bit;
    const total_units: u32 = @as(u32, dots) * 2;
    if (advance != 0 and (old_div & (period - 1)) + advance >= period) {
        const distance: u32 = @as(u32, period) - @as(u32, old_div & (period - 1));
        const edge_units: u32 = distance * (@as(u32, 2) >> speed_bit);
        if (edge_units <= total_units) {
            self.audio.tickUnitsGb(@intCast(edge_units));
            self.audio.frameEdge();
            self.audio.tickUnitsGb(@intCast(total_units - edge_units));
        } else {
            self.audio.tickUnitsGb(@intCast(total_units));
            self.audio.frameEdge();
        }
    } else self.audio.tickUnitsGb(@intCast(total_units));
    self.tickClock(dots);
    if (self.io[0x55] >= 128) {
        self.io[15] |= self.video.tick(dots);
        return;
    }
    for (0..dots) |_| {
        if (self.hdma_left != 0) {
            self.hdma_half = !self.hdma_half;
            if (!self.hdma_half) self.copyByte();
        }
        const mode = self.video.mode;
        self.io[15] |= self.video.tick(1);
        // An armed HBlank transfer starts a block at each mode 3 -> mode 0 edge.
        if (mode == 3 and self.video.mode == 0 and self.hblank_dma and
            self.hdma_left == 0 and self.hdma_steps != 0) self.startHdmaBlock();
    }
}

fn tickClock(self: *Self, cycles: u8) void {
    if (self.mapper == .huc3 or self.mapper == .tama5) return self.clock_mapper.tick(cycles);
    if (self.hasClock() and self.rtc[4] & 64 == 0) {
        self.rtc_cycles += cycles;
        if (self.rtc_cycles >= 4194304) {
            self.rtc_cycles -= 4194304;
            self.second();
        }
    }
}

test "MBC1M decodes four bank lines after checking all five for zero" {
    const rom = try std.testing.allocator.alloc(u8, 0x100000);
    defer std.testing.allocator.free(rom);
    @memset(rom, 0);
    rom[0x147] = 1;
    for (0..64) |i| rom[i * 0x4000] = @intCast(i);
    for ([_]usize{ 0x40104, 0xc0104 }) |off| @memcpy(rom[off..][0..4], "\xce\xed\x66\x66");
    var bus = try init(rom, false);
    try expect(bus.mapper == .mbc1m);
    bus.write(0x4000, 2);
    bus.write(0x2000, 0x10);
    try expect(bus.read(0) == 0 and bus.read(0x4000) == 32);
    bus.write(0x6000, 1);
    bus.write(0x2000, 0);
    try expect(bus.read(0) == 32 and bus.read(0x4000) == 33);
}

test "MMM01 boots the last pair and locks the game base" {
    var rom: [0x20000]u8 = @splat(0);
    rom[0x147] = 0x0d;
    rom[0x149] = 3;
    for (0..8) |i| rom[i * 0x4000] = @intCast(i);
    var bus = try init(&rom, false);
    try expect(bus.read(0) == 6 and bus.read(0x4000) == 7);
    bus.write(0x2000, 2);
    bus.write(0, 0x40);
    bus.write(0x2000, 3);
    try expect(bus.read(0) == 2 and bus.read(0x4000) == 5);
    bus.write(0, 10);
    bus.write(0x4000, 2);
    bus.write(0xa000, 7);
    try expect(bus.sram[0x4000] == 7);
}

test "MBC6 switches independent ROM, flash and SRAM windows" {
    var rom: [0x10000]u8 = @splat(0);
    rom[0x147] = 0x20;
    rom[0x149] = 3;
    for (0..8) |i| rom[i * 0x2000] = @intCast(i);
    var bus = try init(&rom, false);
    try expect(bus.read(0x4000) == 2 and bus.read(0x6000) == 3);
    bus.write(0x2000, 6);
    bus.write(0x3000, 5);
    bus.write(0x3800, 8);
    try expect(bus.read(0x4000) == 6 and bus.read(0x6000) == 255);
    try expect(bus.ram_size + bus.flashSize() == 0x108000);
    const flash = try std.testing.allocator.create([maps.flash_size]u8);
    defer std.testing.allocator.destroy(flash);
    bus.flash = flash;
    flash[5 * 0x2000] = 77;
    try expect(bus.read(0x6000) == 77);
    bus.write(0x3800, 0);
    try expect(bus.read(0x6000) == 5);
    bus.write(0x400, 7);
    bus.write(0x800, 4);
    bus.write(0, 10);
    bus.write(0xafff, 9);
    bus.write(0xbfff, 3);
    bus.write(0x400, 4);
    bus.write(0x800, 7);
    try expect(bus.read(0xafff) == 3 and bus.read(0xbfff) == 9);
    bus.write(0, 0);
    try expect(bus.read(0xafff) == 255);
}

test "unlicensed override takes precedence over a plain header" {
    var rom: [0x10000]u8 = @splat(0);
    rom[0x8000] = 3;
    rom[0xc000] = 5;
    var bus = try initWithMapper(&rom, false, .wisdom_tree);
    bus.write(1, 0);
    try expect(bus.read(0) == 3 and bus.read(0x4000) == 5);
}

test "clock mapper battery suffixes round trip through the bus" {
    var rom: [0x8000]u8 = @splat(0);
    for ([_]u8{ 0xfd, 0xfe, 0x10 }, [_]usize{ 40, 136, 20 }) |kind, size| {
        rom[0x147] = kind;
        var bus = try init(&rom, false);
        try expect(bus.hasClock() and bus.clockSize() == size);
        var buffer: [136]u8 = undefined;
        bus.tick(4);
        bus.writeClock(buffer[0..size], 1);
        try bus.loadClock(buffer[0..size], 2);
        try std.testing.expectError(error.InvalidClock, bus.loadClock(buffer[0 .. size - 1], 2));
    }
}

test "KEY1 switches only through STOP and splits timer and LCD clocks" {
    var rom: [0x8000]u8 = @splat(0);
    rom[0x100] = 0x10;
    rom[0x103] = 0x10;
    var bus = try init(&rom, true);
    var cpu = Cpu.init(true);
    bus.write(0xff4d, 0x81);
    try expect(bus.read(0xff4d) == 0x7f);
    try expect(try bus.step(&cpu) == 4 and cpu.pc == 0x102);
    try expect(bus.read(0xff4d) == 0xfe and bus.divider == 0);
    for (0..2050) |_| _ = try bus.step(&cpu);
    const dot = bus.video.dot;
    try expect(try bus.step(&cpu) == 2 and bus.divider == 4 and bus.video.dot == dot + 2);
    bus.write(0xff4d, 1);
    try expect(try bus.step(&cpu) == 2 and bus.read(0xff4d) == 0x7e);
}

test "STOP freezes the divider and wakes on selected joypad edge without IE" {
    var rom: [0x8000]u8 = @splat(0);
    rom[0x100] = 0x10;
    var bus = try init(&rom, false);
    var cpu = Cpu.init(false);
    _ = try bus.step(&cpu);
    _ = try bus.step(&cpu);
    try expect(bus.stopped and cpu.pc == 0x102 and bus.divider == 0);
    bus.setKeys(1);
    _ = try bus.step(&cpu);
    try expect(cpu.pc == 0x103);
}

test "GDMA holds CPU for 32 dots at either speed and wraps VRAM" {
    const rom: [0x8000]u8 = @splat(0);
    for (0..2) |shift| {
        var bus = try init(&rom, true);
        var cpu = Cpu.init(true);
        bus.io[0x4d] = @intCast(128 * shift);
        bus.write(0xc010, 42);
        bus.write(0xff51, 0xc0);
        bus.write(0xff52, 0x00);
        bus.write(0xff53, 0xff);
        bus.write(0xff54, 0xff);
        bus.write(0xff55, 1);
        var dots: u16 = 0;
        while (bus.read(0xff55) != 255) dots += try bus.step(&cpu);
        try expect(dots == 64 and bus.video.vram[0][0] == 42 and cpu.pc == 0x100);
    }
}

test "HBlank DMA waits for transfer completion and cancels between blocks" {
    const rom: [0x8000]u8 = @splat(0);
    var bus = try init(&rom, true);
    bus.write(0xc000, 42);
    bus.write(0xff51, 0xc0);
    bus.write(0xff52, 0x00);
    bus.write(0xff53, 0x00);
    bus.write(0xff54, 0x00);
    bus.write(0xff55, 0x81);
    bus.tick(253);
    try expect(bus.hdma_left == 16 and bus.video.vram[0][0] == 0);
    bus.tick(31);
    try expect(bus.hdma_left == 0 and bus.video.vram[0][0] == 42);
    bus.write(0xff55, 0);
    try expect(bus.read(0xff55) == 0x80);
}

test "OAM DMA starts on the LDH write cycle and leaves CGB cartridge bus free" {
    var rom: [0x8000]u8 = @splat(0);
    rom[0x100] = 0xe0;
    rom[0x101] = 0x46;
    var bus = try init(&rom, true);
    var cpu = Cpu.init(true);
    cpu.a = 0xc0;
    bus.write(0xc000, 42);
    try expect(try bus.step(&cpu) == 12);
    bus.tick(4);
    try expect(bus.read(0xc000) == 42);
    bus.tick(4);
    try expect(bus.read(0xc000) == 255 and bus.read(0x100) == 0xe0);
    try expect(bus.video.oam[0] == 42);
    for (0..3) |_| bus.tick(212);
    try expect(bus.read(0xc000) == 255);
    bus.tick(4);
    try expect(bus.read(0xc000) == 42);
}

test "DMA restart keeps the old page on the bus until takeover" {
    const rom: [0x8000]u8 = @splat(0);
    var bus = try init(&rom, false);
    bus.write(0xff40, 0);
    bus.write(0xc001, 23);
    bus.write(0x8000, 42);
    bus.write(0xff46, 0xc0);
    bus.tick(8);
    bus.write(0xff46, 0x80);
    bus.tick(4);
    try expect(bus.video.oam[1] == 23 and bus.read(0xfe01) == 255);
    try expect(bus.read(0xc001) == 255 and bus.read(0x8000) == 42);
    bus.tick(4);
    try expect(bus.video.oam[0] == 42 and bus.read(0xfe00) == 255);
    try expect(bus.read(0xc001) == 23 and bus.read(0x8000) == 255);
}

test "DMG post-boot divider and sound registers" {
    const rom: [0x8000]u8 = @splat(0);
    var bus = try init(&rom, false);
    try expect(bus.read(0xff11) == 0xbf and bus.read(0xff12) == 0xf3 and bus.read(0xff26) == 0xf1);
    bus.tick(55);
    try expect(bus.read(0xff04) == 0xab);
    bus.tick(1);
    try expect(bus.read(0xff04) == 0xac);
}

test "serial completion follows the internal clock phase" {
    const rom: [0x8000]u8 = @splat(0);
    var bus = try init(&rom, true);
    bus.divider = 7;
    bus.write(0xff02, 0x83);
    bus.tick(116);
    try expect(bus.io[15] & 8 == 0 and bus.io[2] & 0x80 != 0);
    bus.tick(1);
    try expect(bus.io[15] & 8 != 0 and bus.io[2] & 0x80 == 0 and bus.io[1] == 0xff);
}

test "TAC enable samples the falling edge in the write cycle" {
    const rom: [0x8000]u8 = @splat(0);
    var bus = try init(&rom, false);
    var timed: Timed = .{ .irq_bus = &bus };
    bus.divider = 12;
    timed.write(0xff07, 5);
    try expect(bus.divider == 16 and bus.io[5] == 1 and timed.elapsed == 4);
}

test "TIMA writes cancel pending reload but only TMA drives the reload cycle" {
    const rom: [0x8000]u8 = @splat(0);
    var bus = try init(&rom, false);
    bus.write(0xff04, 0);
    bus.write(0xff07, 5);
    bus.write(0xff05, 255);
    bus.tick(16);
    bus.write(0xff05, 255);
    bus.tick(4);
    try expect(bus.io[5] == 255 and bus.io[15] & 4 == 0);
    bus.tick(16);
    bus.write(0xff05, 12);
    try expect(bus.io[5] == 0 and bus.io[15] & 4 != 0);
    bus.write(0xff06, 23);
    try expect(bus.io[5] == 23);
    bus.tick(4);
    bus.write(0xff05, 12);
    try expect(bus.io[5] == 12);
}

test "MBC30 selects eight RAM banks and the upper half of ROM" {
    const rom = try std.testing.allocator.alloc(u8, 0x400000);
    defer std.testing.allocator.free(rom);
    @memset(rom, 0);
    rom[0x147] = 0x10;
    rom[0x149] = 5;
    rom[0x200000] = 42;
    var b = try init(rom, true);
    b.write(0x2000, 128);
    try expect(b.read(0x4000) == 42);
    b.write(0, 10);
    b.write(0x4000, 7);
    b.write(0xa000, 0x77);
    b.write(0x4000, 3);
    try expect(b.read(0xa000) == 0xff);
    b.write(0x4000, 7);
    try expect(b.read(0xa000) == 0x77);
}

test "HuC1 IR port and MBC5 motor do not alias cartridge RAM" {
    var rom: [32768]u8 = @splat(0);
    rom[0x147] = 0xff;
    rom[0x149] = 3;
    var b = try init(&rom, false);
    b.write(0, 10);
    b.write(0xa000, 42);
    b.write(0, 14);
    b.write(0xa000, 1);
    try expect(b.ir_output and b.read(0xa000) == 0xc0);
    b.ir_input = true;
    try expect(b.read(0xa000) == 0xc1);
    b.write(0, 0);
    try expect(b.read(0xa000) == 42);
    rom[0x147] = 0x1e;
    b = try init(&rom, true);
    b.write(0x4000, 11);
    try expect(b.rumble and b.ram_bank == 3);
    b.write(0x4000, 3);
    try expect(!b.rumble and b.ram_bank == 3);
}

test "camera capture converts luminance to tile planes without overwriting the album" {
    var rom: [32768]u8 = @splat(0);
    rom[0x147] = 0xfc;
    var b = try init(&rom, false);
    b.camera.image = @splat(@splat(255));
    b.camera.image.?[0][0] = 0;
    b.camera.image.?[0][1] = 80;
    b.camera.image.?[0][2] = 160;
    b.write(0x4000, 0x10);
    b.write(0xa002, 1);
    for (0..48) |i| b.write(0xa006 + @as(u16, @intCast(i)), ([_]u8{ 64, 128, 192 })[i % 3]);
    b.write(0xa000, 3);
    try expect(b.read(0xa000) == 2);
    b.write(0x4000, 0);
    b.write(0, 10);
    try expect(b.read(0xa100) == 0xa0 and b.read(0xa101) == 0xc0);
    try expect(b.read(0xa0ff) == 255 and b.read(0xaf00) == 255);
}

test "timer reload and keypad falling edge" {
    const rom: [0x8000]u8 = @splat(0);
    var bus = try init(&rom, false);
    bus.write(0xff04, 0);
    bus.write(0xff05, 255);
    bus.write(0xff06, 42);
    bus.write(0xff07, 5);
    bus.tick(16);
    try expect(bus.read(0xff05) == 0 and bus.read(0xff0f) & 4 == 0);
    bus.tick(4);
    try expect(bus.read(0xff05) == 42 and bus.read(0xff0f) & 4 != 0);
    bus.write(0xff00, 0x20);
    bus.setKeys(1);
    try expect(bus.read(0xff0f) & 16 == 0);
    bus.write(0xff00, 0x10);
    try expect(bus.read(0xff00) == 0xde and bus.read(0xff0f) & 16 != 0);
}

test "MBC1 bank mapping, RAM gating and CGB echo" {
    var rom: [0x10000]u8 = @splat(0);
    rom[0x147] = 3;
    rom[0x149] = 3;
    rom[0x8000] = 42;
    var bus = try init(&rom, true);
    bus.write(0x2000, 2);
    try expect(bus.read(0x4000) == 42);
    bus.write(0, 10);
    bus.write(0xa000, 7);
    bus.write(0x4000, 1);
    bus.write(0x6000, 1);
    bus.write(0xa000, 8);
    bus.write(0x6000, 0);
    try expect(bus.read(0xa000) == 7);
    bus.write(0, 0);
    try expect(bus.read(0xa000) == 0xff);
    bus.write(0xff70, 3);
    bus.write(0xd000, 12);
    try expect(bus.read(0xf000) == 12);
    bus.write(0xff70, 0);
    try expect(bus.read(0xf000) == 0);
}

test "DMA bypasses CPU video locks" {
    const rom: [0x8000]u8 = @splat(0);
    var bus = try init(&rom, true);
    bus.write(0xc000, 42);
    bus.write(0xff46, 0xc0);
    bus.tick(8);
    try expect(bus.video.oam[0] == 42);
    bus.tick(88);
    bus.write(0xff4f, 1);
    bus.write(0xff51, 0xc0);
    bus.write(0xff52, 0x00);
    bus.write(0xff53, 0x00);
    bus.write(0xff54, 0x00);
    bus.write(0xff55, 0);
    bus.tick(32);
    try expect(bus.video.vram[1][0] == 42 and bus.read(0xff55) == 255);
}

test "CGB post-boot IO, DIV, HRAM and sound state" {
    const rom: [0x8000]u8 = @splat(0);
    var bus = try init(&rom, true);
    try expect(bus.read(0xff04) == 0x2f);
    try expect(bus.read(0xff00) == 0xff and bus.read(0xff02) == 0x7e);
    try expect(bus.read(0xff0f) == 0xe1);
    try expect(bus.read(0xff11) == 0xbf and bus.read(0xff12) == 0xf3 and bus.read(0xff26) == 0xf1);
    try expect(bus.read(0xff51) == 0xff and bus.read(0xff54) == 0xff and bus.read(0xff55) == 0xff);
    try expect(bus.read(0xff68) == 0xc0 and bus.read(0xff6a) == 0x40 and bus.read(0xff70) == 0xf9);
    try expect(bus.read(0xff56) == 0x3e and bus.read(0xff6c) == 0xfe);
    try expect(bus.read(0xff72) == 0 and bus.read(0xff73) == 0 and bus.read(0xff75) == 0x8f);
    try expect(bus.io[0x80] == 0xce and bus.io[0x86] == 0x00 and bus.io[0xfe] == 0x00);
}

test "HDMA address masks, readback, VRAM source rejection and LCD-off block" {
    const rom: [0x8000]u8 = @splat(0);
    var bus = try init(&rom, true);
    for (0..16) |i| bus.write(0xc000 + @as(u16, @intCast(i)), @intCast(i + 1));
    bus.write(0xff51, 0xc0);
    bus.write(0xff52, 0x0f);
    bus.write(0xff53, 0x68);
    bus.write(0xff54, 0x0f);
    try expect(bus.read(0xff51) == 0xc0 and bus.read(0xff52) == 0x0f);
    try expect(bus.read(0xff53) == 0x68 and bus.read(0xff54) == 0x0f);
    // A source inside VRAM is rejected and HDMA5 reads back with bit 7 set.
    bus.write(0xff51, 0x80);
    bus.write(0xff55, 0x00);
    try expect(bus.read(0xff55) == 0x80 and bus.hdma_left == 0 and !bus.hdma_on);
    // Restore the WRAM source and turn the LCD off. HBlank mode started while
    // mode reads 0 transfers exactly one block, then waits for HBlank.
    bus.write(0xff51, 0xc0);
    bus.write(0xff40, 0x11);
    bus.write(0xff55, 0x83);
    try expect(bus.hdma_on and bus.hdma_left == 16);
    bus.tick(32);
    try expect(bus.hdma_left == 0 and !bus.hdma_on and bus.hblank_dma);
    try expect(bus.read(0xff55) == 0x02);
    try expect(bus.read(0xff51) == 0xc0 and bus.read(0xff52) == 0x10);
    try expect(bus.read(0xff53) == 0x88 and bus.read(0xff54) == 0x10);
    for (0..16) |i| try expect(bus.video.vram[0][0x800 + i] == i + 1);
    try expect(bus.video.vram[0][0x810] == 0);
    // Cancelling reloads the block count from the written low bits.
    bus.write(0xff55, 0x00);
    try expect(bus.read(0xff55) == 0x80 and !bus.hblank_dma);
    for (0..3) |_| bus.tick(200);
    try expect(bus.video.vram[0][0x810] == 0);
}

test "MBC3 RTC latch releases on a zero write" {
    var rom: [0x8000]u8 = @splat(0);
    rom[0x147] = 0x10;
    var bus = try init(&rom, false);
    bus.write(0x0000, 0x0a);
    bus.write(0x4000, 8);
    bus.write(0xa000, 5);
    bus.write(0x6000, 0);
    bus.write(0x6000, 1);
    try expect(bus.latched and bus.read(0xa000) == 5);
    bus.rtc_cycles = 4194300;
    bus.tick(4);
    try expect(bus.rtc[0] == 6 and bus.read(0xa000) == 5);
    bus.write(0x6000, 0);
    try expect(!bus.latched and bus.read(0xa000) == 6);
}

test "RAM-capable cartridge type with zero RAM size keeps an 8 KiB bank" {
    var rom: [0x8000]u8 = @splat(0);
    rom[0x147] = 0x02;
    var bus = try init(&rom, false);
    try expect(bus.ram_size == 0x2000);
    bus.write(0x0000, 0x0a);
    bus.write(0xa000, 0x5a);
    try expect(bus.read(0xa000) == 0x5a);
    try expect(typeHasRam(0x0a) and typeHasRam(0x0b) and typeHasRam(0x12) and typeHasRam(0x1e));
    try expect(!typeHasRam(0x00) and !typeHasRam(0x01) and !typeHasRam(0x19));
    rom[0x147] = 0x00;
    bus = try init(&rom, false);
    try expect(bus.ram_size == 0);
}
