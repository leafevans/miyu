// SPDX-License-Identifier: MPL-2.0
//! GB PSG clocked at half-dot resolution (8,388,608 Hz), with optional GBA
//! Direct Sound mixing and stereo PCM at a runtime-configurable rate. `drain`
//! returns caller-owned i16 frames from a fixed ring buffer that drops the
//! oldest on overflow.
//!
//! Each channel keeps an absolute `last_update` and settles lazily when read,
//! written or sampled; frequencies apply immediately relative to elapsed time.
//! The frame sequencer isn't free running: the GB bus reports DIV falling
//! edges via `frameEdge`/`divReset`, while GBA and standalone paths use a
//! DIV-like 8192-dot clock.
const std = @import("std");
const Self = @This();
const clock = 4194304;
pub const clock_units = clock * 2;
/// Default output sample rate (Hz); hosts may pick 8000..192000 per core.
pub const default_sample_rate = 48000;
/// Inclusive sample-rate range; 192 kHz still fits the 4096-frame ring.
pub const min_sample_rate = 8000;
pub const max_sample_rate = 192000;
const capacity = 4096;
/// One frame-sequencer step: 8192 base-clock dots = 16384 half-dots.
pub const frame_units = 16384;
/// Read masks for 0xff10-0xff25 in address order.
const read_masks = [_]u8{
    0x80, 0x3f, 0,    0xff, 0xbf,
    0xff, 0x3f, 0,    0xff, 0xbf,
    0x7f, 0xff, 0x9f, 0xff, 0xbf,
    0xff, 0xff, 0,    0,    0xbf,
    0,    0,
};
// Square-wave duty patterns (NRx1 bits 6-7); bit `index` is high.
const duties = [_]u8{ 0x80, 0x81, 0xe1, 0x7e };

/// GBA Direct Sound view of the shared PSG: wave-bank swap and SOUNDBIAS DAC.
pub const Gba = struct {
    /// Wave RAM bank visible to the GBA CPU, 16 bytes.
    cpu_wave: [16]u8 = @splat(0),
    /// SOUND3CNT_H control bits; bit 6 swaps wave banks, bit 5 re-requests the
    /// swap at the next wave-RAM wrap.
    control: u8 = 0,
    /// SOUND3CNT_L bits 5-7; bit 7 selects the fixed GBA wave volume.
    volume: u8 = 0,
    /// SOUNDBIAS: resolution in bits 14-15, signed bias in bits 1-9.
    bias: u16 = 0x200,
    /// Half-dot phase since the last internal DAC grid sample (0..interval-1).
    /// The grid runs at 32768 << resolution Hz, independent of the host rate.
    dac_phase: u16 = 0,
    /// Latest internal DAC stereo sample, held until the next grid point.
    dac_left: i16 = 0,
    dac_right: i16 = 0,
    /// False until the first grid sample (or after silence/resolution changes),
    /// so a fresh SOUNDBIAS/FIFO value is visible at the current time.
    dac_valid: bool = false,
    /// Deferred internal DAC grid sample: when set, the voice state and output
    /// for the grid at `pending_time` have not been materialized yet. The
    /// baseline settles every grid point; this host-local scheduling state
    /// defers that to the next host sample or explicit flush. Never serialized.
    pending: bool = false,
    /// Absolute PSG half-dot timestamp of the deferred grid point.
    pending_time: u32 = 0,
    /// Direct Sound PCM captured when the deferred grid point was reached
    /// (two FIFO channels of signed 8-bit samples, scaled by 2 or 4).
    pending_left: i16 = 0,
    pending_right: i16 = 0,

    /// SOUNDBIAS resolution field: 0..3 selects 32.768, 65.536, 131.072 or
    /// 262.144 kHz for the internal DAC grid.
    pub fn resolution(self: *const Gba) u2 {
        return @truncate(self.bias >> 14);
    }

    /// Half-dots between internal DAC samples: 256 >> resolution (the PSG
    /// half-dot clock is 8,388,608 Hz, so res 0 gives 32,768 Hz).
    pub fn sampleInterval(self: *const Gba) u16 {
        return @as(u16, 256) >> @intCast(self.resolution());
    }

    /// Advances the DAC grid phase while the mixer is powered down without
    /// walking each internal sample. The next active tick resynchronizes.
    pub inline fn advanceSilent(self: *Gba, cycles: u16) void {
        // The interval is 256 >> resolution, always a power of two.
        const interval: u32 = self.sampleInterval();
        const units: u32 = @as(u32, cycles) * 2;
        self.dac_phase = @intCast((@as(u32, self.dac_phase) + units) & (interval - 1));
        self.dac_left = 0;
        self.dac_right = 0;
        self.dac_valid = false;
    }

    /// Normalizes the grid phase after a SOUNDBIAS resolution change.
    pub fn resolutionChanged(self: *Gba) void {
        const interval: u32 = self.sampleInterval();
        self.dac_phase = @intCast(@as(u32, self.dac_phase) & (interval - 1));
        self.dac_valid = false;
    }

    /// Applies SOUND3CNT_H, swapping wave banks when bit 6 changes. `psg` is
    /// borrowed and must outlive the Gba.
    pub fn select(self: *Gba, psg: *Self, control: u8) void {
        if ((control ^ self.control) & 0x40 != 0) std.mem.swap([16]u8, &self.cpu_wave, &psg.wave);
        self.control = control & 0xe0;
    }
};

/// State shared by the four channels. Times are absolute half-dot timestamps
/// (wrapping u32); `last_update` is the last duty/LFSR step or wave fetch.
const Voice = struct {
    /// Playing flag mirrored by NR52 bits 0-3.
    active: bool = false,
    /// Length counter; clocked on even frame-sequencer steps.
    length: u16 = 0,
    /// Current envelope volume, 0-15.
    volume: u8 = 0,
    /// Steps left before the envelope clocks again.
    envelope: u8 = 0,
    /// Envelope inactivity: 0 alive, 1 held at 15, 2 held at 0.
    dead: u2 = 2,
    /// Square duty step (0-7).
    index: u3 = 0,
    /// Wave RAM sample position (0-31), nibble high first.
    phase: u5 = 0,
    /// Current digital output bit for square/noise channels.
    high: bool = false,
    /// Current 4-bit PCM value for CGB PCM12/PCM34 readback.
    sample: u8 = 0,
    /// Absolute half-dot time of the last step or fetch.
    last_update: u32 = 0,
};

/// Five registers per channel, then NR50 and NR51; starts powered but silent.
regs: [22]u8 = init: {
    var regs: [22]u8 = @splat(0);
    regs[20] = 0x77;
    regs[21] = 0xf3;
    break :init regs;
},
/// Wave RAM: 32 four-bit samples, two per byte.
wave: [16]u8 = @splat(0),
/// CGB behaviour for wave-RAM access, zombie envelopes and power writes.
cgb: bool = false,
/// Host-selected output sample rate (Hz), carried by snapshots.
sample_rate: u32 = default_sample_rate,
/// DMG high-pass coefficient for the current sample rate.
dmg_charge: i32 = defaultDmgCharge(default_sample_rate),
/// GBA-style PSG: wave RAM readable while playing and no channel-3 fetch delay.
gba_style: bool = false,
/// True when the GB bus clocks the frame sequencer from DIV falling edges.
external_frame: bool = false,
/// High-pass filter state per stereo side, 16.16 fixed point.
capacitor: [2]i32 = @splat(0),
/// Right shift applied to PSG output for GBA PSG volume: `4 - volume`.
psg_shift: u3 = 0,
/// NR52 bit 7; clearing it resets the register file and silences all channels.
powered: bool = true,
/// The four channels in NRx0 order: two pulses, wave and noise.
voices: [4]Voice = @splat(.{}),
/// 15-bit noise LFSR in complemented form (reset to 0x7fff on trigger).
lfsr: u16 = 0x7fff,
/// Signed sum of noise LFSR step levels in the current output sample window
/// (positive steps add, negative steps subtract the volume).
noise_sum: i32 = 0,
/// LFSR steps accumulated into `noise_sum` since the last average.
noise_count: u32 = 0,
/// Current host-derived SGB S-APU PCM sample injected before the high-pass filters.
sgb_mix: i32 = 0,
/// Absolute half-dot timestamp (wrapping).
now: u32 = 0,
/// Last frame-sequencer step executed (0-7).
frame: u3 = 0,
/// T-cycles since reset in standalone/GBA mode; drives the automatic clock.
frame_cycles: u32 = 0,
/// Suppresses the first frame-sequencer step after NR52 powers on.
frame_skip: bool = false,
/// Channel 1 sweep: steps left, shadow frequency and "negate occurred" latch.
sweep_step: u8 = 8,
sweep_real: u16 = 0,
sweep_enabled: bool = false,
sweep_occurred: bool = false,
/// Channel 3: DMG wave-RAM access window and time of the next sample fetch.
readable: bool = false,
next_update: u32 = 0,
/// Fractional phase of the resampler, in half-dot units.
sample_phase: u32 = 0,
/// Stereo sample ring buffer; oldest frame evicted when full.
samples: [capacity][2]i16 = undefined,
/// Index of the oldest queued sample.
head: usize = 0,
/// Queued sample frames, at most `capacity`.
count: usize = 0,

const Style = enum { dmg, cgb, gba };

inline fn style(self: *const Self) Style {
    if (self.gba_style) return .gba;
    return if (self.cgb) .cgb else .dmg;
}

/// Reads an audio register at `addr` (FF10-FF3F) with unreadable-bit masks;
/// wave RAM returns the CPU-visible byte. Unused addresses read 0xff.
pub fn read(self: *Self, addr: u16) u8 {
    switch (addr) {
        0xff10...0xff25 => return self.regs[addr - 0xff10] | read_masks[addr - 0xff10],
        0xff26 => {
            // Sweep overflow disables channel 1 asynchronously: settle the
            // CGB-E sweep timers up to `now` so NR52 reflects it, as the
            // reference does before a read.
            if (self.powered) self.sweepAdvance();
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

/// Wave-RAM byte the CPU maps at `addr`, or null when a DMG fetch lockout hides
/// it. Playing channels on CGB/GBA expose the fetch position.
fn waveIndex(self: *Self, addr: u16) ?usize {
    self.run(0x4, null);
    const voice = &self.voices[2];
    if (!voice.active) return addr - 0xff30;
    if (self.readable or self.cgb or self.gba_style) return voice.phase >> 1;
    return null;
}

/// Applies a write to NR52: powering down clears registers/channels; powering
/// up restarts the frame sequencer at step 7 (one step before length).
fn writeNR52(self: *Self, v: u8) void {
    const enable = v & 0x80 != 0;
    const was = self.powered;
    self.powered = enable;
    // A cleared master enable clears the PSG on GBA even if it was already off
    // (matching the reference SOUNDCNT_X handler); DMG/CGB clear on the 1->0 edge.
    if ((was or self.gba_style) and !enable) {
        @memset(&self.regs, 0);
        for (&self.voices) |*voice| {
            voice.* = .{ .length = if (self.cgb or self.gba_style) 0 else voice.length };
        }
        self.sweep_occurred = false;
        self.sweep_enabled = false;
        self.readable = false;
        self.noise_sum = 0;
        self.noise_count = 0;
    } else if (!was and enable) {
        self.frame = 7;
        self.frame_skip = false;
        self.noise_sum = 0;
        self.noise_count = 0;
        // CGB bus path: remember power-on time for LF divider and noise alignment
        // (bit 0 carries the skipped-first-DIV-event parity, see divOdd).
        if (self.external_frame and self.style() == .cgb) self.frame_cycles = self.now & ~@as(u32, 3);
        if (self.external_frame) self.frame_cycles &= ~@as(u32, 1);
        if (self.external_frame and self.style() == .cgb) {
            self.sweepSet(.{});
            self.voices[2].last_update = self.now;
        }
    }
}

/// Writes an audio register or wave RAM byte, applying power-down masking,
/// length reloads, zombie envelopes and channel triggers.
pub fn write(self: *Self, addr: u16, v: u8) void {
    if (addr >= 0xff30 and addr <= 0xff3f) {
        if (self.waveIndex(addr)) |idx| self.wave[idx] = v;
        return;
    }
    if (addr == 0xff26) return self.writeNR52(v);
    if (addr < 0xff10 or addr > 0xff25) return;
    const r = addr - 0xff10;
    if (r >= 20) {
        // NR50/NR51: settle channels under the old routing first. GBA keeps
        // these registers writable while SOUNDCNT_X is clear; DMG/CGB reject.
        if (!self.powered and !self.gba_style) return;
        self.run(0xF, null);
        self.regs[r] = v;
        return;
    }
    const i: usize = r / 5;
    const pos = r % 5;
    const voice = &self.voices[i];
    if (pos == 1) {
        // NRx1 reloads length even while powered down on DMG; the register
        // ignores the write, so readback stays masked. GBA keeps all PSG
        // registers writable while the master enable is clear.
        if (!self.powered) {
            if (self.gba_style) {
                self.regs[r] = v;
                voice.length = if (i == 2) 256 - @as(u16, v) else 64 - @as(u16, v & 63);
                return;
            }
            if (self.cgb) return;
            voice.length = if (i == 2) 256 - @as(u16, v) else 64 - @as(u16, v & 63);
            return;
        }
        // Settle first: a duty step at this exact instant still uses the old
        // NRx1 value, as the reference runs the APU before latching the write.
        self.run(@as(u8, 1) << @intCast(i), null);
        self.regs[r] = v;
        voice.length = if (i == 2) 256 - @as(u16, v) else 64 - @as(u16, v & 63);
        return;
    }
    if (!self.powered and !self.gba_style) return;
    const old = self.regs[r];
    const channel_mask: u8 = @as(u8, 1) << @intCast(i);
    switch (pos) {
        0 => switch (i) {
            0 => {
                // NR10: settle channel 1 under the old sweep, then latch.
                self.run(0x1, null);
                if (self.cgbEnvelope()) {
                    self.writeNR10Cgb(old, v);
                } else {
                    self.regs[0] = v;
                    if (self.sweep_occurred and old & 8 != 0 and v & 8 == 0) voice.active = false;
                    self.sweep_occurred = false;
                }
            },
            2 => {
                // NR30: DAC enable; disabling stops channel 3 immediately.
                self.run(0x4, null);
                self.regs[10] = v;
                if (v & 0x80 == 0) {
                    voice.active = false;
                    voice.sample = 0;
                    voice.high = false;
                }
            },
            else => self.regs[r] = v,
        },
        2 => {
            self.run(channel_mask, null);
            self.regs[r] = v;
            if (i == 2) {
                if (voice.active and (self.style() != .cgb or voice.high)) self.updateWaveSample();
            } else if (self.cgbEnvelope()) {
                if (v & 0xf8 == 0) {
                    // Writing NRx2 with DAC bits clear disables the DAC.
                    voice.active = false;
                    voice.sample = 0;
                    voice.high = false;
                } else if (voice.active) {
                    self.nrx2GlitchCgb(i, v, old);
                    if (i == 3) {
                        voice.sample = if (voice.high) voice.volume else 0;
                    } else self.updateSquareVolume(i);
                }
            } else {
                // Envelope zombie: writing NRx2 while playing can nudge the
                // current volume, with different rules on DMG and CGB.
                const env = v;
                if (env & 7 == 0) {
                    switch (self.style()) {
                        .dmg => voice.volume +%= 1,
                        .cgb => {
                            if ((env & 8 != 0) == (old & 8 != 0)) {
                                voice.volume +%= if (env & 8 != 0) 1 else 2;
                            } else voice.volume = 0;
                        },
                        .gba => {},
                    }
                    voice.volume &= 0x0f;
                }
                self.updateEnvelopeDead(env, i);
                if (voice.active) self.updateSquareVolume(i);
                if (env >> 4 == 0 and env & 8 == 0) voice.active = false;
            }
        },
        3 => {
            const just_reloaded = i < 2 and self.external_frame and self.squareStepAtNow(i);
            self.run(channel_mask, null);
            const old_freq = self.frequency(i);
            if (i == 3 and self.cgbEnvelope() and voice.active) self.noiseAdjustNr43(old, v);
            self.regs[r] = v;
            if (i < 2 and voice.active and self.external_frame) self.rescheduleSquare(i, old_freq, just_reloaded);
        },
        4 => {
            // NRx4: settle under the old stop/length state, apply the stop-bit
            // edge, then trigger. Bit 7 latches freq upper bits before triggering.
            const just_reloaded = i < 2 and self.external_frame and self.squareStepAtNow(i);
            self.run(channel_mask, null);
            const old_freq = self.frequency(i);
            // Reference timing hack: lowering the frequency upper bits from 7 on
            // CGB-D/E while active steps the sample index back one when the write
            // lands within the first APU tick of a freshly reloaded countdown.
            if (i < 2 and self.cgbEnvelope() and v & 0x80 == 0 and voice.active and
                old & 7 == 7 and v & 7 != 7 and voice.dead & 2 != 0)
            {
                const d: i32 = 2047 - @as(i32, old_freq);
                const elapsed = @divTrunc(@as(i32, @bitCast(self.now -% voice.last_update)), 4);
                if (elapsed >= 0 and ((2 * d + 1 - elapsed) >> 1) == d) voice.index -%= 1;
            }
            self.regs[r] = v;
            if (i < 2 and voice.active and self.external_frame and v & 0x80 == 0) self.rescheduleSquare(i, old_freq, just_reloaded);
            const was_stop = old & 0x40 != 0;
            const stop = v & 0x40 != 0;
            if (!was_stop and stop and voice.length != 0 and self.divOdd()) {
                voice.length -= 1;
                if (voice.length == 0) voice.active = false;
            }
            if (v & 0x80 != 0) switch (i) {
                0, 1 => self.triggerSquare(i),
                2 => self.triggerWave(),
                else => self.triggerNoise(),
            };
        },
        else => unreachable,
    }
}

inline fn frequency(self: *const Self, i: usize) u16 {
    return self.regs[i * 5 + 3] | (@as(u16, self.regs[i * 5 + 4] & 7) << 8);
}

/// Current envelope volume of channel 3 after the NR32 shift, or 0 with the DAC
/// off. Separate from `level` so PCM34 readback matches hardware while the mixer
/// keeps its signed, zero-centred wave scale.
fn wavePcm(self: *const Self) u8 {
    const voice = &self.voices[2];
    const byte = self.wave[voice.phase >> 1];
    const nibble: u8 = if (voice.phase & 1 == 0) byte >> 4 else byte & 0x0f;
    const volume = (self.regs[12] >> 5) & 3;
    const shift: u3 = switch (volume) {
        0 => 4,
        1 => 0,
        2 => 1,
        else => 2,
    };
    return (nibble >> shift) & 0x0f;
}

fn updateWaveSample(self: *Self) void {
    self.voices[2].sample = self.wavePcm();
}

fn updateSquareSample(self: *Self, i: usize) void {
    const voice = &self.voices[i];
    const duty = (self.regs[i * 5 + 1] >> 6) & 3;
    voice.high = (duties[duty] >> voice.index) & 1 != 0;
    voice.sample = if (voice.high) voice.volume else 0;
}

/// Volume-only update: the duty bit is latched on each duty step, so NRx2
/// writes and envelope clocks change the level against the retained bit and a
/// new NRx1 duty only takes effect at the next step.
fn updateSquareVolume(self: *Self, i: usize) void {
    const voice = &self.voices[i];
    voice.sample = if (voice.high) voice.volume else 0;
}

/// True when the CGB-E DIV-clocked envelope model applies (real GB bus, CGB).
inline fn cgbEnvelope(self: *const Self) bool {
    return self.external_frame and self.style() == .cgb;
}

/// Envelope clock state: `clock` = pending FOSY clock, `locked` = latched FYNO
/// lock, `should_lock` = its input, `countdown` = 64 Hz period counter. Packed
/// into per-voice fields to keep the audio snapshot layout unchanged: square uses phase
/// bits 0-2 (countdown), 3 (clock), 4 (locked), dead bit 0 (should_lock);
/// noise uses index bits 0-2, phase bits 2-4.
const EnvState = struct { countdown: u3, clock: bool, locked: bool, should_lock: bool };

fn envGet(self: *const Self, i: usize) EnvState {
    const voice = &self.voices[i];
    if (i == 3) return .{
        .countdown = @truncate(voice.phase >> 2),
        .clock = voice.index & 2 != 0,
        .locked = voice.index & 1 != 0,
        .should_lock = voice.index & 4 != 0,
    };
    return .{
        .countdown = @truncate(voice.phase & 7),
        .clock = voice.phase & 8 != 0,
        .locked = voice.phase & 16 != 0,
        .should_lock = voice.dead & 1 != 0,
    };
}

fn envSet(self: *Self, i: usize, e: EnvState) void {
    const voice = &self.voices[i];
    if (i == 3) {
        voice.phase = (voice.phase & 3) | (@as(u5, e.countdown) << 2);
        voice.index = @as(u3, @intFromBool(e.locked)) | (@as(u3, @intFromBool(e.clock)) << 1) | (@as(u3, @intFromBool(e.should_lock)) << 2);
    } else {
        voice.phase = @as(u5, e.countdown) | (@as(u5, @intFromBool(e.clock)) << 3) | (@as(u5, @intFromBool(e.locked)) << 4);
        voice.dead = (voice.dead & 2) | @as(u2, @intFromBool(e.should_lock));
    }
}

/// CGB-E NRx2 write glitch ("zombie mode"): pending clocks reload the period
/// counter; period/direction changes nudge or invert live volume; pending
/// clocks can be cancelled.
fn nrx2GlitchCgb(self: *Self, i: usize, value: u8, old_value: u8) void {
    var e = self.envGet(i);
    var volume: u8 = self.voices[i].volume;
    if (e.clock) e.countdown = @truncate(value & 7);
    var should_tick = (value & 7) != 0 and (old_value & 7) == 0 and !e.locked;
    const should_invert = ((value & 8) != 0) != ((old_value & 8) != 0);
    if ((value & 0x0f) == 8 and (old_value & 0x0f) == 8 and !e.locked) should_tick = true;
    if (should_invert) {
        if (value & 8 != 0) {
            if ((old_value & 7) == 0 and !e.locked) {
                volume ^= 0x0f;
            } else {
                volume = (0x0e -% volume) & 0x0f;
            }
            should_tick = false;
        } else {
            volume = (0x10 -% volume) & 0x0f;
        }
    }
    if (should_tick) {
        if (value & 8 != 0) volume +%= 1 else volume -%= 1;
        volume &= 0x0f;
    } else if ((value & 7) == 0 and e.clock) {
        // set_envelope_clock(lock, false, 0, 0)
        e.clock = false;
        e.locked = e.locked or e.should_lock;
    }
    self.voices[i].volume = volume;
    self.envSet(i, e);
}

/// Sets a pending envelope clock when the 64 Hz countdown reached zero; the
/// period counter reloads from NRx2 and the lock input samples the volume.
fn clockEnvelope(self: *Self, i: usize) void {
    var e = self.envGet(i);
    const env = self.regs[i * 5 + 2];
    const period: u3 = @truncate(env & 7);
    const was_clock = e.clock;
    // The reference passes the reloaded period counter as set_envelope_clock's
    // value: a zero period field clears a pending clock instead of setting one.
    e.countdown = period;
    const value = period != 0;
    if (was_clock != value) {
        if (value) {
            e.clock = true;
            const direction = env & 8 != 0;
            e.should_lock = (self.voices[i].volume == 0x0f and direction) or (self.voices[i].volume == 0 and !direction);
        } else {
            e.clock = false;
            e.locked = e.locked or e.should_lock;
        }
    }
    self.envSet(i, e);
}

/// Ticks one pending envelope clock: clears the clock, latches the lock, then
/// steps the volume unless locked or the period field is zero.
fn tickEnvelopeCgb(self: *Self, i: usize) void {
    var e = self.envGet(i);
    if (!e.clock) return;
    e.clock = false;
    e.locked = e.locked or e.should_lock;
    if (e.locked) {
        self.envSet(i, e);
        return;
    }
    const env = self.regs[i * 5 + 2];
    if (env & 7 == 0) {
        self.envSet(i, e);
        return;
    }
    const voice = &self.voices[i];
    const old_volume = voice.volume;
    if (env & 8 != 0) voice.volume +%= 1 else voice.volume -%= 1;
    if (i == 3) {
        if (self.noise_count != 0) {
            const was_positive = voice.high;
            const old_signed: i32 = if (was_positive) @as(i32, old_volume) else -@as(i32, old_volume);
            const new_signed: i32 = if (was_positive) @as(i32, voice.volume) else -@as(i32, voice.volume);
            self.noise_sum -= old_signed;
            self.noise_sum += new_signed;
        }
        voice.sample = if (voice.high) voice.volume else 0;
    } else if (voice.active) {
        self.updateSquareVolume(i);
    }
    self.envSet(i, e);
}

// Envelope dead-state bookkeeping shared by trigger and NRx2 writes: `dead` is
// 1 when pinned at 15 and 2 when pinned at 0; only a live envelope clocks on
// step 7 of the frame sequencer.
fn updateEnvelopeDead(self: *Self, env: u8, i: usize) void {
    const voice = &self.voices[i];
    const step = env & 7;
    const direction = env & 8 != 0;
    if (step == 0) {
        voice.dead = if (voice.volume != 0) 1 else 2;
    } else if (!direction and voice.volume == 0) {
        voice.dead = 2;
    } else if (direction and voice.volume == 0x0f) {
        voice.dead = 1;
    } else if (voice.dead != 0) {
        if (self.gba_style) voice.envelope = step;
        voice.dead = 0;
    }
}

/// Resets the envelope countdown on trigger; returns whether the DAC/envelope
/// combination leaves the channel playing.
fn resetEnvelope(self: *Self, env: u8, i: usize) bool {
    const voice = &self.voices[i];
    voice.volume = env >> 4;
    if (self.cgbEnvelope()) {
        if (i != 2) {
            var e = self.envGet(i);
            e.countdown = @truncate(env & 7);
            e.clock = false;
            e.locked = false;
            self.envSet(i, e);
        }
    } else {
        voice.envelope = env & 7;
        self.updateEnvelopeDead(env, i);
    }
    return env >> 4 != 0 or env & 8 != 0;
}

/// Settles a square channel up to `now`: duty steps are free running, anchored
/// at `last_update`, so frequency writes apply immediately.
fn runSquare(self: *Self, i: usize, now: u32, mask: u8) void {
    const voice = &self.voices[i];
    // CGB duty sequencers only run while the channel is active; a write to an
    // inactive channel must not advance its phase from a stale anchor. DMG/GBA
    // keep the old settle-on-write and long-idle wrap behaviour.
    if (self.style() == .cgb) {
        if (!voice.active) return;
    } else if (!((voice.active and voice.dead != 2) or
        @as(i32, @bitCast(now -% voice.last_update)) > 0x40000000 or
        mask == @as(u8, 1) << @intCast(i))) return;
    const period: i32 = 8 * (2048 - @as(i32, self.frequency(i)));
    const diff: i32 = @bitCast(now -% voice.last_update);
    if (diff < period) return;
    const steps: u32 = @intCast(@divTrunc(diff, period));
    voice.index = @truncate(@as(u32, voice.index) + steps);
    voice.last_update +%= steps * @as(u32, @intCast(period));
    if (steps != 0 and self.cgbEnvelope()) voice.dead |= 2; // did_tick for CGB square
    self.updateSquareSample(i);
}

/// Settles channel 3: each fetch advances one 4-bit sample. On GBA, wrapping
/// the 32-sample window re-requests the wave-bank swap.
fn runWave(self: *Self, now: u32, gba: ?*Gba) void {
    const voice = &self.voices[2];
    if (!voice.active) return;
    const cycles: u32 = 4 * (2048 - @as(u32, self.frequency(2)));
    const diff: i32 = @bitCast(now -% self.next_update);
    if (diff >= 0) {
        const steps: u32 = @as(u32, @intCast(diff)) / cycles + 1;
        const old_window: u32 = voice.phase;
        voice.phase = @truncate(old_window + steps);
        if (gba) |g| {
            var wraps = (old_window + steps) >> 5;
            while (wraps != 0) : (wraps -= 1) {
                if (g.control & 0x20 != 0) g.select(self, g.control ^ 0x40);
            }
        }
        self.updateWaveSample();
        voice.high = true;
        self.next_update +%= steps * cycles;
        self.readable = true;
    }
    // On DMG the CPU sees wave RAM only for two dots after a fetch.
    if (self.style() == .dmg and self.readable) {
        const late: i32 = @as(i32, @bitCast(now -% self.next_update)) + @as(i32, @intCast(cycles));
        if (late >= 4) self.readable = false;
    }
}

/// Settles the noise channel: each step shifts the LFSR; the fed-back inverted
/// bit is the digital output and the PCM34 nibble.
fn runNoise(self: *Self, now: u32) void {
    const voice = &self.voices[3];
    if (!voice.active) return;
    const poly = self.regs[18];
    if (self.style() == .cgb and self.external_frame) {
        const cycles: u32 = @as(u32, @intCast(if (poly & 7 == 0) 2 else @as(u32, poly & 7) << 2)) << @intCast(((poly >> 4) & 15) + 1) << 2;
        // last_update is the time of the next LFSR shift, so a shift at
        // exactly now still executes.
        const diff: i32 = @bitCast(now -% voice.last_update);
        if (diff < 0) return;
        const steps: u32 = @as(u32, @intCast(diff)) / cycles + 1;
        voice.last_update +%= steps * cycles;
        // Track the reference noise counter's low byte at the next shift:
        // each LFSR shift is one rising edge of the selected counter bit, i.e.
        // 2^(shift+1) counter increments. `voice.envelope` is unused by the
        // CGB noise path (its envelope state lives in phase/index), so it
        // carries this phase without touching the snapshot wire.
        const shift: u5 = @truncate(poly >> 4);
        if (shift < 7) voice.envelope +%= @truncate(steps *% (@as(u32, 1) << @intCast(shift + 1)));
        const volume: i32 = voice.volume;
        var signed_sum: i32 = 0;
        var remaining = steps;
        while (remaining != 0) : (remaining -= 1) {
            self.noiseShiftCgb(poly);
            signed_sum += if ((self.lfsr & 1) != 0) volume else -volume;
            voice.high = self.lfsr & 1 != 0;
            voice.sample = if (voice.high) voice.volume else 0;
        }
        if (!self.gba_style) {
            self.noise_sum += signed_sum;
            self.noise_count += steps;
        }
        return;
    }
    const diff: i32 = @bitCast(now -% voice.last_update);
    if (self.gba_style and poly == 0) {
        // Fastest noise clock (16 half-dots per shift) is the common GBA
        // percussion setting; shifting avoids a 32-bit division per sample.
        if (diff < 16) return;
        const steps: u32 = @as(u32, @intCast(diff)) >> 4;
        voice.last_update +%= steps << 4;
        const state = advanceNoiseGba(self.lfsr, steps, false);
        self.lfsr = state;
        voice.high = state & 0x4000 == 0;
        voice.sample = if (voice.high) voice.volume else 0;
        return;
    }
    const ratio: u32 = poly & 7;
    const divisor: u32 = if (ratio == 0) 1 else 2 * ratio;
    const cycles: u32 = (divisor << @intCast((poly >> 4) & 15)) * 16;
    if (diff < @as(i32, @intCast(cycles))) return;
    const steps: u32 = @as(u32, @intCast(diff)) / cycles;
    voice.last_update +%= steps * cycles;
    // GBA mixes the instantaneous LFSR level, so only the final state and
    // feedback bit matter. Advance eight shifts at a time through a table
    // indexed by the low byte, then finish the remainder one shift at a time.
    if (self.gba_style) {
        const short = poly & 8 != 0;
        const state = advanceNoiseGba(self.lfsr, steps, short);
        self.lfsr = state;
        // The feedback bit shifted into bit 14 on the final step.
        voice.high = state & 0x4000 == 0;
        voice.sample = if (voice.high) voice.volume else 0;
        return;
    }
    const volume: i32 = voice.volume;
    var signed_sum: i32 = 0;
    var bit: u1 = 0;
    var remaining = steps;
    while (remaining != 0) : (remaining -= 1) {
        bit = @truncate((self.lfsr ^ (self.lfsr >> 1)) & 1);
        self.lfsr = (self.lfsr >> 1) | (@as(u16, bit) << 14);
        if (poly & 8 != 0) self.lfsr = (self.lfsr & 0xffbf) | (@as(u16, bit) << 6);
        // A zero feedback bit is the high/positive level; one is negative.
        signed_sum += if (bit == 0) volume else -volume;
    }
    // The GBA mixer reads the instantaneous LFSR level (`level(3, gba)`), not
    // the GB sample-window average. Accumulating here for gba_style would grow
    // noise_sum without bound (and eventually overflow i32) with no reader.
    if (!self.gba_style) {
        self.noise_sum += signed_sum;
        self.noise_count += steps;
    }
    voice.high = bit == 0;
    voice.sample = if (voice.high) voice.volume else 0;
}

/// GBA-style square channel settle for the mixer's sampling clock: only
/// active channels (or the long-idle wrap window) step, with no CGB path.
inline fn runSquareGba(self: *Self, comptime i: usize, now: u32) void {
    const voice = &self.voices[i];
    const diff: i32 = @bitCast(now -% voice.last_update);
    if (!((voice.active and voice.dead != 2) or diff > 0x40000000)) return;
    const period: i32 = 8 * (2048 - @as(i32, self.frequency(i)));
    if (diff < period) return;
    const steps: u32 = @intCast(@divTrunc(diff, period));
    voice.index = @truncate(@as(u32, voice.index) + steps);
    voice.last_update +%= steps * @as(u32, @intCast(period));
    self.updateSquareSample(i);
}

/// GBA-style noise settle: instantaneous LFSR level, no window averaging.
inline fn runNoiseGba(self: *Self, now: u32) void {
    const voice = &self.voices[3];
    if (!voice.active) return;
    const poly = self.regs[18];
    const diff: i32 = @bitCast(now -% voice.last_update);
    if (poly == 0) {
        // Fastest noise clock (16 half-dots per shift): shifting replaces a
        // runtime division for this common percussion setting.
        if (diff < 16) return;
        const steps: u32 = @as(u32, @intCast(diff)) >> 4;
        voice.last_update +%= steps << 4;
        // One 128-half-dot DAC grid advances this voice by exactly 8 shifts.
        const state = if (steps == 8)
            (self.lfsr >> 8) | noise8_long[self.lfsr & 0x3ff]
        else if (steps == 16) blk: {
            // Two DAC grids between materializations: two table steps, no loop.
            const s1 = (self.lfsr >> 8) | noise8_long[self.lfsr & 0x3ff];
            break :blk (s1 >> 8) | noise8_long[s1 & 0x3ff];
        } else advanceNoiseGba(self.lfsr, steps, false);
        self.lfsr = state;
        voice.high = state & 0x4000 == 0;
        voice.sample = if (voice.high) voice.volume else 0;
        return;
    }
    const ratio: u32 = poly & 7;
    const divisor: u32 = if (ratio == 0) 1 else 2 * ratio;
    const cycles: u32 = (divisor << @intCast((poly >> 4) & 15)) * 16;
    if (diff < @as(i32, @intCast(cycles))) return;
    const steps: u32 = @as(u32, @intCast(diff)) / cycles;
    voice.last_update +%= steps * cycles;
    const state = advanceNoiseGba(self.lfsr, steps, poly & 8 != 0);
    self.lfsr = state;
    voice.high = state & 0x4000 == 0;
    voice.sample = if (voice.high) voice.volume else 0;
}

/// Mixes already-settled GBA voice state with external PCM and the SOUNDBIAS
/// DAC: the mixing half of settleMixGba / mixValue(..., gba).
inline fn mixGba(self: *Self, left: i32, right: i32, gba: *const Gba) [2]i16 {
    var sl: i32 = 0;
    var sr: i32 = 0;
    const routing = self.regs[21];
    if (routing & 0xff != 0) {
        inline for (&self.voices, 0..) |*voice, i| {
            if (voice.active) {
                // Square/noise voice.sample is already volume when high, 0
                // otherwise, so it doubles as the GBA amplitude.
                const amplitude: i32 = if (i == 2) self.level(2, gba) else @as(i32, voice.sample);
                if (routing & (0x10 << i) != 0) sl += amplitude;
                if (routing & (1 << i) != 0) sr += amplitude;
            }
        }
    }
    const gain = self.regs[20];
    const shift: u5 = @intCast(self.psg_shift);
    const psg_l = ((sl << 3) * (1 + @as(i32, (gain >> 4) & 7))) >> shift;
    const psg_r = ((sr << 3) * (1 + @as(i32, gain & 7))) >> shift;
    // Inline SOUNDBIAS DAC clamp/scaling for both sides with one bias read.
    const b: i32 = @intCast(gba.bias & 0x3ff);
    const dac_l = std.math.clamp(psg_l + left + b, 0, 0x3ff);
    const dac_r = std.math.clamp(psg_r + right + b, 0, 0x3ff);
    return .{
        @intCast(std.math.clamp((dac_l - b) * 48, -32768, 32767)),
        @intCast(std.math.clamp((dac_r - b) * 48, -32768, 32767)),
    };
}

/// Settles every GBA voice at the current DAC grid point and mixes the result:
/// the fused form of run(0x1F, gba) followed by mixValue(..., gba) for a
/// GBA-style PSG. Inactive voices with no wrap due are left untouched, just as
/// run() would, and the voice order is unchanged.
inline fn settleMixGba(self: *Self, left: i32, right: i32, gba: *Gba) [2]i16 {
    const now = self.now;
    self.runSquareGba(0, now);
    self.runSquareGba(1, now);
    if (self.voices[2].active) self.runWave(now, gba);
    self.runNoiseGba(now);
    return self.mixGba(left, right, gba);
}

/// Deferred grid variant of runSquareGba. An inactive voice idle past the
/// long-idle wrap window would have stepped at the first DAC grid past the
/// threshold in the baseline, which can precede the latest grid a deferred
/// materialization represents; step at that grid so the wrap timing is exact.
inline fn runSquareGbaDeferred(self: *Self, comptime i: usize, now: u32, interval: u32) void {
    const voice = &self.voices[i];
    const diff: i32 = @bitCast(now -% voice.last_update);
    var target = now;
    if (diff > 0x40000000 and !(voice.active and voice.dead != 2)) {
        const t0 = voice.last_update +% 0x40000000;
        const delta: u32 = now -% t0;
        const shift: u5 = @intCast(@ctz(interval));
        const k: u32 = (delta - 1) >> shift;
        target = now -% k * interval;
    } else if (!((voice.active and voice.dead != 2) or diff > 0x40000000)) {
        return;
    }
    const elapsed: i32 = @bitCast(target -% voice.last_update);
    const period: i32 = 8 * (2048 - @as(i32, self.frequency(i)));
    if (elapsed < period) return;
    const steps: u32 = @intCast(@divTrunc(elapsed, period));
    voice.index = @truncate(@as(u32, voice.index) + steps);
    voice.last_update +%= steps * @as(u32, @intCast(period));
    self.updateSquareSample(i);
}

/// Materializes a deferred GBA DAC grid sample, if any: settles the voices at
/// the grid timestamp (not at the current time) and mixes with the FIFO PCM
/// captured when the grid was reached. Cheap when nothing is pending.
pub inline fn flushGbaPending(self: *Self, gba: *Gba) void {
    if (!gba.pending) return;
    gba.pending = false;
    const at = gba.pending_time;
    const interval: u32 = gba.sampleInterval();
    self.runSquareGbaDeferred(0, at, interval);
    self.runSquareGbaDeferred(1, at, interval);
    if (self.voices[2].active) self.runWave(at, gba);
    self.runNoiseGba(at);
    const out = self.mixGba(gba.pending_left, gba.pending_right, gba);
    gba.dac_left = out[0];
    gba.dac_right = out[1];
}

/// Advances masked channels to absolute time `now`. Mask bits: 1/2/4/8 per
/// channel, 3 and 12 for PCM readback, 7 before frame steps, 0xF for NR50/51,
/// 0x1F for sampling.
fn run(self: *Self, mask: u8, gba: ?*Gba) void {
    if (!self.powered) return;
    if (self.cgbEnvelope()) self.sweepAdvance();
    const now = self.now;
    if (mask & 1 != 0) self.runSquare(0, now, mask);
    if (mask & 2 != 0) self.runSquare(1, now, mask);
    if (mask & 4 != 0) self.runWave(now, gba);
    if (mask & 8 != 0) self.runNoise(now);
}

fn triggerSquare(self: *Self, i: usize) void {
    const voice = &self.voices[i];
    const was_active = voice.active;
    const env = self.regs[i * 5 + 2];
    voice.active = self.resetEnvelope(env, i);
    if (i == 0) {
        if (self.cgbEnvelope()) {
            self.sweepTriggerCgb(was_active);
        } else {
            self.sweep_real = self.frequency(0);
            const pace = (self.regs[0] >> 4) & 7;
            self.sweep_step = if (pace == 0) 8 else pace;
            self.sweep_enabled = self.sweep_step != 8 or self.regs[0] & 7 != 0;
            self.sweep_occurred = false;
            if (voice.active and self.regs[0] & 7 != 0) {
                if (!self.updateSweep(true)) voice.active = false;
            }
        }
    }
    const ctrl = self.regs[i * 5 + 4];
    if (voice.length == 0) {
        voice.length = 64;
        if (ctrl & 0x40 != 0 and self.frame & 1 == 0) voice.length -= 1;
    }
    // Duty phase isn't reset by a trigger; only power-off returns it to step 0.
    // The first step after a trigger is delayed: 5 APU ticks from rest or 3 if
    // already running (CGB-E, 1 MHz phase). In half-dot units the countdown
    // starts 4*(delay-1) after the trigger; runSquare then waits one full duty
    // period before advancing the index.
    if (self.cgbEnvelope()) voice.dead &= ~@as(u2, 2); // did_tick = false
    if (self.external_frame and voice.active) {
        const delay: u32 = if (was_active) 4 - self.lfDiv() else 6 - self.lfDiv();
        voice.last_update = self.now +% 4 * (delay - 1);
        if (was_active) {
            self.updateSquareSample(i);
        } else {
            voice.sample = 0;
            voice.high = false;
        }
    } else {
        self.updateSquareSample(i);
    }
}

/// A square frequency write only affects the timer after the current duty
/// step completes: keep the pending step on its old schedule and let later
/// steps use the new period by rebasing last_update.
fn squareStepAtNow(self: *const Self, i: usize) bool {
    const voice = &self.voices[i];
    const period: i32 = 8 * (2048 - @as(i32, self.frequency(i)));
    const diff: i32 = @bitCast(self.now -% voice.last_update);
    if (diff < period) return false;
    return @rem(diff, period) == 0;
}

fn rescheduleSquare(self: *Self, i: usize, old_freq: u16, just_reloaded: bool) void {
    const voice = &self.voices[i];
    const new_freq = self.frequency(i);
    if (new_freq == old_freq) return;
    // If the last duty step happened at exactly this instant the reference
    // reloads the timer from the new length, so the next step is one full new
    // period away instead of staying on the old schedule.
    if (just_reloaded) return;
    const old_period: i32 = 8 * (2048 - @as(i32, old_freq));
    const new_period: i32 = 8 * (2048 - @as(i32, new_freq));
    const next_old: i32 = @as(i32, @bitCast(voice.last_update)) +% old_period;
    voice.last_update = @bitCast(next_old -% new_period);
}

/// 1 MHz divider phase for trigger delays: toggles each 2 MHz APU tick in
/// double speed, stays high in single speed (ticks come in pairs). Power-on
/// sets it to 1; frame_cycles carries the power-on time for the GB bus path
/// (auto-clock modes use it for the frame sequencer).
inline fn lfDiv(self: *const Self) u8 {
    if (self.style() != .cgb or !self.external_frame) return 1;
    return @intCast(1 ^ (((self.now -% (self.frame_cycles & ~@as(u32, 3))) >> 2) & 1));
}

/// DIV-divider phase parity (true when div_divider would be odd). Normally the
/// frame step is div_divider - 1; when the first DIV event was skipped after a
/// power-on with the APU bit set, the divider keeps its offset parity.
inline fn divOdd(self: *const Self) bool {
    const offset: u32 = if (self.external_frame and self.frame_skip) self.frame_cycles & 1 else 0;
    return ((@as(u32, self.frame) + 1 + offset) & 1) == 1;
}

fn triggerWave(self: *Self) void {
    const voice = &self.voices[2];
    const was_playing = voice.active;
    voice.active = self.regs[10] & 0x80 != 0;
    const ctrl = self.regs[14];
    if (voice.length == 0) {
        voice.length = 256;
        if (ctrl & 0x40 != 0 and self.frame & 1 == 0) voice.length -= 1;
    }
    // DMG quirk: retriggering on a fetch boundary copies a source byte over
    // the start of wave RAM. The source is the byte after the current sample
    // index (not the current byte); from the second block onward the affected
    // four-byte block itself is first rewritten with a bitwise-majority glitch
    // of its first, last and wave[0] bytes before being copied to the start.
    const until_fetch: i32 = @bitCast(self.next_update -% self.now);
    if (self.style() == .dmg and was_playing and voice.active and until_fetch > 0 and until_fetch <= 4) {
        const offset: u32 = ((@as(u32, voice.phase) + 1) >> 1) & 0xf;
        if (offset < 4) {
            self.wave[0] = self.wave[offset];
        } else {
            const base: usize = offset & ~@as(u32, 3);
            const a = self.wave[0];
            const b = self.wave[base];
            const c = self.wave[offset];
            self.wave[base] = (a & b) | (a & c) | (b & c);
            self.wave[0..4].* = self.wave[base..][0..4].*;
        }
    }
    voice.phase = 0;
    if (self.style() == .dmg) {
        voice.sample = 0;
    } else if (self.style() == .cgb) {
        // CGB: a retrigger keeps the previously fetched sample audible during
        // the phantom-sample delay; a fresh start holds zero until the first
        // fetch. "high" doubles as the wave-fetched/live flag for channel 3.
        if (!was_playing) {
            voice.sample = 0;
            voice.high = false;
        } else {
            voice.high = true;
        }
    }
    if (voice.active) {
        const cycles: u32 = 4 * (2048 - @as(u32, self.frequency(2)));
        self.readable = self.style() != .dmg;
        self.next_update = self.now +% cycles + (if (self.gba_style) @as(u32, 0) else 12);
    }
}

fn noiseShiftCgb(self: *Self, poly: u8) void {
    const feedback = (self.lfsr ^ (self.lfsr >> 1) ^ 1) & 1;
    self.lfsr >>= 1;
    const mask: u16 = if (poly & 8 != 0) 0x4040 else 0x4000;
    if (feedback != 0) self.lfsr |= mask else self.lfsr &= ~mask;
}

fn triggerNoise(self: *Self) void {
    const voice = &self.voices[3];
    if (self.style() == .cgb and self.external_frame) return self.triggerNoiseCgb();
    voice.active = self.resetEnvelope(self.regs[17], 3);
    self.lfsr = 0x7fff;
    const ctrl = self.regs[19];
    if (voice.length == 0) {
        voice.length = 64;
        if (ctrl & 0x40 != 0 and self.frame & 1 == 0) voice.length -= 1;
    }
    self.noise_sum = 0;
    self.noise_count = 0;
    if (voice.active) voice.last_update = self.now;
}

/// Re-phases a playing CGB noise channel after an NR43 write, following the
/// reference's counter model: the free-running counter keeps its value and
/// cadence, the selected bit changes, and the next LFSR shift is the next
/// rising edge of the newly selected counter bit. The existing anchor model
/// (last_update = next shift time) is not enough on its own because the old
/// schedule only fixes the low bits of the counter; `voice.envelope` carries
/// the counter's low byte at the next shift (maintained by runNoise/trigger).
fn noiseAdjustNr43(self: *Self, old: u8, new: u8) void {
    const voice = &self.voices[3];
    const new_shift: u5 = @truncate(new >> 4);
    if (new_shift > 7) return; // counter low byte cannot resolve higher bits
    const d_old: u32 = (if (old & 7 == 0) @as(u32, 2) else @as(u32, old & 7) << 2) * 4;
    const d_new: u32 = (if (new & 7 == 0) @as(u32, 2) else @as(u32, new & 7) << 2) * 4;
    const now = self.now;
    const ahead: u32 = voice.last_update -% now; // half-dots to next old shift
    if (ahead == 0 or ahead > 0x40000000) return;
    const k: u32 = (ahead + d_old - 1) / d_old; // counter increments until that shift
    const counter: u32 = (@as(u32, voice.envelope) -% k) & 0xff;
    const reloaded = ahead % d_old == 0; // a counter increment lands exactly at now
    var next_inc: u32 = undefined;
    if (reloaded) {
        // Reference CGB-D/E: a write on a counter reload re-seeds the countdown
        // with the alignment-dependent delay table (CGB-E: {2,1,0,3}).
        const align_phase: usize = @intCast(((now -% (self.frame_cycles & ~@as(u32, 3))) >> 2) & 3);
        const ticks = if (new & 7 == 0) @as(u32, 2) else @as(u32, new & 7) << 2;
        const table = [4]u32{ 2, 1, 0, 3 };
        const extra: u32 = if (ticks == 2) 0 else table[align_phase];
        next_inc = now +% (ticks + extra) * 4;
    } else {
        next_inc = voice.last_update -% (k - 1) * d_old;
    }
    const period_inc: u32 = @as(u32, 1) << @intCast(new_shift + 1);
    const target: u32 = @as(u32, 1) << @intCast(new_shift);
    var delta = (target + period_inc - (counter % period_inc)) % period_inc;
    if (delta == 0) delta = period_inc;
    voice.last_update = next_inc +% (delta - 1) * d_new;
    voice.envelope = @truncate((counter + delta) & 0xff);
}

/// CGB noise start alignment, following the reference's counter-based model:
/// the first LFSR shift happens after the loaded counter countdown, and later
/// shifts follow the counter bit selected by NR43's shift.
fn triggerNoiseCgb(self: *Self) void {
    const voice = &self.voices[3];
    const was_active = voice.active;
    const nr42 = self.regs[17];
    const nr43 = self.regs[18];
    const ctrl = self.regs[19];
    const divisor: u8 = nr43 & 7;
    const shift: u4 = @truncate(nr43 >> 4);
    const ticks: u32 = (self.now -% (self.frame_cycles & ~@as(u32, 3))) >> 2;
    const alignment: u3 = @truncate(ticks);
    const flags = voice.phase;
    const was_bg = flags & 1 != 0;
    const counter_active = nr42 & 0xf8 != 0;
    var countdown: i32 = if (divisor == 0) 6 else @as(i32, divisor) * 4 + 6;
    if (alignment & 1 != 0) {
        if (divisor == 0) {
            countdown += if (was_bg) -1 else 1;
        } else if (alignment & 2 != 0) {
            countdown += if (divisor == 1 and !was_active) 1 else -3;
        } else {
            countdown -= 1;
            if (divisor == 1 and was_active) countdown -= 4;
        }
    } else if (divisor != 0) {
        if (alignment & 2 != 0) {
            countdown -= 2;
        } else if (divisor > 1) {
            countdown -= 4;
        } else if (divisor == 1 and was_active and nr43 & 0xf0 == 0) {
            countdown -= 4;
        }
    }
    if (divisor > 1) {
        if (!counter_active and alignment == 0) countdown += 4;
    } else if (was_bg and !was_active and alignment == 0 and divisor != 0) {
        countdown -= 4;
    }
    // Retrigger alignment: the noise counter keeps its phase across a restart,
    // so the first clock of the restarted channel lands one 1 MHz tick later.
    if (was_active and divisor == 0) countdown += 1;
    voice.phase = @as(u5, @intFromBool(true)) | (@as(u5, @intFromBool(counter_active)) << 1);

    voice.active = self.resetEnvelope(nr42, 3);
    self.lfsr = if (divisor == 0 and was_active and alignment == 3) 0x0055 else 0;
    if (voice.length == 0) {
        voice.length = 64;
        if (ctrl & 0x40 != 0 and self.frame & 1 == 0) voice.length -= 1;
    }
    self.noise_sum = 0;
    self.noise_count = 0;
    voice.high = false;
    voice.sample = 0;
    if (voice.active) {
        const run_divisor: u32 = if (divisor == 0) 2 else @as(u32, divisor) << 2;
        const first_delay_ticks: u32 = @as(u32, @intCast(@max(countdown, 0))) + ((@as(u32, 1) << shift) - 1) * run_divisor;
        voice.last_update = self.now +% first_delay_ticks * 4;
        // Counter value at the first scheduled shift (counter starts at 0).
        voice.envelope = @truncate((@as(u32, 1) << shift) & 0xff);
    }
}

/// Runs one sweep calculation. `initial` is the trigger-time overflow check —
/// it never updates the live frequency. Returns false when the channel must be
/// disabled (frequency overflowed).
fn updateSweep(self: *Self, initial: bool) bool {
    const r10 = self.regs[0];
    const shift: u3 = @truncate(r10 & 7);
    const negate = r10 & 8 != 0;
    const pace = (r10 >> 4) & 7;
    const time: u8 = if (pace == 0) 8 else pace;
    if (initial or time != 8) {
        var freq: i32 = self.sweep_real;
        if (negate) {
            freq -= freq >> shift;
            if (!initial and freq >= 0) self.setSweepFrequency(@intCast(freq));
        } else {
            freq += freq >> shift;
            if (freq < 2048) {
                if (!initial and shift != 0) {
                    self.setSweepFrequency(@intCast(freq));
                    if (!self.updateSweep(true)) return false;
                }
            } else return false;
        }
        self.sweep_occurred = true;
    }
    self.sweep_step = time;
    return true;
}

fn setSweepFrequency(self: *Self, freq: u16) void {
    self.sweep_real = freq;
    self.regs[3] = @truncate(freq);
    self.regs[4] = (self.regs[4] & 0xf8) | @as(u8, @intCast(freq >> 8));
}

/// CGB-E sweep state (reference model) packed into existing per-voice and
/// sweep fields to keep snapshot v1 wire unchanged: countdown/calc/reload in
/// voice0.envelope; addend in voice1.envelope + voice3.envelope bits 0-2;
/// shadow in voice3.envelope bits 3-7 + sweep_real bits 0-5; completed addend
/// in sweep_real bits 6-15 + sweep_step bit 0; flags in sweep_step bits 1-5;
/// voice2.last_update: last advanced half-dot timestamp.
const SweepCgb = struct {
    countdown: u3 = 0,
    calc: u3 = 0,
    reload: u2 = 0,
    addend: u11 = 0,
    shadow: u11 = 0,
    completed: u11 = 0,
    unshifted: bool = false,
    instant: bool = false,
    hold: u3 = 0,
};

fn sweepGet(self: *const Self) SweepCgb {
    const a = self.voices[0].envelope;
    const b = self.voices[1].envelope;
    const c = self.voices[3].envelope;
    const real = self.sweep_real;
    const st = self.sweep_step;
    return .{
        .countdown = @truncate(a),
        .calc = @truncate(a >> 3),
        .reload = @truncate(a >> 6),
        .addend = @truncate(@as(u16, b) | (@as(u16, c & 7) << 8)),
        .shadow = @truncate(@as(u16, c >> 3) | ((real & 0x3f) << 5)),
        .completed = @truncate((real >> 6) | (@as(u16, st & 1) << 10)),
        .unshifted = st & 2 != 0,
        .instant = st & 4 != 0,
        .hold = @truncate(st >> 3),
    };
}

fn sweepSet(self: *Self, s: SweepCgb) void {
    self.voices[0].envelope = @as(u8, s.countdown) | (@as(u8, s.calc) << 3) | (@as(u8, s.reload) << 6);
    self.voices[1].envelope = @truncate(s.addend);
    self.voices[3].envelope = @as(u8, @truncate(s.addend >> 8)) | (@as(u8, @truncate(s.shadow & 0x1f)) << 3);
    self.sweep_real = @as(u16, s.shadow >> 5) | (@as(u16, s.completed & 0x3ff) << 6);
    self.sweep_step = @as(u8, @truncate(s.completed >> 10)) | (@as(u8, @intFromBool(s.unshifted)) << 1) |
        (@as(u8, @intFromBool(s.instant)) << 2) | (@as(u8, s.hold) << 3);
}

fn sweepCalcDone(self: *Self) void {
    var s = self.sweepGet();
    if (s.hold == 0) s.shadow = @truncate(self.frequency(0));
    if (self.regs[0] & 8 != 0) s.addend ^= 0x7ff;
    if (@as(i32, s.shadow) + @as(i32, s.addend) > 0x7ff and self.regs[0] & 8 == 0) {
        self.voices[0].active = false;
        self.voices[0].sample = 0;
        self.voices[0].high = false;
    }
    s.completed = s.addend;
    self.sweepSet(s);
}

fn sweepSetFrequencyCgb(self: *Self, freq: u16) void {
    const old = self.frequency(0);
    if (old == freq) return;
    self.regs[3] = @truncate(freq);
    self.regs[4] = (self.regs[4] & 0xf8) | @as(u8, @intCast(freq >> 8));
    self.rescheduleSquare(0, old, false);
}

/// Reference trigger-time sweep check (also reached from the sweep clock when
/// the countdown wraps to 7).
fn triggerSweepCgb(self: *Self) void {
    const r10 = self.regs[0];
    var s = self.sweepGet();
    if ((r10 & 0x70) != 0 and s.countdown == 7) {
        if (r10 & 7 != 0) {
            var len: i32 = @as(i32, s.addend) + @as(i32, s.shadow) + @as(i32, @intFromBool(r10 & 8 != 0));
            len &= 0x7ff;
            self.sweepSetFrequencyCgb(@intCast(len));
        }
        if (s.hold == 0) s.addend = @truncate(self.frequency(0) >> @intCast(r10 & 7));
        s.calc = @truncate(r10 & 7);
        s.reload = @truncate(1 + @as(u32, self.lfDiv()));
        s.unshifted = r10 & 7 == 0;
        s.countdown = @truncate(((r10 >> 4) & 7) ^ 7);
        if (s.calc == 0) s.instant = true;
    }
    self.sweepSet(s);
}

fn sweepTriggerCgb(self: *Self, was_active: bool) void {
    const r10 = self.regs[0];
    var s = SweepCgb{};
    s.instant = false;
    s.shadow = 0;
    s.completed = 0;
    if (r10 & 7 != 0) {
        s.calc = @truncate(r10 & 7);
        s.reload = 2;
        s.unshifted = false;
        if (!was_active) s.reload += 1;
        s.addend = @truncate(self.frequency(0) >> @intCast(r10 & 7));
    } else {
        s.addend = 0;
    }
    // CGB-E keeps the restart hold for two extra 2 MHz ticks (the D revision
    // drops them); during the hold, sweep calculations keep the old shadow and
    // addend instead of reloading from the freshly triggered frequency.
    s.hold = @truncate(4 - @as(u32, self.lfDiv()));
    s.countdown = @truncate(((r10 >> 4) & 7) ^ 7);
    self.sweepSet(s);
}

fn writeNR10Cgb(self: *Self, old: u8, v: u8) void {
    var s = self.sweepGet();
    if (s.calc != 0 or s.reload != 0) {
        if (s.reload == 2) {
            s.calc = @truncate(v & 7);
            if (s.calc == 0) s.reload = 0;
        }
        if ((v & 7) != 0 and (old & 7) == 0 and self.lfDiv() == 0 and s.calc > 1) {
            s.calc -= 1;
            if (s.calc == 0) {
                self.sweepSet(s);
                self.sweepCalcDone();
                s = self.sweepGet();
            }
        }
    }
    self.sweepSet(s);
    const old_negate: i32 = @intCast(old & 8);
    self.regs[0] = v;
    s = self.sweepGet();
    if (@as(i32, s.shadow) + @as(i32, s.completed) + old_negate > 0x7ff and (v & 8) == 0) {
        self.voices[0].active = false;
        self.voices[0].sample = 0;
        self.voices[0].high = false;
    }
    self.triggerSweepCgb();
}

fn sweepAdvance(self: *Self) void {
    if (!self.cgbEnvelope()) return;
    const now = self.now;
    const diff: i32 = @bitCast(now -% self.voices[2].last_update);
    if (diff < 4) return;
    const cycles: i32 = @divTrunc(diff, 4);
    self.voices[2].last_update +%= @as(u32, @intCast(cycles)) * 4;
    // Idle-timer fast path: calc/reload live in voice0.envelope bits 3-7 and
    // hold in sweep_step bits 3-5, so skip building the sweep view when all
    // timers are zero (the common case while no sweep is running).
    if ((self.voices[0].envelope >> 3) == 0 and (self.sweep_step >> 3) == 0) return;
    var s = self.sweepGet();
    if (s.reload == 0 and s.calc == 0 and s.hold == 0) return;
    // Reference model: timers run once per 2 MHz APU tick, with the sweep
    // calculation timer clocked on 1 MHz ticks (lf_div low). The restart hold
    // is in 2 MHz ticks and only expires after the tick's calculation, so a
    // lazy span over many ticks has to be stepped tick by tick to keep the
    // hold/calculation ordering of the reference.
    const lf_after = self.lfDiv();
    var j: i32 = 0;
    while (j < cycles) : (j += 1) {
        s = self.sweepGet();
        if (s.reload == 0 and s.calc == 0 and s.hold == 0) break;
        const lf_tick: u8 = lf_after ^ @as(u8, @intCast((cycles - j - 1) & 1));
        var sweep_cycles: i32 = if (lf_tick == 0) 1 else 0;
        if (s.reload > sweep_cycles) {
            s.reload = @intCast(@as(i32, s.reload) - sweep_cycles);
            // The calculation timer is gated by the reload timer: a tick spent
            // counting reload does not also advance the calculation countdown.
            sweep_cycles = 0;
            self.sweepSet(s);
        } else {
            const do_done = s.reload != 0 and s.calc == 0 and s.instant;
            sweep_cycles -= s.reload;
            s.reload = 0;
            s.instant = false;
            self.sweepSet(s);
            if (do_done) self.sweepCalcDone();
        }
        s = self.sweepGet();
        if (s.calc != 0 and ((self.regs[0] & 7) != 0 or s.unshifted)) {
            if (s.calc > sweep_cycles) {
                s.calc = @intCast(@as(i32, s.calc) - sweep_cycles);
                self.sweepSet(s);
            } else {
                s.calc = 0;
                self.sweepSet(s);
                self.sweepCalcDone();
            }
        }
        s = self.sweepGet();
        if (s.hold != 0) {
            s.hold -= 1;
            self.sweepSet(s);
        }
    }
}

/// DIV falling edge or the auto GBA clock advances the frame sequencer a step
/// (length on 0/2/4/6, sweep on 2/6, envelope on 7). Length counters clock on
/// even steps (div_divider odd in the reference).
fn clockLengths(self: *Self) void {
    inline for (0..4) |i| {
        const voice = &self.voices[i];
        if (voice.length != 0 and self.regs[i * 5 + 4] & 0x40 != 0) {
            voice.length -= 1;
            if (voice.length == 0) {
                voice.active = false;
                if (i == 3 and self.cgbEnvelope()) {
                    voice.sample = 0;
                    voice.high = false;
                }
            }
        }
    }
}

/// Channel 1 sweep clocks on steps 2 and 6 (div_divider & 3 == 3).
fn clockSweep(self: *Self) void {
    if (self.cgbEnvelope()) {
        var s = self.sweepGet();
        s.countdown +%= 1;
        self.sweepSet(s);
        self.triggerSweepCgb();
        return;
    }
    if (self.sweep_enabled and self.voices[0].active) {
        self.sweep_step -|= 1;
        if (self.sweep_step == 0) {
            if (!self.updateSweep(false)) self.voices[0].active = false;
        }
    }
}

/// DMG/GBA envelope sequencer: period steps on step 7 with immediate volume
/// changes and pinned dead states. CGB uses the DIV-clocked clock model.
fn tickEnvelopeLegacy(self: *Self) void {
    for ([_]usize{ 0, 1, 3 }) |i| {
        const voice = &self.voices[i];
        if (!voice.active or voice.dead != 0 or voice.envelope == 0) continue;
        voice.envelope -= 1;
        if (voice.envelope != 0) continue;
        const env = self.regs[i * 5 + 2];
        const direction = env & 8 != 0;
        const next_step = env & 7;
        const old_volume = voice.volume;
        // Zero volume makes `sample` zero regardless of the LFSR level, so use
        // the level itself to keep the square/noise sign across envelope ticks.
        const was_positive = voice.high;
        var volume: i32 = voice.volume;
        if (direction) volume += 1 else volume -= 1;
        if (volume >= 15) {
            voice.volume = 15;
            voice.dead = 1;
        } else if (volume <= 0) {
            voice.volume = 0;
            voice.dead = 2;
        } else {
            voice.volume = @intCast(volume);
            voice.envelope = next_step;
        }
        if (i == 3) {
            // Like the reference: when the noise envelope clocks mid-window,
            // swap one accumulated sample's level for the new envelope volume.
            if (self.noise_count != 0) {
                const old_signed: i32 = if (was_positive) @as(i32, old_volume) else -@as(i32, old_volume);
                const new_signed: i32 = if (was_positive) @as(i32, voice.volume) else -@as(i32, voice.volume);
                self.noise_sum -= old_signed;
                self.noise_sum += new_signed;
            }
            voice.sample = if (voice.high) voice.volume else 0;
        } else {
            self.updateSquareVolume(i);
        }
    }
}

fn frameEdgeGba(self: *Self, gba: ?*Gba) void {
    if (!self.powered) return;
    if (self.frame_skip) {
        self.frame_skip = false;
        return;
    }
    self.run(0x7, gba);
    const step: u3 = self.frame +% 1;
    self.frame = step;
    if (self.cgbEnvelope()) {
        // Same order as the reference DIV event: 64 Hz counter decrement, pending
        // envelope clocks, length, sweep. The decrement lands on
        // div_divider & 7 == 7 (frame step 6); the clock is set on the rising
        // DIV edge in divSecondaryEdge.
        if (step == 6) {
            for ([_]usize{ 0, 1, 3 }) |i| {
                var e = self.envGet(i);
                if (!e.clock) {
                    e.countdown -%= 1;
                    self.envSet(i, e);
                }
            }
        }
        for ([_]usize{ 0, 1, 3 }) |i| self.tickEnvelopeCgb(i);
        if (step & 1 == 0) self.clockLengths();
        if (step == 2 or step == 6) self.clockSweep();
        return;
    }
    if (step == 2 or step == 6) self.clockSweep();
    if (step & 1 == 0) self.clockLengths();
    if (step == 7) self.tickEnvelopeLegacy();
}

/// GB bus hook: clocks the frame sequencer at the current time.
///
/// After a DIV reset the reference's divider re-phases: its next 512 Hz frame
/// edge lands one 2MHz tick (8 half-dots = 4 T-cycles) earlier than the exact
/// 8192-dot multiple this bus reports. Settle and clock the step at that
/// earlier time so sweep calculations, length and envelope clocks line up with
/// the reference relative to subsequent register writes.
pub fn frameEdge(self: *Self) void {
    if (self.cgbEnvelope() and self.sweep_enabled) {
        const saved = self.now;
        self.now = saved -% 8;
        self.frameEdgeGba(null);
        self.now = saved;
        return;
    }
    self.frameEdgeGba(null);
}

/// GB DIV hook: reset with bit 4 set (bit 5 at double speed) produces the
/// falling edge that clocks the frame sequencer once.
pub fn divReset(self: *Self, old_div: u16, speed_bit: u1) void {
    // Remember that the divider was re-phased so frameEdge can apply the
    // reference's one-2MHz-tick-early frame edge. On the CGB path
    // sweep_enabled is otherwise unused (the sweep model keeps its own state),
    // so it doubles as this flag without changing the snapshot wire.
    if (self.cgbEnvelope()) self.sweep_enabled = true;
    if (old_div & (@as(u16, 0x1000) << speed_bit) != 0) self.frameEdge();
}

/// GB DIV hook: the rising edge of the APU divider bit (half a DIV-APU period
/// after the falling edge) sets pending envelope clocks for active channels
/// whose 64 Hz counter is zero.
pub fn divSecondaryEdge(self: *Self) void {
    if (!self.powered or !self.cgbEnvelope()) return;
    for ([_]usize{ 0, 1, 3 }) |i| {
        if (!self.voices[i].active) continue;
        const e = self.envGet(i);
        if (e.countdown == 0) self.clockEnvelope(i);
    }
}

/// CGB PCM12/PCM34 readback: settles the selected channels, returning their
/// 4-bit outputs; `second` selects channels 3/4.
pub fn pcm(self: *Self, second: bool) u8 {
    if (!self.powered) return 0;
    self.run(if (second) 0xC else 0x3, null);
    // Inactive channels read as zero, matching the reference PCM readback
    // (stale latched samples are masked out).
    const s0: u8 = if (self.voices[0].active) self.voices[0].sample else 0;
    const s1: u8 = if (self.voices[1].active) self.voices[1].sample else 0;
    const s2: u8 = if (self.voices[2].active) self.voices[2].sample else 0;
    const s3: u8 = if (self.voices[3].active) self.voices[3].sample else 0;
    return if (second)
        (s2 & 0x0f) | ((s3 & 0x0f) << 4)
    else
        (s0 & 0x0f) | ((s1 & 0x0f) << 4);
}

/// True when settling all four voices can't change state: every voice is
/// inactive and neither square channel is in the long-idle wrap window.
inline fn voicesIdle(self: *const Self, now: u32) bool {
    inline for (&self.voices) |*voice| {
        if (voice.active) return false;
    }
    return !squareWrapDue(self.voices[0], now) and !squareWrapDue(self.voices[1], now);
}

/// runSquare settles an inactive channel whose elapsed time is a large positive
/// signed value (0x40000000..0x80000000 half-dots).
inline fn squareWrapDue(voice: Voice, now: u32) bool {
    return @as(i32, @bitCast(now -% voice.last_update)) > 0x40000000;
}

/// Half-dots until the next host sample, or `remaining` when none falls in
/// that span (avoids a division on spans that cross only other boundaries).
inline fn halfDotsToSample(self: *const Self, remaining: u32) u32 {
    if (@as(u64, self.sample_phase) + @as(u64, remaining) * self.sample_rate < clock_units) return remaining;
    return (clock_units - self.sample_phase + self.sample_rate - 1) / self.sample_rate;
}

/// Advances audio state by `units` half-dots. In automatic mode (GBA and
/// standalone tests) the frame sequencer is clocked every 8192 dots here.
fn tickUnits(self: *Self, units: u32, left: i32, right: i32, gba: ?*Gba) void {
    // Fast path: spans that can't cross a sample or frame-sequencer boundary just
    // accumulate phase, skipping the loop's division and bookkeeping.
    const advance: u64 = @as(u64, units) * self.sample_rate;
    if (self.external_frame) {
        if (@as(u64, self.sample_phase) + advance < clock_units) {
            self.now +%= units;
            self.sample_phase += @intCast(advance);
            return;
        }
    } else if (@as(u64, self.sample_phase) + advance < clock_units and
        self.frame_cycles + units < frame_units)
    {
        self.now +%= units;
        self.sample_phase += @intCast(advance);
        self.frame_cycles += units;
        return;
    }
    var remaining = units;
    while (remaining != 0) {
        const to_sample = self.halfDotsToSample(remaining);
        var step = @min(remaining, to_sample);
        if (!self.external_frame) step = @min(step, frame_units - self.frame_cycles);
        if (step == 0) {
            self.frame_cycles = 0;
            self.frameEdgeGba(gba);
            continue;
        }
        self.now +%= step;
        self.sample_phase += step * self.sample_rate;
        remaining -= step;
        if (!self.external_frame) self.frame_cycles += step;
        if (self.sample_phase >= clock_units) {
            self.sample_phase -= clock_units;
            // All voices silent in the common idle case; skip the run(0x1F) checks.
            if (self.powered and !self.voicesIdle(self.now)) self.run(0x1F, gba);
            self.mix(left, right, gba);
        }
        if (!self.external_frame and self.frame_cycles == frame_units) {
            self.frame_cycles = 0;
            self.frameEdgeGba(gba);
        }
    }
}

inline fn level(self: *const Self, i: usize, gba: ?*const Gba) i32 {
    if (i == 2) {
        const voice = &self.voices[2];
        const volume = (self.regs[12] >> 5) & 3;
        const byte = self.wave[voice.phase >> 1];
        const nibble: i32 = if (voice.phase & 1 == 0) byte >> 4 else byte & 15;
        if (gba) |g| {
            // GBA channel 3 is unipolar: SOUND3CNT_H bit 7 forces the 75%
            // level; otherwise the GS volume code shifts the nibble 0..4.
            if (g.volume & 0x80 != 0) return (nibble * 3) >> 2;
            return switch (volume) {
                0 => 0,
                1 => nibble,
                2 => nibble >> 1,
                else => nibble >> 2,
            };
        }
        if (volume == 0) return 0;
        return (2 * nibble - 15) >> @intCast(volume - 1);
    }
    const voice = &self.voices[i];
    if (gba != null) return if (voice.high) voice.volume else 0;
    return if (voice.high) voice.volume else -@as(i32, voice.volume);
}

/// Coalesced noise amplitude for one GB output sample: average the signed LFSR
/// step levels in the window. A window with at most one step uses the current
/// channel level and leaves the accumulator for the next window; averaging
/// clears it.
fn noiseLevel(self: *Self) i32 {
    if (self.noise_count <= 1) return self.level(3, null);
    const average = @divTrunc(self.noise_sum, @as(i32, @intCast(self.noise_count)));
    self.noise_sum = 0;
    self.noise_count = 0;
    return average;
}

fn defaultDmgCharge(rate: u32) i32 {
    // Matches DMG reference decay over equal time, not equal sample counts.
    const ratio = 131072.0 / @as(f64, @floatFromInt(rate));
    return @intFromFloat(std.math.round(65536.0 * (1.0 - std.math.pow(f64, 65368.0 / 65536.0, ratio))));
}

/// Changes the output sample rate (use before running): queued frames at the
/// old rate are dropped and the resampler phase restarts.
pub fn setSampleRate(self: *Self, rate: u32) error{InvalidSampleRate}!void {
    if (rate < min_sample_rate or rate > max_sample_rate) return error.InvalidSampleRate;
    if (rate == self.sample_rate) return;
    self.sample_rate = rate;
    self.dmg_charge = defaultDmgCharge(rate);
    self.sample_phase = 0;
    self.head = 0;
    self.count = 0;
}

fn highPass(self: *Self, side: usize, input: i32) i32 {
    const output = input - (self.capacitor[side] >> 16);
    // All GB styles charge 65368/65536 per native sample — the reference's
    // single filter constant (sample-rate equivalent).
    self.capacitor[side] += output * self.dmg_charge;
    return output;
}

/// `applyBias`: add the SOUNDBIAS level, clamp to the 10-bit DAC range, remove
/// the bias, then scale by the fixed master volume 256 * 3 / 16 (= 48).
pub fn applyBias(sample: i32, bias: u16) i16 {
    const b: i32 = @intCast(bias & 0x3ff);
    const dac: i32 = std.math.clamp(sample + b, 0, 0x3ff);
    // The 10-bit DAC spans 0..1023; removing an arbitrary SOUNDBIAS can push
    // (dac - b) * 48 beyond i16 (±49,104 at the extremes). Saturate instead of
    // wrapping: a @truncate here flips a full-scale sample to the opposite sign.
    return @intCast(std.math.clamp((dac - b) * 48, -32768, 32767));
}

inline fn mixValue(self: *Self, left: i32, right: i32, gba: ?*const Gba) [2]i16 {
    var l: i32 = 0;
    var r: i32 = 0;
    const gain = self.regs[20];
    if (gba) |g| {
        // GBA PSG is unipolar: sum channel outputs → <<3 → NR50 gain →
        // >>(4 − SOUNDCNT_H volume). Direct Sound FIFO joins in the same units
        // before the SOUNDBIAS DAC.
        var sl: i32 = 0;
        var sr: i32 = 0;
        const routing = self.regs[21];
        if (routing & 0xff != 0) {
            inline for (&self.voices, 0..) |*voice, i| {
                if (voice.active) {
                    const amplitude = self.level(i, gba);
                    if (routing & (0x10 << i) != 0) sl += amplitude;
                    if (routing & (1 << i) != 0) sr += amplitude;
                }
            }
        }
        const shift: u5 = @intCast(self.psg_shift);
        const psg_l = ((sl << 3) * (1 + @as(i32, (gain >> 4) & 7))) >> shift;
        const psg_r = ((sr << 3) * (1 + @as(i32, gain & 7))) >> shift;
        l = applyBias(psg_l + left, g.bias);
        r = applyBias(psg_r + right, g.bias);
    } else {
        inline for (&self.voices, 0..) |*voice, i| {
            if (voice.active) {
                const amplitude = if (i == 3) self.noiseLevel() else self.level(i, null);
                if (self.regs[21] & (0x10 << i) != 0) l += amplitude;
                if (self.regs[21] & (1 << i) != 0) r += amplitude;
            }
        }
        l = (l * (1 + ((gain >> 4) & 7)) * 64) >> self.psg_shift;
        r = (r * (1 + (gain & 7)) * 64) >> self.psg_shift;
        // GB mixer bias follows NR50 gain; AC coupling removes DC. The filter
        // keeps running with every DAC disconnected: the −bias input still
        // drifts the capacitors, as on the reference.
        const bias: i32 = 8 * 8 * 12;
        // The mixer gain can drive the filter input below i16 (four channels at
        // -15 with NR50=0x77 give -30,720 - 6,144 = -36,864). The high-pass
        // capacitor is a 16.16 i32, so an unclamped input below -32,768 overflows
        // it after a few hundred sustained samples. Saturate the DAC-scale input
        // before the filter, as the final output does after it.
        const left_in = std.math.clamp(l - bias * (1 + ((gain >> 4) & 7)), -32768, 32767);
        const right_in = std.math.clamp(r - bias * (1 + (gain & 7)), -32768, 32767);
        l = left +| self.sgb_mix +| self.highPass(0, left_in);
        r = right +| self.sgb_mix +| self.highPass(1, right_in);
    }
    return .{
        @intCast(std.math.clamp(l, -32768, 32767)),
        @intCast(std.math.clamp(r, -32768, 32767)),
    };
}

inline fn mix(self: *Self, left: i32, right: i32, gba: ?*const Gba) void {
    const out = self.mixValue(left, right, gba);
    self.pushSample(out[0], out[1]);
}

/// Queues one stereo frame, evicting the oldest when full.
inline fn pushSample(self: *Self, l: i16, r: i16) void {
    // Callers already pass clamped i16 samples (mixValue saturates; the GBA
    // DAC registers are i16), so there is no second clamp to perform here.
    self.samples[(self.head + self.count) & (capacity - 1)] = .{ l, r };
    if (self.count == capacity) {
        self.head = (self.head + 1) & (capacity - 1);
    } else self.count += 1;
}

/// Advances by `cycles` base dots, splitting at sequencer/sample boundaries and
/// carrying fractional time. `left`/`right` are external stereo PCM added after
/// the PSG mix (zero for GB).
pub fn tick(self: *Self, cycles: u16, left: i32, right: i32) void {
    self.tickUnits(@as(u32, cycles) * 2, left, right, null);
}

/// Accumulates `units` half-dots when the span crosses no host sample, DAC
/// grid point or frame-sequencer edge; returns false when the mixer loop must
/// run. The GBA wrapper calls this directly so small ticks skip the full
/// mixer call; `tickGba` repeats it for other callers.
pub inline fn advanceGbaIfIdle(self: *Self, units: u32, gba: *Gba) bool {
    const advance = @as(u64, units) * self.sample_rate;
    const next_phase = @as(u64, self.sample_phase) + advance;
    if (!gba.dac_valid or next_phase >= clock_units or
        @as(u32, gba.dac_phase) + units >= gba.sampleInterval() or
        self.frame_cycles + units >= frame_units) return false;
    self.now +%= units;
    self.sample_phase = @intCast(next_phase);
    gba.dac_phase += @intCast(units);
    self.frame_cycles += units;
    return true;
}

/// Settles channel 3 up to the current time so a pending GBA wave-bank swap
/// is visible before a CPU register, wave-RAM or trigger access.
pub fn settleWave(self: *Self, gba: *Gba) void {
    if (self.powered) self.runWave(self.now, gba);
}

/// GBA mixer clocked on the SOUNDBIAS-dependent internal DAC grid. `cycles`
/// are PSG dots (half-dots = `cycles * 2`). Internal samples are produced every
/// `256 >> resolution` half-dots; host samples at the output rate repeat the
/// latest internal value (zero-order resampling). FIFO PCM, PSG levels and
/// bias/clamp all evaluate at each internal grid point, so transitions line up
/// with the hardware DAC rate, not the host rate.
pub fn tickGba(self: *Self, cycles: u16, left: i32, right: i32, gba: *Gba) void {
    const units: u32 = @as(u32, cycles) * 2;
    if (units == 0) return;
    // Most GBA bus ticks are small enough that no boundary falls inside them.
    if (self.advanceGbaIfIdle(units, gba)) {
        self.flushGbaPending(gba);
        return;
    }
    self.tickGbaActive(units, left, right, gba);
    self.flushGbaPending(gba);
}

/// Boundary loop for a GBA tick whose span is known to cross a host sample,
/// DAC grid point or frame-sequencer edge (see `advanceGbaIfIdle`).
pub fn tickGbaActive(self: *Self, units: u32, left: i32, right: i32, gba: *Gba) void {
    const powered = self.powered;
    if (!gba.dac_valid) {
        if (gba.pending) self.flushGbaPending(gba);
        if (powered) {
            const first = self.settleMixGba(left, right, gba);
            gba.dac_left = first[0];
            gba.dac_right = first[1];
        } else {
            gba.dac_left = 0;
            gba.dac_right = 0;
        }
        gba.dac_valid = true;
    }
    // Specialize the host-sample boundary formula for the common output rates:
    // a comptime divisor avoids a runtime 32-bit division per host sample.
    const rate = self.sample_rate;
    if (rate == 48000) {
        self.tickGbaBoundaries(units, left, right, gba, 48000);
    } else if (rate == 44100) {
        self.tickGbaBoundaries(units, left, right, gba, 44100);
    } else {
        self.tickGbaBoundaries(units, left, right, gba, null);
    }
}

/// Splits a GBA PSG span at host-sample and frame-sequencer boundaries. DAC
/// grid points are folded into a deferred sample: only the latest grid before
/// each host sample (or flush point) is materialized, at its own timestamp.
/// `fixed_rate` pins the host sample rate at compile time when it matches a
/// common output rate so the boundary ceiling becomes a multiply.
fn tickGbaBoundaries(self: *Self, units: u32, left: i32, right: i32, gba: *Gba, comptime fixed_rate: ?u32) void {
    const interval: u32 = gba.sampleInterval();
    const mask: u32 = interval - 1;
    const powered = self.powered;
    const rate: u32 = fixed_rate orelse self.sample_rate;
    // Keep the hot accumulators in registers across voice settling and mixing.
    var remaining = units;
    var now = self.now;
    var sample_phase = self.sample_phase;
    var frame_cycles = self.frame_cycles;
    var dac_phase: u32 = gba.dac_phase;
    if (dac_phase >= interval) dac_phase = 0;
    if (frame_cycles + remaining < frame_units) {
        // Common span: no frame-sequencer edge inside, so host-sample
        // boundaries alone split the loop; grids defer to the pending sample.
        while (remaining != 0) {
            const to_host: u32 = if (comptime fixed_rate != null)
                (clock_units - sample_phase + rate - 1) / rate
            else if (@as(u64, sample_phase) + @as(u64, remaining) * rate < clock_units)
                remaining
            else
                (clock_units - sample_phase + rate - 1) / rate;
            const step: u32 = @min(remaining, to_host);
            now +%= step;
            sample_phase += step * rate;
            frame_cycles += step;
            remaining -= step;
            const total: u32 = dac_phase + step;
            const rem: u32 = total & mask;
            dac_phase = rem;
            if (total >= interval) {
                if (powered) {
                    gba.pending = true;
                    gba.pending_time = now -% rem;
                    gba.pending_left = @intCast(left);
                    gba.pending_right = @intCast(right);
                } else {
                    gba.pending = false;
                    gba.dac_left = 0;
                    gba.dac_right = 0;
                }
            }
            if (sample_phase >= clock_units) {
                sample_phase -= clock_units;
                self.flushGbaPending(gba);
                self.pushSample(gba.dac_left, gba.dac_right);
            }
        }
    } else {
        while (remaining != 0) {
            const to_host: u32 = if (comptime fixed_rate != null)
                (clock_units - sample_phase + rate - 1) / rate
            else if (@as(u64, sample_phase) + @as(u64, remaining) * rate < clock_units)
                remaining
            else
                (clock_units - sample_phase + rate - 1) / rate;
            const to_frame: u32 = frame_units - frame_cycles;
            const step: u32 = @min(remaining, @min(to_host, to_frame));
            now +%= step;
            sample_phase += step * rate;
            frame_cycles += step;
            remaining -= step;
            const total: u32 = dac_phase + step;
            const rem: u32 = total & mask;
            dac_phase = rem;
            // Frame-sequencer edges take effect before samples at the same time;
            // a grid exactly at the edge settles after it.
            if (frame_cycles >= frame_units) {
                if (total >= interval and rem == 0) {
                    self.flushGbaPending(gba);
                    frame_cycles = 0;
                    self.now = now;
                    self.frame_cycles = 0;
                    self.frameEdgeGba(gba);
                    if (powered) {
                        gba.pending = true;
                        gba.pending_time = now;
                        gba.pending_left = @intCast(left);
                        gba.pending_right = @intCast(right);
                    } else {
                        gba.pending = false;
                        gba.dac_left = 0;
                        gba.dac_right = 0;
                    }
                } else {
                    if (total >= interval) {
                        if (powered) {
                            gba.pending = true;
                            gba.pending_time = now -% rem;
                            gba.pending_left = @intCast(left);
                            gba.pending_right = @intCast(right);
                        } else {
                            gba.pending = false;
                            gba.dac_left = 0;
                            gba.dac_right = 0;
                        }
                    }
                    self.flushGbaPending(gba);
                    frame_cycles = 0;
                    self.now = now;
                    self.frame_cycles = 0;
                    self.frameEdgeGba(gba);
                }
            } else if (total >= interval) {
                if (powered) {
                    gba.pending = true;
                    gba.pending_time = now -% rem;
                    gba.pending_left = @intCast(left);
                    gba.pending_right = @intCast(right);
                } else {
                    gba.pending = false;
                    gba.dac_left = 0;
                    gba.dac_right = 0;
                }
            }
            if (sample_phase >= clock_units) {
                sample_phase -= clock_units;
                self.flushGbaPending(gba);
                self.pushSample(gba.dac_left, gba.dac_right);
            }
        }
    }
    self.now = now;
    self.sample_phase = sample_phase;
    self.frame_cycles = frame_cycles;
    gba.dac_phase = @intCast(dac_phase);
}

/// Accumulates a powered-down GBA span that crosses no host sample or frame
/// edge; returns false when the silent loop must queue zero frames. The GBA
/// wrapper uses this to keep silent ticks inline; `tickSilentGba` repeats it
/// for other callers.
pub inline fn advanceSilentIfIdle(self: *Self, cycles: u16) bool {
    const units: u32 = @as(u32, cycles) * 2;
    const advance: u64 = @as(u64, units) * self.sample_rate;
    if (@as(u64, self.sample_phase) + advance >= clock_units or
        self.frame_cycles + units >= frame_units) return false;
    self.now +%= units;
    self.sample_phase += @intCast(advance);
    self.frame_cycles += units;
    return true;
}

/// Ticks a powered-down GBA PSG in silence: every mixed sample is zero, so this
/// mirrors `tickUnits`'s auto-clock bookkeeping (time, sample phase, frame
/// counter) and queues zero frames, skipping voices, mixer and SOUNDBIAS.
pub fn tickSilentGba(self: *Self, cycles: u16) void {
    if (self.advanceSilentIfIdle(cycles)) return;
    var remaining: u32 = @as(u32, cycles) * 2;
    while (remaining != 0) {
        const to_sample = self.halfDotsToSample(remaining);
        const to_frame = frame_units - self.frame_cycles;
        const step = @min(remaining, @min(to_sample, to_frame));
        self.now +%= step;
        self.sample_phase += step * self.sample_rate;
        self.frame_cycles += step;
        remaining -= step;
        if (self.sample_phase >= clock_units) {
            self.sample_phase -= clock_units;
            self.pushSample(0, 0);
        }
        if (self.frame_cycles == frame_units) self.frame_cycles = 0;
    }
}

/// Advances the PSG by exact half-dots from the GB bus, which already splits
/// ticks around DIV falling edges so the frame sequencer stays aligned. The GB
/// bus only splits at host-sample boundaries; the common host rates are
/// specialized so the boundary ceiling becomes a constant division.
pub inline fn tickUnitsGb(self: *Self, units: u16) void {
    if (!self.external_frame) {
        self.tickUnits(units, 0, 0, null);
        return;
    }
    // The GB bus clocks the sequencer itself, so only a sample boundary can
    // split the span. u64 so high sample rates can't overflow units * rate.
    const advance: u64 = @as(u64, units) * self.sample_rate;
    if (@as(u64, self.sample_phase) + advance < clock_units) {
        self.now +%= @as(u32, units);
        self.sample_phase += @intCast(advance);
        return;
    }
    const rate = self.sample_rate;
    if (rate == 48000) {
        self.tickUnitsGbBoundaries(units, 48000);
    } else if (rate == 44100) {
        self.tickUnitsGbBoundaries(units, 44100);
    } else {
        self.tickUnitsGbBoundaries(units, null);
    }
}

/// GB sample-boundary loop: splits `units` at each host-sample boundary and
/// settles/mixes one frame per boundary, keeping the accumulators local.
noinline fn tickUnitsGbBoundaries(self: *Self, units: u16, comptime fixed_rate: ?u32) void {
    const rate: u32 = fixed_rate orelse self.sample_rate;
    var remaining: u32 = units;
    var now = self.now;
    var phase = self.sample_phase;
    while (remaining != 0) {
        const to_sample: u32 = if (comptime fixed_rate != null)
            (clock_units - phase + rate - 1) / rate
        else if (@as(u64, phase) + @as(u64, remaining) * rate < clock_units)
            remaining
        else
            (clock_units - phase + rate - 1) / rate;
        const step: u32 = @min(remaining, to_sample);
        now +%= step;
        phase += step * rate;
        remaining -= step;
        if (phase >= clock_units) {
            phase -= clock_units;
            self.now = now;
            if (self.powered and !self.voicesIdle(now)) self.settleGbSample();
            const out = self.mixValue(0, 0, null);
            self.pushSample(out[0], out[1]);
        }
    }
    self.now = now;
    self.sample_phase = phase;
}

/// GB-only sample settle: the same voice order and gates as `run(0x1F, null)`
/// with the style/gba checks hoisted out of the per-sample path.
noinline fn settleGbSample(self: *Self) void {
    if (self.gba_style) {
        self.run(0x1F, null);
        return;
    }
    const now = self.now;
    if (self.cgb) {
        // CGB envelope model: external_frame is set on the GB bus.
        self.sweepAdvance();
        self.runSquareGbSample(true, 0, now);
        self.runSquareGbSample(true, 1, now);
        self.runWaveGbSample(now, true);
        self.runNoiseGbSample(now, true);
    } else {
        self.runSquareGbSample(false, 0, now);
        self.runSquareGbSample(false, 1, now);
        self.runWaveGbSample(now, false);
        self.runNoiseGbSample(now, false);
    }
}

/// Square settle for the GB sampling path (mask 0x1F never names one channel).
inline fn runSquareGbSample(self: *Self, comptime cgb: bool, i: usize, now: u32) void {
    const voice = &self.voices[i];
    if (comptime cgb) {
        if (!voice.active) return;
    } else if (!((voice.active and voice.dead != 2) or
        @as(i32, @bitCast(now -% voice.last_update)) > 0x40000000)) return;
    const period: i32 = 8 * (2048 - @as(i32, self.frequency(i)));
    const diff: i32 = @bitCast(now -% voice.last_update);
    if (diff < period) return;
    const steps: u32 = @intCast(@divTrunc(diff, period));
    voice.index = @truncate(@as(u32, voice.index) + steps);
    voice.last_update +%= steps * @as(u32, @intCast(period));
    if (comptime cgb) {
        if (steps != 0) voice.dead |= 2; // did_tick for CGB square
    }
    self.updateSquareSample(i);
}

/// Channel 3 settle for the GB sampling path (no GBA wave-bank swap).
inline fn runWaveGbSample(self: *Self, now: u32, comptime cgb: bool) void {
    const voice = &self.voices[2];
    if (!voice.active) return;
    const cycles: u32 = 4 * (2048 - @as(u32, self.frequency(2)));
    const diff: i32 = @bitCast(now -% self.next_update);
    if (diff >= 0) {
        const steps: u32 = @as(u32, @intCast(diff)) / cycles + 1;
        voice.phase = @truncate(@as(u32, voice.phase) + steps);
        self.updateWaveSample();
        voice.high = true;
        self.next_update +%= steps * cycles;
        self.readable = true;
    }
    if (!cgb and self.readable) {
        // On DMG the CPU sees wave RAM only for two dots after a fetch.
        const late: i32 = @as(i32, @bitCast(now -% self.next_update)) + @as(i32, @intCast(cycles));
        if (late >= 4) self.readable = false;
    }
}

/// Noise settle for the GB sampling path: CGB uses the free-running shift
/// counter, DMG steps the LFSR into the per-sample average.
inline fn runNoiseGbSample(self: *Self, now: u32, comptime cgb: bool) void {
    const voice = &self.voices[3];
    if (!voice.active) return;
    const poly = self.regs[18];
    if (comptime cgb) {
        const cycles: u32 = @as(u32, @intCast(if (poly & 7 == 0) 2 else @as(u32, poly & 7) << 2)) << @intCast(((poly >> 4) & 15) + 1) << 2;
        const diff: i32 = @bitCast(now -% voice.last_update);
        if (diff < 0) return;
        const steps: u32 = @as(u32, @intCast(diff)) / cycles + 1;
        voice.last_update +%= steps * cycles;
        const shift: u5 = @truncate(poly >> 4);
        if (shift < 7) voice.envelope +%= @truncate(steps *% (@as(u32, 1) << @intCast(shift + 1)));
        const volume: i32 = voice.volume;
        var signed_sum: i32 = 0;
        var remaining = steps;
        while (remaining != 0) : (remaining -= 1) {
            self.noiseShiftCgb(poly);
            signed_sum += if ((self.lfsr & 1) != 0) volume else -volume;
            voice.high = self.lfsr & 1 != 0;
            voice.sample = if (voice.high) voice.volume else 0;
        }
        self.noise_sum += signed_sum;
        self.noise_count += steps;
        return;
    }
    const diff: i32 = @bitCast(now -% voice.last_update);
    const ratio: u32 = poly & 7;
    const divisor: u32 = if (ratio == 0) 1 else 2 * ratio;
    const cycles: u32 = (divisor << @intCast((poly >> 4) & 15)) * 16;
    if (diff < @as(i32, @intCast(cycles))) return;
    const steps: u32 = @as(u32, @intCast(diff)) / cycles;
    voice.last_update +%= steps * cycles;
    const volume: i32 = voice.volume;
    var signed_sum: i32 = 0;
    var bit: u1 = 0;
    var remaining = steps;
    while (remaining != 0) : (remaining -= 1) {
        bit = @truncate((self.lfsr ^ (self.lfsr >> 1)) & 1);
        self.lfsr = (self.lfsr >> 1) | (@as(u16, bit) << 14);
        if (poly & 8 != 0) self.lfsr = (self.lfsr & 0xffbf) | (@as(u16, bit) << 6);
        signed_sum += if (bit == 0) volume else -volume;
    }
    self.noise_sum += signed_sum;
    self.noise_count += steps;
    voice.high = bit == 0;
    voice.sample = if (voice.high) voice.volume else 0;
}

/// Copies up to `out.len` queued stereo frames into caller-owned `out` and
/// returns the count copied; unconsumed frames stay queued.
pub fn drain(self: *Self, out: [][2]i16) usize {
    const n = @min(self.count, out.len);
    const first = @min(n, capacity - self.head);
    @memcpy(out[0..first], self.samples[self.head..][0..first]);
    if (first != n) @memcpy(out[first..n], self.samples[0 .. n - first]);
    self.head = (self.head + n) & (capacity - 1);
    self.count -= n;
    return n;
}

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

// Eight LFSR shifts keyed by the state's low ten bits. In long mode only bits
// 0-8 can affect the feedback within eight steps, so the higher bits simply
// shift down into the entry's low bits. Short mode overwrites bit 6 every step,
// which discards all original bits 7 and above, so its entry is self-contained.
fn noise8Table(comptime short: bool) [1024]u16 {
    @setEvalBranchQuota(1024 * 12);
    var table: [1024]u16 = undefined;
    for (0..1024) |i| {
        var state: u16 = @intCast(i);
        for (0..8) |_| {
            const bit: u16 = (state ^ (state >> 1)) & 1;
            state = (state >> 1) | (bit << 14);
            if (short) state = (state & 0xffbf) | (bit << 6);
        }
        table[i] = state;
    }
    return table;
}
const noise8_long = noise8Table(false);
const noise8_short = noise8Table(true);

/// Advances a GBA noise LFSR by `steps` shifts; the final feedback bit is the
/// most significant bit of the returned state (bit 14).
inline fn advanceNoiseGba(state0: u16, steps: u32, short: bool) u16 {
    var state = state0;
    var left = steps;
    while (left >= 8) : (left -= 8) {
        const lo: usize = state & 0x3ff;
        state = if (short)
            noise8_short[lo]
        else
            (state >> 8) | noise8_long[lo];
    }
    while (left != 0) : (left -= 1) {
        const bit: u16 = (state ^ (state >> 1)) & 1;
        state = (state >> 1) | (bit << 14);
        if (short) state = (state & 0xffbf) | (bit << 6);
    }
    return state;
}

test "GBA noise table advance matches step-by-step LFSR" {
    const steps_list = [_]u32{ 1, 2, 3, 7, 8, 9, 15, 16, 17, 33, 40 };
    for ([_]bool{ false, true }) |short| {
        for (steps_list) |steps| {
            for (0..32768) |initial| {
                var ref_state: u16 = @intCast(initial);
                var ref_bit: u1 = 0;
                for (0..steps) |_| {
                    ref_bit = @truncate((ref_state ^ (ref_state >> 1)) & 1);
                    ref_state = (ref_state >> 1) | (@as(u16, ref_bit) << 14);
                    if (short) ref_state = (ref_state & 0xffbf) | (@as(u16, ref_bit) << 6);
                }
                const fast = advanceNoiseGba(@intCast(initial), steps, short);
                try expectEqual(ref_state, fast);
                try expectEqual(ref_bit, @as(u1, @truncate(fast >> 14)));
            }
        }
    }
}

test "DMG step response decays over one millisecond at the output rate" {
    var apu: Self = .{};
    for (0..default_sample_rate / 1000) |_| _ = apu.highPass(0, 10000);
    const remaining = apu.highPass(0, 10000);
    try expect(remaining >= 7120 and remaining <= 7170);
    try expectEqual(0, apu.highPass(1, 0));
}

test "SGB PCM contribution is injected into both audio channels" {
    var plain: Self = .{};
    var sgb: Self = .{};
    sgb.sgb_mix = 2048;
    plain.tick(88, 0, 0);
    sgb.tick(88, 0, 0);
    try expect(sgb.samples[0][0] != plain.samples[0][0]);
    try expectEqual(sgb.samples[0][0], sgb.samples[0][1]);
}

test "DMG DAC bias decays through the high-pass filter" {
    var a: Self = .{};
    a.write(0xff12, 0xf0);
    a.tick(88, 0, 0);
    try expect(a.samples[0][0] < 0);
    for (0..6) |_| a.tick(30000, 0, 0);
    try expect(@abs(a.samples[a.count - 1][0]) < 8);
}

test "length enable edge precedes trigger and only clocks once" {
    for (0..4) |i| {
        var apu: Self = .{ .frame = 0 };
        const base: u16 = @intCast(0xff10 + 5 * i);
        apu.write(if (i == 2) base else base + 2, 0x80);
        apu.write(base + 1, 0xff);
        apu.write(base + 4, 0xc0);
        const reload: u16 = if (i == 2) 255 else 63;
        try expectEqual(reload, apu.voices[i].length);
        apu.write(base + 4, 0xc0);
        try expectEqual(reload, apu.voices[i].length);
        try expect(apu.voices[i].active);
        apu.write(base + 4, 0);
        apu.write(base + 1, 0xff);
        apu.write(base + 4, 0x40);
        try expect(!apu.voices[i].active);
    }
}

test "only DMG retains and accepts length while powered down" {
    for ([_]bool{ false, true }) |cgb| {
        var apu: Self = .{ .cgb = cgb };
        apu.write(0xff11, 63);
        apu.write(0xff26, 0);
        apu.write(0xff16, 62);
        apu.write(0xff26, 0x80);
        try expectEqual(@as(u16, if (cgb) 0 else 1), apu.voices[0].length);
        try expectEqual(@as(u16, if (cgb) 0 else 2), apu.voices[1].length);
    }
}

test "trigger before envelope clock skips that clock and DAC cutoff keeps filtering bias" {
    var apu: Self = .{ .frame = 7 };
    apu.write(0xff17, 0x21);
    apu.write(0xff19, 0x80);
    apu.tick(8192, 0, 0);
    try expectEqual(2, apu.voices[1].volume);
    apu.tick(32768, 0, 0);
    apu.tick(32768, 0, 0);
    try expectEqual(1, apu.voices[1].volume);
    apu.write(0xff17, 0);
    const charge = apu.capacitor;
    const next = apu.count;
    apu.tick(88, 0, 0);
    // Even with every DAC disconnected the -bias input keeps drifting the
    // coupling capacitors; output is no longer forced to zero.
    try expect(apu.samples[next][0] != 0);
    try expect(apu.capacitor[0] != charge[0]);
}

test "active wave RAM follows the fetch address and DMG access window" {
    for ([_]bool{ false, true }) |cgb| {
        var apu: Self = .{ .cgb = cgb };
        apu.write(0xff30, 0x12);
        apu.write(0xff31, 0x34);
        apu.write(0xff1a, 0x80);
        apu.write(0xff1e, 0x80);
        // The first fetch happens 6 + 2*(2048-rate) dots after the trigger.
        try expectEqual(@as(u8, if (cgb) 0x12 else 0xff), apu.read(0xff3f));
        apu.tick(4102, 0, 0);
        try expectEqual(@as(u8, 0x12), apu.read(0xff3f));
        apu.tick(4096, 0, 0);
        try expectEqual(@as(u8, 0x34), apu.read(0xff3f));
        apu.write(0xff3f, 0x56);
        apu.tick(3, 0, 0);
        apu.write(0xff3f, 0x78);
        apu.write(0xff1a, 0);
        try expectEqual(@as(u8, if (cgb) 0x78 else 0x56), apu.read(0xff31));
        try expectEqual(0, apu.read(0xff3f));
    }
}

test "DMG wave retrigger glitch uses the post-fetch byte and majority source block" {
    var apu: Self = .{ .external_frame = true };
    for (0..16) |i| apu.wave[i] = @intCast(0x10 + i);
    apu.regs[10] = 0x80;
    apu.regs[12] = 0x20;
    apu.voices[2].active = true;
    // Sample index 1 selects offset ((1 + 1) >> 1) == 1; the channel is one
    // APU tick before its next fetch, the window where NR34 retrigger corrupts.
    apu.voices[2].phase = 1;
    apu.now = 1000;
    apu.next_update = 1002;
    apu.write(0xff1e, 0x80);
    try expectEqual(@as(u8, 0x11), apu.wave[0]);

    var second: Self = .{ .external_frame = true };
    for (0..16) |i| second.wave[i] = @intCast(0x10 + i);
    second.regs[10] = 0x80;
    second.regs[12] = 0x20;
    second.voices[2].active = true;
    // Index 7 selects offset 4: the block at wave[4..8] is rewritten with the
    // bitwise-majority of wave[0], wave[4] and wave[4], then copied to wave[0..4].
    second.voices[2].phase = 7;
    second.now = 1000;
    second.next_update = 1002;
    second.write(0xff1e, 0x80);
    try expectEqual(@as(u8, 0x14), second.wave[0]);
    try expectEqual(@as(u8, 0x15), second.wave[1]);
    try expectEqual(@as(u8, 0x16), second.wave[2]);
    try expectEqual(@as(u8, 0x17), second.wave[3]);
}

test "stereo high-pass removes DC independently" {
    var apu: Self = .{};
    for (0..4096) |_| {
        _ = apu.highPass(0, 7680);
        try expectEqual(0, apu.highPass(1, 0));
    }
    try expectEqual(0, apu.highPass(0, 7680));
    try expectEqual(-7680, apu.highPass(0, 0));
}

test "power, wave RAM and length counter" {
    var apu: Self = .{};
    apu.write(0xff30, 0xf0);
    apu.write(0xff31, 0xf0);
    apu.write(0xff1a, 0x80);
    apu.write(0xff1b, 0xff);
    apu.write(0xff1c, 0x20);
    apu.write(0xff1e, 0x80);
    // DMG starts at 0 until the first fetch: the low nibble of 0xf0, then high.
    try expectEqual(0, apu.voices[2].sample);
    apu.tick(4102, 0, 0);
    _ = apu.read(0xff3f);
    try expectEqual(0, apu.voices[2].sample);
    try expectEqual(-15, apu.level(2, null));
    apu.tick(4096, 0, 0);
    _ = apu.read(0xff3f);
    try expectEqual(15, apu.voices[2].sample);
    try expectEqual(15, apu.level(2, null));
    apu.write(0xff26, 0);
    apu.write(0xff24, 0x77);
    try expectEqual(0, apu.read(0xff24));
    try expectEqual(0xf0, apu.read(0xff30));
    try expectEqual(0x70, apu.read(0xff26));

    // Length: enabling stop with a one-step counter and powering on sets
    // frame = 7, so the first frame edge (step 0) clocks the counter to zero.
    apu.write(0xff26, 0x80);
    apu.write(0xff1a, 0x80);
    apu.write(0xff1b, 0xff);
    apu.write(0xff1c, 0x20);
    apu.write(0xff1e, 0xc0);
    try expectEqual(@as(u16, 1), apu.voices[2].length);
    try expect(apu.voices[2].active);
    apu.tick(8192, 0, 0);
    try expectEqual(0, apu.read(0xff26) & 4);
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
    try expectEqual(1, apu.drain(&out));
    try expectEqual([2]i16{ 32767, -11 }, out[0]);
    apu.psg_shift = 2;
    apu.tick(88, 10, -13);
    try expectEqual(1, apu.drain(&out));
    // The first sample charges the capacitor by floor(7680 * 458 / 65536) = 53.
    try expectEqual([2]i16{ 1920 - 53 + 10, -13 }, out[0]);
    apu.tick(65536 - 176, 0, 0);
    try expectEqual(14, apu.voices[1].volume);
    apu.write(0xff10, 0x11);
    apu.write(0xff12, 0xf0);
    apu.write(0xff14, 0x84);
    try expectEqual(0xf3, apu.read(0xff26));
    apu.tick(8192 * 3, 0, 0);
    try expectEqual(1536, apu.frequency(0));
    try expectEqual(0xf2, apu.read(0xff26));
}

test "short noise feedback and DAC disable" {
    var apu: Self = .{};
    apu.write(0xff21, 0x80);
    apu.write(0xff22, 8);
    apu.write(0xff23, 0x80);
    apu.tick(8, 0, 0);
    apu.run(0x8, null);
    try expectEqual(0x3fbf, apu.lfsr);
    apu.write(0xff21, 0);
    try expectEqual(0xf0, apu.read(0xff26));
}

test "exact 48 kHz and oldest frame eviction" {
    var apu: Self = .{};
    var out: [capacity][2]i16 = undefined;
    var total: usize = 0;
    for (0..128) |_| {
        apu.tick(32768, 0, 0);
        total += apu.drain(&out);
    }
    try expectEqual(default_sample_rate, total);
    for (0..12) |_| apu.tick(32768, 1, -1);
    apu.tick(88, 2, -2);
    try expectEqual(capacity, apu.drain(&out));
    try expectEqual([2]i16{ 1, -1 }, out[capacity - 2]);
    try expectEqual([2]i16{ 2, -2 }, out[capacity - 1]);
    try expectEqual(0, apu.drain(&out));
}

test "runtime sample rate changes resampler and rejects unsupported rates" {
    var apu: Self = .{};
    try apu.setSampleRate(24000);
    var out: [capacity][2]i16 = undefined;
    var total: usize = 0;
    for (0..128) |_| {
        apu.tick(32768, 0, 0);
        total += apu.drain(&out);
    }
    try expectEqual(@as(usize, 24000), total);
    try std.testing.expectError(error.InvalidSampleRate, apu.setSampleRate(7999));
    try std.testing.expectError(error.InvalidSampleRate, apu.setSampleRate(192001));
    try apu.setSampleRate(192000);
    total = 0;
    for (0..128) |_| {
        apu.tick(32768, 0, 0);
        total += apu.drain(&out);
    }
    try expectEqual(@as(usize, 192000), total);
}

test "GB noise averages LFSR steps inside one sample window" {
    var apu: Self = .{};
    apu.write(0xff24, 0x77);
    apu.write(0xff25, 0x80); // noise routed to the left only
    apu.write(0xff21, 0xf0); // volume 15, no envelope clock
    apu.write(0xff22, 0x00); // ratio 0, shift 0: one LFSR step per 16 half-dots
    apu.write(0xff23, 0x80); // trigger at time 0
    // First 48 kHz sample lands at half-dot 175: 10 LFSR steps, all positive.
    apu.tick(88, 0, 0);
    try expectEqual(@as(u32, 1), apu.count);
    try expectEqual(@as(i16, 1536), apu.samples[0][0]);
    // Second sample at 350: 11 more steps from the state after 10 steps.
    var lfsr: u16 = 0x7fff;
    var sum: i32 = 0;
    for (0..10) |_| {
        const bit: u1 = @truncate((lfsr ^ (lfsr >> 1)) & 1);
        lfsr = (lfsr >> 1) | (@as(u16, bit) << 14);
    }
    for (0..11) |_| {
        const bit: u1 = @truncate((lfsr ^ (lfsr >> 1)) & 1);
        lfsr = (lfsr >> 1) | (@as(u16, bit) << 14);
        sum += if (bit == 0) 15 else -15;
    }
    const average = @divTrunc(sum, 11);
    try expectEqual(@as(i32, 12), average); // not the instantaneous +15
    apu.tick(88, 0, 0);
    try expectEqual(@as(u32, 2), apu.count);
    const charge: i32 = apu.dmg_charge;
    const first_input = 15 * 512 - 6144;
    const second_input = average * 512 - 6144;
    try expectEqual(@as(i16, @intCast(second_input - ((first_input * charge) >> 16))), apu.samples[1][0]);
    try expectEqual(@as(u32, 0), apu.noise_count);
    try expectEqual(@as(i32, 0), apu.noise_sum);
}

test "GB high-pass input saturates instead of overflowing the 16.16 capacitor" {
    var apu: Self = .{};
    apu.regs[20] = 0x77; // full master gain on both sides
    apu.regs[21] = 0xff; // all channels on both outputs
    apu.regs[12] = 0x20; // channel 3 100%, wave nibble zero (low)
    for (&apu.voices) |*voice| voice.active = true;
    apu.voices[0].volume = 15;
    apu.voices[1].volume = 15;
    apu.voices[2].volume = 1; // 100%
    apu.voices[3].volume = 15;
    apu.wave[0] = 0;
    // All four channels at their negative extreme, sustained: this used to
    // overflow `capacitor[0]` and panic in Debug/ReleaseSafe within ~400 samples.
    for (0..1000) |i| {
        const out = apu.mixValue(0, 0, null);
        try expect(out[0] >= -32768 and out[0] <= 32767);
        try expect(out[1] >= -32768 and out[1] <= 32767);
        if (i == 0) try expectEqual(@as(i16, -32768), out[0]);
    }
    try expect(apu.capacitor[0] > std.math.minInt(i32));
    try expect(apu.capacitor[1] > std.math.minInt(i32));
}

test "GBA noise does not accumulate the unused GB averaging state" {
    var apu: Self = .{ .gba_style = true };
    apu.write(0xff21, 0xf0); // volume 15, no envelope clock
    apu.write(0xff22, 0x00); // fastest rate
    apu.write(0xff23, 0x80); // trigger at time 0
    apu.now = 160;
    apu.run(0x8, null); // would add ~10 LFSR steps on the GB path
    try expectEqual(@as(u32, 0), apu.noise_count);
    try expectEqual(@as(i32, 0), apu.noise_sum);
    // Repeating across a long span must keep both accumulators at zero.
    apu.now = 1_000_000;
    apu.run(0x8, null);
    try expectEqual(@as(u32, 0), apu.noise_count);
    try expectEqual(@as(i32, 0), apu.noise_sum);
}

test "noise envelope clock adjusts the accumulated sample sum" {
    var apu: Self = .{ .frame = 6 };
    apu.write(0xff21, 0x21); // volume 2, decreasing envelope, period 1
    apu.write(0xff22, 0x00);
    apu.write(0xff23, 0x80); // trigger at time 0 with one envelope step pending
    apu.now = 160;
    apu.run(0x8, null); // 10 steps, all positive at volume 2
    try expectEqual(@as(u32, 10), apu.noise_count);
    try expectEqual(@as(i32, 20), apu.noise_sum);
    apu.frameEdge(); // step 7: volume 2 -> 1 replaces one +2 sample with +1
    try expectEqual(@as(u8, 1), apu.voices[3].volume);
    try expectEqual(@as(u32, 10), apu.noise_count);
    try expectEqual(@as(i32, 19), apu.noise_sum);
}

test "noise envelope rising from zero preserves the LFSR level and sign" {
    var apu: Self = .{ .frame = 6 };
    apu.regs[17] = 0x09; // volume 0, increasing envelope, period 1
    apu.regs[18] = 0x00;
    apu.regs[19] = 0x80;
    apu.voices[3].active = true;
    apu.voices[3].dead = 0;
    apu.voices[3].envelope = 1;
    apu.voices[3].volume = 0;
    apu.voices[3].high = true;
    apu.voices[3].sample = 0;
    apu.noise_sum = 0;
    apu.noise_count = 10;
    apu.frameEdge();
    try expectEqual(@as(u8, 1), apu.voices[3].volume);
    try expect(apu.voices[3].high);
    try expectEqual(@as(u8, 1), apu.voices[3].sample);
    try expectEqual(@as(i32, 1), apu.noise_sum);
    try expectEqual(@as(u32, 10), apu.noise_count);
}

test "CGB high-pass uses the same sample-rate charge as DMG" {
    var dmg: Self = .{};
    var cgb: Self = .{ .cgb = true };
    try expectEqual(dmg.dmg_charge, cgb.dmg_charge);
    for (0..48) |_| {
        const d = dmg.highPass(0, 10000);
        const c = cgb.highPass(0, 10000);
        try expectEqual(d, c);
    }
    try expectEqual(dmg.capacitor[0], cgb.capacitor[0]);
    const remaining = cgb.highPass(0, 10000);
    try expect(remaining >= 7120 and remaining <= 7170);
}

test "CGB-E sweep calculation waits for the reload timer and NR52 reflects overflow" {
    var apu: Self = .{ .cgb = true, .external_frame = true };
    apu.write(0xff26, 0x80); // power on at now=0, lf phase 1
    apu.write(0xff10, 0x01); // period 0, shift 1
    apu.write(0xff11, 0x80);
    apu.write(0xff13, 0xff);
    apu.write(0xff12, 0x08); // DAC on, volume 0
    apu.write(0xff14, 0x87); // trigger frequency 0x7ff
    try expect(apu.voices[0].active);
    // Two 2 MHz ticks: the reload timer (3) is still running, so the
    // calculation timer must not have advanced yet. In particular channel 1
    // must not have been disabled by an early overflow check.
    apu.now += 8;
    try expectEqual(@as(u8, 0xf1), apu.read(0xff26));
    try expect(apu.voices[0].active);
    // Reload (3) and calculation (1) 1 MHz ticks later the shadow frequency
    // 0x7ff plus addend 0x3ff overflows 0x7ff and disables channel 1.
    apu.now += 24;
    try expectEqual(@as(u8, 0xf0), apu.read(0xff26));
    try expect(!apu.voices[0].active);
    try expectEqual(@as(u16, 0x7ff), apu.sweepGet().shadow);
}

test "CGB noise NR43 write re-phases the next shift to the new counter bit" {
    var apu: Self = .{ .cgb = true, .external_frame = true };
    apu.write(0xff26, 0x80); // power on at now=0
    apu.write(0xff21, 0xf0); // NR42: DAC on, volume 15
    apu.write(0xff22, 0x18); // NR43: ratio 0, shift 1 (shift every 32 half-dots)
    apu.write(0xff23, 0x80); // trigger at now=0; first shift due at half-dot 32
    // At half-dot 936 the free-running noise counter is at 0x73 and an increment
    // lands exactly on the write. Switching to shift 3 must not keep the old
    // 32-half-dot shift schedule: the next rising edge of counter bit 3 is at
    // half-dot 976, so the LFSR stays high through half-dot 1096 and steps low
    // on the bit-3 rise at 1104.
    apu.now = 936;
    apu.write(0xff22, 0x38);
    try expect(apu.voices[3].active);
    apu.now = 936 + 152;
    try expectEqual(@as(u8, 0xf0), apu.pcm(true));
    apu.now += 8;
    try expectEqual(@as(u8, 0xf0), apu.pcm(true));
    apu.now += 8;
    try expectEqual(@as(u8, 0x00), apu.pcm(true));
}
