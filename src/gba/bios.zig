// SPDX-License-Identifier: MPL-2.0

const std = @import("std");

pub fn divide(regs: *[4]u32, reverse: bool) void {
    const n: i32 = @bitCast(regs[@intFromBool(reverse)]);
    const d: i32 = @bitCast(regs[@intFromBool(!reverse)]);
    // Match the non-blocking HLE result on division by zero. Widen before dividing.
    const q: i64 = if (d == 0) (if (n < 0) @as(i64, -1) else 1) else @divTrunc(@as(i64, n), d);
    regs[0] = @truncate(@as(u64, @bitCast(q)));
    regs[1] = @bitCast(@as(i32, @intCast(n - q * d)));
    regs[3] = @intCast(@abs(q));
}

pub fn sqrt(value: u32) u32 {
    return std.math.sqrt(value);
}

test "signed division and HLE edge cases" {
    const cases = [_][5]i64{
        .{ 7, 3, 2, 1, 2 },                               .{ -7, 3, -2, -1, 2 },
        .{ 7, -3, -2, 1, 2 },                             .{ -7, -3, 2, -1, 2 },
        .{ -9, 0, -1, -9, 1 },                            .{ 0, 0, 1, 0, 1 },
        .{ -2147483648, -1, -2147483648, 0, 2147483648 },
    };
    for (cases) |v| {
        var regs = [4]u32{ @bitCast(@as(i32, @intCast(v[0]))), @bitCast(@as(i32, @intCast(v[1]))), 42, 0 };
        divide(&regs, false);
        try std.testing.expectEqual(v[2], @as(i32, @bitCast(regs[0])));
        try std.testing.expectEqual(v[3], @as(i32, @bitCast(regs[1])));
        try std.testing.expectEqual(42, regs[2]);
        try std.testing.expectEqual(v[4], regs[3]);
    }
    for ([_]u32{ 0, 1, 15, 16, 17, 0xffffffff }, [_]u32{ 0, 1, 3, 4, 4, 65535 }) |x, y| try std.testing.expectEqual(y, sqrt(x));
}
