// SPDX-License-Identifier: MPL-2.0
//! Optional Lua 5.4 scripting host. The vendored PUC Lua runtime links into the
//! `miyu` package module; `miyu-core` stays pure Zig.
const std = @import("std");
const Core = @import("../core.zig").Core;
const Debugger = @import("../debugger/debugger.zig");
const script_memory = @import("memory.zig");
const image_api = @import("image.zig");
/// Translated from vendor/lua headers by build.zig (`addTranslateC`).
const lua = @import("lua_c");
const callbacks_lua = @embedFile("callbacks.lua");
const stdlib_lua = @embedFile("stdlib.lua");
const storage_lua = @embedFile("storage.lua");

pub const Script = struct {
    state: *lua.lua_State,
    core: *Core,
    last_error: ?[]u8 = null,
    /// Rumble level latched at init / the previous frame, for change events.
    last_rumble: bool = false,
    /// Raw battery bytes latched at init / the previous frame; `battery_now`
    /// is reusable scratch for the per-frame comparison.
    last_battery: ?[]u8 = null,
    battery_now: ?[]u8 = null,
    /// Resolved script directory, or null for plain `Script.init`.
    script_dir: ?[]u8 = null,

    /// Callback payload value forwarded to `callbacks:dispatch` by
    /// `dispatchArgs` (callback arguments are booleans, integers or strings).
    pub const ScriptArg = union(enum) {
        boolean: bool,
        integer: i64,
        text: []const u8,
    };

    /// Creates a Lua state, opens standard libraries and registers the `emu`
    /// table. The core is borrowed and must outlive the script.
    pub fn init(core: *Core) !Script {
        const vm = lua.luaL_newstate() orelse return error.LuaInitFailed;
        lua.luaL_openlibs(vm);
        lua.lua_pushlightuserdata(vm, core);
        lua.lua_setfield(vm, lua.LUA_REGISTRYINDEX, "miyu.core");
        var self: Script = .{ .state = vm, .core = core };
        errdefer {
            self.releaseResources();
            lua.lua_close(vm);
        }
        self.registerEmu();
        image_api.register(vm);
        self.registerStorageHost();
        self.load(callbacks_lua, "=miyu_callbacks") catch {
            self.clearError();
            return error.LuaInitFailed;
        };
        self.load(stdlib_lua, "=miyu_stdlib") catch {
            self.clearError();
            return error.LuaInitFailed;
        };
        self.load(storage_lua, "=miyu_storage") catch {
            self.clearError();
            return error.LuaInitFailed;
        };
        self.last_rumble = core.rumble();
        try self.captureBattery();
        return self;
    }

    /// Creates a script and configures its directory / `require` search path.
    /// `path` may be the script file (the CLI passes `--script FILE`) or the
    /// directory containing it. Sibling Lua modules can then be loaded with
    /// `require('name')` and storage buckets live under `<dir>/miyu-storage/`.
    pub fn initWithScriptPath(core: *Core, path: []const u8) !Script {
        var self = try Script.init(core);
        errdefer self.deinit();
        try self.setScriptPath(path);
        return self;
    }

    /// Sets the script directory after construction: prepends it to
    /// `package.path` (so `require` finds sibling modules) and records it as
    /// the root for persistent storage. Accepts a file path or directory.
    pub fn setScriptPath(self: *Script, path: []const u8) !void {
        const dir = try resolveScriptDir(path);
        const copy = try std.heap.c_allocator.dupe(u8, dir);
        errdefer std.heap.c_allocator.free(copy);
        const top = lua.lua_gettop(self.state);
        _ = lua.lua_getglobal(self.state, "__miyu_set_script_dir");
        if (lua.lua_type(self.state, -1) == lua.LUA_TFUNCTION) {
            _ = lua.lua_pushlstring(self.state, copy.ptr, copy.len);
            if (lua.lua_pcallk(self.state, 1, 0, 0, 0, null) != lua.LUA_OK) return self.fail(top);
        }
        lua.lua_settop(self.state, top);
        _ = lua.lua_pushlstring(self.state, copy.ptr, copy.len);
        lua.lua_setfield(self.state, lua.LUA_REGISTRYINDEX, "miyu.script_dir");
        if (self.script_dir) |old| std.heap.c_allocator.free(old);
        self.script_dir = copy;
    }

    /// Resolved script directory, or null when no path was configured.
    pub fn scriptDir(self: *const Script) ?[]const u8 {
        return if (self.script_dir) |dir| dir else null;
    }

    pub fn deinit(self: *Script) void {
        self.flushStorage();
        self.releaseResources();
        lua.lua_close(self.state);
        self.* = undefined;
    }

    fn releaseResources(self: *Script) void {
        if (self.last_error) |message| {
            std.heap.c_allocator.free(message);
            self.last_error = null;
        }
        if (self.last_battery) |bytes| {
            std.heap.c_allocator.free(bytes);
            self.last_battery = null;
        }
        if (self.battery_now) |bytes| {
            std.heap.c_allocator.free(bytes);
            self.battery_now = null;
        }
        if (self.script_dir) |dir| {
            std.heap.c_allocator.free(dir);
            self.script_dir = null;
        }
    }

    /// Flushes every open storage bucket before the VM is torn down (values
    /// written with auto-flush disabled still reach disk).
    fn flushStorage(self: *Script) void {
        const top = lua.lua_gettop(self.state);
        _ = lua.lua_getglobal(self.state, "__miyu_storage_flush_all");
        if (lua.lua_type(self.state, -1) == lua.LUA_TFUNCTION) {
            _ = lua.lua_pcallk(self.state, 0, 0, 0, 0, null);
        }
        lua.lua_settop(self.state, top);
    }

    fn captureBattery(self: *Script) !void {
        const size = self.core.batterySize();
        const last = try std.heap.c_allocator.alloc(u8, size);
        errdefer std.heap.c_allocator.free(last);
        const now = try std.heap.c_allocator.alloc(u8, size);
        errdefer std.heap.c_allocator.free(now);
        self.core.readBattery(last) catch {};
        @memcpy(now, last);
        self.last_battery = last;
        self.battery_now = now;
    }

    /// Refreshes the latched raw battery image and reports whether the bytes
    /// changed since the previous call (a size change counts as a change).
    fn refreshBattery(self: *Script) !bool {
        const size = self.core.batterySize();
        if (self.last_battery) |last| {
            if (last.len == size) {
                const now = self.battery_now.?;
                self.core.readBattery(now[0..size]) catch return false;
                const changed = !std.mem.eql(u8, now[0..size], last);
                if (changed) @memcpy(last, now[0..size]);
                return changed;
            }
        }
        const fresh = try std.heap.c_allocator.alloc(u8, size);
        errdefer std.heap.c_allocator.free(fresh);
        @memset(fresh, 0);
        const copy = try std.heap.c_allocator.alloc(u8, size);
        self.core.readBattery(fresh) catch {};
        @memcpy(copy, fresh);
        if (self.last_battery) |old| std.heap.c_allocator.free(old);
        if (self.battery_now) |old| std.heap.c_allocator.free(old);
        self.last_battery = fresh;
        self.battery_now = copy;
        return true;
    }

    fn started(self: *Script) bool {
        _ = lua.lua_getfield(self.state, lua.LUA_REGISTRYINDEX, "miyu.started");
        const active = lua.lua_toboolean(self.state, -1) != 0;
        lua.lua_settop(self.state, -2);
        return active;
    }

    fn setStarted(self: *Script, active: bool) void {
        lua.lua_pushboolean(self.state, @intFromBool(active));
        lua.lua_setfield(self.state, lua.LUA_REGISTRYINDEX, "miyu.started");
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

    /// Reset the emulated machine, then dispatch the `reset` callback event.
    /// Host-facing equivalent of `emu:reset()`, which also dispatches `reset`
    /// after a successful reset.
    pub fn reset(self: *Script, now: i64) !void {
        try self.core.reset(std.heap.c_allocator, now);
        self.setStarted(true);
        try self.dispatch("reset");
    }

    /// Dispatch a named callbacks-manager event to Lua callbacks. Hosts use
    /// this for observed events (e.g. `reset` after resetting the Core);
    /// `frame()` stays the convenience frame hook.
    pub fn dispatch(self: *Script, event: []const u8) !void {
        try self.dispatchArgs(event, &.{});
    }

    /// Dispatches a callbacks-manager event with payload arguments. Callbacks
    /// receive the values as booleans, Lua integers or strings in order.
    pub fn dispatchArgs(self: *Script, event: []const u8, args: []const ScriptArg) !void {
        self.clearError();
        const top = lua.lua_gettop(self.state);
        _ = lua.lua_getglobal(self.state, "__miyu_dispatch_event");
        if (lua.lua_type(self.state, -1) != lua.LUA_TFUNCTION) {
            lua.lua_settop(self.state, top);
            return;
        }
        _ = lua.lua_pushlstring(self.state, event.ptr, event.len);
        for (args) |arg| switch (arg) {
            .boolean => |value| lua.lua_pushboolean(self.state, @intFromBool(value)),
            .integer => |value| lua.lua_pushinteger(self.state, value),
            .text => |value| {
                _ = lua.lua_pushlstring(self.state, value.ptr, value.len);
            },
        };
        const argc: c_int = 1 + @as(c_int, @intCast(args.len));
        if (lua.lua_pcallk(self.state, argc, 0, 0, 0, null) != lua.LUA_OK) return self.fail(top);
        lua.lua_settop(self.state, top);
    }

    /// Run the automatic per-frame callbacks, then the `frame` manager event
    /// and global `on_frame` if defined. Order: `start` (first frame only),
    /// `keysRead` (once per frame), `rumble` (only on motor-level change;
    /// numeric 0/1 payload), `savedataUpdated` (only on raw battery-byte
    /// change), and `frame`. Rumble and battery state latch at init so the
    /// first frame reports no spurious changes. Hosts usually call this after
    /// `Core.runFrame`.
    pub fn frame(self: *Script) !void {
        self.clearError();
        if (!self.started()) {
            self.setStarted(true);
            try self.dispatchArgs("start", &.{});
        }
        try self.dispatchArgs("keysRead", &.{});
        const rumble = self.core.rumble();
        if (rumble != self.last_rumble) {
            self.last_rumble = rumble;
            const args = [_]ScriptArg{.{ .integer = @intFromBool(rumble) }};
            try self.dispatchArgs("rumble", &args);
        }
        if (try self.refreshBattery()) {
            try self.dispatchArgs("savedataUpdated", &.{});
        }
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
            .{ "checksum", luaChecksum },               .{ "reset", luaReset },                     .{ "screenshot", image_api.luaScreenshot },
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
        // Optional `flags` (default C.SAVESTATE.ALL). Miyu has no extdata or
        // screenshot data, so the snapshot always carries the full machine
        // state (CPU, RAM, battery and RTC); saving cannot strip the battery
        // or RTC, and unsupported bits are ignored.
        _ = lua.lua_tointegerx(vm, argBase(vm), null);
        const bytes = core.saveState(std.heap.c_allocator) catch return 0;
        defer std.heap.c_allocator.free(bytes);
        _ = lua.lua_pushlstring(vm, bytes.ptr, bytes.len);
        return 1;
    }

    /// Loads a snapshot passed as a Lua string; returns true or false.
    /// `flags` defaults to C.SAVESTATE.ALL & ~C.SAVESTATE.SAVEDATA (29), so the
    /// current raw battery is kept unless SAVEDATA is set; RTC state is taken
    /// from the snapshot unless the RTC bit is clear. With both bits clear the
    /// current battery and RTC survive the load while CPU, RAM and the rest
    /// come from the snapshot. `timestamp` is accepted for API compatibility;
    /// preserved RTC state is copied exactly, so loading never consults the
    /// wall clock (tests pass an explicit timestamp).
    fn luaLoadStateBuffer(vm_state: ?*lua.lua_State) callconv(.c) c_int {
        const vm = vm_state.?;
        const base = argBase(vm);
        var length: usize = 0;
        const data = lua.lua_tolstring(vm, base, &length) orelse {
            lua.lua_pushboolean(vm, 0);
            return 1;
        };
        var is_number: c_int = 0;
        const raw_flags = lua.lua_tointegerx(vm, base + 1, &is_number);
        const flags: u32 = if (is_number != 0) @truncate(@as(u64, @bitCast(raw_flags))) else state_flags_all & ~state_flag_savedata;
        const timestamp: i64 = lua.lua_tointegerx(vm, base + 2, null);
        const ok = blk: {
            loadStateWithFlags(callbackCore(vm), data[0..length], flags, timestamp) catch break :blk false;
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
    /// `reset` callbacks-manager event.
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
            // A successful reset means the script has started; the next
            // frame must not fire `start` again.
            lua.lua_pushboolean(vm, 1);
            lua.lua_setfield(vm, lua.LUA_REGISTRYINDEX, "miyu.started");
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

    /// Registers the filesystem helpers used by storage.lua. They are plain
    /// globals (not on `emu`) and take a validated bucket name.
    fn registerStorageHost(self: *Script) void {
        const functions = .{
            .{ "__miyu_storage_read", luaStorageRead },
            .{ "__miyu_storage_write", luaStorageWrite },
        };
        inline for (functions) |function| {
            lua.lua_pushcclosure(self.state, function[1], 0);
            lua.lua_setglobal(self.state, function[0]);
        }
    }

    /// Reads `<script dir>/miyu-storage/<bucket>.json` (nil when the bucket
    /// file is missing or no script directory is configured).
    fn luaStorageRead(vm_state: ?*lua.lua_State) callconv(.c) c_int {
        const vm = vm_state.?;
        var name_len: usize = 0;
        const name_ptr = lua.lua_tolstring(vm, 1, &name_len) orelse {
            lua.lua_pushnil(vm);
            return 1;
        };
        const name = name_ptr[0..name_len];
        if (!validBucketName(name)) {
            lua.lua_pushnil(vm);
            return 1;
        }
        const dir = storageDir(vm) orelse {
            lua.lua_pushnil(vm);
            return 1;
        };
        var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const path = storageFilePath(dir, name, &path_buffer) orelse {
            lua.lua_pushnil(vm);
            return 1;
        };
        const data = std.Io.Dir.cwd().readFileAlloc(storageIo(), path, std.heap.c_allocator, .limited(64 * 1024 * 1024)) catch {
            lua.lua_pushnil(vm);
            return 1;
        };
        defer std.heap.c_allocator.free(data);
        _ = lua.lua_pushlstring(vm, data.ptr, data.len);
        return 1;
    }

    /// Writes `<script dir>/miyu-storage/<bucket>.json`. Returns true on
    /// success, nil when no script directory is configured (memory-only), and
    /// false plus an error name on I/O failure.
    fn luaStorageWrite(vm_state: ?*lua.lua_State) callconv(.c) c_int {
        const vm = vm_state.?;
        var name_len: usize = 0;
        const name_ptr = lua.lua_tolstring(vm, 1, &name_len) orelse return storageWriteError(vm, "missing bucket name");
        const name = name_ptr[0..name_len];
        if (!validBucketName(name)) return storageWriteError(vm, "invalid bucket name");
        var content_len: usize = 0;
        const content_ptr = lua.lua_tolstring(vm, 2, &content_len) orelse return storageWriteError(vm, "missing content");
        const content = content_ptr[0..content_len];
        const dir = storageDir(vm) orelse {
            lua.lua_pushnil(vm);
            return 1;
        };
        var folder_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const folder = std.fmt.bufPrint(&folder_buffer, "{s}/miyu-storage", .{dir}) catch return storageWriteError(vm, "path too long");
        const cwd = std.Io.Dir.cwd();
        cwd.createDirPath(storageIo(), folder) catch |err| return storageWriteError(vm, @errorName(err));
        var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const path = std.fmt.bufPrint(&path_buffer, "{s}/{s}.json", .{ folder, name }) catch return storageWriteError(vm, "path too long");
        cwd.writeFile(storageIo(), .{ .sub_path = path, .data = content }) catch |err| return storageWriteError(vm, @errorName(err));
        lua.lua_pushboolean(vm, 1);
        return 1;
    }
};

const state_flag_savedata: u32 = 2;
const state_flag_rtc: u32 = 8;
const state_flags_all: u32 = 31;

/// Resolves a script path to the directory used for `require` and storage.
/// Existing directories are used as-is, existing files use their parent, and
/// for paths that do not exist a `.lua` suffix (or trailing separator) selects
/// file/directory handling.
fn resolveScriptDir(path: []const u8) ![]const u8 {
    if (path.len == 0) return error.InvalidScriptPath;
    if (std.Io.Dir.cwd().statFile(storageIo(), path, .{})) |stat| {
        if (stat.kind == .directory) return path;
        return std.fs.path.dirname(path) orelse ".";
    } else |_| {}
    const trimmed = std.mem.trimEnd(u8, path, "/\\");
    if (trimmed.len == 0) return path;
    if (trimmed.len != path.len) return trimmed;
    if (std.mem.endsWith(u8, path, ".lua")) return std.fs.path.dirname(path) orelse ".";
    return path;
}

fn validBucketName(name: []const u8) bool {
    if (name.len == 0 or name.len > 64) return false;
    for (name) |c| {
        if (!(std.ascii.isAlphanumeric(c) or c == '_' or c == '-')) return false;
    }
    return true;
}

/// Returns the configured script directory from the Lua registry, with
/// trailing separators removed.
fn storageDir(vm: *lua.lua_State) ?[]const u8 {
    _ = lua.lua_getfield(vm, lua.LUA_REGISTRYINDEX, "miyu.script_dir");
    defer lua.lua_settop(vm, -2);
    if (lua.lua_type(vm, -1) != lua.LUA_TSTRING) return null;
    var length: usize = 0;
    const pointer = lua.lua_tolstring(vm, -1, &length) orelse return null;
    var dir = pointer[0..length];
    while (dir.len > 1 and (dir[dir.len - 1] == '/' or dir[dir.len - 1] == '\\')) dir = dir[0 .. dir.len - 1];
    return dir;
}

fn storageFilePath(dir: []const u8, bucket: []const u8, out: []u8) ?[]const u8 {
    return std.fmt.bufPrint(out, "{s}/miyu-storage/{s}.json", .{ dir, bucket }) catch null;
}

/// Blocking file I/O for storage. The scripting API has no Io parameter, so
/// it uses the standard library's global single-threaded implementation
/// (synchronous reads/writes only, safe alongside the CLI's own Io instance).
fn storageIo() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

fn storageWriteError(vm: *lua.lua_State, message: []const u8) c_int {
    lua.lua_pushboolean(vm, 0);
    _ = lua.lua_pushlstring(vm, message.ptr, message.len);
    return 2;
}

const GbaRtcState = @import("../gba/rtc.zig");
const GbRtcState = @import("../gb/rtc.zig").Rtc;
const GbClockState = @import("../cartridge/clock_mapper.zig").ClockMapper;
const GbaSaveKind = @import("../gba/save.zig").Kind;

// Debug builds copy a ~727 KiB `Core` for every `switch (core.*)`. Each
// capture/restore step below is therefore a separate noinline helper: only one
// such frame is ever live at a time and none of them is on the stack while
// `Core.loadState` runs (two nested copies overflow the Windows 1 MiB stack).

/// Copies the current raw battery bytes (no RTC trailer) into a heap buffer.
/// Uses a tag comparison plus in-place payload pointers instead of a value
/// switch so Debug builds never materialize a ~727 KiB temporary `Core`.
noinline fn captureRawBattery(core: *Core, out: *?[]u8) !void {
    if (core.* == .gba) {
        const m = &core.gba;
        const bytes = m.bus.save.bytes();
        const buffer = try std.heap.c_allocator.alloc(u8, bytes.len);
        errdefer std.heap.c_allocator.free(buffer);
        @memcpy(buffer, bytes);
        out.* = buffer;
        return;
    }
    const m = &core.gb;
    const ram_size = m.bus.ram_size;
    const flash_size = m.bus.flashSize();
    const buffer = try std.heap.c_allocator.alloc(u8, ram_size + flash_size);
    errdefer std.heap.c_allocator.free(buffer);
    @memcpy(buffer[0..ram_size], m.bus.sram[0..ram_size]);
    if (flash_size != 0) @memcpy(buffer[ram_size..], m.bus.flash.?);
    out.* = buffer;
}

noinline fn captureSaveKind(core: *Core) GbaSaveKind {
    if (core.* == .gba) return core.gba.bus.save.kind;
    return .none;
}

noinline fn captureGbaRtc(core: *Core, out: *GbaRtcState) void {
    if (core.* == .gba) out.* = core.gba.bus.rtc;
}

noinline fn captureGbRtc(core: *Core, rtc: *GbRtcState, clock: *GbClockState) void {
    if (core.* == .gb) {
        rtc.* = core.gb.bus.rtc;
        clock.* = core.gb.bus.clock_mapper;
    }
}

noinline fn restoreGbaRtc(core: *Core, saved: *const GbaRtcState) void {
    if (core.* == .gba) core.gba.bus.rtc = saved.*;
}

noinline fn restoreGbRtc(core: *Core, rtc: *const GbRtcState, clock: *const GbClockState) void {
    if (core.* == .gb) {
        core.gb.bus.rtc = rtc.*;
        core.gb.bus.clock_mapper = clock.*;
    }
}

/// Restores the preserved raw battery bytes and the save device type they
/// belong to; the snapshot's battery bytes are discarded by this overwrite.
noinline fn restoreRawBattery(core: *Core, data: []const u8, kind: GbaSaveKind) !void {
    if (core.* == .gba) {
        const m = &core.gba;
        m.bus.save.kind = kind;
        const bytes = m.bus.save.bytes();
        if (bytes.len != data.len) return error.InvalidSaveSize;
        @memcpy(bytes, data);
        return;
    }
    const m = &core.gb;
    const ram_size = m.bus.ram_size;
    const flash_size = m.bus.flashSize();
    if (data.len != ram_size + flash_size) return error.InvalidSaveSize;
    @memcpy(m.bus.sram[0..ram_size], data[0..ram_size]);
    if (flash_size != 0) @memcpy(m.bus.flash orelse return error.MissingFlashBuffer, data[ram_size..]);
}

/// Applies the SAVESTATE flags around `Core.loadState`: a clear SAVEDATA
/// bit keeps the current raw battery bytes and a clear RTC bit keeps the
/// current RTC state, while the snapshot still supplies CPU/RAM and the rest
/// of the machine. Both clear keeps battery and RTC; both set restores
/// everything from the snapshot. This frame only holds the small saved RTC
/// values and the battery pointer, so no `Core` copy is live across loadState.
fn loadStateWithFlags(core: *Core, data: []const u8, flags: u32, timestamp: i64) !void {
    _ = timestamp; // preserved RTC state is copied exactly; accepted for API parity
    const keep_battery = flags & state_flag_savedata == 0;
    const keep_rtc = flags & state_flag_rtc == 0;
    var saved_battery: ?[]u8 = null;
    defer if (saved_battery) |bytes| std.heap.c_allocator.free(bytes);
    var saved_kind: GbaSaveKind = .none;
    var gba_rtc: GbaRtcState = undefined;
    var gb_rtc: GbRtcState = undefined;
    var gb_clock: GbClockState = undefined;

    if (keep_battery) {
        try captureRawBattery(core, &saved_battery);
        saved_kind = captureSaveKind(core);
    }
    if (keep_rtc) {
        captureGbaRtc(core, &gba_rtc);
        captureGbRtc(core, &gb_rtc, &gb_clock);
    }

    try core.loadState(std.heap.c_allocator, data);

    if (keep_rtc) {
        restoreGbaRtc(core, &gba_rtc);
        restoreGbRtc(core, &gb_rtc, &gb_clock);
    }
    if (keep_battery) try restoreRawBattery(core, saved_battery.?, saved_kind);
}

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

test "Lua image API constructs, edits, crops, encodes, saves and screenshots" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(dir);
    var slash_buf: [std.fs.max_path_bytes]u8 = undefined;
    for (dir, 0..) |c, i| slash_buf[i] = if (c == '\\') '/' else c;
    const lua_dir = slash_buf[0..dir.len];
    var rom: [0x200]u8 = @splat(0);
    var core = try Core.init(.gba, &rom);
    var script = try Script.init(&core);
    defer script.deinit();
    const source = try std.fmt.allocPrint(allocator,
        \\local img = image.new(3, 2, 10, 20, 30, 40)
        \\assert(img.width == 3 and img.height == 2)
        \\local r, g, b, a = img:getPixel(1, 1)
        \\assert(r == 10 and g == 20 and b == 30 and a == 40)
        \\img:setPixel(1, 1, 200, 150, 100)
        \\r, g, b, a = img:getPixel(1, 1)
        \\assert(r == 200 and g == 150 and b == 100 and a == 255)
        \\local rgba = img:toRgba()
        \\assert(#rgba == 24 and string.byte(rgba, 1) == 10 and string.byte(rgba, 17) == 200 and string.byte(rgba, 20) == 255)
        \\local rgb = img:toRgb24()
        \\assert(#rgb == 18 and string.byte(rgb, 13) == 200)
        \\local copy = img:copy()
        \\copy:setPixel(0, 0, 1, 2, 3, 4)
        \\assert(select(1, img:getPixel(0, 0)) == 10 and select(1, copy:getPixel(0, 0)) == 1)
        \\local crop = img:crop(1, 0, 2, 2)
        \\assert(crop.width == 2 and crop.height == 2)
        \\r, g, b, a = crop:getPixel(0, 1)
        \\assert(r == 200 and g == 150 and b == 100 and a == 255)
        \\local png = img:toPng()
        \\local back = image.fromPng(png)
        \\assert(back.width == 3 and back.height == 2)
        \\r, g, b, a = back:getPixel(1, 1)
        \\assert(r == 200 and g == 150 and b == 100 and a == 255)
        \\local raw = image.fromRgba(1, 1, string.char(9, 8, 7, 6))
        \\r, g, b, a = raw:getPixel(0, 0)
        \\assert(r == 9 and g == 8 and b == 7 and a == 6)
        \\local rgb_img = image.fromRgb24(1, 1, string.char(4, 5, 6))
        \\rgb_img:fill(33, 44, 55)
        \\r, g, b, a = rgb_img:getPixel(0, 0)
        \\assert(r == 33 and g == 44 and b == 55 and a == 255)
        \\assert(img:savePng('{s}/image.png'))
        \\local shot = emu:screenshot()
        \\assert(shot.width == 240 and shot.height == 160 and #shot:toPng() > 100)
        \\assert(not pcall(function() img:getPixel(3, 0) end))
        \\assert(not pcall(function() img:crop(2, 1, 2, 1) end))
        \\assert(not pcall(image.fromPng, 'not png'))
        \\assert(not pcall(image.new, 0, 4))
        \\assert(not pcall(function() img:setPixel(0, 0, 300, 0, 0) end))
        \\assert(not pcall(function() image.fromRgba(1, 1, 'bad') end))
    , .{lua_dir});
    defer allocator.free(source);
    try expectLua(&script, source, "image_test");
    const image_path = try std.fs.path.join(allocator, &.{ dir, "image.png" });
    defer allocator.free(image_path);
    const saved = try std.Io.Dir.cwd().readFileAlloc(io, image_path, allocator, .limited(1024 * 1024));
    defer allocator.free(saved);
    var decoded = try @import("../format/png.zig").decode(allocator, saved);
    defer decoded.deinit();
    try testing.expectEqual(@as(u32, 3), decoded.width);
    try testing.expectEqual(@as(u32, 2), decoded.height);
    try testing.expectEqualSlices(u8, &.{
        10, 20, 30, 40, 10,  20,  30,  40,  10, 20, 30, 40,
        10, 20, 30, 40, 200, 150, 100, 255, 10, 20, 30, 40,
    }, decoded.pixels);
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

test "Lua memory exposes 64K Flash saves through the sram domain" {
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

test "Lua memory exposes 128K Flash with block metadata and banked window" {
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
    // follows the banked 64K window just like the raw GBA view.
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
    @memcpy(rom[0..8], "SIIRTC_V"); // RTC cartridge: save image carries a 16-byte RTC trailer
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

test "Lua stdlib exposes C constants, system metadata and bitmask helpers" {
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

test "Lua util rectangles and sizes follow expected geometry semantics" {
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
            "console:error('oops')\n" ++
            "console.error('dot err')\n" ++
            "print, io.stderr = saved_print, saved_stderr\n" ++
            "assert(table.concat(out) == 'hello\\ndot\\n')\n" ++
            "assert(table.concat(err) == 'careful\\ndot warn\\noops\\ndot err\\n')\n" ++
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
test "Lua state flags select battery and RTC preservation on load for GBA" {
    // Debug builds of state.decode have a very large frame; run on a 32 MiB
    // worker stack so the flag matrix fits comfortably.
    const Runner = struct {
        failure: ?anyerror = null,
        fn run(self: *@This()) void {
            self.body() catch |err| {
                self.failure = err;
            };
        }
        fn body(self: *@This()) !void {
            _ = self;
            const allocator = std.testing.allocator;
            var rom: [0x200]u8 = @splat(0);
            @memcpy(rom[0x20..0x28], "SIIRTC_V");
            const core = try allocator.create(Core);
            defer allocator.destroy(core);
            try core.initInto(.gba, &rom, null);
            core.gba.bus.save.kind = .sram;
            core.gba.bus.save.data[0] = 0x11;
            core.gba.bus.save.data[1] = 0x22;
            core.gba.bus.ewram[0] = 0x33;
            try core.setRtcTime(1_700_000_000);
            var script = try Script.init(core);
            defer script.deinit();
            try expectLua(
                &script,
                "snap = emu:saveStateBuffer(C.SAVESTATE.ALL)\n" ++
                    "assert(type(snap) == 'string' and #snap > 0)\n" ++
                    "assert(type(emu:saveStateBuffer(C.SAVESTATE.SAVEDATA | 0x100)) == 'string')\n" ++
                    "assert(emu:loadStateBuffer('bad') == false)\n",
                "state_flag_save",
            );
            const snap_time = [7]u8{ 23, 11, 14, 2, 22, 13, 20 };
            const now_time = [7]u8{ 23, 11, 14, 2, 23, 13, 20 };
            const Case = struct { flags: ?u32, battery: [2]u8, rtc: [7]u8 };
            const cases = [_]Case{
                // Default flags = ALL & ~SAVEDATA (29) and explicit 29: keep the
                // current raw battery, take RTC from the snapshot.
                .{ .flags = null, .battery = .{ 0xAA, 0xBB }, .rtc = snap_time },
                .{ .flags = 29, .battery = .{ 0xAA, 0xBB }, .rtc = snap_time },
                // Both clear: battery and RTC both survive; CPU/RAM come from the snapshot.
                .{ .flags = 0, .battery = .{ 0xAA, 0xBB }, .rtc = now_time },
                // SAVEDATA only: battery from the snapshot, current RTC kept.
                .{ .flags = 2, .battery = .{ 0x11, 0x22 }, .rtc = now_time },
                // RTC only: current battery kept, RTC from the snapshot.
                .{ .flags = 8, .battery = .{ 0xAA, 0xBB }, .rtc = snap_time },
                // ALL: both from the snapshot.
                .{ .flags = 31, .battery = .{ 0x11, 0x22 }, .rtc = snap_time },
            };
            var call_buffer: [128]u8 = undefined;
            for (cases) |case| {
                core.gba.bus.save.data[0] = 0xAA;
                core.gba.bus.save.data[1] = 0xBB;
                core.gba.bus.ewram[0] = 0x99;
                try core.setRtcTime(1_700_003_600);
                const call = if (case.flags) |flags|
                    try std.fmt.bufPrint(&call_buffer, "assert(emu:loadStateBuffer(snap, {d}, 1700000000) == true)\n", .{flags})
                else
                    "assert(emu:loadStateBuffer(snap) == true)\n";
                try expectLua(&script, call, "state_flag_load");
                try testing.expectEqual(case.battery[0], core.gba.bus.save.data[0]);
                try testing.expectEqual(case.battery[1], core.gba.bus.save.data[1]);
                try testing.expectEqual(case.rtc, core.gba.bus.rtc.clock);
                try testing.expectEqual(@as(u8, 0x33), core.gba.bus.ewram[0]);
            }
        }
    };
    var runner: Runner = .{};
    const thread = try std.Thread.spawn(.{ .stack_size = 32 * 1024 * 1024 }, Runner.run, .{&runner});
    thread.join();
    if (runner.failure) |err| return err;
}

test "Lua state flags preserve GB battery and MBC3 RTC independently" {
    // See the GBA test above: state.decode needs a large Debug stack.
    const Runner = struct {
        failure: ?anyerror = null,
        fn run(self: *@This()) void {
            self.body() catch |err| {
                self.failure = err;
            };
        }
        fn body(self: *@This()) !void {
            _ = self;
            const allocator = std.testing.allocator;
            var rom: [0x8000]u8 = @splat(0);
            rom[0x147] = 0x10; // MBC3 + timer + RAM + battery
            rom[0x149] = 2; // 8 KiB RAM
            const core = try allocator.create(Core);
            defer allocator.destroy(core);
            try core.initInto(.gbc, &rom, null);
            core.gb.bus.sram[0] = 0x11;
            core.gb.bus.sram[1] = 0x22;
            core.gb.bus.wram[0] = 0x33;
            core.gb.bus.rtc.regs = .{ 10, 20, 30, 40, 0 };
            var script = try Script.init(core);
            defer script.deinit();
            try expectLua(
                &script,
                "snap = emu:saveStateBuffer()\n" ++
                    "assert(type(snap) == 'string' and #snap > 0)\n",
                "gb_state_save",
            );
            const snap_rtc = [5]u8{ 10, 20, 30, 40, 0 };
            const now_rtc = [5]u8{ 11, 21, 31, 41, 0 };
            const Case = struct { flags: ?u32, battery: [2]u8, rtc: [5]u8 };
            const cases = [_]Case{
                .{ .flags = null, .battery = .{ 0xAA, 0xBB }, .rtc = snap_rtc },
                .{ .flags = 0, .battery = .{ 0xAA, 0xBB }, .rtc = now_rtc },
                .{ .flags = 2, .battery = .{ 0x11, 0x22 }, .rtc = now_rtc },
                .{ .flags = 8, .battery = .{ 0xAA, 0xBB }, .rtc = snap_rtc },
                .{ .flags = 31, .battery = .{ 0x11, 0x22 }, .rtc = snap_rtc },
            };
            var call_buffer: [128]u8 = undefined;
            for (cases) |case| {
                core.gb.bus.sram[0] = 0xAA;
                core.gb.bus.sram[1] = 0xBB;
                core.gb.bus.wram[0] = 0x99;
                core.gb.bus.rtc.regs = now_rtc;
                const call = if (case.flags) |flags|
                    try std.fmt.bufPrint(&call_buffer, "assert(emu:loadStateBuffer(snap, {d}, 1700000000) == true)\n", .{flags})
                else
                    "assert(emu:loadStateBuffer(snap) == true)\n";
                try expectLua(&script, call, "gb_state_load");
                try testing.expectEqual(case.battery[0], core.gb.bus.sram[0]);
                try testing.expectEqual(case.battery[1], core.gb.bus.sram[1]);
                try testing.expectEqual(case.rtc, core.gb.bus.rtc.regs);
                try testing.expectEqual(@as(u8, 0x33), core.gb.bus.wram[0]);
            }
        }
    };
    var runner: Runner = .{};
    const thread = try std.Thread.spawn(.{ .stack_size = 32 * 1024 * 1024 }, Runner.run, .{&runner});
    thread.join();
    if (runner.failure) |err| return err;
}

test "Lua dispatchArgs forwards boolean integer and text callback payloads" {
    var rom: [0x200]u8 = @splat(0);
    var core = try Core.init(.gba, &rom);
    var script = try Script.init(&core);
    defer script.deinit();
    try expectLua(
        &script,
        "received = nil\n" ++
            "callbacks:add('custom', function(...) received = { n = select('#', ...), ... } end)\n",
        "dispatch_setup",
    );
    try script.dispatchArgs("custom", &.{
        .{ .boolean = true },
        .{ .integer = -42 },
        .{ .text = "hello" },
    });
    try expectLua(
        &script,
        "assert(received.n == 3)\n" ++
            "assert(received[1] == true and type(received[1]) == 'boolean')\n" ++
            "assert(received[2] == -42 and math.type(received[2]) == 'integer')\n" ++
            "assert(received[3] == 'hello' and type(received[3]) == 'string')\n",
        "dispatch_verify",
    );
    // A false boolean is still passed as a real argument.
    try script.dispatchArgs("custom", &.{.{ .boolean = false }});
    try expectLua(
        &script,
        "assert(received.n == 1 and received[1] == false and type(received[1]) == 'boolean')\n",
        "dispatch_false",
    );
    // dispatch() and an empty argument list forward zero payload values.
    try script.dispatch("custom");
    try expectLua(&script, "assert(received.n == 0)\n", "dispatch_empty");
    try script.dispatchArgs("custom", &.{});
    try expectLua(&script, "assert(received.n == 0)\n", "dispatch_args_empty");
    // Unknown events are harmless no-ops.
    try script.dispatchArgs("no_such_event", &.{.{ .integer = 1 }});
}

test "Lua frame dispatches start, keysRead, rumble, savedataUpdated and frame in order" {
    var rom: [0x200]u8 = @splat(0);
    var core = try Core.init(.gba, &rom);
    core.gba.bus.save.kind = .sram;
    core.gba.bus.gpio.rumble_motor = false;
    var script = try Script.init(&core);
    defer script.deinit();
    try expectLua(
        &script,
        "log = {}\n" ++
            "local function rec(name)\n" ++
            "  return function(...)\n" ++
            "    local entry = { name = name, argc = select('#', ...) }\n" ++
            "    if entry.argc > 0 then entry.arg1 = ...; entry.argtype = type(...) end\n" ++
            "    log[#log + 1] = entry\n" ++
            "  end\n" ++
            "end\n" ++
            "for _, name in ipairs({'start', 'keysRead', 'rumble', 'savedataUpdated', 'frame', 'reset'}) do\n" ++
            "  callbacks:add(name, rec(name))\n" ++
            "end\n" ++
            "callbacks:add('frame', function() frame_calls = (frame_calls or 0) + 1 end)\n",
        "event_setup",
    );
    // First frame: initial rumble/battery are latched at init, so no spurious
    // rumble or savedataUpdated events.
    try script.frame();
    try expectLua(
        &script,
        "assert(#log == 3, 'first frame event count: ' .. #log)\n" ++
            "assert(log[1].name == 'start' and log[1].argc == 0)\n" ++
            "assert(log[2].name == 'keysRead' and log[2].argc == 0)\n" ++
            "assert(log[3].name == 'frame' and log[3].argc == 0)\n" ++
            "assert(frame_calls == 1)\n",
        "frame1",
    );
    // Second frame with no state change: only keysRead and frame.
    try script.frame();
    try expectLua(
        &script,
        "assert(#log == 5 and log[4].name == 'keysRead' and log[5].name == 'frame')\n" ++
            "assert(frame_calls == 2)\n",
        "frame2",
    );
    core.gba.bus.gpio.rumble_motor = true;
    core.gba.bus.save.data[0] = 0x77;
    try script.frame();
    try expectLua(
        &script,
        "assert(#log == 9, 'changed frame event count: ' .. #log)\n" ++
            "assert(log[6].name == 'keysRead' and log[6].argc == 0)\n" ++
            "assert(log[7].name == 'rumble' and log[7].argc == 1 and log[7].arg1 == 1)\n" ++
            "assert(log[7].argtype == 'number' and math.type(log[7].arg1) == 'integer')\n" ++
            "assert(log[8].name == 'savedataUpdated' and log[8].argc == 0)\n" ++
            "assert(log[9].name == 'frame' and log[9].argc == 0)\n",
        "frame3",
    );
    // Unchanged state again: no repeat events.
    try script.frame();
    try expectLua(
        &script,
        "assert(#log == 11 and log[10].name == 'keysRead' and log[11].name == 'frame')\n",
        "frame4",
    );
    // Reset dispatches reset; the following frame must not fire start again.
    core.gba.bus.gpio.rumble_motor = false;
    try script.reset(1_700_000_000);
    try expectLua(
        &script,
        "assert(log[#log].name == 'reset' and log[#log].argc == 0)\n" ++
            "reset_mark = #log\n",
        "after_reset",
    );
    try script.frame();
    try expectLua(
        &script,
        "assert(log[reset_mark + 1].name == 'keysRead')\n" ++
            "assert(log[reset_mark + 2].name == 'rumble' and log[reset_mark + 2].arg1 == 0)\n" ++
            "assert(log[reset_mark + 3].name == 'frame')\n" ++
            "assert(#log == reset_mark + 3)\n" ++
            "local starts = 0\n" ++
            "for i = 1, #log do\n" ++
            "  if log[i].name == 'start' then starts = starts + 1 end\n" ++
            "end\n" ++
            "assert(starts == 1)\n",
        "after_reset_frame",
    );
    // Callback errors are contained; later callbacks and frame still run.
    try expectLua(
        &script,
        "local saved_print, saved_stderr = print, io.stderr\n" ++
            "local errors = {}\n" ++
            "reached = false\n" ++
            "print = function(msg) errors[#errors + 1] = tostring(msg) end\n" ++
            "io.stderr = { write = function(self, s) errors[#errors + 1] = tostring(s) end, flush = function() end }\n" ++
            "callbacks:add('keysRead', function() error('keys boom') end)\n" ++
            "callbacks:add('keysRead', function() reached = true end)\n" ++
            "error_mark = #log\n" ++
            "function verify_frame_error()\n" ++
            "  print, io.stderr = saved_print, saved_stderr\n" ++
            "  assert(reached == true)\n" ++
            "  assert(#errors == 1 and string.find(errors[1], 'keys boom', 1, true) ~= nil)\n" ++
            "  assert(#log == error_mark + 2)\n" ++
            "  assert(log[error_mark + 1].name == 'keysRead' and log[error_mark + 2].name == 'frame')\n" ++
            "end\n",
        "frame_error_setup",
    );
    try script.frame();
    try expectLua(&script, "verify_frame_error()\n", "frame_error_verify");
}

test "Lua storage persists JSON buckets and require loads sibling modules" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(dir);
    try tmp.dir.writeFile(io, .{
        .sub_path = "helper.lua",
        .data = "local M = {}\nfunction M.add(a, b) return a + b end\nfunction M.tag() return 'from-helper' end\nreturn M\n",
    });
    const main_path = try std.fs.path.join(allocator, &.{ dir, "main.lua" });
    defer allocator.free(main_path);
    const store_dir = try std.fs.path.join(allocator, &.{ dir, "miyu-storage" });
    defer allocator.free(store_dir);
    const main_file = try std.fs.path.join(allocator, &.{ store_dir, "main.json" });
    defer allocator.free(main_file);

    var rom: [0x200]u8 = @splat(0);
    var core = try Core.init(.gba, &rom);
    {
        // initWithScriptPath accepts the script file path (as passed by --script).
        var script = try Script.initWithScriptPath(&core, main_path);
        defer script.deinit();
        try testing.expectEqualStrings(dir, script.scriptDir().?);
        try expectLua(
            &script,
            "local helper = require('helper')\n" ++
                "assert(helper.add(2, 3) == 5 and helper.tag() == 'from-helper')\n" ++
                "assert(type(storage) == 'table' and storage.getBucket and storage.flushAll)\n" ++
                "b = assert(storage:getBucket('main'))\n" ++
                "b.count = 1\n" ++
                "b.name = 'miyu'\n" ++
                "b.enabled = true\n" ++
                "b.ratio = 1.5\n" ++
                "b.list = { 1, 'two', false, { nested = true } }\n" ++
                "b.table = { a = 1, inner = { text = 'x' } }\n" ++
                "b.empty = {}\n" ++
                "assert(b.count == 1 and b:get('count') == 1)\n" ++
                "b.temp = 5\n" ++
                "b.temp = nil\n" ++
                "assert(b.temp == nil)\n" ++
                "b:setSInt('sint', -7)\n" ++
                "b:setSInt('sint_str', '12')\n" ++
                "b:setUInt('uint', 7)\n" ++
                "b:setFloat('float', 2.5)\n" ++
                "b:setBool('bool', true)\n" ++
                "b:setStr('str', 'hello')\n" ++
                "b:setList('list2', { 'a', 'b' })\n" ++
                "b:setTable('tbl', { k = 'v' })\n" ++
                "b:setVoid('gone')\n" ++
                "assert(b:get('sint') == -7 and b.sint_str == 12 and b.uint == 7 and b.float == 2.5)\n" ++
                "assert(b.bool == true and b.str == 'hello' and b.list2[2] == 'b' and b.tbl.k == 'v')\n" ++
                "assert(b:get('gone') == nil)\n" ++
                "assert(#b.list == 4 and b.list[2] == 'two' and b.list[4].nested == true)\n" ++
                "b:enableAutoFlush(false)\n" ++
                "b.pending = 'later'\n" ++
                "storage:flushAll()\n" ++
                "b.pending = 'unsaved'\n" ++
                "b:reload()\n" ++
                "assert(b.pending == 'later')\n" ++
                "b:enableAutoFlush(true)\n" ++
                "b:flush()\n",
            "storage_setup",
        );
        // Bucket names that could escape miyu-storage are rejected.
        try expectLua(
            &script,
            "assert(storage:getBucket('../evil') == nil)\n" ++
                "assert(storage:getBucket('..') == nil)\n" ++
                "assert(storage:getBucket('.') == nil)\n" ++
                "assert(storage:getBucket('a/b') == nil)\n" ++
                "assert(storage:getBucket('a' .. string.char(92) .. 'b') == nil)\n" ++
                "assert(storage:getBucket('') == nil)\n" ++
                "assert(storage:getBucket(42) == nil)\n" ++
                "assert(storage:getBucket(string.rep('x', 65)) == nil)\n" ++
                "assert(storage:getBucket('deep..name') == nil)\n" ++
                "local ok = assert(storage:getBucket('good-name_1'))\n" ++
                "ok.marker = 'ok'\n",
            "storage_traversal",
        );
        // disable auto-flush on the main bucket: deinit must still persist it.
        try expectLua(
            &script,
            "local b = assert(storage:getBucket('main'))\n" ++
                "b:enableAutoFlush(false)\n" ++
                "b.deinit_written = 'kept'\n",
            "storage_deinit_setup",
        );
    }
    // Files live under <script dir>/miyu-storage/<bucket>.json.
    const json = try std.Io.Dir.cwd().readFileAlloc(io, main_file, allocator, .limited(1024 * 1024));
    defer allocator.free(json);
    try testing.expect(std.mem.indexOf(u8, json, "\"count\":1") != null);
    try testing.expect(std.mem.indexOf(u8, json, "\"sint\":-7") != null);
    try testing.expect(std.mem.indexOf(u8, json, "\"pending\":\"later\"") != null);
    try testing.expect(std.mem.indexOf(u8, json, "\"deinit_written\":\"kept\"") != null);
    try testing.expect(std.mem.indexOf(u8, json, "\"ratio\":1.5") != null);
    const marker_file = try std.fs.path.join(allocator, &.{ store_dir, "good-name_1.json" });
    defer allocator.free(marker_file);
    const marker_json = try std.Io.Dir.cwd().readFileAlloc(io, marker_file, allocator, .limited(1024 * 1024));
    defer allocator.free(marker_json);
    try testing.expect(std.mem.indexOf(u8, marker_json, "\"marker\":\"ok\"") != null);
    // Traversal attempts did not create anything outside the storage directory.
    const evil_file = try std.fs.path.join(allocator, &.{ dir, "evil.json" });
    defer allocator.free(evil_file);
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, evil_file, .{}));

    // A fresh Script with the same directory (passed as a directory this time)
    // reloads the persisted values and can still require the sibling module.
    {
        var script = try Script.initWithScriptPath(&core, dir);
        defer script.deinit();
        try expectLua(
            &script,
            "local b = assert(storage:getBucket('main'))\n" ++
                "assert(b.count == 1 and b.name == 'miyu' and b.enabled == true)\n" ++
                "assert(math.type(b.count) == 'integer')\n" ++
                "assert(b.ratio == 1.5 and math.type(b.ratio) == 'float')\n" ++
                "assert(b.list[1] == 1 and b.list[2] == 'two' and b.list[3] == false and b.list[4].nested == true)\n" ++
                "assert(b.table.a == 1 and b.table.inner.text == 'x')\n" ++
                "assert(type(b.empty) == 'table' and next(b.empty) == nil)\n" ++
                "assert(b:get('sint') == -7 and b.sint_str == 12 and b.uint == 7)\n" ++
                "assert(b:get('float') == 2.5 and b.bool == true and b.str == 'hello')\n" ++
                "assert(b.list2[1] == 'a' and b.tbl.k == 'v')\n" ++
                "assert(b.temp == nil and b:get('gone') == nil)\n" ++
                "assert(b.pending == 'later' and b.deinit_written == 'kept')\n" ++
                "assert(b:get('missing') == nil)\n" ++
                "assert(storage:getBucket('../evil') == nil)\n" ++
                "local same = assert(storage:getBucket('main'))\n" ++
                "assert(same == b)\n" ++
                "b.count = b.count + 1\n" ++
                "local helper = require('helper')\n" ++
                "assert(helper.add(40, 2) == 42)\n",
            "storage_reload",
        );
    }
    // And the increment from the second script survived into a third.
    {
        var script = try Script.initWithScriptPath(&core, main_path);
        defer script.deinit();
        try expectLua(
            &script,
            "local b = assert(storage:getBucket('main'))\n" ++
                "assert(b.count == 2 and math.type(b.count) == 'integer')\n" ++
                "assert(b.ratio == 1.5 and b.deinit_written == 'kept')\n",
            "storage_second_restart",
        );
    }
}

test "Lua storage works in memory without a script directory and writes no files" {
    const io = std.testing.io;
    const cwd = std.Io.Dir.cwd();
    try testing.expectError(error.FileNotFound, cwd.statFile(io, "miyu-storage", .{}));
    var rom: [0x200]u8 = @splat(0);
    var core = try Core.init(.gba, &rom);
    {
        var script = try Script.init(&core);
        defer script.deinit();
        try testing.expect(script.scriptDir() == null);
        try expectLua(
            &script,
            "local b = assert(storage:getBucket('memory'))\n" ++
                "b.value = 41\n" ++
                "b:setStr('str', 'ok')\n" ++
                "assert(b:flush() == true)\n" ++
                "assert(storage:flushAll() == true)\n" ++
                "local again = assert(storage:getBucket('memory'))\n" ++
                "assert(again == b and again.value == 41 and again.str == 'ok')\n" ++
                "assert(storage:getBucket('../escape') == nil)\n" ++
                "assert(b:get('missing') == nil)\n",
            "memory_storage",
        );
    }
    // No script directory: nothing reached the working directory.
    try testing.expectError(error.FileNotFound, cwd.statFile(io, "miyu-storage", .{}));
    // In-memory values do not survive into a new Script.
    {
        var script = try Script.init(&core);
        defer script.deinit();
        try expectLua(
            &script,
            "local b = assert(storage:getBucket('memory'))\n" ++
                "assert(b.value == nil and b.str == nil)\n",
            "memory_storage_fresh",
        );
    }
}
