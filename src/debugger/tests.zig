// SPDX-License-Identifier: MPL-2.0
//! Behaviour tests for the debugger facade: breakpoints, watchpoints, the
//! access log, stepping (`next`/`finish`) and stack walking. Disassembly
//! cases live beside the decoder in `disasm.zig`.

const std = @import("std");
const Core = @import("../core.zig").Core;
const Model = @import("../core.zig").Model;
const Debugger = @import("debugger.zig");
const Symbols = @import("symbols.zig").Symbols;
const SymbolEntry = @import("symbols.zig").Entry;

const TestRig = struct {
    core: *Core,
    dbg: Debugger,

    fn init(model: Model, rom: []const u8) !TestRig {
        const core = try std.heap.page_allocator.create(Core);
        errdefer std.heap.page_allocator.destroy(core);
        core.* = try Core.init(model, rom);
        return .{ .core = core, .dbg = Debugger.init(core) };
    }

    fn deinit(self: *TestRig) void {
        std.heap.page_allocator.destroy(self.core);
    }
};

fn pokeWord32(dbg: *Debugger, addr: u32, value: u32) void {
    for (0..4) |i| dbg.poke(addr + @as(u32, @intCast(i)), @truncate(value >> @as(u5, @intCast(i * 8))));
}

fn pokeWord16(dbg: *Debugger, addr: u32, value: u16) void {
    dbg.poke(addr, @truncate(value));
    dbg.poke(addr + 1, @truncate(value >> 8));
}

test "GB breakpoint priority, trace ownership and bounded loop" {
    var rom: [0x150]u8 = @splat(0);
    @memcpy(rom[0x100..0x106], &[_]u8{ 0x3e, 42, 0x18, 0xfe, 0xcb, 0x7c });
    var core = try Core.init(.gb, &rom);
    var dbg = Debugger.init(&core);
    try dbg.addBreakpoint(0x102);
    try dbg.addBreakpoint(0x102);
    try std.testing.expectError(error.InvalidAddress, dbg.addBreakpoint(65536));
    var history: [1]Debugger.Trace = undefined;
    const hit = try dbg.runTraced(1, &history);
    try std.testing.expect(hit.reason == .breakpoint and hit.steps == 1 and hit.pc == 0x102);
    try std.testing.expectEqualStrings("ld a, $2a", history[0].instruction.text());
    try std.testing.expect(history[0].regs.gb.a == 1 and dbg.registers().gb.a == 42);
    try std.testing.expect((try dbg.run(0)).reason == .breakpoint);
    const branch = try dbg.step();
    try std.testing.expectEqualStrings("jr $0102", branch.instruction.text());
    try std.testing.expect(branch.cycles > 0 and dbg.removeBreakpoint(0x102));
    const stop = try dbg.runTraced(4, &history);
    try std.testing.expect(stop.reason == .budget and stop.steps == 4 and stop.pc == 0x102);
    try std.testing.expectEqualStrings("bit 7, h", dbg.disassemble(0x104).text());
}

test "GBA byte view preserves EEPROM and decodes both modes" {
    const rom = [_]u8{ 42, 0, 0xa0, 0xe3, 0xfe, 0xff, 0xff, 0xea, 0xfe, 0xe7, 0, 0 };
    var core = try Core.init(.gba, &rom);
    try core.setSaveKind(.eeprom512);
    core.gba.bus.save.output_bits = 8;
    var dbg = Debugger.init(&core);
    _ = dbg.disassemble(0x0d000000);
    try std.testing.expectEqual(8, core.gba.bus.save.output_bits);
    const before = try dbg.step();
    try std.testing.expectEqualStrings("mov r0, #42", before.instruction.text());
    try std.testing.expect(before.regs.gba.r[0] == 0 and dbg.registers().gba.r[0] == 42);
    try std.testing.expectEqualStrings("b 0x08000004", dbg.trace().instruction.text());
    core.gba.cpu.cpsr |= 32;
    try std.testing.expectEqualStrings("b 0x08000008", dbg.disassemble(0x08000008).text());
    // 0x0000 is a defined Thumb-1 LSLS r0, r0, #0; unallocated Thumb patterns
    // (e.g. 0xDE00) still fall back to .hword, tested below.
    try std.testing.expectEqualStrings("lsls r0, r0, #0", dbg.disassemble(0x0800000a).text());
}

test "change watchpoints stop on the instruction that modifies watched bytes" {
    var rom: [0x150]u8 = @splat(0);
    // ld a,$42; ld ($c000),a; ld a,$43; ld ($c001),a; jr -2
    @memcpy(rom[0x100..0x10c], &[_]u8{ 0x3e, 0x42, 0xea, 0x00, 0xc0, 0x3e, 0x43, 0xea, 0x01, 0xc0, 0x18, 0xfe });
    var core = try Core.init(.gb, &rom);
    var dbg = Debugger.init(&core);
    try std.testing.expectError(error.InvalidWatchpointLength, dbg.addWatchpoint(0xc000, 0));
    try std.testing.expectError(error.InvalidAddress, dbg.addWatchpoint(0xffff, 2));
    try dbg.addWatchpoint(0xc000, 2);
    const stop = try dbg.run(10);
    try std.testing.expect(stop.reason == .watchpoint and stop.steps == 2 and stop.pc == 0x105);
    try std.testing.expectEqual(@as(?u32, 0xc000), stop.watch);
    try std.testing.expect(dbg.watch_hit.? == 0xc000 and dbg.peek(0xc000) == 0x42);
    try std.testing.expectEqual(@as(u8, 0x42), dbg.peek(0xc000));
    try std.testing.expectEqual(@as(u8, 0x42), core.gb.bus.wram[0]);
    // Next step changes the same watched range at its second byte.
    const next_stop = try dbg.run(2);
    try std.testing.expect(next_stop.reason == .watchpoint and next_stop.steps == 2 and next_stop.watch.? == 0xc001);
    dbg.clearWatchpoints();
    const after = try dbg.run(100);
    try std.testing.expect(after.reason == .budget);
}

test "debugger traces expose the ELF symbol covering the next PC" {
    const rom = [_]u8{ 0, 0, 0xa0, 0xe3 };
    var core = try Core.init(.gba, &rom);
    var entries = [_]SymbolEntry{.{ .address = 0x08000000, .size = 4, .name = "main" }};
    var bytes: [0]u8 = .{};
    var symbols: Symbols = .{ .bytes = bytes[0..], .entries = entries[0..] };
    var dbg = Debugger.init(&core);
    dbg.setSymbols(&symbols);
    try std.testing.expectEqualStrings("main", dbg.symbolAt(0x08000002).?);
    try std.testing.expectEqualStrings("main", dbg.trace().symbol.?);
    dbg.setSymbols(null);
    try std.testing.expect(dbg.trace().symbol == null);
}

test "GBA write, read and access watchpoints catch same-value writes and reads" {
    // mov r0,#42; mov r1,#0x02000000; str r0,[r1]; str r0,[r1]; ldr r2,[r1]; b .
    const rom = [_]u8{
        0x2a, 0x00, 0xa0, 0xe3,
        0x02, 0x14, 0xa0, 0xe3,
        0x00, 0x00, 0x81, 0xe5,
        0x00, 0x00, 0x81, 0xe5,
        0x00, 0x20, 0x91, 0xe5,
        0xfe, 0xff, 0xff, 0xea,
    };
    {
        var rig = try TestRig.init(.gba, &rom);
        defer rig.deinit();
        const dbg = &rig.dbg;
        // Seed the watched word with the value both stores write: a snapshot
        // diff would miss them, the CPU access hook must not.
        rig.core.gba.bus.ewram[0] = 42;
        try std.testing.expectError(error.InvalidWatchpointLength, dbg.addWatchpoint(0x02000000, 0));
        try std.testing.expectError(error.InvalidWatchpointLength, dbg.addWatchpoint(0x02000000, 33));
        // GBA has a full 32-bit space; ranges may end exactly at 2^32.
        try dbg.addWatchpointKind(0xffffffe0, 32, .write);
        try std.testing.expectError(error.InvalidAddress, dbg.addWatchpointKind(0xffffffe1, 32, .write));
        try dbg.addWatchpointKind(0xffffffff, 1, .write);
        dbg.clearWatchpoints();
        try dbg.addWatchpoint(0x02000000, 4);
        const first = try dbg.run(10);
        try std.testing.expect(first.reason == .watchpoint and first.steps == 3 and first.pc == 0x0800000c);
        try std.testing.expectEqual(@as(?u32, 0x02000000), first.watch);
        try std.testing.expect(first.watch_kind.? == .write);
        try std.testing.expect(dbg.watch_hit.? == 0x02000000 and dbg.watch_hit_kind.? == .write and dbg.watch_hit_index.? == 0);
        // The second store writes the same value again and still stops.
        const same = try dbg.run(10);
        try std.testing.expect(same.reason == .watchpoint and same.steps == 1 and same.pc == 0x08000010);
        try std.testing.expectEqual(@as(?u32, 0x02000000), same.watch);
        dbg.clearWatchpoints();
        try std.testing.expectEqual(@as(usize, 0), dbg.watchpointCount());
        // A read watchpoint ignores both stores and fires on the load.
        try dbg.addWatchpointKind(0x02000000, 4, .read);
        const read_stop = try dbg.run(10);
        try std.testing.expect(read_stop.reason == .watchpoint and read_stop.steps == 1 and read_stop.pc == 0x08000014);
        try std.testing.expect(read_stop.watch_kind.? == .read);
        try std.testing.expect(dbg.watch_hit_kind.? == .read);
        // Looping at `b .` has no data access: no more watchpoint stops.
        const idle = try dbg.run(10);
        try std.testing.expect(idle.reason == .budget and idle.watch == null and idle.watch_kind == null);
        try std.testing.expect(dbg.watch_hit == null);
    }
    // Read watchpoint from the start: both stores are ignored; the load is
    // step 5 and leaves the PC at `b .` (0x08000014).
    {
        var rig = try TestRig.init(.gba, &rom);
        defer rig.deinit();
        try rig.dbg.addWatchpointKind(0x02000000, 4, .read);
        const from_start = try rig.dbg.run(10);
        try std.testing.expect(from_start.reason == .watchpoint and from_start.steps == 5 and from_start.pc == 0x08000014);
        try std.testing.expect(from_start.watch_kind.? == .read);
    }
    // Access watchpoint: first the store, then the store again, then the load.
    {
        var rig = try TestRig.init(.gba, &rom);
        defer rig.deinit();
        const dbg = &rig.dbg;
        try dbg.addWatchpointKind(0x02000000, 4, .access);
        const a1 = try dbg.run(10);
        try std.testing.expect(a1.reason == .watchpoint and a1.steps == 3 and a1.pc == 0x0800000c and a1.watch_kind.? == .access);
        const a2 = try dbg.run(10);
        try std.testing.expect(a2.reason == .watchpoint and a2.steps == 1 and a2.pc == 0x08000010 and a2.watch_kind.? == .access);
        const a3 = try dbg.run(10);
        try std.testing.expect(a3.reason == .watchpoint and a3.steps == 1 and a3.pc == 0x08000014 and a3.watch_kind.? == .access);
    }
    // A range starting mid-word reports the first byte the access touches.
    {
        var rig = try TestRig.init(.gba, &rom);
        defer rig.deinit();
        try rig.dbg.addWatchpointKind(0x02000002, 2, .write);
        const mid = try rig.dbg.run(10);
        try std.testing.expect(mid.reason == .watchpoint and mid.steps == 3 and mid.watch.? == 0x02000002);
    }
    // A range the store does not touch never fires; the run hits its budget.
    {
        var rig = try TestRig.init(.gba, &rom);
        defer rig.deinit();
        try rig.dbg.addWatchpointKind(0x02000004, 2, .write);
        const miss = try rig.dbg.run(10);
        try std.testing.expect(miss.reason == .budget and miss.steps == 10);
    }
    // Access watchpoint on a read-only program also fires on the load.
    {
        const read_only = [_]u8{
            0x02, 0x14, 0xa0, 0xe3, // mov r1, #0x02000000
            0x00, 0x20, 0x91, 0xe5, // ldr r2, [r1]
            0xfe, 0xff, 0xff, 0xea, // b .
        };
        var rig = try TestRig.init(.gba, &read_only);
        defer rig.deinit();
        try rig.dbg.addWatchpointKind(0x02000000, 4, .access);
        const ro_stop = try rig.dbg.run(10);
        try std.testing.expect(ro_stop.reason == .watchpoint and ro_stop.steps == 2 and ro_stop.pc == 0x08000008);
        try std.testing.expect(ro_stop.watch_kind.? == .access);
    }
}

test "GB write, read and access watchpoints distinguish CPU data accesses" {
    // ld a,$42; ld ($c000),a; ld a,($c000); ld ($c000),a; jr -2
    var rom: [0x150]u8 = @splat(0);
    @memcpy(rom[0x100..0x10d], &[_]u8{ 0x3e, 0x42, 0xea, 0x00, 0xc0, 0xfa, 0x00, 0xc0, 0xea, 0x00, 0xc0, 0x18, 0xfe });
    {
        var rig = try TestRig.init(.gb, &rom);
        defer rig.deinit();
        const dbg = &rig.dbg;
        rig.core.gb.bus.wram[0] = 0x42; // the first store writes the same value
        // Legacy addWatchpoint is a write watchpoint and catches the same-value store.
        try dbg.addWatchpoint(0xc000, 1);
        const w1 = try dbg.run(10);
        try std.testing.expect(w1.reason == .watchpoint and w1.steps == 2 and w1.pc == 0x105);
        try std.testing.expectEqual(@as(?u32, 0xc000), w1.watch);
        try std.testing.expect(w1.watch_kind.? == .write);
        try std.testing.expectEqual(@as(u8, 0x42), dbg.peek(0xc000));
        // Read and second same-value write follow; only the write stops.
        const w2 = try dbg.run(10);
        try std.testing.expect(w2.reason == .watchpoint and w2.steps == 2 and w2.pc == 0x10b);
        try std.testing.expect(w2.watch_kind.? == .write);
        dbg.clearWatchpoints();
    }
    // Read watchpoint ignores the stores and fires on the load.
    {
        var rig = try TestRig.init(.gb, &rom);
        defer rig.deinit();
        const dbg = &rig.dbg;
        try dbg.addWatchpointKind(0xc000, 1, .read);
        const r = try dbg.run(10);
        try std.testing.expect(r.reason == .watchpoint and r.steps == 3 and r.pc == 0x108);
        try std.testing.expect(r.watch_kind.? == .read and dbg.watch_hit_kind.? == .read);
        try std.testing.expect(dbg.registers().gb.a == 0x42);
    }
    // Access watchpoint fires on each access in program order; capacity and
    // range validation apply to every kind.
    {
        var rig = try TestRig.init(.gb, &rom);
        defer rig.deinit();
        const dbg = &rig.dbg;
        try dbg.addWatchpointKind(0xc000, 1, .access);
        const a1 = try dbg.run(10);
        try std.testing.expect(a1.reason == .watchpoint and a1.steps == 2 and a1.pc == 0x105 and a1.watch_kind.? == .access);
        const a2 = try dbg.run(10);
        try std.testing.expect(a2.reason == .watchpoint and a2.steps == 1 and a2.pc == 0x108 and a2.watch_kind.? == .access);
        const a3 = try dbg.run(10);
        try std.testing.expect(a3.reason == .watchpoint and a3.steps == 1 and a3.pc == 0x10b and a3.watch_kind.? == .access);
        try std.testing.expectError(error.InvalidWatchpointLength, dbg.addWatchpoint(0xc000, 0));
        try std.testing.expectError(error.InvalidWatchpointLength, dbg.addWatchpoint(0xc000, 33));
        try std.testing.expectError(error.InvalidAddress, dbg.addWatchpoint(0xffff, 2));
        try std.testing.expectError(error.InvalidAddress, dbg.addWatchpointKind(0xffff, 2, .read));
        dbg.clearWatchpoints();
        try dbg.addWatchpoint(0xffe0, 32);
        try std.testing.expectError(error.InvalidAddress, dbg.addWatchpoint(0xffe1, 32));
        dbg.clearWatchpoints();
        // Capacity: 16 entries, removal shifts indices, clear resets.
        for (0..Debugger.max_watchpoints) |_| try dbg.addWatchpoint(0xc000, 1);
        try std.testing.expectError(error.WatchpointsFull, dbg.addWatchpoint(0xc001, 1));
        try std.testing.expectError(error.WatchpointsFull, dbg.addWatchpointKind(0xc001, 1, .read));
        try std.testing.expectEqual(@as(usize, Debugger.max_watchpoints), dbg.watchpointCount());
        try std.testing.expect(!dbg.removeWatchpoint(Debugger.max_watchpoints));
        try std.testing.expect(dbg.removeWatchpoint(0));
        try std.testing.expectEqual(@as(usize, Debugger.max_watchpoints - 1), dbg.watchpointCount());
        try dbg.addWatchpointKind(0xc123, 2, .read);
        try std.testing.expectEqual(@as(usize, Debugger.max_watchpoints), dbg.watchpointCount());
        try std.testing.expectEqual(@as(?u32, 0xc123), dbg.watchpointAt(Debugger.max_watchpoints - 1).?.address);
        try std.testing.expect(dbg.watchpointAt(Debugger.max_watchpoints) == null);
        try std.testing.expectError(error.WatchpointsFull, dbg.addWatchpointKind(0xc123, 2, .read));
        dbg.clearWatchpoints();
        try std.testing.expectEqual(@as(usize, 0), dbg.watchpointCount());
        // removeWatchpointAt matches address and kind (not length).
        try dbg.addWatchpointKind(0xc000, 1, .write);
        try dbg.addWatchpointKind(0xc000, 1, .read);
        try std.testing.expect(dbg.removeWatchpointAt(0xc000, .read));
        try std.testing.expectEqual(@as(usize, 1), dbg.watchpointCount());
        try std.testing.expect(dbg.watchpointAt(0).?.kind == .write);
        try std.testing.expect(!dbg.removeWatchpointAt(0xc000, .read));
        try std.testing.expect(dbg.removeWatchpointAt(0xc000, .write));
        try std.testing.expectEqual(@as(usize, 0), dbg.watchpointCount());
    }
}

test "conditional breakpoints on GB and GBA" {
    // GB: ld a,0; inc a; jr -3 (loop at inc).
    var rom: [0x150]u8 = @splat(0);
    @memcpy(rom[0x100..0x105], &[_]u8{ 0x3e, 0x00, 0x3c, 0x18, 0xfd });
    {
        var rig = try TestRig.init(.gb, &rom);
        defer rig.deinit();
        const dbg = &rig.dbg;
        try dbg.addBreakpoint(0x102);
        try std.testing.expectError(error.BreakpointNotFound, dbg.setBreakpointCondition(0x999, "a == 1"));
        try std.testing.expectError(error.InvalidCondition, dbg.setBreakpointCondition(0x102, "a =="));
        try dbg.setBreakpointCondition(0x102, "a == 3");
        const stop = try dbg.run(20);
        try std.testing.expect(stop.reason == .breakpoint and stop.steps == 7 and stop.pc == 0x102);
        try std.testing.expect(dbg.registers().gb.a == 3);
        // False condition: the loop keeps running until the budget expires.
        try dbg.setBreakpointCondition(0x102, "a == 0x99");
        const missed = try dbg.run(20);
        try std.testing.expect(missed.reason == .budget and missed.steps == 20);
        // A failed update leaves the previous stored condition in force: the
        // loop keeps running until `a` reaches 0x99, 280 steps from here.
        try std.testing.expectError(error.InvalidCondition, dbg.setBreakpointCondition(0x102, "a =="));
        const still_conditional = try dbg.run(400);
        try std.testing.expect(still_conditional.reason == .breakpoint and still_conditional.steps == 280 and still_conditional.pc == 0x102);
        try std.testing.expectEqual(@as(u8, 0x99), dbg.registers().gb.a);
        // Clearing the condition makes the same breakpoint stop unconditionally.
        try std.testing.expect(dbg.clearBreakpointCondition(0x102));
        const unconditional = try dbg.run(1);
        try std.testing.expect(unconditional.reason == .breakpoint and unconditional.steps == 0 and unconditional.pc == 0x102);
        try std.testing.expect(!dbg.clearBreakpointCondition(0x999));
    }
    // Invalid conditional adds install nothing and report the right error.
    {
        var rig = try TestRig.init(.gb, &rom);
        defer rig.deinit();
        const dbg = &rig.dbg;
        try std.testing.expectError(error.InvalidCondition, dbg.addConditionalBreakpoint(0x102, "a =="));
        try std.testing.expectError(error.InvalidCondition, dbg.addConditionalBreakpoint(0x102, "bogus == 1"));
        try std.testing.expectError(error.InvalidCondition, dbg.addConditionalBreakpoint(0x102, "1 || bogus"));
        try std.testing.expectError(error.InvalidCondition, dbg.addConditionalBreakpoint(0x102, "value == 1"));
        try std.testing.expectError(error.InvalidCondition, dbg.addConditionalBreakpoint(0x102, "address == 1"));
        const long = "a == 1 && a == 1 && a == 1 && a == 1 && a == 1 && a == 1 && a == 1 && a == 1";
        try std.testing.expect(long.len > Debugger.max_condition_bytes);
        try std.testing.expectError(error.ConditionTooLong, dbg.addConditionalBreakpoint(0x102, long));
        // None of the failed adds installed a breakpoint at the target PC.
        try std.testing.expect(!dbg.removeBreakpoint(0x102));
        // Parentheses, negation, &&, || and pc work; the condition is validated
        // and copied, so changing the caller's buffer afterwards is harmless.
        var text_buf: [64]u8 = undefined;
        const text = "a >= 3 && !(a == 4) && (pc == 0x102)";
        @memcpy(text_buf[0..text.len], text);
        try dbg.addConditionalBreakpoint(0x102, text_buf[0..text.len]);
        @memset(text_buf[0..text.len], '?');
        const cond_stop = try dbg.run(20);
        try std.testing.expect(cond_stop.reason == .breakpoint and cond_stop.steps == 7 and cond_stop.pc == 0x102);
        try std.testing.expect(dbg.registers().gb.a == 3);
        // A conditional add on an existing breakpoint replaces its condition.
        try dbg.addConditionalBreakpoint(0x102, "a == 4");
        const loop = try dbg.run(6);
        try std.testing.expect(loop.reason == .breakpoint and loop.pc == 0x102 and dbg.registers().gb.a == 4);
        // Replacing the condition kept a single breakpoint: removing it once
        // lets the loop run freely.
        try std.testing.expect(dbg.removeBreakpoint(0x102));
        const free = try dbg.run(6);
        try std.testing.expect(free.reason == .budget and free.steps == 6);
    }
    // GBA: mov r0,#0; add r0,r0,#1; b 0x08000004 (loop at add).
    {
        const gba_rom = [_]u8{
            0x00, 0x00, 0xa0, 0xe3,
            0x01, 0x00, 0x80, 0xe2,
            0xfd, 0xff, 0xff, 0xea,
        };
        var rig = try TestRig.init(.gba, &gba_rom);
        defer rig.deinit();
        const dbg = &rig.dbg;
        try dbg.addConditionalBreakpoint(0x08000004, "r0 == 2 && cpsr != 0");
        const gba_stop = try dbg.run(20);
        try std.testing.expect(gba_stop.reason == .breakpoint and gba_stop.steps == 5 and gba_stop.pc == 0x08000004);
        try std.testing.expect(dbg.registers().gba.r[0] == 2);
        try std.testing.expectError(error.InvalidCondition, dbg.setBreakpointCondition(0x08000004, "q0 == 2"));
        try dbg.setBreakpointCondition(0x08000004, "r0 == 2 || r0 == 0xdeadbeef");
        try dbg.setBreakpointCondition(0x08000004, "r0 == 0xdeadbeef && r0 == 0");
        const gba_miss = try dbg.run(10);
        try std.testing.expect(gba_miss.reason == .budget);
    }
}

test "conditional watchpoints check accessed bytes and registers" {
    // GB: ld a,$10; ld ($c000),a; ld a,$20; ld ($c000),a; jr -2
    var rom: [0x150]u8 = @splat(0);
    @memcpy(rom[0x100..0x10c], &[_]u8{ 0x3e, 0x10, 0xea, 0x00, 0xc0, 0x3e, 0x20, 0xea, 0x00, 0xc0, 0x18, 0xfe });
    {
        var rig = try TestRig.init(.gb, &rom);
        defer rig.deinit();
        const dbg = &rig.dbg;
        try std.testing.expectError(error.InvalidWatchpointLength, dbg.addConditionalWatchpoint(0xc000, 0, .write, "value == 0x20"));
        try std.testing.expectError(error.InvalidAddress, dbg.addConditionalWatchpoint(0xffff, 2, .write, "value == 0x20"));
        try std.testing.expectError(error.InvalidCondition, dbg.addConditionalWatchpoint(0xc000, 1, .write, "value =="));
        try std.testing.expectError(error.InvalidCondition, dbg.addConditionalWatchpoint(0xc000, 1, .write, "q0 == 1"));
        try std.testing.expectEqual(@as(usize, 0), dbg.watchpointCount());
        // The first write (0x10) does not match; the second write (0x20) does.
        try dbg.addConditionalWatchpoint(0xc000, 1, .write, "value == 0x20");
        const stop = try dbg.run(10);
        try std.testing.expect(stop.reason == .watchpoint and stop.steps == 4 and stop.pc == 0x10a);
        try std.testing.expectEqual(@as(?u32, 0xc000), stop.watch);
        try std.testing.expect(stop.watch_kind.? == .write);
        try std.testing.expectEqual(@as(u8, 0x20), dbg.peek(0xc000));
    }
    // A false condition leaves the run to the budget even though writes happen.
    {
        var rig = try TestRig.init(.gb, &rom);
        defer rig.deinit();
        const dbg = &rig.dbg;
        try dbg.addConditionalWatchpoint(0xc000, 1, .write, "value == 0x99");
        const no_hit = try dbg.run(8);
        try std.testing.expect(no_hit.reason == .budget and no_hit.watch == null);
        try std.testing.expectEqual(@as(u8, 0x20), dbg.peek(0xc000));
        // A failed update leaves the stored condition unchanged.
        try std.testing.expectError(error.InvalidCondition, dbg.setWatchpointCondition(0, "value =="));
        try std.testing.expectEqualStrings("value == 0x99", dbg.watchpointAt(0).?.condition.slice());
        try std.testing.expectError(error.WatchpointNotFound, dbg.setWatchpointCondition(4, "value == 1"));
        try std.testing.expectError(error.WatchpointNotFound, dbg.setWatchpointConditionAt(0xc000, .read, "value == 1"));
        try std.testing.expect(dbg.clearWatchpointCondition(0));
        try std.testing.expect(!dbg.clearWatchpointCondition(4));
    }
    // GB address byte: a two-byte range matches only the byte whose address and
    // value satisfy the condition (the access lands at 0xc001, value 0x20).
    {
        var addr_rom: [0x150]u8 = @splat(0);
        @memcpy(addr_rom[0x100..0x107], &[_]u8{ 0x3e, 0x20, 0xea, 0x01, 0xc0, 0x18, 0xfe });
        var rig = try TestRig.init(.gb, &addr_rom);
        defer rig.deinit();
        try rig.dbg.addConditionalWatchpoint(0xc000, 2, .write, "address == 0xc001 && value == 0x20");
        const addr_stop = try rig.dbg.run(10);
        try std.testing.expect(addr_stop.reason == .watchpoint and addr_stop.steps == 2 and addr_stop.pc == 0x105);
        try std.testing.expectEqual(@as(?u32, 0xc001), addr_stop.watch);
    }
    // GB read condition: `value` is the byte that was read; the write before it
    // is ignored. The condition text is copied from the caller's buffer.
    {
        var read_rom: [0x150]u8 = @splat(0);
        @memcpy(read_rom[0x100..0x108], &[_]u8{ 0x3e, 0x42, 0xea, 0x00, 0xc0, 0xfa, 0x00, 0xc0 });
        var rig = try TestRig.init(.gb, &read_rom);
        defer rig.deinit();
        var condition_buf = [_]u8{ 'v', 'a', 'l', 'u', 'e', ' ', '=', '=', ' ', '0', 'x', '4', '2' };
        try rig.dbg.addConditionalWatchpoint(0xc000, 1, .read, &condition_buf);
        @memset(&condition_buf, '?');
        const read_stop = try rig.dbg.run(10);
        try std.testing.expect(read_stop.reason == .watchpoint and read_stop.steps == 3 and read_stop.pc == 0x108);
        try std.testing.expect(read_stop.watch_kind.? == .read);
        try std.testing.expectEqual(@as(?u32, 0xc000), read_stop.watch);
    }
    // GBA: mov r0,#1; mov r1,#0x02000000; str r0,[r1]; mov r0,#2; str r0,[r1]; b .
    {
        const gba_rom = [_]u8{
            0x01, 0x00, 0xa0, 0xe3,
            0x02, 0x14, 0xa0, 0xe3,
            0x00, 0x00, 0x81, 0xe5,
            0x02, 0x00, 0xa0, 0xe3,
            0x00, 0x00, 0x81, 0xe5,
            0xfe, 0xff, 0xff, 0xea,
        };
        var rig = try TestRig.init(.gba, &gba_rom);
        defer rig.deinit();
        const dbg = &rig.dbg;
        try dbg.addConditionalWatchpoint(0x02000000, 4, .write, "value == 2 && r0 == 2");
        const gba_stop = try dbg.run(20);
        try std.testing.expect(gba_stop.reason == .watchpoint and gba_stop.steps == 5 and gba_stop.pc == 0x08000014);
        try std.testing.expectEqual(@as(?u32, 0x02000000), gba_stop.watch);
        try std.testing.expect(gba_stop.watch_kind.? == .write);
        try std.testing.expectError(error.InvalidCondition, dbg.setWatchpointCondition(0, "value == 2 && r0 = 2"));
        try std.testing.expectEqualStrings("value == 2 && r0 == 2", dbg.watchpointAt(0).?.condition.slice());
        // setWatchpointConditionAt selects by address and kind.
        try dbg.setWatchpointConditionAt(0x02000000, .write, "value == 0x99");
        try std.testing.expectEqualStrings("value == 0x99", dbg.watchpointAt(0).?.condition.slice());
        try dbg.setWatchpointCondition(0, "");
        try std.testing.expect(dbg.watchpointAt(0).?.condition.isEmpty());
    }
}

test "access log records CPU data accesses, is bounded and works without watchpoints" {
    // mov r0,#0x42; mov r1,#0x02000000; str r0,[r1]; ldr r2,[r1];
    // ldrb r3,[r1,#1]; strh r0,[r1,#2]; b .
    const rom = [_]u8{
        0x2a, 0x00, 0xa0, 0xe3,
        0x02, 0x14, 0xa0, 0xe3,
        0x00, 0x00, 0x81, 0xe5,
        0x00, 0x20, 0x91, 0xe5,
        0x01, 0x30, 0xd1, 0xe5,
        0xb2, 0x00, 0xc1, 0xe1,
        0xfe, 0xff, 0xff, 0xea,
    };
    {
        var rig = try TestRig.init(.gba, &rom);
        defer rig.deinit();
        const dbg = &rig.dbg;
        try std.testing.expect(!dbg.accessLogEnabled() and dbg.accessLogCount() == 0);
        dbg.setAccessLogEnabled(true);
        try std.testing.expect(dbg.accessLogEnabled());
        const stop = try dbg.run(6);
        try std.testing.expect(stop.reason == .budget and stop.steps == 6 and stop.pc == 0x08000018);
        const log = dbg.accessLog();
        try std.testing.expectEqual(@as(usize, 4), log.len);
        try std.testing.expectEqual(@as(usize, 4), dbg.accessLogCount());
        try std.testing.expect(log[0].address == 0x02000000 and log[0].size == 4 and log[0].is_write and log[0].value == 0x2a and log[0].pc == 0x08000008);
        try std.testing.expect(log[1].address == 0x02000000 and log[1].size == 4 and !log[1].is_write and log[1].value == 0x2a and log[1].pc == 0x0800000c);
        try std.testing.expect(log[2].address == 0x02000001 and log[2].size == 1 and !log[2].is_write and log[2].value == 0x00 and log[2].pc == 0x08000010);
        try std.testing.expect(log[3].address == 0x02000002 and log[3].size == 2 and log[3].is_write and log[3].value == 0x2a and log[3].pc == 0x08000014);
        // Disabling keeps existing entries and stops recording; clear only empties.
        dbg.setAccessLogEnabled(false);
        _ = try dbg.run(2);
        try std.testing.expectEqual(@as(usize, 4), dbg.accessLogCount());
        dbg.clearAccessLog();
        try std.testing.expectEqual(@as(usize, 0), dbg.accessLogCount());
        try std.testing.expectEqual(@as(usize, 0), dbg.accessLog().len);
        try std.testing.expect(!dbg.accessLogEnabled());
    }
    // Bounded retention: a tight write/read loop keeps only the last 256
    // accesses, oldest first. No watchpoints are installed.
    {
        const loop_rom = [_]u8{
            0x07, 0x00, 0xa0, 0xe3, // mov r0, #7
            0x02, 0x14, 0xa0, 0xe3, // mov r1, #0x02000000
            0x00, 0x00, 0x81, 0xe5, // str r0, [r1]
            0x00, 0x20, 0x91, 0xe5, // ldr r2, [r1]
            0xfc, 0xff, 0xff, 0xea, // b 0x08000008
        };
        var rig = try TestRig.init(.gba, &loop_rom);
        defer rig.deinit();
        const dbg = &rig.dbg;
        dbg.setAccessLogEnabled(true);
        const bounded = try dbg.run(400);
        try std.testing.expect(bounded.reason == .budget and dbg.watchpointCount() == 0);
        const ring = dbg.accessLog();
        try std.testing.expectEqual(@as(usize, Debugger.max_access_log), ring.len);
        for (ring, 0..) |entry, i| {
            // 266 accesses happened; the first 10 were dropped, so the oldest
            // retained entry is the 11th access: a write, then read, alternating.
            try std.testing.expectEqual(i % 2 == 0, entry.is_write);
            try std.testing.expectEqual(@as(u32, 0x02000000), entry.address);
            try std.testing.expectEqual(@as(u8, 4), entry.size);
            try std.testing.expectEqual(@as(u32, 7), entry.value);
            try std.testing.expectEqual(if (i % 2 == 0) @as(u32, 0x08000008) else @as(u32, 0x0800000c), entry.pc);
        }
    }
    // GB: instruction fetches and internal bus reads are not logged; only the
    // CPU data write and read are. Access log works with zero watchpoints.
    {
        var gb_rom: [0x150]u8 = @splat(0);
        @memcpy(gb_rom[0x100..0x10a], &[_]u8{ 0x3e, 0x42, 0xea, 0x00, 0xc0, 0xfa, 0x00, 0xc0, 0x18, 0xfe });
        var rig = try TestRig.init(.gb, &gb_rom);
        defer rig.deinit();
        const dbg = &rig.dbg;
        dbg.setAccessLogEnabled(true);
        const gb_stop = try dbg.run(3);
        try std.testing.expect(gb_stop.reason == .budget and gb_stop.steps == 3 and gb_stop.pc == 0x108);
        const gb_log = dbg.accessLog();
        try std.testing.expectEqual(@as(usize, 2), gb_log.len);
        try std.testing.expect(gb_log[0].address == 0xc000 and gb_log[0].size == 1 and gb_log[0].is_write and gb_log[0].value == 0x42 and gb_log[0].pc == 0x102);
        try std.testing.expect(gb_log[1].address == 0xc000 and gb_log[1].size == 1 and !gb_log[1].is_write and gb_log[1].value == 0x42 and gb_log[1].pc == 0x105);
        _ = try dbg.run(1);
        try std.testing.expectEqual(@as(usize, 2), dbg.accessLogCount());
    }
}

test "next steps over ARM calls and honours breakpoints and budgets" {
    const rom = [_]u8{
        0x02, 0x00, 0x00, 0xeb, // 0x08000000: bl 0x08000010
        0x02, 0x00, 0xa0, 0xe3, // 0x08000004: mov r0, #2  (return address)
        0x00, 0x00, 0xa0, 0xe3, // 0x08000008: mov r0, #0
        0xfe, 0xff, 0xff, 0xea, // 0x0800000c: b .
        0x01, 0x00, 0xa0, 0xe3, // 0x08000010: mov r0, #1
        0x1e, 0xff, 0x2f, 0xe1, // 0x08000014: bx r14
    };
    // step() enters the callee; next() runs the call, callee and return and
    // stops on the caller's next instruction without executing it.
    {
        var rig = try TestRig.init(.gba, &rom);
        defer rig.deinit();
        _ = try rig.dbg.step();
        try std.testing.expectEqual(@as(u32, 0x08000010), rig.core.pc());
    }
    {
        var rig = try TestRig.init(.gba, &rom);
        defer rig.deinit();
        const dbg = &rig.dbg;
        const stop = try dbg.next(32);
        try std.testing.expect(stop.reason == .step and stop.steps == 3 and stop.pc == 0x08000004);
        try std.testing.expect(dbg.registers().gba.r[0] == 1);
        try std.testing.expectEqualStrings("mov r0, #2", dbg.trace().instruction.text());
        // A non-call next is a single instruction.
        const after = try dbg.next(32);
        try std.testing.expect(after.reason == .step and after.steps == 1 and after.pc == 0x08000008);
        try std.testing.expect(dbg.registers().gba.r[0] == 2);
        // A breakpoint at the next PC stops a non-call next before it runs.
        try dbg.addBreakpoint(0x0800000c);
        const at_bp = try dbg.next(32);
        try std.testing.expect(at_bp.reason == .breakpoint and at_bp.steps == 1 and at_bp.pc == 0x0800000c);
        try std.testing.expect(dbg.registers().gba.r[0] == 0);
    }
    // A breakpoint at the original PC does not stop next at all.
    {
        var rig = try TestRig.init(.gba, &rom);
        defer rig.deinit();
        try rig.dbg.addBreakpoint(0x08000000);
        const stop = try rig.dbg.next(32);
        try std.testing.expect(stop.reason == .step and stop.steps == 3 and stop.pc == 0x08000004);
        try std.testing.expect(rig.core.gba.cpu.r[0] == 1);
    }
    // Breakpoints inside the callee or at its return address are hit first.
    {
        var rig = try TestRig.init(.gba, &rom);
        defer rig.deinit();
        try rig.dbg.addBreakpoint(0x08000010);
        const stop = try rig.dbg.next(32);
        try std.testing.expect(stop.reason == .breakpoint and stop.steps == 1 and stop.pc == 0x08000010);
        try std.testing.expect(rig.core.gba.cpu.r[0] == 0);
    }
    {
        var rig = try TestRig.init(.gba, &rom);
        defer rig.deinit();
        try rig.dbg.addBreakpoint(0x08000014);
        const stop = try rig.dbg.next(32);
        try std.testing.expect(stop.reason == .breakpoint and stop.steps == 2 and stop.pc == 0x08000014);
        try std.testing.expect(rig.core.gba.cpu.r[0] == 1);
    }
    {
        var rig = try TestRig.init(.gba, &rom);
        defer rig.deinit();
        try rig.dbg.addBreakpoint(0x08000004);
        const stop = try rig.dbg.next(32);
        try std.testing.expect(stop.reason == .breakpoint and stop.steps == 3 and stop.pc == 0x08000004);
        try std.testing.expect(rig.core.gba.cpu.r[0] == 1);
    }
    // Budget: zero executes nothing, a partial budget stops inside the callee.
    {
        var rig = try TestRig.init(.gba, &rom);
        defer rig.deinit();
        const zero = try rig.dbg.next(0);
        try std.testing.expect(zero.reason == .budget and zero.steps == 0 and zero.pc == 0x08000000);
        const one = try rig.dbg.next(1);
        try std.testing.expect(one.reason == .budget and one.steps == 1 and one.pc == 0x08000010);
        // Once the call has started, the callee instructions are non-calls.
        const two = try rig.dbg.next(1);
        try std.testing.expect(two.reason == .step and two.steps == 1 and two.pc == 0x08000014);
        const three = try rig.dbg.next(1);
        try std.testing.expect(three.reason == .step and three.steps == 1 and three.pc == 0x08000004);
        // Budget 2 on a fresh call stops inside the callee.
        var rig2 = try TestRig.init(.gba, &rom);
        defer rig2.deinit();
        const partial = try rig2.dbg.next(2);
        try std.testing.expect(partial.reason == .budget and partial.steps == 2 and partial.pc == 0x08000014);
    }
    // Conditional BL: not taken it falls through in one step; taken it runs the
    // callee. The target is the same as the unconditional BL above.
    const cond_rom = [_]u8{
        0x02, 0x00, 0x00, 0x0b, // 0x08000000: bleq 0x08000010
        0x02, 0x00, 0xa0, 0xe3, // 0x08000004: mov r0, #2 (return address)
        0x00, 0x00, 0xa0, 0xe3, // 0x08000008: mov r0, #0
        0xfe, 0xff, 0xff, 0xea, // 0x0800000c: b .
        0x01, 0x00, 0xa0, 0xe3, // 0x08000010: mov r0, #1
        0x1e, 0xff, 0x2f, 0xe1, // 0x08000014: bx r14
    };
    {
        var rig = try TestRig.init(.gba, &cond_rom);
        defer rig.deinit();
        // Z is clear after reset: BLEQ is not taken.
        try std.testing.expect(rig.core.gba.cpu.cpsr & 0x40000000 == 0);
        const stop = try rig.dbg.next(32);
        try std.testing.expect(stop.reason == .step and stop.steps == 1 and stop.pc == 0x08000004);
        try std.testing.expect(rig.core.gba.cpu.r[0] == 0);
    }
    {
        var rig = try TestRig.init(.gba, &cond_rom);
        defer rig.deinit();
        rig.core.gba.cpu.cpsr |= 0x40000000; // Z set: BLEQ is taken.
        const stop = try rig.dbg.next(32);
        try std.testing.expect(stop.reason == .step and stop.steps == 3 and stop.pc == 0x08000004);
        try std.testing.expect(rig.core.gba.cpu.r[0] == 1);
    }
}

test "next keeps watchpoints and the access log armed across a stepped-over call" {
    const rom = [_]u8{
        0x02, 0x00, 0x00, 0xeb, // 0x08000000: bl 0x08000010
        0x02, 0x00, 0xa0, 0xe3, // 0x08000004: mov r0, #2  (return address)
        0xfe, 0xff, 0xff, 0xea, // 0x08000008: b .
        0x00, 0x00, 0xa0, 0xe3, // 0x0800000c: padding
        0x2a, 0x00, 0xa0, 0xe3, // 0x08000010: mov r0, #42
        0x02, 0x14, 0xa0, 0xe3, // 0x08000014: mov r1, #0x02000000
        0x00, 0x00, 0x81, 0xe5, // 0x08000018: str r0, [r1]
        0x1e, 0xff, 0x2f, 0xe1, // 0x0800001c: bx r14
    };
    var rig = try TestRig.init(.gba, &rom);
    defer rig.deinit();
    const dbg = &rig.dbg;
    try dbg.addWatchpointKind(0x02000000, 4, .write);
    dbg.setAccessLogEnabled(true);
    const stop = try dbg.next(32);
    try std.testing.expect(stop.reason == .watchpoint and stop.steps == 4 and stop.pc == 0x0800001c);
    try std.testing.expectEqual(@as(?u32, 0x02000000), stop.watch);
    try std.testing.expect(stop.watch_kind.? == .write);
    try std.testing.expect(dbg.watch_hit.? == 0x02000000 and dbg.watch_hit_kind.? == .write);
    const log = dbg.accessLog();
    try std.testing.expectEqual(@as(usize, 1), log.len);
    try std.testing.expect(log[0].address == 0x02000000 and log[0].size == 4 and log[0].is_write and log[0].value == 42 and log[0].pc == 0x08000018);
    // Resuming with next from bx lr returns to the caller and clears the hit.
    const returned = try dbg.next(32);
    try std.testing.expect(returned.reason == .step and returned.steps == 1 and returned.pc == 0x08000004);
    try std.testing.expect(dbg.watch_hit == null);
    try std.testing.expectEqual(@as(usize, 1), dbg.accessLogCount());
}

test "next steps over Thumb BL pairs and single-steps Thumb instructions" {
    const rom = [_]u8{
        0x00, 0xf0, 0x06, 0xf8, // 0x08000000: bl 0x08000010
        0x02, 0x20, // 0x08000004: movs r0, #2 (return address)
        0xfe, 0xe7, // 0x08000006: b .
        0x00, 0x00, // padding
        0x00, 0x00, // padding
        0x00, 0x00, // padding
        0x00, 0x00, // padding
        0x01, 0x20, // 0x08000010: movs r0, #1
        0x70, 0x47, // 0x08000012: bx r14
    };
    {
        var rig = try TestRig.init(.gba, &rom);
        defer rig.deinit();
        rig.core.gba.cpu.cpsr |= 32;
        // The CPU core steps the two halfwords of BL separately, so a raw
        // step() stops inside the pair; next() treats the pair as one step.
        _ = try rig.dbg.step();
        try std.testing.expectEqual(@as(u32, 0x08000002), rig.core.pc());
    }
    {
        var rig = try TestRig.init(.gba, &rom);
        defer rig.deinit();
        rig.core.gba.cpu.cpsr |= 32;
        const dbg = &rig.dbg;
        const stop = try dbg.next(32);
        try std.testing.expect(stop.reason == .step and stop.steps == 3 and stop.pc == 0x08000004);
        try std.testing.expect(dbg.registers().gba.r[0] == 1);
        try std.testing.expect(rig.core.gba.cpu.cpsr & 32 != 0);
        try std.testing.expectEqualStrings("movs r0, #2", dbg.trace().instruction.text());
        const after = try dbg.next(32);
        try std.testing.expect(after.reason == .step and after.steps == 1 and after.pc == 0x08000006);
        try std.testing.expect(dbg.registers().gba.r[0] == 2);
        // A self-branch at the original PC is a plain single step.
        try dbg.addBreakpoint(0x08000006);
        const loop = try dbg.next(32);
        try std.testing.expect(loop.reason == .step and loop.steps == 1 and loop.pc == 0x08000006);
    }
    {
        var rig = try TestRig.init(.gba, &rom);
        defer rig.deinit();
        rig.core.gba.cpu.cpsr |= 32;
        try rig.dbg.addBreakpoint(0x08000000);
        const stop = try rig.dbg.next(32);
        try std.testing.expect(stop.reason == .step and stop.steps == 3 and stop.pc == 0x08000004);
    }
    {
        var rig = try TestRig.init(.gba, &rom);
        defer rig.deinit();
        rig.core.gba.cpu.cpsr |= 32;
        try rig.dbg.addBreakpoint(0x08000004);
        const stop = try rig.dbg.next(32);
        try std.testing.expect(stop.reason == .breakpoint and stop.steps == 3 and stop.pc == 0x08000004);
    }
    {
        var rig = try TestRig.init(.gba, &rom);
        defer rig.deinit();
        rig.core.gba.cpu.cpsr |= 32;
        try rig.dbg.addBreakpoint(0x08000012);
        const stop = try rig.dbg.next(32);
        try std.testing.expect(stop.reason == .breakpoint and stop.steps == 2 and stop.pc == 0x08000012);
        try std.testing.expect(rig.core.gba.cpu.r[0] == 1);
    }
    {
        var rig = try TestRig.init(.gba, &rom);
        defer rig.deinit();
        rig.core.gba.cpu.cpsr |= 32;
        const stop = try rig.dbg.next(1);
        try std.testing.expect(stop.reason == .budget and stop.steps == 1 and stop.pc == 0x08000010);
    }
}

test "next steps over SM83 CALL and RST and single-steps other opcodes" {
    var rom: [0x150]u8 = @splat(0);
    @memcpy(rom[0x100..0x107], &[_]u8{ 0xcd, 0x20, 0x01, 0x3e, 0x02, 0x18, 0xfe });
    @memcpy(rom[0x120..0x123], &[_]u8{ 0x3e, 0x77, 0xc9 });
    {
        var rig = try TestRig.init(.gb, &rom);
        defer rig.deinit();
        const dbg = &rig.dbg;
        const stop = try dbg.next(20);
        try std.testing.expect(stop.reason == .step and stop.steps == 3 and stop.pc == 0x103);
        try std.testing.expect(dbg.registers().gb.a == 0x77);
        const after = try dbg.next(20);
        try std.testing.expect(after.reason == .step and after.steps == 1 and after.pc == 0x105);
        try std.testing.expect(dbg.registers().gb.a == 2);
    }
    // A breakpoint at the original PC is ignored; one at the return address is hit.
    {
        var rig = try TestRig.init(.gb, &rom);
        defer rig.deinit();
        try rig.dbg.addBreakpoint(0x100);
        const stop = try rig.dbg.next(20);
        try std.testing.expect(stop.reason == .step and stop.steps == 3 and stop.pc == 0x103);
    }
    {
        var rig = try TestRig.init(.gb, &rom);
        defer rig.deinit();
        try rig.dbg.addBreakpoint(0x103);
        const stop = try rig.dbg.next(20);
        try std.testing.expect(stop.reason == .breakpoint and stop.steps == 3 and stop.pc == 0x103);
    }
    // A breakpoint at the callee entry or on its RET stops before it runs.
    {
        var rig = try TestRig.init(.gb, &rom);
        defer rig.deinit();
        try rig.dbg.addBreakpoint(0x120);
        const stop = try rig.dbg.next(20);
        try std.testing.expect(stop.reason == .breakpoint and stop.steps == 1 and stop.pc == 0x120);
    }
    {
        var rig = try TestRig.init(.gb, &rom);
        defer rig.deinit();
        try rig.dbg.addBreakpoint(0x122);
        const stop = try rig.dbg.next(20);
        try std.testing.expect(stop.reason == .breakpoint and stop.steps == 2 and stop.pc == 0x122);
    }
    // Budget exhaustion inside the callee.
    {
        var rig = try TestRig.init(.gb, &rom);
        defer rig.deinit();
        const zero = try rig.dbg.next(0);
        try std.testing.expect(zero.reason == .budget and zero.steps == 0 and zero.pc == 0x100);
        const one = try rig.dbg.next(1);
        try std.testing.expect(one.reason == .budget and one.steps == 1 and one.pc == 0x120);
        // Once in the callee the remaining instructions are non-calls.
        const two = try rig.dbg.next(1);
        try std.testing.expect(two.reason == .step and two.steps == 1 and two.pc == 0x122);
        const three = try rig.dbg.next(1);
        try std.testing.expect(three.reason == .step and three.steps == 1 and three.pc == 0x103);
        // Budget 2 on a fresh call stops before the RET.
        var rig2 = try TestRig.init(.gb, &rom);
        defer rig2.deinit();
        const partial = try rig2.dbg.next(2);
        try std.testing.expect(partial.reason == .budget and partial.steps == 2 and partial.pc == 0x122);
    }
    // Conditional CALL: not taken falls through in one step, taken runs the callee.
    {
        var cond_rom: [0x150]u8 = @splat(0);
        @memcpy(cond_rom[0x100..0x105], &[_]u8{ 0xc4, 0x20, 0x01, 0x18, 0xfe });
        @memcpy(cond_rom[0x120..0x123], &[_]u8{ 0x3e, 0x77, 0xc9 });
        {
            var rig = try TestRig.init(.gb, &cond_rom);
            defer rig.deinit();
            _ = rig.dbg.writeRegister("f", 0x80); // Z set: CALL NZ is not taken.
            const stop = try rig.dbg.next(20);
            try std.testing.expect(stop.reason == .step and stop.steps == 1 and stop.pc == 0x103);
            try std.testing.expect(rig.core.gb.cpu.a == 0x01);
        }
        {
            var rig = try TestRig.init(.gb, &cond_rom);
            defer rig.deinit();
            _ = rig.dbg.writeRegister("f", 0); // Z clear: CALL NZ is taken.
            const stop = try rig.dbg.next(20);
            try std.testing.expect(stop.reason == .step and stop.steps == 3 and stop.pc == 0x103);
            try std.testing.expect(rig.core.gb.cpu.a == 0x77);
        }
    }
    // RST pushes PC+1; next steps over the handler and its RET.
    {
        var rst_rom: [0x150]u8 = @splat(0);
        rst_rom[0x100] = 0xff; // rst $38
        rst_rom[0x38] = 0xc9; // ret
        var rig = try TestRig.init(.gb, &rst_rom);
        defer rig.deinit();
        const stop = try rig.dbg.next(20);
        try std.testing.expect(stop.reason == .step and stop.steps == 2 and stop.pc == 0x101);
        try std.testing.expectEqual(@as(u16, 0xfffe), rig.core.gb.cpu.sp);
    }
}

test "next on GB keeps watchpoints and the access log armed across a call" {
    var rom: [0x150]u8 = @splat(0);
    @memcpy(rom[0x100..0x107], &[_]u8{ 0xcd, 0x20, 0x01, 0x3e, 0x02, 0x18, 0xfe });
    @memcpy(rom[0x120..0x126], &[_]u8{ 0x3e, 0x2a, 0xea, 0x00, 0xc0, 0xc9 });
    var rig = try TestRig.init(.gb, &rom);
    defer rig.deinit();
    const dbg = &rig.dbg;
    try dbg.addWatchpointKind(0xc000, 1, .write);
    dbg.setAccessLogEnabled(true);
    const stop = try dbg.next(20);
    try std.testing.expect(stop.reason == .watchpoint and stop.steps == 3 and stop.pc == 0x125);
    try std.testing.expectEqual(@as(?u32, 0xc000), stop.watch);
    try std.testing.expect(stop.watch_kind.? == .write);
    // The CALL pushed its return address first (two stack writes); the watched
    // write to 0xc000 is the third data access.
    const log = dbg.accessLog();
    try std.testing.expectEqual(@as(usize, 3), log.len);
    try std.testing.expect(log[0].is_write and log[1].is_write and log[1].address >= 0xfffc);
    try std.testing.expect(log[2].address == 0xc000 and log[2].size == 1 and log[2].is_write and log[2].value == 0x2a and log[2].pc == 0x122);
    try std.testing.expectEqual(@as(u8, 0x2a), dbg.peek(0xc000));
    const returned = try dbg.next(20);
    try std.testing.expect(returned.reason == .step and returned.steps == 1 and returned.pc == 0x103);
    try std.testing.expect(dbg.watch_hit == null);
    // RET then popped two stack bytes, which the access log also records.
    try std.testing.expectEqual(@as(usize, 5), dbg.accessLogCount());
}

test "finish runs an ARM function to its caller with breakpoints and budgets" {
    const rom = [_]u8{
        0x01, 0x00, 0xa0, 0xe3, // 0x08000000: mov r0, #1
        0x05, 0x00, 0x80, 0xe2, // 0x08000004: add r0, r0, #5
        0x1e, 0xff, 0x2f, 0xe1, // 0x08000008: bx r14
        0x03, 0x00, 0xa0, 0xe3, // 0x0800000c: mov r0, #3 (caller)
        0xfe, 0xff, 0xff, 0xea, // 0x08000010: b .
    };
    {
        var rig = try TestRig.init(.gba, &rom);
        defer rig.deinit();
        _ = rig.dbg.writeRegister("lr", 0x0800000c);
        const stop = try rig.dbg.finish(20);
        try std.testing.expect(stop.reason == .finish and stop.steps == 3 and stop.pc == 0x0800000c);
        try std.testing.expect(rig.core.gba.cpu.r[0] == 6);
        try std.testing.expectEqual(@as(u32, 0x03007f00), rig.core.gba.cpu.r[13]);
        try std.testing.expectEqualStrings("mov r0, #3", rig.dbg.trace().instruction.text());
        // The caller's instruction at the return address has not executed.
        const after = try rig.dbg.next(20);
        try std.testing.expect(after.reason == .step and after.steps == 1 and after.pc == 0x08000010);
        try std.testing.expect(rig.core.gba.cpu.r[0] == 3);
    }
    // A breakpoint at the entry PC is ignored until the function loops back.
    {
        var rig = try TestRig.init(.gba, &rom);
        defer rig.deinit();
        _ = rig.dbg.writeRegister("lr", 0x0800000c);
        try rig.dbg.addBreakpoint(0x08000000);
        const stop = try rig.dbg.finish(20);
        try std.testing.expect(stop.reason == .finish and stop.steps == 3 and stop.pc == 0x0800000c);
    }
    {
        var rig = try TestRig.init(.gba, &rom);
        defer rig.deinit();
        _ = rig.dbg.writeRegister("lr", 0x0800000c);
        try rig.dbg.addBreakpoint(0x08000004);
        const stop = try rig.dbg.finish(20);
        try std.testing.expect(stop.reason == .breakpoint and stop.steps == 1 and stop.pc == 0x08000004);
        try std.testing.expect(rig.core.gba.cpu.r[0] == 1);
    }
    {
        var rig = try TestRig.init(.gba, &rom);
        defer rig.deinit();
        _ = rig.dbg.writeRegister("lr", 0x0800000c);
        try rig.dbg.addBreakpoint(0x0800000c);
        const stop = try rig.dbg.finish(20);
        try std.testing.expect(stop.reason == .breakpoint and stop.steps == 3 and stop.pc == 0x0800000c);
        try std.testing.expect(rig.core.gba.cpu.r[0] == 6);
    }
    // Budget exhaustion stops at the next PC with steps counted so far.
    {
        var rig = try TestRig.init(.gba, &rom);
        defer rig.deinit();
        _ = rig.dbg.writeRegister("lr", 0x0800000c);
        const zero = try rig.dbg.finish(0);
        try std.testing.expect(zero.reason == .budget and zero.steps == 0 and zero.pc == 0x08000000);
        const partial = try rig.dbg.finish(2);
        try std.testing.expect(partial.reason == .budget and partial.steps == 2 and partial.pc == 0x08000008);
        try std.testing.expect(rig.core.gba.cpu.r[0] == 6);
        const rest = try rig.dbg.finish(1);
        try std.testing.expect(rest.reason == .finish and rest.steps == 1 and rest.pc == 0x0800000c);
    }
    // Looping back to the entry PC lets its breakpoint fire.
    {
        const loop_rom = [_]u8{
            0x01, 0x00, 0x80, 0xe2, // 0x08000000: add r0, r0, #1
            0x03, 0x00, 0x50, 0xe3, // 0x08000004: cmp r0, #3
            0xfc, 0xff, 0xff, 0xba, // 0x08000008: blt 0x08000000
            0x1e, 0xff, 0x2f, 0xe1, // 0x0800000c: bx r14
            0xfe, 0xff, 0xff, 0xea, // 0x08000010: b .
        };
        var rig = try TestRig.init(.gba, &loop_rom);
        defer rig.deinit();
        _ = rig.dbg.writeRegister("lr", 0x08000010);
        try rig.dbg.addBreakpoint(0x08000000);
        const stop = try rig.dbg.finish(20);
        try std.testing.expect(stop.reason == .breakpoint and stop.steps == 3 and stop.pc == 0x08000000);
        try std.testing.expect(rig.core.gba.cpu.r[0] == 1);
    }
}

test "finish on GBA prefers LR, falls back to the stack and reports missing returns" {
    // The function returns through the stack (ldr pc, [sp], #4), so a missing
    // LR is exercised by the stack-scan fallback just as a real pop/pc would.
    const rom = [_]u8{
        0x01, 0x00, 0xa0, 0xe3, // 0x08000000: mov r0, #1
        0x05, 0x00, 0x80, 0xe2, // 0x08000004: add r0, r0, #5
        0x04, 0xf0, 0x9d, 0xe4, // 0x08000008: ldr pc, [sp], #4
        0x03, 0x00, 0xa0, 0xe3, // 0x0800000c: mov r0, #3
        0xfe, 0xff, 0xff, 0xea, // 0x08000010: b .
    };
    // No LR and a zeroed stack: no plausible return address, nothing executes.
    {
        var rig = try TestRig.init(.gba, &rom);
        defer rig.deinit();
        try std.testing.expectError(error.NoReturnAddress, rig.dbg.finish(20));
        try std.testing.expectEqual(@as(u32, 0x08000000), rig.core.pc());
        try std.testing.expect(rig.dbg.watch_hit == null);
    }
    // LR is not code (0): the stack word at SP is the return address.
    {
        var rig = try TestRig.init(.gba, &rom);
        defer rig.deinit();
        _ = rig.dbg.writeRegister("lr", 0);
        _ = rig.dbg.writeRegister("sp", 0x03007f00);
        pokeWord32(&rig.dbg, 0x03007f00, 0x0800000c);
        const stop = try rig.dbg.finish(20);
        try std.testing.expect(stop.reason == .finish and stop.steps == 3 and stop.pc == 0x0800000c);
        try std.testing.expect(rig.core.gba.cpu.r[0] == 6);
        try std.testing.expectEqual(@as(u32, 0x03007f04), rig.core.gba.cpu.r[13]);
    }
    // A plausible LR wins over a different stack candidate: this variant
    // returns via bx lr, so only the LR target lets finish complete.
    const lr_rom = [_]u8{
        0x01, 0x00, 0xa0, 0xe3, // 0x08000000: mov r0, #1
        0x05, 0x00, 0x80, 0xe2, // 0x08000004: add r0, r0, #5
        0x1e, 0xff, 0x2f, 0xe1, // 0x08000008: bx r14
        0x03, 0x00, 0xa0, 0xe3, // 0x0800000c: mov r0, #3
        0xfe, 0xff, 0xff, 0xea, // 0x08000010: b .
    };
    {
        var rig = try TestRig.init(.gba, &lr_rom);
        defer rig.deinit();
        _ = rig.dbg.writeRegister("lr", 0x0800000c);
        pokeWord32(&rig.dbg, 0x03007f00, 0x08000009); // would target 0x08000008
        const stop = try rig.dbg.finish(20);
        try std.testing.expect(stop.reason == .finish and stop.steps == 3 and stop.pc == 0x0800000c);
    }
    // An LR outside code memory is ignored in favour of the stack.
    {
        var rig = try TestRig.init(.gba, &rom);
        defer rig.deinit();
        _ = rig.dbg.writeRegister("lr", 0x12345678);
        pokeWord32(&rig.dbg, 0x03007f00, 0x0800000d); // Thumb-tagged -> 0x0800000c
        pokeWord32(&rig.dbg, 0x03007f04, 0xdeadbeef);
        const stop = try rig.dbg.finish(20);
        try std.testing.expect(stop.reason == .finish and stop.steps == 3 and stop.pc == 0x0800000c);
    }
}

test "finish arms watchpoints and the access log on GBA" {
    const rom = [_]u8{
        0x2a, 0x00, 0xa0, 0xe3, // 0x08000000: mov r0, #42
        0x02, 0x14, 0xa0, 0xe3, // 0x08000004: mov r1, #0x02000000
        0x00, 0x00, 0x81, 0xe5, // 0x08000008: str r0, [r1]
        0x1e, 0xff, 0x2f, 0xe1, // 0x0800000c: bx r14
        0x03, 0x00, 0xa0, 0xe3, // 0x08000010: mov r0, #3 (return address)
        0xfe, 0xff, 0xff, 0xea, // 0x08000014: b .
    };
    var rig = try TestRig.init(.gba, &rom);
    defer rig.deinit();
    const dbg = &rig.dbg;
    _ = dbg.writeRegister("lr", 0x08000010);
    try dbg.addWatchpointKind(0x02000000, 4, .write);
    dbg.setAccessLogEnabled(true);
    const stop = try dbg.finish(20);
    try std.testing.expect(stop.reason == .watchpoint and stop.steps == 3 and stop.pc == 0x0800000c);
    try std.testing.expectEqual(@as(?u32, 0x02000000), stop.watch);
    try std.testing.expect(stop.watch_kind.? == .write);
    const log = dbg.accessLog();
    try std.testing.expectEqual(@as(usize, 1), log.len);
    try std.testing.expect(log[0].address == 0x02000000 and log[0].size == 4 and log[0].is_write and log[0].value == 42 and log[0].pc == 0x08000008);
    try std.testing.expect(dbg.watch_hit.? == 0x02000000);
    // Second finish: no more writes, returns to the caller, fresh hit state.
    const ret = try dbg.finish(20);
    try std.testing.expect(ret.reason == .finish and ret.steps == 1 and ret.pc == 0x08000010);
    try std.testing.expect(dbg.watch_hit == null);
}

test "finish runs a Thumb function back to its caller" {
    const rom = [_]u8{
        0x01, 0x20, // 0x08000000: movs r0, #1
        0x05, 0x30, // 0x08000002: adds r0, #5
        0x70, 0x47, // 0x08000004: bx r14
        0x03, 0x20, // 0x08000006: movs r0, #3 (caller)
        0xfe, 0xe7, // 0x08000008: b .
        0x00, 0x00,
        0x00, 0x00,
        0x00, 0x00,
    };
    {
        var rig = try TestRig.init(.gba, &rom);
        defer rig.deinit();
        rig.core.gba.cpu.cpsr |= 32;
        _ = rig.dbg.writeRegister("lr", 0x08000007); // Thumb return: bit 0 set.
        const stop = try rig.dbg.finish(20);
        try std.testing.expect(stop.reason == .finish and stop.steps == 3 and stop.pc == 0x08000006);
        try std.testing.expect(rig.core.gba.cpu.r[0] == 6);
        try std.testing.expect(rig.core.gba.cpu.cpsr & 32 != 0);
        try std.testing.expectEqualStrings("movs r0, #3", rig.dbg.trace().instruction.text());
    }
    // LR = 0: the stack supplies the (odd, Thumb-tagged) return address. This
    // function returns with pop {pc}, so the return target is the stack word.
    const stack_rom = [_]u8{
        0x01, 0x20, // 0x08000000: movs r0, #1
        0x05, 0x30, // 0x08000002: adds r0, #5
        0x00, 0xbd, // 0x08000004: pop {pc}
        0x03, 0x20, // 0x08000006: movs r0, #3 (caller)
        0xfe, 0xe7, // 0x08000008: b .
        0x00, 0x00,
        0x00, 0x00,
    };
    {
        var rig = try TestRig.init(.gba, &stack_rom);
        defer rig.deinit();
        rig.core.gba.cpu.cpsr |= 32;
        _ = rig.dbg.writeRegister("lr", 0);
        pokeWord32(&rig.dbg, 0x03007f00, 0x08000007);
        const stop = try rig.dbg.finish(20);
        try std.testing.expect(stop.reason == .finish and stop.steps == 3 and stop.pc == 0x08000006);
        try std.testing.expect(rig.core.gba.cpu.r[0] == 6);
        try std.testing.expectEqual(@as(u32, 0x03007f04), rig.core.gba.cpu.r[13]);
    }
    // Nothing plausible: NoReturnAddress without executing.
    {
        var rig = try TestRig.init(.gba, &rom);
        defer rig.deinit();
        rig.core.gba.cpu.cpsr |= 32;
        try std.testing.expectError(error.NoReturnAddress, rig.dbg.finish(20));
        try std.testing.expectEqual(@as(u32, 0x08000000), rig.core.pc());
    }
}

test "finish runs an SM83 function back to its caller via the stack" {
    var rom: [0x150]u8 = @splat(0);
    @memcpy(rom[0x100..0x109], &[_]u8{ 0x3e, 0x01, 0xcd, 0x20, 0x01, 0x3e, 0x03, 0x18, 0xfe });
    @memcpy(rom[0x120..0x123], &[_]u8{ 0x3e, 0x02, 0xc9 });
    {
        var rig = try TestRig.init(.gb, &rom);
        defer rig.deinit();
        const dbg = &rig.dbg;
        const reached = try dbg.run(2);
        try std.testing.expect(reached.reason == .budget and reached.pc == 0x120);
        try std.testing.expectEqual(@as(u16, 0xfffc), rig.core.gb.cpu.sp);
        const stop = try dbg.finish(20);
        try std.testing.expect(stop.reason == .finish and stop.steps == 2 and stop.pc == 0x105);
        try std.testing.expect(dbg.registers().gb.a == 2);
        try std.testing.expectEqual(@as(u16, 0xfffe), rig.core.gb.cpu.sp);
        try std.testing.expectEqualStrings("ld a, $03", dbg.trace().instruction.text());
        // The caller's instruction at the return address has not run yet.
        const after = try dbg.next(20);
        try std.testing.expect(after.reason == .step and after.steps == 1 and after.pc == 0x107);
        try std.testing.expect(dbg.registers().gb.a == 3);
    }
    // Breakpoint inside the callee and at the return address.
    {
        var rig = try TestRig.init(.gb, &rom);
        defer rig.deinit();
        _ = try rig.dbg.run(2);
        try rig.dbg.addBreakpoint(0x122);
        const stop = try rig.dbg.finish(20);
        try std.testing.expect(stop.reason == .breakpoint and stop.steps == 1 and stop.pc == 0x122);
        try std.testing.expect(rig.core.gb.cpu.a == 2);
    }
    {
        var rig = try TestRig.init(.gb, &rom);
        defer rig.deinit();
        _ = try rig.dbg.run(2);
        try rig.dbg.addBreakpoint(0x105);
        const stop = try rig.dbg.finish(20);
        try std.testing.expect(stop.reason == .breakpoint and stop.steps == 2 and stop.pc == 0x105);
        try std.testing.expect(rig.core.gb.cpu.a == 2);
    }
    // Budget exhaustion inside the callee.
    {
        var rig = try TestRig.init(.gb, &rom);
        defer rig.deinit();
        _ = try rig.dbg.run(2);
        const stop = try rig.dbg.finish(1);
        try std.testing.expect(stop.reason == .budget and stop.steps == 1 and stop.pc == 0x122);
    }
    // No plausible return address: zeroed WRAM stack and an SP outside stack memory.
    {
        var ret_rom: [0x150]u8 = @splat(0);
        ret_rom[0x100] = 0xc9;
        var rig = try TestRig.init(.gb, &ret_rom);
        defer rig.deinit();
        _ = rig.dbg.writeRegister("sp", 0xd000);
        try std.testing.expectError(error.NoReturnAddress, rig.dbg.finish(20));
        try std.testing.expectEqual(@as(u32, 0x100), rig.core.pc());
        _ = rig.dbg.writeRegister("sp", 0x0000);
        try std.testing.expectError(error.NoReturnAddress, rig.dbg.finish(20));
    }
}

test "stackTrace unwinds GBA frames from LR and stack words with symbols" {
    const rom: [0x100]u8 = @splat(0);
    var rig = try TestRig.init(.gba, &rom);
    defer rig.deinit();
    const dbg = &rig.dbg;
    _ = dbg.writeRegister("sp", 0x03007f00);
    _ = dbg.writeRegister("lr", 0x08000105); // Thumb-tagged return -> 0x08000104
    _ = dbg.writeRegister("pc", 0x08000000);
    var entries = [_]SymbolEntry{
        .{ .address = 0x08000000, .size = 0x20, .name = "current_fn" },
        .{ .address = 0x08000104, .size = 0x10, .name = "caller_fn" },
        .{ .address = 0x08000206, .size = 0x10, .name = "grand_fn" },
    };
    var bytes: [0]u8 = .{};
    var symbols: Symbols = .{ .bytes = bytes[0..], .entries = entries[0..] };
    dbg.setSymbols(&symbols);
    pokeWord32(dbg, 0x03007f00, 0x12345678); // data: not a code address, skipped
    pokeWord32(dbg, 0x03007f04, 0x08000207); // Thumb return -> 0x08000206
    pokeWord32(dbg, 0x03007f08, 0x08000300); // ARM return (word aligned)
    pokeWord32(dbg, 0x03007f0c, 0x08000207); // repeat -> scan stops
    dbg.setAccessLogEnabled(true); // stackTrace must not log or step anything
    var frames: [8]Debugger.Frame = undefined;
    const n = dbg.stackTrace(&frames);
    try std.testing.expectEqual(@as(usize, 4), n);
    try std.testing.expect(frames[0].pc == 0x08000000 and frames[0].sp == 0x03007f00);
    try std.testing.expectEqualStrings("current_fn", frames[0].symbol.?);
    try std.testing.expect(frames[1].pc == 0x08000104 and frames[1].sp == 0x03007f00);
    try std.testing.expectEqualStrings("caller_fn", frames[1].symbol.?);
    try std.testing.expect(frames[2].pc == 0x08000206 and frames[2].sp == 0x03007f08);
    try std.testing.expectEqualStrings("grand_fn", frames[2].symbol.?);
    try std.testing.expect(frames[3].pc == 0x08000300 and frames[3].sp == 0x03007f0c and frames[3].symbol == null);
    try std.testing.expectEqual(@as(usize, 0), dbg.accessLogCount());
    try std.testing.expectEqual(@as(u32, 0x08000000), rig.core.pc());
    // Cap to the caller's buffer.
    var one: [1]Debugger.Frame = undefined;
    try std.testing.expectEqual(@as(usize, 1), dbg.stackTrace(&one));
    try std.testing.expect(one[0].pc == 0x08000000);
    var two: [2]Debugger.Frame = undefined;
    try std.testing.expectEqual(@as(usize, 2), dbg.stackTrace(&two));
    try std.testing.expect(two[1].pc == 0x08000104);
    try std.testing.expectEqual(@as(usize, 0), dbg.stackTrace(frames[0..0]));
    // LR = 0 and SP outside stack memory: only the current frame.
    _ = dbg.writeRegister("lr", 0);
    _ = dbg.writeRegister("sp", 0x00000000);
    try std.testing.expectEqual(@as(usize, 1), dbg.stackTrace(&frames));
    try std.testing.expect(frames[0].pc == 0x08000000 and frames[0].sp == 0 and frames[0].symbol != null);
}

test "stackTrace walks SM83 return addresses from the stack" {
    var rom: [0x150]u8 = @splat(0);
    var core = try Core.init(.gb, &rom);
    var dbg = Debugger.init(&core);
    var entries = [_]SymbolEntry{
        .{ .address = 0x0200, .size = 0x10, .name = "gb_caller" },
    };
    var bytes: [0]u8 = .{};
    var symbols: Symbols = .{ .bytes = bytes[0..], .entries = entries[0..] };
    dbg.setSymbols(&symbols);
    _ = dbg.writeRegister("sp", 0xd000);
    // [SP] = caller, [SP+2] = invalid, [SP+4] = caller's caller, [SP+6] = repeat.
    pokeWord16(&dbg, 0xd000, 0x0200);
    pokeWord16(&dbg, 0xd002, 0xffff);
    pokeWord16(&dbg, 0xd004, 0x0300);
    pokeWord16(&dbg, 0xd006, 0x0200);
    var frames: [8]Debugger.Frame = undefined;
    const n = dbg.stackTrace(&frames);
    try std.testing.expectEqual(@as(usize, 3), n);
    try std.testing.expect(frames[0].pc == 0x0100 and frames[0].sp == 0xd000 and frames[0].symbol == null);
    try std.testing.expect(frames[1].pc == 0x0200 and frames[1].sp == 0xd002);
    try std.testing.expectEqualStrings("gb_caller", frames[1].symbol.?);
    try std.testing.expect(frames[2].pc == 0x0300 and frames[2].sp == 0xd006 and frames[2].symbol == null);
    // Cap to out.len.
    var one: [1]Debugger.Frame = undefined;
    try std.testing.expectEqual(@as(usize, 1), dbg.stackTrace(&one));
    try std.testing.expect(one[0].pc == 0x0100);
    var two: [2]Debugger.Frame = undefined;
    try std.testing.expectEqual(@as(usize, 2), dbg.stackTrace(&two));
    try std.testing.expect(two[1].pc == 0x0200);
    try std.testing.expectEqual(@as(usize, 0), dbg.stackTrace(frames[0..0]));
    // A repeated candidate ends the scan.
    pokeWord16(&dbg, 0xd002, 0x0200);
    try std.testing.expectEqual(@as(usize, 2), dbg.stackTrace(&frames));
    // A candidate equal to the current PC is a repeat.
    pokeWord16(&dbg, 0xd000, 0x0100);
    try std.testing.expectEqual(@as(usize, 1), dbg.stackTrace(&frames));
    // SP outside stack memory: only the current frame.
    _ = dbg.writeRegister("sp", 0x0000);
    try std.testing.expectEqual(@as(usize, 1), dbg.stackTrace(&frames));
    try std.testing.expect(frames[0].pc == 0x0100 and frames[0].sp == 0);
    // Default HRAM stack: a return address at 0xFFFC is found.
    _ = dbg.writeRegister("sp", 0xfffc);
    pokeWord16(&dbg, 0xfffc, 0x0456);
    try std.testing.expectEqual(@as(usize, 2), dbg.stackTrace(&frames));
    try std.testing.expect(frames[1].pc == 0x0456 and frames[1].sp == 0xfffe);
}
