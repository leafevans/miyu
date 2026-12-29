// SPDX-License-Identifier: MPL-2.0
//! GBA bus and machine state: memory map, IO registers and the LCD, timer, DMA
//! and IRQ timeline. Time advances in CPU cycles (1232/scanline); peripherals
//! change only at edges from `nextEvent`. ROM and firmware images are borrowed
//! for the bus's lifetime.
const std = @import("std");
const bios = @import("gba/bios.zig");
const overrides = @import("gba/overrides.zig");
const Timing = @import("gba/timing.zig");
const EReader = @import("gba/ereader/device.zig").EReader;
const VFame = @import("gba/cartridge/vfame.zig").VFame;
const Multicart = @import("gba/cartridge/multicart.zig").Multicart;
const Matrix = @import("gba/cartridge/matrix.zig");
const AgbPrint = @import("gba/cartridge/agbprint.zig");
const Video = @import("gba/video.zig");
const VideoCache = @import("gba/video/cache.zig");
const Keypad = @import("gba/keypad.zig");
const Sio = @import("gba/sio.zig");
const Dma = @import("gba/dma.zig");
const Save = @import("gba/save.zig");
const Devices = @import("cartridge/devices.zig");
const Rtc = @import("gba/rtc.zig");
const Audio = @import("gba/audio.zig");
const Idle = @import("gba/idle.zig").Idle;
const GameBoyPlayer = @import("gba/gameboyplayer.zig");
const registers = @import("gba/register_map.zig");
const bcache = @import("gba/block_cache.zig");
const jit = @import("gba/jit.zig");
const ArmOps = @import("cpu/arm7tdmi.zig");
const fastcore = @import("gba/fast.zig");
const TraceDigest = @import("trace.zig").Digest;
const trace_supported = @import("trace.zig").supported;
const Self = @This();
// Frequently accessed execution state precedes the large backing stores.
reader: ?EReader = null,
/// Vast Fame bootleg SRAM/ROM behavior; null for ordinary cartridges.
vfame: ?VFame = null,
/// Bootleg 64 MiB multicart bank window; null for ordinary cartridges.
multicart: ?Multicart = null,
/// Matrix Memory flashcart remapping state; null for ordinary cartridges.
matrix: ?Matrix = null,
/// AGB Print ROM-tail protocol state (64 KiB buffer allocated on first protect write).
agb_print: AgbPrint = .{},
rom: []const u8,
keypad: Keypad = .{},
/// Host-pressed keys retained while a Game Boy Player drives its synthetic pattern.
host_keys: u16 = 0,
/// Host config: enable Game Boy Player logo auto-detection at VBlank.
gbp_detection: bool = false,
firmware: ?[]const u8 = null,
bios_prefetch: u32 = 0xe129f000, // Last BIOS fetch after boot.
/// Legacy bug compatibility (on for unknown Pokémon Gen III hacks): LZ77
/// streams may overrun output length, and GPIO data writes latch raw pin bits
/// ignoring the direction register.
vba_bug_compat: bool = false,
timing: Timing = .{},
/// Scanline state: BG2/BG3 affine refs, layer-enable pipeline, ref latches.
affine: Video.Affine = .{},
io: [0x400]u8 = @splat(0),
/// Undocumented EXWAITCNT words at 0x04000800/0x04000802. The low word resets
/// to 0x0020; bits 8..11 of the high word select EWRAM waits (see
/// `Timing.ewram_wait`).
exwaitcnt_lo: u16 = 0x0020,
exwaitcnt_hi: u16 = 0x0d00,
/// Position in the current scanline in CPU cycles: 1232/line, HBlank at 1008.
dot: u16 = 0,
/// Fallthrough address of the CPU's last fetched instruction; a transfer
/// scheduled during it keeps data on the bus for the next sequential instruction
/// (see `Timing.View.openBus`).
cpu_fallthrough: u32 = 0,
/// Transient: width of the instruction being fetched (true for Thumb), used to
/// reconstruct the prefetched open-bus value for DMA reads.
cpu_thumb: bool = false,
/// Transient instruction pipeline cache (not serialized; see Timing.FetchPipe).
fetch_pipe: Timing.FetchPipe = .{},
/// Transient pre-decoded basic-block cache for `runStraight` (not serialized).
block_cache: ?*bcache.Cache = null,
/// Transient: set by `Timing.View` around CPU stores when the storing
/// instruction fetched from BIOS. POSTFLG/HALTCNT only accept such stores.
cpu_bios_write: bool = false,
halted: bool = false,
stopped: bool = false,
/// Cycles left before an interrupt already pending in IF is delivered.
irq_delay: u8 = 7,
/// Transient IF bits raised by this cycle's peripheral edges; they become
/// visible in IF after one more cycle, mirroring the interrupt flag pipeline.
irq_gather: u16 = 0,
/// Free-running phase at which each timer's pending overflow flag was raised;
/// a control write at that same phase suppresses the flag.
timer_irq_phase: [4]u16 = @splat(0),
/// A request sampled while IE&IF&IME were active stays in the CPU pipeline
/// even if software later acknowledges IF or masks IE/IME.
irq_inflight: bool = false,
irq_inflight_timer: bool = false,
/// IF flag mask a suspended IntrWait/VBlankIntrWait waits for; null if none.
wait_mask: ?u16 = null,
/// CpuSet/CpuFastSet transfer advanced between CPU steps.
pending: ?bios.Transfer = null,
/// Free-running clock shared by the four timer prescalers.
timer_phase: u10 = 0,
/// Reload latches written via TMxCNT_L, per channel.
timer_reload: [8]u8 = @splat(0),
/// Bitmask of running timers, one bit per channel.
timers_enabled: u8 = 0,
/// Bitmask of timers whose reload latch was fed by the current overflow.
timer_reloaded: u8 = 0,
/// One-cycle first-tick delay for a timer enabled from stopped (non-cascade).
/// Rendered as a prescaler-phase offset so `nextEvent` and `tickTimers` agree.
timer_offset: [4]u1 = @splat(0),
sio: Sio = .{},
dma: Dma = .{},

ewram: [0x40000]u8 = @splat(0),
iwram: [0x8000]u8 = @splat(0),
save: Save,
gpio: Devices.Gpio = .{},
rtc: Rtc,
audio: Audio = .{},
vram: [0x18000]u8 = @splat(0),
palette: [0x400]u8 = @splat(0),
oam: [0x400]u8 = @splat(0),
video_cache: VideoCache = .{},
pixels: [240 * 160]u16 = @splat(0),
/// Idle-loop policy and wake state. Armed loops and the park phase are
/// serialized in snapshots; the override, probe state and failure caches stay
/// host-local. Kept last so its growth doesn't shift the hot bus fields before it.
idle: Idle = .{},
/// Debug console outside the 0x400-byte IO block: text at 0x04FFF600, flags at
/// 0x04FFF700, enable at 0x04FFF780. Host debug state, not guest hardware or
/// snapshot content. The sink receives the written level and NUL-free text
/// synchronously from the writing store.
debug_enabled: bool = false,
debug_string: [0x100]u8 = @splat(0),
/// Host-only instruction trace sink for differential tests; never serialized.
trace: ?*TraceDigest = null,
debug_sink: ?DebugSink = null,
debug_sink_ctx: ?*anyopaque = null,

/// Receives one completed debug-console message.
pub const DebugSink = *const fn (ctx: ?*anyopaque, level: u8, text: []const u8) void;

/// Creates a bus around `rom` (borrowed, 4 B to 64 MiB; otherwise
/// `error.InvalidRom`). Starts at post-BIOS state with identity BG2/BG3
/// transforms and the LCD forced blank.
pub fn init(rom: []const u8) !Self {
    var bus: Self = undefined;
    try bus.initInto(rom);
    return bus;
}

/// Bits packed into the serialized `irq_delay` byte: low 3 bits count down;
/// bit 3 holds the IRQ off for the instruction after an IME enable write;
/// bit 4 marks an IME-enabled pending request whose entry pays the abandoned
/// fetch at its return address.
const irq_count_mask: u8 = 0x07;
const irq_hold_bit: u8 = 0x08;
const irq_ime_bit: u8 = 0x10;

/// Initializes `self` in place so callers with a heap-allocated Core never
/// materialize the ~710 KiB bus on the stack. Used by `Core.initInto`;
/// returns `error.InvalidRom` for images outside 4 B..64 MiB.
const blank: Self = .{ .rom = &.{}, .save = .{}, .rtc = .{} };

pub noinline fn initInto(self: *Self, rom: []const u8) !void {
    if (rom.len < 4 or rom.len > 0x4000000) return error.InvalidRom;
    // Copy defaults from static storage; a giant struct literal would add
    // another ~710 KiB temporary to the caller's stack frame.
    self.* = blank;
    self.rom = rom;
    self.save = .init(rom);
    self.rtc = .init(rom);
    if (Matrix.detect(rom)) {
        self.matrix = .{};
        self.matrix.?.reset();
    } else {
        self.vfame = VFame.detect(rom);
        if (self.vfame == null) self.multicart = Multicart.detect(rom);
    }
    const override = if (rom.len >= 0xb0) overrides.find(rom) else null;
    // The Pokémon-hack heuristic runs before the static table, so a hack that
    // keeps the Ruby code (AXVE) still gets the hack fallback, not the retail
    // entry. Known retail CRCs return false and use the table.
    const pokemon_hack = overrides.isPokemonHack(rom);
    if (override) |o| {
        self.save.kind = switch (o.save) {
            .auto => self.save.kind,
            .none => .none,
            .sram => .sram,
            .flash64 => .flash64,
            .flash128 => .flash128,
            // EEPROM is 8 KiB. Don't leave these titles on the provisional
            // 512 B kind: a game that never touches a high block would
            // otherwise keep a 512 B battery.
            .eeprom8k => .eeprom8k,
        };
        if (o.hardware.rtc) self.rtc.enabled = true;
        if (o.hardware.solar) self.gpio.solar = true;
        if (o.hardware.gyro) self.gpio.gyro = true;
        if (o.hardware.tilt) self.gpio.tilt = true;
        if (o.hardware.rumble) self.gpio.rumble = true;
    }
    if (pokemon_hack) {
        // Gen III Pokémon hacks use 128 KiB Flash + RTC and need legacy quirks.
        self.save.kind = .flash128;
        self.rtc.enabled = true;
        self.vba_bug_compat = true;
    } else if (override == null) {
        // Table fallback: Classic NES Series IDs starting with F use 8 KiB EEPROM.
        if (rom.len >= 0xb0 and rom[0xac] == 'F') self.save.kind = .eeprom8k;
    }
    const ereader_id = rom.len >= 0xb0 and (std.mem.eql(u8, rom[0xac..0xb0], "PEAJ") or
        std.mem.eql(u8, rom[0xac..0xb0], "PSAJ") or std.mem.eql(u8, rom[0xac..0xb0], "PSAE"));
    if (ereader_id or (override != null and override.?.hardware.ereader)) {
        self.reader = .{};
        self.save.kind = .flash128;
        EReader.calibrate(self.save.bytes());
    }
    if (self.multicart != null) {
        // Force SRAM and disconnect GPIO on these bootleg boards.
        self.save.kind = .sram;
        self.rtc.enabled = false;
        self.gpio.solar = false;
        self.gpio.gyro = false;
        self.gpio.tilt = false;
        self.gpio.rumble = false;
    }
    self.io[registers.dispcnt] = 0x80;
    self.io[registers.dispstat] = 4;
    for ([_]usize{ 0x21, 0x27, 0x31, 0x37, 0x300 }) |i| self.io[i] = 1;
    self.setKeys(0);
}

fn half(data: []const u8, i: usize) u16 {
    return data[i] | (@as(u16, data[i + 1]) << 8);
}

/// Returns the currently mapped ROM window: the full image normally, or the
/// active bank-sized slice for a 64 MiB bootleg multicart.
pub fn activeRom(self: *const Self) []const u8 {
    if (self.multicart) |mc| return mc.activeRom(self.rom);
    return self.rom;
}

/// Highest ROM offset the timing Batch may serve directly from the raw ROM
/// slice. Once the AGB Print ring is allocated, its buffer overlays the ROM
/// tail and those reads must fall back to the byte bus so the print view wins.
pub fn batchRomLimit(self: *const Self) usize {
    return if (self.agb_print.allocated) AgbPrint.base else std.math.maxInt(usize);
}

inline fn romByte(self: *const Self, addr: u32) ?u8 {
    const i = addr & 0x1ffffff;
    if (self.multicart) |mc| {
        if (i >= mc.active_size) return null;
        const index = mc.active_offset + i;
        return if (index < self.rom.len) self.rom[index] else null;
    }
    return if (i < self.rom.len) self.rom[i] else null;
}

/// Presses active-high buttons in `keys`, ordered A, B, Select, Start, Right,
/// Left, Up, Down, R, L. Bits above the tenth are ignored; a KEYCNT match
/// raises IRQ12.
pub fn setKeys(self: *Self, keys: u16) void {
    self.host_keys = keys;
    self.applyKeys();
    if (self.idle.pollsKeypad()) {
        self.halted = false;
        self.idle.wake();
    }
}

/// Applies the effective KEYINPUT: an active GBP key callback returns 0xF0 every
/// third matching frame, else 0, ignoring host keys. Once a non-matching frame
/// restores the host callback, `host_keys` apply again.
fn applyKeys(self: *Self) void {
    var keys = self.host_keys;
    if (self.sio.gbp) |gbp| {
        if (gbp.keys_active) keys = if (gbp.inputs_posted == 2) 0xf0 else 0;
    }
    self.keypad.setKeys(&self.io, keys);
}

fn videoOffset(self: *Self, addr: u32) ?usize {
    const i = addr & 0x1ffff;
    if (i < 0x18000) return i;
    if (self.io[registers.dispcnt] & 7 >= 3 and i < 0x1c000) return null;
    return i - 0x8000;
}

/// Delivers one received UART frame. Raises the serial IRQ (IF bit 7) when
/// the SIO unit reports a completed frame.
pub fn uartReceive(self: *Self, byte: u8) void {
    if (self.sio.uartReceive(byte)) self.io[registers.iflag] |= 0x80;
}

/// Runs one JoyBus command packet against the SIO port and returns the reply,
/// or null when RCNT doesn't select JoyBus mode. Replies requesting an
/// interrupt raise the serial IRQ.
pub fn joyCommand(self: *Self, packet: []const u8) ?Sio.JoyBus.Reply {
    const reply = self.sio.joyCommand(packet) orelse return null;
    if (reply.irq) self.io[registers.iflag] |= 0x80;
    return reply;
}

/// Matrix physical byte for a visible ROM offset below 8 KiB, or null when not
/// a Matrix cartridge or the mapped physical byte is beyond the image.
fn matrixByte(self: *const Self, addr: u32) ?u8 {
    const mx = self.matrix orelse return null;
    const offset = addr & 0x1ffffff;
    if (offset >= 0x2000) return null;
    const physical = mx.translated(offset);
    if (physical >= self.rom.len) return null;
    return self.rom[physical];
}

/// AGB Print ROM-tail halfword. Reads only fall through here outside the
/// cartridge image (or while the print buffer is active, when it mirrors the
/// reference's COW-patched tail).
fn agbPrintRead16(self: *const Self, addr: u32) ?u16 {
    if (addr < 0x08000000 or addr >= 0x0e000000) return null;
    const low = addr & 0x00ffffff;
    if (low < AgbPrint.base) return null;
    if ((addr & 0x01fffffe) < self.rom.len and !self.agb_print.allocated) return null;
    if (self.agb_print.load16(addr)) |value| return value;
    if ((addr & 0x01fffffe) + 2 <= self.rom.len) {
        const offset = addr & 0x01fffffe;
        return @as(u16, self.rom[offset]) | (@as(u16, self.rom[offset + 1]) << 8);
    }
    return null;
}

/// Reads one byte at `addr`. Unmapped areas return zero or open bus instead of
/// faulting; save, cartridge and E-Reader reads may have side effects.
pub fn read8(self: *Self, addr: u32) u8 {
    if (addr >= 0x04000800 and addr < 0x04000804) {
        const word: u16 = if (addr & 2 == 0) self.exwaitcnt_lo else self.exwaitcnt_hi;
        return @truncate(word >> @as(u4, @intCast((addr & 1) * 8)));
    }
    if (self.reader) |*reader| {
        if (addr >> 25 == 7 and addr & 0xff80 == 0xff80) return reader.readFlash(addr);
    }
    // Debug console: once unlocked, the enable register reads 0x1DEA.
    if (addr == 0x04fff780 or addr == 0x04fff781) {
        if (!self.debug_enabled) return 0;
        return if (addr & 1 == 0) 0xea else 0x1d;
    }
    // After the first GPIO write the three words latch (or read zero while
    // readback is off); before any write they still read cartridge ROM.
    if (addr >= 0x080000c4 and addr <= 0x080000c9 and self.hasGpio() and self.rtc.touched) {
        const word = self.read16(addr & ~@as(u32, 1));
        return @truncate(word >> @intCast((addr & 1) * 8));
    }
    switch (addr) {
        0x04000120...0x0400012b, 0x04000134...0x04000135, 0x04000140...0x04000141, 0x04000150...0x04000159 => {
            const value = self.sio.read(@truncate(addr));
            if (self.sio.takeIrq()) self.raiseIrq(0x80);
            return value;
        },
        else => {},
    }
    if (addr >= 0x04000060 and addr <= 0x040000a7) return self.audio.read(@truncate(addr));
    return switch (addr >> 24) {
        0 => blk: {
            // Synthetic `bx lr` at the BIOS tail for SWI 0x2A jump-list entries.
            if (addr >= bios.nop_call and addr < bios.nop_call + 4) {
                const stub = [4]u8{ 0x1e, 0xff, 0x2f, 0xe1 };
                break :blk stub[@intCast(addr - bios.nop_call)];
            }
            if (self.firmware) |image| break :blk if (addr < image.len) image[addr] else 0;
            break :blk 0;
        },
        2 => self.ewram[addr & 0x3ffff],
        3 => self.iwram[addr & 0x7fff],
        4 => if (addr < 0x04000400) self.io[addr & 0x3ff] else 0,
        5 => self.palette[addr & 0x3ff],
        6 => self.vram[self.videoOffset(addr) orelse return 0],
        7 => self.oam[addr & 0x3ff],
        8...13 => blk: {
            if (self.agbPrintRead16(addr & ~@as(u32, 1))) |word| break :blk @truncate(word >> @intCast((addr & 1) * 8));
            if (self.matrix != null) if (self.matrixByte(addr)) |byte| break :blk byte;
            const i = addr & 0x1ffffff;
            if (self.romByte(addr)) |byte| return byte;
            if (self.vfame != null) return @truncate(VFame.patternValue(addr, 8));
            break :blk @truncate(i >> @as(u5, if (i & 1 == 0) 1 else 9));
        },
        14, 15 => if (self.gpio.tilt) self.gpio.tiltRead(@truncate(addr)) else self.save.read(addr),
        else => 0,
    };
}

/// True when the cartridge drives the GPIO port (RTC, solar, gyro or rumble);
/// such reads have side effects, so aligned loads use the byte bus.
pub fn hasGpio(self: *const Self) bool {
    return self.rtc.enabled or self.gpio.solar or self.gpio.gyro or self.gpio.rumble;
}

// Decode aligned linear accesses once. Cartridge peripherals and partial
// reads at the end of a ROM still use the byte/halfword bus below.
inline fn linear(self: *const Self, comptime T: type, addr: u32) ?T {
    // Capture the payload by pointer instead of testing `self.reader != null`:
    // that comparison materializes the whole ~84 KiB optional, and inlining it
    // into runStraight's Debug frame once per access site overflows the stack.
    if (self.reader) |*reader| {
        _ = reader;
        if (addr >> 19 == 0x1bf) return null;
    }
    const width = @sizeOf(T);
    const a = addr & ~@as(u32, width - 1);
    const data: *const [width]u8 = switch (a >> 24) {
        2 => self.ewram[a & 0x3ffff ..][0..width],
        3 => self.iwram[a & 0x7fff ..][0..width],
        8...13 => blk: {
            if (a >= 0x080000c4 and a <= 0x080000c8 and self.hasGpio()) return null;
            if (self.matrix != null and (a & 0x1fffff) < 0x2000) return null;
            if (self.agb_print.allocated and (a & 0x00ffffff) >= AgbPrint.base) return null;
            // A pending autodetect ROM still reads as ordinary ROM through the
            // 0x0D mirror; only an active EEPROM decode intercepts the window.
            if (a >> 24 == 13 and self.save.isEeprom(a) and self.save.isSerial()) return null;
            const offset = a & 0x1ffffff;
            if (self.multicart) |mc| {
                if (offset + width > mc.active_size) return null;
                break :blk self.rom[mc.active_offset + offset ..][0..width];
            }
            if (offset + width > self.rom.len) return null;
            break :blk self.rom[offset..][0..width];
        },
        else => return null,
    };
    return std.mem.readInt(T, data, .little);
}

/// Reads the little-endian halfword containing `addr`. Unaligned addresses
/// select the aligned halfword and leave rotation to the CPU. EEPROM and RTC
/// cartridge reads can change device state.
pub inline fn read16(self: *Self, addr: u32) u16 {
    // Linear RAM/ROM is the overwhelmingly common case; fall back to the
    // device-specific halfword paths only when the direct map declines the access.
    if (self.linear(u16, addr)) |value| return value;
    if (addr >> 19 == 0x1bf) {
        @branchHint(.unlikely);
        if (self.reader) |*reader| return reader.read(addr);
    }
    if (self.agbPrintRead16(addr & ~@as(u32, 1))) |value| return value;
    if (addr >> 24 == 13 and self.save.isEeprom(addr) and self.save.isSerial()) {
        @branchHint(.unlikely);
        return self.save.readBit();
    }
    if (addr >= 0x080000c4 and addr <= 0x080000c9 and self.hasGpio() and self.rtc.touched) {
        @branchHint(.unlikely);
        // Before the first GPIO write the ROM-backed words are visible; after
        // it, readback off makes all three zero and readback on returns the
        // shared pin state, direction latch and control bit.
        if (!self.rtc.readable) return 0;
        return switch (addr & 0xfe) {
            0xc4 => self.rtc.pin_state,
            0xc6 => self.rtc.direction,
            0xc8 => 1,
            else => unreachable,
        };
    }
    if (self.vfame != null) {
        if (addr >> 24 >= 8 and addr >> 24 <= 13 and
            (addr & 0x1fffffe) >= self.rom.len)
            return @truncate(VFame.patternValue(addr, 16));
    }
    if (addr >> 25 == 7) return @as(u16, self.read8(addr)) * 0x101;
    const a = addr & ~@as(u32, 1);
    return self.read8(a) | (@as(u16, self.read8(a + 1)) << 8);
}

// IRQ handlers acknowledge BIOS waits separately from the hardware IF register.
fn consumeFlags(self: *Self, mask: u16) bool {
    const flags = self.read16(0x03007ff8);
    if (flags & mask == 0) return false;
    self.write16(0x03007ff8, flags & ~mask);
    return true;
}

/// Dispatches BIOS call `id` with r0–r3 from `regs`, returning its CPU-cycle
/// cost. Halt/Stop/IntrWait suspend the CPU; CpuSet/CpuFastSet queue a
/// `Transfer` advanced by `servicePending`. Unimplemented services are no-ops.
pub fn swi(self: *Self, id: u8, regs: *[4]u32) !u32 {
    self.bios_prefetch = swi_prefetch;
    switch (id) {
        0x02, 0x03 => self.haltControl(if (id == 3) 0x80 else 0, true),
        0x04, 0x05 => { // IntrWait, VBlankIntrWait
            const mask: u16 = if (id == 0x05) 1 else @truncate(regs[1]);
            self.io[registers.ime] = 1;
            if (self.consumeFlags(mask) and id == 0x04 and regs[0] == 0) return 3;
            self.wait_mask = mask;
            self.halted = true;
        },
        0x0b, 0x0c => self.pending = bios.Transfer.init(self, regs, id == 0x0c),
        0xfa => self.agb_print.flush(self.debug_sink, self.debug_sink_ctx),
        else => return bios.service(self, id, regs),
    }
    return 3;
}

/// POSTFLG/HALTCNT writes: only BIOS-region or HLE-SWI fetches may write;
/// ROM/RAM stores are ignored. POSTFLG must be nonzero for HALTCNT's high
/// bit to select Stop (else Halt).
fn haltControl(self: *Self, value: u8, from_bios: bool) void {
    if (!from_bios) return;
    // HALTCNT is write-only (readback stays zero/open bus). POSTFLG is the
    // low byte of the same halfword, never disturbed here.
    if (self.io[0x300] == 0) return;
    self.halted = true;
    self.stopped = value & 0x80 != 0;
}

/// EXWAITCNT high-word store: bits 8..11 map to EWRAM wait states as 15-n.
/// A zero-wait selection is ignored for timing, but the high byte still latches.
fn writeExwaitcnt(self: *Self, value: u16) void {
    const stored = value & 0xff00;
    self.exwaitcnt_hi = stored;
    const wait: u16 = 15 - (stored >> 8 & 0xf);
    if (wait != 0) self.timing.ewram_wait = @intCast(wait);
}

/// CPU-aware SWI entry. SoftReset (0x00) clears the low regs, sets up the BIOS
/// System/IRQ/Supervisor stacks (LR at the restart target), clears the 512
/// mirrored IWRAM bytes, then restarts at ROM unless the BIOS flag at
/// 0x03fffffa picks an EWRAM entry.
pub fn swiWithCpu(self: *Self, cpu: anytype, id: u8) !u32 {
    if (id != 0x00) return self.swi(id, cpu.r[0..4]);
    const target: u32 = if (self.iwram[0x7ffa] == 0) 0x08000000 else 0x02000000;
    @memset(self.iwram[0x7e00..0x8000], 0);
    cpu.softReset(target);
    self.fetch_pipe.valid = false;
    return 3;
}

/// True when a suspended IntrWait/VBlankIntrWait can resume: the CPU is back
/// outside the IRQ handler, interrupts are unmasked and IME is set, so the
/// BIOS wait flags can be acknowledged at the next scheduler round.
inline fn waitClearable(self: *const Self, cpu: anytype) bool {
    return self.wait_mask != null and !self.halted and cpu.cpsr & 31 != 0x12 and
        cpu.cpsr & 0x80 == 0 and self.io[registers.ime] != 0;
}

/// Inline gate for the common "nothing scheduled" state; mirrors the early
/// null returns at the top of `servicePending`.
inline fn needsService(self: *const Self, cpu: anytype) bool {
    return self.timing.timing_debt != 0 or cpu.irq_unmasked or self.stopped or
        self.dma.ready != 0 or self.pending != null or self.wait_mask != null or
        self.irq_delay != 7 or self.irq_inflight or self.halted or self.irqPending();
}

/// True for an IWRAM instruction that is a block transfer (ARM LDM/STM or
/// Thumb LDMIA/STMIA/PUSH/POP) and must yield a pending CPU-started DMA to the
/// bus so its accesses observe the DMA's memory updates.
inline fn iwramBlockTransfer(self: *const Self, cpu: anytype) bool {
    if (cpu.cpsr & 0x20 != 0) {
        const op = std.mem.readInt(u16, self.iwram[(cpu.r[15] & 0x7fff)..][0..2], .little);
        return op & 0xf000 == 0xc000 or op & 0xf600 == 0xb400 or op & 0xf600 == 0xbc00;
    }
    const op = std.mem.readInt(u32, self.iwram[(cpu.r[15] & 0x7fff)..][0..4], .little);
    return op & 0x0e000000 == 0x08000000;
}

/// True when the CPU may keep running while a CPU-started DMA advances in
/// wall-clock time: IWRAM code (except block transfers) or an already-fetched
/// Thumb ROM instruction with prefetch credit.
inline fn dmaOverlapEligible(self: *const Self, cpu: anytype) bool {
    const region = cpu.r[15] >> 24;
    const thumb_prefetch = cpu.cpsr & 0x20 != 0 and self.timing.prefetch_enabled and
        self.timing.prefetch_credit != 0 and self.timing.seq_wait[0] == 2 and region >= 8 and region <= 13;
    const iwram_overlap = region == 3 and self.dma.cpu_started and !self.iwramBlockTransfer(cpu);
    return !self.halted and !self.stopped and self.pending == null and self.irq_delay == 7 and
        !self.irqPending() and (iwram_overlap or thumb_prefetch);
}

/// Called before a RAM byte/store lands: bumps the line's generation if it ever
/// held cached code, and records the stale prefetch window.
pub inline fn noteCodeWrite(self: *Self, addr: u32, size: u32) void {
    if (self.block_cache) |cache| _ = cache.touchWrite(addr, size);
}

/// True when a store to `[addr, addr+size)` can hit a line holding known code.
pub inline fn codeLineHit(self: *Self, addr: u32, size: u32) bool {
    const cache = self.block_cache orelse return false;
    return cache.codeHit(addr, size);
}

/// Marks the instruction at `pc` and the two prefetched ARM words ahead of it
/// as code bytes so stores into them are detected as self-modifying code.
pub inline fn noteFastCode(self: *Self, pc: u32) void {
    const cache = self.block_cache orelse return;
    const first = bcache.Cache.lineIndex(pc) orelse return;
    const lo: u6 = @intCast(pc & 63);
    if (lo <= 52) {
        cache.code_mask[first] |= @as(u64, 0xfff) << lo;
        return;
    }
    cache.code_mask[first] |= ~@as(u64, 0) << lo;
    const last = bcache.Cache.lineIndex(pc +% 11) orelse return;
    const hi: u6 = @intCast((pc +% 11) & 63);
    cache.code_mask[last] |= (@as(u64, 1) << @intCast(@as(u7, hi) + 1)) - 1;
}

/// If a store during this instruction hit a marked code line, publish the
/// stale two-instruction prefetch window for the baseline to retire.
pub inline fn fastSmcTakeover(self: *Self, next: u32, width: u32, current: u32, following: u32) bool {
    const cache = self.block_cache orelse return false;
    if (cache.smc_bypass == 0) return false;
    self.fetch_pipe = .{ .current = current, .following = following, .addr = next, .width = width, .valid = true };
    cache.smc_bypass = 2;
    return true;
}

/// Lazily allocates the transient block cache on first use so the bus/Core
/// struct does not grow by the cache size (large Debug stack temporaries).
fn blockCacheFor(self: *Self) ?*bcache.Cache {
    if (self.block_cache) |cache| return cache;
    const cache = std.heap.page_allocator.create(bcache.Cache) catch return null;
    @memset(std.mem.asBytes(cache), 0);
    self.block_cache = cache;
    return cache;
}

/// Releases the transient block cache (host/Core teardown or reset).
pub fn freeBlockCache(self: *Self) void {
    if (self.block_cache) |cache| {
        jit.releasePool(cache);
        std.heap.page_allocator.destroy(cache);
        self.block_cache = null;
    }
}

/// Drops cached ROM blocks after a cartridge-view change makes `linear()`
/// reject ranges it previously served from raw ROM: AGB Print tail allocation
/// and serial EEPROM promotion on an `.auto` cart. RAM blocks stay valid.
fn invalidateRomBlockCache(self: *Self) void {
    if (self.block_cache) |cache| cache.invalidateRom();
}

/// Requests a DMA trigger, invalidating cached ROM blocks when the request
/// promotes an unmarked `.auto` cartridge to serial EEPROM.
inline fn dmaTrigger(self: *Self, event: Dma.Trigger) void {
    const was_auto = self.save.kind == .auto;
    self.dma.trigger(self, event);
    if (was_auto and self.save.isSerial()) self.invalidateRomBlockCache();
}

/// DMA3 video-capture request; see `dmaTrigger` for the EEPROM promotion hook.
inline fn dmaTriggerVideo(self: *Self) void {
    const was_auto = self.save.kind == .auto;
    self.dma.triggerVideo(self);
    if (was_auto and self.save.isSerial()) self.invalidateRomBlockCache();
}

/// Releases the heap-owned transients (Thumb block cache and AGB Print ring).
/// Safe to call more than once; the next run or protect write reallocates lazily.
pub fn deinit(self: *Self) void {
    self.freeBlockCache();
    self.agb_print.release();
}

/// Folds one instruction boundary into the optional host trace sink.
inline fn traceInstruction(self: *Self, pc: u32, cycles: u64, cpsr: u32) void {
    if (comptime trace_supported) {
        if (self.trace) |trace| trace.instruction(pc, cycles, cpsr);
    }
}

/// Runs `cpu` for up to `budget` cycles, advancing `cycles` by the charged time
/// and servicing pending waits between instructions. Always stops at an
/// instruction boundary, so the final instruction may overshoot `budget`.
pub fn runUntil(self: *Self, cpu: anytype, cycles: *u64, budget: u64) !void {
    var batch: Timing.Batch = .{};
    const start = cycles.*;
    while (cycles.* -% start < budget) {
        // A stalled CPU with one plain DMA channel active would otherwise spend
        // a servicePending+tick round on every middle beat. Run those beats in
        // one shot until the next peripheral event; the exact `Dma.step` path
        // still handles the first beat, startup delays, final beats, IO/ROM/
        // glitch endpoints and any overlapping-IWRAM prefetch case.
        if (self.dma.ready != 0 and !self.dma.overlap and self.timing.timing_debt == 0 and
            !cpu.irq_unmasked and !self.stopped and self.pending == null and self.wait_mask == null and
            self.dma.completion_irq == 0 and self.reader == null and self.multicart == null and
            !self.dmaOverlapEligible(cpu))
        {
            const ch: u2 = @intCast(@ctz(self.dma.ready));
            const c = &self.dma.channels[ch];
            const remaining = budget - (cycles.* -% start);
            if (self.dma.ready == (@as(u4, 1) << ch) and self.dma.owner == ch and c.delay == 0 and
                c.left > 1 and !c.glitch)
            {
                const limit = self.nextEventWide(0xffff);
                if (@as(u64, limit) <= remaining) {
                    const total = self.dma.burstPlain(self, ch, limit);
                    if (total != 0) {
                        self.tick(total);
                        cycles.* +%= total;
                        continue;
                    }
                }
            }
        }
        // Quiet guest HALT or idle park: servicePending would just return the distance to the next event in <=255-cycle chunks. Advance straight to that event with a wide tick instead; any wake/IRQ/peripheral event at the endpoint is handled by the normal path on the next loop iteration.
        if (self.halted and self.dma.ready == 0 and !self.dma.overlap and self.pending == null and !self.stopped and
            self.timing.timing_debt == 0 and !cpu.irq_unmasked and self.irq_delay == 7 and !self.irq_inflight and
            !self.irqPending() and self.reader == null and self.multicart == null and self.sio.remaining == 0 and
            self.dma.completion_irq == 0)
        {
            const remaining = budget - (cycles.* -% start);
            const dist = self.nextEventWide(0xffff);
            if (dist != 0 and @as(u64, dist) <= remaining) {
                self.tick(dist);
                cycles.* +%= dist;
                continue;
            }
        }
        if (self.needsService(cpu)) {
            if (try self.servicePendingImpl(cpu, true)) |elapsed| {
                self.tick(elapsed);
                cycles.* +%= elapsed;
                continue;
            }
        }
        const remaining = budget - (cycles.* -% start);
        const deadline = self.nextEventWide(@intCast(@min(remaining, 0xffff)));
        if (self.multicart != null) batch = .{};
        const single = self.irq_delay != 7 or self.irqPending() or self.irq_inflight or self.dma.ready != 0 or self.multicart != null;
        if (cpu.cpsr & 0x20 != 0) {
            try self.runInstructions(cpu, cycles, &batch, deadline, single, true);
        } else {
            try self.runInstructions(cpu, cycles, &batch, deadline, single, false);
        }
    }
}

// A mode switch ends the specialized loop before the next instruction fetch.
fn runInstructions(self: *Self, cpu: anytype, cycles: *u64, batch: *Timing.Batch, deadline: u16, single: bool, comptime thumb: bool) !void {
    batch.barrier = false;
    var view: Timing.View(Self) = .{ .bus = self, .batch = batch };
    outer: while (true) {
        if (!single and self.idle.probe_active == false and
            self.idle.override_addr == Idle.none and self.timing.timing_debt == 0 and self.irq_gather == 0)
        {
            if (try self.runStraight(cpu, cycles, batch, deadline, &view, thumb)) return;
        }
        while (true) {
            // Logical cycle at this instruction boundary; Idle measures the natural
            // poll period/phase from these stamps to wake VCOUNT parks in phase.
            if (self.idle.beforeFast(cpu.r[15], &cpu.r, cycles.*) == .halt) {
                batch.sync(self);
                self.halted = true;
                self.idle.park(self.dot, registers.cycles_per_line);
                return;
            }
            self.traceInstruction(cpu.r[15], cycles.*, cpu.cpsr);
            view.beginInstruction();
            var smc_before: u8 = 0;
            if (self.block_cache) |cache| smc_before = cache.smc_bypass;
            const pc = cpu.r[15];
            var exit_elapsed: ?u8 = null;
            if (comptime !trace_supported) {
                if (!thumb and pc == 0x28) exit_elapsed = try self.fastIrqExit(cpu);
            }
            const elapsed = exit_elapsed orelse (self.executeCpu(cpu, &view, thumb) catch |err| {
                batch.sync(self);
                return err;
            });
            cycles.* +%= elapsed;
            if (smc_before != 0) {
                if (self.block_cache) |cache| {
                    if (!self.fetch_pipe.valid) cache.smc_bypass = 0 else cache.smc_bypass -= 1;
                }
            }
            if (exit_elapsed != null) {
                self.idle.afterFast(0x30, cpu.r[15]);
            } else {
                self.idle.afterFast(pc, cpu.r[15]);
            }
            const irq_committed = self.irq_gather != 0;
            self.commitIrqGather();
            const due = elapsed - view.synced;
            const span = @as(u16, batch.pending) + due;
            if (batch.barrier or single or (irq_committed and self.irqPending()) or self.timing.timing_debt != 0 or
                self.waitClearable(cpu) or (cpu.cpsr & 0x20 != 0) != thumb or span >= deadline)
            {
                // No MMIO/IRQ: deadline already covers every peripheral edge, so
                // only an instruction overrun needs another lookup.
                if (!single and !batch.barrier and span >= deadline) {
                    self.advance(deadline);
                    if (span > deadline) self.tick(span - deadline);
                } else if (span <= 255) {
                    if (span != 0) self.tick(@intCast(span));
                } else {
                    batch.sync(self);
                    self.tick(due);
                }
                batch.pending = 0;
                return;
            }
            batch.pending += due;
            // A vector or other out-of-region instruction can jump into code the
            // straight-line fast paths cover (notably the BIOS IRQ vector returning
            // to an IWRAM handler). Retry them instead of staying in baseline
            // interpretation until the next event barrier.
            const next = cpu.r[15];
            const insn_step: u32 = if (thumb) 2 else 4;
            const from_vector = pc == 0x24 or pc == 0x30;
            if (!single and from_vector and next != pc +% insn_step) {
                const nr = next >> 24;
                if (nr == 2 or nr == 3 or (nr >= 8 and nr <= 13)) continue :outer;
            }
        }
    }
}

const CachedResult = enum { fallback, stop, deadline, io };

/// Fetches the sequential instruction at `pc` through the same timing model as
/// `Timing.View.beginFetch`/`Timing.fetch`, without touching the two-slot
/// opcode pipe (the predecoded block already supplies the opcode). Returns
/// `extra` cycles beyond the core's base count.
inline fn cachedFetch(self: *Self, pc: u32, width: u32) u32 {
    const timing = &self.timing;
    const ahead = pc +% (2 * width);
    // Steady sequential Thumb fetch: the pipeline already tracks `ahead` inside
    // a 128 KiB page of a wait-stated region. This mirrors the generic path
    // below for the dominant game-code banks without the flush/seq_ok checks;
    // a zero credit also covers prefetch-disabled fetches (WAITCNT clears the
    // credit whenever it disables prefetch).
    if (width == 2 and timing.pipeline_active and timing.next_fetch == ahead and (ahead & 0x1ffff) != 0) {
        const region = ahead >> 24;
        if (region == 2 or region == 3 or (region >= 8 and region <= 13)) {
            const next = ahead +% 2;
            const cost: u8 = if (region == 2)
                timing.ewram_wait + 1
            else if (region == 3)
                1
            else
                timing.seq_wait[(region - 8) >> 1];
            const credit = timing.prefetch_credit;
            if (credit == 0) {
                timing.next_fetch = next;
                return @as(u32, cost) - 1;
            }
            if (region == 2 or region == 3) {
                // IWRAM/EWRAM fetches spend credit without accruing it.
                const spent = @min(credit, cost);
                timing.next_fetch = next;
                timing.prefetch_credit = if ((next >> 25) != (ahead >> 25)) 0 else credit - spent;
                const out: u16 = @max(@as(u16, 1), @as(u16, cost) - spent);
                return @as(u32, out) - 1;
            }
            const spent = @min(credit, cost);
            timing.prefetch_credit = credit - spent;
            timing.next_fetch = next;
            if ((next >> 25) != (ahead >> 25)) timing.prefetch_credit = 0;
            if (spent == cost) Timing.prefetchIdle(timing, 1);
            const out: u16 = @max(@as(u16, 1), @as(u16, cost) - spent);
            return @as(u32, out) - 1;
        }
    }
    if (timing.pipeline_active and timing.next_fetch != null and timing.next_fetch.? != ahead) timing.flush();
    const fetch_pc: u32 = if (timing.pipeline_active) ahead else pc;
    const region = fetch_pc >> 24;
    const wide = width == 4;
    const seq_ok = timing.next_fetch == fetch_pc and (fetch_pc & 0x1ffff) != 0;
    var cost: u8 = 1;
    switch (region) {
        2 => cost = if (wide) 2 * timing.ewram_wait + 2 else timing.ewram_wait + 1,
        8...13 => {
            const i = (region - 8) / 2;
            const first = if (seq_ok) timing.seq_wait[i] else timing.first_wait[i];
            cost = if (wide) first + timing.seq_wait[i] else first;
        },
        else => cost = 1,
    }
    const next = fetch_pc +% width;
    if (timing.prefetch_credit == 0) {
        timing.next_fetch = next;
        return @as(u32, cost) - 1;
    }
    if (!seq_ok) timing.prefetch_credit = 0;
    const spent = @min(timing.prefetch_credit, cost);
    timing.prefetch_credit -= spent;
    timing.next_fetch = next;
    if ((next >> 25) != (fetch_pc >> 25)) timing.prefetch_credit = 0;
    if (spent == cost) Timing.prefetchIdle(timing, 1);
    const out: u16 = @max(@as(u16, 1), @as(u16, cost) - spent);
    return @as(u32, out) - 1;
}

fn cachedBlockFresh(cache: *const bcache.Cache, b: *const bcache.Block) bool {
    if (cache.code_epoch == b.code_epoch) return true;
    const w: u32 = if (b.thumb) 2 else 4;
    const last = b.pc +% ((@as(u32, b.len) + 2) * w) - 1;
    const l0 = bcache.Cache.lineIndex(b.pc) orelse return false;
    const l1 = bcache.Cache.lineIndex(last) orelse return false;
    const gen = &cache.line_gen;
    if (gen[l0] != b.gen[0]) return false;
    if (l1 == l0) return true;
    if (gen[l0 + 1] != b.gen[1]) return false;
    if (l1 == l0 + 1) return true;
    if (l1 != l0 + 2) return false;
    return gen[l0 + 2] == b.gen[2];
}

inline fn cachedBlockIdx(pc: u32) usize {
    return @intCast(((pc >> 1) ^ (pc >> 10) ^ (pc >> 19)) & (bcache.entry_count - 1));
}

/// Compiles a Thumb basic block; the cache path is Thumb-only by design.
noinline fn compileCachedBlock(self: *Self, cache: *bcache.Cache, idx: usize, pc: u32) ?*bcache.Block {
    const region = pc >> 24;
    const w: u32 = 2;
    const ram = region == 2 or region == 3;
    if (!ram) {
        // Special cartridges route ROM fetches through side-effecting readers;
        // keep those on the baseline fetch path.
        if (self.matrix != null or self.vfame != null or self.multicart != null) {
            return null;
        }
    }
    const region_end: u32 = if (ram) (if (region == 2) @as(u32, 0x02040000) else 0x03008000) else ((region + 1) << 24);
    var tmp: bcache.Block = .{};
    var n: usize = 0;
    var p = pc;
    while (n < bcache.max_ops) {
        if ((p >> 24) != region) break;
        if (p == self.idle.loop_addr) break;
        if (self.idle.extra_count != 0 and self.idle.isArmed(p)) break;
        const raw_opt: ?u32 = if (self.linear(u16, p)) |v| @as(u32, v) else null;
        if (raw_opt == null) {
            break;
        }
        const raw: u32 = raw_opt.?;
        const op_opt: ?bcache.Op = bcache.decodeThumb(p, @truncate(raw));
        if (op_opt == null) {
            break;
        }
        const op = op_opt.?;
        tmp.ops[n] = op;
        cache.block_raw[idx][n] = raw;
        n += 1;
        p += w;
        if (bcache.isBranch(op.tag)) break;
    }
    if (n == 0) {
        const b = &cache.entries[idx];
        b.* = .{};
        b.pc = pc;
        b.thumb = true;
        b.ram = ram;
        b.idle_loop = self.idle.loop_addr;
        b.idle_extra = self.idle.extra_count;
        b.code_epoch = cache.code_epoch;
        if (ram) {
            const l0 = bcache.Cache.lineIndex(pc) orelse return null;
            const l1 = bcache.Cache.lineIndex(pc +% 2 * w - 1) orelse return null;
            if (l1 < l0 or l1 - l0 > 1) return null;
            cache.markCode(pc, 2 * w);
            var l = l0;
            while (l <= l1) : (l += 1) {
                b.gen[l - l0] = cache.line_gen[l];
            }
        }
        return null;
    }
    var tail0: u32 = 0;
    var tail1: u32 = 0;
    if (ram) {
        // The two prefetched tail instructions are part of the protected range:
        // writes to them must rebuild the block even though they are not ops.
        if (p +% 2 * w > region_end) return null;
        tail0 = self.linear(u16, p) orelse return null;
        tail1 = self.linear(u16, p +% w) orelse return null;
    }
    tmp.pc = pc;
    tmp.len = @intCast(n);
    tmp.thumb = true;
    tmp.ram = ram;
    tmp.idle_loop = self.idle.loop_addr;
    tmp.idle_extra = self.idle.extra_count;
    tmp.code_epoch = cache.code_epoch;
    tmp.tail0 = tail0;
    tmp.tail1 = tail1;
    if (ram) {
        const last = pc +% ((@as(u32, @intCast(n)) + 2) * w) - 1;
        const l0 = bcache.Cache.lineIndex(pc) orelse return null;
        const l1 = bcache.Cache.lineIndex(last) orelse return null;
        if (l1 < l0 or l1 - l0 > 2) return null;
        cache.markCode(pc, (@as(u32, @intCast(n)) + 2) * w);
        var l = l0;
        while (l <= l1) : (l += 1) {
            tmp.gen[l - l0] = cache.line_gen[l];
        }
    }
    const b = &cache.entries[idx];
    b.* = tmp;
    return b;
}

fn cachedBlockAt(self: *Self, cache: *bcache.Cache, pc: u32) ?*bcache.Block {
    if (cache.smc_bypass != 0) return null;
    const region = pc >> 24;
    if (!(region == 2 or region == 3 or (region >= 8 and region <= 13))) return null;
    if (pc == self.idle.loop_addr or (self.idle.extra_count != 0 and self.idle.isArmed(pc))) return null;
    const idx = cachedBlockIdx(pc);
    const b = &cache.entries[idx];
    if (b.pc == pc and b.thumb and
        b.idle_loop == self.idle.loop_addr and b.idle_extra == self.idle.extra_count)
    {
        if (!b.ram or cachedBlockFresh(cache, b)) {
            if (b.len != 0) return b;
            return null; // negative entry: first instruction is not cacheable
        }
    }
    return self.compileCachedBlock(cache, idx, pc);
}

/// Executes predecoded Thumb blocks until the deadline, a probe/guard exit, or
/// an instruction/data address that must go through the baseline decoder.
inline fn cachedAluTag(tag: bcache.Tag) bool {
    return switch (tag) {
        .shift_imm, .addsub, .mov_imm, .cmp_imm, .add_imm, .sub_imm, .alu8, .hi, .load_addr_pc, .load_addr_sp, .sp_adjust, .bl_prefix => true,
        else => false,
    };
}

fn runCachedStraight(self: *Self, cpu: anytype, view: *Timing.View(Self), batch: *Timing.Batch, cyc: *u64, dl: *u16, io_span: *u16) CachedResult {
    const bc = self.blockCacheFor() orelse {
        return .fallback;
    };
    const w: u32 = 2;
    var pending: u16 = batch.pending;
    var cycles_here = cyc.*;
    defer cyc.* = cycles_here;
    const deadline = dl.*;
    var pc = cpu.r[15];
    outer: while (true) {
        const b = self.cachedBlockAt(bc, pc) orelse {
            batch.pending = pending;
            return .fallback;
        };
        // Cached ops bypass the two-slot opcode pipe; a normal exit leaves it
        // invalid so the baseline reloads from live memory (SMC exits rebuild it).
        self.fetch_pipe.valid = false;
        self.cpu_thumb = true;
        view.thumb = true;
        var i: usize = 0;
        while (i < b.len) : (i += 1) {
            // Run the block's consecutive register-only ALU ops without the
            // per-op view/store bookkeeping; memory and control ops drop to
            // the full path below.
            {
                var j = i;
                while (j < b.len) : (j += 1) {
                    const op0 = b.ops[j];
                    if (!cachedAluTag(op0.tag)) break;
                    self.traceInstruction(pc, cycles_here, cpu.cpsr);
                    const fetch_extra: u32 = self.cachedFetch(pc, w);
                    cpu.r[15] = pc +% w;
                    var base: u8 = 1;
                    switch (op0.tag) {
                        .shift_imm => {
                            const kind: u2 = @intCast(op0.imm >> 8);
                            ArmOps.thumbShiftImmOp(cpu, op0.a, op0.b, kind, op0.imm & 31);
                        },
                        .addsub => ArmOps.thumbAddSubOp(cpu, op0.a, op0.b, op0.c, (op0.imm & 1) != 0, (op0.imm & 2) != 0),
                        .mov_imm => cpu.r[op0.a] = ArmOps.nz(cpu, op0.imm),
                        .cmp_imm => _ = ArmOps.add(cpu, cpu.r[op0.a], ~op0.imm, true, true),
                        .add_imm => cpu.r[op0.a] = ArmOps.add(cpu, cpu.r[op0.a], op0.imm, false, true),
                        .sub_imm => cpu.r[op0.a] = ArmOps.add(cpu, cpu.r[op0.a], ~op0.imm, true, true),
                        .alu8 => base = ArmOps.thumbAluLowOp(cpu, op0.a, op0.b, @intCast(op0.imm)),
                        .hi => ArmOps.thumbHiOp(cpu, op0.a, op0.b, op0.imm, pc +% 4),
                        .load_addr_pc => cpu.r[op0.a] = op0.imm,
                        .load_addr_sp => cpu.r[op0.a] = cpu.r[13] +% op0.imm,
                        .sp_adjust => cpu.r[13] = if (op0.a != 0) cpu.r[13] -% op0.imm else cpu.r[13] +% op0.imm,
                        .bl_prefix => cpu.r[14] = pc +% 4 +% op0.imm,
                        else => unreachable,
                    }
                    const internal: u8 = if (base > 1) base - 1 else 0;
                    if (internal != 0) {
                        if (self.timing.prefetch_enabled) {
                            Timing.prefetchIdle(&self.timing, internal);
                        } else {
                            self.timing.next_fetch = null;
                            self.timing.prefetch_credit = 0;
                        }
                    }
                    const total = fetch_extra + base;
                    std.debug.assert(total <= 255);
                    const elapsed: u8 = @intCast(@min(total, 255));
                    cycles_here +%= elapsed;
                    const span: u16 = pending + @as(u16, elapsed);
                    if (span >= deadline) {
                        const d = deadline;
                        cpu.r[15] = pc +% w;
                        self.cpu_fallthrough = pc +% w;
                        self.advance(d);
                        if (span > d) self.tick(span - d);
                        batch.pending = 0;
                        return .deadline;
                    }
                    pending = span;
                    pc += w;
                }
                i = j;
                if (i >= b.len) {
                    cpu.r[15] = pc;
                    break;
                }
            }
            const op = b.ops[i];
            const opc = pc;
            const next = pc +% w;
            // View.access() syncs `batch.pending`; make the block's local
            // pending counter visible before any data access can consult it.
            batch.pending = pending;
            var data_addr: u32 = 0;
            switch (op.tag) {
                .ldr_lit => {
                    data_addr = op.imm;
                },
                .mem_reg, .mem_imm, .mem_sp => {
                    data_addr = if (op.tag == .mem_sp)
                        cpu.r[13] +% op.imm
                    else if (op.tag == .mem_imm)
                        cpu.r[op.c] +% op.imm
                    else
                        cpu.r[op.c] +% cpu.r[@as(usize, op.imm)];
                },
                .block => {
                    // Stack/RAM block transfers only; keep every beat away
                    // from IO and the region edges so no beat syncs the batch.
                    const base_addr = cpu.r[op.a];
                    const rr = base_addr >> 24;
                    if ((rr != 2 and rr != 3) or base_addr < 0x02000040 or base_addr >= 0x03ffffc0) {
                        batch.pending = pending;
                        return .fallback;
                    }
                },
                .bx => {
                    // An ARM target switches ISA and must go through the
                    // baseline step (which restores CPSR.T and refills).
                    const v: u32 = if (op.a == 15) opc +% 4 else cpu.r[op.a];
                    if (v & 1 == 0) {
                        batch.pending = pending;
                        return .fallback;
                    }
                },
                else => {},
            }
            self.traceInstruction(pc, cycles_here, cpu.cpsr);
            // Fetch timing for this instruction (same as beginFetch + timing.fetch).
            const fetch_extra: u32 = self.cachedFetch(pc, w);
            view.fallthrough = next;
            view.thumb = true;
            view.data_count = 0;
            view.synced = 0;
            view.extra = fetch_extra;
            cpu.r[15] = next;
            self.cpu_fallthrough = next;
            self.cpu_thumb = true;
            var base: u8 = 1;
            var control = false;
            var target: u32 = next;
            var reuse_ok = true;
            switch (op.tag) {
                .shift_imm => {
                    const kind: u2 = @intCast(op.imm >> 8);
                    ArmOps.thumbShiftImmOp(cpu, op.a, op.b, kind, op.imm & 31);
                },
                .addsub => ArmOps.thumbAddSubOp(cpu, op.a, op.b, op.c, (op.imm & 1) != 0, (op.imm & 2) != 0),
                .mov_imm => cpu.r[op.a] = ArmOps.nz(cpu, op.imm),
                .cmp_imm => _ = ArmOps.add(cpu, cpu.r[op.a], ~op.imm, true, true),
                .add_imm => cpu.r[op.a] = ArmOps.add(cpu, cpu.r[op.a], op.imm, false, true),
                .sub_imm => cpu.r[op.a] = ArmOps.add(cpu, cpu.r[op.a], ~op.imm, true, true),
                .alu8 => base = ArmOps.thumbAluLowOp(cpu, op.a, op.b, @intCast(op.imm)),
                .hi => ArmOps.thumbHiOp(cpu, op.a, op.b, op.imm, opc +% 4),
                .ldr_lit => {
                    cpu.r[op.a] = ArmOps.word(view, data_addr);
                    base = 3;
                },
                .mem_reg, .mem_imm, .mem_sp => {
                    const kind: u3 = @intCast(op.a);
                    _ = ArmOps.transfer(cpu, view, kind, op.b, data_addr);
                    base = if (kind >= 3) 3 else 2;
                },
                .load_addr_pc => cpu.r[op.a] = op.imm,
                .load_addr_sp => cpu.r[op.a] = cpu.r[13] +% op.imm,
                .b_cond => {
                    if (ArmOps.cond(cpu, @intCast(op.a))) {
                        base = 3;
                        if (op.imm != next) {
                            control = true;
                            target = op.imm;
                            reuse_ok = true;
                        }
                    }
                },
                .b_uncond => {
                    base = 3;
                    control = true;
                    target = op.imm;
                    reuse_ok = op.imm != next;
                },
                .bl_prefix => cpu.r[14] = opc +% 4 +% op.imm,
                .bl_suffix => {
                    const t = (cpu.r[14] +% op.imm) & 0xfffffffe;
                    cpu.r[14] = opc +% 3;
                    base = 3;
                    // The baseline decoder treats BL as a branch even when the
                    // target is the fallthrough, so it still pays the refill.
                    control = true;
                    target = t;
                    reuse_ok = t != next;
                },
                .sp_adjust => cpu.r[13] = if (op.a != 0) cpu.r[13] -% op.imm else cpu.r[13] +% op.imm,
                .block => {
                    base = ArmOps.thumbBlockOp(cpu, view, op.a, @truncate(op.imm), op.b != 0, op.c & 1 != 0, op.c & 2 != 0, op.c & 4 != 0);
                    const list: u16 = if (op.imm == 0) 0x8000 else @truncate(op.imm);
                    if (op.b != 0 and list & 0x8000 != 0) {
                        const t = cpu.r[15] & 0xfffffffe;
                        // POP with the R bit loading PC (0xbdxx) is a branch in
                        // the baseline decoder even at the fallthrough, so it
                        // always refills; the empty-list POP (0xbc00) is not a
                        // branch and refills only when PC moves elsewhere.
                        const pop_pc = op.a == 13 and op.imm & 0x8000 != 0;
                        if (pop_pc or t != next) {
                            control = true;
                            target = t;
                            reuse_ok = !pop_pc or t != next;
                        }
                    }
                },
                .bx => {
                    const v: u32 = if (op.a == 15) opc +% 4 else cpu.r[op.a];
                    base = 3;
                    control = true;
                    target = v & 0xfffffffe;
                    reuse_ok = target != next;
                },
                .hi_pc => {
                    const bval: u32 = if (op.a == 15) opc +% 4 else cpu.r[op.a];
                    switch (op.b) {
                        0 => {
                            const t = (opc +% 4 +% bval) & 0xfffffffe;
                            base = 3;
                            // High-register ADD/MOV PC is a branch in the
                            // baseline decoder; it refills even at fallthrough.
                            control = true;
                            target = t;
                            reuse_ok = t != next;
                        },
                        1 => {
                            base = 1;
                            _ = ArmOps.add(cpu, opc +% 4, ~bval, true, true);
                        },
                        else => {
                            const t = bval & 0xfffffffe;
                            base = 3;
                            control = true;
                            target = t;
                            reuse_ok = t != next;
                        },
                    }
                },
            }
            if (control) {
                cpu.r[15] = target;
                view.extra += self.timing.refillFast(target, w, reuse_ok, self.timing.prefetch_enabled);
                self.fetch_pipe.valid = false;
                const total = view.extra + base;
                std.debug.assert(total <= 255);
                const elapsed: u8 = @intCast(@min(total, 255));
                cycles_here +%= elapsed;
                self.idle.afterFast(opc, target);
                const span: u16 = pending + @as(u16, elapsed);
                if (span >= deadline) {
                    const d = deadline;
                    self.advance(d);
                    if (span > d) self.tick(span - d);
                    batch.pending = 0;
                    return .deadline;
                }
                pending = span;
                if (self.idle.probe_active or self.idle.override_addr != Idle.none) {
                    batch.pending = pending;
                    return .stop;
                }
                const tr = target >> 24;
                if (!(tr == 2 or tr == 3 or (tr >= 8 and tr <= 13)) or target == self.idle.loop_addr or
                    (self.idle.extra_count != 0 and self.idle.isArmed(target)))
                {
                    batch.pending = pending;
                    return .stop;
                }
                pc = target;
                continue :outer;
            }
            // Sequential instruction: mirror executeMode's internal-cycle
            // prefetch handling and View's data-access billing (done above).
            const dc: u8 = @intCast(view.data_count);
            const internal: u8 = if (base > dc + 1) base - (dc + 1) else 0;
            if (internal != 0) {
                if (self.timing.prefetch_enabled) {
                    Timing.prefetchIdle(&self.timing, internal);
                } else {
                    self.timing.next_fetch = null;
                    self.timing.prefetch_credit = 0;
                }
            }
            const total = view.extra + base;
            std.debug.assert(total <= 255);
            const elapsed: u8 = @intCast(@min(total, 255));
            cycles_here +%= elapsed;
            if (batch.barrier) {
                // The data access settled prior pending cycles and marked the
                // batch barrier; charge what remains of this instruction and
                // let runStraight decide whether execution can continue.
                const due: u16 = elapsed - view.synced;
                if (due != 0) self.tick(due);
                batch.pending = 0;
                pending = 0;
                io_span.* = due;
                return .io;
            }
            const span: u16 = pending + @as(u16, elapsed);
            if (bc.smc_bypass != 0) {
                // A store in this block hit cached code. Baseline would still retire the
                // two instructions already latched in the fetch pipe; rebuild that pipe
                // from the block's old opcodes, then let baseline consume it before the
                // cache is consulted again.
                const braw = &bc.block_raw[cachedBlockIdx(b.pc)];
                const cur_raw: u32 = if (i + 1 < b.len) braw[i + 1] else b.tail0;
                const foll_raw: u32 = if (i + 2 < b.len) braw[i + 2] else if (i + 1 < b.len) b.tail0 else b.tail1;
                self.fetch_pipe = .{ .current = cur_raw, .following = foll_raw, .addr = next, .width = w, .valid = true };
                bc.smc_bypass = 2;
                if (span >= deadline) {
                    const d = deadline;
                    self.advance(d);
                    if (span > d) self.tick(span - d);
                    batch.pending = 0;
                    return .deadline;
                }
                batch.pending = span;
                return .fallback;
            }
            if (span >= deadline) {
                const d = deadline;
                self.advance(d);
                if (span > d) self.tick(span - d);
                batch.pending = 0;
                return .deadline;
            }
            pending = span;
            pc = next;
        }
        // Block exhausted without a branch (max length or an unsupported
        // following instruction): keep chaining at the next PC.
        pc = cpu.r[15];
    }
}

/// Straight-line segment for ARM or Thumb code in RAM/ROM: accumulates cycles
/// and span in locals, runs predecoded Thumb blocks where possible, and falls
/// back to the baseline decoder for unsupported instructions or non-RAM data
/// addresses. Returns true when `runInstructions` must return.
fn runStraight(self: *Self, cpu: anytype, cycles: *u64, batch: *Timing.Batch, deadline: u16, view: *Timing.View(Self), comptime thumb: bool) !bool {
    var cyc = cycles.*;
    var dl = deadline;
    var allow_cache = true;
    const pc_step: u32 = if (thumb) 2 else 4;
    const thumb_bit: u32 = if (thumb) 0x20 else 0;
    // Idle loop entries only change between straight-line runs, never inside a
    // simple fallthrough, so these stay hoisted for the whole invocation.
    const idle_loop = self.idle.loop_addr;
    const idle_extra = self.idle.extra_count != 0;
    var pc = cpu.r[15];
    var io_span: u16 = 0;
    var budget_exit = false;
    outer: while (true) {
        const start_region = pc >> 24;
        if (start_region == 2 or start_region == 3) _ = self.blockCacheFor();
        budget_exit = false;
        if (comptime !thumb) {
            switch (fastcore.runArm(self, cpu, &cyc, batch, dl, pc)) {
                .fallthrough => {
                    pc = cpu.r[15];
                    // A tail instruction may already have crossed the deadline;
                    // settle before letting the target execute.
                    if (batch.pending >= dl) {
                        cycles.* = cyc;
                        self.advance(dl);
                        if (batch.pending > dl) self.tick(batch.pending - dl);
                        batch.pending = 0;
                        return true;
                    }
                },
                .stop, .io => {
                    if (batch.pending >= dl) {
                        cycles.* = cyc;
                        self.advance(dl);
                        if (batch.pending > dl) self.tick(batch.pending - dl);
                        batch.pending = 0;
                        return true;
                    }
                    if (batch.pending != 0) {
                        self.tick(batch.pending);
                        batch.pending = 0;
                    }
                    cycles.* = cyc;
                    return true;
                },
                .budget => {
                    budget_exit = true;
                    pc = cpu.r[15];
                    // The fast core stopped because it reached the deadline;
                    // settle it here instead of retiring another instruction on
                    // the slow interpreter, which would delay the event by one.
                    if (batch.pending >= dl) {
                        cycles.* = cyc;
                        self.advance(dl);
                        if (batch.pending > dl) self.tick(batch.pending - dl);
                        batch.pending = 0;
                        return true;
                    }
                },
            }
        } else {
            var dl_next: u16 = dl;
            const tres = fastcore.runThumb(self, cpu, &cyc, batch, dl, pc, &io_span, &dl_next);
            dl = dl_next;
            switch (tres) {
                .fallthrough => {
                    pc = cpu.r[15];
                    if (batch.pending >= dl) {
                        cycles.* = cyc;
                        self.advance(dl);
                        if (batch.pending > dl) self.tick(batch.pending - dl);
                        batch.pending = 0;
                        return true;
                    }
                },
                .stop => {
                    if (batch.pending >= dl) {
                        cycles.* = cyc;
                        self.advance(dl);
                        if (batch.pending > dl) self.tick(batch.pending - dl);
                        batch.pending = 0;
                        return true;
                    }
                    if (batch.pending != 0) {
                        self.tick(batch.pending);
                        batch.pending = 0;
                    }
                    cycles.* = cyc;
                    return true;
                },
                .budget => {
                    pc = cpu.r[15];
                    if (batch.pending >= dl) {
                        cycles.* = cyc;
                        self.advance(dl);
                        if (batch.pending > dl) self.tick(batch.pending - dl);
                        batch.pending = 0;
                        return true;
                    }
                },
                .io => {
                    // The fast core executed an IO read, settled its bus beat and
                    // charged the instruction. Continue straight-line execution if
                    // the machine is still quiet, exactly like the barrier path.
                    if (io_span < dl and self.straightContinuable(cpu, thumb_bit) and
                        !self.idle.probe_active and self.idle.override_addr == Idle.none)
                    {
                        const next_dl = self.nextEventWide(dl - io_span);
                        if (next_dl != 0) {
                            dl = next_dl;
                            batch.barrier = false;
                            cycles.* = cyc;
                            pc = cpu.r[15];
                            continue :outer;
                        }
                    }
                    cycles.* = cyc;
                    return true;
                },
            }
        }
        const region = pc >> 24;
        if (!(region == 2 or region == 3 or (region >= 8 and region <= 13)) or pc == idle_loop or
            (idle_extra and self.idle.isArmed(pc)) or self.idle.probe_active or self.idle.override_addr != Idle.none)
        {
            cycles.* = cyc;
            return false;
        }
        // Pre-decoded basic-block path. Runs whole blocks (ending branch
        // included) with local timing/deadline accounting, dropping to the
        // baseline instruction below only for instructions it can't represent
        // or a runtime non-RAM data address.
        if (thumb and allow_cache and !self.dma.takeover_valid and (self.block_cache == null or self.block_cache.?.smc_bypass == 0)) {
            const cres = self.runCachedStraight(cpu, view, batch, &cyc, &dl, &io_span);
            switch (cres) {
                .deadline => {
                    cycles.* = cyc;
                    return true;
                },
                .stop => {
                    cycles.* = cyc;
                    return false;
                },
                .io => {
                    if (io_span < dl and self.straightContinuable(cpu, thumb_bit) and
                        !self.idle.probe_active and self.idle.override_addr == Idle.none)
                    {
                        const next_dl = self.nextEventWide(dl - io_span);
                        if (next_dl != 0) {
                            dl = next_dl;
                            batch.barrier = false;
                            cycles.* = cyc;
                            pc = cpu.r[15];
                            continue :outer;
                        }
                    }
                    cycles.* = cyc;
                    return true;
                },
                .fallback => {
                    allow_cache = false;
                    pc = cpu.r[15];
                    continue :outer;
                },
            }
        }
        // One baseline instruction retires the instruction the block cache
        // refused; the outer loop then retries the cache at the next PC
        // instead of interpreting the rest of the straight-line run.
        const single_baseline = if (comptime thumb)
            (!allow_cache or self.dma.takeover_valid or (self.block_cache != null and self.block_cache.?.smc_bypass != 0))
        else
            !budget_exit;
        allow_cache = true;
        // A sequential, side-effect-free instruction stays in this inner loop
        // without re-deriving the region or idle entry guards from scratch: the
        // next PC only needs the region end and the hoisted idle addresses.
        const limit: u32 = if (region == 2 or region == 3) 0x04000000 else 0x0e000000;
        while (true) {
            self.traceInstruction(cpu.r[15], cyc, cpu.cpsr);
            view.beginInstruction();
            var smc_before: u8 = 0;
            if (self.block_cache) |cache| smc_before = cache.smc_bypass;
            const elapsed = self.executeCpu(cpu, view, thumb) catch |err| {
                cycles.* = cyc;
                batch.sync(self);
                return err;
            };
            cyc +%= elapsed;
            const next = cpu.r[15];
            // Consume the two-instruction old-prefetch window after a store that
            // hit cached code; a refill/branch invalidates the pipe and ends it.
            if (smc_before != 0) {
                if (self.block_cache) |cache| {
                    if (!self.fetch_pipe.valid) cache.smc_bypass = 0 else cache.smc_bypass -= 1;
                }
            }
            const simple = next == pc +% pc_step and !view.branch and (cpu.cpsr & 0x20) == thumb_bit and
                !batch.barrier and view.synced == 0 and self.timing.timing_debt == 0 and self.irq_gather == 0 and
                !view.swi_return;
            if (simple) {
                const span = @as(u16, batch.pending) + elapsed;
                batch.pending = @intCast(span);
                if (span < dl) {
                    if (single_baseline) {
                        cycles.* = cyc;
                        pc = next;
                        continue :outer;
                    }
                    if (next >= limit or next == idle_loop or (idle_extra and self.idle.isArmed(next))) {
                        cycles.* = cyc;
                        return false;
                    }
                    pc = next;
                    continue;
                }
                cycles.* = cyc;
                // Deadline reached by a plain sequential instruction.
                self.advance(dl);
                if (span > dl) self.tick(span - dl);
                batch.pending = 0;
                return true;
            }
            // A control-flow change, I/O barrier, timing debt or IRQ gather ends
            // the block. Branches/calls/returns with no MMIO/IRQ/debt side effect
            // stay in the loop, accumulating cycles locally; the next pass
            // re-checks the target region and idle-loop guards. Coarse block
            // executor: events settle only at the deadline or when an instruction
            // touches bus/IRQ.
            self.idle.afterFast(pc, next);
            const irq_committed = self.irq_gather != 0;
            self.commitIrqGather();
            const due = elapsed - view.synced;
            const span = @as(u16, batch.pending) + due;
            if (batch.barrier) {
                // The MMIO access already settled prior batch work in `access`.
                // Charge this instruction's own cycles; if the write left the
                // machine quiescent, keep running straight-line code in place
                // instead of paying a scheduler round trip for every IO store.
                if (span <= 255) {
                    if (span != 0) self.tick(@intCast(span));
                } else {
                    batch.sync(self);
                    self.tick(due);
                }
                batch.pending = 0;
                if (span < dl and !view.swi_return and self.straightContinuable(cpu, thumb_bit) and
                    !self.idle.probe_active and self.idle.override_addr == Idle.none)
                {
                    const next_dl = self.nextEventWide(dl - span);
                    if (next_dl != 0) {
                        dl = next_dl;
                        batch.barrier = false;
                        cycles.* = cyc;
                        pc = cpu.r[15];
                        continue :outer;
                    }
                }
                cycles.* = cyc;
                return true;
            }
            if ((irq_committed and self.irqPending()) or self.timing.timing_debt != 0 or
                self.waitClearable(cpu) or (cpu.cpsr & 0x20) != thumb_bit or span >= dl)
            {
                if (span >= dl) {
                    self.advance(dl);
                    if (span > dl) self.tick(span - dl);
                } else if (span <= 255) {
                    if (span != 0) self.tick(@intCast(span));
                } else {
                    batch.sync(self);
                    self.tick(due);
                }
                batch.pending = 0;
                cycles.* = cyc;
                return true;
            }
            if (!batch.barrier and !irq_committed and view.synced == 0 and !view.swi_return and
                !self.idle.probe_active and self.idle.override_addr == Idle.none)
            {
                batch.pending = @intCast(span);
                cycles.* = cyc;
                pc = next;
                continue :outer;
            }
            batch.pending = @intCast(span);
            cycles.* = cyc;
            return false;
        }
    }
}

/// True when an MMIO barrier instruction left nothing for `runUntil`'s
/// scheduler round (DMA, IRQ, wait state, halt, mode switch) to service, so
/// the straight-line loop may keep executing from the next instruction.
pub inline fn straightContinuable(self: *const Self, cpu: anytype, thumb_bit: u32) bool {
    return self.timing.timing_debt == 0 and !cpu.irq_unmasked and !self.stopped and
        self.dma.ready == 0 and self.pending == null and self.wait_mask == null and
        self.irq_delay == 7 and !self.irq_inflight and !self.halted and !self.irqPending() and
        self.irq_gather == 0 and self.multicart == null and (cpu.cpsr & 0x20) == thumb_bit;
}

/// Executes one instruction or wait step; returns the CPU cycles consumed.
/// Costs above 255 are capped, the excess carried as timing debt.
pub fn step(self: *Self, cpu: anytype) !u8 {
    if (try self.servicePending(cpu)) |elapsed| {
        self.tick(elapsed);
        return elapsed;
    }
    return self.stepCpu(cpu);
}

// The real SWI epilogue leaves MOV r2,#4 on the protected BIOS bus.
const swi_prefetch = 0xe3a02004;

/// Executes exactly one CPU instruction, never servicing a wait event, and
/// returns its cost in CPU cycles capped at 255.
pub fn stepCpu(self: *Self, cpu: anytype) !u8 {
    var view: Timing.View(Self) = .{ .bus = self };
    const elapsed = try self.executeCpu(cpu, &view, null);
    if (elapsed > view.synced) self.tick(elapsed - view.synced);
    self.commitIrqGather();
    return elapsed;
}

inline fn executeCpu(self: *Self, cpu: anytype, view: *Timing.View(Self), comptime mode: ?bool) !u8 {
    const pc = cpu.r[15];
    const elapsed = try view.executeMode(cpu, mode);
    if (pc < 0x4000 and cpu.r[15] >= 0x4000) {
        // Preserve the fetch stage on BIOS exit. Our synthetic IRQ stub
        // dispatches to the handler and returns without the real epilogue.
        self.bios_prefetch = if (self.firmware != null)
            self.read32(pc + if (view.thumb) @as(u32, 4) else 8)
        else if (pc == 0x24)
            0xe25ef004 // IRQ handler entry
        else
            0xe55ec002; // IRQ return
    }
    return elapsed;
}

/// Direct 32-bit read for HLE BIOS transfers from EWRAM/IWRAM.
inline fn transferRead32(self: *const Self, addr: u32) u32 {
    const a = addr & ~@as(u32, 3);
    if (a >> 24 == 2) return std.mem.readInt(u32, self.ewram[(a & 0x3ffff)..][0..4], .little);
    return std.mem.readInt(u32, self.iwram[(a & 0x7fff)..][0..4], .little);
}

/// Direct 16-bit read for HLE BIOS transfers from EWRAM/IWRAM.
inline fn transferRead16(self: *const Self, addr: u32) u16 {
    const a = addr & ~@as(u32, 1);
    if (a >> 24 == 2) return std.mem.readInt(u16, self.ewram[(a & 0x3ffff)..][0..2], .little);
    return std.mem.readInt(u16, self.iwram[(a & 0x7fff)..][0..2], .little);
}

inline fn transferWrite16Vram(self: *Self, addr: u32, v: u16) void {
    const a = addr & ~@as(u32, 1);
    const offset = self.videoOffset(a) orelse {
        self.writeByte(a, @truncate(v));
        self.writeByte(a + 1, @truncate(v >> 8));
        return;
    };
    if (offset < 0x17fff and self.videoOffset(a + 1) == offset + 1) {
        self.video_cache.vramWriteHalf(&self.vram, offset, v);
    } else {
        self.writeByte(a, @truncate(v));
        self.writeByte(a + 1, @truncate(v >> 8));
    }
}

/// Direct halfword store for HLE BIOS transfers into EWRAM/IWRAM/VRAM/OAM,
/// mirroring write16's fetch-pipe invalidation, code-write notes and cache
/// updates for those regions.
inline fn transferWrite16(self: *Self, addr: u32, v: u16) void {
    if (!self.dma.cpu_write) self.fetch_pipe.valid = false;
    const region = addr >> 24;
    const a = addr & ~@as(u32, 1);
    if (region == 2) {
        self.noteCodeWrite(a, 1);
        self.ewram[a & 0x3ffff] = @truncate(v);
        self.noteCodeWrite(a + 1, 1);
        self.ewram[(a + 1) & 0x3ffff] = @truncate(v >> 8);
        return;
    }
    if (region == 3) {
        self.noteCodeWrite(a, 1);
        self.iwram[a & 0x7fff] = @truncate(v);
        self.noteCodeWrite(a + 1, 1);
        self.iwram[(a + 1) & 0x7fff] = @truncate(v >> 8);
        return;
    }
    if (region == 6) {
        self.transferWrite16Vram(a, v);
        return;
    }
    self.video_cache.oamWrite(&self.oam[a & 0x3ff], @truncate(v));
    self.video_cache.oamWrite(&self.oam[(a + 1) & 0x3ff], @truncate(v >> 8));
}

/// Direct word store for HLE BIOS transfers into EWRAM/IWRAM/VRAM/OAM,
/// mirroring write32 -> write16 -> writeByte side effects in that order.
inline fn transferWrite32(self: *Self, addr: u32, v: u32) void {
    if (!self.dma.cpu_write) self.fetch_pipe.valid = false;
    const region = addr >> 24;
    const a = addr & ~@as(u32, 3);
    if (region == 2) {
        inline for (0..4) |i| {
            const ba = a + @as(u32, @intCast(i));
            self.noteCodeWrite(ba, 1);
            self.ewram[ba & 0x3ffff] = @truncate(v >> @intCast(i * 8));
        }
        return;
    }
    if (region == 3) {
        inline for (0..4) |i| {
            const ba = a + @as(u32, @intCast(i));
            self.noteCodeWrite(ba, 1);
            self.iwram[ba & 0x7fff] = @truncate(v >> @intCast(i * 8));
        }
        return;
    }
    if (region == 6) {
        self.transferWrite16Vram(a, @truncate(v));
        self.transferWrite16Vram(a + 2, @truncate(v >> 16));
        return;
    }
    inline for (0..4) |i| {
        self.video_cache.oamWrite(&self.oam[(a + @as(u32, @intCast(i))) & 0x3ff], @truncate(v >> @intCast(i * 8)));
    }
}

/// Fast path for the dominant HLE BIOS transfers (CpuSet/CpuFastSet between
/// EWRAM/IWRAM and EWRAM/IWRAM/VRAM/OAM). Returns the same clocks as
/// Transfer.advance, or null when the shape needs the generic implementation.
fn advanceTransferFast(self: *Self, t: *bios.Transfer) ?u8 {
    if (self.matrix != null) return null;
    const width = t.width;
    if (width != 2 and width != 4) return null;
    if (t.fast and width != 4) return null;
    const count: u32 = @min(t.remaining, 8);
    if (count == 0) return null;
    const src_region = t.src >> 24;
    const dst_region = t.dst >> 24;
    if (src_region != 2 and src_region != 3) return null;
    if (dst_region != 2 and dst_region != 3 and dst_region != 6 and dst_region != 7) return null;
    const span = (count - 1) * width;
    if ((t.src +% span) >> 24 != src_region) return null;
    if ((t.dst +% span) >> 24 != dst_region) return null;
    // Non-ROM regions charge the same cost regardless of sequential order.
    const src_cost: u32 = if (t.fill == null) self.timing.cost(t.src, width, false) else 0;
    const dst_cost: u32 = self.timing.cost(t.dst, width, false);
    const loops: u16 = if (t.fast) 1 else @intCast(count);
    var cycles: u16 = loops * @as(u16, if (t.fill == null) 7 else 5);
    cycles +%= @intCast(count * (src_cost + dst_cost));
    if (t.fast) {
        var words: [8]u32 = undefined;
        for (0..count) |i| {
            words[i] = t.fill orelse self.transferRead32(t.src);
            t.src +%= 4;
        }
        for (0..count) |i| {
            self.transferWrite32(t.dst, words[i]);
            t.dst +%= 4;
        }
    } else if (width == 4) {
        var i: u32 = 0;
        while (i < count) : (i += 1) {
            const value = t.fill orelse self.transferRead32(t.src);
            self.transferWrite32(t.dst, value);
            t.src +%= 4;
            t.dst +%= 4;
        }
    } else {
        var i: u32 = 0;
        while (i < count) : (i += 1) {
            const raw = t.fill orelse transferRead16(self, t.src);
            const value: u16 = @truncate(if (t.src & 1 != 0) raw >> 8 else raw);
            self.transferWrite16(t.dst, value);
            t.src +%= 2;
            t.dst +%= 2;
        }
    }
    t.remaining -= count;
    self.timing.timing_debt += cycles -| 255;
    return @intCast(@min(cycles, 255));
}

/// Firmware-less IRQ entry stub shortcut. The synthetic BIOS vector at
/// 0x18 runs `push {r0-r3,r12,lr}; mov r0,#0x04000000; mov lr,pc;
/// ldr pc,[r0,#-4]` before dispatching to the IWRAM handler pointer. That is
/// four baseline instructions on every interrupt (dozens per frame in
/// HBlank-heavy games), so fold them into one exact state transition.
noinline fn fastIrqEntry(self: *Self, cpu: anytype) ?u8 {
    if (comptime trace_supported) return null;
    if (self.firmware != null) return null;
    if (cpu.cpsr & 0x20 != 0) return null;
    const sp = cpu.r[13];
    if ((sp >> 24) != 3 or sp < 0x03000018 or sp > 0x03008000) return null;
    const handler = self.read32(0x03fffffc) & 0xfffffffc;
    const hr = handler >> 24;
    if (!(hr == 2 or hr == 3 or (hr >= 8 and hr <= 13))) return null;
    const stack = sp - 24;
    self.write32(stack, cpu.r[0]);
    self.write32(stack + 4, cpu.r[1]);
    self.write32(stack + 8, cpu.r[2]);
    self.write32(stack + 12, cpu.r[3]);
    self.write32(stack + 16, cpu.r[12]);
    self.write32(stack + 20, cpu.r[14]);
    cpu.r[13] = stack;
    cpu.r[0] = 0x04000000;
    cpu.r[14] = 0x28;
    cpu.r[15] = handler;
    self.fetch_pipe.valid = false;
    self.timing.prefetch_credit = 0;
    self.timing.next_fetch = 0x2c;
    self.timing.pipeline_active = true;
    const refill = self.timing.refill(handler, 4, true);
    self.cpu_fallthrough = 0x28;
    self.cpu_thumb = false;
    self.bios_prefetch = 0xe25ef004;
    return @intCast(@min(@as(u32, 14) + refill, 255));
}

/// Firmware-less IRQ return stub shortcut: `pop {r0-r3,r12,lr}; sub lr,#4;
/// movs pc,lr` at 0x28..0x30. Runs only for an IRQ-mode frame with an IWRAM
/// stack and folds the three baseline instructions into one exact transition.
noinline fn fastIrqExit(self: *Self, cpu: anytype) !?u8 {
    if (comptime trace_supported) return null;
    if (self.firmware != null) return null;
    if (cpu.cpsr & 0x20 != 0) return null;
    if ((cpu.cpsr & 0x1f) != 0x12) return null;
    if (self.idle.probe_active or self.idle.override_addr != Idle.none) return null;
    const sp = cpu.r[13];
    if ((sp >> 24) != 3 or sp < 0x03000000 or sp > 0x03007fe8) return null;
    const r0 = self.read32(sp);
    const r1 = self.read32(sp + 4);
    const r2 = self.read32(sp + 8);
    const r3 = self.read32(sp + 12);
    const r12 = self.read32(sp + 16);
    const lr = self.read32(sp + 20);
    cpu.r[13] = sp + 24;
    cpu.r[0] = r0;
    cpu.r[1] = r1;
    cpu.r[2] = r2;
    cpu.r[3] = r3;
    cpu.r[12] = r12;
    cpu.r[14] = lr -% 4;
    self.fetch_pipe.valid = false;
    self.timing.prefetch_credit = 0;
    self.timing.next_fetch = 0x38;
    self.timing.pipeline_active = true;
    try ArmOps.movsPc(cpu, cpu.r[14]);
    const target = cpu.r[15];
    const width: u32 = if (cpu.cpsr & 0x20 != 0) 2 else 4;
    const same_fallthrough = (cpu.cpsr & 0x20 == 0) and target == 0x34;
    const refill = self.timing.refill(target, width, !same_fallthrough);
    self.cpu_fallthrough = 0x34;
    self.cpu_thumb = false;
    self.bios_prefetch = 0xe55ec002;
    return @intCast(@min(@as(u32, 12) + refill, 255));
}
/// Handles what must run between instructions: timing debt, DMA, queued BIOS
/// transfer, IntrWait wake, or IRQ. Returns cycles to charge before the next
/// step, or null when the CPU may run normally.
pub fn servicePending(self: *Self, cpu: anytype) !?u8 {
    return self.servicePendingImpl(cpu, false);
}

fn servicePendingImpl(self: *Self, cpu: anytype, fast_irq: bool) !?u8 {
    if (self.timing.timing_debt != 0) {
        const span = @min(self.timing.timing_debt, 255);
        self.timing.timing_debt -= span;
        return @intCast(span);
    }
    // An MSR that re-enables interrupts (libgba's dispatcher does this before
    // acking IF) reschedules the pending request after a seven-cycle
    // propagation delay; otherwise a second IRQ fires before the ack store.
    if (cpu.irq_unmasked) {
        cpu.irq_unmasked = false;
        if (self.irq_delay == 0 and self.irqPending()) self.irq_delay = 7;
    }
    if (self.stopped) {
        // Only serial, keypad and Game Pak interrupts restart the oscillator.
        if (half(&self.io, registers.ie) & half(&self.io, registers.iflag) & 0x3080 == 0) return 255;
        self.stopped = false;
    }
    if (self.dma.ready != 0) {
        // A DMA master stalls the CPU until its final beat and any completion
        // tail finish; startup delay, beats and tail all count as wait cycles.
        // CPU-started DMA overlaps IWRAM code (except block transfers, which
        // yield above) and Thumb code with prefetch credit, where an already-
        // buffered instruction may retire while DMA owns the cartridge bus.
        if (self.dmaOverlapEligible(cpu)) {
            self.dma.overlap = true;
            return null;
        }
        self.dma.overlap = false;
        const cycles = self.dma.step(self);
        // DMA completion is an external memory update. Idle-parked poll loops
        // (not guest HALT) must re-run to see the new flag bytes, even with no
        // interrupt enabled.
        if (self.dma.ready == 0 and self.idle.waiting) {
            self.halted = false;
            self.idle.wake();
        }
        return cycles;
    }
    self.dma.overlap = false;
    self.dma.cpu_started = false;
    if (self.pending) |*transfer_state| {
        // HLE BIOS services run in BIOS context: POSTFLG stays write-once and
        // a CpuSet-queued HALTCNT write can halt the CPU.
        self.cpu_bios_write = true;
        const cycles = self.advanceTransferFast(transfer_state) orelse transfer_state.advance(self);
        self.cpu_bios_write = false;
        if (transfer_state.remaining == 0) self.pending = null;
        return cycles;
    }
    if (self.wait_mask) |mask| {
        // Let the handler finish before resuming the suspended call. Handlers
        // that switch to System mode (e.g. the TonC dispatcher) keep CPSR.I and
        // IME clear while running, so re-halt only after interrupts are
        // actually unmasked again post-return.
        if (self.waitClearable(cpu)) {
            self.io[registers.ime] = 1;
            if (self.consumeFlags(mask)) {
                self.wait_mask = null;
                self.bios_prefetch = swi_prefetch;
            } else self.halted = true;
        }
    }
    const flags = half(&self.io, registers.ie) & (half(&self.io, registers.iflag) | self.irq_gather);
    // An IME enable over an already-pending request lets the next instruction
    // retire, then pays the abandoned fetch at its return address at entry.
    if (self.irq_delay & irq_hold_bit != 0) {
        if (self.halted) {
            // A halted wake keeps the plain propagation countdown; the hold
            // and abandoned-fetch entry bits only apply to a running CPU.
            self.irq_delay &= irq_count_mask;
        } else if (cpu.cpsr & 0x80 != 0) {
            // The CPU still masks interrupts (e.g. a handler restoring IME
            // before returning): the hold/abandoned-fetch entry only applies
            // to unmasked code, so keep the plain propagation countdown.
            self.irq_delay = 7;
            return null;
        } else if (flags == 0 and !self.irq_inflight) {
            self.irq_delay = 7;
            return if (self.halted) self.nextEvent(255) else null;
        } else {
            self.irq_delay = (self.irq_delay & irq_count_mask) | irq_ime_bit;
            return null;
        }
    }
    // Once scheduled, the wake event survives IF acknowledgement.
    if (self.irq_delay == 7 and flags == 0 and !self.irq_inflight) {
        return if (self.halted) self.nextEvent(255) else null;
    }
    const delay: u8 = self.irq_delay & irq_count_mask;
    if (self.irq_delay & irq_ime_bit != 0 and flags == 0 and !self.irq_inflight) {
        self.irq_delay = 7;
        return if (self.halted) self.nextEvent(255) else null;
    }
    // Timer requests overlap two pipeline clocks; external requests and
    // HALT keep the full propagation delay.
    if (delay != 0 and self.halted) {
        // The BIOS does IntrWait bookkeeping after the handler; HLE resumes
        // directly, so keep the wake aligned with the hardware path. With real
        // firmware a HALT woken by SIO pays only IRQ propagation + the pipeline
        // tail (the serial clocks cover the rest); HLE skips the BIOS SWI/IRQ
        // frame, so it pays 19 frame clocks plus the 3-clock tail.
        return delay + (if (self.wait_mask != null) hle_intr_wait_wake else 0) +
            (if (self.wait_mask == null and flags & 0x80 != 0) (if (self.firmware == null) hle_halt_sio_wake else hle_halt_sio_wake_bios) else 0);
    }
    const timer_irq = flags & 0x78 != 0;
    // A latched request whose masks/flags were cleared may vector as soon as
    // its pipeline delay is nearly done; a still-asserted external request
    // waits the full delay before sampling.
    const latched_timer = self.irq_inflight and self.irq_inflight_timer;
    if (delay > 2 or (delay != 0 and !timer_irq and !latched_timer)) return null;
    const waking = self.halted;
    self.halted = false;
    self.idle.wake();
    if (flags == 0 and !self.irq_inflight) {
        self.irq_delay = 7;
        return if (waking and self.wait_mask != null) 1 else null;
    }
    if (cpu.cpsr & 0x80 != 0) {
        if (self.irq_inflight) {
            self.irq_inflight = false;
            self.irq_inflight_timer = false;
            if (flags == 0) self.irq_delay = 7;
        }
        return if (waking and self.wait_mask != null) 1 else null;
    }
    if (self.io[registers.ime] == 0 and !self.irq_inflight) {
        return if (waking and self.wait_mask != null) 1 else null;
    }
    self.commitIrqGather();
    const ret_pc = cpu.r[15];
    const ime_pending = self.irq_delay & irq_ime_bit != 0;
    try cpu.irq();
    self.fetch_pipe.valid = false;
    self.irq_delay = 7;
    self.irq_inflight = false;
    self.irq_inflight_timer = false;
    // Taking an IRQ from running code first spends one abandoned fetch at the
    // return address (region wait states apply); timer requests then overlap
    // the remaining pipeline clocks with the BIOS entry.
    // An IRQ enabled by an IME write over an already-pending request pays the
    // abandoned fetch at the return address at entry; requests that became
    // pending during execution already paid their fetch inside `irq_delay`.
    const entry: u8 = if (!waking and timer_irq) (if (ime_pending) 2 + self.timing.nextFetchCost(ret_pc, 4) else 5) else 3;
    const vector_refill = self.timing.refill(cpu.r[15], 4, false);
    if (fast_irq) {
        if (self.fastIrqEntry(cpu)) |stub| {
            return @intCast(@min(@as(u16, entry) + vector_refill + stub, 255));
        }
    }
    return entry + vector_refill;
}

inline fn irqPending(self: *const Self) bool {
    // IE (0x200) and IF (0x202) are adjacent: one word load covers both.
    const word = std.mem.readInt(u32, self.io[registers.ie..][0..4], .little);
    const flags = @as(u16, @truncate(word >> 16)) | self.irq_gather;
    return @as(u16, @truncate(word)) & flags != 0;
}

const shifts = [_]u5{ 0, 6, 8, 10 };
/// IntrWait return-path clocks that the HLE wake has to account for.
const hle_intr_wait_wake: u8 = 43;
/// Extra SIO IRQ clocks past propagation when a HALT wakes. HLE skips the BIOS
/// SWI/IRQ frame: 19 frame clocks plus the 3-clock pipeline tail. Real firmware
/// only needs the 3-clock tail; the serial clocks cover the rest.
const hle_halt_sio_wake: u8 = 22;
const hle_halt_sio_wake_bios: u8 = 3;

inline fn nextEvent(self: *const Self, limit: u8) u8 {
    return @intCast(self.nextEventWide(limit));
}

/// Cycles until the next peripheral edge, clamped to `limit` (0..65535): the
/// scanline HBlank/line edge, a pending idle VCOUNT poll or serial deadline,
/// the multicart settle timer, or the nearest running timer's next tick/overflow.
/// Never returns past `limit`; a zero `limit` returns zero.
pub inline fn nextEventWide(self: *const Self, limit: u16) u16 {
    const edge: u16 = if (self.dot < registers.hblank_start) registers.hblank_start else registers.cycles_per_line;
    var left: u32 = @min(@as(u32, limit), edge - self.dot);
    // Stop the halted wait at a scheduled idle VCOUNT wake before its boundary;
    // poll and serial deadlines are both normally zero, so test them together.
    if ((self.idle.poll_pending | self.sio.remaining) != 0) {
        @branchHint(.unlikely);
        if (self.idle.poll_pending != 0) left = @min(left, self.idle.poll_pending);
        if (self.sio.remaining != 0) left = @min(left, self.sio.remaining);
    }
    if (self.multicart) |mc| {
        @branchHint(.unlikely);
        if (mc.settle != 0) left = @min(left, mc.settle);
    }
    const timers = self.timers_enabled;
    if (timers != 0) {
        // Fast path: a single timer 0 running at prescaler 1 without cascade is
        // the steady audio FIFO clock; its countdown is the raw counter.
        if (timers == 1 and self.io[0x102] & 0x87 == 0x80) {
            left = @min(left, 0x10000 - @as(u32, half(&self.io, 0x100)));
        } else if (timers == 9 and self.io[0x102] & 0x87 == 0x80 and self.io[0x10e] & 0x87 == 0x83) {
            // Timer 0 (audio FIFO) at prescaler 1 beside timer 3 at prescaler
            // 1024 (frame clock): both countdowns are phase formulas.
            left = @min(left, 0x10000 - @as(u32, half(&self.io, 0x100)));
            const ticks = 0x10000 - @as(u32, half(&self.io, 0x10c));
            const phase = (@as(u32, self.timerPhase()) + 1024 - self.timer_offset[3]) & 1023;
            left = @min(left, (ticks << 10) - phase);
        } else if (timers == 3 and self.io[0x102] & 0x87 == 0x80 and self.io[0x106] & 0x87 == 0x80) {
            // Two prescaler-1 clocks (both audio FIFO timers): each counts one
            // tick per CPU cycle, so both countdowns bound the next edge.
            left = @min(left, 0x10000 - @as(u32, half(&self.io, 0x100)));
            left = @min(left, 0x10000 - @as(u32, half(&self.io, 0x104)));
        } else if (timers == 2 and self.io[0x106] & 0x87 == 0x80) {
            left = @min(left, 0x10000 - @as(u32, half(&self.io, 0x104)));
        } else {
            // One pass covers every running timer: prescaler-1 channels
            // contribute their raw countdown, prescaled channels their scaled
            // countdown, and cascades no edge of their own (they fire at an
            // upstream overflow, already bounded by the upstream channel).
            var enabled = self.timers_enabled;
            while (enabled != 0) {
                const ch: usize = @ctz(enabled);
                enabled &= enabled - 1;
                const i = 0x100 + 4 * ch;
                const control = self.io[i + 2];
                // Disabled or cascaded channels add no independent edge.
                if (control & 0x84 != 0x80) continue;
                const shift = shifts[control & 3];
                const ticks = 0x10000 - @as(u32, half(&self.io, i));
                if (shift == 0) {
                    left = @min(left, ticks);
                } else {
                    const phase = (@as(u32, self.timerPhase()) + 1024 - self.timer_offset[ch]) & ((@as(u32, 1) << shift) - 1);
                    left = @min(left, (ticks << shift) - phase);
                }
            }
        }
    }
    return @intCast(left);
}

/// Reads the little-endian word at `addr` (unaligned → aligned word). Without
/// firmware, the low BIOS exception vectors are synthesized so the ARM decoder
/// can run them.
pub inline fn read32(self: *Self, addr: u32) u32 {
    if (self.linear(u32, addr)) |value| return value;
    // Synthetic IRQ vector (firmware-less); stack + return semantics stay accurate.
    if (self.firmware == null and addr >= 0x18 and addr < 0x34) {
        const vector = [_]u32{
            0xe92d500f, // push {r0-r3,r12,lr}
            0xe3a00301, // mov r0, #0x04000000
            0xe1a0e00f, // mov lr, pc
            0xe510f004, // ldr pc, [r0, #-4]
            0xe8bd500f, // pop {r0-r3,r12,lr}
            0xe24ee004, // sub lr, lr, #4
            0xe1b0f00e, // movs pc, lr
        };
        return vector[(addr - 0x18) >> 2];
    }
    if (addr >> 25 == 7) return @as(u32, self.read8(addr)) * 0x01010101;
    if (self.vfame != null) {
        if (addr >> 24 >= 8 and addr >> 24 <= 13 and !(addr >> 24 == 13 and self.save.isEeprom(addr) and self.save.isSerial()) and
            (addr & 0x1fffffc) >= self.rom.len)
            return VFame.patternValue(addr, 32);
    }
    const a = addr & ~@as(u32, 3);
    return self.read16(a) | (@as(u32, self.read16(a + 2)) << 16);
}

/// Clamps a WIN0H/WIN1H pair like the PPU: an end past 240 reads back as 240,
/// and a start past 240 wraps to 0 if it's also past the end. A halfword store
/// lands the end byte first, so the pair resolves once the start byte arrives.
fn clampWindowH(io: *[0x400]u8, i: usize) void {
    if (i & 1 == 0) return;
    const base = i & ~@as(usize, 1);
    var end = io[base];
    var start = io[base + 1];
    if (start > 240 and start > end) start = 0;
    if (end > 240) {
        end = 240;
        if (start > 240) start = 240;
    }
    io[base] = end;
    io[base + 1] = start;
}

fn writeByte(self: *Self, addr: u32, v: u8) void {
    const wr_region_b = addr >> 24;
    if (wr_region_b == 2 or wr_region_b == 3) {
        self.noteCodeWrite(addr, 1);
        if (wr_region_b == 3) {
            self.iwram[addr & 0x7fff] = v;
        } else {
            self.ewram[addr & 0x3ffff] = v;
        }
        return;
    }
    if (addr >= 0x04000800 and addr < 0x04000804) {
        // Halfword stores to 0x802 go through write16; these are byte lanes.
        if (addr == 0x04000800) {
            self.exwaitcnt_lo = (self.exwaitcnt_lo & 0xff00) | v;
        } else if (addr == 0x04000801) {
            self.exwaitcnt_lo = (self.exwaitcnt_lo & 0x00ff) | (@as(u16, v) << 8);
        } else if (addr == 0x04000803) {
            self.writeExwaitcnt(@as(u16, v) << 8);
        }
        return;
    }
    if (self.reader) |*reader| {
        if (addr >> 25 == 7 and addr & 0xff80 == 0xff80) {
            reader.writeFlash(addr, v);
            if (reader.tick(0)) self.io[registers.iflag + 1] |= 0x20;
            return;
        }
    }
    // Only the text buffer takes byte stores; flags and enable are 16-bit.
    if (addr >= 0x04fff600 and addr < 0x04fff700) {
        self.debug_string[addr - 0x04fff600] = v;
        return;
    }
    if (addr >= 0x04fff700 and addr <= 0x04fff7ff) return;
    switch (addr >> 24) {
        2 => {
            self.noteCodeWrite(addr, 1);
            self.ewram[addr & 0x3ffff] = v;
        },
        3 => {
            self.noteCodeWrite(addr, 1);
            self.iwram[addr & 0x7fff] = v;
        },
        4 => if (addr < 0x04000400) {
            const i = addr & 0x3ff;
            const old = self.io[i];
            switch (i) {
                // Reserved display bits must not survive a register readback.
                2 => {
                    // STEREOCNT low byte: sample green-swap per pixel, so
                    // record when the bit changes within the visible line.
                    if (((old ^ v) & 1) != 0) self.video_cache.swapEvent(self.dot, v & 1 != 0);
                    self.io[i] = v;
                },
                0 => {
                    self.io[i] = (v & 0xf7) | (old & 8);
                    self.affine.writeDispcnt(&self.io);
                },
                1 => {
                    self.io[i] = v;
                    self.affine.writeDispcnt(&self.io);
                },
                9, 11 => self.io[i] = v & 0xdf,
                // BGxHOFS/VOFS are 9 bits wide; the high byte keeps bit 8.
                0x11, 0x13, 0x15, 0x17, 0x19, 0x1b, 0x1d, 0x1f => self.io[i] = v & 1,
                0x40...0x43 => {
                    self.io[i] = v;
                    clampWindowH(&self.io, i);
                },
                0x48...0x4b, 0x51 => self.io[i] = v & 0x3f,
                0x52, 0x53 => self.io[i] = v & 0x1f,
                // BLDY (EVY) reads back clamped to the 16/16 max; its reserved
                // upper byte is zero.
                0x54 => self.io[i] = @min(v & 0x1f, 0x10),
                0x55 => self.io[i] = 0,
                4 => {
                    const was_active = old & 0x24 == 0x24;
                    self.io[i] = (old & 7) | (v & 0x38);
                    self.compareLine(was_active);
                },
                5 => {
                    self.io[i] = v;
                    const dispstat = self.io[registers.dispstat];
                    self.compareLine(dispstat & 0x24 == 0x24);
                },
                6, 7, 0x130, 0x131 => {},
                0x28...0x2f, 0x38...0x3f => {
                    self.io[i] = v;
                    self.affine.write(&self.io, i);
                },
                0x60...0xa7 => self.audio.write(@intCast(i), v),
                0x120...0x12b, 0x134...0x135, 0x140...0x141, 0x150...0x159 => {
                    self.sio.write(@intCast(i), v);
                    if (self.sio.takeIrq()) self.raiseIrq(0x80);
                },
                0x132 => {
                    self.io[i] = v;
                    self.keypad.check(&self.io);
                },
                0x133 => {
                    self.io[i] = v & 0xc3;
                    self.keypad.check(&self.io);
                },
                0x100...0x10f => {
                    const ch = (i - 0x100) / 4;
                    const offset = ch * 2;
                    const mask = @as(u8, 1) << @as(u3, @intCast(ch));
                    switch (i & 3) {
                        0, 1 => {
                            self.timer_reload[offset + (i & 1)] = v;
                            // A write on the overflow edge feeds the reload latch.
                            if (self.timer_reloaded & mask != 0) self.io[i] = v;
                        },
                        2 => {
                            // Timer 0 has no cascade input: bit 2 is ignored and
                            // masked out before the control value drives timing.
                            const control = v & @as(u8, if (ch == 0) 0xc3 else 0xc7);
                            self.io[i] = control;
                            self.timer_reloaded &= ~mask;
                            if (control & 0x80 == 0) {
                                const bit = @as(u16, 8) << @as(u4, @intCast(ch));
                                if (self.irq_gather & bit != 0 and self.timer_irq_phase[ch] == @as(u16, @truncate(self.timerPhase()))) self.irq_gather &= ~bit;
                                self.timers_enabled &= ~mask;
                                self.timer_offset[ch] = 0;
                            } else if (old & 0x80 == 0) {
                                self.timers_enabled |= mask;
                                @memcpy(self.io[i - 2 .. i], self.timer_reload[offset..][0..2]);
                                const shift = shifts[control & 3];
                                const phase_mask: u32 = (@as(u32, 1) << shift) - 1;
                                // Enabling a non-cascade timer from stopped adds
                                // one clock before the first prescaler tick,
                                // except for the documented 0xFFFF-at-boundary
                                // pulse case.
                                self.timer_offset[ch] = if (control & 4 == 0 and !(half(&self.timer_reload, 2 * ch) == 0xffff and self.timerPhase() & phase_mask == 0)) 1 else 0;
                            }
                        },
                        else => {},
                    }
                },
                0x201 => self.io[i] = v & 0x3f,
                registers.waitcnt, registers.waitcnt + 1 => {
                    self.io[i] = if (i == registers.waitcnt + 1) v & 0x5f else v;
                    self.timing.configure(half(&self.io, registers.waitcnt));
                },
                0x208 => {
                    self.io[i] = v & 1;
                    // Enabling IME with a request already pending accepts the
                    // IRQ at the boundary after the next instruction, not
                    // immediately on this store's boundary.
                    if (v & 1 != 0 and old & 1 == 0 and !self.irq_inflight and self.irqPending()) self.irq_delay = irq_count_mask | irq_hold_bit;
                },
                0x209, 0x20a, 0x20b => {},
                // POSTFLG/HALTCNT accept BIOS-origin stores: BIOS code or a HLE
                // transfer, and DMA channels started by those. A DMA channel
                // started by an external trigger keeps the rule closed.
                0x300 => if ((self.cpu_bios_write or self.dma.cpu_started) and self.io[i] == 0) {
                    self.io[i] = v;
                },
                0x301 => self.haltControl(v, self.cpu_bios_write or self.dma.cpu_started),
                registers.iflag, registers.iflag + 1 => {
                    self.io[i] &= ~v;
                    const shift: u4 = @intCast((i - registers.iflag) * 8);
                    self.irq_gather &= ~(@as(u16, v) << shift);
                },
                0xbb, 0xc7, 0xd3, 0xdf => {
                    self.io[i] = v;
                    if ((old ^ v) & 0x80 != 0) {
                        const was_auto = self.save.kind == .auto;
                        self.dma.configure(self, @intCast((i - 0xbb) / 12), v & 0x80 != 0);
                        if (was_auto and self.save.isSerial()) self.invalidateRomBlockCache();
                    }
                },
                else => self.io[i] = v,
            }
            // Any IE/IF/IME write restarts propagation for a request not yet
            // latched into the pipeline; in-flight requests keep their deadline,
            // so later acks or mask clears don't cancel them.
            if (((i >= registers.ie and i <= registers.iflag + 1) or i == registers.ime) and !self.irq_inflight and (self.irq_delay & irq_hold_bit) == 0) self.irq_delay = 7;
        },
        5 => self.video_cache.paletteWrite(&self.palette, addr & 0x3ff, v),
        6 => self.video_cache.vramWrite(&self.vram, self.videoOffset(addr) orelse return, v),
        7 => self.video_cache.oamWrite(&self.oam[addr & 0x3ff], v),
        14, 15 => if (self.gpio.tilt) self.gpio.tiltWrite(@truncate(addr), v) else if (self.vfame) |*vfame| {
            // VFame carts use SRAM; an unmarked pending cart is promoted by the
            // first protocol write, not by bypassing the board logic.
            if (self.save.kind == .auto) self.save.kind = .sram;
            if (self.save.kind == .sram) vfame.writeSram(@truncate(addr), v, self.save.bytes()) else self.save.write(addr, v);
        } else {
            if (self.multicart) |*mc| if (self.save.kind == .sram) mc.writeSram(@truncate(addr), v);
            self.save.write(addr, v);
        },
        else => {},
    }
}

/// Writes one byte at `addr`. Palette and object VRAM widen to halfword stores;
/// OAM ignores byte writes (halfword-only memories).
pub fn write8(self: *Self, addr: u32, v: u8) void {
    if (!self.dma.cpu_write) self.fetch_pipe.valid = false;
    switch (addr >> 24) {
        5 => self.write16(addr, @as(u16, v) * 0x101),
        6 => {
            const obj: u32 = if (self.io[registers.dispcnt] & 7 >= 3) 0x14000 else 0x10000;
            if (addr & 0x1ffff < obj) self.write16(addr, @as(u16, v) * 0x101);
        },
        7 => {},
        else => self.writeByte(addr, v),
    }
}

/// Writes one halfword at `addr`. Most IO registers see two separate byte
/// stores, so this does not behave like half of a 32-bit write; paired
/// registers (KEYCNT, DISPSTAT/LYC, EXWAITCNT) apply both bytes together.
pub inline fn write16(self: *Self, addr: u32, v: u16) void {
    if (!self.dma.cpu_write) self.fetch_pipe.valid = false;
    // Ordinary RAM halfword stores bypass the generic byte-write dispatch;
    // the only side effect is the cached-code line invalidation.
    const wr_region = addr >> 24;
    if (wr_region == 2 or wr_region == 3) {
        const a = addr & ~@as(u32, 1);
        self.noteCodeWrite(a, 2);
        if (wr_region == 3) {
            std.mem.writeInt(u16, self.iwram[(a & 0x7ffe)..][0..2], v, .little);
        } else {
            std.mem.writeInt(u16, self.ewram[(a & 0x3fffe)..][0..2], v, .little);
        }
        return;
    }
    if ((addr & ~@as(u32, 1)) == 0x04000004) {
        // DISPSTAT and LYC are one comparator input pair: latch both bytes
        // before comparing so a halfword store evaluates only the new LYC.
        const old = self.io[registers.dispstat];
        self.io[registers.dispstat] = (old & 7) | (@as(u8, @truncate(v)) & 0x38);
        self.io[registers.dispstat + 1] = @truncate(v >> 8);
        self.compareLine(old & 0x24 == 0x24);
        return;
    }
    if ((addr & ~@as(u32, 1)) == 0x04000132) {
        // KEYCNT is one halfword register: update both bytes before evaluating
        // the IRQ condition, so a byte/halfword store re-arms and fires once.
        self.io[0x132] = @truncate(v);
        const high: u8 = @truncate(v >> 8);
        self.io[0x133] = high & 0xc3;
        self.keypad.check(&self.io);
        return;
    }
    if ((addr & ~@as(u32, 1)) == 0x04000802) return self.writeExwaitcnt(v);
    if ((addr & ~@as(u32, 1)) == 0x04000800) {
        self.exwaitcnt_lo = v;
        return;
    }
    if (addr >> 19 == 0x1bf) {
        @branchHint(.unlikely);
        if (self.reader) |*reader| return reader.write(addr, v);
    }
    if (addr >= 0x04fff600 and addr <= 0x04fff7ff) return self.debugWrite16(addr, v);
    if (addr >= 0x040000a0 and addr < 0x040000a8) {
        // Every FIFO access is funnelled through the 32-bit write path: a
        // halfword write composes a full word with the other half of the
        // FIFO IO latch.
        const a = addr & ~@as(u32, 1);
        self.audio.writeFifoHalf(if (a >= 0x040000a4) 1 else 0, a & 2 != 0, v);
        return;
    }
    if (addr >> 24 == 13 and self.save.isEeprom(addr)) {
        @branchHint(.unlikely);
        const was_serial = self.save.isSerial();
        self.save.writeBit(v);
        if (!was_serial and self.save.isSerial()) self.invalidateRomBlockCache();
        return;
    }
    if (self.matrix != null and (addr & 0x01ffff00) == 0x00800100) {
        self.matrix.?.write16(addr & 0x3c, v);
        return;
    }
    if (addr >= 0x08000000 and addr < 0x0e000000) {
        @branchHint(.unlikely);
        const allocated = self.agb_print.allocated;
        if (self.agb_print.write16(addr, v)) {
            if (!allocated and self.agb_print.allocated) self.invalidateRomBlockCache();
            return;
        }
    }
    if (addr >= 0x080000c4 and addr <= 0x080000c9 and self.hasGpio()) {
        @branchHint(.unlikely);
        self.rtc.gpioWrite(addr & ~@as(u32, 1), v, self.vba_bug_compat, &self.gpio);
        return;
    }
    if (addr >> 25 == 7) return self.writeByte(addr, @truncate(v >> @as(u4, if (addr & 1 == 0) 0 else 8)));
    const a = addr & ~@as(u32, 1);
    // The BG2/BG3 affine parameter and reference registers are 16-bit. A
    // halfword store updates both bytes together and recomputes the affine
    // reference once instead of through two generic byte-write dispatches.
    if (a >= 0x04000020 and a <= 0x0400003e) {
        const i = a & 0x3ff;
        self.io[i] = @truncate(v);
        self.io[i + 1] = @truncate(v >> 8);
        if ((a >= 0x04000028 and a <= 0x0400002e) or (a >= 0x04000038 and a <= 0x0400003e)) {
            self.affine.write(&self.io, i);
        }
        return;
    }
    // IE/IF/IME are also halfword registers; preserve the per-byte masks and
    // the single IRQ propagation-delay restart their generic path performs.
    if (a == 0x04000200) {
        self.io[0x200] = @truncate(v);
        self.io[0x201] = @as(u8, @truncate(v >> 8)) & 0x3f;
        if (!self.irq_inflight and (self.irq_delay & irq_hold_bit) == 0) self.irq_delay = 7;
        return;
    }
    if (a == 0x04000202) {
        self.io[0x202] &= ~@as(u8, @truncate(v));
        self.io[0x203] &= ~@as(u8, @truncate(v >> 8));
        self.irq_gather &= ~v;
        if (!self.irq_inflight and (self.irq_delay & irq_hold_bit) == 0) self.irq_delay = 7;
        return;
    }
    if (a == 0x04000208) {
        const old = self.io[0x208];
        self.io[0x208] = @as(u8, @truncate(v)) & 1;
        if (v & 1 != 0 and old & 1 == 0 and !self.irq_inflight and self.irqPending()) {
            self.irq_delay = irq_count_mask | irq_hold_bit;
        }
        if (!self.irq_inflight and (self.irq_delay & irq_hold_bit) == 0) self.irq_delay = 7;
        return;
    }
    if (addr >> 24 == 6) {
        // Normal VRAM halfwords share one cache page and one invalidation.
        const offset = self.videoOffset(a) orelse {
            self.writeByte(a, @truncate(v));
            self.writeByte(a + 1, @truncate(v >> 8));
            return;
        };
        if (offset < 0x17fff and self.videoOffset(a + 1) == offset + 1) {
            self.video_cache.vramWriteHalf(&self.vram, offset, v);
            return;
        }
    }
    self.writeByte(a, @truncate(v));
    self.writeByte(a + 1, @truncate(v >> 8));
}

/// Handles the debug console's 16-bit window. Text-buffer writes land at any
/// offset; setting bit 8 (send) in the flags register flushes and clears the
/// buffer; writing 0xC0DE to the enable register unlocks the console.
fn debugWrite16(self: *Self, addr: u32, v: u16) void {
    if (addr == 0x04fff780) {
        self.debug_enabled = v == 0xc0de;
        return;
    }
    if (addr == 0x04fff700) {
        if (!self.debug_enabled or v & 0x100 == 0) return;
        self.debug_string[self.debug_string.len - 1] = 0;
        var text: [0x100]u8 = undefined;
        @memcpy(&text, &self.debug_string);
        const len = std.mem.indexOfScalar(u8, &text, 0) orelse text.len;
        @memset(&self.debug_string, 0);
        if (self.debug_sink) |sink| sink(self.debug_sink_ctx, @truncate(v & 7), text[0..len]);
        return;
    }
    if (addr >= 0x04fff600 and addr < 0x04fff700) {
        const offset: usize = addr - 0x04fff600;
        self.debug_string[offset] = @truncate(v);
        if (offset + 1 < self.debug_string.len) self.debug_string[offset + 1] = @truncate(v >> 8);
    }
}

/// Writes a word as two halfword stores, matching IO side effects and save-bus
/// timing. Save-bus addresses use a single byte store in the addressed lane.
pub inline fn write32(self: *Self, addr: u32, v: u32) void {
    if (!self.dma.cpu_write) self.fetch_pipe.valid = false;
    // Word stores to ordinary RAM are a single aligned access with one
    // cached-code range check instead of two halfword/byte dispatches.
    const wr_region = addr >> 24;
    if (wr_region == 2 or wr_region == 3) {
        if (wr_region == 3) {
            const a = addr & 0x7ffc;
            self.noteCodeWrite(a, 4);
            std.mem.writeInt(u32, self.iwram[a..][0..4], v, .little);
        } else {
            const a = addr & 0x3fffc;
            self.noteCodeWrite(a, 4);
            std.mem.writeInt(u32, self.ewram[a..][0..4], v, .little);
        }
        return;
    }
    if (addr >> 25 == 7) return self.writeByte(addr, @truncate(v >> @as(u5, @intCast((addr & 3) * 8))));
    if (addr == 0x040000a0 or addr == 0x040000a4) {
        self.audio.writeFifoWord(if (addr == 0x040000a4) 1 else 0, v);
        return;
    }
    if (self.matrix != null and (addr & 0x01ffff00) == 0x00800100) {
        self.matrix.?.write32(addr & 0x3c, v);
        return;
    }
    const a = addr & ~@as(u32, 3);
    self.write16(a, @truncate(v));
    self.write16(a + 2, @truncate(v >> 16));
}

inline fn raiseIrq(self: *Self, mask: u16) void {
    const timer_bits = mask & 0x78;
    if (timer_bits != 0) self.irq_gather |= timer_bits;
    const visible = mask & ~@as(u16, 0x78);
    if (visible != 0) {
        self.io[registers.iflag] |= @truncate(visible);
        self.io[registers.iflag + 1] |= @truncate(visible >> 8);
    }
}

/// Makes interrupt flags raised during the previous instruction visible.
pub inline fn commitIrqGather(self: *Self) void {
    if (self.irq_gather == 0) return;
    self.io[registers.iflag] |= @truncate(self.irq_gather);
    self.io[registers.iflag + 1] |= @truncate(self.irq_gather >> 8);
    self.irq_gather = 0;
}

/// Re-evaluates VCOUNT == LYC after a line, LYC or DISPSTAT change. `irq_was_active`
/// is whether the old (match && enable) line state requested the IRQ, so the
/// VCount interrupt fires only on the output's rising edge, including when the
/// enable bit is set while the line already matches.
fn compareLine(self: *Self, irq_was_active: bool) void {
    const dispstat = &self.io[registers.dispstat];
    if (self.io[registers.vcount] == self.io[registers.dispstat + 1]) {
        dispstat.* |= 4;
        if (dispstat.* & 0x20 != 0 and !irq_was_active) self.raiseIrq(4);
    } else dispstat.* &= ~@as(u8, 4);
}

/// Free-running prescaler clock (CPU cycles mod 1024). It advances by every
/// ticked cycle; the PSG half-dot clock already tracks that total exactly, so
/// derive this instead of maintaining a second counter on the hot path. The
/// serialized timer_phase field is synchronized at snapshot/API boundaries.
pub inline fn timerPhase(self: *const Self) u10 {
    return @truncate((@as(u32, self.audio.psg.now) *% 2) +% self.audio.phase +% self.audio.debt);
}

inline fn tickTimers(self: *Self, cycles: u16) void {
    const enabled_now = self.timers_enabled;
    if (enabled_now == 0) return;
    self.timer_reloaded = 0;
    // Steady audio clock: timer 0 at prescaler 1 without cascade. While it does
    // not overflow, the only other running channel can be a prescaled timer
    // (e.g. timer 3's frame clock at 1024) whose tick count stays zero for most
    // spans; handle both without the generic per-channel loop. The prescaler
    // clock is only needed by the prescaled and overflow paths.
    if (enabled_now == 1 and self.io[0x102] & 0x87 == 0x80) {
        // Steady audio FIFO clock alone: one timer 0 at prescaler 1.
        const value = @as(u32, half(&self.io, 0x100)) + cycles;
        if (value < 0x10000) {
            std.mem.writeInt(u16, self.io[0x100..][0..2], @truncate(value), .little);
            return;
        }
    } else if (enabled_now == 9 and self.io[0x102] & 0x87 == 0x80 and self.io[0x10e] & 0x84 == 0x80) {
        const value = @as(u32, half(&self.io, 0x100)) + cycles;
        if (value < 0x10000) {
            const shift = shifts[self.io[0x10e] & 3];
            if (shift != 0) {
                const start: u32 = (@as(u32, self.timerPhase()) -% @as(u32, cycles)) & 1023;
                const off: u32 = self.timer_offset[3];
                const mask = (@as(u32, 1) << shift) - 1;
                if ((((start + 1024 - off) & mask) + cycles) <= mask) {
                    std.mem.writeInt(u16, self.io[0x100..][0..2], @truncate(value), .little);
                    return;
                }
            }
        }
    } else if (enabled_now == 3 and self.io[0x102] & 0x87 == 0x80 and self.io[0x106] & 0x87 == 0x80) {
        // Two prescaler-1 clocks (both audio FIFO timers), neither overflowing:
        // both tick once per CPU cycle and need no reload, IRQ or FIFO service.
        const value0 = @as(u32, half(&self.io, 0x100)) + cycles;
        const value1 = @as(u32, half(&self.io, 0x104)) + cycles;
        if (value0 < 0x10000 and value1 < 0x10000) {
            std.mem.writeInt(u16, self.io[0x100..][0..2], @truncate(value0), .little);
            std.mem.writeInt(u16, self.io[0x104..][0..2], @truncate(value1), .little);
            return;
        }
    } else if (enabled_now == 2 and self.io[0x106] & 0x87 == 0x80) {
        const value = @as(u32, half(&self.io, 0x104)) + cycles;
        if (value < 0x10000) {
            std.mem.writeInt(u16, self.io[0x104..][0..2], @truncate(value), .little);
            return;
        }
    }

    // The prescalers share a free-running clock, even while disabled.
    const start: u32 = (@as(u32, self.timerPhase()) -% @as(u32, cycles)) & 1023;
    const end = start + @as(u32, cycles);
    var overflows: u32 = 0;
    var last_channel: usize = 255;
    var enabled = self.timers_enabled;
    while (enabled != 0) {
        const ch: usize = @ctz(enabled);
        enabled &= enabled - 1;
        const i = 0x100 + 4 * ch;
        const control = self.io[i + 2];
        const carried = if (last_channel + 1 == ch) overflows else 0;
        last_channel = ch;
        overflows = 0;
        // Prescaler 1 (control bits 0-1 clear) and no cascade: one count per
        // CPU cycle, independent of the shared phase and the enable offset.
        var ticks: u32 = cycles;
        if (control & 7 != 0) {
            if (control & 4 != 0) {
                ticks = carried;
            } else {
                const shift = shifts[control & 3];
                const off: u32 = self.timer_offset[ch];
                ticks = ((end + 1024 - off) >> shift) - ((start + 1024 - off) >> shift);
            }
        }
        if (ticks == 0) continue;

        var value = @as(u32, half(&self.io, i)) + ticks;
        if (value >= 0x10000) {
            const reload: u32 = half(&self.timer_reload, 2 * ch);
            const period = 0x10000 - reload;
            const extra = value - 0x10000;
            // Spans normally end at the first overflow, so the remainder is
            // below one period and no division is needed.
            if (extra < period) {
                overflows = 1;
                value = reload + extra;
            } else {
                overflows = 1 + extra / period;
                value = reload + extra % period;
            }
            // nextEvent ends the span at the first upstream overflow.
            self.timer_reloaded |= @as(u8, 1) << @as(u3, @intCast(ch));
            self.timer_offset[ch] = 0;
            if (ch < 2) {
                const requests = self.audio.overflow(ch, overflows);
                if (requests & 1 != 0) self.dma.requestFifo(self, 0x040000a0);
                if (requests & 2 != 0) self.dma.requestFifo(self, 0x040000a4);
            }
            if (control & 0x40 != 0) {
                self.timer_irq_phase[ch] = @truncate(end & 1023);
                self.raiseIrq(@as(u16, 8) << @as(u4, @intCast(ch)));
            }
        }
        std.mem.writeInt(u16, self.io[i..][0..2], @truncate(value), .little);
    }
}

/// Advances peripherals, cartridge and LCD by `cycles` CPU cycles, splitting
/// at each peripheral edge. A DMA completion IRQ from the last beat becomes
/// visible only after that beat finishes.
inline fn propagateIrq(self: *Self, span: u16) void {
    const pending = self.irqPending();
    const packed_delay = self.irq_delay;
    if (packed_delay != 7 or pending or self.irq_inflight) {
        const was_plain = packed_delay == 7;
        const low = (packed_delay & irq_count_mask) -| @as(u8, @intCast(@min(span, 255)));
        self.irq_delay = (packed_delay & (irq_hold_bit | irq_ime_bit)) | low;
        if (!self.irq_inflight and was_plain and pending and self.io[registers.ime] != 0) {
            self.irq_inflight = true;
            self.irq_inflight_timer = half(&self.io, registers.ie) & (half(&self.io, registers.iflag) | self.irq_gather) & 0x78 != 0;
        }
    }
}

inline fn finishTick(self: *Self) void {
    if (self.dma.completion_irq != 0 or (self.dma.ready == 0 and self.dma.overlap)) {
        @branchHint(.unlikely);
        if (self.dma.ready == 0) self.dma.overlap = false;
        // Final beat must finish before its IRQ propagates.
        if (self.dma.completion_irq != 0) {
            self.raiseIrq(self.dma.completion_irq);
            self.dma.completion_irq = 0;
        }
    }
}

/// Advances timers, audio, LCD, RTC, serial/cartridge devices and interrupt
/// propagation by `cycles` CPU cycles, splitting the span at every peripheral
/// edge. While stopped only the RTC, multicart and save settle clocks move. A
/// DMA completion IRQ raised by the final beat becomes visible after the span.
pub fn tick(self: *Self, cycles: u16) void {
    if (self.stopped) {
        @branchHint(.unlikely);
        if (self.rtc.enabled) self.rtc.tickActive(cycles);
        if (self.multicart) |*mc| mc.tick(cycles);
        self.save.tick(cycles);
        return;
    }
    if (cycles != 0 and self.irq_gather != 0) {
        @branchHint(.unlikely);
        self.io[registers.iflag] |= @truncate(self.irq_gather);
        self.io[registers.iflag + 1] |= @truncate(self.irq_gather >> 8);
        self.irq_gather = 0;
    }
    if (self.dma.overlap and self.dma.ready != 0) {
        @branchHint(.unlikely);
        self.dma.background(self, @intCast(@min(cycles, 255)));
    }
    if (cycles == 0) {
        @branchHint(.unlikely);
        self.finishTick();
        return;
    }
    // Peel the first span: nearly every call advances straight to the requested
    // time without crossing another event, so it returns without looping.
    const span = self.nextEventWide(cycles);
    self.propagateIrq(span);
    if (self.dma.ready != 0 and !self.dma.overlap) self.dma.tick(span);
    self.advance(span);
    if (span == cycles) {
        self.finishTick();
        return;
    }
    var left = cycles - span;
    while (left != 0) {
        const s = self.nextEventWide(left);
        self.propagateIrq(s);
        if (self.dma.ready != 0 and !self.dma.overlap) self.dma.tick(s);
        self.advance(s);
        left -= s;
    }
    self.finishTick();
}

inline fn advance(self: *Self, cycles: u16) void {
    // A parked VCOUNT poll wakes at its natural phase, a few cycles after the
    // scanline boundary (see Idle.park); complete that delayed wake here.
    // Most spans have no parked VCOUNT poll, cartridge device or serial
    // deadline; test them together and keep the wake bookkeeping cold.
    if ((self.idle.poll_pending | self.sio.remaining) != 0 or self.multicart != null or self.reader != null) {
        @branchHint(.unlikely);
        if (self.idle.poll_pending != 0) {
            self.idle.poll_pending -|= cycles;
            if (self.idle.poll_pending == 0) {
                self.halted = false;
                self.idle.wake();
            }
        }
        if (self.multicart) |*mc| mc.tick(cycles);
        if (self.reader) |*reader| {
            if (reader.tick(cycles)) self.raiseIrq(0x2000);
        }
        if (self.sio.remaining != 0 and self.sio.tick(cycles)) self.raiseIrq(0x80);
    }
    self.audio.debt +%= cycles;
    if (self.rtc.enabled or self.save.settle_cycles != 0) {
        @branchHint(.unlikely);
        if (self.rtc.enabled) self.rtc.tickActive(cycles);
        if (self.save.settle_cycles != 0) self.save.tick(cycles);
    }
    self.tickTimers(cycles);
    const prev = self.dot;
    self.dot += cycles;
    if (self.video_cache.capture_line != 0xff) Video.captureAdvance(self);
    if (prev < registers.hblank_start and self.dot >= registers.hblank_start) {
        self.io[registers.dispstat] |= 2;
        if (self.io[registers.dispstat] & 0x10 != 0) self.raiseIrq(2);
        if (self.io[registers.vcount] < registers.visible_lines) {
            Video.draw(self, self.io[registers.vcount]);
            self.affine.stepLine(&self.io);
            self.dmaTrigger(.hblank);
        }
    }
    if (self.dot < registers.cycles_per_line) return;
    self.dot -= registers.cycles_per_line;
    self.io[registers.vcount] = (self.io[registers.vcount] + 1) % registers.lines_per_frame;
    self.video_cache.resetCapture();
    if (self.io[registers.vcount] < registers.visible_lines) {
        // Affine references and their PB/PD step are latched at dot 0 of the
        // visible line, so HBlank DMA writes that arrived before the boundary
        // determine this line's sample origin.
        self.affine.beginVisible(&self.io, self.io[registers.vcount]);
        self.video_cache.resetSwap(self.io[2] & 1 != 0);
        // Simple bitmap/affine lines sample each pixel as its fetch dot
        // arrives, so mid-line VRAM/Layer writes only reach later pixels.
        Video.beginCapture(self, self.io[registers.vcount]);
    }
    if (self.idle.pollsVcount()) {
        if (self.idle.poll_delay != 0) {
            self.idle.poll_pending = self.idle.poll_delay;
            self.idle.poll_delay = 0;
        } else {
            self.halted = false;
            self.idle.wake();
        }
    }
    self.io[registers.dispstat] &= 0xfd;
    self.compareLine(self.io[registers.dispstat] & 0x24 == 0x24);
    if (self.io[registers.vcount] == 0) {
        self.keypad.check(&self.io);
        const gbp_mod = GameBoyPlayer;
        if (self.sio.gbp) |*gbp| {
            const matched = gbp_mod.checkScreen(self.palette[0..128], self.vram[0x4000..0x8000]);
            gbp.update(matched);
            self.applyKeys();
        } else if (self.gbp_detection and !self.sio.linked and self.sio.battlechip == null and
            gbp_mod.checkScreen(self.palette[0..128], self.vram[0x4000..0x8000]))
        {
            self.sio.gbp = .{ .keys_active = true };
            self.applyKeys();
        }
    }
    if (self.io[registers.vcount] == registers.vblank_start) {
        self.io[registers.dispstat] |= 1;
        if (self.io[registers.dispstat] & 8 != 0) self.raiseIrq(1);
        self.dmaTrigger(.vblank);
    } else if (self.io[registers.vcount] == registers.lines_per_frame - 1) self.io[registers.dispstat] &= 0xfe;

    // DMA3 video capture: VCOUNT 2..161 requests one DMA3 transfer per line
    // (the 3-cycle startup puts the first beat after the line start). A repeat
    // capture clears on its final beat at VCOUNT 161; VCOUNT 162 only refreshes
    // the next frame's latch, so a capture tail still draining can complete.
    if (self.io[registers.vcount] == registers.capture_latch_line) {
        self.dma.endVideo(self);
    } else if (self.io[registers.vcount] >= registers.capture_first_line and self.io[registers.vcount] < registers.capture_latch_line and self.dma.video_active) {
        self.dmaTriggerVideo();
    }
}

test {
    _ = @import("gba/tests.zig");
}

test "idle VCOUNT parking keeps the natural poll phase and timer sample" {
    const Cpu = @import("cpu/arm7tdmi.zig");
    // Thumb program: wait for VCOUNT == 0x10, start timer 0, wait for the next
    // scanline, then store the 32-bit TM0CNT read to IWRAM[0].
    const code = [_]u16{
        0x4D08, 0x4B09, 0x4C09, 0x4A0A, // ldr r5/r3/r4/r2 from the literal pool
        0x2110, // movs r1,#0x10
        0x8828, 0x4288, 0xD1FC, // loop: ldrh r0,[r5]; cmp r0,r1; bne loop
        0x2000, 0x6018, 0x601C, // timer off; str 0x00800000 -> start timer 0
        0x7828, 0x4288, 0xD0FC, // loop: ldrb r0,[r5]; cmp r0,r1; beq loop
        0x6818, 0x6010, // ldr r0,[r3]; str r0,[r2]
        0xE7FE, 0x0000, // b .
    };
    var rom: [0x40]u8 = @splat(0);
    for (code, 0..) |word16, i| std.mem.writeInt(u16, rom[i * 2 ..][0..2], word16, .little);
    std.mem.writeInt(u32, rom[0x24..][0..4], 0x04000006, .little);
    std.mem.writeInt(u32, rom[0x28..][0..4], 0x04000100, .little);
    std.mem.writeInt(u32, rom[0x2C..][0..4], 0x00800000, .little);
    std.mem.writeInt(u32, rom[0x30..][0..4], 0x03000000, .little);

    // Natural execution: per-instruction stepping never invokes idle parking.
    var plain = try init(&rom);
    var cpu: Cpu = .{};
    cpu.cpsr |= 0x20;
    cpu.r[15] = 0x08000000;
    var steps: usize = 0;
    while (steps < 4000) : (steps += 1) {
        _ = try plain.step(&cpu);
        if (std.mem.readInt(u32, plain.iwram[0..4], .little) != 0) break;
    }
    const natural = std.mem.readInt(u32, plain.iwram[0..4], .little);
    try std.testing.expect(natural != 0);

    // Same program under runUntil: both VCOUNT poll loops are auto-detected
    // and parked, yet they resume at their natural poll phase so the timer
    // sample and the cycle at the exit store match uninterrupted execution.
    var parked = try init(&rom);
    var idle_cpu: Cpu = .{};
    idle_cpu.cpsr |= 0x20;
    idle_cpu.r[15] = 0x08000000;
    var cycles: u64 = 0;
    while (cycles < 40000 and std.mem.readInt(u32, parked.iwram[0..4], .little) == 0) {
        try parked.runUntil(&idle_cpu, &cycles, 1);
    }
    try std.testing.expect(parked.idle.halts > 0);
    try std.testing.expect(parked.idle.poll_vcount);
    try std.testing.expect(parked.idle.poll_period > 0);
    try std.testing.expectEqual(natural, std.mem.readInt(u32, parked.iwram[0..4], .little));
    try std.testing.expectEqual(plain.dot, parked.dot);
}

// A CPU-started immediate DMA must be allowed to interleave with LDM/STM from
// IWRAM. Both instructions release the bus between their accesses, so the
// later access observes the DMA result (SWP, which locks the bus, is covered
// by its own AGBEEG test). Exercise the scheduler's overlap decision directly.
test "IWRAM LDM/STM observe a pending CPU-started DMA" {
    const Cpu = @import("cpu/arm7tdmi.zig");
    const Case = struct { name: []const u8, opcode: u32, reg1: u32, reg2: u32, expect: u32 };
    const cases = [_]Case{
        // ldmia r3, {r0,r1}: second word is the DMA destination word.
        .{ .name = "ldm", .opcode = 0xe8930003, .reg1 = 0xdeed, .reg2 = 0x11111111, .expect = 0xcafebabe },
        // stmia r3, {r1,r2}: second store lands on the DMA destination word.
        .{ .name = "stm", .opcode = 0xe8830006, .reg1 = 0xdeadbeef, .reg2 = 0x12345678, .expect = 0x12345678 },
    };
    for (cases) |case| {
        var b = try init(&.{ 0, 0, 0, 0 });
        var cpu: Cpu = .{};
        cpu.cpsr = 0x1f;
        cpu.r[15] = 0x03000000;
        cpu.r[3] = 0x03000200;
        cpu.r[1] = case.reg1;
        cpu.r[2] = case.reg2;
        b.write32(0x03000000, case.opcode);
        b.write32(0x03000004, 0xeafffffe); // b .
        b.write32(0x03000200, 0x11111111);
        b.write32(0x03000204, 0xdeadbeef);
        b.write32(0x03000300, 0xcafebabe);
        b.write32(0x040000d4, 0x03000300);
        b.write32(0x040000d8, 0x03000204);
        b.write16(0x040000dc, 1);
        b.dma.cpu_write = true;
        b.write16(0x040000de, 0x8400); // enable | 32-bit | immediate
        b.dma.cpu_write = false;
        for (0..16) |_| _ = try b.step(&cpu);
        if (std.mem.eql(u8, case.name, "ldm")) {
            try std.testing.expectEqual(case.expect, cpu.r[1]);
        } else {
            try std.testing.expectEqual(case.expect, b.read32(0x03000204));
        }
    }
}

// A baseline store into cached EWRAM code sets smc_bypass. Once the two-
// instruction bypass window has been retired the flag returns to zero and the
// cached executor reuses the rebuilt block: only a store inside the current
// cached op (seen through smc_bypass) may end the block.
test "Thumb SMC baseline bypass expiry reuses the rebuilt block cache" {
    const Cpu = @import("cpu/arm7tdmi.zig");
    // 0x00 ldr r0,[pc,#36] -> 0x2009; 0x02 ldr r1,[pc,#36] -> 0x02000010
    // 0x04 str r0,[r1] rewrites the instruction at 0x10; 0x06..0x0e set
    // r2..r6; 0x10 movs r7,#7 becomes movs r0,#9; 0x12 beq +0 (not taken).
    const code = [_]u16{ 0x4809, 0x490A, 0x6008, 0x2202, 0x2303, 0x2404, 0x2505, 0x2606, 0x2707, 0xD000 };
    var rom: [4]u8 = @splat(0);
    var plain = try init(&rom);
    var cached = try init(&rom);
    for ([_]*Self{ &plain, &cached }) |b| {
        for (code, 0..) |h, i| b.write16(0x02000000 + @as(u32, @intCast(i * 2)), h);
        b.write32(0x02000028, 0x2009);
        b.write32(0x0200002C, 0x02000010);
    }
    // Baseline reference: no block cache, live memory fetches.
    var ref: Cpu = .{ .cpsr = 0x20 };
    ref.r[15] = 0x02000000;
    var ref_steps: usize = 0;
    while (ref.r[15] != 0x02000014 and ref_steps < 200) : (ref_steps += 1) _ = try plain.step(&ref);
    try std.testing.expectEqual(@as(u32, 0x02000014), ref.r[15]);
    try std.testing.expectEqual(@as(u32, 9), ref.r[0]);

    var cpu: Cpu = .{ .cpsr = 0x20 };
    cpu.r[15] = 0x02000000;
    var cycles: u64 = 0;
    var guard: usize = 0;
    while (cpu.r[15] != 0x02000014 and guard < 200) : (guard += 1) try cached.runUntil(&cpu, &cycles, 1);
    try std.testing.expectEqual(@as(u32, 0x02000014), cpu.r[15]);
    for ([_]usize{ 0, 2, 3, 4, 5, 6 }) |i| try std.testing.expectEqual(ref.r[i], cpu.r[i]);
    try std.testing.expectEqual(@as(u32, 9), cpu.r[0]);
    try std.testing.expectEqual(@as(u32, 0), cpu.r[7]);
    const cache = cached.block_cache orelse return error.TestUnexpectedResult;
    // The store-in-block path must have run, yet after the two bypass
    // instructions the flag is back to zero and cache execution resumed.
    try std.testing.expectEqual(@as(u8, 0), cache.smc_bypass);
    // One more cached op must not re-enter the bypass window from stale state.
    try cached.runUntil(&cpu, &cycles, 1);
    try std.testing.expectEqual(@as(u8, 0), cache.smc_bypass);
}
