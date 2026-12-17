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
};

channels: [4]Channel = @splat(.{}),
/// Bitmask of channels waiting for a startup delay or a bus beat.
ready: u4 = 0,
/// Channel of the previous beat, used to charge sequential waits.
owner: ?u2 = null,
/// IF bits of channels that finished in the current span, applied by `tick`.
completion_irq: u16 = 0,
/// True while the CPU runs from IWRAM and DMA advances in parallel; beats
/// consume wall-clock time without adding to the CPU cycle count.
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

fn base(ch: u2) u32 {
    return 0x04000000 + registers.dma0 + registers.dma_stride * @as(u32, ch);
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
    const src = bus.read32(addr) & @as(u32, if (ch == 0) 0x07ffffff else 0x0fffffff);
    const dst = bus.read32(addr + 4) & @as(u32, if (ch == 3) 0x0fffffff else 0x07ffffff);
    const limit: u32 = if (ch == 3) 65536 else 16384;
    const count = bus.read16(addr + 8) & (limit - 1);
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
    if (self.cpu_write) self.cpu_started = true;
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
    const control = bus.read16(base(3) + 10);
    self.video_active = control & 0x8000 != 0 and (control >> 12) & 3 == @backingInt(Trigger.special);
}

fn request(self: *Dma, bus: anytype, ch: u2, event: Trigger) void {
    if (self.ready & bit(ch) != 0) return;
    const addr = base(ch);
    const control = bus.read16(addr + 10);
    if (control & 0x8000 == 0 or (control >> 12) & 3 != @backingInt(event)) return;
    const c = &self.channels[ch];
    const limit: u32 = if (ch == 3) 65536 else 16384;
    // First transfer uses latched count; repeats reload from DMAxCNT_L (may be rewritten).
    const count = if (c.first) c.start_count else bus.read16(addr + 8) & (limit - 1);
    c.control = control;
    c.left = if (count == 0) limit else count;
    c.first = false;
    if (ch == 3 and bus.save.isEeprom(c.dst)) bus.save.dmaCount(c.left);
    // DMA1/2 timing 3 = sound FIFO (4×32-bit, fixed dest). DMA3 timing 3 = video capture (normal).
    if (event == .special and ch < 3) {
        c.left = 4;
        c.control = (control & ~@as(u16, 0x60)) | 0x440;
    }
    c.delay = 3;
    self.takeover_pc = bus.cpu_fallthrough;
    self.takeover_valid = true;
    self.ready |= bit(ch);
}

/// Ages every pending channel's startup delay by `cycles`. Startup overlaps
/// other bus traffic, including another channel's startup.
pub fn tick(self: *Dma, cycles: u8) void {
    var ready = self.ready;
    while (ready != 0) : (ready &= ready - 1) {
        self.channels[@ctz(ready)].delay -|= cycles;
    }
}

fn beatCost(self: *const Dma, bus: anytype, ch: u2, sequential: bool) u8 {
    const c = &self.channels[ch];
    const control = c.control;
    const width: u32 = if (control & 0x400 != 0) 4 else 2;
    const src = c.src & ~(width - 1);
    const dst = c.dst & ~(width - 1);
    const cart_src = src >= 0x08000000;
    const cart_dst = dst >= 0x08000000;
    const seq = sequential and !c.glitch;
    return bus.timing.cost(src, width, seq) + bus.timing.cost(dst, width, seq or (cart_src and cart_dst));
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
        const cost = self.beatCost(bus, ch, sequential);
        if (budget < cost) {
            self.carry = @intCast(@min(budget, 255));
            return;
        }
        budget -= self.beat(bus, ch, sequential, false);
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
    const steps = [_]u32{ width, 0 -% width, 0, width };
    const src_mode = (control >> 7) & 3;
    const dst_mode = (control >> 5) & 3;
    const src = c.src & ~(width - 1);
    const dst = c.dst & ~(width - 1);
    const cart_src = src >= 0x08000000;
    const cart_dst = dst >= 0x08000000;
    // A boundary-adjacent ROM read forces the following access to pay
    // first-access waits; with a fixed/decrementing internal address that is
    // every beat.
    const glitch = c.glitch;
    c.glitch = false;
    const seq = sequential and !glitch;
    // When the enabling store overlaps startup, DMA still needs two handoff
    // clocks to take the bus from an active CPU pipeline.
    const takeover = exclusive and !seq and control & 0x3000 == 0 and bus.timing.pipeline_active;
    // A fetch already in progress when DMA takes the bus completes first.
    if (exclusive and !seq and (!bus.timing.prefetch_enabled or bus.timing.prefetch_credit == 0)) bus.timing.flush();
    // Both halves share one Game Pak bus burst when both endpoints are ROM.
    const read_cycles = bus.timing.cost(src, width, seq);
    var cycles = read_cycles + bus.timing.cost(dst, width, seq or (cart_src and cart_dst));
    if (takeover) cycles += 2;
    // Stopping Game Pak prefetch for a DMA fetch costs one clock on the first
    // beat, once the prefetch engine runs at the fast setting.
    if (exclusive and !seq and control & 0x3000 == 0 and bus.timing.prefetch_enabled and bus.timing.pipeline_active) {
        if (cart_src and bus.timing.seq_wait[(src >> 25) - 4] == 2) cycles +|= 1;
        if (cart_dst and !cart_src and bus.timing.seq_wait[(dst >> 25) - 4] == 3) cycles +|= 1;
    }
    // Internal source address before this beat decides the next access's
    // sequential penalty when it sits on a 0x20000 boundary.
    c.glitch = boundaryGlitch(c.intern, width);
    c.intern +%= steps[src_mode];
    c.src +%= if (src >= 0x08000000 and src < 0x0e000000) width else steps[src_mode];
    c.dst +%= steps[dst_mode];
    c.left -= 1;
    // DMA can't read BIOS. An inaccessible source leaves this channel's data
    // latch intact.
    if (src >= 0x02000000) {
        c.latch = if (width == 4) bus.read32(src) else @as(u32, bus.read16(src)) * 0x10001;
    }
    if (width == 4) {
        bus.write32(dst, c.latch);
        self.bus_value = c.latch;
    } else {
        const shift: u5 = if (dst & 2 == 0) 0 else 16;
        bus.write16(dst, @truncate(c.latch >> shift));
        self.bus_value = (c.latch & 0xffff) | (c.latch << 16);
    }
    if (c.left != 0 or self.ready & bit(ch) == 0) return cycles;

    self.ready &= ~bit(ch);
    self.owner = null;
    if (control & 0x4000 != 0) self.completion_irq = @as(u16, 0x100) << ch;
    // The reference adds a two-cycle completion tail when either side is below
    // ROM (EWRAM/IWRAM/IO/palette/VRAM/OAM). It delays the completion IRQ,
    // repeat reload/trigger visibility and the return to the CPU.
    cycles +|= completionTail(src, dst);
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
