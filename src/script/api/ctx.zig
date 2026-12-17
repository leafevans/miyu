// SPDX-License-Identifier: MPL-2.0
//! Shared plumbing for the Lua API callback modules: registry keys, the
//! borrowed `Core` lookup, and argument helpers for the uniform
//! `emu:method(...)` / `emu.method(...)` calling convention.
const Core = @import("../../core.zig").Core;
const lua = @import("lua_c");

/// Lua registry slot holding the borrowed `*Core` pointer.
pub const core_registry_key = "miyu.core";
/// Lua registry slot recording that the callbacks-manager `start` event fired.
pub const started_registry_key = "miyu.started";
/// Lua registry slot holding the resolved script directory, if configured.
pub const script_dir_registry_key = "miyu.script_dir";

/// Largest byte count one `readRange` call copies (16 MiB).
pub const max_range_bytes: i64 = 16 * 1024 * 1024;

/// Returns the emulated machine borrowed by `Script.init`. The value is a
/// light userdata pointer and must outlive the script.
pub fn coreFrom(vm: *lua.lua_State) *Core {
    _ = lua.lua_getfield(vm, lua.LUA_REGISTRYINDEX, core_registry_key);
    const pointer = lua.lua_touserdata(vm, -1).?;
    lua.lua_settop(vm, -2);
    return @ptrCast(@alignCast(pointer));
}

/// Index of the first user argument: methods called with `:` receive the
/// receiver table at index 1, so their arguments start at 2; `emu.foo(...)`
/// calls start at 1.
pub fn argBase(vm: *lua.lua_State) c_int {
    return if (lua.lua_type(vm, 1) == lua.LUA_TTABLE) 2 else 1;
}

/// Reads the integer argument at `index` as a 32-bit address; out-of-range Lua
/// integers wrap to their low 32 bits.
pub fn addressArg(vm: *lua.lua_State, index: c_int) u32 {
    return fromInteger(u32, integerArg(vm, index));
}

/// Reads the integer argument at `index` as a signed 64-bit value; returns 0
/// when the argument is missing or not convertible to an integer.
pub fn integerArg(vm: *lua.lua_State, index: c_int) i64 {
    return lua.lua_tointegerx(vm, index, null);
}

/// Returns the bytes of the string argument at `index`, or null when it is
/// absent or not a string or number. Like `lua_tolstring`, this converts a
/// numeric argument in place.
pub fn stringArg(vm: *lua.lua_State, index: c_int) ?[]const u8 {
    var length: usize = 0;
    const pointer = lua.lua_tolstring(vm, index, &length) orelse return null;
    return pointer[0..length];
}

/// Narrows the low bits of a Lua integer bit pattern without trapping, so
/// negative values keep their two's-complement bit pattern.
pub fn fromInteger(comptime T: type, value: i64) T {
    return @truncate(@as(u64, @bitCast(value)));
}

/// Pushes `bytes` as a Lua string and returns 1, the callback result count.
pub fn pushString(vm: *lua.lua_State, bytes: []const u8) c_int {
    _ = lua.lua_pushlstring(vm, bytes.ptr, bytes.len);
    return 1;
}
