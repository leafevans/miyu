// SPDX-License-Identifier: MPL-2.0
//! Optional Lua 5.4 scripting host. The vendored PUC Lua runtime links into the
//! `miyu` package module; `miyu-core` stays pure Zig.
const std = @import("std");
const Core = @import("../core.zig").Core;
const Debugger = @import("../debugger/debug.zig");
const script_memory = @import("memory.zig");
/// Translated from vendor/lua headers by build.zig (`addTranslateC`).
const lua = @import("lua_c");
const callbacks_lua = @embedFile("callbacks.lua");
const stdlib_lua = @embedFile("stdlib.lua");

pub const Script = struct {
    state: *lua.lua_State,
    core: *Core,
    last_error: ?[]u8 = null,

    /// Creates a Lua state, opens standard libraries and registers the `emu`
    /// table. The core is borrowed and must outlive the script.
    pub fn init(core: *Core) !Script {
        const vm = lua.luaL_newstate() orelse return error.LuaInitFailed;
        errdefer lua.lua_close(vm);
        lua.luaL_openlibs(vm);
        lua.lua_pushlightuserdata(vm, core);
        lua.lua_setfield(vm, lua.LUA_REGISTRYINDEX, "miyu.core");
        var self: Script = .{ .state = vm, .core = core };
        self.registerEmu();
        self.load(callbacks_lua, "=miyu_callbacks") catch {
            self.clearError();
            return error.LuaInitFailed;
        };
        self.load(stdlib_lua, "=miyu_stdlib") catch {
            self.clearError();
            return error.LuaInitFailed;
        };
        return self;
    }

    pub fn deinit(self: *Script) void {
        if (self.last_error) |message| std.heap.c_allocator.free(message);
        lua.lua_close(self.state);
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
        if (lua.lua_gettop(self.state) > base_top) {
            if (lua.lua_tolstring(self.state, -1, &length)) |text| {
                self.last_error = std.heap.c_allocator.dupe(u8, text[0..length]) catch null;
            }
        }
        lua.lua_settop(self.state, base_top);
        return error.LuaError;
    }

    /// Compiles and runs a Lua chunk; top-level errors give `error.LuaError` with
    /// details in `lastError()`.
    pub fn load(self: *Script, source: []const u8, name: []const u8) !void {
        self.clearError();
        const top = lua.lua_gettop(self.state);
        _ = name;
        const status = lua.luaL_loadbufferx(self.state, source.ptr, source.len, null, null);
        if (status != lua.LUA_OK) return self.fail(top);
        if (lua.lua_pcallk(self.state, 0, 0, 0, 0, null) != lua.LUA_OK) return self.fail(top);
        lua.lua_settop(self.state, top);
    }

    /// Resets the emulated machine and then dispatches the `reset` callback
    /// event. This is the host-facing equivalent of `emu:reset()`, which also
    /// dispatches `reset` after a successful reset.
    pub fn reset(self: *Script, now: i64) !void {
        try self.core.reset(std.heap.c_allocator, now);
        try self.dispatch("reset");
    }

    /// Dispatches a named callbacks-manager event to Lua callbacks. Hosts can
    /// use this for events they observe (for example `reset` after resetting
    /// the Core); `frame()` remains the convenience frame hook.
    pub fn dispatch(self: *Script, event: []const u8) !void {
        self.clearError();
        const top = lua.lua_gettop(self.state);
        _ = lua.lua_getglobal(self.state, "__miyu_dispatch_event");
        if (lua.lua_type(self.state, -1) != lua.LUA_TFUNCTION) {
            lua.lua_settop(self.state, top);
            return;
        }
        _ = lua.lua_pushlstring(self.state, event.ptr, event.len);
        if (lua.lua_pcallk(self.state, 1, 0, 0, 0, null) != lua.LUA_OK) return self.fail(top);
        lua.lua_settop(self.state, top);
    }

    /// Dispatches the `frame` callback manager event, then calls the global
    /// `on_frame` if defined. Hosts normally invoke this after `Core.runFrame`.
    pub fn frame(self: *Script) !void {
        self.clearError();
        const top = lua.lua_gettop(self.state);
        _ = lua.lua_getglobal(self.state, "__miyu_frame_hook");
        if (lua.lua_type(self.state, -1) != lua.LUA_TFUNCTION) {
            lua.lua_settop(self.state, top);
            return;
        }
        if (lua.lua_pcallk(self.state, 0, 0, 0, 0, null) != lua.LUA_OK) return self.fail(top);
        lua.lua_settop(self.state, top);
    }

    fn registerEmu(self: *Script) void {
        lua.lua_createtable(self.state, 0, 10);
        const functions = .{
            .{ "read8", luaRead8 },                     .{ "read16", luaRead16 },                   .{ "read32", luaRead32 },
            .{ "busRead8", luaRead8 },                  .{ "busRead16", luaRead16 },                .{ "busRead32", luaRead32 },
            .{ "write8", luaWrite8 },                   .{ "write16", luaWrite16 },                 .{ "write32", luaWrite32 },
            .{ "busWrite8", luaWrite8 },                .{ "busWrite16", luaWrite16 },              .{ "busWrite32", luaWrite32 },
            .{ "pc", luaPc },                           .{ "setKeys", luaSetKeys },                 .{ "cycles", luaCycles },
            .{ "addKeys", luaAddKeys },                 .{ "clearKeys", luaClearKeys },             .{ "addKey", luaAddKey },
            .{ "clearKey", luaClearKey },               .{ "getKey", luaGetKey },                   .{ "getKeys", luaGetKeys },
            .{ "readRange", luaReadRange },             .{ "runFrame", luaRunFrame },               .{ "step", luaStep },
            .{ "platform", luaPlatform },               .{ "frameCounter", luaFrameCounter },       .{ "frameCycles", luaFrameCycles },
            .{ "currentFrame", luaFrameCounter },       .{ "currentCycle", luaCycles },             .{ "frequency", luaFrequency },
            .{ "romSize", luaRomSize },                 .{ "getGameTitle", luaGameTitle },          .{ "getGameCode", luaGameCode },
            .{ "saveStateBuffer", luaSaveStateBuffer }, .{ "loadStateBuffer", luaLoadStateBuffer }, .{ "getSaveData", luaGetSaveData },
            .{ "setSaveData", luaSetSaveData },         .{ "readRegister", luaReadRegister },       .{ "writeRegister", luaWriteRegister },
            .{ "checksum", luaChecksum },               .{ "reset", luaReset },
        };
        inline for (functions) |function| {
            lua.lua_pushcclosure(self.state, function[1], 0);
            lua.lua_setfield(self.state, -2, function[0]);
        }
        lua.lua_createtable(self.state, 0, 12);
        const domains: []const script_memory.Domain = switch (self.core.*) {
            .gb => &script_memory.gb_domains,
            .gba => &script_memory.gba_domains,
        };
        for (domains) |id| {
            if (script_memory.info(self.core, id) == null) continue;
            self.pushDomain(id);
        }
        lua.lua_setfield(self.state, -2, "memory");
        lua.lua_setglobal(self.state, "emu");
    }

    fn pushDomain(self: *Script, id: script_memory.Domain) void {
        const vm = self.state;
        lua.lua_createtable(vm, 0, 11);
        const functions = .{
            .{ "read8", memRead8 },         .{ "read16", memRead16 }, .{ "read32", memRead32 },
            .{ "readRange", memReadRange }, .{ "write8", memWrite8 }, .{ "write16", memWrite16 },
            .{ "write32", memWrite32 },     .{ "base", memBase },     .{ "bound", memBound },
            .{ "size", memSize },           .{ "name", memName },
        };
        inline for (functions) |function| {
            lua.lua_pushinteger(vm, @intCast(@backingInt(id)));
            lua.lua_pushcclosure(vm, function[1], 1);
            lua.lua_setfield(vm, -2, function[0]);
        }
        lua.lua_setfield(vm, -2, script_memory.tableKey(id));
    }

    fn callbackCore(vm: *lua.lua_State) *Core {
        _ = lua.lua_getfield(vm, lua.LUA_REGISTRYINDEX, "miyu.core");
        const pointer = lua.lua_touserdata(vm, -1).?;
        lua.lua_settop(vm, -2);
        return @ptrCast(@alignCast(pointer));
    }

    fn argBase(vm: *lua.lua_State) c_int {
        return if (lua.lua_type(vm, 1) == lua.LUA_TTABLE) 2 else 1;
    }

    fn argAddress(vm: *lua.lua_State, base: c_int) u32 {
        const value = lua.lua_tointegerx(vm, base, null);
        return @truncate(@as(u64, @bitCast(value)));
    }

    fn luaRead8(vm: ?*lua.lua_State) callconv(.c) c_int {
        const state = vm.?;
        var debugger = Debugger.init(callbackCore(state));
        lua.lua_pushinteger(state, debugger.peek(argAddress(state, argBase(state))));
        return 1;
    }

    fn readWide(state: *lua.lua_State, comptime bytes: u8) c_int {
        var debugger = Debugger.init(callbackCore(state));
        const address = argAddress(state, argBase(state));
        var value: u32 = 0;
        for (0..bytes) |i| value |= @as(u32, debugger.peek(address +% @as(u32, @intCast(i)))) << @intCast(i * 8);
        lua.lua_pushinteger(state, value);
        return 1;
    }

    fn luaRead16(vm: ?*lua.lua_State) callconv(.c) c_int {
        return readWide(vm.?, 2);
    }

    fn luaRead32(vm: ?*lua.lua_State) callconv(.c) c_int {
        return readWide(vm.?, 4);
    }

    fn writeWide(state: *lua.lua_State, comptime bytes: u8) c_int {
        var debugger = Debugger.init(callbackCore(state));
        const base = argBase(state);
        const address = argAddress(state, base);
        const value: u64 = @bitCast(lua.lua_tointegerx(state, base + 1, null));
        for (0..bytes) |i| debugger.poke(address +% @as(u32, @intCast(i)), @truncate(value >> @intCast(i * 8)));
        return 0;
    }

    fn luaWrite8(vm: ?*lua.lua_State) callconv(.c) c_int {
        return writeWide(vm.?, 1);
    }

    fn luaWrite16(vm: ?*lua.lua_State) callconv(.c) c_int {
        return writeWide(vm.?, 2);
    }

    fn luaWrite32(vm: ?*lua.lua_State) callconv(.c) c_int {
        return writeWide(vm.?, 4);
    }

    fn luaPc(vm: ?*lua.lua_State) callconv(.c) c_int {
        const state = vm.?;
        const core = callbackCore(state);
        lua.lua_pushinteger(state, core.pc());
        return 1;
    }

    fn luaSetKeys(vm: ?*lua.lua_State) callconv(.c) c_int {
        const state = vm.?;
        const core = callbackCore(state);
        core.setKeys(@truncate(@as(u64, @bitCast(lua.lua_tointegerx(state, argBase(state), null)))));
        return 0;
    }

    fn luaCycles(vm: ?*lua.lua_State) callconv(.c) c_int {
        const state = vm.?;
        const core = callbackCore(state);
        const cycles: i64 = @intCast(switch (core.*) {
            inline else => |*machine| machine.cycles,
        });
        lua.lua_pushinteger(state, cycles);
        return 1;
    }

    fn luaReadRange(vm: ?*lua.lua_State) callconv(.c) c_int {
        const state = vm.?;
        const base = argBase(state);
        const address = argAddress(state, base);
        const length_value = lua.lua_tointegerx(state, base + 1, null);
        if (length_value <= 0 or length_value > 16 * 1024 * 1024) {
            _ = lua.lua_pushlstring(state, "", 0);
            return 1;
        }
        const length: usize = @intCast(length_value);
        const buffer = std.heap.c_allocator.alloc(u8, length) catch return 0;
        defer std.heap.c_allocator.free(buffer);
        var debugger = Debugger.init(callbackCore(state));
        for (buffer, 0..) |*byte, i| byte.* = debugger.peek(address +% @as(u32, @intCast(i)));
        _ = lua.lua_pushlstring(state, buffer.ptr, length);
        return 1;
    }

    fn luaRunFrame(vm: ?*lua.lua_State) callconv(.c) c_int {
        const state = vm.?;
        _ = callbackCore(state).runFrame() catch return 0;
        return 0;
    }

    fn luaStep(vm: ?*lua.lua_State) callconv(.c) c_int {
        const state = vm.?;
        _ = callbackCore(state).step() catch return 0;
        return 0;
    }

    fn domainId(vm: *lua.lua_State) script_memory.Domain {
        const raw = lua.lua_tointegerx(vm, lua.LUA_REGISTRYINDEX - 1, null);
        return @fromBackingInt(@intCast(@as(u8, @intCast(raw))));
    }

    fn memRead8(vm: ?*lua.lua_State) callconv(.c) c_int {
        const state = vm.?;
        const value = script_memory.read8(callbackCore(state), domainId(state), argAddress(state, argBase(state)));
        lua.lua_pushinteger(state, value);
        return 1;
    }

    fn memReadWide(state: *lua.lua_State, comptime bytes: u8) c_int {
        const id = domainId(state);
        const core = callbackCore(state);
        const address = argAddress(state, argBase(state));
        var value: u32 = 0;
        for (0..bytes) |i| value |= @as(u32, script_memory.read8(core, id, address +% @as(u32, @intCast(i)))) << @intCast(i * 8);
        lua.lua_pushinteger(state, value);
        return 1;
    }

    fn memRead16(vm: ?*lua.lua_State) callconv(.c) c_int {
        return memReadWide(vm.?, 2);
    }
    fn memRead32(vm: ?*lua.lua_State) callconv(.c) c_int {
        return memReadWide(vm.?, 4);
    }

    fn memReadRange(vm: ?*lua.lua_State) callconv(.c) c_int {
        const state = vm.?;
        const id = domainId(state);
        const base = argBase(state);
        const address = argAddress(state, base);
        const length_value = lua.lua_tointegerx(state, base + 1, null);
        if (length_value <= 0 or length_value > 16 * 1024 * 1024) {
            _ = lua.lua_pushlstring(state, "", 0);
            return 1;
        }
        const length: usize = @intCast(length_value);
        const buffer = std.heap.c_allocator.alloc(u8, length) catch return 0;
        defer std.heap.c_allocator.free(buffer);
        const core = callbackCore(state);
        for (buffer, 0..) |*byte, i| byte.* = script_memory.read8(core, id, address +% @as(u32, @intCast(i)));
        _ = lua.lua_pushlstring(state, buffer.ptr, length);
        return 1;
    }

    fn memWriteWide(state: *lua.lua_State, comptime bytes: u8) c_int {
        const id = domainId(state);
        const core = callbackCore(state);
        const base = argBase(state);
        const address = argAddress(state, base);
        const value: u64 = @bitCast(lua.lua_tointegerx(state, base + 1, null));
        for (0..bytes) |i| script_memory.write8(core, id, address +% @as(u32, @intCast(i)), @truncate(value >> @intCast(i * 8)));
        return 0;
    }
    fn memWrite8(vm: ?*lua.lua_State) callconv(.c) c_int {
        return memWriteWide(vm.?, 1);
    }
    fn memWrite16(vm: ?*lua.lua_State) callconv(.c) c_int {
        return memWriteWide(vm.?, 2);
    }
    fn memWrite32(vm: ?*lua.lua_State) callconv(.c) c_int {
        return memWriteWide(vm.?, 4);
    }

    fn memInfo(state: *lua.lua_State) ?script_memory.Info {
        return script_memory.info(callbackCore(state), domainId(state));
    }
    fn memBase(vm: ?*lua.lua_State) callconv(.c) c_int {
        lua.lua_pushinteger(vm.?, (memInfo(vm.?) orelse return 1).base);
        return 1;
    }
    fn memBound(vm: ?*lua.lua_State) callconv(.c) c_int {
        lua.lua_pushinteger(vm.?, (memInfo(vm.?) orelse return 1).bound);
        return 1;
    }
    fn memSize(vm: ?*lua.lua_State) callconv(.c) c_int {
        lua.lua_pushinteger(vm.?, (memInfo(vm.?) orelse return 1).size);
        return 1;
    }
    fn memName(vm: ?*lua.lua_State) callconv(.c) c_int {
        const state = vm.?;
        const name = (memInfo(state) orelse return 0).name;
        _ = lua.lua_pushlstring(state, name.ptr, name.len);
        return 1;
    }

    /// Returns a binary snapshot string, or nil when allocation fails.
    fn luaSaveStateBuffer(vm_state: ?*lua.lua_State) callconv(.c) c_int {
        const vm = vm_state.?;
        const core = callbackCore(vm);
        const bytes = core.saveState(std.heap.c_allocator) catch return 0;
        defer std.heap.c_allocator.free(bytes);
        _ = lua.lua_pushlstring(vm, bytes.ptr, bytes.len);
        return 1;
    }

    /// Loads a snapshot passed as a Lua string; returns true or false.
    fn luaLoadStateBuffer(vm_state: ?*lua.lua_State) callconv(.c) c_int {
        const vm = vm_state.?;
        const base = argBase(vm);
        var length: usize = 0;
        const data = lua.lua_tolstring(vm, base, &length) orelse {
            lua.lua_pushboolean(vm, 0);
            return 1;
        };
        const ok = blk: {
            callbackCore(vm).loadState(std.heap.c_allocator, data[0..length]) catch break :blk false;
            break :blk true;
        };
        lua.lua_pushboolean(vm, @intFromBool(ok));
        return 1;
    }

    /// Returns battery bytes. The optional second argument is Unix seconds for
    /// RTC cartridges (defaults to 0).
    fn luaGetSaveData(vm_state: ?*lua.lua_State) callconv(.c) c_int {
        const vm = vm_state.?;
        const core = callbackCore(vm);
        const size = core.saveSize();
        const bytes = std.heap.c_allocator.alloc(u8, size) catch return 0;
        defer std.heap.c_allocator.free(bytes);
        const now: i64 = @intCast(lua.lua_tointegerx(vm, argBase(vm) + 1, null));
        core.writeSave(bytes, now) catch return 0;
        _ = lua.lua_pushlstring(vm, bytes.ptr, bytes.len);
        return 1;
    }

    /// Applies battery bytes. Optional second argument is Unix seconds for RTC
    /// cartridges (defaults to 0). Returns true on success, false on size error.
    fn luaSetSaveData(vm_state: ?*lua.lua_State) callconv(.c) c_int {
        const vm = vm_state.?;
        const base = argBase(vm);
        var length: usize = 0;
        const data = lua.lua_tolstring(vm, base, &length) orelse {
            lua.lua_pushboolean(vm, 0);
            return 1;
        };
        const now: i64 = @intCast(lua.lua_tointegerx(vm, base + 1, null));
        const ok = blk: {
            callbackCore(vm).loadSave(data[0..length], now) catch break :blk false;
            break :blk true;
        };
        lua.lua_pushboolean(vm, @intFromBool(ok));
        return 1;
    }

    fn registerName(vm: *lua.lua_State) ?[]const u8 {
        var length: usize = 0;
        const pointer = lua.lua_tolstring(vm, argBase(vm), &length) orelse return null;
        return pointer[0..length];
    }

    fn luaReadRegister(vm_state: ?*lua.lua_State) callconv(.c) c_int {
        const vm = vm_state.?;
        const name = registerName(vm) orelse {
            lua.lua_pushnil(vm);
            return 1;
        };
        const debugger = Debugger.init(callbackCore(vm));
        const value = debugger.readRegister(name) orelse {
            lua.lua_pushnil(vm);
            return 1;
        };
        lua.lua_pushinteger(vm, value);
        return 1;
    }

    fn luaWriteRegister(vm_state: ?*lua.lua_State) callconv(.c) c_int {
        const vm = vm_state.?;
        const base = argBase(vm);
        var length: usize = 0;
        const name_pointer = lua.lua_tolstring(vm, base, &length) orelse {
            lua.lua_pushboolean(vm, 0);
            return 1;
        };
        const value: i32 = @truncate(lua.lua_tointegerx(vm, base + 1, null));
        var debugger = Debugger.init(callbackCore(vm));
        lua.lua_pushboolean(vm, @intFromBool(debugger.writeRegister(name_pointer[0..length], value)));
        return 1;
    }

    /// CRC32 (type 0, big-endian bytes), MD5 (1) or SHA1 (2) of the ROM image.
    fn luaChecksum(vm_state: ?*lua.lua_State) callconv(.c) c_int {
        const vm = vm_state.?;
        const core = callbackCore(vm);
        const rom = switch (core.*) {
            .gb => |*m| m.bus.rom,
            .gba => |*m| m.bus.rom,
        };
        const kind = lua.lua_tointegerx(vm, argBase(vm), null);
        switch (kind) {
            0 => {
                var digest: [4]u8 = undefined;
                std.mem.writeInt(u32, &digest, std.hash.crc.@"CRC-32/ISO-HDLC".hash(rom), .big);
                _ = lua.lua_pushlstring(vm, &digest, digest.len);
            },
            1 => {
                var digest: [std.crypto.hash.Md5.digest_length]u8 = undefined;
                std.crypto.hash.Md5.hash(rom, &digest, .{});
                _ = lua.lua_pushlstring(vm, &digest, digest.len);
            },
            2 => {
                var digest: [std.crypto.hash.Sha1.digest_length]u8 = undefined;
                std.crypto.hash.Sha1.hash(rom, &digest, .{});
                _ = lua.lua_pushlstring(vm, &digest, digest.len);
            },
            else => lua.lua_pushnil(vm),
        }
        return 1;
    }

    /// Resets the machine while preserving battery data, then dispatches the
    /// `reset` callbacks-manager event (like mGBA's `_mScriptCoreAdapterReset`).
    /// The optional argument is the Unix timestamp used for RTC battery
    /// trailers (default 0). Returns false without dispatching when Core.reset
    /// fails; callback errors are contained by the callbacks manager's own
    /// protected dispatch (they are reported and do not abort the reset).
    fn luaReset(vm_state: ?*lua.lua_State) callconv(.c) c_int {
        const vm = vm_state.?;
        const now: i64 = @intCast(lua.lua_tointegerx(vm, argBase(vm), null));
        const ok = blk: {
            callbackCore(vm).reset(std.heap.c_allocator, now) catch break :blk false;
            Dispatch: {
                const top = lua.lua_gettop(vm);
                _ = lua.lua_getglobal(vm, "__miyu_dispatch_event");
                if (lua.lua_type(vm, -1) != lua.LUA_TFUNCTION) {
                    lua.lua_settop(vm, top);
                    break :Dispatch;
                }
                _ = lua.lua_pushlstring(vm, "reset", 5);
                if (lua.lua_pcallk(vm, 1, 0, 0, 0, null) != lua.LUA_OK) {
                    // Never leave the error object on the stack: return false.
                    lua.lua_settop(vm, top);
                    break :blk false;
                }
                lua.lua_settop(vm, top);
            }
            break :blk true;
        };
        lua.lua_pushboolean(vm, @intFromBool(ok));
        return 1;
    }

    fn frameCycles(core: *const Core) u64 {
        return switch (core.*) {
            .gb => 70224,
            .gba => 280896,
        };
    }

    fn luaPlatform(vm: ?*lua.lua_State) callconv(.c) c_int {
        const state = vm.?;
        lua.lua_pushinteger(state, if (callbackCore(state).* == .gba) 0 else 1);
        return 1;
    }

    fn luaFrameCounter(vm: ?*lua.lua_State) callconv(.c) c_int {
        const state = vm.?;
        const core = callbackCore(state);
        const cycles = switch (core.*) {
            inline else => |*m| m.cycles,
        };
        lua.lua_pushinteger(state, @intCast(cycles / frameCycles(core)));
        return 1;
    }

    fn luaFrameCycles(vm: ?*lua.lua_State) callconv(.c) c_int {
        const state = vm.?;
        lua.lua_pushinteger(state, @intCast(frameCycles(callbackCore(state))));
        return 1;
    }

    fn luaFrequency(vm: ?*lua.lua_State) callconv(.c) c_int {
        const state = vm.?;
        lua.lua_pushinteger(state, if (callbackCore(state).* == .gba) 16777216 else 4194304);
        return 1;
    }

    fn luaRomSize(vm: ?*lua.lua_State) callconv(.c) c_int {
        const state = vm.?;
        const size: u64 = switch (callbackCore(state).*) {
            .gb => |*m| m.bus.rom.len,
            .gba => |*m| m.bus.rom.len,
        };
        lua.lua_pushinteger(state, @intCast(size));
        return 1;
    }

    fn trimNul(bytes: []const u8) []const u8 {
        const end = std.mem.indexOfScalar(u8, bytes, 0) orelse bytes.len;
        return bytes[0..end];
    }

    fn gameTitle(core: *const Core) []const u8 {
        return switch (core.*) {
            .gba => |*m| blk: {
                const rom = m.bus.rom;
                if (rom.len < 0xac) break :blk "";
                break :blk trimNul(rom[0xa0..0xac]);
            },
            .gb => |*m| blk: {
                const rom = m.bus.rom;
                if (rom.len < 0x14c) break :blk "";
                if (rom[0x14b] == 0x33) break :blk trimNul(rom[0x134..0x13f]);
                break :blk trimNul(rom[0x134..0x144]);
            },
        };
    }

    fn gameCode(core: *const Core) []const u8 {
        return switch (core.*) {
            .gba => |*m| blk: {
                const rom = m.bus.rom;
                if (rom.len < 0xb0) break :blk "";
                break :blk trimNul(rom[0xac..0xb0]);
            },
            .gb => |*m| blk: {
                const rom = m.bus.rom;
                if (rom.len < 0x143 or rom[0x14b] != 0x33) break :blk "";
                break :blk trimNul(rom[0x13f..0x143]);
            },
        };
    }

    fn pushBytes(state: *lua.lua_State, bytes: []const u8) c_int {
        _ = lua.lua_pushlstring(state, bytes.ptr, bytes.len);
        return 1;
    }

    fn luaGameTitle(vm: ?*lua.lua_State) callconv(.c) c_int {
        const state = vm.?;
        return pushBytes(state, gameTitle(callbackCore(state)));
    }

    fn luaGameCode(vm: ?*lua.lua_State) callconv(.c) c_int {
        const state = vm.?;
        return pushBytes(state, gameCode(callbackCore(state)));
    }

    fn luaGetKeys(vm: ?*lua.lua_State) callconv(.c) c_int {
        const state = vm.?;
        lua.lua_pushinteger(state, callbackCore(state).keys());
        return 1;
    }

    fn keyMask(state: *lua.lua_State) u16 {
        const value = lua.lua_tointegerx(state, argBase(state), null);
        return @truncate(@as(u64, @bitCast(value)));
    }

    fn luaAddKeys(vm: ?*lua.lua_State) callconv(.c) c_int {
        const state = vm.?;
        const core = callbackCore(state);
        core.setKeys((core.keys() | keyMask(state)) & 0x3ff);
        return 0;
    }

    fn luaClearKeys(vm: ?*lua.lua_State) callconv(.c) c_int {
        const state = vm.?;
        const core = callbackCore(state);
        core.setKeys(core.keys() & ~keyMask(state));
        return 0;
    }

    fn keyBit(state: *lua.lua_State) u16 {
        const index = lua.lua_tointegerx(state, argBase(state), null);
        if (index < 0 or index >= 10) return 0;
        return @as(u16, 1) << @intCast(index);
    }

    fn luaAddKey(vm: ?*lua.lua_State) callconv(.c) c_int {
        const state = vm.?;
        const core = callbackCore(state);
        core.setKeys((core.keys() | keyBit(state)) & 0x3ff);
        return 0;
    }

    fn luaClearKey(vm: ?*lua.lua_State) callconv(.c) c_int {
        const state = vm.?;
        const core = callbackCore(state);
        core.setKeys(core.keys() & ~keyBit(state));
        return 0;
    }

    fn luaGetKey(vm: ?*lua.lua_State) callconv(.c) c_int {
        const state = vm.?;
        const bit = keyBit(state);
        lua.lua_pushinteger(state, if (bit != 0 and callbackCore(state).keys() & bit != 0) 1 else 0);
        return 1;
    }
};

const testing = std.testing;

/// Runs a test chunk and prints the captured Lua error on failure so assertion
/// failures identify the offending chunk and line.
fn expectLua(script: *Script, source: []const u8, name: []const u8) !void {
    script.load(source, name) catch |err| {
        std.debug.print("Lua chunk '{s}' failed: {s}\n", .{ name, script.lastError() orelse @errorName(err) });
        return err;
    };
}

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

test "Lua emu metadata and key APIs for GBA" {
    var rom: [0x200]u8 = @splat(0);
    @memcpy(rom[0xa0..0xac], "MIYU TEST\x00\x00\x00");
    @memcpy(rom[0xac..0xb0], "YMUE");
    var core = try Core.init(.gba, &rom);
    var script = try Script.init(&core);
    defer script.deinit();
    try script.load(
        "assert(emu:platform() == 0)\n" ++
            "assert(emu:frameCycles() == 280896)\n" ++
            "assert(emu:frequency() == 16777216)\n" ++
            "assert(emu:romSize() == 0x200)\n" ++
            "assert(emu:getGameTitle() == 'MIYU TEST')\n" ++
            "assert(emu:getGameCode() == 'YMUE')\n" ++
            "assert(emu:frameCounter() == 0)\n" ++
            "assert(emu:getKeys() == 0)\n" ++
            "emu:addKeys(0x101); assert(emu:getKeys() == 0x101)\n" ++
            "assert(emu:getKey(0) == 1 and emu:getKey(8) == 1 and emu:getKey(1) == 0)\n" ++
            "emu:clearKey(0); assert(emu:getKeys() == 0x100)\n" ++
            "emu:addKey(1); assert(emu:getKeys() == 0x102)\n" ++
            "emu:clearKeys(0x100); assert(emu:getKeys() == 0x2)\n" ++
            "emu:setKeys(0x3ff); assert(emu:getKeys() == 0x3ff)\n" ++
            "emu:busWrite8(0x02000000, 0x5a); assert(emu:busRead8(0x02000000) == 0x5a)\n" ++
            "emu:runFrame(); assert(emu:frameCounter() == 1)\n",
        "gba_metadata",
    );
    try testing.expectEqual(@as(u8, 0x5a), core.gba.bus.ewram[0]);
    try testing.expectEqual(@as(u16, 0x3ff), core.keys());
}

test "Lua emu metadata and game info for GB" {
    var rom: [0x150]u8 = @splat(0);
    @memcpy(rom[0x134..0x13f], "POKEMON\x00\x00\x00\x00");
    @memcpy(rom[0x13f..0x143], "MIYU");
    rom[0x14b] = 0x33;
    var core = try Core.init(.gb, &rom);
    var script = try Script.init(&core);
    defer script.deinit();
    try script.load(
        "assert(emu:platform() == 1)\n" ++
            "assert(emu:frameCycles() == 70224)\n" ++
            "assert(emu:frequency() == 4194304)\n" ++
            "assert(emu:romSize() == 0x150)\n" ++
            "assert(emu:getGameTitle() == 'POKEMON')\n" ++
            "assert(emu:getGameCode() == 'MIYU')\n" ++
            "emu:addKey(0); assert(emu:getKeys() == 1 and emu:getKey(0) == 1)\n" ++
            "emu:clearKey(0); assert(emu:getKeys() == 0 and emu:getKey(0) == 0)\n",
        "gb_metadata",
    );
}

test "Lua callbacks manager supports add, oneshot, remove and frame dispatch" {
    var rom: [0x150]u8 = @splat(0);
    var core = try Core.init(.gb, &rom);
    var script = try Script.init(&core);
    defer script.deinit();
    try script.load(
        "local n = 0\n" ++
            "callbacks:add('frame', function() n = n + 1; emu:write8(0xc000, n) end)\n" ++
            "callbacks:oneshot('frame', function() emu:write8(0xc001, emu:read8(0xc001) + 1) end)\n" ++
            "local gone = callbacks:add('frame', function() emu:write8(0xc002, 1) end)\n" ++
            "callbacks:remove(gone)\n" ++
            "callbacks:add('reset', function() emu:write8(0xc003, 9) end)\n",
        "callbacks_setup",
    );
    try script.frame();
    try testing.expectEqual(@as(u8, 1), core.gb.bus.read(0xc000));
    try testing.expectEqual(@as(u8, 1), core.gb.bus.read(0xc001));
    try testing.expectEqual(@as(u8, 0), core.gb.bus.read(0xc002));
    try script.dispatch("reset");
    try testing.expectEqual(@as(u8, 9), core.gb.bus.read(0xc003));
    try script.frame();
    try testing.expectEqual(@as(u8, 2), core.gb.bus.read(0xc000));
    try testing.expectEqual(@as(u8, 1), core.gb.bus.read(0xc001));
    try testing.expectEqual(@as(u8, 0), core.gb.bus.read(0xc002));
}

test "Lua state buffer round trips machine state and restores after mutation" {
    var rom: [0x150]u8 = @splat(0);
    var core = try Core.init(.gb, &rom);
    core.gb.bus.wram[0x100] = 0x34;
    var script = try Script.init(&core);
    defer script.deinit();
    try script.load(
        "local snap = emu:saveStateBuffer()\n" ++
            "assert(type(snap) == 'string' and #snap > 0)\n" ++
            "emu:write8(0xc100, 0x99)\n" ++
            "assert(emu:loadStateBuffer(snap) == true)\n" ++
            "assert(emu:read8(0xc100) == 0x34)\n" ++
            "assert(emu:loadStateBuffer('bad') == false)\n" ++
            "assert(emu:read16(0xc100) == 0x34)\n",
        "state_buffer",
    );
    try testing.expectEqual(@as(u8, 0x34), core.gb.bus.wram[0x100]);
}

test "Lua battery buffer returns and accepts GBA SRAM bytes" {
    var rom: [0x200]u8 = @splat(0);
    var core = try Core.init(.gba, &rom);
    core.gba.bus.save.kind = .sram;
    core.gba.bus.save.data[0] = 0x99;
    var script = try Script.init(&core);
    defer script.deinit();
    try script.load(
        "local data = emu:getSaveData(1700000000)\n" ++
            "assert(#data == 0x8000)\n" ++
            "assert(string.byte(data, 1) == 0x99)\n" ++
            "assert(emu:setSaveData(string.char(0x77) .. string.sub(data, 2), 1700000000) == true)\n" ++
            "assert(string.byte(emu:getSaveData(1700000000), 1) == 0x77)\n" ++
            "assert(emu:setSaveData('x', 0) == false)\n",
        "battery_buffer",
    );
    try testing.expectEqual(@as(u8, 0x77), core.gba.bus.save.data[0]);
}

test "Lua register APIs read and write GBA and GB CPU registers" {
    var gba_rom: [0x200]u8 = @splat(0);
    var gba_core = try Core.init(.gba, &gba_rom);
    var gba_script = try Script.init(&gba_core);
    defer gba_script.deinit();
    try gba_script.load(
        "assert(emu:readRegister('pc') == 0x08000000)\n" ++
            "assert(emu:writeRegister('r0', 0x12345678))\n" ++
            "assert(emu:readRegister('r0') == 0x12345678)\n" ++
            "assert(emu:writeRegister('sp', 0x03007f00))\n" ++
            "assert(emu:readRegister('sp') == 0x03007f00)\n" ++
            "assert(emu:readRegister('bogus') == nil and emu:writeRegister('bogus', 1) == false)\n",
        "gba_registers",
    );
    try testing.expectEqual(@as(u32, 0x12345678), gba_core.gba.cpu.r[0]);
    try testing.expectEqual(@as(u32, 0x03007f00), gba_core.gba.cpu.r[13]);
    var gb_rom: [0x150]u8 = @splat(0);
    var gb_core = try Core.init(.gb, &gb_rom);
    var gb_script = try Script.init(&gb_core);
    defer gb_script.deinit();
    try gb_script.load(
        "assert(emu:readRegister('a') == 1)\n" ++
            "assert(emu:writeRegister('bc', 0x1234))\n" ++
            "assert(emu:readRegister('b') == 0x12 and emu:readRegister('c') == 0x34)\n" ++
            "assert(emu:writeRegister('f', 0xff))\n" ++
            "assert(emu:readRegister('f') == 0xf0)\n" ++
            "assert(emu:writeRegister('a', 0x42))\n" ++
            "assert(emu:readRegister('af') == 0x42f0)\n",
        "gb_registers",
    );
    try testing.expectEqual(@as(u16, 0x1234), gb_core.gb.cpu.bc);
    try testing.expectEqual(@as(u8, 0x42), gb_core.gb.cpu.a);
}

test "Lua checksum supports CRC32, MD5 and SHA1" {
    var rom: [0x150]u8 = @splat(0);
    @memcpy(rom[0..3], "abc");
    var core = try Core.init(.gb, &rom);
    var script = try Script.init(&core);
    defer script.deinit();
    try script.load(
        "local function hex(s) return (s:gsub('.', function(c) return string.format('%02x', string.byte(c)) end)) end\n" ++
            "assert(hex(emu:checksum(0)) == '62d836cf')\n" ++
            "assert(hex(emu:checksum(1)) == 'b2e68e31d3e986dae8f36dc9db97aaf0')\n" ++
            "assert(hex(emu:checksum(2)) == '7d7bc6d782a9e26fa73fff0dc283d99ba882f6d6')\n" ++
            "assert(emu:checksum(3) == nil)\n",
        "checksums",
    );
}

test "Lua reset clears GBA working state, keeps SRAM and dispatches host event" {
    var rom: [0x200]u8 = @splat(0);
    var core = try Core.init(.gba, &rom);
    core.gba.bus.save.kind = .sram;
    core.gba.bus.save.data[0] = 0x99;
    core.gba.bus.ewram[0] = 0x55;
    core.gba.cpu.r[0] = 0x1234;
    var script = try Script.init(&core);
    defer script.deinit();
    try script.load(
        "assert(emu:reset(1700000000) == true)\n" ++
            "assert(emu:pc() == 0x08000000)\n" ++
            "assert(emu:read8(0x02000000) == 0)\n" ++
            "assert(string.byte(emu:getSaveData(1700000000), 1) == 0x99)\n" ++
            "callbacks:add('reset', function() emu:write8(0x02000000, 0x42) end)\n",
        "gba_reset",
    );
    try testing.expectEqual(@as(u8, 0), core.gba.bus.ewram[0]);
    try script.reset(1700000000);
    try testing.expectEqual(@as(u8, 0x42), core.gba.bus.ewram[0]);
    try testing.expectEqual(@as(u32, 0x08000000), core.pc());
}

test "Lua reset restores GB post-boot state while keeping battery RAM" {
    var rom: [0x150]u8 = @splat(0);
    rom[0x147] = 0x03; // MBC1+RAM so the fresh reset keeps a battery window
    var core = try Core.init(.gb, &rom);
    core.gb.bus.sram[0] = 0x99;
    core.gb.bus.wram[0] = 0x55;
    core.gb.cpu.pc = 0x123;
    var script = try Script.init(&core);
    defer script.deinit();
    try script.load(
        "assert(emu:reset(1700000000) == true)\n" ++
            "assert(emu:pc() == 0x100)\n" ++
            "assert(emu:read8(0xc000) == 0)\n" ++
            "assert(emu.memory.sram:read8(0) == 0x99)\n",
        "gb_reset",
    );
    try testing.expectEqual(@as(u16, 0x100), core.gb.cpu.pc);
    try testing.expectEqual(@as(u8, 0x99), core.gb.bus.sram[0]);
}

test "Lua memory exposes 64K Flash saves through the mGBA sram domain" {
    var rom: [0x200]u8 = @splat(0);
    var core = try Core.init(.gba, &rom);
    core.gba.bus.save.kind = .flash64;
    core.gba.bus.save.data[0] = 0x99;
    var script = try Script.init(&core);
    defer script.deinit();
    try expectLua(
        &script,
        "assert(emu.memory.sram ~= nil and emu.memory.flash ~= nil)\n" ++
            "for _, d in ipairs({emu.memory.sram, emu.memory.flash}) do\n" ++
            "  assert(d:name() == 'Flash')\n" ++
            "  assert(d:base() == 0x0e000000)\n" ++
            "  assert(d:bound() == 0x0e010000)\n" ++
            "  assert(d:size() == 0x10000)\n" ++
            "end\n" ++
            "assert(emu.memory.eeprom == nil)\n" ++
            "assert(emu.memory.sram:read8(0) == 0x99)\n" ++
            "emu.memory.sram:write8(1, 0x5a)\n" ++
            "assert(emu.memory.flash:read8(1) == 0x5a)\n" ++
            "emu.memory.flash:write16(2, 0x1234)\n" ++
            "assert(emu.memory.sram:read16(2) == 0x1234)\n" ++
            "assert(emu.memory.sram:readRange(0, 4) == string.char(0x99, 0x5a, 0x34, 0x12))\n" ++
            "emu.memory.sram:write8(0x10000, 0x77)\n" ++
            "assert(emu.memory.sram:read8(0) == 0x77)\n" ++
            "assert(emu.memory.sram:read8(0x10001) == 0x5a)\n",
        "flash64_sram_alias",
    );
    try testing.expectEqual(@as(u8, 0x77), core.gba.bus.save.data[0]);
    try testing.expectEqual(@as(u8, 0x5a), core.gba.bus.save.data[1]);
    try testing.expectEqual(@as(u8, 0x34), core.gba.bus.save.data[2]);
    try testing.expectEqual(@as(u8, 0x12), core.gba.bus.save.data[3]);
}

test "Lua memory exposes 128K Flash with mGBA block metadata and banked window" {
    var rom: [0x200]u8 = @splat(0);
    var core = try Core.init(.gba, &rom);
    core.gba.bus.save.kind = .flash128;
    core.gba.bus.save.data[0] = 0x11;
    core.gba.bus.save.data[0x10000] = 0x22;
    var script = try Script.init(&core);
    defer script.deinit();
    try expectLua(
        &script,
        "assert(emu.memory.sram ~= nil and emu.memory.flash ~= nil)\n" ++
            "for _, d in ipairs({emu.memory.sram, emu.memory.flash}) do\n" ++
            "  assert(d:name() == 'Flash')\n" ++
            "  assert(d:base() == 0x0e000000)\n" ++
            "  assert(d:bound() == 0x0e010000)\n" ++
            "  assert(d:size() == 0x20000)\n" ++
            "end\n" ++
            "assert(emu.memory.sram:read8(0) == 0x11)\n" ++
            "assert(emu.memory.sram:read8(0x10000) == 0x11)\n" ++
            "emu.memory.sram:write8(0x20, 0x33)\n" ++
            "assert(emu.memory.flash:read8(0x20) == 0x33)\n" ++
            "assert(emu.memory.flash:read8(0x10020) == 0x33)\n",
        "flash128_sram_alias",
    );
    try testing.expectEqual(@as(u8, 0x33), core.gba.bus.save.data[0x20]);
    try testing.expectEqual(@as(u8, 0x22), core.gba.bus.save.data[0x10000]);
    // The 128K part's upper bank is selected by command, and the domain view
    // follows the banked 64K window just like mGBA's raw GBA view.
    core.gba.bus.save.bank = 0x10000;
    try expectLua(
        &script,
        "assert(emu.memory.sram:read8(0) == 0x22)\n" ++
            "assert(emu.memory.flash:read8(0) == 0x22)\n" ++
            "emu.memory.sram:write8(1, 0x44)\n" ++
            "assert(emu.memory.sram:read8(1) == 0x44)\n" ++
            "assert(emu.memory.sram:read8(0x10001) == 0x44)\n",
        "flash128_bank",
    );
    try testing.expectEqual(@as(u8, 0x44), core.gba.bus.save.data[0x10001]);
    try testing.expectEqual(@as(u8, 0xff), core.gba.bus.save.data[1]);
}

test "Lua memory withholds sram for EEPROM and empty saves and keeps SRAM naming" {
    var rom: [0x200]u8 = @splat(0);
    var core = try Core.init(.gba, &rom);
    {
        core.gba.bus.save.kind = .sram;
        core.gba.bus.save.data[0] = 0x99;
        var script = try Script.init(&core);
        defer script.deinit();
        try expectLua(
            &script,
            "assert(emu.memory.sram ~= nil and emu.memory.flash == nil and emu.memory.eeprom == nil)\n" ++
                "assert(emu.memory.sram:name() == 'SRAM' and emu.memory.sram:base() == 0x0e000000)\n" ++
                "assert(emu.memory.sram:bound() == 0x0e008000 and emu.memory.sram:size() == 0x8000)\n" ++
                "assert(emu.memory.sram:read8(0) == 0x99)\n",
            "sram_only",
        );
    }
    {
        core.gba.bus.save.kind = .eeprom512;
        core.gba.bus.save.data[0] = 0x66;
        core.gba.bus.save.data[1] = 0xff;
        var script = try Script.init(&core);
        defer script.deinit();
        try expectLua(
            &script,
            "assert(emu.memory.sram == nil and emu.memory.flash == nil)\n" ++
                "assert(emu.memory.eeprom ~= nil and emu.memory.eeprom:name() == 'EEPROM')\n" ++
                "assert(emu.memory.eeprom:base() == 0 and emu.memory.eeprom:size() == 512)\n" ++
                "assert(emu.memory.eeprom:read8(0) == 0x66)\n" ++
                "emu.memory.eeprom:write8(1, 0x5a)\n" ++
                "assert(emu.memory.eeprom:read8(1) == 0x5a)\n" ++
                "assert(emu.memory.eeprom:read8(512) == 0x66)\n",
            "eeprom_no_sram",
        );
        try testing.expectEqual(@as(u8, 0x5a), core.gba.bus.save.data[1]);
    }
    {
        core.gba.bus.save.kind = .none;
        var script = try Script.init(&core);
        defer script.deinit();
        try expectLua(
            &script,
            "assert(emu.memory.sram == nil and emu.memory.flash == nil and emu.memory.eeprom == nil)\n",
            "no_save_domains",
        );
    }
}

test "Lua emu:reset dispatches reset callbacks after a successful reset" {
    var rom: [0x200]u8 = @splat(0);
    var core = try Core.init(.gba, &rom);
    core.gba.bus.ewram[0] = 0x55;
    core.gba.cpu.r[0] = 0x1234;
    var script = try Script.init(&core);
    defer script.deinit();
    try expectLua(
        &script,
        "local n = 0\n" ++
            "callbacks:add('reset', function() n = n + 1; emu:write8(0x02000000, 0x40 + n) end)\n" ++
            "callbacks:oneshot('reset', function() emu:write8(0x02000001, 0x77) end)\n" ++
            "assert(emu:reset(1700000000) == true)\n" ++
            "assert(n == 1)\n" ++
            "assert(emu:read8(0x02000000) == 0x41 and emu:read8(0x02000001) == 0x77)\n" ++
            "assert(emu:pc() == 0x08000000)\n" ++
            "assert(emu:reset(1700000000) == true)\n" ++
            "assert(n == 2)\n" ++
            "assert(emu:read8(0x02000000) == 0x42)\n" ++
            "assert(emu:read8(0x02000001) == 0x00)\n",
        "reset_dispatch",
    );
    try testing.expectEqual(@as(u8, 0x42), core.gba.bus.ewram[0]);
    try testing.expectEqual(@as(u8, 0), core.gba.bus.ewram[1]);
    try testing.expectEqual(@as(u32, 0x08000000), core.pc());
}

test "Lua emu:reset skips reset callbacks when Core.reset fails" {
    var rom: [0x200]u8 = @splat(0);
    @memcpy(rom[0..8], "SIIRTC_V"); // RTC cartridge: save image carries an mGBA 16-byte RTC trailer
    var core = try Core.init(.gba, &rom);
    core.gba.bus.rtc.clock[1] = 13; // invalid month makes RTC restore fail
    var script = try Script.init(&core);
    defer script.deinit();
    try expectLua(
        &script,
        "n = 0\n" ++
            "callbacks:add('reset', function() n = n + 1 end)\n" ++
            "assert(emu:reset(1700000000) == false)\n" ++
            "assert(n == 0)\n",
        "reset_failure",
    );
    // The host helper propagates the error and also does not dispatch.
    try testing.expectError(error.InvalidRtc, script.reset(1700000000));
    try expectLua(&script, "assert(n == 0)", "reset_failure_after_host");
}

test "Lua emu:reset contains errors raised by reset callbacks" {
    var rom: [0x200]u8 = @splat(0);
    var core = try Core.init(.gba, &rom);
    var script = try Script.init(&core);
    defer script.deinit();
    try expectLua(
        &script,
        "local calls, after = 0, false\n" ++
            "callbacks:add('reset', function() calls = calls + 1; error('reset boom') end)\n" ++
            "local saved_print, saved_stderr = print, io.stderr\n" ++
            "local errors = {}\n" ++
            "print = function(msg) errors[#errors + 1] = tostring(msg) end\n" ++
            "io.stderr = { write = function(self, s) errors[#errors + 1] = tostring(s) end, flush = function() end }\n" ++
            "local ok = emu:reset(1700000000)\n" ++
            "print, io.stderr = saved_print, saved_stderr\n" ++
            "assert(ok == true and calls == 1)\n" ++
            "assert(#errors == 1 and string.find(errors[1], 'reset boom', 1, true) ~= nil)\n" ++
            "callbacks:add('reset', function() after = true end)\n" ++
            "assert(emu:reset(1700000000) == true)\n" ++
            "assert(calls == 2 and after == true)\n" ++
            "emu:write8(0x02000000, 0x12)\n" ++
            "assert(emu:read8(0x02000000) == 0x12)\n",
        "reset_callback_error",
    );
    try testing.expectEqual(@as(u8, 0x12), core.gba.bus.ewram[0]);
}

test "Lua stdlib exposes mGBA C constants, system metadata and bitmask helpers" {
    var rom: [0x200]u8 = @splat(0);
    var core = try Core.init(.gba, &rom);
    var script = try Script.init(&core);
    defer script.deinit();
    try expectLua(
        &script,
        "assert(C and C.PLATFORM and C.CHECKSUM and C.SAVESTATE and C.GBA_KEY and C.GB_KEY)\n" ++
            "assert(C.PLATFORM.NONE == -1 and C.PLATFORM.GBA == 0 and C.PLATFORM.GB == 1)\n" ++
            "assert(C.CHECKSUM.CRC32 == 0 and C.CHECKSUM.MD5 == 1 and C.CHECKSUM.SHA1 == 2)\n" ++
            "assert(C.SAVESTATE.SCREENSHOT == 1 and C.SAVESTATE.SAVEDATA == 2 and C.SAVESTATE.CHEATS == 4)\n" ++
            "assert(C.SAVESTATE.RTC == 8 and C.SAVESTATE.METADATA == 16 and C.SAVESTATE.ALL == 31)\n" ++
            "for name, value in pairs({A=0, B=1, SELECT=2, START=3, RIGHT=4, LEFT=5, UP=6, DOWN=7, R=8, L=9}) do\n" ++
            "  assert(C.GBA_KEY[name] == value, name)\n" ++
            "end\n" ++
            "for name, value in pairs({A=0, B=1, SELECT=2, START=3, RIGHT=4, LEFT=5, UP=6, DOWN=7}) do\n" ++
            "  assert(C.GB_KEY[name] == value, name)\n" ++
            "end\n" ++
            "assert(C.GBA_KEY.R == 8 and C.GBA_KEY.L == 9 and C.GB_KEY.DOWN == 7)\n" ++
            "assert(system.version == '0.0.0' and system.program == 'Miyu')\n" ++
            "assert(system.branch == '' and system.commit == '' and system.revision == -1)\n" ++
            "assert(util and util.makeBitmask and util.expandBitmask and util.newRectangle and util.newSize)\n" ++
            "assert(util.makeBitmask{0} == 1)\n" ++
            "assert(util.makeBitmask{1} == 2)\n" ++
            "assert(util.makeBitmask{0, 1} == 3)\n" ++
            "assert(util.makeBitmask{1, 1} == 2)\n" ++
            "assert(util.makeBitmask{} == 0)\n" ++
            "assert(util.makeBitmask{63} == math.mininteger)\n" ++
            "assert(util.makeBitmask{64} == 0 and util.makeBitmask{-1} == 0)\n" ++
            "assert(util.makeBitmask{'2', 1.5, 'x', 4} == 20)\n" ++
            "assert(#util.expandBitmask(0) == 0)\n" ++
            "assert(util.expandBitmask(1)[1] == 0 and #util.expandBitmask(1) == 1)\n" ++
            "assert(util.expandBitmask(2)[1] == 1 and #util.expandBitmask(2) == 1)\n" ++
            "assert(#util.expandBitmask(3) == 2 and #util.expandBitmask(6) == 2)\n" ++
            "assert(#util.expandBitmask(7) == 3 and #util.expandBitmask(11) == 3 and #util.expandBitmask(15) == 4)\n" ++
            "local bits = util.expandBitmask(util.makeBitmask{0, 2, 62})\n" ++
            "assert(#bits == 3 and bits[1] == 0 and bits[2] == 2 and bits[3] == 62)\n" ++
            "assert(util.expandBitmask(math.mininteger)[1] == 63 and #util.expandBitmask(math.mininteger) == 1)\n" ++
            "emu:addKey(C.GBA_KEY.START)\n" ++
            "assert(emu:getKeys() == 8 and emu:getKey(C.GBA_KEY.START) == 1)\n" ++
            "emu:clearKey(C.GBA_KEY.START)\n" ++
            "assert(emu:getKeys() == 0)\n",
        "c_constants",
    );
}

test "Lua util rectangles and sizes follow mGBA geometry semantics" {
    var rom: [0x200]u8 = @splat(0);
    var core = try Core.init(.gba, &rom);
    var script = try Script.init(&core);
    defer script.deinit();
    try expectLua(
        &script,
        "local testRect = util.newRectangle(1, 2, 3, 4)\n" ++
            "assert(testRect.x == 1 and testRect.y == 2 and testRect.width == 3 and testRect.height == 4)\n" ++
            "testRect.x = 10; testRect.y = 11; testRect.width = 20; testRect.height = 21\n" ++
            "local newRect = util.newRectangle(5, 6, 10, 11)\n" ++
            "assert(newRect.x == 5 and newRect.y == 6 and newRect.width == 10 and newRect.height == 11)\n" ++
            "local testRect2 = testRect:copy()\n" ++
            "assert(testRect2 ~= testRect and testRect2.x == 10 and testRect2.y == 11)\n" ++
            "assert(testRect2.width == 20 and testRect2.height == 21)\n" ++
            "assert(testRect2:intersection(newRect) == true)\n" ++
            "assert(testRect2.x == 10 and testRect2.y == 11 and testRect2.width == 5 and testRect2.height == 6)\n" ++
            "testRect2:union(testRect)\n" ++
            "assert(testRect2.x == 10 and testRect2.y == 11 and testRect2.width == 20 and testRect2.height == 21)\n" ++
            "assert(testRect.x == 10 and testRect.width == 20)\n" ++
            "local testSize = testRect:size()\n" ++
            "assert(testSize.width == testRect.width and testSize.height == testRect.height)\n" ++
            "assert(testSize:copy() ~= testSize and testSize:copy().width == 20 and testSize:copy().height == 21)\n" ++
            "local s = util.newSize(5, 6)\n" ++
            "assert(s.width == 5 and s.height == 6)\n" ++
            "s.width = 3; s.height = 4\n" ++
            "local s2 = s:copy()\n" ++
            "assert(s2.width == 3 and s2.height == 4 and s2 ~= s and s.width == 3)\n" ++
            "local a = util.newRectangle(0, 0, 5, 5)\n" ++
            "local b = util.newRectangle(10, 10, 5, 5)\n" ++
            "assert(a:intersection(b) == false)\n" ++
            "assert(a.x == 0 and a.y == 0 and a.width == 5 and a.height == 5)\n" ++
            "assert(a:intersection(util.newRectangle(5, 0, 5, 5)) == false)\n" ++
            "assert(a:intersection(a) == true and a.width == 5)\n" ++
            "local u = util.newRectangle(-1, -1, 1, 1)\n" ++
            "u:union(util.newRectangle(0, 0, 1, 1))\n" ++
            "assert(u.x == -1 and u.y == -1 and u.width == 2 and u.height == 2)\n" ++
            "local outer = util.newRectangle(10, 20, 100, 50)\n" ++
            "local inner = util.newRectangle(0, 0, 20, 10)\n" ++
            "outer:center(inner)\n" ++
            "assert(inner.x == 50 and inner.y == 40 and outer.x == 10 and outer.width == 100)\n" ++
            "local odd = util.newRectangle(0, 0, 5, 5)\n" ++
            "local small = util.newRectangle(0, 0, 2, 2)\n" ++
            "odd:center(small)\n" ++
            "assert(small.x == 1 and small.y == 1)\n" ++
            "local neg = util.newRectangle(0, 0, 2, 2)\n" ++
            "local big = util.newRectangle(0, 0, 5, 5)\n" ++
            "neg:center(big)\n" ++
            "assert(big.x == -1 and big.y == -1)\n" ++
            "assert(util.newRectangle(0, 0, 1, 1):union(util.newRectangle(1, 1, 1, 1)) == nil)\n",
        "util_geometry",
    );
}

test "Lua console shim prints through the expected streams and supports text buffers" {
    var rom: [0x200]u8 = @splat(0);
    var core = try Core.init(.gba, &rom);
    var script = try Script.init(&core);
    defer script.deinit();
    try expectLua(
        &script,
        "assert(console and console.log and console.warn and console.error and console.createBuffer)\n" ++
            "local saved_print, saved_stderr = print, io.stderr\n" ++
            "local out, err = {}, {}\n" ++
            "print = function(...) local a = {}; for i = 1, select('#', ...) do a[i] = tostring((select(i, ...))) end; out[#out + 1] = table.concat(a, '\\t') .. '\\n' end\n" ++
            "io.stderr = { write = function(self, s) err[#err + 1] = s end, flush = function() end }\n" ++
            "console:log('hello')\n" ++
            "console.log('dot')\n" ++
            "console:warn('careful')\n" ++
            "console.warn('dot warn')\n" ++
            "console:error('bad')\n" ++
            "console.error('dot err')\n" ++
            "print, io.stderr = saved_print, saved_stderr\n" ++
            "assert(table.concat(out) == 'hello\\ndot\\n')\n" ++
            "assert(table.concat(err) == 'careful\\ndot warn\\nbad\\ndot err\\n')\n" ++
            "local b = console:createBuffer('Party')\n" ++
            "assert(type(b) == 'table' and b:cols() == 80 and b:rows() == 24)\n" ++
            "assert(b:getX() == 0 and b:getY() == 0)\n" ++
            "b:clear(); b:setSize(5, 2)\n" ++
            "assert(b:cols() == 5 and b:rows() == 2)\n" ++
            "b:print('ab\\ncd')\n" ++
            "local function row(buf, i) return table.concat(buf._lines[i] or {}) end\n" ++
            "assert(row(b, 1) == 'ab' and row(b, 2) == 'cd')\n" ++
            "assert(b:getX() == 2 and b:getY() == 1)\n" ++
            "b:clear(); assert(b:getX() == 0 and b:getY() == 0 and #b._lines == 0)\n" ++
            "b:setSize(4, 3)\n" ++
            "b:print('abcdef')\n" ++
            "assert(row(b, 1) == 'abcd' and row(b, 2) == 'ef' and b:getX() == 2 and b:getY() == 1)\n" ++
            "b:clear(); b:moveCursor(2, 1); b:print('Z')\n" ++
            "assert(row(b, 1) == '' and row(b, 2) == '  Z' and b:getX() == 3 and b:getY() == 1)\n" ++
            "b:clear(); b:moveCursor(3, 0); b:advance(1)\n" ++
            "assert(b:getX() == 0 and b:getY() == 1)\n" ++
            "b:advance(-1)\n" ++
            "assert(b:getX() == 3 and b:getY() == 0)\n" ++
            "b:clear(); b:print('aa\\nbb\\ncc\\ndd')\n" ++
            "assert(row(b, 1) == 'bb' and row(b, 2) == 'cc' and row(b, 3) == 'dd')\n" ++
            "assert(b:getX() == 2 and b:getY() == 2)\n" ++
            "b:setName('Renamed'); assert(b._name == 'Renamed')\n" ++
            "b:clear(); b:setSize(80, 24); b:print(string.format('%-10s (Lv%3i %10s): %3i/%3i\\n', 'PIKACHU', 5, 'Pikachu', 20, 25))\n" ++
            "assert(b:getY() == 1 and b:getX() == 0)\n" ++
            "local utf = console:createBuffer('UTF')\n" ++
            "utf:setSize(10, 2); utf:print('\\195\\169!')\n" ++
            "assert(utf:getX() == 2 and row(utf, 1) == '\\195\\169!')\n" ++
            "local dotbuf = console.createBuffer('Dot')\n" ++
            "assert(type(dotbuf) == 'table' and dotbuf:cols() == 80)\n",
        "console_shim",
    );
}

test "Lua emu currentCycle and currentFrame alias the existing counters" {
    var gba_rom: [0x200]u8 = @splat(0);
    // Keep the CPU in cartridge ROM for the whole frame: an all-zero short
    // image would run off the end and make runFrame return an error early.
    std.mem.writeInt(u32, gba_rom[0..4], 0xEAFFFFFE, .little); // b .
    var gba_core = try Core.init(.gba, &gba_rom);
    var gba_script = try Script.init(&gba_core);
    defer gba_script.deinit();
    try expectLua(
        &gba_script,
        "local c0 = emu:currentCycle()\n" ++
            "assert(c0 == emu:cycles() and emu.currentCycle() == c0)\n" ++
            "assert(emu:currentFrame() == 0 and emu:frameCounter() == 0)\n" ++
            "emu:runFrame()\n" ++
            "assert(emu:currentFrame() == 1 and emu:frameCounter() == 1)\n" ++
            "assert(emu:currentCycle() == emu:cycles() and emu:currentCycle() > c0)\n" ++
            "assert(emu:currentCycle() >= emu:frameCycles())\n",
        "gba_aliases",
    );
    var gb_rom: [0x150]u8 = @splat(0);
    var gb_core = try Core.init(.gb, &gb_rom);
    var gb_script = try Script.init(&gb_core);
    defer gb_script.deinit();
    try expectLua(
        &gb_script,
        "local c0 = emu:currentCycle()\n" ++
            "assert(emu:currentFrame() == 0)\n" ++
            "emu:runFrame()\n" ++
            "assert(emu:currentFrame() == 1 and emu:frameCounter() == 1)\n" ++
            "assert(emu:currentCycle() == emu:cycles() and emu:currentCycle() > c0)\n",
        "gb_aliases",
    );
}
