// SPDX-License-Identifier: MPL-2.0
//! `emu` system callbacks: machine model, clock rates, frame counters, ROM
//! header metadata, ROM checksums and `reset`. Timing constants mirror the
//! fixed per-frame cycle counts and clock rates of the two machines.
const std = @import("std");
const Core = @import("../../core.zig").Core;
const ctx = @import("ctx.zig");
const lua = @import("lua_c");

const gb_frame_cycles: u64 = 70224;
const gba_frame_cycles: u64 = 280896;
const gb_clock_hz: i64 = 4194304;
const gba_clock_hz: i64 = 16777216;

/// `C.PLATFORM` values: GBA is 0, GB is 1.
const platform_gba: i64 = 0;
const platform_gb: i64 = 1;

/// `emu:checksum(kind)` selectors.
const checksum_crc32: i64 = 0;
const checksum_md5: i64 = 1;
const checksum_sha1: i64 = 2;

// ROM header offsets. The GBA header holds a 12-byte title and 4-byte game
// code at the start of a 0xC0-byte block; GB headers carry the title at 0x134
// and, for CGB ROMs (CGB flag 0x33 at 0x14B), a 4-byte manufacturer code.
const gba_title_start = 0xa0;
const gba_code_start = 0xac;
const gba_header_end = 0xb0;

/// Callbacks-manager event dispatched after a successful `emu:reset`.
const reset_event = "reset";

const gb_title_start = 0x134;
const gb_cgb_title_end = 0x13f;
const gb_code_end = 0x143;
const gb_dmg_title_end = 0x144;
const gb_cgb_flag_offset = 0x14b;
const gb_header_end = 0x14c;

/// Adds machine model, clock, frame, ROM metadata, checksum and reset fields
/// to the `emu` table at the top of the stack; the table stays on top.
pub fn register(vm: *lua.lua_State) void {
    const functions = .{
        .{ "platform", platform },         .{ "frequency", frequency },
        .{ "frameCycles", frameCycles },   .{ "frameCounter", frameCounter },
        .{ "currentFrame", frameCounter }, .{ "romSize", romSize },
        .{ "getGameTitle", getGameTitle }, .{ "getGameCode", getGameCode },
        .{ "checksum", checksum },         .{ "reset", reset },
    };
    inline for (functions) |function| {
        lua.lua_pushcclosure(vm, function[1], 0);
        lua.lua_setfield(vm, -2, function[0]);
    }
}

/// Cycles in one video frame for the active machine.
fn cyclesPerFrame(core: *const Core) u64 {
    return switch (core.*) {
        .gb => gb_frame_cycles,
        .gba => gba_frame_cycles,
    };
}

/// `emu.platform()`: `C.PLATFORM.GBA` (0) or `C.PLATFORM.GB` (1).
fn platform(vm_opt: ?*lua.lua_State) callconv(.c) c_int {
    const vm = vm_opt.?;
    const value = if (ctx.coreFrom(vm).* == .gba) platform_gba else platform_gb;
    lua.lua_pushinteger(vm, value);
    return 1;
}

/// `emu.frequency()`: CPU clock in hertz.
fn frequency(vm_opt: ?*lua.lua_State) callconv(.c) c_int {
    const vm = vm_opt.?;
    const value = if (ctx.coreFrom(vm).* == .gba) gba_clock_hz else gb_clock_hz;
    lua.lua_pushinteger(vm, value);
    return 1;
}

/// `emu.frameCycles()`: cycles in one video frame.
fn frameCycles(vm_opt: ?*lua.lua_State) callconv(.c) c_int {
    const vm = vm_opt.?;
    lua.lua_pushinteger(vm, @intCast(cyclesPerFrame(ctx.coreFrom(vm))));
    return 1;
}

/// `emu.frameCounter()` / `emu.currentFrame()`: completed frames, derived from
/// the cycle counter so it also reflects frames run before the script started.
fn frameCounter(vm_opt: ?*lua.lua_State) callconv(.c) c_int {
    const vm = vm_opt.?;
    const core = ctx.coreFrom(vm);
    const total_cycles = switch (core.*) {
        inline else => |*machine| machine.cycles,
    };
    lua.lua_pushinteger(vm, @intCast(total_cycles / cyclesPerFrame(core)));
    return 1;
}

/// `emu.romSize()`: loaded ROM size in bytes.
fn romSize(vm_opt: ?*lua.lua_State) callconv(.c) c_int {
    const vm = vm_opt.?;
    const size: u64 = switch (ctx.coreFrom(vm).*) {
        .gb => |*machine| machine.bus.rom.len,
        .gba => |*machine| machine.bus.rom.len,
    };
    lua.lua_pushinteger(vm, @intCast(size));
    return 1;
}

/// Truncates `bytes` at the first NUL; returns the whole slice when none.
fn sliceToNul(bytes: []const u8) []const u8 {
    const end = std.mem.indexOfScalar(u8, bytes, 0) orelse bytes.len;
    return bytes[0..end];
}

/// Game title from the ROM header: 12-byte GBA title, or the GB title zone
/// (11 bytes for CGB ROMs, 16 bytes otherwise). Empty when the ROM is too
/// short to hold the header.
fn gameTitle(core: *const Core) []const u8 {
    return switch (core.*) {
        .gba => |*machine| blk: {
            const rom = machine.bus.rom;
            if (rom.len < gba_header_end) break :blk "";
            break :blk sliceToNul(rom[gba_title_start..gba_code_start]);
        },
        .gb => |*machine| blk: {
            const rom = machine.bus.rom;
            if (rom.len < gb_header_end) break :blk "";
            if (rom[gb_cgb_flag_offset] == 0x33) {
                break :blk sliceToNul(rom[gb_title_start..gb_cgb_title_end]);
            }
            break :blk sliceToNul(rom[gb_title_start..gb_dmg_title_end]);
        },
    };
}

/// Game code from the ROM header: 4-byte GBA code, or the GB manufacturer
/// code when the CGB flag is 0x33. Empty when absent or the ROM is too short.
fn gameCode(core: *const Core) []const u8 {
    return switch (core.*) {
        .gba => |*machine| blk: {
            const rom = machine.bus.rom;
            if (rom.len < gba_header_end) break :blk "";
            break :blk sliceToNul(rom[gba_code_start..gba_header_end]);
        },
        .gb => |*machine| blk: {
            const rom = machine.bus.rom;
            if (rom.len < gb_header_end or rom[gb_cgb_flag_offset] != 0x33) break :blk "";
            break :blk sliceToNul(rom[gb_cgb_title_end..gb_code_end]);
        },
    };
}

/// `emu.getGameTitle()`: ROM header title with NUL padding removed.
fn getGameTitle(vm_opt: ?*lua.lua_State) callconv(.c) c_int {
    const vm = vm_opt.?;
    return ctx.pushString(vm, gameTitle(ctx.coreFrom(vm)));
}

/// `emu.getGameCode()`: ROM header game code with NUL padding removed.
fn getGameCode(vm_opt: ?*lua.lua_State) callconv(.c) c_int {
    const vm = vm_opt.?;
    return ctx.pushString(vm, gameCode(ctx.coreFrom(vm)));
}

/// `emu.checksum(kind)`: ROM digest for `kind` 0 (CRC32, big-endian bytes),
/// 1 (MD5) or 2 (SHA1); unknown selectors yield nil.
fn checksum(vm_opt: ?*lua.lua_State) callconv(.c) c_int {
    const vm = vm_opt.?;
    const core = ctx.coreFrom(vm);
    const rom = switch (core.*) {
        .gb => |*machine| machine.bus.rom,
        .gba => |*machine| machine.bus.rom,
    };
    const kind = ctx.integerArg(vm, ctx.argBase(vm));
    switch (kind) {
        checksum_crc32 => {
            var digest: [4]u8 = undefined;
            std.mem.writeInt(u32, &digest, std.hash.crc.@"CRC-32/ISO-HDLC".hash(rom), .big);
            return ctx.pushString(vm, &digest);
        },
        checksum_md5 => {
            var digest: [std.crypto.hash.Md5.digest_length]u8 = undefined;
            std.crypto.hash.Md5.hash(rom, &digest, .{});
            return ctx.pushString(vm, &digest);
        },
        checksum_sha1 => {
            var digest: [std.crypto.hash.Sha1.digest_length]u8 = undefined;
            std.crypto.hash.Sha1.hash(rom, &digest, .{});
            return ctx.pushString(vm, &digest);
        },
        else => {
            lua.lua_pushnil(vm);
            return 1;
        },
    }
}

/// `emu:reset([timestamp])`: resets the machine while preserving battery data,
/// then dispatches the `reset` callbacks-manager event. The optional argument
/// is the Unix timestamp used for RTC battery trailers (default 0). Returns
/// false without dispatching when `Core.reset` fails; errors raised by reset
/// callbacks are contained by the callbacks manager's protected dispatch, and
/// a failing dispatcher also yields false. A successful reset marks the script
/// as started so the next frame does not fire `start` again.
fn reset(vm_opt: ?*lua.lua_State) callconv(.c) c_int {
    const vm = vm_opt.?;
    const now = ctx.integerArg(vm, ctx.argBase(vm));
    ctx.coreFrom(vm).reset(std.heap.c_allocator, now) catch {
        lua.lua_pushboolean(vm, 0);
        return 1;
    };
    const ok = dispatchResetEvent(vm);
    lua.lua_pushboolean(vm, @intFromBool(ok));
    return 1;
}

/// Calls `__miyu_dispatch_event("reset")` directly so a missing dispatcher or a
/// raised error yields false with a balanced stack instead of escaping the C
/// callback. On success the script is marked started.
fn dispatchResetEvent(vm: *lua.lua_State) bool {
    const top = lua.lua_gettop(vm);
    _ = lua.lua_getglobal(vm, "__miyu_dispatch_event");
    if (lua.lua_type(vm, -1) != lua.LUA_TFUNCTION) {
        lua.lua_settop(vm, top);
        return false;
    } else {
        _ = lua.lua_pushlstring(vm, reset_event, reset_event.len);
        if (lua.lua_pcallk(vm, 1, 0, 0, 0, null) != lua.LUA_OK) {
            lua.lua_settop(vm, top);
            return false;
        }
        lua.lua_settop(vm, top);
    }
    lua.lua_pushboolean(vm, 1);
    lua.lua_setfield(vm, lua.LUA_REGISTRYINDEX, ctx.started_registry_key);
    return true;
}
