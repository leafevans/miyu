// SPDX-License-Identifier: MPL-2.0
//! Stateless cheat-code data model and decoders: GBA line formats, GB Game
//! Genie/GameShark/CodeBreaker/VBA shapes, and the plausibility scores used to
//! guess the cipher of an undirected 32-bit GBA line. Cipher state and set
//! membership live in `Cheats`.
const std = @import("std");

/// Cheat text syntax, one format per line. `gb_*` formats decode GB; `_raw`
/// variants skip TEA decryption; `vba` is the GBA `AAAAAAAA:VV...` line shape.
pub const Format = enum { gb_gameshark, game_genie, codebreaker, gameshark, gameshark_raw, action_replay, action_replay_raw, vba, gb_vba, gb_codebreaker };

/// Kind of a decoded operation; conditions compare against the address, writes
/// modify it, and the control kinds steer the interpreter.
pub const OperationKind = enum { write, add, bit_or, bit_and, eq, ne, gt, lt, le, ge, signed_lt, signed_gt, bits, keys, never, jump, pointer, patch, bank };

/// One decoded cheat operation in a `Cheats` set.
pub const Operation = struct {
    address: u32,
    value: u32,
    width: u8 = 1,
    kind: OperationKind = .write,
    /// Game Genie compare byte, checked before a static ROM patch.
    compare: ?u8 = null,
    /// Number of writes, condition repeats or skipped operations; 1 for a plain write.
    repeat: u32 = 1,
    /// Address stride between repeated writes, or the pointer offset.
    step: u32 = 0,
    /// Value added after each repeated write.
    increment: u32 = 0,
    /// Runs only while the host button activator is pressed.
    button: bool = false,
    /// Continues the preceding multi-line code, as in a CodeBreaker list entry.
    continuation: bool = false,
    /// A condition that covers the following `repeat` operations instead of a continuation chain.
    block_span: bool = false,
    /// Static PAR v3 IO-register write (address in 0x04000000..0x04000400).
    io: bool = false,
};

/// Inclusive PC range on which a `Cheats` set applies; an exact hook has `end == start`.
pub const HookRange = struct { start: u32, end: u32 };

/// Parses hexadecimal digits into a u32; empty input yields zero.
pub fn parseHex(text: []const u8) !u32 {
    var value: u32 = 0;
    for (text) |c| {
        const digit = switch (c) {
            '0'...'9' => c - '0',
            'a'...'f' => c - 'a' + 10,
            'A'...'F' => c - 'A' + 10,
            else => return error.InvalidCode,
        };
        value = value << 4 | digit;
    }
    return value;
}

/// True when `c` is an ASCII hexadecimal digit.
pub fn isHexDigit(c: u8) bool {
    return switch (c) {
        '0'...'9', 'a'...'f', 'A'...'F' => true,
        else => false,
    };
}

/// Decodes one Game Boy line: VBA/CodeBreaker `addr:value`-style pairs, Game
/// Genie with optional compare byte, CGB bank codes and 8-digit GameShark
/// writes. Reads outside writable GB memory are rejected.
pub fn decodeGameBoy(format: Format, line: []const u8) !Operation {
    if (format == .gb_vba or format == .gb_codebreaker) {
        const address_digits: usize = if (format == .gb_vba) 4 else 6;
        const separator: u8 = if (format == .gb_vba) ':' else '-';
        if (line.len != address_digits + 3 or line[address_digits] != separator) return error.InvalidCode;
        const address = (try parseHex(line[0..address_digits])) & 65535;
        if (address < 0x8000) return error.UnsupportedAddress;
        return .{ .address = address, .value = try parseHex(line[address_digits + 1 ..]) };
    }
    if (format == .game_genie) {
        if ((line.len != 7 and line.len != 11) or line[3] != '-') return error.InvalidCode;
        const x = try parseHex(line[0..3]);
        const y = try parseHex(line[4..7]);
        const address = ((y ^ 15) & 15) << 12 | (x & 15) << 8 | (y >> 4);
        if (address >= 0x8000) return error.UnsupportedAddress;
        var operation: Operation = .{ .kind = .patch, .address = address, .value = x >> 4 };
        if (line.len == 11) {
            if (line[7] != '-') return error.InvalidCode;
            const z = try parseHex(line[8..]);
            const compare_byte: u8 = @intCast(((z >> 4) & 0xf0) | (z & 15));
            operation.compare = ((compare_byte >> 2) | (compare_byte << 6)) ^ 0xba;
        }
        return operation;
    }
    if (line.len != 8) return error.InvalidCode;
    const word = try parseHex(line);
    const address = @byteSwap(@as(u16, @truncate(word)));
    const bank = word >> 24;
    if (bank >= 0x90 and bank <= 0x97 and address >= 0xd000 and address < 0xe000) {
        return .{ .kind = .bank, .address = address, .value = (word >> 16) & 255, .step = @max(bank & 7, 1) };
    }
    if (bank != 1) return error.UnsupportedCode;
    if (address < 0x8000) return error.UnsupportedAddress;
    return .{ .address = address, .value = (word >> 16) & 255 };
}

/// Expands a PAR address word: low 20 bits, plus bits 24..27 shifted down to
/// form the high address nibble.
pub fn actionReplayAddress(word: u32) u32 {
    return (word & 0xfffff) | ((word << 4) & 0xf000000);
}

/// Address heuristic: how plausible a decoded GBA address looks as a cheat
/// target. RAM and video memory score highest, ROM and unmapped regions lower.
fn addressScore(address: u32) i32 {
    const offset = address & 0x00ffffff;
    return switch (address >> 24) {
        0 => -0x80,
        2 => if (offset > 0x40000) -0x40 else 0x20,
        3 => if (offset > 0x8000) -0x40 else 0x20,
        4 => if (offset > 0x400) -0x80 else 0x10,
        5, 6, 7 => -0x8,
        8...13 => -0x8,
        14, 15 => if (offset > 0x20000) -0x80 else -0x8,
        else => -0xc0,
    };
}

/// Scores a decoded GameShark candidate; higher values are more plausible.
pub fn gamesharkScore(first: u32, second: u32) i32 {
    if (second == 0x001dc0de) return 0x100;
    var score: i32 = 0;
    const address = first & 0x0fffffff;
    switch (first >> 28) {
        0 => {
            score += 0x20;
            if (second & 0xffffff00 != 0) score -= 0x10;
            score += addressScore(address);
        },
        1 => {
            score += 0x20;
            if (second & 0xffff0000 != 0) score -= 0x10;
            score += addressScore(address);
        },
        2 => {
            score += 0x20;
            score += addressScore(address);
        },
        3 => {
            score += 0x20;
            if (second & 0xcfff0000 != 0) score -= 0x10;
        },
        6 => {
            score += 0x20;
            if (second & 0xcfff0000 != 0) score -= 0x10;
        },
        8 => score += 0x10,
        13 => {
            score += 0x20;
            if (second & 0xffcf0000 != 0) score -= 0x10;
            score += addressScore(address);
        },
        14 => {
            score += 0x20;
            score += addressScore(second);
            if (first & 0x0f000000 != 0) score -= 0x10;
        },
        15 => {
            score += 0x20;
            if (second & 0xffff0000 != 0) score -= 0x10;
        },
        else => score -= 0x40,
    }
    return score;
}

/// Scores a decoded Action Replay candidate; higher values are more plausible.
pub fn actionReplayScore(first: u32, second: u32) i32 {
    if (second == 0x001dc0de) return 0x100;
    if (first == 0xdeadface and (second & 0xffff0000) == 0) return 0x100;
    var score: i32 = 0;
    if (first == 0) {
        score += 0x40;
        const address = actionReplayAddress(second);
        switch (second & 0xfe000000) {
            0x80000000, 0x82000000, 0x84000000 => score += addressScore(address),
            0x18000000, 0x1a000000, 0x1c000000, 0x1e000000 => {},
            0x00000000, 0x08000000, 0x10000000, 0x12000000, 0x14000000, 0x40000000, 0x60000000 => {
                if (second & 0x01000000 != 0) score -= 0x40;
            },
            else => score -= 0x40,
        }
        return score;
    }
    const size_code: u5 = @intCast((first & 0x06000000) >> 22);
    // size_code is the decoded value width in bits (8/16/24/32); the 24-bit
    // (8-byte) width is invalid and handled below. score against the full
    // width so valid 1/2/4-byte values are not penalized for their high bytes.
    const value_mask: u32 = switch (size_code) {
        0 => 0xff,
        8 => 0xffff,
        else => 0xffffffff,
    };
    if (first & 0x38000000 != 0) {
        score += 0x20;
        if (size_code >= 24) return 0;
        if (second & ~value_mask != 0) score -= 0x10;
    } else {
        const address = actionReplayAddress(first);
        score += 0x20;
        switch (first & 0xc0000000) {
            0x80000000 => {
                if (second & ~value_mask != 0) score -= 0x10;
                score += addressScore(address);
                if (first & 0x01000000 != 0) return 0;
            },
            0x00000000, 0x40000000 => {
                score += addressScore(address);
                if (first & 0x01000000 != 0) return 0;
            },
            0xc0000000 => {},
            else => unreachable,
        }
    }
    return score;
}

test "Action Replay scoring masks values to the decoded width" {
    const testing = std.testing;
    // Condition (ne) + write, 8/16/32-bit values; the high bits of the operand
    // are only penalized when they do not fit the decoded width.
    try testing.expectEqual(@as(i32, 0x20), actionReplayScore(0x08200000, 0x55));
    try testing.expectEqual(@as(i32, 0x10), actionReplayScore(0x08200000, 0x155));
    try testing.expectEqual(@as(i32, 0x20), actionReplayScore(0x0a200000, 0x079d));
    try testing.expectEqual(@as(i32, 0x10), actionReplayScore(0x0a200000, 0x1079d));
    try testing.expectEqual(@as(i32, 0x20), actionReplayScore(0x0c200000, 0xdeadbeef));
    try testing.expectEqual(@as(i32, 0x20), actionReplayScore(0x8a300090, 0x079d));
    // Add action with no condition: the same mask gates the value score.
    try testing.expectEqual(@as(i32, 0x40), actionReplayScore(0x80200000, 0x12));
    try testing.expectEqual(@as(i32, 0x30), actionReplayScore(0x80200000, 0x112));
    try testing.expectEqual(@as(i32, 0x40), actionReplayScore(0x84200000, 0xdeadbeef));
    // The invalid 8-byte width still scores zero for conditional codes.
    try testing.expectEqual(@as(i32, 0), actionReplayScore(0x0e200000, 0x1));
}
