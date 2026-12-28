// SPDX-License-Identifier: MPL-2.0
//! Optional CPU data-access hook shared by the timed GBA/GB bus views and the
//! debugger. It is a standalone leaf module so bus code can import it without
//! pulling in the debugger, and it lives outside the machine structs so
//! snapshots and hot field offsets stay unchanged.
//!
//! The debugger arms one thread-local slot per step. When no debugger steps,
//! `active` is 0 and `note` costs one not-taken branch per data access.
//! GB instruction fetches share the timed bus read path and do call `note`; the
//! debugger filters them against the live PC. GBA fetches bypass the hooked
//! data methods. DMA and host/debugger memory R/W don't call `note`.
const std = @import("std");

/// One CPU data access observed by the hook.
pub const Access = struct {
    address: u32,
    size: u8,
    is_write: bool,
    /// Transferred data: written value or read result, zero-extended.
    value: u32,
};

/// Callback invoked synchronously for each observed CPU data access; `ctx` is
/// the pointer passed to `arm`.
pub const Callback = *const fn (ctx: *anyopaque, access: Access) void;

const Slot = struct {
    bus: ?*anyopaque = null,
    ctx: ?*anyopaque = null,
    callback: ?Callback = null,
};

threadlocal var slot: Slot = .{};
/// Armed-debuggers count across threads; the hot-path guard.
var active: usize = 0;

/// Arms `callback` for CPU accesses on `bus` (calling thread). Callers keep at
/// most one armed slot per thread (the debugger arms around one step);
/// `disarm` must run on the same thread.
pub fn arm(bus: *anyopaque, ctx: *anyopaque, callback: Callback) void {
    slot = .{ .bus = bus, .ctx = ctx, .callback = callback };
    active += 1;
}

/// Disarms the calling thread's slot; no-op if not armed.
pub fn disarm() void {
    if (slot.callback == null) return;
    slot = .{};
    if (active != 0) active -= 1;
}

/// Reports one CPU data access on `bus`. Never allocates/panics; with no
/// debugger armed this is a single branch.
pub inline fn note(bus: *anyopaque, address: u32, size: u8, is_write: bool, value: u32) void {
    if (active == 0) return;
    const cb = slot.callback orelse return;
    if (@intFromPtr(slot.bus) != @intFromPtr(bus)) return;
    cb(slot.ctx.?, .{ .address = address, .size = size, .is_write = is_write, .value = value });
}

/// True while any debugger on any thread has an access hook armed; the GBA JIT
/// bails to the interpreter so watchpoints and access logs still observe every
/// data access.
pub inline fn isArmed() bool {
    return active != 0;
}

/// A hook resolved for one bus at an instruction boundary. Timed buses cache
/// this once per CPU step so each data access tests a local null instead of
/// reloading the global armed count and re-checking the slot bus/callback. The
/// debugger arms before `Core.step` and disarms after it, so the cached value
/// is constant for the whole instruction.
pub const Armed = struct {
    ctx: *anyopaque,
    callback: Callback,

    pub inline fn note(self: Armed, address: u32, size: u8, is_write: bool, value: u32) void {
        self.callback(self.ctx, .{ .address = address, .size = size, .is_write = is_write, .value = value });
    }
};

/// Resolves the calling thread's armed hook for `bus`, or null when this bus
/// has no observer. Callers outside an instruction should use `note` instead.
pub inline fn capture(bus: *anyopaque) ?Armed {
    if (active == 0) return null;
    const cb = slot.callback orelse return null;
    if (@intFromPtr(slot.bus) != @intFromPtr(bus)) return null;
    return .{ .ctx = slot.ctx.?, .callback = cb };
}

test "hook ignores unrelated buses and disarms cleanly" {
    const State = struct {
        hits: usize = 0,
        fn onAccess(ctx: *anyopaque, access: Access) void {
            const s: *@This() = @ptrCast(@alignCast(ctx));
            s.hits += access.size;
        }
    };
    var state: State = .{};
    var bus_a: u8 = 0;
    var bus_b: u8 = 0;
    arm(&bus_a, &state, State.onAccess);
    note(&bus_b, 0x100, 1, false, 7);
    try std.testing.expectEqual(@as(usize, 0), state.hits);
    note(&bus_a, 0x200, 2, true, 0x1234);
    try std.testing.expectEqual(@as(usize, 2), state.hits);
    disarm();
    note(&bus_a, 0x200, 4, true, 0);
    try std.testing.expectEqual(@as(usize, 2), state.hits);
}

test "captured hook fires only for its own bus and stays inert otherwise" {
    const State = struct {
        hits: usize = 0,
        fn onAccess(ctx: *anyopaque, access: Access) void {
            const s: *@This() = @ptrCast(@alignCast(ctx));
            s.hits += access.value;
        }
    };
    var state: State = .{};
    var bus_a: u8 = 0;
    var bus_b: u8 = 0;
    try std.testing.expect(capture(&bus_a) == null);
    arm(&bus_a, &state, State.onAccess);
    const armed = capture(&bus_a).?;
    try std.testing.expect(capture(&bus_b) == null);
    armed.note(0x100, 1, false, 3);
    try std.testing.expectEqual(@as(usize, 3), state.hits);
    disarm();
    try std.testing.expect(capture(&bus_a) == null);
}
