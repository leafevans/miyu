// SPDX-License-Identifier: MPL-2.0
//! Headless libretro core adapter over the versioned C ABI. Exports the standard
//! libretro lifecycle, AV, input, memory and serialize entry points; options are
//! published through legacy SET_VARIABLES and read with GET_VARIABLE.
const std = @import("std");
const api = @import("miyu_c_api");
const util = @import("libretro_util.zig");

const RETRO_API_VERSION: c_uint = 1;

const RETRO_ENVIRONMENT_SET_MESSAGE: c_uint = 6;
const RETRO_ENVIRONMENT_SET_PIXEL_FORMAT: c_uint = 10;
const RETRO_ENVIRONMENT_SET_INPUT_DESCRIPTORS: c_uint = 11;
const RETRO_ENVIRONMENT_GET_VARIABLE: c_uint = 15;
const RETRO_ENVIRONMENT_SET_VARIABLES: c_uint = 16;
const RETRO_ENVIRONMENT_GET_RUMBLE_INTERFACE: c_uint = 23;
const RETRO_ENVIRONMENT_SET_GEOMETRY: c_uint = 37;

const RETRO_DEVICE_JOYPAD: c_uint = 1;
const RETRO_RUMBLE_STRONG: c_int = 0;
const RETRO_RUMBLE_WEAK: c_int = 1;

const MIYU_OK: c_int = 0;
const MIYU_ERROR_BUFFER_TOO_SMALL: c_int = 7;
const MIYU_ERROR_RTC_UNAVAILABLE: c_int = 11;
const MIYU_ERROR_SAVE_OVERRIDE: c_int = 16;

const MAX_WIDTH: u32 = 256;
const MAX_HEIGHT: u32 = 224;
const MAX_PIXELS: usize = MAX_WIDTH * MAX_HEIGHT;
// Largest GBA save image: an MBC6 board can expose 1 MiB flash plus up to
// 32 KiB of cartridge RAM (0x108000), and an RTC trailer adds a few bytes.
const MAX_SAVE: usize = 0x108000 + 64;
const FRAME_RATE: f64 = 59.72750056960583;
const SAMPLE_RATE: f64 = 48000.0;

const RetroEnvironment = *const fn (cmd: c_uint, data: ?*anyopaque) callconv(.c) bool;
const RetroVideoRefresh = *const fn (data: ?*const anyopaque, width: c_uint, height: c_uint, pitch: usize) callconv(.c) void;
const RetroAudioSample = *const fn (left: i16, right: i16) callconv(.c) void;
const RetroAudioBatch = *const fn (data: [*]const i16, frames: usize) callconv(.c) usize;
const RetroInputPoll = *const fn () callconv(.c) void;
const RetroInputState = util.RetroInputState;
const RetroRumbleSet = *const fn (port: c_uint, effect: c_int, strength: u16) callconv(.c) bool;

const RetroGameInfo = extern struct {
    path: ?[*:0]const u8 = null,
    data: ?*const anyopaque = null,
    size: usize = 0,
    meta: ?[*:0]const u8 = null,
};

const RetroSystemInfo = extern struct {
    library_name: ?[*:0]const u8 = null,
    library_version: ?[*:0]const u8 = null,
    valid_extensions: ?[*:0]const u8 = null,
    need_fullpath: bool = false,
    block_extract: bool = false,
};

const RetroGameGeometry = extern struct {
    base_width: c_uint = 0,
    base_height: c_uint = 0,
    max_width: c_uint = 0,
    max_height: c_uint = 0,
    aspect_ratio: f32 = 0,
};

const RetroSystemTiming = extern struct {
    fps: f64 = 0,
    sample_rate: f64 = 0,
};

const RetroSystemAvInfo = extern struct {
    geometry: RetroGameGeometry = .{},
    timing: RetroSystemTiming = .{},
};

const RetroVariable = extern struct {
    key: ?[*:0]const u8 = null,
    value: ?[*:0]const u8 = null,
};

const RetroInputDescriptor = extern struct {
    port: c_uint = 0,
    device: c_uint = 0,
    index: c_uint = 0,
    id: c_uint = 0,
    description: ?[*:0]const u8 = null,
};

const RetroMessage = extern struct {
    msg: ?[*:0]const u8 = null,
    frames: c_uint = 0,
};

const RetroRumbleInterface = extern struct {
    set_rumble_state: ?RetroRumbleSet = null,
};

const RetroPixelFormat = enum(c_int) { xrgb8888 = 1, rgb565 = 2 };

var RETRO_VARIABLES = [_]RetroVariable{
    .{ .key = "miyu_model", .value = "auto" },
    .{ .key = "miyu_save_kind", .value = "auto" },
    .{ .key = "miyu_rtc_mode", .value = "emulated" },
    .{ .key = "miyu_rtc_utc_offset", .value = "0" },
    .{ .key = "miyu_pixel_format", .value = "xrgb8888" },
    .{ .key = "miyu_sgb_border", .value = "enabled" },
    .{},
};

var INPUT_DESCRIPTORS = [_]RetroInputDescriptor{
    .{ .port = 0, .device = RETRO_DEVICE_JOYPAD, .id = 8, .description = "A" },
    .{ .port = 0, .device = RETRO_DEVICE_JOYPAD, .id = 0, .description = "B" },
    .{ .port = 0, .device = RETRO_DEVICE_JOYPAD, .id = 2, .description = "Select" },
    .{ .port = 0, .device = RETRO_DEVICE_JOYPAD, .id = 3, .description = "Start" },
    .{ .port = 0, .device = RETRO_DEVICE_JOYPAD, .id = 4, .description = "Up" },
    .{ .port = 0, .device = RETRO_DEVICE_JOYPAD, .id = 5, .description = "Down" },
    .{ .port = 0, .device = RETRO_DEVICE_JOYPAD, .id = 6, .description = "Left" },
    .{ .port = 0, .device = RETRO_DEVICE_JOYPAD, .id = 7, .description = "Right" },
    .{ .port = 0, .device = RETRO_DEVICE_JOYPAD, .id = 10, .description = "L" },
    .{ .port = 0, .device = RETRO_DEVICE_JOYPAD, .id = 11, .description = "R" },
    .{},
};

const State = struct {
    env: ?RetroEnvironment = null,
    video_refresh: ?RetroVideoRefresh = null,
    audio_sample: ?RetroAudioSample = null,
    audio_sample_batch: ?RetroAudioBatch = null,
    input_poll: ?RetroInputPoll = null,
    input_state: ?RetroInputState = null,
    rumble: ?RetroRumbleInterface = null,
    core: ?*api.Handle = null,
    loaded: bool = false,
    pixel_format: RetroPixelFormat = .xrgb8888,
    width: u32 = 0,
    height: u32 = 0,
    save_len: usize = 0,
    rtc_len: usize = 0,
    has_rtc: bool = false,
    /// True when SAVE_RAM was read from the core after the last refresh; a
    /// failed read zeroes the buffer and must not be written back as if the
    /// frontend had edited it.
    save_ready: bool = false,
    /// True once rtc_shadow mirrors a successful refresh of rtc_buf; avoids
    /// comparing against uninitialised shadow bytes on the first refresh.
    rtc_shadow_valid: bool = false,
    /// Direct battery view when the raw battery is contiguous (all GBA save
    /// kinds and GB carts except MBC6): SAVE_RAM points into live core memory
    /// and needs no per-frame copy or write-back.
    save_ptr: ?[*]u8 = null,
    save_direct: bool = false,
    rumble_active: bool = false,
    message_buf: [256]u8 = @splat(0),
    save_buf: [MAX_SAVE]u8 = undefined,
    rtc_buf: [MAX_SAVE]u8 = undefined,
    rtc_shadow: [MAX_SAVE]u8 = undefined,
    xrgb_buf: [MAX_PIXELS]u32 = undefined,
    rgb565_buf: [MAX_PIXELS]u16 = undefined,
    audio_buf: [2048][2]i16 = undefined,
};

var g: State = .{};

extern fn time(timer: ?*anyopaque) i64;

fn nowSeconds() i64 {
    return time(null);
}

fn hostClockNow(_: ?*anyopaque) callconv(.c) i64 {
    return nowSeconds();
}

fn setMessage(text: []const u8, frames: c_uint) void {
    const env = g.env orelse return;
    const n = @min(text.len, g.message_buf.len - 1);
    @memcpy(g.message_buf[0..n], text[0..n]);
    g.message_buf[n] = 0;
    const msg: [*:0]const u8 = @ptrCast(&g.message_buf);
    var message = RetroMessage{ .msg = msg, .frames = frames };
    _ = env(RETRO_ENVIRONMENT_SET_MESSAGE, @ptrCast(&message));
}

fn setErrorFromCore(core: *api.Handle) void {
    setMessage(std.mem.span(api.miyu_last_error(core)), 180);
}

fn getOption(key: [*:0]const u8, fallback: []const u8, buffer: []u8) []const u8 {
    const env = g.env orelse return fallback;
    var variable = RetroVariable{ .key = key, .value = null };
    if (!env(RETRO_ENVIRONMENT_GET_VARIABLE, @ptrCast(&variable))) return fallback;
    const value_ptr = variable.value orelse return fallback;
    const value = std.mem.span(value_ptr);
    if (value.len == 0) return fallback;
    const n = @min(value.len, buffer.len);
    @memcpy(buffer[0..n], value[0..n]);
    return buffer[0..n];
}

const GBA_LOGO = [_]u8{ 0x24, 0xff, 0xae, 0x51, 0x69, 0x9a, 0xa2, 0x21, 0x3d, 0x84, 0x82, 0x0a, 0x84, 0xe5, 0x0a };

fn looksLikeGba(rom: []const u8) bool {
    return rom.len >= 4 + GBA_LOGO.len and std.mem.eql(u8, rom[4 .. 4 + GBA_LOGO.len], &GBA_LOGO);
}

fn hasExtension(path: []const u8, extension: []const u8) bool {
    if (path.len < extension.len) return false;
    return std.ascii.eqlIgnoreCase(path[path.len - extension.len ..], extension);
}

fn parseModelOption(value: []const u8) ?c_int {
    if (std.mem.eql(u8, value, "auto")) return 0;
    if (std.mem.eql(u8, value, "gb")) return 1;
    if (std.mem.eql(u8, value, "gbc")) return 2;
    if (std.mem.eql(u8, value, "sgb")) return 4;
    if (std.mem.eql(u8, value, "sgb2")) return 5;
    if (std.mem.eql(u8, value, "gba")) return 6;
    return null;
}

fn parseSaveKindOption(value: []const u8) ?c_int {
    if (std.mem.eql(u8, value, "auto")) return 0;
    if (std.mem.eql(u8, value, "none")) return 1;
    if (std.mem.eql(u8, value, "sram")) return 2;
    if (std.mem.eql(u8, value, "sram64")) return 3;
    if (std.mem.eql(u8, value, "flash64")) return 4;
    if (std.mem.eql(u8, value, "flash128")) return 5;
    if (std.mem.eql(u8, value, "eeprom512")) return 6;
    if (std.mem.eql(u8, value, "eeprom8k")) return 7;
    return null;
}

fn parsePixelFormatOption(value: []const u8) ?RetroPixelFormat {
    if (std.mem.eql(u8, value, "xrgb8888")) return .xrgb8888;
    if (std.mem.eql(u8, value, "rgb565")) return .rgb565;
    return null;
}

fn publishVariables() void {
    const env = g.env orelse return;
    _ = env(RETRO_ENVIRONMENT_SET_VARIABLES, @ptrCast(&RETRO_VARIABLES));
}

fn publishInputDescriptors() void {
    const env = g.env orelse return;
    _ = env(RETRO_ENVIRONMENT_SET_INPUT_DESCRIPTORS, @ptrCast(&INPUT_DESCRIPTORS));
}

fn makeGeometry() RetroGameGeometry {
    const w: c_uint = if (g.width == 0) 160 else g.width;
    const h: c_uint = if (g.height == 0) 144 else g.height;
    const aspect: f32 = @floatCast(@as(f64, @floatFromInt(w)) / @as(f64, @floatFromInt(h)));
    return .{ .base_width = w, .base_height = h, .max_width = MAX_WIDTH, .max_height = MAX_HEIGHT, .aspect_ratio = aspect };
}

fn applyPixelFormat(pixel_format: RetroPixelFormat) bool {
    const env = g.env orelse return false;
    var requested: c_int = @backingInt(pixel_format);
    if (env(RETRO_ENVIRONMENT_SET_PIXEL_FORMAT, @ptrCast(&requested))) {
        g.pixel_format = pixel_format;
        return true;
    }
    if (pixel_format == .rgb565) {
        var fallback: c_int = @backingInt(RetroPixelFormat.xrgb8888);
        if (env(RETRO_ENVIRONMENT_SET_PIXEL_FORMAT, @ptrCast(&fallback))) {
            g.pixel_format = .xrgb8888;
            setMessage("Miyu: RGB565 rejected by frontend, using XRGB8888", 180);
            return true;
        }
    }
    return false;
}

fn refreshBuffers(core: *api.Handle) void {
    const battery = api.miyu_battery_size(core);
    const total = api.miyu_save_size(core);
    g.save_len = if (battery <= MAX_SAVE) battery else 0;
    g.rtc_len = if (total <= MAX_SAVE) total else 0;
    g.has_rtc = g.rtc_len > g.save_len;
    if (g.save_len > 0) {
        if (api.miyu_battery_ptr(core)) |ptr| {
            g.save_ptr = ptr;
            g.save_direct = true;
            g.save_ready = true;
        } else {
            g.save_ptr = null;
            g.save_direct = false;
            g.save_ready = api.miyu_read_battery(core, g.save_buf[0..].ptr, g.save_len) == MIYU_OK;
            if (!g.save_ready) @memset(g.save_buf[0..g.save_len], 0);
        }
    } else {
        g.save_ptr = null;
        g.save_direct = false;
        g.save_ready = false;
    }
    if (g.has_rtc) {
        if (api.miyu_write_save(core, g.rtc_buf[0..].ptr, g.rtc_len, nowSeconds()) == MIYU_OK) {
            // The RTC image only changes when the RTC ticks or the game saves;
            // skip the full shadow copy on frames where it is unchanged.
            if (!g.rtc_shadow_valid or
                !std.mem.eql(u8, g.rtc_buf[0..g.rtc_len], g.rtc_shadow[0..g.rtc_len]))
            {
                @memcpy(g.rtc_shadow[0..g.rtc_len], g.rtc_buf[0..g.rtc_len]);
                g.rtc_shadow_valid = true;
            }
        } else {
            g.has_rtc = false;
            g.rtc_len = 0;
            g.rtc_shadow_valid = false;
        }
    } else {
        g.rtc_shadow_valid = false;
    }
}

/// Applies frontend writes to SAVE_RAM/RTC buffers before a state-changing call.
/// RTC memory is the full MIYU save image (battery + trailer); SAVE_RAM is raw
/// battery. When both changed, the RTC image wins for the battery bytes.
/// Carts whose raw battery is contiguous (all GBA save kinds and GB carts except
/// MBC6) expose the live pointer directly, so SAVE_RAM writes are already in core
/// memory. Only the non-direct GB MBC6 copy path commits its shadow buffer with
/// `miyu_write_battery` and re-reads it after an RTC image load.
fn syncBeforeRun(core: *api.Handle) void {
    if (g.has_rtc and g.rtc_len > 0 and g.rtc_shadow_valid and
        !std.mem.eql(u8, g.rtc_buf[0..g.rtc_len], g.rtc_shadow[0..g.rtc_len]))
    {
        if (api.miyu_load_save(core, g.rtc_buf[0..].ptr, g.rtc_len, nowSeconds()) == MIYU_OK) {
            if (!g.save_direct and g.save_len > 0) {
                g.save_ready = api.miyu_read_battery(core, g.save_buf[0..].ptr, g.save_len) == MIYU_OK;
                if (!g.save_ready) @memset(g.save_buf[0..g.save_len], 0);
            }
            @memcpy(g.rtc_shadow[0..g.rtc_len], g.rtc_buf[0..g.rtc_len]);
        }
    } else if (!g.save_direct and g.save_len > 0 and g.save_ready) {
        _ = api.miyu_write_battery(core, g.save_buf[0..].ptr, g.save_len);
    }
}

fn updateGeometry(core: *api.Handle, notify: bool) void {
    const width = api.miyu_frame_width(core);
    const height = api.miyu_frame_height(core);
    if (width == g.width and height == g.height) return;
    g.width = width;
    g.height = height;
    if (!notify) return;
    const env = g.env orelse return;
    var geometry = makeGeometry();
    _ = env(RETRO_ENVIRONMENT_SET_GEOMETRY, @ptrCast(&geometry));
}

fn unloadGame() void {
    if (g.core) |core| {
        // No sync is needed here: pending memory-view edits only live in this
        // frontend's buffers, and destroying the core discards them anyway. A
        // frontend must persist what it needs from retro_get_memory_data before
        // unloading; writes are applied to the core before run/reset/serialize.
        if (g.rumble_active) {
            if (g.rumble) |iface| {
                if (iface.set_rumble_state) |set| {
                    _ = set(0, RETRO_RUMBLE_STRONG, 0);
                    _ = set(0, RETRO_RUMBLE_WEAK, 0);
                }
            }
        }
        api.miyu_destroy(core);
        g.core = null;
    }
    g.loaded = false;
    g.save_len = 0;
    g.rtc_len = 0;
    g.has_rtc = false;
    g.save_ready = false;
    g.rtc_shadow_valid = false;
    g.save_ptr = null;
    g.save_direct = false;
    g.width = 0;
    g.height = 0;
    g.rumble_active = false;
    g.rumble = null;
}

fn presentVideo(core: *api.Handle) void {
    const refresh = g.video_refresh orelse return;
    const pixels_ptr = api.miyu_frame_bgr555(core) orelse return;
    const width = api.miyu_frame_width(core);
    const height = api.miyu_frame_height(core);
    if (width == 0 or height == 0 or width > MAX_WIDTH or height > MAX_HEIGHT) return;
    const count: usize = @as(usize, width) * @as(usize, height);
    const pixels = pixels_ptr[0..count];
    if (g.pixel_format == .rgb565) {
        util.convertBgr555ToRgb565(pixels, g.rgb565_buf[0..count]);
        refresh(@ptrCast(&g.rgb565_buf), width, height, @as(usize, width) * 2);
    } else {
        util.convertBgr555ToXrgb(pixels, g.xrgb_buf[0..count]);
        refresh(@ptrCast(&g.xrgb_buf), width, height, @as(usize, width) * 4);
    }
}

fn drainAudio(core: *api.Handle) void {
    while (true) {
        const n = api.miyu_drain_audio(core, @ptrCast(&g.audio_buf), g.audio_buf.len);
        if (n == 0) break;
        if (g.audio_sample_batch) |batch| {
            _ = batch(@ptrCast(&g.audio_buf), n);
        } else if (g.audio_sample) |sample| {
            for (g.audio_buf[0..n]) |frame| sample(frame[0], frame[1]);
        }
    }
}

fn updateRumble(core: *api.Handle) void {
    const active = api.miyu_rumble(core) != 0;
    if (active == g.rumble_active) return;
    g.rumble_active = active;
    const iface = g.rumble orelse return;
    const set = iface.set_rumble_state orelse return;
    _ = set(0, RETRO_RUMBLE_STRONG, if (active) 0xffff else 0);
    _ = set(0, RETRO_RUMBLE_WEAK, 0);
}

export fn retro_api_version() callconv(.c) c_uint {
    return RETRO_API_VERSION;
}

export fn retro_set_environment(env: ?RetroEnvironment) callconv(.c) void {
    g.env = env;
}

export fn retro_set_video_refresh(cb: ?RetroVideoRefresh) callconv(.c) void {
    g.video_refresh = cb;
}

export fn retro_set_audio_sample(cb: ?RetroAudioSample) callconv(.c) void {
    g.audio_sample = cb;
}

export fn retro_set_audio_sample_batch(cb: ?RetroAudioBatch) callconv(.c) void {
    g.audio_sample_batch = cb;
}

export fn retro_set_input_poll(cb: ?RetroInputPoll) callconv(.c) void {
    g.input_poll = cb;
}

export fn retro_set_input_state(cb: ?RetroInputState) callconv(.c) void {
    g.input_state = cb;
}

export fn retro_init() callconv(.c) void {
    publishVariables();
}

export fn retro_deinit() callconv(.c) void {
    unloadGame();
}

export fn retro_get_system_info(info: ?*RetroSystemInfo) callconv(.c) void {
    const out = info orelse return;
    out.* = .{
        .library_name = "Miyu",
        .library_version = api.miyu_version_string(),
        .valid_extensions = "gb|gbc|gba",
        .need_fullpath = false,
        .block_extract = false,
    };
}

export fn retro_get_system_av_info(info: ?*RetroSystemAvInfo) callconv(.c) void {
    const out = info orelse return;
    out.* = .{
        .geometry = makeGeometry(),
        .timing = .{ .fps = FRAME_RATE, .sample_rate = SAMPLE_RATE },
    };
}

export fn retro_set_controller_port_device(port: c_uint, device: c_uint) callconv(.c) void {
    _ = port;
    _ = device;
}

export fn retro_reset() callconv(.c) void {
    const core = g.core orelse return;
    syncBeforeRun(core);
    if (api.miyu_reset(core, nowSeconds()) != MIYU_OK) {
        setErrorFromCore(core);
        return;
    }
    refreshBuffers(core);
    updateGeometry(core, true);
}

export fn retro_run() callconv(.c) void {
    const core = g.core orelse return;
    syncBeforeRun(core);
    if (g.input_poll) |poll| poll();
    var mask: u16 = 0;
    if (g.input_state) |input| mask = util.readKeyMask(input);
    _ = api.miyu_set_keys(core, mask);
    if (api.miyu_run_frame(core) != MIYU_OK) {
        setErrorFromCore(core);
        return;
    }
    refreshBuffers(core);
    updateGeometry(core, true);
    updateRumble(core);
    presentVideo(core);
    drainAudio(core);
}

export fn retro_serialize_size() callconv(.c) usize {
    const core = g.core orelse return 0;
    var needed: usize = 0;
    if (api.miyu_save_state(core, null, 0, &needed) != MIYU_ERROR_BUFFER_TOO_SMALL) return 0;
    return needed;
}

export fn retro_serialize(data: ?*anyopaque, size: usize) callconv(.c) bool {
    const core = g.core orelse return false;
    const ptr = data orelse return false;
    if (size == 0) return false;
    syncBeforeRun(core);
    // One C ABI call writes the snapshot straight into the frontend's buffer;
    // the size query it used to do first encoded and hashed the state twice.
    var written: usize = 0;
    const out: [*]u8 = @ptrCast(ptr);
    const status = api.miyu_save_state(core, out, size, &written);
    if (status == MIYU_ERROR_BUFFER_TOO_SMALL) {
        return false;
    }
    if (status != MIYU_OK) return false;
    return true;
}

export fn retro_unserialize(data: ?*const anyopaque, size: usize) callconv(.c) bool {
    const core = g.core orelse return false;
    const ptr = data orelse return false;
    if (size == 0) return false;
    const bytes: [*]const u8 = @ptrCast(ptr);
    if (api.miyu_load_state(core, bytes, size) != MIYU_OK) {
        setErrorFromCore(core);
        return false;
    }
    refreshBuffers(core);
    updateGeometry(core, true);
    return true;
}

export fn retro_cheat_reset() callconv(.c) void {}

export fn retro_cheat_set(index: c_uint, enabled: bool, code: ?[*:0]const u8) callconv(.c) void {
    _ = index;
    _ = enabled;
    _ = code;
}

export fn retro_load_game(game: ?*const RetroGameInfo) callconv(.c) bool {
    unloadGame();
    const info = game orelse {
        setMessage("Miyu: missing game info", 180);
        return false;
    };
    const data = info.data orelse {
        setMessage("Miyu: ROM data is required (need_fullpath is false)", 180);
        return false;
    };
    if (info.size == 0) {
        setMessage("Miyu: empty ROM", 180);
        return false;
    }
    const rom_ptr: [*]const u8 = @ptrCast(data);
    var opt_buf: [64]u8 = undefined;
    var model_id = parseModelOption(getOption("miyu_model", "auto", &opt_buf)) orelse {
        setMessage("Miyu: invalid miyu_model option", 180);
        return false;
    };
    // Core autoModelForRom covers the GB family only. The GBA logo in the
    // header is definitive even when a real frontend supplies a non-null path
    // (zip/temp/.bin content, unusual extensions); the `.gba` path suffix is
    // only a fallback when the header is not recognisable.
    if (model_id == 0) {
        const gba_path = if (info.path) |path|
            hasExtension(std.mem.span(path), ".gba")
        else
            false;
        if (gba_path or looksLikeGba(rom_ptr[0..info.size])) model_id = 6;
    }
    const save_kind = parseSaveKindOption(getOption("miyu_save_kind", "auto", &opt_buf)) orelse {
        setMessage("Miyu: invalid miyu_save_kind option", 180);
        return false;
    };
    const rtc_host = std.mem.eql(u8, getOption("miyu_rtc_mode", "emulated", &opt_buf), "host");
    const rtc_offset_text = getOption("miyu_rtc_utc_offset", "0", &opt_buf);
    const rtc_offset: i32 = std.fmt.parseInt(i32, rtc_offset_text, 10) catch 0;
    const pixel_format = parsePixelFormatOption(getOption("miyu_pixel_format", "xrgb8888", &opt_buf)) orelse {
        setMessage("Miyu: invalid miyu_pixel_format option", 180);
        return false;
    };
    const sgb_border = !std.mem.eql(u8, getOption("miyu_sgb_border", "enabled", &opt_buf), "disabled");

    const core = api.miyu_create() orelse {
        setMessage("Miyu: out of memory", 180);
        return false;
    };
    g.core = core;
    if (api.miyu_load_rom(core, rom_ptr, info.size, model_id, 0) != MIYU_OK) {
        setErrorFromCore(core);
        unloadGame();
        return false;
    }
    if (save_kind != 0) {
        const status = api.miyu_set_save_kind(core, save_kind);
        if (status != MIYU_OK and status != MIYU_ERROR_SAVE_OVERRIDE) {
            setErrorFromCore(core);
            unloadGame();
            return false;
        }
    }
    _ = api.miyu_set_sgb_border(core, if (sgb_border) 1 else 0);
    if (!applyPixelFormat(pixel_format)) {
        setMessage("Miyu: frontend rejected the pixel format", 180);
        unloadGame();
        return false;
    }
    if (rtc_host) {
        const status = api.miyu_set_rtc_host_clock(core, hostClockNow, null);
        if (status != MIYU_OK and status != MIYU_ERROR_RTC_UNAVAILABLE) {
            setErrorFromCore(core);
            unloadGame();
            return false;
        }
    }
    if (rtc_offset != 0) {
        _ = api.miyu_set_rtc_utc_offset_minutes(core, rtc_offset);
    }
    if (api.miyu_set_audio_sample_rate(core, 48000) != MIYU_OK) {
        setErrorFromCore(core);
        unloadGame();
        return false;
    }
    publishInputDescriptors();
    g.rumble = null;
    if (g.env) |env| {
        var iface = RetroRumbleInterface{};
        if (env(RETRO_ENVIRONMENT_GET_RUMBLE_INTERFACE, @ptrCast(&iface))) g.rumble = iface;
    }
    g.width = api.miyu_frame_width(core);
    g.height = api.miyu_frame_height(core);
    g.loaded = true;
    refreshBuffers(core);
    g.rumble_active = false;
    return true;
}

export fn retro_load_game_special(game_type: c_uint, info: ?[*]const RetroGameInfo, num_info: usize) callconv(.c) bool {
    _ = game_type;
    _ = info;
    _ = num_info;
    return false;
}

export fn retro_unload_game() callconv(.c) void {
    unloadGame();
}

export fn retro_get_region() callconv(.c) c_uint {
    return 0;
}

export fn retro_get_memory_data(id: c_uint) callconv(.c) ?*anyopaque {
    switch (id) {
        0 => {
            if (g.loaded and g.save_len > 0) {
                if (g.save_direct) return @ptrCast(g.save_ptr);
                return @ptrCast(&g.save_buf);
            }
        },
        1 => {
            if (g.loaded and g.has_rtc and g.rtc_len > 0) return @ptrCast(&g.rtc_buf);
        },
        else => {},
    }
    return null;
}

export fn retro_get_memory_size(id: c_uint) callconv(.c) usize {
    return switch (id) {
        0 => if (g.loaded) g.save_len else 0,
        1 => if (g.loaded and g.has_rtc) g.rtc_len else 0,
        else => 0,
    };
}
