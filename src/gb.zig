// SPDX-License-Identifier: MPL-2.0
//! GB/GBC bus and cartridge mappers. `rom` is borrowed for the value's
//! lifetime; work RAM, cart RAM and I/O state are owned. Timing is in CPU
//! T-cycles; video and HDMA in base-clock dots.
const std = @import("std");
const hook = @import("debugger/hook.zig");
const Cpu = @import("cpu/sm83.zig");
const Self = @This();
const Mappers = @import("cartridge/mappers.zig");
const Unlicensed = @import("cartridge/unlicensed.zig");
const Audio = @import("audio.zig");
const Video = @import("gb/video.zig");
const ClockMapper = @import("cartridge/clock_mapper.zig").ClockMapper;
const Camera = @import("cartridge/camera.zig");
const Devices = @import("cartridge/devices.zig");
const Mbc7 = Devices.Mbc7;
const Printer = Devices.Printer;
const Timer = @import("gb/timer.zig").Timer;
const Serial = @import("gb/serial.zig").Serial;
const Dma = @import("gb/dma.zig").Dma;
const RtcModule = @import("gb/rtc.zig");
const Rtc = RtcModule.Rtc;
const IoImage = @import("gb/io.zig");
const header_overrides = @import("gb/overrides.zig");
const color_overrides = @import("gb/color_overrides.zig");
// `mbc5_rumble` is appended last so existing snapshot enum tags stay stable;
// it's only selected via an explicit `mbc` override.
/// Concrete Game Boy hardware revision / family member. The distinction persists
/// in snapshots and survives reset; `sgb`/`sgb2`/`scgb` drive the ICD2 JOYP
/// protocol, while `cgb*`/`agb`/`scgb` expose CGB registers.
pub const HardwareModel = enum {
    dmg,
    dmg0,
    mgb,
    sgb,
    sgb2,
    cgb,
    cgb0,
    cgbe,
    agb,
    scgb,

    /// True for hardware models with CGB registers: cgb, cgb0, cgbe, agb, scgb.
    pub fn hasCgb(self: HardwareModel) bool {
        return switch (self) {
            .cgb, .cgb0, .cgbe, .agb, .scgb => true,
            else => false,
        };
    }

    /// True for Super Game Boy models driving the ICD2 JOYP protocol: sgb, sgb2, scgb.
    pub fn hasSgb(self: HardwareModel) bool {
        return self == .sgb or self == .sgb2 or self == .scgb;
    }

    /// Stable one-byte snapshot tag for this model. Tags are persisted in the
    /// snapshot wire, so existing values must never be reassigned.
    pub fn snapshotTag(self: HardwareModel) u8 {
        return switch (self) {
            .dmg => 0,
            .cgb => 1,
            .sgb => 4,
            .sgb2 => 5,
            .mgb => 6,
            .agb => 7,
            .scgb => 8,
            .dmg0 => 9,
            .cgb0 => 10,
            .cgbe => 11,
        };
    }
};

/// MBC6 flash command state (8-bit software data protection sequence).
pub const FlashState = enum { idle, unlock1, unlock2, program, erase };

const Mapper = enum { plain, mbc1, mbc2, mbc3, mbc5, huc1, mbc7, camera, mbc1m, mmm01, mbc6, m161, huc3, tama5, unlicensed, mbc3_rtc, mbc5_rumble };

/// Game Boy cartridge mapper override, set via `[gb.override.<crc>] mbc = ...`
/// (numeric values per `gbMbcFromValue`). `.none` is a plain ROM bus,
/// `.mbc5_rumble` forces MBC5 + rumble, and unlicensed boards map to
/// `cartridge/unlicensed.zig`.
pub const GbMbc = enum {
    none,
    mbc1,
    mbc2,
    mbc3,
    mbc5,
    mbc6,
    mbc7,
    mmm01,
    huc1,
    huc3,
    camera,
    tama5,
    m161,
    mbc3_rtc,
    mbc5_rumble,
    mbc1m,
    wisdom_tree,
    pkjd,
    nt_old1,
    nt_old2,
    nt_new,
    bbd,
    hitek,
    li_cheng,
    ggb81,
    sachen_mmc1,
    sachen_mmc2,
    sintax,
};

/// Maps a numeric `mbc` override value to `GbMbc`; returns null if out of
/// range (the config parser surfaces `UnsupportedMbc`).
pub fn gbMbcFromValue(value: u32) ?GbMbc {
    return switch (value) {
        0 => .none,
        1 => .mbc1,
        2 => .mbc2,
        3 => .mbc3,
        5 => .mbc5,
        6 => .mbc6,
        7 => .mbc7,
        0x10 => .mmm01,
        0x11 => .huc1,
        0x12 => .huc3,
        0x13 => .camera,
        0x14 => .tama5,
        0x15 => .m161,
        0x103 => .mbc3_rtc,
        0x105 => .mbc5_rumble,
        0x200 => .wisdom_tree,
        0x203 => .pkjd,
        0x210 => .nt_old1,
        0x211 => .nt_old2,
        0x212 => .nt_new,
        0x220 => .bbd,
        0x221 => .hitek,
        0x222 => .li_cheng,
        0x223 => .ggb81,
        0x230 => .sachen_mmc1,
        0x231 => .sachen_mmc2,
        0x240 => .sintax,
        else => null,
    };
}

// Maps an override `mbc` to its unlicensed board family; null for licensed/special boards.
fn unlicensedKindForMbc(mbc: GbMbc) ?Unlicensed.Kind {
    return switch (mbc) {
        .wisdom_tree => .wisdom_tree,
        .pkjd => .pkjd,
        .nt_old1 => .nt_old1,
        .nt_old2 => .nt_old2,
        .nt_new => .nt_new,
        .bbd => .bbd,
        .hitek => .hitek,
        .li_cheng => .li_cheng,
        .ggb81 => .ggb81,
        .sachen_mmc1 => .sachen_mmc1,
        .sachen_mmc2 => .sachen_mmc2,
        .sintax => .sintax,
        else => null,
    };
}

// Inverse of `unlicensedKindForMbc`.
fn mbcForUnlicensedKind(kind: Unlicensed.Kind) GbMbc {
    return switch (kind) {
        .wisdom_tree => .wisdom_tree,
        .pkjd => .pkjd,
        .nt_old1 => .nt_old1,
        .nt_old2 => .nt_old2,
        .nt_new => .nt_new,
        .bbd => .bbd,
        .hitek => .hitek,
        .li_cheng => .li_cheng,
        .ggb81 => .ggb81,
        .sachen_mmc1 => .sachen_mmc1,
        .sachen_mmc2 => .sachen_mmc2,
        .sintax => .sintax,
    };
}

/// Sound state: PSG channels and the 48 kHz sample ring.
audio: Audio = .{},
/// Pixel processing unit state, including the owned 160x144 framebuffer.
video: Video = .{},
/// Borrowed cartridge image; must outlive the bus.
rom: []const u8,
/// Borrowed firmware image, kept so a snapshot restore can remap boot.
firmware: ?[]const u8 = null,
/// Active boot mapping while firmware is still mapped; FF50 clears it.
boot: ?[]const u8 = null,
/// True on CGB hardware even when a DMG-only cart forces compat mode. CGB-only
/// registers (BGPI/OBPI, PCM, VRAM bank readback) stay visible; `video.cgb`
/// selects CGB mode.
cgb_hw: bool = false,
/// Concrete hardware revision/family member (DMG, MGB, SGB, CGB revisions,
/// AGB, SCGB). Serialized as an enum tag and restored by snapshots.
model: HardwareModel = .dmg,
/// CGB boot-ROM KEY0 latch (FF4C, write-only): >= 0x80 keeps CGB mode when
/// FF50 unmaps the boot ROM; below 0x80 switches the machine to DMG mode.
key0: u8 = 0,
/// True for the Super Game Boy 2 variant (SGB ICD2 plus SGB2 boot state).
sgb2: bool = false,
/// Cartridge mapper from the header, or forced by `initWithMapper`.
mapper: Mapper,
/// Latched mapper bank state for MMM01, MBC6 and M161.
banks: Mappers.Banks = .{},
/// HuC3 and TAMA5 clock and bank registers.
clock_mapper: ClockMapper = .{},
/// Selected unlicensed mapper state.
unlicensed: Unlicensed.Mapper = Unlicensed.Mapper.init(.wisdom_tree),
/// Pocket Camera registers and capture state.
camera: Camera = .{},
/// MBC7 accelerometer and EEPROM state.
mbc7: Mbc7 = .{},
/// Game Boy Printer state used when serial routes to it.
printer: Printer = .{},
/// Rumble motor state, from the MBC5 bank register or an unlicensed board.
rumble: bool = false,
/// HuC1 IR transmitter bit written through the cart RAM port.
ir_output: bool = false,
/// HuC1 IR receiver bit returned by the cart RAM port.
ir_input: bool = false,
/// Selected 16 KiB ROM bank for the 4000-7FFF window.
rom_bank: u16 = 1,
/// Selected cart RAM bank; MBC3 uses 8-12 for the RTC registers.
ram_bank: u8 = 0,
/// MBC1 banking mode: 0 keeps the low ROM window fixed and selects RAM bank 0;
/// 1 applies the upper bank bits to both windows.
ram_mode: bool = false,
/// Cart RAM enable latch; plain cartridges leave it always enabled.
ram_enabled: bool,
/// Active cart RAM size in bytes; zero means no RAM.
ram_size: usize,
/// Last data value read from the cartridge bus (ROM or mapped cart RAM), and
/// the CPU PC when it was latched. Unmapped cart reads return this value
/// while the PC is within `cart_bus_decay` bytes, then 0xFF.
cart_bus: u8 = 0xff,
cart_bus_pc: u16 = 0,
cart_bus_decay: u8 = 4,
/// Cart RAM; sized by `ram_size`, initialised to 0xff.
sram: [0x20000]u8 = @splat(0xff),
/// Optional caller-owned flash buffer for MBC6; null when unattached.
flash: ?*[Mappers.flash_size]u8 = null,
/// Host-local SGB S-APU PCM oscillator phase; transient, excluded from snapshots.
sgb_phase: u32 = 0,
/// MBC6 flash programming state machine and target byte offset.
flash_state: FlashState = .idle,
flash_target: usize = 0,
/// 32 KiB work RAM in eight 4 KiB banks; SVBK selects the D000-DFFF bank
/// (0 maps bank 1).
wram: [0x8000]u8 = @splat(0),
/// Low address byte indexes I/O, HRAM and IE, covering 0xff00-0xffff.
io: [256]u8 = @splat(0),
/// Active-high button mask: A, B, Select, Start in bits 0-3, Right, Left, Up,
/// Down in bits 4-7.
keys: u8 = 0,
/// DIV/TIMA/TMA/TAC timer state and register handling.
timer: Timer = .{},
/// Serial (SB/SC) transfer state and timing.
serial: Serial = .{},
/// OAM DMA and CGB HBlank/GDMA state machines.
dma: Dma = .{},
/// CGB half-dot remainder carried between ticks at double speed.
half_dot: u1 = 0,
/// Audio frame edge fell in the unclocked half-dot left over from the previous
/// double-speed tick; it fires at the start of the next dot advance.
audio_edge_pending: bool = false,
/// Remaining steps of the CGB speed-switch settling period entered via STOP.
switch_wait: u16 = 0,
/// STOP mode; cleared when a selected joypad line falls.
stopped: bool = false,
/// MBC3 real-time clock registers, latch state and sub-second cycles.
rtc: Rtc = .{},

/// Switches to an unlicensed mapper and recomputes RAM size from the cartridge header.
pub fn setMapper(self: *Self, kind: Unlicensed.Kind) void {
    self.mapper = .unlicensed;
    self.unlicensed = Unlicensed.Mapper.init(kind);
    self.ram_size = Unlicensed.ramSize(kind, headerRamSize(self.rom[0x149]));
    self.rumble = false;
}

/// The `GbMbc` override reproducing this bus's active mapper on rebuild, so an
/// explicit `mbc` (and unlicensed mapper) override survives `Core.reset`.
/// Null for an auto-detected MBC1 multicart — no override value, must re-detect from header.
pub fn activeMbc(self: *const Self) ?GbMbc {
    return switch (self.mapper) {
        .mbc1m => null,
        .plain => .none,
        .mbc1 => .mbc1,
        .mbc2 => .mbc2,
        .mbc3 => .mbc3,
        .mbc5 => .mbc5,
        .mbc6 => .mbc6,
        .mbc7 => .mbc7,
        .mmm01 => .mmm01,
        .huc1 => .huc1,
        .huc3 => .huc3,
        .camera => .camera,
        .tama5 => .tama5,
        .m161 => .m161,
        .mbc3_rtc => .mbc3_rtc,
        .mbc5_rumble => .mbc5_rumble,
        .unlicensed => mbcForUnlicensedKind(self.unlicensed.kind),
    };
}

fn headerRamSize(code: u8) usize {
    return switch (code) {
        1 => 0x2000,
        2 => 0x2000,
        3 => 0x8000,
        4 => 0x20000,
        5 => 0x10000,
        else => 0,
    };
}

/// True when the cartridge type wires external RAM, even if the RAM-size header
/// byte is zero (some homebrew still accesses A000-AFFF).
pub fn typeHasRam(kind: u8) bool {
    return switch (kind) {
        0x02, 0x03, 0x08, 0x09, 0x0a, 0x0b, 0x0c, 0x0d, 0x10, 0x12, 0x13, 0x1a, 0x1b, 0x1d, 0x1e, 0xfe, 0xff => true,
        else => false,
    };
}

/// Creates a bus for `rom` without firmware (borrows the slice). Errors:
/// `InvalidRom` if < 0x150 bytes. Unknown header mapper types fall back to
/// MBC5 (matching mGBA's default case) instead of failing the load.
pub fn init(rom: []const u8, cgb: bool) !Self {
    return initWithMapper(rom, cgb, null);
}

/// Creates a bus for `rom`, forcing `override` as the unlicensed mapper when
/// set. Borrows `rom` for the bus's lifetime; same errors as `init`.
pub fn initWithMapper(rom: []const u8, cgb: bool, override: ?Unlicensed.Kind) !Self {
    return initWithModes(rom, cgb, cgb, false, false, override);
}

/// Creates a bus for a CGB that may run in DMG compat mode. `cgb_hw` enables
/// CGB hardware registers; `cgb_mode` selects CGB mode for PPU/APU/register
/// writes/speed switch/post-boot values. A DMG-only cart on CGB passes
/// `cgb_hw = true, cgb_mode = false`. `sgb`/`sgb2` enable the SGB(2) ICD2 on JOYP.
pub fn initWithModes(rom: []const u8, cgb_hw: bool, cgb_mode: bool, sgb: bool, sgb2: bool, override: ?Unlicensed.Kind) !Self {
    var bus: Self = undefined;
    try bus.initWithModesInto(rom, cgb_hw, cgb_mode, sgb, sgb2, override);
    return bus;
}

/// Initializes a caller-owned GB bus in place; see `initWithModes`.
pub noinline fn initWithModesInto(self: *Self, rom: []const u8, cgb_hw: bool, cgb_mode: bool, sgb: bool, sgb2: bool, override: ?Unlicensed.Kind) !void {
    return self.initWithModesIntoMbc(rom, cgb_hw, cgb_mode, sgb, sgb2, override, null);
}

/// `initWithModes` plus an optional config `mbc` override. Precedence:
/// unlicensed `override` (CLI `--mapper`) > `mbc` > header/board detection.
/// Forcing a mapper reuses the detection path's init switch (RAM sizes, clock).
pub fn initWithModesMbc(rom: []const u8, cgb_hw: bool, cgb_mode: bool, sgb: bool, sgb2: bool, override: ?Unlicensed.Kind, mbc: ?GbMbc) !Self {
    var bus: Self = undefined;
    try bus.initWithModesIntoMbc(rom, cgb_hw, cgb_mode, sgb, sgb2, override, mbc);
    return bus;
}

/// Initializes from a concrete hardware model plus the effective CGB mode.
pub fn initWithHardwareIntoMbc(self: *Self, rom: []const u8, hardware: HardwareModel, cgb_mode: bool, override: ?Unlicensed.Kind, mbc: ?GbMbc) !void {
    try self.initWithModesIntoMbc(rom, hardware.hasCgb(), cgb_mode, hardware.hasSgb(), hardware == .sgb2, override, mbc);
    self.model = hardware;
}

/// Initializes a caller-owned GB bus in place; see `initWithModesMbc`.
pub noinline fn initWithModesIntoMbc(self: *Self, rom: []const u8, cgb_hw: bool, cgb_mode: bool, sgb: bool, sgb2: bool, override: ?Unlicensed.Kind, mbc: ?GbMbc) !void {
    if (rom.len < 0x150) return error.InvalidRom;
    const cart = Mappers.header(rom);
    var kind: ?Unlicensed.Kind = null;
    var mapper: Mapper = undefined;
    if (override) |explicit| {
        // Explicit unlicensed mapper wins over a config `mbc` value.
        kind = explicit;
        mapper = .unlicensed;
    } else if (mbc) |forced_mbc| {
        if (unlicensedKindForMbc(forced_mbc)) |forced_kind| {
            kind = forced_kind;
            mapper = .unlicensed;
        } else mapper = switch (forced_mbc) {
            .none => .plain,
            .mbc1 => .mbc1,
            .mbc2 => .mbc2,
            .mbc3 => .mbc3,
            .mbc5 => .mbc5,
            .mbc6 => .mbc6,
            .mbc7 => .mbc7,
            .mmm01 => .mmm01,
            .huc1 => .huc1,
            .huc3 => .huc3,
            .camera => .camera,
            .tama5 => .tama5,
            .m161 => .m161,
            .mbc3_rtc => .mbc3_rtc,
            .mbc5_rumble => .mbc5_rumble,
            .mbc1m => .mbc1m,
            else => unreachable,
        };
    } else {
        const forced: ?header_overrides.Forced = header_overrides.find(rom[0x100..0x150]);
        kind = blk: {
            if (forced) |forced_mapper| switch (forced_mapper) {
                .unlicensed => |forced_kind| break :blk forced_kind,
                else => break :blk null,
            };
            if (cart.len == rom.len) break :blk Unlicensed.detect(rom);
            break :blk null;
        };
        mapper = if (kind != null) .unlicensed else if (forced) |forced_mapper| switch (forced_mapper) {
            .m161 => .m161,
            .mbc3_rtc => .mbc3_rtc,
            .unlicensed => unreachable,
        } else if (Mappers.isM161(rom)) .m161 else switch (cart[0x147]) {
            0, 8, 9 => .plain,
            1...3 => if (Mappers.isMulticart(rom)) .mbc1m else .mbc1,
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
            // Unknown mapper types fall back to MBC5 like mGBA's default case
            // so bootleg/hack carts still boot.
            else => .mbc5,
        };
    }
    self.* = .{
        .rom = rom,
        .mapper = mapper,
        .ram_enabled = mapper == .plain,
        .ram_size = headerRamSize(cart[0x149]),
        .cgb_hw = cgb_hw,
        .sgb2 = sgb2,
        .model = if (sgb) (if (sgb2) .sgb2 else .sgb) else if (cgb_hw) .cgb else .dmg,
    };
    // RAM-capable board with a zero size byte still has RAM wired; assume the
    // smallest bank so reports/saves are kept.
    if (self.ram_size == 0 and typeHasRam(cart[0x147])) self.ram_size = 0x2000;
    self.video.cgb = cgb_mode;
    self.video.cgb_hw = cgb_hw;
    if (sgb) self.video.sgb.init();
    if (!cgb_mode) {
        const table = if (sgb) &color_overrides.sgb else &color_overrides.gbc;
        if (color_overrides.find(table, rom[0x100..0x150])) |colors| {
            self.video.dmg_palette = colors;
            if (sgb) {
                // SGB renders through its own palette RAM; seed BG palette 0 from
                // the title preference colors before any PAL_* command can replace it.
                @memcpy(self.video.sgb.palette[0..4], colors[0..4]);
            }
        }
    }
    switch (mapper) {
        // Pocket Camera exposes cart RAM sized by the header, with an 8 KiB
        // minimum when the header RAM byte is zero.
        .camera => if (self.ram_size == 0) {
            self.ram_size = 0x2000;
        },
        // MBC2 always has 256 bytes, stored as two 4-bit cells per byte.
        .mbc2 => self.ram_size = 0x100,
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
    // PSG frame sequencer is clocked from DIV falling edges.
    self.audio.external_frame = true;
    // Post-boot sound: chime decayed, ch1 stays enabled (NR11=0x80/NR12=0xF3) → NR52=0xF1.
    self.audio.regs[1] = 0x80;
    self.audio.regs[2] = 0xf3;
    // SGB boot leaves NR52=0xF0 (no channels); DMG/CGB keep ch1 on → NR52=0xF1.
    if (!sgb) self.audio.voices[0].active = true;
    IoImage.initPostBoot(self, cgb_hw, cgb_mode);
    if (sgb) {
        // SGB post-boot JOYP/DIV: the first read after 33 NOPs sees 0xD9.
        self.io[0] = 0x30;
        self.timer.divider = if (sgb2) 0xd84c else 0xd85c;
    }
}

test "MBC6 flash programs a byte and erases a 4 KiB sector" {
    var rom: [0x8000]u8 = @splat(0xff);
    rom[0x147] = 0x20;
    var flash: [Mappers.flash_size]u8 = @splat(0xff);
    var gb = try Self.initWithModesMbc(&rom, false, false, false, false, null, .mbc6);
    gb.flash = &flash;
    gb.write(0x2800, 0x08); // select external flash on half 0
    gb.write(0x4aaa, 0xaa);
    gb.write(0x4555, 0x55);
    gb.write(0x4aaa, 0xa0);
    gb.write(0x4000, 0xfe);
    try std.testing.expectEqual(@as(u8, 0xfe), flash[0x4000]);
    gb.write(0x4aaa, 0xaa);
    gb.write(0x4555, 0x55);
    gb.write(0x4aaa, 0x30);
    try std.testing.expectEqual(@as(u8, 0xff), flash[0x4000]);
    try std.testing.expectEqual(@as(u8, 0xff), flash[0x4fff]);
}

/// Returns the MBC6 external flash size in bytes, or zero for other mappers.
pub fn flashSize(self: *const Self) usize {
    return if (self.mapper == .mbc6) Mappers.flash_size else 0;
}

/// Serialise the cart clock into caller-owned `out` (`clockSize()` bytes).
/// `now` (Unix seconds) is stored for next load. MBC3 writes a 48-byte
/// trailer; HuC3/TAMA5 keep their 40/136-byte packed images.
pub fn writeClock(self: *Self, out: []u8, now: i64) void {
    if (self.mapper == .huc3 or self.mapper == .tama5) return self.clock_mapper.save(out, now);
    self.rtc.save(out, now);
}

/// Restore a `writeClock` image, advancing the RTC by seconds since the
/// stored timestamp. Only the 48-byte MBC3 trailer is accepted; HuC3/TAMA5
/// keep exact sizes. Errors `InvalidClock` on bad length/register.
pub fn loadClock(self: *Self, data: []const u8, now: i64) !void {
    if (self.mapper == .huc3 or self.mapper == .tama5) {
        if (data.len != self.clock_mapper.saveSize() or !self.clock_mapper.load(data, now)) return error.InvalidClock;
        return;
    }
    if (!self.hasClock()) return error.InvalidClock;
    try self.rtc.load(data, now);
}

/// Returns the byte count `writeClock` needs: 48 for MBC3 timer boards, the
/// packed image size for HuC3/TAMA5, or zero when the board has no clock.
pub fn clockSize(self: *const Self) usize {
    if (self.mapper == .huc3 or self.mapper == .tama5) return self.clock_mapper.saveSize();
    if (!self.hasClock()) return 0;
    return RtcModule.trailer_size;
}

/// Returns whether the mapper exposes an RTC (MBC3 timer carts, HuC3 or TAMA5).
pub fn hasClock(self: *const Self) bool {
    return switch (self.mapper) {
        .huc3, .tama5, .mbc3_rtc => true,
        .mbc3 => self.hasMbc3Rtc(),
        else => false,
    };
}

/// Returns whether the cart exposes the MBC3 RTC register/latch interface.
pub fn hasMbc3Rtc(self: *const Self) bool {
    return switch (self.mapper) {
        .mbc3_rtc => true,
        .mbc3 => self.rom[0x147] == 0x0f or self.rom[0x147] == 0x10,
        else => false,
    };
}

// MBC30 extends the MBC3 bank registers for cartridges above 2 MiB / 32 KiB.
fn extended(self: *const Self) bool {
    return self.rom.len > 0x200000 or self.ram_size > 0x8000;
}

fn flashWrite(self: *Self, addr: u16, v: u8) void {
    const flash = self.flash orelse return;
    const half: usize = (addr >> 13) & 1;
    const off: usize = addr & 0x1fff;
    const index = (@as(usize, self.banks.rom[half]) * 0x2000 + off) % flash.len;
    switch (self.flash_state) {
        .idle => if (off == 0x0aaa and v == 0xaa) {
            self.flash_state = .unlock1;
        } else if (off == 0x0aaa and v == 0xf0) {
            self.flash_state = .idle;
        },
        .unlock1 => {
            self.flash_state = if (off == 0x0555 and v == 0x55) .unlock2 else .idle;
        },
        .unlock2 => {
            self.flash_target = index;
            if (v == 0x30) {
                const start = index & ~@as(usize, 0xfff);
                @memset(flash[start..][0..0x1000], 0xff);
                self.flash_state = .idle;
            } else self.flash_state = switch (v) {
                0xa0 => .program,
                0x80 => .erase,
                else => .idle,
            };
        },
        .program => {
            flash[index] &= v; // programming targets the data write address
            self.flash_state = .idle;
        },
        .erase => {
            if (v == 0x30) {
                const start = self.flash_target & ~@as(usize, 0xfff);
                @memset(flash[start..][0..0x1000], 0xff);
            } else if (v == 0x10) @memset(flash, 0xff);
            self.flash_state = .idle;
        },
    }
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
        // MBC7 uses two exact latches: 0x0a at 0x0000-0x1fff sets bit 0 (any
        // other value clears both access bits); only 0x40 at 0x4000-0x5fff
        // sets bit 1 (any other value clears it).
        switch (addr) {
            0...0x1fff => {
                if (v == 0x0a) {
                    self.ram_enabled = true;
                } else {
                    self.ram_enabled = false;
                    self.ram_bank = 0;
                }
            },
            0x2000...0x3fff => self.rom_bank = v & 127,
            0x4000...0x5fff => self.ram_bank = if (v == 0x40) 0x40 else 0,
            else => {},
        }
        return;
    }
    if (self.mapper == .plain) return;
    if (self.mapper == .mbc2) {
        if (addr < 0x4000) {
            if (addr & 0x100 == 0) self.updateRamEnable(v & 0x0f) else self.rom_bank = @max(1, v & 15);
        }
        return;
    }
    switch (addr) {
        0...0x1fff => switch (self.mapper) {
            // MBC1/MBC2/MBC5 decode the low nibble: 0xA enables, anything else
            // disables (it is not a sticky latch). MBC3 follows the same rule.
            .mbc1, .mbc1m, .mbc5, .mbc5_rumble => self.updateRamEnable(v & 0x0f),
            .mbc3, .mbc3_rtc => self.ram_enabled = v & 15 == 10,
            .huc1 => self.ram_enabled = v != 14,
            else => unreachable,
        },
        0x2000...0x3fff => self.rom_bank = switch (self.mapper) {
            .mbc1 => @max(1, v & 31),
            .mbc1m => @max(1, v & 31) & 15,
            .mbc3, .mbc3_rtc => @max(1, if (self.extended()) v else v & 127),
            .huc1 => v & 63,
            .mbc5, .mbc5_rumble => if (addr < 0x3000) (self.rom_bank & 0x100) | v else (self.rom_bank & 255) | (@as(u16, v & 1) << 8),
            else => unreachable,
        },
        0x4000...0x5fff => {
            // Rumble lives on MBC5 board types 0x1c-0x1e; a forced .mbc5 on
            // another header must not treat bit 3 of the RAM-bank write as motor.
            const motor = self.mapper == .mbc5_rumble or
                (self.mapper == .mbc5 and self.rom[0x147] >= 0x1c and self.rom[0x147] <= 0x1e);
            self.rumble = motor and v & 8 != 0;
            self.ram_bank = v & @as(u8, if (self.mapper == .mbc1 or self.mapper == .mbc1m or self.mapper == .huc1) 3 else if (motor) 7 else 15);
        },
        else => if (self.mapper == .mbc1 or self.mapper == .mbc1m) {
            self.ram_mode = v & 1 != 0;
        } else if (self.hasClock()) {
            self.rtc.latchWrite(v);
        },
    }
}

/// MBC1/2/5 RAM-enable decode: enabled exactly when the low nibble is 0xA;
/// any other value disables. Callers pass the low nibble for every one of
/// these mappers (MBC5 is not a whole-byte compare).
fn updateRamEnable(self: *Self, value: u8) void {
    self.ram_enabled = (value & 0x0f) == 0x0a;
}

fn cartRam(self: *Self, addr: u16, value: ?u8, pc: ?u16) u8 {
    if (self.mapper == .huc3 or self.mapper == .tama5) {
        const v = self.clock_mapper.access(addr, value, self.sram[0..self.ram_size], &self.rom_bank, self.ram_bank);
        return if (value == null) self.finishCartRead(v, pc) else v;
    }
    if (self.mapper == .unlicensed) {
        const ram = self.sram[0..self.ram_size];
        if (value) |v| {
            self.unlicensed.write(ram, addr, v);
            return v;
        }
        return self.finishCartRead(self.unlicensed.read(self.rom, ram, addr), pc);
    }
    if (self.mapper == .camera and self.ram_bank >= 16) {
        if (value) |v| self.camera.write(addr, v, self.sram[0..0x20000]);
        const v: u8 = if (addr & 0x7f == 0) self.camera.registers[0] else 0;
        return if (value == null) self.finishCartRead(v, pc) else v;
    }
    if (self.mapper == .huc1 and !self.ram_enabled) {
        if (value) |v| self.ir_output = v & 1 != 0;
        const v: u8 = 0xc0 | @as(u8, @intFromBool(self.ir_input));
        return if (value == null) self.finishCartRead(v, pc) else v;
    }
    if (self.mapper == .mbc7) {
        // MBC7 decodes A000-BFFF via addr & 0xF0 (B000 mirrors A000);
        // without both access latches, reads give 0xFF and writes drop.
        if (!self.ram_enabled or self.ram_bank != 0x40) {
            return if (value != null) 0 else self.finishCartRead(0xff, pc);
        }
        if (value) |v| self.mbc7.write(addr, v, self.sram[0..256]);
        return if (value != null) 0 else self.finishCartRead(self.mbc7.read(addr), pc);
    }
    // Game Boy Camera RAM reads are always enabled; the 0x0A latch only gates
    // writes (registers with bank >= 16 are handled above and also read freely).
    if (!self.ram_enabled and !(self.mapper == .camera and value == null)) return if (value != null) 0xff else self.openBusRam(pc);
    if (self.mapper == .mbc2) {
        // MBC2: 512 4-bit cells in 256 bytes; addresses mirror every 512B, and
        // reads return the nibble low with 0xF0 set.
        const offset = addr & 0x1ff;
        const cell = &self.sram[offset >> 1];
        const shift: u3 = @intCast((offset & 1) * 4);
        if (value) |v| {
            cell.* = (cell.* & ~(@as(u8, 0x0f) << shift)) | ((v & 0x0f) << shift);
            return v;
        }
        return self.finishCartRead((cell.* >> shift) | 0xf0, pc);
    }
    if (self.mapper == .mbc6) {
        const ptr = &self.sram[self.banks.ramIndex(addr) % self.ram_size];
        if (value) |v| {
            ptr.* = v;
            return v;
        }
        return self.finishCartRead(ptr.*, pc);
    }
    const bank: usize = if ((self.mapper == .mbc1 or self.mapper == .mbc1m) and !self.ram_mode) 0 else self.ram_bank;
    if ((self.mapper == .mbc3 or self.mapper == .mbc3_rtc) and bank >= (if (self.extended()) @as(usize, 8) else 4)) {
        if (!self.hasClock() or bank < 8 or bank > 12) return if (value != null) 0xff else self.openBusRam(pc);
        const i = bank - 8;
        if (value) |v| self.rtc.writeReg(i, v);
        return if (value != null) 0 else self.finishCartRead(self.rtc.readReg(i), pc);
    }
    if (self.ram_size == 0) return if (value != null) 0xff else self.openBusRam(pc);
    const ptr = &self.sram[(bank * 0x2000 + (addr & 0x1fff)) % self.ram_size];
    if (value) |v| {
        ptr.* = v;
        return v;
    }
    return self.finishCartRead(ptr.*, pc);
}

fn workRam(self: *Self, addr: u16) *u8 {
    const bank: usize = if (addr & 0x1000 == 0) 0 else @max(1, self.io[0x70]);
    return &self.wram[bank * 4096 + (addr & 4095)];
}

fn joypad(self: *Self) u8 {
    if (self.video.sgb.enabled) {
        // SGB JOYP: both lines high returns the controller id ($xF..$xC)
        // instead of buttons; only controller 1 has host button data.
        const joyp = self.io[0] & 0x30;
        var keys: u8 = if (self.video.sgb.current_controller != 0) 0 else self.keys;
        switch (joyp) {
            0x30 => keys = self.video.sgb.current_controller,
            0x20 => keys >>= 4,
            0x10 => {},
            else => keys |= keys >> 4,
        }
        return (0xcf | joyp) ^ (keys & 0xf);
    }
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

/// Sets the active-high button mask; raises the joypad interrupt on a new press.
pub fn setKeys(self: *Self, keys: u8) void {
    self.updateKeys(keys, self.io[0]);
}

/// Reads the bus without CPU PC context (debugger/tests): no open-bus latch
/// read or written.
pub fn read(self: *Self, addr: u16) u8 {
    return self.readAt(addr, null);
}

/// Reads the bus as the CPU sees it at `pc`: OAM DMA blocking, boot ROM mapping
/// and cartridge open-bus decay.
pub fn readAt(self: *Self, addr: u16, pc: ?u16) u8 {
    if (self.dma.remaining != 0 and self.dma.blocked(self, addr, false)) {
        @branchHint(.unlikely);
        return 0xff;
    }
    return self.readMappedAt(addr, pc);
}

/// Reads the mapped byte at `addr` without OAM-DMA blocking or PC-tagged cart
/// open-bus latching (the debugger/search path); boot-ROM mapping and the
/// mapper/PPU maps still apply. Returns 0xFF for unmapped addresses.
pub fn readMapped(self: *Self, addr: u16) u8 {
    return self.readMappedAt(addr, null);
}

fn finishCartRead(self: *Self, value: u8, pc: ?u16) u8 {
    if (pc) |p| {
        self.cart_bus = value;
        self.cart_bus_pc = p;
    }
    return value;
}

fn openBusRam(self: *Self, pc: ?u16) u8 {
    const p = pc orelse return 0xff;
    if (p -% self.cart_bus_pc >= self.cart_bus_decay) self.cart_bus = 0xff;
    self.cart_bus_pc = p;
    return self.cart_bus;
}

fn readMappedAt(self: *Self, addr: u16, pc: ?u16) u8 {
    if (self.boot) |image| {
        @branchHint(.unlikely);
        if (addr < 0x100 or (addr >= 0x200 and addr < image.len)) return image[addr];
        if (addr == 0xff50) return 0xfe;
    }
    // Fast path for the fixed low ROM window: every mapper except those that
    // remap the low bank (MBC1 mode 1, M161, MMM01) or use their own low-window
    // semantics (unlicensed) maps 0000-3FFF straight onto the image. This is the
    // common opcode/operand fetch path, so skip the address-range switch and
    // the cart-bus clear check below.
    if (addr < 0x4000 and self.rom.len >= 0x4000) {
        @branchHint(.likely);
        const low_fixed = switch (self.mapper) {
            .mbc1, .mbc1m => !self.ram_mode,
            .m161, .mmm01, .unlicensed => false,
            else => true,
        };
        if (low_fixed) return self.finishCartRead(self.rom[addr], pc);
    }
    // Switchable high ROM window: plain bank mapping with the indexed byte in
    // the image (no extra bank bits or board remapping). Wrapped/invalid banks
    // still take the full path below.
    if (addr >= 0x4000 and addr < 0x8000 and self.rom.len > 0x4000) {
        const plain = switch (self.mapper) {
            .mbc1, .mbc1m, .m161, .mmm01, .mbc6, .unlicensed => false,
            else => true,
        };
        if (plain) {
            const index = @as(usize, self.rom_bank) * 0x4000 + (addr & 0x3fff);
            if (index < self.rom.len) return self.finishCartRead(self.rom[index], pc);
        }
    }
    // Work/echo RAM and HRAM are plain reads apart from clearing the cartridge
    // open-bus latch and the unlicensed MMC2 bank switch; keep them off the big
    // address switch.
    if (self.mapper != .unlicensed or self.unlicensed.kind != .sachen_mmc2) {
        if (addr >= 0xc000 and addr < 0xfe00) {
            @branchHint(.likely);
            if (pc != null) self.cart_bus = 0xff;
            const bank: usize = if (addr & 0x1000 == 0) 0 else @max(1, self.io[0x70]);
            return self.wram[bank * 4096 + (addr & 4095)];
        }
        if (addr >= 0xff80) {
            if (pc != null) self.cart_bus = 0xff;
            return self.io[addr & 255];
        }
    }
    // Reading outside the cart address space moves the active bus region off
    // the cart, dropping the latched cart bus value.
    if (pc != null and ((addr >= 0x8000 and addr < 0xa000) or addr >= 0xc000)) self.cart_bus = 0xff;
    if (self.mapper == .unlicensed and addr >= 0xc000 and self.unlicensed.kind == .sachen_mmc2)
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
                .mbc6 => if (addr >= 0x4000) return self.finishCartRead(self.banks.readMbc6(self.rom, if (self.flash) |flash| flash else &.{}, addr), pc),
                .unlicensed => return self.finishCartRead(self.unlicensed.read(self.rom, self.sram[0..self.ram_size], addr), pc),
                else => {},
            }
            // A ROM smaller than one 16 KiB bank cannot fill the high window;
            // keep 4000-7FFF unmapped instead of wrapping bank 1 onto bank 0.
            if (self.rom.len <= 0x4000 and addr >= 0x4000) break :blk self.finishCartRead(0xff, pc);
            // Invalid banks wrap modulo the next power-of-two ROM span, like the
            // cartridge bank switch; bytes beyond a non-power-of-two image are 0xFF.
            const span: usize = if (self.rom.len <= 0x4000)
                0x4000
            else
                @as(usize, 1) << @as(std.math.Log2Int(usize), @intCast(std.math.log2_int_ceil(usize, self.rom.len)));
            const index = (bank * 0x4000 + (addr & 0x3fff)) & (span - 1);
            break :blk self.finishCartRead(if (index < self.rom.len) self.rom[index] else 0xff, pc);
        },
        0x8000...0x9fff, 0xfe00...0xfe9f, 0xff40...0xff45, 0xff47...0xff4b, 0xff4f, 0xff68...0xff6b => self.video.read(addr),
        0xa000...0xbfff => self.cartRam(addr, null, pc),
        0xc000...0xfdff => self.workRam(addr).*,
        0xff00 => self.joypad(),
        0xff02 => self.io[2] | IoImage.sc_mask,
        0xff04 => @truncate(self.timer.divider >> 8),
        0xff07 => self.io[7] | IoImage.tac_mask,
        0xff0f => self.io[15] | IoImage.if_mask,
        0xff4d => if (self.video.cgb) self.io[0x4d] | IoImage.key1_mask else 0xff,
        0xff51...0xff54 => if (self.video.cgb) self.io[addr & 255] else 0xff,
        0xff55 => if (self.video.cgb) self.io[0x55] else 0xff,
        0xff56 => if (self.video.cgb) 0x3e else 0xff,
        0xff6c => if (self.video.cgb) self.io[0x6c] | IoImage.opri_mask else 0xff,
        0xff70 => if (self.video.cgb) self.io[0x70] | IoImage.svbk_mask else 0xff,
        0xff72 => if (self.cgb_hw) self.io[0x72] else 0xff,
        0xff73 => if (self.cgb_hw) self.io[0x73] else 0xff,
        0xff75 => if (self.cgb_hw) self.io[0x75] | IoImage.unk75_mask else 0xff,
        0xff76 => if (self.cgb_hw) self.audio.pcm(false) else 0xff,
        0xff77 => if (self.cgb_hw) self.audio.pcm(true) else 0xff,
        0xff10...0xff3f => self.audio.read(addr),
        0xff01, 0xff05, 0xff06, 0xff46, 0xff80...0xffff => self.io[addr & 255],
        else => 0xff,
    };
}

/// Drop a CGB-capable machine to DMG mode after the boot ROM unmaps without
/// requesting CGB mode: convert BG palette 0 and OBJ palettes 0/1 to the DMG
/// shade set, clear CGB mode/hardware flags, and drop any double-speed state.
fn disableCgbMode(self: *Self) void {
    self.video.disableCgb();
    self.cgb_hw = false;
    self.audio.cgb = false;
    self.io[0x4d] &= 0x7e;
    self.half_dot = 0;
    self.switch_wait = 0;
}

/// Writes to `addr` through the CPU bus, applying mapper, boot ROM and I/O
/// side effects.
pub fn write(self: *Self, addr: u16, v: u8) void {
    if (self.dma.remaining != 0 and self.dma.blocked(self, addr, true)) {
        @branchHint(.unlikely);
        return;
    }
    if (addr == 0xff50) {
        // First write unmaps the boot ROM and latches FF50; later writes
        // ignored. FF50 is write-only (reads stay 0xFE/0xFF), so a zero stored
        // in io[0x50] marks the latch as written; it no longer looks unwritten
        // when the first value is 0xFF. Without a CGB request in KEY0, drops to DMG.
        if (self.io[0x50] == 0xff) {
            self.boot = null;
            if (self.cgb_hw and self.key0 < 0x80) self.disableCgbMode();
            self.io[0x50] = 0;
        }
        return;
    }
    if (self.mapper == .unlicensed and addr >= 0xc000 and addr < 0xe000 and self.unlicensed.kind == .sachen_mmc2)
        self.unlicensed.write(self.sram[0..self.ram_size], addr, v);
    // Work/echo RAM and HRAM writes have no side effects once the MMC2 write
    // (excluded above for its range) and FF50 are handled.
    if (self.mapper != .unlicensed or self.unlicensed.kind != .sachen_mmc2) {
        if (addr >= 0xc000 and addr < 0xfe00) {
            @branchHint(.likely);
            const bank: usize = if (addr & 0x1000 == 0) 0 else @max(1, self.io[0x70]);
            self.wram[bank * 4096 + (addr & 4095)] = v;
            return;
        }
        if (addr >= 0xff80) {
            self.io[addr & 255] = v;
            return;
        }
    }
    const reg = &self.io[addr & 255];
    switch (addr) {
        0...0x7fff => {
            if (self.mapper == .mbc6 and addr >= 0x4000 and self.banks.flash[(addr >> 13) & 1]) self.flashWrite(addr, v) else self.select(addr, v);
        },
        // SCY/SCX are plain storage latches read by the PPU on fetch; writing
        // them never touches STAT or VRAM, so skip the PPU write dispatcher.
        0xff42 => self.video.scy = v,
        0xff43 => self.video.scx = v,
        0x8000...0x9fff, 0xfe00...0xfe9f, 0xff40, 0xff41, 0xff44, 0xff45, 0xff47...0xff4b, 0xff4f, 0xff68...0xff6b => {
            self.video.write(addr, v);
            if (addr == 0xff40 or addr == 0xff41 or addr == 0xff45) self.io[15] |= self.video.tick(0);
        },
        0xa000...0xbfff => _ = self.cartRam(addr, v, null),
        0xc000...0xfdff => self.workRam(addr).* = v,
        0xff00 => {
            self.updateKeys(self.keys, v);
            // P14/P15 double as the SGB ICD2 packet lines.
            if (self.video.sgb.enabled) self.video.sgb.joypWrite((v >> 4) & 3);
        },
        0xff02 => self.serial.write(self, v),
        0xff04...0xff07 => self.timer.write(self, addr, v),
        0xff46 => self.dma.writeOam(self, v),
        0xff4c => if (self.cgb_hw) {
            self.key0 = v;
        },
        0xff4d => if (self.video.cgb) {
            reg.* = (reg.* & 0x80) | (v & 1);
        },
        0xff51...0xff54, 0xff6c => if (self.video.cgb) {
            reg.* = v;
        },
        // FF72-FF75 are CGB hardware regs even in DMG compat: FF72/73/75 are
        // writable PCM latches, FF74 write-only storage.
        0xff72...0xff75 => if (self.cgb_hw) {
            reg.* = v;
        },
        0xff55 => if (self.video.cgb) self.dma.writeHdma5(self, v),
        0xff70 => if (self.video.cgb) {
            reg.* = v & 7;
        },
        0xff10...0xff3f => {
            const was_powered = self.audio.powered;
            self.audio.write(addr, v);
            // Powering the APU on with DIV bit 4 (bit 5 in double speed) set
            // swallows the first frame-sequencer step.
            if (addr == 0xff26 and !was_powered and self.audio.powered and
                self.timer.divider & (@as(u16, 0x1000) << self.speed()) != 0)
            {
                // First DIV event is skipped; the divider keeps its offset
                // parity, recorded for length/sweep edge checks.
                self.audio.frame_skip = true;
                self.audio.frame_cycles |= 1;
            }
        },
        0xff01, 0xff0f, 0xff80...0xffff => reg.* = v,
        else => {},
    }
}

// IRQ arbitration is internal. Instruction accesses, including stack writes,
// sample the external bus at the end of their own M-cycle.
/// Timed bus view handed to the CPU for one instruction. Every access spends
/// one 4-T-cycle machine cycle on the underlying bus before sampling it and
/// reports the access to the debugger hook; `elapsed` counts the T-cycles this
/// instruction has already consumed, and `pc` supplies the live CPU PC for
/// cart open-bus latching (null for direct/test accesses).
pub const Timed = struct {
    irq_bus: *Self,
    elapsed: u8 = 0,
    /// Live CPU PC for cart open-bus latching; null for direct/test uses.
    pc: ?*const u16 = null,
    /// Debugger access hook resolved once for this instruction (the debugger
    /// arms it for the whole `Core.step`), so each access tests a cached null
    /// instead of the global armed count and slot bus/callback.
    armed: ?hook.Armed = null,
    /// T-cycles of plain-memory accesses/idle cycles not yet ticked. Plain
    /// ROM/WRAM/HRAM accesses have no side effects and nothing in the machine
    /// observes their memory while the clocks are behind, so they accumulate
    /// here and `flush` advances the devices once per instruction (or before
    /// the first access that can observe time or trigger DMA).
    pending: u8 = 0,

    /// True when plain accesses may be tick-deferred for this instruction.
    inline fn canDefer(t: *const Timed) bool {
        const self = t.irq_bus;
        return t.armed == null and self.dma.remaining == 0 and self.dma.delay == 0 and
            self.io[0x55] >= 128;
    }

    /// Advances the devices by any deferred plain-access cycles.
    pub inline fn flush(t: *Timed) void {
        const p = t.pending;
        if (p != 0) {
            t.pending = 0;
            t.irq_bus.tick(p);
        }
    }

    /// Spends one 4-T-cycle machine cycle on the bus and records it.
    pub inline fn idle(t: *Timed) void {
        if (t.canDefer()) {
            t.pending += 4;
            t.elapsed += 4;
            return;
        }
        t.flush();
        t.irq_bus.tick(4);
        t.elapsed += 4;
    }

    /// Reads through the bus after an idle cycle, landing the access at M-cycle end.
    pub fn read(t: *Timed, addr: u16) u8 {
        const self = t.irq_bus;
        const pc = if (t.pc) |p| p.* else null;
        if (t.canDefer() and self.boot == null and
            (self.mapper != .unlicensed or self.unlicensed.kind != .sachen_mmc2))
        {
            if (addr < 0x4000 and self.rom.len >= 0x4000) {
                const low_fixed = switch (self.mapper) {
                    .mbc1, .mbc1m => !self.ram_mode,
                    .m161, .mmm01, .unlicensed => false,
                    else => true,
                };
                if (low_fixed) {
                    const value = self.finishCartRead(self.rom[addr], pc);
                    t.pending += 4;
                    t.elapsed += 4;
                    return value;
                }
            } else if (addr >= 0x4000 and addr < 0x8000 and self.rom.len > 0x4000) {
                const plain = switch (self.mapper) {
                    .mbc1, .mbc1m, .m161, .mmm01, .mbc6, .unlicensed => false,
                    else => true,
                };
                if (plain) {
                    const index = @as(usize, self.rom_bank) * 0x4000 + (addr & 0x3fff);
                    if (index < self.rom.len) {
                        const value = self.finishCartRead(self.rom[index], pc);
                        t.pending += 4;
                        t.elapsed += 4;
                        return value;
                    }
                }
            } else if (addr >= 0xc000 and addr < 0xfe00) {
                if (pc != null) self.cart_bus = 0xff;
                const bank: usize = if (addr & 0x1000 == 0) 0 else @max(1, self.io[0x70]);
                const value = self.wram[bank * 4096 + (addr & 4095)];
                t.pending += 4;
                t.elapsed += 4;
                return value;
            } else if (addr >= 0xff80) {
                if (pc != null) self.cart_bus = 0xff;
                const value = self.io[addr & 255];
                t.pending += 4;
                t.elapsed += 4;
                return value;
            }
        }
        t.flush();
        self.tick(4);
        t.elapsed += 4;
        const value = if (self.dma.remaining == 0) self.readMappedAt(addr, pc) else self.readAt(addr, pc);
        // Instruction fetches also go through this path on GB (unlike the GBA
        // timed view); the debugger filters fetches by comparing this address
        // with the CPU's live PC, so keep reporting every access here.
        if (t.armed) |a| a.note(addr, 1, false, value);
        return value;
    }

    /// Writes through the bus after an idle cycle; TAC writes straddle the divider
    /// edge instead, since the register latches on the final T-cycle.
    pub fn write(t: *Timed, addr: u16, value: u8) void {
        const self = t.irq_bus;
        if (t.canDefer() and
            (self.mapper != .unlicensed or self.unlicensed.kind != .sachen_mmc2))
        {
            if (addr >= 0xc000 and addr < 0xfe00) {
                const bank: usize = if (addr & 0x1000 == 0) 0 else @max(1, self.io[0x70]);
                self.wram[bank * 4096 + (addr & 4095)] = value;
                t.pending += 4;
                t.elapsed += 4;
                return;
            }
            if (addr >= 0xff80) {
                self.io[addr & 255] = value;
                t.pending += 4;
                t.elapsed += 4;
                return;
            }
        }
        // TAC gates the divider edge on the write's last T-cycle.
        if (addr == 0xff07) {
            t.flush();
            self.tick(3);
            self.write(addr, value);
            self.tick(1);
            if (t.armed) |a| a.note(addr, 1, true, value);
            t.elapsed += 4;
            return;
        }
        t.flush();
        self.tick(4);
        t.elapsed += 4;
        self.write(addr, value);
        if (t.armed) |a| a.note(addr, 1, true, value);
    }

    /// Forwards STOP to the bus so it can model the speed switch or halt.
    pub fn stop(t: *Timed) void {
        t.flush();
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

/// Returns the CGB double-speed flag from KEY1 bit 7 (0 normal, 1 double);
/// other models keep the bit clear, so they always report normal speed.
pub fn speed(self: *const Self) u1 {
    return @intCast(self.io[0x4d] >> 7);
}

/// Live interrupt request mask (IF & IE bits 0-4) for the CPU, read straight
/// from the I/O image without bus side effects. The I/O mirrors hold the same
/// raw bits `read(0xff0f)`/`read(0xffff)` return once masked to five bits.
pub inline fn pendingIrq(self: *const Self) u8 {
    return self.io[15] & self.io[255] & 31;
}

/// Batch-advances a halted CPU up to the next possible wake event.
/// Returns 0 when a wake source could already be pending, when the wait must
/// be stepped precisely, or when the next event is too close to batch; else
/// the skipped base-clock dots (caller adds them to its cycle count).
///
/// The span always stops at (and includes) the next point a PPU event can
/// raise an interrupt: mode/line transitions, the CGB early OAM event, a LYC
/// coincidence or the earliest dot mode 3 can finish. Timer, serial, DMA and
/// HDMA activity stays on the exact per-step path. The tick body itself is
/// cycle-exact for arbitrary spans, so batching does not change device state.
pub fn idleFrame(self: *Self, budget: u64) u8 {
    if (self.stopped or self.switch_wait != 0 or self.serial.remaining != 0 or self.io[7] & 4 != 0 or
        self.timer.reload != 0 or self.dma.remaining != 0 or self.dma.delay != 0 or self.dma.left != 0 or
        self.io[0x55] < 128 or self.video.pending != 0 or
        self.io[15] & self.io[255] & 31 != 0) return 0;
    const shift = self.speed();
    const max_dots: u16 = @intCast(@min(budget, @as(u16, 252) >> shift));
    const v = &self.video;
    var safe: u16 = max_dots;
    if (v.lcdc & 0x80 != 0) {
        // Dots we may advance without stepping past a possible IRQ edge; the
        // event dot itself is included because `tick` raises it exactly there.
        const event_dots: u16 = switch (v.mode) {
            0 => blk: {
                var d: u16 = 456 - v.dot;
                if (v.dot < 4) d = @min(d, 4 - v.dot);
                if (v.cgb_hw and v.line == 143 and v.dot < 452) d = @min(d, 452 - v.dot);
                break :blk d;
            },
            1 => blk: {
                var d: u16 = 456 - v.dot;
                if (v.line == 153 and v.dot < 4) d = @min(d, 4 - v.dot);
                break :blk d;
            },
            2 => blk: {
                var d: u16 = 80 - v.dot;
                if (v.dot < 4) d = @min(d, 4 - v.dot);
                break :blk d;
            },
            // Mode 3 can emit at most one pixel per dot, so it cannot finish
            // (and raise the first possible HBlank/STAT/VBlank edge) sooner.
            else => 160 - @min(v.x, 160),
        };
        safe = @min(safe, event_dots);
    }
    if (safe == 0) return 0;
    // One tick call takes whole 4-T-cycle machine cycles; do not cross the
    // event or the next CPU wait step would see a different alignment.
    const cycles: u16 = (safe << shift) & 0xfc;
    if (cycles < 8) return 0;
    self.tick(@intCast(cycles));
    return @intCast(cycles >> shift);
}

/// Advances one instruction or wait step, returning base-clock dots (not CPU
/// T-cycles). Devices advance as each memory access consumes cycles.
pub fn step(self: *Self, cpu: *Cpu) !u8 {
    cpu.cgb_mode = self.video.cgb;
    const shift = self.speed();
    if (self.stopped) {
        self.tickClock(4);
        return 4;
    }
    if (self.switch_wait != 0) {
        self.switch_wait -= 1;
        // `stop` already toggled KEY1 bit 7, so `shift` is the new speed and
        // `shift ^ 1` is the pre-switch speed. Each of the 2050 wait steps
        // consumes one old-speed M-cycle (4 dots normal, 2 dots double), so
        // the wait lasts 8200 T-cycles in both directions.
        const dots = @as(u8, 4) >> (shift ^ 1);
        self.tickBase(dots, self.timer.divider, 0, shift, false);
        return dots;
    }
    if (self.dma.left != 0) {
        self.tick(4);
        return @as(u8, 4) >> shift;
    }
    var bus: Timed = .{ .irq_bus = self, .pc = &cpu.pc, .armed = hook.capture(self) };
    const cycles = try cpu.step(&bus);
    // Plain-memory accesses defer their device ticks to here so the whole
    // instruction advances the machine once instead of once per M-cycle.
    var rem: u8 = 0;
    if (cycles > bus.elapsed) rem = cycles - bus.elapsed;
    const total = bus.pending + rem;
    bus.pending = 0;
    // A halted wait step (CPU returns 4 without touching the bus) must still
    // advance the PPU but must not run HBlank HDMA blocks: HDMA cannot transfer
    // while the CPU is halted and resumes when it wakes.
    if (total != 0) {
        if (!self.tickSimple(total, cpu.halted)) self.tickCycles(total, cpu.halted);
    }
    return cycles >> shift;
}

/// Runs instructions until `budget` base-clock dots have elapsed, folding a
/// halted VBlank wait through `idleFrame`. The machine frame loop calls this
/// instead of its generic per-instruction wrapper; the host step-hook path
/// still steps one instruction at a time so the hook observes each one.
pub fn runUntil(self: *Self, cpu: *Cpu, cycles: *u64, budget: u64) !void {
    const start = cycles.*;
    while (cycles.* -% start < budget) {
        if (cpu.halted) {
            const dots = self.idleFrame(budget - (cycles.* -% start));
            if (dots != 0) {
                cycles.* +%= dots;
                continue;
            }
        }
        const elapsed = try self.step(cpu);
        std.debug.assert(elapsed != 0);
        cycles.* +%= elapsed;
    }
}

/// Advances timer, serial, DMA and PPU by `cycles` T-cycles. At CGB double
/// speed dots advance half as fast; remainder is kept in `half_dot`.
pub inline fn tick(self: *Self, cycles: u8) void {
    if (!self.tickSimple(cycles, false)) self.tickCycles(cycles, false);
}

/// Compact fast path for the common bus tick: serial idle, timer span without
/// a selected-clock falling edge, no pending reload or OAM DMA, no DIV/APU edge
/// in the span, no HDMA block in flight or starting, no RTC mapper and an
/// ordinary PPU span. Keeps the hot 4-dot steps in a small function instead of
/// paying the full tickCycles frame; anything else falls back to tickCycles
/// unchanged. Returns true when the whole span was consumed.
inline fn tickSimple(self: *Self, cycles: u8, hdma_halted: bool) bool {
    if (cycles == 0 or self.serial.role == .master) return false;
    const speed_bit = self.speed();
    const period: u16 = @as(u16, 0x2000) << speed_bit;
    const old_div = self.timer.divider;
    const edge: u16 = old_div & (period - 1);
    const next: u16 = edge + cycles;
    if (next >= period or (edge ^ next) & (period >> 1) != 0) return false;
    if (self.audio_edge_pending) return false;
    if (self.timer.reload != 0 or self.dma.remaining != 0 or self.dma.delay != 0 or
        !self.timer.noEdgeSpan(&self.io, cycles)) return false;
    const total = @as(u16, cycles) + self.half_dot;
    const dots: u8 = @intCast(total >> speed_bit);
    if (dots == 0) return false;
    const v = &self.video;
    // An armed HBlank transfer stays on the general path only when a block is
    // in flight or a mode 3 -> 0 edge can start one inside this span.
    if (!hdma_halted and self.io[0x55] < 128 and !self.dma.idleSpan(v, dots)) return false;
    switch (self.mapper) {
        .mbc3, .mbc3_rtc, .huc3, .tama5 => return false,
        else => {},
    }
    if (v.lcdc & 0x80 == 0) return false;
    const end_dot: u16 = v.dot + @as(u16, dots);
    const mode = v.mode;
    if (mode <= 1) {
        if (v.dot < 4 or end_dot >= 456 or (v.cgb_hw and v.line == 143 and end_dot >= 452)) return false;
        self.timer.divider = old_div +% cycles;
        self.half_dot = @truncate(total & speed_bit);
        self.updateSgbPcm(dots);
        self.audio.tickUnitsGb(@intCast(@as(u32, dots) * 2));
        v.dot = end_dot;
        if (v.pending != 0) {
            self.io[15] |= v.pending;
            v.pending = 0;
        }
        return true;
    }
    if (mode == 3) {
        self.timer.divider = old_div +% cycles;
        self.half_dot = @truncate(total & speed_bit);
        self.updateSgbPcm(dots);
        self.audio.tickUnitsGb(@intCast(@as(u32, dots) * 2));
        if (v.sgb.enabled) {
            self.io[15] |= v.tick(dots);
        } else self.io[15] |= v.tickMode3(dots);
        return true;
    }
    if (mode == 2) {
        if (v.startup or v.dot < 4 or end_dot >= 80) return false;
        self.timer.divider = old_div +% cycles;
        self.half_dot = @truncate(total & speed_bit);
        self.updateSgbPcm(dots);
        self.audio.tickUnitsGb(@intCast(@as(u32, dots) * 2));
        if (v.tickMode2(dots)) |irq| {
            if (irq != 0) self.io[15] |= irq;
        }
        return true;
    }
    return false;
}

/// `tick` with a halt-state flag for the HBlank HDMA quirk (CPU halted => HDMA
/// blocks are frozen while the PPU, timer, serial and audio keep advancing).
noinline fn tickCycles(self: *Self, cycles: u8, hdma_halted: bool) void {
    // Split the advance at the next DIV falling edge. Otherwise the timer ran
    // the whole instruction before the audio/PPU edge callback, so a reload on
    // that edge was seen out of order. Each segment is <= one instruction with
    // at most one edge (shortest DIV period is 8192 T-cycles).
    const speed_bit = self.speed();
    const period: u16 = @as(u16, 0x2000) << speed_bit;
    const old_div = self.timer.divider;
    // Fast path: the whole span ends at or before the next DIV falling edge,
    // the next serial event and (by construction) the next audio edge, so the
    // loop below would run exactly once with part == cycles. Short instruction
    // ticks almost always land here.
    if ((old_div & (period - 1)) + cycles <= period and self.serial.nextEvent() >= cycles) {
        @branchHint(.likely);
        const total = @as(u16, cycles) + self.half_dot;
        const dots: u8 = @intCast(total >> speed_bit);
        self.half_dot = @truncate(total & speed_bit);
        // An idle serial port's tick is a no-op; skip the call for the common case.
        if (self.serial.role == .master) self.serial.tick(self, cycles);
        self.timer.tick(self, cycles);
        self.tickBase(dots, old_div, cycles, speed_bit, hdma_halted);
        return;
    }
    var remaining: u8 = cycles;
    var segment_old_div = old_div;
    while (remaining != 0) {
        const to_edge: u16 = period - (self.timer.divider & (period - 1));
        // Also end a segment when an active serial transfer completes, so its
        // IF bit is raised between segments, not after a full instruction.
        const to_serial: u16 = self.serial.nextEvent();
        const part: u8 = @intCast(@min(@as(u16, remaining), @min(to_edge, to_serial)));
        const total = @as(u16, part) + self.half_dot;
        const dots: u8 = @intCast(total >> speed_bit);
        self.half_dot = @truncate(total & speed_bit);
        if (self.serial.role == .master) self.serial.tick(self, part);
        self.timer.tick(self, part);
        self.tickBase(dots, segment_old_div, part, speed_bit, hdma_halted);
        segment_old_div = self.timer.divider;
        remaining -= part;
    }
}

/// SGB S-APU sample injection; only SGB models produce a non-zero mix.
inline fn updateSgbPcm(self: *Self, dots: u8) void {
    if (self.video.sgb.enabled) {
        self.sgb_phase +%= @as(u32, dots) * 1024;
        const snd = &self.video.sgb.sound;
        // `pcmSample` is a no-op while muted or before the first fade step;
        // skip the call (and its S-APU voice work) in the common silent case.
        if (!snd.mute and snd.fade != 0) {
            self.audio.sgb_mix = @as(i32, snd.pcmSample(self.sgb_phase)) >> 1;
        } else self.audio.sgb_mix = 0;
    }
    // Non-SGB machines never write a nonzero `sgb_mix` (it starts zero and is
    // excluded from snapshots), so there is nothing to clear per tick.
}

/// Advances audio, RTC and video for one bus segment. Inlined so the common
/// no-edge audio path and the mode-0/1 PPU fast lane avoid two call frames per
/// bus tick; the rare DIV-edge split lives in `tickBaseEdges`.
inline fn tickBase(self: *Self, dots: u8, old_div: u16, advance: u16, speed_bit: u1, hdma_halted: bool) void {
    self.updateSgbPcm(dots);
    // Split the audio tick at DIV edges so the frame sequencer and envelope
    // clock inputs see them on the exact half-dot. Both edges are 8192 dots
    // apart (16384 at double speed), so at most one edge per bus tick. The
    // caller already loaded KEY1 and derived the DIV period.
    const period: u16 = @as(u16, 0x2000) << speed_bit;
    const half_period: u16 = period >> 1;
    const edge: u16 = old_div & (period - 1);
    const next = edge + advance;
    // Common case: the span crosses neither DIV-APU edge (the divider bit
    // selected by `half_period` is equal at both ends) and no carried half-dot
    // edge is pending, so the whole span is a single audio tick.
    if (!self.audio_edge_pending and advance != 0 and next < period and (edge ^ next) & half_period == 0) {
        @branchHint(.likely);
        self.audio.tickUnitsGb(@intCast(@as(u32, dots) * 2));
    } else {
        self.tickBaseEdges(dots, edge, next, advance, half_period, period, speed_bit);
    }
    self.tickClock(dots);
    if (hdma_halted or self.io[0x55] >= 128 or self.dma.idleSpan(&self.video, dots)) {
        // HBlank HDMA cannot run while the CPU is halted, when no armed
        // transfer needs it, or when no block is in flight and no mode 3 -> 0
        // edge can start one in this span; the PPU still advances and raises
        // IRQs at the same dots.
        self.tickVideo(dots);
        return;
    }
    self.dma.tick(self, dots);
}

/// Cold half of `tickBase`: a DIV-APU rising/falling edge or a carried
/// half-dot lands inside the span, so audio must be split at the exact cycle.
noinline fn tickBaseEdges(self: *Self, dots: u8, edge: u16, next: u16, advance: u16, half_period: u16, period: u16, speed_bit: u1) void {
    const total_units: u32 = @as(u32, dots) * 2;
    if (self.audio_edge_pending) {
        // Falling edge landed after the previous tick's last whole dot: consume
        // the carried half-dot, fire the frame edge, clock the rest.
        if (total_units >= 1) {
            self.audio.tickUnitsGb(1);
            self.audio.frameEdge();
            self.audio.tickUnitsGb(@intCast(total_units - 1));
            self.audio_edge_pending = false;
        }
    } else if (advance != 0 and edge < half_period) {
        // Rising edge of the APU divider bit (half a DIV-APU period before the
        // falling edge): sets pending envelope clocks.
        const distance: u32 = @as(u32, half_period) - @as(u32, edge);
        const edge_units: u32 = distance * (@as(u32, 2) >> speed_bit);
        if (edge_units <= total_units) {
            self.audio.tickUnitsGb(@intCast(edge_units));
            self.audio.divSecondaryEdge();
            self.audio.tickUnitsGb(@intCast(total_units - edge_units));
        } else {
            // Double speed with an odd carry: the rising edge sits in the
            // half-dot not yet a PPU dot. Emit the units that are whole and
            // clock the envelope edge at this segment's end instead of
            // subtracting past the emitted span (which underflowed).
            self.audio.tickUnitsGb(@intCast(total_units));
            self.audio.divSecondaryEdge();
        }
    } else if (advance != 0 and next >= period) {
        const distance: u32 = @as(u32, period) - @as(u32, edge);
        const edge_units: u32 = distance * (@as(u32, 2) >> speed_bit);
        if (edge_units <= total_units) {
            self.audio.tickUnitsGb(@intCast(edge_units));
            self.audio.frameEdge();
            self.audio.tickUnitsGb(@intCast(total_units - edge_units));
        } else {
            // Double speed with an odd DIV distance: the edge falls in the half
            // dot not yet a PPU dot. Don't fire early; carry it over.
            self.audio.tickUnitsGb(@intCast(total_units));
            self.audio_edge_pending = true;
        }
    } else self.audio.tickUnitsGb(@intCast(total_units));
}

/// Clocks the PPU for `dots` and folds any raised IRQs into IF. Mode 0/1 spans
/// that stay inside the current line only move the dot counter, so handle them
/// here instead of entering the full `video.tick` state machine.
inline fn tickVideo(self: *Self, dots: u8) void {
    const v = &self.video;
    if (v.lcdc & 0x80 != 0) {
        if (v.mode <= 1 and v.dot >= 4) {
            const end_dot: u16 = v.dot + @as(u16, dots);
            if (end_dot < 456 and !(v.cgb_hw and v.line == 143 and end_dot >= 452)) {
                @branchHint(.likely);
                v.dot = end_dot;
                if (v.pending != 0) {
                    self.io[15] |= v.pending;
                    v.pending = 0;
                }
                return;
            }
        } else if (v.mode == 3 and !v.sgb.enabled) {
            // Enter mode 3 directly instead of re-checking LCD/mode-0/1 state in
            // the full `video.tick` entry; `tickMode3` falls back to `tick` for
            // any span that reaches a line or window boundary. SGB stays on
            // `tick` so its larger pixel lane is inlined there rather than
            // paying an out-of-line call per M-cycle tick.
            self.io[15] |= v.tickMode3(dots);
            return;
        } else if (v.mode == 2) {
            if (v.tickMode2(dots)) |irq| {
                if (irq != 0) self.io[15] |= irq;
                return;
            }
        }
    }
    self.io[15] |= v.tick(dots);
}

/// Advances the real-time clock (MBC3 RTC or the HuC3/TAMA5 clock mapper).
/// Only clock-capable mappers reach the RTC state machine; the switch folds to
/// a bit test for every other cartridge, the overwhelmingly common case.
inline fn tickClock(self: *Self, cycles: u8) void {
    switch (self.mapper) {
        .mbc3, .mbc3_rtc, .huc3, .tama5 => self.rtc.tick(self, cycles),
        else => {},
    }
}

test "double-speed audio frame edge in an odd half-dot is deferred to next dot" {
    var rom: [0x8000]u8 = @splat(0);
    var gb = try Self.init(&rom, false);
    gb.io[0x4d] |= 0x80; // double speed
    gb.timer.divider = 0x3ffd; // next audio edge is an odd 3 T-cycles away
    gb.tick(3);
    try std.testing.expect(gb.audio_edge_pending);
    try std.testing.expectEqual(@as(u1, 1), gb.half_dot);
    gb.tick(1);
    try std.testing.expect(!gb.audio_edge_pending);
}

test "zero-dot tickVideo folds pending IRQ without advancing mode 3" {
    var rom: [0x8000]u8 = @splat(0);
    var gb = try Self.init(&rom, false);
    gb.video.lcdc = 0xf3; // LCD on, window/BG/OBJ enabled
    gb.video.mode = 3;
    gb.video.line = 0;
    gb.video.dot = 100;
    gb.video.x = 10;
    gb.video.wy_match = true;
    gb.video.wx = 17; // window trigger at current x
    gb.video.pending = 2;
    gb.video.fifo_left = 0;
    gb.tickVideo(0);
    try std.testing.expect(gb.video.dot == 100 and gb.video.x == 10 and !gb.video.window);
    try std.testing.expect(gb.video.fetch_wait == 0 and gb.video.fifo_left == 0);
    try std.testing.expect(gb.io[15] & 2 != 0 and gb.video.pending == 0);
}

test "timed bus caches the debugger hook across fast-lane accesses" {
    var rom: [0x8000]u8 = @splat(0);
    var gb = try Self.init(&rom, false);
    const State = struct {
        reads: usize = 0,
        writes: usize = 0,
        fn onAccess(ctx: *anyopaque, access: hook.Access) void {
            const s: *@This() = @ptrCast(@alignCast(ctx));
            if (access.is_write) s.writes += 1 else s.reads += 1;
        }
    };
    var state: State = .{};
    hook.arm(&gb, &state, State.onAccess);
    defer hook.disarm();
    var timed: Timed = .{ .irq_bus = &gb, .armed = hook.capture(&gb) };
    _ = timed.read(0x0100); // low ROM fast lane
    timed.write(0xc123, 0x5a); // work RAM fast lane
    _ = timed.read(0xff80); // HRAM fast lane
    try std.testing.expectEqual(@as(usize, 2), state.reads);
    try std.testing.expectEqual(@as(usize, 1), state.writes);
}

test "fast bus lanes preserve banking, echo, HRAM and cart open-bus latch" {
    var rom: [0x10000]u8 = @splat(0);
    var gb = try Self.init(&rom, false);
    for (0..0x4000) |i| rom[i] = @truncate((i >> 8) ^ i);
    for (0..0x4000) |i| rom[0x4000 + i] = @truncate((i * 7) & 0xff);
    try std.testing.expectEqual(rom[0x0123], gb.readAt(0x0123, null));
    gb.rom_bank = 1;
    try std.testing.expectEqual(rom[0x4567], gb.readAt(0x4567, null));
    gb.rom_bank = 3;
    try std.testing.expectEqual(rom[3 * 0x4000 + 0x0123], gb.readAt(0x4123, null));
    // A bank beyond the image falls back to the power-of-two span wrap.
    gb.rom_bank = 4;
    try std.testing.expectEqual(rom[0x0123], gb.readAt(0x4123, null));
    // Work RAM bank, echo mirror and HRAM.
    gb.io[0x70] = 2;
    gb.write(0xd123, 0xab);
    try std.testing.expectEqual(@as(u8, 0xab), gb.read(0xd123));
    try std.testing.expectEqual(@as(u8, 0xab), gb.read(0xf123));
    gb.write(0xff80, 0x34);
    try std.testing.expectEqual(@as(u8, 0x34), gb.read(0xff80));
    // Cart reads latch the open-bus value with PC; non-cart fast reads drop it
    // and direct reads without PC leave it untouched.
    const pc: u16 = 0x0200;
    try std.testing.expectEqual(rom[0x0123], gb.readAt(0x0123, pc));
    try std.testing.expectEqual(rom[0x0123], gb.cart_bus);
    try std.testing.expectEqual(pc, gb.cart_bus_pc);
    _ = gb.readAt(0xc000, pc);
    try std.testing.expectEqual(@as(u8, 0xff), gb.cart_bus);
    _ = gb.readAt(0x0100, null);
    try std.testing.expectEqual(@as(u8, 0xff), gb.cart_bus);
}

test "HDMA idle spans match dot-by-dot ticking" {
    const rom: [0x8000]u8 = @splat(0);
    const Scenario = struct { mode: u8, dot: u16, x: u8, dots: u8 };
    for ([_]Scenario{
        .{ .mode = 0, .dot = 100, .x = 0, .dots = 8 },
        .{ .mode = 0, .dot = 452, .x = 0, .dots = 8 },
        .{ .mode = 2, .dot = 40, .x = 0, .dots = 8 },
        .{ .mode = 3, .dot = 120, .x = 100, .dots = 8 },
        .{ .mode = 3, .dot = 180, .x = 158, .dots = 8 },
    }) |sc| {
        var fast = try Self.init(&rom, true);
        var slow = try Self.init(&rom, true);
        for ([_]*Self{ &fast, &slow }) |b| {
            b.video.lcdc = 0x91;
            b.video.mode = sc.mode;
            b.video.dot = sc.dot;
            b.video.x = sc.x;
            b.video.line = 0;
            b.video.fifo_left = 0;
            b.io[0x55] = 0x02; // HBlank armed, three blocks left (2 after minus-one)
            b.io[0x51] = 0xc0;
            b.io[0x52] = 0x00;
            b.io[0x53] = 0x80;
            b.io[0x54] = 0x00;
            b.dma.hblank = true;
            b.dma.steps = 3;
            b.dma.left = 0;
            b.dma.half = false;
            b.dma.on = false;
        }
        const idle = fast.dma.idleSpan(&fast.video, sc.dots);
        fast.dma.tick(&fast, sc.dots);
        for (0..sc.dots) |_| {
            if (slow.dma.left != 0) {
                slow.dma.half = !slow.dma.half;
                if (!slow.dma.half) slow.dma.copyByte(&slow);
            }
            const mode = slow.video.mode;
            slow.io[15] |= slow.video.tick(1);
            if (mode == 3 and slow.video.mode == 0 and slow.dma.hblank and
                slow.dma.left == 0 and slow.dma.steps != 0) slow.dma.startHdmaBlock();
        }
        try std.testing.expectEqual(slow.video.dot, fast.video.dot);
        try std.testing.expectEqual(slow.video.mode, fast.video.mode);
        try std.testing.expectEqual(slow.video.x, fast.video.x);
        try std.testing.expectEqual(slow.video.line, fast.video.line);
        try std.testing.expectEqual(slow.video.pending, fast.video.pending);
        try std.testing.expectEqual(slow.video.fifo_left, fast.video.fifo_left);
        try std.testing.expectEqual(slow.io[15], fast.io[15]);
        try std.testing.expectEqual(slow.io[0x55], fast.io[0x55]);
        try std.testing.expectEqual(slow.dma.left, fast.dma.left);
        try std.testing.expectEqual(slow.dma.half, fast.dma.half);
        try std.testing.expectEqual(slow.dma.steps, fast.dma.steps);
        try std.testing.expectEqual(slow.dma.on, fast.dma.on);
        try std.testing.expectEqual(slow.dma.hblank, fast.dma.hblank);
        if (sc.mode == 3) {
            try std.testing.expectEqual(sc.x + sc.dots < 160, idle);
        }
    }
}

test "tick fast path batches timer-on spans without a falling edge" {
    const rom: [0x8000]u8 = @splat(0);
    for ([_]u16{ 0x0000, 0x01fc, 0x03fc, 0x0400 }) |div| {
        var fast = try Self.init(&rom, false);
        var slow = try Self.init(&rom, false);
        for ([_]*Self{ &fast, &slow }) |b| {
            b.io[7] = 4; // TAC on, 4096 Hz (divider bit 9)
            b.timer.divider = div;
            b.video.lcdc = 0x91;
            b.video.mode = 1;
            b.video.dot = 100;
            b.video.line = 150;
        }
        fast.tick(4);
        slow.tickCycles(4, false);
        try std.testing.expectEqual(slow.timer.divider, fast.timer.divider);
        try std.testing.expectEqual(slow.io[5], fast.io[5]);
        try std.testing.expectEqual(slow.timer.reload, fast.timer.reload);
        try std.testing.expectEqual(slow.video.dot, fast.video.dot);
        try std.testing.expectEqual(slow.video.mode, fast.video.mode);
        try std.testing.expectEqual(slow.half_dot, fast.half_dot);
    }
}

test {
    _ = @import("gb/tests.zig");
}

test "unknown cartridge mapper type falls back to MBC5" {
    var rom: [0x8000]u8 = @splat(0);
    rom[0x147] = 0x99; // unknown header mapper type
    rom[0x148] = 0;
    rom[0x149] = 0x02; // 8 KiB RAM
    var bus = try Self.init(&rom, false);
    try std.testing.expectEqual(Mapper.mbc5, bus.mapper);
    try std.testing.expectEqual(@as(usize, 0x2000), bus.ram_size);
    // MBC5 RAM enable works through the low nibble as usual.
    bus.write(0x0000, 0x0a);
    try std.testing.expect(bus.ram_enabled);
    bus.write(0xa000, 0x5a);
    try std.testing.expectEqual(@as(u8, 0x5a), bus.read(0xa000));
}
