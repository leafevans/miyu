// SPDX-License-Identifier: MPL-2.0

const Dma = @This();
pub const Trigger = enum(u2) { immediate, vblank, hblank, special };

const Channel = struct {
    src: u32 = 0,
    dst: u32 = 0,
    reload: u32 = 0,
    left: u32 = 0,
    control: u16 = 0,
    delay: u8 = 0,
};

channels: [4]Channel = @splat(.{}),
ready: u4 = 0,
owner: ?u2 = null,
completion_irq: u16 = 0,

fn bit(ch: u2) u4 {
    return @as(u4, 1) << ch;
}

fn base(ch: u2) u32 {
    return 0x040000b0 + 12 * @as(u32, ch);
}

pub fn configure(self: *Dma, bus: anytype, ch: u2, enabled: bool) void {
    self.ready &= ~bit(ch);
    if (self.owner == ch) self.owner = null;
    if (!enabled) return;
    const addr = base(ch);
    const src = bus.read32(addr) & @as(u32, if (ch == 0) 0x07ffffff else 0x0fffffff);
    const dst = bus.read32(addr + 4) & @as(u32, if (ch == 3) 0x0fffffff else 0x07ffffff);
    self.channels[ch] = .{ .src = src, .dst = dst, .reload = dst };
    self.request(bus, ch, .immediate);
}

pub fn trigger(self: *Dma, bus: anytype, event: Trigger) void {
    for (0..4) |i| self.request(bus, @intCast(i), event);
}

/// Sound hardware requests four words on DMA1 or DMA2.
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

// Startup overlaps other bus traffic, including another channel startup.
pub fn tick(self: *Dma, cycles: u8) void {
    for (&self.channels) |*c| c.delay -|= cycles;
}

/// One startup delay or one bus beat. Lower channel numbers win each boundary.
pub fn step(self: *Dma, bus: anytype) u8 {
    const ch: u2 = @intCast(@ctz(self.ready));
    const c = &self.channels[ch];
    if (c.delay != 0) {
        self.owner = null;
        bus.timing.flush();
        return c.delay;
    }
    if (self.owner == null) bus.timing.flush();
    const sequential = self.owner == ch;
    self.owner = ch;
    const control = c.control;
    const width: u32 = if (control & 0x400 != 0) 4 else 2;
    const steps = [_]u32{ width, 0 -% width, 0, width };
    const src_mode = (control >> 7) & 3;
    const dst_mode = (control >> 5) & 3;
    const src = c.src & ~(width - 1);
    const dst = c.dst & ~(width - 1);
    const cycles = bus.timing.cost(src, width, sequential) + bus.timing.cost(dst, width, sequential);
    c.src +%= if (src >= 0x08000000 and src < 0x0e000000) width else steps[src_mode];
    c.dst +%= steps[dst_mode];
    c.left -= 1;
    if (width == 4) bus.write32(dst, bus.read32(src)) else bus.write16(dst, bus.read16(src));
    if (c.left != 0 or self.ready & bit(ch) == 0) return cycles;

    self.ready &= ~bit(ch);
    self.owner = null;
    if (control & 0x4000 != 0) self.completion_irq = @as(u16, 0x80) << ch;
    if (control & 0x3000 == 0 or control & 0x200 == 0) {
        bus.io[(base(ch) & 0x3ff) + 11] &= 0x7f;
    } else if (dst_mode == 3) c.dst = c.reload;
    return cycles;
}
