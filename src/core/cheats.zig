// SPDX-License-Identifier: MPL-2.0
//! Code layouts and default TEA keys follow mGBA's GB/GBA cheat decoders.
//! One platform per set. No hooks, reseeding, encrypted CodeBreaker, buttons,
//! multi-line lists/slides, PAR blocks/pointers or GBA ROM/IO patches.
const std = @import("std");
const Core = @import("../root.zig").Core;
const Self = @This();

pub const Format = enum { gb_gameshark, game_genie, codebreaker, gameshark, gameshark_raw, action_replay, action_replay_raw };
const Op = enum { write, add, bit_or, bit_and, eq, ne, gt, lt, le, ge, bits, patch };
const Code = struct {
    address: u32,
    value: u32,
    width: u8 = 1,
    op: Op = .write,
    compare: ?u8 = null,
    repeat: u32 = 1,
};

codes: [256]Code = undefined,
len: usize = 0,
gb: bool = false,

/// Replace the set atomically. Blank lines and # comments are ignored.
pub fn load(self: *Self, format: Format, text: []const u8) !void {
    var next: Self = .{};
    var lines = std.mem.tokenizeAny(u8, text, "\r\n");
    while (lines.next()) |line| {
        const code = std.mem.trim(u8, line[0 .. std.mem.indexOfScalar(u8, line, '#') orelse line.len], " \t");
        if (code.len != 0) try next.add(format, code);
    }
    self.* = next;
}

/// Append one instruction. GameShark v1/v2 and Action Replay v3 use default
/// encryption keys unless the caller selects the corresponding _raw format.
pub fn add(self: *Self, format: Format, line: []const u8) !void {
    if (self.len == self.codes.len) return error.TooManyCodes;
    const gb = format == .gb_gameshark or format == .game_genie;
    if (self.len != 0 and self.gb != gb) return error.MixedPlatforms;
    const code = try decode(format, std.mem.trim(u8, line, " \t\r\n"));
    if (!gb) {
        // Restrict writes to memory regions, never DMA, timers or flash commands.
        const region = code.address >> 24;
        if (region != 2 and region != 3 and region != 5 and region != 6 and region != 7) return error.UnsupportedAddress;
        if (code.address % code.width != 0) return error.UnalignedAddress;
        if (code.repeat > 65536 or (code.address + code.repeat * code.width - 1) >> 24 != region) return error.InvalidRange;
    }
    self.gb = gb;
    self.codes[self.len] = code;
    self.len += 1;
}

fn hex(s: []const u8) !u32 {
    var n: u32 = 0;
    for (s) |c| {
        const digit = switch (c) {
            '0'...'9' => c - '0',
            'a'...'f' => c - 'a' + 10,
            'A'...'F' => c - 'A' + 10,
            else => return error.InvalidCode,
        };
        n = n << 4 | digit;
    }
    return n;
}

fn decode(format: Format, line: []const u8) !Code {
    if (format == .game_genie) {
        if ((line.len != 7 and line.len != 11) or line[3] != '-') return error.InvalidCode;
        const x = try hex(line[0..3]);
        const y = try hex(line[4..7]);
        const address = ((y ^ 15) & 15) << 12 | (x & 15) << 8 | (y >> 4);
        if (address >= 0x8000) return error.UnsupportedAddress;
        var code: Code = .{ .op = .patch, .address = address, .value = x >> 4 };
        if (line.len == 11) {
            if (line[7] != '-') return error.InvalidCode;
            const z = try hex(line[8..]);
            const byte: u8 = @intCast(((z >> 4) & 0xf0) | (z & 15));
            code.compare = ((byte >> 2) | (byte << 6)) ^ 0xba;
        }
        return code;
    }
    if (line.len < 8) return error.InvalidCode;
    var a = try hex(line[0..8]);
    if (format == .gb_gameshark) {
        if (line.len != 8) return error.InvalidCode;
        if (a >> 24 != 1) return error.UnsupportedCode;
        const address = @byteSwap(@as(u16, @truncate(a)));
        if (address < 0x8000) return error.UnsupportedAddress;
        return .{ .address = address, .value = (a >> 16) & 255 };
    }
    const operand = std.mem.trimStart(u8, line[8..], " \t");
    const digits: usize = if (format == .codebreaker) 4 else 8;
    if (operand.len != digits) return error.InvalidCode;
    var b = try hex(operand);
    if (format == .codebreaker) {
        const op: Op = switch (a >> 28) {
            2 => .bit_or,
            3, 8 => .write,
            6 => .bit_and,
            7 => .eq,
            10 => .ne,
            11 => .gt,
            12 => .lt,
            14 => .add,
            15 => .bits,
            else => return error.UnsupportedCode,
        };
        return .{ .op = op, .address = a & 0xfffffff, .width = if (a >> 28 == 3) 1 else 2, .value = b };
    }
    if (format == .gameshark or format == .action_replay) {
        const k: [4]u32 = if (format == .gameshark) .{ 0x09f4fbbd, 0x9681884a, 0x352027e9, 0xf3dee5a7 } else .{ 0x7aa9648f, 0x7fae6994, 0xc0efaad5, 0x42712c57 };
        var sum: u32 = 0xc6ef3720;
        for (0..32) |_| {
            b -%= ((a << 4) +% k[2]) ^ (a +% sum) ^ ((a >> 5) +% k[3]);
            a -%= ((b << 4) +% k[0]) ^ (b +% sum) ^ ((b >> 5) +% k[1]);
            sum -%= 0x9e3779b9;
        }
    }
    if (a == 0xdeadface) return error.UnsupportedCode;
    if (format == .gameshark or format == .gameshark_raw) {
        const address = a & 0xfffffff;
        return switch (a >> 28) {
            0...2 => .{ .address = address, .width = @as(u8, 1) << @intCast(a >> 28), .value = b },
            13 => .{ .address = address, .width = 2, .value = b & 0xffff, .op = switch (b >> 20) {
                0 => .eq,
                1 => .ne,
                2 => .le,
                3 => .ge,
                else => return error.UnsupportedCode,
            } },
            else => error.UnsupportedCode,
        };
    }
    if (a == 0 or a & 0x01000000 != 0 or b == 0x001dc0de) return error.UnsupportedCode;
    const op: Op = switch (a & 0xf8000000) {
        0 => .write,
        0x80000000 => .add,
        0x08000000 => .eq,
        0x10000000 => .ne,
        0x28000000 => .lt,
        0x30000000 => .gt,
        0x38000000 => .bits,
        else => return error.UnsupportedCode,
    };
    const width = @as(u8, 1) << @as(u2, @truncate(a >> 25));
    if (width > 4) return error.UnsupportedCode;
    return .{
        .address = (a & 0xfffff) | ((a << 4) & 0xf000000),
        .width = width,
        .value = b & switch (width) {
            1 => @as(u32, 255),
            2 => @as(u32, 65535),
            else => @as(u32, 0xffffffff),
        },
        .op = op,
        .repeat = if (op == .write and width < 4) (b >> @intCast(width * 8)) + 1 else 1,
    };
}

/// Apply Game Genie once to a writable ROM copy before Core.init. Reload the
/// original to undo. Fixed addresses target bank zero; switched ones match
/// every nonzero bank with the specified original byte (if present).
pub fn patchRom(self: *const Self, rom: []u8) void {
    for (self.codes[0..self.len]) |code| {
        if (code.op != .patch) continue;
        var pos: usize = code.address;
        while (pos < rom.len) : (pos += 0x4000) {
            if (code.compare == null or code.compare.? == rom[pos]) rom[pos] = @truncate(code.value);
            if (code.address < 0x4000) break;
        }
    }
}

/// Execute once per frame. A false condition skips exactly one instruction.
pub fn apply(self: *const Self, core: *Core) void {
    if (self.gb != (core.* == .gb)) return;
    var skip = false;
    for (self.codes[0..self.len]) |code| {
        if (skip) {
            skip = false;
            continue;
        }
        const addr = code.address;
        const v = code.value;
        if (self.gb) {
            if (code.op != .patch) core.gb.bus.write(@intCast(addr), @truncate(v));
            continue;
        }
        const bus = &core.gba.bus;
        const old: u32 = if (code.op == .write) 0 else switch (code.width) {
            1 => bus.read8(addr),
            2 => bus.read16(addr),
            else => bus.read32(addr),
        };
        const result = switch (code.op) {
            .write => v,
            .add => old +% v,
            .bit_or => old | v,
            .bit_and => old & v,
            .patch => unreachable,
            else => {
                skip = switch (code.op) {
                    .eq => old != v,
                    .ne => old == v,
                    .gt => old <= v,
                    .lt => old >= v,
                    .le => old > v,
                    .ge => old < v,
                    .bits => old & v == 0,
                    else => unreachable,
                };
                continue;
            },
        };
        var dest = addr;
        for (0..code.repeat) |_| {
            switch (code.width) {
                1 => bus.write8(dest, @truncate(result)),
                2 => bus.write16(dest, @truncate(result)),
                else => bus.write32(dest, result),
            }
            dest += code.width;
        }
    }
}

test "miyu-cheats GB byte order and conditional bank patches" {
    var rom: [0xc000]u8 = @splat(0);
    rom[0x4001] = 0xba;
    var set: Self = .{};
    try set.load(.game_genie, "aa0-01b-000\nBB1-50F");
    set.patchRom(&rom);
    try std.testing.expect(rom[0x4001] == 0xaa and rom[0x8001] == 0 and rom[0x150] == 0xbb);
    try set.add(.gb_gameshark, "015A34C1");
    var core = try Core.init(.gb, &rom);
    set.apply(&core);
    try std.testing.expect(core.gb.bus.read(0xc134) == 0x5a);
}

test "miyu-cheats encrypted GSA and PAR writes, CB condition and rollback" {
    var core = try Core.init(.gba, "test");
    var set: Self = .{};
    try set.load(.gameshark, "19e3e574 0c5d7b68");
    try set.add(.action_replay, "77ca6aee 30b086cf");
    try set.add(.codebreaker, "72000004 ABCD");
    try set.add(.codebreaker, "82000008 FFFF");
    try set.add(.codebreaker, "72000004 0000");
    try set.add(.codebreaker, "32000008 0000");
    try std.testing.expectError(error.UnsupportedCode, set.load(.codebreaker, "32000000 1234\r\n92000000 0000"));
    try std.testing.expectError(error.InvalidCode, set.add(.codebreaker, "G2000000 0000"));
    set.apply(&core);
    const bus = &core.gba.bus;
    try std.testing.expect(bus.read32(0x02000000) == 0x12345678);
    try std.testing.expect(bus.read32(0x02000004) == 0xabcdabcd);
    try std.testing.expect(bus.read16(0x02000008) == 0xffff);
}
