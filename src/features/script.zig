// SPDX-License-Identifier: MPL-2.0
//! Optional Lua 5.4 scripting host for Miyu. The vendored PUC Lua runtime is
//! linked into the `miyu` package module; `miyu-core` stays pure Zig.
const std = @import("std");
const Core = @import("../core.zig").Core;
const Debugger = @import("debug.zig");
/// Translated from vendor/lua headers by build.zig (`addTranslateC`).
const c = @import("lua_c");

pub const Script = struct {
    L: *c.lua_State,
    core: *Core,
    last_error: ?[]u8 = null,

    /// Creates a Lua state, opens the standard libraries and registers the
    /// `emu` table. The core is borrowed and must outlive the script.
    pub fn init(core: *Core) !Script {
        const L = c.luaL_newstate() orelse return error.LuaInitFailed;
        errdefer c.lua_close(L);
        c.luaL_openlibs(L);
        c.lua_pushlightuserdata(L, core);
        c.lua_setfield(L, c.LUA_REGISTRYINDEX, "miyu.core");
        var self: Script = .{ .L = L, .core = core };
        self.registerEmu() catch {
            c.lua_close(L);
            return error.LuaInitFailed;
        };
        return self;
    }

    pub fn deinit(self: *Script) void {
        if (self.last_error) |message| std.heap.c_allocator.free(message);
        c.lua_close(self.L);
        self.* = undefined;
    }

    /// Last Lua error text from `load` or `frame`, or null after a success.
    pub fn lastError(self: *const Script) ?[]const u8 {
        return if (self.last_error) |message| message else null;
    }

    fn clearError(self: *Script) void {
        if (self.last_error) |message| std.heap.c_allocator.free(message);
        self.last_error = null;
    }

    fn fail(self: *Script, base_top: c_int) error{LuaError} {
        self.clearError();
        var length: usize = 0;
        if (c.lua_gettop(self.L) > base_top) {
            if (c.lua_tolstring(self.L, -1, &length)) |text| {
                self.last_error = std.heap.c_allocator.dupe(u8, text[0..length]) catch null;
            }
        }
        c.lua_settop(self.L, base_top);
        return error.LuaError;
    }

    /// Compiles and executes a Lua chunk immediately. Top-level errors are
    /// returned as `error.LuaError` with details in `lastError()`.
    pub fn load(self: *Script, source: []const u8, name: []const u8) !void {
        self.clearError();
        const top = c.lua_gettop(self.L);
        _ = name;
        const status = c.luaL_loadbufferx(self.L, source.ptr, source.len, null, null);
        if (status != c.LUA_OK) return self.fail(top);
        if (c.lua_pcallk(self.L, 0, 0, 0, 0, null) != c.LUA_OK) return self.fail(top);
        c.lua_settop(self.L, top);
    }

    /// Calls the global `on_frame` function if one is defined (a no-op
    /// otherwise). Hosts normally invoke this after each `Core.runFrame`.
    pub fn frame(self: *Script) !void {
        self.clearError();
        const top = c.lua_gettop(self.L);
        _ = c.lua_getglobal(self.L, "on_frame");
        if (c.lua_type(self.L, -1) != c.LUA_TFUNCTION) {
            c.lua_settop(self.L, top);
            return;
        }
        if (c.lua_pcallk(self.L, 0, 0, 0, 0, null) != c.LUA_OK) return self.fail(top);
        c.lua_settop(self.L, top);
    }

    fn registerEmu(self: *Script) !void {
        c.lua_createtable(self.L, 0, 10);
        const functions = .{
            .{ "read8", luaRead8 },   .{ "read16", luaRead16 },   .{ "read32", luaRead32 },
            .{ "write8", luaWrite8 }, .{ "write16", luaWrite16 }, .{ "write32", luaWrite32 },
            .{ "pc", luaPc },         .{ "setKeys", luaSetKeys }, .{ "cycles", luaCycles },
        };
        inline for (functions) |function| {
            c.lua_pushcclosure(self.L, function[1], 0);
            c.lua_setfield(self.L, -2, function[0]);
        }
        c.lua_setglobal(self.L, "emu");
    }

    fn callbackCore(L: *c.lua_State) *Core {
        _ = c.lua_getfield(L, c.LUA_REGISTRYINDEX, "miyu.core");
        const pointer = c.lua_touserdata(L, -1).?;
        c.lua_settop(L, -2);
        return @ptrCast(@alignCast(pointer));
    }

    fn argAddress(L: *c.lua_State) u32 {
        const value = c.lua_tointegerx(L, 1, null);
        return @truncate(@as(u64, @bitCast(value)));
    }

    fn luaRead8(L: ?*c.lua_State) callconv(.c) c_int {
        const state = L.?;
        var debugger = Debugger.init(callbackCore(state));
        c.lua_pushinteger(state, debugger.peek(argAddress(state)));
        return 1;
    }

    fn readWide(state: *c.lua_State, comptime bytes: u8) c_int {
        var debugger = Debugger.init(callbackCore(state));
        const address = argAddress(state);
        var value: u32 = 0;
        for (0..bytes) |i| value |= @as(u32, debugger.peek(address +% @as(u32, @intCast(i)))) << @intCast(i * 8);
        c.lua_pushinteger(state, value);
        return 1;
    }

    fn luaRead16(L: ?*c.lua_State) callconv(.c) c_int {
        return readWide(L.?, 2);
    }

    fn luaRead32(L: ?*c.lua_State) callconv(.c) c_int {
        return readWide(L.?, 4);
    }

    fn writeWide(state: *c.lua_State, comptime bytes: u8) c_int {
        var debugger = Debugger.init(callbackCore(state));
        const address = argAddress(state);
        const value: u64 = @bitCast(c.lua_tointegerx(state, 2, null));
        for (0..bytes) |i| debugger.poke(address +% @as(u32, @intCast(i)), @truncate(value >> @intCast(i * 8)));
        return 0;
    }

    fn luaWrite8(L: ?*c.lua_State) callconv(.c) c_int {
        return writeWide(L.?, 1);
    }

    fn luaWrite16(L: ?*c.lua_State) callconv(.c) c_int {
        return writeWide(L.?, 2);
    }

    fn luaWrite32(L: ?*c.lua_State) callconv(.c) c_int {
        return writeWide(L.?, 4);
    }

    fn luaPc(L: ?*c.lua_State) callconv(.c) c_int {
        const state = L.?;
        const core = callbackCore(state);
        c.lua_pushinteger(state, core.pc());
        return 1;
    }

    fn luaSetKeys(L: ?*c.lua_State) callconv(.c) c_int {
        const state = L.?;
        const core = callbackCore(state);
        core.setKeys(@truncate(@as(u64, @bitCast(c.lua_tointegerx(state, 1, null)))));
        return 0;
    }

    fn luaCycles(L: ?*c.lua_State) callconv(.c) c_int {
        const state = L.?;
        const core = callbackCore(state);
        const cycles: i64 = @intCast(switch (core.*) {
            inline else => |*machine| machine.cycles,
        });
        c.lua_pushinteger(state, cycles);
        return 1;
    }
};

const testing = std.testing;

test "Lua script reads and writes emulator memory and runs a frame callback" {
    var rom: [0x150]u8 = @splat(0);
    var core = try Core.init(.gb, &rom);
    core.gb.bus.write(0xc000, 0x34);
    var script = try Script.init(&core);
    defer script.deinit();
    try script.load(
        "local v = emu.read8(0xc000)\n" ++
            "emu.write8(0xc010, v + 1)\n" ++
            "emu.write16(0xc012, 0x1234)\n" ++
            "function on_frame() emu.write8(0xc020, emu.read8(0xc020) + 1) end\n" ++
            "emu.write8(0xc020, 5)\n",
        "test_chunk",
    );
    try testing.expectEqual(@as(u8, 0x35), core.gb.bus.read(0xc010));
    try testing.expectEqual(@as(u8, 0x34), core.gb.bus.read(0xc012));
    try testing.expectEqual(@as(u8, 0x12), core.gb.bus.read(0xc013));
    try testing.expectEqual(@as(u8, 5), core.gb.bus.read(0xc020));
    try script.frame();
    try testing.expectEqual(@as(u8, 6), core.gb.bus.read(0xc020));
    try script.frame();
    try testing.expectEqual(@as(u8, 7), core.gb.bus.read(0xc020));
}

test "Lua script errors keep a message and a later load recovers" {
    const rom = [_]u8{ 0, 0, 0, 0 };
    var core = try Core.init(.gba, &rom);
    var script = try Script.init(&core);
    defer script.deinit();
    try testing.expectError(error.LuaError, script.load("error(\"boom\")", "bad"));
    try testing.expect(std.mem.indexOf(u8, script.lastError().?, "boom") != null);
    try script.load("emu.write8(0x02000000, 0x5a)", "ok");
    try testing.expectEqual(@as(u8, 0x5a), core.gba.bus.read8(0x02000000));
    try testing.expect(script.lastError() == null);
}
