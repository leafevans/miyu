// SPDX-License-Identifier: MPL-2.0
//! Cheat execution engine: pre-boot static ROM patching and per-frame runtime
//! writes, conditions, fills, slides and pointers over a decoded `Cheats` set.
//! Address validation keeps runtime writes inside GBA RAM/video memory or the
//! PARv3 IO window; ROM patches only touch the caller-owned image.
const std = @import("std");
const Core = @import("../../core.zig").Core;
const codec = @import("codec.zig");
const Cheats = @import("cheats.zig");
const Operation = codec.Operation;
const OperationKind = codec.OperationKind;

/// Checks that `address` is GBA RAM or video memory (never ROM, IO or save
/// registers) and aligned to `width`.
pub fn validateWritable(address: u32, width: u8) !void {
    switch (address >> 24) {
        2, 3, 5, 6, 7 => {},
        else => return error.UnsupportedAddress,
    }
    if (address % width != 0) return error.UnalignedAddress;
}

/// Interprets the low `width` bytes of `value` as a signed integer.
fn signedValue(value: u32, width: u8) i32 {
    const shift: u5 = @intCast((4 - width) * 8);
    return @as(i32, @bitCast(value << shift)) >> shift;
}

/// Evaluates a value condition kind against `old`. Returns null for kinds that
/// are not plain value comparisons; `keys` and `never` are handled by callers.
fn compare(kind: OperationKind, old: u32, value: u32, width: u8) ?bool {
    return switch (kind) {
        .eq => old == value,
        .ne => old != value,
        .gt => old > value,
        .ge => old >= value,
        .lt => old < value,
        .le => old <= value,
        .signed_lt => signedValue(old, width) < signedValue(value, width),
        .signed_gt => signedValue(old, width) > signedValue(value, width),
        .bits => old & value != 0,
        else => null,
    };
}

/// Evaluates a condition against the ROM mirror before boot. Returns null when
/// the operands are not statically readable from `rom` (RAM/IO/keys or an
/// out-of-range address), which makes the caller skip the conditional body.
fn evaluateRomCondition(operation: Operation, rom: []const u8) ?bool {
    if (operation.address < 0x08000000 or operation.address >= 0x0e000000) return null;
    const offset = @as(usize, operation.address - 0x08000000) & 0x1ffffff;
    if (offset + operation.width > rom.len) return null;
    const old: u32 = switch (operation.width) {
        1 => rom[offset],
        2 => std.mem.readInt(u16, rom[offset..][0..2], .little),
        4 => std.mem.readInt(u32, rom[offset..][0..4], .little),
        else => return null,
    };
    return compare(operation.kind, old, operation.value, operation.width);
}

/// True for operations that test a condition instead of writing.
fn isConditionKind(kind: OperationKind) bool {
    return switch (kind) {
        .eq, .ne, .gt, .lt, .le, .ge, .signed_lt, .signed_gt, .bits, .keys, .never => true,
        else => false,
    };
}

/// Index just past the `repeat` operations guarded by a failed condition. Each
/// guarded operation owns any following `continuation` lines, so the whole
/// multi-line body is skipped; the static ROM patcher and the runtime
/// interpreter share this so both skip identical bodies.
fn skipConditionalBody(operations: []const Operation, start: usize, repeat: u32) usize {
    var pc = start;
    for (0..repeat) |_| {
        pc += 1;
        while (pc < operations.len and operations[pc].continuation) pc += 1;
    }
    return pc;
}

/// Applies static patch operations to a caller-owned writable ROM before
/// Core.init. GBA patches write a little-endian halfword at the operation's
/// doubled address when it fits; GB patches write one byte per 16 KiB bank,
/// below 0x4000 bank 0 only, honoring the optional Game Genie compare byte.
/// Does nothing while the set is incomplete.
pub fn patchRom(set: *const Cheats, rom: []u8) void {
    if (set.pending != null or set.open_block != null) return;
    if (set.gb) {
        for (set.operations[0..set.count]) |operation| {
            if (operation.kind != .patch) continue;
            var pos: usize = operation.address;
            while (pos < rom.len) : (pos += 0x4000) {
                if (operation.compare == null or operation.compare.? == rom[pos]) rom[pos] = @truncate(operation.value);
                if (operation.address < 0x4000) break;
            }
        }
        return;
    }
    // GBA: evaluate condition blocks statically when they read the ROM mirror.
    // Conditions on RAM/IO/keys are runtime state and conservatively skip the
    // whole conditional body instead of applying its patches unconditionally.
    var pc: usize = 0;
    while (pc < set.count) {
        const operation = set.operations[pc];
        pc += 1;
        if (isConditionKind(operation.kind)) {
            const pass = evaluateRomCondition(operation, rom) orelse false;
            if (!pass) {
                if (operation.block_span) {
                    pc += operation.repeat;
                } else {
                    pc = skipConditionalBody(set.operations[0..set.count], pc, operation.repeat);
                }
            }
            continue;
        }
        if (operation.kind == .jump) {
            pc += operation.repeat;
            continue;
        }
        if (operation.kind != .patch) continue;
        const pos: usize = operation.address;
        if (pos + @as(usize, operation.width) > rom.len) continue;
        switch (operation.width) {
            1 => rom[pos] = @truncate(operation.value),
            2 => std.mem.writeInt(u16, rom[pos..][0..2], @truncate(operation.value), .little),
            4 => std.mem.writeInt(u32, rom[pos..][0..4], operation.value, .little),
            else => {},
        }
    }
}

/// Applies every active operation to the machine through its bus. Does nothing
/// while a set is incomplete or its platform differs from `core`. Patches are
/// already in the ROM, and every other GBA address is checked against RAM and
/// video memory, so GBA writes reach only EWRAM, IWRAM, palette, VRAM and OAM.
pub fn apply(set: *const Cheats, core: *Core) void {
    if (set.pending != null or set.open_block != null) return;
    // Keep the GB and GBA loops in separate non-inline helpers: in Debug builds
    // the inlined bus accessors for both platforms in one frame can exhaust the
    // CLI thread stack. Compare the union tag first so no Core value is copied.
    if (core.* == .gb) {
        if (set.gb) applyGameBoy(set, &core.gb.bus);
        return;
    }
    if (!set.gb) applyGba(set, &core.gba.bus);
}

noinline fn applyGameBoy(set: *const Cheats, bus: anytype) void {
    var pc: usize = 0;
    while (pc < set.count) {
        const operation = set.operations[pc];
        pc += 1;
        if (operation.kind == .patch or (operation.button and !set.button)) continue;
        const address = operation.address;
        const value = operation.value;
        if (operation.kind == .bank) {
            // CGB bank codes select WRAM bank 1-7 directly; DMG has only bank 0.
            if (bus.video.cgb) bus.wram[operation.step * 4096 + (address & 4095)] = @truncate(value);
        } else bus.write(@intCast(address), @truncate(value));
    }
}

noinline fn applyGba(set: *const Cheats, bus: anytype) void {
    var pc: usize = 0;
    while (pc < set.count) {
        const operation = set.operations[pc];
        pc += 1;
        if (operation.kind == .patch or (operation.button and !set.button)) continue;
        const address = operation.address;
        const value = operation.value;
        if (operation.kind == .jump) {
            pc += operation.repeat;
            continue;
        }
        var dest = address;
        if (operation.kind == .pointer) {
            dest = std.math.add(u32, bus.read32(address), operation.step) catch continue;
            validateWritable(dest, operation.width) catch continue;
        }
        // Writes, pointers and never-true conditions do not need the old value.
        const old: u32 = if (operation.kind == .write or operation.kind == .pointer or operation.kind == .never) 0 else switch (operation.width) {
            1 => bus.read8(address),
            2 => bus.read16(address),
            else => bus.read32(address),
        };
        var result = switch (operation.kind) {
            .write, .pointer => value,
            .add => old +% value,
            .bit_or => old | value,
            .bit_and => old & value,
            else => {
                const pass = switch (operation.kind) {
                    .keys => old & value == 0,
                    .never => false,
                    else => compare(operation.kind, old, value, operation.width) orelse unreachable,
                };
                if (!pass) {
                    // A failed condition skips the rest of its block or continuation chain.
                    if (operation.block_span) {
                        pc += operation.repeat;
                    } else {
                        pc = skipConditionalBody(set.operations[0..set.count], pc, operation.repeat);
                    }
                }
                continue;
            },
        };
        for (0..operation.repeat) |_| {
            switch (operation.width) {
                1 => bus.write8(dest, @truncate(result)),
                2 => bus.write16(dest, @truncate(result)),
                else => bus.write32(dest, result),
            }
            dest +%= operation.step;
            result +%= operation.increment;
        }
    }
}
