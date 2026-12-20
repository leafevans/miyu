// SPDX-License-Identifier: MPL-2.0
//! Full-window player view: RGBA frame blit + floating HUD controls + hotkeys.
//!
//! Rendering path: `ui()` declares one full-window `custom_area` whose revision is the
//! worker frame sequence, so every new frame damages the whole window and `paint()` runs;
//! `paint()` calls `Frame::pixels_scaled` with the latest RGBA frame (nearest-neighbour,
//! stretched to fill the window by default, or aspect-fit with `--fit`). The HUD is drawn
//! as CPUI overlays above the game and never shrinks the game area.

use std::time::Instant;

use cpui::{Color, Frame, Place, Rect, Sizing, Ui};

use crate::app::{App, Page, TOAST_DURATION, ToastKind};
use crate::pacing;

/// `custom_area` tag identifying the game surface in `App::paint`.
pub const GAME_TAG: u32 = 1;

/// Key labels for the HUD legend (kept together so the README and tests agree).
pub const LEGEND: &str =
    "Space Pause · Tab hold fast-forward · F Toggle FF · F11 Fullscreen · O Overlay · Esc Back";

/// Declares the player interface for one CPUI frame.
pub fn ui(app: &mut App, ui: &mut Ui<'_>) {
    let now = Instant::now();

    // ---- worker health: surface a fatal core error and audio-device trouble once ----------
    if app.fatal.is_none()
        && let Some(err) = app.shared.fatal()
    {
        app.fatal = Some(err.clone());
        app.show_toast(err, ToastKind::Error, now);
    }
    if !app.audio_warned
        && app.audio_enabled
        && app.settings.audio_enabled
        && app.shared.frames() > 0
        && !app.shared.audio_ok()
        && let Some(err) = app.shared.audio_error()
    {
        app.audio_warned = true;
        app.show_toast(format!("Audio unavailable: {err}"), ToastKind::Info, now);
    }

    let paused = app.shared.is_paused();
    if paused != app.player.was_paused {
        app.overlay.on_paused(paused);
        app.player.was_paused = paused;
    }

    // ---- hotkey actions from the worker (edge-triggered action counters) ------------------
    handle_hotkeys(app, ui, now, paused);

    // ---- pointer reveals the HUD near the top; the state machine decides visibility ---------
    app.overlay.on_pointer(ui.pointer(), now);
    let show_overlay = app.overlay.visible(paused, now);
    app.shared.set_overlay_visible(show_overlay);

    // ---- newest frame -> RGBA cache + new custom_area revision ------------------------------
    if let Some((seq, width, height)) = app
        .shared
        .copy_newer_frame(app.player.last_seq, &mut app.player.frame)
    {
        app.player.last_seq = seq;
        app.player.width = width;
        app.player.height = height;
        app.player.revision = seq;
    }

    // The game surface fills the window edge to edge, behind every overlay.
    ui.custom_area(GAME_TAG, Sizing::FILL, Sizing::FILL)
        .revision(app.player.revision)
        .opaque()
        .aria_label("Game screen");

    // ---- floating overlays -----------------------------------------------------------------
    if show_overlay {
        hud(app, ui, paused);
    }
    if paused && app.fatal.is_none() {
        ui.overlay(Place::Center)
            .px(20.0)
            .py(14.0)
            .bg_surface()
            .rounded_full()
            .bordered()
            .shadow_md()
            .children(|ui| {
                ui.text(app.lang.t("Paused · Space to resume"));
            });
    }
    if let Some(toast) = &app.toast {
        let (_, height) = ui.window_size();
        let accent = match toast.kind {
            ToastKind::Error => app.theme.danger,
            ToastKind::Success => app.theme.success,
            ToastKind::Info => app.theme.accent,
        };
        let message = toast.message.clone();
        ui.overlay(Place::At(12.0, (height - 52.0).max(12.0)))
            .px(12.0)
            .py(8.0)
            .bg_surface()
            .rounded(10.0)
            .bordered()
            .shadow_md()
            .children(|ui| {
                ui.text(message).text_color(accent).text_sm();
            });
    }
    if app.worker.is_none()
        && app.player.title.is_empty()
        && app.fatal.is_none()
        && app.shared.latest_seq() == 0
    {
        // Player page with no session (started without a ROM, or after going Home): offer the
        // ways out instead of an empty canvas.
        ui.overlay(Place::Center)
            .p(20.0)
            .bg_surface()
            .rounded(12.0)
            .bordered()
            .shadow_md()
            .children(|ui| {
                ui.column().gap(10.0).items_center().children(|ui| {
                    ui.heading("No game loaded");
                    ui.text("Open a ROM from Home, Library or the file browser.")
                        .text_sm()
                        .muted();
                    ui.row().gap(8.0).items_center().children(|ui| {
                        if ui.button(app.lang.t("Home")).small().primary().clicked() {
                            app.set_page(Page::Home);
                        }
                        if ui.button(app.lang.t("Library")).small().outline().clicked() {
                            app.set_page(Page::Library);
                        }
                        if ui.button("Open ROM…").small().outline().clicked() {
                            app.open_rom_dialog(ui);
                        }
                    });
                });
            });
    }
    if let Some(err) = app.fatal.clone() {
        ui.overlay(Place::Center)
            .p(18.0)
            .bg_surface()
            .rounded(12.0)
            .bordered()
            .shadow_md()
            .children(|ui| {
                ui.column().gap(10.0).items_center().children(|ui| {
                    ui.heading("The core stopped");
                    ui.text(err).text_sm().muted();
                    if ui.button(app.lang.t("Quit")).small().primary().clicked() {
                        app.quit(ui);
                    }
                });
            });
    }

    // Keep CPUI animating at the display refresh rate: the player must present new frames
    // even when the user is not touching the mouse or keyboard (and the overlay/status readouts
    // and --run-for exit are driven from ui()). Without this CPUI correctly stays idle.
    ui.request_repaint();
}

/// Applies the hotkey action counters the worker bumped on key-down edges.
fn handle_hotkeys(app: &mut App, ui: &mut Ui<'_>, now: Instant, paused: bool) {
    let esc = app.shared.esc_seq();
    if esc != app.player.last_esc_seq {
        app.player.last_esc_seq = esc;
        if app.overlay.visible(paused, now) {
            // Escape first dismisses the overlay (pinned, hovered or pause-shown).
            app.overlay.dismiss();
        } else if app.fullscreen {
            // Then it leaves fullscreen.
            app.set_fullscreen(ui, false);
        } else {
            // Otherwise it quits the player.
            app.quit(ui);
        }
    }
    let fullscreen = app.shared.fullscreen_seq();
    if fullscreen != app.player.last_fullscreen_seq {
        app.player.last_fullscreen_seq = fullscreen;
        let on = !app.fullscreen;
        app.set_fullscreen(ui, on);
    }
    let overlay = app.shared.overlay_seq();
    if overlay != app.player.last_overlay_seq {
        app.player.last_overlay_seq = overlay;
        app.overlay.toggle_pin();
    }
}

/// The floating HUD: status readouts, transport buttons and the hotkey legend.
fn hud(app: &mut App, ui: &mut Ui<'_>, paused: bool) {
    let lang = app.lang;
    let fps = app.shared.measured_fps();
    let work = app.shared.work_ms();
    let ff = app.shared.is_fast_forward();
    let speed = pacing::effective_speed(ff, app.settings.fast_forward_speed);
    let fullscreen = app.fullscreen;
    let frames = app.shared.frames();
    let title = app.player.title.clone();
    let accent = app.theme.accent;
    let muted = app.theme.muted_foreground;
    let slots = app.shared.slot_snapshot();
    let now_secs = crate::app::now_unix();

    ui.overlay(Place::At(12.0, 12.0))
        .p(8.0)
        .bg_surface()
        .rounded(12.0)
        .bordered()
        .shadow(18, 3, Color::hex(0x000000).alpha(0.35))
        .children(|ui| {
            ui.column().gap(6.0).children(|ui| {
                ui.row().gap(6.0).items_center().children(|ui| {
                    let pause_label = if paused {
                        lang.t("Resume")
                    } else {
                        lang.t("Pause")
                    };
                    if ui.button(pause_label).small().primary().clicked() {
                        app.toggle_pause(Instant::now());
                    }
                    let ff_label = format!("{} {}×", lang.t("Fast-forward"), speed);
                    let ff_button = ui.button(ff_label).small();
                    let ff_button = if ff {
                        ff_button.primary()
                    } else {
                        ff_button.outline()
                    };
                    if ff_button.clicked() {
                        app.toggle_fast_forward();
                    }
                    let fs_label = if fullscreen {
                        "Windowed"
                    } else {
                        lang.t("Fullscreen")
                    };
                    if ui.button(fs_label).small().outline().clicked() {
                        let on = !fullscreen;
                        app.set_fullscreen(ui, on);
                    }
                    if ui.button(lang.t("Quit")).small().ghost().clicked() {
                        app.quit(ui);
                    }
                    ui.spacer();
                    if let Some(title) = title.strip_suffix(".gbc").or(Some(title.as_str())) {
                        ui.text(format_args!("Miyu · {title}")).text_sm();
                    }
                });
                ui.row().gap(10.0).items_center().children(|ui| {
                    if paused {
                        ui.text(lang.t("Paused")).text_sm().text_color(accent);
                    }
                    ui.text(format_args!("{fps:.1} fps")).mono().text_sm();
                    ui.text(format_args!("{work:.2} ms/frame")).mono().text_sm();
                    ui.text(format_args!("{frames} frames"))
                        .mono()
                        .text_sm()
                        .muted();
                    ui.text(format_args!("{}: {speed}×", lang.t("Fast-forward")))
                        .text_sm()
                        .text_color(muted);
                });
                // ---- quick-save slots (1..=3) + reset ----------------------------------
                ui.row().gap(4.0).items_center().children(|ui| {
                    for slot in 1..=3u8 {
                        let save_label = match slot {
                            1 => "Save slot 1",
                            2 => "Save slot 2",
                            _ => "Save slot 3",
                        };
                        if ui.button(lang.t(save_label)).small().ghost().clicked() {
                            app.shared.request_save_slot(slot);
                        }
                    }
                    ui.text("·").text_sm().text_color(muted);
                    for slot in 1..=3u8 {
                        let load_label = match slot {
                            1 => "Load slot 1",
                            2 => "Load slot 2",
                            _ => "Load slot 3",
                        };
                        if ui.button(lang.t(load_label)).small().ghost().clicked() {
                            app.shared.request_load_slot(slot);
                        }
                    }
                    ui.text("·").text_sm().text_color(muted);
                    if ui.button(lang.t("Reset console")).small().ghost().clicked() {
                        app.shared.request_reset();
                    }
                    ui.text("Slots:").text_sm().text_color(muted);
                    for slot in 1..=3u8 {
                        let age = match slots[slot as usize - 1] {
                            Some(ts) => {
                                crate::i18n::relative_time(lang, now_secs.saturating_sub(ts))
                            }
                            None => "—".to_string(),
                        };
                        ui.text(format_args!("{slot}: {age}"))
                            .text_sm()
                            .text_color(muted);
                    }
                });
                ui.text(LEGEND).text_sm().text_color(muted);
            });
        });
}

/// Paints the game surface declared by [`ui`]. Runs inside CPUI's draw pass, clipped to the
/// damaged region; `rect` is the full-window `custom_area` in logical pixels.
pub fn paint(app: &mut App, tag: u32, frame: &mut Frame<'_>, rect: Rect) {
    if tag != GAME_TAG {
        return;
    }
    let started = Instant::now();
    let bounds = frame.bounds();
    let (width, height) = (app.player.width, app.player.height);
    let expected = width as usize * height as usize * 4;
    if width == 0 || height == 0 || app.player.frame.len() < expected {
        // No frame yet: paint the canvas with the theme background instead of garbage.
        frame.rect(bounds, crate::theme::canvas_color(&app.settings));
    } else if app.fit || app.settings.integer_scale {
        // --fit keeps the handheld aspect ratio (fractional); settings.integer_scale rounds
        // the fit down to whole handheld pixels. Both center the image with dark bars.
        frame.rect(bounds, Color::hex(0x000000));
        let (sw, sh) = (width as f32, height as f32);
        let fit = (bounds.w / sw).min(bounds.h / sh);
        let scale = if app.settings.integer_scale {
            fit.floor().max(1.0)
        } else {
            fit
        };
        let w = (sw * scale).round().min(bounds.w).max(1.0);
        let h = (sh * scale).round().min(bounds.h).max(1.0);
        let fit = Rect::new(
            bounds.x + (bounds.w - w) * 0.5,
            bounds.y + (bounds.h - h) * 0.5,
            w,
            h,
        );
        frame.pixels_scaled(fit, width, height, &app.player.frame, bounds);
    } else {
        // Default: the whole client area, edge to edge, nearest-neighbour RGBA blit.
        frame.pixels_scaled(rect, width, height, &app.player.frame, bounds);
    }
    app.note_paint(started.elapsed());
}

/// Keeps `TOAST_DURATION` referenced for docs/tests without an extra import cycle.
pub const TOAST_MS: u128 = TOAST_DURATION.as_millis();
