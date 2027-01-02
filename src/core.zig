// SPDX-License-Identifier: MPL-2.0
//! Machine lifecycle and the borrowed frame, audio and cartridge interfaces.
//!
//! `Core` stores its machine inline and keeps no persistent heap state of its
//! own, so it is large and shouldn't be copied repeatedly. Construction takes
//! no allocator, `reset` takes one for its temporary save image, and GBA
//! execution caches are allocated lazily. ROM, firmware and battery buffers
//! stay borrowed; `Frame.pixels` is valid only until the next step.
const std = @import("std");
const model_mod = @import("model.zig");
const Sm83 = @import("cpu/sm83.zig");
const Arm7tdmi = @import("cpu/arm7tdmi.zig");
const Gba = @import("gba.zig");
const Gb = @import("gb.zig");
const Snapshot = @import("snapshot.zig");
const GbaRtc = @import("gba/rtc.zig");
const GbaIdle = @import("gba/idle.zig").Idle;
const GbaOverrides = @import("gba/overrides.zig");
const Png = @import("format/png.zig");
const GbHardware = Gb.HardwareModel;
const GbMapper = Gb.GbMbc;
const gb_video = @import("gb/video.zig");
const devices = @import("cartridge/devices.zig");
const unlicensed = @import("cartridge/unlicensed.zig");
const camera = @import("cartridge/camera.zig");
const EReaderScanModule = @import("gba/ereader/scan.zig");
const BattleChipModule = @import("gba/battlechip.zig");
const GameBoyPlayerModule = @import("gba/gameboyplayer.zig");
const GbColorPresetModule = @import("gb/color_presets.zig");
const SaveKindModule = @import("gba/save.zig");

/// Cartridge mapper override for boards with a missing or wrong header.
pub const MapperKind = unlicensed.Kind;
/// Supported Game Boy cartridge mapper override (`mbc` in a GB override INI
/// section). Numeric values map through `gbMbcFromValue`.
pub const GbMbc = Gb.GbMbc;
/// Maps a numeric `mbc` override value to `GbMbc`, or null if unsupported.
pub const gbMbcFromValue = Gb.gbMbcFromValue;
/// Four BGR555 colors tinting DMG output, lightest to darkest.
pub const DmgPalette = gb_video.DmgPalette;
/// Full twelve-color DMG set: BG, OBJ palette 0 and OBJ palette 1 shades.
pub const DmgColors = gb_video.DmgColors;
/// Host luminance frame for the Game Boy Camera (112 rows x 128 samples).
pub const CameraImage = camera.Image;
/// e-Reader photo scanner: rectified luminance image -> dot strip -> queue.
pub const EReaderScan = EReaderScanModule;
/// Borrowed luminance image accepted by `Core.queueEreaderScan`.
pub const EReaderImage = EReaderScan.Image;
/// Scanner tuning for `Core.queueEreaderScan`.
pub const EReaderScanOptions = EReaderScan.Options;
/// Battle Chip Gate / Progress / Beast Link accessory protocol.
pub const BattleChip = BattleChipModule.BattleChip;
/// Game Boy Player normal-32 serial protocol and rumble state.
pub const GameBoyPlayer = GameBoyPlayerModule.GameBoyPlayer;
/// Named DMG palette presets and lookup, shared by embedders and the CLI.
pub const dmgPresets = gb_video.dmg_presets;
/// All 48 built-in GB color presets (four uniform DMG tints + 44 GBC/SGB).
pub const GbColorPresets = GbColorPresetModule;
/// Looks up a built-in 12-shade GB preset by name (case-insensitive).
pub const gbColorPresetByName = GbColorPresets.byName;
pub const dmgPaletteByName = gb_video.dmgPaletteByName;
/// `Model` selects the machine hardware; `.auto` resolves from header/firmware.
pub const Model = model_mod.Model;
/// Identifies a known boot firmware image by digest or CRC; see `model.zig`.
pub const firmwareModel = model_mod.firmwareModel;
/// Identifies a BIOS dump by its CRC32 checksum.
pub const firmwareModelByChecksum = model_mod.firmwareModelByChecksum;
/// Header-based Game Boy family detection for `Model.auto`.
pub const autoModelForRom = model_mod.autoModelForRom;
/// Validates a firmware image for a model, returning whether it is a known dump.
pub const knownFirmware = model_mod.knownFirmware;

/// One displayed frame; pixel storage belongs to the machine.
pub const Frame = struct {
    /// 160 GB/GBC, 240 GBA.
    width: u16,
    /// 144 GB/GBC, 160 GBA.
    height: u16,
    /// Borrowed until the next step; BGR555 with red in bits 0..4.
    pixels: []const u16,

    /// Expand to interleaved RGB24; `out` must be `pixels.len * 3` bytes.
    pub fn rgb24(self: Frame, out: []u8) void {
        std.debug.assert(out.len == self.pixels.len * 3);
        for (self.pixels, 0..) |pixel, i| {
            inline for (0..3) |channel| {
                const v: u8 = @intCast((pixel >> (channel * 5)) & 31);
                out[3 * i + channel] = (v << 3) | (v >> 2);
            }
        }
    }
};

/// Emulated Game Boy / Game Boy Color: SM83 CPU and GB bus, nominally 70224
/// dots per frame.
pub const GameBoy = Machine(Sm83, Gb, 456 * 154);
/// Emulated Game Boy Advance: ARM7TDMI CPU and GBA bus, nominally 280896 dots
/// per frame.
pub const GameBoyAdvance = Machine(Arm7tdmi, Gba, 1232 * 228);

/// Host-only callback invoked before every machine step. `context` is opaque to
/// the core; errors must be handled by the host (the callback returns void).
pub const StepHook = struct {
    context: *anyopaque,
    callback: *const fn (*anyopaque, *Core) void,
};

/// Cancels opposing direction pairs (Left+Right, Up+Down) in a Miyu key mask.
fn filterOpposing(mask: u16) u16 {
    var out = mask & 0x3ff;
    if (out & 0x30 == 0x30) out &= ~@as(u16, 0x30);
    if (out & 0xc0 == 0xc0) out &= ~@as(u16, 0xc0);
    return out;
}

/// Pairs a CPU with its bus in lockstep; `period` is the nominal dots per frame.
fn Machine(comptime Cpu: type, comptime Bus: type, comptime period: u32) type {
    return struct {
        cpu: Cpu,
        bus: Bus,
        cycles: u64 = 0,
        /// Host-only execution hook; never serialized into snapshots.
        step_hook: ?StepHook = null,
        /// Host-local input policy: when false, opposing direction pairs
        /// (Left+Right / Up+Down) cancel before reaching the key matrix.
        allow_opposing: bool = true,

        /// Runs one instruction or wait step, returning elapsed cycles; CPU and
        /// bus errors propagate.
        pub fn step(self: *@This()) !u8 {
            const elapsed = try self.bus.step(&self.cpu);
            std.debug.assert(elapsed != 0);
            self.cycles +%= elapsed;
            return elapsed;
        }

        fn runFrame(self: *@This()) !void {
            const left = period - self.cycles % period;
            if (@hasDecl(Bus, "runUntil")) return self.bus.runUntil(&self.cpu, &self.cycles, left);
            const start = self.cycles;
            while (self.cycles -% start < left) {
                if (@hasDecl(Bus, "idleFrame") and self.cpu.halted) {
                    const dots = self.bus.idleFrame(left - (self.cycles -% start));
                    if (dots != 0) {
                        self.cycles +%= dots;
                        continue;
                    }
                }
                _ = try self.step();
            }
        }
    };
}

/// Either machine, picked at runtime. The active tag also fixes which cartridge
/// features and save formats are available.
pub const Core = union(enum) {
    gb: GameBoy,
    gba: GameBoyAdvance,
    /// Idle-loop policy selected by a host (mGBA's idleOptimization option).
    pub const IdleMode = enum { auto, known, off };

    // Local alias avoids the ambiguity between this nested name and the
    // top-level `core.GbMbc` export inside method signatures.
    const MbcOverride = GbMapper;
    /// Supported Game Boy mapper override values; reachable from the package
    /// root as `Core.GbMbc`.
    pub const GbMbc = MbcOverride;

    /// Effective hardware capabilities for a model and cartridge. `gbc_auto`
    /// reads the CGB flag at 0x143 (bit 7); `auto` resolves the header via
    /// `autoModelForRom`; short ROMs error when the bus is built.
    const Modes = struct { cgb_hw: bool, cgb_mode: bool, sgb: bool, sgb2: bool = false, hardware: GbHardware = .dmg };
    fn initGbCpu(hardware: GbHardware, cgb_hw: bool, cgb_mode: bool) Sm83 {
        return switch (hardware) {
            .sgb => Sm83.initSgb(),
            .sgb2 => Sm83.initSgb2(),
            .mgb => .{ .a = 0xff, .f = 0xb0, .bc = 0x13, .de = 0xd8, .hl = 0x14d },
            .agb => .{
                .a = 0x11,
                .f = 0,
                .bc = 0x0100,
                .de = if (cgb_mode) 0xff56 else 0x0008,
                .hl = if (cgb_mode) 0x000d else 0x007c,
                .cgb_mode = cgb_mode,
            },
            else => Sm83.initModel(cgb_hw, cgb_mode),
        };
    }

    fn modes(model: Model, rom: []const u8) Modes {
        const cgb_cart = rom.len >= 0x150 and rom[0x143] & 0x80 != 0;
        return switch (model) {
            .auto => modes(autoModelForRom(rom), rom),
            .gb => .{ .cgb_hw = false, .cgb_mode = false, .sgb = false, .hardware = .dmg },
            .mgb => .{ .cgb_hw = false, .cgb_mode = false, .sgb = false, .hardware = .mgb },
            .dmg0 => .{ .cgb_hw = false, .cgb_mode = false, .sgb = false, .hardware = .dmg0 },
            .gbc => .{ .cgb_hw = true, .cgb_mode = true, .sgb = false, .hardware = .cgb },
            .cgb0 => .{ .cgb_hw = true, .cgb_mode = true, .sgb = false, .hardware = .cgb0 },
            .cgbe => .{ .cgb_hw = true, .cgb_mode = true, .sgb = false, .hardware = .cgbe },
            .gbc_auto => .{ .cgb_hw = true, .cgb_mode = cgb_cart, .sgb = false, .hardware = .cgb },
            .agb => .{ .cgb_hw = true, .cgb_mode = cgb_cart, .sgb = false, .hardware = .agb },
            .scgb => .{ .cgb_hw = true, .cgb_mode = cgb_cart, .sgb = true, .hardware = .scgb },
            .sgb => .{ .cgb_hw = false, .cgb_mode = false, .sgb = true, .hardware = .sgb },
            .sgb2 => .{ .cgb_hw = false, .cgb_mode = false, .sgb = true, .sgb2 = true, .hardware = .sgb2 },
            .gba => .{ .cgb_hw = false, .cgb_mode = false, .sgb = false },
        };
    }

    /// Create a machine from a cartridge image, skipping firmware startup;
    /// `rom` is borrowed and must outlive the core. Validation errors are
    /// returned untouched.
    pub inline fn init(model: Model, rom: []const u8) !Core {
        return initWithMbc(model, rom, null, null);
    }

    /// Like `init` but uses `mapper` instead of the header; GBA returns
    /// `error.InvalidMapper` for an override.
    pub fn initWithMapper(model: Model, rom: []const u8, mapper: ?MapperKind) !Core {
        return initWithMbc(model, rom, mapper, null);
    }

    /// Like `initWithMapper`, but also forces the GB cartridge mapper from a
    /// config `mbc` override (`GbMbc`; see `gbMbcFromValue`). An explicit
    /// unlicensed `mapper` wins over `mbc`; both are ignored for `.auto`/GB
    /// model selection. GBA returns `error.InvalidMapper` if either override
    /// is non-null.
    pub fn initWithMbc(model: Model, rom: []const u8, mapper: ?MapperKind, mbc: ?MbcOverride) !Core {
        // Return directly: a local Core would duplicate the machine on small stacks.
        if (model == .gba and (mapper != null or mbc != null)) return error.InvalidMapper;
        const m = modes(model, rom);
        return switch (model) {
            .auto, .gb, .gbc, .gbc_auto, .sgb, .sgb2, .mgb, .agb, .scgb, .dmg0, .cgb0, .cgbe => blk: {
                const bus = try std.heap.page_allocator.create(Gb);
                defer std.heap.page_allocator.destroy(bus);
                try bus.initWithHardwareIntoMbc(rom, m.hardware, m.cgb_mode, mapper, mbc);
                break :blk .{ .gb = .{ .cpu = initGbCpu(m.hardware, m.cgb_hw, m.cgb_mode), .bus = bus.* } };
            },
            .gba => blk: {
                // Heap temporary: never build the ~710 KiB Gba on the stack of
                // a caller that only needs the returned Core.
                const bus = try std.heap.page_allocator.create(Gba);
                defer std.heap.page_allocator.destroy(bus);
                try bus.initInto(rom);
                break :blk .{ .gba = .{ .cpu = .{}, .bus = bus.* } };
            },
        };
    }

    /// Initializes caller-owned storage in place; previous contents are
    /// discarded, borrowed buffers stay borrowed.
    pub noinline fn initInto(self: *Core, model: Model, rom: []const u8, mapper: ?MapperKind) !void {
        return self.initIntoWithMbc(model, rom, mapper, null);
    }

    /// Like `initInto`, with a Game Boy `mbc` override applied at
    /// construction. See `initWithMbc` for precedence and GBA handling.
    /// `self` must be uninitialised storage or a Core that was already deinitialised;
    /// call `deinit` first when re-initialising an existing Core.
    pub noinline fn initIntoWithMbc(self: *Core, model: Model, rom: []const u8, mapper: ?MapperKind, mbc: ?MbcOverride) !void {
        if (model == .gba and (mapper != null or mbc != null)) return error.InvalidMapper;
        switch (model) {
            .auto, .gb, .gbc, .gbc_auto, .sgb, .sgb2, .mgb, .agb, .scgb, .dmg0, .cgb0, .cgbe => {
                const m = modes(model, rom);
                self.* = .{ .gb = .{ .cpu = initGbCpu(m.hardware, m.cgb_hw, m.cgb_mode), .bus = undefined } };
                try self.gb.bus.initWithHardwareIntoMbc(rom, m.hardware, m.cgb_mode, mapper, mbc);
            },
            .gba => {
                self.* = .{ .gba = .{ .cpu = .{}, .bus = undefined } };
                try self.gba.bus.initInto(rom);
            },
        }
    }

    /// Creates a machine that resets into `firmware` instead of skipping startup.
    /// Both images are borrowed; `firmware` must match the model's size.
    pub inline fn initWithBios(model: Model, rom: []const u8, firmware: []const u8) !Core {
        return boot(model, rom, firmware, null);
    }

    /// `initWithBios` with an explicit mapper, for a missing/wrong header.
    pub fn boot(model: Model, rom: []const u8, firmware: []const u8, mapper: ?MapperKind) !Core {
        var core: Core = undefined;
        try core.bootInto(model, rom, firmware, mapper);
        return core;
    }

    /// `boot` into caller-owned storage; `core` must be uninitialised or already
    /// deinitialised since its previous contents are overwritten. For `.auto`, known firmware picks
    /// the model first (CGB BIOS boots GBC, GBA BIOS boots GBA, and so on);
    /// custom/unknown firmware falls back to `autoModelForRom(rom)`.
    pub fn bootInto(core: *Core, model: Model, rom: []const u8, firmware: []const u8, mapper: ?MapperKind) !void {
        return core.bootIntoWithMbc(model, rom, firmware, mapper, null);
    }

    /// Like `bootInto`, with a Game Boy `mbc` override applied at
    /// construction. Model resolution and firmware validation are unchanged;
    /// GBA returns `error.InvalidMapper` when either override is non-null.
    pub fn bootIntoWithMbc(core: *Core, model: Model, rom: []const u8, firmware: []const u8, mapper: ?MapperKind, mbc: ?MbcOverride) !void {
        const resolved: Model = if (model == .auto) blk: {
            const known = try knownFirmware(.auto, firmware);
            if (known) {
                if (firmwareModel(firmware)) |detected| break :blk detected;
            }
            break :blk autoModelForRom(rom);
        } else model;
        _ = try knownFirmware(resolved, firmware);
        try core.initIntoWithMbc(resolved, rom, mapper, mbc);
        switch (core.*) {
            .gb => |*m| {
                m.bus.boot = firmware;
                m.bus.firmware = firmware;
                m.bus.video.write(0xff40, 0);
                m.bus.io[15] = 0;
                m.bus.timer.divider = 0;
                m.cpu = .{ .pc = 0, .sp = 0, .a = 0, .f = 0, .bc = 0, .de = 0, .hl = 0, .cgb_mode = m.bus.video.cgb };
            },
            .gba => |*m| {
                m.bus.firmware = firmware;
                m.bus.io[0x300] = 0;
                m.cpu.r = @splat(0);
                m.cpu.banks = @splat(@splat(0));
                m.cpu.cpsr = 0xd3;
            },
        }
    }

    /// Caller owns the returned snapshot. ROM and firmware bytes are excluded.
    pub fn saveState(self: *const Core, allocator: std.mem.Allocator) ![]u8 {
        return Snapshot.encode(allocator, self);
    }

    /// Restore a snapshot for the same model, cartridge and firmware.
    pub fn loadState(self: *Core, allocator: std.mem.Allocator, data: []const u8) !void {
        try Snapshot.decode(allocator, self, data);
    }

    /// Materializes a deferred GBA DAC grid sample so host-visible audio state
    /// matches the eager per-grid reference at this API boundary.
    inline fn flushAudioPending(self: *Core) void {
        switch (self.*) {
            .gb => {},
            .gba => |*m| {
                m.bus.audio.syncDebt();
                m.bus.audio.psg.flushGbaPending(&m.bus.audio.dac);
                // The prescaler phase is derived from the PSG clock; keep the
                // serialized field in sync for host-visible state.
                m.bus.timer_phase = m.bus.timerPhase();
            },
        }
    }

    /// Program counter of the next instruction or fetch address.
    pub fn pc(self: *const Core) u32 {
        return switch (self.*) {
            .gb => |*m| m.cpu.pc,
            .gba => |*m| m.cpu.r[15],
        };
    }

    /// Execute one instruction or wait step and return the elapsed cycles.
    pub fn step(self: *Core) !u8 {
        switch (self.*) {
            inline else => |*machine| {
                if (machine.step_hook) |hook| hook.callback(hook.context, self);
                const elapsed = try machine.step();
                self.flushAudioPending();
                return elapsed;
            },
        }
    }

    /// Installs or clears a host-only pre-step hook for both machine kinds.
    /// The hook is not part of snapshots; the callback receives the Core so it
    /// can inspect the PC and mutate guest state through public APIs.
    pub fn setStepHook(self: *Core, hook: ?StepHook) void {
        switch (self.*) {
            inline else => |*machine| machine.step_hook = hook,
        }
    }

    /// Advance to the next nominal frame boundary even when the LCD is off.
    /// With a host step hook installed, instruction batching/idle skipping is
    /// bypassed so the hook sees every instruction on both machine kinds.
    pub fn runFrame(self: *Core) !Frame {
        switch (self.*) {
            inline else => |*machine| if (machine.step_hook == null) try machine.runFrame() else switch (self.*) {
                .gb => |*m| {
                    const period: u64 = 456 * 154;
                    const start = m.cycles;
                    const left = period - start % period;
                    while (m.cycles -% start < left) {
                        // Invoke the hook directly on the local machine instead of
                        // paying another Core union dispatch per instruction.
                        if (m.step_hook) |hook| hook.callback(hook.context, self);
                        _ = try m.step();
                    }
                },
                .gba => |*m| {
                    const period: u64 = 1232 * 228;
                    const start = m.cycles;
                    const left = period - start % period;
                    while (m.cycles -% start < left) {
                        if (m.step_hook) |hook| hook.callback(hook.context, self);
                        _ = try m.step();
                    }
                },
            },
        }
        self.flushAudioPending();
        return self.frame();
    }

    /// Pixels of the most recently completed frame; the slice is borrowed and its
    /// contents change every step.
    pub fn frame(self: *const Core) Frame {
        return switch (self.*) {
            .gb => |*m| if (m.bus.video.sgb.enabled and m.bus.video.sgb_border)
                .{ .width = 256, .height = 224, .pixels = &m.bus.video.sgb.frame }
            else
                .{ .width = 160, .height = 144, .pixels = &m.bus.video.pixels },
            .gba => |*m| .{ .width = 240, .height = 160, .pixels = &m.bus.pixels },
        };
    }

    /// Moves up to `out.len` stereo frames into `out`; returns frames written.
    pub fn drainAudio(self: *Core, out: [][2]i16) usize {
        self.flushAudioPending();
        return switch (self.*) {
            inline else => |*m| m.bus.audio.drain(out),
        };
    }

    /// Selects the output sample rate (8,000–192,000 Hz); queued frames at the
    /// old rate are dropped.
    pub fn setAudioSampleRate(self: *Core, rate: u32) error{InvalidSampleRate}!void {
        self.flushAudioPending();
        switch (self.*) {
            .gb => |*m| try m.bus.audio.setSampleRate(rate),
            .gba => |*m| try m.bus.audio.psg.setSampleRate(rate),
        }
    }

    /// Current output sample rate in Hz (48,000 unless changed by the host).
    pub fn audioSampleRate(self: *const Core) u32 {
        return switch (self.*) {
            .gb => |*m| m.bus.audio.sample_rate,
            .gba => |*m| m.bus.audio.psg.sample_rate,
        };
    }

    /// Save types accepted by `setSaveKind`.
    pub const SaveKind = SaveKindModule.Kind;

    /// Forces the GBA save type before the first step; later calls or GB cores
    /// return `error.InvalidSaveOverride`.
    pub fn setSaveKind(self: *Core, kind: SaveKind) !void {
        if (self.* != .gba or self.gba.cycles != 0) return error.InvalidSaveOverride;
        self.gba.bus.save.kind = kind;
        self.gba.bus.save.inferred = false;
        self.gba.bus.save.ambiguous = false;
    }

    /// Battery image size: cartridge RAM plus the standard clock trailer when
    /// the cartridge has an RTC. GBA SIIRTC trailers are 16 bytes, GB MBC3
    /// trailers are 48 bytes, and TAMA5/HuC3 keep their 40/136-byte images.
    pub fn saveSize(self: *Core) usize {
        return switch (self.*) {
            .gb => |*m| m.bus.ram_size + m.bus.clockSize() + m.bus.flashSize(),
            .gba => |*m| m.bus.save.bytes().len + @as(usize, if (m.bus.rtc.enabled) GbaRtc.trailer_size else 0),
        };
    }

    /// Serializes battery data into `out`, which must be exactly `saveSize()`
    /// bytes: raw battery data followed by the standard clock trailer for RTC
    /// cartridges. `now` is Unix seconds and is only used by RTC cartridges.
    pub fn writeSave(self: *Core, out: []u8, now: i64) !void {
        if (out.len != self.saveSize()) return error.InvalidSaveSize;
        switch (self.*) {
            .gb => |*m| {
                const b = &m.bus;
                // The MBC6 flash is a caller-owned buffer that may be absent;
                // reject before touching `out` so a failed save is atomic.
                if (b.flashSize() != 0 and b.flash == null) return error.MissingFlashBuffer;
                @memcpy(out[0..b.ram_size], b.sram[0..b.ram_size]);
                if (b.flash) |flash| @memcpy(out[b.ram_size..], flash);
                if (b.hasClock()) b.writeClock(out[b.ram_size..], now);
            },
            .gba => |*m| {
                const bytes = m.bus.save.bytes();
                @memcpy(out[0..bytes.len], bytes);
                if (m.bus.rtc.enabled) m.bus.rtc.save(out[bytes.len..], now);
            },
        }
    }

    /// Raw cartridge battery (save RAM) size in bytes, excluding RTC/clock trailer.
    /// This is the storage `SAVESTATE.SAVEDATA` guards when loading a snapshot;
    /// RTC state is held separately.
    pub fn batterySize(self: *Core) usize {
        return switch (self.*) {
            .gb => |*m| m.bus.ram_size + m.bus.flashSize(),
            .gba => |*m| m.bus.save.bytes().len,
        };
    }

    /// Borrows the live raw battery bytes when the machine keeps them
    /// contiguous (GBA): the address is stable for the core's lifetime and the
    /// length is `batterySize()`. GB machines keep SRAM and flash in separate
    /// buffers and return null.
    pub fn batteryPtr(self: *Core) ?[*]u8 {
        return switch (self.*) {
            .gb => null,
            .gba => |*m| m.bus.save.bytes().ptr,
        };
    }

    /// Copies raw battery bytes into `out` (must be `batterySize()` bytes).
    /// Clock/RTC trailers not included; use `writeSave` for full image.
    pub fn readBattery(self: *Core, out: []u8) !void {
        if (out.len != self.batterySize()) return error.InvalidSaveSize;
        switch (self.*) {
            .gb => |*m| {
                if (m.bus.flashSize() != 0 and m.bus.flash == null) return error.MissingFlashBuffer;
                @memcpy(out[0..m.bus.ram_size], m.bus.sram[0..m.bus.ram_size]);
                if (m.bus.flash) |flash| @memcpy(out[m.bus.ram_size..], flash);
            },
            .gba => |*m| @memcpy(out, m.bus.save.bytes()),
        }
    }

    /// Overwrites raw battery bytes from `data` (must be `batterySize()` bytes).
    /// RTC/clock state is left untouched; use `loadSave` for a full image.
    pub fn writeBattery(self: *Core, data: []const u8) !void {
        if (data.len != self.batterySize()) return error.InvalidSaveSize;
        switch (self.*) {
            .gb => |*m| {
                if (m.bus.flashSize() != 0 and m.bus.flash == null) return error.MissingFlashBuffer;
                @memcpy(m.bus.sram[0..m.bus.ram_size], data[0..m.bus.ram_size]);
                if (m.bus.flash) |flash| @memcpy(flash, data[m.bus.ram_size..]);
            },
            .gba => |*m| @memcpy(m.bus.save.bytes(), data),
        }
    }

    /// Applies a battery image: raw battery, optionally + standard clock trailer
    /// (GBA 16 bytes, GB MBC3 48). HuC3/TAMA5 use exact 136/40-byte images
    /// (HuC3 136, TAMA5 40). Any
    /// other length (incl. retired legacy trailers) is rejected with
    /// `error.InvalidSaveSize`. A 512-byte EEPROM may carry the 7680-byte tail
    /// of an 8 KiB save (type upgrade); legacy 512-byte MBC2 images repack into
    /// 256-byte packed format. `now` is Unix seconds; length/RTC validation
    /// runs before RAM changes and EEPROM upgrade.
    pub fn loadSave(self: *Core, data: []const u8, now: i64) !void {
        switch (self.*) {
            .gb => |*m| {
                const b = &m.bus;
                const base = b.ram_size + b.flashSize();
                if (b.flashSize() != 0 and b.flash == null) return error.MissingFlashBuffer;
                // Legacy Miyu MBC2: 512 bytes, one nibble per byte; accept and
                // repack into the 256-byte cart layout.
                if (b.mapper == .mbc2 and b.flashSize() == 0 and !b.hasClock() and base == 0x100 and data.len == 512) {
                    for (0..0x100) |i| b.sram[i] = (data[2 * i] & 0x0f) | ((data[2 * i + 1] & 0x0f) << 4);
                    return;
                }
                if (b.hasClock()) {
                    if (data.len != base + b.clockSize()) return error.InvalidSaveSize;
                    try b.loadClock(data[base..], now);
                } else if (data.len != base) {
                    return error.InvalidSaveSize;
                }
                if (b.flash) |flash| @memcpy(flash, data[b.ram_size..base]);
                @memcpy(b.sram[0..b.ram_size], data[0..b.ram_size]);
            },
            .gba => |*m| {
                const save = &m.bus.save;
                const base = save.bytes().len;
                const eeprom512 = save.kind == .eeprom512;
                if (m.bus.rtc.enabled) {
                    const trailer = GbaRtc.trailer_size;
                    if (data.len == base + trailer) {
                        try m.bus.rtc.load(data[base..], now);
                        @memcpy(save.bytes(), data[0..base]);
                    } else if (eeprom512 and data.len == 8192 + trailer) {
                        try m.bus.rtc.load(data[8192..], now);
                        save.kind = .eeprom8k;
                        @memcpy(save.bytes(), data[0..8192]);
                    } else {
                        return error.InvalidSaveSize;
                    }
                } else {
                    if (data.len == base) {
                        @memcpy(save.bytes(), data);
                    } else if (eeprom512 and data.len == 8192) {
                        save.kind = .eeprom8k;
                        @memcpy(save.bytes(), data);
                    } else {
                        return error.InvalidSaveSize;
                    }
                }
            },
        }
    }

    /// Resets to post-boot CPU/peripheral state, keeping ROM, battery,
    /// RTC/device state and attached serial accessories. `now` stamps RTC
    /// battery trailers; loaded firmware restarts from the boot entry.
    pub fn reset(self: *Core, allocator: std.mem.Allocator, now: i64) !void {
        const save_size = self.saveSize();
        const save = try allocator.alloc(u8, save_size);
        defer allocator.free(save);
        try self.writeSave(save, now);
        // Resetting rebuilds the machine from defaults, which would silently
        // restore the audio output rate to 48 kHz while the host device stays
        // at its selected rate. Keep the host choice across a console reset.
        const audio_rate = self.audioSampleRate();
        switch (self.*) {
            .gb => |*m| try resetGb(m),
            .gba => |*m| try resetGba(m),
        }
        try self.setAudioSampleRate(audio_rate);
        try self.loadSave(save, now);
    }

    /// Releases heap-owned transients (GBA Thumb block cache and AGB Print ring).
    /// Call before destroying a Core, or before re-initialising its storage; safe
    /// to call repeatedly and does not take ownership of the ROM or firmware.
    pub fn deinit(self: *Core) void {
        switch (self.*) {
            .gb => {},
            .gba => |*m| m.bus.deinit(),
        }
    }

    noinline fn resetGb(m: anytype) !void {
        const rom = m.bus.rom;
        const cgb_hw = m.bus.cgb_hw;
        const cgb_mode = m.bus.video.cgb;
        const hardware = m.bus.model;
        const firmware = m.bus.firmware;
        const flash = m.bus.flash;
        // Cart peripherals are host-supplied, not part of battery/RTC image;
        // reset keeps image, printer + accelerometer readings from host.
        const camera_image = m.bus.camera.image;
        const printer_enabled = m.bus.printer.enabled;
        const serial_peer = m.bus.serial.peer;
        const rtc_host = m.bus.rtc.host_clock;
        const huc3_ir_input = m.bus.clock_mapper.ir_input;
        const mbc7_tilt_x = m.bus.mbc7.tilt_x;
        const mbc7_tilt_y = m.bus.mbc7.tilt_y;
        const mbc7_has_tilt = m.bus.mbc7.has_tilt;
        // Host presentation settings, not guest hardware: rebuild defaults from
        // the ROM would otherwise silently re-enable the SGB border and revert
        // a custom DMG tint on every console reset.
        const sgb_border = m.bus.video.sgb_border;
        const dmg_palette = m.bus.video.dmg_palette;
        // Rebuild with the active mapper so a forced `mbc` override (or explicit
        // unlicensed mapper) survives reset; auto-detected multicarts return null,
        // re-detected from the header.
        const mbc = m.bus.activeMbc();
        m.cpu = initGbCpu(hardware, cgb_hw, cgb_mode);
        try m.bus.initWithHardwareIntoMbc(rom, hardware, cgb_mode, null, mbc);
        m.bus.flash = flash;
        m.bus.camera.image = camera_image;
        m.bus.printer.enabled = printer_enabled;
        m.bus.serial.peer = serial_peer;
        m.bus.rtc.setHostClock(rtc_host);
        m.bus.mbc7.tilt_x = mbc7_tilt_x;
        m.bus.mbc7.tilt_y = mbc7_tilt_y;
        m.bus.mbc7.has_tilt = mbc7_has_tilt;
        m.bus.video.sgb_border = sgb_border;
        m.bus.video.dmg_palette = dmg_palette;
        m.bus.clock_mapper.ir_input = huc3_ir_input;
        if (firmware) |image| {
            m.bus.boot = image;
            m.bus.firmware = image;
            m.bus.video.write(0xff40, 0);
            m.bus.io[15] = 0;
            m.bus.timer.divider = 0;
            m.cpu = .{ .pc = 0, .sp = 0, .a = 0, .f = 0, .bc = 0, .de = 0, .hl = 0, .cgb_mode = m.bus.video.cgb };
        }
    }

    noinline fn resetGba(m: anytype) !void {
        const rom = m.bus.rom;
        const save_kind = m.bus.save.kind;
        const save_inferred = m.bus.save.inferred;
        const save_ambiguous = m.bus.save.ambiguous;
        const gpio = m.bus.gpio;
        const rtc = m.bus.rtc;
        const gbp = m.bus.sio.gbp;
        const gbp_detection = m.bus.gbp_detection;
        const gate = m.bus.sio.battlechip;
        const firmware = m.bus.firmware;
        const idle_override = m.bus.idle.override_addr;
        const debug_sink = m.bus.debug_sink;
        const debug_sink_ctx = m.bus.debug_sink_ctx;
        const trace = m.bus.trace;
        // A config-attached or detected e-Reader is host hardware wiring (and
        // holds queued cards/scan state), so it survives the rebuild like GPIO,
        // RTC and the Game Boy Player attachment do.
        const reader = m.bus.reader;
        // Reset re-initialises the bus from scratch; release its lazily allocated
        // caches first so repeated resets do not leak them.
        m.bus.deinit();
        m.cpu = .{};
        try m.bus.initInto(rom);
        m.bus.idle.configure(if (idle_override == GbaIdle.none) null else idle_override);
        m.bus.save.kind = save_kind;
        m.bus.save.inferred = save_inferred;
        m.bus.save.ambiguous = save_ambiguous;
        m.bus.gpio = gpio;
        m.bus.rtc = rtc;
        // Host debug/trace sinks survive reset; console latch/buffer don't.
        m.bus.debug_sink = debug_sink;
        m.bus.debug_sink_ctx = debug_sink_ctx;
        m.bus.trace = trace;
        m.bus.sio.gbp = gbp;
        m.bus.gbp_detection = gbp_detection;
        m.bus.sio.battlechip = gate;
        // The e-Reader is host-attached hardware with queued state, so it
        // survives the rebuild like GPIO, RTC and the Game Boy Player above.
        m.bus.reader = reader;
        if (firmware) |image| {
            m.bus.firmware = image;
            m.bus.io[0x300] = 0;
        }
        if (firmware != null) {
            m.cpu.r = @splat(0);
            m.cpu.banks = @splat(@splat(0));
            m.cpu.cpsr = 0xd3;
        }
    }

    /// Sets the GBA idle-loop address override. `null` clears it and re-enables
    /// auto-detection; an explicit address disables auto-detection. No-op on GB/GBC.
    pub fn setIdleLoop(self: *Core, address: ?u32) void {
        switch (self.*) {
            .gb => {},
            .gba => |*m| m.bus.idle.configure(address),
        }
    }

    /// Selects the GBA idle-loop policy like mGBA's `idleOptimization` option.
    /// `auto` keeps miyu's automatic detection, `known` uses the per-game
    /// address table (no auto-detection when absent), and `off` disables idle
    /// parking entirely. Host-local; selectors survive `Core.reset`.
    pub fn setIdleOptimization(self: *Core, mode: IdleMode) void {
        switch (self.*) {
            .gb => {},
            .gba => |*m| {
                const address: u32 = switch (mode) {
                    .auto => GbaIdle.none,
                    .known => if (GbaOverrides.find(m.bus.rom)) |entry|
                        (entry.idle_loop orelse GbaIdle.disabled)
                    else
                        GbaIdle.disabled,
                    .off => GbaIdle.disabled,
                };
                if (address == GbaIdle.none) {
                    m.bus.idle.configure(null);
                } else {
                    m.bus.idle.configure(address);
                }
            },
        }
    }

    /// Sets host tilt readings. GBA uses 12-bit values centred at 0x3a0;
    /// GB/MBC7 uses the 16-bit values read live at 0xa020-0xa05f, centred at
    /// 0x81d0 (mid-scale; no host call leaves the no-sensor fallback). No-op
    /// for GB carts without MBC7.
    pub fn setTilt(self: *Core, x: u16, y: u16) void {
        switch (self.*) {
            .gb => |*m| {
                m.bus.mbc7.tilt_x = x;
                m.bus.mbc7.tilt_y = y;
                m.bus.mbc7.has_tilt = true;
            },
            .gba => |*m| m.bus.gpio.setTiltInput(x, y),
        }
    }

    /// Normalised tilt input: each axis clamps to -1..+1 (NaN reads as level),
    /// 0 at the hardware centre. GBA maps piecewise into the 12-bit 0..0xFFF
    /// window around 0x3A0; MBC7 into the 16-bit 0..0xFFFF window around 0x81D0.
    /// Shares the latch path with `setTilt`.
    pub fn setTiltNormalized(self: *Core, x: f32, y: f32) void {
        switch (self.*) {
            .gb => |*m| {
                m.bus.mbc7.tilt_x = devices.mbc7TiltFromNormalized(x);
                m.bus.mbc7.tilt_y = devices.mbc7TiltFromNormalized(y);
                m.bus.mbc7.has_tilt = true;
            },
            .gba => |*m| m.bus.gpio.setTiltInput(devices.gbaTiltFromNormalized(x), devices.gbaTiltFromNormalized(y)),
        }
    }

    /// Supplies or clears the host luminance frame for a Game Boy Camera cart.
    /// The 112x128 samples run 0 black to 255 white; the camera expands them
    /// when the game writes register 0. GB only, else `error.InvalidModel`.
    pub fn setCameraImage(self: *Core, image: ?CameraImage) !void {
        switch (self.*) {
            .gb => |*m| m.bus.camera.image = image,
            .gba => return error.InvalidModel,
        }
    }

    /// Queues a raw pre-decoded e-Reader card dump (5456, 3520, 2912, 2112,
    /// 2076, 1872, 1344 or 1308 bytes). Returns `ExpectedEReader` on non-e-Reader
    /// machines, `InvalidCard` for bad sizes, `CardQueueFull` when the 16-slot
    /// queue is full.
    pub fn queueEreaderCard(self: *Core, data: []const u8) !void {
        if (self.* != .gba) return error.ExpectedEReader;
        const reader = if (self.gba.bus.reader) |*r| r else return error.ExpectedEReader;
        if (reader.queueCard(data)) return;
        if (reader.queued == reader.cards.len) return error.CardQueueFull;
        return error.InvalidCard;
    }

    /// Scans a host luminance image into dots and queues the result on an
    /// attached e-Reader. The image must cover the 992x40 dot grid in the
    /// chosen region (whole image by default); see `EReaderScan`. The image is
    /// borrowed only for this call. Errors: `ExpectedEReader`, `InvalidImage`,
    /// `InvalidRegion`, `ImageTooSmall`, `InvalidInkPercent`, `CardQueueFull`.
    pub fn queueEreaderScan(self: *Core, image: EReaderImage, options: EReaderScanOptions) !void {
        if (self.* != .gba) return error.ExpectedEReader;
        const reader = if (self.gba.bus.reader) |*r| r else return error.ExpectedEReader;
        const strip = try EReaderScan.scan(image, options);
        if (!reader.queueStrip(strip)) return error.CardQueueFull;
    }

    /// Decodes a PNG card image (RGBA/RGB/grayscale/palette), converts to page
    /// luminance, scans into dots for an attached e-Reader. See
    /// `EReaderScan.scanPng`; `allocator` owns only temporary image buffers.
    /// Errors: `ExpectedEReader`, `InvalidPng`, `UnsupportedPng`, `OutOfMemory`,
    /// `InvalidRegion`, `ImageTooSmall`, `InvalidInkPercent`, `CardQueueFull`.
    pub fn queueEreaderPng(self: *Core, allocator: std.mem.Allocator, png_bytes: []const u8, options: EReaderScanOptions) !void {
        if (self.* != .gba) return error.ExpectedEReader;
        const reader = if (self.gba.bus.reader) |*r| r else return error.ExpectedEReader;
        const strip = try EReaderScan.scanPng(allocator, png_bytes, options);
        if (!reader.queueStrip(strip)) return error.CardQueueFull;
    }

    /// Enables or disables a host-attached Game Boy Printer on the serial
    /// link. GB only, else `error.InvalidModel`.
    pub fn setPrinterEnabled(self: *Core, enabled: bool) !void {
        switch (self.*) {
            .gb => |*m| m.bus.printer.enabled = enabled,
            .gba => return error.InvalidModel,
        }
    }

    /// True when a Game Boy Printer is attached; false on GBA.
    pub fn printerEnabled(self: *const Core) bool {
        return switch (self.*) {
            .gb => |*m| m.bus.printer.enabled,
            .gba => false,
        };
    }

    /// Number of completed Game Boy Printer pages; 0 on GBA.
    pub fn printerPages(self: *const Core) u32 {
        return switch (self.*) {
            .gb => |*m| m.bus.printer.pages,
            .gba => 0,
        };
    }

    /// Shade (0 white .. 3 black) of the last completed Game Boy Printer page
    /// at (x, y); null on GBA. Out-of-page positions read 0.
    pub fn printerPixel(self: *const Core, x: usize, y: usize) ?u2 {
        return switch (self.*) {
            .gb => |*m| m.bus.printer.pixel(x, y),
            .gba => null,
        };
    }

    /// Set the raw GBA gyro rate shifted out on the next sample. No-op on GB/GBC.
    pub fn setGyro(self: *Core, rate: u16) void {
        switch (self.*) {
            .gb => {},
            .gba => |*m| m.bus.gpio.setGyroRate(rate),
        }
    }

    /// Set the GBA solar level: 0 brightest, 255 darkest. No-op on GB/GBC.
    pub fn setSolar(self: *Core, light: u8) void {
        switch (self.*) {
            .gb => {},
            .gba => |*m| m.bus.gpio.setSolarLevel(light),
        }
    }

    /// Load GBA RTC from Unix seconds (2000..2099); keeps ticking after.
    /// `writeSave`/`loadSave` take host `now` to persist and fast-forward while closed.
    /// Errors: `RtcUnavailable`, `InvalidRtcTime`.
    pub fn setRtcTime(self: *Core, unix_seconds: i64) !void {
        if (self.* != .gba or !self.gba.bus.rtc.enabled) return error.RtcUnavailable;
        try self.gba.bus.rtc.setUnix(unix_seconds);
    }

    /// Callback type for the optional host wall-clock RTC source.
    pub const RtcHostClock = GbaRtc.HostClock;

    /// Enables, replaces or clears (`null`) the host wall-clock RTC source.
    /// While active, GBA date/time latches sample the callback's UTC Unix
    /// seconds instead of advancing with emulated cycles, so the clock stays
    /// correct under fast-forward and pause. `setRtcTime` pins the displayed
    /// time even in host mode. For MBC3 RTC carts the callback supplies elapsed
    /// Unix seconds between synchronizations (latch, RTC write, save) instead;
    /// its register interface has no absolute calendar. Passing null resumes
    /// deterministic emulated ticking from the current registers. Host-local:
    /// not part of snapshots. Errors: `RtcUnavailable` when the cart has no
    /// GBA RTC or MBC3 RTC interface (HuC3/TAMA5 clocks are separate).
    pub fn setRtcHostClock(self: *Core, clock: ?RtcHostClock) !void {
        switch (self.*) {
            .gba => |*m| {
                if (!m.bus.rtc.enabled) return error.RtcUnavailable;
                m.bus.rtc.setHostClock(clock);
            },
            .gb => |*m| {
                if (!m.bus.hasMbc3Rtc()) return error.RtcUnavailable;
                m.bus.rtc.setHostClock(if (clock) |c| .{ .context = c.context, .now = c.now } else null);
            },
        }
    }

    /// Sets the RTC local offset in minutes east of UTC (-720..+840). Applied
    /// to host-sourced and pinned calendars; the battery trailer still stores
    /// the local BCD calendar and a UTC last-latch timestamp. Host-local and
    /// not snapshotted. Errors: `RtcUnavailable`, `InvalidRtcOffset`.
    pub fn setRtcUtcOffsetMinutes(self: *Core, minutes: i32) !void {
        if (self.* != .gba or !self.gba.bus.rtc.enabled) return error.RtcUnavailable;
        try self.gba.bus.rtc.setUtcOffsetMinutes(minutes);
    }

    /// Current rumble motor level (GBA GPIO, or GB MBC5/unlicensed motor).
    /// Poll after stepping or per frame.
    pub fn rumble(self: *const Core) bool {
        return switch (self.*) {
            .gb => |*m| m.bus.rumble,
            .gba => |*m| m.bus.gpio.rumble_motor or if (m.bus.sio.gbp) |gbp| gbp.rumble else false,
        };
    }

    /// Press active-high keys in mask order A, B, Select, Start, Right, Left, Up, Down, R, L
    /// (bits above 9 ignored; R/L do nothing on GB).
    pub fn setKeys(self: *Core, mask: u16) void {
        switch (self.*) {
            .gb => |*m| m.bus.setKeys(@truncate(if (m.allow_opposing) mask else filterOpposing(mask))),
            .gba => |*m| m.bus.setKeys(if (m.allow_opposing) mask & 0x3ff else filterOpposing(mask)),
        }
    }

    /// Host-local input policy (not snapshotted): when disabled, a held
    /// Left+Right or Up+Down pair is cancelled before reaching the machine.
    pub fn setAllowOpposingDirections(self: *Core, enabled: bool) void {
        switch (self.*) {
            inline else => |*m| m.allow_opposing = enabled,
        }
    }

    /// Current active-high key mask (bits 0..9 as above), read from machine state.
    pub fn keys(self: *const Core) u16 {
        return switch (self.*) {
            .gb => |*m| m.bus.keys,
            .gba => |*m| ~std.mem.readInt(u16, m.bus.io[0x130..0x132], .little) & 0x3ff,
        };
    }

    /// Selects the four-tone DMG tint; SGB/CGB use their own palette data. Host
    /// presentation setting, not part of snapshots.
    pub fn setDmgPalette(self: *Core, colors: DmgPalette) !void {
        try self.setDmgColors(gb_video.expandDmgPalette(colors));
    }

    /// Attaches a Battle Chip Gate-compatible accessory to the GBA serial port.
    /// Detach any local multiplayer cable first. GBA-only, else `InvalidModel`.
    pub fn attachBattleChipGate(self: *Core, flavor: BattleChip.Flavor) !void {
        switch (self.*) {
            .gba => |*machine| machine.bus.sio.battlechip = BattleChip.init(flavor),
            .gb => return error.InvalidModel,
        }
    }

    /// Removes an attached Battle Chip Gate.
    pub fn detachBattleChipGate(self: *Core) void {
        if (self.* == .gba) self.gba.bus.sio.battlechip = null;
    }

    /// Enables or disables Game Boy Player logo auto-detection at VBlank.
    /// Disabled by default (matching the reference's non-forced mode); host
    /// config `hardware=0x40` or this call enables the detection path.
    pub fn setGbpDetection(self: *Core, enabled: bool) void {
        if (self.* == .gba) self.gba.bus.gbp_detection = enabled;
    }

    /// Attaches a Game Boy Player on the GBA normal-32 serial port using the
    /// standard GBP protocol. GBA-only, else `InvalidModel`.
    pub fn attachGameBoyPlayer(self: *Core) !void {
        switch (self.*) {
            .gba => |*machine| machine.bus.sio.gbp = .{ .keys_active = true },
            .gb => return error.InvalidModel,
        }
    }

    /// Removes an attached Game Boy Player.
    pub fn detachGameBoyPlayer(self: *Core) void {
        if (self.* == .gba) self.gba.bus.sio.gbp = null;
    }

    /// Sets the host-side HuC3 IR receiver line (LSB read in IR mode 0xE).
    pub fn setHuc3IrInput(self: *Core, high: bool) void {
        if (self.* == .gb and self.gb.bus.mapper == .huc3) self.gb.bus.clock_mapper.ir_input = high;
    }

    /// Last HuC3 IR output bit written by the guest (IR mode).
    pub fn huc3IrOutput(self: *const Core) bool {
        return self.* == .gb and self.gb.bus.mapper == .huc3 and self.gb.bus.clock_mapper.ir_output;
    }

    /// HuC3 buzzer tone (0..3) if speaker-enable nibble is 1 and HuC3 is active, else null.
    /// Host-only alarm policy; actual tone state lives in mapped registers.
    pub fn huc3BuzzerTone(self: *const Core) ?u8 {
        if (self.* == .gb and self.gb.bus.mapper == .huc3) return self.gb.bus.clock_mapper.buzzerTone();
        return null;
    }

    /// Show/hide the SGB border. When off, `frame()` reports the 160x144 GB window;
    /// state is retained so re-enabling is instant. Host-local, not serialized.
    pub fn setSgbBorder(self: *Core, enabled: bool) void {
        if (self.* == .gb) self.gb.bus.video.sgb_border = enabled;
    }

    /// Independent BG/OBJ palettes (per-title colorization). Host presentation only.
    pub fn setDmgColors(self: *Core, colors: DmgColors) !void {
        switch (self.*) {
            .gb => |*machine| machine.bus.video.dmg_palette = colors,
            .gba => return error.InvalidModel,
        }
    }

    /// Pick one of 48 built-in GB color presets by case-insensitive name.
    /// Host-only. Errors: `InvalidPalette`, `InvalidModel` on GBA.
    pub fn setDmgColorsByName(self: *Core, name: []const u8) !void {
        const preset = GbColorPresets.byName(name) orelse return error.InvalidPalette;
        try self.setDmgColors(preset.colors);
    }
};

// Builds machine in caller-owned `core` slot via `initInto`, so tests that
// reinitialize repeatedly never reserve a 700 KiB by-value `Core` temporary
// on the small test-runner stack.
noinline fn initTestCore(core: *Core, model: Model, rom: []const u8) !void {
    try core.initInto(model, rom, null);
}

test "RGB24 preserves channel order and expands five-bit components" {
    const frame: Frame = .{ .width = 3, .height = 1, .pixels = &.{ 0x001f, 0x0200, 0x7c00 } };
    var out: [9]u8 = undefined;
    frame.rgb24(&out);
    try std.testing.expectEqualSlices(u8, &.{ 255, 0, 0, 0, 132, 0, 0, 0, 255 }, &out);
}

test "e-Reader maps registers and restores the queued strip" {
    const a = std.testing.allocator;
    const core = try a.create(Core);
    defer a.destroy(core);
    var rom: [256]u8 = @splat(0);
    rom[0xac..0xb0].* = "PSAE".*;
    try initTestCore(core, .gba, &rom);
    const b = &core.gba.bus;
    try std.testing.expectEqual(131072, core.saveSize());
    b.write16(0x0df80000, 0x1234);
    try std.testing.expectEqual(4, b.read16(0x0df80000));
    const card: [1872]u8 = @splat(0);
    try std.testing.expect(b.reader.?.queueCard(&card));
    const snapshot = try core.saveState(a);
    defer a.free(snapshot);
    b.reader.?.queued = 0;
    try core.loadState(a, snapshot);
    try std.testing.expectEqual(1, b.reader.?.queued);
}

test "e-Reader public APIs queue raw cards and scanned luminance images" {
    const a = std.testing.allocator;
    const core = try a.create(Core);
    defer a.destroy(core);
    var rom: [256]u8 = @splat(0);
    rom[0xac..0xb0].* = "PSAE".*;
    try initTestCore(core, .gba, &rom);
    var plain: [512]u8 = @splat(0);
    try std.testing.expectError(error.InvalidCard, core.queueEreaderCard(&plain));
    const card: [1308]u8 = @splat(0);
    try core.queueEreaderCard(&card);
    try std.testing.expectEqual(@as(u8, 1), core.gba.bus.reader.?.queued);
    try std.testing.expectError(error.InvalidCard, core.queueEreaderCard(plain[0..100]));

    var input: [1308]u8 = undefined;
    for (&input, 0..) |*v, i| v.* = @truncate(i * 31 + 3);
    var expected: EReaderScan.Strip = undefined;
    expected.load(&input);
    var pixels: [EReaderScan.dot_width * EReaderScan.dot_height]u8 = undefined;
    for (0..EReaderScan.dot_height) |y| {
        for (0..EReaderScan.dot_width) |x| {
            pixels[y * EReaderScan.dot_width + x] = if (expected.get(x, y) != 0) 15 else 240;
        }
    }
    try core.queueEreaderScan(.{ .pixels = &pixels, .width = EReaderScan.dot_width, .height = EReaderScan.dot_height }, .{});
    try std.testing.expectEqual(@as(u8, 2), core.gba.bus.reader.?.queued);
    // cards[1] is the scanned strip, queued behind the raw zero card.
    try std.testing.expectEqualDeep(expected, core.gba.bus.reader.?.cards[1]);
    try std.testing.expectError(error.ImageTooSmall, core.queueEreaderScan(.{ .pixels = &pixels, .width = 16, .height = 16 }, .{}));

    // PNG input goes through the same scanner; test allocator buffers are freed.
    var rgb: [EReaderScan.dot_width * EReaderScan.dot_height * 3]u8 = undefined;
    for (pixels, 0..) |v, i| rgb[i * 3 ..][0..3].* = .{ v, v, v };
    const png_bytes = try Png.encode(a, &rgb, EReaderScan.dot_width, EReaderScan.dot_height, .rgb);
    defer a.free(png_bytes);
    try core.queueEreaderPng(a, png_bytes, .{});
    try std.testing.expectEqual(@as(u8, 3), core.gba.bus.reader.?.queued);
    try std.testing.expectEqualDeep(expected, core.gba.bus.reader.?.cards[2]);
    try std.testing.expectError(error.InvalidPng, core.queueEreaderPng(a, "not a png", .{}));

    // The API rejects non-e-Reader machines.
    var rom_gb: [512]u8 = @splat(0);
    try initTestCore(core, .gb, &rom_gb);
    try std.testing.expectError(error.ExpectedEReader, core.queueEreaderCard(&card));
    try std.testing.expectError(error.ExpectedEReader, core.queueEreaderScan(.{ .pixels = &pixels, .width = EReaderScan.dot_width, .height = EReaderScan.dot_height }, .{}));
    try std.testing.expectError(error.ExpectedEReader, core.queueEreaderPng(a, png_bytes, .{}));
}

test "manual mapper overrides an unknown cartridge header" {
    const a = std.testing.allocator;
    const core = try a.create(Core);
    defer a.destroy(core);
    var rom: [32768]u8 = @splat(0);
    rom[0x147] = 0xaf;
    core.* = try .initWithMapper(.gb, &rom, .wisdom_tree);
    try std.testing.expect(core.gb.bus.mapper == .unlicensed);
}

test "gbc_auto with a DMG-only header boots CGB hardware in compatibility mode" {
    const a = std.testing.allocator;
    const core = try a.create(Core);
    defer a.destroy(core);
    var rom: [0x8000]u8 = @splat(0);
    core.* = try .init(.gbc_auto, &rom);
    const compat = &core.gb;
    try std.testing.expect(compat.bus.cgb_hw and !compat.bus.video.cgb and !compat.cpu.cgb_mode);
    try std.testing.expectEqual(@as(u8, 0x11), compat.cpu.a);
    try std.testing.expectEqual(@as(u8, 0x80), compat.cpu.f);
    try std.testing.expectEqual(@as(u16, 0x0000), compat.cpu.bc);
    try std.testing.expectEqual(@as(u16, 0x0008), compat.cpu.de);
    try std.testing.expectEqual(@as(u16, 0x007c), compat.cpu.hl);
    try std.testing.expectEqual(@as(u8, 0x26), compat.bus.read(0xff04));
    try std.testing.expectEqual(@as(u8, 0xc8), compat.bus.read(0xff68));
    try std.testing.expectEqual(@as(u8, 0xd0), compat.bus.read(0xff6a));
    try std.testing.expectEqual(@as(u8, 0xfe), compat.bus.read(0xff4f));
    try std.testing.expectEqual(@as(u8, 0xff), compat.bus.read(0xff4d));
    try std.testing.expectEqual(@as(u8, 0xff), compat.bus.read(0xff70));
    try std.testing.expectEqual(@as(u8, 0x00), compat.bus.read(0xff72));
    try std.testing.expectEqual(@as(u8, 0x8f), compat.bus.read(0xff75));
}

test "gbc_auto with a CGB header matches forced CGB mode" {
    const a = std.testing.allocator;
    const core = try a.create(Core);
    defer a.destroy(core);
    var rom: [0x8000]u8 = @splat(0);
    rom[0x143] = 0x80;
    core.* = try .init(.gbc_auto, &rom);
    try std.testing.expect(core.gb.bus.cgb_hw and core.gb.bus.video.cgb and core.gb.cpu.cgb_mode);
    try std.testing.expectEqual(@as(u8, 0x2f), core.gb.bus.read(0xff04));
    try std.testing.expectEqual(@as(u8, 0xc0), core.gb.bus.read(0xff68));
    try std.testing.expectEqual(@as(u16, 0xff56), core.gb.cpu.de);
}

test "auto model detects CGB, SGB and DMG from the cartridge header" {
    const a = std.testing.allocator;
    const core = try a.create(Core);
    defer a.destroy(core);
    // 512-byte image, header type 0x147 = 0 (plain ROM); enough for a header.
    var rom: [0x200]u8 = @splat(0);
    try std.testing.expectEqual(Model.gb, autoModelForRom(&rom));
    try initTestCore(core, .auto, &rom);
    try std.testing.expect(core.* == .gb);
    try std.testing.expect(!core.gb.bus.cgb_hw and !core.gb.bus.video.cgb);
    try std.testing.expect(!core.gb.bus.video.sgb.enabled and !core.gb.bus.sgb2);
    try std.testing.expectEqual(@as(u8, 0xab), core.gb.bus.read(0xff04)); // DMG post-boot DIV

    // CGB flag at 0x143 (bit 7) selects CGB hardware in CGB mode.
    rom[0x143] = 0x80;
    try std.testing.expectEqual(Model.gbc, autoModelForRom(&rom));
    try std.testing.expectEqual(Model.gb, autoModelForRom(rom[0..0x14f])); // short image: no header
    try initTestCore(core, .auto, &rom);
    try std.testing.expect(core.gb.bus.cgb_hw and core.gb.bus.video.cgb and core.gb.cpu.cgb_mode);
    try std.testing.expect(!core.gb.bus.video.sgb.enabled);
    try std.testing.expectEqual(@as(u8, 0x2f), core.gb.bus.read(0xff04)); // CGB post-boot DIV

    // SGB title: 0x146 = 0x03 (SGB functions), old licensee 0x14B = 0x33.
    rom[0x143] = 0;
    rom[0x146] = 0x03;
    rom[0x14b] = 0x33;
    try std.testing.expectEqual(Model.sgb, autoModelForRom(&rom));
    try initTestCore(core, .auto, &rom);
    try std.testing.expect(core.gb.bus.video.sgb.enabled and !core.gb.bus.sgb2);
    try std.testing.expect(!core.gb.bus.cgb_hw and !core.gb.bus.video.cgb);
    try std.testing.expectEqual(@as(u8, 0x30), core.gb.bus.io[0]); // SGB JOYP post-boot
    try std.testing.expectEqual(@as(u8, 0xd8), core.gb.bus.read(0xff04));

    // Both flags set: CGB is checked first, matching the reference order.
    rom[0x143] = 0x80;
    try std.testing.expectEqual(Model.gbc, autoModelForRom(&rom));
    rom[0x143] = 0;
    // Either SGB marker alone still yields a plain DMG cartridge.
    rom[0x14b] = 0;
    try std.testing.expectEqual(Model.gb, autoModelForRom(&rom));
    try initTestCore(core, .auto, &rom);
    try std.testing.expect(!core.gb.bus.video.sgb.enabled and !core.gb.bus.cgb_hw);
    rom[0x14b] = 0x33;
    rom[0x146] = 0x02;
    try std.testing.expectEqual(Model.gb, autoModelForRom(&rom));
    try initTestCore(core, .auto, &rom);
    try std.testing.expect(!core.gb.bus.video.sgb.enabled);
}

test "auto boot resolves custom firmware by its size via the header fallback" {
    const a = std.testing.allocator;
    const core = try a.create(Core);
    defer a.destroy(core);
    var rom: [0x200]u8 = @splat(0);
    const fw256: [256]u8 = @splat(0x11);
    const fw2304: [2304]u8 = @splat(0x22);
    const fw300: [300]u8 = @splat(0x33);
    // Unknown 256-byte firmware on a plain header -> DMG with a custom BIOS.
    try core.bootInto(.auto, &rom, &fw256, null);
    try std.testing.expect(core.* == .gb);
    try std.testing.expect(!core.gb.bus.cgb_hw and !core.gb.bus.video.cgb);
    try std.testing.expect(core.gb.bus.boot != null and core.gb.bus.firmware != null);
    try std.testing.expectEqual(@as(u8, 0x11), core.gb.bus.read(0));
    // CGB header + unknown 2304-byte firmware -> GBC boot.
    rom[0x143] = 0x80;
    try core.bootInto(.auto, &rom, &fw2304, null);
    try std.testing.expect(core.* == .gb);
    try std.testing.expect(core.gb.bus.cgb_hw and core.gb.bus.video.cgb and core.gb.cpu.cgb_mode);
    try std.testing.expectEqual(@as(u8, 0x22), core.gb.bus.read(0));
    try std.testing.expectEqual(@as(u16, 0), core.gb.bus.timer.divider); // bootInto resets DIV
    // A 2304-byte BIOS does not fit the DMG selected by a plain header.
    rom[0x143] = 0;
    try std.testing.expectError(error.InvalidBiosSize, core.bootInto(.auto, &rom, &fw2304, null));
    // Neither does a 300-byte image belong to any model.
    try std.testing.expectError(error.InvalidBiosSize, core.bootInto(.auto, &rom, &fw300, null));
}

test "gbc forces CGB mode while gb stays DMG hardware" {
    const a = std.testing.allocator;
    const core = try a.create(Core);
    defer a.destroy(core);
    var rom: [0x8000]u8 = @splat(0);
    rom[0x143] = 0x80;
    core.* = try .init(.gb, &rom);
    try std.testing.expect(!core.gb.bus.cgb_hw and !core.gb.bus.video.cgb);
    try std.testing.expectEqual(@as(u8, 0xab), core.gb.bus.read(0xff04));
    try std.testing.expectEqual(@as(u8, 0xff), core.gb.bus.read(0xff4f));
    rom[0x143] = 0;
    try initTestCore(core, .gbc, &rom);
    try std.testing.expect(core.gb.bus.cgb_hw and core.gb.bus.video.cgb and core.gb.cpu.cgb_mode);
    try std.testing.expectEqual(@as(u8, 0x2f), core.gb.bus.read(0xff04));
}

test "host sensor API drives GBA tilt, gyro, solar and rumble and snapshots" {
    const a = std.testing.allocator;
    const core = try a.create(Core);
    defer a.destroy(core);
    core.* = try .init(.gba, &.{ 0, 0, 0, 0 });
    const b = &core.gba.bus;
    b.gpio.tilt = true;
    b.gpio.gyro = true;
    b.gpio.solar = true;
    b.gpio.rumble = true;
    core.setTilt(0x123, 0x456);
    core.setGyro(0xa4c1);
    core.setSolar(7);
    try std.testing.expectEqual(@as(u16, 0x123), b.gpio.tilt_input_x);
    try std.testing.expectEqual(@as(u16, 0x456), b.gpio.tilt_input_y);
    try std.testing.expectEqual(@as(u16, 0xa4c1), b.gpio.gyro_rate);
    try std.testing.expectEqual(@as(u8, 7), b.gpio.solar_level);
    // The cartridge latches the host readings into its tilt register window.
    b.write8(0x0e008000, 0x55);
    b.write8(0x0e008100, 0xaa);
    try std.testing.expectEqual(0x23, b.read8(0x0e008200));
    try std.testing.expectEqual(0x81, b.read8(0x0e008300));
    try std.testing.expectEqual(0x56, b.read8(0x0e008400));
    try std.testing.expectEqual(0x04, b.read8(0x0e008500));
    b.write16(0x080000c6, 8);
    b.write16(0x080000c4, 8);
    try std.testing.expect(core.rumble());
    b.write16(0x080000c4, 0);
    try std.testing.expect(!core.rumble());
    const snapshot = try core.saveState(a);
    defer a.free(snapshot);
    core.setTilt(0, 0);
    core.setGyro(0);
    core.setSolar(0);
    try core.loadState(a, snapshot);
    const restored = &core.gba.bus;
    try std.testing.expectEqual(@as(u16, 0x123), restored.gpio.tilt_input_x);
    try std.testing.expectEqual(@as(u16, 0xa4c1), restored.gpio.gyro_rate);
    try std.testing.expectEqual(@as(u8, 7), restored.gpio.solar_level);
}

test "runtime save width probes keep loaded bytes across grow and shrink" {
    const a = std.testing.allocator;
    const core = try a.create(Core);
    defer a.destroy(core);
    var rom: [512]u8 = @splat(0);
    core.* = try .init(.gba, &rom);
    var raw512: [512]u8 = undefined;
    for (&raw512, 0..) |*v, i| v.* = @truncate(i * 7 + 1);
    core.gba.bus.save.kind = .eeprom512;
    try core.loadSave(&raw512, 0);
    try std.testing.expectEqual(@as(usize, 512), core.saveSize());
    // 14-bit DMA probe widens the part; old bytes stay in front.
    core.gba.bus.save.dmaCount(81);
    try std.testing.expectEqual(Core.SaveKind.eeprom8k, core.gba.bus.save.kind);
    try std.testing.expectEqual(@as(usize, 8192), core.saveSize());
    const wide = try a.alloc(u8, 8192);
    defer a.free(wide);
    try core.writeSave(wide, 0);
    try std.testing.expectEqualSlices(u8, &raw512, wide[0..512]);
    try std.testing.expect(std.mem.allEqual(u8, wide[512..], 0xff));
    // Later 6-bit probe narrows it again, leaving the first 512 B untouched.
    core.gba.bus.save.dmaCount(9);
    try std.testing.expectEqual(Core.SaveKind.eeprom512, core.gba.bus.save.kind);
    const narrow = try a.alloc(u8, 512);
    defer a.free(narrow);
    try core.writeSave(narrow, 0);
    try std.testing.expectEqualSlices(u8, &raw512, narrow);
    // Flash64 -> Flash128 via bank select keeps the original 64 KiB at offset 0.
    core.* = try .init(.gba, &rom);
    core.gba.bus.save.kind = .flash64;
    var raw64: [65536]u8 = undefined;
    for (&raw64, 0..) |*v, i| v.* = @truncate(i * 13 + 3);
    try core.loadSave(&raw64, 0);
    core.gba.bus.save.write(0x0e005555, 0xaa);
    core.gba.bus.save.write(0x0e002aaa, 0x55);
    core.gba.bus.save.write(0x0e005555, 0xb0);
    core.gba.bus.save.write(0x0e000000, 1);
    try std.testing.expectEqual(Core.SaveKind.flash128, core.gba.bus.save.kind);
    try std.testing.expectEqual(@as(usize, 131072), core.saveSize());
    const flash = try a.alloc(u8, 131072);
    defer a.free(flash);
    try core.writeSave(flash, 0);
    try std.testing.expectEqualSlices(u8, &raw64, flash[0..65536]);
    try std.testing.expect(std.mem.allEqual(u8, flash[65536..], 0xff));
}

test "hooked runFrame visits every instruction and allows guest writes" {
    const a = std.testing.allocator;
    const Probe = struct {
        calls: u32 = 0,
        fn on(ctx: *anyopaque, core: *Core) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.calls += 1;
            if (core.pc() == 0x100 and core.* == .gb) core.gb.bus.write(0xc000, 0x5a);
        }
    };
    var rom: [0x8000]u8 = @splat(0);
    const core = try a.create(Core);
    defer a.destroy(core);
    try initTestCore(core, .gb, &rom);
    var probe: Probe = .{};
    core.setStepHook(.{ .context = &probe, .callback = Probe.on });
    _ = try core.runFrame();
    try std.testing.expect(probe.calls > 1000);
    try std.testing.expectEqual(@as(u8, 0x5a), core.gb.bus.read(0xc000));
}

test "host step hook runs before each step, survives reset and is excluded from snapshots" {
    const a = std.testing.allocator;
    const Probe = struct {
        calls: u32 = 0,
        pc: u32 = 0,
        fn on(ctx: *anyopaque, core: *Core) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.calls += 1;
            self.pc = core.pc();
        }
    };
    var rom: [0x8000]u8 = @splat(0);
    rom[0x100] = 0x00;
    const hooked = try a.create(Core);
    defer a.destroy(hooked);
    const plain = try a.create(Core);
    defer a.destroy(plain);
    try initTestCore(hooked, .gb, &rom);
    try initTestCore(plain, .gb, &rom);
    var probe: Probe = .{};
    hooked.setStepHook(.{ .context = &probe, .callback = Probe.on });
    // Host-only hook bytes are not part of the snapshot wire (compare the
    // untouched machines before stepping either one).
    const a_state = try hooked.saveState(a);
    defer a.free(a_state);
    const b_state = try plain.saveState(a);
    defer a.free(b_state);
    try std.testing.expectEqualSlices(u8, a_state, b_state);
    const before = hooked.pc();
    _ = try hooked.step();
    try std.testing.expectEqual(@as(u32, 1), probe.calls);
    try std.testing.expectEqual(before, probe.pc);
    try hooked.reset(a, 0);
    _ = try hooked.step();
    try std.testing.expectEqual(@as(u32, 2), probe.calls);
    hooked.setStepHook(null);
}

test "GB revision hardware models initialize, reset and snapshot with distinct tags" {
    const a = std.testing.allocator;
    const core = try a.create(Core);
    defer a.destroy(core);
    const rom: [0x8000]u8 = @splat(0);
    const cases = [_]struct { model: Model, hw: GbHardware, cgb_hw: bool, a: u8 }{
        .{ .model = .mgb, .hw = .mgb, .cgb_hw = false, .a = 0xff },
        .{ .model = .dmg0, .hw = .dmg0, .cgb_hw = false, .a = 0x01 },
        .{ .model = .cgb0, .hw = .cgb0, .cgb_hw = true, .a = 0x11 },
        .{ .model = .cgbe, .hw = .cgbe, .cgb_hw = true, .a = 0x11 },
        .{ .model = .agb, .hw = .agb, .cgb_hw = true, .a = 0x11 },
        .{ .model = .scgb, .hw = .scgb, .cgb_hw = true, .a = 0x11 },
    };
    for (cases) |case| {
        core.* = try .init(case.model, &rom);
        try std.testing.expectEqual(case.hw, core.gb.bus.model);
        try std.testing.expectEqual(case.cgb_hw, core.gb.bus.cgb_hw);
        try std.testing.expectEqual(case.a, core.gb.cpu.a);
        if (case.hw == .scgb) try std.testing.expect(core.gb.bus.video.sgb.enabled);
        const state = try core.saveState(a);
        defer a.free(state);
        try core.reset(a, 0);
        try std.testing.expectEqual(case.hw, core.gb.bus.model);
        try core.loadState(a, state);
        try std.testing.expectEqual(case.hw, core.gb.bus.model);
    }
}

test "SGB border toggle selects a 160x144 window; built-in color presets apply 12 shades" {
    const a = std.testing.allocator;
    const core = try a.create(Core);
    defer a.destroy(core);
    var rom: [0x8000]u8 = @splat(0);
    try initTestCore(core, .sgb, &rom);
    try std.testing.expect(core.gb.bus.video.sgb.enabled);
    try std.testing.expectEqual(@as(usize, 256), core.frame().width);
    try std.testing.expectEqual(@as(usize, 224), core.frame().height);
    core.setSgbBorder(false);
    try std.testing.expectEqual(@as(usize, 160), core.frame().width);
    try std.testing.expectEqual(@as(usize, 144), core.frame().height);
    try std.testing.expect(core.frame().pixels.ptr == &core.gb.bus.video.pixels);
    core.setSgbBorder(true);
    try std.testing.expectEqual(@as(usize, 256), core.frame().width);
    const preset = GbColorPresets.byName("GBC Red \u{2191}A").?;
    try core.setDmgColorsByName("gbc red \u{2191}a");
    try std.testing.expectEqual(preset.colors, core.gb.bus.video.dmg_palette);
    try std.testing.expectEqual(@as(u16, 0x36be), GbColorPresets.byName("SGB 4-A").?.colors[0]);
    try std.testing.expectError(error.InvalidPalette, core.setDmgColorsByName("no such palette"));
}

test "setTiltNormalized drives GBA and MBC7 raw sensors" {
    const a = std.testing.allocator;
    const core = try a.create(Core);
    defer a.destroy(core);
    core.* = try .init(.gba, &.{ 0, 0, 0, 0 });
    core.setTiltNormalized(1, -1);
    try std.testing.expectEqual(@as(u16, 0xfff), core.gba.bus.gpio.tilt_input_x);
    try std.testing.expectEqual(@as(u16, 0x000), core.gba.bus.gpio.tilt_input_y);
    core.setTiltNormalized(std.math.nan(f32), 0.5);
    try std.testing.expectEqual(@as(u16, 0x3a0), core.gba.bus.gpio.tilt_input_x);
    try std.testing.expect(core.gba.bus.gpio.tilt_input_y > 0x3a0);
    var rom_gb: [512]u8 = @splat(0);
    try initTestCore(core, .gb, &rom_gb);
    core.setTiltNormalized(-1, 1);
    try std.testing.expect(core.gb.bus.mbc7.has_tilt);
    try std.testing.expectEqual(@as(u16, 0x0000), core.gb.bus.mbc7.tilt_x);
    try std.testing.expectEqual(@as(u16, 0xffff), core.gb.bus.mbc7.tilt_y);
}

test "host RTC time persists in the battery trailer and fast-forwards" {
    const a = std.testing.allocator;
    const core = try a.create(Core);
    defer a.destroy(core);
    var rom: [0x100]u8 = @splat(0);
    rom[0x20..0x28].* = "SIIRTC_V".*;
    try initTestCore(core, .gba, &rom);
    try core.setRtcTime(1_700_000_000); // 2023-11-14 22:13:20 UTC
    try std.testing.expectEqual([7]u8{ 23, 11, 14, 2, 22, 13, 20 }, core.gba.bus.rtc.clock);
    const size = core.saveSize();
    const out = try a.alloc(u8, size);
    defer a.free(out);
    try core.writeSave(out, 1_700_000_000);
    try initTestCore(core, .gba, &rom);
    try core.loadSave(out, 1_700_003_600);
    try std.testing.expectEqual([7]u8{ 23, 11, 14, 2, 23, 13, 20 }, core.gba.bus.rtc.clock);
    try std.testing.expectError(error.InvalidRtcTime, core.setRtcTime(0));
    var gb_rom: [0x8000]u8 = @splat(0);
    try initTestCore(core, .gb, &gb_rom);
    try std.testing.expectError(error.RtcUnavailable, core.setRtcTime(1_700_000_000));
}

test "GBA RTC save uses one 16-byte trailer and rejects other lengths" {
    const a = std.testing.allocator;
    const core = try a.create(Core);
    defer a.destroy(core);
    var rom: [0x100]u8 = @splat(0);
    rom[0x20..0x28].* = "SIIRTC_V".*;
    try initTestCore(core, .gba, &rom);
    try core.setRtcTime(1_700_000_000); // 2023-11-14 22:13:20 UTC
    core.gba.bus.rtc.fraction = 9;
    const base = core.gba.bus.save.bytes().len;
    const size = core.saveSize();
    try std.testing.expectEqual(base + 16, size);

    // Raw battery data followed by seven BCD fields, control and u64 timestamp.
    core.gba.bus.save.bytes()[0] = 0x5a;
    core.gba.bus.save.bytes()[base - 1] = 0xa5;
    const image = try a.alloc(u8, size);
    defer a.free(image);
    try core.writeSave(image, 1_700_000_000);
    try std.testing.expectEqual(@as(u8, 0x5a), image[0]);
    try std.testing.expectEqualSlices(u8, &.{ 0x23, 0x11, 0x14, 0x02, 0x22, 0x13, 0x20, 0x40 }, image[base .. base + 8]);
    try std.testing.expectEqual(@as(u64, 1_700_000_000), std.mem.readInt(u64, image[base + 8 ..][0..8], .little));
    try initTestCore(core, .gba, &rom);
    try core.loadSave(image, 1_700_003_600);
    try std.testing.expectEqual([7]u8{ 23, 11, 14, 2, 23, 13, 20 }, core.gba.bus.rtc.clock);
    try std.testing.expectEqual(@as(u32, 0), core.gba.bus.rtc.fraction);
    try std.testing.expectEqual(@as(u8, 0x5a), core.gba.bus.save.bytes()[0]);
    try std.testing.expectEqual(@as(u8, 0xa5), core.gba.bus.save.bytes()[base - 1]);

    // Truncated images and the retired 24-byte trailer length are rejected.
    try std.testing.expectError(error.InvalidSaveSize, core.loadSave(image[0 .. size - 1], 1_700_003_660));
    const retired = try a.alloc(u8, base + 24);
    defer a.free(retired);
    @memset(retired, 0);
    @memcpy(retired[0..base], image[0..base]);
    try std.testing.expectError(error.InvalidSaveSize, core.loadSave(retired, 1_700_003_660));

    // Malformed trailer fields fail before RAM changes.
    const bad = try a.dupe(u8, image);
    defer a.free(bad);
    bad[base + 2] = 0x32;
    try std.testing.expectError(error.InvalidRtc, core.loadSave(bad, 1_700_003_660));
    try std.testing.expectEqual([7]u8{ 23, 11, 14, 2, 23, 13, 20 }, core.gba.bus.rtc.clock);
    try std.testing.expectEqual(@as(u8, 0x5a), core.gba.bus.save.bytes()[0]);
}

test "GB MBC3 RTC save uses one 48-byte trailer; HuC3 and TAMA5 keep fixed sizes" {
    const a = std.testing.allocator;
    const core = try a.create(Core);
    defer a.destroy(core);
    var rom: [0x8000]u8 = @splat(0);
    rom[0x147] = 0x10; // MBC3 + timer + RAM + battery
    rom[0x149] = 2; // 8 KiB RAM
    try initTestCore(core, .gbc, &rom);
    const base = core.gb.bus.ram_size;
    try std.testing.expectEqual(@as(usize, 8192), base);
    try std.testing.expectEqual(base + 48, core.saveSize());

    core.gb.bus.rtc.regs = .{ 59, 59, 23, 255, 1 };
    core.gb.bus.rtc.snapshot = .{ 59, 59, 23, 255, 1 };
    core.gb.bus.sram[1] = 42;
    const image = try a.alloc(u8, base + 48);
    defer a.free(image);
    try core.writeSave(image, 100);
    try std.testing.expectEqual(@as(u32, 59), std.mem.readInt(u32, image[base..][0..4], .little));
    try std.testing.expectEqual(@as(u32, 1), std.mem.readInt(u32, image[base + 16 ..][0..4], .little));
    try std.testing.expectEqual(@as(u32, 59), std.mem.readInt(u32, image[base + 20 ..][0..4], .little));
    try std.testing.expectEqual(@as(u64, 100), std.mem.readInt(u64, image[base + 40 ..][0..8], .little));
    try initTestCore(core, .gbc, &rom);
    try core.loadSave(image, 101);
    try std.testing.expectEqual([5]u8{ 0, 0, 0, 0, 128 }, core.gb.bus.rtc.regs);
    try std.testing.expectEqual(@as(u8, 42), core.gb.bus.sram[1]);

    // Truncated images and the retired 20-byte trailer length are rejected.
    try std.testing.expectError(error.InvalidSaveSize, core.loadSave(image[0 .. base + 47], 101));
    const retired = try a.alloc(u8, base + 20);
    defer a.free(retired);
    @memset(retired, 0);
    @memcpy(retired[0..base], image[0..base]);
    try std.testing.expectError(error.InvalidSaveSize, core.loadSave(retired, 101));

    // TAMA5/HuC3 keep their 40/136-byte packed clock images in one save layout.
    for ([_]struct { kind: u8, trailer: usize }{
        .{ .kind = 0xfd, .trailer = 40 }, // TAMA5
        .{ .kind = 0xfe, .trailer = 136 }, // HuC3
    }) |entry| {
        rom[0x147] = entry.kind;
        try initTestCore(core, .gbc, &rom);
        try std.testing.expectEqual(core.gb.bus.clockSize(), entry.trailer);
        try std.testing.expectEqual(core.gb.bus.ram_size + entry.trailer, core.saveSize());
        const clock_image = try a.alloc(u8, core.saveSize());
        defer a.free(clock_image);
        try core.writeSave(clock_image, 100);
        try initTestCore(core, .gbc, &rom);
        try core.loadSave(clock_image, 101);
    }
}

test "MBC3 RTC host clock API is optional, survives reset and stays host-local" {
    const a = std.testing.allocator;
    const core = try a.create(Core);
    defer a.destroy(core);
    var rom: [0x8000]u8 = @splat(0);
    rom[0x147] = 0x10;
    rom[0x149] = 2;
    try initTestCore(core, .gb, &rom);
    const Host = struct {
        var now: i64 = 1000;
        fn read(_: ?*anyopaque) i64 {
            return now;
        }
    };
    Host.now = 1000;
    const clock: Core.RtcHostClock = .{ .now = &Host.read };
    try core.setRtcHostClock(clock);
    try std.testing.expect(core.gb.bus.rtc.host_clock != null);
    try core.reset(a, 0);
    try std.testing.expect(core.gb.bus.rtc.host_clock != null);
    // Host source is not part of a snapshot; guest RTC registers still are.
    const data = try core.saveState(a);
    defer a.free(data);
    try core.setRtcHostClock(null);
    try core.loadState(a, data);
    try std.testing.expect(core.gb.bus.rtc.host_clock == null);
    var plain_rom: [0x8000]u8 = @splat(0);
    try initTestCore(core, .gb, &plain_rom);
    try std.testing.expectError(error.RtcUnavailable, core.setRtcHostClock(clock));
    plain_rom[0x147] = 0xfd; // TAMA5 keeps its own packed clock mapper.
    try initTestCore(core, .gb, &plain_rom);
    try std.testing.expectError(error.RtcUnavailable, core.setRtcHostClock(clock));
}

test "sgb model reports a 256x224 frame with border and centered window" {
    const a = std.testing.allocator;
    const core = try a.create(Core);
    defer a.destroy(core);
    var rom: [0x8000]u8 = @splat(0);
    core.* = try .init(.gb, &rom);
    try std.testing.expect(core.frame().width == 160 and core.frame().height == 144);
    core.* = try .init(.sgb, &rom);
    const frame = core.frame();
    try std.testing.expectEqual(@as(u16, 256), frame.width);
    try std.testing.expectEqual(@as(u16, 224), frame.height);
    try std.testing.expectEqual(@as(usize, 256 * 224), frame.pixels.len);
    // SGB post-boot registers, DIV, JOYP and NR52 (boot ROM leaves NR52=0xF0).
    try std.testing.expectEqual(@as(u8, 0x01), core.gb.cpu.a);
    try std.testing.expectEqual(@as(u8, 0x00), core.gb.cpu.f);
    try std.testing.expectEqual(@as(u16, 0x0014), core.gb.cpu.bc);
    try std.testing.expectEqual(@as(u16, 0x0000), core.gb.cpu.de);
    try std.testing.expectEqual(@as(u16, 0xc060), core.gb.cpu.hl);
    try std.testing.expectEqual(@as(u8, 0xd8), core.gb.bus.read(0xff04));
    try std.testing.expectEqual(@as(u8, 0xff), core.gb.bus.read(0xff00));
    try std.testing.expectEqual(@as(u8, 0xf0), core.gb.bus.read(0xff26));
    _ = try core.runFrame();
    const after = core.frame();
    try std.testing.expect(after.pixels[0] == 0x514a); // default border corner
    try std.testing.expect(after.pixels[40 * 256 + 48] == 0x7fff); // centered GB window
    // Non-SGB frames are unchanged.
    core.* = try .init(.gb, &rom);
    try std.testing.expect(core.frame().width == 160 and core.frame().height == 144);
    try std.testing.expectEqual(@as(usize, 160 * 144), core.frame().pixels.len);
}

test "sgb2 model uses SGB frames with the SGB2 boot registers and divider phase" {
    const a = std.testing.allocator;
    const core = try a.create(Core);
    defer a.destroy(core);
    var rom: [0x8000]u8 = @splat(0);
    core.* = try .init(.sgb2, &rom);
    const frame = core.frame();
    try std.testing.expectEqual(@as(u16, 256), frame.width);
    try std.testing.expectEqual(@as(u16, 224), frame.height);
    try std.testing.expect(core.gb.bus.video.sgb.enabled and core.gb.bus.sgb2);
    // SGB2 post-boot registers: A=FF F=00 BC=0014 DE=0000 HL=C060.
    try std.testing.expectEqual(@as(u8, 0xff), core.gb.cpu.a);
    try std.testing.expectEqual(@as(u8, 0x00), core.gb.cpu.f);
    try std.testing.expectEqual(@as(u16, 0x0014), core.gb.cpu.bc);
    try std.testing.expectEqual(@as(u16, 0x0000), core.gb.cpu.de);
    try std.testing.expectEqual(@as(u16, 0xc060), core.gb.cpu.hl);
    try std.testing.expectEqual(@as(u8, 0x30), core.gb.bus.io[0]);
    try std.testing.expectEqual(@as(u16, 0xd84c), core.gb.bus.timer.divider);
    _ = try core.runFrame();
}

test "host audio sample rate survives a console reset" {
    const a = std.testing.allocator;
    var gb_rom: [0x150]u8 = @splat(0);
    var gb = try Core.init(.gb, &gb_rom);
    defer gb.deinit();
    try gb.setAudioSampleRate(24000);
    try gb.reset(a, 0);
    try std.testing.expectEqual(@as(u32, 24000), gb.audioSampleRate());

    var gba_rom: [0x200]u8 = @splat(0);
    var gba = try Core.init(.gba, &gba_rom);
    defer gba.deinit();
    try gba.setAudioSampleRate(32000);
    try gba.reset(a, 0);
    try std.testing.expectEqual(@as(u32, 32000), gba.audioSampleRate());
}

test "console reset keeps host presentation and e-Reader wiring" {
    const a = std.testing.allocator;
    // SGB border and DMG tint are host presentation settings.
    var sgb_rom: [0x8000]u8 = @splat(0);
    var sgb = try Core.init(.sgb, &sgb_rom);
    defer sgb.deinit();
    sgb.setSgbBorder(false);
    try std.testing.expectEqual(@as(u16, 160), sgb.frame().width);
    try sgb.setDmgPalette(.{ 0x1234, 0x2345, 0x3456, 0x0456 });
    const tint = sgb.gb.bus.video.dmg_palette;
    try sgb.reset(a, 0);
    try std.testing.expect(!sgb.gb.bus.video.sgb_border);
    try std.testing.expectEqual(@as(u16, 160), sgb.frame().width);
    try std.testing.expectEqual(tint, sgb.gb.bus.video.dmg_palette);

    // A detected e-Reader attachment survives the bus rebuild.
    var gba_rom: [0x200]u8 = @splat(0);
    @memcpy(gba_rom[0xac..0xb0], "PEAJ");
    var gba = try Core.init(.gba, &gba_rom);
    defer gba.deinit();
    try std.testing.expect(gba.gba.bus.reader != null);
    try gba.reset(a, 0);
    try std.testing.expect(gba.gba.bus.reader != null);
}

test "host audio sample rate is configurable and rejected when out of range" {
    var rom: [0x150]u8 = @splat(0);
    var core = try Core.init(.gb, &rom);
    try std.testing.expectEqual(@as(u32, 48000), core.audioSampleRate());
    try core.setAudioSampleRate(24000);
    try std.testing.expectEqual(@as(u32, 24000), core.audioSampleRate());
    try std.testing.expectError(error.InvalidSampleRate, core.setAudioSampleRate(4000));
    try std.testing.expectEqual(@as(u32, 24000), core.audioSampleRate());
}

test "battery helpers exclude RTC trailers and round trip raw bytes" {
    const a = std.testing.allocator;
    // GBA SRAM with an RTC trailer: batterySize is the raw 32 KiB only.
    var gba_rom: [0x200]u8 = @splat(0);
    @memcpy(gba_rom[0x20..0x28], "SIIRTC_V");
    var gba = try Core.init(.gba, &gba_rom);
    gba.gba.bus.save.kind = .sram;
    try std.testing.expectEqual(@as(usize, 0x8000 + 16), gba.saveSize());
    try std.testing.expectEqual(@as(usize, 0x8000), gba.batterySize());
    gba.gba.bus.save.data[0] = 0x11;
    gba.gba.bus.save.data[0x7fff] = 0x22;
    try gba.setRtcTime(1_700_000_000);
    const gba_bytes = try a.alloc(u8, gba.batterySize());
    defer a.free(gba_bytes);
    try gba.readBattery(gba_bytes);
    try std.testing.expectEqual(@as(u8, 0x11), gba_bytes[0]);
    try std.testing.expectEqual(@as(u8, 0x22), gba_bytes[0x7fff]);
    // Raw writes leave the clock alone and reject a trailer-sized buffer.
    @memset(gba_bytes, 0x5a);
    try gba.writeBattery(gba_bytes);
    try std.testing.expectEqual(@as(u8, 0x5a), gba.gba.bus.save.data[0]);
    try std.testing.expectEqual([7]u8{ 23, 11, 14, 2, 22, 13, 20 }, gba.gba.bus.rtc.clock);
    try std.testing.expectError(error.InvalidSaveSize, gba.writeBattery(gba_bytes[0 .. gba_bytes.len - 1]));

    // GB MBC3 RTC: batterySize excludes the 48-byte clock trailer.
    var gb_rom: [0x8000]u8 = @splat(0);
    gb_rom[0x147] = 0x10; // MBC3 + timer + RAM + battery
    gb_rom[0x149] = 2; // 8 KiB RAM
    var gb = try Core.init(.gbc, &gb_rom);
    try std.testing.expectEqual(@as(usize, 8192), gb.batterySize());
    try std.testing.expectEqual(@as(usize, 8192 + 48), gb.saveSize());
    gb.gb.bus.sram[0] = 0x33;
    gb.gb.bus.sram[8191] = 0x44;
    gb.gb.bus.rtc.regs = .{ 1, 2, 3, 4, 0 };
    const gb_bytes = try a.alloc(u8, gb.batterySize());
    defer a.free(gb_bytes);
    try gb.readBattery(gb_bytes);
    try std.testing.expectEqual(@as(u8, 0x33), gb_bytes[0]);
    try std.testing.expectEqual(@as(u8, 0x44), gb_bytes[8191]);
    @memset(gb_bytes, 0x77);
    try gb.writeBattery(gb_bytes);
    try std.testing.expectEqual(@as(u8, 0x77), gb.gb.bus.sram[0]);
    try std.testing.expectEqual([5]u8{ 1, 2, 3, 4, 0 }, gb.gb.bus.rtc.regs);
    try std.testing.expectError(error.InvalidSaveSize, gb.readBattery(gb_bytes[0..10]));
}

test "failed MBC6 battery access leaves SRAM and caller buffers untouched" {
    const a = std.testing.allocator;
    var rom: [0x8000]u8 = @splat(0);
    rom[0x147] = 0x20; // MBC6 with an unattached 1 MiB flash buffer
    rom[0x149] = 0x03; // 32 KiB cart RAM
    const core = try a.create(Core);
    defer a.destroy(core);
    try core.initInto(.gb, &rom, null);
    try std.testing.expectEqual(.mbc6, core.gb.bus.mapper);
    try std.testing.expect(core.gb.bus.flash == null and core.gb.bus.flashSize() != 0);
    core.gb.bus.sram[0] = 0x55;
    core.gb.bus.sram[0x7fff] = 0x66;
    const raw = try a.alloc(u8, core.batterySize());
    defer a.free(raw);
    @memset(raw, 0x11);
    try std.testing.expectError(error.MissingFlashBuffer, core.readBattery(raw));
    try std.testing.expect(std.mem.allEqual(u8, raw, 0x11));
    @memset(raw, 0xaa);
    try std.testing.expectError(error.MissingFlashBuffer, core.writeBattery(raw));
    try std.testing.expectEqual(@as(u8, 0x55), core.gb.bus.sram[0]);
    try std.testing.expectEqual(@as(u8, 0x66), core.gb.bus.sram[0x7fff]);
    try std.testing.expect(std.mem.allEqual(u8, core.gb.bus.sram[0x8000..], 0xff));
    const save = try a.alloc(u8, core.saveSize());
    defer a.free(save);
    @memset(save, 0x22);
    try std.testing.expectError(error.MissingFlashBuffer, core.writeSave(save, 0));
    try std.testing.expect(std.mem.allEqual(u8, save, 0x22));
    @memset(save, 0xaa);
    try std.testing.expectError(error.MissingFlashBuffer, core.loadSave(save, 0));
    try std.testing.expectEqual(@as(u8, 0x55), core.gb.bus.sram[0]);
    try std.testing.expectEqual(@as(u8, 0x66), core.gb.bus.sram[0x7fff]);
}

test "allow opposing directions filters held direction pairs" {
    const a = std.testing.allocator;
    var rom: [0x200]u8 = @splat(0);
    const core = try a.create(Core);
    defer a.destroy(core);
    try core.initInto(.gba, &rom, null);
    defer core.deinit();
    core.setKeys(0x30);
    try std.testing.expectEqual(@as(u16, 0x30), core.keys());
    core.setAllowOpposingDirections(false);
    core.setKeys(0x30);
    try std.testing.expectEqual(@as(u16, 0), core.keys());
    core.setKeys(0xc0);
    try std.testing.expectEqual(@as(u16, 0), core.keys());
    core.setKeys(0x10);
    try std.testing.expectEqual(@as(u16, 0x10), core.keys());
    core.setAllowOpposingDirections(true);
    core.setKeys(0x30);
    try std.testing.expectEqual(@as(u16, 0x30), core.keys());
}

test "idle optimization modes select known loops or disable parking" {
    const a = std.testing.allocator;
    var rom: [0x200]u8 = @splat(0);
    @memcpy(rom[0xac..0xb0], "BPEE"); // Emerald override, idleLoop 0x80008c6
    const core = try a.create(Core);
    defer a.destroy(core);
    try core.initInto(.gba, &rom, null);
    defer core.deinit();
    core.setIdleOptimization(.known);
    try std.testing.expectEqual(@as(u32, 0x80008c6), core.gba.bus.idle.loop_addr);
    try std.testing.expectEqual(@as(u32, 0x80008c6), core.gba.bus.idle.override_addr);
    core.setIdleOptimization(.auto);
    try std.testing.expectEqual(GbaIdle.none, core.gba.bus.idle.override_addr);
    core.setIdleOptimization(.off);
    try std.testing.expectEqual(GbaIdle.disabled, core.gba.bus.idle.override_addr);
    // A game with no known idle loop is not auto-detected under `known`.
    var other: [0x200]u8 = @splat(0);
    @memcpy(other[0xac..0xb0], "BPRE");
    const second = try a.create(Core);
    defer a.destroy(second);
    try second.initInto(.gba, &other, null);
    defer second.deinit();
    second.setIdleOptimization(.known);
    try std.testing.expectEqual(GbaIdle.disabled, second.gba.bus.idle.override_addr);
    // Host-local settings survive reset.
    second.setAllowOpposingDirections(false);
    try second.reset(a, 0);
    try std.testing.expect(!second.gba.allow_opposing);
    try std.testing.expectEqual(GbaIdle.disabled, second.gba.bus.idle.override_addr);
}
