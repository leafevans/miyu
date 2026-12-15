// SPDX-License-Identifier: MPL-2.0
//! Machine lifecycle and the borrowed frame, audio and cartridge interfaces.
//!
//! `Core` stores its machine inline and allocates nothing, so it is large and
//! shouldn't be copied repeatedly. ROM, firmware and battery buffers stay
//! borrowed; `Frame.pixels` is valid only until the next step.
const std = @import("std");
/// Cartridge mapper override for boards with a missing or wrong header.
pub const MapperKind = @import("cartridge/unlicensed.zig").Kind;
/// Four BGR555 colors used to tint DMG output, lightest to darkest.
pub const DmgPalette = @import("gb/video.zig").DmgPalette;
/// Full twelve-color DMG set: BG, OBJ palette 0 and OBJ palette 1 shades.
pub const DmgColors = @import("gb/video.zig").DmgColors;
/// Battle Chip Gate / Progress / Beast Link multi-mode accessory protocol.
pub const BattleChip = @import("gba/battlechip.zig").BattleChip;
/// Game Boy Player normal-32 serial protocol and rumble state.
pub const GameBoyPlayer = @import("gba/gameboyplayer.zig").GameBoyPlayer;
/// Named DMG palette presets and lookup, shared by embedders and the CLI.
pub const dmgPresets = @import("gb/video.zig").dmg_presets;
pub const dmgPaletteByName = @import("gb/video.zig").dmgPaletteByName;

/// Machine model chosen at construction. `gb`: DMG. `gbc`: CGB forced into CGB
/// mode. `gbc_auto`: CGB enters CGB mode only if the cartridge header asks
/// (otherwise DMG compat). `sgb`: DMG plus Super Game Boy ICD2 (JOYP protocol,
/// palettes/attributes/border, 256x224 frames). `sgb2`: Super Game Boy 2
/// with its distinct boot registers. `gba`: Game Boy Advance.
pub const Model = enum { gb, gbc, gbc_auto, sgb, sgb2, gba };

/// Validate firmware for `model`: true if the MD5 matches a known dump, custom
/// images accepted at the right size, any other length `error.InvalidBiosSize`.
pub fn knownFirmware(model: Model, bytes: []const u8) !bool {
    const size: usize = switch (model) {
        .gb, .sgb, .sgb2 => 256,
        .gbc, .gbc_auto => 2304,
        .gba => 16384,
    };
    if (bytes.len != size) return error.InvalidBiosSize;
    const expected = switch (model) {
        .gb => "32fbbd84168d3482956eb3c5051637f5",
        .sgb => "d574d4f9c12f305074798f54c091a8b4",
        .sgb2 => "e0430bca9925fb9882148fd2dc2418c1",
        .gbc, .gbc_auto => "dbfce9db9deaa2567f6a84fde55f9680",
        .gba => "a860e8c0b6d573d191e4ec7db1b1e4f6",
    };
    var digest: [16]u8 = undefined;
    std.crypto.hash.Md5.hash(bytes, &digest, .{});
    return std.mem.eql(u8, &std.fmt.bytesToHex(digest, .lower), expected);
}

/// One displayed frame. Pixel storage belongs to the machine.
pub const Frame = struct {
    /// Width in pixels: 160 for GB and GBC, 240 for GBA.
    width: u16,
    /// Height in pixels: 144 for GB and GBC, 160 for GBA.
    height: u16,
    /// Borrowed until the next step. BGR555, red in bits 0..4.
    pixels: []const u16,

    /// Expand into interleaved RGB24. `out` must be `pixels.len * 3` bytes.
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

/// Emulated Game Boy and Game Boy Color: SM83 CPU and GB bus, nominally
/// 70224 dots per frame.
pub const GameBoy = Machine(@import("cpu/sm83.zig"), @import("gb.zig"), 456 * 154);
/// Emulated Game Boy Advance: ARM7TDMI CPU and GBA bus, nominally 280896 dots
/// per frame.
pub const Advance = Machine(@import("cpu/arm.zig"), @import("gba.zig"), 1232 * 228);

/// Pair a CPU with the bus that drives it and run them in lockstep. `period`
/// is the nominal number of dots in one frame.
fn Machine(comptime Cpu: type, comptime Bus: type, comptime period: u32) type {
    return struct {
        cpu: Cpu,
        bus: Bus,
        cycles: u64 = 0,

        /// Execute one instruction or wait step and return the elapsed cycles.
        /// CPU and bus errors are propagated to the caller.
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

/// Either machine, selected at runtime. The active tag also fixes which
/// cartridge features and save formats are available.
pub const Core = union(enum) {
    gb: GameBoy,
    gba: Advance,

    /// Effective hardware capabilities for a model and cartridge. `gbc_auto`
    /// reads the CGB flag at 0x143 (bit 7); short ROMs error when the bus is built.
    const Modes = struct { cgb_hw: bool, cgb_mode: bool, sgb: bool, sgb2: bool = false };
    fn modes(model: Model, rom: []const u8) Modes {
        return switch (model) {
            .gb => .{ .cgb_hw = false, .cgb_mode = false, .sgb = false },
            .gbc => .{ .cgb_hw = true, .cgb_mode = true, .sgb = false },
            .gbc_auto => .{ .cgb_hw = true, .cgb_mode = rom.len >= 0x150 and rom[0x143] & 0x80 != 0, .sgb = false },
            .sgb => .{ .cgb_hw = false, .cgb_mode = false, .sgb = true },
            .sgb2 => .{ .cgb_hw = false, .cgb_mode = false, .sgb = true, .sgb2 = true },
            .gba => .{ .cgb_hw = false, .cgb_mode = false, .sgb = false },
        };
    }

    /// Create a machine from a cartridge image, skipping firmware startup.
    /// `rom` is borrowed and must outlive the core; validation errors are
    /// returned untouched.
    pub inline fn init(model: Model, rom: []const u8) !Core {
        return initWithMapper(model, rom, null);
    }

    /// Like `init`, but uses `mapper` instead of the cartridge header. Only GB
    /// and GBC accept an override; GBA returns `error.InvalidMapper`.
    pub fn initWithMapper(model: Model, rom: []const u8, mapper: ?MapperKind) !Core {
        // Return directly: a local Core would duplicate the machine on small stacks.
        if (model == .gba and mapper != null) return error.InvalidMapper;
        const m = modes(model, rom);
        return switch (model) {
            .gb, .gbc, .gbc_auto, .sgb, .sgb2 => .{ .gb = .{ .cpu = if (m.sgb2) .initSgb2() else if (m.sgb) .initSgb() else .initModel(m.cgb_hw, m.cgb_mode), .bus = try .initWithModes(rom, m.cgb_hw, m.cgb_mode, m.sgb, m.sgb2, mapper) } },
            .gba => .{ .gba = .{ .cpu = .{}, .bus = try .init(rom) } },
        };
    }

    /// Initialize caller-owned storage in place; previous `self` contents are
    /// discarded, while ROM, firmware and battery buffers stay borrowed.
    pub noinline fn initInto(self: *Core, model: Model, rom: []const u8, mapper: ?MapperKind) !void {
        if (model == .gba and mapper != null) return error.InvalidMapper;
        switch (model) {
            .gb, .gbc, .gbc_auto, .sgb, .sgb2 => {
                const m = modes(model, rom);
                self.* = .{ .gb = .{ .cpu = if (m.sgb2) .initSgb2() else if (m.sgb) .initSgb() else .initModel(m.cgb_hw, m.cgb_mode), .bus = undefined } };
                self.gb.bus = try .initWithModes(rom, m.cgb_hw, m.cgb_mode, m.sgb, m.sgb2, mapper);
            },
            .gba => {
                self.* = .{ .gba = .{ .cpu = .{}, .bus = undefined } };
                self.gba.bus = try .init(rom);
            },
        }
    }

    /// Create a machine that resets into `firmware` instead of skipping startup.
    /// Both images are borrowed and `firmware` must match the model's size.
    pub inline fn initWithBios(model: Model, rom: []const u8, firmware: []const u8) !Core {
        return boot(model, rom, firmware, null);
    }

    /// Same as `initWithBios`, but chooses the mapper explicitly. Prefer this
    /// form when the cartridge header is missing or wrong.
    pub fn boot(model: Model, rom: []const u8, firmware: []const u8, mapper: ?MapperKind) !Core {
        var core: Core = undefined;
        try core.bootInto(model, rom, firmware, mapper);
        return core;
    }

    /// Same as `boot`, but initializes caller-owned storage. `core` must be
    /// disposable because its previous contents are overwritten.
    pub fn bootInto(core: *Core, model: Model, rom: []const u8, firmware: []const u8, mapper: ?MapperKind) !void {
        _ = try knownFirmware(model, firmware);
        try core.initInto(model, rom, mapper);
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
        return @import("state.zig").encode(allocator, self);
    }

    /// Restore a snapshot for the same model, cartridge and firmware.
    pub fn loadState(self: *Core, allocator: std.mem.Allocator, data: []const u8) !void {
        try @import("state.zig").decode(allocator, self, data);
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
        return switch (self.*) {
            inline else => |*machine| machine.step(),
        };
    }

    /// Advance to the next nominal frame boundary even when the LCD is off.
    pub fn runFrame(self: *Core) !Frame {
        switch (self.*) {
            inline else => |*machine| try machine.runFrame(),
        }
        return self.frame();
    }

    /// Pixels of the most recently completed frame. The slice is borrowed and
    /// its contents change on every step.
    pub fn frame(self: *const Core) Frame {
        return switch (self.*) {
            .gb => |*m| if (m.bus.video.sgb.enabled)
                .{ .width = 256, .height = 224, .pixels = &m.bus.video.sgb.frame }
            else
                .{ .width = 160, .height = 144, .pixels = &m.bus.video.pixels },
            .gba => |*m| .{ .width = 240, .height = 160, .pixels = &m.bus.pixels },
        };
    }

    /// Move up to `out.len` stereo frames at the configured sample rate into
    /// `out` and return the number of frames written.
    pub fn drainAudio(self: *Core, out: [][2]i16) usize {
        return switch (self.*) {
            inline else => |*m| m.bus.audio.drain(out),
        };
    }

    /// Selects the output sample rate (8,000–192,000 Hz). Intended for use
    /// before running; queued frames at the old rate are dropped.
    pub fn setAudioSampleRate(self: *Core, rate: u32) error{InvalidSampleRate}!void {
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
    pub const SaveKind = @import("gba/save.zig").Kind;

    /// Force the GBA save type before the first step. Any later call, or a call
    /// on a GB core, returns `error.InvalidSaveOverride`.
    pub fn setSaveKind(self: *Core, kind: SaveKind) !void {
        if (self.* != .gba or self.gba.cycles != 0) return error.InvalidSaveOverride;
        self.gba.bus.save.kind = kind;
    }

    /// Battery image size in bytes: cartridge RAM followed by an optional clock
    /// trailer.
    pub fn saveSize(self: *Core) usize {
        return switch (self.*) {
            .gb => |*m| m.bus.ram_size + m.bus.clockSize() + m.bus.flashSize(),
            .gba => |*m| m.bus.save.bytes().len + @as(usize, if (m.bus.rtc.enabled) @import("gba/rtc.zig").save_size else 0),
        };
    }

    /// Serialize battery data into `out`, which must be exactly `saveSize()`
    /// bytes. `now` is Unix seconds and only used by RTC cartridges.
    pub fn writeSave(self: *Core, out: []u8, now: i64) !void {
        if (out.len != self.saveSize()) return error.InvalidSaveSize;
        switch (self.*) {
            .gb => |*m| {
                const b = &m.bus;
                @memcpy(out[0..b.ram_size], b.sram[0..b.ram_size]);
                if (b.flashSize() != 0) @memcpy(out[b.ram_size..], b.flash orelse return error.MissingFlashBuffer);
                if (b.hasClock()) b.writeClock(out[b.ram_size..], now);
            },
            .gba => |*m| {
                const bytes = m.bus.save.bytes();
                @memcpy(out[0..bytes.len], bytes);
                if (m.bus.rtc.enabled) m.bus.rtc.save(out[bytes.len..], now);
            },
        }
    }

    /// Apply a battery image. `data` must match `saveSize()`, except a 512-byte
    /// EEPROM image may carry the 7680-byte tail of an 8 KiB save (upgrading
    /// the type). `now` is Unix seconds; a length mismatch errors before RAM
    /// changes.
    pub fn loadSave(self: *Core, data: []const u8, now: i64) !void {
        if (self.* == .gba and self.gba.bus.save.kind == .eeprom512 and data.len == self.saveSize() + 7680) self.gba.bus.save.kind = .eeprom8k;
        if (data.len != self.saveSize()) return error.InvalidSaveSize;
        switch (self.*) {
            .gb => |*m| {
                const b = &m.bus;
                if (b.hasClock()) try b.loadClock(data[b.ram_size..], now);
                if (b.flashSize() != 0) @memcpy(b.flash orelse return error.MissingFlashBuffer, data[b.ram_size..]);
                @memcpy(b.sram[0..b.ram_size], data[0..b.ram_size]);
            },
            .gba => |*m| {
                const bytes = m.bus.save.bytes();
                if (m.bus.rtc.enabled) try m.bus.rtc.load(data[bytes.len..], now);
                @memcpy(bytes, data[0..bytes.len]);
            },
        }
    }

    /// Resets the machine to its post-boot CPU/peripheral state while keeping
    /// the inserted ROM, battery data, RTC–device state and attached serial
    /// accessories. `now` is the Unix time used while snapshotting/restoring
    /// RTC battery trailers. A loaded firmware restarts from its boot entry.
    pub fn reset(self: *Core, allocator: std.mem.Allocator, now: i64) !void {
        const save_size = self.saveSize();
        const save = try allocator.alloc(u8, save_size);
        defer allocator.free(save);
        try self.writeSave(save, now);
        switch (self.*) {
            .gb => |*m| {
                const rom = m.bus.rom;
                const cgb_hw = m.bus.cgb_hw;
                const cgb_mode = m.bus.video.cgb;
                const sgb = m.bus.video.sgb.enabled;
                const sgb2 = m.bus.sgb2;
                const firmware = m.bus.firmware;
                const flash = m.bus.flash;
                var fresh = try @import("gb.zig").initWithModes(rom, cgb_hw, cgb_mode, sgb, sgb2, null);
                fresh.flash = flash;
                self.* = .{ .gb = .{
                    .cpu = if (sgb2) @import("cpu/sm83.zig").initSgb2() else if (sgb) @import("cpu/sm83.zig").initSgb() else @import("cpu/sm83.zig").initModel(cgb_hw, cgb_mode),
                    .bus = fresh,
                } };
                if (firmware) |image| {
                    const gb = &self.gb;
                    gb.bus.boot = image;
                    gb.bus.firmware = image;
                    gb.bus.video.write(0xff40, 0);
                    gb.bus.io[15] = 0;
                    gb.bus.timer.divider = 0;
                    gb.cpu = .{ .pc = 0, .sp = 0, .a = 0, .f = 0, .bc = 0, .de = 0, .hl = 0, .cgb_mode = gb.bus.video.cgb };
                }
                try self.loadSave(save, now);
            },
            .gba => |*m| {
                const rom = m.bus.rom;
                const save_kind = m.bus.save.kind;
                const gpio = m.bus.gpio;
                const rtc = m.bus.rtc;
                const gbp = m.bus.sio.gbp;
                const gate = m.bus.sio.battlechip;
                const firmware = m.bus.firmware;
                var fresh = try @import("gba.zig").init(rom);
                fresh.save.kind = save_kind;
                fresh.gpio = gpio;
                fresh.rtc = rtc;
                fresh.sio.gbp = gbp;
                fresh.sio.battlechip = gate;
                if (firmware) |image| {
                    fresh.firmware = image;
                    fresh.io[0x300] = 0;
                }
                self.* = .{ .gba = .{ .cpu = .{}, .bus = fresh } };
                if (firmware != null) {
                    self.gba.cpu.r = @splat(0);
                    self.gba.cpu.banks = @splat(@splat(0));
                    self.gba.cpu.cpsr = 0xd3;
                }
                try self.loadSave(save, now);
            },
        }
    }

    /// Set the GBA tilt sensor's 12-bit X/Y readings (centred at 0x3a0); the cart
    /// latches them into its register window. No-op on GB/GBC.
    pub fn setTilt(self: *Core, x: u16, y: u16) void {
        switch (self.*) {
            .gb => {},
            .gba => |*m| m.bus.gpio.setTiltInput(x, y),
        }
    }

    /// Set the raw GBA gyro angular-velocity count shifted out on the next
    /// sample. No-op on GB/GBC.
    pub fn setGyro(self: *Core, rate: u16) void {
        switch (self.*) {
            .gb => {},
            .gba => |*m| m.bus.gpio.setGyroRate(rate),
        }
    }

    /// Set the GBA solar sensor level: 0 is brightest and 255 darkest. No-op
    /// on GB/GBC.
    pub fn setSolar(self: *Core, light: u8) void {
        switch (self.*) {
            .gb => {},
            .gba => |*m| m.bus.gpio.setSolarLevel(light),
        }
    }

    /// Load the GBA RTC calendar from Unix seconds (2000..2099); it keeps ticking
    /// afterwards. `writeSave`/`loadSave` take a host `now` to persist and
    /// fast-forward while closed. Errors: `RtcUnavailable` without an RTC cart,
    /// `InvalidRtcTime` outside the range.
    pub fn setRtcTime(self: *Core, unix_seconds: i64) !void {
        if (self.* != .gba or !self.gba.bus.rtc.enabled) return error.RtcUnavailable;
        try self.gba.bus.rtc.setUnix(unix_seconds);
    }

    /// Current rumble motor level: GBA cartridge GPIO or GB MBC5/unlicensed
    /// motor. Hosts poll this after stepping or per frame.
    pub fn rumble(self: *const Core) bool {
        return switch (self.*) {
            .gb => |*m| m.bus.rumble,
            .gba => |*m| m.bus.gpio.rumble_motor or if (m.bus.sio.gbp) |gbp| gbp.rumble else false,
        };
    }

    /// Press active-high keys in mask order A, B, Select, Start, Right, Left,
    /// Up, Down, R, L. Bits above 9 are ignored, and R and L do nothing on GB.
    pub fn setKeys(self: *Core, mask: u16) void {
        switch (self.*) {
            .gb => |*m| m.bus.setKeys(@truncate(mask)),
            .gba => |*m| m.bus.setKeys(mask & 0x3ff),
        }
    }

    /// Current active-high key mask (A, B, Select, Start, Right, Left, Up,
    /// Down, R, L in bits 0..9), read back from the machine keypad state.
    pub fn keys(self: *const Core) u16 {
        return switch (self.*) {
            .gb => |*m| m.bus.keys,
            .gba => |*m| ~std.mem.readInt(u16, m.bus.io[0x130..0x132], .little) & 0x3ff,
        };
    }

    /// Selects the four-tone tint for DMG rendering; SGB and CGB modes use
    /// palette data from the game or cartridge. Host presentation setting, so
    /// not part of snapshots.
    pub fn setDmgPalette(self: *Core, colors: DmgPalette) !void {
        try self.setDmgColors(@import("gb/video.zig").expandDmgPalette(colors));
    }

    /// Attach a Battle Chip Gate-compatible accessory to the GBA serial port.
    /// The gate answers multi-mode transfers; detach any local multiplayer
    /// cable first. GBA-only, otherwise `error.InvalidModel`.
    pub fn attachBattleChipGate(self: *Core, flavor: BattleChip.Flavor) !void {
        switch (self.*) {
            .gba => |*machine| machine.bus.sio.battlechip = BattleChip.init(flavor),
            .gb => return error.InvalidModel,
        }
    }

    /// Remove an attached Battle Chip Gate.
    pub fn detachBattleChipGate(self: *Core) void {
        if (self.* == .gba) self.gba.bus.sio.battlechip = null;
    }

    /// Attach a Game Boy Player on the GBA normal-32 serial port. Its replies
    /// and rumble command use the standard GBP protocol; GBA-only, else
    /// `error.InvalidModel`.
    pub fn attachGameBoyPlayer(self: *Core) !void {
        switch (self.*) {
            .gba => |*machine| machine.bus.sio.gbp = .{},
            .gb => return error.InvalidModel,
        }
    }

    /// Remove an attached Game Boy Player.
    pub fn detachGameBoyPlayer(self: *Core) void {
        if (self.* == .gba) self.gba.bus.sio.gbp = null;
    }

    /// Select independent BG and object palettes, as used by per-title
    /// colorization overrides. This is a host presentation setting.
    pub fn setDmgColors(self: *Core, colors: DmgColors) !void {
        switch (self.*) {
            .gb => |*machine| machine.bus.video.dmg_palette = colors,
            .gba => return error.InvalidModel,
        }
    }
};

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
    core.* = try .init(.gba, &rom);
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
    core.* = try .init(.gbc, &rom);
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
    b.gpio.write(8);
    try std.testing.expect(core.rumble());
    b.gpio.write(0);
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

test "host RTC time persists in the battery trailer and fast-forwards" {
    const a = std.testing.allocator;
    const core = try a.create(Core);
    defer a.destroy(core);
    var rom: [0x100]u8 = @splat(0);
    rom[0x20..0x28].* = "SIIRTC_V".*;
    core.* = try .init(.gba, &rom);
    try core.setRtcTime(1_700_000_000); // 2023-11-14 22:13:20 UTC
    try std.testing.expectEqual([7]u8{ 23, 11, 14, 2, 22, 13, 20 }, core.gba.bus.rtc.clock);
    const size = core.saveSize();
    const out = try a.alloc(u8, size);
    defer a.free(out);
    try core.writeSave(out, 1_700_000_000);
    core.* = try .init(.gba, &rom);
    try core.loadSave(out, 1_700_003_600);
    try std.testing.expectEqual([7]u8{ 23, 11, 14, 2, 23, 13, 20 }, core.gba.bus.rtc.clock);
    try std.testing.expectError(error.InvalidRtcTime, core.setRtcTime(0));
    var gb_rom: [0x8000]u8 = @splat(0);
    core.* = try .init(.gb, &gb_rom);
    try std.testing.expectError(error.RtcUnavailable, core.setRtcTime(1_700_000_000));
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

test "host audio sample rate is configurable and rejected when out of range" {
    var rom: [0x150]u8 = @splat(0);
    var core = try Core.init(.gb, &rom);
    try std.testing.expectEqual(@as(u32, 48000), core.audioSampleRate());
    try core.setAudioSampleRate(24000);
    try std.testing.expectEqual(@as(u32, 24000), core.audioSampleRate());
    try std.testing.expectError(error.InvalidSampleRate, core.setAudioSampleRate(4000));
    try std.testing.expectEqual(@as(u32, 24000), core.audioSampleRate());
}
