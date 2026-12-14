// SPDX-License-Identifier: MPL-2.0

const std = @import("std");
pub const Session = @import("core/session.zig");
pub const Rewind = @import("core/rewind.zig");
pub const Input = @import("core/input.zig");
pub const Slots = @import("core/slots.zig");
pub const Patch = @import("cartridge/patch.zig");
pub const Debugger = @import("core/debug.zig");
pub const Link = @import("core/link.zig");
pub const Cheats = @import("core/cheats.zig");
pub const Devices = @import("cartridge/devices.zig");

pub const Model = enum { gb, gbc, gba };

/// Accept custom images of the correct size. MD5 identifies known revisions only.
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

pub const Frame = struct {
    width: u16,
    height: u16,
    /// Borrowed until the next step. BGR555, red in bits 0..4.
    pixels: []const u16,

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

pub const GameBoy = Machine(@import("cpu/sm83.zig"), @import("gb.zig"), 456 * 154);
pub const Advance = Machine(@import("cpu/arm.zig"), @import("gba.zig"), 1232 * 228);

fn Machine(comptime Cpu: type, comptime Bus: type, comptime period: u32) type {
    return struct {
        cpu: Cpu,
        bus: Bus,
        cycles: u64 = 0,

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

pub const Core = union(enum) {
    gb: GameBoy,
    gba: Advance,

    /// ROM storage belongs to the caller and must outlive the core.
    pub fn init(model: Model, rom: []const u8) !Core {
        const cgb = model == .gbc;
        return switch (model) {
            .gb, .gbc => .{ .gb = .{ .cpu = .init(cgb), .bus = try .init(rom, cgb) } },
            .gba => .{ .gba = .{ .cpu = .{}, .bus = try .init(rom) } },
        };
    }

    /// Both images are borrowed. Reset into firmware instead of skipping startup.
    pub fn initWithBios(model: Model, rom: []const u8, firmware: []const u8) !Core {
        _ = try knownFirmware(model, firmware);
        var core = try init(model, rom);
        switch (core) {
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
        return core;
    }

    /// Caller owns the returned snapshot. ROM and firmware bytes are excluded.
    pub fn saveState(self: *const Core, allocator: std.mem.Allocator) ![]u8 {
        return @import("state.zig").encode(allocator, self);
    }

    /// Restore a snapshot for the same model, cartridge and firmware.
    pub fn loadState(self: *Core, allocator: std.mem.Allocator, data: []const u8) !void {
        try @import("state.zig").decode(allocator, self, data);
    }

    pub fn pc(self: *const Core) u32 {
        return switch (self.*) {
            .gb => |*m| m.cpu.pc,
            .gba => |*m| m.cpu.r[15],
        };
    }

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

    pub fn frame(self: *const Core) Frame {
        return switch (self.*) {
            .gb => |*m| .{ .width = 160, .height = 144, .pixels = &m.bus.video.pixels },
            .gba => |*m| .{ .width = 240, .height = 160, .pixels = &m.bus.pixels },
        };
    }

    /// Read up to out.len stereo frames at 48 kHz.
    pub fn drainAudio(self: *Core, out: [][2]i16) usize {
        return switch (self.*) {
            inline else => |*m| m.bus.audio.drain(out),
        };
    }

    pub const SaveKind = @import("gba/save.zig").Kind;

    /// Override detection before loading a save or executing the cartridge.
    pub fn setSaveKind(self: *Core, kind: SaveKind) !void {
        if (self.* != .gba or self.gba.cycles != 0) return error.InvalidSaveOverride;
        self.gba.bus.save.kind = kind;
    }

    pub fn saveSize(self: *Core) usize {
        return switch (self.*) {
            .gb => |*m| m.bus.ram_size + @as(usize, if (m.bus.hasClock()) 20 else 0),
            .gba => |*m| m.bus.save.bytes().len + @as(usize, if (m.bus.rtc.enabled) @import("gba/rtc.zig").save_size else 0),
        };
    }

    /// Battery RAM followed by an optional clock trailer. now is Unix seconds.
    pub fn writeSave(self: *Core, out: []u8, now: i64) !void {
        if (out.len != self.saveSize()) return error.InvalidSaveSize;
        switch (self.*) {
            .gb => |*m| {
                const b = &m.bus;
                @memcpy(out[0..b.ram_size], b.sram[0..b.ram_size]);
                if (b.hasClock()) b.writeClock(out[b.ram_size..], now);
            },
            .gba => |*m| {
                const bytes = m.bus.save.bytes();
                @memcpy(out[0..bytes.len], bytes);
                if (m.bus.rtc.enabled) m.bus.rtc.save(out[bytes.len..], now);
            },
        }
    }

    /// Reject truncated saves before touching cartridge RAM.
    pub fn loadSave(self: *Core, data: []const u8, now: i64) !void {
        if (self.* == .gba and self.gba.bus.save.kind == .eeprom512 and data.len == self.saveSize() + 7680) self.gba.bus.save.kind = .eeprom8k;
        if (data.len != self.saveSize()) return error.InvalidSaveSize;
        switch (self.*) {
            .gb => |*m| {
                const b = &m.bus;
                if (b.hasClock()) try b.loadClock(data[b.ram_size..], now);
                @memcpy(b.sram[0..b.ram_size], data[0..b.ram_size]);
            },
            .gba => |*m| {
                const bytes = m.bus.save.bytes();
                if (m.bus.rtc.enabled) try m.bus.rtc.load(data[bytes.len..], now);
                @memcpy(bytes, data[0..bytes.len]);
            },
        }
    }

    /// Active high: A B Select Start Right Left Up Down R L.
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

test {
    _ = Session;
    _ = Rewind;
    _ = Input;
    _ = Slots;
    _ = Patch;
    _ = Debugger;
    _ = Link;
    _ = Cheats;
    _ = Devices;
    _ = @import("tests/integration.zig");
    _ = @import("tests/gba_checks.zig");
    _ = @import("tests/video_test.zig");
    _ = @import("tests/replay_test.zig");
}
