// SPDX-License-Identifier: MPL-2.0
//! GBA DMA channels 0-3: each takes the bus after a three-cycle startup, moves
//! one unit per `step` and queues its completion IRQ until the final beat;
//! lower channels win arbitration. DMA can't read BIOS, and EEPROM transfers
//! update the save device's transfer count.
const Dma = @This();
const std = @import("std");
const registers = @import("register_map.zig");
/// Start condition from the channel's control register: immediate write,
/// VBlank, HBlank, sound FIFO request or DMA3 video capture.
pub const Trigger = enum(u2) { immediate, vblank, hblank, special };

pub const Channel = struct {
    src: u32 = 0,
    latch: u32 = 0,
    dst: u32 = 0,
    reload: u32 = 0,
    left: u32 = 0,
    control: u16 = 0,
    delay: u8 = 0,
    /// Count captured at enable, used for the first transfer; repeats reload
    /// from DMAxCNT_L.
    start_count: u32 = 0,
    first: bool = true,
    /// Source address as the channel's address-control mode advances it. On
    /// ROM sources the read pointer itself always increments (even for fixed or
    /// decrement mode), so this can differ from `src`. Hardware decides the
    /// boundary-crossing non-sequential penalty from this internal address.
    intern: u32 = 0,
    /// Set when a ROM read left the internal source at the last unit before a
    /// 0x20000 boundary: the next access is forced non-sequential. A fixed or
    /// decrementing source next to the boundary therefore pays first-access
    /// waits on every beat.
    glitch: bool = false,
    /// Shared Game Pak address latch. A ROM source or destination advances
    /// this pointer with each ROM access; the CPU-visible source/destination
    /// registers advance independently, so a RAM access in between leaves the
    /// ROM pointer where the previous ROM access left it.
    rom_addr: u32 = 0,
    /// Set once either endpoint has touched Game Pak ROM; from then on an
    /// endpoint entering ROM shares the existing latch instead of claiming it.
    rom_used: bool = false,
};

channels: [4]Channel = @splat(.{}),
/// Bitmask of channels waiting for a startup delay or a bus beat.
ready: u4 = 0,
/// Channel of the previous beat, used to charge sequential waits.
owner: ?u2 = null,
/// IF bits of channels that finished in the current span, applied by `tick`.
completion_irq: u16 = 0,
/// Legacy concurrent-CPU flag kept for snapshot wire compatibility; the DMA
/// master now stalls the CPU, so this stays false.
overlap: bool = false,
/// Wall cycles carried below the cost of the next concurrent beat.
carry: u8 = 0,
/// True while a CPU bus write is in flight, so `configure` can tell a CPU
/// trigger from a host or event write.
cpu_write: bool = false,
/// Set when the CPU itself enabled the pending transfer; IWRAM execution then
/// overlaps it.
cpu_started: bool = false,
/// Latched video-capture state: set at VCOUNT 162 when DMA3 is enabled with
/// timing 3. While set, scanlines 2..161 request a normal DMA3 transfer; the
/// next VCOUNT 162 stops an active capture and latches the following frame.
video_active: bool = false,
/// Value the last completed DMA beat drove on the data bus; an unmapped or
/// open-bus read returns it for the instruction after the one that scheduled
/// the transfer.
bus_value: u32 = 0,
/// Fallthrough address of the instruction that scheduled the last transfer;
/// the following sequential instruction is the open-bus window.
takeover_pc: u32 = 0,
/// True once a transfer has been scheduled and `takeover_pc` is meaningful.
takeover_valid: bool = false,

fn bit(ch: u2) u4 {
    return @as(u4, 1) << ch;
}

/// Extra cycles after the final beat: the reference adds 2 clocks when either
/// endpoint is below ROM (EWRAM/IWRAM/IO/palette/VRAM/OAM).
pub fn completionTail(src: u32, dst: u32) u8 {
    return if (src < 0x08000000 or dst < 0x08000000) 2 else 0;
}

/// Whether the final-beat completion tail extends the stalled CPU timeline.
/// Completion-IRQ, repeating and fixed-endpoint transfers keep the bus through
/// the tail; immediate incrementing one-shot transfers resume the CPU inside it.
inline fn stallsThroughTail(control: u16) bool {
    return control & 0x4200 != 0 or
        ((control & 0x180) == 0x100 and (control & 0x60) == 0x40);
}

fn base(ch: u2) u32 {
    return 0x04000000 + registers.dma0 + registers.dma_stride * @as(u32, ch);
}

/// Direct IO halfword read for the DMA control block. On the real bus these
/// are RAM-backed IO bytes with no read side effects, so the hot FIFO request
/// path can skip the generic byte-bus fallback; test buses without an `io`
/// page keep using `read16`.
inline fn readIo16(bus: anytype, addr: u32) u16 {
    const B = @TypeOf(bus.*);
    switch (@typeInfo(B)) {
        .@"struct" => if (comptime @hasField(B, "io")) {
            const off: usize = addr & 0x3ff;
            return @as(u16, bus.io[off]) | (@as(u16, bus.io[off + 1]) << 8);
        },
        else => {},
    }
    return bus.read16(addr);
}

inline fn readIo32(bus: anytype, addr: u32) u32 {
    return @as(u32, readIo16(bus, addr)) | (@as(u32, readIo16(bus, addr + 2)) << 16);
}

/// A ROM read whose internal source address is the last unit before a 0x20000
/// boundary makes the channel's next read non-sequential. The address used is
/// the mode-controlled internal source (fixed/decrement included), not the
/// auto-incrementing ROM read pointer.
fn boundaryGlitch(internal: u32, width: u32) bool {
    return internal >= 0x08000000 and internal < 0x0e000000 and internal & 0x1ffff == 0x20000 - width;
}

/// Applies a control-register write: reloads addresses from IO and requests an
/// immediate transfer when enabled. Disabling drops pending work but keeps the
/// address registers.
pub fn configure(self: *Dma, bus: anytype, ch: u2, enabled: bool) void {
    self.ready &= ~bit(ch);
    if (self.owner == ch) self.owner = null;
    if (!enabled) return;
    const addr = base(ch);
    const src = readIo32(bus, addr) & @as(u32, if (ch == 0) 0x07ffffff else 0x0fffffff);
    const dst = readIo32(bus, addr + 4) & @as(u32, if (ch == 3) 0x0fffffff else 0x07ffffff);
    const limit: u32 = if (ch == 3) 65536 else 16384;
    const count = readIo16(bus, addr + 8) & (limit - 1);
    self.channels[ch] = .{
        .src = src,
        .dst = dst,
        .reload = dst,
        .latch = self.channels[ch].latch,
        .start_count = if (count == 0) limit else count,
        .first = true,
        .intern = src,
        .glitch = false,
    };
    // A transfer enabled by the CPU or by a HLE BIOS transfer (CpuSet writing
    // DMAxCNT) has BIOS-origin bus writes: its POSTFLG/HALTCNT stores count.
    const bios_origin = if (@hasField(@TypeOf(bus.*), "cpu_bios_write")) bus.cpu_bios_write else false;
    if (self.cpu_write or bios_origin) self.cpu_started = true;
    self.request(bus, ch, .immediate);
}

/// Requests `event` on every channel selecting that start condition; channels
/// already pending are left alone.
pub fn trigger(self: *Dma, bus: anytype, event: Trigger) void {
    for (0..4) |i| self.request(bus, @intCast(i), event);
}

/// Requests a four-word, fixed-destination transfer on DMA1/2 when its
/// destination matches the sound FIFO at `dest`, issued by the sound unit on a
/// timer overflow.
pub fn requestFifo(self: *Dma, bus: anytype, dest: u32) void {
    for ([_]u2{ 1, 2 }) |ch| {
        if (self.channels[ch].dst == dest) self.request(bus, ch, .special);
    }
}

/// Requests one scanline of DMA3 video capture, using channel 3's programmed
/// count and width (unlike the FIFO specials on channels 1/2).
pub fn triggerVideo(self: *Dma, bus: anytype) void {
    self.request(bus, 3, .special);
}

/// VCOUNT 162 hook: latch whether DMA3 is enabled with capture timing for the
/// next frame. A capture that finished its line-161 beat clears its own enable
/// bit there; a tail still draining at VCOUNT 162 completes normally.
pub fn endVideo(self: *Dma, bus: anytype) void {
    const control = readIo16(bus, base(3) + 10);
    self.video_active = control & 0x8000 != 0 and (control >> 12) & 3 == @backingInt(Trigger.special);
}

fn request(self: *Dma, bus: anytype, ch: u2, event: Trigger) void {
    if (self.ready & bit(ch) != 0) return;
    const addr = base(ch);
    const control = readIo16(bus, addr + 10);
    if (control & 0x8000 == 0 or (control >> 12) & 3 != @backingInt(event)) return;
    const c = &self.channels[ch];
    const limit: u32 = if (ch == 3) 65536 else 16384;
    // DMA1/2 timing 3 = sound FIFO (4×32-bit, fixed dest). DMA3 timing 3 = video capture (normal).
    if (event == .special and ch < 3) {
        c.control = (control & ~@as(u16, 0x60)) | 0x440;
        c.left = 4;
    } else {
        // First transfer uses latched count; repeats reload from DMAxCNT_L (may be rewritten).
        const count = if (c.first) c.start_count else readIo16(bus, addr + 8) & (limit - 1);
        c.control = control;
        c.left = if (count == 0) limit else count;
    }
    c.first = false;
    if (ch == 3 and bus.save.isEeprom(c.dst)) bus.save.dmaCount(c.left);
    c.rom_used = false;
    if (isRomAccess(bus, c.dst)) {
        c.rom_addr = c.dst;
        c.rom_used = true;
    }
    if (isRomAccess(bus, c.src)) {
        c.rom_addr = c.src;
        c.rom_used = true;
    }
    c.delay = 3;
    self.takeover_pc = bus.cpu_fallthrough;
    self.takeover_valid = true;
    self.ready |= bit(ch);
}

/// Ages every pending channel's startup delay by `cycles`. Startup overlaps
/// other bus traffic, including another channel's startup.
pub fn tick(self: *Dma, cycles: u16) void {
    var ready = self.ready;
    while (ready != 0) : (ready &= ready - 1) {
        self.channels[@ctz(ready)].delay -|= @intCast(@min(cycles, 255));
    }
}

/// True for Game Pak ROM windows (0x08-0x0D). An active EEPROM decode at
/// 0x0D000000 is serial save I/O, not part of the shared ROM address latch.
fn isRomAccess(bus: anytype, addr: u32) bool {
    if (addr < 0x08000000 or addr >= 0x0e000000) return false;
    if (addr >> 24 == 0x0d and bus.save.isEeprom(addr)) return false;
    return true;
}

/// Prefetch-stage value on the bus when no device drives a data read. Mirrors
/// the CPU open-bus reconstruction: two halfwords ahead in Thumb (duplicated
/// for non-IWRAM regions), the instruction two slots ahead in ARM.
fn openBus(bus: anytype) u32 {
    const next = bus.cpu_fallthrough;
    if (next >> 24 == 4 or next >= 0x0d000000) return 0;
    if (!bus.cpu_thumb) return bus.read32(next +% 4);
    const ahead: u32 = bus.read16(next +% 2);
    return switch (next >> 24) {
        0, 7 => (ahead << 16) | bus.read16(next),
        3 => if (next & 2 == 0) (ahead << 16) | bus.read16(next) else ahead | (@as(u32, bus.read16(next)) << 16),
        else => ahead * 0x10001,
    };
}

/// Reads one DMA source unit. Unmapped or write-only IO lanes return the
/// CPU's prefetched open-bus value, which the DMA latches like any other
/// register read; no other source bypasses the bus.
fn readDma(bus: anytype, addr: u32, width: u32) u32 {
    const open = addr >= 0x04000800 and addr < 0x05000000 or blk: {
        if (addr < 0x04000000 or addr >= 0x04000800) break :blk false;
        const off = addr & 0x3ff;
        break :blk switch (off) {
            0x00, 0x02, 0x04, 0x06, 0x48, 0x4a, 0x50, 0x52, 0x08...0x0e => false,
            else => off < 0x60,
        };
    };
    if (open) {
        const value = openBus(bus);
        // A halfword open-bus read drives the low 16 bits on both lanes of the
        // 32-bit latch; mask before widening (multiplying the full 32-bit prefetch
        // word overflowed u32 in safe builds and corrupted the latch in fast builds).
        return if (width == 4) value else (value & 0xffff) * 0x10001;
    }
    return if (width == 4) bus.read32(addr) else @as(u32, bus.read16(addr)) * 0x10001;
}

/// Video-RAM offset for a DMA access, mirroring the bus mapping: normal VRAM
/// below 0x18000, an unusable hole in modes 3-5, then the 0x8000-mirrored tail.
inline fn dmaVideoOffset(bus: anytype, addr: u32) ?usize {
    const i = addr & 0x1ffff;
    if (i < 0x18000) return i;
    if (bus.io[registers.dispcnt] & 7 >= 3 and i < 0x1c000) return null;
    return i - 0x8000;
}

/// Halfword read for DMA sources in EWRAM, IWRAM or VRAM (no device side
/// effects), matching the generic read16 path for those regions.
inline fn dmaReadHalf(bus: anytype, addr: u32) u16 {
    const region = addr >> 24;
    if (region == 2) return std.mem.readInt(u16, bus.ewram[(addr & 0x3ffff)..][0..2], .little);
    if (region == 3) return std.mem.readInt(u16, bus.iwram[(addr & 0x7fff)..][0..2], .little);
    const lo = dmaVramByte(bus, addr);
    const hi = dmaVramByte(bus, addr + 1);
    return @as(u16, lo) | (@as(u16, hi) << 8);
}

/// Word read for DMA sources in EWRAM or IWRAM (the Direct Sound FIFO path).
inline fn dmaReadWord(bus: anytype, addr: u32) u32 {
    const a = addr & ~@as(u32, 3);
    if (a >> 24 == 2) return std.mem.readInt(u32, bus.ewram[(a & 0x3ffff)..][0..4], .little);
    return std.mem.readInt(u32, bus.iwram[(a & 0x7fff)..][0..4], .little);
}

/// Finishes a fast-path beat that exhausted its channel: clears ready/owner,
/// queues the completion IRQ, adds the completion tail and applies the
/// repeat/disable control rules exactly like the generic beat tail.
inline fn finishFastBeat(self: *Dma, bus: anytype, ch: u2, control: u16, dst_mode: u32, src: u32, dst: u32, middle: u8) u8 {
    if (self.ready & bit(ch) == 0) return middle;
    self.ready &= ~bit(ch);
    self.owner = null;
    if (control & 0x4000 != 0) self.completion_irq = @as(u16, 0x100) << ch;
    const cycles: u8 = middle + if (stallsThroughTail(control)) completionTail(src, dst) else 0;
    const video_last_line = ch == 3 and (control >> 12) & 3 == @backingInt(Trigger.special) and bus.io[registers.vcount] == registers.capture_last_line;
    if (control & 0x3000 == 0 or control & 0x200 == 0 or video_last_line) {
        bus.io[(base(ch) & 0x3ff) + 11] &= 0x7f;
    } else if (dst_mode == 3) self.channels[ch].dst = self.channels[ch].reload;
    return cycles;
}

inline fn dmaVramByte(bus: anytype, addr: u32) u8 {
    const off = dmaVideoOffset(bus, addr) orelse return 0;
    return bus.vram[off];
}

/// 32-bit write into the Direct Sound FIFO registers (the sound DMA target).
inline fn dmaWriteFifoWord(bus: anytype, addr: u32, value: u32) void {
    if (!bus.dma.cpu_write) bus.fetch_pipe.valid = false;
    bus.audio.writeFifoWord(if (addr == 0x040000a4) 1 else 0, value);
}

/// Halfword write for DMA destinations in palette or VRAM, matching write16:
/// one fetch-pipe invalidation, palette byte writes through the cache color
/// mirror, and a single cached VRAM halfword invalidation.
inline fn dmaWriteHalf(bus: anytype, addr: u32, value: u16) void {
    if (!bus.dma.cpu_write) bus.fetch_pipe.valid = false;
    const a = addr & ~@as(u32, 1);
    if (a >> 24 == 5) {
        bus.video_cache.paletteWrite(&bus.palette, a & 0x3ff, @truncate(value));
        bus.video_cache.paletteWrite(&bus.palette, (a + 1) & 0x3ff, @truncate(value >> 8));
        return;
    }
    const off = dmaVideoOffset(bus, a) orelse {
        // Mode 3-5 mirror hole: write16's byte fallback discards both bytes.
        return;
    };
    if (off < 0x17fff and dmaVideoOffset(bus, a + 1) == off + 1) {
        bus.video_cache.vramWriteHalf(&bus.vram, off, value);
        return;
    }
    bus.write16(addr, value);
}

fn beatCost(self: *const Dma, bus: anytype, ch: u2, sequential: bool) u8 {
    const c = &self.channels[ch];
    const control = c.control;
    const width: u32 = if (control & 0x400 != 0) 4 else 2;
    const src = c.src & ~(width - 1);
    const dst = c.dst & ~(width - 1);
    // Plain internal transfers: fixed per-access clocks, no ROM/IO waits.
    const sr = src >> 24;
    const dr = dst >> 24;
    if ((sr == 2 or sr == 3 or sr == 6) and (dr == 5 or dr == 6)) {
        const rc: u8 = if (width == 4)
            (if (sr == 2) 2 * bus.timing.ewram_wait + 2 else if (sr == 6) 2 else 1)
        else
            (if (sr == 2) bus.timing.ewram_wait + 1 else 1);
        return rc + @as(u8, if (width == 4) 2 else 1);
    }
    if (width == 4 and (sr == 2 or sr == 3) and (dst == 0x040000a0 or dst == 0x040000a4)) {
        const rc: u8 = if (sr == 2) 2 * bus.timing.ewram_wait + 2 else 1;
        return rc + 1;
    }
    const cart_src = src >= 0x08000000 and src < 0x0e000000;
    const cart_dst = dst >= 0x08000000 and dst < 0x0e000000;
    const seq = sequential and !c.glitch;
    const read_addr = if (isRomAccess(bus, src)) c.rom_addr else src;
    const write_addr = if (isRomAccess(bus, dst)) c.rom_addr else dst;
    return bus.timing.cost(read_addr, width, seq) + bus.timing.cost(write_addr, width, seq or (cart_src and cart_dst));
}

fn plainBurstAddr(addr: u32) bool {
    return switch (addr >> 24) {
        2, 3, 5, 6, 7 => true,
        else => false,
    };
}

/// Runs the non-final middle beats of one DMA channel while the span stays
/// before the next scheduled event and every endpoint is plain
/// RAM/VRAM/OAM/palette. The caller guarantees a single ready channel owned by
/// `ch`, zero startup delay, and a `limit` that doesn't cross an event.
/// First/final beats, ROM or IO endpoints, and boundary-glitch beats stay on
/// the exact `step` path.
pub fn burstPlain(self: *Dma, bus: anytype, ch: u2, limit: u16) u16 {
    const c = &self.channels[ch];
    var total: u16 = 0;
    while (total < limit) {
        if (self.ready != bit(ch) or self.owner != ch or c.delay != 0 or c.left <= 1 or c.glitch) break;
        if (!plainBurstAddr(c.src) or !plainBurstAddr(c.dst)) break;
        const cost = self.beatCost(bus, ch, true);
        if (@as(u16, total) + cost > limit) break;
        const got = self.beat(bus, ch, true, false);
        std.debug.assert(got == cost);
        total += got;
    }
    return total;
}

/// Advances an overlapping DMA by `cycles` wall clocks while the CPU keeps
/// running from IWRAM. Startup delays and beats are paid from this budget, so
/// they don't extend the CPU's timeline; a partial beat carries over.
pub fn background(self: *Dma, bus: anytype, cycles: u8) void {
    var budget: u16 = @as(u16, cycles) + self.carry;
    self.carry = 0;
    while (self.ready != 0) {
        var candidates = self.ready;
        var delay: u8 = 255;
        while (candidates != 0) : (candidates &= candidates - 1) {
            const wait = self.channels[@ctz(candidates)].delay;
            if (wait == 0) {
                delay = 0;
                break;
            }
            delay = @min(delay, wait);
        }
        if (delay != 0) {
            if (budget < delay) {
                self.tick(@intCast(budget));
                budget = 0;
                break;
            }
            self.tick(delay);
            budget -= delay;
            continue;
        }
        const ch: u2 = @intCast(@ctz(candidates));
        const sequential = self.owner == ch;
        var cost: u16 = self.beatCost(bus, ch, sequential);
        if (self.channels[ch].left == 1 and stallsThroughTail(self.channels[ch].control)) {
            const c = &self.channels[ch];
            const width: u32 = if (c.control & 0x400 != 0) 4 else 2;
            cost += completionTail(c.src & ~(width - 1), c.dst & ~(width - 1));
        }
        if (budget < cost) {
            self.carry = @intCast(@min(budget, 255));
            return;
        }
        const got = self.beat(bus, ch, sequential, false);
        std.debug.assert(got == cost);
        budget -= got;
    }
}

/// Advances one startup delay or one bus beat, returning the CPU cycles it
/// costs. Lower channel numbers win each arbitration boundary; a finished
/// channel's IRQ queues on `completion_irq` instead of IF.
pub fn step(self: *Dma, bus: anytype) u8 {
    self.overlap = false;
    var candidates = self.ready;
    var delay: u8 = 3;
    while (candidates != 0) : (candidates &= candidates - 1) {
        const wait = self.channels[@ctz(candidates)].delay;
        if (wait == 0) break;
        delay = @min(delay, wait);
    }
    if (candidates == 0) {
        self.owner = null;
        bus.timing.flush();
        return delay;
    }
    const ch: u2 = @intCast(@ctz(candidates));
    return self.beat(bus, ch, self.owner == ch, true);
}

fn beat(self: *Dma, bus: anytype, ch: u2, sequential: bool, exclusive: bool) u8 {
    const c = &self.channels[ch];
    self.owner = ch;
    const control = c.control;
    const width: u32 = if (control & 0x400 != 0) 4 else 2;
    const src_mode: u32 = (control >> 7) & 3;
    const dst_mode: u32 = (control >> 5) & 3;
    const src_step: u32 = switch (src_mode) {
        0, 3 => width,
        1 => 0 -% width,
        else => 0,
    };
    const dst_step: u32 = switch (dst_mode) {
        0, 3 => width,
        1 => 0 -% width,
        else => 0,
    };
    const src = c.src & ~(width - 1);
    const dst = c.dst & ~(width - 1);
    const glitch = c.glitch;
    c.glitch = false;
    const src_region = src >> 24;
    const dst_region = dst >> 24;
    // Complete fast paths for the dominant plain transfers: halfword
    // EWRAM/IWRAM/VRAM -> palette/VRAM beats, and word EWRAM/IWRAM beats into
    // a Direct Sound FIFO. These regions are never Game Pak ROM, so no ROM
    // latch or wait-state bookkeeping applies. Event-timed beats (HBlank/
    // VBlank/FIFO, timing bits non-zero) never take over the CPU pipeline, so
    // only the first-beat prefetch flush remains to replicate.
    const can_fast = !exclusive or sequential or control & 0x3000 != 0;
    if (!glitch and can_fast) {
        if (width == 2 and (src_region == 2 or src_region == 3 or src_region == 6) and
            (dst_region == 5 or dst_region == 6))
        {
            const read_cost: u8 = if (src_region == 2) bus.timing.ewram_wait + 1 else 1;
            if (exclusive and !sequential) {
                if (!bus.timing.prefetch_enabled or bus.timing.prefetch_credit == 0) bus.timing.flush();
            }
            c.glitch = boundaryGlitch(c.intern, 2);
            c.intern +%= src_step;
            c.src +%= src_step;
            const h = dmaReadHalf(bus, src);
            c.latch = @as(u32, h) * 0x10001;
            c.left -= 1;
            dmaWriteHalf(bus, dst, h);
            self.bus_value = (c.latch & 0xffff) | (c.latch << 16);
            c.dst +%= dst_step;
            const middle = read_cost + 1;
            if (c.left != 0) return middle;
            return finishFastBeat(self, bus, ch, control, dst_mode, src, dst, middle);
        }
        if (width == 4 and (src_region == 2 or src_region == 3) and
            (dst == 0x040000a0 or dst == 0x040000a4))
        {
            const read_cost: u8 = if (src_region == 2) 2 * bus.timing.ewram_wait + 2 else 1;
            if (exclusive and !sequential) {
                if (!bus.timing.prefetch_enabled or bus.timing.prefetch_credit == 0) bus.timing.flush();
            }
            c.glitch = boundaryGlitch(c.intern, 4);
            c.intern +%= src_step;
            c.src +%= src_step;
            c.latch = dmaReadWord(bus, src);
            c.left -= 1;
            dmaWriteFifoWord(bus, dst, c.latch);
            self.bus_value = c.latch;
            c.dst +%= dst_step;
            const middle = read_cost + 1;
            if (c.left != 0) return middle;
            return finishFastBeat(self, bus, ch, control, dst_mode, src, dst, middle);
        }
    }
    // Game Pak windows only: 0x0e000000..0x0fffffff is the SRAM/save window,
    // which has no generic ROM wait entry (and EEPROM at 0x0d is serial save IO).
    const src_rom = isRomAccess(bus, src);
    const dst_rom = isRomAccess(bus, dst);
    const cart_src = src_rom;
    const cart_dst = dst_rom;
    // A boundary-adjacent ROM read forces the following access to pay
    // first-access waits; with a fixed/decrementing internal address that is
    // every beat.
    const seq = sequential and !glitch;
    // When the enabling store overlaps startup, DMA still needs two handoff
    // clocks to take the bus from an active CPU pipeline.
    const takeover = exclusive and !seq and control & 0x3000 == 0 and bus.timing.pipeline_active;
    // A fetch already in progress when DMA takes the bus completes first.
    if (exclusive and !seq and (!bus.timing.prefetch_enabled or bus.timing.prefetch_credit == 0)) bus.timing.flush();
    // Both halves share one Game Pak bus burst when both endpoints are ROM.
    const read_addr = if (src_rom) c.rom_addr else src;
    const write_addr = if (dst_rom) c.rom_addr else dst;
    const read_cycles = bus.timing.cost(read_addr, width, seq);
    var cycles = read_cycles + bus.timing.cost(write_addr, width, seq or (cart_src and cart_dst));
    if (takeover) cycles += 2;
    // Stopping Game Pak prefetch for a DMA fetch costs one clock on the first
    // beat, once the prefetch engine runs at the fast setting.
    if (exclusive and !seq and control & 0x3000 == 0 and bus.timing.prefetch_enabled and bus.timing.pipeline_active) {
        if (cart_src and bus.timing.seq_wait[(src >> 25) - 4] == 2) cycles +|= 1;
        if (cart_dst and !cart_src and bus.timing.seq_wait[(dst >> 25) - 4] == 3) cycles +|= 1;
    }
    // Plain halfword transfers between IWRAM/VRAM and palette/VRAM are the
    // bulk of HBlank/VBlank DMA work; route them around the generic byte bus.
    const fast_half = width == 2 and !src_rom and !dst_rom and !glitch and src >= 0x02000000 and
        ((src >> 24) == 3 or (src >> 24) == 6) and ((dst >> 24) == 5 or (dst >> 24) == 6);
    // Internal source address before this beat decides the next access's
    // sequential penalty when it sits on a 0x20000 boundary.
    c.glitch = boundaryGlitch(c.intern, width);
    c.intern +%= src_step;
    c.src +%= if (src >= 0x08000000 and src < 0x0e000000) width else src_step;
    // DMA can't read BIOS. An inaccessible source leaves this channel's data
    // latch intact.
    if (src >= 0x02000000) {
        c.latch = if (fast_half)
            @as(u32, dmaReadHalf(bus, src)) * 0x10001
        else
            readDma(bus, read_addr, width);
    }
    if (src_rom) c.rom_addr +%= width;
    // A source entering ROM from RAM claims the shared latch only if no
    // endpoint has used it yet; otherwise the burst continues where it was.
    if (isRomAccess(bus, c.src)) {
        if (!c.rom_used) c.rom_addr = c.src;
        c.rom_used = true;
    }
    c.left -= 1;
    // The write address is resolved after the read phase: a source that just
    // entered ROM may have moved the shared latch under a ROM destination.
    const write_now = if (dst_rom) c.rom_addr else dst;
    if (width == 4) {
        bus.write32(write_now, c.latch);
        self.bus_value = c.latch;
    } else {
        const shift: u5 = if (dst & 2 == 0) 0 else 16;
        const half: u16 = @truncate(c.latch >> shift);
        if (fast_half) dmaWriteHalf(bus, write_now, half) else bus.write16(write_now, half);
        self.bus_value = (c.latch & 0xffff) | (c.latch << 16);
    }
    if (dst_rom) c.rom_addr +%= width;
    c.dst +%= dst_step;
    if (isRomAccess(bus, c.dst)) {
        if (!c.rom_used) c.rom_addr = c.dst;
        c.rom_used = true;
    }
    if (c.left != 0 or self.ready & bit(ch) == 0) return cycles;

    self.ready &= ~bit(ch);
    self.owner = null;
    if (control & 0x4000 != 0) self.completion_irq = @as(u16, 0x100) << ch;
    // The reference adds a two-cycle completion tail when either side is below
    // ROM (EWRAM/IWRAM/IO/palette/VRAM/OAM). It delays completion-IRQ/fixed
    // transfers' CPU return, repeat reload and IRQ visibility; immediate
    // incrementing transfers resume the CPU inside the tail.
    if (stallsThroughTail(control)) cycles +|= completionTail(src, dst);
    // A repeat video-capture transfer ends after its final beat on VCOUNT 161;
    // later lines have no display-start trigger. Don't clear other repeat modes.
    const video_last_line = ch == 3 and (control >> 12) & 3 == @backingInt(Trigger.special) and bus.io[registers.vcount] == registers.capture_last_line;
    if (control & 0x3000 == 0 or control & 0x200 == 0 or video_last_line) {
        bus.io[(base(ch) & 0x3ff) + 11] &= 0x7f;
    } else if (dst_mode == 3) c.dst = c.reload;
    return cycles;
}

test "ROM source next to a 0x20000 boundary forces the next access non-sequential" {
    const expect = std.testing.expect;
    try expect(boundaryGlitch(0x0801fffc, 4));
    try expect(boundaryGlitch(0x0801fffe, 2));
    try expect(!boundaryGlitch(0x0801fffc, 2)); // last halfword is one unit earlier
    try expect(!boundaryGlitch(0x08020000, 4)); // first unit is handled by the address check
    try expect(!boundaryGlitch(0x08000010, 2));
    try expect(!boundaryGlitch(0x0301fffc, 4)); // internal, not ROM
}

test "DMA halfword open-bus reads duplicate the low halfword without overflow" {
    const TestBus = struct {
        cpu_fallthrough: u32 = 0x08000010,
        cpu_thumb: bool = false,
        pub fn read32(self: *@This(), addr: u32) u32 {
            _ = self;
            _ = addr;
            return 0x12345678;
        }
        pub fn read16(self: *@This(), addr: u32) u16 {
            _ = self;
            _ = addr;
            return 0x5678;
        }
    };
    var bus: TestBus = .{};
    // 0x04000010 is a write-only/unmapped IO lane, so a halfword DMA read takes
    // the prefetch open-bus path instead of bus.read16.
    try std.testing.expectEqual(@as(u32, 0x56785678), readDma(&bus, 0x04000010, 2));
    bus.cpu_thumb = true;
    try std.testing.expectEqual(@as(u32, 0x56785678), readDma(&bus, 0x04000010, 2));
}
