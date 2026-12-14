// SPDX-License-Identifier: MPL-2.0
//! GBA DMA channels 0-3. A channel takes the bus after a three-cycle startup,
//! moves one unit per `step` and queues its completion IRQ until the final
//! beat; lower channel numbers win arbitration. DMA cannot read BIOS, and
//! EEPROM transfers update the save device's transfer count.
const Dma = @This();
/// Start condition selected by the channel's control register: an immediate
/// write, VBlank, HBlank, or a sound FIFO request.
pub const Trigger = enum(u2) { immediate, vblank, hblank, special };

const Channel = struct {
    src: u32 = 0,
    latch: u32 = 0,
    dst: u32 = 0,
    reload: u32 = 0,
    left: u32 = 0,
    control: u16 = 0,
    delay: u8 = 0,
};

channels: [4]Channel = @splat(.{}),
/// Bitmask of channels waiting for a startup delay or a bus beat.
ready: u4 = 0,
/// Channel that issued the previous beat, used to charge sequential waits.
owner: ?u2 = null,
/// IF bits of channels that finished in the current span, applied by `tick`.
completion_irq: u16 = 0,

fn bit(ch: u2) u4 {
    return @as(u4, 1) << ch;
}

fn base(ch: u2) u32 {
    return 0x040000b0 + 12 * @as(u32, ch);
}

/// Applies a control-register write: reloads the channel's addresses from its
/// IO registers and requests an immediate transfer when `enabled` is true.
/// Disabling the channel drops pending work but keeps the address registers.
pub fn configure(self: *Dma, bus: anytype, ch: u2, enabled: bool) void {
    self.ready &= ~bit(ch);
    if (self.owner == ch) self.owner = null;
    if (!enabled) return;
    const addr = base(ch);
    const src = bus.read32(addr) & @as(u32, if (ch == 0) 0x07ffffff else 0x0fffffff);
    const dst = bus.read32(addr + 4) & @as(u32, if (ch == 3) 0x0fffffff else 0x07ffffff);
    self.channels[ch] = .{ .src = src, .dst = dst, .reload = dst, .latch = self.channels[ch].latch };
    self.request(bus, ch, .immediate);
}

/// Requests `event` on every channel whose control register selects that start
/// condition; channels that are already pending are left alone.
pub fn trigger(self: *Dma, bus: anytype, event: Trigger) void {
    for (0..4) |i| self.request(bus, @intCast(i), event);
}

/// Requests a four-word, fixed-destination transfer on DMA1 or DMA2 when its
/// destination matches the sound FIFO at `dest`. The sound unit requests it when
/// its FIFO runs low on a timer overflow.
pub fn requestFifo(self: *Dma, bus: anytype, dest: u32) void {
    for ([_]u2{ 1, 2 }) |ch| {
        if (self.channels[ch].dst == dest) self.request(bus, ch, .special);
    }
}

fn request(self: *Dma, bus: anytype, ch: u2, event: Trigger) void {
    if (self.ready & bit(ch) != 0) return;
    const addr = base(ch);
    const control = bus.read16(addr + 10);
    if (control & 0x8000 == 0 or (control >> 12) & 3 != @backingInt(event)) return;
    const c = &self.channels[ch];
    const limit: u32 = if (ch == 3) 65536 else 16384;
    const count = bus.read16(addr + 8) & (limit - 1);
    c.control = control;
    c.left = if (count == 0) limit else count;
    if (ch == 3 and bus.save.isEeprom(c.dst)) bus.save.dmaCount(c.left);
    if (event == .special) {
        c.left = 4;
        c.control = (control & ~@as(u16, 0x60)) | 0x440;
    }
    c.delay = 3;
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

/// Advances one startup delay or one bus beat and returns the CPU cycles it
/// costs. Lower channel numbers win each arbitration boundary, and a finished
/// channel's IRQ is queued on `completion_irq` instead of IF.
pub fn step(self: *Dma, bus: anytype) u8 {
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
    const c = &self.channels[ch];
    const sequential = self.owner == ch;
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
    // When the enabling store overlaps startup, DMA still needs two
    // handoff clocks to take the bus from an active CPU pipeline.
    const takeover = !sequential and control & 0x3000 == 0 and bus.timing.pipeline;
    // A fetch already in progress when DMA takes the bus completes first.
    if (!sequential and (!bus.timing.prefetch or bus.timing.credit == 0)) bus.timing.flush();
    // Both halves share one Game Pak bus burst when both endpoints are ROM.
    const read_cycles = bus.timing.cost(src, width, sequential);
    var cycles = read_cycles + bus.timing.cost(dst, width, sequential or (cart_src and cart_dst));
    if (takeover) cycles += 2;
    c.src +%= if (src >= 0x08000000 and src < 0x0e000000) width else steps[src_mode];
    c.dst +%= steps[dst_mode];
    c.left -= 1;
    // DMA cannot read BIOS. An inaccessible source leaves this channel’s data latch intact.
    if (src >= 0x02000000) {
        c.latch = if (width == 4) bus.read32(src) else @as(u32, bus.read16(src)) * 0x10001;
    }
    if (width == 4) {
        bus.write32(dst, c.latch);
    } else {
        const shift: u5 = if (dst & 2 == 0) 0 else 16;
        bus.write16(dst, @truncate(c.latch >> shift));
    }
    if (c.left != 0 or self.ready & bit(ch) == 0) return cycles;

    self.ready &= ~bit(ch);
    self.owner = null;
    if (control & 0x4000 != 0) self.completion_irq = @as(u16, 0x100) << ch;
    if (control & 0x3000 == 0 or control & 0x200 == 0) {
        bus.io[(base(ch) & 0x3ff) + 11] &= 0x7f;
    } else if (dst_mode == 3) c.dst = c.reload;
    return cycles;
}
