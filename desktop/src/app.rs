// SPDX-License-Identifier: MPL-2.0
//! The single shared CPUI application state for Miyu's CPUI frontend.
//!
//! One `App` value is owned by `cpui::run`. It carries the cross-page state the full
//! migration needs (page, settings, language, theme, library, recent, session, audio,
//! stats, toast, overlay) plus the player's worker handle and frame cache. Views are
//! functions in [`crate::views`] that borrow `&mut App` and `&mut Ui`:
//!
//! - `views::player` - full-window player.
//! - `views::home`, `views::library`, `views::settings`, `views::file_browser` - thin
//!   implemented views with the same signature.
//!
//! `App::ui` dispatches on [`Page`]; `App::paint` forwards to `views::player::paint`.
//! Keep state on `App`, not in globals or per-view structs, so any view can read or
//! change the page, theme, language, settings and toasts.

use std::fs::{File, OpenOptions};
use std::io::Write as _;
use std::path::PathBuf;
use std::sync::Arc;
use std::time::{Duration, Instant};

use cpui::{FileDialog, Frame, Rect, Theme, Ui};

use crate::i18n::Lang;
use crate::library::GameInfo;
use crate::player::{PlayerConfig, PlayerHandle, Shared, WorkerCommand};
use crate::runtime::Session;
use crate::settings::{RecentEntry, Settings, ThemeMode};
use crate::theme;
use crate::views;

/// The top-level page of the application. The full CPUI port dispatches on this in
/// [`App::ui`]; all four pages route through it.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum Page {
    /// The full-window game player.
    #[default]
    Play,
    /// Landing page with recent games and quick actions.
    Home,
    /// The scanned ROM library.
    Library,
    /// Preferences: theme, language, audio, fast-forward speed, key bindings.
    Settings,
}

/// Severity of a transient message shown over the player.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ToastKind {
    Info,
    Success,
    Error,
}

/// A transient message (audio unavailable, core error, saved state, ...).
#[derive(Clone, Debug)]
pub struct Toast {
    pub message: String,
    pub kind: ToastKind,
    pub until: Instant,
}

/// How long a toast stays on screen.
pub const TOAST_DURATION: Duration = Duration::from_secs(4);

/// File-dialog key used by [`App::open_rom_dialog`] and the result polling in `App::ui`.
pub const ROM_DIALOG_KEY: &str = "miyu-open-rom";

/// Seconds since the Unix epoch (for `touch_recent`, slot timestamps and relative times).
pub fn now_unix() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|duration| duration.as_secs())
        .unwrap_or(0)
}

/// Where per-second player stats go; see [`StatsLogger`].
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub enum LogTarget {
    /// No stats are written (still counted in memory for tests/debugging).
    #[default]
    None,
    /// One line per interval to stdout.
    Stdout,
    /// One line per interval appended to this file.
    File(PathBuf),
    /// Keep lines in memory only (tests).
    Memory,
}

/// Appends per-second stats lines to a file, stdout or memory.
///
/// Line format (one line per `interval`, default 1 s):
///
/// ```text
/// [miyu-desktop] t=3.00 ui_fps=60.0 paint_ms=0.42 paint_max_ms=0.71 emu_fps=59.7 work_ms=0.31 emu_ms=0.22 frames=180 speed=1x paused=0 audio=ok audio_q=812
/// ```
///
/// `ui_fps` is how often CPUI called `App::ui`, `paint_ms` is the wall time spent inside
/// `views::player::paint` around `Frame::pixels_scaled` (blit call only, excludes CPUI's
/// compositing/present), `work_ms` is the worker's core + PCM drain + BGR555→RGBA conversion
/// per emulated frame and `emu_ms` is `Session::run_frame` alone.
pub struct StatsLogger {
    pub target: LogTarget,
    pub interval: Duration,
    file: Option<File>,
    open_error: Option<String>,
    lines: Vec<String>,
    failures: u32,
}

impl StatsLogger {
    pub fn new(target: LogTarget, interval: Duration) -> StatsLogger {
        let mut file = None;
        let mut open_error = None;
        if let LogTarget::File(path) = &target {
            match OpenOptions::new().create(true).append(true).open(path) {
                Ok(handle) => file = Some(handle),
                Err(err) => {
                    open_error = Some(format!("cannot open stats log {}: {err}", path.display()));
                }
            }
        }
        StatsLogger {
            target,
            interval: interval.max(Duration::from_millis(50)),
            file,
            open_error,
            lines: Vec::new(),
            failures: 0,
        }
    }

    /// Whether any sink (file/stdout/memory aside) is configured.
    pub fn enabled(&self) -> bool {
        !matches!(self.target, LogTarget::None)
    }

    /// The error opening the log file, if any (reported in a toast and on stderr).
    pub fn open_error(&self) -> Option<&str> {
        self.open_error.as_deref()
    }

    /// Appends one line to the sink and keeps it in memory (capped). Does not add a newline.
    pub fn record(&mut self, line: String) {
        match &mut self.file {
            Some(file) => {
                if let Err(err) = writeln!(file, "{line}").and_then(|()| file.flush()) {
                    self.failures += 1;
                    if self.failures == 1 {
                        eprintln!("miyu-desktop: stats log write failed: {err}");
                    }
                }
            }
            None => match self.target {
                LogTarget::Stdout => {
                    println!("{line}");
                }
                LogTarget::None | LogTarget::Memory | LogTarget::File(_) => {}
            },
        }
        self.lines.push(line);
        let len = self.lines.len();
        if len > 512 {
            self.lines.drain(..len - 512);
        }
    }

    /// Every line recorded so far (bounded ring; used by tests and `--headless`).
    pub fn lines(&self) -> &[String] {
        &self.lines
    }

    pub fn failures(&self) -> u32 {
        self.failures
    }
}

/// How often stats are written by default.
pub const DEFAULT_LOG_INTERVAL: Duration = Duration::from_secs(1);

/// One UI stats window plus the latest worker snapshot (see [`StatsLogger`]).
#[derive(Clone, Debug, Default)]
pub struct Stats {
    // Latest worker snapshot (copied from Shared in `App::log_if_due`).
    pub emu_fps: f32,
    pub work_ms: f32,
    pub emu_ms: f32,
    pub frames: u64,
    pub audio_queue: u64,
    pub audio_ok: bool,
    // UI-side accumulators, reset after each log line.
    pub last_ui: Option<Instant>,
    ui_frames: u64,
    ui_dt_ns: u128,
    paint_calls: u64,
    paint_ns_total: u128,
    paint_ns_max: u128,
}

impl Stats {
    /// Records one CPUI `App::ui` call at `now`.
    pub fn note_ui_frame(&mut self, now: Instant) {
        if let Some(last) = self.last_ui {
            let dt = now.saturating_duration_since(last);
            // Ignore long gaps (idle, suspended, minimized) so ui_fps reflects active frames.
            if dt < Duration::from_secs(1) {
                self.ui_dt_ns += dt.as_nanos();
                self.ui_frames += 1;
            }
        }
        self.last_ui = Some(now);
    }

    /// Records how long one `views::player::paint` call (the blit) took.
    pub fn note_paint(&mut self, elapsed: Duration) {
        let ns = elapsed.as_nanos();
        self.paint_calls += 1;
        self.paint_ns_total += ns;
        self.paint_ns_max = self.paint_ns_max.max(ns);
    }

    pub fn ui_fps(&self) -> f32 {
        if self.ui_dt_ns == 0 {
            0.0
        } else {
            self.ui_frames as f32 / (self.ui_dt_ns as f64 / 1e9) as f32
        }
    }

    pub fn paint_ms(&self) -> f32 {
        if self.paint_calls == 0 {
            0.0
        } else {
            (self.paint_ns_total as f64 / self.paint_calls as f64 / 1e6) as f32
        }
    }

    pub fn paint_max_ms(&self) -> f32 {
        (self.paint_ns_max as f64 / 1e6) as f32
    }

    pub fn paint_calls(&self) -> u64 {
        self.paint_calls
    }

    /// Clears the UI-side window counters at the start of a new log interval.
    pub fn reset_window(&mut self) {
        self.ui_frames = 0;
        self.ui_dt_ns = 0;
        self.paint_calls = 0;
        self.paint_ns_total = 0;
        self.paint_ns_max = 0;
    }
}

/// Visibility state for the floating player controls.
///
/// The overlay is shown when pinned (`O` or the overlay toggle), for a short while after
/// the pointer enters the top strip, or when playback is paused (until dismissed). It is a
/// pure state machine over `Instant`s so the behaviour is unit-tested without a window.
#[derive(Clone, Debug, Default)]
pub struct OverlayState {
    pinned: bool,
    show_until: Option<Instant>,
    paused_show: bool,
}

/// Logical pixels from the top of the window where the pointer reveals the overlay.
pub const OVERLAY_TOP_STRIP: f32 = 72.0;
/// How long the overlay stays after the pointer leaves the top strip.
pub const OVERLAY_POINTER_HOLD: Duration = Duration::from_millis(2200);

impl OverlayState {
    pub fn new() -> OverlayState {
        OverlayState::default()
    }

    /// Feeds the current pointer position (logical pixels, `None` outside the window).
    /// Entering (or staying in) the top strip re-arms the hold timer.
    pub fn on_pointer(&mut self, pointer: Option<(f32, f32)>, now: Instant) {
        if pointer.is_some_and(|(_, y)| y <= OVERLAY_TOP_STRIP) {
            self.show_until = Some(now + OVERLAY_POINTER_HOLD);
        }
    }

    /// Called on pause/resume transitions: pausing shows the overlay, resuming lets it hide.
    pub fn on_paused(&mut self, paused: bool) {
        self.paused_show = paused;
    }

    /// `O`/Esc-style explicit toggle: pins the overlay while hidden or visible.
    pub fn toggle_pin(&mut self) {
        self.pinned = !self.pinned;
        if self.pinned {
            self.show_until = None;
            self.paused_show = false;
        }
    }

    /// Hides the overlay from every source (Escape while it is visible).
    pub fn dismiss(&mut self) {
        self.pinned = false;
        self.show_until = None;
        self.paused_show = false;
    }

    pub fn is_pinned(&self) -> bool {
        self.pinned
    }

    /// Whether the overlay should be drawn on this UI frame.
    pub fn visible(&self, paused: bool, now: Instant) -> bool {
        self.pinned
            || (paused && self.paused_show)
            || self.show_until.is_some_and(|until| now < until)
    }
}

/// UI-only options passed from the CLI (`--log`, `--fullscreen`, `--fit`, ...).
#[derive(Clone, Debug)]
pub struct AppOptions {
    pub log: LogTarget,
    pub log_interval: Duration,
    pub fullscreen: bool,
    /// Aspect-fit with letterbox bars instead of stretching the frame to fill the window.
    pub fit: bool,
    /// `--no-audio` turns audio off on top of `settings.audio_enabled`.
    pub audio_enabled: bool,
    /// `--theme dark|light` overrides `settings.theme` for this run.
    pub theme_override: Option<ThemeMode>,
}

impl Default for AppOptions {
    fn default() -> Self {
        AppOptions {
            log: LogTarget::None,
            log_interval: DEFAULT_LOG_INTERVAL,
            fullscreen: false,
            fit: false,
            audio_enabled: true,
            theme_override: None,
        }
    }
}

/// Player-only view state cached on [`App`] (frame, revision and hotkey bookkeeping).
#[derive(Debug, Default)]
pub struct PlayerViewState {
    /// Latest RGBA frame copied from the worker; the source for `Frame::pixels_scaled`.
    pub frame: Vec<u8>,
    pub width: u32,
    pub height: u32,
    /// Sequence of the frame held in `frame` / passed as the `custom_area` revision.
    pub last_seq: u64,
    pub revision: u64,
    pub last_esc_seq: u32,
    pub last_fullscreen_seq: u32,
    pub last_overlay_seq: u32,
    pub was_paused: bool,
    /// Game title shown in the HUD (from the opened session's info).
    pub title: String,
}

/// The single application value handed to `cpui::run`.
pub struct App {
    // ---- cross-page state (Home / Library / Settings / File browser use these) ---------
    pub page: Page,
    pub settings: Settings,
    pub lang: Lang,
    pub theme: Theme,
    /// Full scanned library for `views::library` and `views::home` (empty until scanned).
    pub library: Vec<GameInfo>,
    /// Recent games (mirrors `settings.recent`; kept separately for view ergonomics).
    pub recent: Vec<RecentEntry>,
    /// The opened core session. In worker mode the live `Session` is owned by the player
    /// worker thread, so this is `None`; future single-threaded pages may hold one here.
    pub session: Option<Session>,
    /// The audio output. In worker mode the live `AudioOutput` is owned by the worker.
    pub audio: Option<crate::audio::AudioOutput>,
    pub stats: Stats,
    pub toast: Option<Toast>,
    pub overlay: OverlayState,
    /// Unused legacy in-app file-browser overlay state; ROM/folder picking uses CPUI native file dialogs.
    pub browser: Option<crate::browser::BrowserState>,
    // ---- player runtime ------------------------------------------------------------------
    pub shared: Arc<Shared>,
    pub worker: Option<PlayerHandle>,
    pub player: PlayerViewState,
    pub fullscreen: bool,
    pub fit: bool,
    pub audio_enabled: bool,
    /// Set when the worker reports a fatal core/frame error; shown as an overlay.
    pub fatal: Option<String>,
    pub audio_warned: bool,
    /// Last audio settings sent to the worker; `apply_settings` only sends a command on change.
    pub audio_applied: Option<(bool, f32, bool)>,
    /// A native Open-ROM dialog is in flight (result polled in `App::ui`).
    pub rom_dialog_pending: bool,
    // ---- logging / timings ---------------------------------------------------------------
    pub logger: StatsLogger,
    pub started: Instant,
    pub next_log_at: Option<Instant>,
    pub rom_path: Option<PathBuf>,
    /// Auto-quit deadline for `--run-for` live smoke tests (e.g. a few seconds).
    pub exit_at: Option<Instant>,
}

impl App {
    /// Loads settings from the data directory and builds the app with its own `Shared`.
    pub fn new(options: AppOptions) -> App {
        let settings = Settings::load();
        App::with_settings(settings, options)
    }

    /// Builds the app with explicit settings (tests, `--volume`/`--speed` overrides).
    pub fn with_settings(mut settings: Settings, options: AppOptions) -> App {
        if let Some(mode) = options.theme_override {
            settings.theme = mode;
        }
        let shared = Arc::new(Shared::new());
        App::with_shared(settings, options, shared)
    }

    /// Builds the app around an existing `Shared` (headless tests publish frames directly).
    pub fn with_shared(mut settings: Settings, options: AppOptions, shared: Arc<Shared>) -> App {
        if let Some(mode) = options.theme_override {
            settings.theme = mode;
        }
        let lang = settings.language.resolve();
        let theme = theme::cpui_theme(&settings);
        let mut logger = StatsLogger::new(options.log.clone(), options.log_interval);
        if logger.enabled() {
            logger.record(
                "# miyu-desktop stats: t=seconds ui_fps=CPUI ui() calls/s paint_ms=player blit call (avg) paint_max_ms=blit call max emu_fps=worker emulated frames/s work_ms=core+drain+convert per frame emu_ms=run_frame alone frames=total emulated frames speed=effective multiplier paused=0|1 audio=ok|unavailable|off audio_q=queued stereo frames"
                    .to_string(),
            );
        }
        let recent = settings.recent.clone();
        let started = Instant::now();
        let mut app = App {
            page: Page::Play,
            settings,
            lang,
            theme,
            library: Vec::new(),
            recent,
            session: None,
            audio: None,
            stats: Stats::default(),
            toast: None,
            overlay: OverlayState::new(),
            browser: None,
            shared,
            worker: None,
            player: PlayerViewState::default(),
            fullscreen: options.fullscreen,
            fit: options.fit,
            audio_enabled: options.audio_enabled,
            fatal: None,
            audio_warned: false,
            audio_applied: None,
            rom_dialog_pending: false,
            logger,
            started,
            next_log_at: None,
            rom_path: None,
            exit_at: None,
        };
        if let Some(err) = app.logger.open_error().map(str::to_string) {
            eprintln!("miyu-desktop: {err}");
            app.show_toast(err, ToastKind::Error, started);
        }
        if !app.settings.library_dirs.is_empty() {
            app.rescan_library();
        }
        app
    }

    /// Opens `path` and starts the player worker for it. Replaces any running session.
    /// The worker opens the audio device when audio is enabled; `Ok` means the ROM loaded.
    pub fn play_rom(&mut self, path: &std::path::Path) -> Result<(), String> {
        self.stop_worker();
        let session = Session::open(path, crate::audio::DEFAULT_SAMPLE_RATE).map_err(|err| {
            let _ = &err;
            err
        })?;
        let title = session.info().title.clone();
        let resolved = crate::input::resolve_keymap(&self.settings.keymap);
        if !resolved.unmapped.is_empty() {
            eprintln!(
                "miyu-desktop: ignoring key bindings this build cannot map: {}",
                resolved.unmapped.join(", ")
            );
        }
        let config = PlayerConfig {
            audio_enabled: self.audio_enabled && self.settings.audio_enabled,
            ..PlayerConfig::from_settings(&self.settings)
        };
        let shared = Arc::new(Shared::new());
        shared.set_fast_forward_speed(config.fast_forward_speed);
        self.audio_applied = Some((config.audio_enabled, config.volume, config.muted));
        let handle = PlayerHandle::spawn(
            session,
            config,
            self.settings.keymap.clone(),
            Arc::clone(&shared),
        );
        self.shared = shared;
        self.worker = Some(handle);
        self.player = PlayerViewState::default();
        self.player.title = title;
        self.rom_path = Some(path.to_path_buf());
        self.fatal = None;
        self.audio_warned = false;
        self.overlay = OverlayState::new();
        self.next_log_at = None;
        Ok(())
    }

    /// Opens `path` from a UI action (Home/Library/File browser): validates it as a ROM,
    /// starts the worker, records it in `settings.recent` (saved to disk), switches to the
    /// player and reports the outcome as a toast. Returns whether the ROM loaded.
    pub fn open_rom_ui(&mut self, path: &std::path::Path, now: Instant) -> bool {
        let Some(info) = crate::library::inspect_rom(path) else {
            self.show_toast(
                format!("Not a supported ROM: {}", path.display()),
                ToastKind::Error,
                now,
            );
            return false;
        };
        match self.play_rom(path) {
            Ok(()) => {
                self.settings.touch_recent(&info, now_unix());
                self.recent = self.settings.recent.clone();
                let save_error = self.settings.save().err();
                self.page = Page::Play;
                let message = match save_error {
                    Some(err) => format!("Playing {} (settings not saved: {err})", info.title),
                    None => format!("Playing {}", info.title),
                };
                self.show_toast(message, ToastKind::Success, now);
                true
            }
            Err(err) => {
                self.show_toast(err, ToastKind::Error, now);
                false
            }
        }
    }

    /// Alias for [`App::play_rom`] for views that just want to start a path without recents.
    pub fn play_path(&mut self, path: &std::path::Path) -> Result<(), String> {
        self.play_rom(path)
    }

    /// Asks CPUI to show the native Open-ROM dialog. The result arrives in a later frame and
    /// is handled by `App::ui`: a chosen ROM goes straight to `open_rom_ui` (and therefore
    /// to the player).
    pub fn open_rom_dialog(&mut self, ui: &mut Ui<'_>) {
        self.rom_dialog_pending = true;
        ui.show_file_dialog(
            ROM_DIALOG_KEY,
            FileDialog::open_file()
                .title("Open ROM")
                .filter("ROM files", &["gb", "gbc", "gba"]),
        );
    }

    /// Scans `settings.library_dirs` into `self.library` and returns the number of games found.
    pub fn rescan_library(&mut self) -> usize {
        self.library = crate::library::scan_library(&self.settings.library_dirs);
        self.recent = self.settings.recent.clone();
        self.library.len()
    }

    /// Applies changed settings live: theme + language, fast-forward speed, and audio
    /// (volume/mute/enabled, opening or closing the device through the worker command queue).
    /// Views/Settings should mutate `app.settings` and then call this; theme/lang/fit/ff speed
    /// take effect immediately and audio on the worker's next tick. Callers that persist should
    /// also call `app.settings.save()`.
    pub fn apply_settings(&mut self) {
        self.refresh_theme();
        self.shared
            .set_fast_forward_speed(self.settings.fast_forward_speed);
        if self.worker.is_some() {
            // Remaps apply on the worker's next tick without restarting the core.
            self.shared.set_keymap(self.settings.keymap.clone());
            let enabled = self.audio_enabled && self.settings.audio_enabled;
            let wanted = (enabled, self.settings.volume, self.settings.muted);
            if self.audio_applied != Some(wanted) {
                self.audio_applied = Some(wanted);
                self.audio_warned = false;
                self.shared.apply_audio(wanted.0, wanted.1, wanted.2);
            }
        }
    }

    /// Drains outcomes of worker commands (reset, quick-save slots, audio) into toasts.
    pub fn poll_worker_results(&mut self, now: Instant) {
        for outcome in self.shared.take_command_results() {
            let (message, kind) = match outcome.command {
                WorkerCommand::Reset => match outcome.result {
                    Ok(()) => ("Console reset".to_string(), ToastKind::Success),
                    Err(err) => (format!("Reset failed: {err}"), ToastKind::Error),
                },
                WorkerCommand::SaveSlot(slot) => match outcome.result {
                    Ok(()) => (format!("Saved slot {slot}"), ToastKind::Success),
                    Err(err) => (format!("Save slot {slot} failed: {err}"), ToastKind::Error),
                },
                WorkerCommand::LoadSlot(slot) => match outcome.result {
                    Ok(()) => (format!("Loaded slot {slot}"), ToastKind::Success),
                    Err(err) => (format!("Load slot {slot} failed: {err}"), ToastKind::Error),
                },
                WorkerCommand::ApplyAudio { .. } => match outcome.result {
                    Ok(()) => ("Audio settings applied".to_string(), ToastKind::Info),
                    Err(err) => (format!("Audio settings failed: {err}"), ToastKind::Error),
                },
            };
            self.show_toast(message, kind, now);
        }
    }

    /// Stops the worker (joining it, which flushes the audio queue and saves the battery).
    pub fn stop_worker(&mut self) {
        if let Some(worker) = self.worker.take() {
            drop(worker);
        }
    }

    /// Toggles pause (button or Space). Returns the new paused state.
    pub fn toggle_pause(&mut self, now: Instant) -> bool {
        let paused = self.shared.toggle_pause();
        self.overlay.on_paused(paused);
        let _ = now;
        paused
    }

    /// Toggles latched fast-forward (button or F). Returns the new state.
    pub fn toggle_fast_forward(&mut self) -> bool {
        self.shared.toggle_fast_forward()
    }

    /// Enters or leaves fullscreen on the CPUI window and remembers the state for the HUD.
    pub fn set_fullscreen(&mut self, ui: &mut Ui<'_>, on: bool) {
        self.fullscreen = on;
        ui.set_fullscreen(on);
    }

    /// Quits CPUI and stops the worker.
    pub fn quit(&mut self, ui: &mut Ui<'_>) {
        self.shared.request_quit();
        ui.quit();
    }

    /// Shows a toast for [`TOAST_DURATION`].
    pub fn show_toast(&mut self, message: impl Into<String>, kind: ToastKind, now: Instant) {
        self.toast = Some(Toast {
            message: message.into(),
            kind,
            until: now + TOAST_DURATION,
        });
    }

    /// Switches the active page.
    pub fn set_page(&mut self, page: Page) {
        self.page = page;
    }

    /// Re-applies `theme` from settings (future Settings view calls this after a change).
    pub fn refresh_theme(&mut self) {
        self.theme = theme::cpui_theme(&self.settings);
        self.lang = self.settings.language.resolve();
    }

    /// Records one CPUI `App::ui` call for the `ui_fps` stat.
    pub fn note_ui_frame(&mut self, now: Instant) {
        self.stats.note_ui_frame(now);
    }

    /// Records one player `paint` call for the `paint_ms` stat.
    pub fn note_paint(&mut self, elapsed: Duration) {
        self.stats.note_paint(elapsed);
    }

    /// Refreshes the worker snapshot and writes one stats line when the interval elapsed.
    pub fn log_if_due(&mut self, now: Instant) {
        self.stats.emu_fps = self.shared.measured_fps();
        self.stats.work_ms = self.shared.work_ms();
        self.stats.emu_ms = self.shared.emu_ms();
        self.stats.frames = self.shared.frames();
        self.stats.audio_queue = self.shared.audio_queue();
        self.stats.audio_ok = self.shared.audio_ok();
        if !self.logger.enabled() {
            return;
        }
        let due = self.next_log_at.is_none_or(|at| now >= at);
        if !due {
            return;
        }
        self.next_log_at = Some(now + self.logger.interval);
        let line = self.stats_line(now);
        self.logger.record(line);
        self.stats.reset_window();
    }

    /// Formats the current stats line (see [`StatsLogger`]).
    pub fn stats_line(&self, now: Instant) -> String {
        let paused = self.shared.is_paused();
        let fast_forward = self.shared.is_fast_forward();
        let speed = crate::pacing::effective_speed(fast_forward, self.settings.fast_forward_speed);
        let audio = if !(self.audio_enabled && self.settings.audio_enabled) {
            "off"
        } else if self.stats.audio_ok {
            "ok"
        } else if self.shared.audio_error().is_some() {
            "unavailable"
        } else {
            // The worker has not finished opening the device yet (only the first log line).
            "starting"
        };
        format!(
            "[miyu-desktop] t={:.2} ui_fps={:.1} paint_ms={:.2} paint_max_ms={:.2} emu_fps={:.1} work_ms={:.2} emu_ms={:.2} frames={} speed={}x paused={} audio={} audio_q={}",
            now.saturating_duration_since(self.started).as_secs_f32(),
            self.stats.ui_fps(),
            self.stats.paint_ms(),
            self.stats.paint_max_ms(),
            self.stats.emu_fps,
            self.stats.work_ms,
            self.stats.emu_ms,
            self.stats.frames,
            speed,
            u8::from(paused),
            audio,
            self.stats.audio_queue,
        )
    }
}

impl Drop for App {
    fn drop(&mut self) {
        // Joining the worker drops the Session, which writes `<rom>.sav` back.
        self.stop_worker();
    }
}

impl cpui::App for App {
    fn ui(&mut self, ui: &mut Ui<'_>) {
        let now = Instant::now();
        self.note_ui_frame(now);
        if self.exit_at.is_some_and(|at| now >= at) {
            self.quit(ui);
        }
        if self.exit_at.is_some() {
            // --run-for is a live smoke hook: make sure even an idle page reaches its deadline.
            ui.request_repaint();
        }
        if self.toast.as_ref().is_some_and(|toast| now >= toast.until) {
            self.toast = None;
        }
        self.poll_worker_results(now);
        // Native Open-ROM dialog result (any page may call `open_rom_dialog`).
        match ui.file_dialog_outcome(ROM_DIALOG_KEY) {
            Some(cpui::FileDialogOutcome::Chosen(paths)) => {
                self.rom_dialog_pending = false;
                if let Some(path) = paths.first().cloned() {
                    self.open_rom_ui(&path, now);
                }
            }
            Some(cpui::FileDialogOutcome::Cancelled) => {
                self.rom_dialog_pending = false;
            }
            Some(cpui::FileDialogOutcome::Unavailable) => {
                self.rom_dialog_pending = false;
                self.show_toast(
                    "The system file dialog is unavailable",
                    ToastKind::Error,
                    now,
                );
            }
            // `FileDialogOutcome` is non-exhaustive; future outcomes leave the dialog pending.
            Some(_) | None => {}
        }
        match self.page {
            Page::Play => views::player::ui(self, ui),
            Page::Home => views::home::ui(self, ui),
            Page::Library => views::library::ui(self, ui),
            Page::Settings => views::settings::ui(self, ui),
        }
        if self.browser.is_some() {
            views::file_browser::ui(self, ui);
        }
        self.log_if_due(now);
    }

    fn paint(&mut self, tag: u32, frame: &mut Frame<'_>, rect: Rect) {
        if self.page == Page::Play {
            views::player::paint(self, tag, frame, rect);
        }
    }

    fn close_requested(&mut self, _window: cpui::Window) -> bool {
        self.shared.request_quit();
        true
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn overlay_is_hidden_by_default_and_shown_by_pause() {
        let t0 = Instant::now();
        let mut overlay = OverlayState::new();
        assert!(!overlay.visible(false, t0));
        overlay.on_paused(true);
        assert!(overlay.visible(true, t0 + Duration::from_secs(30)));
        // Resuming hides it.
        overlay.on_paused(false);
        assert!(!overlay.visible(false, t0 + Duration::from_secs(30)));
    }

    #[test]
    fn overlay_reveals_on_the_top_strip_for_a_moment() {
        let t0 = Instant::now();
        let mut overlay = OverlayState::new();
        overlay.on_pointer(Some((100.0, 200.0)), t0);
        assert!(!overlay.visible(false, t0));
        overlay.on_pointer(Some((100.0, 10.0)), t0);
        assert!(overlay.visible(false, t0 + Duration::from_millis(500)));
        assert!(overlay.visible(false, t0 + OVERLAY_POINTER_HOLD - Duration::from_millis(1)));
        assert!(!overlay.visible(false, t0 + OVERLAY_POINTER_HOLD));
        // Since the top strip is empty again, the hold simply expires.
        overlay.on_pointer(Some((100.0, 300.0)), t0 + Duration::from_millis(100));
        assert!(!overlay.visible(false, t0 + Duration::from_secs(10)));
    }

    #[test]
    fn overlay_pin_toggles_and_escape_dismisses_every_source() {
        let t0 = Instant::now();
        let mut overlay = OverlayState::new();
        overlay.toggle_pin();
        assert!(overlay.is_pinned());
        assert!(overlay.visible(false, t0 + Duration::from_secs(60)));
        overlay.toggle_pin();
        assert!(!overlay.visible(false, t0));

        overlay.on_paused(true);
        overlay.on_pointer(Some((5.0, 5.0)), t0);
        assert!(overlay.visible(true, t0));
        overlay.dismiss();
        assert!(!overlay.visible(true, t0));
        assert!(!overlay.is_pinned());
        // Dismissing clears the pause hold too: resuming and pausing again re-shows it.
        overlay.on_paused(false);
        overlay.on_paused(true);
        assert!(overlay.visible(true, t0 + Duration::from_secs(5)));
    }

    #[test]
    fn stats_accumulate_ui_and_paint_windows() {
        let t0 = Instant::now();
        let mut stats = Stats::default();
        for i in 0..=60u64 {
            stats.note_ui_frame(t0 + Duration::from_millis(i * 16));
            if i > 0 {
                stats.note_paint(Duration::from_micros(500));
            }
        }
        let fps = stats.ui_fps();
        assert!((fps - 62.5).abs() < 0.5, "fps {fps}");
        assert!((stats.paint_ms() - 0.5).abs() < 0.01);
        assert_eq!(stats.paint_calls(), 60);
        stats.reset_window();
        assert_eq!(stats.ui_fps(), 0.0);
        assert_eq!(stats.paint_ms(), 0.0);
    }

    #[test]
    fn memory_logger_records_and_reports_enabled() {
        let mut logger = StatsLogger::new(LogTarget::Memory, Duration::from_secs(1));
        assert!(logger.enabled());
        assert!(logger.open_error().is_none());
        logger.record("line one".into());
        logger.record("line two".into());
        assert_eq!(
            logger.lines(),
            &["line one".to_string(), "line two".to_string()]
        );
        let none = StatsLogger::new(LogTarget::None, Duration::from_secs(1));
        assert!(!none.enabled());
    }

    #[test]
    fn logger_caps_memory_and_reports_bad_file_without_panicking() {
        let mut logger = StatsLogger::new(LogTarget::Memory, Duration::from_secs(1));
        for i in 0..600 {
            logger.record(format!("line {i}"));
        }
        assert_eq!(logger.lines().len(), 512);
        assert_eq!(logger.lines()[0], "line 88");
        let bad = std::env::temp_dir()
            .join("miyu-desktop-no-such-dir-xyz")
            .join("a")
            .join("log.txt");
        let logger = StatsLogger::new(LogTarget::File(bad), Duration::from_secs(1));
        assert!(logger.open_error().is_some());
        assert!(logger.enabled());
    }

    #[test]
    fn default_app_state_is_ready_for_the_player() {
        let app = App::with_settings(
            Settings::default(),
            AppOptions {
                log: LogTarget::Memory,
                ..AppOptions::default()
            },
        );
        assert_eq!(app.page, Page::Play);
        assert!(app.worker.is_none());
        assert!(app.library.is_empty());
        assert!(app.fatal.is_none());
        assert_eq!(app.overlay.visible(false, Instant::now()), false);
    }
}
