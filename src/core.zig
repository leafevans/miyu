// SPDX-License-Identifier: MPL-2.0
//! Machine lifecycle and the borrowed frame, audio and cartridge interfaces.
//!
//! A `Core` stores its machine inline and allocates nothing, so it is large and
//! should not be copied repeatedly. ROM, firmware and battery buffers stay
//! borrowed; `Frame.pixels` is only valid until the next step.
const std = @import("std");
/// Cartridge mapper override for boards with a missing or wrong header.
pub const MapperKind = @import("cartridge/unlicensed.zig").Kind;

/// Machine model selected at construction: `gb` boots in DMG mode and `gbc`
/// enables CGB mode regardless of the cartridge header.
pub const Model = enum { gb, gbc, gba };

/// Validate firmware for `model`. Returns true when the MD5 matches a known
/// dump; custom images are accepted when the size is correct, and any other
/// length returns `error.InvalidBiosSize`.
pub fn knownFirmware(model: Model, bytes: []const u8) !bool {
    const size: usize = switch (model) {
        .gb => 256,
        .gbc => 2304,
        .gba => 16384,
    };
    if (bytes.len != size) return error.InvalidBiosSize;
    const expected = switch (model) {
        .gb => "32fbbd84168d3482956eb3c5051637f5",
        .gbc => "dbfce9db9deaa2567f6a84fde55f9680",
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

    /// Create a machine from a cartridge image, skipping firmware startup.
    /// `rom` stays borrowed and must outlive the returned core; validation
    /// errors such as `error.InvalidRom` and `error.UnsupportedMapper` are
    /// returned untouched.
    pub inline fn init(model: Model, rom: []const u8) !Core {
        return initWithMapper(model, rom, null);
    }

    /// Like `init`, but uses `mapper` instead of the cartridge header. Only GB
    /// and GBC accept an override; GBA returns `error.InvalidMapper`.
    pub fn initWithMapper(model: Model, rom: []const u8, mapper: ?MapperKind) !Core {
        // Return directly: a local Core would duplicate the machine on small stacks.
        if (model == .gba and mapper != null) return error.InvalidMapper;
        const cgb = model == .gbc;
        return switch (model) {
            .gb, .gbc => .{ .gb = .{ .cpu = .init(cgb), .bus = try .initWithMapper(rom, cgb, mapper) } },
            .gba => .{ .gba = .{ .cpu = .{}, .bus = try .init(rom) } },
        };
    }

    /// Initialize caller-owned storage instead of returning a machine by value.
    /// The previous contents of `self` are discarded; ROM, firmware and battery
    /// buffers stay borrowed.
    pub noinline fn initInto(self: *Core, model: Model, rom: []const u8, mapper: ?MapperKind) !void {
        if (model == .gba and mapper != null) return error.InvalidMapper;
        switch (model) {
            .gb, .gbc => {
                self.* = .{ .gb = .{ .cpu = .init(model == .gbc), .bus = undefined } };
                self.gb.bus = try .initWithMapper(rom, model == .gbc, mapper);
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
                m.bus.divider = 0;
                m.cpu = .{ .pc = 0, .sp = 0, .a = 0, .f = 0, .bc = 0, .de = 0, .hl = 0, .cgb_mode = model == .gbc };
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
            .gb => |*m| .{ .width = 160, .height = 144, .pixels = &m.bus.video.pixels },
            .gba => |*m| .{ .width = 240, .height = 160, .pixels = &m.bus.pixels },
        };
    }

    /// Move up to `out.len` stereo frames at 48 kHz into `out` and return the
    /// number of frames written.
    pub fn drainAudio(self: *Core, out: [][2]i16) usize {
        return switch (self.*) {
            inline else => |*m| m.bus.audio.drain(out),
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

    /// Apply a battery image. `data` must match `saveSize()`, except that a
    /// 512-byte EEPROM image may carry the 7680-byte tail of an 8 KiB save, in
    /// which case the save type is upgraded. `now` is Unix seconds; a length
    /// mismatch returns `error.InvalidSaveSize` before RAM changes.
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

    /// Press active-high keys in mask order A, B, Select, Start, Right, Left,
    /// Up, Down, R, L. Bits above 9 are ignored, and R and L do nothing on GB.
    pub fn setKeys(self: *Core, keys: u16) void {
        switch (self.*) {
            .gb => |*m| m.bus.setKeys(@truncate(keys)),
            .gba => |*m| m.bus.setKeys(keys & 0x3ff),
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
