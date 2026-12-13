// SPDX-License-Identifier: MPL-2.0

const std = @import("std");

pub const Model = enum { gb, gbc, gba };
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

pub const GameBoy = Machine(@import("sm83.zig"), @import("gb.zig"), 456 * 154);
pub const Advance = Machine(@import("arm.zig"), @import("gba.zig"), 1232 * 228);

fn Machine(comptime Cpu: type, comptime Bus: type, comptime period: u32) type {
    return struct {
        cpu: Cpu,
        bus: Bus,
        cycles: u64 = 0,

        pub fn step(self: *@This()) !u8 {
            const wait = if (@hasDecl(Bus, "pollInterrupt")) try self.bus.pollInterrupt(&self.cpu) else null;
            const elapsed = wait orelse if (@hasDecl(Bus, "stepCpu"))
                try self.bus.stepCpu(&self.cpu)
            else
                try self.cpu.step(&self.bus);
            std.debug.assert(elapsed != 0);
            self.bus.tick(elapsed);
            self.cycles +%= elapsed;
            return elapsed;
        }

        fn runFrame(self: *@This()) !void {
            const left = period - self.cycles % period;
            const start = self.cycles;
            while (self.cycles -% start < left) _ = try self.step();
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
    _ = @import("integration.zig");
}
