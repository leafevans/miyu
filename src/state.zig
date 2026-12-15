// SPDX-License-Identifier: MPL-2.0
//! Versioned machine snapshots: magic, model, image digests, machine fields and
//! a BLAKE3 trailer. Never embed ROM/firmware bytes. BLAKE3 only detects damage,
//! not authenticity — load snapshots only from trusted sources.
const std = @import("std");
const Core = @import("core.zig").Core;
const Audio = @import("audio.zig");
const GB = @import("gb.zig");
const GBA = @import("gba.zig");
const GBVideo = @import("gb/video.zig");

// Wire layout: MIYU | version (LE16) | model | ROM/firmware digests (zero if
// absent) | machine fields | BLAKE3 of all preceding bytes. Version 13 hashes
// live audio slots only (not borrowed images). Bump `version` on any field
// order, width, enum tag or meaning change.
//
// v20 adds the GBA vbaBugCompat flag and the Save.Kind.auto pending tag.
// v19 added the host audio sample rate and its precomputed DMG high-pass
// charge to the audio state. v18 added optional GBA Game Boy Player SIO state;
// v17 added the optional Battle Chip Gate state; v16 added SGB2 tag 5 and flag.
const version = 20;
const header = 71;
const Digest = [32]u8;

fn digest(bytes: []const u8) Digest {
    var result: Digest = undefined;
    std.crypto.hash.Blake3.hash(bytes, &result, .{});
    return result;
}

fn model(core: *const Core) u8 {
    return switch (core.*) {
        // 0: DMG, 1: CGB, 2: GBA, 3: CGB DMG-compat, 4: SGB, 5: SGB2.
        .gb => |*m| if (m.bus.video.sgb.enabled) (if (m.bus.sgb2) 5 else 4) else if (!m.bus.cgb_hw) 0 else if (m.bus.video.cgb) 1 else 3,
        .gba => 2,
    };
}

fn imageIds(core: *const Core) [64]u8 {
    switch (core.*) {
        inline else => |*m| return digest(m.bus.rom) ++ (if (m.bus.firmware) |fw| digest(fw) else @as(Digest, @splat(0))),
    }
}

/// Serialize `core` into a caller-owned buffer. ROM, firmware and other
/// borrowed images are stored as digests, never copied. Free with the same
/// allocator.
pub fn encode(allocator: std.mem.Allocator, core: *const Core) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    const h = try out.addManyAsSlice(allocator, header);
    h[0..4].* = "MIYU".*;
    std.mem.writeInt(u16, h[4..6], version, .little);
    h[6] = model(core);
    h[7..71].* = imageIds(core);
    var writer: Writer = .{ .out = &out, .allocator = allocator };
    switch (core.*) {
        inline else => |*m| try fields(&writer, m),
    }
    const sum = digest(out.items);
    try out.appendSlice(allocator, &sum);
    return out.toOwnedSlice(allocator);
}

/// Restores a snapshot from `encode` (same version, model, ROM and firmware).
/// Decodes into a scratch machine first, leaving `core` untouched on failure.
/// Errors: `InvalidState`, `UnsupportedStateVersion`, `StateModelMismatch`,
/// `StateImageMismatch`, `OutOfMemory`.
pub fn decode(allocator: std.mem.Allocator, core: *Core, data: []const u8) !void {
    if (data.len < header + 32 or !std.mem.eql(u8, data[0..4], "MIYU")) return error.InvalidState;
    if (std.mem.readInt(u16, data[4..6], .little) != version) return error.UnsupportedStateVersion;
    const end = data.len - 32;
    if (!std.mem.eql(u8, data[end..], &digest(data[0..end]))) return error.InvalidState;

    const next = try allocator.create(Core);
    defer allocator.destroy(next);
    // Copy as bytes: assigning a ~700 KiB Core by value can spill a temp on the
    // stack in debug builds (macOS arm64). Copying the live machine also keeps
    // borrowed image pointers alive.
    @memcpy(std.mem.asBytes(next), std.mem.asBytes(core));
    var reader: Reader = .{ .rest = data[header..end] };
    // One switch only. Debug builds materialize a full Core copy per switch or
    // per `core.gb`/`next.gba` access; validations therefore capture the small
    // original metadata before `fields` and never touch `core` again until the
    // final byte copy. This keeps Lua loadStateBuffer inside a 1 MiB stack.
    switch (next.*) {
        .gb => |*m| {
            const expected_model: u8 = if (m.bus.video.sgb.enabled) (if (m.bus.sgb2) 5 else 4) else if (!m.bus.cgb_hw) 0 else if (m.bus.video.cgb) 1 else 3;
            if (data[6] != expected_model) return error.StateModelMismatch;
            const ids: [64]u8 = digest(m.bus.rom) ++ (if (m.bus.firmware) |fw| digest(fw) else @as(Digest, @splat(0)));
            if (!std.mem.eql(u8, data[7..71], &ids)) return error.StateImageMismatch;
            const orig_ram_size = m.bus.ram_size;
            const orig_mapper = m.bus.mapper;
            const orig_video_cgb = m.bus.video.cgb;
            const orig_video_cgb_hw = m.bus.video.cgb_hw;
            const orig_cgb_hw = m.bus.cgb_hw;
            const orig_sgb_enabled = m.bus.video.sgb.enabled;
            try fields(&reader, m);
            const v = &m.bus.video;
            if (m.bus.ram_size != orig_ram_size or m.bus.mapper != orig_mapper or
                v.cgb != orig_video_cgb or v.cgb_hw != orig_video_cgb_hw or
                m.bus.cgb_hw != orig_cgb_hw or v.bank > 1 or v.count > v.sprites.len or
                v.line >= 154 or v.dot >= 456 or v.mode > 3) return error.InvalidState;
            const sg = &v.sgb;
            if (sg.enabled != orig_sgb_enabled or sg.render_mode > 3 or
                sg.transfer_frames > 5 or sg.buffer_index > 7 or sg.bit < -1 or sg.bit > 129 or
                sg.controllers > 3 or sg.current_controller > 3 or sg.command_header >> 3 > 25)
                return error.InvalidState;
            for (v.sprites[0..v.count]) |offset| if (offset >= v.oam.len or offset % 4 != 0) return error.InvalidState;
            const decoded_model: u8 = if (v.sgb.enabled) (if (m.bus.sgb2) 5 else 4) else if (!m.bus.cgb_hw) 0 else if (v.cgb) 1 else 3;
            if (reader.rest.len != 0 or decoded_model != expected_model) return error.InvalidState;
        },
        .gba => |*m| {
            if (data[6] != 2) return error.StateModelMismatch;
            const ids: [64]u8 = digest(m.bus.rom) ++ (if (m.bus.firmware) |fw| digest(fw) else @as(Digest, @splat(0)));
            if (!std.mem.eql(u8, data[7..71], &ids)) return error.StateImageMismatch;
            const orig_reader = m.bus.reader != null;
            try fields(&reader, m);
            const b = &m.bus;
            if ((b.reader != null) != orig_reader) return error.InvalidState;
            if (b.reader) |*device| {
                if (device.queued > device.cards.len) return error.InvalidState;
            }
            if (b.dot >= 1232 or b.save.block >= 1024 or (b.save.bank != 0 and b.save.bank != 65536) or
                b.rtc.index > b.rtc.length or b.rtc.length > b.rtc.buffer.len) return error.InvalidState;
            for (b.audio.fifo) |fifo| if (fifo.remaining > 4) return error.InvalidState;
            if (b.pending) |t| {
                if (t.remaining == 0 or (t.width != 2 and t.width != 4) or
                    (t.fast and (t.width != 4 or t.remaining % 8 != 0))) return error.InvalidState;
            }
            if (reader.rest.len != 0) return error.InvalidState;
            b.video_cache = .{};
            // Idle-loop state is host timing policy, not guest state: drop transient
            // probes/detected loops on restore, but keep config.
            m.bus.idle.afterReset();
        },
    }
    @memcpy(std.mem.asBytes(core), std.mem.asBytes(next));
}
// Wire helpers. `fields` accepts either one, keeping encode and decode in a
// single definition.
const Writer = struct {
    out: *std.ArrayList(u8),
    allocator: std.mem.Allocator,

    fn integer(self: *Writer, comptime T: type, value: T) !void {
        const W = wireType(T);
        const dst = try self.out.addManyAsSlice(self.allocator, @sizeOf(W));
        std.mem.writeInt(W, dst[0..@sizeOf(W)], value, .little);
    }
};

const Reader = struct {
    rest: []const u8,

    fn take(self: *Reader, n: usize) ![]const u8 {
        if (n > self.rest.len) return error.InvalidState;
        const bytes = self.rest[0..n];
        self.rest = self.rest[n..];
        return bytes;
    }

    fn integer(self: *Reader, comptime T: type) !T {
        const W = wireType(T);
        const bytes = try self.take(@sizeOf(W));
        return std.math.cast(T, std.mem.readInt(W, bytes[0..@sizeOf(W)], .little)) orelse error.InvalidState;
    }
};

// Narrow integers widen to whole bytes and `usize` always occupies eight, so
// snapshots do not depend on the host word size.
fn wireType(comptime T: type) type {
    if (T == usize) return u64;
    const i = @typeInfo(T).int;
    return @Int(i.signedness, (i.bits + 7) / 8 * 8);
}

// The wire order is frozen independently of struct layout, so hot and cold bus
// fields can be regrouped without changing the snapshot format or version.
const gba_fields = [_][]const u8{
    "reader",
    "vfame",
    "multicart",
    "keypad",
    "bios_prefetch",
    "timing",
    "ewram",
    "iwram",
    "save",
    "rtc",
    "gpio",
    "audio",
    "affine",
    "vram",
    "palette",
    "oam",
    "io",
    "pixels",
    "dot",
    "cpu_fallthrough",
    "halted",
    "stopped",
    "irq_delay",
    "wait_mask",
    "pending",
    "timer_phase",
    "timer_reload",
    "timers_enabled",
    "timer_reloaded",
    "timer_offset",
    "sio",
    "dma",
    "vba_bug_compat",
};

fn fields(io: anytype, ptr: anytype) !void {
    const T = @TypeOf(ptr.*);
    const writing = @TypeOf(io) == *Writer;
    switch (@typeInfo(T)) {
        .int => if (writing) {
            try io.integer(T, ptr.*);
        } else {
            ptr.* = try io.integer(T);
        },
        .bool => if (writing) {
            try io.integer(u8, @intFromBool(ptr.*));
        } else {
            ptr.* = (try io.integer(u1)) != 0;
        },
        .@"enum" => |e| {
            if (writing) return io.integer(u8, @backingInt(ptr.*));
            const tag = try io.integer(u8);
            inline for (e.field_names) |name| {
                if (tag == @backingInt(@field(T, name))) {
                    ptr.* = @field(T, name);
                    return;
                }
            }
            return error.InvalidState;
        },
        .optional => {
            var present = if (writing) ptr.* != null else false;
            try fields(io, &present);
            if (!writing) ptr.* = if (present) @as(std.meta.Child(T), undefined) else null;
            if (ptr.*) |*value| try fields(io, value);
        },
        .array => |a| {
            // Frame pixels and PCM samples already have the current wire representation on LE.
            if (a.child == u8 or (@import("builtin").cpu.arch.endian() == .little and
                (a.child == u16 or a.child == i16)))
            {
                const bytes = std.mem.asBytes(ptr);
                if (writing) return io.out.appendSlice(io.allocator, bytes);
                @memcpy(bytes, try io.take(bytes.len));
            } else for (ptr) |*item| try fields(io, item);
        },
        .@"struct" => |s| {
            if (T == GBA) {
                if (s.field_names.len != gba_fields.len + 4) @compileError("Review GBA snapshot fields");
                inline for (gba_fields) |name| try fields(io, &@field(ptr.*, name));
                return;
            }
            inline for (s.field_names) |name| {
                // MBC6 flash is a borrowed, read-only cartridge image.
                if (comptime T == GB and std.mem.eql(u8, name, "flash")) continue;
                if (comptime T == GB and (std.mem.eql(u8, name, "rom") or std.mem.eql(u8, name, "firmware"))) continue;
                // The DMG tint is a host presentation option, not guest state.
                if (comptime T == GBVideo and std.mem.eql(u8, name, "dmg_palette")) continue;
                if (comptime T == Audio and std.mem.eql(u8, name, "samples")) continue;
                if (comptime T == GB and std.mem.eql(u8, name, "boot")) {
                    var mapped = if (writing) ptr.boot != null else false;
                    try fields(io, &mapped);
                    if (!writing) ptr.boot = if (mapped) ptr.firmware orelse return error.InvalidState else null;
                    continue;
                }
                try fields(io, &@field(ptr.*, name));
            }
            if (T == Audio) {
                // Only live ring slots are initialized. Keep the original head on restore.
                const cap = ptr.samples.len;
                if (ptr.head >= cap or ptr.count > cap) return error.InvalidState;
                for (0..ptr.count) |i| try fields(io, &ptr.samples[(ptr.head + i) % cap]);
            }
        },
        else => @compileError("unsupported snapshot field: " ++ @typeName(T)),
    }
}

test "snapshot round trips all models and wrapped audio" {
    const a = std.testing.allocator;
    const rom: [512]u8 = @splat(0);
    const core = try a.create(Core);
    defer a.destroy(core);
    for ([_]@import("core.zig").Model{ .gb, .gbc, .gbc_auto, .sgb, .sgb2, .gba }) |kind| {
        core.* = try Core.init(kind, &rom);
        _ = try core.step();
        const audio = switch (core.*) {
            .gb => |*m| &m.bus.audio,
            .gba => |*m| &m.bus.audio.psg,
        };
        audio.head = audio.samples.len - 1;
        audio.count = 2;
        audio.samples[audio.head] = .{ -7, 1 };
        audio.samples[0] = .{ 9, -3 };
        const bytes = try encode(a, core);
        defer a.free(bytes);
        core.* = try Core.init(kind, &rom);
        try decode(a, core, bytes);
        const again = try encode(a, core);
        defer a.free(again);
        try std.testing.expectEqualSlices(u8, bytes, again);
        var out: [2][2]i16 = undefined;
        try std.testing.expectEqual(2, core.drainAudio(&out));
        try std.testing.expectEqual([2]i16{ 9, -3 }, out[1]);
    }
}

// Reuse the same stack frame for successive resets of a large machine.
noinline fn bootTestCore(core: *Core, rom: []const u8, firmware: []const u8) !void {
    core.* = try Core.initWithBios(.gb, rom, firmware);
}

test "snapshot validates identity and restores boot mapping with borrowed images" {
    const a = std.testing.allocator;
    var rom: [512]u8 = @splat(0);
    var fw: [256]u8 = @splat(1);
    const core = try a.create(Core);
    defer a.destroy(core);
    try bootTestCore(core, &rom, &fw);
    const bytes = try encode(a, core);
    defer a.free(bytes);
    core.gb.bus.boot = null;
    const unmounted = try encode(a, core);
    defer a.free(unmounted);
    var copy = fw;
    try bootTestCore(core, &rom, &copy);
    try decode(a, core, unmounted);
    try std.testing.expect(core.gb.bus.boot == null);
    try decode(a, core, bytes);
    try std.testing.expect(core.gb.bus.boot.?.ptr == copy[0..].ptr);
    copy[0] ^= 1;
    try std.testing.expectError(error.StateImageMismatch, decode(a, core, bytes));
    copy[0] ^= 1;
    rom[0] ^= 1;
    try std.testing.expectError(error.StateImageMismatch, decode(a, core, bytes));
    core.* = try Core.init(.gbc, &rom);
    try std.testing.expectError(error.StateModelMismatch, decode(a, core, bytes));
    core.* = try Core.init(.sgb, &rom);
    try std.testing.expectError(error.StateModelMismatch, decode(a, core, bytes));
}

test "snapshot rejects unsupported, damaged and incomplete payloads atomically" {
    const a = std.testing.allocator;
    const core = try a.create(Core);
    defer a.destroy(core);
    try core.initInto(.gba, &.{ 0, 0, 0, 0 }, null);
    core.gba.bus.pending = .{ .src = 0, .dst = 4, .remaining = 3, .width = 2, .fast = false, .fill = 42 };
    core.gba.bus.affine.next[1][1] = -7;
    const bytes = try encode(a, core);
    defer a.free(bytes);
    core.gba.bus.pending = null;
    try decode(a, core, bytes);
    try std.testing.expectEqual(42, core.gba.bus.pending.?.fill.?);
    try std.testing.expectEqual(-7, core.gba.bus.affine.next[1][1]);
    core.gba.cpu.r[0] = 123;
    bytes[4] ^= 1;
    try std.testing.expectError(error.UnsupportedStateVersion, decode(a, core, bytes));
    bytes[4] ^= 1;
    bytes[header] ^= 1;
    try std.testing.expectError(error.InvalidState, decode(a, core, bytes));
    // Recompute the checksum on a shortened payload to fail after decoding CPU registers.
    const end = bytes.len - 33;
    bytes[end..][0..32].* = digest(bytes[0..end]);
    try std.testing.expectError(error.InvalidState, decode(a, core, bytes[0 .. end + 32]));
    try std.testing.expectEqual(123, core.gba.cpu.r[0]);
}

test "snapshot restores SGB protocol, palette, attribute and sound state" {
    const a = std.testing.allocator;
    var rom: [0x8000]u8 = @splat(0);
    const core = try a.create(Core);
    defer a.destroy(core);
    core.* = try Core.init(.sgb, &rom);
    const sgb = &core.gb.bus.video.sgb;
    sgb.palette[0] = 0x1234;
    sgb.attributes[0] = 0xab;
    sgb.attribute_files[90] = 0xcd;
    sgb.map_ram[0x801] = 0xef;
    sgb.char_ram[0x123] = 0x45;
    sgb.render_mode = 2;
    sgb.command_header = (7 << 3) | 1;
    sgb.buffer_index = 2;
    sgb.screen_indices[5] = 3;
    sgb.sound.effect_a = 0x17;
    sgb.sound.fade = 10;
    sgb.sound.a_level = 7;
    sgb.sound.apu_jump = 0x0400;
    sgb.data_snd_len = 5;
    sgb.jump_pc = 0x001234;
    const bytes = try encode(a, core);
    defer a.free(bytes);
    core.* = try Core.init(.sgb, &rom);
    try decode(a, core, bytes);
    const restored = &core.gb.bus.video.sgb;
    try std.testing.expectEqual(@as(u16, 0x1234), restored.palette[0]);
    try std.testing.expectEqual(@as(u8, 0xab), restored.attributes[0]);
    try std.testing.expectEqual(@as(u8, 0xcd), restored.attribute_files[90]);
    try std.testing.expectEqual(@as(u8, 0xef), restored.map_ram[0x801]);
    try std.testing.expectEqual(@as(u8, 0x45), restored.char_ram[0x123]);
    try std.testing.expectEqual(@as(u8, 2), restored.render_mode);
    try std.testing.expectEqual(@as(u8, (7 << 3) | 1), restored.command_header);
    try std.testing.expectEqual(@as(u8, 2), restored.buffer_index);
    try std.testing.expectEqual(@as(u8, 3), restored.screen_indices[5]);
    try std.testing.expectEqual(@as(u8, 0x17), restored.sound.effect_a);
    try std.testing.expectEqual(@as(u8, 10), restored.sound.fade);
    try std.testing.expectEqual(@as(u8, 7), restored.sound.a_level);
    try std.testing.expectEqual(@as(u16, 0x0400), restored.sound.apu_jump);
    try std.testing.expectEqual(@as(u8, 5), restored.data_snd_len);
    try std.testing.expectEqual(@as(u32, 0x001234), restored.jump_pc);
    // SGB snapshots are tagged separately and do not load into plain DMG.
    core.* = try Core.init(.gb, &rom);
    try std.testing.expectError(error.StateModelMismatch, decode(a, core, bytes));
}

test "host DMG tint is not part of the v20 snapshot wire" {
    const a = std.testing.allocator;
    var rom: [0x150]u8 = @splat(0);
    const core = try a.create(Core);
    defer a.destroy(core);
    core.* = try Core.init(.gb, &rom);
    const before = try encode(a, core);
    defer a.free(before);
    try core.setDmgPalette(.{ 0x2691, 0x19a9, 0x1105, 0x04a3 });
    const after = try encode(a, core);
    defer a.free(after);
    try std.testing.expectEqualSlices(u8, before, after);
    core.* = try Core.init(.gb, &rom);
    try core.setDmgPalette(.{ 0x7fcf, 0x738b, 0x56c3, 0x39e0 });
    try decode(a, core, before);
    try std.testing.expectEqual(@import("gb/video.zig").expandDmgPalette(.{ 0x7fcf, 0x738b, 0x56c3, 0x39e0 }), core.gb.bus.video.dmg_palette);
}

test "v14 snapshot round trips VFame bootleg protocol state" {
    const a = std.testing.allocator;
    var rom: [0x1000]u8 = @splat(0);
    const init_sequence = [16]u8{ 0xb4, 0x00, 0x9f, 0xe5, 0x99, 0x10, 0xa0, 0xe3, 0x00, 0x10, 0xc0, 0xe5, 0xac, 0x00, 0x9f, 0xe5 };
    @memcpy(rom[0x57..0x67], &init_sequence);
    const core = try a.create(Core);
    defer a.destroy(core);
    core.* = try Core.init(.gba, &rom);
    const vf = &core.gba.bus.vfame.?;
    vf.sram_mode = 0x83;
    vf.rom_mode = 7;
    vf.accepting = true;
    vf.write_sequence = .{ 0x99, 3, 0x62, 2, 0x56 };
    const bytes = try encode(a, core);
    defer a.free(bytes);
    core.* = try Core.init(.gba, &rom);
    try decode(a, core, bytes);
    const restored = core.gba.bus.vfame.?;
    try std.testing.expectEqual(@as(i16, 0x83), restored.sram_mode);
    try std.testing.expectEqual(@as(i16, 7), restored.rom_mode);
    try std.testing.expect(restored.accepting);
    try std.testing.expectEqualSlices(u8, &.{ 0x99, 3, 0x62, 2, 0x56 }, &restored.write_sequence);
}

test "v17 snapshot round trips Battle Chip Gate SIO state" {
    const a = std.testing.allocator;
    const rom = [_]u8{ 0, 0, 0, 0 };
    const core = try a.create(Core);
    defer a.destroy(core);
    core.* = try Core.init(.gba, &rom);
    try core.attachBattleChipGate(.progress);
    const sio = &core.gba.bus.sio;
    if (sio.battlechip) |*chip| {
        chip.state = 3;
        chip.data[0] = 0x1234;
        chip.chip_id = 0xabcd;
    }
    sio.control = 0x88;
    sio.remaining = 10998;
    const bytes = try encode(a, core);
    defer a.free(bytes);
    core.* = try Core.init(.gba, &rom);
    try decode(a, core, bytes);
    const restored = &core.gba.bus.sio;
    try std.testing.expectEqual(@as(u8, 0x88), restored.control);
    try std.testing.expectEqual(@as(u16, 10998), restored.remaining);
    try std.testing.expect(restored.battlechip != null);
    try std.testing.expectEqual(@import("gba/battlechip.zig").BattleChip.Flavor.progress, restored.battlechip.?.flavor);
    try std.testing.expectEqual(@as(i8, 3), restored.battlechip.?.state);
    try std.testing.expectEqual(@as(u16, 0x1234), restored.battlechip.?.data[0]);
    try std.testing.expectEqual(@as(u16, 0xabcd), restored.battlechip.?.chip_id);
}

test "v20 snapshot round trips Game Boy Player state" {
    const a = std.testing.allocator;
    const rom = [_]u8{ 0, 0, 0, 0 };
    const core = try a.create(Core);
    defer a.destroy(core);
    core.* = try Core.init(.gba, &rom);
    try core.attachGameBoyPlayer();
    if (core.gba.bus.sio.gbp) |*gbp| {
        gbp.tx_position = 9;
        gbp.rumble = true;
    }
    const bytes = try encode(a, core);
    defer a.free(bytes);
    core.* = try Core.init(.gba, &rom);
    try decode(a, core, bytes);
    const gbp = core.gba.bus.sio.gbp orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u8, 9), gbp.tx_position);
    try std.testing.expect(gbp.rumble);
    try std.testing.expect(core.rumble());
}

test "v20 snapshot round trips host audio sample rate" {
    const a = std.testing.allocator;
    var rom: [0x150]u8 = @splat(0);
    var core = try Core.init(.gb, &rom);
    try core.setAudioSampleRate(24000);
    const bytes = try encode(a, &core);
    defer a.free(bytes);
    var restored = try Core.init(.gb, &rom);
    try decode(a, &restored, bytes);
    try std.testing.expectEqual(@as(u32, 24000), restored.audioSampleRate());
}

noinline fn initGbaTestCore(core: *Core, rom: []const u8) !void {
    try core.initInto(.gba, rom, null);
}

test "v20 snapshot round trips pending auto save kind" {
    const Save = @import("gba/save.zig");
    const a = std.testing.allocator;
    var rom: [0x200]u8 = @splat(0);
    const core = try a.create(Core);
    defer a.destroy(core);
    try initGbaTestCore(core, &rom);
    try std.testing.expectEqual(Save.Kind.auto, core.gba.bus.save.kind);
    try std.testing.expect(!core.gba.bus.vba_bug_compat);
    const pending = try encode(a, core);
    defer a.free(pending);
    core.gba.bus.save.write(0x0e000000, 0x12);
    try std.testing.expectEqual(Save.Kind.sram, core.gba.bus.save.kind);
    const promoted = try encode(a, core);
    defer a.free(promoted);
    try initGbaTestCore(core, &rom);
    try decode(a, core, pending);
    try std.testing.expectEqual(Save.Kind.auto, core.gba.bus.save.kind);
    try std.testing.expect(!core.gba.bus.vba_bug_compat);
    try decode(a, core, promoted);
    try std.testing.expectEqual(Save.Kind.sram, core.gba.bus.save.kind);
}

test "v20 snapshot round trips vbaBugCompat" {
    const Save = @import("gba/save.zig");
    const a = std.testing.allocator;
    var rom: [0x200]u8 = @splat(0);
    @memcpy(rom[0x108..0x11c], "pokemon red version\x00");
    const core = try a.create(Core);
    defer a.destroy(core);
    try initGbaTestCore(core, &rom);
    try std.testing.expect(core.gba.bus.vba_bug_compat);
    const hack = try encode(a, core);
    defer a.free(hack);
    core.gba.bus.vba_bug_compat = false;
    try decode(a, core, hack);
    try std.testing.expect(core.gba.bus.vba_bug_compat);
    try std.testing.expectEqual(Save.Kind.flash128, core.gba.bus.save.kind);
}
