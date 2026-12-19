// SPDX-License-Identifier: MPL-2.0
//! Versioned machine snapshots: magic, model, image digests, machine fields +
//! a BLAKE3 trailer. Never embed ROM/firmware bytes. BLAKE3 detects damage
//! only, not authenticity — load only from trusted sources.
const std = @import("std");
const Core = @import("core.zig").Core;
const Audio = @import("audio.zig");
const GB = @import("gb.zig");
const GBA = @import("gba.zig");
const GBVideo = @import("gb/video.zig");
const GbaSave = @import("gba/save.zig");
const GbaIdle = @import("gba/idle.zig");
const GbaSio = @import("gba/sio.zig");
const GbSerial = @import("gb/serial.zig").Serial;
const GbRtc = @import("gb/rtc.zig").Rtc;
const AgbPrint = @import("gba/cartridge/agbprint.zig");
const GbaRtc = @import("gba/rtc.zig");
const GbaDma = @import("gba/dma.zig");
const GbaVideo = @import("gba/video.zig");
const registers = @import("gba/register_map.zig");

// Layout: MIYU | version (LE16) | model | ROM/fw digests (0 if absent) |
// machine fields | BLAKE3 over all prior bytes. Only live audio slots are
// hashed, not borrowed images. Bump `version` on any change to field order,
// width, enum tag or meaning. Current format is v2 (adds in-flight GBA DMA
// internal source/glitch/ROM-latch state); v1 remains readable with the old
// reconstructed DMA fields. Independent of MIYU_ABI_VERSION. See
// docs/verification.md and CHANGELOG.md.
const version = 2;
/// Oldest snapshot wire version still accepted by `decode`.
const min_version = 1;
const header = 71;
const Digest = [32]u8;

fn digest(bytes: []const u8) Digest {
    var result: Digest = undefined;
    std.crypto.hash.Blake3.hash(bytes, &result, .{});
    return result;
}

fn modelTag(core: *const Core) u8 {
    return switch (core.*) {
        // 0 DMG, 1 CGB, 2 GBA, 4 SGB, 5 SGB2; 6..11 the revision hardware models.
        .gb => |*m| m.bus.model.snapshotTag(),
        .gba => 2,
    };
}

fn imageDigests(core: *const Core) [64]u8 {
    switch (core.*) {
        inline else => |*m| return digest(m.bus.rom) ++ (if (m.bus.firmware) |fw| digest(fw) else @as(Digest, @splat(0))),
    }
}

/// Serializes `core` into a caller-owned buffer. ROM/fw and other borrowed
/// images are stored as digests, never copied. Free with the same allocator.
pub fn encode(allocator: std.mem.Allocator, core: *const Core) ![]u8 {
    return encodeVersion(allocator, core, version);
}

/// Encodes using an explicit wire version (tests exercise reading legacy v1).
fn encodeVersion(allocator: std.mem.Allocator, core: *const Core, format_version: u16) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    // One allocation up front: the wire layout is bounded by the serialized
    // machine struct plus the optional AGB Print ring, so avoid repeated
    // growth copies while appending hundreds of fields.
    try out.ensureTotalCapacity(allocator, capacityHint(core));
    const h = try out.addManyAsSlice(allocator, header);
    h[0..4].* = "MIYU".*;
    std.mem.writeInt(u16, h[4..6], format_version, .little);
    h[6] = modelTag(core);
    h[7..71].* = imageDigests(core);
    var writer: Writer = .{ .out = &out, .allocator = allocator, .version = format_version };
    switch (core.*) {
        inline else => |*m| try fields(&writer, m),
    }
    const sum = digest(out.items);
    try out.appendSlice(allocator, &sum);
    return out.toOwnedSlice(allocator);
}

/// Safe upper bound for one encoded snapshot. The model struct covers every
/// serialized field; only the GBA AGB Print ring is heap-owned and appended
/// to the wire when allocated. The extra bytes cover header, digest and
/// struct padding/`usize`-to-`u64` widening differences.
fn capacityHint(core: *const Core) usize {
    return switch (core.*) {
        .gb => @sizeOf(GB) + 256,
        .gba => @sizeOf(GBA) + @as(usize, AgbPrint.size) + 256,
    };
}

/// Restores a snapshot from `encode` (same version/model/ROM/firmware). Decodes
/// into a scratch machine first, so `core` is untouched on failure. Errors:
/// `InvalidState`, `UnsupportedStateVersion`, `StateModelMismatch`,
/// `StateImageMismatch`, `OutOfMemory`.
pub fn decode(allocator: std.mem.Allocator, core: *Core, data: []const u8) !void {
    if (data.len < header + 32 or !std.mem.eql(u8, data[0..4], "MIYU")) return error.InvalidState;
    const data_version = std.mem.readInt(u16, data[4..6], .little);
    if (data_version < min_version or data_version > version) return error.UnsupportedStateVersion;
    const end = data.len - 32;
    if (!std.mem.eql(u8, data[end..], &digest(data[0..end]))) return error.InvalidState;

    const next = try allocator.create(Core);
    defer allocator.destroy(next);
    // Byte copy: assigning a ~700 KiB Core by value can spill a stack temp in debug
    // builds (macOS arm64). Copying the live machine also keeps borrowed image
    // pointers alive.
    @memcpy(std.mem.asBytes(next), std.mem.asBytes(core));
    var reader: Reader = .{ .rest = data[header..end], .version = data_version };
    // Single switch only. Debug builds copy the whole Core on each switch or
    // `core.gb`/`next.gba` access, so validations grab the small original
    // metadata into `fields` first, then avoid `core` until the final byte copy.
    // Keeps Lua's loadStateBuffer under 1 MiB of stack.
    switch (next.*) {
        .gb => |*m| {
            const expected_model: u8 = m.bus.model.snapshotTag();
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
                v.line >= 154 or v.dot >= 456 or v.mode > 3 or
                m.bus.cart_bus_decay == 0 or m.bus.cart_bus_decay > 4 or
                m.bus.audio.noise_count > 4096 or
                @as(i64, m.bus.audio.noise_sum) > 15 * @as(i64, m.bus.audio.noise_count) or
                @as(i64, m.bus.audio.noise_sum) < -15 * @as(i64, m.bus.audio.noise_count)) return error.InvalidState;
            const serial = &m.bus.serial;
            if (serial.bits_left > 8) return error.InvalidState;
            if (serial.role == .master) {
                if (serial.bits_left == 0 or serial.remaining == 0 or serial.next_bit == 0 or
                    serial.next_bit > serial.remaining or serial.period == 0) return error.InvalidState;
            } else if (serial.role == .slave) {
                if (serial.next_bit != 0) return error.InvalidState;
            } else if (serial.remaining != 0 or serial.next_bit != 0 or serial.bits_left != 0) return error.InvalidState;
            const sg = &v.sgb;
            if (sg.enabled != orig_sgb_enabled or sg.render_mode > 3 or
                sg.transfer_frames > 5 or sg.buffer_index > 7 or sg.bit < -1 or sg.bit > 129 or
                sg.controllers > 3 or sg.current_controller > 3 or sg.command_header >> 3 > 25)
                return error.InvalidState;
            for (v.sprites[0..v.count]) |offset| if (offset >= v.oam.len or offset % 4 != 0) return error.InvalidState;
            const decoded_model: u8 = m.bus.model.snapshotTag();
            if (reader.rest.len != 0 or decoded_model != expected_model) return error.InvalidState;
        },
        .gba => |*m| {
            if (data[6] != 2) return error.StateModelMismatch;
            const ids: [64]u8 = digest(m.bus.rom) ++ (if (m.bus.firmware) |fw| digest(fw) else @as(Digest, @splat(0)));
            if (!std.mem.eql(u8, data[7..71], &ids)) return error.StateImageMismatch;
            const orig_reader = m.bus.reader != null;
            // The scratch machine is a byte copy of the live core, so its owned
            // transients still alias the live core's allocations. Detach them
            // before decoding: a failed load must leave the live core untouched,
            // including its rings and buffers.
            const previous_print = m.bus.agb_print.buffer;
            m.bus.agb_print.buffer = null;
            m.bus.agb_print.allocated = false;
            const previous_cache = m.bus.block_cache;
            m.bus.block_cache = null;
            errdefer m.bus.agb_print.release();
            try fields(&reader, m);
            const b = &m.bus;
            if ((b.reader != null) != orig_reader) return error.InvalidState;
            if (b.reader) |*device| {
                // Scan window bounds: x starts at -24 or 0, steps by 210 up to 4200;
                // y covers sensor rows 0..129 within a card.
                if (device.queued > device.cards.len or device.x < -24 or device.x > 4200 or device.y > 129)
                    return error.InvalidState;
            }
            if (b.dot >= 1232 or b.save.block >= 1024 or (b.save.bank != 0 and b.save.bank != 65536) or
                (b.save.address_bits != 6 and b.save.address_bits != 14) or
                b.save.input_bits > 2 + 14 + 64 or b.save.output_bits > 68 or
                b.save.settle_cycles > GbaSave.eeprom_settle_cycles or
                (b.save.settling_sector > 15 and b.save.settling_sector != 0xff) or
                b.exwaitcnt_hi & 0x00ff != 0 or b.timing.ewram_wait == 0 or b.timing.ewram_wait > 15 or
                b.rtc.direction > 15 or b.rtc.write_latch > 15 or b.rtc.pin_state > 15 or
                (b.rtc.sio != 0 and b.rtc.sio != 2) or
                b.rtc.index > b.rtc.length or b.rtc.length > b.rtc.buffer.len) return error.InvalidState;
            if (b.sio.rx.len > b.sio.rx.bytes.len or b.sio.tx.len > b.sio.tx.bytes.len or
                b.sio.output.len > b.sio.output.bytes.len or b.sio.remaining > GbaSio.max_remaining)
                return error.InvalidState;
            if (b.sio.gbp) |gbp| if (gbp.inputs_posted > 2) return error.InvalidState;
            if (b.matrix) |mx| if ((mx.vaddr & 0xffffe1ff) != 0 or (mx.size & 0xffffe1ff) != 0 or mx.paddr > 0x03ffffff) return error.InvalidState;
            for (b.audio.fifo) |fifo| if (fifo.remaining > 4) return error.InvalidState;
            if (@as(u32, b.audio.dac.dac_phase) >= @as(u32, b.audio.dac.sampleInterval())) return error.InvalidState;
            if (b.pending) |t| {
                if (t.remaining == 0 or (t.width != 2 and t.width != 4) or
                    (t.fast and (t.width != 4 or t.remaining % 8 != 0))) return error.InvalidState;
            }
            if (reader.rest.len != 0) return error.InvalidState;
            b.video_cache = .{};
            b.fetch_pipe = .{};
            b.affine.latched_line = if (b.io[registers.vcount] < registers.visible_lines) b.io[registers.vcount] else 0xff;
            // Every check passed: release the live core's old ring and cache
            // through the public bus API, keeping the freshly decoded ring. The
            // final byte copy hands the scratch machine's transients to the core.
            const decoded_print = m.bus.agb_print.buffer;
            m.bus.agb_print.buffer = previous_print;
            m.bus.agb_print.allocated = previous_print != null;
            m.bus.agb_print.release();
            m.bus.agb_print.buffer = decoded_print;
            m.bus.agb_print.allocated = decoded_print != null;
            m.bus.block_cache = previous_cache;
            m.bus.freeBlockCache();
        },
    }
    @memcpy(std.mem.asBytes(core), std.mem.asBytes(next));
}

// Wire helpers. `fields` takes either Writer or Reader, sharing one definition
// between encode and decode.
const Writer = struct {
    out: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
    version: u16,

    fn integer(self: *Writer, comptime T: type, value: T) !void {
        const W = wireType(T);
        const dst = try self.out.addManyAsSlice(self.allocator, @sizeOf(W));
        std.mem.writeInt(W, dst[0..@sizeOf(W)], value, .little);
    }
};

const Reader = struct {
    rest: []const u8,
    version: u16,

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

// Narrow ints widen to whole bytes; `usize` always takes 8, so snapshots don't
// depend on host word size.
fn wireType(comptime T: type) type {
    if (T == usize) return u64;
    const i = @typeInfo(T).int;
    return @Int(i.signedness, (i.bits + 7) / 8 * 8);
}

// Wire order is frozen independent of struct layout, so hot/cold bus fields can
// be regrouped without changing the snapshot format or version.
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
    "exwaitcnt_lo",
    "exwaitcnt_hi",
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
    "host_keys",
    "matrix",
    "agb_print",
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
            if (T == GbRtc) {
                // Host wall-clock source and its last sample are host wiring.
                inline for (s.field_names) |name| {
                    if (comptime std.mem.eql(u8, name, "host_clock") or std.mem.eql(u8, name, "host_last")) continue;
                    try fields(io, &@field(ptr.*, name));
                }
                return;
            }
            if (T == GbSerial) {
                // The cable peer pointer is host wiring, not guest state.
                inline for (s.field_names) |name| {
                    if (comptime std.mem.eql(u8, name, "peer")) continue;
                    try fields(io, &@field(ptr.*, name));
                }
                return;
            }
            if (T == GbaSave) {
                // `inferred`/`ambiguous` are host loading hints from the CLI,
                // not guest state; the wire keeps the current save layout unchanged.
                inline for (s.field_names) |name| {
                    if (comptime (std.mem.eql(u8, name, "inferred") or std.mem.eql(u8, name, "ambiguous"))) continue;
                    try fields(io, &@field(ptr.*, name));
                }
                return;
            }
            if (T == GbaVideo.Affine) {
                // `latched_line` is a transient latch marker rebuilt from the bus
                // VCOUNT on restore; excluding it keeps the snapshot wire
                // layout for affine state unchanged.
                inline for (s.field_names) |name| {
                    if (comptime std.mem.eql(u8, name, "latched_line")) continue;
                    try fields(io, &@field(ptr.*, name));
                }
                if (!writing) ptr.latched_line = 0xff;
                return;
            }
            if (T == GbaSio) {
                // `irq_pending` is a transient handoff from a UART status edge to
                // the bus raise within the same access; it is not guest state and
                // stays out of the v1/v2 wire layout.
                inline for (s.field_names) |name| {
                    if (comptime std.mem.eql(u8, name, "irq_pending")) continue;
                    try fields(io, &@field(ptr.*, name));
                }
                if (!writing) ptr.irq_pending = false;
                return;
            }
            if (T == GbaDma.Channel) {
                // v2 writes the in-flight internal source pointer, ROM-boundary
                // glitch and shared ROM latch: they cannot be reconstructed from
                // src/dst for fixed/decrementing ROM endpoints or an in-flight
                // transfer. v1 omitted them; keep reading v1 by rebuilding the
                // best-effort approximation so existing save states still load.
                const is_transient = struct {
                    fn f(comptime name: []const u8) bool {
                        return std.mem.eql(u8, name, "intern") or std.mem.eql(u8, name, "glitch") or
                            std.mem.eql(u8, name, "rom_addr") or std.mem.eql(u8, name, "rom_used");
                    }
                }.f;
                inline for (s.field_names) |name| {
                    if (comptime is_transient(name)) {
                        if (io.version >= 2) try fields(io, &@field(ptr.*, name));
                    } else {
                        try fields(io, &@field(ptr.*, name));
                    }
                }
                if (!writing and io.version < 2) {
                    ptr.intern = ptr.src;
                    ptr.glitch = false;
                    ptr.rom_used = false;
                    if (ptr.dst >= 0x08000000 and ptr.dst < 0x0e000000) {
                        ptr.rom_addr = ptr.dst;
                        ptr.rom_used = true;
                    }
                    if (ptr.src >= 0x08000000 and ptr.src < 0x0e000000) {
                        ptr.rom_addr = ptr.src;
                        ptr.rom_used = true;
                    }
                }
                return;
            }
            if (T == GbaRtc) {
                // Host-local RTC source, UTC offset and pin bias are never
                // guest state; the wire stores RTC fields without the host-local clock
                // source, UTC offset or pin bias.
                inline for (s.field_names) |name| {
                    if (comptime (std.mem.eql(u8, name, "host_clock") or
                        std.mem.eql(u8, name, "utc_offset_minutes") or
                        std.mem.eql(u8, name, "host_bias"))) continue;
                    try fields(io, &@field(ptr.*, name));
                }
                return;
            }
            if (T == AgbPrint) {
                // The 64 KiB ring is only on the wire once a protect write allocated it.
                try fields(io, &ptr.protect);
                try fields(io, &ptr.allocated);
                try fields(io, &ptr.ctx);
                if (ptr.allocated) {
                    if (writing) {
                        try fields(io, ptr.buffer orelse return error.InvalidState);
                    } else {
                        if (!ptr.ensureAllocated()) return error.InvalidState;
                        try fields(io, ptr.buffer.?);
                    }
                } else if (!writing) {
                    ptr.release();
                }
                return;
            }
            if (T == GBA) {
                // Not serialized: rom, firmware, video_cache, the transient instruction
                // pipeline cache, or the debug-console fields (enable/string/sink/context).
                // Idle wake state is appended below; its probe/failure caches and counters stay
                // host-local, as does gbp_detection (config, not guest state).
                if (s.field_names.len != gba_fields.len + 17) @compileError("Review GBA snapshot fields");
                inline for (gba_fields) |name| try fields(io, &@field(ptr.*, name));
                var wake: GbaIdle.Wake = if (writing) ptr.idle.wakeState() else .{};
                try fields(io, &wake);
                if (!writing) {
                    if (!GbaIdle.validWake(wake) or (wake.waiting and !ptr.halted)) return error.InvalidState;
                    ptr.idle.restoreWake(wake);
                    ptr.irq_gather = 0;
                    ptr.timer_irq_phase = @splat(0);
                    ptr.irq_inflight = false;
                    ptr.irq_inflight_timer = false;
                }
                return;
            }
            inline for (s.field_names) |name| {
                if (@hasField(T, "step_hook") and comptime std.mem.eql(u8, name, "step_hook")) continue;
                // LDM^/STM^ read glitch lasts one instruction, so it is not guest state.
                if (@hasField(T, "ldm_glitch") and comptime (std.mem.eql(u8, name, "ldm_glitch") or std.mem.eql(u8, name, "ldm_glitch_read"))) {
                    if (!writing) @field(ptr.*, name) = false;
                    continue;
                }
                // MBC6 flash is a borrowed, read-only cart image.
                if (comptime T == GB and std.mem.eql(u8, name, "flash")) continue;
                if (comptime T == GB and (std.mem.eql(u8, name, "rom") or std.mem.eql(u8, name, "firmware") or std.mem.eql(u8, name, "sgb_phase"))) continue;
                // DMG tint is a host presentation option, not guest state.
                if (comptime T == GBVideo and (std.mem.eql(u8, name, "dmg_palette") or std.mem.eql(u8, name, "sgb_border"))) continue;
                if (comptime T == Audio and (std.mem.eql(u8, name, "samples") or std.mem.eql(u8, name, "sgb_mix"))) continue;
                if (comptime T == GB and std.mem.eql(u8, name, "boot")) {
                    var mapped = if (writing) ptr.boot != null else false;
                    try fields(io, &mapped);
                    if (!writing) ptr.boot = if (mapped) ptr.firmware orelse return error.InvalidState else null;
                    continue;
                }
                try fields(io, &@field(ptr.*, name));
            }
            if (T == Audio) {
                // Only live ring slots are stored. Keep the original head on restore.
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

// Reuses one stack frame for successive resets of a large machine.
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
    try std.testing.expectEqual(@as(u16, 2), std.mem.readInt(u16, bytes[4..6], .little));
    // Legacy v1 snapshots remain readable (DMA transient fields are rebuilt).
    const v1 = try encodeVersion(a, core, 1);
    defer a.free(v1);
    try std.testing.expectEqual(@as(u16, 1), std.mem.readInt(u16, v1[4..6], .little));
    core.gba.cpu.r[0] = 0;
    try decode(a, core, v1);
    try std.testing.expectEqual(123, core.gba.cpu.r[0]);
    try std.testing.expectEqual(@as(u16, 2), std.mem.readInt(u16, bytes[4..6], .little));
    bytes[4] ^= 1; // version 3
    try std.testing.expectError(error.UnsupportedStateVersion, decode(a, core, bytes));
    std.mem.writeInt(u16, bytes[4..6], 0, .little); // older than v1
    try std.testing.expectError(error.UnsupportedStateVersion, decode(a, core, bytes));
    std.mem.writeInt(u16, bytes[4..6], 2, .little);
    bytes[header] ^= 1;
    try std.testing.expectError(error.InvalidState, decode(a, core, bytes));
    // Recompute checksum on a short payload to fail after CPU regs decode.
    const end = bytes.len - 33;
    bytes[end..][0..32].* = digest(bytes[0..end]);
    try std.testing.expectError(error.InvalidState, decode(a, core, bytes[0 .. end + 32]));
    try std.testing.expectEqual(123, core.gba.cpu.r[0]);
}

test "snapshot rejects out-of-range EEPROM protocol fields" {
    const a = std.testing.allocator;
    const core = try a.create(Core);
    defer a.destroy(core);
    try core.initInto(.gba, &.{ 0, 0, 0, 0 }, null);
    core.gba.bus.save.kind = .eeprom512;
    core.gba.bus.save.address_bits = 254;
    const bytes = try encode(a, core);
    defer a.free(bytes);
    // A crafted or buggy state must fail validation before the next EEPROM
    // access can overflow `2 + address_bits` in writeBit.
    try std.testing.expectError(error.InvalidState, decode(a, core, bytes));
    core.gba.bus.save.address_bits = 14;
    core.gba.bus.save.input_bits = 81;
    const bytes2 = try encode(a, core);
    defer a.free(bytes2);
    try std.testing.expectError(error.InvalidState, decode(a, core, bytes2));
}

test "snapshot v2 preserves in-flight GBA DMA transient fields" {
    const a = std.testing.allocator;
    const core = try a.create(Core);
    defer a.destroy(core);
    try core.initInto(.gba, &.{ 0, 0, 0, 0 }, null);
    const ch = &core.gba.bus.dma.channels[1];
    ch.src = 0x08020000;
    ch.intern = 0x08020004;
    ch.glitch = true;
    ch.rom_addr = 0x0801fffc;
    ch.rom_used = true;
    const bytes = try encode(a, core);
    defer a.free(bytes);
    ch.intern = 0;
    ch.glitch = false;
    ch.rom_addr = 0;
    ch.rom_used = false;
    try decode(a, core, bytes);
    const restored = &core.gba.bus.dma.channels[1];
    try std.testing.expectEqual(@as(u32, 0x08020004), restored.intern);
    try std.testing.expect(restored.glitch);
    try std.testing.expectEqual(@as(u32, 0x0801fffc), restored.rom_addr);
    try std.testing.expect(restored.rom_used);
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
    // SGB snapshots use a separate tag; they don't load into plain DMG.
    core.* = try Core.init(.gb, &rom);
    try std.testing.expectError(error.StateModelMismatch, decode(a, core, bytes));
}

test "host DMG tint is not part of the snapshot wire" {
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

test "snapshot round trips VFame bootleg protocol state" {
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

test "snapshot round trips Battle Chip Gate SIO state" {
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

test "snapshot round trips Game Boy Player state" {
    const a = std.testing.allocator;
    const rom = [_]u8{ 0, 0, 0, 0 };
    const core = try a.create(Core);
    defer a.destroy(core);
    core.* = try Core.init(.gba, &rom);
    try core.attachGameBoyPlayer();
    core.gba.bus.host_keys = 0x123;
    if (core.gba.bus.sio.gbp) |*gbp| {
        gbp.tx_position = 9;
        gbp.rumble = true;
        gbp.inputs_posted = 2;
        gbp.keys_active = true;
    }
    const bytes = try encode(a, core);
    defer a.free(bytes);
    core.* = try Core.init(.gba, &rom);
    try decode(a, core, bytes);
    const gbp = core.gba.bus.sio.gbp orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u8, 9), gbp.tx_position);
    try std.testing.expect(gbp.rumble);
    try std.testing.expectEqual(@as(u8, 2), gbp.inputs_posted);
    try std.testing.expect(gbp.keys_active);
    try std.testing.expectEqual(@as(u16, 0x123), core.gba.bus.host_keys);
    try std.testing.expect(core.rumble());
    // A key-pattern phase outside 0..2 is invalid.
    core.gba.bus.sio.gbp.?.inputs_posted = 3;
    const bad_gbp = try encode(a, core);
    defer a.free(bad_gbp);
    try std.testing.expectError(error.InvalidState, decode(a, core, bad_gbp));
}

test "snapshot round trips host audio sample rate" {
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

test "snapshot round trips SOUNDBIAS DAC grid state and rejects a bad phase" {
    const a = std.testing.allocator;
    const rom: [512]u8 = @splat(0);
    const core = try a.create(Core);
    defer a.destroy(core);
    try initGbaTestCore(core, &rom);
    const dac = &core.gba.bus.audio.dac;
    dac.bias = 0xc200; // resolution 3, bias 0x200
    dac.dac_phase = 17;
    dac.dac_left = -1234;
    dac.dac_right = 5678;
    dac.dac_valid = true;
    const bytes = try encode(a, core);
    defer a.free(bytes);
    const restored = try a.create(Core);
    defer a.destroy(restored);
    try initGbaTestCore(restored, &rom);
    try decode(a, restored, bytes);
    const got = &restored.gba.bus.audio.dac;
    try std.testing.expectEqual(@as(u2, 3), got.resolution());
    try std.testing.expectEqual(@as(u16, 17), got.dac_phase);
    try std.testing.expectEqual(@as(i16, -1234), got.dac_left);
    try std.testing.expectEqual(@as(i16, 5678), got.dac_right);
    try std.testing.expect(got.dac_valid);
    // Resolution 3 has a 32-half-dot grid; 32 can never be a live phase.
    got.dac_phase = 32;
    const bad = try encode(a, restored);
    defer a.free(bad);
    try std.testing.expectError(error.InvalidState, decode(a, restored, bad));
}

noinline fn initGbaTestCore(core: *Core, rom: []const u8) !void {
    try core.initInto(.gba, rom, null);
}

test "snapshot wire omits the host-local inferred save hints" {
    const a = std.testing.allocator;
    const rom: [512]u8 = @splat(0);
    const core = try a.create(Core);
    defer a.destroy(core);
    try initGbaTestCore(core, &rom);
    core.gba.bus.save.kind = .flash64;
    core.gba.bus.save.inferred = false;
    core.gba.bus.save.ambiguous = false;
    const plain = try encode(a, core);
    defer a.free(plain);
    core.gba.bus.save.inferred = true;
    core.gba.bus.save.ambiguous = true;
    const hinted = try encode(a, core);
    defer a.free(hinted);
    try std.testing.expectEqualSlices(u8, plain, hinted);
    // Decode preserves the receiving host's hint instead of reading it from wire.
    core.gba.bus.save.inferred = true;
    core.gba.bus.save.ambiguous = true;
    const plain_copy = try a.dupe(u8, plain);
    defer a.free(plain_copy);
    try decode(a, core, plain_copy);
    try std.testing.expect(core.gba.bus.save.inferred and core.gba.bus.save.ambiguous);
    core.gba.bus.save.inferred = false;
    core.gba.bus.save.ambiguous = false;
    try decode(a, core, plain_copy);
    try std.testing.expect(!core.gba.bus.save.inferred and !core.gba.bus.save.ambiguous);
}

test "snapshot round trips pending auto save kind" {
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

test "snapshot round trips vbaBugCompat" {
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

test "snapshot round trips GBA flash/EEPROM settling state" {
    const a = std.testing.allocator;
    const rom: [512]u8 = @splat(0);
    const core = try a.create(Core);
    defer a.destroy(core);
    core.* = try Core.init(.gba, &rom);
    core.gba.bus.save.kind = .flash64;
    core.gba.bus.save.settle_cycles = 29999;
    core.gba.bus.save.settling_sector = 7;
    core.gba.bus.save.poll_toggle = true;
    core.gba.bus.save.data[0x7000] = 0x80;
    const bytes = try encode(a, core);
    defer a.free(bytes);
    const restored = try a.create(Core);
    defer a.destroy(restored);
    restored.* = try Core.init(.gba, &rom);
    try decode(a, restored, bytes);
    try std.testing.expectEqual(@as(u32, 29999), restored.gba.bus.save.settle_cycles);
    try std.testing.expectEqual(@as(u8, 7), restored.gba.bus.save.settling_sector);
    try std.testing.expect(restored.gba.bus.save.poll_toggle);
    try std.testing.expectEqual(@as(u8, 0x80), restored.gba.bus.save.data[0x7000]);
    // Values outside the modelled dust window or sector range are rejected.
    core.gba.bus.save.settle_cycles = GbaSave.eeprom_settle_cycles + 1;
    const bad = try encode(a, core);
    defer a.free(bad);
    try std.testing.expectError(error.InvalidState, decode(a, restored, bad));
    core.gba.bus.save.settle_cycles = 10;
    core.gba.bus.save.poll_toggle = false;
    core.gba.bus.save.settling_sector = 16;
    const bad_sector = try encode(a, core);
    defer a.free(bad_sector);
    try std.testing.expectError(error.InvalidState, decode(a, restored, bad_sector));
}

test "snapshot round trips GBA GPIO latch, shared pins and device edges" {
    const a = std.testing.allocator;
    const rom: [512]u8 = @splat(0);
    const core = try a.create(Core);
    defer a.destroy(core);
    core.* = try Core.init(.gba, &rom);
    const bus = &core.gba.bus;
    bus.rtc.enabled = true;
    bus.rtc.readable = true;
    bus.rtc.direction = 5;
    bus.rtc.write_latch = 9;
    bus.rtc.pin_state = 13;
    bus.rtc.touched = true;
    bus.rtc.sio = 2;
    bus.rtc.sck_edge = false;
    bus.gpio.solar = true;
    bus.gpio.solar_threshold = 42;
    bus.gpio.solar_pulses = 7;
    bus.gpio.light_edge = true;
    bus.gpio.gyro = true;
    bus.gpio.gyro_sample = 0x4982;
    bus.gpio.gyro_edge = true;
    bus.gpio.rumble = true;
    bus.gpio.rumble_motor = true;
    const bytes = try encode(a, core);
    defer a.free(bytes);
    const restored = try a.create(Core);
    defer a.destroy(restored);
    restored.* = try Core.init(.gba, &rom);
    try decode(a, restored, bytes);
    const rb = &restored.gba.bus;
    try std.testing.expectEqual(@as(u8, 5), rb.rtc.direction);
    try std.testing.expectEqual(@as(u8, 9), rb.rtc.write_latch);
    try std.testing.expectEqual(@as(u8, 13), rb.rtc.pin_state);
    try std.testing.expect(rb.rtc.touched and rb.rtc.readable and !rb.rtc.sck_edge);
    try std.testing.expectEqual(@as(u8, 2), rb.rtc.sio);
    try std.testing.expect(rb.gpio.solar and rb.gpio.gyro and rb.gpio.rumble);
    try std.testing.expectEqual(@as(u8, 42), rb.gpio.solar_threshold);
    try std.testing.expectEqual(@as(u8, 7), rb.gpio.solar_pulses);
    try std.testing.expect(rb.gpio.light_edge and rb.gpio.gyro_edge and rb.gpio.rumble_motor);
    try std.testing.expectEqual(@as(u16, 0x4982), rb.gpio.gyro_sample);
    // Out-of-range register fields are rejected as malformed.
    bus.rtc.direction = 16;
    const bad_direction = try encode(a, core);
    defer a.free(bad_direction);
    try std.testing.expectError(error.InvalidState, decode(a, restored, bad_direction));
    bus.rtc.direction = 5;
    bus.rtc.pin_state = 16;
    const bad_pins = try encode(a, core);
    defer a.free(bad_pins);
    try std.testing.expectError(error.InvalidState, decode(a, restored, bad_pins));
    bus.rtc.pin_state = 13;
    bus.rtc.write_latch = 16;
    const bad_latch = try encode(a, core);
    defer a.free(bad_latch);
    try std.testing.expectError(error.InvalidState, decode(a, restored, bad_latch));
    bus.rtc.write_latch = 9;
    bus.rtc.sio = 1;
    const bad_sio = try encode(a, core);
    defer a.free(bad_sio);
    try std.testing.expectError(error.InvalidState, decode(a, restored, bad_sio));
}

test "snapshot round trips idle wake state and rejects malformed idle, SIO and e-Reader state" {
    const a = std.testing.allocator;
    var rom: [512]u8 = @splat(0);
    @memcpy(rom[0xac..0xb0], "PSAE"); // e-Reader cart so the reader state is present
    const core = try a.create(Core);
    defer a.destroy(core);
    try core.initInto(.gba, &rom, null);
    const bus = &core.gba.bus;
    const restored = try a.create(Core);
    defer a.destroy(restored);
    try restored.initInto(.gba, &rom, null);

    bus.idle.loop_addr = 0x0800000c;
    bus.idle.extra_loops[0] = 0x08000020;
    bus.idle.extra_vcount[0] = true;
    bus.idle.extra_count = 1;
    bus.idle.poll_vcount = true;
    bus.idle.halt_pending = true;
    const idle_snapshot = try encode(a, core);
    defer a.free(idle_snapshot);
    try decode(a, restored, idle_snapshot);
    try std.testing.expectEqual(@as(u32, 0x0800000c), restored.gba.bus.idle.loop_addr);
    try std.testing.expectEqual(@as(u32, 0x08000020), restored.gba.bus.idle.extra_loops[0]);
    try std.testing.expect(restored.gba.bus.idle.extra_vcount[0] and restored.gba.bus.idle.extra_count == 1);
    try std.testing.expect(restored.gba.bus.idle.poll_vcount and restored.gba.bus.idle.halt_pending);
    try std.testing.expect(!restored.gba.bus.idle.waiting and !restored.gba.bus.idle.poll_keypad);

    // A parked idle loop requires the guest halted flag.
    bus.idle.halt_pending = false;
    bus.idle.waiting = true;
    const bad_waiting = try encode(a, core);
    defer a.free(bad_waiting);
    try std.testing.expectError(error.InvalidState, decode(a, restored, bad_waiting));
    // Waiting and halt_pending are mutually exclusive.
    bus.halted = true;
    bus.idle.halt_pending = true;
    const bad_both = try encode(a, core);
    defer a.free(bad_both);
    try std.testing.expectError(error.InvalidState, decode(a, restored, bad_both));
    // Four extra loops exceed the fixed three-slot table.
    bus.idle.waiting = false;
    bus.idle.halt_pending = false;
    bus.idle.extra_count = 4;
    const bad_count = try encode(a, core);
    defer a.free(bad_count);
    try std.testing.expectError(error.InvalidState, decode(a, restored, bad_count));
    bus.idle = .{};
    bus.halted = false;

    // SIO FIFO lengths and the transfer countdown have hard upper bounds.
    bus.sio.rx.len = 5;
    const bad_rx = try encode(a, core);
    defer a.free(bad_rx);
    try std.testing.expectError(error.InvalidState, decode(a, restored, bad_rx));
    bus.sio.rx.len = 0;
    bus.sio.tx.len = 5;
    const bad_tx = try encode(a, core);
    defer a.free(bad_tx);
    try std.testing.expectError(error.InvalidState, decode(a, restored, bad_tx));
    bus.sio.tx.len = 0;
    bus.sio.output.len = 5;
    const bad_output = try encode(a, core);
    defer a.free(bad_output);
    try std.testing.expectError(error.InvalidState, decode(a, restored, bad_output));
    bus.sio.output.len = 0;
    bus.sio.remaining = 31977;
    const bad_remaining = try encode(a, core);
    defer a.free(bad_remaining);
    try std.testing.expectError(error.InvalidState, decode(a, restored, bad_remaining));
    bus.sio.remaining = 31976;
    const max_remaining = try encode(a, core);
    defer a.free(max_remaining);
    try decode(a, restored, max_remaining);
    try std.testing.expectEqual(@as(u16, 31976), restored.gba.bus.sio.remaining);
    bus.sio.remaining = 0;

    // e-Reader queue size and scan window position are validated together.
    try std.testing.expect(bus.reader != null and restored.gba.bus.reader != null);
    bus.reader.?.queued = 17;
    const bad_queued = try encode(a, core);
    defer a.free(bad_queued);
    try std.testing.expectError(error.InvalidState, decode(a, restored, bad_queued));
    bus.reader.?.queued = 0;
    bus.reader.?.x = 4201;
    const bad_x = try encode(a, core);
    defer a.free(bad_x);
    try std.testing.expectError(error.InvalidState, decode(a, restored, bad_x));
    bus.reader.?.x = -25;
    const bad_neg_x = try encode(a, core);
    defer a.free(bad_neg_x);
    try std.testing.expectError(error.InvalidState, decode(a, restored, bad_neg_x));
    bus.reader.?.x = 0;
    bus.reader.?.y = 130;
    const bad_y = try encode(a, core);
    defer a.free(bad_y);
    try std.testing.expectError(error.InvalidState, decode(a, restored, bad_y));
    bus.reader.?.y = 129;
    bus.reader.?.x = -24;
    bus.reader.?.queued = 16;
    bus.reader.?.head = 15;
    const good_reader = try encode(a, core);
    defer a.free(good_reader);
    try decode(a, restored, good_reader);
    try std.testing.expectEqual(@as(i32, -24), restored.gba.bus.reader.?.x);
    try std.testing.expectEqual(@as(u32, 129), restored.gba.bus.reader.?.y);
    try std.testing.expectEqual(@as(u4, 15), restored.gba.bus.reader.?.head);
    try std.testing.expectEqual(@as(u8, 16), restored.gba.bus.reader.?.queued);
}

test "snapshot round trips GB cartridge-bus open-bus latch and rejects bad decay" {
    const a = std.testing.allocator;
    const rom: [0x8000]u8 = @splat(0);
    const core = try a.create(Core);
    defer a.destroy(core);
    core.* = try Core.init(.gb, &rom);
    const bus = &core.gb.bus;
    try std.testing.expectEqual(@as(u8, 0xff), bus.cart_bus);
    try std.testing.expectEqual(@as(u16, 0), bus.cart_bus_pc);
    try std.testing.expectEqual(@as(u8, 4), bus.cart_bus_decay);
    bus.cart_bus = 0x7e;
    bus.cart_bus_pc = 0x1234;
    bus.cart_bus_decay = 3;
    const bytes = try encode(a, core);
    defer a.free(bytes);
    const restored = try a.create(Core);
    defer a.destroy(restored);
    restored.* = try Core.init(.gb, &rom);
    try decode(a, restored, bytes);
    try std.testing.expectEqual(@as(u8, 0x7e), restored.gb.bus.cart_bus);
    try std.testing.expectEqual(@as(u16, 0x1234), restored.gb.bus.cart_bus_pc);
    try std.testing.expectEqual(@as(u8, 3), restored.gb.bus.cart_bus_decay);
    bus.cart_bus_decay = 0;
    const zero_decay = try encode(a, core);
    defer a.free(zero_decay);
    try std.testing.expectError(error.InvalidState, decode(a, restored, zero_decay));
    bus.cart_bus_decay = 5;
    const big_decay = try encode(a, core);
    defer a.free(big_decay);
    try std.testing.expectError(error.InvalidState, decode(a, restored, big_decay));
}

test "snapshot round trips GB KEY0 latch and FF50 state" {
    const a = std.testing.allocator;
    const rom: [0x8000]u8 = @splat(0);
    const core = try a.create(Core);
    defer a.destroy(core);
    core.* = try Core.init(.gbc, &rom);
    core.gb.bus.key0 = 0x04;
    core.gb.bus.io[0x50] = 0x12;
    const bytes = try encode(a, core);
    defer a.free(bytes);
    const restored = try a.create(Core);
    defer a.destroy(restored);
    restored.* = try Core.init(.gbc, &rom);
    try decode(a, restored, bytes);
    try std.testing.expectEqual(@as(u8, 0x04), restored.gb.bus.key0);
    try std.testing.expectEqual(@as(u8, 0x12), restored.gb.bus.io[0x50]);
}

test "snapshot round trips MBC7 latch, host tilt flag and EEPROM state" {
    const a = std.testing.allocator;
    const rom = try a.alloc(u8, 0x8000);
    defer a.free(rom);
    @memset(rom, 0);
    rom[0x147] = 0x22;
    const core = try a.create(Core);
    defer a.destroy(core);
    core.* = undefined;
    try core.initInto(.gb, rom, null);
    try std.testing.expectEqual(.mbc7, core.gb.bus.mapper);
    core.gb.bus.mbc7.has_tilt = true;
    core.gb.bus.mbc7.tilt_x = 0x8271;
    core.gb.bus.mbc7.tilt_y = 0x8123;
    core.gb.bus.mbc7.latch = 0x11;
    core.gb.bus.mbc7.pins = 0x81;
    core.gb.bus.mbc7.writable = true;
    core.gb.bus.mbc7.shift = 0x5a5a;
    core.gb.bus.mbc7.bits = 7;
    core.gb.bus.mbc7.address = 0x55;
    core.gb.bus.mbc7.phase = .output;
    core.gb.bus.ram_enabled = true;
    core.gb.bus.ram_bank = 0x40;
    const bytes = try encode(a, core);
    defer a.free(bytes);
    const restored = try a.create(Core);
    defer a.destroy(restored);
    restored.* = undefined;
    try restored.initInto(.gb, rom, null);
    try decode(a, restored, bytes);
    const m = &restored.gb.bus;
    try std.testing.expect(m.mbc7.has_tilt and m.mbc7.tilt_x == 0x8271 and m.mbc7.tilt_y == 0x8123);
    try std.testing.expectEqual(@as(u8, 0x11), m.mbc7.latch);
    try std.testing.expectEqual(@as(u8, 0x81), m.mbc7.pins);
    try std.testing.expect(m.mbc7.writable and m.mbc7.phase == .output);
    try std.testing.expectEqual(@as(u16, 0x5a5a), m.mbc7.shift);
    try std.testing.expectEqual(@as(u8, 7), m.mbc7.bits);
    try std.testing.expectEqual(@as(u7, 0x55), m.mbc7.address);
    try std.testing.expect(m.ram_enabled and m.ram_bank == 0x40);
}

test "snapshot round trips GB noise accumulation and rejects bad bounds" {
    const a = std.testing.allocator;
    const rom = try a.alloc(u8, 0x8000);
    defer a.free(rom);
    @memset(rom, 0);
    const core = try a.create(Core);
    defer a.destroy(core);
    core.* = undefined;
    try core.initInto(.gb, rom, null);
    core.gb.bus.audio.noise_sum = -1234;
    core.gb.bus.audio.noise_count = 150;
    const bytes = try encode(a, core);
    defer a.free(bytes);
    const restored = try a.create(Core);
    defer a.destroy(restored);
    restored.* = undefined;
    try restored.initInto(.gb, rom, null);
    try decode(a, restored, bytes);
    try std.testing.expectEqual(@as(i32, -1234), restored.gb.bus.audio.noise_sum);
    try std.testing.expectEqual(@as(u32, 150), restored.gb.bus.audio.noise_count);
    // More accumulated steps than a sample window can hold is invalid.
    core.gb.bus.audio.noise_count = 4097;
    core.gb.bus.audio.noise_sum = 0;
    const bad_count = try encode(a, core);
    defer a.free(bad_count);
    try std.testing.expectError(error.InvalidState, decode(a, restored, bad_count));
    // The signed sum cannot exceed 15 per accumulated step.
    core.gb.bus.audio.noise_count = 10;
    core.gb.bus.audio.noise_sum = 151;
    const bad_sum = try encode(a, core);
    defer a.free(bad_sum);
    try std.testing.expectError(error.InvalidState, decode(a, restored, bad_sum));
}

test "snapshot round trips Matrix Memory and AGB Print state" {
    const a = std.testing.allocator;
    const rom = try a.alloc(u8, 0x200);
    defer a.free(rom);
    @memset(rom, 0);
    const core = try a.create(Core);
    defer a.destroy(core);
    core.* = undefined;
    try core.initInto(.gba, rom, null);
    core.gba.bus.matrix = .{};
    core.gba.bus.matrix.?.reset();
    core.gba.bus.matrix.?.cmd = 0x11;
    core.gba.bus.matrix.?.paddr = 0x123456;
    core.gba.bus.matrix.?.vaddr = 0x1200;
    core.gba.bus.matrix.?.size = 0x400;
    core.gba.bus.matrix.?.mappings[9] = 0x400;
    core.gba.bus.agb_print.protect = 0x20;
    try std.testing.expect(core.gba.bus.agb_print.ensureAllocated());
    core.gba.bus.agb_print.ctx = .{ 0x1111, 0xfd, 0x10, 0x12 };
    core.gba.bus.agb_print.buffer.?[0x10] = 'H';
    core.gba.bus.agb_print.buffer.?[0x11] = 'i';
    const bytes = try encode(a, core);
    defer a.free(bytes);
    const restored = try a.create(Core);
    defer a.destroy(restored);
    restored.* = undefined;
    try restored.initInto(.gba, rom, null);
    try decode(a, restored, bytes);
    const m = restored.gba.bus.matrix orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u32, 0x11), m.cmd);
    try std.testing.expectEqual(@as(u32, 0x123456), m.paddr);
    try std.testing.expectEqual(@as(u32, 0x1200), m.vaddr);
    try std.testing.expectEqual(@as(u32, 0x400), m.size);
    try std.testing.expectEqual(@as(u32, 0x400), m.mappings[9]);
    const p = &restored.gba.bus.agb_print;
    try std.testing.expect(p.allocated and p.protect == 0x20);
    try std.testing.expectEqualSlices(u16, &.{ 0x1111, 0xfd, 0x10, 0x12 }, &p.ctx);
    try std.testing.expect(p.buffer != null);
    try std.testing.expectEqual(@as(u8, 'H'), p.buffer.?[0x10]);
    try std.testing.expectEqual(@as(u8, 'i'), p.buffer.?[0x11]);
    // A Matrix virtual address with invalid bits is rejected by decode.
    core.gba.bus.matrix.?.vaddr = 0x1001;
    const bad = try encode(a, core);
    defer a.free(bad);
    try std.testing.expectError(error.InvalidState, decode(a, restored, bad));
}

test "snapshot capacity hint covers the largest encoded machine" {
    const a = std.testing.allocator;
    const rom: [512]u8 = @splat(0);
    const core = try a.create(Core);
    defer a.destroy(core);
    try core.initInto(.gba, &rom, null);
    try std.testing.expect(core.gba.bus.agb_print.ensureAllocated());
    const gba_bytes = try encode(a, core);
    defer a.free(gba_bytes);
    core.gba.bus.agb_print.release();
    try std.testing.expect(gba_bytes.len <= capacityHint(core));
    try core.initInto(.sgb, &rom, null);
    const audio = &core.gb.bus.audio;
    @memset(audio.samples[0..], .{ 0, 0 });
    audio.head = 0;
    audio.count = audio.samples.len;
    const gb_bytes = try encode(a, core);
    defer a.free(gb_bytes);
    try std.testing.expect(gb_bytes.len <= capacityHint(core));
}

test "failed snapshot decode leaves the live AGB Print ring intact" {
    const a = std.testing.allocator;
    const rom: [4]u8 = .{ 0, 0, 0, 0 };
    const source = try a.create(Core);
    defer {
        source.deinit();
        a.destroy(source);
    }
    try source.initInto(.gba, &rom, null);
    // Snapshot without an AGB Print ring (allocated=false on the wire).
    const plain = try encode(a, source);
    defer a.free(plain);

    const live = try a.create(Core);
    defer {
        live.deinit();
        a.destroy(live);
    }
    try live.initInto(.gba, &rom, null);
    const p = &live.gba.bus.agb_print;
    p.protect = 0x20;
    try std.testing.expect(p.ensureAllocated());
    p.buffer.?[0x10] = 'H';
    p.buffer.?[0x11] = 'i';
    // Same snapshot plus one stray byte before a recomputed checksum: all
    // fields decode, then the trailing-byte check rejects the payload.
    var bad: std.ArrayList(u8) = .empty;
    defer bad.deinit(a);
    try bad.appendSlice(a, plain[0 .. plain.len - 32]);
    try bad.append(a, 0);
    var sum: Digest = undefined;
    std.crypto.hash.Blake3.hash(bad.items, &sum, .{});
    try bad.appendSlice(a, &sum);
    try std.testing.expectError(error.InvalidState, decode(a, live, bad.items));
    try std.testing.expect(p.allocated and p.buffer != null);
    try std.testing.expectEqual(@as(?u16, 0x6948), p.load16(0x08fd0010));
}

test "successful snapshot decode replaces or drops the live AGB Print ring" {
    const a = std.testing.allocator;
    const rom: [4]u8 = .{ 0, 0, 0, 0 };
    const source = try a.create(Core);
    defer {
        source.deinit();
        a.destroy(source);
    }
    try source.initInto(.gba, &rom, null);
    const sp = &source.gba.bus.agb_print;
    try std.testing.expect(sp.ensureAllocated());
    sp.protect = 0x20;
    sp.buffer.?[0x10] = 'H';
    sp.buffer.?[0x11] = 'i';
    const with_ring = try encode(a, source);
    defer a.free(with_ring);
    sp.release();
    const plain = try encode(a, source);
    defer a.free(plain);

    const live = try a.create(Core);
    defer {
        live.deinit();
        a.destroy(live);
    }
    try live.initInto(.gba, &rom, null);
    const lp = &live.gba.bus.agb_print;
    try std.testing.expect(lp.ensureAllocated());
    lp.buffer.?[0x10] = 'X';
    const old_buffer = lp.buffer.?;
    try decode(a, live, with_ring);
    try std.testing.expect(lp.allocated);
    const new_buffer = lp.buffer.?;
    try std.testing.expect(new_buffer != old_buffer);
    try std.testing.expectEqual(@as(?u16, 0x6948), lp.load16(0x08fd0010));
    // A snapshot without a ring drops the live one instead of keeping stale state.
    try decode(a, live, plain);
    try std.testing.expect(!lp.allocated and lp.buffer == null);
}

test "snapshot round trips EXWAITCNT and EWRAM wait timing" {
    const a = std.testing.allocator;
    const core = try a.create(Core);
    defer a.destroy(core);
    core.* = undefined;
    try core.initInto(.gba, &.{ 0, 0, 0, 0 }, null);
    const b = &core.gba.bus;
    try std.testing.expectEqual(@as(u16, 0x0d00), b.read16(0x04000802));
    try std.testing.expectEqual(@as(u8, 2), b.timing.ewram_wait);
    b.write16(0x04000800, 0x1234);
    try std.testing.expectEqual(@as(u16, 0x1234), b.read16(0x04000800));
    b.write16(0x04000802, 0x0c55);
    try std.testing.expectEqual(@as(u16, 0x0c00), b.read16(0x04000802));
    try std.testing.expectEqual(@as(u8, 3), b.timing.ewram_wait);
    const bytes = try encode(a, core);
    defer a.free(bytes);
    const restored = try a.create(Core);
    defer a.destroy(restored);
    restored.* = undefined;
    try restored.initInto(.gba, &.{ 0, 0, 0, 0 }, null);
    try decode(a, restored, bytes);
    const rb = &restored.gba.bus;
    try std.testing.expectEqual(@as(u16, 0x1234), rb.read16(0x04000800));
    try std.testing.expectEqual(@as(u16, 0x0c00), rb.read16(0x04000802));
    try std.testing.expectEqual(@as(u8, 3), rb.timing.ewram_wait);
    try std.testing.expectEqual(@as(u8, 4), rb.timing.cost(0x02000000, 2, false));
    try std.testing.expectEqual(@as(u8, 8), rb.timing.cost(0x02000000, 4, false));
    // Invalid EXWAITCNT low bits and a zero EWRAM wait are rejected.
    core.gba.bus.exwaitcnt_hi = 0x0c01;
    const bad_low = try encode(a, core);
    defer a.free(bad_low);
    try std.testing.expectError(error.InvalidState, decode(a, restored, bad_low));
    core.gba.bus.exwaitcnt_hi = 0x0c00;
    core.gba.bus.timing.ewram_wait = 0;
    const bad_wait = try encode(a, core);
    defer a.free(bad_wait);
    try std.testing.expectError(error.InvalidState, decode(a, restored, bad_wait));
    core.gba.bus.timing.ewram_wait = 16;
    const bad_high = try encode(a, core);
    defer a.free(bad_high);
    try std.testing.expectError(error.InvalidState, decode(a, restored, bad_high));
}
