// SPDX-License-Identifier: MPL-2.0
//! `emu.memory` domain callbacks: per-domain reads, writes and window metadata
//! over `script/memory.zig`. Each domain object stores its `Domain` value as a
//! Lua integer upvalue while `register` builds the table, so every method can
//! recover its domain without a table lookup.
const std = @import("std");
const Core = @import("../../core.zig").Core;
const domains = @import("../memory.zig");
const ctx = @import("ctx.zig");
const lua = @import("lua_c");

/// Adds the `memory` subtable to the `emu` table at the top of the stack.
/// Domains without a mapped window for the current machine are left out;
/// `sram`/`flash` share one backing store where the cartridge has a save.
pub fn register(vm: *lua.lua_State, core: *const Core) void {
    lua.lua_createtable(vm, 0, 14);
    const machine_domains: []const domains.Domain = switch (core.*) {
        .gb => &domains.gb_domains,
        .gba => &domains.gba_domains,
    };
    for (machine_domains) |id| {
        if (domains.info(core, id) == null) continue;
        pushDomain(vm, id);
    }
    lua.lua_setfield(vm, -2, "memory");
}

/// Pushes one domain table and attaches it to the parent table below it.
fn pushDomain(vm: *lua.lua_State, id: domains.Domain) void {
    lua.lua_createtable(vm, 0, 11);
    const functions = .{
        .{ "read8", read8 },     .{ "read16", read16 },
        .{ "read32", read32 },   .{ "readRange", readRange },
        .{ "write8", write8 },   .{ "write16", write16 },
        .{ "write32", write32 }, .{ "base", base },
        .{ "bound", bound },     .{ "size", size },
        .{ "name", name },
    };
    inline for (functions) |function| {
        lua.lua_pushinteger(vm, @intCast(@backingInt(id)));
        lua.lua_pushcclosure(vm, function[1], 1);
        lua.lua_setfield(vm, -2, function[0]);
    }
    lua.lua_setfield(vm, -2, domains.tableKey(id));
}

/// Lua upvalue 1 of every domain method holds the domain's backing integer;
/// `lua_upvalueindex(1)` is `LUA_REGISTRYINDEX - 1` in the C API.
fn domainFromUpvalue(vm: *lua.lua_State) domains.Domain {
    const raw = lua.lua_tointegerx(vm, lua.LUA_REGISTRYINDEX - 1, null);
    return @fromBackingInt(@intCast(@as(u8, @intCast(raw))));
}

/// Reads `byte_count` (1, 2 or 4) domain bytes at `address`, little-endian,
/// wrapping inside the mapped window, and pushes the value as a Lua integer.
fn readDomainBytes(vm: *lua.lua_State, comptime byte_count: u8) c_int {
    const id = domainFromUpvalue(vm);
    const core = ctx.coreFrom(vm);
    const address = ctx.addressArg(vm, ctx.argBase(vm));
    var value: u32 = 0;
    for (0..byte_count) |i| {
        const byte = domains.read8(core, id, address +% @as(u32, @intCast(i)));
        value |= @as(u32, byte) << @intCast(i * 8);
    }
    lua.lua_pushinteger(vm, value);
    return 1;
}

/// Writes the low `byte_count` (1, 2 or 4) bytes of a Lua integer to
/// consecutive domain addresses, little-endian.
fn writeDomainBytes(vm: *lua.lua_State, comptime byte_count: u8) c_int {
    const id = domainFromUpvalue(vm);
    const core = ctx.coreFrom(vm);
    const arg_base = ctx.argBase(vm);
    const address = ctx.addressArg(vm, arg_base);
    const value: u64 = @bitCast(ctx.integerArg(vm, arg_base + 1));
    for (0..byte_count) |i| {
        const byte: u8 = @truncate(value >> @intCast(i * 8));
        domains.write8(core, id, address +% @as(u32, @intCast(i)), byte);
    }
    return 0;
}

/// `domain:read8(address)`: one domain byte.
fn read8(vm: ?*lua.lua_State) callconv(.c) c_int {
    return readDomainBytes(vm.?, 1);
}

/// `domain:read16(address)`: little-endian domain halfword.
fn read16(vm: ?*lua.lua_State) callconv(.c) c_int {
    return readDomainBytes(vm.?, 2);
}

/// `domain:read32(address)`: little-endian domain word.
fn read32(vm: ?*lua.lua_State) callconv(.c) c_int {
    return readDomainBytes(vm.?, 4);
}

/// `domain:write8(address, value)`: one domain byte.
fn write8(vm: ?*lua.lua_State) callconv(.c) c_int {
    return writeDomainBytes(vm.?, 1);
}

/// `domain:write16(address, value)`: little-endian domain halfword.
fn write16(vm: ?*lua.lua_State) callconv(.c) c_int {
    return writeDomainBytes(vm.?, 2);
}

/// `domain:write32(address, value)`: little-endian domain word.
fn write32(vm: ?*lua.lua_State) callconv(.c) c_int {
    return writeDomainBytes(vm.?, 4);
}

/// `domain:readRange(address, length)`: copies `length` domain bytes into a Lua
/// string. A non-positive length or one above `ctx.max_range_bytes` yields an
/// empty string; allocation failure yields no value.
fn readRange(vm_opt: ?*lua.lua_State) callconv(.c) c_int {
    const vm = vm_opt.?;
    const id = domainFromUpvalue(vm);
    const arg_base = ctx.argBase(vm);
    const address = ctx.addressArg(vm, arg_base);
    const length_value = ctx.integerArg(vm, arg_base + 1);
    if (length_value <= 0 or length_value > ctx.max_range_bytes) {
        return ctx.pushString(vm, "");
    }
    const length: usize = @intCast(length_value);
    // Stage bytes in Lua-managed userdata: pushing the result string can raise
    // a Lua memory error via longjmp, which would skip a Zig defer/free.
    const pointer = lua.lua_newuserdatauv(vm, length, 0) orelse return 0;
    const buffer: []u8 = @as([*]u8, @ptrCast(pointer))[0..length];
    const core = ctx.coreFrom(vm);
    for (buffer, 0..) |*byte, i| {
        byte.* = domains.read8(core, id, address +% @as(u32, @intCast(i)));
    }
    _ = ctx.pushString(vm, buffer);
    return 1;
}

/// Window metadata for the calling domain, or null when it is not mapped.
fn domainInfo(vm: *lua.lua_State) ?domains.Info {
    return domains.info(ctx.coreFrom(vm), domainFromUpvalue(vm));
}

/// `domain:base()`: first address visible through the domain.
fn base(vm_opt: ?*lua.lua_State) callconv(.c) c_int {
    const vm = vm_opt.?;
    const info = domainInfo(vm) orelse {
        lua.lua_pushnil(vm);
        return 1;
    };
    lua.lua_pushinteger(vm, info.base);
    return 1;
}

/// `domain:bound()`: first address past the mapped window.
fn bound(vm_opt: ?*lua.lua_State) callconv(.c) c_int {
    const vm = vm_opt.?;
    const info = domainInfo(vm) orelse {
        lua.lua_pushnil(vm);
        return 1;
    };
    lua.lua_pushinteger(vm, info.bound);
    return 1;
}

/// `domain:size()`: total addressable bytes, possibly spanning ROM banks.
fn size(vm_opt: ?*lua.lua_State) callconv(.c) c_int {
    const vm = vm_opt.?;
    const info = domainInfo(vm) orelse {
        lua.lua_pushnil(vm);
        return 1;
    };
    lua.lua_pushinteger(vm, info.size);
    return 1;
}

/// `domain:name()`: short display name such as "EWRAM" or "VRAM"; no value
/// when the domain is not mapped.
fn name(vm_opt: ?*lua.lua_State) callconv(.c) c_int {
    const vm = vm_opt.?;
    const info = domainInfo(vm) orelse return 0;
    return ctx.pushString(vm, info.name);
}
