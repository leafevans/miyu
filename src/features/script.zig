// SPDX-License-Identifier: MPL-2.0
//! Optional Lua 5.4 scripting host. The vendored PUC Lua runtime links into the
//! `miyu` package module; `miyu-core` stays pure Zig.
const std = @import("std");
const Core = @import("../core.zig").Core;
const Debugger = @import("debug.zig");
const script_memory = @import("script_memory.zig");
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
        self.registerEmu();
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

    fn registerEmu(self: *Script) void {
        c.lua_createtable(self.L, 0, 10);
        const functions = .{
            .{ "read8", luaRead8 },         .{ "read16", luaRead16 },     .{ "read32", luaRead32 },
            .{ "write8", luaWrite8 },       .{ "write16", luaWrite16 },   .{ "write32", luaWrite32 },
            .{ "pc", luaPc },               .{ "setKeys", luaSetKeys },   .{ "cycles", luaCycles },
            .{ "readRange", luaReadRange }, .{ "runFrame", luaRunFrame }, .{ "step", luaStep },
        };
        inline for (functions) |function| {
            c.lua_pushcclosure(self.L, function[1], 0);
            c.lua_setfield(self.L, -2, function[0]);
        }
        c.lua_createtable(self.L, 0, 12);
        const domains: []const script_memory.Domain = switch (self.core.*) {
            .gb => &script_memory.gb_domains,
            .gba => &script_memory.gba_domains,
        };
        for (domains) |id| {
            if (script_memory.info(self.core, id) == null) continue;
            self.pushDomain(id);
        }
        c.lua_setfield(self.L, -2, "memory");
        c.lua_setglobal(self.L, "emu");
    }

    fn pushDomain(self: *Script, id: script_memory.Domain) void {
        const L = self.L;
        c.lua_createtable(L, 0, 11);
        const functions = .{
            .{ "read8", memRead8 },         .{ "read16", memRead16 }, .{ "read32", memRead32 },
            .{ "readRange", memReadRange }, .{ "write8", memWrite8 }, .{ "write16", memWrite16 },
            .{ "write32", memWrite32 },     .{ "base", memBase },     .{ "bound", memBound },
            .{ "size", memSize },           .{ "name", memName },
        };
        inline for (functions) |function| {
            c.lua_pushinteger(L, @intCast(@backingInt(id)));
            c.lua_pushcclosure(L, function[1], 1);
            c.lua_setfield(L, -2, function[0]);
        }
        c.lua_setfield(L, -2, script_memory.keyName(id));
    }

    fn callbackCore(L: *c.lua_State) *Core {
        _ = c.lua_getfield(L, c.LUA_REGISTRYINDEX, "miyu.core");
        const pointer = c.lua_touserdata(L, -1).?;
        c.lua_settop(L, -2);
        return @ptrCast(@alignCast(pointer));
    }

    fn argBase(L: *c.lua_State) c_int {
        return if (c.lua_type(L, 1) == c.LUA_TTABLE) 2 else 1;
    }

    fn argAddress(L: *c.lua_State, base: c_int) u32 {
        const value = c.lua_tointegerx(L, base, null);
        return @truncate(@as(u64, @bitCast(value)));
    }

    fn luaRead8(L: ?*c.lua_State) callconv(.c) c_int {
        const state = L.?;
        var debugger = Debugger.init(callbackCore(state));
        c.lua_pushinteger(state, debugger.peek(argAddress(state, argBase(state))));
        return 1;
    }

    fn readWide(state: *c.lua_State, comptime bytes: u8) c_int {
        var debugger = Debugger.init(callbackCore(state));
        const address = argAddress(state, argBase(state));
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
        const base = argBase(state);
        const address = argAddress(state, base);
        const value: u64 = @bitCast(c.lua_tointegerx(state, base + 1, null));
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
        core.setKeys(@truncate(@as(u64, @bitCast(c.lua_tointegerx(state, argBase(state), null)))));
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

    fn luaReadRange(L: ?*c.lua_State) callconv(.c) c_int {
        const state = L.?;
        const base = argBase(state);
        const address = argAddress(state, base);
        const length_value = c.lua_tointegerx(state, base + 1, null);
        if (length_value <= 0 or length_value > 16 * 1024 * 1024) {
            _ = c.lua_pushlstring(state, "", 0);
            return 1;
        }
        const length: usize = @intCast(length_value);
        const buffer = std.heap.c_allocator.alloc(u8, length) catch return 0;
        defer std.heap.c_allocator.free(buffer);
        var debugger = Debugger.init(callbackCore(state));
        for (buffer, 0..) |*byte, i| byte.* = debugger.peek(address +% @as(u32, @intCast(i)));
        _ = c.lua_pushlstring(state, buffer.ptr, length);
        return 1;
    }

    fn luaRunFrame(L: ?*c.lua_State) callconv(.c) c_int {
        const state = L.?;
        _ = callbackCore(state).runFrame() catch return 0;
        return 0;
    }

    fn luaStep(L: ?*c.lua_State) callconv(.c) c_int {
        const state = L.?;
        _ = callbackCore(state).step() catch return 0;
        return 0;
    }

    fn domainId(L: *c.lua_State) script_memory.Domain {
        const raw = c.lua_tointegerx(L, c.LUA_REGISTRYINDEX - 1, null);
        return @fromBackingInt(@intCast(@as(u8, @intCast(raw))));
    }

    fn memRead8(L: ?*c.lua_State) callconv(.c) c_int {
        const state = L.?;
        const value = script_memory.read8(callbackCore(state), domainId(state), argAddress(state, argBase(state)));
        c.lua_pushinteger(state, value);
        return 1;
    }

    fn memReadWide(state: *c.lua_State, comptime bytes: u8) c_int {
        const id = domainId(state);
        const core = callbackCore(state);
        const address = argAddress(state, argBase(state));
        var value: u32 = 0;
        for (0..bytes) |i| value |= @as(u32, script_memory.read8(core, id, address +% @as(u32, @intCast(i)))) << @intCast(i * 8);
        c.lua_pushinteger(state, value);
        return 1;
    }

    fn memRead16(L: ?*c.lua_State) callconv(.c) c_int {
        return memReadWide(L.?, 2);
    }
    fn memRead32(L: ?*c.lua_State) callconv(.c) c_int {
        return memReadWide(L.?, 4);
    }

    fn memReadRange(L: ?*c.lua_State) callconv(.c) c_int {
        const state = L.?;
        const id = domainId(state);
        const base = argBase(state);
        const address = argAddress(state, base);
        const length_value = c.lua_tointegerx(state, base + 1, null);
        if (length_value <= 0 or length_value > 16 * 1024 * 1024) {
            _ = c.lua_pushlstring(state, "", 0);
            return 1;
        }
        const length: usize = @intCast(length_value);
        const buffer = std.heap.c_allocator.alloc(u8, length) catch return 0;
        defer std.heap.c_allocator.free(buffer);
        const core = callbackCore(state);
        for (buffer, 0..) |*byte, i| byte.* = script_memory.read8(core, id, address +% @as(u32, @intCast(i)));
        _ = c.lua_pushlstring(state, buffer.ptr, length);
        return 1;
    }

    fn memWriteWide(state: *c.lua_State, comptime bytes: u8) c_int {
        const id = domainId(state);
        const core = callbackCore(state);
        const base = argBase(state);
        const address = argAddress(state, base);
        const value: u64 = @bitCast(c.lua_tointegerx(state, base + 1, null));
        for (0..bytes) |i| script_memory.write8(core, id, address +% @as(u32, @intCast(i)), @truncate(value >> @intCast(i * 8)));
        return 0;
    }
    fn memWrite8(L: ?*c.lua_State) callconv(.c) c_int {
        return memWriteWide(L.?, 1);
    }
    fn memWrite16(L: ?*c.lua_State) callconv(.c) c_int {
        return memWriteWide(L.?, 2);
    }
    fn memWrite32(L: ?*c.lua_State) callconv(.c) c_int {
        return memWriteWide(L.?, 4);
    }

    fn memInfo(state: *c.lua_State) ?script_memory.Info {
        return script_memory.info(callbackCore(state), domainId(state));
    }
    fn memBase(L: ?*c.lua_State) callconv(.c) c_int {
        c.lua_pushinteger(L.?, (memInfo(L.?) orelse return 1).base);
        return 1;
    }
    fn memBound(L: ?*c.lua_State) callconv(.c) c_int {
        c.lua_pushinteger(L.?, (memInfo(L.?) orelse return 1).bound);
        return 1;
    }
    fn memSize(L: ?*c.lua_State) callconv(.c) c_int {
        c.lua_pushinteger(L.?, (memInfo(L.?) orelse return 1).size);
        return 1;
    }
    fn memName(L: ?*c.lua_State) callconv(.c) c_int {
        const state = L.?;
        const name = (memInfo(state) orelse return 0).name;
        _ = c.lua_pushlstring(state, name.ptr, name.len);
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

test "Lua emu methods support colon syntax, ranges and frame stepping" {
    var rom: [0x150]u8 = @splat(0);
    var core = try Core.init(.gb, &rom);
    core.gb.bus.write(0xc000, 0x34);
    core.gb.bus.write(0xc001, 0x12);
    var script = try Script.init(&core);
    defer script.deinit();
    try script.load(
        "local v = emu:read16(0xc000)\n" ++
            "emu:write16(0xc002, v)\n" ++
            "local r = emu:readRange(0xc000, 4)\n" ++
            "emu:write8(0xc004, string.byte(r, 1))\n" ++
            "emu:write8(0xc005, string.byte(r, 4))\n" ++
            "emu:setKeys(0x10)\n",
        "colon_chunk",
    );
    try testing.expectEqual(@as(u8, 0x34), core.gb.bus.read(0xc002));
    try testing.expectEqual(@as(u8, 0x12), core.gb.bus.read(0xc003));
    try testing.expectEqual(@as(u8, 0x34), core.gb.bus.read(0xc004));
    try testing.expectEqual(@as(u8, 0x12), core.gb.bus.read(0xc005));
    const before_frame = core.gb.cycles;
    try script.load("emu:runFrame()", "frame_chunk");
    try testing.expect(core.gb.cycles > before_frame);
    const before_step = core.gb.cycles;
    try script.load("emu:step()", "step_chunk");
    try testing.expect(core.gb.cycles > before_step);
}

test "Lua memory domains expose GBA raw ranges and metadata" {
    var rom: [0x200]u8 = @splat(0);
    rom[0] = 0x42;
    var core = try Core.init(.gba, &rom);
    core.gba.bus.ewram[0x123] = 0xab;
    core.gba.bus.ewram[0x124] = 0xcd;
    core.gba.bus.iwram[0x7fff] = 0xcd;
    core.gba.bus.palette[2] = 0x12;
    core.gba.bus.vram[0x10] = 0x56;
    core.gba.bus.oam[0] = 0x78;
    core.gba.bus.save.kind = .sram;
    core.gba.bus.save.data[0] = 0x99;
    var script = try Script.init(&core);
    defer script.deinit();
    try script.load(
        "assert(emu.memory.wram:name() == 'EWRAM')\n" ++
            "assert(emu.memory.wram:base() == 0x02000000)\n" ++
            "assert(emu.memory.wram:bound() == 0x02040000)\n" ++
            "assert(emu.memory.wram:size() == 0x40000)\n" ++
            "assert(emu.memory.wram:read8(0x123) == 0xab)\n" ++
            "assert(emu.memory.wram:read16(0x123) == 0xcdab)\n" ++
            "emu.memory.wram:write16(0x200, 0x1234)\n" ++
            "assert(emu.memory.wram:read16(0x200) == 0x1234)\n" ++
            "assert(emu.memory.iwram:read8(0x7fff) == 0xcd)\n" ++
            "assert(emu.memory.vram:read8(0x10) == 0x56)\n" ++
            "assert(emu.memory.palette:read8(2) == 0x12)\n" ++
            "assert(emu.memory.oam:read8(0) == 0x78)\n" ++
            "assert(emu.memory.cart0:read8(0) == 0x42)\n" ++
            "assert(emu.memory.cart0:size() == 0x200)\n" ++
            "assert(emu.memory.sram:read8(0) == 0x99)\n" ++
            "assert(emu.memory.sram:base() == 0x0e000000)\n" ++
            "emu.memory.sram:write8(1, 0x5a)\n" ++
            "assert(emu.memory.sram:readRange(0, 2) == string.char(0x99, 0x5a))\n" ++
            "assert(emu.memory.flash == nil and emu.memory.eeprom == nil)\n",
        "gba_domains",
    );
    try testing.expectEqual(@as(u8, 0x34), core.gba.bus.ewram[0x200]);
    try testing.expectEqual(@as(u8, 0x12), core.gba.bus.ewram[0x201]);
    try testing.expectEqual(@as(u8, 0x5a), core.gba.bus.save.data[1]);
}

test "Lua memory domains expose GB banks, RAM and metadata" {
    var rom: [0x3000]u8 = @splat(0);
    rom[0] = 0x42;
    rom[0x2000] = 0x34;
    var core = try Core.init(.gb, &rom);
    core.gb.bus.video.vram[0][0x12] = 0x34;
    core.gb.bus.wram[0x100] = 0x56;
    core.gb.bus.sram[0] = 0x78;
    core.gb.bus.ram_size = 0x8000;
    core.gb.bus.video.oam[0] = 0x9a;
    core.gb.bus.io[0x10] = 0xbc;
    core.gb.bus.io[0x80] = 0xde;
    var script = try Script.init(&core);
    defer script.deinit();
    try script.load(
        "assert(emu.memory.cart0:read8(0) == 0x42)\n" ++
            "assert(emu.memory.cart0:size() == 0x800000)\n" ++
            "assert(emu.memory.vram:size() == 0x2000)\n" ++
            "assert(emu.memory.vram:read8(0x12) == 0x34)\n" ++
            "assert(emu.memory.wram:size() == 0x2000)\n" ++
            "assert(emu.memory.wram:read8(0x100) == 0x56)\n" ++
            "assert(emu.memory.sram:read8(0) == 0x78)\n" ++
            "assert(emu.memory.oam:read8(0) == 0x9a)\n" ++
            "assert(emu.memory.io:read8(0x10) == 0xbc)\n" ++
            "assert(emu.memory.hram:read8(0) == 0xde)\n" ++
            "assert(emu.memory.hram:base() == 0xff80 and emu.memory.hram:size() == 0x7f)\n" ++
            "emu.memory.wram:write8(0x101, 0x11)\n" ++
            "emu.memory.sram:write8(1, 0x22)\n" ++
            "assert(emu.memory.wram:read16(0x100) == 0x1156)\n" ++
            "assert(emu.memory.cart0:read8(0x2000) == 0x34)\n",
        "gb_domains",
    );
    try testing.expectEqual(@as(u8, 0x11), core.gb.bus.wram[0x101]);
    try testing.expectEqual(@as(u8, 0x22), core.gb.bus.sram[1]);
}
