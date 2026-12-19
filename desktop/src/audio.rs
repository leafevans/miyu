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
/// Maximum amount of unplayed audio retained in the queue (500 ms).
const QUEUE_MILLIS: u32 = 500;
/// How long the audio thread sleeps between checks for completed buffers.
const THREAD_SLEEP_MS: u64 = 4;
/// Highest resampling factor accepted for playback (covers 10x fast-forward
/// plus the tiny display-lock correction).
const MAX_PLAYBACK_SPEED: f32 = 12.0;
/// Half-width, in source frames, of the windowed-sinc interpolation kernel.
/// 49 taps give a clean transition band while costing only ~10 M multiply-adds
/// per second on the audio thread.
const RESAMPLER_HALF_TAPS: usize = 24;
/// Number of taps in the interpolation kernel.
const RESAMPLER_TAPS: usize = RESAMPLER_HALF_TAPS * 2 + 1;
/// Polyphase table resolution for the fractional interpolation position.
const RESAMPLER_PHASES: usize = 32;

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
        let frames = ((sample_rate as usize * QUEUE_MILLIS as usize) / 1000).max(1);
        Shared {
            queue: Mutex::new(VecDeque::new()),
            max_samples: frames * CHANNELS,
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

/// Windowed-sinc low-pass interpolation kernel for one resampling ratio.
///
/// The table stores `RESAMPLER_PHASES + 1` phase snapshots (fractional
/// positions 0..=1) of a Blackman-windowed sinc low-pass whose cutoff is the
/// output Nyquist frequency divided by the playback ratio. Filtering the source
/// before decimating is what removes the aliasing ("crunchy", metallic) tones
/// plain linear interpolation produces at 2x..10x, while the window keeps the
/// kernel short enough for real-time use.
struct PolyphaseFilter {
    ratio: f32,
    /// `(RESAMPLER_PHASES + 1) * RESAMPLER_TAPS` weights; tap order is
    /// `k = -HALF_TAPS..=HALF_TAPS`, matching source frames `floor(pos) + k`.
    weights: Vec<f32>,
}

impl PolyphaseFilter {
    fn build(ratio: f32) -> PolyphaseFilter {
        let cutoff = 0.5 / ratio;
        let half = RESAMPLER_HALF_TAPS as f32;
        let mut weights = vec![0.0f32; (RESAMPLER_PHASES + 1) * RESAMPLER_TAPS];
        for phase in 0..=RESAMPLER_PHASES {
            let frac = phase as f32 / RESAMPLER_PHASES as f32;
            let base = phase * RESAMPLER_TAPS;
            let mut sum = 0.0f32;
            for k in -(RESAMPLER_HALF_TAPS as isize)..=(RESAMPLER_HALF_TAPS as isize) {
                // Interpolate at `i + frac` using source frame `i + k`.
                let x = frac - k as f32;
                let arg = 2.0 * cutoff * x;
                let sinc = if arg.abs() < 1.0e-7 {
                    1.0
                } else {
                    let a = std::f32::consts::PI * arg;
                    a.sin() / a
                };
                let u = x / half;
                let window = if u.abs() >= 1.0 {
                    0.0
                } else {
                    let a = std::f32::consts::PI * u;
                    0.42 + 0.5 * a.cos() + 0.08 * (2.0 * a).cos()
                };
                let weight = sinc * window;
                weights[base + (k + RESAMPLER_HALF_TAPS as isize) as usize] = weight;
                sum += weight;
            }
            if sum.abs() > 1.0e-6 {
                for weight in &mut weights[base..base + RESAMPLER_TAPS] {
                    *weight /= sum;
                }
            }
        }
        PolyphaseFilter { ratio, weights }
    }

    /// Blend the two nearest phase snapshots into `out`. Linear interpolation of
    /// the *filter coefficients* (not of the audio) keeps the table small while
    /// still giving smooth, accurate fractional positions.
    fn weights_for(&self, frac: f32, out: &mut [f32; RESAMPLER_TAPS]) {
        let scaled = frac.clamp(0.0, 1.0) * RESAMPLER_PHASES as f32;
        let phase = (scaled.floor() as usize).min(RESAMPLER_PHASES - 1);
        let alpha = scaled - phase as f32;
        let a = &self.weights[phase * RESAMPLER_TAPS..(phase + 1) * RESAMPLER_TAPS];
        let b = &self.weights[(phase + 1) * RESAMPLER_TAPS..(phase + 2) * RESAMPLER_TAPS];
        for (index, weight) in out.iter_mut().enumerate() {
            *weight = a[index] + (b[index] - a[index]) * alpha;
        }
    }
}

/// Resampler state carried between rendered device buffers.
struct ResamplerState {
    /// Last `RESAMPLER_HALF_TAPS` source frames before the queue head, interleaved
    /// stereo `f32`. Kept so every output can see the left half of its kernel
    /// even after those samples have left the queue.
    history: Vec<f32>,
    /// Fractional source-frame position of the next output, relative to the
    /// queue head (always in `0.0..1.0`).
    phase: f32,
    /// Kernel for the current playback ratio; rebuilt when the ratio changes.
    filter: Option<PolyphaseFilter>,
    /// Scratch buffer for history + queue conversion, reused across buffers.
    combined: Vec<f32>,
}

impl ResamplerState {
    fn new() -> ResamplerState {
        ResamplerState {
            history: vec![0.0; RESAMPLER_HALF_TAPS * CHANNELS],
            phase: 0.0,
            filter: None,
            combined: Vec::new(),
        }
    }

    fn ensure_filter(&mut self, ratio: f32) {
        let stale = self
            .filter
            .as_ref()
            .is_none_or(|filter| (filter.ratio - ratio).abs() > 1.0e-4);
        if stale {
            self.filter = Some(PolyphaseFilter::build(ratio));
        }
    }

    /// Forget any carry-over audio. Called on `clear()` and whenever playback
    /// returns to the bit-exact 1.0 path.
    fn reset(&mut self) {
        self.history.fill(0.0);
        self.phase = 0.0;
    }
}

/// Fill `out` with interleaved stereo samples from the shared queue, applying
/// volume/mute, and zero-fill whatever the queue cannot supply.
fn render_into(shared: &Shared, out: &mut [i16]) {
    let muted = shared.muted.load(Ordering::Relaxed);
    let gain = if muted {
        0.0f32
    } else {
        f32::from_bits(shared.volume.load(Ordering::Relaxed))
    };
    let requested = f32::from_bits(shared.playback_speed.load(Ordering::Relaxed));
    let speed = if requested.is_finite() && requested > 1.0 {
        requested.min(MAX_PLAYBACK_SPEED)
    } else {
        1.0
    };
    let mut queue = shared.lock_queue();
    if speed <= 1.0 {
        // Normal playback stays bit-exact; any state from an earlier resampled
        // stretch is discarded so stale history can never replay.
        shared.lock_resampler().reset();
        // Only consume complete stereo frames so channel alignment can never drift.
        let take = queue.len().min(out.len()) & !1;
        for (dst, src) in out[..take].iter_mut().zip(queue.drain(..take)) {
            *dst = apply_gain(src, gain);
        }
        for dst in &mut out[take..] {
            *dst = 0;
        }
        return;
    }

    // Fast-forward playback: resample the source at `speed` frames per output
    // frame with a band-limited kernel so music and effects follow emulation
    // speed cleanly, without the aliasing of naive linear interpolation.
    let available = queue.len() / CHANNELS;
    let mut resampler = shared.lock_resampler();
    resampler.ensure_filter(speed);
    let mut combined = std::mem::take(&mut resampler.combined);
    combined.clear();
    combined.reserve((RESAMPLER_HALF_TAPS + available) * CHANNELS);
    combined.extend_from_slice(&resampler.history);
    combined.extend(
        queue
            .iter()
            .take(available * CHANNELS)
            .map(|&s| f32::from(s)),
    );

    let mut produced = 0usize;
    let total_out = out.len() / CHANNELS;
    let mut pos = resampler.phase;
    if !pos.is_finite() || !(0.0..1.0).contains(&pos) {
        pos = 0.0;
    }
    let mut weights = [0.0f32; RESAMPLER_TAPS];
    {
        let filter = resampler
            .filter
            .as_ref()
            .expect("filter is built immediately above");
        let history = RESAMPLER_HALF_TAPS as isize;
        while produced < total_out {
            let relative = pos as usize;
            // The right half of the kernel needs HALF_TAPS future samples.
            if relative + RESAMPLER_HALF_TAPS >= available {
                break;
            }
            let frac = pos - relative as f32;
            filter.weights_for(frac, &mut weights);
            // `combined` starts with HALF_TAPS history frames, so the frame at
            // queue index `relative` lives at `history + relative`.
            let first =
                (history + relative as isize - RESAMPLER_HALF_TAPS as isize) as usize * CHANNELS;
            let mut left = 0.0f32;
            let mut right = 0.0f32;
            for (tap, weight) in weights.iter().enumerate() {
                let index = first + tap * CHANNELS;
                left += combined[index] * weight;
                right += combined[index + 1] * weight;
            }
            out[produced * CHANNELS] = apply_gain_f32(left, gain);
            out[produced * CHANNELS + 1] = apply_gain_f32(right, gain);
            produced += 1;
            pos += speed;
        }
    }

    let consumed = (pos as usize).min(available);
    // The history for the next call is the HALF_TAPS frames immediately before
    // the new queue head. In `combined`, the new head is at frame HALF_TAPS +
    // consumed, so those frames are combined[consumed .. consumed + HALF_TAPS].
    let history_start = consumed * CHANNELS;
    let history_end = history_start + RESAMPLER_HALF_TAPS * CHANNELS;
    resampler
        .history
        .copy_from_slice(&combined[history_start..history_end]);
    resampler.phase = pos - consumed as f32;
    resampler.combined = combined;
    queue.drain(..consumed * CHANNELS);
    for dst in &mut out[produced * CHANNELS..] {
        *dst = 0;
    }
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

/// WinMM (`waveOut`) backend, compiled only on Windows.
#[cfg(windows)]
mod backend {
    use std::ffi::c_void;
    use std::sync::Arc;
    use std::sync::atomic::Ordering;
    use std::sync::mpsc::SyncSender;
    use std::thread::JoinHandle;
    use std::time::Duration;

    use super::{BUFFER_COUNT, BUFFER_MILLIS, CHANNELS, Shared, THREAD_SLEEP_MS, render_into};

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
        let frames_per_buffer = ((rate as usize * BUFFER_MILLIS as usize) / 1000).max(16);
        let samples_per_buffer = frames_per_buffer * CHANNELS;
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
        if ready.send(Ok(())).is_err() {
            // The constructor went away; `device` cleans up on drop.
            shared.running.store(false, Ordering::Release);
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
                render_into(&shared, &mut device.buffers[index]);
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
        shared.running.store(false, Ordering::Release);
        // `device` is dropped here: reset, unprepare every header, close waveOut.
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
    /// `1.0` is normal bit-exact playback; any value above it (including the
    /// ~1.0046 panel-lock correction, fast-forward 2.0..=10.0 and its
    /// correction) resamples faster so music and effects follow the actual
    /// emulation rate instead of accumulating in the queue. Lower or non-finite
    /// values clamp to `1.0`; the maximum is [`MAX_PLAYBACK_SPEED`] (12.0).
    /// Takes effect on the next rendered device buffer.
    pub fn set_playback_speed(&self, speed: f32) {
        let speed = if speed.is_finite() {
            speed.clamp(1.0, MAX_PLAYBACK_SPEED)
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
        }
        self.shared.flush_epoch.fetch_add(1, Ordering::AcqRel);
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
        assert_eq!(
            max, DEFAULT_SAMPLE_RATE as usize,
            "0.5 s of stereo samples at 48 kHz"
        );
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
        let deadline = Instant::now() + Duration::from_millis(2_000);
        while audio.queued_frames() > 0 && Instant::now() < deadline {
            std::thread::sleep(Duration::from_millis(10));
        }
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
        let deadline = Instant::now() + Duration::from_millis(2_000);
        while audio.queued_frames() > 0 && Instant::now() < deadline {
            std::thread::sleep(Duration::from_millis(10));
        }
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
            elapsed < Duration::from_secs(2),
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
            DEFAULT_SAMPLE_RATE as usize / 2,
            "sink queue is bounded to 0.5 s"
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
        for frame in first.chunks_exact(2).skip(40) {
            assert!((frame[0] - 1000).abs() <= 2, "left {}", frame[0]);
            assert!((frame[1] + 1000).abs() <= 2, "right {}", frame[1]);
        }
        // 120 output frames at 1.5x consume 180 source frames.
        assert_eq!(audio.queued_frames(), 220);
        {
            let state = audio.shared.lock_resampler();
            assert_eq!(state.phase, 0.0);
            assert!(
                state
                    .history
                    .chunks_exact(2)
                    .all(|frame| frame[0] == 1000.0 && frame[1] == -1000.0),
                "the tail of the consumed source becomes the filter history"
            );
        }
        // The remainder is resumed from the carried phase, not from position 0.
        let mut more = vec![0i16; 40 * 2];
        render_into(&audio.shared, &mut more);
        for frame in more.chunks_exact(2) {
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
        assert!(state.history.iter().all(|&sample| sample == 0.0));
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
    fn playback_speed_clamps_and_applies_volume_mute() {
        let audio = test_sink(DEFAULT_SAMPLE_RATE);
        // Values below 1 and non-finite speeds fall back to normal (1.0) playback.
        for speed in [0.5f32, 0.0, -2.0, f32::NAN, f32::INFINITY] {
            audio.set_playback_speed(speed);
            audio.push_interleaved(&[1000, -1000, 2000, -2000]);
            let mut out = [0i16; 4];
            render_into(&audio.shared, &mut out);
            assert_eq!(out, [1000, -1000, 2000, -2000], "speed {speed}");
        }
        // Gain and mute still apply to the band-limited output. Use a long DC
        // input so the filter's start-up transient is outside the checked span.
        audio.set_playback_speed(2.0);
        audio.set_volume(0.5);
        let source: Vec<i16> = (0..300).flat_map(|_| [1000, -1000]).collect();
        audio.push_interleaved(&source);
        let mut out = vec![0i16; 100 * 2];
        render_into(&audio.shared, &mut out);
        for frame in out.chunks_exact(2).skip(40) {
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
}
