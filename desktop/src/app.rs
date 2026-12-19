// SPDX-License-Identifier: MPL-2.0
//! Root application state, input handling and the ~59.73 Hz emulation loop.

use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use gpui::prelude::*;
use gpui::{
    Context, FocusHandle, IntoElement, KeyDownEvent, KeyUpEvent, MouseButton, MouseDownEvent,
    ParentElement, Render, RenderImage, Styled, Window, div, px, rgb,
};
use image::{Frame, ImageBuffer, Rgba};

use crate::audio::AudioOutput;
use crate::browser::{BrowserMode, BrowserState, default_open_dir};
use crate::i18n::{self, Lang, Language};
use crate::library::{GameInfo, inspect_rom, scan_library};
use crate::runtime::{CoreInfo, Session, core_info, dll_path};
use crate::settings::{
    APP_NAME, GameButton, MAX_FAST_FORWARD_SPEED, RecentEntry, Settings, ThemeMode, pretty_key,
};
use crate::theme::Theme;

/// Width of the dark bookshelf spine that replaces the old wide sidebar.
pub const SIDEBAR_WIDTH: f32 = 84.0;
/// The titlebar now doubles as each page's top bar (breadcrumb/actions or the
/// player's now-playing strip).
pub const TITLEBAR_HEIGHT: f32 = 76.0;
pub const MAIN_PAD_X: f32 = 40.0;
pub const MAIN_PAD_BOTTOM: f32 = 16.0;

/// One Game Boy Advance frame: 16.78 MHz / 280,896 dots (59.7275 Hz).
pub const FRAME_DURATION: f32 = 1.0 / 59.7275;
/// Dark/light palette crossfade duration. Short enough to feel immediate,
/// long enough to read as a transition rather than a flash.
const THEME_TRANSITION: Duration = Duration::from_millis(320);

/// Fast-forward multipliers offered by the player's speed selector. 2x..10x
/// mirrors RetroArch's fixed fast-forward menu; 9x/10x are included so the
/// audio path is exercised at the same top rates users compare against mGBA.
pub const FAST_FORWARD_SPEEDS: [u32; 9] = [2, 3, 4, 5, 6, 7, 8, 9, 10];
/// Most frames simulated in one display tick at normal speed.
const NORMAL_MAX_STEPS: u32 = 4;
/// Most frames simulated in one display tick while fast-forwarding. At 10x a
/// half-rate (unfocused) 60 Hz callback still needs 20 frames per tick, so the
/// budget leaves headroom above that instead of silently slowing the game down.
const FAST_FORWARD_MAX_STEPS: u32 = 24;

/// Effective fast-forward is driven by two independent sources: the latched
/// toolbar toggle (click once to turn on, click again to turn off) and the
/// hold-Tab shortcut. Keeping them separate means releasing Tab only ends the
/// hold and never cancels a latched toggle, while pausing, resetting or leaving
/// Play clears both.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct FastForwardState {
    latched: bool,
    tab_held: bool,
}

impl FastForwardState {
    /// Effective fast-forward: either the toggle is latched or Tab is held.
    pub fn is_active(self) -> bool {
        self.latched || self.tab_held
    }

    /// Whether the clickable toggle is latched on.
    pub fn is_latched(self) -> bool {
        self.latched
    }

    /// Whether Tab is currently held down.
    pub fn is_tab_held(self) -> bool {
        self.tab_held
    }

    /// Click the toggle. Returns `true` when the effective state changed, which
    /// tells the caller to restart the frame clock.
    pub fn toggle_latched(&mut self) -> bool {
        let before = self.is_active();
        self.latched = !self.latched;
        before != self.is_active()
    }

    /// Record Tab hold state. Returns `true` when the effective state changed;
    /// auto-repeat keydowns and keyups for a latched toggle return `false`.
    pub fn set_tab_held(&mut self, held: bool) -> bool {
        let before = self.is_active();
        self.tab_held = held;
        before != self.is_active()
    }

    /// Stop fast-forwarding from every source. Returns `true` when it was
    /// active before.
    pub fn clear(&mut self) -> bool {
        let was_active = self.is_active();
        self.latched = false;
        self.tab_held = false;
        was_active
    }
}

/// Emulation multiplier applied for the current fast-forward state.
pub fn effective_speed(fast_forward: bool, configured: u32) -> u32 {
    if fast_forward {
        configured.clamp(2, MAX_FAST_FORWARD_SPEED)
    } else {
        1
    }
}

/// Frame work budget for one display tick. Fast-forward may catch up more
/// frames per tick so its multiplier is reached on a 60 Hz display.
pub fn max_frames_per_tick(fast_forward: bool) -> u32 {
    if fast_forward {
        FAST_FORWARD_MAX_STEPS
    } else {
        NORMAL_MAX_STEPS
    }
}

/// Audio source frames consumed per output frame.
///
/// Once a stats window has measured the real emulated frame rate, follow it:
/// the audio thread then consumes exactly as many source frames as the core
/// produces, regardless of sub-percent drift between the panel refresh, the
/// callback cadence and the nominal fast-forward multiplier. Before the first
/// measurement, use the nominal speed × panel-lock ratio.
pub fn playback_ratio(measured_fps: f32, nominal_ratio: f32) -> f32 {
    if measured_fps.is_finite() && measured_fps > 1.0 {
        measured_fps * FRAME_DURATION
    } else {
        nominal_ratio
    }
}

/// Snap accumulated wall time to whole emulated frames at the pacing interval.
///
/// A threshold accumulator (`accumulator >= interval`) lets a 0.45% mismatch
/// between the 59.7275 Hz handheld clock and a 60 Hz panel build up until two
/// frames run in one tick and one image is skipped; that is a visible hitch
/// every ~3.7 s. Rounding to the nearest whole frame instead keeps one frame
/// per vsync, absorbs sub-millisecond callback jitter without shifting the
/// long-term cadence, and still catches up two frames after a missed vsync.
/// The residual is clamped to half an interval so a long stall cannot bank a
/// burst of catch-up frames.
pub fn steps_for_tick(accumulator: &mut f32, interval: f32, max_steps: u32) -> u32 {
    if !interval.is_finite() || interval <= 0.0 {
        return 0;
    }
    let wanted = (*accumulator / interval + 0.5).floor();
    let steps = wanted.clamp(0.0, max_steps as f32) as u32;
    *accumulator -= steps as f32 * interval;
    let half = interval * 0.5;
    *accumulator = accumulator.clamp(-half, half);
    steps
}

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Page {
    Play,
    Library,
    Settings,
}

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum ToastKind {
    Info,
    Success,
    Error,
}

#[derive(Clone, Debug)]
pub struct Toast {
    pub message: String,
    pub kind: ToastKind,
}

#[derive(Clone, Debug)]
pub enum Overlay {
    FileBrowser(BrowserState),
}

#[derive(Clone, Debug)]
pub struct RuntimeStats {
    pub fps: f32,
    pub frame_ms: f32,
    pub frames: u64,
    window_start: Instant,
    window_frames: u32,
    pub last_error: Option<String>,
}

impl Default for RuntimeStats {
    fn default() -> Self {
        Self {
            fps: 0.0,
            frame_ms: 0.0,
            frames: 0,
            window_start: Instant::now(),
            window_frames: 0,
            last_error: None,
        }
    }
}

#[derive(Clone, Debug, Default)]
pub struct StartOptions {
    pub rom: Option<PathBuf>,
    pub libraries: Vec<PathBuf>,
    pub page: Option<Page>,
    pub theme: Option<ThemeMode>,
}

impl StartOptions {
    pub fn parse<I: IntoIterator<Item = String>>(iter: I) -> Result<Self, String> {
        let mut options = StartOptions::default();
        let mut args = iter.into_iter();
        while let Some(arg) = args.next() {
            match arg.as_str() {
                "--library" => {
                    let dir = args.next().ok_or("--library requires a folder")?;
                    options.libraries.push(PathBuf::from(dir));
                }
                "--page" => {
                    let value = args.next().ok_or("--page requires play|library|settings")?;
                    options.page = Some(match value.as_str() {
                        "play" => Page::Play,
                        "library" => Page::Library,
                        "settings" => Page::Settings,
                        other => return Err(format!("unknown page: {other}")),
                    });
                }
                "--theme" => {
                    let value = args.next().ok_or("--theme requires dark|light")?;
                    options.theme = Some(match value.as_str() {
                        "dark" => ThemeMode::Dark,
                        "light" => ThemeMode::Light,
                        other => return Err(format!("unknown theme: {other}")),
                    });
                }
                "--rom" => {
                    let path = args.next().ok_or("--rom requires a path")?;
                    options.rom = Some(PathBuf::from(path));
                }
                "-h" | "--help" => return Err(usage()),
                other if other.starts_with('-') => {
                    return Err(format!("unknown option: {other}\n\n{}", usage()));
                }
                other => options.rom = Some(PathBuf::from(other)),
            }
        }
        Ok(options)
    }
}

pub fn usage() -> String {
    format!(
        "{APP_NAME} desktop\n\nUsage: miyu-desktop [ROM] [--library DIR]... [--page play|library|settings] [--theme dark|light]\n\n  --library DIR   Add a ROM folder to the library and scan it\n  --page PAGE     Open play, library or settings\n  --theme MODE    Start in dark or light theme\n  --rom PATH      ROM to load on startup\n\nThe Miyu C ABI library (miyu.dll) is loaded at runtime from MIYU_DLL, the executable folder, or zig-out/bin."
    )
}

pub fn strip_verbatim(path: &Path) -> PathBuf {
    let text = path.to_string_lossy();
    if let Some(rest) = text.strip_prefix("\\\\?\\UNC\\") {
        PathBuf::from(format!("\\\\{rest}"))
    } else if let Some(rest) = text.strip_prefix("\\\\?\\") {
        PathBuf::from(rest)
    } else {
        path.to_path_buf()
    }
}

pub fn display_path(path: &Path) -> String {
    strip_verbatim(path).display().to_string()
}

pub fn now_unix() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0)
}

/// Nearest-neighbour upscale of a tightly packed BGRA frame to `dw × dh`.
///
/// Each destination pixel copies one whole `BGRA` word; `frame_bgra` already sets
/// alpha to `0xFF`, so there is no per-channel work. The horizontal source
/// indices are computed once into `xmap` (reused across frames) instead of
/// dividing for every destination pixel.
fn scale_nearest_bgra(
    src: &[u8],
    sw: usize,
    sh: usize,
    dw: usize,
    dh: usize,
    xmap: &mut Vec<u32>,
) -> Vec<u8> {
    xmap.clear();
    xmap.extend((0..dw).map(|x| (x * sw / dw) as u32));
    let mut out = vec![0u8; dw * dh * 4];
    let (src_pixels, _) = src[..sw * sh * 4].as_chunks::<4>();
    let (out_pixels, _) = out.as_chunks_mut::<4>();
    for (y, dst_row) in out_pixels.chunks_mut(dw).enumerate() {
        let sy = (y * sh / dh).min(sh - 1);
        let src_row = &src_pixels[sy * sw..(sy + 1) * sw];
        for (pixel, &sx) in dst_row.iter_mut().zip(xmap.iter()) {
            *pixel = src_row[sx as usize];
        }
    }
    out
}

pub struct AppView {
    pub(crate) focus_handle: FocusHandle,
    pub(crate) settings: Settings,
    /// Resolved UI language for the current frame (derived from `settings.language`).
    pub(crate) lang: Lang,
    /// Target palette; `theme()` returns this once any crossfade has settled.
    pub(crate) theme: Theme,
    /// Palette the current crossfade started from, and when it began.
    theme_from: Theme,
    theme_started: Instant,
    theme_animating: bool,
    pub(crate) page: Page,
    pub(crate) overlay: Option<Overlay>,
    pub(crate) session: Option<Session>,
    pub(crate) frame_image: Option<Arc<RenderImage>>,
    pub(crate) frame_display_size: (f32, f32),
    pub(crate) playing: bool,
    pub(crate) fast_forward: FastForwardState,
    pub(crate) keys_mask: u16,
    pub(crate) audio: AudioOutput,
    pub(crate) library: Vec<GameInfo>,
    pub(crate) recent: Vec<RecentEntry>,
    pub(crate) stats: RuntimeStats,
    pub(crate) slots: [Option<u64>; 3],
    pub(crate) toast: Option<Toast>,
    pub(crate) toast_until: Option<Instant>,
    pub(crate) toast_seq: u64,
    pub(crate) language_menu_open: bool,
    pub(crate) language_menu_seq: u64,
    /// Floating player drawer with session stats, save slots and controls.
    pub(crate) player_panel_open: bool,
    pub(crate) rebind: Option<GameButton>,
    pub(crate) error: Option<String>,
    pub(crate) core_info: Result<CoreInfo, String>,
    pub(crate) dll_path: Option<PathBuf>,
    pub(crate) viewport_avail: (f32, f32),
    accumulator: f32,
    /// Emulated frames per second measured over the last stats window; drives
    /// the audio resampling ratio so callback-rate drift cannot drain the queue.
    measured_fps: f32,
    last_tick: Instant,
    scratch_bgra: Vec<u8>,
    scratch_xmap: Vec<u32>,
    pcm_scratch: Vec<i16>,
}

impl AppView {
    pub fn new(window: &mut Window, cx: &mut Context<Self>, options: StartOptions) -> Self {
        let mut settings = Settings::load();
        let mut settings_dirty = false;
        if let Some(theme) = options.theme
            && settings.theme != theme
        {
            settings.theme = theme;
            settings_dirty = true;
        }
        for dir in &options.libraries {
            if let Ok(dir) = dir.canonicalize() {
                let dir = strip_verbatim(&dir);
                if dir.is_dir() && !settings.library_dirs.contains(&dir) {
                    settings.library_dirs.push(dir);
                    settings_dirty = true;
                }
            }
        }
        if let Ok(dir) = std::env::var("MIYU_ROM_DIR") {
            let dir = PathBuf::from(dir);
            if let Ok(dir) = dir.canonicalize() {
                let dir = strip_verbatim(&dir);
                if dir.is_dir() && !settings.library_dirs.contains(&dir) {
                    settings.library_dirs.push(dir);
                    settings_dirty = true;
                }
            }
        }
        if let Ok(cwd) = std::env::current_dir() {
            let dir = cwd.join("roms");
            if dir.is_dir()
                && let Ok(dir) = dir.canonicalize()
            {
                let dir = strip_verbatim(&dir);
                if !settings.library_dirs.contains(&dir) {
                    settings.library_dirs.push(dir);
                    settings_dirty = true;
                }
            }
        }
        for dir in settings.library_dirs.clone() {
            let cleaned = strip_verbatim(&dir);
            if cleaned != dir {
                settings.library_dirs.retain(|d| d != &dir);
                if !settings.library_dirs.contains(&cleaned) {
                    settings.library_dirs.push(cleaned);
                }
                settings_dirty = true;
            }
        }
        settings.prune_recent();
        if settings_dirty && let Err(err) = settings.save() {
            eprintln!("Miyu: failed to save settings: {err}");
        }
        let audio = AudioOutput::new();
        audio.set_volume(settings.volume);
        audio.set_muted(settings.muted || !settings.audio_enabled);
        let library = scan_library(&settings.library_dirs);
        let recent = settings.recent.clone();
        let lang = settings.language.resolve();
        let theme = Theme::from_mode(settings.theme);
        let focus_handle = cx.focus_handle();
        let core = core_info();
        let path = dll_path();
        let page = options.page.unwrap_or(Page::Play);

        let mut view = Self {
            focus_handle: focus_handle.clone(),
            settings,
            lang,
            theme,
            theme_from: theme,
            theme_started: Instant::now(),
            theme_animating: false,
            page,
            overlay: None,
            session: None,
            frame_image: None,
            frame_display_size: (0.0, 0.0),
            playing: false,
            fast_forward: FastForwardState::default(),
            keys_mask: 0,
            audio,
            library,
            recent,
            stats: RuntimeStats::default(),
            slots: [None, None, None],
            toast: None,
            toast_until: None,
            toast_seq: 0,
            language_menu_open: false,
            language_menu_seq: 0,
            player_panel_open: false,
            rebind: None,
            error: None,
            core_info: core,
            dll_path: path,
            viewport_avail: (560.0, 360.0),
            accumulator: 0.0,
            measured_fps: 0.0,
            last_tick: Instant::now(),
            scratch_bgra: Vec::new(),
            scratch_xmap: Vec::new(),
            pcm_scratch: Vec::with_capacity(8192),
        };
        if let Some(rom) = options.rom {
            view.open_rom(rom, window, cx);
        }
        focus_handle.focus(window, cx);
        view
    }

    /// Start emulation from the window's frame loop: every callback runs just
    /// after a frame has been presented and schedules the next one. Driving the
    /// game clock from display vsync avoids racing an independent 8 ms timer,
    /// which can make camera motion look uneven.
    pub fn start_frame_loop(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        // GPUI does not synthesise key-ups when another window takes focus.
        // Release anything held at that moment: otherwise a D-pad key keeps
        // walking after Alt-Tab, and a held Tab leaves fast-forward latched on
        // until its next (possibly never-delivered) key-up. A latched toolbar
        // toggle intentionally survives focus changes.
        cx.observe_window_activation(window, |this, window, cx| {
            if window.is_window_active() {
                return;
            }
            let had_keys = this.keys_mask != 0;
            this.keys_mask = 0;
            if let Some(session) = this.session.as_mut() {
                session.set_keys(0);
            }
            let tab_released = this.fast_forward.set_tab_held(false);
            if tab_released {
                this.reset_emulation_clock();
            }
            if had_keys || tab_released {
                cx.notify();
            }
        })
        .detach();
        cx.on_next_frame(window, |this, window, cx| this.frame_tick(window, cx));
    }

    fn frame_tick(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        self.on_tick(window, cx);
        // Keep one callback in flight; a minimized window simply stops receiving
        // vsync callbacks and resumes when it becomes presentable again.
        cx.on_next_frame(window, |this, window, cx| this.frame_tick(window, cx));
    }

    pub fn theme(&self) -> Theme {
        if !self.theme_animating {
            return self.theme;
        }
        let elapsed = self.theme_started.elapsed().as_secs_f32();
        let progress = elapsed / THEME_TRANSITION.as_secs_f32();
        if progress >= 1.0 {
            return self.theme;
        }
        // All views read their tokens through `theme()`, so this one blend gives
        // the whole shell (sidebar, titlebar, cards and text) a real crossfade
        // without each view owning transition state. Smoothstep avoids a sharp
        // launch or stop at the two ends of the fade.
        let t = progress.clamp(0.0, 1.0);
        let eased = t * t * (3.0 - 2.0 * t);
        self.theme_from.lerp(self.theme, eased)
    }

    /// Switch the interface language and persist the preference.
    pub fn set_language(&mut self, language: Language, cx: &mut Context<Self>) {
        self.language_menu_open = false;
        if self.settings.language != language {
            self.settings.language = language;
            self.lang = language.resolve();
            let _ = self.settings.save();
            cx.notify();
        } else {
            cx.notify();
        }
    }

    /// Show or hide the language dropdown in Settings.
    pub fn toggle_language_menu(&mut self, cx: &mut Context<Self>) {
        self.language_menu_open = !self.language_menu_open;
        if self.language_menu_open {
            self.language_menu_seq = self.language_menu_seq.wrapping_add(1);
        }
        cx.notify();
    }

    /// Dismiss the language dropdown without changing the selection.
    pub fn close_language_menu(&mut self, cx: &mut Context<Self>) {
        if self.language_menu_open {
            self.language_menu_open = false;
            cx.notify();
        }
    }

    pub fn current_game(&self) -> Option<&GameInfo> {
        self.session.as_ref().map(|session| session.info())
    }

    pub fn push_toast(
        &mut self,
        message: impl Into<String>,
        kind: ToastKind,
        cx: &mut Context<Self>,
    ) {
        self.toast = Some(Toast {
            message: message.into(),
            kind,
        });
        self.toast_until = Some(Instant::now() + Duration::from_millis(2800));
        self.toast_seq = self.toast_seq.wrapping_add(1);
        cx.notify();
    }

    pub fn take_screenshot(&mut self, cx: &mut Context<Self>) {
        let Some(session) = self.session.as_mut() else {
            return;
        };
        let rom_path = session.info().path.clone();
        let (width, height) = match session.frame_bgra(&mut self.scratch_bgra) {
            Ok(dims) => dims,
            Err(err) => {
                let err = err.to_string();
                self.push_toast(
                    i18n::tf(self.lang, "Screenshot failed: {0}", &[&err]),
                    ToastKind::Error,
                    cx,
                );
                return;
            }
        };
        let mut rgba = Vec::with_capacity(width as usize * height as usize * 4);
        for pixel in self.scratch_bgra.as_chunks::<4>().0 {
            rgba.extend_from_slice(&[pixel[2], pixel[1], pixel[0], 255]);
        }
        let Some(buffer) = ImageBuffer::<Rgba<u8>, Vec<u8>>::from_raw(width, height, rgba) else {
            self.push_toast(
                self.lang.t("Screenshot failed: invalid frame").to_string(),
                ToastKind::Error,
                cx,
            );
            return;
        };
        let dir = rom_path
            .parent()
            .map(|p| p.to_path_buf())
            .unwrap_or_else(|| PathBuf::from("."));
        let stem = rom_path
            .file_stem()
            .map(|s| s.to_string_lossy().into_owned())
            .unwrap_or_else(|| "miyu".to_string());
        let mut index = 1u32;
        let mut target = dir.join(format!("{stem}-{index}.png"));
        while target.exists() && index < 10_000 {
            index += 1;
            target = dir.join(format!("{stem}-{index}.png"));
        }
        match buffer.save(&target) {
            Ok(()) => {
                let name = target
                    .file_name()
                    .map(|s| s.to_string_lossy().into_owned())
                    .unwrap_or_else(|| target.display().to_string());
                self.push_toast(
                    i18n::tf(self.lang, "Screenshot saved · {0}", &[&name]),
                    ToastKind::Success,
                    cx,
                );
            }
            Err(err) => {
                let err = err.to_string();
                self.push_toast(
                    i18n::tf(self.lang, "Screenshot failed: {0}", &[&err]),
                    ToastKind::Error,
                    cx,
                );
            }
        }
    }

    pub fn clear_error(&mut self, cx: &mut Context<Self>) {
        self.error = None;
        cx.notify();
    }

    pub fn go_page(&mut self, page: Page, window: &mut Window, cx: &mut Context<Self>) {
        if self.page != page {
            if page != Page::Play {
                self.fast_forward.clear();
                self.audio.clear();
            }
            self.page = page;
            self.overlay = None;
            self.rebind = None;
            self.language_menu_open = false;
            self.player_panel_open = false;
            // Leaving Play stops emulation; returning resumes from a fresh clock.
            // Without this the first stats window after returning would reuse the
            // old fast-forward rate as its audio playback ratio.
            self.reset_emulation_clock();
        }
        window.focus(&self.focus_handle, cx);
        cx.notify();
    }

    pub fn toggle_theme(&mut self, cx: &mut Context<Self>) {
        let next = self.settings.theme.toggled();
        self.set_theme(next, cx);
    }

    pub fn set_theme(&mut self, mode: ThemeMode, cx: &mut Context<Self>) {
        if self.settings.theme != mode {
            // Start from the currently displayed palette, so switching again
            // mid-fade continues smoothly instead of jumping to a stale colour.
            self.theme_from = self.theme();
            self.theme_started = Instant::now();
            self.theme_animating = true;
            self.settings.theme = mode;
            self.theme = Theme::from_mode(mode);
            let _ = self.settings.save();
            cx.notify();
        }
    }

    pub fn set_ff_speed(&mut self, speed: u32, cx: &mut Context<Self>) {
        let speed = speed.clamp(2, MAX_FAST_FORWARD_SPEED);
        if self.settings.fast_forward_speed != speed {
            self.settings.fast_forward_speed = speed;
            let _ = self.settings.save();
            if self.fast_forward.is_active() {
                self.reset_emulation_clock();
            }
            cx.notify();
        }
    }

    /// Restart the emulation clock. Called whenever the effective speed changes
    /// (fast-forward toggled, speed changed, paused/resumed) so wall-clock time
    /// from the old speed never produces a catch-up burst of frames.
    fn reset_emulation_clock(&mut self) {
        self.last_tick = Instant::now();
        self.accumulator = 0.0;
        // Use the nominal speed × panel-lock ratio until a fresh stats window
        // measures the new emulation rate. The partial window must be discarded
        // too: otherwise the first post-change FPS mixes old-speed/paused time
        // into its average and feeds a bogus playback ratio to the audio thread.
        self.measured_fps = 0.0;
        self.stats.window_start = self.last_tick;
        self.stats.window_frames = 0;
    }

    pub fn open_rom(&mut self, path: PathBuf, window: &mut Window, cx: &mut Context<Self>) {
        let path = if path.is_absolute() {
            path
        } else {
            std::env::current_dir().unwrap_or_default().join(path)
        };
        let info = match inspect_rom(&path) {
            Some(info) => info,
            None => {
                let path_text = path.display().to_string();
                let msg = i18n::tf(self.lang, "Not a supported ROM: {0}", &[&path_text]);
                self.error = Some(msg.clone());
                self.push_toast(msg, ToastKind::Error, cx);
                return;
            }
        };
        let rate = self.audio.sample_rate();
        match Session::open(&path, rate) {
            Ok(session) => {
                // A corrupt/mismatched sidecar is non-fatal, but it must be visible:
                // otherwise the player silently overwrites it with a fresh save.
                let save_warning = session.last_error().map(str::to_owned);
                let saved = [
                    session.saved_at(1),
                    session.saved_at(2),
                    session.saved_at(3),
                ];
                let now = now_unix();
                self.settings.touch_recent(&info, now);
                let _ = self.settings.save();
                self.recent = self.settings.recent.clone();
                self.session = Some(session);
                self.slots = saved;
                self.frame_image = None;
                self.frame_display_size = (0.0, 0.0);
                self.playing = true;
                self.fast_forward.clear();
                self.keys_mask = 0;
                self.stats = RuntimeStats::default();
                self.stats.last_error = save_warning.clone();
                self.reset_emulation_clock();
                self.overlay = None;
                self.page = Page::Play;
                self.player_panel_open = false;
                self.rebind = None;
                self.error = None;
                self.audio.clear();
                window.focus(&self.focus_handle, cx);
                if let Some(warning) = save_warning {
                    self.push_toast(warning, ToastKind::Error, cx);
                } else {
                    self.push_toast(
                        i18n::tf(self.lang, "Loaded {0}", &[&info.title]),
                        ToastKind::Success,
                        cx,
                    );
                }
            }
            Err(err) => {
                self.error = Some(err.clone());
                self.push_toast(err, ToastKind::Error, cx);
            }
        }
    }

    pub fn toggle_pause(&mut self, cx: &mut Context<Self>) {
        if self.session.is_none() {
            return;
        }
        self.playing = !self.playing;
        if !self.playing {
            self.keys_mask = 0;
            if let Some(session) = self.session.as_mut() {
                session.set_keys(0);
            }
            self.audio.clear();
        }
        // Pausing stops fast-forward; resuming always continues at normal
        // speed until the player latches the toggle or holds Tab again.
        self.fast_forward.clear();
        self.reset_emulation_clock();
        cx.notify();
    }

    /// Toggle latched fast-forward from the player toolbar. Clicking the control
    /// while paused starts the game at the selected speed in one step; clicking
    /// it again returns to normal speed. Tab hold remains an independent
    /// shortcut and its keyup never reaches this latch.
    pub fn toggle_fast_forward(&mut self, cx: &mut Context<Self>) {
        if self.page != Page::Play || self.overlay.is_some() || self.session.is_none() {
            return;
        }
        let was_paused = !self.playing;
        let changed = self.fast_forward.toggle_latched();
        if self.fast_forward.is_latched() && was_paused {
            self.playing = true;
            self.reset_emulation_clock();
            cx.notify();
            return;
        }
        if changed {
            self.reset_emulation_clock();
        }
        cx.notify();
    }

    pub fn reset_game(&mut self, cx: &mut Context<Self>) {
        let Some(session) = self.session.as_mut() else {
            return;
        };
        match session.reset() {
            Ok(()) => {
                self.audio.clear();
                self.keys_mask = 0;
                session.set_keys(0);
                // A console reset returns to normal speed; a latched toggle must
                // not carry over into the fresh session.
                self.fast_forward.clear();
                self.stats = RuntimeStats::default();
                self.error = None;
                self.reset_emulation_clock();
                self.push_toast(self.lang.t("Console reset"), ToastKind::Info, cx);
            }
            Err(err) => {
                self.push_toast(err, ToastKind::Error, cx);
            }
        }
    }

    pub fn save_slot(&mut self, slot: usize, cx: &mut Context<Self>) {
        let Some(session) = self.session.as_mut() else {
            return;
        };
        match session.save_state(slot) {
            Ok(saved_at) => {
                if (1..=3).contains(&slot) {
                    self.slots[slot - 1] = Some(saved_at);
                }
                self.push_toast(
                    i18n::tf(self.lang, "Saved state · slot {0}", &[&slot.to_string()]),
                    ToastKind::Success,
                    cx,
                );
            }
            Err(err) => {
                let err = err.to_string();
                self.push_toast(
                    i18n::tf(self.lang, "Save failed: {0}", &[&err]),
                    ToastKind::Error,
                    cx,
                );
            }
        }
    }

    pub fn load_slot(&mut self, slot: usize, window: &mut Window, cx: &mut Context<Self>) {
        let Some(session) = self.session.as_mut() else {
            return;
        };
        match session.load_state(slot) {
            Ok(()) => {
                self.audio.clear();
                self.keys_mask = 0;
                session.set_keys(0);
                if let Ok((width, height)) = session.frame_bgra(&mut self.scratch_bgra) {
                    self.update_frame_image(width, height, window)
                }
                self.fast_forward.clear();
                self.error = None;
                self.stats.last_error = None;
                self.reset_emulation_clock();
                self.push_toast(
                    i18n::tf(self.lang, "Loaded state · slot {0}", &[&slot.to_string()]),
                    ToastKind::Success,
                    cx,
                );
            }
            Err(err) => {
                self.push_toast(err, ToastKind::Error, cx);
            }
        }
    }

    pub fn quick_save(&mut self, cx: &mut Context<Self>) {
        self.save_slot(1, cx);
    }

    pub fn quick_load(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        self.load_slot(1, window, cx);
    }

    pub fn set_volume(&mut self, volume: f32, cx: &mut Context<Self>) {
        let volume = volume.clamp(0.0, 1.0);
        self.settings.volume = (volume * 20.0).round() / 20.0;
        self.audio.set_volume(self.settings.volume);
        let _ = self.settings.save();
        cx.notify();
    }

    pub fn adjust_volume(&mut self, delta: f32, cx: &mut Context<Self>) {
        self.set_volume(self.settings.volume + delta, cx);
    }

    pub fn toggle_mute(&mut self, cx: &mut Context<Self>) {
        self.settings.muted = !self.settings.muted;
        self.audio
            .set_muted(self.settings.muted || !self.settings.audio_enabled);
        if self.settings.muted {
            self.audio.clear();
        }
        let _ = self.settings.save();
        cx.notify();
    }

    pub fn toggle_audio_enabled(&mut self, cx: &mut Context<Self>) {
        self.settings.audio_enabled = !self.settings.audio_enabled;
        self.audio
            .set_muted(self.settings.muted || !self.settings.audio_enabled);
        if !self.settings.audio_enabled {
            self.audio.clear();
        }
        let _ = self.settings.save();
        cx.notify();
    }

    pub fn toggle_pixel_scale(&mut self, cx: &mut Context<Self>) {
        self.settings.integer_scale = !self.settings.integer_scale;
        let _ = self.settings.save();
        cx.notify();
    }

    pub fn rescan_library(&mut self, cx: &mut Context<Self>) {
        self.settings.prune_recent();
        let _ = self.settings.save();
        self.recent = self.settings.recent.clone();
        self.library = scan_library(&self.settings.library_dirs);
        self.push_toast(
            i18n::library_refreshed(self.lang, self.library.len()),
            ToastKind::Info,
            cx,
        );
    }

    pub fn remove_library_dir(&mut self, dir: &Path, cx: &mut Context<Self>) {
        self.settings.library_dirs.retain(|d| d != dir);
        let _ = self.settings.save();
        self.library = scan_library(&self.settings.library_dirs);
        self.push_toast(
            self.lang.t("Folder removed from library"),
            ToastKind::Info,
            cx,
        );
    }

    pub fn open_browser(&mut self, mode: BrowserMode, cx: &mut Context<Self>) {
        self.player_panel_open = false;
        let start = default_open_dir(self.settings.last_dir.as_deref());
        self.overlay = Some(Overlay::FileBrowser(BrowserState::open(Some(start), mode)));
        self.language_menu_open = false;
        self.fast_forward.clear();
        self.audio.clear();
        self.reset_emulation_clock();
        cx.notify();
    }

    pub fn close_overlay(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        if let Some(Overlay::FileBrowser(browser)) = &self.overlay {
            self.settings.last_dir = Some(browser.dir.clone());
            let _ = self.settings.save();
        }
        self.overlay = None;
        self.rebind = None;
        self.reset_emulation_clock();
        window.focus(&self.focus_handle, cx);
        cx.notify();
    }

    pub fn browser_navigate(&mut self, dir: PathBuf, cx: &mut Context<Self>) {
        if let Some(Overlay::FileBrowser(browser)) = &mut self.overlay {
            browser.navigate(dir);
            self.settings.last_dir = Some(browser.dir.clone());
            cx.notify();
        }
    }

    pub fn browser_up(&mut self, cx: &mut Context<Self>) {
        if let Some(Overlay::FileBrowser(browser)) = &mut self.overlay {
            browser.go_up();
            self.settings.last_dir = Some(browser.dir.clone());
            cx.notify();
        }
    }

    pub fn browser_reload(&mut self, cx: &mut Context<Self>) {
        if let Some(Overlay::FileBrowser(browser)) = &mut self.overlay {
            browser.reload();
            cx.notify();
        }
    }

    pub fn browser_entry_clicked(
        &mut self,
        index: usize,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        let Some(Overlay::FileBrowser(browser)) = &self.overlay else {
            return;
        };
        let Some(entry) = browser.entries.get(index).cloned() else {
            return;
        };
        let mode = browser.mode;
        if entry.is_dir {
            self.browser_navigate(entry.path, cx);
            return;
        }
        if mode == BrowserMode::OpenRom {
            self.settings.last_dir = Some(browser.dir.clone());
            let _ = self.settings.save();
            self.overlay = None;
            self.open_rom(entry.path, window, cx);
        }
    }

    pub fn browser_select_folder(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        let Some(Overlay::FileBrowser(browser)) = &self.overlay else {
            return;
        };
        if browser.mode != BrowserMode::AddFolder {
            return;
        }
        let dir = browser.dir.clone();
        self.settings.last_dir = Some(dir.clone());
        if !self.settings.library_dirs.contains(&dir) {
            self.settings.library_dirs.push(dir);
        }
        let _ = self.settings.save();
        self.overlay = None;
        self.library = scan_library(&self.settings.library_dirs);
        self.reset_emulation_clock();
        window.focus(&self.focus_handle, cx);
        self.push_toast(
            i18n::library_folder_added(self.lang, self.library.len()),
            ToastKind::Success,
            cx,
        );
    }

    pub fn begin_rebind(&mut self, button: GameButton, cx: &mut Context<Self>) {
        self.rebind = Some(button);
        cx.notify();
    }

    pub fn reset_keymap(&mut self, cx: &mut Context<Self>) {
        self.settings.keymap.reset();
        self.rebind = None;
        let _ = self.settings.save();
        self.push_toast(
            self.lang.t("Controls reset to defaults"),
            ToastKind::Info,
            cx,
        );
    }

    pub fn shutdown(&mut self) {
        if let Some(session) = self.session.as_mut() {
            let _ = session.save_battery();
        }
        let _ = self.settings.save();
    }

    /// Show or hide the floating player drawer (session stats, save slots and
    /// the current control map).
    pub fn toggle_player_panel(&mut self, cx: &mut Context<Self>) {
        if self.page == Page::Play && self.session.is_some() && self.overlay.is_none() {
            self.player_panel_open = !self.player_panel_open;
            self.language_menu_open = false;
            cx.notify();
        }
    }

    pub fn on_key_down(
        &mut self,
        event: &KeyDownEvent,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        let key = event.keystroke.key.to_lowercase();
        let ctrl = event.keystroke.modifiers.control;
        let alt = event.keystroke.modifiers.alt;
        let platform = event.keystroke.modifiers.platform;
        let first = !event.is_held;

        if let Some(button) = self.rebind {
            if key == "escape" {
                self.rebind = None;
                cx.notify();
                return;
            }
            if !first {
                // Auto-repeat while waiting must not bind the held key.
                return;
            }
            if matches!(
                key.as_str(),
                "control" | "alt" | "shift" | "platform" | "function" | "win" | "cmd" | "super"
            ) {
                return;
            }
            let old_key = self.settings.keymap.get(button).to_string();
            for other in GameButton::ALL {
                if other != button && self.settings.keymap.get(other) == key {
                    self.settings.keymap.set(other, old_key.clone());
                }
            }
            self.settings.keymap.set(button, key.clone());
            self.rebind = None;
            let _ = self.settings.save();
            self.push_toast(
                i18n::tf(
                    self.lang,
                    "{0} is now bound to {1}",
                    &[i18n::button_label(self.lang, button), &pretty_key(&key)],
                ),
                ToastKind::Info,
                cx,
            );
            return;
        }

        if first && key == "escape" && self.language_menu_open && self.overlay.is_none() {
            self.close_language_menu(cx);
            return;
        }

        if first && key == "escape" && self.player_panel_open && self.overlay.is_none() {
            self.player_panel_open = false;
            cx.notify();
            return;
        }

        if first && ctrl {
            if key == "o" {
                self.open_browser(BrowserMode::OpenRom, cx);
                return;
            }
            if key == "," {
                self.go_page(Page::Settings, window, cx);
                return;
            }
            if key == "r" {
                self.reset_game(cx);
                return;
            }
            if key == "p" {
                if self.page == Page::Play && self.session.is_some() {
                    self.toggle_pause(cx);
                }
                return;
            }
        }

        // A key explicitly bound to a game button wins over the default action
        // shortcuts while a ROM is running (for example, binding a button to
        // F5 or Tab must reach the core rather than being swallowed by the
        // fixed shortcut that normally owns that key). Ctrl shortcuts, Escape
        // and overlay navigation remain reserved.
        let bound_game_key = self.page == Page::Play
            && self.session.is_some()
            && self.overlay.is_none()
            && !ctrl
            && !alt
            && !platform
            && self.settings.keymap.mask_for(&key).is_some();

        if first && key == "f11" && !ctrl && !alt && !bound_game_key {
            window.toggle_fullscreen();
            return;
        }

        if key == "escape" && first {
            if self.overlay.is_some() {
                self.close_overlay(window, cx);
                return;
            }
            if self.page != Page::Play {
                self.go_page(Page::Play, window, cx);
                return;
            }
        }

        if self.overlay.is_some() {
            if first && key == "backspace" {
                self.browser_up(cx);
                return;
            }
            return;
        }

        if key == "tab" && !ctrl && !alt && !platform && !bound_game_key {
            // Hold-Tab is an additional shortcut on top of the latched toolbar
            // toggle. It only records the hold, so releasing Tab can never
            // cancel a latched toggle. Auto-repeat keydowns change nothing and
            // therefore do not reset the frame clock again.
            if self.page == Page::Play
                && self.session.is_some()
                && self.playing
                && self.fast_forward.set_tab_held(true)
            {
                self.reset_emulation_clock();
                cx.notify();
            }
            return;
        }

        if key == "space" && !ctrl && !alt && first && !bound_game_key {
            if self.page == Page::Play && self.session.is_some() {
                self.toggle_pause(cx);
            }
            return;
        }

        if first && !ctrl && !alt && !platform && !bound_game_key {
            if key == "f5" {
                self.quick_save(cx);
                return;
            }
            if key == "f9" {
                self.quick_load(window, cx);
                return;
            }
            if key == "f12" {
                self.take_screenshot(cx);
                return;
            }
        }

        if self.page == Page::Play
            && self.session.is_some()
            && !ctrl
            && !alt
            && !platform
            && let Some(mask) = self.settings.keymap.mask_for(&key)
            && self.keys_mask & mask == 0
        {
            self.keys_mask |= mask;
            if let Some(session) = self.session.as_mut() {
                session.set_keys(self.keys_mask);
            }
        }
    }

    pub fn on_key_up(&mut self, event: &KeyUpEvent, _window: &mut Window, cx: &mut Context<Self>) {
        let key = event.keystroke.key.to_lowercase();
        if key == "tab" && self.settings.keymap.mask_for(&key).is_none() {
            // Only the hold state ends here. When the toolbar toggle is latched
            // the effective state stays active, so Tab keyup never cancels it.
            if self.fast_forward.set_tab_held(false) {
                self.reset_emulation_clock();
                cx.notify();
            }
            return;
        }
        // Key-ups always release the game mask, even while rebind mode is
        // waiting or a modal is open: a key held when another control took
        // focus must not stay pressed after it is released.
        if let Some(mask) = self.settings.keymap.mask_for(&key)
            && self.keys_mask & mask != 0
        {
            self.keys_mask &= !mask;
            if let Some(session) = self.session.as_mut() {
                session.set_keys(self.keys_mask);
            }
            cx.notify();
        }
    }

    fn on_tick(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        let now = Instant::now();
        let mut dirty = false;
        if self.theme_animating {
            if self.theme_started.elapsed() >= THEME_TRANSITION {
                self.theme_animating = false;
            }
            // Keep repainting while the palette interpolates; this runs off the
            // same vsync callback as the emulation loop and stops when settled.
            dirty = true;
        }
        if let Some(until) = self.toast_until
            && now >= until
        {
            self.toast = None;
            self.toast_until = None;
            dirty = true;
        }

        let should_run = self.page == Page::Play
            && self.overlay.is_none()
            && self.playing
            && self.session.is_some();
        let fast_forward = self.fast_forward.is_active();
        let speed = effective_speed(fast_forward, self.settings.fast_forward_speed) as f32;
        // A 60 Hz panel refreshes at 60.000 Hz while the handheld runs at
        // 59.7275 Hz. Pacing the emulator to the panel's real interval avoids
        // the 0.45% drift that used to force a two-frame tick (and therefore a
        // skipped image) every ~3.7 seconds. The audio thread consumes source
        // frames by the same tiny extra factor so its queue stays balanced.
        // Displays far from 60 Hz keep the native handheld interval; their
        // presentation cadence is handled by the rounded accumulator below.
        let display_interval = window
            .refresh_interval(cx)
            .map(|interval| interval.as_secs_f32())
            .filter(|seconds| *seconds > 0.0)
            .map(|seconds| 1.0 / seconds)
            .filter(|hz| (58.0..=61.0).contains(hz))
            .map(|hz| 1.0 / hz);
        let frame_interval = display_interval.unwrap_or(FRAME_DURATION);
        let nominal_ratio = speed * FRAME_DURATION / frame_interval;
        let audio_ratio = playback_ratio(self.measured_fps, nominal_ratio);
        // The audio thread consumes source frames by the emulation-speed factor
        // (including the small panel-lock correction), so music and effects
        // follow the actual frame rate instead of accumulating in the queue.
        self.audio
            .set_playback_speed(if should_run { audio_ratio } else { 1.0 });
        if !should_run {
            self.last_tick = now;
            self.accumulator = 0.0;
            // Paused/covered ticks are not part of any rate measurement: keep
            // the window empty so resuming starts from the nominal ratio and a
            // clean 0.5 s measurement of the new rate.
            self.measured_fps = 0.0;
            self.stats.window_start = now;
            self.stats.window_frames = 0;
            if dirty {
                cx.notify();
            }
            return;
        }

        let dt = now.duration_since(self.last_tick).as_secs_f32().min(0.1);
        self.last_tick = now;
        self.accumulator += dt * speed;
        let max_steps = max_frames_per_tick(fast_forward);
        let steps_requested = steps_for_tick(&mut self.accumulator, frame_interval, max_steps);
        let mut steps = 0u32;
        let mut error: Option<String> = None;
        let mut pcm = std::mem::take(&mut self.pcm_scratch);
        pcm.clear();
        // Wall clock for the whole CPU-side tick (core, PCM drain, BGRA
        // conversion, upscale + image handoff and audio enqueue). `frame_ms`
        // reports this per emulated frame, not just `run_frame`: the upscale and
        // texture handoff used to be invisible to the drawer stat even though
        // they dominate the per-tick budget.
        let work_started = Instant::now();

        while steps < steps_requested {
            let Some(session) = self.session.as_mut() else {
                break;
            };
            match session.run_frame() {
                Ok(()) => {}
                Err(err) => {
                    error = Some(err);
                    break;
                }
            }
            steps += 1;
            session.drain_audio(&mut pcm);
        }

        if steps > 0 {
            // Only enqueue when a real device thread can consume it. A silent
            // fallback sink or a device that failed mid-session would otherwise
            // keep filling to the cap and dropping the oldest audio forever.
            if self.settings.audio_enabled && self.audio.available() {
                self.audio.push_interleaved(&pcm);
            }
            pcm.clear();
            if let Some(session) = self.session.as_mut() {
                match session.frame_bgra(&mut self.scratch_bgra) {
                    Ok((width, height)) => {
                        self.update_frame_image(width, height, window);
                        self.stats.frames += u64::from(steps);
                    }
                    Err(err) => {
                        error = Some(err);
                    }
                }
            }
            let work_ms = work_started.elapsed().as_secs_f32() * 1000.0 / steps.max(1) as f32;
            self.stats.frame_ms = if self.stats.frame_ms <= 0.0 {
                work_ms
            } else {
                self.stats.frame_ms * 0.9 + work_ms * 0.1
            };
            self.stats.window_frames += steps;
            let elapsed = now.duration_since(self.stats.window_start).as_secs_f32();
            if elapsed >= 0.5 {
                self.stats.fps = self.stats.window_frames as f32 / elapsed;
                self.measured_fps = self.stats.fps;
                self.stats.window_start = now;
                self.stats.window_frames = 0;
            }
            dirty = true;
        }
        self.pcm_scratch = pcm;
        if let Some(err) = error {
            self.playing = false;
            self.fast_forward.clear();
            self.stats.last_error = Some(err.clone());
            self.error = Some(err.clone());
            self.audio.clear();
            self.push_toast(err, ToastKind::Error, cx);
            dirty = true;
        }
        if dirty {
            cx.notify();
        }
    }

    fn update_frame_image(&mut self, width: u32, height: u32, window: &Window) {
        if width == 0
            || height == 0
            || self.scratch_bgra.len() < width as usize * height as usize * 4
        {
            return;
        }
        let sf = window.scale_factor().max(0.5);
        let (avail_w, avail_h) = self.viewport_avail;
        let avail_px_w = (avail_w * sf).max(64.0);
        let avail_px_h = (avail_h * sf).max(64.0);
        let (target_w, target_h) = if self.settings.integer_scale {
            let fit = (avail_px_w / width as f32).min(avail_px_h / height as f32);
            let scale = fit.floor().max(1.0);
            (
                (width as f32 * scale).round() as u32,
                (height as f32 * scale).round() as u32,
            )
        } else {
            let fit = (avail_px_w / width as f32).min(avail_px_h / height as f32);
            (
                (width as f32 * fit).round().max(1.0) as u32,
                (height as f32 * fit).round().max(1.0) as u32,
            )
        };
        let target_w = target_w.max(1);
        let target_h = target_h.max(1);
        let sw = width as usize;
        let sh = height as usize;
        let dw = target_w as usize;
        let dh = target_h as usize;
        // The scaled RGBA buffer is handed to the `RenderImage` and uploaded as a
        // new GPU atlas tile, so there is nothing reusable to keep between frames.
        // Only the small x lookup table is recycled.
        let mut xmap = std::mem::take(&mut self.scratch_xmap);
        let out = scale_nearest_bgra(&self.scratch_bgra, sw, sh, dw, dh, &mut xmap);
        self.scratch_xmap = xmap;
        let buffer = ImageBuffer::<Rgba<u8>, Vec<u8>>::from_raw(target_w, target_h, out);
        if let Some(buffer) = buffer {
            let frame = Frame::new(buffer);
            self.frame_image = Some(Arc::new(RenderImage::new(vec![frame])));
            self.frame_display_size = (target_w as f32 / sf, target_h as f32 / sf);
        }
    }
}

impl Render for AppView {
    fn render(&mut self, window: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        // The player is deliberately an always-dark "theater": it pulls the
        // whole chrome into Theme::dark so the game frame is the brightest thing
        // on screen, whatever theme the library uses.
        let playing_screen = self.page == Page::Play && self.session.is_some();
        let theme = if playing_screen {
            Theme::dark()
        } else {
            self.theme()
        };
        let mut root = div()
            .id("miyu-app")
            .relative()
            .flex()
            .flex_col()
            .size_full()
            .bg(rgb(theme.bg))
            .text_color(rgb(theme.text))
            .font_family(crate::theme::FONT_SANS)
            .text_size(px(14.0))
            .track_focus(&self.focus_handle)
            .on_key_down(cx.listener(Self::on_key_down))
            .on_key_up(cx.listener(Self::on_key_up))
            .on_mouse_down(
                MouseButton::Left,
                cx.listener(|this, _: &MouseDownEvent, window, cx| {
                    window.focus(&this.focus_handle, cx);
                    // Clicking anywhere outside a binding row disarms the waiting
                    // "press a key" state; clicking a row again re-arms it on its
                    // click handler after this mouse-down bubbles through the root.
                    if this.rebind.take().is_some() {
                        cx.notify();
                    }
                    this.close_language_menu(cx);
                }),
            );
        let mut shell = div().flex().flex_row().flex_1().min_h(px(0.0)).w_full();
        if !playing_screen {
            shell = shell.child(self.render_sidebar(window, cx));
        }
        shell = shell.child(
            div()
                .flex()
                .flex_col()
                .flex_1()
                .min_w(px(0.0))
                .min_h(px(0.0))
                .h_full()
                .child(self.render_titlebar(window, cx))
                .child(self.render_main(window, cx)),
        );
        root = root.child(shell);
        if let Some(overlay) = self.render_overlay(window, cx) {
            root = root.child(overlay);
        }
        if let Some(toast) = self.render_toast(cx) {
            root = root.child(toast);
        }
        root
    }
}

impl Drop for AppView {
    fn drop(&mut self) {
        self.shutdown();
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn latched_toggle_turns_fast_forward_on_and_off() {
        let mut ff = FastForwardState::default();
        assert!(!ff.is_active());
        assert!(!ff.is_latched());
        assert!(!ff.is_tab_held());

        assert!(ff.toggle_latched());
        assert!(ff.is_active());
        assert!(ff.is_latched());
        assert!(!ff.is_tab_held());

        assert!(ff.toggle_latched());
        assert!(!ff.is_active());
        assert!(!ff.is_latched());
    }

    #[test]
    fn tab_keyup_never_cancels_a_latched_toggle() {
        let mut ff = FastForwardState::default();
        // Click the toolbar toggle on, then tap Tab while it is already active.
        assert!(ff.toggle_latched());
        assert!(!ff.set_tab_held(true), "effective state was already active");
        assert!(!ff.set_tab_held(false), "Tab keyup must leave it active");
        assert!(ff.is_active());
        assert!(ff.is_latched());
        assert!(!ff.is_tab_held());

        // Holding Tab first and clicking the toggle on, then releasing Tab,
        // keeps the latched fast-forward running as well.
        let mut ff = FastForwardState::default();
        assert!(ff.set_tab_held(true));
        assert!(!ff.toggle_latched(), "still active through the Tab hold");
        assert!(ff.is_latched());
        assert!(!ff.set_tab_held(false));
        assert!(ff.is_active());
        assert!(ff.is_latched());

        // Clicking the latched toggle off while Tab is still held keeps the
        // hold-driven fast-forward alive until Tab is released.
        let mut ff = FastForwardState::default();
        assert!(ff.toggle_latched());
        assert!(!ff.set_tab_held(true), "already active through the latch");
        assert!(!ff.toggle_latched(), "Tab still holds it active");
        assert!(!ff.is_latched());
        assert!(ff.is_active());
        assert!(ff.set_tab_held(false));
        assert!(!ff.is_active());
    }

    #[test]
    fn holding_tab_fast_forwards_without_latching() {
        let mut ff = FastForwardState::default();
        assert!(ff.set_tab_held(true));
        assert!(ff.is_active());
        assert!(!ff.is_latched());
        assert!(ff.is_tab_held());
        // Auto-repeat keydowns are not new transitions.
        assert!(!ff.set_tab_held(true));

        assert!(ff.set_tab_held(false));
        assert!(!ff.is_active());
        assert!(!ff.is_tab_held());
        // A stray keyup after the hold already ended is harmless.
        assert!(!ff.set_tab_held(false));
    }

    #[test]
    fn clearing_stops_both_sources_and_ignores_a_later_tab_keyup() {
        let mut ff = FastForwardState::default();
        assert!(!ff.clear(), "nothing to clear on a fresh state");
        assert!(ff.toggle_latched());
        assert!(!ff.set_tab_held(true), "already active through the latch");
        assert!(ff.is_tab_held());
        assert!(ff.clear());
        assert!(!ff.is_active());
        assert!(!ff.is_latched());
        assert!(!ff.is_tab_held());
        assert!(!ff.clear());
        assert!(
            !ff.set_tab_held(false),
            "keyup after pause/reset is a no-op"
        );
        assert!(!ff.is_active());

        // A tab-only hold is cleared just the same.
        let mut ff = FastForwardState::default();
        assert!(ff.set_tab_held(true));
        assert!(ff.clear());
        assert!(!ff.is_active());
    }

    #[test]
    fn effective_speed_and_frame_budget_follow_the_effective_state() {
        assert_eq!(effective_speed(false, 6), 1);
        assert_eq!(effective_speed(false, 1), 1);
        assert_eq!(effective_speed(true, 2), 2);
        assert_eq!(effective_speed(true, 3), 3);
        assert_eq!(effective_speed(true, 4), 4);
        assert_eq!(effective_speed(true, 6), 6);
        assert_eq!(effective_speed(true, 8), 8);
        assert_eq!(effective_speed(true, 9), 9);
        assert_eq!(effective_speed(true, 10), 10);
        assert_eq!(effective_speed(true, 1), 2);
        assert_eq!(effective_speed(true, 99), MAX_FAST_FORWARD_SPEED);
        // Half-rate (unfocused/background) callbacks at 10x need 20 frames/tick;
        // the budget leaves headroom above that, so pin both numbers here.
        assert_eq!(max_frames_per_tick(false), 4);
        assert_eq!(max_frames_per_tick(true), 24);
        assert_eq!(FAST_FORWARD_SPEEDS, [2, 3, 4, 5, 6, 7, 8, 9, 10]);
    }

    #[test]
    fn steps_for_tick_locks_one_frame_per_vsync_and_absorbs_jitter() {
        let interval = 1.0 / 60.0;
        // 60 Hz panel with sub-millisecond callback jitter: exactly one frame
        // every tick, instead of one tick accumulating a two-frame skip.
        let mut accumulator = 0.0f32;
        let mut steps = Vec::new();
        for tick in 0..600 {
            let jitter = match tick % 3 {
                0 => 0.0004,
                1 => -0.0003,
                _ => -0.0001,
            };
            accumulator += interval + jitter;
            steps.push(steps_for_tick(&mut accumulator, interval, NORMAL_MAX_STEPS));
        }
        assert!(steps.iter().all(|&step| step == 1), "{steps:?}");
        assert!(accumulator.abs() <= interval * 0.5 + 0.001);

        // A missed vsync at normal speed catches up two frames; the leftover
        // phase stays bounded so a long stall cannot bank a catch-up burst.
        let mut accumulator = interval;
        assert_eq!(
            steps_for_tick(&mut accumulator, interval, NORMAL_MAX_STEPS),
            1
        );
        accumulator += interval * 2.0;
        assert_eq!(
            steps_for_tick(&mut accumulator, interval, NORMAL_MAX_STEPS),
            2
        );
        assert!(accumulator.abs() <= interval * 0.5);
        let mut stalled = 0.5f32;
        assert_eq!(steps_for_tick(&mut stalled, interval, NORMAL_MAX_STEPS), 4);
        assert!(stalled.abs() <= interval * 0.5);

        // Fast-forward scales the rounded budget: 10x on a 60 Hz callback is
        // ten emulated frames, and a half-rate 30 Hz callback is twenty.
        let mut accumulator = interval * 10.0;
        assert_eq!(
            steps_for_tick(&mut accumulator, interval, FAST_FORWARD_MAX_STEPS),
            10
        );
        accumulator += interval * 2.0 * 10.0;
        assert_eq!(
            steps_for_tick(&mut accumulator, interval, FAST_FORWARD_MAX_STEPS),
            20
        );

        // Without a 60 Hz display lock the native handheld interval is used:
        // 60 Hz callbacks occasionally hold a frame (zero steps) rather than
        // running two frames in one tick, so the image never advances by two.
        let mut accumulator = 0.0f32;
        let (mut held, mut single, mut doubled) = (0, 0, 0);
        for _ in 0..600 {
            accumulator += 1.0 / 60.0;
            match steps_for_tick(&mut accumulator, FRAME_DURATION, NORMAL_MAX_STEPS) {
                0 => held += 1,
                1 => single += 1,
                2 => doubled += 1,
                _ => {}
            }
        }
        assert_eq!(doubled, 0);
        assert!(single >= 590, "single {single}");
        assert!(held >= 1, "held {held}");
    }

    #[test]
    fn nearest_upscale_copies_whole_bgra_pixels() {
        // 2×2 source, 4×4 destination: each source pixel becomes a 2×2 block.
        let src: Vec<u8> = vec![
            1, 2, 3, 0x81, 4, 5, 6, 0x82, // top row: A B
            7, 8, 9, 0x83, 10, 11, 12, 0x84, // bottom row: C D
        ];
        let mut xmap = Vec::new();
        let out = scale_nearest_bgra(&src, 2, 2, 4, 4, &mut xmap);
        assert_eq!(xmap, [0, 0, 1, 1]);
        assert_eq!(out.len(), 4 * 4 * 4);
        let pixel = |x: usize, y: usize| &out[(y * 4 + x) * 4..(y * 4 + x) * 4 + 4];
        assert_eq!(pixel(0, 0), [1, 2, 3, 0x81]);
        assert_eq!(pixel(1, 1), [1, 2, 3, 0x81]);
        assert_eq!(pixel(2, 0), [4, 5, 6, 0x82]);
        assert_eq!(pixel(3, 1), [4, 5, 6, 0x82]);
        assert_eq!(pixel(0, 2), [7, 8, 9, 0x83]);
        assert_eq!(pixel(1, 3), [7, 8, 9, 0x83]);
        assert_eq!(pixel(2, 2), [10, 11, 12, 0x84]);
        assert_eq!(pixel(3, 3), [10, 11, 12, 0x84]);
        // Reusing the lookup table replaces its previous contents.
        let small = scale_nearest_bgra(&src, 2, 2, 1, 1, &mut xmap);
        assert_eq!(xmap, [0]);
        assert_eq!(small, [1, 2, 3, 0x81]);
    }

    #[test]
    fn playback_ratio_follows_the_measured_emulation_rate() {
        let nominal_60 = 60.0 * FRAME_DURATION;
        // A 60 Hz panel locked to one frame per refresh consumes at 60 Hz.
        assert!((playback_ratio(60.0, nominal_60) - nominal_60).abs() < 1.0e-6);
        // Drift between the reported refresh and the actual callback cadence is
        // absorbed by following the measured rate instead of the nominal one.
        let drift = playback_ratio(59.94, nominal_60);
        assert!(drift < nominal_60);
        assert!((drift - 59.94 * FRAME_DURATION).abs() < 1.0e-6);
        // Fast-forward follows measured emulated frames/s (e.g. 3 × 60).
        let fast = playback_ratio(180.0, 3.0 * nominal_60);
        assert!((fast - 180.0 * FRAME_DURATION).abs() < 1.0e-6);
        // Before the first stats window, keep the nominal speed × lock ratio.
        assert_eq!(playback_ratio(0.0, 1.25), 1.25);
        assert_eq!(playback_ratio(f32::NAN, 1.25), 1.25);
    }
}
