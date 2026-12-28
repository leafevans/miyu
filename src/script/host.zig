// SPDX-License-Identifier: MPL-2.0
//! Optional Lua 5.4 scripting host facade. `Script` owns the VM lifecycle
//! (open, embedded preludes, error tracking, callbacks-manager dispatch, frame
//! hooks and storage flush); the focused modules in `api/` register the `emu`
//! and storage callbacks. The vendored PUC Lua runtime links into the `miyu`
//! package module; `miyu-core` stays pure Zig.
const std = @import("std");
const Core = @import("../core.zig").Core;
const image_api = @import("image.zig");
/// Translated from vendor/lua headers by build.zig (`addTranslateC`).
const lua = @import("lua_c");
const callbacks_lua = @embedFile("callbacks.lua");
const stdlib_lua = @embedFile("stdlib.lua");
const storage_lua = @embedFile("storage.lua");
const ctx = @import("api/ctx.zig");
const emu_api = @import("api/emu.zig");
const memory_api = @import("api/memory.zig");
const state_api = @import("api/state.zig");
const storage_api = @import("api/storage.zig");
const system_api = @import("api/system.zig");

/// Owns a Lua state over a borrowed `Core`; `deinit` flushes storage and closes
/// the VM. The core must outlive the script.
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

    /// Creates a Lua state, opens standard libraries, loads the embedded
    /// preludes and registers the `emu`, `image` and storage APIs. The core is
    /// borrowed and must outlive the script.
    pub fn init(core: *Core) !Script {
        const vm = lua.luaL_newstate() orelse return error.LuaInitFailed;
        lua.luaL_openlibs(vm);
        lua.lua_pushlightuserdata(vm, core);
        lua.lua_setfield(vm, lua.LUA_REGISTRYINDEX, ctx.core_registry_key);
        var self: Script = .{ .state = vm, .core = core };
        errdefer {
            self.releaseResources();
            lua.lua_close(vm);
        }
        self.registerEmu();
        image_api.register(vm);
        storage_api.install(vm);
        try self.loadPreludes();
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
        const dir = try storage_api.resolveScriptDir(path);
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
        lua.lua_setfield(self.state, lua.LUA_REGISTRYINDEX, ctx.script_dir_registry_key);
        if (self.script_dir) |old| std.heap.c_allocator.free(old);
        self.script_dir = copy;
    }

    /// Resolved script directory, or null when no path was configured.
    pub fn scriptDir(self: *const Script) ?[]const u8 {
        return if (self.script_dir) |dir| dir else null;
    }

    /// Flushes pending storage writes, closes the Lua VM and frees host-owned
    /// buffers. The borrowed Core is left untouched.
    pub fn deinit(self: *Script) void {
        storage_api.flushAll(self.state);
        self.releaseResources();
        lua.lua_close(self.state);
        self.* = undefined;
    }

    /// Frees error text, battery scratch buffers and the script directory. Does
    /// not close the VM so it can run from `init`'s error path.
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

    /// Loads the embedded preludes in order: callbacks manager, stdlib shim,
    /// storage shim. A failure clears the Lua error and reports
    /// `error.LuaInitFailed`.
    fn loadPreludes(self: *Script) !void {
        const preludes = .{
            .{ callbacks_lua, "=miyu_callbacks" },
            .{ stdlib_lua, "=miyu_stdlib" },
            .{ storage_lua, "=miyu_storage" },
        };
        inline for (preludes) |prelude| {
            self.load(prelude[0], prelude[1]) catch {
                self.clearError();
                return error.LuaInitFailed;
            };
        }
    }

    /// Allocates the latched battery image and its scratch copy, both sized for
    /// the current machine and filled from the current raw battery.
    fn captureBattery(self: *Script) !void {
        const size = self.core.batterySize();
        const last = try std.heap.c_allocator.alloc(u8, size);
        errdefer std.heap.c_allocator.free(last);
        const now = try std.heap.c_allocator.alloc(u8, size);
        errdefer std.heap.c_allocator.free(now);
        // A failed read (for example MBC6 with no attached flash buffer,
        // where batterySize() still includes the 1 MiB flash) must not leave
        // `last` undefined and then copy it into the latched images. Zero it
        // first, matching the size-change path in refreshBattery.
        @memset(last, 0);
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
        _ = lua.lua_getfield(self.state, lua.LUA_REGISTRYINDEX, ctx.started_registry_key);
        const active = lua.lua_toboolean(self.state, -1) != 0;
        lua.lua_settop(self.state, -2);
        return active;
    }

    fn setStarted(self: *Script, active: bool) void {
        lua.lua_pushboolean(self.state, @intFromBool(active));
        lua.lua_setfield(self.state, lua.LUA_REGISTRYINDEX, ctx.started_registry_key);
    }

    /// Last Lua error text from `load`, `frame`, `dispatch` or `setScriptPath`,
    /// or null after a success.
    pub fn lastError(self: *const Script) ?[]const u8 {
        return if (self.last_error) |message| message else null;
    }

    fn clearError(self: *Script) void {
        if (self.last_error) |message| std.heap.c_allocator.free(message);
        self.last_error = null;
    }

    /// Captures the Lua error on top of the stack (when there is one) into
    /// `last_error`, restores the stack to `base_top` and reports
    /// `error.LuaError`.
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
    /// details in `lastError()`. `name` is the chunk name used in Lua error
    /// messages (truncated to 255 bytes); pass the source path or a test label.
    pub fn load(self: *Script, source: []const u8, name: []const u8) !void {
        self.clearError();
        const top = lua.lua_gettop(self.state);
        var name_buffer: [256]u8 = undefined;
        const name_len = @min(name.len, name_buffer.len - 1);
        @memcpy(name_buffer[0..name_len], name[0..name_len]);
        name_buffer[name_len] = 0;
        const status = lua.luaL_loadbufferx(self.state, source.ptr, source.len, @ptrCast(&name_buffer), null);
        if (status != lua.LUA_OK) return self.fail(top);
        if (lua.lua_pcallk(self.state, 0, 0, 0, 0, null) != lua.LUA_OK) return self.fail(top);
        lua.lua_settop(self.state, top);
    }

    /// Resets the emulated machine, then dispatches the `reset` callback event.
    /// Host-facing equivalent of `emu:reset()`, which also dispatches `reset`
    /// after a successful reset.
    pub fn reset(self: *Script, now: i64) !void {
        try self.core.reset(std.heap.c_allocator, now);
        self.setStarted(true);
        try self.dispatch("reset");
    }

    /// Dispatches a named callbacks-manager event to Lua callbacks. Hosts use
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

    /// Runs the automatic per-frame callbacks, then the `frame` manager event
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

    /// Builds the global `emu` table by letting each API module add its fields
    /// and attaching the image `screenshot` callback last.
    fn registerEmu(self: *Script) void {
        const vm = self.state;
        lua.lua_createtable(vm, 0, 42);
        emu_api.register(vm);
        memory_api.register(vm, self.core);
        state_api.register(vm);
        system_api.register(vm);
        lua.lua_pushcclosure(vm, image_api.luaScreenshot, 0);
        lua.lua_setfield(vm, -2, "screenshot");
        lua.lua_setglobal(vm, "emu");
    }
};

test {
    _ = @import("tests.zig");
}
