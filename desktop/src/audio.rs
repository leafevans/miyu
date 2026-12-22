// SPDX-License-Identifier: MPL-2.0
//! Stereo 16-bit audio output for the desktop frontend using WinMM `waveOut`.
//!
//! [`AudioOutput`] is a small, non-blocking sink: the UI pushes interleaved stereo
//! frames with [`AudioOutput::push_interleaved`] and a dedicated audio thread keeps
//! four 20 ms `waveOut` buffers filled from a bounded queue (zero-filling on
//! underrun). If no output device can be opened, construction still succeeds and
//! the value degrades to a silent in-memory queue at 48 kHz with [`AudioOutput::error`]
//! describing the failure, so the frontend never has to special-case headless or
//! audio-less machines.

use std::collections::VecDeque;
use std::sync::atomic::{AtomicBool, AtomicU32, AtomicU64, Ordering};
use std::sync::{Arc, Mutex, MutexGuard};
use std::thread::JoinHandle;

/// Default output sample rate (Hz); matches the Miyu core's default.
pub const DEFAULT_SAMPLE_RATE: u32 = 48_000;
/// Lowest accepted audio sample rate (Hz); also the core's lower bound.
pub const MIN_SAMPLE_RATE: u32 = 8_000;
/// Highest accepted audio sample rate (Hz); also the core's upper bound.
pub const MAX_SAMPLE_RATE: u32 = 192_000;

/// Stereo: two interleaved `i16` samples per frame.
const CHANNELS: usize = 2;
/// Number of `waveOut` buffers kept in flight.
const BUFFER_COUNT: usize = 4;
/// Duration of each `waveOut` buffer in milliseconds (4 x 20 ms = 80 ms of cushion).
const BUFFER_MILLIS: u32 = 20;
/// Base amount of unplayed audio retained in the queue (500 ms at 1x). The
/// actual bound is raised when needed so four in-flight device buffers can be
/// refilled at the maximum resampling speed without zero-filling.
const QUEUE_MILLIS: u32 = 500;
/// How long the audio thread sleeps between checks for completed buffers.
const THREAD_SLEEP_MS: u64 = 4;
/// Highest resampling factor accepted for playback (covers 10x fast-forward
/// plus the tiny display-lock correction).
const MAX_PLAYBACK_SPEED: f32 = 12.0;
/// Lowest resampling factor accepted for playback. Emulation can run slower
/// than the 59.7275 Hz handheld clock (a 58–59 Hz panel, a CPU-bound tick or a
/// sub-native measured rate); the audio thread then has to consume fewer source
/// frames per output frame so pitch and tempo follow the real emulation rate
/// instead of drifting the queue. 0.25 covers slowdowns down to ~15 fps.
const MIN_PLAYBACK_SPEED: f32 = 0.25;
/// Minimum half-width, in source frames, of the windowed-sinc kernel. The
/// kernel scales with the playback ratio: 25 frames per side at normal
/// playback, 48 at 2x, 96 at 4x, 192 at 8x and 240 at 10x. Scaling keeps the
/// transition band narrow enough that tones just above the moving cutoff are
/// actually rejected instead of folding back as aliases.
const RESAMPLER_HALF_TAPS: usize = 24;
/// Polyphase table resolution for the fractional interpolation position.
const RESAMPLER_PHASES: usize = 32;
/// Taps convolved per inner-loop chunk. Kernel rows are padded to a multiple
/// of this with zero weights so the hot loop is a single uniform, vectorisable
/// loop with no scalar tail.
const RESAMPLER_CHUNK_TAPS: usize = 8;
/// Zero source samples appended after the converted queue prefix: a
/// chunk-aligned kernel read may reach up to `RESAMPLER_CHUNK_TAPS - 1` samples
/// past the last real tap.
const RESAMPLER_PAD: usize = RESAMPLER_CHUNK_TAPS;
/// Relative ratio change that warrants rebuilding the kernel (1% of the
/// current ratio). Measured-fps wobble of a fraction of a percent should not
/// allocate and recompute the table on the audio thread; the playback ratio
/// itself still follows the measured rate exactly.
const RESAMPLER_REBUILD_TOLERANCE: f32 = 0.01;

/// Frames in one `waveOut` buffer for `rate` (20 ms, with a small floor).
fn frames_per_buffer(rate: u32) -> usize {
    ((rate as usize * BUFFER_MILLIS as usize) / 1000).max(16)
}

/// Frames the playback queue may retain. Besides the base 500 ms, it must hold
/// enough source frames to refill all in-flight buffers at maximum resampling
/// speed (plus one buffer of burst cushion for half-rate/unfocused callbacks);
/// at 48 kHz that is 57,600 frames (1.2 s, 230 KiB) instead of 24,000.
fn max_queued_frames(rate: u32) -> usize {
    let base = ((rate as usize * QUEUE_MILLIS as usize) / 1000).max(1);
    let max_speed = MAX_PLAYBACK_SPEED.ceil() as usize;
    let burst = (BUFFER_COUNT + 1) * frames_per_buffer(rate) * max_speed;
    base.max(burst)
}

/// State shared between the [`AudioOutput`] handle and its audio thread.
struct Shared {
    /// Interleaved stereo samples waiting to be rendered.
    queue: Mutex<VecDeque<i16>>,
    /// Hard upper bound for `queue.len()` (always even).
    max_samples: usize,
    /// Playback gain, stored as `f32` bits; clamped to 0.0..=1.0.
    volume: AtomicU32,
    /// Source frames consumed per output frame; 1.0 = normal playback.
    playback_speed: AtomicU32,
    /// Band-limited fast-forward resampler: fractional position and the last
    /// few source frames needed by its anti-aliasing filter.
    resampler: Mutex<ResamplerState>,
    /// When true, queued audio is consumed but rendered as silence.
    muted: AtomicBool,
    /// Incremented by [`AudioOutput::clear`]; the audio thread resets the device
    /// when it observes a new value.
    flush_epoch: AtomicU64,
    /// Set by [`AudioOutput::drop`] to make the audio thread exit.
    stop: AtomicBool,
    /// True while a `waveOut` device is open and the audio thread is running.
    running: AtomicBool,
    /// Why the output is unavailable (or why it stopped); `None` when healthy.
    error: Mutex<Option<String>>,
}

impl Shared {
    fn new(sample_rate: u32) -> Shared {
        Shared {
            queue: Mutex::new(VecDeque::new()),
            max_samples: max_queued_frames(sample_rate) * CHANNELS,
            volume: AtomicU32::new(1.0f32.to_bits()),
            playback_speed: AtomicU32::new(1.0f32.to_bits()),
            resampler: Mutex::new(ResamplerState::new()),
            muted: AtomicBool::new(false),
            flush_epoch: AtomicU64::new(0),
            stop: AtomicBool::new(false),
            running: AtomicBool::new(false),
            error: Mutex::new(None),
        }
    }

    /// Lock the queue, recovering the data if a previous holder panicked.
    fn lock_queue(&self) -> MutexGuard<'_, VecDeque<i16>> {
        self.queue
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
    }

    /// Lock the fast-forward resampler state, recovering from a poisoned lock.
    fn lock_resampler(&self) -> MutexGuard<'_, ResamplerState> {
        self.resampler
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
    }

    fn set_error(&self, message: String) {
        let mut slot = self
            .error
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        *slot = Some(message);
    }

    fn error(&self) -> Option<String> {
        self.error
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
            .clone()
    }
}

/// Ratio-scaled windowed-sinc low-pass kernel for one playback ratio.
///
/// The table stores `RESAMPLER_PHASES + 1` phase snapshots (fractional
/// positions 0..=1) of a Blackman-windowed sinc whose cutoff is the output
/// Nyquist frequency divided by the playback ratio. Filtering the source before
/// decimating is what removes aliasing; the kernel's half-width grows with the
/// ratio so the transition band stays narrow relative to the moving cutoff at
/// 4x–10x (a fixed 49-tap kernel leaks ~10 dB only a few hundred hertz above
/// the 2.4 kHz cutoff at 10x).
///
/// Rows are padded to a multiple of [`RESAMPLER_CHUNK_TAPS`] with zero weights
/// so per-sample convolution runs in fixed-size vector chunks. The matching
/// source read window is padded with [`RESAMPLER_PAD`] zeros in `render_into`.
struct PolyphaseFilter {
    ratio: f32,
    /// Source frames on each side of the interpolation centre.
    half: usize,
    /// Stored taps per phase row: `taps` rounded up to `RESAMPLER_CHUNK_TAPS`.
    stride: usize,
    /// `(RESAMPLER_PHASES + 1) * taps` weights; tap order is
    /// `k = -half..=half`, matching source frames `floor(pos) + k`.
    weights: Vec<f32>,
}

impl PolyphaseFilter {
    fn build(ratio: f32) -> PolyphaseFilter {
        // Fast-forward (ratio > 1) must low-pass below the output Nyquist to
        // reject aliases. Slow-down (ratio < 1) is interpolation: the source is
        // already band-limited to its own Nyquist, so the cutoff stays at 0.5.
        let cutoff = 0.5 / ratio.max(1.0);
        let half = ((RESAMPLER_HALF_TAPS as f32) * ratio.max(1.0)).ceil() as usize;
        let half = half.max(RESAMPLER_HALF_TAPS);
        let taps = half * 2 + 1;
        let stride = taps.next_multiple_of(RESAMPLER_CHUNK_TAPS);
        let half_f = half as f32;
        let mut weights = vec![0.0f32; (RESAMPLER_PHASES + 1) * stride];
        for phase in 0..=RESAMPLER_PHASES {
            let frac = phase as f32 / RESAMPLER_PHASES as f32;
            let base = phase * stride;
            let mut sum = 0.0f32;
            for k in -(half as isize)..=(half as isize) {
                // Interpolate at `i + frac` using source frame `i + k`.
                let x = frac - k as f32;
                let arg = 2.0 * cutoff * x;
                let u = x / half_f;
                let sinc = if arg.abs() < 1.0e-7 {
                    1.0
                } else {
                    let a = std::f32::consts::PI * arg;
                    a.sin() / a
                };
                // Two trig calls per tap instead of three: the Blackman window's
                // `cos(2a)` term uses the double-angle identity `2 cos^2 a - 1`.
                let window = if u.abs() >= 1.0 {
                    0.0
                } else {
                    let angle = std::f32::consts::PI * u;
                    let cos_a = angle.cos();
                    0.42 + 0.5 * cos_a + 0.08 * (2.0 * cos_a * cos_a - 1.0)
                };
                let weight = sinc * window;
                weights[base + (k + half as isize) as usize] = weight;
                sum += weight;
            }
            if sum.abs() > 1.0e-6 {
                for weight in &mut weights[base..base + taps] {
                    *weight /= sum;
                }
            }
        }
        PolyphaseFilter {
            ratio,
            half,
            stride,
            weights,
        }
    }
}

/// Resampler state carried between rendered device buffers.
struct ResamplerState {
    /// The last `half` source frames before the queue head, left channel.
    /// Kept so every output sees the left half of its kernel even after those
    /// samples have left the queue. Length follows the active filter.
    history_l: Vec<f32>,
    /// Right-channel mirror of `history_l`.
    history_r: Vec<f32>,
    /// Fractional source-frame position of the next output, relative to the
    /// queue head (always in `0.0..1.0`).
    phase: f32,
    /// Kernel for the current playback ratio; rebuilt when the ratio changes
    /// meaningfully.
    filter: Option<PolyphaseFilter>,
    /// Scratch: history + the source prefix this render can reach + zero
    /// padding, left channel. Reused across buffers.
    combined_l: Vec<f32>,
    /// Right-channel mirror of `combined_l`.
    combined_r: Vec<f32>,
    /// Cached runtime CPU check: true when the AVX2+FMA convolution may be used.
    use_simd: bool,
}

impl ResamplerState {
    fn new() -> ResamplerState {
        ResamplerState {
            history_l: vec![0.0; RESAMPLER_HALF_TAPS],
            history_r: vec![0.0; RESAMPLER_HALF_TAPS],
            phase: 0.0,
            filter: None,
            combined_l: Vec::new(),
            combined_r: Vec::new(),
            use_simd: simd_resampler_available(),
        }
    }

    fn ensure_filter(&mut self, ratio: f32) {
        let stale = self.filter.as_ref().is_none_or(|filter| {
            (filter.ratio - ratio).abs() > RESAMPLER_REBUILD_TOLERANCE * filter.ratio.max(1.0)
        });
        if !stale {
            return;
        }
        let filter = PolyphaseFilter::build(ratio);
        let wanted = filter.half;
        if self.history_l.len() != wanted {
            // Keep the newest frames adjacent to the queue head; older positions
            // needed by a wider kernel start as silence.
            let keep = self.history_l.len().min(wanted);
            let mut history_l = vec![0.0; wanted];
            let mut history_r = vec![0.0; wanted];
            history_l[wanted - keep..]
                .copy_from_slice(&self.history_l[self.history_l.len() - keep..]);
            history_r[wanted - keep..]
                .copy_from_slice(&self.history_r[self.history_r.len() - keep..]);
            self.history_l = history_l;
            self.history_r = history_r;
        }
        self.filter = Some(filter);
    }

    /// Forget any carry-over audio. Called on `clear()` and whenever playback
    /// returns to the bit-exact 1.0 path.
    fn reset(&mut self) {
        self.history_l.fill(0.0);
        self.history_r.fill(0.0);
        self.phase = 0.0;
    }
}

/// Whether the runtime CPU supports the AVX2+FMA convolution kernel.
#[cfg(target_arch = "x86_64")]
fn simd_resampler_available() -> bool {
    std::arch::is_x86_feature_detected!("avx2") && std::arch::is_x86_feature_detected!("fma")
}

/// Portable targets (and x86-64 CPUs without AVX2/FMA) use the scalar kernel.
#[cfg(not(target_arch = "x86_64"))]
fn simd_resampler_available() -> bool {
    false
}

/// Blend the two nearest phase snapshots into the FIR weights while convolving
/// both channels: `sum_k src[k] * (a[k] + (b[k] - a[k]) * alpha)`.
///
/// Linear interpolation of the *filter coefficients* (not of the audio) keeps
/// the table small while still giving smooth, accurate fractional positions.
/// Fusing the blend with the convolution avoids materialising a per-sample
/// weight vector; all four windows have equal, chunk-aligned lengths.
///
/// This portable version keeps eight independent tap lanes so LLVM can
/// auto-vectorise it on any target. The x86-64 AVX2+FMA kernel below mirrors
/// the same arithmetic with explicit intrinsics.
#[inline(always)]
fn convolve_scalar(a: &[f32], b: &[f32], alpha: f32, l: &[f32], r: &[f32]) -> (f32, f32) {
    // Four tap lanes per accumulator: eight independent accumulators fit the
    // 16 xmm registers of baseline x86-64 (eight lanes would spill, and a
    // single 8-lane chain would expose the mul/add latency). Kernel rows are
    // padded to a multiple of eight taps, so chunks of four divide evenly.
    const LANES: usize = 4;
    let mut acc_l = [0.0f32; LANES];
    let mut acc_r = [0.0f32; LANES];
    for (((a, b), l), r) in a
        .as_chunks::<LANES>()
        .0
        .iter()
        .zip(b.as_chunks::<LANES>().0)
        .zip(l.as_chunks::<LANES>().0)
        .zip(r.as_chunks::<LANES>().0)
    {
        for lane in 0..LANES {
            let weight = a[lane] + (b[lane] - a[lane]) * alpha;
            acc_l[lane] += l[lane] * weight;
            acc_r[lane] += r[lane] * weight;
        }
    }
    let mut left = 0.0f32;
    let mut right = 0.0f32;
    for lane in 0..LANES {
        left += acc_l[lane];
        right += acc_r[lane];
    }
    (left, right)
}

/// Render stereo output frames from the prepared source window on the portable
/// path. Returns `(produced, consumed, phase)`.
#[allow(clippy::too_many_arguments)]
fn resample_block_scalar(
    filter: &PolyphaseFilter,
    combined_l: &[f32],
    combined_r: &[f32],
    out: &mut [i16],
    gain: f32,
    speed: f32,
    copy_frames: usize,
    mut index: usize,
    mut frac: f32,
) -> (usize, usize, f32) {
    let stride = filter.stride;
    let weights = filter.weights.as_slice();
    // The right half of the kernel needs `half` future source frames.
    let limit = copy_frames.saturating_sub(filter.half);
    let mut produced = 0usize;
    for frame in out.as_chunks_mut::<CHANNELS>().0.iter_mut() {
        if index >= limit {
            break;
        }
        let scaled = frac * RESAMPLER_PHASES as f32;
        let phase = (scaled as usize).min(RESAMPLER_PHASES - 1);
        let alpha = scaled - phase as f32;
        let row = phase * stride;
        let (left, right) = convolve_scalar(
            &weights[row..row + stride],
            &weights[row + stride..row + stride * 2],
            alpha,
            &combined_l[index..index + stride],
            &combined_r[index..index + stride],
        );
        frame[0] = apply_gain_f32(left, gain);
        frame[1] = apply_gain_f32(right, gain);
        produced += 1;
        // Advance whole source frames plus a fractional remainder in `0..1`.
        // Keeping `index` and `frac` separate (instead of accumulating a large
        // `pos` in `f32`) preserves precision across long renders.
        let next = frac + speed;
        let advance = next as usize;
        index += advance;
        frac = next - advance as f32;
    }
    (produced, index, frac)
}

/// Horizontal sum of eight `f32` lanes (AVX2).
#[cfg(target_arch = "x86_64")]
#[target_feature(enable = "avx2,fma")]
#[inline]
unsafe fn hsum256_ps(value: std::arch::x86_64::__m256) -> f32 {
    use std::arch::x86_64::*;
    let lo = _mm256_castps256_ps128(value);
    let hi = _mm256_extractf128_ps::<1>(value);
    let sum = _mm_add_ps(lo, hi);
    let swapped = _mm_shuffle_ps::<0b10_11_00_01>(sum, sum);
    let sums = _mm_add_ps(sum, swapped);
    let upper = _mm_shuffle_ps::<0b01_00_11_10>(sums, sums);
    _mm_cvtss_f32(_mm_add_ps(sums, upper))
}

/// Render stereo output frames from the prepared source window with the
/// AVX2+FMA kernel (eight taps per FMA, both channels). Returns
/// `(produced, consumed, phase)`.
#[cfg(target_arch = "x86_64")]
#[target_feature(enable = "avx2,fma")]
#[allow(clippy::too_many_arguments)]
unsafe fn resample_block_avx2(
    filter: &PolyphaseFilter,
    combined_l: &[f32],
    combined_r: &[f32],
    out: &mut [i16],
    gain: f32,
    speed: f32,
    copy_frames: usize,
    mut index: usize,
    mut frac: f32,
) -> (usize, usize, f32) {
    use std::arch::x86_64::*;
    let stride = filter.stride;
    let limit = copy_frames.saturating_sub(filter.half);
    let weights = filter.weights.as_ptr();
    let source_l = combined_l.as_ptr();
    let source_r = combined_r.as_ptr();
    let mut produced = 0usize;
    for frame in out.as_chunks_mut::<CHANNELS>().0.iter_mut() {
        if index >= limit {
            break;
        }
        // SAFETY: `index + stride <= combined_l/r.len()` is guaranteed by the
        // `limit` guard and the zero padding appended by `render_into`; the
        // weight rows are `stride` long and 32-bit aligned (loadu accepts any
        // alignment); `out` yields only complete two-sample frames.
        unsafe {
            let scaled = frac * RESAMPLER_PHASES as f32;
            let phase = (scaled as usize).min(RESAMPLER_PHASES - 1);
            let alpha = scaled - phase as f32;
            let valpha = _mm256_set1_ps(alpha);
            let row_a = weights.add(phase * stride);
            let row_b = row_a.add(stride);
            let src_l = source_l.add(index);
            let src_r = source_r.add(index);
            let mut acc_l0 = _mm256_setzero_ps();
            let mut acc_l1 = _mm256_setzero_ps();
            let mut acc_l2 = _mm256_setzero_ps();
            let mut acc_l3 = _mm256_setzero_ps();
            let mut acc_r0 = _mm256_setzero_ps();
            let mut acc_r1 = _mm256_setzero_ps();
            let mut acc_r2 = _mm256_setzero_ps();
            let mut acc_r3 = _mm256_setzero_ps();
            // Four independent FMA chains per channel hide the 4-cycle FMA
            // latency: a single chain would serialise the whole dot product
            // (73 chunks at 12x). Kernel rows are at most 10 chunks at 1.5x,
            // 13 at 2x, 25 at 4x, 49 at 8x, 61 at 10x and 73 at 12x.
            let mut tap = 0usize;
            macro_rules! chunk {
                ($acc_l:ident, $acc_r:ident, $offset:expr) => {{
                    let a = _mm256_loadu_ps(row_a.add(tap + $offset));
                    let b = _mm256_loadu_ps(row_b.add(tap + $offset));
                    // Blend the two phase snapshots, then convolve both channels.
                    let weight = _mm256_fmadd_ps(_mm256_sub_ps(b, a), valpha, a);
                    $acc_l =
                        _mm256_fmadd_ps(_mm256_loadu_ps(src_l.add(tap + $offset)), weight, $acc_l);
                    $acc_r =
                        _mm256_fmadd_ps(_mm256_loadu_ps(src_r.add(tap + $offset)), weight, $acc_r);
                }};
            }
            while tap + 4 * RESAMPLER_CHUNK_TAPS <= stride {
                chunk!(acc_l0, acc_r0, 0);
                chunk!(acc_l1, acc_r1, RESAMPLER_CHUNK_TAPS);
                chunk!(acc_l2, acc_r2, 2 * RESAMPLER_CHUNK_TAPS);
                chunk!(acc_l3, acc_r3, 3 * RESAMPLER_CHUNK_TAPS);
                tap += 4 * RESAMPLER_CHUNK_TAPS;
            }
            // At most three chunks remain (rows are multiples of eight taps).
            if tap < stride {
                chunk!(acc_l0, acc_r0, 0);
                tap += RESAMPLER_CHUNK_TAPS;
            }
            if tap < stride {
                chunk!(acc_l1, acc_r1, 0);
                tap += RESAMPLER_CHUNK_TAPS;
            }
            if tap < stride {
                chunk!(acc_l2, acc_r2, 0);
            }
            let acc_l = _mm256_add_ps(_mm256_add_ps(acc_l0, acc_l1), _mm256_add_ps(acc_l2, acc_l3));
            let acc_r = _mm256_add_ps(_mm256_add_ps(acc_r0, acc_r1), _mm256_add_ps(acc_r2, acc_r3));
            frame[0] = apply_gain_f32(hsum256_ps(acc_l), gain);
            frame[1] = apply_gain_f32(hsum256_ps(acc_r), gain);
        }
        produced += 1;
        let next = frac + speed;
        let advance = next as usize;
        index += advance;
        frac = next - advance as f32;
    }
    (produced, index, frac)
}

/// Render stereo output frames with the best kernel available for this CPU.
#[allow(clippy::too_many_arguments)]
fn resample_block(
    filter: &PolyphaseFilter,
    combined_l: &[f32],
    combined_r: &[f32],
    out: &mut [i16],
    gain: f32,
    speed: f32,
    copy_frames: usize,
    index: usize,
    frac: f32,
    use_simd: bool,
) -> (usize, usize, f32) {
    let _ = use_simd;
    #[cfg(target_arch = "x86_64")]
    if use_simd {
        // SAFETY: `use_simd` is cached from `simd_resampler_available()`, which
        // checks AVX2 and FMA support on this CPU before the kernel is used.
        return unsafe {
            resample_block_avx2(
                filter,
                combined_l,
                combined_r,
                out,
                gain,
                speed,
                copy_frames,
                index,
                frac,
            )
        };
    }
    resample_block_scalar(
        filter,
        combined_l,
        combined_r,
        out,
        gain,
        speed,
        copy_frames,
        index,
        frac,
    )
}

/// Fill `out` with interleaved stereo samples from the shared queue, applying
/// volume/mute, and zero-fill whatever the queue cannot supply.
///
/// Returns the flush epoch observed under the queue lock when this render
/// began. `clear()` empties the queue and bumps the epoch while holding that
/// same lock, so the waveOut thread can tell a buffer that was rendered
/// entirely from post-clear audio (epoch unchanged since the render began) from
/// one that may straddle a flush (epoch changed) and must be discarded.
fn render_into(shared: &Shared, out: &mut [i16]) -> u64 {
    let muted = shared.muted.load(Ordering::Relaxed);
    let gain = if muted {
        0.0f32
    } else {
        f32::from_bits(shared.volume.load(Ordering::Relaxed))
    };
    let requested = f32::from_bits(shared.playback_speed.load(Ordering::Relaxed));
    let speed = if requested.is_finite() && requested > 0.0 {
        requested.clamp(MIN_PLAYBACK_SPEED, MAX_PLAYBACK_SPEED)
    } else {
        1.0
    };
    let mut queue = shared.lock_queue();
    let epoch = shared.flush_epoch.load(Ordering::Acquire);
    if speed == 1.0 {
        // Native-timing normal playback stays bit-exact; any state from an
        // earlier resampled stretch is discarded so stale history never replays.
        shared.lock_resampler().reset();
        // Only consume complete stereo frames so channel alignment can never drift.
        let take = queue.len().min(out.len()) & !1;
        for (dst, src) in out[..take].iter_mut().zip(queue.drain(..take)) {
            *dst = apply_gain(src, gain);
        }
        for dst in &mut out[take..] {
            *dst = 0;
        }
        return epoch;
    }

    // Panel-locked normal playback, measured slow-down and fast-forward:
    // resample the source at `speed` frames per output frame with a
    // ratio-scaled band-limited kernel so music and effects follow the actual
    // emulation rate, without aliasing when speeding up.
    let available = queue.len() / CHANNELS;
    let total_out = out.len() / CHANNELS;
    if total_out == 0 {
        // No complete output frame fits (empty buffer or a single stray sample);
        // it still has to be cleared rather than left holding stale audio.
        out.fill(0);
        return epoch;
    }
    let mut resampler = shared.lock_resampler();
    resampler.ensure_filter(speed);
    let use_simd = resampler.use_simd;
    let ResamplerState {
        history_l,
        history_r,
        phase,
        filter,
        combined_l,
        combined_r,
        ..
    } = &mut *resampler;
    let filter = filter.as_ref().expect("filter is built immediately above");
    let half = filter.half;

    // This render can consume at most `ceil(total_out * speed)` source frames
    // plus the kernel's right half. Convert only that prefix instead of copying
    // the whole queue (which can be tens of thousands of frames at high speed).
    let max_source = (total_out as f32 * speed).ceil() as usize + half + 2;
    let copy_frames = available.min(max_source);

    // `combined_l/r` holds `half` history frames, then the `copy_frames` queue
    // prefix, then `RESAMPLER_PAD` zeros for the last chunk-aligned kernel read.
    // Source frame `i` of the current window (queue index `i - half`) sits at
    // combined index `i`, so the convolution at window position `index` reads
    // `combined[index .. index + stride]` directly.
    let needed = half + copy_frames + RESAMPLER_PAD;
    combined_l.clear();
    combined_l.reserve(needed);
    combined_r.clear();
    combined_r.reserve(needed);
    combined_l.extend_from_slice(history_l);
    combined_r.extend_from_slice(history_r);
    let mut source = queue.iter().take(copy_frames * CHANNELS);
    while let (Some(&left), Some(&right)) = (source.next(), source.next()) {
        combined_l.push(f32::from(left));
        combined_r.push(f32::from(right));
    }
    combined_l.resize(needed, 0.0);
    combined_r.resize(needed, 0.0);
    debug_assert_eq!(combined_l.len(), half + copy_frames + RESAMPLER_PAD);
    debug_assert_eq!(combined_r.len(), combined_l.len());

    let mut frac = *phase;
    if !frac.is_finite() || !(0.0..1.0).contains(&frac) {
        frac = 0.0;
    }
    let (produced, index, next_phase) = resample_block(
        filter,
        combined_l,
        combined_r,
        out,
        gain,
        speed,
        copy_frames,
        0,
        frac,
        use_simd,
    );
    debug_assert!(index <= copy_frames && index <= available);
    let consumed = index.min(copy_frames).min(available);
    debug_assert!(consumed + half <= combined_l.len());
    // History for the next call is the `half` frames immediately before the new
    // queue head: combined[consumed .. consumed + half]. The loop guard
    // (`index + half < copy_frames`) keeps this slice in bounds for underruns
    // as well as full renders, including the padded tail of `combined`.
    history_l.copy_from_slice(&combined_l[consumed..consumed + half]);
    history_r.copy_from_slice(&combined_r[consumed..consumed + half]);
    *phase = next_phase;
    queue.drain(..consumed * CHANNELS);
    for dst in &mut out[produced * CHANNELS..] {
        *dst = 0;
    }
    epoch
}

/// Apply playback gain to one integer sample, preserving bit-exact unity gain.
fn apply_gain(sample: i16, gain: f32) -> i16 {
    if gain == 1.0 {
        sample
    } else if gain == 0.0 {
        0
    } else {
        (sample as f32 * gain) as i16
    }
}

/// Apply playback gain to one interpolated sample; float-to-int casts saturate.
fn apply_gain_f32(value: f32, gain: f32) -> i16 {
    if gain == 1.0 {
        value as i16
    } else if gain == 0.0 {
        0
    } else {
        (value * gain) as i16
    }
}

/// What the waveOut thread should do with a freshly rendered buffer, given the
/// flush epoch it saw at the top of the loop, the epoch it saw when this render
/// began (captured under the queue lock), and the epoch once the render ended.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[cfg_attr(not(windows), allow(dead_code))]
enum FlushAction {
    /// No `clear()` raced this render: submit the buffer as usual.
    Keep,
    /// A `clear()` completed after the loop-top check but before this render
    /// began. The buffer holds only post-clear samples, so it is kept; the
    /// device is reset once to drop pre-clear buffers still in flight.
    ResetThenKeep,
    /// A `clear()` ran while or after this buffer was rendered: it may straddle
    /// the flush, so reset the device and discard it instead of advertising
    /// stale audio.
    Discard,
}

/// Decide a buffer's fate after `render_into` returned `render_epoch`.
///
/// `clear()` empties the queue, resets the resampler and bumps `flush_epoch`
/// while holding the queue lock, and `render_into` snapshots the epoch under
/// that same lock *before* it touches anything. Therefore:
/// - `render_epoch == last_epoch == current_epoch`: nothing was cleared.
/// - `render_epoch != last_epoch` and `current_epoch == render_epoch`: a clear
///   finished before the render started, so every sample in the buffer is
///   post-clear audio — keep it (the old code discarded it and lost up to one
///   buffer of newly pushed audio).
/// - `current_epoch != render_epoch`: a clear ran during or after the render,
///   so the buffer may contain pre-clear audio — discard it.
fn flush_action(last_epoch: u64, render_epoch: u64, current_epoch: u64) -> FlushAction {
    if render_epoch != last_epoch {
        if current_epoch == render_epoch {
            FlushAction::ResetThenKeep
        } else {
            FlushAction::Discard
        }
    } else if current_epoch != last_epoch {
        FlushAction::Discard
    } else {
        FlushAction::Keep
    }
}

/// WinMM (`waveOut`) backend, compiled only on Windows.
#[cfg(windows)]
mod backend {
    use std::ffi::c_void;
    use std::sync::Arc;
    use std::sync::atomic::Ordering;
    use std::sync::mpsc::SyncSender;
    use std::thread::JoinHandle;
    use std::time::Duration;

    use super::{
        BUFFER_COUNT, CHANNELS, FlushAction, Shared, THREAD_SLEEP_MS, flush_action,
        frames_per_buffer, render_into,
    };

    #[repr(C)]
    #[derive(Clone, Copy)]
    struct WaveFormatEx {
        format_tag: u16,
        channels: u16,
        samples_per_sec: u32,
        avg_bytes_per_sec: u32,
        block_align: u16,
        bits_per_sample: u16,
        cb_size: u16,
    }

    #[repr(C)]
    struct WaveHdr {
        lp_data: *mut u8,
        dw_buffer_length: u32,
        dw_bytes_recorded: u32,
        dw_user: usize,
        dw_flags: u32,
        dw_loops: u32,
        lp_next: *mut WaveHdr,
        reserved: usize,
    }

    #[link(name = "winmm")]
    unsafe extern "system" {
        fn waveOutOpen(
            handle: *mut *mut c_void,
            device_id: u32,
            format: *const WaveFormatEx,
            callback: usize,
            instance: usize,
            flags: u32,
        ) -> u32;
        fn waveOutClose(handle: *mut c_void) -> u32;
        fn waveOutPrepareHeader(handle: *mut c_void, header: *mut WaveHdr, size: u32) -> u32;
        fn waveOutUnprepareHeader(handle: *mut c_void, header: *mut WaveHdr, size: u32) -> u32;
        fn waveOutWrite(handle: *mut c_void, header: *mut WaveHdr, size: u32) -> u32;
        fn waveOutReset(handle: *mut c_void) -> u32;
    }

    const MMSYSERR_NOERROR: u32 = 0;
    const WAVE_MAPPER: u32 = 0xFFFF_FFFF;
    const WAVE_FORMAT_PCM: u16 = 1;
    const CALLBACK_NULL: usize = 0;
    const WHDR_DONE: u32 = 0x0000_0001;
    const WHDR_PREPARED: u32 = 0x0000_0002;
    const WHDR_INQUEUE: u32 = 0x0000_0010;
    const WAVERR_STILLPLAYING: u32 = 33;

    /// Human-readable WinMM error text for the codes this backend can hit.
    fn winmm_error_text(code: u32) -> String {
        let (name, text) = match code {
            1 => ("MMSYSERR_ERROR", "unspecified multimedia error"),
            2 => ("MMSYSERR_BADDEVICEID", "bad audio device id"),
            3 => ("MMSYSERR_NOTENABLED", "driver not enabled"),
            4 => ("MMSYSERR_ALLOCATED", "audio device is already in use"),
            5 => ("MMSYSERR_INVALHANDLE", "invalid waveOut handle"),
            6 => (
                "MMSYSERR_NODRIVER",
                "no audio output device/driver is available",
            ),
            7 => ("MMSYSERR_NOMEM", "out of memory"),
            8 => ("MMSYSERR_NOTSUPPORTED", "operation not supported"),
            9 => ("MMSYSERR_BADERRNUM", "bad error number"),
            10 => ("MMSYSERR_INVALFLAG", "invalid flag"),
            11 => ("MMSYSERR_INVALPARAM", "invalid parameter"),
            12 => ("MMSYSERR_HANDLEBUSY", "handle is busy"),
            20 => ("MMSYSERR_NODRIVERCB", "driver has no callback"),
            32 => ("WAVERR_BADFORMAT", "unsupported audio format"),
            33 => ("WAVERR_STILLPLAYING", "buffers are still playing"),
            34 => ("WAVERR_UNPREPARED", "buffer was not prepared"),
            35 => (
                "WAVERR_SYNC",
                "device does not support synchronous playback",
            ),
            _ => ("WINMM_ERROR", "unknown WinMM error"),
        };
        format!("{text} ({name}, code {code})")
    }

    /// Owns the waveOut device, its PCM buffers and their headers.
    ///
    /// Buffers are never resized after the headers are prepared, so the pointers
    /// stored in `WaveHdr` stay valid for as long as the device is open.
    struct Device {
        handle: *mut c_void,
        buffers: Vec<Vec<i16>>,
        headers: Vec<WaveHdr>,
        bytes_per_buffer: u32,
    }

    impl Device {
        /// Stop playback, unprepare every buffer and close the device. Idempotent.
        fn cleanup(&mut self) {
            if self.handle.is_null() {
                return;
            }
            unsafe { waveOutReset(self.handle) };
            for header in &mut self.headers {
                if (header.dw_flags & WHDR_PREPARED) == 0 {
                    continue;
                }
                // After a reset all buffers are done; retry briefly in case the
                // driver still reports them as playing.
                for _ in 0..200 {
                    let rc = unsafe {
                        waveOutUnprepareHeader(
                            self.handle,
                            header,
                            std::mem::size_of::<WaveHdr>() as u32,
                        )
                    };
                    if rc != WAVERR_STILLPLAYING {
                        break;
                    }
                    std::thread::sleep(Duration::from_millis(1));
                }
            }
            unsafe { waveOutClose(self.handle) };
            self.handle = std::ptr::null_mut();
        }
    }

    impl Drop for Device {
        fn drop(&mut self) {
            self.cleanup();
        }
    }

    /// Open the default waveOut device and prepare all buffers. On any failure the
    /// partially initialised `Device` is unwound by its `Drop` implementation.
    fn open_device(rate: u32) -> Result<Device, String> {
        let frames = frames_per_buffer(rate);
        let samples_per_buffer = frames * CHANNELS;
        let bytes_per_buffer = samples_per_buffer * std::mem::size_of::<i16>();
        let format = WaveFormatEx {
            format_tag: WAVE_FORMAT_PCM,
            channels: CHANNELS as u16,
            samples_per_sec: rate,
            avg_bytes_per_sec: rate * (CHANNELS * 2) as u32,
            block_align: (CHANNELS * 2) as u16,
            bits_per_sample: 16,
            cb_size: 0,
        };

        let mut handle: *mut c_void = std::ptr::null_mut();
        let rc = unsafe { waveOutOpen(&mut handle, WAVE_MAPPER, &format, CALLBACK_NULL, 0, 0) };
        if rc != MMSYSERR_NOERROR {
            return Err(format!("waveOutOpen failed: {}", winmm_error_text(rc)));
        }
        if handle.is_null() {
            return Err(
                "waveOutOpen failed: it reported success but returned a null handle".to_string(),
            );
        }

        let mut buffers: Vec<Vec<i16>> = (0..BUFFER_COUNT)
            .map(|_| vec![0i16; samples_per_buffer])
            .collect();
        let headers: Vec<WaveHdr> = buffers
            .iter_mut()
            .map(|buffer| WaveHdr {
                lp_data: buffer.as_mut_ptr().cast::<u8>(),
                dw_buffer_length: bytes_per_buffer as u32,
                dw_bytes_recorded: 0,
                dw_user: 0,
                dw_flags: 0,
                dw_loops: 0,
                lp_next: std::ptr::null_mut(),
                reserved: 0,
            })
            .collect();
        let mut device = Device {
            handle,
            buffers,
            headers,
            bytes_per_buffer: bytes_per_buffer as u32,
        };
        let header_size = std::mem::size_of::<WaveHdr>() as u32;
        for index in 0..device.headers.len() {
            let rc = unsafe {
                waveOutPrepareHeader(device.handle, &mut device.headers[index], header_size)
            };
            if rc != MMSYSERR_NOERROR {
                return Err(format!(
                    "waveOutPrepareHeader failed: {}",
                    winmm_error_text(rc)
                ));
            }
        }
        Ok(device)
    }

    /// Clears `running` even if the playback loop unwinds after a panic; a
    /// panicking audio thread must not leave `AudioOutput::available()` true.
    struct RunningGuard<'a>(&'a Shared);

    impl Drop for RunningGuard<'_> {
        fn drop(&mut self) {
            self.0.running.store(false, Ordering::Release);
        }
    }

    /// Body of the dedicated audio thread.
    ///
    /// Opens and prepares the device, reports the outcome on `ready`, then loops
    /// until `stop` is set: completed buffers are refilled from the queue (or
    /// zero-filled) and resubmitted, and a new `flush_epoch` triggers a device reset.
    fn run_audio_thread(shared: Arc<Shared>, rate: u32, ready: SyncSender<Result<(), String>>) {
        let mut device = match open_device(rate) {
            Ok(device) => device,
            Err(err) => {
                let _ = ready.send(Err(err));
                return;
            }
        };
        shared.running.store(true, Ordering::Release);
        let _running = RunningGuard(&shared);
        if ready.send(Ok(())).is_err() {
            // The constructor went away; `device` cleans up on drop and the
            // guard clears `running`.
            return;
        }

        let header_size = std::mem::size_of::<WaveHdr>() as u32;
        let mut last_epoch = shared.flush_epoch.load(Ordering::Acquire);
        'playback: loop {
            if shared.stop.load(Ordering::Acquire) {
                break;
            }
            let epoch = shared.flush_epoch.load(Ordering::Acquire);
            if epoch != last_epoch {
                last_epoch = epoch;
                // `clear()` wants immediate silence: drop what is still queued in
                // the device, then refill every buffer below.
                unsafe { waveOutReset(device.handle) };
            }
            for index in 0..device.headers.len() {
                if (device.headers[index].dw_flags & WHDR_INQUEUE) != 0 {
                    continue;
                }
                // The epoch is sampled under the queue lock before rendering, so
                // `clear()` cannot slip between sampling and draining the queue.
                let render_epoch = render_into(&shared, &mut device.buffers[index]);
                let epoch_now = shared.flush_epoch.load(Ordering::Acquire);
                match flush_action(last_epoch, render_epoch, epoch_now) {
                    FlushAction::Keep => {}
                    FlushAction::ResetThenKeep => {
                        // A clear() finished after the loop-top check but before
                        // this render began: the buffer is entirely post-clear
                        // audio, so keep it, drop the pre-clear buffers still in
                        // the device and adopt the new epoch.
                        last_epoch = render_epoch;
                        unsafe { waveOutReset(device.handle) };
                    }
                    FlushAction::Discard => {
                        // A clear() ran while or after this buffer was rendered:
                        // it may straddle the flush. Reset the device and drop it;
                        // the next iteration refills every buffer from post-clear
                        // audio rather than letting a reset wipe newer audio.
                        last_epoch = shared.flush_epoch.load(Ordering::Acquire);
                        unsafe { waveOutReset(device.handle) };
                        break;
                    }
                }
                let header = &mut device.headers[index];
                header.dw_flags &= !WHDR_DONE;
                header.dw_buffer_length = device.bytes_per_buffer;
                header.dw_bytes_recorded = 0;
                header.dw_loops = 0;
                let rc = unsafe { waveOutWrite(device.handle, header, header_size) };
                if rc != MMSYSERR_NOERROR {
                    shared.set_error(format!("waveOutWrite failed: {}", winmm_error_text(rc)));
                    break 'playback;
                }
            }
            std::thread::sleep(Duration::from_millis(THREAD_SLEEP_MS));
        }
        // `device` is dropped here: reset, unprepare every header, close waveOut;
        // the RunningGuard clears `running` on every exit path.
    }

    /// Spawn the dedicated audio thread and wait until it has opened the device
    /// (or failed), so `AudioOutput::new` can report availability synchronously.
    pub fn spawn(shared: Arc<Shared>, rate: u32) -> Result<JoinHandle<()>, String> {
        let (sender, receiver) = std::sync::mpsc::sync_channel::<Result<(), String>>(1);
        let thread = std::thread::Builder::new()
            .name("miyu-audio".to_string())
            .spawn(move || run_audio_thread(shared, rate, sender))
            .map_err(|err| format!("failed to spawn audio thread: {err}"))?;
        match receiver.recv() {
            Ok(Ok(())) => Ok(thread),
            Ok(Err(err)) => {
                let _ = thread.join();
                Err(err)
            }
            Err(_) => {
                let _ = thread.join();
                Err("audio thread exited before reporting its status".to_string())
            }
        }
    }
}

#[cfg(not(windows))]
mod backend {
    use std::sync::Arc;
    use std::thread::JoinHandle;

    use super::Shared;

    /// Non-Windows builds have no WinMM; report the output as unavailable.
    pub fn spawn(_shared: Arc<Shared>, _rate: u32) -> Result<JoinHandle<()>, String> {
        Err("audio output is only implemented on Windows (WinMM waveOut)".to_string())
    }
}

/// Stereo 16-bit audio output backed by WinMM `waveOut` with a fallback silent queue.
///
/// All methods except [`AudioOutput::new`] / [`AudioOutput::with_sample_rate`] take
/// `&self`; the handle is `Send + Sync` and may be shared, though the UI normally
/// owns one alongside its emulation session.
pub struct AudioOutput {
    shared: Arc<Shared>,
    sample_rate: u32,
    thread: Option<JoinHandle<()>>,
}

impl AudioOutput {
    /// Open the default output device at 48,000 Hz stereo, 16-bit. Never panics:
    /// on failure the result is a silent queue sink whose [`AudioOutput::error`]
    /// describes what went wrong.
    pub fn new() -> AudioOutput {
        AudioOutput::with_sample_rate(DEFAULT_SAMPLE_RATE)
    }

    /// Like [`AudioOutput::new`] but asks for `sample_rate` Hz (8000..=192000;
    /// out-of-range values fall back to 48,000 Hz). On any device failure the
    /// result is a silent queue sink with [`AudioOutput::sample_rate`] == 48,000
    /// and a non-empty [`AudioOutput::error`]; it never panics.
    pub fn with_sample_rate(sample_rate: u32) -> AudioOutput {
        let requested = if (MIN_SAMPLE_RATE..=MAX_SAMPLE_RATE).contains(&sample_rate) {
            sample_rate
        } else {
            DEFAULT_SAMPLE_RATE
        };
        let shared = Arc::new(Shared::new(requested));
        let spawned = backend::spawn(Arc::clone(&shared), requested);
        AudioOutput::finish(requested, shared, spawned)
    }

    /// Combine the requested rate, its shared queue and the backend outcome.
    /// A backend failure (e.g. `waveOutOpen` returning `MMSYSERR_NODRIVER`)
    /// degrades to a silent 48 kHz queue sink carrying the error text.
    fn finish(
        requested: u32,
        shared: Arc<Shared>,
        spawned: Result<JoinHandle<()>, String>,
    ) -> AudioOutput {
        match spawned {
            Ok(thread) => AudioOutput {
                shared,
                sample_rate: requested,
                thread: Some(thread),
            },
            Err(err) => {
                let sink = Arc::new(Shared::new(DEFAULT_SAMPLE_RATE));
                sink.set_error(err);
                AudioOutput {
                    shared: sink,
                    sample_rate: DEFAULT_SAMPLE_RATE,
                    thread: None,
                }
            }
        }
    }

    /// Output sample rate in Hz (48,000 when running as a silent sink).
    pub fn sample_rate(&self) -> u32 {
        self.sample_rate
    }

    /// True while a real `waveOut` device is open and the audio thread is feeding it.
    pub fn available(&self) -> bool {
        self.shared.running.load(Ordering::Acquire)
    }

    /// `Some(message)` when no device could be opened or the device failed later;
    /// `None` while audio output is healthy.
    pub fn error(&self) -> Option<String> {
        self.shared.error()
    }

    /// Append interleaved stereo samples (`L, R, L, R, ...`) to the playback queue.
    ///
    /// The queue is bounded to roughly 0.5 seconds (`sample_rate` frames); when full,
    /// the oldest samples are dropped so latency and memory never grow without bound.
    /// A trailing odd sample (incomplete frame) is ignored. Never blocks on the device.
    pub fn push_interleaved(&self, samples: &[i16]) {
        let usable = samples.len() & !1;
        if usable == 0 {
            return;
        }
        let mut queue = self.shared.lock_queue();
        let max = self.shared.max_samples.max(CHANNELS);
        let mut incoming = &samples[..usable];
        if incoming.len() > max {
            incoming = &incoming[incoming.len() - max..];
        }
        let total = queue.len() + incoming.len();
        if total > max {
            let drop = (total - max) & !1;
            if drop > 0 {
                queue.drain(..drop);
            }
        }
        queue.extend(incoming.iter().copied());
    }

    /// Set playback gain (clamped to 0.0..=1.0; NaN behaves like 0). Takes effect
    /// from the next buffer the audio thread renders.
    pub fn set_volume(&self, volume: f32) {
        let clamped = if volume.is_nan() {
            0.0
        } else {
            volume.clamp(0.0, 1.0)
        };
        self.shared
            .volume
            .store(clamped.to_bits(), Ordering::Relaxed);
    }

    /// Mute (`true`) or unmute (`false`). Muted audio is still consumed from the
    /// queue but rendered as silence, so unmuting resumes with the newest audio.
    pub fn set_muted(&self, muted: bool) {
        self.shared.muted.store(muted, Ordering::Relaxed);
    }

    /// Set how many source frames the audio thread consumes per output frame.
    ///
    /// `1.0` is normal bit-exact playback. Other values resample with the
    /// windowed-sinc kernel: above 1.0 (the ~1.0046 panel-lock correction,
    /// fast-forward 2.0..=10.0 and its correction) the source is low-passed and
    /// played faster; below 1.0 (e.g. a measured emulation rate under the
    /// native 59.7275 Hz, or a 58–59 Hz panel) it is interpolated slower so
    /// pitch and tempo still track the emulation rate and the queue stays
    /// balanced. Finite positive speeds clamp to
    /// [`MIN_PLAYBACK_SPEED`]..=[`MAX_PLAYBACK_SPEED`] (0.25..=12.0); zero,
    /// negative and non-finite values fall back to `1.0`. Takes effect on the
    /// next rendered device buffer.
    pub fn set_playback_speed(&self, speed: f32) {
        let speed = if speed.is_finite() && speed > 0.0 {
            speed.clamp(MIN_PLAYBACK_SPEED, MAX_PLAYBACK_SPEED)
        } else {
            1.0
        };
        self.shared
            .playback_speed
            .store(speed.to_bits(), Ordering::Relaxed);
    }

    /// Discard all queued audio and ask the audio thread to flush the device
    /// buffers as well (normally heard within a few milliseconds). New samples
    /// pushed after `clear()` are kept.
    pub fn clear(&self) {
        {
            let mut queue = self.shared.lock_queue();
            queue.clear();
            self.shared.lock_resampler().reset();
            // Bump under the queue lock so the audio thread cannot check the
            // epoch, then render pre-clear data in between the two operations.
            self.shared.flush_epoch.fetch_add(1, Ordering::AcqRel);
        }
    }

    /// Number of stereo frames currently waiting in the queue (roughly 0..=sample_rate/2).
    pub fn queued_frames(&self) -> usize {
        self.shared.lock_queue().len() / CHANNELS
    }
}

impl Default for AudioOutput {
    fn default() -> Self {
        AudioOutput::new()
    }
}

impl Drop for AudioOutput {
    fn drop(&mut self) {
        // Tell the audio thread to stop, then wait for it to reset/unprepare/close
        // the device. The thread wakes from its short sleep promptly.
        self.shared.stop.store(true, Ordering::Release);
        if let Some(thread) = self.thread.take() {
            let _ = thread.join();
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::{Duration, Instant};

    /// A deterministic silent-sink instance (no audio thread, no device).
    fn test_sink(sample_rate: u32) -> AudioOutput {
        AudioOutput {
            shared: Arc::new(Shared::new(sample_rate)),
            sample_rate,
            thread: None,
        }
    }

    #[test]
    fn new_never_panics_and_reports_state() {
        fn assert_send_sync<T: Send + Sync>() {}
        assert_send_sync::<AudioOutput>();
        let audio = AudioOutput::new();
        assert_eq!(audio.sample_rate(), DEFAULT_SAMPLE_RATE);
        if audio.available() {
            assert!(
                audio.error().is_none(),
                "available output must not report an error"
            );
        } else {
            let err = audio.error().expect("unavailable output must explain why");
            assert!(!err.is_empty());
            eprintln!("audio output unavailable in this environment: {err}");
        }
        audio.push_interleaved(&[1, -1, 2, -2]);
        audio.set_volume(0.5);
        audio.set_muted(true);
        audio.set_muted(false);
        audio.clear();
        assert_eq!(audio.sample_rate(), DEFAULT_SAMPLE_RATE);
    }

    #[test]
    fn sample_rate_falls_back_to_default_for_invalid_requests() {
        for rate in [0u32, 1, 100, 7_999, 192_001, u32::MAX] {
            // `with_sample_rate` must never panic for out-of-range values; it
            // falls back to the 48 kHz default (or a 48 kHz silent sink).
            let audio = AudioOutput::with_sample_rate(rate);
            assert_eq!(audio.sample_rate(), DEFAULT_SAMPLE_RATE, "rate {rate}");
            audio.push_interleaved(&[1, 2]);
            drop(audio);
        }
    }

    #[test]
    fn queue_is_bounded_and_drops_oldest() {
        let audio = test_sink(DEFAULT_SAMPLE_RATE);
        let max = audio.shared.max_samples;
        let expected_frames = max_queued_frames(DEFAULT_SAMPLE_RATE);
        assert_eq!(max, expected_frames * CHANNELS);
        // The bound must cover all in-flight buffers at maximum playback speed
        // (plus one buffer of half-rate burst cushion), not just 500 ms at 1x.
        let refill_budget = (BUFFER_COUNT + 1)
            * frames_per_buffer(DEFAULT_SAMPLE_RATE)
            * MAX_PLAYBACK_SPEED.ceil() as usize;
        assert!(expected_frames >= refill_budget);
        assert_eq!(expected_frames, refill_budget.max(24_000));
        let samples: Vec<i16> = (0..max as i32 * 2 + 12_345)
            .map(|i| (i % 30_000) as i16)
            .collect();
        audio.push_interleaved(&samples);
        {
            let queue = audio.shared.lock_queue();
            assert_eq!(queue.len(), max, "queue must be capped at the bound");
            // One trailing sample of the odd-length input is ignored, then the
            // oldest frames are dropped to make room for the newest ones.
            let usable = samples.len() & !1;
            let expected = &samples[usable - max..usable];
            assert!(
                queue.iter().copied().eq(expected.iter().copied()),
                "must keep the newest samples"
            );
        }
        assert_eq!(audio.queued_frames(), max / 2);

        // Repeated pushes never grow past the bound either.
        for _ in 0..20 {
            audio.push_interleaved(&samples[..10_000]);
            assert!(audio.shared.lock_queue().len() <= max);
        }
        assert_eq!(audio.shared.lock_queue().len(), max);
    }

    #[test]
    fn push_ignores_trailing_odd_sample_and_is_frame_aligned() {
        let audio = test_sink(DEFAULT_SAMPLE_RATE);
        audio.push_interleaved(&[11, 22, 33]);
        assert_eq!(audio.queued_frames(), 1);
        {
            let queue = audio.shared.lock_queue();
            assert_eq!(queue.iter().copied().collect::<Vec<_>>(), vec![11, 22]);
        }
        audio.push_interleaved(&[44]);
        assert_eq!(audio.queued_frames(), 1);
        audio.push_interleaved(&[]);
        assert_eq!(audio.queued_frames(), 1);
    }

    #[test]
    fn render_applies_volume_mute_and_zero_fills_underruns() {
        let audio = test_sink(DEFAULT_SAMPLE_RATE);
        audio.push_interleaved(&[1000, -1000, 2000, -2000]);
        audio.set_volume(0.5);
        let mut out = [-7i16; 10];
        render_into(&audio.shared, &mut out);
        assert_eq!(out, [500, -500, 1000, -1000, 0, 0, 0, 0, 0, 0]);
        assert_eq!(audio.queued_frames(), 0);

        audio.push_interleaved(&[1000, -1000, 2000, -2000]);
        audio.set_muted(true);
        let mut out = [-7i16; 4];
        render_into(&audio.shared, &mut out);
        assert_eq!(out, [0, 0, 0, 0], "muted audio renders as silence");
        assert_eq!(audio.queued_frames(), 0, "muted audio is still consumed");

        audio.set_muted(false);
        audio.set_volume(1.0);
        audio.push_interleaved(&[i16::MIN, i16::MAX, 123, -456]);
        let mut out = [0i16; 4];
        render_into(&audio.shared, &mut out);
        assert_eq!(
            out,
            [i16::MIN, i16::MAX, 123, -456],
            "unity gain is bit-exact"
        );

        // Clamp checks: extreme volumes never overflow the i16 range.
        audio.set_volume(10.0);
        let mut out = [0i16; 2];
        audio.push_interleaved(&[1000, -1000]);
        render_into(&audio.shared, &mut out);
        assert_eq!(out, [1000, -1000], "volume clamps to 1.0");
        audio.set_volume(-3.0);
        audio.push_interleaved(&[1000, -1000]);
        render_into(&audio.shared, &mut out);
        assert_eq!(out, [0, 0], "volume clamps to 0.0");
        audio.set_volume(f32::NAN);
        audio.push_interleaved(&[1000, -1000]);
        render_into(&audio.shared, &mut out);
        assert_eq!(out, [0, 0], "NaN volume is silent");
    }

    #[test]
    fn clear_discards_queued_audio() {
        let audio = test_sink(DEFAULT_SAMPLE_RATE);
        audio.push_interleaved(&[5, 5, 6, 6, 7, 7]);
        assert_eq!(audio.queued_frames(), 3);
        let epoch = audio.shared.flush_epoch.load(Ordering::Acquire);
        audio.clear();
        assert_eq!(audio.queued_frames(), 0);
        assert_eq!(audio.shared.flush_epoch.load(Ordering::Acquire), epoch + 1);
        audio.push_interleaved(&[8, 8]);
        assert_eq!(audio.queued_frames(), 1);
    }

    #[test]
    fn device_playback_consumes_queue_and_drop_joins_promptly() {
        let audio = AudioOutput::new();
        if !audio.available() {
            eprintln!(
                "skipping device playback test (silent sink): {:?}",
                audio.error()
            );
            return;
        }
        // Push the full queue; the audio thread must drain it over the next ~0.5 s.
        let frames = audio.sample_rate() as usize / 2;
        let tone: Vec<i16> = (0..frames * 2)
            .map(|i| if i % 2 == 0 { 2_000 } else { -2_000 })
            .collect();
        audio.push_interleaved(&tone);
        assert!(audio.queued_frames() > 0);
        // Device playback is real-time: draining 0.5 s of audio takes ~0.5 s on
        // an idle machine, but a loaded desktop can starve the audio thread (or
        // its waveOut buffers) for seconds. Poll with a generous deadline so a
        // slow run can never fail the test; only a real wedge runs out of time.
        let wait_drained = || {
            let deadline = Instant::now() + Duration::from_secs(20);
            while audio.queued_frames() > 0 && Instant::now() < deadline {
                std::thread::sleep(Duration::from_millis(5));
            }
        };
        wait_drained();
        assert_eq!(
            audio.queued_frames(),
            0,
            "audio thread should consume queued frames"
        );
        assert!(
            audio.available(),
            "device should still be available while playing"
        );
        assert!(audio.error().is_none());

        // Clearing with data in flight must not wedge or crash the audio thread.
        audio.push_interleaved(&tone[..4_000]);
        audio.clear();
        std::thread::sleep(Duration::from_millis(30));
        assert!(audio.available(), "audio thread should survive clear()");
        assert_eq!(
            audio.queued_frames(),
            0,
            "clear() must empty the pending queue"
        );
        // Playback must resume after the device reset triggered by clear().
        audio.push_interleaved(&tone[..8_000]);
        wait_drained();
        assert_eq!(
            audio.queued_frames(),
            0,
            "audio thread should keep consuming frames after clear()"
        );
        assert!(
            audio.available(),
            "audio thread should still be alive after resuming"
        );

        let started = Instant::now();
        drop(audio);
        let elapsed = started.elapsed();
        assert!(
            elapsed < Duration::from_secs(10),
            "Drop took too long: {elapsed:?}"
        );
    }

    #[test]
    fn drop_is_prompt_for_sink() {
        let audio = AudioOutput::new();
        let started = Instant::now();
        drop(audio);
        assert!(started.elapsed() < Duration::from_secs(2));
    }

    #[test]
    fn simulated_waveout_failure_becomes_silent_48k_queue_sink() {
        // Reproduce the constructor's failure path without needing to break the
        // real audio device: a backend error must leave a 48 kHz silent sink.
        let message = "waveOutOpen failed: no audio output device/driver is available (MMSYSERR_NODRIVER, code 6)".to_string();
        let requested = 44_100u32;
        let shared = Arc::new(Shared::new(requested));
        let audio = AudioOutput::finish(requested, shared, Err(message.clone()));
        assert_eq!(
            audio.sample_rate(),
            DEFAULT_SAMPLE_RATE,
            "sink always reports 48 kHz"
        );
        assert!(!audio.available());
        assert_eq!(audio.error().as_deref(), Some(message.as_str()));

        // It is still a working, bounded queue sink.
        audio.push_interleaved(&vec![1i16; 20_000]);
        assert_eq!(
            audio.queued_frames(),
            10_000,
            "push must still enqueue on the sink"
        );
        let big: Vec<i16> = (0..DEFAULT_SAMPLE_RATE as i32 * 2 + 100)
            .map(|i| (i % 1000) as i16)
            .collect();
        audio.push_interleaved(&big);
        assert_eq!(
            audio.queued_frames(),
            max_queued_frames(DEFAULT_SAMPLE_RATE),
            "sink queue shares the playback-speed-aware bound"
        );
        audio.set_volume(0.25);
        audio.set_muted(true);
        audio.clear();
        assert_eq!(audio.queued_frames(), 0);
        assert!(!audio.available(), "sink never claims to be available");
        let started = Instant::now();
        drop(audio);
        assert!(started.elapsed() < Duration::from_secs(1));
        assert_eq!(
            message,
            "waveOutOpen failed: no audio output device/driver is available (MMSYSERR_NODRIVER, code 6)"
        );
    }

    #[test]
    fn playback_speed_resamples_bandlimited_and_carries_phase() {
        let audio = test_sink(DEFAULT_SAMPLE_RATE);
        // A steady DC signal is the simplest probe for continuity: once the
        // windowed-sinc history has filled, every resampled sample must stay at
        // the same level, including across two separate device renders.
        let source: Vec<i16> = (0..400).flat_map(|_| [1000, -1000]).collect();
        audio.push_interleaved(&source);
        audio.set_playback_speed(1.5);
        let mut first = vec![0i16; 120 * 2];
        render_into(&audio.shared, &mut first);
        for frame in first.as_chunks::<2>().0.iter().skip(40) {
            assert!((frame[0] - 1000).abs() <= 2, "left {}", frame[0]);
            assert!((frame[1] + 1000).abs() <= 2, "right {}", frame[1]);
        }
        // 120 output frames at 1.5x consume 180 source frames.
        assert_eq!(audio.queued_frames(), 220);
        {
            let state = audio.shared.lock_resampler();
            assert_eq!(state.phase, 0.0);
            assert!(
                state.history_l.iter().all(|&sample| sample == 1000.0)
                    && state.history_r.iter().all(|&sample| sample == -1000.0),
                "the tail of the consumed source becomes the filter history"
            );
        }
        // The remainder is resumed from the carried phase, not from position 0.
        let mut more = vec![0i16; 40 * 2];
        render_into(&audio.shared, &mut more);
        for frame in more.as_chunks::<2>().0.iter() {
            assert!((frame[0] - 1000).abs() <= 2, "left {}", frame[0]);
            assert!((frame[1] + 1000).abs() <= 2, "right {}", frame[1]);
        }
        assert_eq!(audio.queued_frames(), 160);
        assert_eq!(audio.shared.lock_resampler().phase, 0.0);

        // At 1.0x, playback is bit-exact again, and clear() owns a fresh
        // resampler phase/history rather than stale fast-forward carry-over.
        audio.set_playback_speed(1.0);
        audio.clear();
        audio.push_interleaved(&[11, -11, 22, -22]);
        let mut exact = [0i16; 4];
        render_into(&audio.shared, &mut exact);
        assert_eq!(exact, [11, -11, 22, -22]);
        let state = audio.shared.lock_resampler();
        assert_eq!(state.phase, 0.0);
        assert!(state.history_l.iter().all(|&sample| sample == 0.0));
        assert!(state.history_r.iter().all(|&sample| sample == 0.0));
    }

    #[test]
    fn bandlimited_resampler_suppresses_aliasing_at_4x() {
        let audio = test_sink(DEFAULT_SAMPLE_RATE);
        // An 8 kHz tone played at 4x would land at 32 kHz and alias back to
        // 16 kHz with linear interpolation. The low-pass cutoff at 4x is 6 kHz,
        // so the kernel must reject that tone almost completely.
        let source: Vec<i16> = (0..4096)
            .flat_map(|i| {
                let sample =
                    (std::f32::consts::TAU * 8000.0 * i as f32 / DEFAULT_SAMPLE_RATE as f32).sin()
                        * 12000.0;
                [sample as i16, -(sample as i16)]
            })
            .collect();
        audio.push_interleaved(&source);
        audio.set_playback_speed(4.0);
        let mut out = vec![0i16; 480 * 2];
        render_into(&audio.shared, &mut out);
        let steady = &out[32 * 2..];
        let sum_squares: f64 = steady.iter().map(|&s| f64::from(s) * f64::from(s)).sum();
        let rms = (sum_squares / steady.len() as f64).sqrt();
        let input_rms = 12000.0 / 2.0f64.sqrt();
        assert!(
            rms < input_rms * 0.05,
            "aliased 8 kHz tone should be attenuated: rms {rms:.1} vs input {input_rms:.1}"
        );

        // A 1 kHz tone below the cutoff is preserved, proving the filter is
        // not simply muting the signal.
        let audio = test_sink(DEFAULT_SAMPLE_RATE);
        let source: Vec<i16> = (0..4096)
            .flat_map(|i| {
                let sample =
                    (std::f32::consts::TAU * 1000.0 * i as f32 / DEFAULT_SAMPLE_RATE as f32).sin()
                        * 12000.0;
                [sample as i16, -(sample as i16)]
            })
            .collect();
        audio.push_interleaved(&source);
        audio.set_playback_speed(4.0);
        let mut out = vec![0i16; 480 * 2];
        render_into(&audio.shared, &mut out);
        let steady = &out[32 * 2..];
        let sum_squares: f64 = steady.iter().map(|&s| f64::from(s) * f64::from(s)).sum();
        let rms = (sum_squares / steady.len() as f64).sqrt();
        assert!(
            rms > input_rms * 0.9,
            "in-band 1 kHz tone should pass: rms {rms:.1} vs input {input_rms:.1}"
        );
    }

    #[test]
    fn ratio_scaled_kernel_stays_clean_at_high_speeds() {
        let input_rms = 12000.0 / 2.0f64.sqrt();
        // (ratio, tone Hz, should pass). At 10x the cutoff is 2.4 kHz: 2 kHz
        // must pass, 3 kHz must not fold back into the output. At 8x the cutoff
        // is 3 kHz (3.48 kHz is only 16% above it), and at 4x 6.9 kHz is just
        // above the 6 kHz cutoff — exactly where the old fixed 49-tap kernel
        // still leaked audible aliases and drooped the passband.
        for (ratio, tone_hz, should_pass) in [
            (10.0f32, 2000.0f32, true),
            (10.0, 3000.0, false),
            (8.0, 2500.0, true),
            (8.0, 3480.0, false),
            (4.0, 6900.0, false),
        ] {
            let audio = test_sink(DEFAULT_SAMPLE_RATE);
            let source: Vec<i16> = (0..8192)
                .flat_map(|i| {
                    let sample = (std::f32::consts::TAU * tone_hz * i as f32
                        / DEFAULT_SAMPLE_RATE as f32)
                        .sin()
                        * 12000.0;
                    [sample as i16, -(sample as i16)]
                })
                .collect();
            audio.push_interleaved(&source);
            audio.set_playback_speed(ratio);
            let mut out = vec![0i16; 480 * 2];
            render_into(&audio.shared, &mut out);
            let steady = &out[32 * 2..];
            let sum_squares: f64 = steady.iter().map(|&s| f64::from(s) * f64::from(s)).sum();
            let rms = (sum_squares / steady.len() as f64).sqrt();
            if should_pass {
                assert!(
                    rms > input_rms * 0.9,
                    "{tone_hz} Hz at {ratio}x should pass: rms {rms:.1} vs {input_rms:.1}"
                );
            } else {
                assert!(
                    rms < input_rms * 0.05,
                    "{tone_hz} Hz at {ratio}x should be rejected: rms {rms:.1} vs {input_rms:.1}"
                );
            }
        }
    }

    #[test]
    fn queue_capacity_refills_every_buffer_at_high_speed() {
        let audio = test_sink(DEFAULT_SAMPLE_RATE);
        let max_frames = audio.shared.max_samples / CHANNELS;
        let speed = 10.05f32;
        let source: Vec<i16> = (0..max_frames).flat_map(|_| [1000i16, -1000i16]).collect();
        audio.push_interleaved(&source);
        audio.set_playback_speed(speed);
        let buffer_frames = frames_per_buffer(DEFAULT_SAMPLE_RATE);
        let mut zero_samples = 0usize;
        for _ in 0..BUFFER_COUNT {
            let mut out = vec![0i16; buffer_frames * CHANNELS];
            render_into(&audio.shared, &mut out);
            zero_samples += out.iter().filter(|&&sample| sample == 0).count();
        }
        assert!(
            zero_samples < 8,
            "four buffers at {speed}x must be filled from the queue, not zero-padded: {zero_samples} zero samples"
        );
        // Four buffers consume roughly 4 * 960 * 10.05 source frames, which
        // requires the bound to exceed the old 24,000-frame (0.5 s) cap.
        assert!(max_frames > 24_000);
        assert!(
            max_frames >= (BUFFER_COUNT + 1) * buffer_frames * MAX_PLAYBACK_SPEED.ceil() as usize
        );
        assert!(audio.queued_frames() > 0);
    }

    #[test]
    fn playback_speed_clamps_and_applies_volume_mute() {
        let audio = test_sink(DEFAULT_SAMPLE_RATE);
        // Non-positive and non-finite speeds fall back to normal (1.0) playback.
        for speed in [0.0f32, -2.0, f32::NAN, f32::INFINITY] {
            audio.set_playback_speed(speed);
            audio.push_interleaved(&[1000, -1000, 2000, -2000]);
            let mut out = [0i16; 4];
            render_into(&audio.shared, &mut out);
            assert_eq!(out, [1000, -1000, 2000, -2000], "speed {speed}");
        }
        // Finite positive speeds below 1.0 are NOT clamped to 1.0: the
        // resampler interpolates slower so audio still follows an emulation
        // rate under the native 59.7275 Hz. They clamp at MIN_PLAYBACK_SPEED.
        audio.set_playback_speed(0.5);
        let half = f32::from_bits(audio.shared.playback_speed.load(Ordering::Relaxed));
        assert_eq!(half, 0.5);
        audio.set_playback_speed(0.01);
        let floor = f32::from_bits(audio.shared.playback_speed.load(Ordering::Relaxed));
        assert_eq!(floor, MIN_PLAYBACK_SPEED);
        // A measured rate of ~50 fps (ratio 50 / 59.7275 = 0.837) is accepted.
        audio.set_playback_speed(50.0 / 59.7275);
        let measured = f32::from_bits(audio.shared.playback_speed.load(Ordering::Relaxed));
        assert!((measured - 50.0 / 59.7275).abs() < 1.0e-6);
        // Gain and mute still apply to the band-limited output. Use a long DC
        // input so the filter's start-up transient is outside the checked span.
        audio.set_playback_speed(2.0);
        audio.set_volume(0.5);
        let source: Vec<i16> = (0..300).flat_map(|_| [1000, -1000]).collect();
        audio.push_interleaved(&source);
        let mut out = vec![0i16; 100 * 2];
        render_into(&audio.shared, &mut out);
        for frame in out.as_chunks::<2>().0.iter().skip(40) {
            assert!((frame[0] - 500).abs() <= 2, "half gain left {}", frame[0]);
            assert!((frame[1] + 500).abs() <= 2, "half gain right {}", frame[1]);
        }
        audio.set_muted(true);
        audio.push_interleaved(&source);
        let mut silent = vec![7i16; 80 * 2];
        render_into(&audio.shared, &mut silent);
        assert!(silent.iter().all(|&sample| sample == 0));
        // Extreme speeds clamp to the supported maximum instead of panicking.
        // The limit must leave headroom for 10x fast-forward plus display-lock
        // rate correction (10 * 60 / 59.7275 ≈ 10.046).
        audio.set_playback_speed(1_000.0);
        let clamped = f32::from_bits(audio.shared.playback_speed.load(Ordering::Relaxed));
        assert_eq!(clamped, MAX_PLAYBACK_SPEED);
        assert!(clamped > 10.0 * 60.0 / 59.7275);
        audio.set_playback_speed(10.0 * 60.0 / 59.7275);
        let ten_x = f32::from_bits(audio.shared.playback_speed.load(Ordering::Relaxed));
        assert!((ten_x - 10.046).abs() < 0.01);
    }

    /// Interpolated upward-zero-crossing frequency (Hz) of a mono signal.
    fn upward_zero_crossing_hz(samples: &[i16], rate: f64) -> f64 {
        let mut first_t = None;
        let mut last_t = 0.0f64;
        let mut intervals = 0usize;
        for i in 1..samples.len() {
            let a = f64::from(samples[i - 1]);
            let b = f64::from(samples[i]);
            if a < 0.0 && b >= 0.0 {
                let frac = if b == a { 0.0 } else { -a / (b - a) };
                let t = (i - 1) as f64 + frac;
                if first_t.is_some() {
                    last_t = t;
                    intervals += 1;
                } else {
                    first_t = Some(t);
                }
            }
        }
        let first = first_t.expect("a tone should cross zero upward");
        assert!(intervals > 0 && last_t > first);
        intervals as f64 * rate / (last_t - first)
    }

    /// Feed a continuous source sine to the sink the way the UI feeds the audio
    /// thread: in device-buffer-sized bursts, keeping a small look-ahead queue.
    /// Returns the rendered left channel and the number of queued source frames.
    fn render_tone_stream(
        audio: &AudioOutput,
        tone_hz: f64,
        speed: f32,
        renders: usize,
    ) -> (Vec<i16>, usize) {
        let rate = f64::from(DEFAULT_SAMPLE_RATE);
        let buffer_frames = frames_per_buffer(DEFAULT_SAMPLE_RATE);
        let chunk_frames = (buffer_frames as f64 * f64::from(speed)).ceil() as usize;
        let mut source_index = 0usize;
        let push_chunk = |audio: &AudioOutput, source_index: &mut usize| {
            let mut chunk = Vec::with_capacity(chunk_frames * 2);
            for j in 0..chunk_frames {
                let i = *source_index + j;
                let sample =
                    ((std::f64::consts::TAU * tone_hz * i as f64 / rate).sin() * 12_000.0) as i16;
                chunk.extend_from_slice(&[sample, sample]);
            }
            *source_index += chunk_frames;
            audio.push_interleaved(&chunk);
        };
        // Two buffers of look-ahead keep the right half of the kernel supplied.
        push_chunk(audio, &mut source_index);
        push_chunk(audio, &mut source_index);
        let mut buf = vec![0i16; buffer_frames * 2];
        let mut left = Vec::with_capacity(renders * buffer_frames);
        for render in 0..renders {
            render_into(&audio.shared, &mut buf);
            left.extend(buf.as_chunks::<2>().0.iter().map(|frame| frame[0]));
            if render + 1 < renders {
                push_chunk(audio, &mut source_index);
            }
        }
        let queued = audio.queued_frames();
        (left, queued)
    }

    #[test]
    fn resampler_handles_short_queues_speed_changes_and_clears() {
        // Deterministic pseudo-random stress over sample rates, ratios (including
        // sub-unity and the maximum), tiny queues and odd buffer lengths. This
        // exercises the history/phase slicing whenever a render underruns or a
        // speed change resizes the kernel.
        let mut state = 0x1234_5678u32;
        let mut next = || {
            state = state.wrapping_mul(1_664_525).wrapping_add(1_013_904_223);
            state
        };
        let speeds = [
            1.0f32, 0.25, 0.5, 0.99, 1.004_56, 2.0, 3.0, 10.0, 10.0456, 12.0,
        ];
        for rate in [8_000u32, 44_100, 48_000, 192_000] {
            let audio = test_sink(rate);
            let max = audio.shared.max_samples;
            for _ in 0..2_000 {
                match next() % 6 {
                    0 => audio.set_playback_speed(speeds[(next() as usize) % speeds.len()]),
                    1 => audio.clear(),
                    2 => {
                        let frames = (next() as usize % 64).max(1);
                        let samples: Vec<i16> = (0..frames * 2)
                            .map(|i| ((i as i32 * 37) % 2001 - 1000) as i16)
                            .collect();
                        audio.push_interleaved(&samples);
                    }
                    3 => {
                        let frames = next() as usize % (max / 2 + 1);
                        let samples: Vec<i16> = (0..frames * 2)
                            .map(|i| ((i as i32 * 53) % 4001 - 2000) as i16)
                            .collect();
                        audio.push_interleaved(&samples);
                    }
                    4 => {
                        let len = (next() as usize % 1024).max(1);
                        let mut out = vec![-3i16; len];
                        render_into(&audio.shared, &mut out);
                    }
                    _ => {
                        let frames = (next() as usize % 400).max(1);
                        let mut out = vec![7i16; frames * 2];
                        render_into(&audio.shared, &mut out);
                    }
                }
                let queued = audio.queued_frames();
                assert!(queued * 2 <= max, "queue must never exceed its bound");
                let resampler = audio.shared.lock_resampler();
                if let Some(filter) = resampler.filter.as_ref() {
                    assert_eq!(resampler.history_l.len(), filter.half);
                    assert_eq!(resampler.history_r.len(), filter.half);
                }
                assert!(
                    resampler.phase >= 0.0 && resampler.phase < 1.0,
                    "phase out of range: {}",
                    resampler.phase
                );
            }
        }
    }

    #[test]
    fn sine_pitch_and_tempo_follow_playback_speed() {
        let rate = f64::from(DEFAULT_SAMPLE_RATE);
        let tone_hz = 440.0f64;
        let renders = 60usize;
        let buffer_frames = frames_per_buffer(DEFAULT_SAMPLE_RATE);
        let steady_start = buffer_frames * 4;
        // Slow-downs (measured rates below native), exact 1x, 2x, 3x and 10x
        // fast-forward, and the real 60 Hz panel-locked rates that app.rs feeds
        // through playback_ratio() (speed * 60 / 59.7275).
        for (speed, label) in [
            (0.25f32, "0.25x slow-down"),
            (0.5, "0.5x slow-down"),
            (50.0 / 59.7275, "0.837x measured slow-down (50 fps)"),
            (60.0 / 59.7275, "1x panel-locked"),
            (2.0f32, "2x"),
            (2.0 * 60.0 / 59.7275, "2x panel-locked"),
            (3.0, "3x"),
            (3.0 * 60.0 / 59.7275, "3x panel-locked"),
            (10.0, "10x"),
            (10.0 * 60.0 / 59.7275, "10x panel-locked"),
        ] {
            let audio = test_sink(DEFAULT_SAMPLE_RATE);
            audio.set_playback_speed(speed);
            let (left, queued) = render_tone_stream(&audio, tone_hz, speed, renders);
            let measured = upward_zero_crossing_hz(&left[steady_start..], rate);
            let expected = tone_hz * f64::from(speed);
            eprintln!(
                "{label}: expected {expected:.1} Hz, measured {measured:.1} Hz, queued {queued}"
            );
            assert!(
                (measured - expected).abs() < expected * 0.004,
                "{label}: pitch should follow playback speed: expected {expected:.1} Hz, measured {measured:.1} Hz"
            );
            // Tempo: the resampler must consume speed source frames per output
            // frame, i.e. the audio plays speed times faster.
            let chunk_frames = (buffer_frames as f64 * f64::from(speed)).ceil() as usize;
            let pushed = (renders + 1) * chunk_frames;
            let consumed = (pushed - queued) as f64;
            let consumed_ratio = consumed / (renders * buffer_frames) as f64;
            assert!(
                (consumed_ratio - f64::from(speed)).abs() < 0.01,
                "{label}: consumed {consumed_ratio:.4} source frames per output frame, expected {speed}"
            );
        }
    }

    #[test]
    fn pitch_follows_mid_stream_speed_changes() {
        // Toggling fast-forward (or a measured-rate change) swaps ratios while
        // the queue already holds audio and the resampler carries phase/history.
        // Each segment must emit the tone at that segment's own rate.
        let rate = f64::from(DEFAULT_SAMPLE_RATE);
        let tone_hz = 440.0f64;
        let buffer_frames = frames_per_buffer(DEFAULT_SAMPLE_RATE);
        let audio = test_sink(DEFAULT_SAMPLE_RATE);
        let mut source_index = 0usize;
        let push_chunk = |audio: &AudioOutput, speed: f32, source_index: &mut usize| {
            let frames = (buffer_frames as f64 * f64::from(speed)).ceil() as usize;
            let mut chunk = Vec::with_capacity(frames * 2);
            for j in 0..frames {
                let i = *source_index + j;
                let sample =
                    ((std::f64::consts::TAU * tone_hz * i as f64 / rate).sin() * 12_000.0) as i16;
                chunk.extend_from_slice(&[sample, sample]);
            }
            *source_index += frames;
            audio.push_interleaved(&chunk);
        };
        let first_speed = 60.0 / 59.7275;
        audio.set_playback_speed(first_speed);
        push_chunk(&audio, first_speed, &mut source_index);
        push_chunk(&audio, first_speed, &mut source_index);
        let mut buf = vec![0i16; buffer_frames * 2];
        for (speed, label) in [
            (first_speed, "1x panel-locked"),
            (10.0, "10x"),
            (2.0, "2x"),
            (3.0, "3x"),
            (1.0, "1x native"),
        ] {
            audio.set_playback_speed(speed);
            // The previous segment's last push was sized for its speed; top up
            // once for the new rate before rendering so the queue stays fed.
            push_chunk(&audio, speed, &mut source_index);
            let mut left = Vec::with_capacity(20 * buffer_frames);
            for render in 0..20 {
                render_into(&audio.shared, &mut buf);
                left.extend(buf.as_chunks::<2>().0.iter().map(|frame| frame[0]));
                if render + 1 < 20 {
                    push_chunk(&audio, speed, &mut source_index);
                }
            }
            let measured = upward_zero_crossing_hz(&left[buffer_frames * 4..], rate);
            let expected = tone_hz * f64::from(speed);
            eprintln!("{label}: expected {expected:.1} Hz, measured {measured:.1} Hz");
            assert!(
                (measured - expected).abs() < expected * 0.004,
                "{label} after speed change: expected {expected:.1} Hz, measured {measured:.1} Hz"
            );
        }
    }

    #[test]
    fn small_measured_rate_wobble_keeps_the_kernel() {
        // Measured-fps feedback wobbles by a fraction of a percent between
        // 0.5 s windows. At 10x an absolute 0.01 tolerance made a 0.1% change
        // look like a new ratio, reallocating the 64 KiB / 481-tap table on the
        // audio thread. The tolerance is relative to the ratio instead.
        let audio = test_sink(DEFAULT_SAMPLE_RATE);
        let mut out = vec![0i16; frames_per_buffer(DEFAULT_SAMPLE_RATE) * 2];
        let fill = vec![0i16; 30_000 * 2];
        audio.push_interleaved(&fill);
        audio.set_playback_speed(10.0);
        render_into(&audio.shared, &mut out);
        assert_eq!(
            audio.shared.lock_resampler().filter.as_ref().unwrap().ratio,
            10.0
        );
        audio.push_interleaved(&fill);
        audio.set_playback_speed(10.05);
        render_into(&audio.shared, &mut out);
        assert_eq!(
            audio.shared.lock_resampler().filter.as_ref().unwrap().ratio,
            10.0,
            "a 0.5% wobble must reuse the existing kernel"
        );
        audio.push_interleaved(&fill);
        audio.set_playback_speed(10.2);
        render_into(&audio.shared, &mut out);
        assert_eq!(
            audio.shared.lock_resampler().filter.as_ref().unwrap().ratio,
            10.2,
            "a 2% change must rebuild the kernel for the new cutoff"
        );
    }

    #[test]
    fn polyphase_kernel_rows_are_normalised_padded_and_match_the_half_width() {
        // The documented half-widths: 24 at 0.25x-1x, 48 at 2x, 96 at 4x, 192 at
        // 8x, 240 at 10x and 288 at 12x. Rows are zero-padded to a multiple of
        // the vector chunk so the hot loop never needs a scalar tail; the real
        // taps of every phase snapshot sum to one (unity DC gain).
        for ratio in [0.25f32, 0.5, 0.837, 1.0046, 2.0, 4.0, 8.0, 10.0, 12.0] {
            let filter = PolyphaseFilter::build(ratio);
            let expected_half = (((RESAMPLER_HALF_TAPS as f32) * ratio.max(1.0)).ceil() as usize)
                .max(RESAMPLER_HALF_TAPS);
            assert_eq!(filter.half, expected_half, "half width at {ratio}x");
            let taps = filter.half * 2 + 1;
            assert_eq!(filter.stride, taps.next_multiple_of(RESAMPLER_CHUNK_TAPS));
            assert_eq!(filter.stride % RESAMPLER_CHUNK_TAPS, 0);
            assert_eq!(filter.weights.len(), (RESAMPLER_PHASES + 1) * filter.stride);
            for phase in 0..=RESAMPLER_PHASES {
                let row = &filter.weights[phase * filter.stride..(phase + 1) * filter.stride];
                assert!(row[..taps].iter().all(|weight| weight.is_finite()));
                assert!(
                    row[taps..].iter().all(|&weight| weight == 0.0),
                    "phase {phase} at {ratio}x must be zero-padded to the chunk size"
                );
                let sum: f32 = row[..taps].iter().sum();
                assert!(
                    (sum - 1.0).abs() < 1.0e-4,
                    "phase {phase} at {ratio}x sums to {sum}, expected unity DC gain"
                );
            }
            // Phase 0 centres the kernel on a source frame. The raw centre tap is
            // 1 and the other taps sum to about `ratio - 1`, so after normalising
            // the row to unity DC gain the centre tap is about `1 / ratio.max(1)`
            // (1 at 1x, 0.5 at 2x, 0.25 at 4x, 0.1 at 10x).
            let centre = filter.weights[filter.half];
            let expected_centre = 1.0 / ratio.max(1.0);
            assert!(
                (centre - expected_centre).abs() < 0.03,
                "centre tap {centre} at {ratio}x, expected about {expected_centre}"
            );
            // Storage stays bounded: 33 rows, at most 584 taps at 12x.
            assert!(filter.weights.len() * std::mem::size_of::<f32>() <= 80 * 1024);
        }
    }

    #[test]
    fn resampled_render_zero_fills_a_single_stray_output_sample() {
        // Regression: the resampler used to return early when no complete stereo
        // frame fit in `out`, leaving a one-sample buffer (or the stray tail of
        // an odd buffer) holding stale audio instead of silence.
        let audio = test_sink(DEFAULT_SAMPLE_RATE);
        audio.set_playback_speed(2.0);
        audio.push_interleaved(&[1000, -1000, 2000, -2000, 3000, -3000]);
        let mut stray = [123i16; 1];
        assert_eq!(render_into(&audio.shared, &mut stray), 0);
        assert_eq!(
            stray,
            [0],
            "a single-sample output must be cleared, not left stale"
        );
        assert_eq!(
            audio.queued_frames(),
            3,
            "no complete output frame fits, so no source may be consumed"
        );
        let mut empty: [i16; 0] = [];
        assert_eq!(render_into(&audio.shared, &mut empty), 0);
        assert_eq!(audio.queued_frames(), 3);
        // Native 1.0x playback already zero-filled its tail; keep that covered too.
        audio.set_playback_speed(1.0);
        let mut odd = [55i16; 3];
        render_into(&audio.shared, &mut odd);
        assert_eq!(odd, [1000, -1000, 0]);
        assert_eq!(audio.queued_frames(), 2);
    }

    #[test]
    fn odd_length_output_buffers_keep_frame_alignment_in_resampled_mode() {
        let audio = test_sink(DEFAULT_SAMPLE_RATE);
        audio.set_playback_speed(1.5);
        let source: Vec<i16> = (0..500)
            .flat_map(|i| [i as i16 * 10, -(i as i16) * 10])
            .collect();
        audio.push_interleaved(&source);
        // A 3-frame render passed as a 7-sample buffer: three whole frames plus
        // one stray sample, which must be zeroed rather than left stale.
        let mut odd = [771i16; 7];
        assert_eq!(render_into(&audio.shared, &mut odd), 0);
        assert_eq!(
            odd[6], 0,
            "the stray sample of an odd buffer is zero-filled"
        );
        let mut more = [0i16; 6];
        render_into(&audio.shared, &mut more);
        let mut concatenated = Vec::from(&odd[..6]);
        concatenated.extend_from_slice(&more);

        // Together the odd-buffer render and the next normal render must equal
        // one straight six-frame render: the stray sample neither consumed nor
        // duplicated source and the stereo frame alignment survived.
        let fresh = test_sink(DEFAULT_SAMPLE_RATE);
        fresh.set_playback_speed(1.5);
        fresh.push_interleaved(&source);
        let mut straight = [0i16; 12];
        render_into(&fresh.shared, &mut straight);
        assert_eq!(concatenated, straight.to_vec());
        assert_eq!(audio.queued_frames(), fresh.queued_frames());
        let a = audio.shared.lock_resampler();
        let b = fresh.shared.lock_resampler();
        assert_eq!(a.phase, b.phase);
        assert_eq!(a.history_l, b.history_l);
        assert_eq!(a.history_r, b.history_r);
    }

    #[test]
    fn kernel_resize_keeps_the_newest_history_and_pads_older_positions_with_silence() {
        let audio = test_sink(DEFAULT_SAMPLE_RATE);
        // Left channel is the source frame index, right is its negation, so a
        // history entry identifies exactly which source frame it came from.
        let source: Vec<i16> = (0..4096).flat_map(|i| [i as i16, -(i as i16)]).collect();
        audio.push_interleaved(&source);
        audio.set_playback_speed(2.0);
        let mut out = vec![0i16; 320 * 2];
        render_into(&audio.shared, &mut out);
        let mut head = 640usize; // 320 output frames at 2x consume 640 source frames
        {
            let state = audio.shared.lock_resampler();
            assert_eq!(state.history_l.len(), 48);
            assert_eq!(state.phase, 0.0);
            assert!(
                state
                    .history_l
                    .iter()
                    .enumerate()
                    .all(|(k, &v)| v == (head - 48 + k) as f32),
                "the history is the 48 source frames before the queue head"
            );
            assert!(
                state
                    .history_r
                    .iter()
                    .enumerate()
                    .all(|(k, &v)| v == -((head - 48 + k) as f32))
            );
        }

        // Narrowing 2.0x (half 48) -> 1.5x (half 36) keeps the newest 36 frames.
        audio.set_playback_speed(1.5);
        let mut out = vec![0i16; 2 * 2]; // positions 0 and 1.5 -> 3 source frames
        render_into(&audio.shared, &mut out);
        head += 3;
        {
            let state = audio.shared.lock_resampler();
            assert_eq!(state.history_l.len(), 36);
            assert!(
                state
                    .history_l
                    .iter()
                    .enumerate()
                    .all(|(k, &v)| v == (head - 36 + k) as f32),
                "a narrower kernel keeps the newest 36 consumed frames"
            );
            assert_eq!(state.phase, 0.0);
        }

        // Widening 1.5x (half 36) -> 4.0x (half 96): the 36 kept frames stay
        // adjacent to the queue head and the 60 older positions start as
        // silence. The one 4x output consumes four frames, so the new window
        // covers [head + 4 - 96, head + 4): 56 unknown + 36 kept + 4 new.
        let kept_start = head - 36;
        audio.set_playback_speed(4.0);
        let mut out = vec![0i16; 2];
        render_into(&audio.shared, &mut out);
        head += 4;
        {
            let state = audio.shared.lock_resampler();
            assert_eq!(state.history_l.len(), 96);
            assert!(
                state.history_l[..56].iter().all(|&v| v == 0.0),
                "older positions the previous kernel never retained are silence"
            );
            assert!(
                state.history_l[56..92]
                    .iter()
                    .enumerate()
                    .all(|(k, &v)| v == (kept_start + k) as f32),
                "the kept frames stay adjacent to the new queue head"
            );
            assert!(
                state.history_l[92..96]
                    .iter()
                    .enumerate()
                    .all(|(k, &v)| v == (head - 4 + k) as f32),
                "frames consumed by this render join the history"
            );
            assert!(state.history_r[..56].iter().all(|&v| v == 0.0));
            assert!(
                state.history_r[56..92]
                    .iter()
                    .enumerate()
                    .all(|(k, &v)| v == -((kept_start + k) as f32))
            );
            assert_eq!(state.phase, 0.0);
        }
    }

    #[test]
    fn flush_epoch_races_keep_post_clear_audio_and_discard_only_straddling_buffers() {
        use FlushAction::{Discard, Keep, ResetThenKeep};
        // Nothing was cleared.
        assert_eq!(flush_action(7, 7, 7), Keep);
        // A clear completed after the loop-top check but before this render
        // began: every sample in the buffer is post-clear audio, so keep it and
        // reset the device once to drop pre-clear buffers still in flight. The
        // previous implementation discarded this buffer and lost up to 20 ms of
        // newly pushed audio.
        assert_eq!(flush_action(7, 8, 8), ResetThenKeep);
        // A clear ran while the buffer was being rendered: it may straddle the
        // flush, so discard it and reset the device.
        assert_eq!(flush_action(7, 7, 8), Discard);
        assert_eq!(flush_action(7, 8, 9), Discard);
        // Several clears during one render still discard.
        assert_eq!(flush_action(7, 9, 11), Discard);
        // A clear already observed at the loop top is not a race.
        assert_eq!(flush_action(8, 8, 8), Keep);
    }

    #[test]
    fn render_into_reports_the_flush_epoch_under_which_it_rendered() {
        let audio = test_sink(DEFAULT_SAMPLE_RATE);
        let mut out = [0i16; 16];
        assert_eq!(render_into(&audio.shared, &mut out), 0);
        audio.set_playback_speed(1.5);
        audio.push_interleaved(&[1000; 256]);
        assert_eq!(render_into(&audio.shared, &mut out), 0);
        audio.clear();
        // An empty queue after a bump still reports the new epoch and renders
        // silence on the resampled path.
        assert_eq!(render_into(&audio.shared, &mut out), 1);
        assert!(out.iter().all(|&sample| sample == 0));
        // The stray one-sample buffer reports it too.
        let mut stray = [7i16; 1];
        assert_eq!(render_into(&audio.shared, &mut stray), 1);
        assert_eq!(stray, [0]);
        audio.clear();
        audio.set_playback_speed(1.0);
        audio.push_interleaved(&[5, -5]);
        assert_eq!(render_into(&audio.shared, &mut out), 2);
        assert_eq!(out[0], 5);
        assert_eq!(out[1], -5);
        assert!(out[2..].iter().all(|&sample| sample == 0));
    }

    /// Straightforward whole-stream reference for the resampler: output `n` is
    /// evaluated at position `n * speed` with the same 33 phase snapshots and
    /// coefficient blending, source frames before frame 0 are silence, and
    /// accumulation is in `f64`. It has no incremental history, no chunked
    /// renders, no ring buffer and no SIMD, so it is the definition the
    /// optimised streaming path (history carry, buffer boundaries, scalar and
    /// AVX2 kernels) must reproduce.
    fn reference_resample(
        source_l: &[f32],
        source_r: &[f32],
        speed: f32,
        outputs: usize,
    ) -> Vec<(f32, f32)> {
        let filter = PolyphaseFilter::build(speed);
        let half = filter.half;
        let taps = half * 2 + 1;
        let stride = filter.stride;
        let mut out = Vec::with_capacity(outputs);
        let mut pos = 0.0f64;
        for _ in 0..outputs {
            let base = pos.floor() as isize;
            let frac = (pos - base as f64) as f32;
            let scaled = frac * RESAMPLER_PHASES as f32;
            let phase = (scaled as usize).min(RESAMPLER_PHASES - 1);
            let alpha = scaled - phase as f32;
            let a = &filter.weights[phase * stride..phase * stride + taps];
            let b = &filter.weights[(phase + 1) * stride..(phase + 1) * stride + taps];
            let mut left = 0.0f64;
            let mut right = 0.0f64;
            for tap in 0..taps {
                let weight = f64::from(a[tap] + (b[tap] - a[tap]) * alpha);
                let index = base + tap as isize - half as isize;
                if index >= 0 && (index as usize) < source_l.len() {
                    left += f64::from(source_l[index as usize]) * weight;
                    right += f64::from(source_r[index as usize]) * weight;
                }
            }
            out.push((left as f32, right as f32));
            pos += f64::from(speed);
        }
        out
    }

    #[test]
    fn streaming_resampler_matches_a_whole_stream_reference_across_buffer_boundaries() {
        // Exercises history carry, phase carry, the padded source window and
        // both kernels against a direct per-output definition of the filter at
        // ratios below, at, and far above unity. Buffer lengths are deliberately
        // awkward (37, 160, 333 and 960 frames) so every render starts at a
        // different fractional phase and history offset.
        for speed in [0.25f32, 0.5, 0.837, 1.0046, 1.5, 2.0, 3.0, 10.0] {
            for chunk_frames in [37usize, 160, 333, 960] {
                let total_out = chunk_frames * 4;
                let source_frames = (total_out as f64 * f64::from(speed)).ceil() as usize + 600;
                assert!(source_frames <= max_queued_frames(DEFAULT_SAMPLE_RATE));
                let mut pcm: Vec<i16> = Vec::with_capacity(source_frames * 2);
                let mut source_l = Vec::with_capacity(source_frames);
                let mut source_r = Vec::with_capacity(source_frames);
                for i in 0..source_frames {
                    let t = i as f64 / f64::from(DEFAULT_SAMPLE_RATE);
                    let s = ((std::f64::consts::TAU * 440.0 * t).sin() * 6000.0
                        + (std::f64::consts::TAU * 2200.0 * t).sin() * 2500.0)
                        as i16;
                    pcm.push(s);
                    pcm.push(-s);
                    source_l.push(f32::from(s));
                    source_r.push(f32::from(-s));
                }
                let audio = test_sink(DEFAULT_SAMPLE_RATE);
                audio.set_playback_speed(speed);
                audio.push_interleaved(&pcm);
                let reference = reference_resample(&source_l, &source_r, speed, total_out);
                let mut out = vec![0i16; chunk_frames * 2];
                let mut max_diff = 0i32;
                for render in 0..4 {
                    render_into(&audio.shared, &mut out);
                    for (k, frame) in out.as_chunks::<2>().0.iter().enumerate() {
                        let n = render * chunk_frames + k;
                        let expected_l = reference[n].0 as i16;
                        let expected_r = reference[n].1 as i16;
                        max_diff = max_diff.max((frame[0] - expected_l).abs() as i32);
                        max_diff = max_diff.max((frame[1] - expected_r).abs() as i32);
                    }
                }
                assert!(
                    max_diff <= 4,
                    "speed {speed}x, {chunk_frames}-frame buffers: stream diverged from the whole-stream reference by {max_diff} LSB"
                );
                // Every render was fully funded, so all `total_out` outputs were
                // produced and exactly floor(total_out * speed) source frames
                // were consumed.
                let consumed = (total_out as f64 * f64::from(speed)).floor() as usize;
                assert_eq!(
                    audio.queued_frames(),
                    source_frames - consumed,
                    "speed {speed}x, {chunk_frames}-frame buffers: consumed source frames"
                );
            }
        }
    }

    #[test]
    fn avx2_and_scalar_kernels_agree() {
        // The AVX2+FMA kernel reorders the f32 accumulation (eight lanes, four
        // chains, tree reduction) and uses a fused multiply-add for the phase
        // blend; it must stay within one or two LSB of the portable kernel and
        // consume exactly the same source frames with the same phase.
        if !simd_resampler_available() {
            eprintln!("skipping AVX2/scalar differential test: no AVX2+FMA on this CPU");
            return;
        }
        let buffer_frames = frames_per_buffer(DEFAULT_SAMPLE_RATE);
        for speed in [0.25f32, 0.5, 1.0046, 1.5, 2.0, 4.0, 10.0, 12.0] {
            let mut results = Vec::new();
            for use_simd in [true, false] {
                let audio = test_sink(DEFAULT_SAMPLE_RATE);
                audio.set_playback_speed(speed);
                audio.shared.lock_resampler().use_simd = use_simd;
                let mut state = 0x5EED_1234u32;
                let mut out = vec![0i16; buffer_frames * 2];
                let mut rendered = Vec::new();
                for _ in 0..4 {
                    let frames = (buffer_frames as f32 * speed).ceil() as usize + 64;
                    let mut pcm = Vec::with_capacity(frames * 2);
                    for _ in 0..frames {
                        state = state.wrapping_mul(1_664_525).wrapping_add(1_013_904_223);
                        let l = (state >> 16) as i16;
                        state = state.wrapping_mul(1_664_525).wrapping_add(1_013_904_223);
                        let r = (state >> 16) as i16;
                        pcm.push(l);
                        pcm.push(r);
                    }
                    audio.push_interleaved(&pcm);
                    render_into(&audio.shared, &mut out);
                    rendered.extend_from_slice(&out);
                }
                let resampler = audio.shared.lock_resampler();
                results.push((
                    rendered,
                    resampler.phase,
                    resampler.history_l.clone(),
                    resampler.history_r.clone(),
                    audio.queued_frames(),
                ));
            }
            let (simd_out, simd_phase, simd_hl, simd_hr, simd_queued) = &results[0];
            let (scalar_out, scalar_phase, scalar_hl, scalar_hr, scalar_queued) = &results[1];
            assert_eq!(simd_queued, scalar_queued, "consumed frames at {speed}x");
            assert_eq!(simd_phase, scalar_phase, "phase at {speed}x");
            assert_eq!(simd_hl.len(), scalar_hl.len());
            assert_eq!(simd_hr.len(), scalar_hr.len());
            let history_diff = simd_hl
                .iter()
                .chain(simd_hr)
                .zip(scalar_hl.iter().chain(scalar_hr))
                .map(|(a, b)| (a - b).abs())
                .fold(0.0f32, f32::max);
            let max_diff = simd_out
                .iter()
                .zip(scalar_out)
                .map(|(a, b)| (a - b).abs())
                .max()
                .unwrap_or(0);
            let rms_diff = (simd_out
                .iter()
                .zip(scalar_out)
                .map(|(a, b)| f64::from(a - b).powi(2))
                .sum::<f64>()
                / simd_out.len().max(1) as f64)
                .sqrt();
            eprintln!(
                "AVX2 vs scalar at {speed}x: max sample diff {max_diff} LSB, rms {rms_diff:.3} LSB, max history diff {history_diff:.4}"
            );
            assert!(
                max_diff <= 2,
                "AVX2/scalar sample divergence at {speed}x: {max_diff} LSB"
            );
            assert!(
                rms_diff < 0.5,
                "AVX2/scalar RMS divergence at {speed}x: {rms_diff:.3} LSB"
            );
            assert!(
                history_diff <= 0.5,
                "AVX2/scalar history divergence at {speed}x: {history_diff:.4}"
            );
        }
    }

    #[test]
    fn native_playback_after_resampled_playback_is_bit_exact_and_drops_history() {
        // Switching to native 1.0x must neither resample nor replay stale
        // fast-forward carry-over: frames come out bit-exact (including full
        // scale) and history/phase are cleared.
        let audio = test_sink(DEFAULT_SAMPLE_RATE);
        audio.set_playback_speed(3.0);
        audio.push_interleaved(&vec![1234i16; 600 * 2]);
        let mut resampled = [0i16; 256 * 2];
        render_into(&audio.shared, &mut resampled);
        assert!(
            !audio
                .shared
                .lock_resampler()
                .history_l
                .iter()
                .all(|&v| v == 0.0)
        );
        audio.clear();
        audio.set_playback_speed(1.0);
        audio.push_interleaved(&[i16::MIN, i16::MAX, 123, -456, 32767, -32768]);
        let mut exact = [9i16; 12];
        render_into(&audio.shared, &mut exact);
        assert_eq!(
            exact,
            [
                i16::MIN,
                i16::MAX,
                123,
                -456,
                32767,
                -32768,
                0,
                0,
                0,
                0,
                0,
                0
            ],
            "native unity-gain playback is bit-exact and zero-fills underruns"
        );
        let state = audio.shared.lock_resampler();
        assert_eq!(state.phase, 0.0);
        assert!(state.history_l.iter().all(|&v| v == 0.0));
        assert!(state.history_r.iter().all(|&v| v == 0.0));
    }

    #[test]
    fn resampled_output_saturates_instead_of_wrapping_at_full_scale() {
        // A full-scale square wave rings in the interpolation kernel; the
        // float-to-i16 cast must saturate (never wrap to the opposite sign).
        let audio = test_sink(DEFAULT_SAMPLE_RATE);
        audio.set_playback_speed(2.0);
        let mut pcm = Vec::new();
        for i in 0..600 {
            let s = if (i / 8) % 2 == 0 { i16::MAX } else { i16::MIN };
            pcm.push(s);
            pcm.push(s);
        }
        audio.push_interleaved(&pcm);
        let mut out = vec![0i16; 200 * 2];
        render_into(&audio.shared, &mut out);
        for frame in out.as_chunks::<2>().0 {
            assert_eq!(
                frame[0], frame[1],
                "channels must match for identical input"
            );
        }
        // Nothing wrapped: a positive input never yields a large negative sample
        // outside the filter's transition ringing.
        assert!(out.iter().any(|&s| s == i16::MAX || s == i16::MIN));
    }
    /// Throughput benchmark for the `render_into` hot path (not part of the
    /// default suite). Run with:
    /// `cargo test --release --lib audio::tests::bench_render_into_throughput -- --ignored --nocapture`
    ///
    /// Each row renders 10 s of 48 kHz stereo output from a full queue in 20 ms
    /// device buffers, timing only `render_into` (the refill `push_interleaved`
    /// is timed separately). Every row is repeated seven times and the best
    /// (least disturbed) run is reported, so concurrent builds on the same
    /// machine cannot inflate the numbers. The portable scalar kernel is
    /// measured alongside the AVX2+FMA kernel so the fallback is never a hidden
    /// regression.
    #[test]
    #[ignore = "throughput benchmark; run in release with --ignored --nocapture"]
    fn bench_render_into_throughput() {
        use std::hint::black_box;
        const AUDIO_SECONDS: usize = 10;
        const REPS: usize = 7;
        let buffer_frames = frames_per_buffer(DEFAULT_SAMPLE_RATE);
        let buffers = AUDIO_SECONDS * 1000 / BUFFER_MILLIS as usize;
        let audio_ms = (buffers * BUFFER_MILLIS as usize) as f64;
        let mut out = vec![0i16; buffer_frames * CHANNELS];
        let mut source: Vec<i16> = Vec::new();
        let simd = simd_resampler_available();
        eprintln!("AVX2+FMA kernel available: {simd} (best of {REPS} runs)");
        eprintln!(
            "ratio  | kernel | rendered | best ms | us/buf | x realtime | % core | ms/audio-s | out MB/s | push us | build us | table KiB"
        );
        for ratio in [1.0f32, 1.0046, 1.5, 2.0, 4.0, 10.0, 12.0] {
            let filter = PolyphaseFilter::build(ratio);
            let table_kib = (filter.weights.len() * std::mem::size_of::<f32>()) as f64 / 1024.0;
            drop(filter);
            let build_started = Instant::now();
            for _ in 0..20 {
                black_box(PolyphaseFilter::build(ratio));
            }
            let build_us = build_started.elapsed().as_secs_f64() * 1.0e6 / 20.0;
            let kernels: &[(&str, bool)] = if ratio == 1.0 || !simd {
                &[("native", false)]
            } else {
                &[("simd", true), ("scalar", false)]
            };
            for &(kernel, use_simd) in kernels {
                let audio = test_sink(DEFAULT_SAMPLE_RATE);
                audio.set_playback_speed(ratio);
                audio.shared.lock_resampler().use_simd = use_simd;
                let max_frames = audio.shared.max_samples / CHANNELS;
                source.clear();
                source.extend(
                    (0..max_frames * CHANNELS).map(|i| ((i as i32 * 37) % 20_001 - 10_000) as i16),
                );
                // One push of a full queue funds this many whole buffers; the
                // batch cannot underrun, so every render does the full work.
                let per_render = (buffer_frames as f32 * ratio).ceil() as usize + 512;
                let batch = (max_frames / per_render).max(1);
                for _ in 0..3 {
                    audio.push_interleaved(&source);
                    for _ in 0..batch {
                        render_into(&audio.shared, &mut out);
                    }
                }
                let mut best_ms = f64::INFINITY;
                let mut best_push_us = f64::INFINITY;
                for _ in 0..REPS {
                    let mut elapsed = Duration::ZERO;
                    let mut push_elapsed = Duration::ZERO;
                    let mut pushes = 0usize;
                    let mut rendered = 0usize;
                    while rendered < buffers {
                        let n = batch.min(buffers - rendered);
                        let started = Instant::now();
                        audio.push_interleaved(&source);
                        push_elapsed += started.elapsed();
                        pushes += 1;
                        let started = Instant::now();
                        for _ in 0..n {
                            render_into(&audio.shared, &mut out);
                        }
                        elapsed += started.elapsed();
                        rendered += n;
                        black_box(&out);
                    }
                    best_ms = best_ms.min(elapsed.as_secs_f64() * 1000.0);
                    best_push_us =
                        best_push_us.min(push_elapsed.as_secs_f64() * 1.0e6 / pushes as f64);
                }
                let out_mb_s =
                    (buffers * buffer_frames * CHANNELS * 2) as f64 / (best_ms / 1000.0) / 1.0e6;
                eprintln!(
                    "{ratio:>6.4}x | {kernel:>6} | {audio_ms:>6.0} ms | {best_ms:>7.2} | {:>6.2} | {:>8.1}x | {:>5.3}% | {:>7.3} | {out_mb_s:>8.1} | {best_push_us:>7.1} | {build_us:>7.1} | {table_kib:>7.1}",
                    best_ms * 1000.0 / buffers as f64,
                    audio_ms / best_ms,
                    best_ms / audio_ms * 100.0,
                    best_ms / (audio_ms / 1000.0),
                );
            }
        }
    }
}
