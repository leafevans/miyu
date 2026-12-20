// SPDX-License-Identifier: MPL-2.0
//! Offscreen end-to-end tests for the CPUI player's App/paint path.
//!
//! No window, ROM or DLL is needed: frames are published straight into `Shared` and the real
//! `App::ui` / `App::paint` pair is driven by `cpui::Context::frame` on an `Offscreen` target.
//! The tests cover the full-window RGBA mapping, the hotkey action counters the worker bumps,
//! the overlay visibility state machine, pause, worker results -> toasts, and the clickable
//! HUD buttons.

use std::sync::Arc;
use std::time::{Duration, Instant};

use cpui::{Context, FontSet, Offscreen};
use miyu_desktop::app::{App, AppOptions, LogTarget, Page, TOAST_DURATION, ToastKind};
use miyu_desktop::bench::expected_source_pixel;
use miyu_desktop::fonts::font_set;
use miyu_desktop::player::{CommandResult, Shared, WorkerCommand};
use miyu_desktop::settings::Settings;

fn fonts() -> FontSet {
    font_set().0
}

fn new_app(shared: &Arc<Shared>) -> App {
    let mut app = App::with_shared(
        Settings::default(),
        AppOptions {
            log: LogTarget::Memory,
            audio_enabled: false,
            ..AppOptions::default()
        },
        Arc::clone(shared),
    );
    app.player.title = "Test ROM".to_string();
    app
}

fn argb(rgba: &[u8], index: usize) -> u32 {
    (0xFF00_0000u32)
        | (u32::from(rgba[index]) << 16)
        | (u32::from(rgba[index + 1]) << 8)
        | u32::from(rgba[index + 2])
}

fn assert_full_window_blit(
    app: &App,
    pixels: &[u32],
    win_w: u32,
    win_h: u32,
    rgba: &[u8],
    src_w: u32,
    src_h: u32,
) {
    assert_eq!(pixels.len(), (win_w * win_h) as usize);
    let mut mismatches = 0usize;
    let mut first = None;
    for dy in 0..win_h {
        for dx in 0..win_w {
            let (sx, sy) = expected_source_pixel(dx, dy, win_w, win_h, src_w, src_h);
            let expected = argb(rgba, ((sy * src_w + sx) * 4) as usize);
            let got = pixels[(dy * win_w + dx) as usize];
            if got != expected {
                mismatches += 1;
                if first.is_none() {
                    first = Some((dx, dy, sx, sy, got, expected));
                }
            }
        }
    }
    assert_eq!(
        mismatches, 0,
        "mismatches {mismatches}, first {first:?}, player {:?}x{:?}",
        app.player.width, app.player.height
    );
}

#[test]
fn full_window_blit_is_pixel_exact_for_gb_and_gba_frames() {
    let fonts = fonts();
    for (src_w, src_h, win_w, win_h) in [(160u32, 144u32, 640u32, 360u32), (240, 160, 1280, 720)] {
        let rgba = miyu_desktop::bench::test_pattern(src_w, src_h);
        let shared = Arc::new(Shared::new());
        let seq = shared.publish_frame(src_w, src_h, rgba.clone());
        let mut app = new_app(&shared);
        let mut target = Offscreen::with_fonts(win_w as f32, win_h as f32, 1.0, &fonts).unwrap();
        let mut ctx = Context::new(app.theme);
        for _ in 0..2 {
            let out = ctx.frame(&mut target, &mut app);
            assert!(out.drawn);
        }
        assert_eq!(app.player.last_seq, seq);
        assert_eq!(app.player.revision, seq);
        assert_eq!((app.player.width, app.player.height), (src_w, src_h));
        assert_eq!(app.player.frame, rgba);
        assert!(
            !app.overlay.visible(false, Instant::now()),
            "the HUD must start hidden"
        );
        assert_full_window_blit(
            &app,
            &target.snapshot().pixels,
            win_w,
            win_h,
            &rgba,
            src_w,
            src_h,
        );
    }
}

#[test]
fn hotkeys_drive_fullscreen_overlay_escape_and_quit() {
    let fonts = fonts();
    let shared = Arc::new(Shared::new());
    let rgba = miyu_desktop::bench::test_pattern(160, 144);
    shared.publish_frame(160, 144, rgba);
    let mut app = new_app(&shared);
    let mut target = Offscreen::with_fonts(640.0, 360.0, 1.0, &fonts).unwrap();
    let mut ctx = Context::new(app.theme);
    let out = ctx.frame(&mut target, &mut app);
    assert!(out.drawn);
    assert_eq!(out.fullscreen, None);

    // F11 -> the worker bumps fullscreen_seq; App toggles and asks CPUI for fullscreen for one frame.
    shared.request_fullscreen();
    let out = ctx.frame(&mut target, &mut app);
    assert_eq!(out.fullscreen, Some(true));
    assert!(app.fullscreen);
    let out = ctx.frame(&mut target, &mut app);
    assert_eq!(
        out.fullscreen, None,
        "the request is sent only on the change frame"
    );
    assert!(app.fullscreen);

    // O -> pins the HUD overlay.
    shared.request_overlay_toggle();
    let out = ctx.frame(&mut target, &mut app);
    assert_eq!(out.fullscreen, None);
    assert!(app.overlay.is_pinned());
    assert!(app.overlay.visible(false, Instant::now()));

    // Esc while the overlay is visible: dismisses it first, nothing else changes.
    shared.request_esc();
    let out = ctx.frame(&mut target, &mut app);
    assert!(!app.overlay.visible(false, Instant::now()));
    assert!(!app.overlay.is_pinned());
    assert!(app.fullscreen, "first Esc only dismissed the overlay");
    assert_eq!(out.fullscreen, None);
    assert!(!out.quit);

    // Second Esc: leaves fullscreen.
    shared.request_esc();
    let out = ctx.frame(&mut target, &mut app);
    assert_eq!(out.fullscreen, Some(false));
    assert!(!app.fullscreen);
    assert!(!out.quit);

    // Third Esc: asks CPUI to quit the app.
    shared.request_esc();
    let out = ctx.frame(&mut target, &mut app);
    assert!(out.quit);
}

#[test]
fn pause_shows_badge_and_overlay_until_resumed() {
    let fonts = fonts();
    let shared = Arc::new(Shared::new());
    shared.publish_frame(160, 144, miyu_desktop::bench::test_pattern(160, 144));
    let mut app = new_app(&shared);
    let mut target = Offscreen::with_fonts(640.0, 360.0, 1.0, &fonts).unwrap();
    let mut ctx = Context::new(app.theme);
    let baseline = ctx.frame(&mut target, &mut app);
    assert!(baseline.drawn);

    // Pause via the shared flag (what Space and the Pause button do): the overlay appears.
    assert!(shared.toggle_pause());
    let out = ctx.frame(&mut target, &mut app);
    assert!(out.drawn);
    assert!(
        app.overlay.visible(true, Instant::now()),
        "pausing reveals the HUD"
    );
    assert!(app.player.was_paused);

    // Esc dismisses the paused overlay without resuming.
    shared.request_esc();
    let out = ctx.frame(&mut target, &mut app);
    assert!(out.drawn);
    assert!(!app.overlay.visible(true, Instant::now()));
    assert!(shared.is_paused());

    // Resume: the paused overlay state clears; nothing re-shows the HUD.
    assert!(!shared.toggle_pause());
    let out = ctx.frame(&mut target, &mut app);
    assert!(out.drawn);
    assert!(!app.player.was_paused);
    assert!(!app.overlay.visible(false, Instant::now()));
}

#[test]
fn pointer_at_the_top_reveals_a_clickable_pause_button() {
    let fonts = fonts();
    let shared = Arc::new(Shared::new());
    shared.publish_frame(160, 144, miyu_desktop::bench::test_pattern(160, 144));
    let mut app = new_app(&shared);
    let mut target = Offscreen::with_fonts(1280.0, 720.0, 1.0, &fonts).unwrap();
    let mut ctx = Context::new(app.theme);
    let out = ctx.frame(&mut target, &mut app);
    assert!(out.drawn);
    assert!(!app.overlay.visible(false, Instant::now()));

    // Move the pointer into the top strip: the HUD reveals (hover alone, no click yet).
    ctx.input.pointer = Some((44.0, 34.0));
    let out = ctx.frame(&mut target, &mut app);
    assert!(out.drawn);
    assert!(
        app.overlay.visible(false, Instant::now()),
        "pointer near the top shows the HUD"
    );
    let hovered = target.snapshot().pixels.clone();

    // Press and release on the first HUD button (Pause). CPUI hit-tests the overlay.
    ctx.input.pressed = true;
    ctx.input.down = true;
    let _ = ctx.frame(&mut target, &mut app);
    ctx.input.pressed = false;
    ctx.input.released = true;
    ctx.input.down = false;
    let _ = ctx.frame(&mut target, &mut app);
    ctx.input.released = false;
    ctx.input.pointer = None;
    let _ = ctx.frame(&mut target, &mut app);
    assert!(
        shared.is_paused(),
        "clicking the first HUD button pauses playback"
    );
    assert!(
        app.overlay.visible(true, Instant::now()),
        "paused keeps the HUD (and paused badge) up"
    );
    let paused_pixels = target.snapshot().pixels.clone();
    assert_ne!(
        hovered, paused_pixels,
        "pausing changes what is on screen (button + paused badge)"
    );
}

#[test]
fn worker_results_become_toasts_and_expire() {
    let fonts = fonts();
    let shared = Arc::new(Shared::new());
    shared.publish_frame(160, 144, miyu_desktop::bench::test_pattern(160, 144));
    let mut app = new_app(&shared);
    let mut target = Offscreen::with_fonts(640.0, 360.0, 1.0, &fonts).unwrap();
    let mut ctx = Context::new(app.theme);
    let _ = ctx.frame(&mut target, &mut app);
    assert!(app.toast.is_none());

    shared.push_command_result(CommandResult {
        command: WorkerCommand::SaveSlot(2),
        result: Ok(()),
        saved_at: Some(1_700_000_000),
    });
    let out = ctx.frame(&mut target, &mut app);
    assert!(out.drawn);
    let toast = app.toast.as_ref().expect("save result becomes a toast");
    assert_eq!(toast.message, "Saved slot 2");
    assert_eq!(toast.kind, ToastKind::Success);

    // A failing load reports the worker's error text.
    shared.push_command_result(CommandResult {
        command: WorkerCommand::LoadSlot(1),
        result: Err("failed to read state file".to_string()),
        saved_at: None,
    });
    let _ = ctx.frame(&mut target, &mut app);
    let toast = app.toast.as_ref().expect("load failure becomes a toast");
    assert!(
        toast.message.contains("Load slot 1 failed"),
        "{}",
        toast.message
    );
    assert!(
        toast.message.contains("failed to read state file"),
        "{}",
        toast.message
    );
    assert_eq!(toast.kind, ToastKind::Error);

    // Toast is shown for TOAST_DURATION; once it expires the next frame clears it.
    app.toast.as_mut().unwrap().until = Instant::now() - Duration::from_millis(1);
    let _ = ctx.frame(&mut target, &mut app);
    assert!(app.toast.is_none());
    assert!(TOAST_DURATION >= Duration::from_secs(1));
}

#[test]
fn invalid_rom_ui_action_reports_error_without_starting_a_worker() {
    let shared = Arc::new(Shared::new());
    let mut app = new_app(&shared);
    // A path that does not exist is not a supported ROM: no file writes are needed.
    let bogus = std::env::temp_dir().join("miyu-desktop-definitely-not-a-rom-xyz.txt");
    let _ = std::fs::remove_file(&bogus);
    let now = Instant::now();
    assert!(!app.open_rom_ui(&bogus, now));
    assert!(app.worker.is_none());
    let toast = app.toast.as_ref().expect("invalid ROM reports a toast");
    assert_eq!(toast.kind, ToastKind::Error);
    assert!(
        toast.message.contains("Not a supported ROM"),
        "{}",
        toast.message
    );
}

#[test]
fn app_routes_placeholder_pages_and_returns_to_the_player() {
    let fonts = fonts();
    let shared = Arc::new(Shared::new());
    let mut app = new_app(&shared);
    app.set_page(Page::Home);
    let mut target = Offscreen::with_fonts(640.0, 360.0, 1.0, &fonts).unwrap();
    let mut ctx = Context::new(app.theme);
    let out = ctx.frame(&mut target, &mut app);
    assert!(out.drawn);
    assert_eq!(app.page, Page::Home);
    let home_pixels = target.snapshot().pixels.clone();
    app.set_page(Page::Play);
    let _ = ctx.frame(&mut target, &mut app);
    assert_eq!(app.page, Page::Play);
    assert_ne!(
        home_pixels,
        target.snapshot().pixels,
        "switching pages repaints"
    );
}

#[test]
fn bench_case_matches_snapshot_and_reports_full_damage() {
    let fonts = fonts();
    let case = miyu_desktop::bench::BenchCase {
        src_w: 160,
        src_h: 144,
        win_w: 640,
        win_h: 360,
    };
    let opts = miyu_desktop::bench::BenchOptions {
        frames: 6,
        warmup: 3,
    };
    let result = miyu_desktop::bench::run_case(&fonts, case, 1, &opts)
        .expect("bench case verifies its blit");
    assert_eq!(result.mapping_mismatches, 0);
    assert_eq!(result.mapping_samples, 104);
    assert!(result.frames == 6 && result.warmup == 3);
    assert!(result.wall_ms_mean > 0.0 && result.paint_phase_ms_mean > 0.0);
    assert!(
        result.damaged_mean >= result.damaged_full * 0.999,
        "damaged {} vs full {}",
        result.damaged_mean,
        result.damaged_full
    );
    assert!(result.checksum != 0);
}

#[test]
fn integer_scale_letterboxes_with_whole_pixel_steps_and_black_bars() {
    let fonts = fonts();
    let shared = Arc::new(Shared::new());
    let rgba = miyu_desktop::bench::test_pattern(160, 144);
    shared.publish_frame(160, 144, rgba.clone());
    let mut app = new_app(&shared);
    app.settings.integer_scale = true;
    let (win_w, win_h) = (1280u32, 720u32);
    let mut target = Offscreen::with_fonts(win_w as f32, win_h as f32, 1.0, &fonts).unwrap();
    let mut ctx = Context::new(app.theme);
    let out = ctx.frame(&mut target, &mut app);
    assert!(out.drawn);
    let pixels = target.snapshot().pixels.clone();
    // 160x144 into 1280x720: fit = min(8, 5) = 5 -> 800x720, centered horizontally at x=240.
    let (fit_w, fit_h, left) = (800u32, 720u32, 240u32);
    assert_eq!(
        pixels[(10 * win_w + 10) as usize],
        0xFF00_0000,
        "left bar is black"
    );
    assert_eq!(
        pixels[(10 * win_w + (win_w - 10)) as usize],
        0xFF00_0000,
        "right bar is black"
    );
    let mut mismatches = 0usize;
    for dy in 0..fit_h {
        for dx in 0..fit_w {
            let (sx, sy) = expected_source_pixel(dx, dy, fit_w, fit_h, 160, 144);
            let expected = argb(&rgba, ((sy * 160 + sx) * 4) as usize);
            if pixels[(dy * win_w + left + dx) as usize] != expected {
                mismatches += 1;
            }
        }
    }
    assert_eq!(
        mismatches, 0,
        "integer-scaled image must be pixel-exact in its 800x720 rect"
    );
}
