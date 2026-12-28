// SPDX-License-Identifier: MPL-2.0
//! Versioned machine snapshots: magic, model, image digests, machine fields +
//! a BLAKE3 trailer. Never embed ROM/firmware bytes. BLAKE3 detects damage
//! only, not authenticity — load only from trusted sources.
const std = @import("std");
const Core = @import("core.zig").Core;
const Audio = @import("audio.zig");
const GbaAudio = @import("gba/audio.zig");
const GB = @import("gb.zig");
const GBA = @import("gba.zig");
const GBVideo = @import("gb/video.zig");
const GbaSave = @import("gba/save.zig");
const GbaIdle = @import("gba/idle.zig");
const GbaSio = @import("gba/sio.zig");
const GbSerial = @import("gb/serial.zig").Serial;
const GbRtc = @import("gb/rtc.zig").Rtc;
const GbDma = @import("gb/dma.zig").Dma;
const AgbPrint = @import("gba/cartridge/agbprint.zig");
const GbaRtc = @import("gba/rtc.zig");
const GbaDma = @import("gba/dma.zig");
const GbaVideo = @import("gba/video.zig");
const GbaTiming = @import("gba/timing.zig");
const GbaMulticart = @import("gba/cartridge/multicart.zig").Multicart;
const GbMappers = @import("cartridge/mappers.zig");
const registers = @import("gba/register_map.zig");

// Layout: MIYU | version (LE16) | model | ROM/fw digests (0 if absent) |
// machine fields | BLAKE3 over all prior bytes. Only live audio slots are
// hashed, not borrowed images. Bump `version` on any change to field order,
// width, enum tag or meaning. Current format is v3 (v3 appends the GB MBC6
// external flash payload after the normal machine fields); v2 remains readable
// with its in-flight GBA DMA state and v1 with the old reconstructed DMA
// fields. Independent of MIYU_ABI_VERSION. See docs/verification.md and
// CHANGELOG.md.
const version = 3;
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

/// Exact byte length of the snapshot `encode` would produce for `core`. Used
/// by hosts for size queries without serializing or hashing the state.
pub fn encodedLen(core: *const Core) !usize {
    return encodedLenVersion(core, version);
}

fn encodedLenVersion(core: *const Core, format_version: u16) !usize {
    var sizer: Sizer = .{ .version = format_version };
    switch (core.*) {
        inline else => |*m| try fields(&sizer, m),
    }
    const tail: usize = if (format_version >= 3) flashTailLen(core) else 0;
    return header + sizer.total + tail + @sizeOf(Digest);
}

/// Writes the current snapshot into caller-provided storage without
/// allocating and returns the encoded prefix. `out.len` must be at least
/// `encodedLen(core)` (a larger buffer is fine; only the prefix is used).
pub fn encodeInto(core: *const Core, out: []u8) ![]u8 {
    const len = try encodedLen(core);
    if (out.len < len) return error.BufferTooSmall;
    return encodeIntoVersion(core, out[0..len], version);
}

/// Materializes a deferred GBA DAC grid sample before reading guest state, so
/// the snapshot wire carries the same voice/DAC values as the eager reference.
fn flushDeferred(core: *const Core) void {
    switch (core.*) {
        .gb => {},
        .gba => |*m| {
            const machine = @constCast(m);
            machine.bus.audio.syncDebt();
            machine.bus.audio.psg.flushGbaPending(&machine.bus.audio.dac);
            machine.bus.timer_phase = machine.bus.timerPhase();
        },
    }
}

/// Encodes using an explicit wire version (tests exercise reading legacy v1).
/// One pass: a growable list sized by the struct upper bound lets every field
/// append directly, then `toOwnedSlice` trims it. This beats two traversals
/// (Sizer + slice Writer) for the hot `Core.saveState` path on GB.
fn encodeVersion(allocator: std.mem.Allocator, core: *const Core, format_version: u16) ![]u8 {
    flushDeferred(core);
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
    var writer: ListWriter = .{ .out = &out, .allocator = allocator, .version = format_version };
    switch (core.*) {
        inline else => |*m| try fields(&writer, m),
    }
    if (format_version >= 3) try encodeFlashTail(core, &writer);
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
        .gb => |*m| @sizeOf(GB) + 256 + (if (m.bus.flash != null and m.bus.flashSize() != 0) 1 + m.bus.flashSize() else 1),
        .gba => @sizeOf(GBA) + @as(usize, AgbPrint.size) + 256,
    };
}

// v3 tail: one presence byte, then the full external flash when a buffer is
// attached. GBA has no tail; v1/v2 snapshots contain neither. The bytes are
// appended after the normal field traversal so all older layouts stay intact.
fn flashTailLen(core: *const Core) usize {
    return switch (core.*) {
        .gb => |*m| blk: {
            const size = m.bus.flashSize();
            if (size != 0 and m.bus.flash != null) break :blk 1 + size;
            break :blk 1;
        },
        .gba => 0,
    };
}

fn encodeFlashTail(core: *const Core, writer: anytype) !void {
    switch (core.*) {
        .gb => |*m| {
            const size = m.bus.flashSize();
            if (size != 0) {
                if (m.bus.flash) |flash| {
                    const bytes: []const u8 = flash[0..];
                    try writer.integer(u8, 1);
                    try writer.raw(bytes[0..size]);
                    return;
                }
            }
            try writer.integer(u8, 0);
        },
        .gba => {},
    }
}

fn encodeIntoVersion(core: *const Core, out: []u8, format_version: u16) ![]u8 {
    flushDeferred(core);
    std.debug.assert(out.len >= header + @sizeOf(Digest));
    const body_end = out.len - @sizeOf(Digest);
    out[0..4].* = "MIYU".*;
    std.mem.writeInt(u16, out[4..6], format_version, .little);
    out[6] = modelTag(core);
    out[7..71].* = imageDigests(core);
    var writer: Writer = .{ .out = out[header..body_end], .version = format_version };
    switch (core.*) {
        inline else => |*m| try fields(&writer, m),
    }
    if (format_version >= 3) try encodeFlashTail(core, &writer);
    if (writer.pos != writer.out.len) return error.InvalidState;
    out[body_end..][0..@sizeOf(Digest)].* = digest(out[0..body_end]);
    return out;
}

/// PSG state shared by both machines: the host sample rate stays in the
/// public 8-192 kHz range, the resampler phase stays inside one half-dot
/// period, and the high-pass charge stays small enough that 16.16 capacitor
/// arithmetic cannot overflow i32 for any i32 capacitor value. The noise
/// accumulator bounds keep `noiseLevel`'s i32 cast/divide well-defined.
fn validPsg(psg: *const Audio) bool {
    return psg.sample_rate >= Audio.min_sample_rate and psg.sample_rate <= Audio.max_sample_rate and
        psg.sample_phase < 2 * 4194304 and psg.dmg_charge >= 0 and psg.dmg_charge <= 32768 and
        psg.noise_count <= 4096 and
        @as(i64, psg.noise_sum) <= 15 * @as(i64, psg.noise_count) and
        @as(i64, psg.noise_sum) >= -15 * @as(i64, psg.noise_count);
}

/// GBA SIO queue and UART protocol bounds. Queues hold at most the active
/// 1/4-byte FIFO; an in-flight UART frame always has a queued TX byte with TX
/// enabled (`tick` pops it on completion), and the gate state machine only
/// visits -1..8. Violations would index past the FIFO or overflow `state`.
fn validSio(sio: *const GbaSio) bool {
    if (sio.rx.len > sio.rx.bytes.len or sio.tx.len > sio.tx.bytes.len or
        sio.output.len > sio.output.bytes.len or sio.remaining > GbaSio.max_remaining) return false;
    if (sio.gbp) |gbp| if (gbp.inputs_posted > 2) return false;
    if (sio.battlechip) |chip| if (chip.state < -1 or chip.state > 8) return false;
    const uart_active = sio.rcnt & 0x80 == 0 and (sio.config >> 4) & 3 == 3;
    if (uart_active) {
        const capacity: u8 = if (sio.config & 1 != 0) 4 else 1;
        if (sio.rx.len > capacity or sio.tx.len > capacity) return false;
        if (sio.remaining != 0 and (sio.tx.len == 0 or sio.config & 0x04 == 0)) return false;
    }
    return true;
}

/// DMA channels parked in `ready` always have beats left, and counts stay
/// within the hardware 14/16-bit limits. `beat` decrements `left` without a
/// zero check, so an empty ready channel would underflow.
fn validDma(dma: *const GbaDma) bool {
    for (dma.channels, 0..) |ch, i| {
        if (ch.left > 65536 or ch.start_count > 65536) return false;
        if (dma.ready & (@as(u4, 1) << @intCast(i)) != 0 and ch.left == 0) return false;
    }
    return true;
}

fn allowedWait(value: u8, comptime allowed: []const u8) bool {
    for (allowed) |v| if (value == v) return true;
    return false;
}

/// WAITCNT decoding only produces these wait tuples; arbitrary bytes could
/// make `refill` underflow `first + second - 2` or charge nonsense.
fn validTiming(t: *const GbaTiming) bool {
    if (t.ewram_wait == 0 or t.ewram_wait > 15) return false;
    if (!allowedWait(t.sram_wait, &.{ 3, 4, 5, 9 })) return false;
    for (0..3) |i| {
        if (!allowedWait(t.first_wait[i], &.{ 3, 4, 5, 9 })) return false;
        if (!allowedWait(t.seq_wait[i], &.{ 2, 3, 5, 9 })) return false;
    }
    return true;
}

/// GBA RTC calendar bytes are always in range: guest writes validate the
/// decoded calendar before storing it, `advance` normalizes carries, and
/// `fraction` stays below one second (1 << 24 cycles, `hz` in gba/rtc.zig).
/// Arbitrary bytes would otherwise overflow `fraction` in `tick` and feed
/// out-of-range dates into `advance`.
fn validGbaRtc(rtc: *const GbaRtc) bool {
    if (rtc.fraction >= 1 << 24) return false;
    const c = rtc.clock;
    if (c[0] >= 100 or c[1] < 1 or c[1] > 12 or c[3] >= 7 or c[4] >= 24 or c[5] >= 60 or c[6] >= 60) return false;
    const days: u8 = switch (c[1]) {
        2 => if (c[0] % 4 == 0) 29 else 28,
        4, 6, 9, 11 => 30,
        else => 31,
    };
    return c[2] >= 1 and c[2] <= days;
}

/// GB MBC3 RTC registers are guest-writable through 6/5/8/8-bit masks, so
/// live and latched values may legitimately hold seconds/minutes 0..63, hours
/// 0..31, any day-low byte and only bits 0/6/7 of day-high. Wider values,
/// reserved day-high bits and a cycle counter at or past one second are never
/// produced by the machine; `cycles + cycles` would overflow u32 in `tick`.
fn validGbRtc(rtc: *const GbRtc) bool {
    if (rtc.cycles >= 4194304) return false;
    for ([_][5]u8{ rtc.regs, rtc.snapshot }) |regs| {
        if (regs[0] > 63 or regs[1] > 63 or regs[2] > 31 or regs[4] & 0x3e != 0) return false;
    }
    return true;
}

/// GB PPU counters that index the FIFO, sprite list, window or pixel row are
/// all bounded by the scanline geometry. A crafted mode/dot/line combination
/// would otherwise slip past `line`/`dot`/`mode` alone and panic in `tick` or
/// `compose` (for example mode 3 on a VBlank line, `x > 160`, a FIFO longer
/// than 8, `window_x` past 167, or `next_sprite` beyond the selected count).
fn validGbVideo(v: *const GBVideo) bool {
    const visible = v.line < 144;
    if (v.x > 160 or v.fifo_left > 8 or v.window_x > 167 or v.window_y > 144 or
        v.next_sprite > v.sprites.len or v.count > v.sprites.len) return false;
    if (!visible and v.mode != 1) return false;
    if (v.mode == 3 and !visible) return false;
    if (v.mode == 2 and v.dot > 80) return false;
    return true;
}

/// GB OAM DMA / HDMA progress counters. `tickOam` computes
/// `160 - remaining / 4`, `copyByte` subtracts one byte/block and only runs
/// while a block is active, so these ranges and implications must hold for a
/// decoded snapshot instead of underflowing or slicing out of bounds.
fn validGbDma(d: *const GbDma) bool {
    if (d.remaining > 640 or d.delay > 8 or d.left > 16 or d.steps > 128) return false;
    if (d.left != 0 and d.steps == 0) return false;
    if (d.on and d.left == 0) return false;
    return true;
}

/// Multicart remap windows must stay inside the borrowed ROM; otherwise
/// `activeRom` and the memory fast path slice out of bounds.
fn validMulticart(mc: *const GbaMulticart, rom_len: usize) bool {
    if (@as(usize, mc.full_size) != rom_len or mc.bank > 15 or mc.size > 64 or mc.settle > 300) return false;
    if (@as(usize, mc.active_offset) > rom_len) return false;
    return @as(usize, mc.active_size) <= rom_len - @as(usize, mc.active_offset);
}

/// Restores a snapshot from `encode` (same version/model/ROM/firmware). Decodes
/// into a scratch machine first, so `core` is untouched on failure. Errors:
/// `InvalidState`, `UnsupportedStateVersion`, `StateModelMismatch`,
/// `StateImageMismatch`, `MissingFlashBuffer`, `OutOfMemory`.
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
    var decoded_flash: ?[]const u8 = null;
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
            if (data_version >= 3) {
                const flash_state = try reader.integer(u8);
                if (flash_state == 1) {
                    decoded_flash = try reader.take(GbMappers.flash_size);
                } else if (flash_state != 0) return error.InvalidState;
            }
            const v = &m.bus.video;
            if (m.bus.ram_size != orig_ram_size or m.bus.mapper != orig_mapper or
                v.cgb != orig_video_cgb or v.cgb_hw != orig_video_cgb_hw or
                m.bus.cgb_hw != orig_cgb_hw or v.bank > 1 or v.count > v.sprites.len or
                v.line >= 154 or v.dot >= 456 or v.mode > 3 or !validGbVideo(v) or
                !validGbDma(&m.bus.dma) or
                m.bus.cart_bus_decay == 0 or m.bus.cart_bus_decay > 4 or
                !validPsg(&m.bus.audio) or !m.bus.audio.external_frame or
                !validGbRtc(&m.bus.rtc) or
                m.bus.flash_target >= GbMappers.flash_size or m.bus.io[0x70] > 7) return error.InvalidState;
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
            // At the start of a line's mode 2 the scan resets `count` to 0 but
            // keeps `next_sprite` from the previous line until mode 3 restarts
            // the sprite list, so `next_sprite` may exceed `count` (both stay
            // within the ten-entry list). Mode 3's `compose` walks
            // `sprites[0..next_sprite]`, so every slot either bound can expose
            // must be a valid, aligned OAM offset.
            for (v.sprites[0..@max(v.count, v.next_sprite)]) |offset| if (offset >= v.oam.len or offset % 4 != 0) return error.InvalidState;
            const decoded_model: u8 = m.bus.model.snapshotTag();
            if (reader.rest.len != 0 or decoded_model != expected_model) return error.InvalidState;
            if (decoded_flash != null and (m.bus.flash == null or m.bus.flashSize() != GbMappers.flash_size))
                return error.MissingFlashBuffer;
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
                // y counts status writes until it matches the guest-configured
                // row count (any u16 from the serial settings), so it can pass
                // 129; sample() only consumes rows 10..129 and ignores the rest.
                if (device.queued > device.cards.len or device.x < -24 or device.x > 4200)
                    return error.InvalidState;
            }
            if (b.dot >= 1232 or b.save.block >= 1024 or (b.save.bank != 0 and b.save.bank != 65536) or
                (b.save.address_bits != 6 and b.save.address_bits != 14) or
                b.save.input_bits > 2 + 14 + 64 or b.save.output_bits > 68 or
                b.save.settle_cycles > GbaSave.eeprom_settle_cycles or
                (b.save.settling_sector > 15 and b.save.settling_sector != 0xff) or
                b.exwaitcnt_hi & 0x00ff != 0 or !validTiming(&b.timing) or
                !validGbaRtc(&b.rtc) or
                b.rtc.direction > 15 or b.rtc.write_latch > 15 or b.rtc.pin_state > 15 or
                (b.rtc.sio != 0 and b.rtc.sio != 2) or
                b.rtc.index > b.rtc.length or b.rtc.length > b.rtc.buffer.len) return error.InvalidState;
            if (!validSio(&b.sio) or !validDma(&b.dma) or
                b.timers_enabled & 0xf0 != 0 or b.timer_reloaded & 0xf0 != 0) return error.InvalidState;
            // The GBA PSG uses the internal sequencer, not GB DIV edges, and keeps
            // its auto-clock frame counter below one 8192-dot sequencer period.
            if (b.audio.psg.external_frame or b.audio.psg.frame_cycles >= 16384 or !validPsg(&b.audio.psg))
                return error.InvalidState;
            if (b.multicart) |mc| if (!validMulticart(&mc, b.rom.len)) return error.InvalidState;
            // Matrix Memory stores the guest-written registers verbatim after
            // their write masks: vaddr is masked to 23 bits (unaligned values
            // included), size is `value << 9` (any u32 multiple of 0x200, or
            // zero) and paddr to 26 bits. remap() validates before using them
            // and the mapping table is the only state translated() reads, so
            // misaligned or oversized register values are reachable and must
            // not be rejected; values outside those write masks are not.
            if (b.matrix) |mx| if (mx.vaddr & ~@as(u32, 0x7fffff) != 0 or mx.size & 0x1ff != 0 or mx.paddr > 0x03ffffff) return error.InvalidState;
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
    if (decoded_flash) |bytes| {
        switch (core.*) {
            .gb => |*m| {
                const dst: []u8 = m.bus.flash.?[0..];
                @memcpy(dst[0..bytes.len], bytes);
            },
            .gba => unreachable,
        }
    }
}

// Wire helpers. `fields` takes a Writer, a Reader or a Sizer, sharing one
// definition of the wire layout between encode, decode and length queries.
/// Single-pass writer for `encode`: appends into a pre-sized growable list.
/// Shares `fields` with the slice Writer (encodeInto) and Sizer (encodedLen).
const ListWriter = struct {
    out: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
    version: u16,

    fn integer(self: *ListWriter, comptime T: type, value: T) !void {
        const W = wireType(T);
        const dst = try self.out.addManyAsSlice(self.allocator, @sizeOf(W));
        std.mem.writeInt(W, dst[0..@sizeOf(W)], value, .little);
    }

    fn raw(self: *ListWriter, data: []const u8) !void {
        try self.out.appendSlice(self.allocator, data);
    }
};

/// Zero-copy writer for `encodeInto`: writes directly into caller storage.
const Writer = struct {
    out: []u8,
    pos: usize = 0,
    version: u16,

    fn integer(self: *Writer, comptime T: type, value: T) !void {
        const W = wireType(T);
        const n = @sizeOf(W);
        if (self.pos + n > self.out.len) return error.InvalidState;
        std.mem.writeInt(W, self.out[self.pos..][0..n], value, .little);
        self.pos += n;
    }

    fn raw(self: *Writer, data: []const u8) !void {
        if (self.pos + data.len > self.out.len) return error.InvalidState;
        @memcpy(self.out[self.pos..][0..data.len], data);
        self.pos += data.len;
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

    fn raw(self: *Reader, out: []u8) !void {
        @memcpy(out, try self.take(out.len));
    }
};

/// Counts the bytes a Writer would emit for the same state without copying.
const Sizer = struct {
    total: usize = 0,
    version: u16,

    fn integer(self: *Sizer, comptime T: type, value: T) !void {
        _ = value;
        self.total += @sizeOf(wireType(T));
    }

    fn raw(self: *Sizer, data: []const u8) !void {
        self.total += data.len;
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
    // Sizer walks the same write branches as Writer (computed optionals
    // included) but only accumulates lengths.
    const writing = @TypeOf(io) != *Reader;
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
                return io.raw(bytes);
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
            if (T == GbaAudio) {
                // Deferred audio-cycle debt is host-local scheduling state: the
                // encoder syncs it before writing, and it restarts cleared on
                // restore. Wire layout is unchanged.
                if (!writing) ptr.debt = 0;
                inline for (s.field_names) |name| {
                    if (comptime std.mem.eql(u8, name, "debt")) continue;
                    try fields(io, &@field(ptr.*, name));
                }
                return;
            }
            if (T == Audio.Gba) {
                // Deferred DAC grid scheduling state is host-local: the encoder
                // flushes it before writing (see flushDeferred), and it always
                // restarts cleared on restore. Wire layout is unchanged.
                if (!writing) {
                    ptr.pending = false;
                    ptr.pending_time = 0;
                    ptr.pending_left = 0;
                    ptr.pending_right = 0;
                }
                inline for (s.field_names) |name| {
                    if (comptime (std.mem.eql(u8, name, "pending") or std.mem.eql(u8, name, "pending_time") or
                        std.mem.eql(u8, name, "pending_left") or std.mem.eql(u8, name, "pending_right"))) continue;
                    try fields(io, &@field(ptr.*, name));
                }
                return;
            }
            if (T == GBA) {
                // Not serialized: rom, firmware, video_cache, the transient instruction
                // pipeline cache, the debug-console fields (enable/string/sink/context),
                // or the host-only instruction trace sink.
                // Idle wake state is appended below; its probe/failure caches and counters stay
                // host-local, as does gbp_detection (config, not guest state).
                if (s.field_names.len != gba_fields.len + 18) @compileError("Review GBA snapshot fields");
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
                if (comptime T == GBVideo and (std.mem.eql(u8, name, "dmg_palette") or std.mem.eql(u8, name, "sgb_border") or std.mem.eql(u8, name, "cgb_bg_lut"))) continue;
                if (comptime T == Audio and (std.mem.eql(u8, name, "samples") or std.mem.eql(u8, name, "sgb_mix"))) continue;
                if (comptime T == GB and std.mem.eql(u8, name, "boot")) {
                    var mapped = if (writing) ptr.boot != null else false;
                    try fields(io, &mapped);
                    if (!writing) ptr.boot = if (mapped) ptr.firmware orelse return error.InvalidState else null;
                    continue;
                }
                try fields(io, &@field(ptr.*, name));
            }
            if (comptime T == GBVideo) {
                if (!writing) ptr.refreshCgbBgLut();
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
    try std.testing.expectEqual(@as(u16, 3), std.mem.readInt(u16, bytes[4..6], .little));
    // Legacy v1 snapshots remain readable (DMA transient fields are rebuilt).
    const v1 = try encodeVersion(a, core, 1);
    defer a.free(v1);
    try std.testing.expectEqual(@as(u16, 1), std.mem.readInt(u16, v1[4..6], .little));
    core.gba.cpu.r[0] = 0;
    try decode(a, core, v1);
    try std.testing.expectEqual(123, core.gba.cpu.r[0]);
    try std.testing.expectEqual(@as(u16, 3), std.mem.readInt(u16, bytes[4..6], .little));
    std.mem.writeInt(u16, bytes[4..6], 4, .little); // future version
    try std.testing.expectError(error.UnsupportedStateVersion, decode(a, core, bytes));
    std.mem.writeInt(u16, bytes[4..6], 0, .little); // older than v1
    try std.testing.expectError(error.UnsupportedStateVersion, decode(a, core, bytes));
    std.mem.writeInt(u16, bytes[4..6], 3, .little);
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

test "snapshot preserves in-flight GBA DMA transient fields" {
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

test "snapshot v3 round trips MBC6 flash while v1 and v2 remain readable" {
    const a = std.testing.allocator;
    var rom: [0x8000]u8 = @splat(0);
    rom[0x147] = 0x20; // MBC6 (1 MiB external flash)
    rom[0x149] = 0x03; // 32 KiB cartridge RAM
    const flash = try a.create([GbMappers.flash_size]u8);
    defer a.destroy(flash);
    @memset(flash, 0xff);
    flash[0] = 0x12;
    flash[0x4000] = 0x34;
    flash[flash.len - 1] = 0x56;
    const other = try a.create([GbMappers.flash_size]u8);
    defer a.destroy(other);
    @memset(other, 0xaa);
    const core = try a.create(Core);
    defer a.destroy(core);
    const restored = try a.create(Core);
    defer a.destroy(restored);
    try core.initInto(.gb, &rom, null);
    try restored.initInto(.gb, &rom, null);
    core.gb.bus.flash = flash;
    restored.gb.bus.flash = other;

    const state = try encode(a, core);
    defer a.free(state);
    try std.testing.expectEqual(@as(u16, 3), std.mem.readInt(u16, state[4..6], .little));
    try std.testing.expectEqual(state.len, encodedLen(core));
    // v2 and v1 stay readable and do not touch the live flash contents.
    const v2 = try encodeVersion(a, core, 2);
    defer a.free(v2);
    try std.testing.expectEqual(state.len, v2.len + 1 + GbMappers.flash_size);
    try decode(a, restored, v2);
    try std.testing.expect(std.mem.allEqual(u8, other, 0xaa));
    const v1 = try encodeVersion(a, core, 1);
    defer a.free(v1);
    try decode(a, restored, v1);
    try std.testing.expect(std.mem.allEqual(u8, other, 0xaa));
    // v3 restores the full 1 MiB flash image and re-encodes identically.
    try decode(a, restored, state);
    try std.testing.expectEqualSlices(u8, flash[0..], other[0..]);
    const again = try encode(a, restored);
    defer a.free(again);
    try std.testing.expectEqualSlices(u8, state, again);

    // A detached live core cannot receive the flash payload; the error happens
    // before any live state, including its caller-owned flash, is modified.
    restored.gb.bus.flash = null;
    @memset(other, 0xaa);
    try std.testing.expectError(error.MissingFlashBuffer, decode(a, restored, state));
    try std.testing.expect(std.mem.allEqual(u8, other, 0xaa));
    restored.gb.bus.flash = other;

    // A state encoded without an attached flash records presence 0 and decodes
    // without requiring/altering a buffer.
    core.gb.bus.flash = null;
    const bare = try encode(a, core);
    defer a.free(bare);
    try std.testing.expectEqual(state.len, bare.len + GbMappers.flash_size);
    try decode(a, restored, bare);
    try std.testing.expect(std.mem.allEqual(u8, other, 0xaa));

    // A bad presence byte is rejected before the live machine changes.
    const corrupt = try a.dupe(u8, state);
    defer a.free(corrupt);
    const marker = corrupt.len - @sizeOf(Digest) - GbMappers.flash_size - 1;
    corrupt[marker] = 2;
    const end = corrupt.len - @sizeOf(Digest);
    corrupt[end..][0..@sizeOf(Digest)].* = digest(corrupt[0..end]);
    @memset(other, 0xaa);
    try std.testing.expectError(error.InvalidState, decode(a, restored, corrupt));
    try std.testing.expect(std.mem.allEqual(u8, other, 0xaa));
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
    // The slowest reachable countdown is a connected-device multiplayer
    // transfer at the lowest baud (63427, e.g. Battle Chip Gate), not the
    // faster no-device dummy delay. Track the shared SIO bound and prove the
    // slowest real transfer and the first value past the bound.
    try std.testing.expect(GbaSio.max_remaining >= 63427);
    bus.sio.remaining = 63427;
    const battlechip_remaining = try encode(a, core);
    defer a.free(battlechip_remaining);
    try decode(a, restored, battlechip_remaining);
    try std.testing.expectEqual(@as(u16, 63427), restored.gba.bus.sio.remaining);
    bus.sio.remaining = GbaSio.max_remaining;
    const max_remaining = try encode(a, core);
    defer a.free(max_remaining);
    try decode(a, restored, max_remaining);
    try std.testing.expectEqual(GbaSio.max_remaining, restored.gba.bus.sio.remaining);
    bus.sio.remaining = GbaSio.max_remaining + 1;
    const bad_remaining = try encode(a, core);
    defer a.free(bad_remaining);
    try std.testing.expectError(error.InvalidState, decode(a, restored, bad_remaining));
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

test "snapshot round trips e-Reader row counters past the visible card window" {
    const a = std.testing.allocator;
    var rom: [0x200]u8 = @splat(0);
    rom[0xac..0xb0].* = "PEAJ".*;
    rom[0] = 0xfe; // B self
    rom[1] = 0xff;
    rom[2] = 0xff;
    rom[3] = 0xea;
    const core = try a.create(Core);
    defer a.destroy(core);
    core.* = try Core.init(.gba, &rom);
    const reader = &core.gba.bus.reader.?;
    // Enable the scanner and clock status writes without configuring the row
    // count (the settings default to 0, which never matches). sample() guards
    // rows outside 10..129, so y legitimately advances past 129.
    reader.writeFlash(0xffb0, 0x18);
    for (0..131) |_| reader.writeFlash(0xffb1, 0);
    try std.testing.expect(reader.y > 129);
    const state = try encode(a, core);
    defer a.free(state);
    const restored = try a.create(Core);
    defer a.destroy(restored);
    restored.* = try Core.init(.gba, &rom);
    try decode(a, restored, state);
    try std.testing.expectEqual(reader.y, restored.gba.bus.reader.?.y);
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
    // Bind the bus pointer once: every `core.gba.bus` access copies the whole
    // ~700 KiB machine in Debug builds and would overflow the test stack.
    const bus = &core.gba.bus;
    bus.matrix = .{};
    bus.matrix.?.reset();
    bus.matrix.?.cmd = 0x11;
    bus.matrix.?.paddr = 0x123456;
    bus.matrix.?.vaddr = 0x1200;
    bus.matrix.?.size = 0x400;
    bus.matrix.?.mappings[9] = 0x400;
    bus.agb_print.protect = 0x20;
    try std.testing.expect(bus.agb_print.ensureAllocated());
    bus.agb_print.ctx = .{ 0x1111, 0xfd, 0x10, 0x12 };
    bus.agb_print.buffer.?[0x10] = 'H';
    bus.agb_print.buffer.?[0x11] = 'i';
    const bytes = try encode(a, core);
    defer a.free(bytes);
    const restored = try a.create(Core);
    defer a.destroy(restored);
    restored.* = undefined;
    try restored.initInto(.gba, rom, null);
    try decode(a, restored, bytes);
    const rbus = &restored.gba.bus;
    const m = rbus.matrix orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u32, 0x11), m.cmd);
    try std.testing.expectEqual(@as(u32, 0x123456), m.paddr);
    try std.testing.expectEqual(@as(u32, 0x1200), m.vaddr);
    try std.testing.expectEqual(@as(u32, 0x400), m.size);
    try std.testing.expectEqual(@as(u32, 0x400), m.mappings[9]);
    const p = &rbus.agb_print;
    try std.testing.expect(p.allocated and p.protect == 0x20);
    try std.testing.expectEqualSlices(u16, &.{ 0x1111, 0xfd, 0x10, 0x12 }, &p.ctx);
    try std.testing.expect(p.buffer != null);
    try std.testing.expectEqual(@as(u8, 'H'), p.buffer.?[0x10]);
    try std.testing.expectEqual(@as(u8, 'i'), p.buffer.?[0x11]);
}

test "snapshot Matrix register bounds track guest write masks" {
    // Matrix guest writes keep the full masked vaddr (low bits included) and
    // size = value << 9 (any multiple of 0x200); remap() ignores non-window
    // alignments, so such states are reachable and must round-trip. Values
    // outside the write masks can never be produced and are rejected.
    const Runner = struct {
        failure: ?anyerror = null,
        fn run(self: *@This()) void {
            self.body() catch |err| {
                self.failure = err;
            };
        }
        fn body(self: *@This()) !void {
            _ = self;
            const a = std.testing.allocator;
            const rom = try a.alloc(u8, 0x200);
            defer a.free(rom);
            @memset(rom, 0);
            const core = try a.create(Core);
            defer a.destroy(core);
            core.* = undefined;
            try core.initInto(.gba, rom, null);
            const bus = &core.gba.bus;
            bus.matrix = .{};
            bus.matrix.?.reset();
            const restored = try a.create(Core);
            defer a.destroy(restored);
            restored.* = undefined;
            try restored.initInto(.gba, rom, null);
            const rbus = &restored.gba.bus;
            var state: []u8 = &.{};
            defer if (state.len != 0) a.free(state);

            bus.matrix.?.vaddr = 0x1001; // unaligned, still guest-reachable
            if (state.len != 0) a.free(state);
            state = try encode(a, core);
            try decode(a, restored, state);
            try std.testing.expectEqual(@as(u32, 0x1001), rbus.matrix.?.vaddr);
            bus.matrix.?.vaddr = 0x7fffff;
            bus.matrix.?.size = 0x2000; // window exceeds 8 KiB, ignored by remap()
            if (state.len != 0) a.free(state);
            state = try encode(a, core);
            try decode(a, restored, state);
            try std.testing.expectEqual(@as(u32, 0x7fffff), rbus.matrix.?.vaddr);
            try std.testing.expectEqual(@as(u32, 0x2000), rbus.matrix.?.size);

            // Bits no guest write can set are rejected atomically.
            bus.matrix.?.vaddr = 0x800000;
            if (state.len != 0) a.free(state);
            state = try encode(a, core);
            try std.testing.expectError(error.InvalidState, decode(a, restored, state));
            bus.matrix.?.vaddr = 0;
            bus.matrix.?.size = 0x100;
            if (state.len != 0) a.free(state);
            state = try encode(a, core);
            try std.testing.expectError(error.InvalidState, decode(a, restored, state));
            bus.matrix.?.size = 0x200;
            bus.matrix.?.paddr = 0x04000000;
            if (state.len != 0) a.free(state);
            state = try encode(a, core);
            try std.testing.expectError(error.InvalidState, decode(a, restored, state));
            try std.testing.expectEqual(@as(u32, 0x7fffff), rbus.matrix.?.vaddr);
        }
    };
    var runner: Runner = .{};
    const thread = try std.Thread.spawn(.{ .stack_size = 32 * 1024 * 1024 }, Runner.run, .{&runner});
    thread.join();
    if (runner.failure) |err| return err;
}

test "snapshot rejects crafted GB video state that would overflow or index out of bounds" {
    // Every counter validated here feeds an unchecked subtraction or index in
    // the PPU (x/160, fifo_left-1, window_x/span, sprites[0..next_sprite]).
    // Reachable boundary values must round-trip; one past each bound must fail
    // without touching the live machine.
    const Runner = struct {
        failure: ?anyerror = null,
        fn run(self: *@This()) void {
            self.body() catch |err| {
                self.failure = err;
            };
        }
        fn body(self: *@This()) !void {
            _ = self;
            const a = std.testing.allocator;
            var rom: [0x8000]u8 = @splat(0);
            const core = try a.create(Core);
            defer a.destroy(core);
            try core.initInto(.gb, &rom, null);
            const bus = &core.gb.bus;
            const v = &bus.video;
            const restored = try a.create(Core);
            defer a.destroy(restored);
            try restored.initInto(.gb, &rom, null);
            const rv = &restored.gb.bus.video;
            var state: []u8 = &.{};
            defer if (state.len != 0) a.free(state);

            // Reachable edge: end of a visible line whose window just drew its
            // 160th pixel (window_x = 7 + 160 = 167, window_y = 144 at line end).
            v.line = 0;
            v.mode = 0;
            v.dot = 300;
            v.x = 160;
            v.fifo_left = 8;
            v.window_x = 167;
            v.window_y = 144;
            v.count = 1;
            v.sprites[0] = 0;
            v.next_sprite = 1;
            if (state.len != 0) a.free(state);
            state = try encode(a, core);
            try decode(a, restored, state);
            try std.testing.expectEqual(@as(u8, 160), rv.x);
            try std.testing.expectEqual(@as(u8, 167), rv.window_x);
            try std.testing.expectEqual(@as(u8, 144), rv.window_y);
            try std.testing.expectEqual(@as(u8, 1), rv.next_sprite);
            try std.testing.expectEqual(@as(u16, 300), rv.dot);

            const Bad = struct {
                label: []const u8,
                apply: *const fn (video: *GBVideo) void,
            };
            const bads = [_]Bad{
                .{ .label = "x past the 160-pixel line (160 - x underflow)", .apply = struct {
                    fn apply(video: *GBVideo) void {
                        video.x = 161;
                    }
                }.apply },
                .{ .label = "FIFO longer than eight pixels (fifo_left - 1 OOB)", .apply = struct {
                    fn apply(video: *GBVideo) void {
                        video.fifo_left = 9;
                    }
                }.apply },
                .{ .label = "window_x past 167 (u8 += span overflow)", .apply = struct {
                    fn apply(video: *GBVideo) void {
                        video.window_x = 168;
                    }
                }.apply },
                .{ .label = "window_y past 144 (u8 += 1 overflow)", .apply = struct {
                    fn apply(video: *GBVideo) void {
                        video.window_y = 145;
                    }
                }.apply },
                .{ .label = "next_sprite past the ten-entry sprite list (slice OOB)", .apply = struct {
                    fn apply(video: *GBVideo) void {
                        video.next_sprite = 11;
                    }
                }.apply },
                .{ .label = "mode 2 at dot 81 (until - dot underflow)", .apply = struct {
                    fn apply(video: *GBVideo) void {
                        video.mode = 2;
                        video.dot = 81;
                    }
                }.apply },
                .{ .label = "mode 3 on a VBlank line", .apply = struct {
                    fn apply(video: *GBVideo) void {
                        video.line = 144;
                        video.mode = 3;
                        video.dot = 0;
                        video.x = 0;
                    }
                }.apply },
                .{ .label = "mode 0 on a VBlank line", .apply = struct {
                    fn apply(video: *GBVideo) void {
                        video.line = 144;
                        video.mode = 0;
                        video.dot = 0;
                        video.x = 0;
                    }
                }.apply },
            };
            // Save/restore just the fields the bad cases touch.
            const saved_line = v.line;
            const saved_mode = v.mode;
            const saved_dot = v.dot;
            const saved_x = v.x;
            const saved_fifo = v.fifo_left;
            const saved_wx = v.window_x;
            const saved_wy = v.window_y;
            const saved_next = v.next_sprite;
            for (bads) |bad| {
                bad.apply(v);
                if (state.len != 0) a.free(state);
                state = try encode(a, core);
                try std.testing.expectError(error.InvalidState, decode(a, restored, state));
                // The failed decode left the previously restored state intact.
                try std.testing.expectEqual(@as(u8, 160), rv.x);
                try std.testing.expectEqual(@as(u8, 167), rv.window_x);
                try std.testing.expectEqual(@as(u8, 144), rv.window_y);
                v.line = saved_line;
                v.mode = saved_mode;
                v.dot = saved_dot;
                v.x = saved_x;
                v.fifo_left = saved_fifo;
                v.window_x = saved_wx;
                v.window_y = saved_wy;
                v.next_sprite = saved_next;
            }
            // Reachable line-start mode 2: the previous line's next_sprite, x and
            // FIFO leftovers survive while the new scan has already reset count to
            // zero. This state was falsely rejected by requiring next_sprite <= count.
            v.line = 0;
            v.mode = 2;
            v.dot = 4;
            v.x = 160;
            v.fifo_left = 3;
            v.window_x = 0;
            v.window_y = 0;
            v.count = 0;
            v.next_sprite = 1;
            v.sprites[0] = 0;
            if (state.len != 0) a.free(state);
            state = try encode(a, core);
            try decode(a, restored, state);
            try std.testing.expectEqual(@as(u8, 1), rv.next_sprite);
            try std.testing.expectEqual(@as(u8, 0), rv.count);
            try std.testing.expectEqual(@as(u8, 2), rv.mode);
            // next_sprite may fill the whole ten-entry list while count is still
            // zero on the new line; valid stale slots round-trip.
            v.next_sprite = 10;
            for (&v.sprites) |*slot| slot.* = 0;
            if (state.len != 0) a.free(state);
            state = try encode(a, core);
            try decode(a, restored, state);
            try std.testing.expectEqual(@as(u8, 10), rv.next_sprite);
            // Stale slots inside next_sprite are indexed by compose, so they must
            // still be aligned OAM offsets even when count is zero.
            v.next_sprite = 1;
            v.sprites[0] = 0xa0; // one past the 160-byte OAM
            if (state.len != 0) a.free(state);
            state = try encode(a, core);
            try std.testing.expectError(error.InvalidState, decode(a, restored, state));
            v.sprites[0] = 2; // unaligned OAM entry
            if (state.len != 0) a.free(state);
            state = try encode(a, core);
            try std.testing.expectError(error.InvalidState, decode(a, restored, state));
            v.sprites[0] = 0;
            // Mode 2 at exactly dot 80 is still accepted (the tick loop turns it
            // into mode 3 on the next span); only values past it are rejected.
            v.line = 0;
            v.mode = 2;
            v.dot = 80;
            v.x = 0;
            if (state.len != 0) a.free(state);
            state = try encode(a, core);
            try decode(a, restored, state);
            try std.testing.expectEqual(@as(u8, 2), rv.mode);
            try std.testing.expectEqual(@as(u16, 80), rv.dot);
        }
    };
    var runner: Runner = .{};
    const thread = try std.Thread.spawn(.{ .stack_size = 32 * 1024 * 1024 }, Runner.run, .{&runner});
    thread.join();
    if (runner.failure) |err| return err;
}

test "snapshot rejects crafted GB DMA counters that would underflow" {
    // tickOam computes 160 - remaining / 4 and copyByte subtracts one byte and
    // one block without re-checking zero, so the DMA state ranges and the
    // left/steps/on implications must hold for decoded snapshots.
    const Runner = struct {
        failure: ?anyerror = null,
        fn run(self: *@This()) void {
            self.body() catch |err| {
                self.failure = err;
            };
        }
        fn body(self: *@This()) !void {
            _ = self;
            const a = std.testing.allocator;
            var rom: [0x8000]u8 = @splat(0);
            const core = try a.create(Core);
            defer a.destroy(core);
            try core.initInto(.gb, &rom, null);
            const dma = &core.gb.bus.dma;
            const restored = try a.create(Core);
            defer a.destroy(restored);
            try restored.initInto(.gb, &rom, null);
            const rdma = &restored.gb.bus.dma;
            var state: []u8 = &.{};
            defer if (state.len != 0) a.free(state);

            // Reachable maxima: slowest OAM transfer, full restart delay, full
            // HDMA block, all 128 blocks queued and actively copying.
            dma.remaining = 640;
            dma.delay = 8;
            dma.left = 16;
            dma.steps = 128;
            dma.on = true;
            dma.hblank = false;
            dma.half = true;
            dma.source = 0xfe00;
            if (state.len != 0) a.free(state);
            state = try encode(a, core);
            try decode(a, restored, state);
            try std.testing.expectEqual(@as(u16, 640), rdma.remaining);
            try std.testing.expectEqual(@as(u8, 8), rdma.delay);
            try std.testing.expectEqual(@as(u8, 16), rdma.left);
            try std.testing.expectEqual(@as(u8, 128), rdma.steps);
            try std.testing.expect(rdma.on and rdma.half and !rdma.hblank);
            try std.testing.expectEqual(@as(u16, 0xfe00), rdma.source);

            // Crafted remaining=65532 reached tickOam's 160 - remaining/4.
            dma.remaining = 65532;
            if (state.len != 0) a.free(state);
            state = try encode(a, core);
            try std.testing.expectError(error.InvalidState, decode(a, restored, state));
            dma.remaining = 640;
            dma.delay = 9;
            if (state.len != 0) a.free(state);
            state = try encode(a, core);
            try std.testing.expectError(error.InvalidState, decode(a, restored, state));
            dma.delay = 8;
            dma.left = 17;
            if (state.len != 0) a.free(state);
            state = try encode(a, core);
            try std.testing.expectError(error.InvalidState, decode(a, restored, state));
            dma.left = 16;
            dma.steps = 129;
            if (state.len != 0) a.free(state);
            state = try encode(a, core);
            try std.testing.expectError(error.InvalidState, decode(a, restored, state));
            // A block with bytes left but no queued block would underflow steps.
            dma.steps = 0;
            dma.left = 1;
            if (state.len != 0) a.free(state);
            state = try encode(a, core);
            try std.testing.expectError(error.InvalidState, decode(a, restored, state));
            // An active copy with no bytes left would underflow left in copyByte.
            dma.steps = 1;
            dma.left = 0;
            dma.on = true;
            if (state.len != 0) a.free(state);
            state = try encode(a, core);
            try std.testing.expectError(error.InvalidState, decode(a, restored, state));
            // Armed HBlank transfers (on=false, left=0, steps>0) stay reachable.
            dma.steps = 1;
            dma.left = 0;
            dma.on = false;
            dma.hblank = true;
            if (state.len != 0) a.free(state);
            state = try encode(a, core);
            try decode(a, restored, state);
            try std.testing.expectEqual(@as(u8, 1), rdma.steps);
            try std.testing.expect(rdma.hblank and !rdma.on);
            // The earlier failed decodes never modified the live core.
            try std.testing.expectEqual(@as(u16, 640), dma.remaining);
        }
    };
    var runner: Runner = .{};
    const thread = try std.Thread.spawn(.{ .stack_size = 32 * 1024 * 1024 }, Runner.run, .{&runner});
    thread.join();
    if (runner.failure) |err| return err;
}

test "snapshot encoded length matches encode and encodeInto needs exactly that size" {
    const a = std.testing.allocator;
    const rom: [512]u8 = @splat(0);
    const core = try a.create(Core);
    defer a.destroy(core);
    try core.initInto(.gba, &rom, null);
    try std.testing.expect(core.gba.bus.agb_print.ensureAllocated());
    const gba_len = try encodedLen(core);
    const gba_bytes = try encode(a, core);
    defer a.free(gba_bytes);
    try std.testing.expectEqual(gba_len, gba_bytes.len);
    const into = try a.alloc(u8, gba_len + 9);
    defer a.free(into);
    @memset(into, 0xa5);
    const written = try encodeInto(core, into);
    try std.testing.expectEqual(gba_len, written.len);
    try std.testing.expectEqualSlices(u8, gba_bytes, written);
    try std.testing.expect(std.mem.allEqual(u8, into[gba_len..], 0xa5));
    try std.testing.expectError(error.BufferTooSmall, encodeInto(core, into[0 .. gba_len - 1]));
    core.gba.bus.agb_print.release();
    // The length query follows the state: dropping the 64 KiB print ring
    // shrinks the snapshot by exactly its wire size.
    try std.testing.expectEqual(gba_len - AgbPrint.size, try encodedLen(core));
    try core.initInto(.sgb, &rom, null);
    const audio = &core.gb.bus.audio;
    @memset(audio.samples[0..], .{ 0, 0 });
    audio.head = audio.samples.len - 1;
    audio.count = audio.samples.len;
    const gb_len = try encodedLen(core);
    const gb_bytes = try encode(a, core);
    defer a.free(gb_bytes);
    try std.testing.expectEqual(gb_len, gb_bytes.len);
    const gb_into = try a.alloc(u8, gb_len);
    defer a.free(gb_into);
    try std.testing.expectEqual(gb_len, (try encodeInto(core, gb_into)).len);
    try std.testing.expectEqualSlices(u8, gb_bytes, gb_into);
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
test "snapshot rejects UART FIFO overflow and in-flight TX states that would panic" {
    const a = std.testing.allocator;
    const rom = [_]u8{ 0, 0, 0, 0 };
    const core = try a.create(Core);
    defer a.destroy(core);
    const restored = try a.create(Core);
    defer a.destroy(restored);
    try core.initInto(.gba, &rom, null);
    try restored.initInto(.gba, &rom, null);
    const sio = &core.gba.bus.sio;
    // UART mode with RX enabled and the 1-byte FIFO selected.
    sio.config = 0x38;
    sio.rcnt = 0;
    sio.rx.len = 4; // over the active 1-byte FIFO capacity
    const bad_rx = try encode(a, core);
    defer a.free(bad_rx);
    try std.testing.expectError(error.InvalidState, decode(a, restored, bad_rx));
    // One byte fits the non-FIFO receive buffer and round-trips.
    sio.rx.len = 1;
    sio.rx.bytes[0] = 0x41;
    const good_rx = try encode(a, core);
    defer a.free(good_rx);
    try decode(a, restored, good_rx);
    try std.testing.expectEqual(@as(u8, 1), restored.gba.bus.sio.rx.len);
    // Enabling the 4-byte FIFO raises the receive capacity to four.
    sio.config = 0x39;
    sio.rx.len = 4;
    const fifo_rx = try encode(a, core);
    defer a.free(fifo_rx);
    try decode(a, restored, fifo_rx);
    try std.testing.expectEqual(@as(u8, 4), restored.gba.bus.sio.rx.len);
    // An in-flight UART frame with an empty TX queue would make tick() pop
    // from an empty queue; reject it even though all byte lengths are in range.
    sio.rx.len = 0;
    sio.config = 0x3c; // UART, RX+TX enabled, 1-byte FIFO
    sio.tx.len = 0;
    sio.remaining = 10;
    const bad_tx = try encode(a, core);
    defer a.free(bad_tx);
    try std.testing.expectError(error.InvalidState, decode(a, restored, bad_tx));
    // In-flight data with TX disabled is likewise unreachable.
    sio.tx.len = 1;
    sio.tx.bytes[0] = 0x55;
    sio.config = 0x38;
    const bad_disabled = try encode(a, core);
    defer a.free(bad_disabled);
    try std.testing.expectError(error.InvalidState, decode(a, restored, bad_disabled));
    // A queued TX byte with TX enabled and remaining inside the frame is valid.
    sio.config = 0x3c;
    const good_tx = try encode(a, core);
    defer a.free(good_tx);
    try decode(a, restored, good_tx);
    try std.testing.expectEqual(@as(u16, 10), restored.gba.bus.sio.remaining);
    try std.testing.expectEqual(@as(u8, 1), restored.gba.bus.sio.tx.len);
    // With the 1-byte FIFO active, two queued TX bytes exceed capacity.
    sio.tx.len = 2;
    const bad_tx_len = try encode(a, core);
    defer a.free(bad_tx_len);
    try std.testing.expectError(error.InvalidState, decode(a, restored, bad_tx_len));
    // Failed decodes left the previously restored machine untouched.
    try std.testing.expectEqual(@as(u16, 10), restored.gba.bus.sio.remaining);
    try std.testing.expectEqual(@as(u8, 1), restored.gba.bus.sio.tx.len);
}

test "snapshot rejects state that would index past timer, DMA, timing, multicart and gate tables" {
    const a = std.testing.allocator;
    const rom = [_]u8{ 0, 0, 0, 0 };
    const core = try a.create(Core);
    defer a.destroy(core);
    const restored = try a.create(Core);
    defer a.destroy(restored);
    try core.initInto(.gba, &rom, null);
    try restored.initInto(.gba, &rom, null);
    const b = &core.gba.bus;
    // High timer-enable bits would make ctz() index timer_offset[4..7].
    b.timers_enabled = 0x10;
    const bad_timer = try encode(a, core);
    defer a.free(bad_timer);
    try std.testing.expectError(error.InvalidState, decode(a, restored, bad_timer));
    b.timers_enabled = 0;
    b.timer_reloaded = 0x80;
    const bad_reload = try encode(a, core);
    defer a.free(bad_reload);
    try std.testing.expectError(error.InvalidState, decode(a, restored, bad_reload));
    b.timer_reloaded = 0;
    // A ready DMA channel with no beats left underflows `left -= 1` in beat().
    b.dma.ready = 0x2;
    b.dma.channels[1].left = 0;
    const bad_dma = try encode(a, core);
    defer a.free(bad_dma);
    try std.testing.expectError(error.InvalidState, decode(a, restored, bad_dma));
    b.dma.channels[1].left = 1;
    b.dma.channels[1].start_count = 65537;
    const bad_count = try encode(a, core);
    defer a.free(bad_count);
    try std.testing.expectError(error.InvalidState, decode(a, restored, bad_count));
    b.dma.channels[1].start_count = 65536;
    b.dma.channels[1].left = 65537;
    const bad_left = try encode(a, core);
    defer a.free(bad_left);
    try std.testing.expectError(error.InvalidState, decode(a, restored, bad_left));
    // The hardware limit is accepted and round-trips.
    b.dma.channels[1].left = 65536;
    const good_dma = try encode(a, core);
    defer a.free(good_dma);
    try decode(a, restored, good_dma);
    try std.testing.expectEqual(@as(u32, 65536), restored.gba.bus.dma.channels[1].left);
    b.dma.ready = 0;
    b.dma.channels[1].left = 0;
    b.dma.channels[1].start_count = 0;
    // WAITCNT only produces waits from {3,4,5,9} (first/SRAM) and {2,3,5,9}
    // (sequential); refill() would underflow `first + second - 2` with zeros.
    b.timing.seq_wait[0] = 0;
    const bad_seq = try encode(a, core);
    defer a.free(bad_seq);
    try std.testing.expectError(error.InvalidState, decode(a, restored, bad_seq));
    b.timing.seq_wait[0] = 3;
    b.timing.first_wait[2] = 2;
    const bad_first = try encode(a, core);
    defer a.free(bad_first);
    try std.testing.expectError(error.InvalidState, decode(a, restored, bad_first));
    b.timing.first_wait[2] = 5;
    b.timing.sram_wait = 2;
    const bad_sram = try encode(a, core);
    defer a.free(bad_sram);
    try std.testing.expectError(error.InvalidState, decode(a, restored, bad_sram));
    b.timing.sram_wait = 5;
    // A multicart window must stay inside the borrowed ROM.
    b.multicart = .{ .full_size = @intCast(b.rom.len), .active_size = 0 };
    const good_mc = try encode(a, core);
    defer a.free(good_mc);
    try decode(a, restored, good_mc);
    try std.testing.expect(restored.gba.bus.multicart != null);
    b.multicart.?.active_offset = 2;
    b.multicart.?.active_size = 4;
    const bad_window = try encode(a, core);
    defer a.free(bad_window);
    try std.testing.expectError(error.InvalidState, decode(a, restored, bad_window));
    b.multicart.?.active_offset = 0;
    b.multicart.?.active_size = 4;
    b.multicart.?.bank = 16;
    const bad_bank = try encode(a, core);
    defer a.free(bad_bank);
    try std.testing.expectError(error.InvalidState, decode(a, restored, bad_bank));
    b.multicart = null;
    // Battle Chip Gate state only visits -1..8; larger values overflow state.
    b.sio.battlechip = .{};
    b.sio.battlechip.?.state = 9;
    const bad_chip = try encode(a, core);
    defer a.free(bad_chip);
    try std.testing.expectError(error.InvalidState, decode(a, restored, bad_chip));
    b.sio.battlechip.?.state = 8;
    const good_chip = try encode(a, core);
    defer a.free(good_chip);
    try decode(a, restored, good_chip);
    try std.testing.expectEqual(@as(i8, 8), restored.gba.bus.sio.battlechip.?.state);
}

test "snapshot rejects PSG sample rate, phase, charge, frame and noise values that panic" {
    const a = std.testing.allocator;
    const rom = [_]u8{ 0, 0, 0, 0 };
    const core = try a.create(Core);
    defer a.destroy(core);
    const restored = try a.create(Core);
    defer a.destroy(restored);
    try core.initInto(.gba, &rom, null);
    try restored.initInto(.gba, &rom, null);
    const gba = &core.gba.bus.audio.psg;
    const saved_rate = gba.sample_rate;
    const saved_charge = gba.dmg_charge;
    // Host rates outside 8-192 kHz are rejected by setAudioSampleRate; a
    // crafted zero rate divides by zero in halfDotsToSample once phase >= 1.
    gba.sample_rate = 0;
    gba.sample_phase = 1;
    const bad_rate = try encode(a, core);
    defer a.free(bad_rate);
    try std.testing.expectError(error.InvalidState, decode(a, restored, bad_rate));
    gba.sample_rate = 192001;
    gba.sample_phase = 0;
    const bad_rate_hi = try encode(a, core);
    defer a.free(bad_rate_hi);
    try std.testing.expectError(error.InvalidState, decode(a, restored, bad_rate_hi));
    gba.sample_rate = saved_rate;
    // The resampler phase always stays below one 8,388,608 half-dot period.
    gba.sample_phase = 2 * 4194304;
    const bad_phase = try encode(a, core);
    defer a.free(bad_phase);
    try std.testing.expectError(error.InvalidState, decode(a, restored, bad_phase));
    gba.sample_phase = 0;
    // The high-pass capacitor overflow guard needs a bounded charge.
    gba.dmg_charge = 40000;
    const bad_charge = try encode(a, core);
    defer a.free(bad_charge);
    try std.testing.expectError(error.InvalidState, decode(a, restored, bad_charge));
    gba.dmg_charge = -1;
    const bad_neg_charge = try encode(a, core);
    defer a.free(bad_neg_charge);
    try std.testing.expectError(error.InvalidState, decode(a, restored, bad_neg_charge));
    gba.dmg_charge = saved_charge;
    // GBA uses the internal sequencer: a DIV-edge frame timestamp, an external
    // frame flag or a frame counter beyond 8192 dots would break tick math.
    gba.frame_cycles = 16384;
    const bad_frame = try encode(a, core);
    defer a.free(bad_frame);
    try std.testing.expectError(error.InvalidState, decode(a, restored, bad_frame));
    gba.frame_cycles = 0;
    gba.external_frame = true;
    const bad_external = try encode(a, core);
    defer a.free(bad_external);
    try std.testing.expectError(error.InvalidState, decode(a, restored, bad_external));
    gba.external_frame = false;
    // Noise averaging casts noise_count to i32 and divides by it.
    gba.noise_count = 5000;
    gba.noise_sum = 0;
    const bad_noise = try encode(a, core);
    defer a.free(bad_noise);
    try std.testing.expectError(error.InvalidState, decode(a, restored, bad_noise));
    gba.noise_count = 2;
    gba.noise_sum = 31;
    const bad_sum = try encode(a, core);
    defer a.free(bad_sum);
    try std.testing.expectError(error.InvalidState, decode(a, restored, bad_sum));
    gba.noise_count = 0;
    gba.noise_sum = 0;
    // A normal 44.1 kHz state still round-trips through the same checks.
    try core.setAudioSampleRate(44100);
    const good = try encode(a, core);
    defer a.free(good);
    try decode(a, restored, good);
    try std.testing.expectEqual(@as(u32, 44100), restored.gba.bus.audio.psg.sample_rate);
}

test "snapshot rejects GB SVBK, flash target and PSG fields that would panic on access" {
    const a = std.testing.allocator;
    var rom: [0x8000]u8 = @splat(0);
    rom[0x147] = 0x20; // MBC6 with 1 MiB flash
    rom[0x149] = 0x03; // 32 KiB RAM
    const core = try a.create(Core);
    defer a.destroy(core);
    const restored = try a.create(Core);
    defer a.destroy(restored);
    try core.initInto(.gb, &rom, null);
    try restored.initInto(.gb, &rom, null);
    const b = &core.gb.bus;
    try std.testing.expectEqual(.mbc6, b.mapper);
    try std.testing.expect(b.flash == null and b.flashSize() != 0);
    // SVBK is masked to three bits on write; workRam() indexes eight 4 KiB
    // banks directly with it, so a larger byte would read/write past wram.
    b.io[0x70] = 8;
    const bad_svbk = try encode(a, core);
    defer a.free(bad_svbk);
    try std.testing.expectError(error.InvalidState, decode(a, restored, bad_svbk));
    b.io[0x70] = 7;
    // Sector erase masks flash_target down to a 4 KiB sector inside the 1 MiB
    // flash; a larger offset would slice past the flash buffer.
    b.flash_target = 0x100000;
    const bad_target = try encode(a, core);
    defer a.free(bad_target);
    try std.testing.expectError(error.InvalidState, decode(a, restored, bad_target));
    b.flash_target = 0xfffff;
    const good_target = try encode(a, core);
    defer a.free(good_target);
    try decode(a, restored, good_target);
    try std.testing.expectEqual(@as(usize, 0xfffff), restored.gb.bus.flash_target);
    b.flash_target = 0;
    // GB PSG fields share the GBA bounds, and GB always uses DIV-clocked edges.
    const psg = &b.audio;
    const saved_rate = psg.sample_rate;
    const saved_charge = psg.dmg_charge;
    psg.sample_rate = 7999;
    const bad_rate = try encode(a, core);
    defer a.free(bad_rate);
    try std.testing.expectError(error.InvalidState, decode(a, restored, bad_rate));
    psg.sample_rate = saved_rate;
    psg.sample_phase = 2 * 4194304;
    const bad_phase = try encode(a, core);
    defer a.free(bad_phase);
    try std.testing.expectError(error.InvalidState, decode(a, restored, bad_phase));
    psg.sample_phase = 0;
    psg.dmg_charge = 40000;
    const bad_charge = try encode(a, core);
    defer a.free(bad_charge);
    try std.testing.expectError(error.InvalidState, decode(a, restored, bad_charge));
    psg.dmg_charge = saved_charge;
    psg.external_frame = false;
    const bad_external = try encode(a, core);
    defer a.free(bad_external);
    try std.testing.expectError(error.InvalidState, decode(a, restored, bad_external));
    psg.external_frame = true;
    // The noise accumulator bounds apply to the GB PSG as well.
    psg.noise_count = 2;
    psg.noise_sum = -31;
    const bad_noise = try encode(a, core);
    defer a.free(bad_noise);
    try std.testing.expectError(error.InvalidState, decode(a, restored, bad_noise));
    psg.noise_count = 0;
    psg.noise_sum = 0;
    const good = try encode(a, core);
    defer a.free(good);
    try decode(a, restored, good);
    try std.testing.expectEqual(@as(usize, 0xfffff - 0xfffff), restored.gb.bus.flash_target);
}

test "snapshot rejects out-of-range RTC clocks and counters but keeps masked GB RTC registers" {
    const a = std.testing.allocator;

    // GBA SIIRTC: a live calendar and sub-second fraction are always in range.
    var gba_rom: [0x200]u8 = @splat(0);
    @memcpy(gba_rom[0x100..0x108], "SIIRTC_V");
    gba_rom[0] = 0xfe;
    gba_rom[1] = 0xff;
    gba_rom[2] = 0xff;
    gba_rom[3] = 0xea;
    const gba = try a.create(Core);
    defer a.destroy(gba);
    const gba_back = try a.create(Core);
    defer a.destroy(gba_back);
    try gba.initInto(.gba, &gba_rom, null);
    try gba_back.initInto(.gba, &gba_rom, null);
    const rtc = &gba.gba.bus.rtc;
    try std.testing.expect(rtc.enabled);
    rtc.fraction = 1 << 24;
    const bad_fraction = try encode(a, gba);
    defer a.free(bad_fraction);
    try std.testing.expectError(error.InvalidState, decode(a, gba_back, bad_fraction));
    rtc.fraction = 0;
    rtc.clock[1] = 13;
    const bad_month = try encode(a, gba);
    defer a.free(bad_month);
    try std.testing.expectError(error.InvalidState, decode(a, gba_back, bad_month));
    rtc.clock = .{ 0, 2, 30, 0, 0, 0, 0 };
    const bad_day = try encode(a, gba);
    defer a.free(bad_day);
    try std.testing.expectError(error.InvalidState, decode(a, gba_back, bad_day));
    rtc.clock = .{ 100, 1, 1, 0, 0, 0, 0 };
    const bad_year = try encode(a, gba);
    defer a.free(bad_year);
    try std.testing.expectError(error.InvalidState, decode(a, gba_back, bad_year));
    rtc.clock = .{ 0, 2, 29, 6, 23, 59, 59 };
    rtc.fraction = (1 << 24) - 1;
    const good_gba = try encode(a, gba);
    defer a.free(good_gba);
    try decode(a, gba_back, good_gba);
    try std.testing.expectEqual(@as(u32, (1 << 24) - 1), gba_back.gba.bus.rtc.fraction);
    try std.testing.expectEqual([7]u8{ 0, 2, 29, 6, 23, 59, 59 }, gba_back.gba.bus.rtc.clock);

    // GB MBC3: guest writes are masked to sec/min 0..63 and hour 0..31, so
    // those legal over-range values must round-trip; wider bytes, reserved
    // day-high bits and a counter at/past one second must be rejected.
    var gb_rom: [0x8000]u8 = @splat(0);
    gb_rom[0x100] = 0x18;
    gb_rom[0x101] = 0xfe;
    gb_rom[0x147] = 0x10;
    gb_rom[0x149] = 0x02;
    const gb = try a.create(Core);
    defer a.destroy(gb);
    const gb_back = try a.create(Core);
    defer a.destroy(gb_back);
    try gb.initInto(.gb, &gb_rom, null);
    try gb_back.initInto(.gb, &gb_rom, null);
    const mbc3 = &gb.gb.bus.rtc;
    try std.testing.expect(gb.gb.bus.hasMbc3Rtc());
    mbc3.writeReg(0, 0x3f);
    mbc3.writeReg(1, 0x3f);
    mbc3.writeReg(2, 0x1f);
    mbc3.writeReg(4, 0xc1);
    const good_gb = try encode(a, gb);
    defer a.free(good_gb);
    try decode(a, gb_back, good_gb);
    try std.testing.expectEqual([5]u8{ 63, 63, 31, 0, 193 }, gb_back.gb.bus.rtc.regs);
    mbc3.cycles = 4194304;
    const bad_cycles = try encode(a, gb);
    defer a.free(bad_cycles);
    try std.testing.expectError(error.InvalidState, decode(a, gb_back, bad_cycles));
    mbc3.cycles = 0;
    mbc3.regs[0] = 64;
    const bad_sec = try encode(a, gb);
    defer a.free(bad_sec);
    try std.testing.expectError(error.InvalidState, decode(a, gb_back, bad_sec));
    mbc3.regs[0] = 0;
    mbc3.regs[4] = 0x20;
    const bad_high = try encode(a, gb);
    defer a.free(bad_high);
    try std.testing.expectError(error.InvalidState, decode(a, gb_back, bad_high));
    mbc3.regs[4] = 0;
    mbc3.snapshot[1] = 64;
    const bad_snapshot = try encode(a, gb);
    defer a.free(bad_snapshot);
    try std.testing.expectError(error.InvalidState, decode(a, gb_back, bad_snapshot));
}
