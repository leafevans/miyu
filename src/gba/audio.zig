// SPDX-License-Identifier: MPL-2.0
//! GBA audio: GB PSG via registers 0x04000060..0x040000A7 plus two 32-byte
//! Direct Sound FIFOs through a 10-bit SOUNDBIAS PWM DAC. `tick` takes GBA CPU
//! cycles, dividing them to the 4.194304 MHz PSG clock with sub-dot time in
//! `phase`.
const std = @import("std");
const Self = @This();

const Fifo = struct {
    /// Eight 32-bit word slots written by the CPU or DMA. Both indices are 3-bit
    /// counters and a full ring (write wrapping onto read) is indistinguishable
    /// from an empty one, leaving seven usable words as on hardware; sound
    /// DMA refills at <=3 unread words so ordinary playback never fills it.
    data: [8]u32 = @splat(0),
    write: u3 = 0,
    read: u3 = 0,
    /// Word being played and bytes left in it.
    internal: u32 = 0,
    remaining: u8 = 0,
    // Last byte handed to the mixer; cleared when the FIFO runs dry.
    sample: i8 = 0,
    /// FIFO IO latch composing 8/16-bit writes into 32-bit words; every FIFO
    /// access funnels through the 32-bit write path.
    io_word: u32 = 0,

    fn words(self: *const Fifo) u8 {
        // Both indices are 3-bit, so the wrapped difference is the ring fill.
        return self.write -% self.read;
    }

    fn pushWord(self: *Fifo, word: u32) void {
        self.data[self.write] = word;
        self.write +%= 1;
    }

    // One timer overflow consumes one byte. A fresh word pops only once the
    // previous one is exhausted; an empty FIFO feeds silence.
    inline fn consumeOne(self: *Fifo) void {
        if (self.remaining == 0) {
            if (self.write == self.read) {
                self.sample = 0;
                return;
            }
            self.internal = self.data[self.read];
            self.read +%= 1;
            self.remaining = 4;
        }
        self.sample = @bitCast(@as(u8, @truncate(self.internal)));
        self.internal >>= 8;
        self.remaining -= 1;
    }

    fn consume(self: *Fifo, count: u32) void {
        var n = count;
        while (n != 0) : (n -= 1) self.consumeOne();
    }
};

const Psg = @import("../audio.zig");

/// GB PSG state, silent until SOUNDCNT_X enables it.
psg: Psg = .{ .powered = false, .regs = @splat(0), .gba_style = true, .psg_shift = 4 },
/// One 8-word (32B) FIFO per Direct Sound channel.
fifo: [2]Fifo = @splat(.{}),
/// SOUNDCNT_X master enable (bit 7).
enabled: bool = false,
/// SOUNDCNT_H low byte: PSG scale (0-1), FIFO A/B 50/100% (2-3).
volume: u8 = 0,
/// SOUNDCNT_H high byte, one nibble per FIFO: left (1), right (0), timer 0/1 (2), reset (3).
routing: u8 = 0,
/// GBA-only DAC state: SOUNDBIAS, ch3 forced volume and CPU-visible wave bank.
dac: Psg.Gba = .{},
/// CPU cycles carried below one 4-cycle PSG dot.
phase: u2 = 0,
/// CPU cycles not yet advanced through the PSG/DAC clock. The bus adds every
/// ticked span here and syncs before timer FIFO consumption, register access,
/// snapshots and API boundaries, so the audio clock is exact without per-tick
/// bookkeeping. Host-local scheduling state; never serialized.
debt: u32 = 0,

// Maps a GBA sound-register offset to its GB PSG address; registers with no PSG
// counterpart (SOUNDBIAS, wave RAM, FIFOs) map to zero.
fn address(offset: u16) u16 {
    return switch (offset) {
        0x60 => 0xff10,
        0x62...0x65 => 0xff11 + (offset - 0x62),
        0x68, 0x69 => 0xff16 + (offset - 0x68),
        0x6c, 0x6d => 0xff18 + (offset - 0x6c),
        0x70 => 0xff1a,
        0x72...0x75 => 0xff1b + (offset - 0x72),
        0x78, 0x79 => 0xff20 + (offset - 0x78),
        0x7c, 0x7d => 0xff22 + (offset - 0x7c),
        0x80, 0x81 => 0xff24 + (offset - 0x80),
        else => 0,
    };
}

/// Value a game reads from sound register `offset` (IO 0x0060..0x00A7). Reserved
/// bits are masked as the GBA exposes them; write-only regs (FIFOs) read zero.
pub fn read(self: *Self, offset: u16) u8 {
    // Bring the audio clock up to date, then materialize a deferred DAC grid
    // sample before any register read observes voice/wave state.
    self.syncDebt();
    self.psg.flushGbaPending(&self.dac);
    const mask: u8 = switch (offset) {
        0x60 => 0x7f,
        0x62, 0x68 => 0xc0,
        0x63, 0x69, 0x79, 0x7c, 0x81 => 0xff,
        0x65, 0x6d, 0x75, 0x7d => 0x40,
        0x70 => {
            // Settle channel 3 so a pending wave-bank swap is visible.
            self.psg.settleWave(&self.dac);
            return self.dac.control;
        },
        0x73 => return self.dac.volume,
        0x80 => return self.psg.regs[20],
        0x82 => return self.volume,
        0x83 => return self.routing,
        0x84 => return self.psg.read(0xff26) & 0x8f,
        0x88 => return @truncate(self.dac.bias),
        0x89 => return @truncate(self.dac.bias >> 8),
        0x90...0x9f => {
            self.psg.settleWave(&self.dac);
            return self.dac.cpu_wave[offset - 0x90];
        },
        else => return 0,
    };
    return self.psg.read(address(offset)) & mask;
}

/// Pushes one 32-bit word into FIFO `channel` (0 = A, 1 = B), advancing the
/// write index even when the ring is full.
pub fn writeFifoWord(self: *Self, channel: usize, word: u32) void {
    const c = &self.fifo[channel];
    c.io_word = word;
    c.pushWord(word);
}

/// Halfword FIFO write: the other half comes from the last written FIFO word.
pub fn writeFifoHalf(self: *Self, channel: usize, high: bool, value: u16) void {
    const c = &self.fifo[channel];
    const word = if (high)
        (c.io_word & 0xffff) | (@as(u32, value) << 16)
    else
        (c.io_word & 0xffff0000) | value;
    c.io_word = word;
    c.pushWord(word);
}

fn writeFifoByte(self: *Self, channel: usize, lane: u2, value: u8) void {
    const c = &self.fifo[channel];
    const shift: u5 = @as(u5, lane) * 8;
    c.io_word = (c.io_word & ~(@as(u32, 0xff) << shift)) | (@as(u32, value) << shift);
    c.pushWord(c.io_word);
}

pub fn write(self: *Self, offset: u16, v: u8) void {
    // Materialize any deferred DAC grid sample with the old PSG/mixer state
    // before this write settles voices or mutates mixer inputs. FIFO byte
    // writes only queue words: their sample changes on the next overflow, so
    // they need no flush.
    if (offset < 0xa0) {
        self.syncDebt();
        self.psg.flushGbaPending(&self.dac);
    }
    switch (offset) {
        0x82 => {
            self.volume = v & 0x0f;
            // Cache the PSG right shift here instead of recomputing it on every tick.
            self.psg.psg_shift = 4 - @as(u3, @intCast(self.volume & 3));
            self.dac.dac_valid = false;
        },
        0x83 => {
            self.routing = v & 0x77;
            // Only the FIFO read/write indices are reset; the partial word
            // and last samples stay in place.
            if (v & 0x08 != 0) {
                self.fifo[0].write = 0;
                self.fifo[0].read = 0;
            }
            if (v & 0x80 != 0) {
                self.fifo[1].write = 0;
                self.fifo[1].read = 0;
            }
            self.dac.dac_valid = false;
        },
        0x84 => {
            self.psg.settleWave(&self.dac);
            self.enabled = v & 0x80 != 0;
            self.psg.write(0xff26, v & 0x80);
            if (!self.enabled) {
                self.volume = 0;
                self.psg.psg_shift = 4;
                self.dac.select(&self.psg, 0);
                self.dac.volume = 0;
            }
            self.dac.dac_valid = false;
        },
        0x88, 0x89 => {
            const old_res = self.dac.resolution();
            if (offset == 0x88) {
                self.dac.bias = (self.dac.bias & 0xff00) | (v & 0xfe);
            } else {
                self.dac.bias = (self.dac.bias & 0xff) | (@as(u16, v & 0xc3) << 8);
            }
            // A bias change takes effect at the next tick's current-time sample;
            // a resolution change also renormalizes the internal grid phase.
            if (self.dac.resolution() != old_res) self.dac.resolutionChanged() else self.dac.dac_valid = false;
        },
        0x90...0x9f => {
            self.psg.settleWave(&self.dac);
            self.dac.cpu_wave[offset - 0x90] = v;
            self.dac.dac_valid = false;
        },
        0xa0...0xa7 => {
            const ch: usize = if (offset >= 0xa4) 1 else 0;
            self.writeFifoByte(ch, @truncate(offset & 3), v);
        },
        else => {
            // GBA PSG registers stay writable while SOUNDCNT_X bit 7 is clear;
            // only output and voice advancement are gated by the master enable.
            // Power-down clears the PSG state on the 1->0 edge (see 0x84).
            const addr = address(offset);
            if (addr == 0) return;
            self.psg.settleWave(&self.dac);
            if (offset == 0x70) {
                // The CPU sees the bank opposite the one played by channel 3.
                self.dac.select(&self.psg, v);
                self.psg.write(addr, v & 0x80);
            } else if (offset == 0x73) {
                // SOUND3CNT_H: bits 5-6 also program the PSG volume, while bit
                // 7 forces channel 3 to a fixed output level.
                self.dac.volume = v & 0xe0;
                self.psg.write(addr, v & 0x60);
            } else {
                self.psg.write(addr, if (offset == 0x80) v & 0x77 else v);
            }
            self.dac.dac_valid = false;
        },
    }
}

/// Whether consuming `count` bytes for `timer` would change a routed FIFO's
/// currently played sample (and therefore the mixed Direct Sound value).
inline fn consumeChangesSample(self: *const Self, timer: usize, count: u32) bool {
    if (count != 1) return true;
    const timing = self.routing ^ @as(u8, if (timer == 0) 0x44 else 0);
    inline for (0..2) |i| {
        const route_bit: u8 = if (i == 0) 0x04 else 0x40;
        if (timing & route_bit != 0) {
            const c = &self.fifo[i];
            const next: i8 = if (c.remaining == 0)
                (if (c.write == c.read) 0 else @bitCast(@as(u8, @truncate(c.data[c.read]))))
            else
                @bitCast(@as(u8, @truncate(c.internal)));
            if (next != c.sample) return true;
        }
    }
    return false;
}

/// Applies `count` timer 0/1 overflows: each FIFO routed to that timer consumes
/// one byte per overflow, and the returned mask (bit 0 A, bit 1 B) marks FIFOs
/// requesting a DMA refill — fired when fewer than four unread words remain.
pub inline fn overflow(self: *Self, timer: usize, count: u32) u2 {
    if (!self.enabled or timer > 1 or count == 0) return 0;
    // Audio ticks for a span run before that span's timer overflow in the
    // eager model; when consuming the byte changes a routed FIFO's played
    // sample, bring the deferred clock up to the overflow boundary first. If
    // the sample value is unchanged the audio state is unaffected and the sync
    // can wait for the next change.
    if (self.consumeChangesSample(timer, count)) self.syncDebt();
    // Spans usually end at the first timer overflow; handle the single-byte
    // case inline without the per-channel counter loop.
    if (count != 1) return self.overflowMany(timer, count);
    // Route bits 2 (FIFO A) and 6 (FIFO B) select the timer; flip them for
    // timer 0 so a set bit always means "this FIFO consumes on this timer".
    const timing = self.routing ^ @as(u8, if (timer == 0) 0x44 else 0);
    var requests: u2 = 0;
    if (timing & 0x04 != 0) {
        const channel = &self.fifo[0];
        if (channel.words() < 4) requests |= 1;
        channel.consumeOne();
    }
    if (timing & 0x40 != 0) {
        const channel = &self.fifo[1];
        if (channel.words() < 4) requests |= 2;
        channel.consumeOne();
    }
    return requests;
}

noinline fn overflowMany(self: *Self, timer: usize, count: u32) u2 {
    var requests: u2 = 0;
    for (&self.fifo, 0..) |*channel, i| {
        const route = self.routing >> @intCast(i * 4);
        // Output routing only mutes the mixer; timer overflows always pop a
        // FIFO byte and request a DMA refill while the FIFO is low.
        if ((route >> 2) & 1 != timer) continue;
        var n = count;
        while (n != 0) : (n -= 1) {
            if (channel.words() < 4) requests |= @as(u2, 1) << @intCast(i);
            channel.consumeOne();
        }
    }
    return requests;
}

// Sums both FIFOs into signed stereo; volume bits pick 50%/100% per channel and
// the routing nibble enables the outputs.
inline fn mix(self: *const Self) [2]i32 {
    var stereo: [2]i32 = .{ 0, 0 };
    if (!self.enabled) return stereo;
    inline for (&self.fifo, 0..) |*channel, i| {
        const route = self.routing >> @intCast(i * 4);
        const full = self.volume & (@as(u8, 4) << @intCast(i)) != 0;
        // (sample << 2) >> !volumeChA, added before SOUNDBIAS.
        const pcm = @as(i32, channel.sample) * @as(i32, if (full) 4 else 2);
        if (route & 2 != 0) stereo[0] += pcm;
        if (route & 1 != 0) stereo[1] += pcm;
    }
    return stereo;
}

/// Advances the audio clock by `cycles` CPU cycles, emitting one stereo frame
/// per sample boundary. 4 CPU cycles = 1 PSG dot; the sub-4 remainder carries in `phase`.
pub inline fn tickAdvance(self: *Self, cycles: u16) void {
    const total = cycles + self.phase;
    self.phase = @truncate(total);
    if (total < 4) return;
    const dots = total >> 2;
    // SOUNDCNT_X clear powers down the PSG and mix() returns zeros: advance
    // time and queue silence, skipping voices/mixer/SOUNDBIAS. `enabled`
    // mirrors psg.powered (both start false, written together on SOUNDCNT_X writes).
    if (!self.enabled and !self.psg.powered) {
        if (!self.psg.advanceSilentIfIdle(dots)) self.psg.tickSilentGba(dots);
        self.dac.advanceSilent(dots);
        return;
    }
    // Most bus ticks cross no boundary at all; keep that path identical to
    // the eager reference's inline accumulator.
    const units: u32 = @as(u32, dots) * 2;
    if (self.psg.advanceGbaIfIdle(units, &self.dac)) return;
    const next_phase = @as(u64, self.psg.sample_phase) + @as(u64, units) * self.psg.sample_rate;
    if (self.dac.dac_valid and self.psg.powered and next_phase < Psg.clock_units and
        self.psg.frame_cycles + units < Psg.frame_units)
    {
        // A DAC grid crossing with no host sample or frame edge in the span:
        // only record the latest grid as deferred and skip the grid loop.
        self.deferGrid(units, next_phase, self.dac.sampleInterval());
        return;
    }
    // FIFO bytes change only on timer overflows between ticks, so the mixed
    // Direct Sound value is needed only at a DAC grid point or the initial sample.
    var pcm: [2]i32 = .{ 0, 0 };
    if (!self.dac.dac_valid or
        @as(u32, self.dac.dac_phase) + units >= self.dac.sampleInterval())
    {
        pcm = self.mix();
    }
    // The fast paths above rejected this span, so the boundary loop can run
    // without repeating the host-sample/frame-edge checks.
    self.psg.tickGbaActive(units, pcm[0], pcm[1], &self.dac);
}

/// Records the latest DAC grid crossing of a span that reaches no host sample
/// or frame edge; kept out of line so the tick fast path stays compact.
noinline fn deferGrid(self: *Self, units: u32, next_phase: u64, interval: u32) void {
    const rem: u32 = (@as(u32, self.dac.dac_phase) + units) & (interval - 1);
    const pcm = self.mix();
    self.dac.pending = true;
    self.dac.pending_time = (self.psg.now +% units) -% rem;
    self.dac.pending_left = @intCast(pcm[0]);
    self.dac.pending_right = @intCast(pcm[1]);
    self.psg.now +%= units;
    self.psg.sample_phase = @intCast(next_phase);
    self.dac.dac_phase = @intCast(rem);
    self.psg.frame_cycles += units;
}

/// Advances the deferred audio clock to the current CPU time. Called before
/// timer FIFO consumption, audio register access, snapshots and API
/// boundaries; kept out of line so the per-tick bus path only accumulates.
pub noinline fn syncDebt(self: *Self) void {
    var d = self.debt;
    if (d == 0) return;
    self.debt = 0;
    // tickAdvance takes u16 cycles; keep cycles + phase inside u16.
    while (d != 0) {
        const n: u16 = @intCast(@min(d, 0xfffc));
        self.tickAdvance(n);
        d -= n;
    }
}

/// Advances the audio clock by `cycles` CPU cycles and materializes any
/// deferred DAC grid sample before returning. Direct callers (tests) observe
/// the same materialized state as the eager per-grid reference.
pub inline fn tick(self: *Self, cycles: u16) void {
    self.debt += cycles;
    self.syncDebt();
    self.psg.flushGbaPending(&self.dac);
}

/// Copies queued stereo frames into `out` (oldest first); returns count.
pub fn drain(self: *Self, out: [][2]i16) usize {
    self.syncDebt();
    self.psg.flushGbaPending(&self.dac);
    return self.psg.drain(out);
}

test "GBA PSG writes and triggers persist while SOUNDCNT_X is clear" {
    var a: Self = .{};
    a.write(0x84, 0); // master enable off
    a.write(0x80, 0x77);
    a.write(0x81, 0x11);
    a.write(0x62, 0x80); // NR11 duty
    a.write(0x63, 0xf0); // NR12 envelope + DAC on
    a.write(0x64, 0x00); // NR13 frequency low
    a.write(0x65, 0x84); // NR14 trigger
    try std.testing.expectEqual(@as(u8, 0x77), a.read(0x80));
    try std.testing.expectEqual(@as(u8, 0x11), a.read(0x81));
    try std.testing.expectEqual(@as(u8, 0x80), a.read(0x62));
    try std.testing.expectEqual(@as(u8, 0xf0), a.read(0x63));
    try std.testing.expect(a.psg.voices[0].active);
    // Enabling preserves the programmed registers and channel state.
    a.write(0x84, 0x80);
    try std.testing.expectEqual(@as(u8, 0x77), a.read(0x80));
    try std.testing.expectEqual(@as(u8, 0x11), a.read(0x81));
    try std.testing.expectEqual(@as(u8, 0xf0), a.read(0x63));
    try std.testing.expect(a.psg.voices[0].active);
    // Writing the master enable clear (even if already off) resets PSG state.
    a.write(0x84, 0);
    a.write(0x80, 0x55);
    a.write(0x84, 0);
    try std.testing.expectEqual(@as(u8, 0), a.read(0x80));
    try std.testing.expect(!a.psg.voices[0].active);
    // SOUND3CNT_L/H and wave bank selection also survive a disabled write.
    a.write(0x70, 0xc0);
    a.write(0x73, 0x40);
    try std.testing.expectEqual(@as(u8, 0xc0), a.read(0x70));
    try std.testing.expectEqual(@as(u8, 0x40), a.read(0x73));
}

test "GBA masks PSG readback and swaps wave banks" {
    var a: Self = .{};
    a.write(0x90, 0x12);
    a.write(0x84, 0x80);
    a.write(0x62, 0xff);
    a.write(0x70, 0xc0);
    a.write(0x90, 0x34);
    try std.testing.expectEqual(0xc0, a.read(0x62));
    try std.testing.expectEqual(0x12, a.psg.read(0xff30));
    a.write(0x70, 0x80);
    try std.testing.expectEqual(0x12, a.read(0x90));
    try std.testing.expectEqual(0x34, a.psg.read(0xff30));
    a.write(0x84, 0);
    try std.testing.expectEqual(0, a.read(0x62));
    try std.testing.expectEqual(2, a.read(0x89));
}

test "64-sample wave swaps the CPU bank at wrap and honors forced volume" {
    var a: Self = .{};
    a.write(0x84, 0x80);
    a.write(0x80, 0x77);
    a.write(0x81, 0x44);
    a.write(0x82, 2);
    for (0x90..0xa0) |addr| a.write(@intCast(addr), 0xff);
    a.write(0x70, 0xa0);
    a.write(0x73, 0x80);
    a.write(0x74, 0xff);
    a.write(0x75, 0x87);
    a.tick(255);
    try std.testing.expectEqual(0xa0, a.read(0x70));
    a.tick(1);
    try std.testing.expectEqual(0xe0, a.read(0x70));
    try std.testing.expectEqual(0, a.read(0x90));
    a.write(0x90, 0x12);
    a.tick(96);
    try std.testing.expectEqual([2]i16{ 8448, 8448 }, a.psg.samples[0]);
    a.tick(160);
    try std.testing.expectEqual(0xa0, a.read(0x70));
    try std.testing.expectEqual(0x12, a.psg.wave[0]);
    a.write(0x70, 0x80);
    a.tick(255);
    a.tick(1);
    try std.testing.expectEqual(0x80, a.read(0x70));
}

test "NR50 reads back the written value and clears across a sound power cycle" {
    var a: Self = .{};
    try std.testing.expectEqual(0x00, a.read(0x80));
    a.write(0x84, 0x80);
    a.write(0x80, 0x23);
    try std.testing.expectEqual(0x23, a.read(0x80));
    a.write(0x80, 0xff);
    try std.testing.expectEqual(0x77, a.read(0x80));
    a.write(0x84, 0); // power down clears PSG registers
    a.write(0x84, 0x80); // power up without rewriting NR50
    try std.testing.expectEqual(0x00, a.read(0x80));
}

test "SOUNDBIAS applies bias clamp and 48x scaling" {
    const psg = @import("../audio.zig");
    try std.testing.expectEqual(@as(i16, 24528), psg.applyBias(600, 0x200));
    try std.testing.expectEqual(@as(i16, -24576), psg.applyBias(-600, 0x200));
    try std.testing.expectEqual(@as(i16, 28800), psg.applyBias(600, 0));
    try std.testing.expectEqual(@as(i16, 0), psg.applyBias(-600, 0));
    try std.testing.expectEqual(@as(i16, 1344), psg.applyBias(28, 0x80));
    // Full-scale DAC codes with a low/high SOUNDBIAS exceed i16 after *48 and
    // must saturate, never wrap to the opposite polarity.
    try std.testing.expectEqual(@as(i16, 32767), psg.applyBias(1023, 0));
    try std.testing.expectEqual(@as(i16, -32768), psg.applyBias(-1023, 0x3ff));
    try std.testing.expectEqual(@as(i16, 32767), psg.applyBias(1023, 0x100));
    // Mid-scale negative values still pass through linearly.
    try std.testing.expectEqual(@as(i16, -24576), psg.applyBias(-512, 0x3ff));
    var a: Self = .{};
    a.write(0x84, 0x80);
    a.write(0x83, 0x12); // FIFO A feeds the left output, FIFO B the right.
    a.write(0x82, 0x0c); // Both FIFOs at 100%, PSG at 25% but silent.
    a.fifo[0].sample = 7;
    a.fifo[1].sample = -7;
    a.write(0x88, 0x80); // SOUNDBIAS level 128, resolution 0.
    a.write(0x89, 0);
    a.tick(176);
    a.tick(176);
    var out: [4][2]i16 = undefined;
    const n = a.drain(&out);
    try std.testing.expectEqual(@as(usize, 1), n);
    try std.testing.expectEqual([2]i16{ 1344, -1344 }, out[0]);
    // Resolution bits re-rate the internal DAC grid; a held FIFO value still
    // yields the same value at the next host sample.
    a.write(0x89, 0xc0);
    a.tick(176);
    a.tick(176);
    const m = a.drain(&out);
    try std.testing.expectEqual(@as(usize, 1), m);
    try std.testing.expectEqual([2]i16{ 1344, -1344 }, out[0]);
}

test "SOUNDBIAS resolution selects the internal DAC grid rate" {
    var a: Self = .{};
    a.write(0x84, 0x80);
    a.write(0x83, 0x03); // FIFO A feeds both outputs, timer 0.
    a.write(0x82, 0x0c); // Both FIFOs at 100%, PSG at 25% but silent.
    a.write(0x88, 0x00);
    a.write(0x89, 0x02); // Bias 0x200, resolution 0 (32.768 kHz grid).
    try std.testing.expectEqual(@as(u2, 0), a.dac.resolution());
    try std.testing.expectEqual(@as(u16, 256), a.dac.sampleInterval());
    a.fifo[0].sample = 7;
    a.dac.dac_valid = false;
    a.tick(4); // First tick samples the current state at time zero.
    try std.testing.expectEqual(@as(i16, 1344), a.dac.dac_left);
    // Changing the held byte is not visible until the next internal grid point.
    a.fifo[0].sample = -7;
    a.tick(255);
    try std.testing.expectEqual(@as(i16, 1344), a.dac.dac_left);
    a.tick(255); // Carries the fractional phase over the 256-half-dot boundary.
    try std.testing.expectEqual(@as(i16, -1344), a.dac.dac_left);
    // Resolution 3 runs the grid every 32 half-dots (262.144 kHz).
    a.write(0x89, 0xc2); // resolution bits 11-10 set, bias still 0x200
    try std.testing.expectEqual(@as(u2, 3), a.dac.resolution());
    try std.testing.expectEqual(@as(u16, 32), a.dac.sampleInterval());
    a.fifo[0].sample = 7;
    a.dac.dac_valid = false;
    a.tick(4);
    try std.testing.expectEqual(@as(i16, 1344), a.dac.dac_left);
    a.fifo[0].sample = -7;
    a.tick(60); // +30 half-dots crosses the 32-half-dot grid boundary.
    try std.testing.expectEqual(@as(i16, -1344), a.dac.dac_left);
}

test "SOUNDBIAS resolution changes keep the host sample rate and resync the grid" {
    var a: Self = .{};
    a.write(0x84, 0x80);
    a.write(0x83, 0x11); // FIFO A left, FIFO B right.
    a.write(0x82, 0x0c);
    a.fifo[0].sample = 1;
    a.fifo[1].sample = -1;
    var out: [64][2]i16 = undefined;
    for ([_]u8{ 0x00, 0x40, 0x80, 0xc0, 0x00, 0x80, 0x40, 0x00 }) |high| {
        a.write(0x89, high);
        var total: usize = 0;
        for (0..32) |_| {
            a.tick(255);
            a.tick(1);
            total += a.drain(&out);
        }
        // 32 * 256 CPU cycles is about 0.488 ms, or 23.4 host samples at
        // 48 kHz, independent of the internal resolution.
        try std.testing.expect(total >= 23 and total <= 24);
    }
}

test "GBA FIFO word ring requests DMA and overwrites when full" {
    var a: Self = .{};
    a.write(0x84, 0x80);
    a.write(0x83, 0x33); // Both FIFOs routed to both outputs on timer 0.
    for (0..5) |i| a.writeFifoWord(0, 0x04030201 + @as(u32, @intCast(i)) * 0x04040404);
    try std.testing.expectEqual(@as(u8, 5), a.fifo[0].words());
    // FIFO B is empty and requests on every overflow (words < 4). FIFO A has
    // five words, so it stays quiet until two words have been popped.
    for (0..5) |_| try std.testing.expectEqual(@as(u2, 2), a.overflow(0, 1));
    try std.testing.expectEqual(@as(u2, 3), a.overflow(0, 1));
    try std.testing.expectEqual(@as(i8, 6), a.fifo[0].sample);
    // A byte write to a FIFO register goes through the IO latch and pushes a
    // whole 32-bit word, composing it into the 32-bit write path.
    a.write(0xa4, 0x55);
    try std.testing.expectEqual(@as(u32, 0x00000055), a.fifo[1].io_word);
    a.write(0x83, 0x80); // Reset B's indices before the wrap test.
    // Eight words wrap the write index onto the read index, leaving the ring
    // empty; a ninth word overwrites the oldest and advances it.
    for (0..8) |i| a.writeFifoWord(1, @intCast(i + 1));
    try std.testing.expectEqual(@as(u8, 0), a.fifo[1].words());
    a.writeFifoWord(1, 99);
    try std.testing.expectEqual(@as(u8, 1), a.fifo[1].words());
    try std.testing.expectEqual(@as(u32, 99), a.fifo[1].data[a.fifo[1].read]);
    // Reset bits only clear the read/write indices; current state stays.
    a.fifo[1].sample = 77;
    a.write(0x83, 0x80);
    try std.testing.expectEqual(@as(u3, 0), a.fifo[1].write);
    try std.testing.expectEqual(@as(u3, 0), a.fifo[1].read);
    try std.testing.expectEqual(@as(i8, 77), a.fifo[1].sample);
    a.write(0x83, 0x31);
    try std.testing.expectEqual(0x31, a.read(0x83));
    // A dry FIFO outputs silence: the internal word shifts to zero after the
    // fourth byte instead of holding the last sample.
    var dry: Self = .{};
    dry.write(0x84, 0x80);
    dry.write(0x83, 0x03);
    dry.writeFifoWord(0, 0x04030201);
    for (0..4) |_| _ = dry.overflow(0, 1);
    try std.testing.expectEqual(@as(i8, 4), dry.fifo[0].sample);
    _ = dry.overflow(0, 1);
    try std.testing.expectEqual(@as(i8, 0), dry.fifo[0].sample);
}

test "FIFO byte consumption and DMA requests ignore output mute" {
    // A mute implemented by clearing the left/right routing bits must not stop
    // the FIFO from draining or requesting refills; only the mixer is silenced.
    var a: Self = .{};
    a.write(0x84, 0x80); // enable SOUNDCNT_X
    a.write(0x83, 0x40); // FIFO A (nibble 0) timer 0, both outputs off; B on timer 1
    a.writeFifoWord(0, 0x04030201);
    try std.testing.expectEqual(@as(u2, 1), a.overflow(0, 1));
    try std.testing.expectEqual(@as(u8, 0), a.fifo[0].words());
    try std.testing.expectEqual(@as(i8, 1), a.fifo[0].sample);
    try std.testing.expectEqual([2]i32{ 0, 0 }, a.mix());
    // FIFO B, timer 0, outputs off as well; a multi-overflow span drains too.
    a.write(0x83, 0x04); // B nibble 0 = timer 0, outputs off; A on timer 1
    a.writeFifoWord(1, 0x08070605);
    try std.testing.expectEqual(@as(u2, 2), a.overflow(0, 2));
    try std.testing.expectEqual(@as(u8, 0), a.fifo[1].words());
    try std.testing.expectEqual(@as(i8, 6), a.fifo[1].sample);
    try std.testing.expectEqual([2]i32{ 0, 0 }, a.mix());
}

test "GBA Direct Sound timers, stereo levels and fractional clock" {
    var a: Self = .{};
    a.write(0x83, 0x52);
    a.write(0xa0, 0x80);
    a.write(0xa4, 0x40);
    try std.testing.expectEqual(0, a.overflow(0, 1));
    a.write(0x84, 0x80);
    a.write(0x82, 4);
    try std.testing.expectEqual(1, a.overflow(0, 1));
    try std.testing.expectEqual(2, a.overflow(1, 1));
    // Direct Sound: full A is sample << 2, half B is (sample << 2) >> 1.
    try std.testing.expectEqual([2]i32{ -512, 128 }, a.mix());
    a.tick(255);
    a.tick(1);
    try std.testing.expectEqual(0, a.phase);
    for (0..64) |_| a.tick(128);
    var frames: [64][2]i16 = undefined;
    try std.testing.expect(a.drain(&frames) > 0);
}

test "GBA PSG levels are unipolar and SOUNDCNT_H scales in eighths" {
    var a: Self = .{};
    a.write(0x84, 0x80);
    a.write(0x80, 0x77); // NR50: both gains 7 (1+7 = x8)
    a.write(0x81, 0x11); // NR51: channel 1 on both outputs
    a.write(0x82, 2); // PSG volume 100% -> shift 2
    a.write(0x62, 0x80); // duty 50%
    a.write(0x63, 0xf0); // volume 15
    a.write(0x64, 0x80);
    a.write(0x65, 0x87); // trigger, frequency 0x780 (1024 Hz)
    var out: [4][2]i16 = undefined;
    a.tick(176);
    a.tick(176);
    try std.testing.expectEqual(@as(usize, 1), a.drain(&out));
    // 15 * 8 << 3 >> 2 * 48 = 11520 for the high phase, 0 for the low phase:
    // the GBA PSG is unipolar, unlike the GB mixer's bipolar channels.
    try std.testing.expectEqual([2]i16{ 11520, 11520 }, out[0]);
    a.write(0x82, 1); // 50%
    a.tick(176);
    a.tick(176);
    try std.testing.expectEqual(@as(usize, 1), a.drain(&out));
    try std.testing.expectEqual([2]i16{ 5760, 5760 }, out[0]);
    a.write(0x82, 0); // 25%
    a.tick(176);
    a.tick(176);
    try std.testing.expectEqual(@as(usize, 1), a.drain(&out));
    try std.testing.expectEqual([2]i16{ 2880, 2880 }, out[0]);
    a.write(0x82, 2);
    a.write(0x80, 0x07); // left gain 0, right gain 7
    a.tick(176);
    a.tick(176);
    try std.testing.expectEqual(@as(usize, 1), a.drain(&out));
    try std.testing.expectEqual([2]i16{ 1440, 11520 }, out[0]);
}

test "SOUNDCNT_X power-off clears low byte and channel 3 state" {
    var a: Self = .{};
    a.write(0x84, 0x80);
    a.write(0x80, 0x77);
    a.write(0x81, 0x11);
    a.write(0x82, 2);
    a.write(0x83, 0x25); // routing 0x25, low nibble 5
    a.write(0x70, 0xc0); // ch3 enable + bank 1
    a.write(0x73, 0x80); // fixed 75%
    a.write(0x88, 0x68);
    a.write(0x89, 0x02); // SOUNDBIAS = 0x0268
    a.write(0x90, 0x12); // CPU bank (bank 0 while enabled)
    a.write(0x84, 0); // power off
    try std.testing.expectEqual(0, a.read(0x82)); // low byte cleared
    try std.testing.expectEqual(0x25, a.read(0x83)); // routing kept
    try std.testing.expectEqual(0, a.read(0x70)); // size/bank/enable cleared
    try std.testing.expectEqual(0, a.read(0x73)); // ch3 volume cleared
    try std.testing.expectEqual(0, a.read(0x84));
    try std.testing.expectEqual(0x68, a.read(0x88));
    try std.testing.expectEqual(0x02, a.read(0x89));
    // Disabled hardware maps the CPU to physical bank 1, not the bank the
    // sound register selected. The byte written while enabled survives.
    a.write(0x90, 0x34);
    try std.testing.expectEqual(0x34, a.read(0x90));
    a.write(0x84, 0x80);
    try std.testing.expectEqual(0x34, a.read(0x90));
    a.write(0x70, 0xc0); // select bank 1 for playback: CPU now sees bank 0
    try std.testing.expectEqual(0x12, a.read(0x90));
}
