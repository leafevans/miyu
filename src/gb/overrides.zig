// SPDX-License-Identifier: MPL-2.0
//! Cartridge-header overrides. A few games cannot be identified from their
//! header type byte or mapper heuristics, so entries are keyed by CRC32 of the
//! 80-byte cartridge header at 0x100.
const std = @import("std");
const unl = @import("../cartridge/unlicensed.zig");

/// Mapper forced by a known full-header CRC32.
pub const Forced = union(enum) {
    m161,
    mbc3_rtc,
    unlicensed: unl.Kind,
};

/// One header-CRC rule: `crc` is CRC32 of the 80-byte header at ROM 0x100 and
/// `mapper` forces the board detection when it matches.
pub const Entry = struct { crc: u32, mapper: Forced };

/// Sorted by CRC so lookup can stop early.
pub const entries = [_]Entry{
    .{ .crc = 0x0b1b808a, .mapper = .{ .unlicensed = .nt_old2 } },
    .{ .crc = 0x0c5047ee, .mapper = .{ .unlicensed = .nt_new } },
    .{ .crc = 0x14a992a6, .mapper = .{ .unlicensed = .nt_new } },
    .{ .crc = 0x232a067d, .mapper = .mbc3_rtc },
    .{ .crc = 0x30f8f86c, .mapper = .{ .unlicensed = .pkjd } },
    .{ .crc = 0x3ef5afb2, .mapper = .{ .unlicensed = .li_cheng } },
    .{ .crc = 0x4650eb9a, .mapper = .{ .unlicensed = .nt_old2 } },
    .{ .crc = 0x5758d6d9, .mapper = .{ .unlicensed = .nt_old2 } },
    .{ .crc = 0x5aff0038, .mapper = .mbc3_rtc },
    .{ .crc = 0x62a8016a, .mapper = .{ .unlicensed = .nt_old2 } },
    .{ .crc = 0x630ed957, .mapper = .mbc3_rtc },
    .{ .crc = 0x688d6713, .mapper = .{ .unlicensed = .nt_new } },
    .{ .crc = 0x79083c6b, .mapper = .{ .unlicensed = .nt_new } },
    .{ .crc = 0x80265a64, .mapper = .{ .unlicensed = .nt_old2 } },
    .{ .crc = 0x805459de, .mapper = .{ .unlicensed = .nt_old2 } },
    .{ .crc = 0x811925d9, .mapper = .{ .unlicensed = .nt_old2 } },
    .{ .crc = 0x8628a287, .mapper = .{ .unlicensed = .nt_new } },
    .{ .crc = 0x8931a272, .mapper = .{ .unlicensed = .nt_new } },
    .{ .crc = 0x8ac634b7, .mapper = .{ .unlicensed = .nt_new } },
    .{ .crc = 0xa61856bd, .mapper = .mbc3_rtc },
    .{ .crc = 0xa61f3ee1, .mapper = .m161 },
    .{ .crc = 0xb289d95a, .mapper = .{ .unlicensed = .nt_new } },
    .{ .crc = 0xbc75d7b8, .mapper = .{ .unlicensed = .nt_new } },
    .{ .crc = 0xe1147e75, .mapper = .{ .unlicensed = .nt_old1 } },
    .{ .crc = 0xeff88faa, .mapper = .{ .unlicensed = .nt_old1 } },
    .{ .crc = 0xff0b60cc, .mapper = .{ .unlicensed = .nt_new } },
};

/// Returns the override for the 80-byte header starting at ROM offset 0x100.
pub fn find(header: []const u8) ?Forced {
    if (header.len < 80) return null;
    const crc = std.hash.Crc32.hash(header[0..80]);
    for (entries) |entry| {
        if (entry.crc == crc) return entry.mapper;
        if (entry.crc > crc) break;
    }
    return null;
}

const testing = std.testing;

test "header override CRCs are sorted and map to unique forced mappers" {
    for (1..entries.len) |i| try testing.expect(entries[i].crc > entries[i - 1].crc);
    try testing.expectEqual(@as(usize, 26), entries.len);
    var zeros: [80]u8 = @splat(0);
    try testing.expect(find(&zeros) == null);
}
