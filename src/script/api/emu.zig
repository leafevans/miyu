// SPDX-License-Identifier: MPL-2.0
//! `emu` callbacks for bus memory, CPU registers, key state and frame/step
//! control. Reads and writes go through `Debugger` (or `Core` for keys and
//! control), so side effects match the host API: IO writes hit the bus and
//! `read8`/`write8` are not raw memory peeks.
const std = @import("std");
const Core = @import("../../core.zig").Core;
const Debugger = @import("../../debugger/debugger.zig");
const ctx = @import("ctx.zig");
const lua = @import("lua_c");

/// The ten controller buttons occupy the low ten bits of the key mask.
const key_count = 10;
const all_keys_mask: u16 = (@as(u16, 1) << key_count) - 1;

/// Adds bus memory, register, key and control fields to the `emu` table at the
/// top of the stack; the table stays on top.
pub fn register(vm: *lua.lua_State) void {
    const functions = .{
        .{ "read8", read8 },               .{ "read16", read16 },
        .{ "read32", read32 },             .{ "busRead8", read8 },
        .{ "busRead16", read16 },          .{ "busRead32", read32 },
        .{ "write8", write8 },             .{ "write16", write16 },
        .{ "write32", write32 },           .{ "busWrite8", write8 },
        .{ "busWrite16", write16 },        .{ "busWrite32", write32 },
        .{ "pc", pc },                     .{ "readRange", readRange },
        .{ "readRegister", readRegister }, .{ "writeRegister", writeRegister },
        .{ "setKeys", setKeys },           .{ "addKeys", addKeys },
        .{ "clearKeys", clearKeys },       .{ "addKey", addKey },
        .{ "clearKey", clearKey },         .{ "getKey", getKey },
        .{ "getKeys", getKeys },           .{ "cycles", cycles },
        .{ "currentCycle", cycles },       .{ "runFrame", runFrame },
        .{ "step", step },
    };
    inline for (functions) |function| {
        lua.lua_pushcclosure(vm, function[1], 0);
        lua.lua_setfield(vm, -2, function[0]);
    }
}

/// Reads `byte_count` (1, 2 or 4) bus bytes little-endian and pushes them as a
/// Lua integer.
fn readBusBytes(vm: *lua.lua_State, comptime byte_count: u8) c_int {
    var debugger = Debugger.init(ctx.coreFrom(vm));
    const address = ctx.addressArg(vm, ctx.argBase(vm));
    var value: u32 = 0;
    for (0..byte_count) |i| {
        value |= @as(u32, debugger.peek(address +% @as(u32, @intCast(i)))) << @intCast(i * 8);
    }
    lua.lua_pushinteger(vm, value);
    return 1;
}

/// Writes the low `byte_count` (1, 2 or 4) bytes of a Lua integer to consecutive
/// bus addresses, little-endian.
fn writeBusBytes(vm: *lua.lua_State, comptime byte_count: u8) c_int {
    var debugger = Debugger.init(ctx.coreFrom(vm));
    const base = ctx.argBase(vm);
    const address = ctx.addressArg(vm, base);
    const value: u64 = @bitCast(ctx.integerArg(vm, base + 1));
    for (0..byte_count) |i| {
        debugger.poke(address +% @as(u32, @intCast(i)), @truncate(value >> @intCast(i * 8)));
    }
    return 0;
}

/// `emu.read8(address)`: bus byte read.
fn read8(vm: ?*lua.lua_State) callconv(.c) c_int {
    return readBusBytes(vm.?, 1);
}

/// `emu.read16(address)`: little-endian bus halfword read.
fn read16(vm: ?*lua.lua_State) callconv(.c) c_int {
    return readBusBytes(vm.?, 2);
}

/// `emu.read32(address)`: little-endian bus word read.
fn read32(vm: ?*lua.lua_State) callconv(.c) c_int {
    return readBusBytes(vm.?, 4);
}

/// `emu.write8(address, value)`: bus byte write.
fn write8(vm: ?*lua.lua_State) callconv(.c) c_int {
    return writeBusBytes(vm.?, 1);
}

/// `emu.write16(address, value)`: little-endian bus halfword write.
fn write16(vm: ?*lua.lua_State) callconv(.c) c_int {
    return writeBusBytes(vm.?, 2);
}

/// `emu.write32(address, value)`: little-endian bus word write.
fn write32(vm: ?*lua.lua_State) callconv(.c) c_int {
    return writeBusBytes(vm.?, 4);
}

/// `emu.pc()`: current program counter of the active CPU.
fn pc(vm_opt: ?*lua.lua_State) callconv(.c) c_int {
    const vm = vm_opt.?;
    lua.lua_pushinteger(vm, ctx.coreFrom(vm).pc());
    return 1;
}

/// `emu.readRange(address, length)`: copies `length` bus bytes into a Lua
/// string. A non-positive length or one above `ctx.max_range_bytes` yields an
/// empty string; allocation failure yields no value.
fn readRange(vm_opt: ?*lua.lua_State) callconv(.c) c_int {
    const vm = vm_opt.?;
    const base = ctx.argBase(vm);
    const address = ctx.addressArg(vm, base);
    const length_value = ctx.integerArg(vm, base + 1);
    if (length_value <= 0 or length_value > ctx.max_range_bytes) {
        return ctx.pushString(vm, "");
    }
    const length: usize = @intCast(length_value);
    // Stage bytes in Lua-managed userdata: pushing the result string can raise
    // a Lua memory error via longjmp, which would skip a Zig defer/free.
    const pointer = lua.lua_newuserdatauv(vm, length, 0) orelse return 0;
    const buffer: []u8 = @as([*]u8, @ptrCast(pointer))[0..length];
    var debugger = Debugger.init(ctx.coreFrom(vm));
    for (buffer, 0..) |*byte, i| byte.* = debugger.peek(address +% @as(u32, @intCast(i)));
    _ = ctx.pushString(vm, buffer);
    return 1;
}

/// `emu.readRegister(name)`: reads a named CPU register, or nil when the name
/// is unknown for the active machine.
fn readRegister(vm_opt: ?*lua.lua_State) callconv(.c) c_int {
    const vm = vm_opt.?;
    const name = ctx.stringArg(vm, ctx.argBase(vm)) orelse {
        lua.lua_pushnil(vm);
        return 1;
    };
    const debugger = Debugger.init(ctx.coreFrom(vm));
    const value = debugger.readRegister(name) orelse {
        lua.lua_pushnil(vm);
        return 1;
    };
    lua.lua_pushinteger(vm, value);
    return 1;
}

/// `emu.writeRegister(name, value)`: writes a named CPU register; returns false
/// when the name is unknown for the active machine.
fn writeRegister(vm_opt: ?*lua.lua_State) callconv(.c) c_int {
    const vm = vm_opt.?;
    const base = ctx.argBase(vm);
    const name = ctx.stringArg(vm, base) orelse {
        lua.lua_pushboolean(vm, 0);
        return 1;
    };
    const value: i32 = @truncate(ctx.integerArg(vm, base + 1));
    var debugger = Debugger.init(ctx.coreFrom(vm));
    lua.lua_pushboolean(vm, @intFromBool(debugger.writeRegister(name, value)));
    return 1;
}

/// Reads the key mask argument, wrapping to the low 16 bits.
fn keyMask(vm: *lua.lua_State) u16 {
    return ctx.fromInteger(u16, ctx.integerArg(vm, ctx.argBase(vm)));
}

/// `emu.setKeys(mask)`: replaces the held-key mask.
fn setKeys(vm_opt: ?*lua.lua_State) callconv(.c) c_int {
    const vm = vm_opt.?;
    ctx.coreFrom(vm).setKeys(keyMask(vm));
    return 0;
}

/// `emu.getKeys()`: current held-key mask.
fn getKeys(vm_opt: ?*lua.lua_State) callconv(.c) c_int {
    const vm = vm_opt.?;
    lua.lua_pushinteger(vm, ctx.coreFrom(vm).keys());
    return 1;
}

/// `emu.addKeys(mask)`: adds keys to the held-key mask, keeping ten bits.
fn addKeys(vm_opt: ?*lua.lua_State) callconv(.c) c_int {
    const vm = vm_opt.?;
    const core = ctx.coreFrom(vm);
    core.setKeys((core.keys() | keyMask(vm)) & all_keys_mask);
    return 0;
}

/// `emu.clearKeys(mask)`: clears keys from the held-key mask.
fn clearKeys(vm_opt: ?*lua.lua_State) callconv(.c) c_int {
    const vm = vm_opt.?;
    const core = ctx.coreFrom(vm);
    core.setKeys(core.keys() & ~keyMask(vm));
    return 0;
}

/// Maps a button index `0..9` to its key-mask bit, or 0 when out of range.
fn keyBit(vm: *lua.lua_State) u16 {
    const index = ctx.integerArg(vm, ctx.argBase(vm));
    if (index < 0 or index >= key_count) return 0;
    return @as(u16, 1) << @intCast(index);
}

/// `emu.addKey(index)`: presses one valid button index.
fn addKey(vm_opt: ?*lua.lua_State) callconv(.c) c_int {
    const vm = vm_opt.?;
    const core = ctx.coreFrom(vm);
    core.setKeys((core.keys() | keyBit(vm)) & all_keys_mask);
    return 0;
}

/// `emu.clearKey(index)`: releases one valid button index.
fn clearKey(vm_opt: ?*lua.lua_State) callconv(.c) c_int {
    const vm = vm_opt.?;
    const core = ctx.coreFrom(vm);
    core.setKeys(core.keys() & ~keyBit(vm));
    return 0;
}

/// `emu.getKey(index)`: 1 while a valid button index is held, else 0.
fn getKey(vm_opt: ?*lua.lua_State) callconv(.c) c_int {
    const vm = vm_opt.?;
    const bit = keyBit(vm);
    const held = bit != 0 and ctx.coreFrom(vm).keys() & bit != 0;
    lua.lua_pushinteger(vm, @intFromBool(held));
    return 1;
}

/// `emu.cycles()` / `emu.currentCycle()`: machine cycle counter as a Lua
/// integer.
fn cycles(vm_opt: ?*lua.lua_State) callconv(.c) c_int {
    const vm = vm_opt.?;
    const core = ctx.coreFrom(vm);
    const value: i64 = @intCast(switch (core.*) {
        inline else => |*machine| machine.cycles,
    });
    lua.lua_pushinteger(vm, value);
    return 1;
}

/// `emu.runFrame()`: runs one emulated frame; failures leave no Lua result and
/// are not raised to the script.
fn runFrame(vm_opt: ?*lua.lua_State) callconv(.c) c_int {
    const vm = vm_opt.?;
    _ = ctx.coreFrom(vm).runFrame() catch return 0;
    return 0;
}

/// `emu.step()`: advances one CPU instruction; failures leave no Lua result and
/// are not raised to the script.
fn step(vm_opt: ?*lua.lua_State) callconv(.c) c_int {
    const vm = vm_opt.?;
    _ = ctx.coreFrom(vm).step() catch return 0;
    return 0;
}
