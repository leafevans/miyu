// SPDX-License-Identifier: MPL-2.0
//! CLI-side cheat prep: static ROM-patch images and PC-hook plumbing.
//!
//! `prepareRom` applies a set's static ROM patches to a caller-owned copy
//! before Core construction, leaving the original untouched on platform
//! mismatch or when the set has no ROM patches. `CheatHook` is the Core step
//! hook for PC-hooked sets: it applies the set only on steps whose pre-step PC
//! falls in a hooked range.
const std = @import("std");
const miyu = @import("miyu");

/// Result of `prepareRom`.
pub const Prepared = struct {
    /// Image for Core construction: the original `rom` or a new patched copy.
    rom: []const u8,
    /// True when `rom` is a fresh allocation owned by the caller's allocator.
    patched: bool,
};

/// Apply `cheats` static ROM patches to a copy of `rom` when the set and the
/// effective `model` name the same platform and ≥1 ROM patch exists. GBA and
/// GB sets both use this path. A platform mismatch or runtime-only set leaves
/// `rom` untouched, uncopied. `model` must be the already-resolved machine
/// model (never `.auto`): an explicit `.auto` is classified as the GB family,
/// matching the historical CLI path where the caller resolved it first.
pub fn prepareRom(allocator: std.mem.Allocator, rom: []const u8, cheats: *const miyu.Cheats, model: miyu.Model) !Prepared {
    const target_is_gb = model != .gba;
    if (cheats.gb != target_is_gb) return .{ .rom = rom, .patched = false };
    if (!cheats.hasRomPatches()) return .{ .rom = rom, .patched = false };
    const patched = try allocator.dupe(u8, rom);
    errdefer allocator.free(patched);
    cheats.patchRom(patched);
    return .{ .rom = patched, .patched = true };
}

/// Host-side per-instruction runner for a PC-hooked cheat set. Install as
/// the Core step hook only while `cheats.hook_pc != null`; the caller then
/// skips its per-frame `apply`, so the set runs exactly at hooked PCs.
pub const CheatHook = struct {
    cheats: *const miyu.Cheats,

    /// True when `pc` falls in the primary hook range or a merged extra
    /// range. A null `hook_end` makes the primary hook an exact PC.
    pub fn matches(self: *const CheatHook, pc: u32) bool {
        if (self.cheats.hook_pc) |start| {
            const end = self.cheats.hook_end orelse start;
            if (pc >= start and pc <= end) return true;
        }
        for (self.cheats.extra_hooks[0..self.cheats.extra_hook_len]) |hook| {
            if (pc >= hook.start and pc <= hook.end) return true;
        }
        return false;
    }

    /// Core step-hook callback: apply the set when the pre-step PC matches.
    pub fn run(ctx: *anyopaque, core: *miyu.Core) void {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        if (self.matches(core.pc())) self.cheats.apply(core);
    }
};

/// Tracks per-frame runtime cheat application for GBA replay, where the runner
/// can stop inside a frame at VBlank and resume it later. `run` applies the set
/// at most once for each 280,896-cycle frame index relative to `origin`.
pub const FrameApply = struct {
    origin: u64,
    applied_frame: ?u64 = null,

    /// Applies `cheats` when the current GBA frame has not been applied yet.
    pub fn run(self: *FrameApply, core: *miyu.Core, cheats: *const miyu.Cheats) void {
        if (cheats.hook_pc != null or core.* != .gba) return;
        const frame = (core.gba.cycles -| self.origin) / 280896;
        if (self.applied_frame != null and self.applied_frame.? == frame) return;
        cheats.apply(core);
        self.applied_frame = frame;
    }
};

fn putWord(rom: []u8, offset: usize, word: u32) void {
    std.mem.writeInt(u32, rom[offset..][0..4], word, .little);
}

test "prepareRom patches GBA and GB images only on a matching platform" {
    const a = std.testing.allocator;

    // GBA raw addr:value ROM patch: 0x08000100 -> file offset 0x100, one byte.
    var gba_set: miyu.Cheats = .{};
    _ = try miyu.CheatFiles.loadIntoAlloc(a, &gba_set, "# Patch\n08000100:42\n");
    var gba_rom: [0x200]u8 = @splat(0);
    gba_rom[0x100] = 0xaa;
    const gba = try prepareRom(a, &gba_rom, &gba_set, .gba);
    defer if (gba.patched) a.free(gba.rom);
    try std.testing.expect(gba.patched);
    try std.testing.expectEqual(@as(u8, 0x42), gba.rom[0x100]);
    try std.testing.expectEqual(@as(u8, 0xaa), gba_rom[0x100]); // caller image untouched
    // GBA set vs Game Boy target: must not patch.
    const gba_on_gb = try prepareRom(a, &gba_rom, &gba_set, .gb);
    try std.testing.expect(!gba_on_gb.patched);
    try std.testing.expectEqual(@as(u8, 0xaa), gba_on_gb.rom[0x100]);

    // GB Game Genie patch: aa0-01b writes 0xaa at 0x4001.
    var gb_set: miyu.Cheats = .{};
    _ = try miyu.CheatFiles.loadIntoAlloc(a, &gb_set, "# Genie\naa0-01b\n");
    var gb_rom: [0x8000]u8 = @splat(0);
    const gb = try prepareRom(a, &gb_rom, &gb_set, .gbc);
    defer if (gb.patched) a.free(gb.rom);
    try std.testing.expect(gb.patched);
    try std.testing.expectEqual(@as(u8, 0xaa), gb.rom[0x4001]);
    try std.testing.expectEqual(@as(u8, 0), gb_rom[0x4001]);
    // GB set vs GBA target: stays untouched.
    const gb_on_gba = try prepareRom(a, &gb_rom, &gb_set, .gba);
    try std.testing.expect(!gb_on_gba.patched);
    try std.testing.expectEqual(@as(u8, 0), gb_on_gba.rom[0x4001]);

    // Runtime-only cheats don't trigger a copy.
    var write_only: miyu.Cheats = .{};
    _ = try miyu.CheatFiles.loadIntoAlloc(a, &write_only, "# Write\n82000000 FFFF\n");
    const unchanged = try prepareRom(a, &gba_rom, &write_only, .gba);
    try std.testing.expect(!unchanged.patched);
    try std.testing.expectEqual(gba_rom.len, unchanged.rom.len);
}

test "CLI cheat hook applies a hooked set only when runFrame reaches the PC" {
    const a = std.testing.allocator;
    var cheats: miyu.Cheats = .{};
    _ = try miyu.CheatFiles.loadIntoAlloc(a, &cheats, "# Native hook and write\n10000100 0000\n82000000 FFFF\n");
    try std.testing.expectEqual(@as(?u32, 0x08000100), cheats.hook_pc);
    var hook: CheatHook = .{ .cheats = &cheats };
    try std.testing.expect(hook.matches(0x08000100));
    try std.testing.expect(!hook.matches(0x08000000));

    // Hit: branch entry -> hooked PC, then loop there.
    var hit_rom: [0x200]u8 = @splat(0);
    putWord(&hit_rom, 0x000, 0xea00003e); // b 0x08000100
    putWord(&hit_rom, 0x100, 0xeafffffe); // b .
    const hit = try a.create(miyu.Core);
    defer a.destroy(hit);
    hit.* = try miyu.Core.init(.gba, &hit_rom);
    hit.setStepHook(.{ .context = &hook, .callback = CheatHook.run });
    _ = try hit.runFrame();
    try std.testing.expectEqual(@as(u16, 0xffff), hit.gba.bus.read16(0x02000000));

    // Miss: loop at entry, so hooked PC is never reached this frame.
    var miss_rom: [0x200]u8 = @splat(0);
    putWord(&miss_rom, 0x000, 0xeafffffe); // b .
    const miss = try a.create(miyu.Core);
    defer a.destroy(miss);
    miss.* = try miyu.Core.init(.gba, &miss_rom);
    miss.setStepHook(.{ .context = &hook, .callback = CheatHook.run });
    _ = try miss.runFrame();
    try std.testing.expectEqual(@as(u16, 0), miss.gba.bus.read16(0x02000000));
}

test "prepared GBA ROM patch changes executed code" {
    const a = std.testing.allocator;
    var cheats: miyu.Cheats = .{};
    _ = try miyu.CheatFiles.loadIntoAlloc(a, &cheats, "# Move immediate\n08000004:42\n");
    var base: [0x20]u8 = @splat(0);
    putWord(&base, 0x00, 0xe59f1008); // ldr r1, [pc, #8] -> 0x02000000
    putWord(&base, 0x04, 0xe3a00011); // mov r0, #0x11 (patched to #0x42)
    putWord(&base, 0x08, 0xe5810000); // str r0, [r1]
    putWord(&base, 0x0c, 0xeafffffe); // b .
    putWord(&base, 0x10, 0x02000000);

    // The original image runs the unpatched immediate.
    var empty: miyu.Cheats = .{};
    const plain = try prepareRom(a, &base, &empty, .gba);
    try std.testing.expect(!plain.patched);
    const plain_core = try a.create(miyu.Core);
    defer a.destroy(plain_core);
    plain_core.* = try miyu.Core.init(.gba, plain.rom);
    _ = try plain_core.runFrame();
    try std.testing.expectEqual(@as(u32, 0x11), plain_core.gba.bus.read32(0x02000000));

    // The prepared copy executes the patched immediate.
    const prepared = try prepareRom(a, &base, &cheats, .gba);
    defer if (prepared.patched) a.free(prepared.rom);
    try std.testing.expect(prepared.patched);
    const patched_core = try a.create(miyu.Core);
    defer a.destroy(patched_core);
    patched_core.* = try miyu.Core.init(.gba, prepared.rom);
    _ = try patched_core.runFrame();
    try std.testing.expectEqual(@as(u32, 0x42), patched_core.gba.bus.read32(0x02000000));
}

test "FrameApply applies runtime cheats once per GBA frame" {
    const a = std.testing.allocator;
    var cheats: miyu.Cheats = .{};
    cheats.operations[0] = .{ .kind = .add, .address = 0x02000000, .value = 1, .width = 2 };
    cheats.count = 1;
    var rom: [0x200]u8 = @splat(0);
    putWord(&rom, 0x00, 0xeafffffe); // b .
    const core = try a.create(miyu.Core);
    defer a.destroy(core);
    core.* = try miyu.Core.init(.gba, &rom);
    var apply: FrameApply = .{ .origin = 0 };
    apply.run(core, &cheats);
    apply.run(core, &cheats); // Resuming the same frame must not add again.
    try std.testing.expectEqual(@as(u16, 1), core.gba.bus.read16(0x02000000));
    core.gba.cycles = 280896;
    apply.run(core, &cheats);
    try std.testing.expectEqual(@as(u16, 2), core.gba.bus.read16(0x02000000));
}
