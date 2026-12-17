// SPDX-License-Identifier: MPL-2.0
//! Debugger register naming and access for both CPUs. Names are ASCII
//! case-insensitive: ARM `r0`-`r15`, `ip`, `sp`, `lr`, `pc` and `cpsr`; SM83
//! `a`/`b`/`c`/`d`/`e`/`f`/`h`/`l`, pairs `af`/`bc`/`de`/`hl`, `pc` and `sp`.
//! Reads return copies and writes only touch the borrowed `Core`; condition
//! operands reuse the same lookup so register names stay in one place.

const std = @import("std");
const Core = @import("../core.zig").Core;

/// Copy of either CPU's register file, tagged with the active model.
pub const Registers = union(enum) {
    gb: @import("../cpu/sm83.zig"),
    gba: @import("../cpu/arm7tdmi.zig"),
};

/// Snapshot of the active CPU's registers by value; no reference into the core.
pub fn snapshot(core: *const Core) Registers {
    return switch (core.*) {
        .gb => |*m| .{ .gb = m.cpu },
        .gba => |*m| .{ .gba = m.cpu },
    };
}

fn eqName(a: []const u8, b: []const u8) bool {
    return std.ascii.eqlIgnoreCase(a, b);
}

fn gbaRegisterIndex(name: []const u8) ?u8 {
    if (name.len >= 2 and (name[0] == 'r' or name[0] == 'R')) {
        const register_index = std.fmt.parseInt(u8, name[1..], 10) catch return null;
        return if (register_index <= 15) register_index else null;
    }
    if (eqName(name, "sp")) return 13;
    if (eqName(name, "lr")) return 14;
    if (eqName(name, "pc")) return 15;
    if (eqName(name, "ip")) return 12;
    return null;
}

/// Reads a named CPU register (ARM `r0`-`r15`/`ip`/`sp`/`lr`/`pc`/`cpsr`; SM83
/// `a`/`b`/`c`/`d`/`e`/`f`/`h`/`l`/`af`/`bc`/`de`/`hl`/`pc`/`sp`), ASCII
/// case-insensitive. Returns null for an unknown name.
pub fn read(core: *const Core, name: []const u8) ?i32 {
    switch (core.*) {
        .gba => |*m| {
            if (gbaRegisterIndex(name)) |register_index| return @bitCast(m.cpu.r[register_index]);
            if (eqName(name, "cpsr")) return @bitCast(m.cpu.cpsr);
            return null;
        },
        .gb => |*m| {
            const cpu = &m.cpu;
            if (eqName(name, "a")) return cpu.a;
            if (eqName(name, "f")) return cpu.f;
            if (eqName(name, "b")) return @as(i32, @intCast(cpu.bc >> 8));
            if (eqName(name, "c")) return @as(i32, @intCast(cpu.bc & 0xff));
            if (eqName(name, "d")) return @as(i32, @intCast(cpu.de >> 8));
            if (eqName(name, "e")) return @as(i32, @intCast(cpu.de & 0xff));
            if (eqName(name, "h")) return @as(i32, @intCast(cpu.hl >> 8));
            if (eqName(name, "l")) return @as(i32, @intCast(cpu.hl & 0xff));
            if (eqName(name, "af")) return @intCast((@as(u32, cpu.a) << 8) | (cpu.f & 0xf0));
            if (eqName(name, "bc")) return cpu.bc;
            if (eqName(name, "de")) return cpu.de;
            if (eqName(name, "hl")) return cpu.hl;
            if (eqName(name, "pc")) return cpu.pc;
            if (eqName(name, "sp")) return cpu.sp;
            return null;
        },
    }
}

/// Writes a named CPU register; false for an unknown name. Values are masked
/// like the hardware fields (8-bit SM83 registers, 16-bit pairs, CPSR as given).
pub fn write(core: *Core, name: []const u8, value: i32) bool {
    const raw: u32 = @bitCast(value);
    switch (core.*) {
        .gba => |*m| {
            if (gbaRegisterIndex(name)) |register_index| {
                m.cpu.r[register_index] = raw;
                return true;
            }
            if (eqName(name, "cpsr")) {
                m.cpu.cpsr = raw;
                return true;
            }
            return false;
        },
        .gb => |*m| {
            const cpu = &m.cpu;
            if (eqName(name, "a")) {
                cpu.a = @truncate(raw);
                return true;
            }
            if (eqName(name, "f")) {
                cpu.f = @truncate(raw & 0xf0);
                return true;
            }
            if (eqName(name, "b") or eqName(name, "c")) {
                cpu.bc = setPairByte(cpu.bc, eqName(name, "b"), raw);
                return true;
            }
            if (eqName(name, "d") or eqName(name, "e")) {
                cpu.de = setPairByte(cpu.de, eqName(name, "d"), raw);
                return true;
            }
            if (eqName(name, "h") or eqName(name, "l")) {
                cpu.hl = setPairByte(cpu.hl, eqName(name, "h"), raw);
                return true;
            }
            if (eqName(name, "af")) {
                cpu.a = @truncate(raw >> 8);
                cpu.f = @truncate(raw & 0xf0);
                return true;
            }
            if (eqName(name, "bc")) {
                cpu.bc = @truncate(raw);
                return true;
            }
            if (eqName(name, "de")) {
                cpu.de = @truncate(raw);
                return true;
            }
            if (eqName(name, "hl")) {
                cpu.hl = @truncate(raw);
                return true;
            }
            if (eqName(name, "pc")) {
                cpu.pc = @truncate(raw);
                return true;
            }
            if (eqName(name, "sp")) {
                cpu.sp = @truncate(raw);
                return true;
            }
            return false;
        },
    }
}

fn setPairByte(pair: u16, high: bool, value: u32) u16 {
    const byte: u16 = @truncate(value);
    return if (high) (pair & 0x00ff) | ((byte & 0xff) << 8) else (pair & 0xff00) | (byte & 0xff);
}

fn gbConditionRegister(name: []const u8) bool {
    const names = [_][]const u8{ "a", "b", "c", "d", "e", "f", "h", "l", "af", "bc", "de", "hl", "pc", "sp" };
    for (names) |n| if (eqName(name, n)) return true;
    return false;
}

/// Value of a named register for condition expressions. During validation only
/// the name is checked and zero is returned, so validity never depends on
/// current register values. ARM values keep their unsigned 32-bit pattern;
/// SM83 pairs stay 16-bit. Returns null for an unknown name.
pub fn conditionValue(core: *const Core, name: []const u8, validation: bool) ?u64 {
    if (validation) {
        const known = switch (core.*) {
            .gba => gbaRegisterIndex(name) != null or eqName(name, "cpsr"),
            .gb => gbConditionRegister(name),
        };
        return if (known) 0 else null;
    }
    const value = read(core, name) orelse return null;
    return switch (core.*) {
        .gb => @intCast(value),
        .gba => @as(u32, @bitCast(value)),
    };
}
