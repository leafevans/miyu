// SPDX-License-Identifier: MPL-2.0
//! Headless validation of the CPUI player without opening a window.
//!
//! [`run`] loads a real ROM through the reused `runtime::Session`, steps it for N frames,
//! converts each frame to RGBA and publishes it to `Shared`, then drives the real
//! `App::ui` / `App::paint` pair through `Context::frame` on an `Offscreen` target. The
//! snapshot is compared against the published RGBA frame pixel-for-pixel (full-window
//! mapping) and can be written as a PNG for visual inspection. This exercises the exact
//! emulation → RGBA → `Frame::pixels_scaled` path that the live window uses, minus winit
//! presentation and Win32 keyboard polling.
//!
//! [`run_smoke`] does the same with a synthetic RGBA test pattern, no ROM or DLL needed.

use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Instant;

use cpui::{Context, FontSet, Offscreen};

use crate::app::{App, AppOptions, LogTarget};
use crate::audio::DEFAULT_SAMPLE_RATE;
use crate::bench::expected_source_pixel;
use crate::player::{Shared, bgra_to_rgba_in_place};
use crate::runtime::Session;
use crate::settings::Settings;

/// Inputs for a headless run of the real player pipeline.
#[derive(Clone, Debug)]
pub struct HeadlessOptions {
    /// Emulated frames to step before rendering.
    pub frames: usize,
    /// Offscreen target size in logical pixels (scale 1.0).
    pub width: u32,
    pub height: u32,
    /// Write the CPUI snapshot (game + HUD if any) as a PNG here.
    pub render: Option<PathBuf>,
    /// Aspect-fit with letterbox bars instead of filling the window.
    pub fit: bool,
}

impl Default for HeadlessOptions {
    fn default() -> Self {
        HeadlessOptions {
            frames: 120,
            width: 1280,
            height: 720,
            render: None,
            fit: false,
        }
    }
}

/// What a headless run observed.
#[derive(Clone, Debug)]
pub struct HeadlessReport {
    pub rom: PathBuf,
    pub title: String,
    pub frames: usize,
    pub src_w: u32,
    pub src_h: u32,
    pub win_w: u32,
    pub win_h: u32,
    pub run_ms_mean: f64,
    pub work_ms_mean: f64,
    pub audio_frames_drained: u64,
    /// Pixels actually compared against the RGBA source (full window, or 1 when `--fit`).
    pub pixels_checked: u64,
    pub mismatches: u64,
    pub first_mismatch: Option<String>,
    /// Whether the on-screen size matches the source aspect ratio (for `--fit`).
    pub fit: bool,
    pub png: Option<PathBuf>,
    pub checksum: u64,
}

fn fnv1a(snapshot: &[u32]) -> u64 {
    let mut hash: u64 = 0xcbf2_9ce4_8422_2325;
    for &pixel in snapshot {
        for byte in pixel.to_le_bytes() {
            hash ^= u64::from(byte);
            hash = hash.wrapping_mul(0x0000_0100_0000_01b3);
        }
    }
    hash
}

fn snapshot_rgba(pixels: &[u32]) -> Vec<u8> {
    let mut out = Vec::with_capacity(pixels.len() * 4);
    for &pixel in pixels {
        out.extend_from_slice(&[
            ((pixel >> 16) & 0xFF) as u8,
            ((pixel >> 8) & 0xFF) as u8,
            (pixel & 0xFF) as u8,
            ((pixel >> 24) & 0xFF) as u8,
        ]);
    }
    out
}

fn argb(rgba: &[u8], index: usize) -> u32 {
    (0xFF00_0000u32)
        | (u32::from(rgba[index]) << 16)
        | (u32::from(rgba[index + 1]) << 8)
        | u32::from(rgba[index + 2])
}

/// Compares the snapshot against a full-window RGBA blit of the source.
/// Returns `(pixels_checked, mismatches, first_mismatch)`. With `fit` only the center
/// pixel is checked (the letterbox bars are drawn by the view, not the blitter).
fn compare_snapshot(
    pixels: &[u32],
    win_w: u32,
    win_h: u32,
    rgba: &[u8],
    src_w: u32,
    src_h: u32,
    fit: bool,
) -> (u64, u64, Option<String>) {
    if pixels.len() != (win_w as usize * win_h as usize)
        || rgba.len() < src_w as usize * src_h as usize * 4
    {
        return (
            0,
            1,
            Some("snapshot or source has an unexpected size".to_string()),
        );
    }
    if fit {
        let sx = src_w / 2;
        let sy = src_h / 2;
        let expected = argb(rgba, ((sy * src_w + sx) * 4) as usize);
        let got = pixels[(win_h / 2 * win_w + win_w / 2) as usize];
        return if got == expected {
            (1, 0, None)
        } else {
            (
                1,
                1,
                Some(format!(
                    "center: got {got:#010x}, expected {expected:#010x}"
                )),
            )
        };
    }
    let mut checked = 0u64;
    let mut mismatches = 0u64;
    let mut first = None;
    for dy in 0..win_h {
        for dx in 0..win_w {
            let (sx, sy) = expected_source_pixel(dx, dy, win_w, win_h, src_w, src_h);
            let expected = argb(rgba, ((sy * src_w + sx) * 4) as usize);
            let got = pixels[(dy * win_w + dx) as usize];
            checked += 1;
            if got != expected {
                mismatches += 1;
                if first.is_none() {
                    first = Some(format!(
                        "dst ({dx},{dy}) <- src ({sx},{sy}): got {got:#010x}, expected {expected:#010x}"
                    ));
                }
            }
        }
    }
    (checked, mismatches, first)
}

/// Runs a real ROM through Session → RGBA → `App::ui`/`App::paint` → Offscreen snapshot.
pub fn run(rom: &Path, opts: &HeadlessOptions, fonts: &FontSet) -> Result<HeadlessReport, String> {
    let mut session = Session::open(rom, DEFAULT_SAMPLE_RATE)?;
    let title = session.info().title.clone();
    let shared = Arc::new(Shared::new());
    let mut bgra: Vec<u8> = Vec::new();
    let mut last_rgba: Vec<u8> = Vec::new();
    let mut last_size = (0u32, 0u32);
    let mut pcm: Vec<i16> = Vec::new();
    let mut run_ns = 0u128;
    let mut work_ns = 0u128;
    let mut audio_frames = 0u64;
    for _ in 0..opts.frames.max(1) {
        let started = Instant::now();
        session.run_frame()?;
        run_ns += started.elapsed().as_nanos();
        pcm.clear();
        audio_frames += session.drain_audio(&mut pcm) as u64;
        let (width, height) = session.frame_bgra(&mut bgra)?;
        bgra_to_rgba_in_place(&mut bgra);
        work_ns += started.elapsed().as_nanos();
        last_size = (width, height);
        last_rgba = bgra.clone();
        shared.publish_frame(width, height, bgra.clone());
    }
    let frames = opts.frames.max(1);

    let mut app = App::with_shared(
        Settings::default(),
        AppOptions {
            log: LogTarget::None,
            fullscreen: false,
            fit: opts.fit,
            audio_enabled: false,
            theme_override: None,
            ..AppOptions::default()
        },
        Arc::clone(&shared),
    );
    app.player.title = title.clone();
    app.rom_path = Some(rom.to_path_buf());

    let mut target = Offscreen::with_fonts(opts.width as f32, opts.height as f32, 1.0, fonts)
        .map_err(|err| format!("cannot create offscreen target: {err}"))?;
    let mut ctx = Context::new(app.theme);
    // Three frames: frame 1 lays out and paints, frames 2-3 settle layout/font caches.
    let mut drawn = false;
    for _ in 0..3 {
        let out = ctx.frame(&mut target, &mut app);
        drawn = out.drawn;
    }
    if !drawn {
        return Err("CPUI did not draw the headless frame".to_string());
    }
    let snapshot = target.snapshot();
    if (snapshot.width, snapshot.height) != (opts.width, opts.height) {
        return Err(format!(
            "snapshot is {}x{}, expected {}x{}",
            snapshot.width, snapshot.height, opts.width, opts.height
        ));
    }
    let (pixels_checked, mismatches, first_mismatch) = compare_snapshot(
        &snapshot.pixels,
        opts.width,
        opts.height,
        &last_rgba,
        last_size.0,
        last_size.1,
        opts.fit,
    );
    let mut png_out = None;
    if let Some(path) = &opts.render {
        if let Some(parent) = path
            .parent()
            .filter(|parent| !parent.as_os_str().is_empty())
        {
            std::fs::create_dir_all(parent)
                .map_err(|err| format!("cannot create {}: {err}", parent.display()))?;
        }
        let rgba = snapshot_rgba(&snapshot.pixels);
        let png = cpui_render::png::encode(opts.width, opts.height, &rgba);
        std::fs::write(path, &png)
            .map_err(|err| format!("cannot write {}: {err}", path.display()))?;
        png_out = Some(path.clone());
    }
    Ok(HeadlessReport {
        rom: rom.to_path_buf(),
        title,
        frames,
        src_w: last_size.0,
        src_h: last_size.1,
        win_w: opts.width,
        win_h: opts.height,
        run_ms_mean: run_ns as f64 / 1e6 / frames as f64,
        work_ms_mean: work_ns as f64 / 1e6 / frames as f64,
        audio_frames_drained: audio_frames,
        pixels_checked,
        mismatches,
        first_mismatch,
        fit: opts.fit,
        png: png_out,
        checksum: fnv1a(&snapshot.pixels),
    })
}

/// Result of the synthetic no-ROM smoke test.
#[derive(Clone, Debug)]
pub struct SmokeReport {
    pub win_w: u32,
    pub win_h: u32,
    pub pixels_checked: u64,
    pub mismatches: u64,
    pub first_mismatch: Option<String>,
    pub checksum: u64,
}

/// Publishes a synthetic 160x144 RGBA pattern and renders it through `App` at 1280x720,
/// comparing every snapshot pixel. Needs no ROM, DLL or window.
pub fn run_smoke(fonts: &FontSet) -> Result<SmokeReport, String> {
    let (src_w, src_h) = (160u32, 144u32);
    let (win_w, win_h) = (1280u32, 720u32);
    let rgba = crate::bench::test_pattern(src_w, src_h);
    let shared = Arc::new(Shared::new());
    shared.publish_frame(src_w, src_h, rgba.clone());
    let mut app = App::with_shared(
        Settings::default(),
        AppOptions {
            log: LogTarget::None,
            audio_enabled: false,
            ..AppOptions::default()
        },
        Arc::clone(&shared),
    );
    app.player.title = "Smoke Test".to_string();
    let mut target = Offscreen::with_fonts(win_w as f32, win_h as f32, 1.0, fonts)
        .map_err(|err| format!("cannot create offscreen target: {err}"))?;
    let mut ctx = Context::new(app.theme);
    for _ in 0..2 {
        let out = ctx.frame(&mut target, &mut app);
        if !out.drawn {
            return Err("CPUI did not draw the smoke frame".to_string());
        }
    }
    let snapshot = target.snapshot();
    if (snapshot.width, snapshot.height) != (win_w, win_h) {
        return Err(format!(
            "snapshot is {}x{}, expected {win_w}x{win_h}",
            snapshot.width, snapshot.height
        ));
    }
    let (pixels_checked, mismatches, first_mismatch) =
        compare_snapshot(&snapshot.pixels, win_w, win_h, &rgba, src_w, src_h, false);
    Ok(SmokeReport {
        win_w,
        win_h,
        pixels_checked,
        mismatches,
        first_mismatch,
        checksum: fnv1a(&snapshot.pixels),
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn argb_packs_rgba_and_ignores_source_alpha() {
        assert_eq!(argb(&[0x11, 0x22, 0x33, 0x00], 0), 0xFF11_2233);
    }

    #[test]
    fn compare_snapshot_detects_a_wrong_pixel() {
        let rgba = crate::bench::test_pattern(4, 2);
        let mut pixels = vec![0u32; 8 * 4];
        for dy in 0..4u32 {
            for dx in 0..8u32 {
                let (sx, sy) = expected_source_pixel(dx, dy, 8, 4, 4, 2);
                pixels[(dy * 8 + dx) as usize] = argb(&rgba, ((sy * 4 + sx) * 4) as usize);
            }
        }
        let (checked, bad, _) = compare_snapshot(&pixels, 8, 4, &rgba, 4, 2, false);
        assert_eq!((checked, bad), (32, 0));
        pixels[17] ^= 0x0000_0100;
        let (_, bad, first) = compare_snapshot(&pixels, 8, 4, &rgba, 4, 2, false);
        assert_eq!(bad, 1);
        assert!(first.unwrap().contains("dst (1,2)"));
    }
}
