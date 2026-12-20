// SPDX-License-Identifier: MPL-2.0
//! The player worker: emulation, audio and Win32 input on a background thread.
//!
//! CPUI redraws on its own event loop at the display refresh rate, so the handheld is
//! stepped by a dedicated worker thread paced at 60 Hz (see [`crate::pacing`]). The worker
//! owns the [`Session`] and the [`AudioOutput`]; it publishes the newest RGBA frame and
//! stats through [`Shared`], and the CPUI `App::ui`/`App::paint` pair only copies the newest
//! frame and blits it with `Frame::pixels_scaled`. Keeping audio on the worker means the
//! sound queue is still fed when a CPUI frame takes long or the window is occluded.
//!
//! The split is deliberately the same shape the GPUI player uses: emulation + audio on
//! one clock, a UI clock that only consumes the latest frame and forwards hotkeys.

use std::sync::atomic::{AtomicBool, AtomicU32, AtomicU64, Ordering};
use std::sync::{Arc, Mutex, MutexGuard};
use std::thread::{self, JoinHandle};
use std::time::{Duration, Instant};

use crate::audio::AudioOutput;
use crate::input::{self, HotkeyState};
use crate::pacing::{self, FRAME_DURATION, TICK_INTERVAL};
use crate::runtime::{STATE_SLOTS, Session};
use crate::settings::{KeyMap, Settings};

/// A complete RGBA frame published by the worker (non-premultiplied, top-down).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct FrameData {
    /// Monotonic frame number; the CPUI `custom_area` revision follows it.
    pub seq: u64,
    pub width: u32,
    pub height: u32,
    /// `width * height * 4` bytes, R, G, B, A.
    pub rgba: Vec<u8>,
}

/// Commands the UI sends to the worker thread (reset, quick-save slots, live audio changes).
#[derive(Clone, Copy, Debug, PartialEq)]
pub enum WorkerCommand {
    /// Reset the machine (keeps ROM, battery, RTC and attached host devices).
    Reset,
    /// Save the current machine to quick-save slot 1..=3.
    SaveSlot(u8),
    /// Restore quick-save slot 1..=3.
    LoadSlot(u8),
    /// Apply volume / mute / audio-enabled changes live.
    ApplyAudio {
        enabled: bool,
        volume: f32,
        muted: bool,
    },
}

/// Outcome of one [`WorkerCommand`], drained by `App::poll_worker_results`.
#[derive(Clone, Debug, PartialEq)]
pub struct CommandResult {
    pub command: WorkerCommand,
    pub result: Result<(), String>,
    /// Slot timestamp (Unix seconds) after a successful `SaveSlot` / `LoadSlot`.
    pub saved_at: Option<u64>,
}

/// Quick-save slots exposed to the UI (1-based, matching `runtime::Session`).
pub const SLOT_COUNT: usize = STATE_SLOTS;

/// State shared by the CPUI UI thread and the player worker.
///
/// Atomics carry the control flags, hotkey action counters and stats; mutexes guard the
/// newest published frame, the worker command/result queues, slot timestamps and the
/// rarely-written error strings. The UI never blocks on the worker for longer than one
/// frame copy (`width * height * 4`, ~92 KB for 160x144).
pub struct Shared {
    frame: Mutex<Option<FrameData>>,
    paused: AtomicBool,
    fast_forward: AtomicBool,
    quit: AtomicBool,
    esc_seq: AtomicU32,
    fullscreen_seq: AtomicU32,
    overlay_seq: AtomicU32,
    fast_forward_speed: AtomicU32,
    commands: Mutex<Vec<WorkerCommand>>,
    results: Mutex<Vec<CommandResult>>,
    keymap_update: Mutex<Option<KeyMap>>,
    slots: Mutex<[Option<u64>; SLOT_COUNT]>,
    slots_seq: AtomicU32,
    measured_fps: AtomicU64,
    work_ms: AtomicU64,
    emu_ms: AtomicU64,
    frames: AtomicU64,
    audio_queue: AtomicU64,
    audio_ok: AtomicBool,
    overlay_visible: AtomicBool,
    fatal: Mutex<Option<String>>,
    audio_error: Mutex<Option<String>>,
}

fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
}

fn store_f32(slot: &AtomicU64, value: f32) {
    slot.store(f64::from(value).to_bits(), Ordering::Relaxed);
}

fn load_f32(slot: &AtomicU64) -> f32 {
    f64::from_bits(slot.load(Ordering::Relaxed)) as f32
}

impl Shared {
    /// A fresh shared state: unpaused, normal speed, no frame yet.
    pub fn new() -> Shared {
        Shared {
            frame: Mutex::new(None),
            paused: AtomicBool::new(false),
            fast_forward: AtomicBool::new(false),
            quit: AtomicBool::new(false),
            esc_seq: AtomicU32::new(0),
            fullscreen_seq: AtomicU32::new(0),
            overlay_seq: AtomicU32::new(0),
            fast_forward_speed: AtomicU32::new(3),
            commands: Mutex::new(Vec::new()),
            results: Mutex::new(Vec::new()),
            keymap_update: Mutex::new(None),
            slots: Mutex::new([None; SLOT_COUNT]),
            slots_seq: AtomicU32::new(0),
            measured_fps: AtomicU64::new(0.0f64.to_bits()),
            work_ms: AtomicU64::new(0.0f64.to_bits()),
            emu_ms: AtomicU64::new(0.0f64.to_bits()),
            frames: AtomicU64::new(0),
            audio_queue: AtomicU64::new(0),
            audio_ok: AtomicBool::new(false),
            overlay_visible: AtomicBool::new(false),
            fatal: Mutex::new(None),
            audio_error: Mutex::new(None),
        }
    }

    // ---- control ---------------------------------------------------------------------

    /// Flips pause and returns the new paused state. Safe from either thread.
    pub fn toggle_pause(&self) -> bool {
        !self.paused.fetch_xor(true, Ordering::AcqRel)
    }

    pub fn set_paused(&self, paused: bool) {
        self.paused.store(paused, Ordering::Release);
    }

    pub fn is_paused(&self) -> bool {
        self.paused.load(Ordering::Acquire)
    }

    /// Flips the latched fast-forward toggle and returns the new state (Tab-hold is separate).
    pub fn toggle_fast_forward(&self) -> bool {
        !self.fast_forward.fetch_xor(true, Ordering::AcqRel)
    }

    pub fn set_fast_forward(&self, on: bool) {
        self.fast_forward.store(on, Ordering::Release);
    }

    pub fn is_fast_forward(&self) -> bool {
        self.fast_forward.load(Ordering::Acquire)
    }

    /// Ask the worker to stop; it finishes its current tick, drops audio and saves the battery.
    pub fn request_quit(&self) {
        self.quit.store(true, Ordering::Release);
    }

    pub fn is_quit(&self) -> bool {
        self.quit.load(Ordering::Acquire)
    }

    /// Hotkey action counters: the worker bumps each on a key-down edge; the UI consumes
    /// them from `App::ui`, where window and overlay state live.
    pub fn request_esc(&self) {
        self.esc_seq.fetch_add(1, Ordering::AcqRel);
    }

    pub fn request_fullscreen(&self) {
        self.fullscreen_seq.fetch_add(1, Ordering::AcqRel);
    }

    pub fn request_overlay_toggle(&self) {
        self.overlay_seq.fetch_add(1, Ordering::AcqRel);
    }

    pub fn esc_seq(&self) -> u32 {
        self.esc_seq.load(Ordering::Acquire)
    }

    pub fn fullscreen_seq(&self) -> u32 {
        self.fullscreen_seq.load(Ordering::Acquire)
    }

    pub fn overlay_seq(&self) -> u32 {
        self.overlay_seq.load(Ordering::Acquire)
    }

    // ---- worker commands ---------------------------------------------------------------

    /// Queues a command for the worker; it runs on the next tick (even while paused).
    pub fn push_command(&self, command: WorkerCommand) {
        lock(&self.commands).push(command);
    }

    /// Worker side: takes every queued command.
    pub fn take_commands(&self) -> Vec<WorkerCommand> {
        std::mem::take(&mut *lock(&self.commands))
    }

    /// UI side: drains outcomes of commands the worker ran since the last call.
    pub fn take_command_results(&self) -> Vec<CommandResult> {
        std::mem::take(&mut *lock(&self.results))
    }

    /// Worker/test helper: publishes one command outcome for the UI to drain.
    pub fn push_command_result(&self, outcome: CommandResult) {
        lock(&self.results).push(outcome);
    }

    pub fn request_reset(&self) {
        self.push_command(WorkerCommand::Reset);
    }

    pub fn request_save_slot(&self, slot: u8) {
        self.push_command(WorkerCommand::SaveSlot(slot));
    }

    pub fn request_load_slot(&self, slot: u8) {
        self.push_command(WorkerCommand::LoadSlot(slot));
    }

    /// Applies audio settings live (opens/closes the device as needed).
    pub fn apply_audio(&self, enabled: bool, volume: f32, muted: bool) {
        self.push_command(WorkerCommand::ApplyAudio {
            enabled,
            volume,
            muted,
        });
    }

    /// Queues a keymap for the worker to adopt on its next tick (Settings/rebind live update).
    pub fn set_keymap(&self, keymap: KeyMap) {
        *lock(&self.keymap_update) = Some(keymap);
    }

    /// Worker side: takes a pending keymap update, keeping only the newest.
    pub fn take_keymap_update(&self) -> Option<KeyMap> {
        lock(&self.keymap_update).take()
    }

    /// Configured fast-forward multiplier read by the worker each tick (clamped 2..=10).
    pub fn set_fast_forward_speed(&self, speed: u32) {
        self.fast_forward_speed.store(
            speed.clamp(
                pacing::MIN_FAST_FORWARD_SPEED,
                pacing::MAX_FAST_FORWARD_SPEED,
            ),
            Ordering::Release,
        );
    }

    pub fn fast_forward_speed(&self) -> u32 {
        self.fast_forward_speed.load(Ordering::Acquire)
    }

    // ---- quick-save slots ---------------------------------------------------------------

    /// Unix timestamp of quick-save `slot` (1..=3), or `None` when empty/unknown.
    pub fn slot_saved_at(&self, slot: u8) -> Option<u64> {
        if slot == 0 || usize::from(slot) > SLOT_COUNT {
            return None;
        }
        lock(&self.slots)[usize::from(slot) - 1]
    }

    /// All slot timestamps, 1..=3 in order.
    pub fn slot_snapshot(&self) -> [Option<u64>; SLOT_COUNT] {
        *lock(&self.slots)
    }

    /// Bumped whenever a slot timestamp changes, so a view can cache the snapshot.
    pub fn slots_seq(&self) -> u32 {
        self.slots_seq.load(Ordering::Acquire)
    }

    /// Worker side: records a slot timestamp and wakes anyone polling [`Shared::slots_seq`].
    pub fn set_slot_saved_at(&self, slot: u8, at: Option<u64>) {
        if slot == 0 || usize::from(slot) > SLOT_COUNT {
            return;
        }
        lock(&self.slots)[usize::from(slot) - 1] = at;
        self.slots_seq.fetch_add(1, Ordering::AcqRel);
    }

    // ---- frames ----------------------------------------------------------------------

    /// Replaces the newest frame and returns its sequence plus the previously published
    /// buffer so the worker can reuse it as scratch (two buffers, no steady-state alloc).
    fn publish(&self, width: u32, height: u32, rgba: Vec<u8>) -> (u64, Vec<u8>) {
        let mut frame = lock(&self.frame);
        let seq = frame.as_ref().map_or(0, |f| f.seq) + 1;
        let old = frame.replace(FrameData {
            seq,
            width,
            height,
            rgba,
        });
        (seq, old.map_or_else(Vec::new, |f| f.rgba))
    }

    /// Test/headless helper: publish `rgba` as the newest frame and return its sequence.
    pub fn publish_frame(&self, width: u32, height: u32, rgba: Vec<u8>) -> u64 {
        self.publish(width, height, rgba).0
    }

    /// Copies the newest frame into `out` when its sequence is newer than `after_seq`.
    /// Returns `(seq, width, height)`. Reuses `out`'s allocation.
    pub fn copy_newer_frame(&self, after_seq: u64, out: &mut Vec<u8>) -> Option<(u64, u32, u32)> {
        let frame = lock(&self.frame);
        let f = frame.as_ref()?;
        if f.seq <= after_seq {
            return None;
        }
        out.clear();
        out.extend_from_slice(&f.rgba);
        Some((f.seq, f.width, f.height))
    }

    /// Sequence of the newest published frame, 0 when none has been published yet.
    pub fn latest_seq(&self) -> u64 {
        lock(&self.frame).as_ref().map_or(0, |f| f.seq)
    }

    // ---- stats -----------------------------------------------------------------------

    pub fn set_fps(&self, fps: f32) {
        store_f32(&self.measured_fps, fps);
    }

    /// Emulated frames per wall-clock second, measured over the last 0.5 s window (0 while
    /// paused or before the first window completes).
    pub fn measured_fps(&self) -> f32 {
        load_f32(&self.measured_fps)
    }

    /// Emulation + PCM drain + BGR555→RGBA conversion per emulated frame, EMA.
    pub fn work_ms(&self) -> f32 {
        load_f32(&self.work_ms)
    }

    /// `Session::run_frame` alone per emulated frame, EMA.
    pub fn emu_ms(&self) -> f32 {
        load_f32(&self.emu_ms)
    }

    pub fn frames(&self) -> u64 {
        self.frames.load(Ordering::Relaxed)
    }

    /// Stereo frames waiting in the audio queue, sampled each worker tick.
    pub fn audio_queue(&self) -> u64 {
        self.audio_queue.load(Ordering::Relaxed)
    }

    pub fn audio_ok(&self) -> bool {
        self.audio_ok.load(Ordering::Acquire)
    }

    pub fn audio_error(&self) -> Option<String> {
        lock(&self.audio_error).clone()
    }

    pub(crate) fn set_audio_status(&self, ok: bool, error: Option<String>) {
        self.audio_ok.store(ok, Ordering::Release);
        *lock(&self.audio_error) = error;
    }

    /// A fatal worker error (core `run_frame`/frame conversion failure), if any.
    pub fn fatal(&self) -> Option<String> {
        lock(&self.fatal).clone()
    }

    pub(crate) fn set_fatal(&self, message: String) {
        let mut slot = lock(&self.fatal);
        if slot.is_none() {
            *slot = Some(message);
        }
    }

    /// Informational: whether the overlay was visible on the last UI frame.
    pub fn overlay_visible(&self) -> bool {
        self.overlay_visible.load(Ordering::Relaxed)
    }

    pub fn set_overlay_visible(&self, visible: bool) {
        self.overlay_visible.store(visible, Ordering::Relaxed);
    }
}

impl Default for Shared {
    fn default() -> Self {
        Shared::new()
    }
}

/// What the worker needs from the settings (snapshot at spawn).
#[derive(Clone, Debug, PartialEq)]
pub struct PlayerConfig {
    pub volume: f32,
    pub muted: bool,
    pub audio_enabled: bool,
    pub fast_forward_speed: u32,
}

impl PlayerConfig {
    pub fn from_settings(settings: &Settings) -> PlayerConfig {
        PlayerConfig {
            volume: settings.volume,
            muted: settings.muted,
            audio_enabled: settings.audio_enabled,
            fast_forward_speed: settings.fast_forward_speed,
        }
    }
}

impl Default for PlayerConfig {
    fn default() -> Self {
        PlayerConfig::from_settings(&Settings::default())
    }
}

/// Handle to the running player worker. Dropping it asks the worker to stop and joins it;
/// the worker drops the [`Session`], which writes the battery save back to `<rom>.sav`.
pub struct PlayerHandle {
    shared: Arc<Shared>,
    join: Option<JoinHandle<()>>,
}

impl PlayerHandle {
    /// Starts the worker for an opened [`Session`]. `shared` must be the one the UI reads.
    pub fn spawn(
        session: Session,
        config: PlayerConfig,
        keymap: KeyMap,
        shared: Arc<Shared>,
    ) -> PlayerHandle {
        let worker_shared = Arc::clone(&shared);
        let join = thread::Builder::new()
            .name("miyu-player".to_string())
            .spawn(move || worker(session, config, keymap, worker_shared))
            .ok();
        PlayerHandle { shared, join }
    }

    pub fn shared(&self) -> &Arc<Shared> {
        &self.shared
    }

    /// Whether the worker thread has exited (normally after a quit request, or after a fatal
    /// error recorded in [`Shared::fatal`]).
    pub fn is_finished(&self) -> bool {
        self.join.as_ref().is_none_or(JoinHandle::is_finished)
    }
}

impl Drop for PlayerHandle {
    fn drop(&mut self) {
        self.shared.request_quit();
        if let Some(join) = self.join.take() {
            let _ = join.join();
        }
    }
}

/// Converts `B`, `G`, `R`, `A` quads in place to `R`, `G`, `B`, `A`:
/// `runtime::Session::frame_bgra` produces BGRA for the GPUI image path, while CPUI's
/// `Frame::pixels_scaled` expects non-premultiplied RGBA. 160x144 = 23,040 pixels, so the
/// swap is a sub-0.05 ms pass; a dedicated BGR555→RGBA reader is the next optimisation.
pub fn bgra_to_rgba_in_place(buffer: &mut [u8]) {
    for px in buffer.as_chunks_mut::<4>().0 {
        px.swap(0, 2);
    }
}

#[cfg(windows)]
#[link(name = "winmm")]
unsafe extern "system" {
    fn timeBeginPeriod(u_period: u32) -> u32;
    fn timeEndPeriod(u_period: u32) -> u32;
}

/// Raises the system timer resolution to 1 ms while the worker runs, so `sleep` and the
/// audio backend's 1 ms poll are not rounded up to the default ~15.6 ms tick. Released on
/// drop (including panics during unwind).
struct TimerResolution;

impl TimerResolution {
    fn acquire() -> TimerResolution {
        #[cfg(windows)]
        {
            // SAFETY: timeBeginPeriod(1) only changes the timer resolution; paired with
            // timeEndPeriod(1) in Drop.
            unsafe {
                timeBeginPeriod(1);
            }
        }
        TimerResolution
    }
}

impl Drop for TimerResolution {
    fn drop(&mut self) {
        #[cfg(windows)]
        {
            // SAFETY: matches the timeBeginPeriod(1) in acquire.
            unsafe {
                timeEndPeriod(1);
            }
        }
    }
}

fn tick_interval() -> Duration {
    Duration::from_secs_f32(TICK_INTERVAL)
}

/// Sleeps until `deadline` with a short spin at the end: `sleep` alone is rounded up to the
/// timer tick, which would add jitter to the 60 Hz worker cadence.
fn sleep_until(deadline: Instant) {
    loop {
        let now = Instant::now();
        if now >= deadline {
            return;
        }
        let remaining = deadline - now;
        if remaining > Duration::from_millis(3) {
            thread::sleep(remaining - Duration::from_millis(2));
        } else if remaining > Duration::from_micros(400) {
            thread::sleep(remaining - Duration::from_micros(200));
        } else {
            std::hint::spin_loop();
        }
    }
}

/// Advances the tick deadline by one interval and waits for it. A worker that fell more
/// than one tick behind skips the backlog instead of firing a burst of empty ticks.
fn pace(next_tick: &mut Instant) {
    let interval = tick_interval();
    *next_tick += interval;
    let now = Instant::now();
    if *next_tick + interval < now {
        *next_tick = now + interval;
    }
    sleep_until(*next_tick);
}

fn worker(mut session: Session, config: PlayerConfig, keymap: KeyMap, shared: Arc<Shared>) {
    let _timer = TimerResolution::acquire();
    let mut keymap = keymap;
    let mut resolved = input::resolve_keymap(&keymap);
    let mut audio = if config.audio_enabled {
        let out = AudioOutput::new();
        out.set_volume(config.volume);
        out.set_muted(config.muted);
        if out.available() {
            shared.set_audio_status(true, None);
        } else {
            let message = out
                .error()
                .unwrap_or_else(|| "audio output unavailable".to_string());
            eprintln!("miyu-desktop: audio unavailable ({message}); continuing silent");
            shared.set_audio_status(false, Some(message));
        }
        Some(out)
    } else {
        shared.set_audio_status(false, None);
        None
    };
    let audio_live =
        |audio: &Option<AudioOutput>| audio.as_ref().is_some_and(AudioOutput::available);
    shared.set_fast_forward_speed(config.fast_forward_speed);
    for slot in 1..=SLOT_COUNT {
        shared.set_slot_saved_at(slot as u8, session.saved_at(slot));
    }

    let mut prev_hot = HotkeyState::default();
    let mut last_tick = Instant::now();
    let mut next_tick = last_tick + tick_interval();
    let mut accumulator = 0.0f32;
    let mut was_paused = false;
    let mut last_keys: Option<u16> = None;
    let mut bgra: Vec<u8> = Vec::new();
    let mut pcm: Vec<i16> = Vec::new();
    let mut window_start = Instant::now();
    let mut window_frames = 0u64;
    let mut measured_fps = 0.0f32;
    let mut prev_fast_forward = false;
    let mut prev_speed = 1.0f32;
    let mut work_ema = 0.0f32;
    let mut emu_ema = 0.0f32;
    let mut total_frames = 0u64;

    while !shared.is_quit() {
        let now = Instant::now();

        // A remap from the Settings view applies on the next tick without restarting the core.
        if let Some(updated) = shared.take_keymap_update() {
            keymap = updated;
            resolved = input::resolve_keymap(&keymap);
        }

        // ---- hotkeys: edges of Win32 async key state, sampled every tick -----------------
        let hot = input::poll_hotkeys();
        let edge = |now_on: bool, before: bool| now_on && !before;
        if edge(hot.esc, prev_hot.esc) {
            shared.request_esc();
        }
        if edge(hot.fullscreen, prev_hot.fullscreen) && keymap.mask_for("f11").is_none() {
            shared.request_fullscreen();
        }
        if edge(hot.overlay, prev_hot.overlay) && keymap.mask_for("o").is_none() {
            shared.request_overlay_toggle();
        }
        if edge(hot.pause, prev_hot.pause) && keymap.mask_for("space").is_none() {
            shared.toggle_pause();
        }
        if edge(hot.fast_forward, prev_hot.fast_forward) && keymap.mask_for("f").is_none() {
            shared.toggle_fast_forward();
        }
        let tab_held = hot.tab && keymap.mask_for("tab").is_none();
        prev_hot = hot;

        // ---- commands from the UI (reset, quick-save slots, live audio changes) -------------
        let commands = shared.take_commands();
        if !commands.is_empty() {
            let mut outcomes = Vec::with_capacity(commands.len());
            for command in commands {
                let mut saved_at = None;
                let result = match command {
                    WorkerCommand::Reset => {
                        let result = session.reset();
                        if result.is_ok() {
                            session.set_keys(0);
                            last_keys = Some(0);
                            if let Some(a) = &audio {
                                a.clear();
                            }
                            accumulator = 0.0;
                            measured_fps = 0.0;
                            window_start = now;
                            window_frames = 0;
                            last_tick = now;
                            shared.set_fps(0.0);
                        }
                        result
                    }
                    WorkerCommand::SaveSlot(slot) => {
                        let slot = slot.clamp(1, SLOT_COUNT as u8);
                        match session.save_state(slot as usize) {
                            Ok(ts) => {
                                saved_at = Some(ts);
                                shared.set_slot_saved_at(slot, Some(ts));
                                Ok(())
                            }
                            Err(err) => Err(err),
                        }
                    }
                    WorkerCommand::LoadSlot(slot) => {
                        let slot = slot.clamp(1, SLOT_COUNT as u8);
                        match session.load_state(slot as usize) {
                            Ok(()) => {
                                saved_at = session.saved_at(slot as usize);
                                shared.set_slot_saved_at(slot, saved_at);
                                session.set_keys(0);
                                last_keys = Some(0);
                                if let Some(a) = &audio {
                                    a.clear();
                                }
                                accumulator = 0.0;
                                measured_fps = 0.0;
                                prev_fast_forward = false;
                                prev_speed = 1.0;
                                window_start = now;
                                window_frames = 0;
                                last_tick = now;
                                shared.set_fps(0.0);
                                Ok(())
                            }
                            Err(err) => Err(err),
                        }
                    }
                    WorkerCommand::ApplyAudio {
                        enabled,
                        volume,
                        muted,
                    } => {
                        if enabled {
                            if audio.as_ref().is_none_or(|a| !a.available()) {
                                // Drop the unavailable sink before opening a fresh device.
                                drop(audio.take());
                                let out = AudioOutput::new();
                                out.set_volume(volume);
                                out.set_muted(muted);
                                if out.available() {
                                    shared.set_audio_status(true, None);
                                } else {
                                    let message = out
                                        .error()
                                        .unwrap_or_else(|| "audio output unavailable".to_string());
                                    shared.set_audio_status(false, Some(message));
                                }
                                audio = Some(out);
                            } else if let Some(a) = &audio {
                                a.set_volume(volume);
                                a.set_muted(muted);
                            }
                        } else {
                            if let Some(a) = &audio {
                                a.clear();
                            }
                            audio = None;
                            shared.set_audio_status(false, None);
                        }
                        Ok(())
                    }
                };
                outcomes.push(CommandResult {
                    command,
                    result,
                    saved_at,
                });
            }
            lock(&shared.results).extend(outcomes);
        }

        let paused = shared.is_paused();
        if paused {
            if !was_paused {
                // Pause edge: release held buttons, flush queued audio and stop the clock so
                // resuming starts from the nominal audio ratio rather than a stale measurement.
                session.set_keys(0);
                last_keys = Some(0);
                if let Some(audio) = &audio {
                    audio.clear();
                    audio.set_playback_speed(1.0);
                }
                accumulator = 0.0;
                measured_fps = 0.0;
                shared.set_fps(0.0);
                window_start = now;
                window_frames = 0;
            }
            was_paused = true;
            last_tick = now;
            pace(&mut next_tick);
            continue;
        }
        was_paused = false;

        // ---- held game keys ---------------------------------------------------------------
        let mask = input::mask_from(&resolved.bindings, input::is_key_down);
        if last_keys != Some(mask) {
            session.set_keys(mask);
            last_keys = Some(mask);
        }

        // ---- pacing: round elapsed wall time to whole emulated frames ---------------------
        let fast_forward = shared.is_fast_forward() || tab_held;
        let speed = pacing::effective_speed(fast_forward, shared.fast_forward_speed()) as f32;
        // A speed change (latched fast-forward, Tab held/released, or the configured
        // multiplier changing) makes the measured fps and the partly-mixed 0.5 s window
        // stale. Reset the measurement window and pacing so the nominal audio ratio for the
        // new speed is used on this very tick and the next window measures a clean rate.
        if fast_forward != prev_fast_forward || speed != prev_speed {
            prev_fast_forward = fast_forward;
            prev_speed = speed;
            last_tick = now;
            accumulator = 0.0;
            measured_fps = 0.0;
            window_start = now;
            window_frames = 0;
            shared.set_fps(0.0);
        }
        let dt = now.duration_since(last_tick).as_secs_f32().min(0.1);
        last_tick = now;
        accumulator += dt * speed;
        let max_steps = pacing::max_frames_per_tick(fast_forward);
        let steps_requested = pacing::steps_for_tick(&mut accumulator, FRAME_DURATION, max_steps);
        let nominal_ratio = speed * FRAME_DURATION / TICK_INTERVAL;
        let audio_ratio = pacing::playback_ratio(measured_fps, nominal_ratio);
        if let Some(audio) = &audio {
            audio.set_playback_speed(audio_ratio);
        }

        // ---- step the core, drain PCM, convert the frame -----------------------------------
        pcm.clear();
        let work_start = Instant::now();
        let mut emu_ns = 0u128;
        let mut steps = 0u32;
        let mut failure: Option<String> = None;
        for _ in 0..steps_requested {
            let started = Instant::now();
            if let Err(err) = session.run_frame() {
                failure = Some(err);
                break;
            }
            emu_ns += started.elapsed().as_nanos();
            steps += 1;
            session.drain_audio(&mut pcm);
        }
        if let Some(err) = failure {
            shared.set_fatal(err);
            break;
        }
        if steps > 0 {
            if audio_live(&audio) {
                if let Some(audio) = &audio {
                    audio.push_interleaved(&pcm);
                }
            }
            match session.frame_bgra(&mut bgra) {
                Ok((width, height)) => {
                    bgra_to_rgba_in_place(&mut bgra);
                    let work_ms = work_start.elapsed().as_secs_f32() * 1000.0 / steps as f32;
                    let emu_ms = emu_ns as f32 / 1_000_000.0 / steps as f32;
                    let (_, old) = shared.publish(width, height, std::mem::take(&mut bgra));
                    bgra = old;
                    total_frames += u64::from(steps);
                    window_frames += u64::from(steps);
                    let after = Instant::now();
                    let elapsed = after.duration_since(window_start).as_secs_f32();
                    if elapsed >= 0.5 {
                        measured_fps = window_frames as f32 / elapsed;
                        shared.set_fps(measured_fps);
                        window_start = after;
                        window_frames = 0;
                    }
                    work_ema = if work_ema <= 0.0 {
                        work_ms
                    } else {
                        work_ema * 0.9 + work_ms * 0.1
                    };
                    emu_ema = if emu_ema <= 0.0 {
                        emu_ms
                    } else {
                        emu_ema * 0.9 + emu_ms * 0.1
                    };
                    store_f32(&shared.work_ms, work_ema);
                    store_f32(&shared.emu_ms, emu_ema);
                    shared.frames.store(total_frames, Ordering::Relaxed);
                    shared.audio_queue.store(
                        audio.as_ref().map_or(0, |a| a.queued_frames() as u64),
                        Ordering::Relaxed,
                    );
                }
                Err(err) => {
                    shared.set_fatal(err);
                    break;
                }
            }
        }

        pace(&mut next_tick);
    }

    // A device error may have appeared after startup; report it once the worker stops.
    if let Some(audio) = &audio
        && let Some(err) = audio.error()
        && shared.audio_error().is_none()
    {
        shared.set_audio_status(false, Some(err));
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::pacing::{MAX_FAST_FORWARD_SPEED, MIN_FAST_FORWARD_SPEED};

    #[test]
    fn bgra_to_rgba_swaps_red_and_blue_only() {
        let mut buf = [10u8, 20, 30, 255, 1, 2, 3, 4];
        bgra_to_rgba_in_place(&mut buf);
        assert_eq!(buf, [30, 20, 10, 255, 3, 2, 1, 4]);
    }

    #[test]
    fn shared_publishes_and_copies_only_newer_frames() {
        let shared = Shared::new();
        let mut out = Vec::new();
        assert_eq!(shared.copy_newer_frame(0, &mut out), None);
        let seq1 = shared.publish_frame(2, 1, vec![1, 2, 3, 4, 5, 6, 7, 8]);
        assert_eq!(seq1, 1);
        assert_eq!(shared.latest_seq(), 1);
        assert_eq!(shared.copy_newer_frame(0, &mut out), Some((1, 2, 1)));
        assert_eq!(out, vec![1, 2, 3, 4, 5, 6, 7, 8]);
        assert_eq!(shared.copy_newer_frame(1, &mut out), None);
        let seq2 = shared.publish_frame(1, 1, vec![9, 9, 9, 255]);
        assert_eq!(seq2, 2);
        assert_eq!(shared.copy_newer_frame(1, &mut out), Some((2, 1, 1)));
        assert_eq!(out, vec![9, 9, 9, 255]);
    }

    #[test]
    fn control_flags_and_action_counters_are_monotonic() {
        let shared = Shared::new();
        assert!(!shared.is_paused());
        assert!(shared.toggle_pause());
        assert!(shared.is_paused());
        assert!(!shared.toggle_pause());
        assert!(!shared.is_fast_forward());
        assert!(shared.toggle_fast_forward());
        shared.request_esc();
        shared.request_esc();
        shared.request_fullscreen();
        shared.request_overlay_toggle();
        assert_eq!(shared.esc_seq(), 2);
        assert_eq!(shared.fullscreen_seq(), 1);
        assert_eq!(shared.overlay_seq(), 1);
        shared.request_quit();
        assert!(shared.is_quit());
    }

    #[test]
    fn fatal_error_is_recorded_once() {
        let shared = Shared::new();
        assert_eq!(shared.fatal(), None);
        shared.set_fatal("first".into());
        shared.set_fatal("second".into());
        assert_eq!(shared.fatal().as_deref(), Some("first"));
    }

    #[test]
    fn commands_queue_until_the_worker_takes_them_and_results_surface() {
        let shared = Shared::new();
        shared.request_reset();
        shared.request_save_slot(2);
        shared.request_load_slot(3);
        shared.apply_audio(true, 0.5, false);
        let commands = shared.take_commands();
        assert_eq!(
            commands,
            vec![
                WorkerCommand::Reset,
                WorkerCommand::SaveSlot(2),
                WorkerCommand::LoadSlot(3),
                WorkerCommand::ApplyAudio {
                    enabled: true,
                    volume: 0.5,
                    muted: false
                },
            ]
        );
        assert!(shared.take_commands().is_empty());
        assert!(shared.take_command_results().is_empty());
        lock(&shared.results).push(CommandResult {
            command: WorkerCommand::SaveSlot(2),
            result: Ok(()),
            saved_at: Some(1_700_000_000),
        });
        let results = shared.take_command_results();
        assert_eq!(results.len(), 1);
        assert_eq!(results[0].command, WorkerCommand::SaveSlot(2));
        assert_eq!(results[0].saved_at, Some(1_700_000_000));
        assert!(shared.take_command_results().is_empty());
    }

    #[test]
    fn slot_timestamps_round_trip_bump_seq_and_ignore_bad_slots() {
        let shared = Shared::new();
        assert_eq!(shared.slot_snapshot(), [None, None, None]);
        assert_eq!(shared.slot_saved_at(1), None);
        let before = shared.slots_seq();
        shared.set_slot_saved_at(2, Some(1_700_000_123));
        assert_eq!(shared.slot_saved_at(2), Some(1_700_000_123));
        assert_eq!(shared.slot_saved_at(1), None);
        assert_eq!(shared.slot_saved_at(3), None);
        assert_eq!(shared.slot_snapshot(), [None, Some(1_700_000_123), None]);
        assert!(shared.slots_seq() > before);
        // Out-of-range slots are ignored, including 0 (slots are 1-based).
        shared.set_slot_saved_at(0, Some(5));
        shared.set_slot_saved_at(4, Some(5));
        assert_eq!(shared.slot_saved_at(0), None);
        assert_eq!(shared.slot_saved_at(4), None);
        assert_eq!(shared.slot_snapshot(), [None, Some(1_700_000_123), None]);
        shared.set_slot_saved_at(2, None);
        assert_eq!(shared.slot_saved_at(2), None);
    }

    #[test]
    fn keymap_updates_keep_only_the_newest_and_round_trip() {
        let shared = Shared::new();
        assert_eq!(shared.take_keymap_update(), None);
        let mut remapped = KeyMap::default();
        remapped.a = "q".into();
        shared.set_keymap(remapped);
        shared.set_keymap(KeyMap::default());
        assert_eq!(shared.take_keymap_update(), Some(KeyMap::default()));
        assert_eq!(shared.take_keymap_update(), None);
    }

    #[test]
    fn fast_forward_speed_is_clamped_and_shared_with_the_worker() {
        let shared = Shared::new();
        shared.set_fast_forward_speed(7);
        assert_eq!(shared.fast_forward_speed(), 7);
        shared.set_fast_forward_speed(1);
        assert_eq!(shared.fast_forward_speed(), MIN_FAST_FORWARD_SPEED);
        shared.set_fast_forward_speed(99);
        assert_eq!(shared.fast_forward_speed(), MAX_FAST_FORWARD_SPEED);
    }
}
