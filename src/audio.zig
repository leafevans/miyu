// SPDX-License-Identifier: MPL-2.0
//! GB PSG clocked at 4194304 Hz, with optional GBA Direct Sound mixing and
//! stereo PCM sampled at 48 kHz. `drain` returns caller-owned i16 stereo frames
//! from a fixed ring buffer that drops the oldest frames when it overflows.
const std = @import("std");
const Self = @This();
const clock = 4194304;
/// Output sample rate in Hz; `drain` returns stereo frames at this rate.
pub const sample_rate = 48000;
const capacity = 4096;
// Read masks for 0xff10-0xff25 in address order.
const read_masks = [_]u8{
    0x80, 0x3f, 0,    0xff, 0xbf,
    0xff, 0x3f, 0,    0xff, 0xbf,
    0x7f, 0xff, 0x9f, 0xff, 0xbf,
    0xff, 0xff, 0,    0,    0xbf,
    0,    0,
};
// Square-wave duty patterns, selected by NRx1 bits 6-7.
const duties = [_]u8{ 0x80, 0x81, 0xe1, 0x7e };

/// GBA Direct Sound view of the shared PSG: wave-bank swap and SOUNDBIAS DAC.
pub const Gba = struct {
    /// Wave RAM bank visible to the GBA CPU, 16 bytes.
    cpu_wave: [16]u8 = @splat(0),
    /// SOUND3CNT_H control bits; bit 6 swaps wave banks and bit 5 re-requests
    /// the swap at the next wave-RAM wrap.
    control: u8 = 0,
    /// SOUND3CNT_L bits 5-7; bit 7 selects the fixed GBA wave volume.
    volume: u8 = 0,
    /// SOUNDBIAS: resolution in bits 14-15 and signed bias in bits 1-9.
    bias: u16 = 0x200,

    /// Applies SOUND3CNT_H, swapping wave banks when bit 6 changes. `psg` is
    /// borrowed and must outlive the Gba.
    pub fn select(self: *Gba, psg: *Self, control: u8) void {
        if ((control ^ self.control) & 0x40 != 0) std.mem.swap([16]u8, &self.cpu_wave, &psg.wave);
        self.control = control & 0xe0;
    }
};

const Voice = struct {
    active: bool = false,
    length: u16 = 0,
    timer: u32 = 0,
    phase: u5 = 0,
    volume: u8 = 0,
    envelope: u8 = 0,

    fn clockLength(self: *Voice) void {
        if (self.length == 0) return;
        self.length -= 1;
        if (self.length == 0) self.active = false;
    }
};

/// Five registers per channel, then NR50 and NR51; starts powered but silent.
regs: [22]u8 = init: {
    var regs: [22]u8 = @splat(0);
    regs[20] = 0x77;
    regs[21] = 0xf3;
    break :init regs;
},
/// Wave RAM: 32 four-bit samples, two per byte, fetched as channel 3 plays.
wave: [16]u8 = @splat(0),
/// Selects CGB behaviour for wave-RAM access and power-down register writes.
cgb: bool = false,
/// Dots left in the DMG wave-RAM access window after channel 3 fetches a sample.
wave_window: u2 = 0,
/// High-pass filter state per stereo side, in 16.16 fixed point.
capacitor: [2]i32 = @splat(0),
/// Right shift applied to PSG output for the GBA SOUNDCNT_H PSG volume.
psg_shift: u2 = 0,
/// NR52 bit 7; clearing it resets the register file and silences all voices.
powered: bool = true,
/// The four channels in NR1x order: two pulses, wave and noise.
voices: [4]Voice = @splat(.{}),
/// 15-bit noise LFSR, reset to 0x7fff on trigger.
lfsr: u16 = 0x7fff,
/// Sweep shadow frequency for channel 1.
shadow: u16 = 0,
/// Sweep steps remaining before the next frequency update.
sweep_timer: u8 = 0,
/// Sweep is armed on trigger when NR10's pace, direction or shift bits are set.
sweep_enabled: bool = false,
/// Set once sweep negates; clearing the direction bit then stops channel 1.
negated: bool = false,
/// Frame sequencer step, 0-7, advanced every 8192 T-cycles.
frame: u3 = 0,
/// T-cycles accumulated toward the next frame-sequencer step.
frame_cycles: u32 = 0,
/// Fractional 4194304 Hz phase carried toward the next 48 kHz sample.
sample_phase: u32 = 0,
/// Stereo sample ring buffer; the oldest frame is evicted when full.
samples: [capacity][2]i16 = undefined,
/// Index of the oldest queued sample.
head: usize = 0,
/// Queued sample frames, at most `capacity`.
count: usize = 0,

/// Reads an audio register at `addr` (FF10-FF3F), applying the unreadable-bit
/// masks; wave RAM reads return the byte visible to the CPU. Unused addresses
/// read 0xff.
pub fn read(self: *Self, addr: u16) u8 {
    switch (addr) {
        0xff10...0xff25 => return self.regs[addr - 0xff10] | read_masks[addr - 0xff10],
        0xff26 => {
            var status: u8 = if (self.powered) 0xf0 else 0x70;
            inline for (self.voices, 0..) |voice, i| {
                if (voice.active) status |= 1 << i;
            }
            return status;
        },
        0xff30...0xff3f => return self.wave[self.waveIndex(addr) orelse return 0xff],
        else => return 0xff,
    }
}

fn waveIndex(self: *const Self, addr: u16) ?usize {
    const voice = self.voices[2];
    if (!voice.active) return addr - 0xff30;
    if (!self.cgb and self.wave_window == 0) return null;
    return voice.phase >> 1;
}

/// Writes an audio register or wave RAM byte, applying power-down masking,
/// length reloads and channel triggers.
pub fn write(self: *Self, addr: u16, v: u8) void {
    switch (addr) {
        0xff30...0xff3f => self.wave[self.waveIndex(addr) orelse return] = v,
        0xff26 => {
            if (self.powered and v & 0x80 == 0) {
                @memset(&self.regs, 0);
                for (&self.voices) |*voice| {
                    voice.* = .{ .length = if (self.cgb) 0 else voice.length };
                }
                self.frame = 0;
                self.frame_cycles = 0;
                self.negated = false;
            }
            self.powered = v & 0x80 != 0;
        },
        0xff10...0xff25 => {
            const r = addr - 0xff10;
            const i = r / 5;
            if (!self.powered and (self.cgb or r % 5 != 1)) return;
            const old = self.regs[r];
            if (self.powered) self.regs[r] = v;
            if (i == 4) return;
            const voice = &self.voices[i];
            switch (r % 5) {
                0 => {
                    if (i == 0 and self.negated and v & 8 == 0) voice.active = false;
                    if (i == 2 and v & 0x80 == 0) voice.active = false;
                },
                1 => voice.length = if (i == 2) 256 - @as(u16, v) else 64 - (v & 63),
                2 => if (i != 2 and v & 0xf8 == 0) {
                    voice.active = false;
                },
                4 => {
                    // `frame` names the next sequencer step. On odd steps the
                    // length-enable edge clocks length before a simultaneous trigger.
                    const extra = self.frame & 1 != 0 and v & 0x40 != 0;
                    if (extra and old & 0x40 == 0) voice.clockLength();
                    if (v & 0x80 != 0) self.trigger(i, extra);
                },
                else => {},
            }
        },
        else => {},
    }
}

inline fn frequency(self: *const Self, i: usize) u16 {
    return self.regs[i * 5 + 3] | (@as(u16, self.regs[i * 5 + 4] & 7) << 8);
}

inline fn period(self: *const Self, i: usize) u32 {
    if (i == 3) {
        const poly = self.regs[18];
        const divisor: u32 = @max(8, @as(u32, poly & 7) * 16);
        return divisor << @intCast(poly >> 4);
    }
    const scale: u32 = if (i == 2) 2 else 4;
    return (2048 - self.frequency(i)) * scale;
}

fn trigger(self: *Self, i: usize, extra: bool) void {
    const voice = &self.voices[i];
    const env = self.regs[i * 5 + 2];
    voice.active = if (i == 2) self.regs[10] & 0x80 != 0 else env & 0xf8 != 0;
    if (voice.length == 0) {
        voice.length = if (i == 2) 256 else 64;
        if (extra) voice.length -= 1;
    }
    voice.volume = env >> 4;
    voice.envelope = env & 7;
    if (self.frame == 7 and voice.envelope != 0) voice.envelope += 1;
    voice.timer = self.period(i);
    if (i == 2) {
        voice.phase = 0;
        self.wave_window = 0;
    }
    if (i == 3) self.lfsr = 0x7fff;
    if (i == 0) {
        self.shadow = self.frequency(0);
        self.sweep_timer = self.sweepPeriod();
        self.sweep_enabled = self.regs[0] & 0x77 != 0;
        self.negated = false;
        if (self.regs[0] & 7 != 0) _ = self.sweepTarget();
    }
}

fn sweepPeriod(self: *const Self) u8 {
    const pace = (self.regs[0] >> 4) & 7;
    return if (pace == 0) 8 else pace;
}

fn sweepTarget(self: *Self) u16 {
    const delta = self.shadow >> @intCast(self.regs[0] & 7);
    if (self.regs[0] & 8 != 0) {
        self.negated = true;
        return self.shadow - delta;
    }
    const target = self.shadow + delta;
    if (target > 2047) self.voices[0].active = false;
    return target;
}

fn sweep(self: *Self) void {
    if (!self.voices[0].active or !self.sweep_enabled) return;
    self.sweep_timer -= 1;
    if (self.sweep_timer != 0) return;
    self.sweep_timer = self.sweepPeriod();
    if (self.regs[0] & 0x70 == 0) return;
    const target = self.sweepTarget();
    if (target > 2047 or self.regs[0] & 7 == 0) return;
    self.shadow = target;
    self.regs[3] = @truncate(target);
    self.regs[4] = (self.regs[4] & 0xf8) | @as(u8, @intCast(target >> 8));
    _ = self.sweepTarget(); // A second overflow check can stop the channel.
}

fn sequence(self: *Self) void {
    for (&self.voices, 0..) |*voice, i| {
        if (self.frame & 1 == 0 and self.regs[i * 5 + 4] & 0x40 != 0) voice.clockLength();
        if (self.frame != 7 or !voice.active or i == 2 or voice.envelope == 0) continue;
        voice.envelope -= 1;
        if (voice.envelope == 0) {
            const env = self.regs[i * 5 + 2];
            voice.envelope = env & 7;
            if (voice.envelope == 0) continue;
            if (env & 8 != 0) {
                voice.volume = @min(15, voice.volume + 1);
            } else voice.volume -|= 1;
        }
    }
    if (self.frame == 2 or self.frame == 6) self.sweep();
    self.frame +%= 1;
}

inline fn advance(self: *Self, cycles: u32, gba: ?*Gba) void {
    self.wave_window = @intCast(@as(u32, self.wave_window) -| cycles);
    inline for (0..4) |i| {
        const voice = &self.voices[i];
        if (voice.active) {
            var remaining = cycles;
            while (remaining >= voice.timer) {
                remaining -= voice.timer;
                voice.timer = self.period(i);
                if (i == 3) {
                    const bit = (self.lfsr ^ (self.lfsr >> 1)) & 1;
                    self.lfsr = (self.lfsr >> 1) | (bit << 14);
                    if (self.regs[18] & 8 != 0) self.lfsr = (self.lfsr & 0xffbf) | (bit << 6);
                } else {
                    voice.phase +%= 1;
                    if (i == 2) {
                        if (gba) |g| {
                            if (voice.phase == 0 and g.control & 0x20 != 0) g.select(self, g.control ^ 0x40);
                        } else self.wave_window = @intCast(2 -| remaining);
                    }
                }
            }
            voice.timer -= remaining;
        }
    }
    self.frame_cycles += cycles;
    if (self.frame_cycles == 8192) {
        self.frame_cycles = 0;
        self.sequence();
    }
}

inline fn level(self: *const Self, i: usize, gba: ?*const Gba) i32 {
    const voice = self.voices[i];
    if (i == 2) {
        const volume = (self.regs[12] >> 5) & 3;
        const byte = self.wave[voice.phase >> 1];
        const nibble: i32 = if (voice.phase & 1 == 0) byte >> 4 else byte & 15;
        if (gba) |g| {
            if (g.volume & 0x80 != 0) return 2 * ((nibble * 3) >> 2) - 11;
        }
        if (volume == 0) return 0;
        return (2 * nibble - 15) >> @intCast(volume - 1);
    }
    const high = if (i == 3) self.lfsr & 1 == 0 else duties[self.regs[i * 5 + 1] >> 6] & (@as(u8, 1) << @truncate(voice.phase)) != 0;
    return if (high) voice.volume else -@as(i32, voice.volume);
}

fn highPass(self: *Self, side: usize, input: i32) i32 {
    // Matches the DMG reference decay over equal time, not equal sample counts.
    const ratio = 131072.0 / @as(f64, sample_rate);
    const dmg_charge = comptime std.math.round(65536.0 * (1.0 - std.math.pow(f64, 65368.0 / 65536.0, ratio)));
    const output = input - (self.capacitor[side] >> 16);
    const charge: i32 = if (self.cgb) 5931 else @intFromFloat(dmg_charge);
    self.capacitor[side] += output * charge;
    return output;
}

fn pwm(sample: i32, bias: u16) i32 {
    // A ten-bit biased DAC drops one more low bit per resolution step.
    const step = @as(i32, 2) << @intCast(bias >> 14);
    const shift: i32 = bias & 0x3fe;
    const dac = std.math.clamp((sample >> 6) + shift, 0, 1023);
    return ((dac & -step) - (shift & -step)) * 64;
}

inline fn mix(self: *Self, left: i32, right: i32, gba: ?*const Gba) void {
    var l: i32 = 0;
    var r: i32 = 0;
    inline for (self.voices, 0..) |voice, i| {
        if (voice.active) {
            const amplitude = self.level(i, gba);
            if (self.regs[21] & (0x10 << i) != 0) l += amplitude;
            if (self.regs[21] & (1 << i) != 0) r += amplitude;
        }
    }
    const gain = self.regs[20];
    l = (l * (1 + ((gain >> 4) & 7)) * 64) >> self.psg_shift;
    r = (r * (1 + (gain & 7)) * 64) >> self.psg_shift;
    if (gba) |g| {
        l = pwm(left + l, g.bias);
        r = pwm(right + r, g.bias);
    } else if (self.regs[2] & 0xf8 != 0 or self.regs[7] & 0xf8 != 0 or self.regs[10] & 0x80 != 0 or self.regs[17] & 0xf8 != 0) {
        // GB mixer bias follows NR50 gain; the coupling capacitor removes DC.
        const bias: i32 = 8 * 8 * 12;
        l = left +| self.highPass(0, l - bias * (1 + ((gain >> 4) & 7)));
        r = right +| self.highPass(1, r - bias * (1 + (gain & 7)));
    } else {
        // Disconnecting every DAC isolates the high-pass capacitors.
        l = left;
        r = right;
    }
    self.samples[(self.head + self.count) % capacity] = .{
        @intCast(std.math.clamp(l, -32768, 32767)),
        @intCast(std.math.clamp(r, -32768, 32767)),
    };
    if (self.count == capacity) {
        self.head = (self.head + 1) % capacity;
    } else self.count += 1;
}

/// Returns true when `cycles` T-cycles would cross the next 48 kHz sample boundary.
pub inline fn sampleDue(self: *const Self, cycles: u16) bool {
    return self.sample_phase + @as(u32, cycles) * sample_rate >= clock;
}

/// Advances by `cycles` T-cycles, splitting at sequencer and sample boundaries
/// and carrying fractional time. `left` and `right` are external stereo PCM
/// added after the PSG mix (zero for GB).
pub fn tick(self: *Self, cycles: u16, left: i32, right: i32) void {
    self.tickWithGba(cycles, left, right, null);
}

/// Same as `tick`, but also exchanges wave RAM with the GBA DAC bank selected by
/// `gba` and routes the output through its SOUNDBIAS stage.
pub inline fn tickWithGba(self: *Self, cycles: u16, left: i32, right: i32, gba: ?*Gba) void {
    var remaining: u32 = cycles;
    while (remaining != 0) {
        const to_sample = (clock - self.sample_phase + sample_rate - 1) / sample_rate;
        const step = @min(remaining, to_sample, 8192 - self.frame_cycles);
        if (self.powered) self.advance(step, gba);
        remaining -= step;
        self.sample_phase += step * sample_rate;
        if (self.sample_phase >= clock) {
            self.sample_phase -= clock;
            self.mix(left, right, gba);
        }
    }
}

/// Advances PSG state when `sampleDue` already proved no output sample falls in
/// `cycles`. Skips the sample-boundary division and mix, matching `tickWithGba`
/// minus the sample that would not be produced.
pub inline fn tickNoSample(self: *Self, cycles: u16, gba: ?*Gba) void {
    const to_frame = 8192 - self.frame_cycles;
    if (cycles < to_frame) {
        if (self.powered) self.advance(cycles, gba);
        self.sample_phase += @as(u32, cycles) * sample_rate;
        return;
    }
    var remaining: u32 = cycles;
    while (remaining != 0) {
        const step = @min(remaining, 8192 - self.frame_cycles);
        if (self.powered) self.advance(step, gba);
        remaining -= step;
        self.sample_phase += step * sample_rate;
    }
}

/// Copies up to `out.len` queued stereo frames to caller-owned `out` and returns
/// the count copied; unconsumed frames stay queued.
pub fn drain(self: *Self, out: [][2]i16) usize {
    const n = @min(self.count, out.len);
    const first = @min(n, capacity - self.head);
    @memcpy(out[0..first], self.samples[self.head..][0..first]);
    @memcpy(out[first..n], self.samples[0 .. n - first]);
    self.head = (self.head + n) % capacity;
    self.count -= n;
    return n;
}

test "DMG step response decays over one millisecond at the output rate" {
    var apu: Self = .{};
    for (0..sample_rate / 1000) |_| _ = apu.highPass(0, 10000);
    const remaining = apu.highPass(0, 10000);
    try std.testing.expect(remaining >= 7120 and remaining <= 7170);
    try std.testing.expectEqual(0, apu.highPass(1, 0));
}

test "DMG DAC bias decays through the high-pass filter" {
    var a: Self = .{};
    a.write(0xff12, 0xf0);
    a.tick(88, 0, 0);
    try std.testing.expect(a.samples[0][0] < 0);
    for (0..6) |_| a.tick(30000, 0, 0);
    try std.testing.expect(@abs(a.samples[a.count - 1][0]) < 8);
}

test "length enable edge precedes trigger and only clocks once" {
    for (0..4) |i| {
        var apu: Self = .{ .frame = 1 };
        const base: u16 = @intCast(0xff10 + 5 * i);
        apu.write(if (i == 2) base else base + 2, 0x80);
        apu.write(base + 1, 0xff);
        apu.write(base + 4, 0xc0);
        const reload: u16 = if (i == 2) 255 else 63;
        try std.testing.expectEqual(reload, apu.voices[i].length);
        apu.write(base + 4, 0xc0);
        try std.testing.expectEqual(reload, apu.voices[i].length);
        try std.testing.expect(apu.voices[i].active);
        apu.write(base + 4, 0);
        apu.write(base + 1, 0xff);
        apu.write(base + 4, 0x40);
        try std.testing.expect(!apu.voices[i].active);
    }
}

test "only DMG retains and accepts length while powered down" {
    for ([_]bool{ false, true }) |cgb| {
        var apu: Self = .{ .cgb = cgb };
        apu.write(0xff11, 63);
        apu.write(0xff26, 0);
        apu.write(0xff16, 62);
        apu.write(0xff26, 0x80);
        try std.testing.expectEqual(@as(u16, if (cgb) 0 else 1), apu.voices[0].length);
        try std.testing.expectEqual(@as(u16, if (cgb) 0 else 2), apu.voices[1].length);
    }
}

test "trigger before envelope clock skips that clock and DAC cutoff silences output" {
    var apu: Self = .{ .frame = 7 };
    apu.write(0xff17, 0x21);
    apu.write(0xff19, 0x80);
    apu.tick(8192, 0, 0);
    try std.testing.expectEqual(2, apu.voices[1].volume);
    apu.tick(32768, 0, 0);
    apu.tick(32768, 0, 0);
    try std.testing.expectEqual(1, apu.voices[1].volume);
    apu.write(0xff17, 0);
    const charge = apu.capacitor;
    const next = apu.count;
    apu.tick(88, 0, 0);
    try std.testing.expectEqual([2]i16{ 0, 0 }, apu.samples[next]);
    try std.testing.expectEqual(charge, apu.capacitor);
}

test "active wave RAM follows the fetch address and DMG access window" {
    for ([_]bool{ false, true }) |cgb| {
        var apu: Self = .{ .cgb = cgb };
        apu.write(0xff30, 0x12);
        apu.write(0xff31, 0x34);
        apu.write(0xff1a, 0x80);
        apu.write(0xff1e, 0x80);
        try std.testing.expectEqual(@as(u8, if (cgb) 0x12 else 0xff), apu.read(0xff3f));
        apu.tick(8193, 0, 0);
        try std.testing.expectEqual(0x34, apu.read(0xff3f));
        apu.write(0xff3f, 0x56);
        apu.tick(1, 0, 0);
        apu.write(0xff3f, 0x78);
        apu.write(0xff1a, 0);
        try std.testing.expectEqual(@as(u8, if (cgb) 0x78 else 0x56), apu.read(0xff31));
        try std.testing.expectEqual(0, apu.read(0xff3f));
    }
}

test "stereo high-pass removes DC independently" {
    var apu: Self = .{};
    for (0..4096) |_| {
        _ = apu.highPass(0, 7680);
        try std.testing.expectEqual(0, apu.highPass(1, 0));
    }
    try std.testing.expectEqual(0, apu.highPass(0, 7680));
    try std.testing.expectEqual(-7680, apu.highPass(0, 0));
}

test "power, wave RAM and length counter" {
    var apu: Self = .{};
    apu.write(0xff30, 0xf0);
    apu.write(0xff1a, 0x80);
    apu.write(0xff1b, 255);
    apu.write(0xff1c, 0x20);
    apu.write(0xff1e, 0xc0);
    try std.testing.expectEqual(15, apu.level(2, null));
    apu.tick(4096, 0, 0);
    try std.testing.expectEqual(-15, apu.level(2, null));
    apu.tick(4096, 0, 0);
    try std.testing.expectEqual(0xf0, apu.read(0xff26));
    apu.write(0xff26, 0);
    apu.write(0xff24, 0x77);
    try std.testing.expectEqual(0, apu.read(0xff24));
    try std.testing.expectEqual(0xf0, apu.read(0xff30));
    try std.testing.expectEqual(0x70, apu.read(0xff26));
}

test "pulse stereo routing, envelope and sweep overflow" {
    var apu: Self = .{};
    // Start at the settled NR50 bias to isolate routing from the power-on transient.
    apu.capacitor = @splat(-6144 * 65536);
    apu.write(0xff25, 0x20);
    apu.write(0xff16, 0x80);
    apu.write(0xff17, 0xf1);
    apu.write(0xff19, 0x80);
    apu.tick(88, 32767, -11);
    var out: [1][2]i16 = undefined;
    try std.testing.expectEqual(1, apu.drain(&out));
    try std.testing.expectEqual([2]i16{ 32767, -11 }, out[0]);
    apu.psg_shift = 2;
    apu.tick(88, 10, -13);
    try std.testing.expectEqual(1, apu.drain(&out));
    // The first sample charges the capacitor by floor(7680 * 458 / 65536) = 53.
    try std.testing.expectEqual([2]i16{ 1920 - 53 + 10, -13 }, out[0]);
    apu.tick(65536 - 176, 0, 0);
    try std.testing.expectEqual(14, apu.voices[1].volume);
    apu.write(0xff10, 0x11);
    apu.write(0xff12, 0xf0);
    apu.write(0xff14, 0x84);
    try std.testing.expectEqual(0xf3, apu.read(0xff26));
    apu.tick(8192 * 3, 0, 0);
    try std.testing.expectEqual(1536, apu.frequency(0));
    try std.testing.expectEqual(0xf2, apu.read(0xff26));
}

test "short noise feedback and DAC disable" {
    var apu: Self = .{};
    apu.write(0xff21, 0x80);
    apu.write(0xff22, 8);
    apu.write(0xff23, 0x80);
    apu.tick(8, 0, 0);
    try std.testing.expectEqual(0x3fbf, apu.lfsr);
    apu.write(0xff21, 0);
    try std.testing.expectEqual(0xf0, apu.read(0xff26));
}

test "exact 48 kHz and oldest frame eviction" {
    var apu: Self = .{};
    var out: [capacity][2]i16 = undefined;
    var total: usize = 0;
    for (0..128) |_| {
        apu.tick(32768, 0, 0);
        total += apu.drain(&out);
    }
    try std.testing.expectEqual(sample_rate, total);
    for (0..12) |_| apu.tick(32768, 1, -1);
    apu.tick(88, 2, -2);
    try std.testing.expectEqual(capacity, apu.drain(&out));
    try std.testing.expectEqual([2]i16{ 1, -1 }, out[capacity - 2]);
    try std.testing.expectEqual([2]i16{ 2, -2 }, out[capacity - 1]);
    try std.testing.expectEqual(0, apu.drain(&out));
}
