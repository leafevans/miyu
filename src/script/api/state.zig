// SPDX-License-Identifier: MPL-2.0
//! Buffered-state and battery callbacks: `saveStateBuffer`, `loadStateBuffer`,
//! `getSaveData` and `setSaveData`, plus the SAVESTATE-flag preservation logic
//! for raw battery bytes and RTC state. Snapshot and battery bytes are staged
//! in Lua-managed userdata buffers, so an allocation error while pushing the
//! result string cannot leak host memory.
const std = @import("std");
const Core = @import("../../core.zig").Core;
const Snapshot = @import("../../snapshot.zig");
const GbaRtc = @import("../../gba/rtc.zig");
const GbRtc = @import("../../gb/rtc.zig").Rtc;
const GbClock = @import("../../cartridge/clock_mapper.zig").ClockMapper;
const GbaSaveKind = @import("../../gba/save.zig").Kind;
const ctx = @import("ctx.zig");
const lua = @import("lua_c");

/// `C.SAVESTATE.SAVEDATA`: restore raw battery bytes from the snapshot.
const flag_savedata: u32 = 2;
/// `C.SAVESTATE.RTC`: restore RTC state from the snapshot.
const flag_rtc: u32 = 8;
/// `C.SAVESTATE.ALL`: every bit the stdlib constants define.
const all_flags: u32 = 31;
/// Default `loadStateBuffer` flags (29): keep the current battery bytes and
/// restore RTC state from the snapshot.
const default_load_flags: u32 = all_flags & ~flag_savedata;

/// Adds buffered-state and battery fields to the `emu` table at the top of the
/// stack; the table stays on top.
pub fn register(vm: *lua.lua_State) void {
    const functions = .{
        .{ "saveStateBuffer", saveStateBuffer },
        .{ "loadStateBuffer", loadStateBuffer },
        .{ "getSaveData", getSaveData },
        .{ "setSaveData", setSaveData },
    };
    inline for (functions) |function| {
        lua.lua_pushcclosure(vm, function[1], 0);
        lua.lua_setfield(vm, -2, function[0]);
    }
}

/// `emu:saveStateBuffer([flags])`: returns a binary snapshot string, or no
/// value when allocation fails. Miyu has no extdata or screenshot payloads, so
/// the snapshot always carries the full machine state (CPU, RAM, battery and
/// RTC); `flags` is accepted for API compatibility, cannot strip the battery or
/// RTC on save, and unsupported bits are ignored.
fn saveStateBuffer(vm_opt: ?*lua.lua_State) callconv(.c) c_int {
    const vm = vm_opt.?;
    const core = ctx.coreFrom(vm);
    const size = Snapshot.encodedLen(core) catch return 0;
    const pointer = lua.lua_newuserdatauv(vm, size, 0) orelse return 0;
    const buffer: []u8 = @as([*]u8, @ptrCast(pointer))[0..size];
    _ = Snapshot.encodeInto(core, buffer) catch return 0;
    _ = ctx.pushString(vm, buffer);
    return 1;
}

/// `emu:loadStateBuffer(snapshot[, flags[, timestamp]])`: loads a snapshot
/// passed as a Lua string and returns true on success, false otherwise.
/// `flags` defaults to 29 (`ALL & ~SAVEDATA`), keeping the current raw battery
/// unless SAVEDATA is set; RTC state comes from the snapshot unless the RTC
/// bit is clear. With both bits clear the current battery and RTC survive the
/// load while CPU, RAM and the rest come from the snapshot. `timestamp` is
/// accepted for API compatibility; preserved RTC state is copied exactly, so
/// loading never consults the wall clock.
fn loadStateBuffer(vm_opt: ?*lua.lua_State) callconv(.c) c_int {
    const vm = vm_opt.?;
    const base = ctx.argBase(vm);
    const data = ctx.stringArg(vm, base) orelse {
        lua.lua_pushboolean(vm, 0);
        return 1;
    };
    var is_number: c_int = 0;
    const raw_flags = lua.lua_tointegerx(vm, base + 1, &is_number);
    const flags: u32 = if (is_number != 0) ctx.fromInteger(u32, raw_flags) else default_load_flags;
    // The optional `timestamp` argument (base + 2) is accepted for API
    // compatibility and ignored: preserved RTC state is copied exactly.
    const loaded = blk: {
        loadStatePreserving(ctx.coreFrom(vm), data, flags) catch break :blk false;
        break :blk true;
    };
    lua.lua_pushboolean(vm, @intFromBool(loaded));
    return 1;
}

/// `emu:getSaveData([timestamp])`: returns raw battery bytes; the optional
/// argument is Unix seconds for RTC cartridges (defaults to 0). Yields no
/// value when allocation or serialization fails.
fn getSaveData(vm_opt: ?*lua.lua_State) callconv(.c) c_int {
    const vm = vm_opt.?;
    const core = ctx.coreFrom(vm);
    const size = core.saveSize();
    const now = ctx.integerArg(vm, ctx.argBase(vm) + 1);
    const pointer = lua.lua_newuserdatauv(vm, size, 0) orelse return 0;
    const buffer: []u8 = @as([*]u8, @ptrCast(pointer))[0..size];
    core.writeSave(buffer, now) catch return 0;
    _ = ctx.pushString(vm, buffer);
    return 1;
}

/// `emu:setSaveData(bytes[, timestamp])`: applies battery bytes; the optional
/// argument is Unix seconds for RTC cartridges (defaults to 0). Returns true
/// on success and false for a missing string or a size/save error.
fn setSaveData(vm_opt: ?*lua.lua_State) callconv(.c) c_int {
    const vm = vm_opt.?;
    const base = ctx.argBase(vm);
    const data = ctx.stringArg(vm, base) orelse {
        lua.lua_pushboolean(vm, 0);
        return 1;
    };
    const now = ctx.integerArg(vm, base + 1);
    const applied = blk: {
        ctx.coreFrom(vm).loadSave(data, now) catch break :blk false;
        break :blk true;
    };
    lua.lua_pushboolean(vm, @intFromBool(applied));
    return 1;
}

// Debug builds copy a ~727 KiB `Core` for every `switch (core.*)`. Each
// capture/restore step below is therefore a separate noinline helper: only one
// such frame is ever live at a time and none of them is on the stack while
// `Core.loadState` runs (two nested copies overflow the Windows 1 MiB stack).

/// Copies the current raw battery bytes (no RTC trailer) into a heap buffer.
/// Uses a tag comparison plus in-place payload pointers instead of a value
/// switch so Debug builds never materialize a ~727 KiB temporary `Core`.
noinline fn captureRawBattery(core: *Core, out: *?[]u8) !void {
    if (core.* == .gba) {
        const machine = &core.gba;
        const bytes = machine.bus.save.bytes();
        const buffer = try std.heap.c_allocator.alloc(u8, bytes.len);
        errdefer std.heap.c_allocator.free(buffer);
        @memcpy(buffer, bytes);
        out.* = buffer;
        return;
    }
    const machine = &core.gb;
    const ram_size = machine.bus.ram_size;
    const flash_size = machine.bus.flashSize();
    // MBC6's flash buffer is caller-owned and may be absent (Core.writeSave,
    // readBattery and snapshot decode all report MissingFlashBuffer). Surface
    // that as a failed load instead of dereferencing a null buffer.
    if (flash_size != 0 and machine.bus.flash == null) return error.MissingFlashBuffer;
    const buffer = try std.heap.c_allocator.alloc(u8, ram_size + flash_size);
    errdefer std.heap.c_allocator.free(buffer);
    @memcpy(buffer[0..ram_size], machine.bus.sram[0..ram_size]);
    if (flash_size != 0) @memcpy(buffer[ram_size..], machine.bus.flash.?[0..flash_size]);
    out.* = buffer;
}

/// Save device kind of the current raw battery bytes; GB saves use no GBA kind.
noinline fn captureSaveKind(core: *Core) GbaSaveKind {
    if (core.* == .gba) return core.gba.bus.save.kind;
    return .none;
}

/// Copies the GBA RTC state, if the active machine is a GBA.
noinline fn captureGbaRtc(core: *Core, out: *GbaRtc) void {
    if (core.* == .gba) out.* = core.gba.bus.rtc;
}

/// Copies the GB RTC and MBC3 clock-mapper state, if the active machine is a GB.
noinline fn captureGbRtc(core: *Core, rtc: *GbRtc, clock: *GbClock) void {
    if (core.* == .gb) {
        rtc.* = core.gb.bus.rtc;
        clock.* = core.gb.bus.clock_mapper;
    }
}

/// Restores the GBA RTC state, if the active machine is a GBA.
noinline fn restoreGbaRtc(core: *Core, saved: *const GbaRtc) void {
    if (core.* == .gba) core.gba.bus.rtc = saved.*;
}

/// Restores the GB RTC and MBC3 clock-mapper state, if the active machine is a GB.
noinline fn restoreGbRtc(core: *Core, rtc: *const GbRtc, clock: *const GbClock) void {
    if (core.* == .gb) {
        core.gb.bus.rtc = rtc.*;
        core.gb.bus.clock_mapper = clock.*;
    }
}

/// Restores the preserved raw battery bytes and the save device type they
/// belong to; the snapshot's battery bytes are discarded by this overwrite.
noinline fn restoreRawBattery(core: *Core, data: []const u8, kind: GbaSaveKind) !void {
    if (core.* == .gba) {
        const machine = &core.gba;
        machine.bus.save.kind = kind;
        const bytes = machine.bus.save.bytes();
        if (bytes.len != data.len) return error.InvalidSaveSize;
        @memcpy(bytes, data);
        return;
    }
    const machine = &core.gb;
    const ram_size = machine.bus.ram_size;
    const flash_size = machine.bus.flashSize();
    if (data.len != ram_size + flash_size) return error.InvalidSaveSize;
    @memcpy(machine.bus.sram[0..ram_size], data[0..ram_size]);
    if (flash_size != 0) {
        const flash = machine.bus.flash orelse return error.MissingFlashBuffer;
        @memcpy(flash, data[ram_size..]);
    }
}

/// Applies the SAVESTATE flags around `Core.loadState`: a clear SAVEDATA bit
/// keeps the current raw battery bytes and a clear RTC bit keeps the current
/// RTC state, while the snapshot still supplies CPU/RAM and the rest of the
/// machine. Both clear keeps battery and RTC; both set restores everything
/// from the snapshot. This frame only holds the small saved RTC values and the
/// battery pointer, so no `Core` copy is live across `loadState`.
fn loadStatePreserving(core: *Core, data: []const u8, flags: u32) !void {
    const keep_battery = flags & flag_savedata == 0;
    const keep_rtc = flags & flag_rtc == 0;
    var saved_battery: ?[]u8 = null;
    defer if (saved_battery) |bytes| std.heap.c_allocator.free(bytes);
    var saved_kind: GbaSaveKind = .none;
    var gba_rtc: GbaRtc = undefined;
    var gb_rtc: GbRtc = undefined;
    var gb_clock: GbClock = undefined;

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
