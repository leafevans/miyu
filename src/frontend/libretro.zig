// SPDX-License-Identifier: MPL-2.0
//! Headless libretro core adapter over the versioned C ABI. Exports the standard
//! libretro lifecycle, AV, input, memory and serialize entry points. Core
//! options are published through core options v2 when the frontend supports it
//! and always through the legacy SET_VARIABLES flat table; restart-only options
//! are read at load time and a hot-switchable subset is re-read on
//! GET_VARIABLE_UPDATE.
const std = @import("std");
const api = @import("miyu_c_api");
const util = @import("libretro_util.zig");

const RETRO_API_VERSION: c_uint = 1;

const RETRO_ENVIRONMENT_SET_MESSAGE: c_uint = 6;
const RETRO_ENVIRONMENT_GET_SYSTEM_DIRECTORY: c_uint = 9;
const RETRO_ENVIRONMENT_SET_PIXEL_FORMAT: c_uint = 10;
const RETRO_ENVIRONMENT_SET_INPUT_DESCRIPTORS: c_uint = 11;
const RETRO_ENVIRONMENT_GET_VARIABLE: c_uint = 15;
const RETRO_ENVIRONMENT_SET_VARIABLES: c_uint = 16;
const RETRO_ENVIRONMENT_GET_VARIABLE_UPDATE: c_uint = 17;
const RETRO_ENVIRONMENT_GET_RUMBLE_INTERFACE: c_uint = 23;
const RETRO_ENVIRONMENT_GET_SENSOR_INTERFACE: c_uint = 25 | 0x10000;
const RETRO_ENVIRONMENT_SET_MEMORY_MAPS: c_uint = 36 | 0x10000;
const RETRO_ENVIRONMENT_SET_GEOMETRY: c_uint = 37;
const RETRO_ENVIRONMENT_SET_SUPPORT_ACHIEVEMENTS: c_uint = 42 | 0x10000;
const RETRO_ENVIRONMENT_GET_INPUT_BITMASKS: c_uint = 51 | 0x10000;
const RETRO_ENVIRONMENT_GET_CORE_OPTIONS_VERSION: c_uint = 52;
const RETRO_ENVIRONMENT_SET_CORE_OPTIONS_V2: c_uint = 67;

const RETRO_DEVICE_JOYPAD: c_uint = 1;
const RETRO_JOYPAD_R3: c_uint = 15;
const RETRO_JOYPAD_L3: c_uint = 14;
const RETRO_RUMBLE_STRONG: c_int = 0;
const RETRO_RUMBLE_WEAK: c_int = 1;

const RETRO_SENSOR_ACCELEROMETER_ENABLE: c_int = 0;
const RETRO_SENSOR_ACCELEROMETER_DISABLE: c_int = 1;
const RETRO_SENSOR_GYROSCOPE_ENABLE: c_int = 2;
const RETRO_SENSOR_GYROSCOPE_DISABLE: c_int = 3;
const RETRO_SENSOR_ILLUMINANCE_ENABLE: c_int = 4;
const RETRO_SENSOR_ILLUMINANCE_DISABLE: c_int = 5;
const RETRO_SENSOR_ACCELEROMETER_X: c_uint = 0;
const RETRO_SENSOR_ACCELEROMETER_Y: c_uint = 1;
const RETRO_SENSOR_GYROSCOPE_Z: c_uint = 5;
const RETRO_SENSOR_ILLUMINANCE: c_uint = 6;
const SENSOR_EVENT_RATE: c_uint = 60;

const RETRO_MEMDESC_CONST: u64 = 1 << 0;
const RETRO_MEMDESC_SYSTEM_RAM: u64 = 1 << 2;
const RETRO_MEMDESC_SAVE_RAM: u64 = 1 << 3;
const RETRO_MEMDESC_VIDEO_RAM: u64 = 1 << 4;

const MIYU_MEMORY_CONST: u32 = 1 << 0;
const MIYU_MEMORY_SYSTEM_RAM: u32 = 1 << 1;
const MIYU_MEMORY_VIDEO_RAM: u32 = 1 << 2;
const MIYU_MEMORY_SAVE_RAM: u32 = 1 << 3;

const MIYU_OK: c_int = 0;
const MIYU_ERROR_BUFFER_TOO_SMALL: c_int = 7;
const MIYU_ERROR_RTC_UNAVAILABLE: c_int = 11;
const MIYU_ERROR_SAVE_OVERRIDE: c_int = 16;
const MIYU_ERROR_BOOT_TIMEOUT: c_int = 28;

const MAX_WIDTH: u32 = 256;
const MAX_HEIGHT: u32 = 224;
const MAX_PIXELS: usize = MAX_WIDTH * MAX_HEIGHT;
// Largest GBA save image: an MBC6 board can expose 1 MiB flash plus up to
// 32 KiB of cartridge RAM (0x108000), and an RTC trailer adds a few bytes.
const MAX_SAVE: usize = 0x108000 + 64;
const FRAME_RATE: f64 = 59.72750056960583;
const SAMPLE_RATE: f64 = 48000.0;
const MAX_MEMORY_DESCRIPTORS: usize = 16;
const BIOS_MAX: usize = 16384;

const RetroEnvironment = *const fn (cmd: c_uint, data: ?*anyopaque) callconv(.c) bool;
const RetroVideoRefresh = *const fn (data: ?*const anyopaque, width: c_uint, height: c_uint, pitch: usize) callconv(.c) void;
const RetroAudioSample = *const fn (left: i16, right: i16) callconv(.c) void;
const RetroAudioBatch = *const fn (data: [*]const i16, frames: usize) callconv(.c) usize;
const RetroInputPoll = *const fn () callconv(.c) void;
const RetroInputState = util.RetroInputState;
const RetroRumbleSet = *const fn (port: c_uint, effect: c_int, strength: u16) callconv(.c) bool;
const RetroSensorSetState = *const fn (port: c_uint, action: c_int, rate: c_uint) callconv(.c) bool;
const RetroSensorGetInput = *const fn (port: c_uint, id: c_uint) callconv(.c) f32;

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

const RetroSensorInterface = extern struct {
    set_sensor_state: ?RetroSensorSetState = null,
    get_sensor_input: ?RetroSensorGetInput = null,
};

const RetroMemoryDescriptor = extern struct {
    flags: u64 = 0,
    ptr: ?*anyopaque = null,
    offset: usize = 0,
    start: usize = 0,
    select: usize = 0,
    disconnect: usize = 0,
    len: usize = 0,
    address_space: ?[*:0]const u8 = null,
};

const RetroMemoryMap = extern struct {
    descriptors: ?[*]const RetroMemoryDescriptor = null,
    num_descriptors: c_uint = 0,
};

const RetroCoreOptionValue = extern struct {
    value: ?[*:0]const u8 = null,
    label: ?[*:0]const u8 = null,
};

const RETRO_NUM_CORE_OPTION_VALUES_MAX: usize = 128;

const RetroCoreOptionV2Category = extern struct {
    key: ?[*:0]const u8 = null,
    desc: ?[*:0]const u8 = null,
    info: ?[*:0]const u8 = null,
};

const RetroCoreOptionV2Definition = extern struct {
    key: ?[*:0]const u8 = null,
    desc: ?[*:0]const u8 = null,
    desc_categorized: ?[*:0]const u8 = null,
    info: ?[*:0]const u8 = null,
    info_categorized: ?[*:0]const u8 = null,
    category_key: ?[*:0]const u8 = null,
    values: [RETRO_NUM_CORE_OPTION_VALUES_MAX]RetroCoreOptionValue = @splat(.{}),
    default_value: ?[*:0]const u8 = null,
};

const RetroCoreOptionsV2 = extern struct {
    categories: ?[*]RetroCoreOptionV2Category = null,
    definitions: ?[*]RetroCoreOptionV2Definition = null,
};

const RetroPixelFormat = enum(c_int) { xrgb8888 = 1, rgb565 = 2 };

// The C ABI keeps its MemoryBlockC type file-private; mirror it through the
// function signature so this module still passes the right pointer type.
const MemoryBlockPtrType = @typeInfo(@TypeOf(api.miyu_memory_block_get)).@"fn".param_types[2].?;
const MemoryBlock = @typeInfo(@typeInfo(MemoryBlockPtrType).optional.child).pointer.child;

const OPT_MODEL: usize = 0;
const OPT_SAVE_KIND: usize = 1;
const OPT_RTC_MODE: usize = 2;
const OPT_RTC_OFFSET: usize = 3;
const OPT_PIXEL_FORMAT: usize = 4;
const OPT_SGB_BORDER: usize = 5;
const OPT_USE_BIOS: usize = 6;
const OPT_SKIP_BIOS: usize = 7;
const OPT_GB_COLORS: usize = 8;
const OPT_LOW_PASS_FILTER: usize = 9;
const OPT_LOW_PASS_RANGE: usize = 10;
const OPT_ALLOW_OPPOSING: usize = 11;
const OPT_SOLAR_LEVEL: usize = 12;
const OPT_FORCE_GBP: usize = 13;
const OPT_IDLE_OPTIMIZATION: usize = 14;
const OPT_FRAMESKIP: usize = 15;
const OPTION_COUNT: usize = 16;

const values_model = [_]RetroCoreOptionValue{
    .{ .value = "auto" }, .{ .value = "gb" },   .{ .value = "gbc" },  .{ .value = "gbc_auto" },
    .{ .value = "sgb" },  .{ .value = "sgb2" }, .{ .value = "scgb" }, .{ .value = "agb" },
    .{ .value = "mgb" },  .{ .value = "dmg0" }, .{ .value = "cgb0" }, .{ .value = "cgbe" },
    .{ .value = "gba" },
};

const values_save_kind = [_]RetroCoreOptionValue{
    .{ .value = "auto" },    .{ .value = "none" },     .{ .value = "sram" },      .{ .value = "sram64" },
    .{ .value = "flash64" }, .{ .value = "flash128" }, .{ .value = "eeprom512" }, .{ .value = "eeprom8k" },
};

const values_rtc_mode = [_]RetroCoreOptionValue{
    .{ .value = "emulated" }, .{ .value = "host" },
};

const values_pixel_format = [_]RetroCoreOptionValue{
    .{ .value = "xrgb8888" }, .{ .value = "rgb565" },
};

const values_enabled_disabled = [_]RetroCoreOptionValue{
    .{ .value = "enabled" }, .{ .value = "disabled" },
};

const values_disabled_enabled = [_]RetroCoreOptionValue{
    .{ .value = "disabled" }, .{ .value = "enabled" },
};

const values_no_yes = [_]RetroCoreOptionValue{
    .{ .value = "no" }, .{ .value = "yes" },
};

const values_off_on = [_]RetroCoreOptionValue{
    .{ .value = "OFF" }, .{ .value = "ON" },
};

const values_low_pass_range = [_]RetroCoreOptionValue{
    .{ .value = "5" },  .{ .value = "10" }, .{ .value = "15" }, .{ .value = "20" },
    .{ .value = "25" }, .{ .value = "30" }, .{ .value = "35" }, .{ .value = "40" },
    .{ .value = "45" }, .{ .value = "50" }, .{ .value = "55" }, .{ .value = "60" },
    .{ .value = "65" }, .{ .value = "70" }, .{ .value = "75" }, .{ .value = "80" },
    .{ .value = "85" }, .{ .value = "90" }, .{ .value = "95" },
};

const values_solar_level = [_]RetroCoreOptionValue{
    .{ .value = "sensor" }, .{ .value = "0" }, .{ .value = "1" }, .{ .value = "2" },
    .{ .value = "3" },      .{ .value = "4" }, .{ .value = "5" }, .{ .value = "6" },
    .{ .value = "7" },      .{ .value = "8" }, .{ .value = "9" }, .{ .value = "10" },
};

const values_idle_optimization = [_]RetroCoreOptionValue{
    .{ .value = "Remove Known" }, .{ .value = "Detect and Remove" }, .{ .value = "Don't Remove" },
};

const values_frameskip = [_]RetroCoreOptionValue{
    .{ .value = "0" }, .{ .value = "1" }, .{ .value = "2" },  .{ .value = "3" },
    .{ .value = "4" }, .{ .value = "5" }, .{ .value = "6" },  .{ .value = "7" },
    .{ .value = "8" }, .{ .value = "9" }, .{ .value = "10" },
};

var option_categories = [_]RetroCoreOptionV2Category{
    .{ .key = "system", .desc = "System", .info = "Configure base hardware selection / BIOS parameters." },
    .{ .key = "video", .desc = "Video", .info = "Configure DMG palette / SGB borders." },
    .{ .key = "audio", .desc = "Audio", .info = "Configure audio filtering." },
    .{ .key = "input", .desc = "Input & Auxiliary Devices", .info = "Configure controller / sensor input and controller rumble settings." },
    .{ .key = "performance", .desc = "Performance", .info = "Configure idle loop removal / frameskipping parameters." },
    .{},
};

var option_defs: [OPTION_COUNT + 1]RetroCoreOptionV2Definition = @splat(.{});
var options_v2: RetroCoreOptionsV2 = .{};
var rtc_offset_texts: [105][8]u8 = undefined;
var rtc_offset_values: [105]RetroCoreOptionValue = undefined;
var rtc_offset_count: usize = 0;
var legacy_gb_colors_value: [2048]u8 = @splat(0);
var legacy_rtc_offset_value: [1024]u8 = @splat(0);

var legacy_variables = [_]RetroVariable{
    .{ .key = "miyu_model", .value = "Game Boy Model (Restart); auto|gb|gbc|gbc_auto|sgb|sgb2|scgb|agb|mgb|dmg0|cgb0|cgbe|gba" },
    .{ .key = "miyu_save_kind", .value = "Save Type (Restart); auto|none|sram|sram64|flash64|flash128|eeprom512|eeprom8k" },
    .{ .key = "miyu_rtc_mode", .value = "RTC Mode (Restart); emulated|host" },
    .{ .key = "miyu_rtc_utc_offset", .value = null },
    .{ .key = "miyu_pixel_format", .value = "Pixel Format (Restart); xrgb8888|rgb565" },
    .{ .key = "miyu_sgb_border", .value = "Use Super Game Boy Borders (Restart); enabled|disabled" },
    .{ .key = "miyu_use_bios", .value = "Use BIOS File if Found (Restart); enabled|disabled" },
    .{ .key = "miyu_skip_bios", .value = "Skip BIOS Intro (Restart); disabled|enabled" },
    .{ .key = "miyu_gb_colors", .value = null },
    .{ .key = "miyu_audio_low_pass_filter", .value = "Audio Low Pass Filter; disabled|enabled" },
    .{ .key = "miyu_audio_low_pass_range", .value = "Audio Low Pass Filter Range; 60|5|10|15|20|25|30|35|40|45|50|55|65|70|75|80|85|90|95" },
    .{ .key = "miyu_allow_opposing_directions", .value = "Allow Opposing Directional Input; no|yes" },
    .{ .key = "miyu_solar_sensor_level", .value = "Solar Sensor Level; 0|sensor|1|2|3|4|5|6|7|8|9|10" },
    .{ .key = "miyu_force_gbp", .value = "Game Boy Player Rumble; OFF|ON" },
    .{ .key = "miyu_idle_optimization", .value = "Idle Loop Removal; Remove Known|Detect and Remove|Don't Remove" },
    .{ .key = "miyu_frameskip", .value = "Frameskip; 0|1|2|3|4|5|6|7|8|9|10" },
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
    .{ .port = 0, .device = RETRO_DEVICE_JOYPAD, .id = 15, .description = "Brighten Solar Sensor" },
    .{ .port = 0, .device = RETRO_DEVICE_JOYPAD, .id = 14, .description = "Darken Solar Sensor" },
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
    // Options read at load time.
    model_option: c_int = 0,
    save_kind: c_int = 0,
    rtc_mode_host: bool = false,
    rtc_offset: i32 = 0,
    requested_pixel_format: RetroPixelFormat = .xrgb8888,
    sgb_border: bool = true,
    use_bios: bool = true,
    skip_bios: bool = false,
    gb_colors_name: [64]u8 = [_]u8{ 'G', 'r', 'a', 'y', 's', 'c', 'a', 'l', 'e' } ++ @as([55]u8, @splat(0)),
    // Hot-switchable options.
    low_pass_enabled: bool = false,
    low_pass_range: u32 = 60,
    low_pass: util.LowPassFilter = .{},
    allow_opposing: bool = false,
    solar_sensor_mode: bool = false,
    lux_index: u8 = 0,
    lux_button_held: bool = false,
    force_gbp: bool = false,
    idle_mode: c_int = 1,
    frameskip: u8 = 0,
    frameskip_counter: u8 = 0,
    is_gba: bool = false,
    use_bitmasks: bool = false,
    // Sensor interface (enabled while a game is loaded).
    sensor: ?RetroSensorInterface = null,
    tilt_enabled: bool = false,
    gyro_enabled: bool = false,
    lux_sensor_enabled: bool = false,
    // Memory descriptors handed to SET_MEMORY_MAPS.
    memory_descriptors: [MAX_MEMORY_DESCRIPTORS]RetroMemoryDescriptor = @splat(.{}),
    memory_descriptor_count: usize = 0,
    // Scratch buffer for BIOS file reads.
    bios_buf: [BIOS_MAX]u8 = undefined,
};

var g: State = .{};

extern fn time(timer: ?*anyopaque) i64;
extern fn fopen(filename: [*:0]const u8, mode: [*:0]const u8) ?*anyopaque;
extern fn fclose(stream: *anyopaque) c_int;
extern fn fseek(stream: *anyopaque, offset: c_long, whence: c_int) c_int;
extern fn ftell(stream: *anyopaque) c_long;
extern fn fread(ptr: *anyopaque, size: usize, count: usize, stream: *anyopaque) usize;
const SEEK_SET: c_int = 0;
const SEEK_END: c_int = 2;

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

fn invalidOption(key: []const u8) void {
    var buf: [128]u8 = undefined;
    const text = std.fmt.bufPrint(&buf, "Miyu: invalid {s} value; using default", .{key}) catch "Miyu: invalid option value; using default";
    setMessage(text, 180);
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

fn getSystemDirectory() ?[]const u8 {
    const env = g.env orelse return null;
    var dir: ?[*:0]const u8 = null;
    if (!env(RETRO_ENVIRONMENT_GET_SYSTEM_DIRECTORY, @ptrCast(&dir))) return null;
    const ptr = dir orelse return null;
    const text = std.mem.span(ptr);
    if (text.len == 0) return null;
    return text;
}

fn joinSystemPath(buffer: []u8, dir: []const u8, name: []const u8) ?[*:0]const u8 {
    if (dir.len == 0) return null;
    const last = dir[dir.len - 1];
    const need_sep = last != '/' and last != '\\';
    const extra: usize = if (need_sep) 1 else 0;
    if (dir.len + extra + name.len + 1 > buffer.len) return null;
    var pos: usize = 0;
    @memcpy(buffer[pos .. pos + dir.len], dir);
    pos += dir.len;
    if (need_sep) {
        buffer[pos] = std.fs.path.sep;
        pos += 1;
    }
    @memcpy(buffer[pos .. pos + name.len], name);
    pos += name.len;
    buffer[pos] = 0;
    return @ptrCast(buffer.ptr);
}

fn readFileInto(path: [*:0]const u8, buffer: []u8) ?usize {
    const stream = fopen(path, "rb") orelse return null;
    defer _ = fclose(stream);
    if (fseek(stream, 0, SEEK_END) != 0) return null;
    const size = ftell(stream);
    if (size < 0) return null;
    const size_usize: usize = @intCast(size);
    if (size_usize > buffer.len) return null;
    if (fseek(stream, 0, SEEK_SET) != 0) return null;
    if (size_usize == 0) return 0;
    const read = fread(@ptrCast(buffer.ptr), 1, size_usize, stream);
    if (read != size_usize) return null;
    return read;
}

const GBA_LOGO = [_]u8{ 0x24, 0xff, 0xae, 0x51, 0x69, 0x9a, 0xa2, 0x21, 0x3d, 0x84, 0x82, 0x0a, 0x84, 0xe5, 0x0a };

fn looksLikeGba(rom: []const u8) bool {
    return rom.len >= 4 + GBA_LOGO.len and std.mem.eql(u8, rom[4 .. 4 + GBA_LOGO.len], &GBA_LOGO);
}

fn hasExtension(path: []const u8, extension: []const u8) bool {
    if (path.len < extension.len) return false;
    return std.ascii.eqlIgnoreCase(path[path.len - extension.len ..], extension);
}

/// GB-family model id for an auto-selected cartridge (same rules as
/// `Core.autoModelForRom`): CGB flag at 0x143, SGB header at 0x146/0x14B, else
/// DMG.
fn autoGbModel(rom: []const u8) c_int {
    if (rom.len >= 0x150 and rom[0x143] & 0x80 != 0) return 2;
    if (rom.len >= 0x150 and rom[0x146] == 0x03 and rom[0x14b] == 0x33) return 4;
    return 1;
}

fn parseModelOption(value: []const u8) ?c_int {
    if (std.mem.eql(u8, value, "auto")) return 0;
    if (std.mem.eql(u8, value, "gb")) return 1;
    if (std.mem.eql(u8, value, "gbc")) return 2;
    if (std.mem.eql(u8, value, "gbc_auto")) return 3;
    if (std.mem.eql(u8, value, "sgb")) return 4;
    if (std.mem.eql(u8, value, "sgb2")) return 5;
    if (std.mem.eql(u8, value, "gba")) return 6;
    if (std.mem.eql(u8, value, "mgb")) return 7;
    if (std.mem.eql(u8, value, "agb")) return 8;
    if (std.mem.eql(u8, value, "scgb")) return 9;
    if (std.mem.eql(u8, value, "dmg0")) return 10;
    if (std.mem.eql(u8, value, "cgb0")) return 11;
    if (std.mem.eql(u8, value, "cgbe")) return 12;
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

fn parseEnabledDisabled(value: []const u8) ?bool {
    if (std.mem.eql(u8, value, "enabled")) return true;
    if (std.mem.eql(u8, value, "disabled")) return false;
    return null;
}

fn parseYesNo(value: []const u8) ?bool {
    if (std.mem.eql(u8, value, "yes")) return true;
    if (std.mem.eql(u8, value, "no")) return false;
    return null;
}

fn parseOnOff(value: []const u8) ?bool {
    if (std.ascii.eqlIgnoreCase(value, "ON") or std.ascii.eqlIgnoreCase(value, "enabled")) return true;
    if (std.ascii.eqlIgnoreCase(value, "OFF") or std.ascii.eqlIgnoreCase(value, "disabled")) return false;
    return null;
}

fn parseIdleMode(value: []const u8) ?c_int {
    if (std.mem.eql(u8, value, "Remove Known")) return 1;
    if (std.mem.eql(u8, value, "Detect and Remove")) return 0;
    if (std.mem.eql(u8, value, "Don't Remove")) return 2;
    return null;
}

fn parseLowPassRange(value: []const u8) ?u32 {
    const range = std.fmt.parseInt(u32, value, 10) catch return null;
    if (range < 5 or range > 95) return null;
    return range;
}

fn parseFrameskip(value: []const u8) ?u8 {
    const skip = std.fmt.parseInt(u8, value, 10) catch return null;
    if (skip > 10) return null;
    return skip;
}

fn findGbPaletteName(value: []const u8) ?[]const u8 {
    const count = api.miyu_gb_palette_count();
    var i: usize = 0;
    while (i < count) : (i += 1) {
        const name_ptr = api.miyu_gb_palette_name(i) orelse continue;
        const name = std.mem.span(name_ptr);
        if (std.ascii.eqlIgnoreCase(name, value)) return name;
    }
    return null;
}

fn readGbColorsOption(value: []const u8) void {
    var canonical: []const u8 = "Grayscale";
    if (findGbPaletteName(value)) |name| {
        canonical = name;
    } else {
        invalidOption("miyu_gb_colors");
    }
    const n = @min(canonical.len, g.gb_colors_name.len - 1);
    @memcpy(g.gb_colors_name[0..n], canonical[0..n]);
    g.gb_colors_name[n] = 0;
}

fn readSolarOption(value: []const u8) void {
    if (std.mem.eql(u8, value, "sensor")) {
        g.solar_sensor_mode = true;
        return;
    }
    g.solar_sensor_mode = false;
    const index = std.fmt.parseInt(u8, value, 10) catch {
        invalidOption("miyu_solar_sensor_level");
        g.lux_index = 0;
        return;
    };
    if (index > 10) {
        invalidOption("miyu_solar_sensor_level");
        g.lux_index = 0;
        return;
    }
    g.lux_index = index;
}

fn readLoadOptions() bool {
    var buf: [64]u8 = undefined;
    g.model_option = parseModelOption(getOption("miyu_model", "auto", &buf)) orelse {
        setMessage("Miyu: invalid miyu_model option", 180);
        return false;
    };
    g.save_kind = parseSaveKindOption(getOption("miyu_save_kind", "auto", &buf)) orelse {
        setMessage("Miyu: invalid miyu_save_kind option", 180);
        return false;
    };
    g.rtc_mode_host = std.mem.eql(u8, getOption("miyu_rtc_mode", "emulated", &buf), "host");
    const rtc_offset_text = getOption("miyu_rtc_utc_offset", "0", &buf);
    g.rtc_offset = std.fmt.parseInt(i32, rtc_offset_text, 10) catch 0;
    g.requested_pixel_format = parsePixelFormatOption(getOption("miyu_pixel_format", "xrgb8888", &buf)) orelse {
        setMessage("Miyu: invalid miyu_pixel_format option", 180);
        return false;
    };
    g.sgb_border = !std.mem.eql(u8, getOption("miyu_sgb_border", "enabled", &buf), "disabled");
    g.use_bios = parseEnabledDisabled(getOption("miyu_use_bios", "enabled", &buf)) orelse blk: {
        invalidOption("miyu_use_bios");
        break :blk true;
    };
    g.skip_bios = parseEnabledDisabled(getOption("miyu_skip_bios", "disabled", &buf)) orelse blk: {
        invalidOption("miyu_skip_bios");
        break :blk false;
    };
    g.low_pass_enabled = parseEnabledDisabled(getOption("miyu_audio_low_pass_filter", "disabled", &buf)) orelse blk: {
        invalidOption("miyu_audio_low_pass_filter");
        break :blk false;
    };
    g.low_pass_range = parseLowPassRange(getOption("miyu_audio_low_pass_range", "60", &buf)) orelse blk: {
        invalidOption("miyu_audio_low_pass_range");
        break :blk 60;
    };
    g.allow_opposing = parseYesNo(getOption("miyu_allow_opposing_directions", "no", &buf)) orelse blk: {
        invalidOption("miyu_allow_opposing_directions");
        break :blk false;
    };
    readSolarOption(getOption("miyu_solar_sensor_level", "0", &buf));
    g.force_gbp = parseOnOff(getOption("miyu_force_gbp", "OFF", &buf)) orelse blk: {
        invalidOption("miyu_force_gbp");
        break :blk false;
    };
    g.idle_mode = parseIdleMode(getOption("miyu_idle_optimization", "Remove Known", &buf)) orelse blk: {
        invalidOption("miyu_idle_optimization");
        break :blk 1;
    };
    g.frameskip = parseFrameskip(getOption("miyu_frameskip", "0", &buf)) orelse blk: {
        invalidOption("miyu_frameskip");
        break :blk 0;
    };
    readGbColorsOption(getOption("miyu_gb_colors", "Grayscale", &buf));
    return true;
}

fn applyLiveOptions(core: *api.Handle) void {
    var buf: [64]u8 = undefined;
    readGbColorsOption(getOption("miyu_gb_colors", "Grayscale", &buf));
    if (!g.is_gba) applyGbPalette(core);
    g.low_pass_enabled = parseEnabledDisabled(getOption("miyu_audio_low_pass_filter", "disabled", &buf)) orelse blk: {
        invalidOption("miyu_audio_low_pass_filter");
        break :blk false;
    };
    g.low_pass_range = parseLowPassRange(getOption("miyu_audio_low_pass_range", "60", &buf)) orelse blk: {
        invalidOption("miyu_audio_low_pass_range");
        break :blk 60;
    };
    g.allow_opposing = parseYesNo(getOption("miyu_allow_opposing_directions", "no", &buf)) orelse blk: {
        invalidOption("miyu_allow_opposing_directions");
        break :blk false;
    };
    _ = api.miyu_set_allow_opposing_directions(core, if (g.allow_opposing) 1 else 0);
    readSolarOption(getOption("miyu_solar_sensor_level", "0", &buf));
    g.force_gbp = parseOnOff(getOption("miyu_force_gbp", "OFF", &buf)) orelse blk: {
        invalidOption("miyu_force_gbp");
        break :blk false;
    };
    _ = api.miyu_set_gbp_detection(core, if (g.force_gbp) 1 else 0);
    g.idle_mode = parseIdleMode(getOption("miyu_idle_optimization", "Remove Known", &buf)) orelse blk: {
        invalidOption("miyu_idle_optimization");
        break :blk 1;
    };
    _ = api.miyu_set_idle_optimization(core, g.idle_mode);
    const new_frameskip = parseFrameskip(getOption("miyu_frameskip", "0", &buf)) orelse blk: {
        invalidOption("miyu_frameskip");
        break :blk 0;
    };
    if (new_frameskip != g.frameskip) g.frameskip_counter = 0;
    g.frameskip = new_frameskip;
}

fn applyGbPalette(core: *api.Handle) void {
    if (g.is_gba) return;
    const name_ptr: [*:0]const u8 = @ptrCast(&g.gb_colors_name);
    const status = api.miyu_set_gb_palette(core, name_ptr);
    if (status != MIYU_OK) setErrorFromCore(core);
}

fn applyHostOptions(core: *api.Handle) void {
    _ = api.miyu_set_allow_opposing_directions(core, if (g.allow_opposing) 1 else 0);
    _ = api.miyu_set_gbp_detection(core, if (g.force_gbp) 1 else 0);
    _ = api.miyu_set_idle_optimization(core, g.idle_mode);
    applyGbPalette(core);
}

fn setOptionDef(index: usize, key: [*:0]const u8, desc: [*:0]const u8, info: [*:0]const u8, category: [*:0]const u8, values: []const RetroCoreOptionValue, default_value: [*:0]const u8) void {
    var def = RetroCoreOptionV2Definition{};
    def.key = key;
    def.desc = desc;
    def.info = info;
    def.category_key = category;
    def.default_value = default_value;
    const n = @min(values.len, RETRO_NUM_CORE_OPTION_VALUES_MAX - 1);
    for (values[0..n], 0..) |v, i| def.values[i] = v;
    option_defs[index] = def;
}

fn buildLegacyGbColors() void {
    const prefix = "Default Game Boy Palette; ";
    @memcpy(legacy_gb_colors_value[0..prefix.len], prefix);
    var pos: usize = prefix.len;
    const count = api.miyu_gb_palette_count();
    var i: usize = 0;
    while (i < count) : (i += 1) {
        const name_ptr = api.miyu_gb_palette_name(i) orelse continue;
        const name = std.mem.span(name_ptr);
        if (i != 0) {
            if (pos + 1 >= legacy_gb_colors_value.len) break;
            legacy_gb_colors_value[pos] = '|';
            pos += 1;
        }
        if (pos + name.len >= legacy_gb_colors_value.len) break;
        @memcpy(legacy_gb_colors_value[pos .. pos + name.len], name);
        pos += name.len;
    }
    legacy_gb_colors_value[pos] = 0;
}

fn buildLegacyRtcOffset() void {
    const prefix = "RTC UTC Offset (minutes, Restart); 0";
    @memcpy(legacy_rtc_offset_value[0..prefix.len], prefix);
    var pos: usize = prefix.len;
    var i: usize = 0;
    while (i < rtc_offset_count) : (i += 1) {
        const text_ptr: [*:0]const u8 = @ptrCast(&rtc_offset_texts[i]);
        const text = std.mem.span(text_ptr);
        if (std.mem.eql(u8, text, "0")) continue;
        if (pos + 1 + text.len >= legacy_rtc_offset_value.len) break;
        legacy_rtc_offset_value[pos] = '|';
        pos += 1;
        @memcpy(legacy_rtc_offset_value[pos .. pos + text.len], text);
        pos += text.len;
    }
    legacy_rtc_offset_value[pos] = 0;
}

fn initOptionTables() void {
    for (&option_defs) |*def| def.* = .{};
    var offset: i32 = -720;
    var count: usize = 0;
    while (offset <= 840) : (offset += 15) {
        const text = std.fmt.bufPrint(rtc_offset_texts[count][0..], "{d}", .{offset}) catch unreachable;
        rtc_offset_texts[count][text.len] = 0;
        rtc_offset_values[count] = .{ .value = @ptrCast(&rtc_offset_texts[count]), .label = null };
        count += 1;
    }
    rtc_offset_count = count;
    setOptionDef(OPT_MODEL, "miyu_model", "Game Boy Model (Restart)", "Runs loaded content with a specific Game Boy model. 'auto' picks the most appropriate model for the current game.", "system", &values_model, "auto");
    setOptionDef(OPT_SAVE_KIND, "miyu_save_kind", "Save Type (Restart)", "Selects the GBA save chip type, or 'auto' to detect it from the ROM.", "system", &values_save_kind, "auto");
    setOptionDef(OPT_RTC_MODE, "miyu_rtc_mode", "RTC Mode (Restart)", "Uses the emulated RTC or the host wall clock for cartridges with an RTC.", "system", &values_rtc_mode, "emulated");
    setOptionDef(OPT_RTC_OFFSET, "miyu_rtc_utc_offset", "RTC UTC Offset (minutes, Restart)", "Integer minutes east of UTC applied to cartridges with an RTC (-720 to 840).", "system", rtc_offset_values[0..rtc_offset_count], "0");
    setOptionDef(OPT_PIXEL_FORMAT, "miyu_pixel_format", "Pixel Format (Restart)", "Video output pixel format. RGB565 falls back to XRGB8888 if the frontend rejects it.", "video", &values_pixel_format, "xrgb8888");
    setOptionDef(OPT_SGB_BORDER, "miyu_sgb_border", "Use Super Game Boy Borders (Restart)", "Display Super Game Boy borders when running Super Game Boy enhanced games.", "video", &values_enabled_disabled, "enabled");
    setOptionDef(OPT_USE_BIOS, "miyu_use_bios", "Use BIOS File if Found (Restart)", "Use the official BIOS/bootloader for the emulated hardware when present in the frontend's system directory.", "system", &values_enabled_disabled, "enabled");
    setOptionDef(OPT_SKIP_BIOS, "miyu_skip_bios", "Skip BIOS Intro (Restart)", "When booting from an official BIOS, skip the start-up logo animation. Ignored when 'Use BIOS File if Found' is disabled.", "system", &values_disabled_enabled, "disabled");
    setOptionDef(OPT_GB_COLORS, "miyu_gb_colors", "Default Game Boy Palette", "Selects which palette is used for Game Boy games that are not Game Boy Color or Super Game Boy compatible, or when the model is forced to Game Boy.", "video", &.{}, "Grayscale");
    setOptionDef(OPT_LOW_PASS_FILTER, "miyu_audio_low_pass_filter", "Audio Low Pass Filter", "Enables a low pass audio filter to reduce the 'harshness' of generated audio.", "audio", &values_disabled_enabled, "disabled");
    setOptionDef(OPT_LOW_PASS_RANGE, "miyu_audio_low_pass_range", "Audio Low Pass Filter Range", "Cut-off strength of the low pass audio filter. A higher value attenuates more high-frequency content.", "audio", &values_low_pass_range, "60");
    setOptionDef(OPT_ALLOW_OPPOSING, "miyu_allow_opposing_directions", "Allow Opposing Directional Input", "Enabling this allows pressing / quickly alternating / holding left and right (or up and down) at the same time. May cause movement-based glitches.", "input", &values_no_yes, "no");
    setOptionDef(OPT_SOLAR_LEVEL, "miyu_solar_sensor_level", "Solar Sensor Level", "Sets ambient sunlight intensity for cartridges with a solar sensor, or reads the frontend's illuminance sensor.", "input", &values_solar_level, "0");
    setOptionDef(OPT_FORCE_GBP, "miyu_force_gbp", "Game Boy Player Rumble", "Enables Game Boy Player detection and rumble support for compatible cartridges.", "input", &values_off_on, "OFF");
    setOptionDef(OPT_IDLE_OPTIMIZATION, "miyu_idle_optimization", "Idle Loop Removal", "Reduce system load by optimizing idle loops where the CPU spins without doing work.", "performance", &values_idle_optimization, "Remove Known");
    setOptionDef(OPT_FRAMESKIP, "miyu_frameskip", "Frameskip", "Number of frames omitted after a frame is rendered: 0 = full speed, 1 = 30fps, 2 = 15fps, etc.", "performance", &values_frameskip, "0");
    const palette_count = @min(api.miyu_gb_palette_count(), RETRO_NUM_CORE_OPTION_VALUES_MAX - 1);
    var i: usize = 0;
    while (i < palette_count) : (i += 1) {
        const name_ptr = api.miyu_gb_palette_name(i) orelse continue;
        option_defs[OPT_GB_COLORS].values[i] = .{ .value = name_ptr, .label = null };
    }
    buildLegacyGbColors();
    buildLegacyRtcOffset();
    legacy_variables[OPT_GB_COLORS].value = @ptrCast(&legacy_gb_colors_value);
    legacy_variables[OPT_RTC_OFFSET].value = @ptrCast(&legacy_rtc_offset_value);
    options_v2.categories = &option_categories;
    options_v2.definitions = &option_defs;
}

fn publishOptions() void {
    const env = g.env orelse return;
    initOptionTables();
    var version: c_uint = 0;
    if (env(RETRO_ENVIRONMENT_GET_CORE_OPTIONS_VERSION, @ptrCast(&version)) and version >= 2) {
        _ = env(RETRO_ENVIRONMENT_SET_CORE_OPTIONS_V2, @ptrCast(&options_v2));
    }
    _ = env(RETRO_ENVIRONMENT_SET_VARIABLES, @ptrCast(&legacy_variables));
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

// ---------------------------------------------------------------------------
// BIOS lookup
// ---------------------------------------------------------------------------

const bios_names_gba = [_][]const u8{"gba_bios.bin"};
const bios_names_dmg = [_][]const u8{ "gb_bios.bin", "dmg_bios.bin", "mgb_bios.bin" };
const bios_names_sgb = [_][]const u8{"sgb_bios.bin"};
const bios_names_sgb2 = [_][]const u8{"sgb2_bios.bin"};
const bios_names_cgb = [_][]const u8{ "gbc_bios.bin", "cgb_bios.bin" };
const bios_names_agb = [_][]const u8{ "gbc_agb_bios.bin", "gbc_bios.bin", "cgb_bios.bin" };

fn biosCandidates(model_id: c_int) []const []const u8 {
    return switch (model_id) {
        6 => &bios_names_gba,
        1, 7, 10 => &bios_names_dmg,
        4 => &bios_names_sgb,
        5 => &bios_names_sgb2,
        2, 3, 11, 12 => &bios_names_cgb,
        8, 9 => &bios_names_agb,
        else => &.{},
    };
}

fn biosExpectedSize(model_id: c_int) usize {
    return switch (model_id) {
        6 => 16384,
        1, 4, 5, 7, 10 => 256,
        2, 3, 8, 9, 11, 12 => 2304,
        else => 0,
    };
}

fn tryBootFromBios(core: *api.Handle, rom_ptr: [*]const u8, rom_len: usize, model_id: c_int) bool {
    const dir = getSystemDirectory() orelse return false;
    const expected = biosExpectedSize(model_id);
    if (expected == 0 or expected > g.bios_buf.len) return false;
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    for (biosCandidates(model_id)) |name| {
        const path = joinSystemPath(&path_buf, dir, name) orelse continue;
        const size = readFileInto(path, g.bios_buf[0..expected]) orelse continue;
        if (size != expected) continue;
        if (api.miyu_boot_rom(core, rom_ptr, rom_len, &g.bios_buf, size, model_id, 0) == MIYU_OK) return true;
    }
    return false;
}

// ---------------------------------------------------------------------------
// Memory maps and achievements
// ---------------------------------------------------------------------------

fn mapMemoryFlags(flags: u32) u64 {
    var out: u64 = 0;
    if (flags & MIYU_MEMORY_CONST != 0) out |= RETRO_MEMDESC_CONST;
    if (flags & MIYU_MEMORY_SYSTEM_RAM != 0) out |= RETRO_MEMDESC_SYSTEM_RAM;
    if (flags & MIYU_MEMORY_VIDEO_RAM != 0) out |= RETRO_MEMDESC_VIDEO_RAM;
    if (flags & MIYU_MEMORY_SAVE_RAM != 0) out |= RETRO_MEMDESC_SAVE_RAM;
    return out;
}

fn clearMaps() void {
    g.memory_descriptor_count = 0;
    g.memory_descriptors = @splat(.{});
}

fn setupMaps(core: *api.Handle) void {
    g.memory_descriptor_count = 0;
    const env = g.env orelse return;
    const count = api.miyu_memory_block_count(core);
    var stored: usize = 0;
    var i: usize = 0;
    while (i < count and stored < MAX_MEMORY_DESCRIPTORS) : (i += 1) {
        var block: MemoryBlock = undefined;
        if (api.miyu_memory_block_get(core, i, &block) != MIYU_OK) continue;
        const ptr = block.ptr orelse continue;
        if (block.length == 0) continue;
        g.memory_descriptors[stored] = .{
            .flags = mapMemoryFlags(block.flags),
            .ptr = @ptrCast(@constCast(ptr)),
            .offset = 0,
            .start = block.start,
            .select = block.select,
            .disconnect = 0,
            .len = block.length,
            .address_space = null,
        };
        stored += 1;
    }
    g.memory_descriptor_count = stored;
    if (count > MAX_MEMORY_DESCRIPTORS) setMessage("Miyu: memory map truncated to 16 descriptors", 180);
    var map = RetroMemoryMap{
        .descriptors = @ptrCast(&g.memory_descriptors),
        .num_descriptors = @intCast(g.memory_descriptor_count),
    };
    _ = env(RETRO_ENVIRONMENT_SET_MEMORY_MAPS, @ptrCast(&map));
    var yes = true;
    _ = env(RETRO_ENVIRONMENT_SET_SUPPORT_ACHIEVEMENTS, @ptrCast(&yes));
}

// ---------------------------------------------------------------------------
// Sensors
// ---------------------------------------------------------------------------

fn initSensors() void {
    g.sensor = null;
    g.tilt_enabled = false;
    g.gyro_enabled = false;
    g.lux_sensor_enabled = false;
    const env = g.env orelse return;
    var iface = RetroSensorInterface{};
    if (!env(RETRO_ENVIRONMENT_GET_SENSOR_INTERFACE, @ptrCast(&iface))) return;
    const set = iface.set_sensor_state orelse return;
    if (iface.get_sensor_input == null) return;
    g.sensor = iface;
    g.tilt_enabled = set(0, RETRO_SENSOR_ACCELEROMETER_ENABLE, SENSOR_EVENT_RATE);
    g.gyro_enabled = set(0, RETRO_SENSOR_GYROSCOPE_ENABLE, SENSOR_EVENT_RATE);
    g.lux_sensor_enabled = set(0, RETRO_SENSOR_ILLUMINANCE_ENABLE, SENSOR_EVENT_RATE);
}

fn disableSensors() void {
    if (g.sensor) |iface| {
        if (iface.set_sensor_state) |set| {
            _ = set(0, RETRO_SENSOR_ACCELEROMETER_DISABLE, SENSOR_EVENT_RATE);
            _ = set(0, RETRO_SENSOR_GYROSCOPE_DISABLE, SENSOR_EVENT_RATE);
            _ = set(0, RETRO_SENSOR_ILLUMINANCE_DISABLE, SENSOR_EVENT_RATE);
        }
    }
    g.sensor = null;
    g.tilt_enabled = false;
    g.gyro_enabled = false;
    g.lux_sensor_enabled = false;
}

fn getSensorInput(id: c_uint) f32 {
    const iface = g.sensor orelse return 0.0;
    const get = iface.get_sensor_input orelse return 0.0;
    return get(0, id);
}

fn applyFrameSensors(core: *api.Handle) void {
    if (g.tilt_enabled) {
        const sx = getSensorInput(RETRO_SENSOR_ACCELEROMETER_X);
        const sy = getSensorInput(RETRO_SENSOR_ACCELEROMETER_Y);
        _ = api.miyu_set_tilt(core, util.tiltRawX(sx), util.tiltRawY(sy));
    }
    if (g.gyro_enabled) {
        const sz = getSensorInput(RETRO_SENSOR_GYROSCOPE_Z);
        _ = api.miyu_set_gyro(core, util.gyroRateZ(sz));
    }
    if (g.solar_sensor_mode) {
        const lux: f32 = if (g.lux_sensor_enabled) getSensorInput(RETRO_SENSOR_ILLUMINANCE) else 0.0;
        _ = api.miyu_set_solar(core, util.solarLightForLux(lux));
    } else {
        _ = api.miyu_set_solar(core, util.solarLightForLevel(g.lux_index));
    }
}

fn unloadGame() void {
    disableSensors();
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
    g.is_gba = false;
    g.low_pass.reset();
    g.frameskip_counter = 0;
    g.lux_button_held = false;
    clearMaps();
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

fn presentOrSkipVideo(core: *api.Handle) void {
    if (g.video_refresh == null) return;
    const width = api.miyu_frame_width(core);
    const height = api.miyu_frame_height(core);
    if (width == 0 or height == 0 or width > MAX_WIDTH or height > MAX_HEIGHT) return;
    if (g.frameskip > 0 and g.frameskip_counter > 0) {
        g.frameskip_counter -= 1;
        if (g.video_refresh) |refresh| refresh(null, width, height, 0);
        return;
    }
    presentVideo(core);
    if (g.frameskip > 0) g.frameskip_counter = g.frameskip;
}

fn drainAudio(core: *api.Handle) void {
    while (true) {
        const n = api.miyu_drain_audio(core, @ptrCast(&g.audio_buf), g.audio_buf.len);
        if (n == 0) break;
        if (g.low_pass_enabled) g.low_pass.apply(g.audio_buf[0..n], g.low_pass_range);
        if (g.audio_sample_batch) |batch| {
            _ = batch(@ptrCast(&g.audio_buf), n);
        } else if (g.audio_sample) |sample| {
            for (g.audio_buf[0..n]) |frame| sample(frame[0], frame[1]);
        }
    }
}

/// Discards queued boot audio after `skip_bios` reaches the cartridge entry.
fn discardAudio(core: *api.Handle) void {
    while (api.miyu_drain_audio(core, @ptrCast(&g.audio_buf), g.audio_buf.len) != 0) {}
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

fn auxButton(input: RetroInputState, joypad_mask: u16, id: c_uint) bool {
    if (g.use_bitmasks) {
        const bit: u16 = @as(u16, 1) << @intCast(id);
        return (joypad_mask & bit) != 0;
    }
    return input(0, RETRO_DEVICE_JOYPAD, 0, id) != 0;
}

export fn retro_api_version() callconv(.c) c_uint {
    return RETRO_API_VERSION;
}

export fn retro_set_environment(env: ?RetroEnvironment) callconv(.c) void {
    g.env = env;
    if (env != null) {
        publishOptions();
        if (g.env) |e| g.use_bitmasks = e(RETRO_ENVIRONMENT_GET_INPUT_BITMASKS, null);
    }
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
    publishOptions();
    if (g.env) |env| g.use_bitmasks = env(RETRO_ENVIRONMENT_GET_INPUT_BITMASKS, null);
    publishInputDescriptors();
}

export fn retro_deinit() callconv(.c) void {
    unloadGame();
    g.use_bitmasks = false;
    g.sensor = null;
    clearMaps();
    g.low_pass = .{};
    g.low_pass_enabled = false;
    g.low_pass_range = 60;
    g.frameskip = 0;
    g.frameskip_counter = 0;
    g.lux_button_held = false;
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
    g.low_pass.reset();
    g.frameskip_counter = 0;
    g.lux_button_held = false;
    applyHostOptions(core);
    refreshBuffers(core);
    updateGeometry(core, true);
    setupMaps(core);
}

export fn retro_run() callconv(.c) void {
    const core = g.core orelse return;
    if (g.env) |env| {
        var updated = false;
        if (env(RETRO_ENVIRONMENT_GET_VARIABLE_UPDATE, @ptrCast(&updated)) and updated) {
            applyLiveOptions(core);
        }
    }
    syncBeforeRun(core);
    if (g.input_poll) |poll| poll();
    var joypad_mask: u16 = 0;
    var mask: u16 = 0;
    if (g.input_state) |input| {
        if (g.use_bitmasks) {
            joypad_mask = util.readJoypadMask(input);
            mask = util.joypadMaskToKeyMask(joypad_mask);
        } else {
            mask = util.readKeyMask(input);
        }
    }
    _ = api.miyu_set_keys(core, mask);
    if (!g.solar_sensor_mode and g.input_state != null) {
        const input = g.input_state.?;
        const r3 = auxButton(input, joypad_mask, RETRO_JOYPAD_R3);
        const l3 = auxButton(input, joypad_mask, RETRO_JOYPAD_L3);
        if (g.lux_button_held) {
            g.lux_button_held = r3 or l3;
        } else if (r3) {
            if (g.lux_index < 10) g.lux_index += 1;
            g.lux_button_held = true;
        } else if (l3) {
            if (g.lux_index > 0) g.lux_index -= 1;
            g.lux_button_held = true;
        }
    } else if (g.solar_sensor_mode) {
        g.lux_button_held = false;
    }
    applyFrameSensors(core);
    if (api.miyu_run_frame(core) != MIYU_OK) {
        setErrorFromCore(core);
        return;
    }
    refreshBuffers(core);
    updateGeometry(core, true);
    updateRumble(core);
    presentOrSkipVideo(core);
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

export fn retro_cheat_reset() callconv(.c) void {
    if (g.core) |core| _ = api.miyu_cheat_clear(core);
}

export fn retro_cheat_set(index: c_uint, enabled: bool, code: ?[*:0]const u8) callconv(.c) void {
    _ = index;
    if (!enabled) return;
    const core = g.core orelse return;
    const code_ptr = code orelse return;
    const text = std.mem.span(code_ptr);
    if (text.len == 0) return;
    const platform: util.CheatPlatform = if (g.is_gba) .gba else .gb;
    const allocator = std.heap.page_allocator;
    const normalized = util.normalizeCheatCodes(allocator, platform, text) catch {
        setMessage("Miyu: out of memory normalizing cheat code", 180);
        return;
    };
    defer allocator.free(normalized);
    if (normalized.len == 0) return;
    if (api.miyu_cheat_add(core, normalized.ptr) != MIYU_OK) setErrorFromCore(core);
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
    if (!readLoadOptions()) return false;
    var model_id = g.model_option;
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
    var resolved_model = model_id;
    if (resolved_model == 0) resolved_model = autoGbModel(rom_ptr[0..info.size]);
    g.is_gba = resolved_model == 6;
    const core = api.miyu_create() orelse {
        setMessage("Miyu: out of memory", 180);
        return false;
    };
    g.core = core;
    var used_bios = false;
    if (g.use_bios) used_bios = tryBootFromBios(core, rom_ptr, info.size, resolved_model);
    if (!used_bios) {
        if (api.miyu_load_rom(core, rom_ptr, info.size, model_id, 0) != MIYU_OK) {
            setErrorFromCore(core);
            unloadGame();
            return false;
        }
        if (g.use_bios) setMessage("Miyu: no valid BIOS found; using HLE boot", 180);
    }
    if (g.save_kind != 0) {
        const status = api.miyu_set_save_kind(core, g.save_kind);
        if (status != MIYU_OK and status != MIYU_ERROR_SAVE_OVERRIDE) {
            setErrorFromCore(core);
            unloadGame();
            return false;
        }
    }
    _ = api.miyu_set_sgb_border(core, if (g.sgb_border) 1 else 0);
    if (!applyPixelFormat(g.requested_pixel_format)) {
        setMessage("Miyu: frontend rejected the pixel format", 180);
        unloadGame();
        return false;
    }
    if (g.rtc_mode_host) {
        const status = api.miyu_set_rtc_host_clock(core, hostClockNow, null);
        if (status != MIYU_OK and status != MIYU_ERROR_RTC_UNAVAILABLE) {
            setErrorFromCore(core);
            unloadGame();
            return false;
        }
    }
    if (g.rtc_offset != 0) {
        _ = api.miyu_set_rtc_utc_offset_minutes(core, g.rtc_offset);
    }
    if (api.miyu_set_audio_sample_rate(core, 48000) != MIYU_OK) {
        setErrorFromCore(core);
        unloadGame();
        return false;
    }
    applyHostOptions(core);
    publishInputDescriptors();
    g.rumble = null;
    if (g.env) |env| {
        var iface = RetroRumbleInterface{};
        if (env(RETRO_ENVIRONMENT_GET_RUMBLE_INTERFACE, @ptrCast(&iface))) g.rumble = iface;
    }
    initSensors();
    if (used_bios and g.skip_bios) {
        const budget: u64 = if (g.is_gba) 167772160 else 41943040;
        const status = api.miyu_boot_to_entry(core, budget);
        if (status == MIYU_OK) {
            discardAudio(core);
        } else if (status == MIYU_ERROR_BOOT_TIMEOUT) {
            setMessage("Miyu: BIOS boot timed out; continuing", 180);
        } else {
            setErrorFromCore(core);
        }
    }
    g.width = api.miyu_frame_width(core);
    g.height = api.miyu_frame_height(core);
    g.loaded = true;
    g.low_pass.reset();
    g.frameskip_counter = 0;
    g.lux_button_held = false;
    refreshBuffers(core);
    g.rumble_active = false;
    setupMaps(core);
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
