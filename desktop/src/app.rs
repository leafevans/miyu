// SPDX-License-Identifier: MPL-2.0
//! Root application state, input handling and the ~59.73 Hz emulation loop.

use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use gpui::prelude::*;
use gpui::{
    Context, FocusHandle, IntoElement, KeyDownEvent, KeyUpEvent, MouseButton, MouseDownEvent,
    MouseMoveEvent, ParentElement, Render, RenderImage, Styled, Window, div, px, rgb,
};
use image::{Frame, ImageBuffer, Rgba};

use crate::audio::AudioOutput;
use crate::browser::{BrowserMode, BrowserState, default_open_dir};
use crate::i18n::{self, Lang, Language};
use crate::library::{GameInfo, inspect_rom, scan_library, state_key};
use crate::runtime::{CoreInfo, Session, core_info, dll_path};
use crate::settings::{
    APP_NAME, FillMode, GameButton, MAX_FAST_FORWARD_SPEED, RecentEntry, Settings, ThemeMode,
    pretty_key,
};
use crate::theme::Theme;

/// Keep stored recent titles in sync with the derived display names from the
/// library scan (old settings files may still carry a stale cartridge-header
/// title such as "POKEMON FIRE" for a Chinese hack named 宝可梦水银).
fn sync_recent_titles(library: &[GameInfo], recent: &mut [RecentEntry]) -> bool {
    let mut changed = false;
    for entry in recent.iter_mut() {
        let key = state_key(&entry.path);
        let title = library
            .iter()
            .find(|game| state_key(&game.path) == key)
            .map(|game| game.title.clone())
            .or_else(|| inspect_rom(&entry.path).map(|info| info.title));
        if let Some(title) = title
            && entry.title != title
        {
            entry.title = title;
            changed = true;
        }
    }
    changed
}

/// Width of the dark bookshelf spine that replaces the old wide sidebar.
pub const SIDEBAR_WIDTH: f32 = 84.0;
/// The titlebar now doubles as each page's top bar (breadcrumb/actions or the
/// player's now-playing strip).
pub const TITLEBAR_HEIGHT: f32 = 76.0;
pub const MAIN_PAD_X: f32 = 40.0;
pub const MAIN_PAD_BOTTOM: f32 = 16.0;
/// How long the floating full-window chrome stays revealed after the last
/// mouse movement (or after the pointer leaves it) before auto-hiding.
pub const PLAYER_CHROME_IDLE: Duration = Duration::from_millis(2600);
/// Height of the floating top strip; a pointer resting within it keeps the
/// title bar revealed.
pub const PLAYER_CHROME_TOP_H: f32 = TITLEBAR_HEIGHT;
/// Height of the floating bottom strip (dock, caption and legend with their
/// padding, see `views/player.rs`); a pointer resting on a control keeps it
/// revealed so a click never lands on chrome that vanished under the cursor.
pub const PLAYER_CHROME_BOTTOM_H: f32 = 140.0;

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

/// Visibility state of the floating title bar / dock in the full-window player.
///
/// Chrome is revealed by pointer movement and hides again after
/// [`PLAYER_CHROME_IDLE`] of pointer inactivity. While the pointer rests on the
/// top or bottom chrome strip the deadline keeps moving, so a stationary
/// pointer over a button never sees the controls vanish; pausing, opening the
/// drawer or a modal keeps the chrome on screen unconditionally.
#[derive(Clone, Copy, Debug)]
pub struct PlayerChrome {
    shown: bool,
    hide_at: Option<Instant>,
}

impl Default for PlayerChrome {
    fn default() -> Self {
        Self::new()
    }
}

impl PlayerChrome {
    /// Start revealed (the first frames after opening a ROM show the chrome,
    /// then the idle timer starts).
    pub const fn new() -> Self {
        Self {
            shown: true,
            hide_at: None,
        }
    }

    /// Whether the chrome should currently be painted.
    pub const fn shown(&self) -> bool {
        self.shown
    }

    /// When the current reveal will auto-hide, if a timer is running.
    pub const fn hide_at(&self) -> Option<Instant> {
        self.hide_at
    }

    /// Reveal the chrome (e.g. on pointer movement or after a shortcut). When
    /// `auto_hide` is allowed this also restarts the idle timer; otherwise the
    /// chrome stays up (paused, drawer or modal open). Returns `true` when the
    /// visibility changed, so the caller can restart the fade-in animation.
    pub fn reveal(&mut self, now: Instant, auto_hide: bool) -> bool {
        let changed = !self.shown;
        self.shown = true;
        self.hide_at = auto_hide.then(|| now + PLAYER_CHROME_IDLE);
        changed
    }

    /// Advance the idle timer. Returns `true` when the chrome was hidden by
    /// this tick, so the caller can request a repaint. With `auto_hide` off the
    /// chrome is forced visible; with the pointer over the chrome strip the
    /// deadline is pushed forward; a fresh reveal with no timer gets one.
    pub fn tick(&mut self, now: Instant, auto_hide: bool, pointer_over_chrome: bool) -> bool {
        if !auto_hide {
            let changed = !self.shown;
            self.shown = true;
            self.hide_at = None;
            return changed;
        }
        if !self.shown {
            self.hide_at = None;
            return false;
        }
        match self.hide_at {
            None => {
                self.hide_at = Some(now + PLAYER_CHROME_IDLE);
                false
            }
            Some(_) if pointer_over_chrome => {
                self.hide_at = Some(now + PLAYER_CHROME_IDLE);
                false
            }
            Some(deadline) if now >= deadline => {
                self.shown = false;
                self.hide_at = None;
                true
            }
            Some(_) => false,
        }
    }
}

/// Logical size of the player stage.
///
/// With the full-window player on the stage is the whole client area, so the
/// game runs edge to edge behind the floating chrome. With it off the original
/// shaped theater is kept: the stage reserves the title bar, dock, caption and
/// bottom margins and is capped at 78% of the window width.
pub fn player_stage_size(vp_w: f32, vp_h: f32, game_aspect: f32, fill_window: bool) -> (f32, f32) {
    let vp_w = vp_w.max(1.0);
    let vp_h = vp_h.max(1.0);
    if fill_window {
        return (vp_w, vp_h);
    }
    let aspect = if game_aspect.is_finite() && game_aspect > 0.0 {
        game_aspect
    } else {
        160.0 / 144.0
    };
    let dock_h = 64.0;
    let caption_h = 18.0;
    let avail_h =
        (vp_h - TITLEBAR_HEIGHT - dock_h - caption_h - 8.0 - 24.0 - 10.0 - 18.0).max(120.0);
    let max_stage_w = (vp_w - 80.0).max(200.0).min(vp_w * 0.78);
    let stage_w = (avail_h * aspect).min(max_stage_w).max(220.0);
    (stage_w, stage_w / aspect)
}

/// Target device-pixel size of the scaled game frame.
///
/// `fill_mode = Some(mode)` applies the full-window mapping: `Fit` contains the
/// frame inside the window, `Cover` fills every pixel at the game's aspect
/// (cropping overflow) and `Stretch` fills every pixel ignoring aspect. `None`
/// is the framed theater, which always fits the image inside its stage.
/// `integer_scale` rounds Fit down to a whole multiple (so the whole frame
/// stays visible) and Cover up to a whole multiple that still covers the
/// window; Stretch ignores it because no integer scale preserves its aspect.
/// Non-integer Fit never exceeds the available area: the limiting axis is
/// floored and the other axis is rounded and clamped to the space left.
pub fn frame_target_size(
    avail_px_w: f32,
    avail_px_h: f32,
    src_w: u32,
    src_h: u32,
    integer_scale: bool,
    fill_mode: Option<FillMode>,
) -> (u32, u32) {
    let avail_w = if avail_px_w.is_finite() {
        avail_px_w.max(1.0)
    } else {
        1.0
    };
    let avail_h = if avail_px_h.is_finite() {
        avail_px_h.max(1.0)
    } else {
        1.0
    };
    let sw = src_w.max(1) as f32;
    let sh = src_h.max(1) as f32;
    let fit = (avail_w / sw).min(avail_h / sh);
    match fill_mode {
        Some(FillMode::Stretch) => (
            avail_w.round().max(1.0) as u32,
            avail_h.round().max(1.0) as u32,
        ),
        Some(FillMode::Cover) => {
            let cover = (avail_w / sw).max(avail_h / sh);
            let scale = if integer_scale {
                cover.ceil().max(1.0)
            } else {
                cover
            };
            (
                (sw * scale).ceil().max(1.0) as u32,
                (sh * scale).ceil().max(1.0) as u32,
            )
        }
        _ => {
            if integer_scale {
                let scale = fit.floor().max(1.0);
                (
                    (sw * scale).round().max(1.0) as u32,
                    (sh * scale).round().max(1.0) as u32,
                )
            } else if avail_w / sw <= avail_h / sh {
                // Width-limited (or an exact aspect match): floor the limiting
                // axis so the frame can never exceed the stage, then round the
                // other axis and clamp it to the stage as well. Rounding both
                // axes independently (the old behaviour) could push the
                // non-limiting axis a fraction of a pixel past `avail_px_h`
                // (e.g. 727.5 -> 728) and clip a Fit frame at fractional DPI.
                let w = avail_w.floor().max(1.0);
                let h = (w * sh / sw).round().clamp(1.0, avail_h.floor().max(1.0));
                (w as u32, h as u32)
            } else {
                let h = avail_h.floor().max(1.0);
                let w = (h * sw / sh).round().clamp(1.0, avail_w.floor().max(1.0));
                (w as u32, h as u32)
            }
        }
    }
}

/// Centered logical offset of the scaled frame inside the stage. Negative
/// offsets are expected for `Cover`: the stage clips the overflow symmetrically.
pub fn centered_offset(stage_w: f32, stage_h: f32, image_w: f32, image_h: f32) -> (f32, f32) {
    ((stage_w - image_w) / 2.0, (stage_h - image_h) / 2.0)
}

/// Round a logical position to a whole device pixel exactly like GPUI 0.3's
/// `round_to_device_pixel`: `round_half_toward_zero(logical * scale)`.
///
/// The renderer snaps every painted quad this way in `Window::snap_bounds`.
/// The app sizes its uploaded frame from the same rule so the painted quad is
/// always exactly as wide and tall as the texture (ties toward zero included,
/// not `f32::round`'s ties-away-from-zero).
fn round_device_pixel(logical: f32, scale_factor: f32) -> f32 {
    let value = logical * scale_factor;
    (value.abs() - 0.5).ceil().copysign(value)
}

/// Device-pixel size and placement of the scaled game frame inside its stage.
///
/// `left`/`top`/`width`/`height` are logical and relative to the stage's
/// top-left corner; they are chosen from whole device pixels so GPUI's snap
/// reproduces the uploaded `target_w × target_h` texture 1:1.
#[derive(Clone, Copy, Debug, PartialEq)]
pub(crate) struct FrameLayout {
    pub target_w: u32,
    pub target_h: u32,
    pub left: f32,
    pub top: f32,
    pub width: f32,
    pub height: f32,
}

/// Resolve the scaled frame for the current stage.
///
/// `stage` is the stage's logical rectangle inside the window `(x, y, w, h)`.
/// GPUI snaps painted quads to whole device pixels (`round(origin * sf)` up to
/// `round(end * sf)`), so the stage's real device-pixel area can differ from
/// `w * sf` by up to a pixel and, for large textures at some DPI scales, a
/// frame whose logical size is `target_w / sf` snaps to a *different* width
/// (e.g. 917 px target snapping to 916 px at 1040x660 @ 125% on GBC). The GPU
/// then bilinearly resamples the whole texture by that fraction of a pixel.
///
/// This function derives the target size and placement from the snapped stage
/// rectangle instead, on whole device pixels:
/// * Fit never exceeds the snapped stage, so nothing is clipped;
/// * the painted quad is exactly `target_w × target_h` device pixels, the same
///   size as the uploaded texture, so sampling is 1:1;
/// * Cover crops symmetrically and Stretch fills the snapped stage exactly.
fn frame_layout(
    stage: (f32, f32, f32, f32),
    scale_factor: f32,
    src_w: u32,
    src_h: u32,
    integer_scale: bool,
    fill_mode: Option<FillMode>,
) -> FrameLayout {
    let sf = if scale_factor.is_finite() {
        scale_factor.max(0.5)
    } else {
        1.0
    };
    let (sx, sy, sw, sh) = stage;
    let sx = if sx.is_finite() { sx } else { 0.0 };
    let sy = if sy.is_finite() { sy } else { 0.0 };
    let sw = if sw.is_finite() && sw > 0.0 { sw } else { 1.0 };
    let sh = if sh.is_finite() && sh > 0.0 { sh } else { 1.0 };
    let left = round_device_pixel(sx, sf);
    let top = round_device_pixel(sy, sf);
    let right = round_device_pixel(sx + sw, sf).max(left + 1.0);
    let bottom = round_device_pixel(sy + sh, sf).max(top + 1.0);
    let stage_px_w = (right - left).max(1.0);
    let stage_px_h = (bottom - top).max(1.0);
    let (target_w, target_h) = frame_target_size(
        stage_px_w,
        stage_px_h,
        src_w,
        src_h,
        integer_scale,
        fill_mode,
    );
    let target_w = target_w.max(1);
    let target_h = target_h.max(1);
    // Centre on whole device pixels. Taking the floor of an odd remainder
    // keeps at most a one-pixel asymmetry instead of a half-pixel origin that
    // would re-introduce bilinear sampling.
    let image_left = left + ((stage_px_w - target_w as f32) / 2.0).floor();
    let image_top = top + ((stage_px_h - target_h as f32) / 2.0).floor();
    FrameLayout {
        target_w,
        target_h,
        left: image_left / sf - sx,
        top: image_top / sf - sy,
        width: target_w as f32 / sf,
        height: target_h as f32 / sf,
    }
}

/// Whether a pointer position lies on the floating top bar or bottom dock /
/// legend strip. While it does, the full-window chrome stays revealed so a
/// stationary pointer resting on a control never sees it vanish.
pub fn pointer_over_player_chrome(x: f32, y: f32, vp_w: f32, vp_h: f32) -> bool {
    let _ = x;
    if vp_w <= 0.0 || vp_h <= 0.0 || !y.is_finite() {
        return false;
    }
    let top = PLAYER_CHROME_TOP_H.min(vp_h);
    let bottom = PLAYER_CHROME_BOTTOM_H.min(vp_h);
    y <= top || y >= vp_h - bottom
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

/// Whether an idle shelf page needs a repaint for a new relative-time minute.
///
/// Home (Play without a session) and Library render "Just now" / "2m ago"
/// labels from the wall clock, but an idle page schedules no repaint of its
/// own, so without this they would freeze. The player repaints every frame and
/// Settings has no relative times; their bucket still advances so switching
/// back does not force an extra tick. `last_minute` is always updated.
fn relative_time_tick(page: Page, has_session: bool, minute: u64, last_minute: &mut u64) -> bool {
    if minute == *last_minute {
        return false;
    }
    *last_minute = minute;
    page == Page::Library || (page == Page::Play && !has_session)
}

/// Largest PNG index a screenshot may use (`<stem>-1.png` …
/// `<stem>-10000.png`). When every name is taken the screenshot fails instead
/// of overwriting an existing capture.
const SCREENSHOT_MAX_INDEX: u32 = 10_000;

/// First unused `<stem>-<n>.png` path in `dir`, or `None` when every index up
/// to [`SCREENSHOT_MAX_INDEX`] is taken. `exists` is injectable for tests.
fn next_screenshot_path(dir: &Path, stem: &str, exists: impl Fn(&Path) -> bool) -> Option<PathBuf> {
    (1..=SCREENSHOT_MAX_INDEX)
        .map(|index| dir.join(format!("{stem}-{index}.png")))
        .find(|candidate| !exists(candidate))
}

/// Reusable scratch for [`scale_nearest_bgra`].
///
/// The horizontal source lookup only depends on the source and destination
/// widths, so it is rebuilt when either changes and reused across frames
/// otherwise (60 times a second for a steady window).
#[derive(Default)]
struct ScaleScratch {
    /// `(source x, run length)` for each run of destination pixels that share
    /// one source pixel, in destination order. The lengths sum to `dw`.
    runs: Vec<(u32, u32)>,
    sized_for: (usize, usize),
}

/// Nearest-neighbour upscale of a tightly packed BGRA frame to `dw × dh`.
///
/// Each destination pixel copies one whole BGRA word. Instead of gathering
/// every destination pixel, the horizontal mapping is compressed into runs of
/// destination pixels that share a source pixel (`runs`), so an upscaled row
/// is written as a handful of 32-bit fills. Destination rows that map to the
/// same source row are then copied from the first row with that source index
/// (an upscale repeats each source row several times), so each source row is
/// expanded once per frame rather than once per destination row.
///
/// `xmap` was previously recomputed on every call despite the "reused"
/// comment; `scratch` really is reused now, and the row expansion itself only
/// costs about a quarter of the fresh output allocation: profiling on the dev
/// machine puts an empty 1500x1000 output buffer at ~0.65 ms of first-touch
/// page faults and the whole scale at ~0.9 ms, versus ~0.25 ms when writing
/// into a warm buffer. The output Vec has to be fresh every frame because it
/// is handed to GPUI's `RenderImage`, so that floor is outside this function.
fn scale_nearest_bgra(
    src: &[u8],
    sw: usize,
    sh: usize,
    dw: usize,
    dh: usize,
    scratch: &mut ScaleScratch,
) -> Vec<u8> {
    assert!(sw > 0 && sh > 0 && dw > 0 && dh > 0, "zero-sized scale");
    assert!(src.len() >= sw * sh * 4, "source slice too short");
    if scratch.sized_for != (sw, dw) || scratch.runs.is_empty() {
        scratch.runs.clear();
        // Destination columns `x` with floor(x * sw / dw) == sx form one
        // contiguous run: ceil(sx * dw / sw) .. ceil((sx + 1) * dw / sw).
        // Building the runs takes O(sw) instead of O(dw) divisions.
        for sx in 0..sw {
            let start = (sx * dw).div_ceil(sw);
            let end = ((sx + 1) * dw).div_ceil(sw).min(dw);
            if end > start {
                scratch.runs.push((sx as u32, (end - start) as u32));
            }
        }
        scratch.sized_for = (sw, dw);
    }
    let runs = &scratch.runs;
    let (src_pixels, _) = src[..sw * sh * 4].as_chunks::<4>();
    let mut out = vec![0u8; dw * dh * 4];
    let (out_pixels, _) = out.as_chunks_mut::<4>();
    let mut prev_sy = usize::MAX;
    let mut prev_row = 0usize;
    for y in 0..dh {
        let sy = y * sh / dh;
        let row_start = y * dw;
        if sy == prev_sy {
            out_pixels.copy_within(prev_row..prev_row + dw, row_start);
        } else {
            let src_row = &src_pixels[sy * sw..(sy + 1) * sw];
            let dst_row = &mut out_pixels[row_start..row_start + dw];
            scale_row_nearest(dst_row, src_row, runs);
            prev_sy = sy;
            prev_row = row_start;
        }
    }
    out
}

/// Expand one source row into `dst` following `runs` (which cover `dst`
/// exactly, in order).
#[inline]
fn scale_row_nearest(dst: &mut [[u8; 4]], src: &[[u8; 4]], runs: &[(u32, u32)]) {
    let mut x = 0usize;
    for &(sx, run) in runs {
        let pixel = src[sx as usize];
        let run = run as usize;
        if run == 1 {
            dst[x] = pixel;
        } else {
            dst[x..x + run].fill(pixel);
        }
        x += run;
    }
    debug_assert_eq!(x, dst.len());
}

/// Inputs the current `frame_image` was scaled for. Kept so a paused player can
/// re-scale the last frame when the stage changes (window resize, fullscreen,
/// DPI move or a fill-mode change) without waiting for another emulated frame.
///
/// The stage's origin is part of the key as well as its size (the framed
/// theater sits below the title bar rather than at the window origin, and the
/// GPUI snap depends on the absolute position), and so are the source frame
/// dimensions: a session whose frame shape changes must never keep an image
/// scaled for the old shape.
#[derive(Clone, Copy, PartialEq, Debug)]
struct FrameScaleKey {
    stage_x: f32,
    stage_y: f32,
    stage_w: f32,
    stage_h: f32,
    scale_factor: f32,
    integer_scale: bool,
    fill_mode: Option<FillMode>,
    src_w: u32,
    src_h: u32,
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
    /// Logical rectangle of the scaled frame relative to the stage's top-left
    /// corner: `(left, top, width, height)`.
    pub(crate) frame_display_rect: (f32, f32, f32, f32),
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
    /// Visibility of the floating title bar / dock in the full-window player.
    player_chrome: PlayerChrome,
    /// Bumped whenever the floating chrome is revealed, keying its fade-in.
    pub(crate) player_chrome_seq: u64,
    pub(crate) rebind: Option<GameButton>,
    pub(crate) error: Option<String>,
    pub(crate) core_info: Result<CoreInfo, String>,
    pub(crate) dll_path: Option<PathBuf>,
    /// Logical rectangle of the player stage inside the window `(x, y, w, h)`,
    /// published by `views::player` on every render. `frame_layout` uses it to
    /// match GPUI's device-pixel snap for the stage's real position.
    pub(crate) stage_rect: (f32, f32, f32, f32),
    frame_scale_key: Option<FrameScaleKey>,
    /// Minute bucket of the last relative-time tick (Home / Library labels).
    last_rel_minute: u64,
    accumulator: f32,
    /// Emulated frames per second measured over the last stats window; drives
    /// the audio resampling ratio so callback-rate drift cannot drain the queue.
    measured_fps: f32,
    last_tick: Instant,
    scratch_bgra: Vec<u8>,
    scale_scratch: ScaleScratch,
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
        let mut recent = settings.recent.clone();
        if sync_recent_titles(&library, &mut recent) {
            settings.recent = recent.clone();
        }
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
            frame_display_rect: (0.0, 0.0, 0.0, 0.0),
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
            player_chrome: PlayerChrome::new(),
            player_chrome_seq: 0,
            rebind: None,
            error: None,
            core_info: core,
            dll_path: path,
            stage_rect: (0.0, 0.0, 560.0, 360.0),
            frame_scale_key: None,
            last_rel_minute: now_unix() / 60,
            accumulator: 0.0,
            measured_fps: 0.0,
            last_tick: Instant::now(),
            scratch_bgra: Vec::new(),
            scale_scratch: ScaleScratch::default(),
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
        // Stop at the last index instead of silently reusing `-10000.png`
        // when it already exists (the old loop exited on `index < 10_000`
        // after incrementing and could overwrite an existing capture).
        let Some(target) = next_screenshot_path(&dir, &stem, |path| path.exists()) else {
            self.push_toast(
                i18n::tf(
                    self.lang,
                    "Screenshot failed: {0}",
                    &["no free file name between 1 and 10000"],
                ),
                ToastKind::Error,
                cx,
            );
            return;
        };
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
            if page == Page::Play {
                // Returning to the player always reveals the floating chrome
                // once; after that the idle timer takes over.
                self.player_chrome = PlayerChrome::new();
                self.player_chrome_seq = self.player_chrome_seq.wrapping_add(1);
            }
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
                self.frame_display_rect = (0.0, 0.0, 0.0, 0.0);
                self.frame_scale_key = None;
                self.playing = true;
                self.fast_forward.clear();
                self.keys_mask = 0;
                self.stats = RuntimeStats::default();
                self.stats.last_error = save_warning.clone();
                self.reset_emulation_clock();
                self.overlay = None;
                self.page = Page::Play;
                self.player_panel_open = false;
                self.player_chrome = PlayerChrome::new();
                self.player_chrome_seq = self.player_chrome_seq.wrapping_add(1);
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
        self.reveal_player_chrome();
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
        self.reveal_player_chrome();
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

    /// Toggle the full-window player. Persisted immediately; when switched on
    /// the floating chrome starts revealed and then auto-hides after idle.
    pub fn toggle_fill_window(&mut self, cx: &mut Context<Self>) {
        self.settings.fill_window = !self.settings.fill_window;
        let _ = self.settings.save();
        if self.settings.fill_window {
            self.player_chrome = PlayerChrome::new();
            self.player_chrome_seq = self.player_chrome_seq.wrapping_add(1);
        }
        cx.notify();
    }

    /// Choose how the game frame maps into the full-window stage (Fit / Cover /
    /// Stretch). Persisted immediately; the next render re-scales the last frame.
    pub fn set_fill_mode(&mut self, mode: FillMode, cx: &mut Context<Self>) {
        if self.settings.fill_mode != mode {
            self.settings.fill_mode = mode;
            let _ = self.settings.save();
            cx.notify();
        }
    }

    /// Whether the player is currently in full-window (immersive) mode: the
    /// stage owns the whole client area and the title bar / dock float over it.
    pub(crate) fn fill_window_active(&self) -> bool {
        self.settings.fill_window && self.page == Page::Play && self.session.is_some()
    }

    /// Auto-hide is only allowed while the game is running uncovered: paused
    /// play, an open drawer or a modal overlay all pin the chrome on screen.
    fn chrome_auto_hide_allowed(&self) -> bool {
        self.fill_window_active()
            && self.playing
            && self.overlay.is_none()
            && !self.player_panel_open
    }

    fn reveal_player_chrome(&mut self) {
        if !self.fill_window_active() {
            return;
        }
        let auto_hide = self.chrome_auto_hide_allowed();
        if self.player_chrome.reveal(Instant::now(), auto_hide) {
            self.player_chrome_seq = self.player_chrome_seq.wrapping_add(1);
        }
    }

    /// Whether the floating title bar and dock should be painted this frame.
    /// Always true outside full-window play, where there is no auto-hide.
    pub(crate) fn player_chrome_shown(&self) -> bool {
        !self.fill_window_active() || self.player_chrome.shown()
    }

    /// Re-scale the last presented frame when the stage or scale inputs changed
    /// while the game is not ticking (paused, resized, fullscreen toggled, DPI
    /// moved or fill mode switched). Keeps the frozen image edge-to-edge until
    /// the next emulated frame arrives, instead of leaving it at its old size.
    pub(crate) fn refresh_frame_scaling(&mut self, window: &Window) {
        if self.frame_image.is_none() {
            return;
        }
        // Scale the shape the core reports right now (it is what the frozen
        // frame's pixels decode to), not a cached size from the last frame.
        let Some((sw, sh)) = self
            .session
            .as_ref()
            .map(|session| (session.width(), session.height()))
        else {
            return;
        };
        if sw == 0 || sh == 0 {
            return;
        }
        let key = self.current_frame_scale_key(window, sw, sh);
        if self.frame_scale_key == Some(key) {
            return;
        }
        // Re-read the frozen core frame before re-scaling. `scratch_bgra` can
        // hold a different frame (a screenshot replaces it) and must never be
        // scaled under a shape it was not decoded at.
        let Some(session) = self.session.as_mut() else {
            return;
        };
        if session.frame_bgra(&mut self.scratch_bgra).is_err() {
            return;
        }
        self.update_frame_image(sw, sh, window);
    }

    /// Any pointer movement over the full-window player reveals the floating
    /// chrome and restarts its idle timer. Chrome hidden again is mounted lazily
    /// by `render`, so a fade-in can be keyed by `player_chrome_seq`.
    pub(crate) fn on_mouse_move(&mut self, cx: &mut Context<Self>) {
        if !self.fill_window_active() {
            return;
        }
        let auto_hide = self.chrome_auto_hide_allowed();
        if self.player_chrome.reveal(Instant::now(), auto_hide) {
            self.player_chrome_seq = self.player_chrome_seq.wrapping_add(1);
            cx.notify();
        }
    }

    pub fn rescan_library(&mut self, cx: &mut Context<Self>) {
        self.settings.prune_recent();
        self.library = scan_library(&self.settings.library_dirs);
        let mut recent = self.settings.recent.clone();
        sync_recent_titles(&self.library, &mut recent);
        self.settings.recent = recent.clone();
        self.recent = recent;
        let _ = self.settings.save();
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
            self.reveal_player_chrome();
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
            self.reveal_player_chrome();
            cx.notify();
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
            if self.fill_window_active() {
                // The floating title bar is auto-hidden in full-window play, so
                // Esc is the keyboard way out: leave fullscreen first (if any),
                // then return to the library. With the drawer open the earlier
                // handling above closes the drawer instead.
                if window.is_fullscreen() {
                    window.toggle_fullscreen();
                    self.reveal_player_chrome();
                    cx.notify();
                } else {
                    self.go_page(Page::Library, window, cx);
                }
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
        // Home and Library relative-time labels ("Just now", "2m ago") read
        // the wall clock at render time, but an idle shelf schedules no repaint.
        // Refresh once per minute so those labels cannot freeze indefinitely.
        if relative_time_tick(
            self.page,
            self.session.is_some(),
            now_unix() / 60,
            &mut self.last_rel_minute,
        ) {
            dirty = true;
        }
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

        // Full-window chrome auto-hide. Runs before the paused/covered early
        // return below so pausing, opening the drawer or a modal pins the
        // chrome on screen, while pointer movement keeps resetting its idle
        // timer (and a pointer resting on the chrome keeps it up).
        if self.fill_window_active() {
            let vp = window.viewport_size();
            let pos = window.mouse_position();
            let over_chrome = pointer_over_player_chrome(
                f32::from(pos.x),
                f32::from(pos.y),
                f32::from(vp.width),
                f32::from(vp.height),
            );
            let auto_hide = self.chrome_auto_hide_allowed();
            if self.player_chrome.tick(now, auto_hide, over_chrome) {
                self.player_chrome_seq = self.player_chrome_seq.wrapping_add(1);
                dirty = true;
            }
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
            // Paused by a core/frame error: pin the floating chrome back on so
            // the title bar and dock return on the same repaint as the error pill.
            if self.player_chrome.reveal(now, false) {
                self.player_chrome_seq = self.player_chrome_seq.wrapping_add(1);
            }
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

    /// The scaling inputs for the current stage, settings and DPI. Compared
    /// against `frame_scale_key` so the last presented frame can be re-scaled
    /// while paused when the stage changes (resize, fullscreen, fill mode, DPI).
    fn current_frame_scale_key(&self, window: &Window, src_w: u32, src_h: u32) -> FrameScaleKey {
        let sf = window.scale_factor();
        FrameScaleKey {
            stage_x: self.stage_rect.0,
            stage_y: self.stage_rect.1,
            stage_w: self.stage_rect.2,
            stage_h: self.stage_rect.3,
            scale_factor: if sf.is_finite() { sf.max(0.5) } else { 1.0 },
            integer_scale: self.settings.integer_scale,
            fill_mode: if self.fill_window_active() {
                Some(self.settings.fill_mode)
            } else {
                None
            },
            src_w,
            src_h,
        }
    }

    fn update_frame_image(&mut self, width: u32, height: u32, window: &Window) {
        if width == 0
            || height == 0
            || self.scratch_bgra.len() < width as usize * height as usize * 4
        {
            return;
        }
        let key = self.current_frame_scale_key(window, width, height);
        // `frame_layout` owns the full-window vs framed stage mapping, the
        // Fit/Cover/Stretch and integer-scale rules, and the device-pixel snap
        // that keeps the uploaded texture the same size as the painted quad.
        let layout = frame_layout(
            (key.stage_x, key.stage_y, key.stage_w, key.stage_h),
            key.scale_factor,
            width,
            height,
            key.integer_scale,
            key.fill_mode,
        );
        let sw = width as usize;
        let sh = height as usize;
        // The scaled BGRA buffer is handed to the `RenderImage` and uploaded as
        // a fresh GPU atlas tile (GPUI keys tiles by `RenderImage` id, and a
        // 1-frame image larger than 512 px gets a dedicated texture). There is
        // no public way to update an existing image in place, so the id must
        // change per presented frame; only the small run lookup is recycled.
        let mut scratch = std::mem::take(&mut self.scale_scratch);
        let out = scale_nearest_bgra(
            &self.scratch_bgra,
            sw,
            sh,
            layout.target_w as usize,
            layout.target_h as usize,
            &mut scratch,
        );
        self.scale_scratch = scratch;
        let buffer =
            ImageBuffer::<Rgba<u8>, Vec<u8>>::from_raw(layout.target_w, layout.target_h, out);
        if let Some(buffer) = buffer {
            let frame = Frame::new(buffer);
            self.frame_image = Some(Arc::new(RenderImage::new(vec![frame])));
            self.frame_display_rect = (layout.left, layout.top, layout.width, layout.height);
            self.frame_scale_key = Some(key);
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
            .on_mouse_move(
                cx.listener(|this, _: &MouseMoveEvent, _window, cx| this.on_mouse_move(cx)),
            )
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
        let full_window = playing_screen && self.settings.fill_window;
        let mut shell = div().flex().flex_row().flex_1().min_h(px(0.0)).w_full();
        if !playing_screen {
            shell = shell.child(self.render_sidebar(window, cx));
        }
        if full_window {
            // The game stage owns the whole client area; the title bar is
            // mounted as a floating overlay only while the auto-hidden chrome
            // is revealed (see `render_player` for the dock and legend).
            shell = shell.child(self.render_main(window, cx));
        } else {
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
        }
        root = root.child(shell);
        if full_window && self.player_chrome.shown() {
            root = root.child(self.render_titlebar(window, cx));
        }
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
        let mut scratch = ScaleScratch::default();
        let out = scale_nearest_bgra(&src, 2, 2, 4, 4, &mut scratch);
        assert_eq!(scratch.runs, [(0, 2), (1, 2)]);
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
        // A different destination width rebuilds the run table.
        let small = scale_nearest_bgra(&src, 2, 2, 1, 1, &mut scratch);
        assert_eq!(scratch.runs, [(0, 1)]);
        assert_eq!(small, [1, 2, 3, 0x81]);
        // The same width again reuses the cached runs (and a different height
        // only changes row replication).
        let again = scale_nearest_bgra(&src, 2, 2, 4, 2, &mut scratch);
        assert_eq!(scratch.runs, [(0, 2), (1, 2)]);
        assert_eq!(again.len(), 4 * 2 * 4);
        let pixel = |x: usize, y: usize| &again[(y * 4 + x) * 4..(y * 4 + x) * 4 + 4];
        assert_eq!(pixel(0, 0), [1, 2, 3, 0x81]);
        assert_eq!(pixel(3, 0), [4, 5, 6, 0x82]);
        assert_eq!(pixel(0, 1), [7, 8, 9, 0x83]);
        assert_eq!(pixel(3, 1), [10, 11, 12, 0x84]);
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
    #[test]
    fn full_window_stage_fills_the_viewport_and_framed_theater_keeps_its_cap() {
        // Full-window mode: the stage is exactly the client area at any size,
        // for both console aspects.
        for (w, h) in [(1320.0, 800.0), (1040.0, 660.0), (1920.0, 1080.0)] {
            assert_eq!(player_stage_size(w, h, 1.5, true), (w, h));
            assert_eq!(player_stage_size(w, h, 160.0 / 144.0, true), (w, h));
        }
        // Framed theater (fill_window = false) keeps the old shaped stage:
        // title bar + dock + caption + margins reserved, aspect fitted.
        let (w, h) = player_stage_size(1320.0, 800.0, 1.5, false);
        assert!((w - 873.0).abs() < 0.01, "GBA stage width {w}");
        assert!((h - 582.0).abs() < 0.01, "GBA stage height {h}");
        let (w, h) = player_stage_size(1320.0, 800.0, 160.0 / 144.0, false);
        assert!((w - 646.6667).abs() < 0.01, "GBC stage width {w}");
        assert!((h - 582.0).abs() < 0.01, "GBC stage height {h}");
        // The framed stage never exceeds 78% of the window width.
        let (w, h) = player_stage_size(1040.0, 1200.0, 1.5, false);
        assert!((w - 1040.0 * 0.78).abs() < 0.01, "capped width {w}");
        assert!((h - w / 1.5).abs() < 0.01, "aspect kept {h}");
        // The full-window stage ignores the 78% cap and the reserved rows.
        assert_eq!(
            player_stage_size(1040.0, 1200.0, 1.5, true),
            (1040.0, 1200.0)
        );
        // A degenerate aspect falls back to the Game Boy Color shape instead
        // of producing a zero/NaN stage.
        let (w, h) = player_stage_size(1320.0, 800.0, f32::NAN, false);
        assert!((w / h - 160.0 / 144.0).abs() < 0.001);
        assert!(w.is_finite() && h.is_finite() && w > 0.0 && h > 0.0);
    }

    #[test]
    fn fit_mode_keeps_the_whole_frame_visible_inside_the_full_window() {
        // 1320x800 logical at 125% DPI is a 1650x1000 px full-window stage.
        let avail = (1650.0, 1000.0);
        assert_eq!(
            frame_target_size(avail.0, avail.1, 240, 160, false, Some(FillMode::Fit)),
            (1500, 1000)
        );
        assert_eq!(
            frame_target_size(avail.0, avail.1, 160, 144, false, Some(FillMode::Fit)),
            (1111, 1000)
        );
        // The framed theater (`None`) uses the same contain rule inside its stage.
        assert_eq!(
            frame_target_size(avail.0, avail.1, 240, 160, false, None),
            (1500, 1000)
        );
        assert_eq!(
            frame_target_size(700.0, 420.0, 240, 160, false, None),
            (630, 420)
        );
        for (sw, sh) in [(240u32, 160u32), (160, 144), (256, 224)] {
            let (w, h) = frame_target_size(avail.0, avail.1, sw, sh, false, Some(FillMode::Fit));
            assert!(w as f32 <= avail.0, "fit width {w} overflows");
            assert!(h as f32 <= avail.1, "fit height {h} overflows");
            // One dimension touches the window; the aspect error is sub-pixel.
            assert!(w as f32 >= avail.0 - 1.0 || h as f32 >= avail.1 - 1.0);
            let expected = sw as f32 / sh as f32;
            let actual = w as f32 / h as f32;
            assert!((actual - expected).abs() < 0.01, "{sw}x{sh}: {w}x{h}");
        }
    }

    #[test]
    fn cover_mode_fills_every_pixel_at_the_console_aspect_and_crops_overflow() {
        let avail = (1650.0, 1000.0);
        // GBA 3:2: width-limited, 80 px taller than the window -> 40 px cropped
        // from the top and bottom (logical 32 px).
        assert_eq!(
            frame_target_size(avail.0, avail.1, 240, 160, false, Some(FillMode::Cover)),
            (1650, 1100)
        );
        // GBC 10:9: width-limited, 485 px taller than the window.
        assert_eq!(
            frame_target_size(avail.0, avail.1, 160, 144, false, Some(FillMode::Cover)),
            (1650, 1485)
        );
        // A tall window is height-limited.
        assert_eq!(
            frame_target_size(1000.0, 1500.0, 240, 160, false, Some(FillMode::Cover)),
            (2250, 1500)
        );
        for (sw, sh) in [(240u32, 160u32), (160, 144), (256, 224)] {
            let (w, h) = frame_target_size(avail.0, avail.1, sw, sh, false, Some(FillMode::Cover));
            assert!(w as f32 >= avail.0, "cover width {w} leaves a gap");
            assert!(h as f32 >= avail.1, "cover height {h} leaves a gap");
            // No distortion: exactly one dimension touches the window.
            assert!(w as f32 == avail.0 || h as f32 == avail.1);
            let expected = sw as f32 / sh as f32;
            let actual = w as f32 / h as f32;
            assert!((actual - expected).abs() < 0.01, "{sw}x{sh}: {w}x{h}");
        }
        // Centering the cover crop overflows symmetrically; the stage clips it.
        assert_eq!(centered_offset(1320.0, 800.0, 1320.0, 880.0), (0.0, -40.0));
        assert_eq!(
            centered_offset(1320.0, 800.0, 1320.0, 1188.0),
            (0.0, -194.0)
        );
        // Fit letterboxes symmetrically instead.
        assert_eq!(centered_offset(1320.0, 800.0, 1200.0, 800.0), (60.0, 0.0));
        assert_eq!(centered_offset(1320.0, 800.0, 889.0, 800.0), (215.5, 0.0));
    }

    #[test]
    fn stretch_mode_fills_the_window_exactly_and_ignores_aspect_and_integer_scale() {
        let avail = (1650.0, 1000.0);
        assert_eq!(
            frame_target_size(avail.0, avail.1, 240, 160, false, Some(FillMode::Stretch)),
            (1650, 1000)
        );
        assert_eq!(
            frame_target_size(avail.0, avail.1, 160, 144, false, Some(FillMode::Stretch)),
            (1650, 1000)
        );
        // Pixel-perfect is a contain/cover concept; stretch still fills exactly.
        assert_eq!(
            frame_target_size(avail.0, avail.1, 240, 160, true, Some(FillMode::Stretch)),
            (1650, 1000)
        );
        // Fractional availabilities round to whole device pixels.
        assert_eq!(
            frame_target_size(1500.4, 901.6, 240, 160, false, Some(FillMode::Stretch)),
            (1500, 902)
        );
        // With a full-window Stretch target equal to the stage, nothing is offset.
        let (w, h) = frame_target_size(avail.0, avail.1, 240, 160, false, Some(FillMode::Stretch));
        assert_eq!(
            centered_offset(1650.0, 1000.0, w as f32, h as f32),
            (0.0, 0.0)
        );
    }

    #[test]
    fn pixel_perfect_scaling_rounds_fit_down_and_cover_up() {
        let avail = (1650.0, 1000.0);
        // Fit: floor(min(6.875, 6.25)) = 6 -> 1440x960 (whole frame still fits).
        assert_eq!(
            frame_target_size(avail.0, avail.1, 240, 160, true, Some(FillMode::Fit)),
            (1440, 960)
        );
        // GBC: floor(min(10.3125, 6.944)) = 6 -> 960x864.
        assert_eq!(
            frame_target_size(avail.0, avail.1, 160, 144, true, Some(FillMode::Fit)),
            (960, 864)
        );
        // Cover: ceil(max(6.875, 6.25)) = 7 -> 1680x1120 covers 1650x1000.
        let (w, h) = frame_target_size(avail.0, avail.1, 240, 160, true, Some(FillMode::Cover));
        assert_eq!((w, h), (1680, 1120));
        assert!(w as f32 >= avail.0 && h as f32 >= avail.1);
        // GBC cover: ceil(10.3125) = 11 -> 1760x1584.
        assert_eq!(
            frame_target_size(avail.0, avail.1, 160, 144, true, Some(FillMode::Cover)),
            (1760, 1584)
        );
        // The framed theater keeps the old integer-fit behavior.
        assert_eq!(
            frame_target_size(700.0, 420.0, 240, 160, true, None),
            (480, 320)
        );
        // Tiny stages never yield a zero-sized texture; integer fit keeps 1x.
        let (w, h) = frame_target_size(10.0, 10.0, 240, 160, true, Some(FillMode::Fit));
        assert_eq!((w, h), (240, 160));
        let (w, h) = frame_target_size(10.0, 10.0, 240, 160, false, Some(FillMode::Fit));
        assert!(w >= 1 && h >= 1);
        // Degenerate input cannot panic or emit zero dimensions.
        let (w, h) = frame_target_size(0.0, f32::NAN, 0, 0, false, Some(FillMode::Cover));
        assert!(w >= 1 && h >= 1);
    }

    #[test]
    fn pointer_over_the_chrome_strips_keeps_the_floating_controls_revealed() {
        let (w, h) = (1320.0, 800.0);
        // Top title-bar strip (0..=76).
        assert!(pointer_over_player_chrome(10.0, 0.0, w, h));
        assert!(pointer_over_player_chrome(660.0, 76.0, w, h));
        assert!(!pointer_over_player_chrome(660.0, 76.5, w, h));
        // Bottom dock/legend strip (last 140 px).
        assert!(pointer_over_player_chrome(660.0, 800.0 - 140.0, w, h));
        assert!(pointer_over_player_chrome(660.0, 795.0, w, h));
        assert!(!pointer_over_player_chrome(
            660.0,
            800.0 - 140.0 - 0.5,
            w,
            h
        ));
        // The middle of the game is not chrome.
        assert!(!pointer_over_player_chrome(660.0, 400.0, w, h));
        // Degenerate viewports are never treated as chrome.
        assert!(!pointer_over_player_chrome(0.0, 0.0, 0.0, 800.0));
        assert!(!pointer_over_player_chrome(0.0, f32::NAN, w, h));
    }

    #[test]
    fn floating_chrome_hides_after_idle_and_pins_while_paused_or_hovered() {
        let t0 = Instant::now();
        let mut chrome = PlayerChrome::new();
        assert!(chrome.shown(), "chrome starts revealed after opening a ROM");
        // The first running tick arms the idle timer; nothing hides yet.
        assert!(!chrome.tick(t0, true, false));
        assert_eq!(chrome.hide_at(), Some(t0 + PLAYER_CHROME_IDLE));
        // Just before the deadline it is still visible...
        let almost = t0 + PLAYER_CHROME_IDLE - Duration::from_millis(1);
        assert!(!chrome.tick(almost, true, false));
        assert!(chrome.shown());
        // ...and at the deadline it hides, reporting the change for a repaint.
        let due = t0 + PLAYER_CHROME_IDLE;
        assert!(chrome.tick(due, true, false));
        assert!(!chrome.shown());
        assert_eq!(chrome.hide_at(), None);
        // A hidden chrome stays hidden while the game runs untouched.
        assert!(!chrome.tick(due + Duration::from_secs(1), true, false));
        assert!(!chrome.shown());
        // Pointer movement reveals it again and re-arms the timer.
        let moved = due + Duration::from_secs(2);
        assert!(chrome.reveal(moved, true));
        assert!(chrome.shown());
        assert_eq!(chrome.hide_at(), Some(moved + PLAYER_CHROME_IDLE));
        // Resting the pointer over the chrome keeps pushing the deadline out.
        let rest = moved + Duration::from_secs(2);
        assert!(!chrome.tick(rest, true, true));
        assert!(chrome.shown());
        assert_eq!(chrome.hide_at(), Some(rest + PLAYER_CHROME_IDLE));
        // Leaving chrome and going idle again eventually hides it.
        let later = rest + Duration::from_millis(500);
        assert!(!chrome.tick(later, true, false));
        assert!(chrome.shown());
        let gone = rest + PLAYER_CHROME_IDLE;
        assert!(chrome.tick(gone, true, false));
        assert!(!chrome.shown());
        // Pausing / opening the drawer or a modal pins an auto-hidden chrome up.
        assert!(chrome.tick(gone + Duration::from_secs(1), false, false));
        assert!(chrome.shown());
        assert_eq!(chrome.hide_at(), None);
        assert!(!chrome.tick(gone + Duration::from_secs(5), false, false));
        assert!(chrome.shown());
        // Revealing while pinned never arms a timer.
        assert!(!chrome.reveal(gone + Duration::from_secs(6), false));
        assert_eq!(chrome.hide_at(), None);
    }

    /// Straightforward gather implementation used as the oracle for the
    /// optimised scaler: one division per destination pixel, every row
    /// recomputed separately.
    fn reference_scale_nearest(src: &[u8], sw: usize, sh: usize, dw: usize, dh: usize) -> Vec<u8> {
        let mut out = vec![0u8; dw * dh * 4];
        for y in 0..dh {
            let sy = (y * sh / dh).min(sh - 1);
            for x in 0..dw {
                let sx = x * sw / dw;
                let s = (sy * sw + sx) * 4;
                let d = (y * dw + x) * 4;
                out[d..d + 4].copy_from_slice(&src[s..s + 4]);
            }
        }
        out
    }

    #[test]
    fn nearest_scale_matches_reference_gather_for_every_shape() {
        // Exhaustive-ish sweep over upscales, downscales, integer multiples
        // and non-integer ratios; the run table and row replication must be
        // pixel-identical to the per-pixel gather.
        let mut scratch = ScaleScratch::default();
        let mut seed = 0x9E37_79B9_7F4A_7C15u64;
        let shapes = [
            (1usize, 1usize),
            (2, 2),
            (3, 2),
            (5, 3),
            (7, 4),
            (160, 144),
            (240, 160),
        ];
        for (sw, sh) in shapes {
            let src: Vec<u8> = (0..sw * sh * 4)
                .map(|_| {
                    seed = seed
                        .wrapping_mul(6364136223846793005)
                        .wrapping_add(1442695040888963407);
                    (seed >> 33) as u8
                })
                .collect();
            let dws = [
                1,
                (sw / 2).max(1),
                sw,
                sw + 1,
                sw * 2,
                sw * 3,
                sw * 3 + 1,
                sw * 5 / 2 + 1,
            ];
            let dhs = [
                1,
                (sh / 2).max(1),
                sh,
                sh + 1,
                sh * 2,
                sh * 3,
                sh * 3 + 1,
                sh * 5 / 2 + 1,
            ];
            for &dw in &dws {
                for &dh in &dhs {
                    let got = scale_nearest_bgra(&src, sw, sh, dw, dh, &mut scratch);
                    let want = reference_scale_nearest(&src, sw, sh, dw, dh);
                    assert_eq!(got.len(), want.len(), "{sw}x{sh} -> {dw}x{dh}");
                    assert!(
                        got == want,
                        "{sw}x{sh} -> {dw}x{dh} differs from the reference gather"
                    );
                }
            }
        }
    }

    #[test]
    fn fit_mode_never_exceeds_a_fractional_stage() {
        // Framed GBA at 1320x800 @ 125% DPI: an 873x582 logical stage is
        // 1091.25x727.5 device px. Independent round() gave 1091x728, i.e. one
        // pixel taller than the stage, and the excess was clipped at the top
        // and bottom of the frame. Fit must stay inside the stage.
        assert_eq!(
            frame_target_size(1091.25, 727.5, 240, 160, false, Some(FillMode::Fit)),
            (1091, 727)
        );
        assert_eq!(
            frame_target_size(1091.25, 727.5, 240, 160, false, None),
            (1091, 727)
        );

        // Sweep the fractional device-pixel sizes produced by common Windows
        // scale factors and window sizes: never exceed the available area,
        // use the limiting axis to within a pixel, keep the console aspect.
        for sf in [
            1.0f32, 1.1, 1.15, 1.2, 1.25, 1.3, 1.4, 1.5, 1.6, 1.75, 2.0, 2.25,
        ] {
            for (vw, vh) in [
                (1320.0f32, 800.0),
                (1040.0, 660.0),
                (1281.0, 721.0),
                (1536.0, 864.0),
                (1920.0, 1080.0),
            ] {
                let (stage_w, stage_h) = player_stage_size(vw, vh, 1.5, false);
                for (aw, ah) in [
                    (stage_w * sf, stage_h * sf),
                    (stage_w * sf + 0.5, stage_h * sf + 0.25),
                    (vw * sf, vh * sf),
                ] {
                    for (sw, sh) in [(240u32, 160u32), (160, 144), (256, 224)] {
                        for mode in [Some(FillMode::Fit), None] {
                            let (w, h) = frame_target_size(aw, ah, sw, sh, false, mode);
                            assert!(
                                w as f32 <= aw.floor(),
                                "sf {sf} avail {aw}x{ah} {sw}x{sh}: width {w} exceeds {aw}"
                            );
                            assert!(
                                h as f32 <= ah.floor(),
                                "sf {sf} avail {aw}x{ah} {sw}x{sh}: height {h} exceeds {ah}"
                            );
                            assert!(w >= 1 && h >= 1);
                            assert!(
                                w as f32 >= aw.floor() - 1.0 || h as f32 >= ah.floor() - 1.0,
                                "sf {sf} avail {aw}x{ah} {sw}x{sh}: {w}x{h} leaves a gap"
                            );
                            let expected = sw as f32 / sh as f32;
                            let actual = w as f32 / h as f32;
                            assert!(
                                (actual - expected).abs() < 0.02,
                                "sf {sf} avail {aw}x{ah} {sw}x{sh}: {w}x{h} distorts aspect"
                            );
                        }
                    }
                }
            }
        }
        // Integer-valued stages keep their previous rounded sizes.
        assert_eq!(
            frame_target_size(1650.0, 1000.0, 240, 160, false, Some(FillMode::Fit)),
            (1500, 1000)
        );
        assert_eq!(
            frame_target_size(1650.0, 1000.0, 160, 144, false, Some(FillMode::Fit)),
            (1111, 1000)
        );
        assert_eq!(
            frame_target_size(700.0, 420.0, 240, 160, false, None),
            (630, 420)
        );
    }

    /// The GPUI 0.3 `Window::snap_bounds` rule for one logical span on the
    /// window axis: round the two ends to device pixels (ties toward zero).
    fn snapped_span(start: f32, len: f32, sf: f32) -> (i32, i32) {
        let a = round_device_pixel(start, sf) as i32;
        let b = (round_device_pixel(start + len, sf) as i32).max(a);
        (a, b)
    }

    fn stage_rect_for(
        vw: f32,
        vh: f32,
        sw: u32,
        sh: u32,
        fill_window: bool,
    ) -> (f32, f32, f32, f32) {
        let (w, h) = player_stage_size(vw, vh, sw as f32 / sh as f32, fill_window);
        if fill_window {
            (0.0, 0.0, w, h)
        } else {
            ((vw - w) / 2.0, TITLEBAR_HEIGHT + 8.0, w, h)
        }
    }

    #[test]
    fn frame_layout_snaps_every_mode_to_exactly_its_texture_size() {
        // Full-window numbers at the default 1320x800 @ 125% DPI: a 1650x1000
        // stage; GBA Fit is 1500x1000 at (60, 0) logical (75 px from the left).
        let gba = frame_layout(
            stage_rect_for(1320.0, 800.0, 240, 160, true),
            1.25,
            240,
            160,
            false,
            Some(FillMode::Fit),
        );
        assert_eq!((gba.target_w, gba.target_h), (1500, 1000));
        assert_eq!(gba.left, 60.0);
        assert_eq!(gba.top, 0.0);
        assert_eq!((gba.width, gba.height), (1200.0, 800.0));
        // GBC Fit inside the same stage: 1111x1000 centred on a whole device px
        // (269 px = 215.2 logical), not on the half pixel (1650 - 1111) / 2.
        let gbc = frame_layout(
            stage_rect_for(1320.0, 800.0, 160, 144, true),
            1.25,
            160,
            144,
            false,
            Some(FillMode::Fit),
        );
        assert_eq!((gbc.target_w, gbc.target_h), (1111, 1000));
        assert!((gbc.left - 215.2).abs() < 0.001);
        assert_eq!(gbc.top, 0.0);

        // Framed case: 873x582 logical at (223.5, 84), snapped stage is
        // 279..1371 x 105..832 = 1092x727 device px. Fit becomes 1091x727 (not
        // 1091x728), so nothing is clipped, and the frame stays inside the
        // snapped stage.
        let framed_stage = stage_rect_for(1320.0, 800.0, 240, 160, false);
        assert_eq!(framed_stage, (223.5, 84.0, 873.0, 582.0));
        let framed = frame_layout(framed_stage, 1.25, 240, 160, false, None);
        assert_eq!((framed.target_w, framed.target_h), (1091, 727));
        assert_eq!(framed.top, 0.0);
        assert!((framed.left - (279.0 / 1.25 - 223.5)).abs() < 0.001);
        let (fl, fr) = snapped_span(framed_stage.0 + framed.left, framed.width, 1.25);
        let (ft, fb) = snapped_span(framed_stage.1 + framed.top, framed.height, 1.25);
        assert_eq!((fl, fr, ft, fb), (279, 1370, 105, 832));
        let (sl, sr) = snapped_span(framed_stage.0, framed_stage.2, 1.25);
        let (st, sb) = snapped_span(framed_stage.1, framed_stage.3, 1.25);
        assert_eq!((sl, sr, st, sb), (279, 1371, 105, 832));
        assert!(fl >= sl && fr <= sr && ft >= st && fb <= sb);
        // Only 727 px fit in the snapped stage; the frame must not ask for 728.
        assert_eq!(
            frame_target_size(
                873.0 * 1.25,
                582.0 * 1.25,
                240,
                160,
                false,
                Some(FillMode::Fit)
            )
            .1,
            727
        );

        // Regression: on GBC at 1040x660 @ 125% the old independent rounding
        // produced a 917 px wide texture and placed it at
        // (1040 - 917/1.25)/2; GPUI's f32 snap made that quad 916 px wide, so
        // the GPU resampled the whole frame by 916/917. The snapped-rect
        // layout paints exactly 917 px.
        let old_left = (1040.0f32 - 917.0 / 1.25) / 2.0;
        let (ol, or) = snapped_span(old_left, 917.0 / 1.25, 1.25);
        assert_eq!(or - ol, 916);
        let gbc_small = frame_layout(
            stage_rect_for(1040.0, 660.0, 160, 144, true),
            1.25,
            160,
            144,
            false,
            Some(FillMode::Fit),
        );
        assert_eq!((gbc_small.target_w, gbc_small.target_h), (917, 825));
        assert_eq!(
            snapped_span(gbc_small.left, gbc_small.width, 1.25),
            (191, 1108)
        );

        // Pixel-perfect Fit (6x -> 1440x960) and Cover (7x -> 1680x1120) at
        // 1320x800 @ 125%, and non-integer Cover/Stretch.
        let fit6 = frame_layout(
            stage_rect_for(1320.0, 800.0, 240, 160, true),
            1.25,
            240,
            160,
            true,
            Some(FillMode::Fit),
        );
        assert_eq!((fit6.target_w, fit6.target_h), (1440, 960));
        assert_eq!(snapped_span(fit6.left, fit6.width, 1.25), (105, 1545));
        assert_eq!(snapped_span(fit6.top, fit6.height, 1.25), (20, 980));
        let cover7 = frame_layout(
            stage_rect_for(1320.0, 800.0, 240, 160, true),
            1.25,
            240,
            160,
            true,
            Some(FillMode::Cover),
        );
        assert_eq!((cover7.target_w, cover7.target_h), (1680, 1120));
        assert_eq!(snapped_span(cover7.left, cover7.width, 1.25), (-15, 1665));
        // 1120 - 1000 = 120 px of vertical overflow -> 60 px cropped top and
        // bottom, i.e. 48 logical px above and below the stage.
        assert_eq!((cover7.top, cover7.height), (-48.0, 896.0));
        assert_eq!(snapped_span(cover7.top, cover7.height, 1.25), (-60, 1060));
        let cover = frame_layout(
            stage_rect_for(1320.0, 800.0, 240, 160, true),
            1.25,
            240,
            160,
            false,
            Some(FillMode::Cover),
        );
        assert_eq!((cover.target_w, cover.target_h), (1650, 1100));
        assert_eq!(cover.left, 0.0);
        assert_eq!(cover.top, -40.0);
        let stretch = frame_layout(
            stage_rect_for(1320.0, 800.0, 240, 160, true),
            1.25,
            240,
            160,
            false,
            Some(FillMode::Stretch),
        );
        assert_eq!((stretch.target_w, stretch.target_h), (1650, 1000));
        assert_eq!((stretch.left, stretch.top), (0.0, 0.0));

        // Sweep DPI, window sizes, consoles, fill modes and pixel-perfect:
        // every painted quad must snap to exactly the uploaded texture size,
        // never exceed the snapped stage for Fit, cover it for Cover and fill
        // it exactly for Stretch.
        let mut mode_count = 0;
        for sf in [
            1.0f32, 1.1, 1.15, 1.2, 1.25, 1.3, 1.4, 1.5, 1.6, 1.75, 2.0, 2.25,
        ] {
            for (vw, vh) in [
                (1320.0f32, 800.0),
                (1040.0, 660.0),
                (1281.0, 721.0),
                (1366.0, 768.0),
                (1600.0, 900.0),
                (1920.0, 1080.0),
                (1210.0, 750.0),
            ] {
                for (sw, sh) in [(240u32, 160u32), (160, 144)] {
                    for fill_window in [true, false] {
                        let stage = stage_rect_for(vw, vh, sw, sh, fill_window);
                        let (sl, sr) = snapped_span(stage.0, stage.2, sf);
                        let (st, sb) = snapped_span(stage.1, stage.3, sf);
                        let stage_px_w = (sr - sl) as u32;
                        let stage_px_h = (sb - st) as u32;
                        let modes: &[Option<FillMode>] = if fill_window {
                            &[
                                Some(FillMode::Fit),
                                Some(FillMode::Cover),
                                Some(FillMode::Stretch),
                            ]
                        } else {
                            &[None]
                        };
                        for &mode in modes {
                            for integer_scale in [false, true] {
                                let layout = frame_layout(stage, sf, sw, sh, integer_scale, mode);
                                let (il, ir) =
                                    snapped_span(stage.0 + layout.left, layout.width, sf);
                                let (it, ib) =
                                    snapped_span(stage.1 + layout.top, layout.height, sf);
                                assert_eq!(
                                    ir - il,
                                    layout.target_w as i32,
                                    "sf {sf} {vw}x{vh} {sw}x{sh} fill {fill_window} {mode:?} int {integer_scale}: quad width differs from texture"
                                );
                                assert_eq!(
                                    ib - it,
                                    layout.target_h as i32,
                                    "sf {sf} {vw}x{vh} {sw}x{sh} fill {fill_window} {mode:?} int {integer_scale}: quad height differs from texture"
                                );
                                let is_fit = mode.is_none() || mode == Some(FillMode::Fit);
                                if is_fit {
                                    assert!(
                                        layout.target_w <= stage_px_w
                                            && layout.target_h <= stage_px_h,
                                        "sf {sf} {vw}x{vh} {sw}x{sh} int {integer_scale}: Fit {}x{} exceeds snapped stage {stage_px_w}x{stage_px_h}",
                                        layout.target_w,
                                        layout.target_h
                                    );
                                    assert!(
                                        il >= sl && ir <= sr && it >= st && ib <= sb,
                                        "sf {sf} {vw}x{vh} {sw}x{sh}: Fit frame clipped by the stage"
                                    );
                                } else if mode == Some(FillMode::Stretch) {
                                    assert_eq!(
                                        (layout.target_w, layout.target_h),
                                        (stage_px_w, stage_px_h),
                                        "sf {sf} {vw}x{vh} {sw}x{sh}: Stretch does not fill the snapped stage"
                                    );
                                    assert_eq!((il, ir, it, ib), (sl, sr, st, sb));
                                } else {
                                    assert!(
                                        layout.target_w >= stage_px_w
                                            && layout.target_h >= stage_px_h,
                                        "sf {sf} {vw}x{vh} {sw}x{sh} int {integer_scale}: Cover leaves a gap"
                                    );
                                    assert!(il <= sl && ir >= sr && it <= st && ib >= sb);
                                }
                                mode_count += 1;
                            }
                        }
                    }
                }
            }
        }
        assert_eq!(mode_count, 12 * 7 * 2 * (3 + 1) * 2);
    }

    #[test]
    fn frame_scale_key_covers_source_size_and_stage_origin() {
        let base = FrameScaleKey {
            stage_x: 0.0,
            stage_y: 0.0,
            stage_w: 1320.0,
            stage_h: 800.0,
            scale_factor: 1.25,
            integer_scale: false,
            fill_mode: Some(FillMode::Fit),
            src_w: 240,
            src_h: 160,
        };
        let same = base;
        assert_eq!(base, same);
        // A different frame shape must invalidate the scaled image even when
        // the stage and settings are unchanged (a session may report a new
        // native size without the stage moving).
        assert_ne!(
            base,
            FrameScaleKey {
                src_w: 160,
                src_h: 144,
                ..base
            }
        );
        assert_ne!(base, FrameScaleKey { src_h: 144, ..base });
        // The framed theater sits below the title bar and is centred, so the
        // origin must invalidate the image as well as the size.
        assert_ne!(
            base,
            FrameScaleKey {
                stage_y: 84.0,
                ..base
            }
        );
        assert_ne!(
            base,
            FrameScaleKey {
                stage_x: 223.5,
                ..base
            }
        );
        assert_ne!(
            base,
            FrameScaleKey {
                stage_w: 873.0,
                ..base
            }
        );
        assert_ne!(
            base,
            FrameScaleKey {
                stage_h: 582.0,
                ..base
            }
        );
        assert_ne!(
            base,
            FrameScaleKey {
                fill_mode: None,
                ..base
            }
        );
        assert_ne!(
            base,
            FrameScaleKey {
                fill_mode: Some(FillMode::Cover),
                ..base
            }
        );
        assert_ne!(
            base,
            FrameScaleKey {
                integer_scale: true,
                ..base
            }
        );
        assert_ne!(
            base,
            FrameScaleKey {
                scale_factor: 1.5,
                ..base
            }
        );
    }

    #[test]
    fn screenshot_names_skip_existing_files_and_never_overwrite() {
        let dir = Path::new("C:\\roms");
        // Fresh folder: the first free name is `-1.png`.
        let first = next_screenshot_path(dir, "pokemon", |_| false).unwrap();
        assert_eq!(first, dir.join("pokemon-1.png"));
        // Existing captures are skipped.
        let taken = |path: &Path| {
            matches!(
                path.file_name().and_then(|name| name.to_str()),
                Some("pokemon-1.png" | "pokemon-2.png")
            )
        };
        let next = next_screenshot_path(dir, "pokemon", taken).unwrap();
        assert_eq!(next, dir.join("pokemon-3.png"));
        // Once every index from 1 to 10000 exists the helper reports failure.
        // The old loop incremented to 10000 with the condition already false
        // and handed back `-10000.png`, overwriting an existing capture.
        let all_taken = |path: &Path| {
            let name = path
                .file_name()
                .and_then(|name| name.to_str())
                .unwrap_or("");
            name.starts_with("pokemon-") && name.ends_with(".png")
        };
        assert!(next_screenshot_path(dir, "pokemon", all_taken).is_none());
        // The last allowed index is still used when it is the only free one.
        let only_last_free = |path: &Path| {
            path.file_name().and_then(|name| name.to_str()) != Some("pokemon-10000.png")
        };
        assert_eq!(
            next_screenshot_path(dir, "pokemon", only_last_free).unwrap(),
            dir.join("pokemon-10000.png")
        );
        // Other stems are independent.
        let other = next_screenshot_path(dir, "koro", |_| false).unwrap();
        assert_eq!(other, dir.join("koro-1.png"));
    }

    #[test]
    fn idle_shelves_refresh_relative_time_once_per_minute() {
        // Library: one repaint when the minute bucket changes, none within it.
        let mut last = 100;
        assert!(!relative_time_tick(Page::Library, false, 100, &mut last));
        assert!(relative_time_tick(Page::Library, false, 101, &mut last));
        assert_eq!(last, 101);
        assert!(!relative_time_tick(Page::Library, false, 101, &mut last));
        // Home is Play without a session and must refresh too.
        let mut last = 100;
        assert!(relative_time_tick(Page::Play, false, 101, &mut last));
        // The running player repaints every frame; the bucket still advances so
        // leaving it does not force an immediate extra tick.
        let mut last = 100;
        assert!(!relative_time_tick(Page::Play, true, 101, &mut last));
        assert_eq!(last, 101);
        assert!(!relative_time_tick(Page::Play, true, 102, &mut last));
        assert_eq!(last, 102);
        // Settings has no relative times and does not schedule repaints for it.
        let mut last = 100;
        assert!(!relative_time_tick(Page::Settings, false, 101, &mut last));
        // A skipped minute (sleep/resume) is still a change.
        assert!(relative_time_tick(Page::Library, false, 500, &mut last));
    }

    fn legacy_scale_nearest(src: &[u8], sw: usize, sh: usize, dw: usize, dh: usize) -> Vec<u8> {
        let mut xmap = Vec::new();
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

    /// Microbenchmark for the frame scaler against the previous gather
    /// implementation. Run with:
    /// `cargo test --release --lib bench_nearest -- --ignored --nocapture`
    #[test]
    #[ignore = "microbenchmark; run explicitly with --release -- --ignored --nocapture"]
    fn bench_nearest_scale_old_vs_new() {
        use std::hint::black_box;
        let cases = [
            (
                "GBA 1320x800@125% Fit (full window)",
                240usize,
                160usize,
                1500usize,
                1000usize,
            ),
            ("GBC 1320x800@125% Fit (full window)", 160, 144, 1111, 1000),
            ("GBA 1920x1080@125% Fit (full window)", 240, 160, 2025, 1350),
            ("GBC 1040x660@125% Fit (full window)", 160, 144, 917, 825),
            ("GBA pixel-perfect 6x Fit", 240, 160, 1440, 960),
            ("GBA pixel-perfect 7x Cover", 240, 160, 1680, 1120),
        ];
        let iterations = 40u32;
        let mut scratch = ScaleScratch::default();
        for (name, sw, sh, dw, dh) in cases {
            let src: Vec<u8> = (0..sw * sh * 4).map(|i| (i * 37 + 11) as u8).collect();
            // Correctness first: both implementations must agree.
            let old = legacy_scale_nearest(&src, sw, sh, dw, dh);
            let new = scale_nearest_bgra(&src, sw, sh, dw, dh, &mut scratch);
            assert!(old == new, "{name}: new scaler differs from legacy output");
            let mut old_best = f64::MAX;
            let mut new_best = f64::MAX;
            for _ in 0..iterations {
                let t = std::time::Instant::now();
                let out = black_box(legacy_scale_nearest(black_box(&src), sw, sh, dw, dh));
                black_box(&out);
                old_best = old_best.min(t.elapsed().as_secs_f64());
                let t = std::time::Instant::now();
                let out = black_box(scale_nearest_bgra(
                    black_box(&src),
                    sw,
                    sh,
                    dw,
                    dh,
                    &mut scratch,
                ));
                black_box(&out);
                new_best = new_best.min(t.elapsed().as_secs_f64());
            }
            let out_mb = (dw * dh * 4) as f64 / 1_048_576.0;
            println!(
                "{name}: legacy {:.3} ms, new {:.3} ms, {:.2}x faster, {:.2} MB/frame, new {:.1} GB/s",
                old_best * 1e3,
                new_best * 1e3,
                old_best / new_best,
                out_mb,
                out_mb / 1024.0 / new_best
            );
        }
    }

    #[test]
    fn syncing_recent_titles_replaces_stale_cartridge_header_names() {
        let path = PathBuf::from(r"C:\Games\宝可梦水银.gba");
        let game = GameInfo {
            path: path.clone(),
            title: "宝可梦水银".to_string(),
            rom_title: "POKEMON FIRE".to_string(),
            platform: crate::library::Platform::Gba,
            size: 32 * 1024 * 1024,
            game_code: Some("BPRE".to_string()),
        };
        let mut recent = vec![RecentEntry {
            path,
            title: "POKEMON FIRE".to_string(),
            platform: crate::library::Platform::Gba,
            last_played: 1,
        }];
        assert!(sync_recent_titles(&[game], &mut recent));
        assert_eq!(recent[0].title, "宝可梦水银");
        assert!(!sync_recent_titles(&[recent_game()], &mut recent));
    }

    fn recent_game() -> GameInfo {
        GameInfo {
            path: PathBuf::from(r"C:\Games\宝可梦水银.gba"),
            title: "宝可梦水银".to_string(),
            rom_title: "POKEMON FIRE".to_string(),
            platform: crate::library::Platform::Gba,
            size: 32 * 1024 * 1024,
            game_code: Some("BPRE".to_string()),
        }
    }
}
