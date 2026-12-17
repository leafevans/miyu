// SPDX-License-Identifier: MPL-2.0
//! Versioned C ABI, phase 1: opaque handle lifecycle, ROM/model/mapper load,
//! frame stepping, frame pixels, keys and PCM audio. Keep numeric constants and
//! signatures in sync with include/miyu.h; bump the ABI version on incompatible
//! changes. Handles are single-threaded (one caller at a time), own the loaded
//! ROM copy and expose borrowed frame pixels valid until the next core mutation.
const std = @import("std");
const Core = @import("core.zig").Core;
const Model = @import("core.zig").Model;
const MapperKind = @import("cartridge/unlicensed.zig").Kind;
const version = @import("version.zig").string;

const allocator = std.heap.page_allocator;

/// Must match `MIYU_ABI_VERSION` in `include/miyu.h`.
pub const abi_version: u32 = 1;

const STATUS_OK: c_int = 0;
const STATUS_INVALID_ARGUMENT: c_int = 1;
const STATUS_OUT_OF_MEMORY: c_int = 2;
const STATUS_INVALID_MODEL: c_int = 3;
const STATUS_INVALID_MAPPER: c_int = 4;
const STATUS_INVALID_ROM: c_int = 5;
const STATUS_NOT_LOADED: c_int = 6;
const STATUS_BUFFER_TOO_SMALL: c_int = 7;
const STATUS_INVALID_SAMPLE_RATE: c_int = 8;
const STATUS_EMULATION: c_int = 9;

const Handle = struct {
    core: ?*Core = null,
    rom: ?[]u8 = null,
    last_error: [192]u8 = @splat(0),
    last_error_len: usize = 0,

    fn clearError(self: *Handle) void {
        self.last_error_len = 0;
        self.last_error[0] = 0;
    }

    fn setError(self: *Handle, status: c_int, message: []const u8) c_int {
        const n = @min(message.len, self.last_error.len - 1);
        @memcpy(self.last_error[0..n], message[0..n]);
        self.last_error[n] = 0;
        self.last_error_len = n;
        return status;
    }

    fn fail(self: *Handle, status: c_int, comptime format: []const u8, args: anytype) c_int {
        var buffer: [192]u8 = undefined;
        const message = std.fmt.bufPrint(&buffer, format, args) catch "<error message truncated>";
        return self.setError(status, message);
    }

    fn requireCore(self: *Handle) ?*Core {
        return self.core;
    }
};

fn mapModel(value: c_int) ?Model {
    return switch (value) {
        0 => .auto,
        1 => .gb,
        2 => .gbc,
        3 => .gbc_auto,
        4 => .sgb,
        5 => .sgb2,
        6 => .gba,
        7 => .mgb,
        8 => .agb,
        9 => .scgb,
        10 => .dmg0,
        11 => .cgb0,
        12 => .cgbe,
        else => null,
    };
}

fn mapMapper(value: c_int) ?MapperKind {
    return switch (value) {
        1 => .wisdom_tree,
        2 => .sachen_mmc1,
        3 => .sachen_mmc2,
        4 => .sintax,
        5 => .bbd,
        6 => .hitek,
        7 => .ggb81,
        8 => .li_cheng,
        9 => .pkjd,
        10 => .nt_old1,
        11 => .nt_old2,
        12 => .nt_new,
        else => null,
    };
}

fn loadStatus(err: anyerror) c_int {
    return switch (err) {
        error.OutOfMemory => STATUS_OUT_OF_MEMORY,
        error.InvalidMapper => STATUS_INVALID_MAPPER,
        else => STATUS_INVALID_ROM,
    };
}

export fn miyu_abi_version() callconv(.c) u32 {
    return abi_version;
}

export fn miyu_version_string() callconv(.c) [*:0]const u8 {
    return version;
}

export fn miyu_status_string(status: c_int) callconv(.c) [*:0]const u8 {
    return switch (status) {
        STATUS_OK => "ok",
        STATUS_INVALID_ARGUMENT => "invalid argument",
        STATUS_OUT_OF_MEMORY => "out of memory",
        STATUS_INVALID_MODEL => "invalid model",
        STATUS_INVALID_MAPPER => "invalid mapper",
        STATUS_INVALID_ROM => "invalid ROM",
        STATUS_NOT_LOADED => "no ROM loaded",
        STATUS_BUFFER_TOO_SMALL => "buffer too small",
        STATUS_INVALID_SAMPLE_RATE => "invalid sample rate",
        STATUS_EMULATION => "emulation error",
        else => "unknown status",
    };
}

export fn miyu_create() callconv(.c) ?*Handle {
    const h = allocator.create(Handle) catch return null;
    h.* = .{};
    return h;
}

export fn miyu_destroy(core: ?*Handle) callconv(.c) void {
    const h = core orelse return;
    if (h.core) |c| {
        allocator.destroy(c);
        h.core = null;
    }
    if (h.rom) |rom| {
        allocator.free(rom);
        h.rom = null;
    }
    allocator.destroy(h);
}

export fn miyu_load_rom(core: ?*Handle, rom_ptr: ?[*]const u8, rom_len: usize, model_raw: c_int, mapper_raw: c_int) callconv(.c) c_int {
    const h = core orelse return STATUS_INVALID_ARGUMENT;
    h.clearError();
    const ptr = rom_ptr orelse return h.fail(STATUS_INVALID_ARGUMENT, "ROM pointer is null", .{});
    if (rom_len == 0) return h.fail(STATUS_INVALID_ARGUMENT, "ROM is empty", .{});
    const model = mapModel(model_raw) orelse return h.fail(STATUS_INVALID_MODEL, "invalid model id {d}", .{model_raw});
    const mapper: ?MapperKind = if (mapper_raw == 0) null else mapMapper(mapper_raw) orelse return h.fail(STATUS_INVALID_MAPPER, "invalid mapper id {d}", .{mapper_raw});
    const rom = allocator.dupe(u8, ptr[0..rom_len]) catch return h.fail(STATUS_OUT_OF_MEMORY, "out of memory copying ROM", .{});
    const next = allocator.create(Core) catch {
        allocator.free(rom);
        return h.fail(STATUS_OUT_OF_MEMORY, "out of memory allocating core", .{});
    };
    next.initIntoWithMbc(model, rom, mapper, null) catch |err| {
        allocator.destroy(next);
        allocator.free(rom);
        return h.fail(loadStatus(err), "load ROM failed: {s}", .{@errorName(err)});
    };
    if (h.core) |old| allocator.destroy(old);
    if (h.rom) |old_rom| allocator.free(old_rom);
    h.core = next;
    h.rom = rom;
    return STATUS_OK;
}

export fn miyu_reset(core: ?*Handle, unix_seconds: i64) callconv(.c) c_int {
    const h = core orelse return STATUS_INVALID_ARGUMENT;
    h.clearError();
    const c = h.requireCore() orelse return h.fail(STATUS_NOT_LOADED, "no ROM loaded", .{});
    c.reset(allocator, unix_seconds) catch |err| return h.fail(STATUS_EMULATION, "reset failed: {s}", .{@errorName(err)});
    return STATUS_OK;
}

export fn miyu_run_frame(core: ?*Handle) callconv(.c) c_int {
    const h = core orelse return STATUS_INVALID_ARGUMENT;
    h.clearError();
    const c = h.requireCore() orelse return h.fail(STATUS_NOT_LOADED, "no ROM loaded", .{});
    _ = c.runFrame() catch |err| return h.fail(STATUS_EMULATION, "run frame failed: {s}", .{@errorName(err)});
    return STATUS_OK;
}

export fn miyu_frame_width(core: ?*const Handle) callconv(.c) u32 {
    const h = core orelse return 0;
    const c = h.core orelse return 0;
    return c.frame().width;
}

export fn miyu_frame_height(core: ?*const Handle) callconv(.c) u32 {
    const h = core orelse return 0;
    const c = h.core orelse return 0;
    return c.frame().height;
}

export fn miyu_frame_bgr555(core: ?*const Handle) callconv(.c) ?[*]const u16 {
    const h = core orelse return null;
    const c = h.core orelse return null;
    return c.frame().pixels.ptr;
}

export fn miyu_frame_rgb24(core: ?*Handle, out: ?[*]u8, out_len: usize) callconv(.c) c_int {
    const h = core orelse return STATUS_INVALID_ARGUMENT;
    h.clearError();
    const c = h.requireCore() orelse return h.fail(STATUS_NOT_LOADED, "no ROM loaded", .{});
    const ptr = out orelse return h.fail(STATUS_INVALID_ARGUMENT, "output buffer is null", .{});
    const frame = c.frame();
    const need = @as(usize, frame.width) * frame.height * 3;
    if (out_len < need) return h.fail(STATUS_BUFFER_TOO_SMALL, "RGB24 buffer needs {d} bytes", .{need});
    frame.rgb24(ptr[0..need]);
    return STATUS_OK;
}

export fn miyu_set_keys(core: ?*Handle, keys: u16) callconv(.c) c_int {
    const h = core orelse return STATUS_INVALID_ARGUMENT;
    h.clearError();
    const c = h.requireCore() orelse return h.fail(STATUS_NOT_LOADED, "no ROM loaded", .{});
    c.setKeys(keys);
    return STATUS_OK;
}

export fn miyu_get_keys(core: ?*const Handle) callconv(.c) u16 {
    const h = core orelse return 0;
    const c = h.core orelse return 0;
    return c.keys();
}

export fn miyu_audio_sample_rate(core: ?*const Handle) callconv(.c) u32 {
    const h = core orelse return 0;
    const c = h.core orelse return 0;
    return c.audioSampleRate();
}

export fn miyu_set_audio_sample_rate(core: ?*Handle, rate: u32) callconv(.c) c_int {
    const h = core orelse return STATUS_INVALID_ARGUMENT;
    h.clearError();
    const c = h.requireCore() orelse return h.fail(STATUS_NOT_LOADED, "no ROM loaded", .{});
    c.setAudioSampleRate(rate) catch |err| switch (err) {
        error.InvalidSampleRate => return h.fail(STATUS_INVALID_SAMPLE_RATE, "invalid sample rate {d}", .{rate}),
    };
    return STATUS_OK;
}

export fn miyu_drain_audio(core: ?*Handle, out: ?[*]i16, frames: usize) callconv(.c) usize {
    const h = core orelse return 0;
    if (frames == 0) return 0;
    const c = h.requireCore() orelse return 0;
    const ptr = out orelse {
        _ = h.setError(STATUS_INVALID_ARGUMENT, "audio buffer is null");
        return 0;
    };
    const slice: [][2]i16 = @as([*][2]i16, @ptrCast(ptr))[0..frames];
    return c.drainAudio(slice);
}

export fn miyu_last_error(core: ?*const Handle) callconv(.c) [*:0]const u8 {
    const h = core orelse return "";
    if (h.last_error_len == 0) return "";
    return @ptrCast(&h.last_error);
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

fn testRom() [0x8000]u8 {
    var rom: [0x8000]u8 = @splat(0);
    rom[0x100] = 0x18; // JR -2: stay in a loop
    rom[0x101] = 0xfe;
    return rom;
}

test "C ABI versions and enum mappings are in range" {
    try testing.expectEqual(abi_version, miyu_abi_version());
    try testing.expectEqualStrings(version, std.mem.span(miyu_version_string()));
    try testing.expectEqualStrings("ok", std.mem.span(miyu_status_string(STATUS_OK)));
    try testing.expectEqualStrings("invalid ROM", std.mem.span(miyu_status_string(STATUS_INVALID_ROM)));
    try testing.expect(std.mem.eql(u8, std.mem.span(miyu_status_string(999)), "unknown status"));
    inline for (0..13) |value| {
        try testing.expect(mapModel(@intCast(value)) != null);
    }
    try testing.expect(mapModel(-1) == null and mapModel(13) == null);
    inline for (1..13) |value| {
        try testing.expect(mapMapper(@intCast(value)) != null);
    }
    try testing.expect(mapMapper(0) == null and mapMapper(13) == null);
}

test "C ABI lifecycle, frames, input and audio" {
    const h = miyu_create() orelse return error.OutOfMemory;
    defer miyu_destroy(h);
    var rom = testRom();
    try testing.expectEqual(@as(c_int, STATUS_NOT_LOADED), miyu_run_frame(h));
    try testing.expectEqual(@as(c_int, STATUS_INVALID_ARGUMENT), miyu_load_rom(h, null, 0, 1, 0));
    try testing.expectEqual(@as(c_int, STATUS_INVALID_ARGUMENT), miyu_load_rom(h, &rom, 0, 1, 0));
    try testing.expectEqual(@as(c_int, STATUS_INVALID_MODEL), miyu_load_rom(h, &rom, rom.len, 99, 0));
    try testing.expectEqual(@as(c_int, STATUS_INVALID_MAPPER), miyu_load_rom(h, &rom, rom.len, 1, 99));
    try testing.expect(miyu_last_error(h)[0] != 0);
    try testing.expectEqual(@as(u32, 0), miyu_frame_width(h));
    try testing.expect(miyu_frame_bgr555(h) == null);
    try testing.expectEqual(@as(c_int, STATUS_OK), miyu_load_rom(h, &rom, rom.len, 1, 0));
    try testing.expectEqual(@as(usize, 0), std.mem.len(miyu_last_error(h)));
    try testing.expectEqual(@as(u32, 160), miyu_frame_width(h));
    try testing.expectEqual(@as(u32, 144), miyu_frame_height(h));
    try testing.expectEqual(@as(u32, 48000), miyu_audio_sample_rate(h));
    try testing.expectEqual(@as(c_int, STATUS_OK), miyu_run_frame(h));
    const width = miyu_frame_width(h);
    const height = miyu_frame_height(h);
    const bgr = miyu_frame_bgr555(h) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(usize, 160 * 144), width * height);
    const rgb = try testing.allocator.alloc(u8, @as(usize, width) * height * 3);
    defer testing.allocator.free(rgb);
    var small: [8]u8 = undefined;
    try testing.expectEqual(@as(c_int, STATUS_BUFFER_TOO_SMALL), miyu_frame_rgb24(h, &small, small.len));
    try testing.expectEqual(@as(c_int, STATUS_INVALID_ARGUMENT), miyu_frame_rgb24(h, null, rgb.len));
    try testing.expectEqual(@as(c_int, STATUS_OK), miyu_frame_rgb24(h, rgb.ptr, rgb.len));
    for (0..@as(usize, width) * height) |i| {
        const pixel = bgr[i];
        inline for (0..3) |channel| {
            const v: u8 = @intCast((pixel >> (channel * 5)) & 31);
            try testing.expectEqual((v << 3) | (v >> 2), rgb[i * 3 + channel]);
        }
    }
    try testing.expectEqual(@as(c_int, STATUS_OK), miyu_set_keys(h, 0x3ff));
    try testing.expectEqual(@as(u16, 0x0ff), miyu_get_keys(h)); // GB has no R/L bits
    try testing.expectEqual(@as(c_int, STATUS_OK), miyu_set_keys(h, 0));
    try testing.expectEqual(@as(u16, 0), miyu_get_keys(h));
    try testing.expectEqual(@as(c_int, STATUS_OK), miyu_set_audio_sample_rate(h, 22050));
    try testing.expectEqual(@as(u32, 22050), miyu_audio_sample_rate(h));
    try testing.expectEqual(@as(c_int, STATUS_INVALID_SAMPLE_RATE), miyu_set_audio_sample_rate(h, 100));
    try testing.expectEqual(@as(c_int, STATUS_OK), miyu_set_audio_sample_rate(h, 48000));
    var audio: [512][2]i16 = undefined;
    try testing.expectEqual(@as(c_int, STATUS_OK), miyu_run_frame(h));
    const drained = miyu_drain_audio(h, @ptrCast(&audio), audio.len);
    try testing.expect(drained <= audio.len);
    try testing.expectEqual(@as(usize, 0), miyu_drain_audio(h, @ptrCast(&audio), 0));
    try testing.expectEqual(@as(c_int, STATUS_OK), miyu_reset(h, 0));
    try testing.expectEqual(@as(c_int, STATUS_OK), miyu_run_frame(h));
    // A failed reload must leave the previously loaded machine runnable.
    try testing.expectEqual(@as(c_int, STATUS_INVALID_MODEL), miyu_load_rom(h, &rom, rom.len, 99, 0));
    try testing.expectEqual(@as(c_int, STATUS_OK), miyu_run_frame(h));
    try testing.expectEqual(@as(usize, 0), std.mem.len(miyu_last_error(h)));
    miyu_destroy(null);
}
