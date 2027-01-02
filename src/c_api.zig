// SPDX-License-Identifier: MPL-2.0
//! Versioned C ABI: opaque handle lifecycle, ROM/BIOS loading, frame stepping,
//! pixels, keys, PCM audio, saves, battery images, MIYU snapshots (v3; v1/v2 readable), RTC and
//! e-Reader/host-device controls, and logging callbacks. Keep constants and
//! signatures in sync with include/miyu.h and bump the ABI version on
//! incompatible changes. Handles are single-threaded, own ROM/BIOS copies, and
//! lend frame pixels until the next core mutation.
const std = @import("std");
const Core = @import("core.zig").Core;
const Model = @import("core.zig").Model;
const Snapshot = @import("snapshot.zig");
const MapperKind = @import("cartridge/unlicensed.zig").Kind;
const GbMappers = @import("cartridge/mappers.zig");
const SaveKind = @import("gba/save.zig").Kind;
const DmgPalette = @import("gb/video.zig").DmgPalette;
const GbColorPresets = @import("gb/color_presets.zig");
const Cheats = @import("features/cheats/cheats.zig");
const EReaderScan = @import("gba/ereader/scan.zig");
const Png = @import("format/png.zig");
const Log = @import("host/log.zig");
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
const STATUS_INVALID_BIOS: c_int = 10;
const STATUS_RTC_UNAVAILABLE: c_int = 11;
const STATUS_INVALID_RTC_TIME: c_int = 12;
const STATUS_INVALID_RTC_OFFSET: c_int = 13;
const STATUS_INVALID_SAVE_SIZE: c_int = 14;
const STATUS_INVALID_SAVE_KIND: c_int = 15;
const STATUS_SAVE_OVERRIDE: c_int = 16;
const STATUS_INVALID_SAVE_DATA: c_int = 17;
const STATUS_INVALID_STATE: c_int = 18;
const STATUS_EXPECTED_EREADER: c_int = 19;
const STATUS_INVALID_CARD: c_int = 20;
const STATUS_INVALID_PNG: c_int = 21;
const STATUS_UNSUPPORTED_PNG: c_int = 22;
const STATUS_INVALID_REGION: c_int = 23;
const STATUS_IMAGE_TOO_SMALL: c_int = 24;
const STATUS_CARD_QUEUE_FULL: c_int = 25;
const STATUS_INVALID_LOG_LEVEL: c_int = 26;
const STATUS_INVALID_CHEAT: c_int = 27;
const STATUS_BOOT_TIMEOUT: c_int = 28;

const LogCallback = *const fn (
    context: ?*anyopaque,
    level: c_int,
    category: c_int,
    message: [*:0]const u8,
) callconv(.c) void;

/// C host wall-clock callback type: returns Unix seconds for a borrowed context.
const RtcClockFn = *const fn (?*anyopaque) callconv(.c) i64;

/// Forwards a C host-clock callback via Core's `HostClock` context pointer.
/// Stored in Handle (stable address) so copies of HostClock keep a valid context.
const RtcBridge = struct {
    callback: ?RtcClockFn = null,
    context: ?*anyopaque = null,
};

fn rtcHostTrampoline(context: ?*anyopaque) i64 {
    const bridge: *const RtcBridge = @ptrCast(@alignCast(context.?));
    const callback = bridge.callback orelse return 0;
    return callback(bridge.context);
}

pub const Handle = struct {
    core: ?*Core = null,
    rom: ?[]u8 = null,
    firmware: ?[]u8 = null,
    /// MBC6 keeps its 1 MiB external flash off the machine; the handle owns
    /// the buffer (like the CLI) so battery/save images cover it too.
    flash: ?*[GbMappers.flash_size]u8 = null,
    rtc_bridge: RtcBridge = .{},
    log_callback: ?LogCallback = null,
    log_context: ?*anyopaque = null,
    log_level: Log.Level = .info,
    /// Runtime cheat set owned by the handle; host-local (not snapshotted).
    cheats: Cheats = .{},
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
        self.logRecord(.err, logCategoryFor(status), self.last_error[0..n]);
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

    /// Delivers one C callback record, filtered with Logger level semantics.
    /// No callback means silent (the C ABI never writes to stderr by default).
    fn logRecord(self: *Handle, level: Log.Level, category: Log.Category, message: []const u8) void {
        const callback = self.log_callback orelse return;
        if (@backingInt(level) > @backingInt(self.log_level)) return;
        var buffer: [1024]u8 = undefined;
        const n = @min(message.len, buffer.len - 1);
        @memcpy(buffer[0..n], message[0..n]);
        buffer[n] = 0;
        callback(self.log_context, @backingInt(level), @backingInt(category), @ptrCast(&buffer));
    }

    fn logFmt(self: *Handle, level: Log.Level, category: Log.Category, comptime format: []const u8, args: anytype) void {
        if (self.log_callback == null or @backingInt(level) > @backingInt(self.log_level)) return;
        var buffer: [1024]u8 = undefined;
        const message = std.fmt.bufPrint(&buffer, format, args) catch "<log message truncated>";
        self.logRecord(level, category, message);
    }
};

fn replaceCore(h: *Handle, next: *Core, rom: []u8, firmware: ?[]u8, flash: ?*[GbMappers.flash_size]u8) void {
    if (h.core) |old| {
        old.deinit();
        allocator.destroy(old);
    }
    if (h.rom) |old_rom| allocator.free(old_rom);
    if (h.firmware) |old_fw| allocator.free(old_fw);
    if (h.flash) |old_flash| allocator.destroy(old_flash);
    h.core = next;
    h.rom = rom;
    h.firmware = firmware;
    h.flash = flash;
    // A newly loaded machine starts without host cheats; the old core is gone.
    h.cheats = .{};
}

/// Per-instruction step hook for PC-activated cheat sets.
fn cheatStepHook(context: *anyopaque, core: *Core) void {
    const h: *Handle = @ptrCast(@alignCast(context));
    if (h.cheats.matchesPc(core.pc())) h.cheats.apply(core);
}

/// Installs or removes the PC-hook for the handle's cheat set. Frame-applied
/// sets are run from miyu_run_frame instead.
fn bindCheatHook(h: *Handle) void {
    const c = h.core orelse return;
    if (h.cheats.hook_pc != null) {
        c.setStepHook(.{ .context = h, .callback = cheatStepHook });
    } else {
        c.setStepHook(null);
    }
}

const MEM_CONST: u32 = 1 << 0;
const MEM_SYSTEM_RAM: u32 = 1 << 1;
const MEM_VIDEO_RAM: u32 = 1 << 2;
const MEM_SAVE_RAM: u32 = 1 << 3;
const MAX_MEMORY_BLOCKS = 16;

/// C ABI layout matching `miyu_memory_block` in include/miyu.h.
const MemoryBlockC = extern struct {
    ptr: ?[*]const u8 = null,
    start: u32 = 0,
    length: u32 = 0,
    select: u32 = 0,
    flags: u32 = 0,
};

fn addBlock(out: *[MAX_MEMORY_BLOCKS]MemoryBlockC, n: *usize, ptr: [*]const u8, len: usize, start: u32, select: u32, flags: u32) void {
    if (len == 0 or n.* >= out.len) return;
    out[n.*] = .{ .ptr = ptr, .start = start, .length = @intCast(len), .select = select, .flags = flags };
    n.* += 1;
}

fn collectMemoryBlocks(c: *Core, out: *[MAX_MEMORY_BLOCKS]MemoryBlockC) usize {
    var n: usize = 0;
    switch (c.*) {
        .gba => |*m| {
            const bus = &m.bus;
            addBlock(out, &n, @ptrCast(&bus.iwram), bus.iwram.len, 0x03000000, 0xff000000, MEM_SYSTEM_RAM);
            addBlock(out, &n, @ptrCast(&bus.ewram), bus.ewram.len, 0x02000000, 0xff000000, MEM_SYSTEM_RAM);
            addBlock(out, &n, @ptrCast(&bus.vram), bus.vram.len, 0x06000000, 0xff000000, MEM_VIDEO_RAM);
            addBlock(out, &n, @ptrCast(&bus.palette), bus.palette.len, 0x05000000, 0xff000000, MEM_VIDEO_RAM);
            addBlock(out, &n, @ptrCast(&bus.oam), bus.oam.len, 0x07000000, 0xff000000, MEM_VIDEO_RAM);
            addBlock(out, &n, @ptrCast(&bus.io), bus.io.len, 0x04000000, 0, 0);
            if (bus.rom.len != 0) {
                addBlock(out, &n, @ptrCast(bus.rom.ptr), bus.rom.len, 0x08000000, 0, MEM_CONST);
                addBlock(out, &n, @ptrCast(bus.rom.ptr), bus.rom.len, 0x0a000000, 0, MEM_CONST);
                addBlock(out, &n, @ptrCast(bus.rom.ptr), bus.rom.len, 0x0c000000, 0, MEM_CONST);
            }
            if (bus.firmware) |fw| addBlock(out, &n, @ptrCast(fw.ptr), fw.len, 0x00000000, 0, MEM_CONST);
            const save = bus.save.bytes();
            addBlock(out, &n, @ptrCast(save.ptr), save.len, 0x0e000000, 0, MEM_SAVE_RAM);
            return n;
        },
        .gb => |*m| {
            const bus = &m.bus;
            const rom = bus.rom;
            if (rom.len != 0) {
                const lo = @min(rom.len, 0x4000);
                addBlock(out, &n, @ptrCast(rom.ptr), lo, 0x0000, 0, MEM_CONST);
                if (rom.len > 0x4000) {
                    const hi = @min(rom.len - 0x4000, 0x4000);
                    addBlock(out, &n, @ptrCast(rom.ptr + 0x4000), hi, 0x4000, 0, MEM_CONST);
                }
            }
            addBlock(out, &n, @ptrCast(&bus.video.vram[0]), 0x2000, 0x8000, 0, MEM_VIDEO_RAM);
            addBlock(out, &n, @ptrCast(&bus.wram[0]), 0x2000, 0xc000, 0, MEM_SYSTEM_RAM);
            if (bus.cgb_hw) addBlock(out, &n, bus.wram[0x2000..].ptr, 0x6000, 0x10000, 0, MEM_SYSTEM_RAM);
            addBlock(out, &n, @ptrCast(&bus.video.oam), bus.video.oam.len, 0xfe00, 0, MEM_VIDEO_RAM);
            addBlock(out, &n, @ptrCast(&bus.io), 0x80, 0xff00, 0, 0);
            addBlock(out, &n, bus.io[0x80..].ptr, 0x80, 0xff80, 0, MEM_SYSTEM_RAM);
            if (bus.ram_size != 0) {
                addBlock(out, &n, @ptrCast(&bus.sram[0]), @min(bus.ram_size, 0x2000), 0xa000, 0, MEM_SAVE_RAM);
            }
            return n;
        },
    }
}

/// Attaches an erased (0xff) MBC6 flash buffer to a freshly built
/// machine. Other mappers and GBA return null. The caller owns the returned
/// buffer and stores it on the handle so it outlives the Core.
fn attachFlash(next: *Core) error{OutOfMemory}!?*[GbMappers.flash_size]u8 {
    switch (next.*) {
        .gb => |*m| {
            if (m.bus.flashSize() == 0 or m.bus.flash != null) return null;
            const flash = try allocator.create([GbMappers.flash_size]u8);
            @memset(flash, 0xff);
            m.bus.flash = flash;
            return flash;
        },
        .gba => return null,
    }
}

/// Re-applies a host RTC clock after loading a new cart (if configured). Carts
/// without an RTC interface ignore it; the bridge stays installed for later loads.
fn applyHostClock(h: *Handle) void {
    if (h.rtc_bridge.callback == null) return;
    const c = h.core orelse return;
    const clock: Core.RtcHostClock = .{ .context = &h.rtc_bridge, .now = &rtcHostTrampoline };
    c.setRtcHostClock(clock) catch {};
}

fn mapSaveKind(value: c_int) ?SaveKind {
    return switch (value) {
        0 => .auto,
        1 => .none,
        2 => .sram,
        3 => .sram64,
        4 => .flash64,
        5 => .flash128,
        6 => .eeprom512,
        7 => .eeprom8k,
        else => null,
    };
}

fn rtcStatus(err: anyerror) c_int {
    return switch (err) {
        error.RtcUnavailable => STATUS_RTC_UNAVAILABLE,
        error.InvalidRtcTime => STATUS_INVALID_RTC_TIME,
        error.InvalidRtcOffset => STATUS_INVALID_RTC_OFFSET,
        else => STATUS_EMULATION,
    };
}

fn ereaderStatus(err: anyerror) c_int {
    return switch (err) {
        error.ExpectedEReader => STATUS_EXPECTED_EREADER,
        error.InvalidCard => STATUS_INVALID_CARD,
        error.InvalidPng => STATUS_INVALID_PNG,
        error.UnsupportedPng => STATUS_UNSUPPORTED_PNG,
        error.InvalidRegion => STATUS_INVALID_REGION,
        error.ImageTooSmall => STATUS_IMAGE_TOO_SMALL,
        error.InvalidInkPercent => STATUS_INVALID_ARGUMENT,
        error.CardQueueFull => STATUS_CARD_QUEUE_FULL,
        error.OutOfMemory => STATUS_OUT_OF_MEMORY,
        else => STATUS_EMULATION,
    };
}

fn mapLogLevel(value: c_int) ?Log.Level {
    return switch (value) {
        0 => .err,
        1 => .warn,
        2 => .info,
        3 => .debug,
        4 => .trace,
        else => null,
    };
}

fn mapIdleMode(value: c_int) ?Core.IdleMode {
    return switch (value) {
        0 => .auto,
        1 => .known,
        2 => .off,
        else => null,
    };
}
fn logCategoryFor(status: c_int) Log.Category {
    return switch (status) {
        STATUS_INVALID_SAVE_SIZE, STATUS_INVALID_SAVE_KIND, STATUS_SAVE_OVERRIDE, STATUS_INVALID_SAVE_DATA => .save,
        STATUS_RTC_UNAVAILABLE, STATUS_INVALID_RTC_TIME, STATUS_INVALID_RTC_OFFSET => .rtc,
        STATUS_EXPECTED_EREADER, STATUS_INVALID_CARD, STATUS_INVALID_PNG, STATUS_UNSUPPORTED_PNG, STATUS_INVALID_REGION, STATUS_IMAGE_TOO_SMALL, STATUS_CARD_QUEUE_FULL => .ereader,
        STATUS_INVALID_LOG_LEVEL => .system,
        STATUS_INVALID_CHEAT => .cheats,
        else => .core,
    };
}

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

pub export fn miyu_abi_version() callconv(.c) u32 {
    return abi_version;
}

pub export fn miyu_version_string() callconv(.c) [*:0]const u8 {
    return version;
}

pub export fn miyu_status_string(status: c_int) callconv(.c) [*:0]const u8 {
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
        STATUS_INVALID_BIOS => "invalid BIOS",
        STATUS_RTC_UNAVAILABLE => "RTC unavailable",
        STATUS_INVALID_RTC_TIME => "invalid RTC time",
        STATUS_INVALID_RTC_OFFSET => "invalid RTC offset",
        STATUS_INVALID_SAVE_SIZE => "invalid save size",
        STATUS_INVALID_SAVE_KIND => "invalid save kind",
        STATUS_SAVE_OVERRIDE => "save kind cannot change now",
        STATUS_INVALID_SAVE_DATA => "invalid save data",
        STATUS_INVALID_STATE => "invalid state",
        STATUS_EXPECTED_EREADER => "e-Reader not attached",
        STATUS_INVALID_CARD => "invalid e-Reader card",
        STATUS_INVALID_PNG => "invalid PNG",
        STATUS_UNSUPPORTED_PNG => "unsupported PNG",
        STATUS_INVALID_REGION => "invalid scan region",
        STATUS_IMAGE_TOO_SMALL => "image too small",
        STATUS_CARD_QUEUE_FULL => "e-Reader card queue full",
        STATUS_INVALID_LOG_LEVEL => "invalid log level",
        STATUS_INVALID_CHEAT => "invalid cheat code",
        STATUS_BOOT_TIMEOUT => "boot timeout",
        else => "unknown status",
    };
}

pub export fn miyu_create() callconv(.c) ?*Handle {
    const h = allocator.create(Handle) catch return null;
    h.* = .{};
    return h;
}

pub export fn miyu_destroy(core: ?*Handle) callconv(.c) void {
    const h = core orelse return;
    if (h.core) |c| {
        c.deinit();
        allocator.destroy(c);
        h.core = null;
    }
    if (h.rom) |rom| {
        allocator.free(rom);
        h.rom = null;
    }
    if (h.firmware) |fw| {
        allocator.free(fw);
        h.firmware = null;
    }
    if (h.flash) |flash| {
        allocator.destroy(flash);
        h.flash = null;
    }
    allocator.destroy(h);
}

pub export fn miyu_load_rom(
    core: ?*Handle,
    rom_ptr: ?[*]const u8,
    rom_len: usize,
    model_raw: c_int,
    mapper_raw: c_int,
) callconv(.c) c_int {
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
    const flash = attachFlash(next) catch {
        next.deinit();
        allocator.destroy(next);
        allocator.free(rom);
        return h.fail(STATUS_OUT_OF_MEMORY, "out of memory allocating MBC6 flash", .{});
    };
    replaceCore(h, next, rom, null, flash);
    applyHostClock(h);
    h.logFmt(.info, .core, "loaded {d}-byte ROM (model {s})", .{ rom_len, @tagName(model) });
    return STATUS_OK;
}

pub export fn miyu_boot_rom(
    core: ?*Handle,
    rom_ptr: ?[*]const u8,
    rom_len: usize,
    fw_ptr: ?[*]const u8,
    fw_len: usize,
    model_raw: c_int,
    mapper_raw: c_int,
) callconv(.c) c_int {
    const h = core orelse return STATUS_INVALID_ARGUMENT;
    h.clearError();
    const rp = rom_ptr orelse return h.fail(STATUS_INVALID_ARGUMENT, "ROM pointer is null", .{});
    if (rom_len == 0) return h.fail(STATUS_INVALID_ARGUMENT, "ROM is empty", .{});
    const fp = fw_ptr orelse return h.fail(STATUS_INVALID_BIOS, "firmware pointer is null", .{});
    if (fw_len == 0) return h.fail(STATUS_INVALID_BIOS, "firmware is empty", .{});
    const model = mapModel(model_raw) orelse return h.fail(STATUS_INVALID_MODEL, "invalid model id {d}", .{model_raw});
    const mapper: ?MapperKind = if (mapper_raw == 0) null else mapMapper(mapper_raw) orelse return h.fail(STATUS_INVALID_MAPPER, "invalid mapper id {d}", .{mapper_raw});
    const rom = allocator.dupe(u8, rp[0..rom_len]) catch return h.fail(STATUS_OUT_OF_MEMORY, "out of memory copying ROM", .{});
    const firmware = allocator.dupe(u8, fp[0..fw_len]) catch {
        allocator.free(rom);
        return h.fail(STATUS_OUT_OF_MEMORY, "out of memory copying firmware", .{});
    };
    const next = allocator.create(Core) catch {
        allocator.free(rom);
        allocator.free(firmware);
        return h.fail(STATUS_OUT_OF_MEMORY, "out of memory allocating core", .{});
    };
    next.bootIntoWithMbc(model, rom, firmware, mapper, null) catch |err| {
        allocator.destroy(next);
        allocator.free(rom);
        allocator.free(firmware);
        const status: c_int = switch (err) {
            error.InvalidMapper => STATUS_INVALID_MAPPER,
            error.InvalidBiosSize => STATUS_INVALID_BIOS,
            else => STATUS_INVALID_ROM,
        };
        return h.fail(status, "boot ROM failed: {s}", .{@errorName(err)});
    };
    const flash = attachFlash(next) catch {
        next.deinit();
        allocator.destroy(next);
        allocator.free(rom);
        allocator.free(firmware);
        return h.fail(STATUS_OUT_OF_MEMORY, "out of memory allocating MBC6 flash", .{});
    };
    replaceCore(h, next, rom, firmware, flash);
    applyHostClock(h);
    h.logFmt(.info, .core, "booted {d}-byte ROM with {d}-byte firmware (model {s})", .{ rom_len, fw_len, @tagName(model) });
    return STATUS_OK;
}

pub export fn miyu_reset(core: ?*Handle, unix_seconds: i64) callconv(.c) c_int {
    const h = core orelse return STATUS_INVALID_ARGUMENT;
    h.clearError();
    const c = h.requireCore() orelse return h.fail(STATUS_NOT_LOADED, "no ROM loaded", .{});
    c.reset(allocator, unix_seconds) catch |err| {
        // `Core.reset` allocates its save image before rebuilding the machine;
        // report an allocation failure with the dedicated status like every
        // other allocating export instead of mislabelling it as emulation.
        if (err == error.OutOfMemory) return h.fail(STATUS_OUT_OF_MEMORY, "reset failed: {s}", .{@errorName(err)});
        return h.fail(STATUS_EMULATION, "reset failed: {s}", .{@errorName(err)});
    };
    bindCheatHook(h);
    return STATUS_OK;
}

pub export fn miyu_run_frame(core: ?*Handle) callconv(.c) c_int {
    const h = core orelse return STATUS_INVALID_ARGUMENT;
    h.clearError();
    const c = h.requireCore() orelse return h.fail(STATUS_NOT_LOADED, "no ROM loaded", .{});
    if (h.cheats.count != 0 and h.cheats.hook_pc == null) h.cheats.apply(c);
    _ = c.runFrame() catch |err| return h.fail(STATUS_EMULATION, "run frame failed: {s}", .{@errorName(err)});
    return STATUS_OK;
}

pub export fn miyu_frame_width(core: ?*const Handle) callconv(.c) u32 {
    const h = core orelse return 0;
    const c = h.core orelse return 0;
    return c.frame().width;
}

pub export fn miyu_frame_height(core: ?*const Handle) callconv(.c) u32 {
    const h = core orelse return 0;
    const c = h.core orelse return 0;
    return c.frame().height;
}

pub export fn miyu_frame_bgr555(core: ?*const Handle) callconv(.c) ?[*]const u16 {
    const h = core orelse return null;
    const c = h.core orelse return null;
    return c.frame().pixels.ptr;
}

pub export fn miyu_frame_rgb24(core: ?*Handle, out: ?[*]u8, out_len: usize) callconv(.c) c_int {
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

pub export fn miyu_set_keys(core: ?*Handle, keys: u16) callconv(.c) c_int {
    const h = core orelse return STATUS_INVALID_ARGUMENT;
    h.clearError();
    const c = h.requireCore() orelse return h.fail(STATUS_NOT_LOADED, "no ROM loaded", .{});
    c.setKeys(keys);
    return STATUS_OK;
}

pub export fn miyu_get_keys(core: ?*const Handle) callconv(.c) u16 {
    const h = core orelse return 0;
    const c = h.core orelse return 0;
    return c.keys();
}

pub export fn miyu_audio_sample_rate(core: ?*const Handle) callconv(.c) u32 {
    const h = core orelse return 0;
    const c = h.core orelse return 0;
    return c.audioSampleRate();
}

pub export fn miyu_set_audio_sample_rate(core: ?*Handle, rate: u32) callconv(.c) c_int {
    const h = core orelse return STATUS_INVALID_ARGUMENT;
    h.clearError();
    const c = h.requireCore() orelse return h.fail(STATUS_NOT_LOADED, "no ROM loaded", .{});
    c.setAudioSampleRate(rate) catch |err| switch (err) {
        error.InvalidSampleRate => return h.fail(STATUS_INVALID_SAMPLE_RATE, "invalid sample rate {d}", .{rate}),
    };
    return STATUS_OK;
}

pub export fn miyu_drain_audio(core: ?*Handle, out: ?[*]i16, frames: usize) callconv(.c) usize {
    const h = core orelse return 0;
    h.clearError();
    if (frames == 0) return 0;
    const c = h.requireCore() orelse return 0;
    const ptr = out orelse {
        _ = h.setError(STATUS_INVALID_ARGUMENT, "audio buffer is null");
        return 0;
    };
    // The C contract only promises an `int16_t *`, while `Core.drainAudio`
    // writes stereo pairs. A buffer aligned for `[2]i16` can be drained into
    // directly (the common case); other pointers go through an aligned stack
    // chunk, copied out as two i16 loads/stores per stereo frame.
    const frame_align = @alignOf([2]i16);
    if (@intFromPtr(ptr) % frame_align == 0) {
        const aligned: [*][2]i16 = @ptrCast(@alignCast(ptr));
        return c.drainAudio(aligned[0..frames]);
    }
    var scratch: [256][2]i16 = undefined;
    var total: usize = 0;
    while (total < frames) {
        const want = @min(frames - total, scratch.len);
        const got = c.drainAudio(scratch[0..want]);
        if (got == 0) break;
        for (0..got) |i| {
            ptr[(total + i) * 2] = scratch[i][0];
            ptr[(total + i) * 2 + 1] = scratch[i][1];
        }
        total += got;
        if (got < want) break;
    }
    return total;
}

pub export fn miyu_set_save_kind(core: ?*Handle, kind_raw: c_int) callconv(.c) c_int {
    const h = core orelse return STATUS_INVALID_ARGUMENT;
    h.clearError();
    const kind = mapSaveKind(kind_raw) orelse return h.fail(STATUS_INVALID_SAVE_KIND, "invalid save kind id {d}", .{kind_raw});
    const c = h.requireCore() orelse return h.fail(STATUS_NOT_LOADED, "no ROM loaded", .{});
    c.setSaveKind(kind) catch |err| switch (err) {
        error.InvalidSaveOverride => return h.fail(STATUS_SAVE_OVERRIDE, "save kind cannot change after stepping or for GB", .{}),
    };
    return STATUS_OK;
}

pub export fn miyu_battery_size(core: ?*const Handle) callconv(.c) usize {
    const h = core orelse return 0;
    const c = h.core orelse return 0;
    return c.batterySize();
}

/// Live battery pointer when the raw battery is contiguous: all GBA save kinds
/// and GB carts whose battery is only cartridge SRAM (everything except MBC6
/// with its separate 1 MiB external flash). Valid until the handle is destroyed
/// or reloaded; length is batterySize(). Returns null when unloaded, when the
/// battery is empty, or when it spans separate SRAM and flash buffers (GB MBC6).
pub export fn miyu_battery_ptr(core: ?*Handle) callconv(.c) ?[*]u8 {
    const h = core orelse return null;
    const c = h.core orelse return null;
    if (c.batterySize() == 0) return null;
    return switch (c.*) {
        .gba => c.batteryPtr(),
        // GB cartridge SRAM is an inline contiguous array in the machine; its
        // raw battery image is exactly sram[0..ram_size] unless MBC6 appends
        // its separate flash buffer after it.
        .gb => |*m| if (m.bus.flashSize() == 0) m.bus.sram[0..].ptr else null,
    };
}

pub export fn miyu_save_size(core: ?*const Handle) callconv(.c) usize {
    const h = core orelse return 0;
    const c = h.core orelse return 0;
    return c.saveSize();
}

pub export fn miyu_read_battery(core: ?*Handle, out: ?[*]u8, out_len: usize) callconv(.c) c_int {
    const h = core orelse return STATUS_INVALID_ARGUMENT;
    h.clearError();
    const c = h.requireCore() orelse return h.fail(STATUS_NOT_LOADED, "no ROM loaded", .{});
    const ptr = out orelse return h.fail(STATUS_INVALID_ARGUMENT, "battery buffer is null", .{});
    const need = c.batterySize();
    if (out_len != need) return h.fail(STATUS_INVALID_SAVE_SIZE, "battery buffer needs {d} bytes", .{need});
    c.readBattery(ptr[0..need]) catch |err| {
        if (err == error.InvalidSaveSize) return h.fail(STATUS_INVALID_SAVE_SIZE, "battery buffer needs {d} bytes", .{need});
        return h.fail(STATUS_EMULATION, "read battery failed: {s}", .{@errorName(err)});
    };
    return STATUS_OK;
}

pub export fn miyu_write_battery(core: ?*Handle, data: ?[*]const u8, data_len: usize) callconv(.c) c_int {
    const h = core orelse return STATUS_INVALID_ARGUMENT;
    h.clearError();
    const c = h.requireCore() orelse return h.fail(STATUS_NOT_LOADED, "no ROM loaded", .{});
    const ptr = data orelse return h.fail(STATUS_INVALID_ARGUMENT, "battery data is null", .{});
    const need = c.batterySize();
    if (data_len != need) return h.fail(STATUS_INVALID_SAVE_SIZE, "battery data needs {d} bytes", .{need});
    c.writeBattery(ptr[0..need]) catch |err| {
        if (err == error.InvalidSaveSize) return h.fail(STATUS_INVALID_SAVE_SIZE, "battery data needs {d} bytes", .{need});
        return h.fail(STATUS_EMULATION, "write battery failed: {s}", .{@errorName(err)});
    };
    return STATUS_OK;
}

pub export fn miyu_write_save(core: ?*Handle, out: ?[*]u8, out_len: usize, unix_seconds: i64) callconv(.c) c_int {
    const h = core orelse return STATUS_INVALID_ARGUMENT;
    h.clearError();
    const c = h.requireCore() orelse return h.fail(STATUS_NOT_LOADED, "no ROM loaded", .{});
    const ptr = out orelse return h.fail(STATUS_INVALID_ARGUMENT, "save buffer is null", .{});
    const need = c.saveSize();
    if (out_len != need) return h.fail(STATUS_INVALID_SAVE_SIZE, "save buffer needs {d} bytes", .{need});
    c.writeSave(ptr[0..need], unix_seconds) catch |err| {
        if (err == error.InvalidSaveSize) return h.fail(STATUS_INVALID_SAVE_SIZE, "save buffer needs {d} bytes", .{need});
        if (err == error.MissingFlashBuffer) return h.fail(STATUS_EMULATION, "write save failed: {s}", .{@errorName(err)});
        return h.fail(STATUS_INVALID_SAVE_DATA, "write save failed: {s}", .{@errorName(err)});
    };
    return STATUS_OK;
}

pub export fn miyu_load_save(core: ?*Handle, data: ?[*]const u8, data_len: usize, unix_seconds: i64) callconv(.c) c_int {
    const h = core orelse return STATUS_INVALID_ARGUMENT;
    h.clearError();
    const c = h.requireCore() orelse return h.fail(STATUS_NOT_LOADED, "no ROM loaded", .{});
    const ptr = data orelse return h.fail(STATUS_INVALID_ARGUMENT, "save data is null", .{});
    if (data_len == 0) return h.fail(STATUS_INVALID_SAVE_SIZE, "save data is empty", .{});
    c.loadSave(ptr[0..data_len], unix_seconds) catch |err| {
        if (err == error.OutOfMemory) return h.fail(STATUS_OUT_OF_MEMORY, "load save failed: {s}", .{@errorName(err)});
        if (err == error.InvalidSaveSize) return h.fail(STATUS_INVALID_SAVE_SIZE, "load save failed: {s}", .{@errorName(err)});
        if (err == error.MissingFlashBuffer) return h.fail(STATUS_EMULATION, "load save failed: {s}", .{@errorName(err)});
        return h.fail(STATUS_INVALID_SAVE_DATA, "load save failed: {s}", .{@errorName(err)});
    };
    return STATUS_OK;
}

pub export fn miyu_save_state(core: ?*Handle, out: ?[*]u8, out_capacity: usize, out_len: ?*usize) callconv(.c) c_int {
    const h = core orelse return STATUS_INVALID_ARGUMENT;
    h.clearError();
    const len_ptr = out_len orelse return h.fail(STATUS_INVALID_ARGUMENT, "out_len is null", .{});
    const c = h.requireCore() orelse return h.fail(STATUS_NOT_LOADED, "no ROM loaded", .{});
    // Size queries and short buffers only need the exact wire length: count
    // the fields without serializing or hashing (the query used to encode the
    // whole snapshot, hash it, then discard it).
    const needed = Snapshot.encodedLen(c) catch |err| {
        if (err == error.OutOfMemory) return h.fail(STATUS_OUT_OF_MEMORY, "save state failed: {s}", .{@errorName(err)});
        return h.fail(STATUS_EMULATION, "save state failed: {s}", .{@errorName(err)});
    };
    len_ptr.* = needed;
    if (out == null or out_capacity < needed) return h.fail(STATUS_BUFFER_TOO_SMALL, "state buffer needs {d} bytes", .{needed});
    // Encode directly into the caller's buffer: no temporary snapshot or copy.
    const written = Snapshot.encodeInto(c, out.?[0..out_capacity]) catch |err| {
        if (err == error.OutOfMemory) return h.fail(STATUS_OUT_OF_MEMORY, "save state failed: {s}", .{@errorName(err)});
        return h.fail(STATUS_EMULATION, "save state failed: {s}", .{@errorName(err)});
    };
    len_ptr.* = written.len;
    return STATUS_OK;
}

pub export fn miyu_load_state(core: ?*Handle, data: ?[*]const u8, data_len: usize) callconv(.c) c_int {
    const h = core orelse return STATUS_INVALID_ARGUMENT;
    h.clearError();
    const c = h.requireCore() orelse return h.fail(STATUS_NOT_LOADED, "no ROM loaded", .{});
    const ptr = data orelse return h.fail(STATUS_INVALID_ARGUMENT, "state data is null", .{});
    if (data_len == 0) return h.fail(STATUS_INVALID_STATE, "state data is empty", .{});
    c.loadState(allocator, ptr[0..data_len]) catch |err| {
        if (err == error.OutOfMemory) return h.fail(STATUS_OUT_OF_MEMORY, "load state failed: {s}", .{@errorName(err)});
        return h.fail(STATUS_INVALID_STATE, "load state failed: {s}", .{@errorName(err)});
    };
    h.logFmt(.info, .core, "restored snapshot ({d} bytes)", .{data_len});
    return STATUS_OK;
}

pub export fn miyu_set_rtc_time(core: ?*Handle, unix_seconds: i64) callconv(.c) c_int {
    const h = core orelse return STATUS_INVALID_ARGUMENT;
    h.clearError();
    const c = h.requireCore() orelse return h.fail(STATUS_NOT_LOADED, "no ROM loaded", .{});
    c.setRtcTime(unix_seconds) catch |err| return h.fail(rtcStatus(err), "set RTC time failed: {s}", .{@errorName(err)});
    return STATUS_OK;
}

pub export fn miyu_set_rtc_utc_offset_minutes(core: ?*Handle, minutes: i32) callconv(.c) c_int {
    const h = core orelse return STATUS_INVALID_ARGUMENT;
    h.clearError();
    const c = h.requireCore() orelse return h.fail(STATUS_NOT_LOADED, "no ROM loaded", .{});
    c.setRtcUtcOffsetMinutes(minutes) catch |err| return h.fail(rtcStatus(err), "set RTC offset failed: {s}", .{@errorName(err)});
    return STATUS_OK;
}

pub export fn miyu_set_rtc_host_clock(
    core: ?*Handle,
    clock: ?RtcClockFn,
    context: ?*anyopaque,
) callconv(.c) c_int {
    const h = core orelse return STATUS_INVALID_ARGUMENT;
    h.clearError();
    const c = h.requireCore() orelse return h.fail(STATUS_NOT_LOADED, "no ROM loaded", .{});
    if (clock) |callback| {
        const previous = h.rtc_bridge;
        h.rtc_bridge = .{ .callback = callback, .context = context };
        const host: Core.RtcHostClock = .{ .context = &h.rtc_bridge, .now = &rtcHostTrampoline };
        c.setRtcHostClock(host) catch |err| {
            h.rtc_bridge = previous;
            return h.fail(rtcStatus(err), "set RTC host clock failed: {s}", .{@errorName(err)});
        };
    } else {
        c.setRtcHostClock(null) catch |err| return h.fail(rtcStatus(err), "clear RTC host clock failed: {s}", .{@errorName(err)});
        h.rtc_bridge = .{};
    }
    return STATUS_OK;
}

pub export fn miyu_queue_ereader_card(core: ?*Handle, data: ?[*]const u8, data_len: usize) callconv(.c) c_int {
    const h = core orelse return STATUS_INVALID_ARGUMENT;
    h.clearError();
    const c = h.requireCore() orelse return h.fail(STATUS_NOT_LOADED, "no ROM loaded", .{});
    const ptr = data orelse return h.fail(STATUS_INVALID_ARGUMENT, "card data is null", .{});
    c.queueEreaderCard(ptr[0..data_len]) catch |err| return h.fail(ereaderStatus(err), "queue e-Reader card failed: {s}", .{@errorName(err)});
    return STATUS_OK;
}

const EReaderScanOptionsC = extern struct {
    region_x: u32 = 0,
    region_y: u32 = 0,
    region_width: u32 = 0,
    region_height: u32 = 0,
    threshold: u32 = 0,
    ink_percent: u32 = 0,
};

pub export fn miyu_queue_ereader_png(
    core: ?*Handle,
    png: ?[*]const u8,
    png_len: usize,
    options: ?*const EReaderScanOptionsC,
) callconv(.c) c_int {
    const h = core orelse return STATUS_INVALID_ARGUMENT;
    h.clearError();
    const c = h.requireCore() orelse return h.fail(STATUS_NOT_LOADED, "no ROM loaded", .{});
    const ptr = png orelse return h.fail(STATUS_INVALID_ARGUMENT, "PNG data is null", .{});
    if (png_len == 0) return h.fail(STATUS_INVALID_PNG, "PNG data is empty", .{});
    const scan_options: EReaderScan.Options = if (options) |o| blk: {
        if (o.threshold > 255) return h.fail(STATUS_INVALID_ARGUMENT, "threshold must be 0..255", .{});
        if (o.ink_percent > 100) return h.fail(STATUS_INVALID_ARGUMENT, "ink_percent must be 0..100", .{});
        const whole_image = o.region_x == 0 and o.region_y == 0 and o.region_width == 0 and o.region_height == 0;
        break :blk .{
            .region = if (whole_image) null else .{ .x = o.region_x, .y = o.region_y, .width = o.region_width, .height = o.region_height },
            .threshold = if (o.threshold == 0) 128 else @intCast(o.threshold),
            .ink_percent = if (o.ink_percent == 0) 50 else @intCast(o.ink_percent),
        };
    } else .{};
    c.queueEreaderPng(allocator, ptr[0..png_len], scan_options) catch |err| return h.fail(ereaderStatus(err), "queue e-Reader PNG failed: {s}", .{@errorName(err)});
    return STATUS_OK;
}

pub export fn miyu_set_tilt(core: ?*Handle, x: u16, y: u16) callconv(.c) c_int {
    const h = core orelse return STATUS_INVALID_ARGUMENT;
    h.clearError();
    const c = h.requireCore() orelse return h.fail(STATUS_NOT_LOADED, "no ROM loaded", .{});
    c.setTilt(x, y);
    return STATUS_OK;
}

pub export fn miyu_set_gyro(core: ?*Handle, rate: u16) callconv(.c) c_int {
    const h = core orelse return STATUS_INVALID_ARGUMENT;
    h.clearError();
    const c = h.requireCore() orelse return h.fail(STATUS_NOT_LOADED, "no ROM loaded", .{});
    c.setGyro(rate);
    return STATUS_OK;
}

pub export fn miyu_set_solar(core: ?*Handle, light: u8) callconv(.c) c_int {
    const h = core orelse return STATUS_INVALID_ARGUMENT;
    h.clearError();
    const c = h.requireCore() orelse return h.fail(STATUS_NOT_LOADED, "no ROM loaded", .{});
    c.setSolar(light);
    return STATUS_OK;
}

pub export fn miyu_rumble(core: ?*const Handle) callconv(.c) c_int {
    const h = core orelse return 0;
    const c = h.core orelse return 0;
    return if (c.rumble()) 1 else 0;
}

pub export fn miyu_set_sgb_border(core: ?*Handle, enabled: c_int) callconv(.c) c_int {
    const h = core orelse return STATUS_INVALID_ARGUMENT;
    h.clearError();
    const c = h.requireCore() orelse return h.fail(STATUS_NOT_LOADED, "no ROM loaded", .{});
    c.setSgbBorder(enabled != 0);
    return STATUS_OK;
}

pub export fn miyu_set_dmg_palette(core: ?*Handle, colors: ?[*]const u16) callconv(.c) c_int {
    const h = core orelse return STATUS_INVALID_ARGUMENT;
    h.clearError();
    const c = h.requireCore() orelse return h.fail(STATUS_NOT_LOADED, "no ROM loaded", .{});
    const ptr = colors orelse return h.fail(STATUS_INVALID_ARGUMENT, "palette pointer is null", .{});
    const palette: DmgPalette = ptr[0..4].*;
    c.setDmgPalette(palette) catch |err| {
        if (err == error.InvalidModel) return h.fail(STATUS_INVALID_MODEL, "DMG palette requires a GB-family machine", .{});
        return h.fail(STATUS_EMULATION, "set DMG palette failed: {s}", .{@errorName(err)});
    };
    return STATUS_OK;
}

pub export fn miyu_cheat_clear(core: ?*Handle) callconv(.c) c_int {
    const h = core orelse return STATUS_INVALID_ARGUMENT;
    h.clearError();
    h.cheats = .{};
    bindCheatHook(h);
    return STATUS_OK;
}

pub export fn miyu_cheat_add(core: ?*Handle, code_ptr: ?[*:0]const u8) callconv(.c) c_int {
    const h = core orelse return STATUS_INVALID_ARGUMENT;
    h.clearError();
    _ = h.requireCore() orelse return h.fail(STATUS_NOT_LOADED, "no ROM loaded", .{});
    const code = code_ptr orelse return h.fail(STATUS_INVALID_ARGUMENT, "cheat code is null", .{});
    const text = std.mem.span(code);
    if (text.len == 0) return h.fail(STATUS_INVALID_CHEAT, "cheat code is empty", .{});
    const tmp = allocator.create(Cheats) catch return h.fail(STATUS_OUT_OF_MEMORY, "out of memory parsing cheat", .{});
    defer allocator.destroy(tmp);
    tmp.* = .{};
    var lines = std.mem.tokenizeAny(u8, text, "\r\n");
    var any = false;
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t");
        if (line.len == 0) continue;
        tmp.addAuto(line) catch |err| {
            return h.fail(STATUS_INVALID_CHEAT, "cheat decode failed: {s}", .{@errorName(err)});
        };
        any = true;
    }
    if (!any) return h.fail(STATUS_INVALID_CHEAT, "cheat code has no lines", .{});
    if (!tmp.complete()) return h.fail(STATUS_INVALID_CHEAT, "incomplete multi-line cheat code", .{});
    if (tmp.hasRomPatches()) return h.fail(STATUS_INVALID_CHEAT, "static ROM-patch cheats must be applied before load", .{});
    h.cheats.appendSet(tmp) catch |err| {
        return h.fail(STATUS_INVALID_CHEAT, "cheat set rejected: {s}", .{@errorName(err)});
    };
    bindCheatHook(h);
    return STATUS_OK;
}

pub export fn miyu_memory_block_count(core: ?*const Handle) callconv(.c) usize {
    const h = core orelse return 0;
    const c = h.core orelse return 0;
    var blocks: [MAX_MEMORY_BLOCKS]MemoryBlockC = undefined;
    return collectMemoryBlocks(c, &blocks);
}

pub export fn miyu_memory_block_get(core: ?*const Handle, index: usize, out: ?*MemoryBlockC) callconv(.c) c_int {
    const h: *Handle = @constCast(core orelse return STATUS_INVALID_ARGUMENT);
    h.clearError();
    const c = h.core orelse return h.fail(STATUS_NOT_LOADED, "no ROM loaded", .{});
    const dst = out orelse return h.fail(STATUS_INVALID_ARGUMENT, "memory block output is null", .{});
    var blocks: [MAX_MEMORY_BLOCKS]MemoryBlockC = undefined;
    const n = collectMemoryBlocks(c, &blocks);
    if (index >= n) return h.fail(STATUS_INVALID_ARGUMENT, "memory block index {d} out of range", .{index});
    dst.* = blocks[index];
    return STATUS_OK;
}

pub export fn miyu_boot_to_entry(core: ?*Handle, max_cycles: u64) callconv(.c) c_int {
    const h = core orelse return STATUS_INVALID_ARGUMENT;
    h.clearError();
    const c = h.requireCore() orelse return h.fail(STATUS_NOT_LOADED, "no ROM loaded", .{});
    var elapsed: u64 = 0;
    while (true) {
        const done = switch (c.*) {
            .gba => |*m| m.cpu.r[15] == 0x08000000,
            .gb => |*m| m.cpu.pc == 0x100 and m.bus.boot == null,
        };
        if (done) return STATUS_OK;
        if (elapsed >= max_cycles) break;
        const cycles = c.step() catch |err| return h.fail(STATUS_EMULATION, "boot step failed: {s}", .{@errorName(err)});
        elapsed += cycles;
    }
    return h.fail(STATUS_BOOT_TIMEOUT, "boot did not reach entry within {d} cycles", .{max_cycles});
}

pub export fn miyu_set_gbp_detection(core: ?*Handle, enabled: c_int) callconv(.c) c_int {
    const h = core orelse return STATUS_INVALID_ARGUMENT;
    h.clearError();
    const c = h.requireCore() orelse return h.fail(STATUS_NOT_LOADED, "no ROM loaded", .{});
    c.setGbpDetection(enabled != 0);
    return STATUS_OK;
}

pub export fn miyu_set_idle_optimization(core: ?*Handle, mode_raw: c_int) callconv(.c) c_int {
    const h = core orelse return STATUS_INVALID_ARGUMENT;
    h.clearError();
    const c = h.requireCore() orelse return h.fail(STATUS_NOT_LOADED, "no ROM loaded", .{});
    const mode = mapIdleMode(mode_raw) orelse return h.fail(STATUS_INVALID_ARGUMENT, "invalid idle mode {d}", .{mode_raw});
    c.setIdleOptimization(mode);
    return STATUS_OK;
}

pub export fn miyu_set_allow_opposing_directions(core: ?*Handle, enabled: c_int) callconv(.c) c_int {
    const h = core orelse return STATUS_INVALID_ARGUMENT;
    h.clearError();
    const c = h.requireCore() orelse return h.fail(STATUS_NOT_LOADED, "no ROM loaded", .{});
    c.setAllowOpposingDirections(enabled != 0);
    return STATUS_OK;
}

pub export fn miyu_gb_palette_count() callconv(.c) usize {
    return GbColorPresets.presets.len;
}

pub export fn miyu_gb_palette_name(index: usize) callconv(.c) ?[*:0]const u8 {
    if (index >= GbColorPresets.presets.len) return null;
    return @ptrCast(GbColorPresets.presets[index].name.ptr);
}

pub export fn miyu_set_gb_palette(core: ?*Handle, name_ptr: ?[*:0]const u8) callconv(.c) c_int {
    const h = core orelse return STATUS_INVALID_ARGUMENT;
    h.clearError();
    const c = h.requireCore() orelse return h.fail(STATUS_NOT_LOADED, "no ROM loaded", .{});
    const name_z = name_ptr orelse return h.fail(STATUS_INVALID_ARGUMENT, "palette name is null", .{});
    const name = std.mem.span(name_z);
    c.setDmgColorsByName(name) catch |err| {
        if (err == error.InvalidPalette) return h.fail(STATUS_INVALID_ARGUMENT, "unknown GB palette: {s}", .{name});
        if (err == error.InvalidModel) return h.fail(STATUS_INVALID_MODEL, "GB palette requires a GB-family machine", .{});
        return h.fail(STATUS_EMULATION, "set GB palette failed: {s}", .{@errorName(err)});
    };
    return STATUS_OK;
}

pub export fn miyu_set_log_callback(core: ?*Handle, callback: ?LogCallback, context: ?*anyopaque) callconv(.c) c_int {
    const h = core orelse return STATUS_INVALID_ARGUMENT;
    h.clearError();
    h.log_callback = callback;
    h.log_context = if (callback != null) context else null;
    return STATUS_OK;
}

pub export fn miyu_set_log_level(core: ?*Handle, level_raw: c_int) callconv(.c) c_int {
    const h = core orelse return STATUS_INVALID_ARGUMENT;
    h.clearError();
    const level = mapLogLevel(level_raw) orelse return h.fail(STATUS_INVALID_LOG_LEVEL, "invalid log level id {d}", .{level_raw});
    h.log_level = level;
    return STATUS_OK;
}

pub export fn miyu_last_error(core: ?*const Handle) callconv(.c) [*:0]const u8 {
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

fn testBatteryRom() [0x8000]u8 {
    var rom = testRom();
    rom[0x147] = 0x03; // MBC1 + RAM + battery
    rom[0x149] = 0x02; // 8 KiB RAM
    return rom;
}

fn testMbc3Rom() [0x8000]u8 {
    var rom = testRom();
    rom[0x147] = 0x10; // MBC3 + timer + RAM + battery
    rom[0x149] = 0x02;
    return rom;
}

fn testGbaRtcRom() [0x200]u8 {
    var rom: [0x200]u8 = @splat(0);
    @memcpy(rom[0x100..0x108], "SIIRTC_V");
    rom[0] = 0xfe; // B self (ARM branch)
    rom[1] = 0xff;
    rom[2] = 0xff;
    rom[3] = 0xea;
    return rom;
}

fn testEreaderRom() [0x200]u8 {
    var rom: [0x200]u8 = @splat(0);
    rom[0xac..0xb0].* = "PEAJ".*;
    rom[0] = 0xfe; // B self
    rom[1] = 0xff;
    rom[2] = 0xff;
    rom[3] = 0xea;
    return rom;
}

const TestLogCollector = struct {
    const Event = struct {
        level: c_int = 0,
        category: c_int = 0,
        message: [192]u8 = @splat(0),
        len: usize = 0,
    };
    events: [16]Event = @splat(.{}),
    count: usize = 0,

    fn callback(context: ?*anyopaque, level: c_int, category: c_int, message: [*:0]const u8) callconv(.c) void {
        const self: *TestLogCollector = @ptrCast(@alignCast(context.?));
        if (self.count >= self.events.len) return;
        const payload = std.mem.span(message);
        const n = @min(payload.len, self.events[self.count].message.len);
        @memcpy(self.events[self.count].message[0..n], payload[0..n]);
        self.events[self.count].len = n;
        self.events[self.count].level = level;
        self.events[self.count].category = category;
        self.count += 1;
    }

    fn text(self: *const TestLogCollector, index: usize) []const u8 {
        return self.events[index].message[0..self.events[index].len];
    }
};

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
    inline for (0..8) |value| {
        try testing.expect(mapSaveKind(@intCast(value)) != null);
    }
    try testing.expect(mapSaveKind(-1) == null and mapSaveKind(8) == null);
    try testing.expectEqualStrings("invalid BIOS", std.mem.span(miyu_status_string(STATUS_INVALID_BIOS)));
    try testing.expectEqualStrings("RTC unavailable", std.mem.span(miyu_status_string(STATUS_RTC_UNAVAILABLE)));
    try testing.expectEqualStrings("invalid state", std.mem.span(miyu_status_string(STATUS_INVALID_STATE)));
    try testing.expectEqualStrings("invalid log level", std.mem.span(miyu_status_string(STATUS_INVALID_LOG_LEVEL)));
    inline for (0..5) |value| {
        try testing.expect(mapLogLevel(@intCast(value)) != null);
    }
    try testing.expect(mapLogLevel(-1) == null and mapLogLevel(5) == null);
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
    // A zero-frame drain still clears a previous error; a NULL buffer reports one.
    try testing.expectEqual(@as(c_int, STATUS_INVALID_SAMPLE_RATE), miyu_set_audio_sample_rate(h, 100));
    try testing.expect(miyu_last_error(h)[0] != 0);
    try testing.expectEqual(@as(usize, 0), miyu_drain_audio(h, @ptrCast(&audio), 0));
    try testing.expectEqual(@as(usize, 0), std.mem.len(miyu_last_error(h)));
    try testing.expectEqual(@as(usize, 0), miyu_drain_audio(h, null, 1));
    try testing.expect(miyu_last_error(h)[0] != 0);
    try testing.expectEqual(@as(c_int, STATUS_OK), miyu_reset(h, 0));
    try testing.expectEqual(@as(c_int, STATUS_OK), miyu_run_frame(h));
    // C only promises int16_t alignment. A 2-byte-aligned output buffer must
    // still drain correctly without a 4-byte-alignment trap.
    var unaligned: [1027]i16 = undefined;
    const unaligned_ptr: [*]i16 = @ptrCast(&unaligned[1]);
    try testing.expect(miyu_drain_audio(h, unaligned_ptr, 64) <= 64);
    // An aligned C buffer drains directly into the caller's storage.
    var aligned_audio: [1027][2]i16 = undefined;
    try testing.expectEqual(@as(c_int, STATUS_OK), miyu_run_frame(h));
    const aligned_drained = miyu_drain_audio(h, @ptrCast(&aligned_audio), aligned_audio.len);
    try testing.expect(aligned_drained <= aligned_audio.len);
    // A failed reload must leave the previously loaded machine runnable.
    try testing.expectEqual(@as(c_int, STATUS_INVALID_MODEL), miyu_load_rom(h, &rom, rom.len, 99, 0));
    try testing.expectEqual(@as(c_int, STATUS_OK), miyu_run_frame(h));
    try testing.expectEqual(@as(usize, 0), std.mem.len(miyu_last_error(h)));
    miyu_destroy(null);
}

test "C ABI BIOS boot, save kinds and battery images" {
    const h = miyu_create() orelse return error.OutOfMemory;
    defer miyu_destroy(h);
    var battery_rom = testBatteryRom();
    var bios: [256]u8 = @splat(0);
    try testing.expectEqual(@as(usize, 0), miyu_battery_size(h));
    try testing.expectEqual(@as(usize, 0), miyu_save_size(h));
    try testing.expectEqual(@as(c_int, STATUS_NOT_LOADED), miyu_set_rtc_time(h, 946684800));
    try testing.expectEqual(@as(c_int, STATUS_NOT_LOADED), miyu_set_save_kind(h, 2));

    // Boot from a custom 256-byte GB firmware; reset keeps using it.
    try testing.expectEqual(@as(c_int, STATUS_OK), miyu_boot_rom(h, &battery_rom, battery_rom.len, &bios, bios.len, 1, 0));
    try testing.expectEqual(@as(u32, 160), miyu_frame_width(h));
    try testing.expectEqual(@as(c_int, STATUS_OK), miyu_run_frame(h));
    try testing.expectEqual(@as(c_int, STATUS_OK), miyu_reset(h, 0));
    // Invalid BIOS length fails without disturbing the loaded machine.
    try testing.expectEqual(@as(c_int, STATUS_INVALID_BIOS), miyu_boot_rom(h, &battery_rom, battery_rom.len, &bios, 10, 1, 0));
    try testing.expectEqual(@as(c_int, STATUS_OK), miyu_run_frame(h));
    try testing.expectEqual(@as(c_int, STATUS_OK), miyu_load_rom(h, &battery_rom, battery_rom.len, 1, 0));
    var readback: [8192]u8 = undefined;
    // GB raw battery is contiguous in cartridge SRAM, so the live pointer works.
    const gb_direct = miyu_battery_ptr(h) orelse return error.TestUnexpectedResult;
    gb_direct[0] = 0x3c;
    try testing.expectEqual(@as(c_int, STATUS_OK), miyu_read_battery(h, &readback, readback.len));
    try testing.expectEqual(@as(u8, 0x3c), readback[0]);

    try testing.expectEqual(@as(usize, 8192), miyu_battery_size(h));
    try testing.expectEqual(@as(usize, 8192), miyu_save_size(h));
    try testing.expectEqual(@as(c_int, STATUS_SAVE_OVERRIDE), miyu_set_save_kind(h, 2));
    try testing.expectEqual(@as(c_int, STATUS_INVALID_SAVE_KIND), miyu_set_save_kind(h, 99));

    var battery: [8192]u8 = undefined;
    for (&battery, 0..) |*b, i| b.* = @truncate(i * 13 + 7);
    try testing.expectEqual(@as(c_int, STATUS_INVALID_ARGUMENT), miyu_write_battery(h, null, battery.len));
    try testing.expectEqual(@as(c_int, STATUS_INVALID_ARGUMENT), miyu_read_battery(h, null, readback.len));
    try testing.expectEqual(@as(c_int, STATUS_INVALID_SAVE_SIZE), miyu_write_battery(h, &battery, battery.len - 1));
    try testing.expectEqual(@as(c_int, STATUS_INVALID_SAVE_SIZE), miyu_read_battery(h, &readback, readback.len - 1));
    try testing.expectEqual(@as(c_int, STATUS_OK), miyu_write_battery(h, &battery, battery.len));
    try testing.expectEqual(@as(c_int, STATUS_OK), miyu_read_battery(h, &readback, readback.len));
    try testing.expectEqualSlices(u8, &battery, &readback);

    var image: [8192]u8 = undefined;
    try testing.expectEqual(@as(c_int, STATUS_OK), miyu_write_save(h, &image, image.len, 1000));
    try testing.expectEqualSlices(u8, &battery, &image);
    var zero: [8192]u8 = @splat(0);
    try testing.expectEqual(@as(c_int, STATUS_OK), miyu_write_battery(h, &zero, zero.len));
    try testing.expectEqual(@as(c_int, STATUS_OK), miyu_read_battery(h, &readback, readback.len));
    try testing.expectEqualSlices(u8, &zero, &readback);
    try testing.expectEqual(@as(c_int, STATUS_OK), miyu_load_save(h, &image, image.len, 1001));
    try testing.expectEqual(@as(c_int, STATUS_OK), miyu_read_battery(h, &readback, readback.len));
    try testing.expectEqualSlices(u8, &battery, &readback);
    try testing.expectEqual(@as(c_int, STATUS_INVALID_SAVE_SIZE), miyu_load_save(h, &image, image.len - 1, 1001));

    // GBA save-kind override before stepping; late calls fail with SAVE_OVERRIDE.
    var gba = testGbaRtcRom();
    try testing.expectEqual(@as(c_int, STATUS_OK), miyu_load_rom(h, &gba, gba.len, 6, 0));
    try testing.expectEqual(@as(c_int, STATUS_OK), miyu_set_save_kind(h, 5));
    try testing.expectEqual(@as(usize, 131072), miyu_battery_size(h));
    try testing.expectEqual(@as(usize, 131088), miyu_save_size(h));
    const direct = miyu_battery_ptr(h) orelse return error.TestUnexpectedResult;
    direct[3] = 0x5a;
    const battery_copy = try testing.allocator.alloc(u8, 131072);
    defer testing.allocator.free(battery_copy);
    try testing.expectEqual(@as(c_int, STATUS_OK), miyu_read_battery(h, battery_copy.ptr, battery_copy.len));
    try testing.expectEqual(@as(u8, 0x5a), battery_copy[3]);
    direct[3] = 0xff;
    try testing.expectEqual(@as(c_int, STATUS_OK), miyu_run_frame(h));
    try testing.expectEqual(@as(c_int, STATUS_SAVE_OVERRIDE), miyu_set_save_kind(h, 2));

    // MBC3 RTC battery trailer size; time/offset APIs are GBA-only.
    var mbc3 = testMbc3Rom();
    try testing.expectEqual(@as(c_int, STATUS_OK), miyu_load_rom(h, &mbc3, mbc3.len, 1, 0));
    try testing.expectEqual(@as(usize, 8192), miyu_battery_size(h));
    const mbc3_direct = miyu_battery_ptr(h) orelse return error.TestUnexpectedResult;
    mbc3_direct[1] = 0x5a;
    var mbc3_copy: [8192]u8 = undefined;
    try testing.expectEqual(@as(c_int, STATUS_OK), miyu_read_battery(h, &mbc3_copy, mbc3_copy.len));
    try testing.expectEqual(@as(u8, 0x5a), mbc3_copy[1]);
    try testing.expectEqual(@as(usize, 8240), miyu_save_size(h));
    try testing.expectEqual(@as(c_int, STATUS_RTC_UNAVAILABLE), miyu_set_rtc_time(h, 946684800));
    try testing.expectEqual(@as(c_int, STATUS_RTC_UNAVAILABLE), miyu_set_rtc_utc_offset_minutes(h, 60));
}

test "C ABI snapshots and RTC controls" {
    const h = miyu_create() orelse return error.OutOfMemory;
    defer miyu_destroy(h);
    var rom = testBatteryRom();
    try testing.expectEqual(@as(c_int, STATUS_OK), miyu_load_rom(h, &rom, rom.len, 1, 0));
    try testing.expectEqual(@as(c_int, STATUS_OK), miyu_run_frame(h));
    const rgb_size = 160 * 144 * 3;
    const rgb_before = try testing.allocator.alloc(u8, rgb_size);
    defer testing.allocator.free(rgb_before);
    const rgb_after = try testing.allocator.alloc(u8, rgb_size);
    defer testing.allocator.free(rgb_after);
    try testing.expectEqual(@as(c_int, STATUS_OK), miyu_frame_rgb24(h, rgb_before.ptr, rgb_before.len));

    var needed: usize = 0;
    try testing.expectEqual(@as(c_int, STATUS_INVALID_ARGUMENT), miyu_save_state(h, null, 0, null));
    try testing.expectEqual(@as(c_int, STATUS_BUFFER_TOO_SMALL), miyu_save_state(h, null, 0, &needed));
    try testing.expect(needed > 0);
    const state = try testing.allocator.alloc(u8, needed);
    defer testing.allocator.free(state);
    var written: usize = 0;
    var small: [8]u8 = undefined;
    try testing.expectEqual(@as(c_int, STATUS_BUFFER_TOO_SMALL), miyu_save_state(h, &small, small.len, &written));
    try testing.expectEqual(needed, written);
    try testing.expectEqual(@as(c_int, STATUS_OK), miyu_save_state(h, state.ptr, state.len, &written));
    try testing.expectEqual(needed, written);

    try testing.expectEqual(@as(c_int, STATUS_OK), miyu_run_frame(h));
    try testing.expectEqual(@as(c_int, STATUS_OK), miyu_run_frame(h));
    try testing.expectEqual(@as(c_int, STATUS_OK), miyu_load_state(h, state.ptr, state.len));
    try testing.expectEqual(@as(c_int, STATUS_OK), miyu_frame_rgb24(h, rgb_after.ptr, rgb_after.len));
    try testing.expectEqualSlices(u8, rgb_before, rgb_after);

    // A damaged snapshot is rejected and leaves the current machine runnable.
    const bad = try testing.allocator.dupe(u8, state);
    defer testing.allocator.free(bad);
    bad[0] ^= 1;
    try testing.expectEqual(@as(c_int, STATUS_INVALID_STATE), miyu_load_state(h, bad.ptr, bad.len));
    try testing.expectEqual(@as(c_int, STATUS_OK), miyu_run_frame(h));
    try testing.expectEqual(@as(c_int, STATUS_INVALID_ARGUMENT), miyu_load_state(h, null, 0));
    try testing.expectEqual(@as(c_int, STATUS_INVALID_STATE), miyu_load_state(h, state.ptr, 0));

    const Host = struct {
        var calls: u32 = 0;
        fn read(_: ?*anyopaque) callconv(.c) i64 {
            calls += 1;
            return 946684800;
        }
    };

    // MBC3 RTC: host clock source is accepted; GBA-only time/offset remain unavailable.
    var mbc3 = testMbc3Rom();
    try testing.expectEqual(@as(c_int, STATUS_OK), miyu_load_rom(h, &mbc3, mbc3.len, 1, 0));
    Host.calls = 0;
    try testing.expectEqual(@as(c_int, STATUS_OK), miyu_set_rtc_host_clock(h, &Host.read, null));
    try testing.expect(Host.calls >= 1);
    var rtc_save: [8240]u8 = undefined;
    try testing.expectEqual(@as(c_int, STATUS_OK), miyu_write_save(h, &rtc_save, rtc_save.len, 946684870));
    try testing.expectEqual(@as(c_int, STATUS_OK), miyu_set_rtc_host_clock(h, null, null));
    try testing.expectEqual(@as(c_int, STATUS_OK), miyu_load_save(h, &rtc_save, rtc_save.len, 946684870));

    // GBA SIIRTC: time/offset validation and host clock callback.
    var gba = testGbaRtcRom();
    try testing.expectEqual(@as(c_int, STATUS_OK), miyu_load_rom(h, &gba, gba.len, 6, 0));
    try testing.expectEqual(@as(c_int, STATUS_OK), miyu_set_rtc_time(h, 946684800));
    try testing.expectEqual(@as(c_int, STATUS_INVALID_RTC_TIME), miyu_set_rtc_time(h, 0));
    try testing.expectEqual(@as(c_int, STATUS_OK), miyu_set_rtc_utc_offset_minutes(h, 60));
    try testing.expectEqual(@as(c_int, STATUS_INVALID_RTC_OFFSET), miyu_set_rtc_utc_offset_minutes(h, 900));
    Host.calls = 0;
    try testing.expectEqual(@as(c_int, STATUS_OK), miyu_set_rtc_host_clock(h, &Host.read, null));
    try testing.expect(Host.calls >= 1);
    try testing.expectEqual(@as(c_int, STATUS_OK), miyu_set_rtc_host_clock(h, null, null));

    // Plain GB carts have no RTC interface.
    var plain = testRom();
    try testing.expectEqual(@as(c_int, STATUS_OK), miyu_load_rom(h, &plain, plain.len, 1, 0));
    try testing.expectEqual(@as(c_int, STATUS_RTC_UNAVAILABLE), miyu_set_rtc_time(h, 946684800));
    try testing.expectEqual(@as(c_int, STATUS_RTC_UNAVAILABLE), miyu_set_rtc_host_clock(h, &Host.read, null));
}

test "C ABI owns the MBC6 flash buffer so battery and save images round trip" {
    const h = miyu_create() orelse return error.OutOfMemory;
    defer miyu_destroy(h);
    var rom = testRom();
    rom[0x147] = 0x20; // MBC6 (1 MiB external flash + 32 KiB cart RAM)
    rom[0x149] = 0x03;
    try testing.expectEqual(@as(c_int, STATUS_OK), miyu_load_rom(h, &rom, rom.len, 1, 0));
    const need = 0x108000;
    try testing.expectEqual(@as(usize, need), miyu_battery_size(h));
    try testing.expectEqual(@as(usize, need), miyu_save_size(h));
    // MBC6 spans SRAM and a separate flash buffer, so there is no live pointer.
    try testing.expectEqual(@as(?[*]u8, null), miyu_battery_ptr(h));
    const image = try testing.allocator.alloc(u8, need);
    defer testing.allocator.free(image);
    const readback = try testing.allocator.alloc(u8, need);
    defer testing.allocator.free(readback);
    // A fresh MBC6 flash reads erased and the battery API must not report
    // INVALID_SAVE_SIZE merely because the handle forgot to own the buffer.
    try testing.expectEqual(@as(c_int, STATUS_OK), miyu_read_battery(h, image.ptr, need));
    try testing.expect(std.mem.allEqual(u8, image, 0xff));
    for (image, 0..) |*b, i| b.* = @truncate(i * 29 + 3);
    try testing.expectEqual(@as(c_int, STATUS_OK), miyu_write_battery(h, image.ptr, need));
    try testing.expectEqual(@as(c_int, STATUS_OK), miyu_read_battery(h, readback.ptr, need));
    try testing.expectEqualSlices(u8, image, readback);
    // Full save image (raw SRAM + flash, no RTC trailer), reset and failed reload.
    try testing.expectEqual(@as(c_int, STATUS_OK), miyu_write_save(h, readback.ptr, need, 0));
    try testing.expectEqualSlices(u8, image, readback);
    @memset(image, 0);
    try testing.expectEqual(@as(c_int, STATUS_OK), miyu_load_save(h, readback.ptr, need, 0));
    try testing.expectEqual(@as(c_int, STATUS_OK), miyu_read_battery(h, image.ptr, need));
    try testing.expectEqualSlices(u8, readback, image);
    try testing.expectEqual(@as(c_int, STATUS_OK), miyu_reset(h, 0));
    try testing.expectEqual(@as(c_int, STATUS_OK), miyu_read_battery(h, image.ptr, need));
    try testing.expectEqualSlices(u8, readback, image);
    try testing.expectEqual(@as(c_int, STATUS_OK), miyu_run_frame(h));
    try testing.expectEqual(@as(c_int, STATUS_INVALID_ROM), miyu_load_rom(h, &rom, 0x100, 1, 0));
    try testing.expectEqual(@as(c_int, STATUS_OK), miyu_read_battery(h, image.ptr, need));
    try testing.expectEqualSlices(u8, readback, image);

    // v3 snapshots include the MBC6 flash payload; size queries include it and
    // restoring replaces flash bytes through the handle-owned buffer.
    var snap_len: usize = 0;
    try testing.expectEqual(@as(c_int, STATUS_BUFFER_TOO_SMALL), miyu_save_state(h, null, 0, &snap_len));
    try testing.expect(snap_len > need + 0x10000);
    const snap = try testing.allocator.alloc(u8, snap_len);
    defer testing.allocator.free(snap);
    var written: usize = 0;
    try testing.expectEqual(@as(c_int, STATUS_OK), miyu_save_state(h, snap.ptr, snap.len, &written));
    try testing.expectEqual(snap_len, written);
    @memset(image, 0);
    try testing.expectEqual(@as(c_int, STATUS_OK), miyu_write_battery(h, image.ptr, need));
    try testing.expectEqual(@as(c_int, STATUS_OK), miyu_read_battery(h, image.ptr, need));
    try testing.expect(std.mem.allEqual(u8, image, 0));
    try testing.expectEqual(@as(c_int, STATUS_OK), miyu_load_state(h, snap.ptr, snap.len));
    try testing.expectEqual(@as(c_int, STATUS_OK), miyu_read_battery(h, image.ptr, need));
    try testing.expectEqualSlices(u8, readback, image);
}

test "C ABI e-Reader queue and host device inputs" {
    const h = miyu_create() orelse return error.OutOfMemory;
    defer miyu_destroy(h);
    var card: [1308]u8 = undefined;
    for (&card, 0..) |*b, i| b.* = @truncate(i * 41 + i / 3 + 7);
    var bad: [10]u8 = @splat(0);
    const not_png = [_]u8{ 1, 2, 3 };
    try testing.expectEqual(@as(c_int, STATUS_NOT_LOADED), miyu_queue_ereader_card(h, null, 0));
    try testing.expectEqual(@as(c_int, STATUS_NOT_LOADED), miyu_queue_ereader_card(h, &card, card.len));
    try testing.expectEqual(@as(c_int, STATUS_NOT_LOADED), miyu_set_tilt(h, 0, 0));
    try testing.expectEqual(@as(c_int, 0), miyu_rumble(h));

    var plain = testRom();
    try testing.expectEqual(@as(c_int, STATUS_OK), miyu_load_rom(h, &plain, plain.len, 1, 0));
    try testing.expectEqual(@as(c_int, STATUS_EXPECTED_EREADER), miyu_queue_ereader_card(h, &card, card.len));
    try testing.expectEqual(@as(c_int, STATUS_EXPECTED_EREADER), miyu_queue_ereader_png(h, &not_png, not_png.len, null));
    try testing.expectEqual(@as(c_int, STATUS_OK), miyu_set_tilt(h, 0x8100, 0x8200));
    try testing.expectEqual(@as(c_int, STATUS_OK), miyu_set_gyro(h, 100));
    try testing.expectEqual(@as(c_int, STATUS_OK), miyu_set_solar(h, 9));
    try testing.expectEqual(@as(c_int, STATUS_OK), miyu_set_sgb_border(h, 1));
    var colors: [4]u16 = .{ 0x7fff, 0x56b5, 0x294a, 0x0000 };
    try testing.expectEqual(@as(c_int, STATUS_OK), miyu_set_dmg_palette(h, &colors));
    try testing.expectEqual(@as(c_int, STATUS_INVALID_ARGUMENT), miyu_set_dmg_palette(h, null));
    try testing.expectEqual(@as(c_int, 0), miyu_rumble(h));

    var er = testEreaderRom();
    try testing.expectEqual(@as(c_int, STATUS_OK), miyu_load_rom(h, &er, er.len, 6, 0));
    try testing.expectEqual(@as(c_int, STATUS_OK), miyu_queue_ereader_card(h, &card, card.len));
    try testing.expectEqual(@as(c_int, STATUS_INVALID_CARD), miyu_queue_ereader_card(h, &bad, bad.len));
    try testing.expectEqual(@as(c_int, STATUS_INVALID_PNG), miyu_queue_ereader_png(h, &not_png, not_png.len, null));

    const rgb = try testing.allocator.alloc(u8, 992 * 40 * 3);
    defer testing.allocator.free(rgb);
    for (0..40) |y| {
        for (0..992) |x| {
            const v: u8 = if ((x + y) % 3 == 0) 0 else 255;
            const i = (y * 992 + x) * 3;
            rgb[i..][0..3].* = .{ v, v, v };
        }
    }
    const png_bytes = try Png.encode(testing.allocator, rgb, 992, 40, .rgb);
    defer testing.allocator.free(png_bytes);
    try testing.expectEqual(@as(c_int, STATUS_OK), miyu_queue_ereader_png(h, png_bytes.ptr, png_bytes.len, null));
    var region_opts: EReaderScanOptionsC = .{ .region_x = 1, .region_width = 992, .region_height = 40 };
    try testing.expectEqual(@as(c_int, STATUS_INVALID_REGION), miyu_queue_ereader_png(h, png_bytes.ptr, png_bytes.len, &region_opts));
    var ink_opts: EReaderScanOptionsC = .{ .ink_percent = 101 };
    try testing.expectEqual(@as(c_int, STATUS_INVALID_ARGUMENT), miyu_queue_ereader_png(h, png_bytes.ptr, png_bytes.len, &ink_opts));
    var threshold_opts: EReaderScanOptionsC = .{ .threshold = 300 };
    try testing.expectEqual(@as(c_int, STATUS_INVALID_ARGUMENT), miyu_queue_ereader_png(h, png_bytes.ptr, png_bytes.len, &threshold_opts));
    // The first raw card + PNG scan occupy two slots; fill the remaining 14.
    for (0..14) |_| {
        try testing.expectEqual(@as(c_int, STATUS_OK), miyu_queue_ereader_card(h, &card, card.len));
    }
    try testing.expectEqual(@as(c_int, STATUS_CARD_QUEUE_FULL), miyu_queue_ereader_card(h, &card, card.len));

    var gba = testGbaRtcRom();
    try testing.expectEqual(@as(c_int, STATUS_OK), miyu_load_rom(h, &gba, gba.len, 6, 0));
    try testing.expectEqual(@as(c_int, STATUS_OK), miyu_set_tilt(h, 0x3a0, 0x3b0));
    try testing.expectEqual(@as(c_int, STATUS_OK), miyu_set_gyro(h, 1234));
    try testing.expectEqual(@as(c_int, STATUS_OK), miyu_set_solar(h, 9));
    try testing.expectEqual(@as(c_int, 0), miyu_rumble(h));
    try testing.expectEqual(@as(c_int, STATUS_OK), miyu_set_sgb_border(h, 0));
    try testing.expectEqual(@as(c_int, STATUS_INVALID_MODEL), miyu_set_dmg_palette(h, &colors));
    try testing.expectEqual(@as(c_int, STATUS_INVALID_ARGUMENT), miyu_set_tilt(null, 0, 0));
    try testing.expectEqual(@as(c_int, STATUS_OK), miyu_run_frame(h));
}

test "C ABI logging callbacks filter levels and map categories" {
    const h = miyu_create() orelse return error.OutOfMemory;
    defer miyu_destroy(h);
    var log: TestLogCollector = .{};
    try testing.expectEqual(@as(c_int, STATUS_INVALID_ARGUMENT), miyu_set_log_callback(null, &TestLogCollector.callback, &log));
    try testing.expectEqual(@as(c_int, STATUS_OK), miyu_set_log_callback(h, &TestLogCollector.callback, &log));
    try testing.expectEqual(@as(c_int, STATUS_OK), miyu_set_log_level(h, 2)); // INFO

    var rom = testBatteryRom();
    try testing.expectEqual(@as(c_int, STATUS_OK), miyu_load_rom(h, &rom, rom.len, 1, 0));
    try testing.expectEqual(@as(usize, 1), log.count);
    try testing.expectEqual(@as(c_int, 2), log.events[0].level);
    try testing.expectEqual(@as(c_int, 0), log.events[0].category);
    try testing.expect(std.mem.indexOf(u8, log.text(0), "loaded") != null);

    // ERROR threshold hides the INFO load record; errors still arrive.
    try testing.expectEqual(@as(c_int, STATUS_OK), miyu_set_log_level(h, 0));
    try testing.expectEqual(@as(c_int, STATUS_OK), miyu_load_rom(h, &rom, rom.len, 1, 0));
    try testing.expectEqual(@as(usize, 1), log.count);
    try testing.expectEqual(@as(c_int, STATUS_INVALID_SAVE_KIND), miyu_set_save_kind(h, 99));
    try testing.expectEqual(@as(usize, 2), log.count);
    try testing.expectEqual(@as(c_int, 0), log.events[1].level);
    try testing.expectEqual(@as(c_int, 7), log.events[1].category); // SAVE
    try testing.expect(std.mem.indexOf(u8, log.text(1), "invalid save kind") != null);
    try testing.expectEqualStrings(log.text(1), std.mem.span(miyu_last_error(h)));

    // RTC and e-Reader failures use their Logger categories.
    try testing.expectEqual(@as(c_int, STATUS_OK), miyu_set_log_level(h, 2));
    try testing.expectEqual(@as(c_int, STATUS_RTC_UNAVAILABLE), miyu_set_rtc_time(h, 946684800));
    try testing.expectEqual(@as(usize, 3), log.count);
    try testing.expectEqual(@as(c_int, 8), log.events[2].category); // RTC
    var card: [1308]u8 = @splat(0);
    try testing.expectEqual(@as(c_int, STATUS_EXPECTED_EREADER), miyu_queue_ereader_card(h, &card, card.len));
    try testing.expectEqual(@as(usize, 4), log.count);
    try testing.expectEqual(@as(c_int, 9), log.events[3].category); // EREADER

    // Snapshot restore logs INFO; invalid levels log a SYSTEM error and keep the old level.
    var state_len: usize = 0;
    try testing.expectEqual(@as(c_int, STATUS_BUFFER_TOO_SMALL), miyu_save_state(h, null, 0, &state_len));
    const state = try testing.allocator.alloc(u8, state_len);
    defer testing.allocator.free(state);
    try testing.expectEqual(@as(c_int, STATUS_OK), miyu_save_state(h, state.ptr, state.len, &state_len));
    try testing.expectEqual(@as(c_int, STATUS_OK), miyu_load_state(h, state.ptr, state.len));
    try testing.expectEqual(@as(usize, 6), log.count);
    // The NULL-buffer size query is a BUFFER_TOO_SMALL failure and logs an error.
    try testing.expectEqual(@as(c_int, 0), log.events[4].level);
    try testing.expectEqual(@as(c_int, 0), log.events[4].category);
    try testing.expectEqual(@as(c_int, 2), log.events[5].level);
    try testing.expectEqual(@as(c_int, 0), log.events[5].category);
    try testing.expect(std.mem.indexOf(u8, log.text(5), "restored snapshot") != null);
    try testing.expectEqual(@as(c_int, STATUS_INVALID_LOG_LEVEL), miyu_set_log_level(h, 99));
    try testing.expectEqual(@as(usize, 7), log.count);
    try testing.expectEqual(@as(c_int, 15), log.events[6].category); // SYSTEM
    try testing.expectEqual(@as(c_int, STATUS_INVALID_SAVE_KIND), miyu_set_save_kind(h, 99));
    try testing.expectEqual(@as(usize, 8), log.count);

    // Clearing the callback is silent; errors still populate last_error.
    try testing.expectEqual(@as(c_int, STATUS_OK), miyu_set_log_callback(h, null, null));
    try testing.expectEqual(@as(c_int, STATUS_RTC_UNAVAILABLE), miyu_set_rtc_time(h, 946684800));
    try testing.expectEqual(@as(usize, 8), log.count);
    try testing.expect(std.mem.indexOf(u8, std.mem.span(miyu_last_error(h)), "RTC") != null);

    // A swapped callback receives the borrowed context pointer.
    var second: TestLogCollector = .{};
    try testing.expectEqual(@as(c_int, STATUS_OK), miyu_set_log_callback(h, &TestLogCollector.callback, &second));
    try testing.expectEqual(@as(c_int, STATUS_OK), miyu_load_rom(h, &rom, rom.len, 1, 0));
    try testing.expectEqual(@as(usize, 1), second.count);
    try testing.expectEqual(@as(usize, 8), log.count);
}

fn findMemoryBlock(h: *Handle, start: u32) ?MemoryBlockC {
    var i: usize = 0;
    while (i < miyu_memory_block_count(h)) : (i += 1) {
        var block: MemoryBlockC = undefined;
        if (miyu_memory_block_get(h, i, &block) != STATUS_OK) return null;
        if (block.start == start) return block;
    }
    return null;
}

test "C ABI memory blocks enumerate GBA and GB regions" {
    const h = miyu_create() orelse return error.OutOfMemory;
    defer miyu_destroy(h);
    try testing.expectEqual(@as(usize, 0), miyu_memory_block_count(h));
    var out: MemoryBlockC = undefined;
    try testing.expectEqual(@as(c_int, STATUS_NOT_LOADED), miyu_memory_block_get(h, 0, &out));
    try testing.expectEqualStrings("invalid cheat code", std.mem.span(miyu_status_string(STATUS_INVALID_CHEAT)));
    try testing.expectEqualStrings("boot timeout", std.mem.span(miyu_status_string(STATUS_BOOT_TIMEOUT)));

    var gb_rom = testRom();
    try testing.expectEqual(@as(c_int, STATUS_OK), miyu_load_rom(h, &gb_rom, gb_rom.len, 1, 0));
    try testing.expect(miyu_memory_block_count(h) >= 6);
    const rom0 = findMemoryBlock(h, 0x0000) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(u32, 0x4000), rom0.length);
    try testing.expect((rom0.flags & MEM_CONST) != 0);
    const wram = findMemoryBlock(h, 0xc000) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(u32, 0x2000), wram.length);
    try testing.expect((wram.flags & MEM_SYSTEM_RAM) != 0);
    const hram = findMemoryBlock(h, 0xff80) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(u32, 0x80), hram.length);
    try testing.expect(findMemoryBlock(h, 0x8000) != null);
    try testing.expectEqual(@as(c_int, STATUS_INVALID_ARGUMENT), miyu_memory_block_get(h, 999, &out));
    try testing.expectEqual(@as(c_int, STATUS_INVALID_ARGUMENT), miyu_memory_block_get(h, 0, null));

    var gba_rom = testGbaRtcRom();
    try testing.expectEqual(@as(c_int, STATUS_OK), miyu_load_rom(h, &gba_rom, gba_rom.len, 6, 0));
    const ewram = findMemoryBlock(h, 0x02000000) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(u32, 0x40000), ewram.length);
    try testing.expectEqual(@as(u32, 0xff000000), ewram.select);
    const vram = findMemoryBlock(h, 0x06000000) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(u32, 0x18000), vram.length);
    try testing.expect((vram.flags & MEM_VIDEO_RAM) != 0);
    try testing.expect(findMemoryBlock(h, 0x08000000) != null);
    try testing.expect(findMemoryBlock(h, 0x0a000000) != null);
    try testing.expect(findMemoryBlock(h, 0x0c000000) != null);
    try testing.expect(findMemoryBlock(h, 0x0e000000) != null);
}

test "C ABI cheats apply per frame, use hooks atomically and clear on load" {
    const h = miyu_create() orelse return error.OutOfMemory;
    defer miyu_destroy(h);
    var rom = testRom();
    try testing.expectEqual(@as(c_int, STATUS_NOT_LOADED), miyu_cheat_add(h, "C000:42"));
    try testing.expectEqual(@as(c_int, STATUS_OK), miyu_cheat_clear(h));
    try testing.expectEqual(@as(c_int, STATUS_OK), miyu_load_rom(h, &rom, rom.len, 1, 0));
    const wram = findMemoryBlock(h, 0xc000) orelse return error.TestUnexpectedResult;
    const raw = @constCast(wram.ptr.?);
    try testing.expectEqual(@as(c_int, STATUS_INVALID_CHEAT), miyu_cheat_add(h, "not-a-cheat"));
    try testing.expectEqual(@as(c_int, STATUS_OK), miyu_cheat_add(h, "C000:42"));
    try testing.expectEqual(@as(c_int, STATUS_OK), miyu_run_frame(h));
    try testing.expectEqual(@as(u8, 0x42), raw[0]);
    // A failed add is atomic: the previously accepted write still applies.
    try testing.expectEqual(@as(c_int, STATUS_INVALID_CHEAT), miyu_cheat_add(h, "C000:43\nzzzz"));
    raw[0] = 0;
    try testing.expectEqual(@as(c_int, STATUS_OK), miyu_run_frame(h));
    try testing.expectEqual(@as(u8, 0x42), raw[0]);
    try testing.expectEqual(@as(c_int, STATUS_OK), miyu_cheat_clear(h));
    raw[0] = 0;
    try testing.expectEqual(@as(c_int, STATUS_OK), miyu_run_frame(h));
    try testing.expectEqual(@as(u8, 0x00), raw[0]);
    // Static ROM patches are rejected after load.
    var gba_rom: [0x200]u8 = @splat(0);
    try testing.expectEqual(@as(c_int, STATUS_OK), miyu_load_rom(h, &gba_rom, gba_rom.len, 6, 0));
    try testing.expectEqual(@as(c_int, STATUS_INVALID_CHEAT), miyu_cheat_add(h, "08000100:42"));
    // A successful new load clears the old cheat set.
    try testing.expectEqual(@as(c_int, STATUS_OK), miyu_cheat_add(h, "C000:55"));
    try testing.expectEqual(@as(c_int, STATUS_OK), miyu_load_rom(h, &rom, rom.len, 1, 0));
    const wram2 = findMemoryBlock(h, 0xc000) orelse return error.TestUnexpectedResult;
    const raw2 = @constCast(wram2.ptr.?);
    raw2[0] = 0;
    try testing.expectEqual(@as(c_int, STATUS_OK), miyu_run_frame(h));
    try testing.expectEqual(@as(u8, 0x00), raw2[0]);
}

test "C ABI PC-hook cheats fire only at the hooked PC" {
    const h = miyu_create() orelse return error.OutOfMemory;
    defer miyu_destroy(h);
    var rom: [0x200]u8 = @splat(0);
    std.mem.writeInt(u32, rom[0x000..0x004], 0xea00003e, .little); // b 0x08000100
    std.mem.writeInt(u32, rom[0x100..0x104], 0xeafffffe, .little); // b .
    try testing.expectEqual(@as(c_int, STATUS_OK), miyu_load_rom(h, &rom, rom.len, 6, 0));
    const ewram = findMemoryBlock(h, 0x02000000) orelse return error.TestUnexpectedResult;
    const raw = @constCast(ewram.ptr.?);
    raw[0] = 0;
    raw[1] = 0;
    try testing.expectEqual(@as(c_int, STATUS_OK), miyu_cheat_add(h, "10000100 0000\n82000000 FFFF"));
    try testing.expectEqual(@as(c_int, STATUS_OK), miyu_run_frame(h));
    try testing.expectEqual(@as(u16, 0xffff), std.mem.readInt(u16, raw[0..2], .little));
    try testing.expectEqual(@as(c_int, STATUS_OK), miyu_cheat_clear(h));
    raw[0] = 0;
    raw[1] = 0;
    try testing.expectEqual(@as(c_int, STATUS_OK), miyu_run_frame(h));
    try testing.expectEqual(@as(u16, 0), std.mem.readInt(u16, raw[0..2], .little));
}

test "C ABI boot_to_entry, host controls and GB palette enumeration" {
    const h = miyu_create() orelse return error.OutOfMemory;
    defer miyu_destroy(h);
    var gb_rom = testRom();
    var fw: [0x100]u8 = @splat(0);
    fw[0] = 0x3e; // ld a,1
    fw[1] = 0x01;
    fw[2] = 0xc3; // jp 0x00fe (finish at the last two boot bytes)
    fw[3] = 0xfe;
    fw[4] = 0x00;
    fw[0xfe] = 0xe0; // ldh (0x50),a -> unmap; next fetch is cart 0x0100
    fw[0xff] = 0x50;
    try testing.expectEqual(@as(c_int, STATUS_OK), miyu_boot_rom(h, &gb_rom, gb_rom.len, &fw, fw.len, 1, 0));
    try testing.expectEqual(@as(c_int, STATUS_OK), miyu_boot_to_entry(h, 1000));
    try testing.expectEqual(@as(c_int, STATUS_OK), miyu_boot_rom(h, &gb_rom, gb_rom.len, &fw, fw.len, 1, 0));
    try testing.expectEqual(@as(c_int, STATUS_BOOT_TIMEOUT), miyu_boot_to_entry(h, 0));
    // Host controls.
    try testing.expectEqual(@as(c_int, STATUS_OK), miyu_set_gbp_detection(h, 1));
    try testing.expectEqual(@as(c_int, STATUS_OK), miyu_set_idle_optimization(h, 0));
    try testing.expectEqual(@as(c_int, STATUS_OK), miyu_set_idle_optimization(h, 1));
    try testing.expectEqual(@as(c_int, STATUS_OK), miyu_set_idle_optimization(h, 2));
    try testing.expectEqual(@as(c_int, STATUS_INVALID_ARGUMENT), miyu_set_idle_optimization(h, 9));
    try testing.expectEqual(@as(c_int, STATUS_OK), miyu_set_allow_opposing_directions(h, 0));
    try testing.expectEqual(@as(c_int, STATUS_OK), miyu_set_keys(h, 0x30));
    try testing.expectEqual(@as(u16, 0), miyu_get_keys(h));
    try testing.expectEqual(@as(c_int, STATUS_OK), miyu_set_allow_opposing_directions(h, 1));
    try testing.expectEqual(@as(c_int, STATUS_OK), miyu_set_keys(h, 0x30));
    try testing.expectEqual(@as(u16, 0x30), miyu_get_keys(h));
    // Palette enumeration and apply.
    try testing.expectEqual(@as(usize, 48), miyu_gb_palette_count());
    try testing.expectEqualStrings("Grayscale", std.mem.span(miyu_gb_palette_name(0).?));
    try testing.expect(miyu_gb_palette_name(48) == null);
    try testing.expectEqual(@as(c_int, STATUS_OK), miyu_set_gb_palette(h, "DMG Green"));
    try testing.expectEqual(@as(c_int, STATUS_INVALID_ARGUMENT), miyu_set_gb_palette(h, "No Such Palette"));
    var gba_rom: [0x200]u8 = @splat(0);
    try testing.expectEqual(@as(c_int, STATUS_OK), miyu_load_rom(h, &gba_rom, gba_rom.len, 6, 0));
    try testing.expectEqual(@as(c_int, STATUS_INVALID_MODEL), miyu_set_gb_palette(h, "DMG Green"));
    // GBA minimal firmware: ldr pc, [pc, #-4] ; .word 0x08000000
    var fw16: [0x4000]u8 = @splat(0);
    std.mem.writeInt(u32, fw16[0..4], 0xe51ff004, .little);
    std.mem.writeInt(u32, fw16[4..8], 0x08000000, .little);
    var gba_rom2: [0x200]u8 = @splat(0);
    try testing.expectEqual(@as(c_int, STATUS_OK), miyu_boot_rom(h, &gba_rom2, gba_rom2.len, &fw16, fw16.len, 6, 0));
    try testing.expectEqual(@as(c_int, STATUS_OK), miyu_boot_to_entry(h, 100000));
}
