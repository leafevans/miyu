// SPDX-License-Identifier: MPL-2.0
//! Battle Chip Gate / Progress Gate / Beast Link Gate serial protocol. The
//! gate answers GBA multi-mode transfers with a byte-driven state machine and
//! fixed OK replies.
const std = @import("std");

const state_sync: i8 = -1;
const state_command: i8 = 0;
const state_unknown_0: i8 = 1;
const state_unknown_1: i8 = 2;
const state_data_0: i8 = 3;
const state_data_1: i8 = 4;
const state_id: i8 = 5;
const state_unknown_2: i8 = 6;
const state_unknown_3: i8 = 7;
const state_end: i8 = 8;

pub const BattleChip = struct {
    pub const Flavor = enum { battlechip, progress, beast_link, beast_link_us };
    flavor: Flavor = .battlechip,
    state: i8 = state_sync,
    data: [2]u16 = .{ 0x00fe, 0xfffe },
    chip_id: u16 = 0,

    pub fn init(flavor: Flavor) BattleChip {
        return .{ .flavor = flavor };
    }

    fn ok(self: *const BattleChip) u16 {
        return switch (self.flavor) {
            .battlechip => 0xffc6,
            .progress => 0xffc7,
            .beast_link => 0xffc4,
            .beast_link_us => 0xff00,
        };
    }

    /// Produces the four multi-mode words for the command written to
    /// SIOMLT_SEND and advances the state machine.
    pub fn finish(self: *BattleChip, cmd: u16) [4]u16 {
        var reply: u16 = 0xffff;
        if (self.state != state_command) {
            switch (cmd) {
                0xa380, 0xa390, 0xa3a0, 0xa3b0, 0xa3c0, 0xa3d0, 0xa6c0 => self.state = state_sync,
                else => {},
            }
        }
        switch (self.state) {
            state_sync => {
                if (cmd != 0x8fff) self.state -= 1;
                reply = self.ok();
            },
            state_command => reply = self.ok(),
            state_unknown_0, state_unknown_1 => reply = 0xffff,
            state_data_0 => {
                reply = self.data[0];
                self.data[0] = (self.data[0] +% 3) & 0x00ff;
            },
            state_data_1 => {
                reply = self.data[1];
                self.data[1] = (self.data[1] -% 3) | 0xfc00;
            },
            state_id => reply = self.chip_id,
            state_unknown_2, state_unknown_3 => reply = 0,
            state_end => {
                reply = self.ok();
                self.state = state_sync;
            },
            else => {},
        }
        self.state += 1;
        return .{ cmd, reply, 0xffff, 0xffff };
    }
};

const testing = std.testing;

test "Battle Chip Gate sync command produces the OK reply and advances state" {
    var chip: BattleChip = .{};
    const words = chip.finish(0x8fff);
    try testing.expectEqual(@as(u16, 0x8fff), words[0]);
    try testing.expectEqual(@as(u16, 0xffc6), words[1]);
    try testing.expectEqual(@as(u16, 0xffff), words[2]);
    try testing.expectEqual(@as(i8, 0), chip.state);
    // UNK_0 and UNK_1 return all ones, DATA_0 starts at 0x00FE and advances by 3.
    _ = chip.finish(0);
    _ = chip.finish(0);
    _ = chip.finish(0);
    try testing.expectEqual(@as(u16, 0x00fe), chip.finish(0)[1]);
    try testing.expectEqual(@as(u16, 0xfffe), chip.finish(0)[1]);
}

test "Battle Chip Gate resyncs on EXE command and alternate flavors use own OK code" {
    var chip = BattleChip.init(.beast_link);
    try testing.expectEqual(@as(u16, 0xffc4), chip.finish(0x8fff)[1]);
    try testing.expectEqual(@as(i8, 0), chip.state);
    try testing.expectEqual(@as(u16, 0xffc4), chip.finish(0)[1]);
    try testing.expectEqual(@as(i8, 1), chip.state);
    const resync = chip.finish(0xa380); // EXE 5/6 resync from a non-command state
    try testing.expectEqual(@as(u16, 0xffc4), resync[1]);
    try testing.expectEqual(@as(i8, -1), chip.state);
    var progress = BattleChip.init(.progress);
    try testing.expectEqual(@as(u16, 0xffc7), progress.finish(0x8fff)[1]);
    var us = BattleChip.init(.beast_link_us);
    try testing.expectEqual(@as(u16, 0xff00), us.finish(0x8fff)[1]);
}
